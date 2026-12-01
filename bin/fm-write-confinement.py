#!/usr/bin/env python3
"""Build a macOS Seatbelt profile for one isolated ship/scout worker.

Usage: fm-write-confinement.py --worktree DIR --project DIR --home DIR
       --config DIR --projects DIR --data DIR --state DIR --task ID
       --harness {omp,claude} --profile FILE
       [--agent-dir DIR] [--branch NAME] [--protect DIR ...]
       [--claude-session UUID]
       fm-write-confinement.py --check-active STATE TASK

--check-active exits 0 only on Darwin when the calling process tree is
sandboxed and the kernel denies writes to the existing regular STATE/TASK.meta.
It inspects policy without attempting a write; missing proof exits 1.

Writes are allowed by default; the profile denies writes to named protected
assets: project primary checkouts, other task worktrees, nested
<worktree>/.claude/worktrees directories inside the task's own worktree, other tasks' state
records, every task's metadata and relaunch records, the home data root apart
from this task's directory and the duration ledger, other tasks' branches, loose
or packed (this task keeps its declared branch and its
archive/<task>-{submitted,pipeline}-<hex8> recovery branches), the Vernant
lifecycle record folders vernant-worktree-lifecycle/owned-paths-approvals and
vernant-worktree-lifecycle/captain-drop in this repository's shared Git
directory, even before they exist (reads stay open), temp roots, Main-owned
records of this task, the shared legacy Jev audit, the review ledger and its
carry-over proof scratch directories, this home's config and .env,
harness config homes apart from
the running harness's measured runtime state, other Firstmate homes (--protect)
and other projects' no-mistakes gate repositories. Each protected folder and
every folder above it also refuses rename and deletion. The worker's own .git
file and <gitdir>/commondir refuse every write, and its worktree, its gitdir and
every folder above them refuse every write to their own path, rename and
deletion among them, so no prepared folder holding a repointed .git file or
commondir can take their place. For a project whose
checked-out tree holds scripts/git_management/worktree_lifecycle.py the build
first creates an absent vernant-worktree-lifecycle folder. --data is this
task's directory below the home data root. --project is the task's project
checkout; the build refuses, naming what it found, unless the shared Git
directory the worktree resolves is the one that checkout resolves and the
worktree's own Git directory sits in that directory's worktrees folder, so a
repointed .git file or commondir cannot move the protected records to a
repository the worker made; a missing --project refuses too. The build refuses while a protected ref
path in this repository's shared Git directory (packed-refs, HEAD, index,
commondir, other tasks' branch refs and reflogs, replace refs, other
worktrees' HEAD, index and commondir) or the home's review ledger
state/review-records.jsonl has a second hard link or is a symbolic link, or a
folder above a protected ref path is a symbolic link, naming the path and the link
count or target, because a write through such an alias would be judged by the
alias's path; it also stops while a lifecycle record, the worker's own .git
file or its <gitdir>/commondir has a second hard link or is a symbolic link,
or the lifecycle folder, a record folder or an entry inside one is a symbolic
link. A HEAD symbolic link to a refs/heads name stays allowed. Other
projects' and gate repositories' Git directories are not scanned. Task ids
come from the state/<id>.meta
records of this home and every --protect home. The caller wraps its final
launch with sandbox-exec -f FILE. Linux launch selection belongs to
fm-spawn.sh and deliberately does not invoke this builder. No credentials are
copied. Both profiles also deny reads of the named standard user/system shell
startup files, including canonical symlink targets, so child login/interactive
shells cannot reload operator secret exports through those named paths.
Neither profile denies reads of dotenv files, alternate credential loaders,
renamed copies or hard-link aliases of secret files.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

TASK_ID = r"[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}"
# Harness config homes below HOME. The running harness regains only its
# measured runtime state below; every other harness home stays protected.
HARNESS_HOMES = (".claude", ".claude.json", ".omp", ".codex", ".dsh", ".pi", ".grok", ".kimi", ".kimi-code",
                 ".cursor", ".gemini", ".rovo", ".rovodev", ".config/opencode", ".local/share/opencode")
# The only state/<task>.* records the worker tree itself writes; every other
# record of this task is Main-authored and stays protected.
WORKER_RECORDS = (
    r"(status|turn-ended|busy-state|live-model|jev-guard\.jsonl|omp-session\.json|claude-diagnostics\.jsonl)",
    r"inbox(/.*)?",
    r"busy-state\.lock(/.*)?",
    r"busy-state\.tmp\.[0-9]+",
    r"live-model\.[0-9]+\.tmp",
    r"omp-session\.json\.[0-9]+\.[0-9]+\.tmp",
)
# Vernant's slot lifecycle widens a task's owned paths, and its captain-drop
# closeout route releases a copy, only once the unconfined supervisor has
# written a record in one of these folders of the shared Git directory, so a
# confined task never writes its own. Every other entry of the lifecycle
# folder, such as the slot manifests and their retired/ receipts, stays
# writable, and reads stay open for the supervisor and the closeout driver.
VERNANT_LIFECYCLE = "vernant-worktree-lifecycle"
VERNANT_RECORDS = tuple(VERNANT_LIFECYCLE + "/" + name for name in ("owned-paths-approvals", "captain-drop"))
# A project whose checked-out tree holds Vernant's lifecycle module keeps the
# lifecycle folder; the build creates it there before the launch.
VERNANT_MODULE = "scripts/git_management/worktree_lifecycle.py"


def canonical(value):
    return str(Path(value).expanduser().resolve())


def quoted(value):
    return json.dumps(str(value), ensure_ascii=False)


def regex(pattern):
    # Seatbelt #"..." regex literals preserve backslashes, unlike ordinary
    # quoted Scheme strings. JSON's doubled backslashes would match the wrong
    # path and silently disable legitimate status/busy writes.
    return "(regex #" + quoted(pattern).replace("\\\\", "\\") + ")"


def under(root, pattern):
    return regex("^" + re.escape(root) + "/" + pattern + "$")


def startup_read_rules(home):
    """Keep child login/interactive shells from re-running operator loaders.

    PATH is inherited from the launch; this does not return early from or edit
    the operator's profile. Resolve symlinks as well as denying original names.
    Alternate explicit loader files are not a general read-isolation guarantee.
    """
    roots = {str(Path(home)), os.environ.get("ZDOTDIR", str(Path(home)))}
    names = (".profile", ".bash_profile", ".bash_login", ".bashrc",
             ".zshenv", ".zprofile", ".zshrc", ".zlogin")
    paths = {str(Path(root) / name) for root in roots if root for name in names}
    paths.update("/etc/" + name for name in (
        "profile", "bashrc", "zshenv", "zprofile", "zshrc", "zlogin"))
    paths.update(value for name in ("BASH_ENV", "ENV") if (value := os.environ.get(name)))
    paths.update(canonical(path) for path in tuple(paths))
    return [f"(deny file-read-data (literal {quoted(path)}))" for path in sorted(paths)]


def worktrees(primary):
    # A projects entry that is not a repository has no worktrees; any other
    # Git failure leaves the protect list underivable and refuses the launch.
    command = ["git", "-C", primary, "rev-parse", "--git-dir"]
    inspected = subprocess.run(command, capture_output=True, text=True, env=dict(os.environ, LC_ALL="C"))
    if inspected.returncode:
        if inspected.stderr.strip() == "fatal: not a git repository (or any of the parent directories): .git":
            return []
        raise ValueError(f"project {primary}: git rev-parse --git-dir failed (exit {inspected.returncode})")
    listed = subprocess.run(["git", "-C", primary, "worktree", "list", "--porcelain"], capture_output=True, text=True)
    if listed.returncode:
        raise ValueError(f"project {primary}: git worktree list --porcelain failed (exit {listed.returncode})")
    return [canonical(line[9:]) for line in listed.stdout.splitlines() if line.startswith("worktree ")]


def task_ids(state):
    return [path.name[:-5] for path in Path(state).glob("*.meta") if re.fullmatch(TASK_ID, path.name[:-5])]


def slugs(worktree, given):
    # Claude names its per-project temp and transcript directories after the
    # working directory, with every non-alphanumeric character replaced.
    return sorted({re.sub(r"[^A-Za-z0-9]", "-", path) for path in (worktree, os.path.abspath(given))})


def child_dirs(root, keep):
    return [canonical(path) for path in Path(root).iterdir() if path.is_dir() and canonical(path) not in keep] if Path(root).is_dir() else []


def extra_links(common, gitdir, own_branch, state=None):
    """Protected shared ref and review-ledger paths that another name reaches.

    The profile denies these paths by their own name, but a write opened
    through another name for the same file is judged by that other name: a
    second hard link, or a symbolic link at the protected path or at a folder
    above it, which also makes Git read the ref from wherever it points. An
    alias that already exists when the profile is built can sit at any path the
    worker may write, so the build refuses while one exists. A HEAD that is a
    symbolic link to a refs/heads name is Git's core.preferSymlinkRefs form,
    which Git reads as the name and never follows. The task's own branch, its
    reflog and its own worktree Git directory are writable by design and are
    not checked here; lifecycle_links checks that directory's commondir.
    """
    root = Path(common)
    own = {root / "refs/heads" / own_branch, root / "logs/refs/heads" / own_branch} if own_branch else set()
    heads = {root / "HEAD"}
    paths = [root / name for name in ("packed-refs", "HEAD", "index", "commondir", "refs", "logs", "logs/refs", "worktrees")]
    if state:
        paths.append(Path(state) / "review-records.jsonl")
    for folder in ("refs/heads", "logs/refs/heads", "refs/replace"):
        paths.append(root / folder)
        if os.path.realpath(root / folder) == str(root / folder):
            for where, folders, names in os.walk(root / folder):
                paths += [Path(where) / name for name in folders + names]
    if os.path.realpath(root / "worktrees") == str(root / "worktrees"):
        for linked in sorted((root / "worktrees").glob("*")):
            if str(linked) != gitdir:
                heads.add(linked / "HEAD")
                paths += [linked] + [linked / name for name in ("HEAD", "index", "commondir")]
    found = []
    for path in paths:
        try:
            info = path.lstat()
        except OSError:
            continue
        if path in own:
            continue
        if stat.S_ISLNK(info.st_mode):
            target = os.readlink(path)
            if path in heads and target.startswith("refs/heads/") and not subprocess.run(
                    ["git", "check-ref-format", target], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
                continue
            found.append((path, f"symbolic link to {target}"))
        elif stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
            found.append((path, f"{info.st_nlink} links"))
    return found


def lifecycle_links(common, worktree, gitdir):
    """Existing second names for Vernant's lifecycle records.

    The record folders are denied by path, but a write through another name
    for a record is judged by that name: a second hard link to a record, or a
    symbolic link at the lifecycle folder, at a record folder or at any entry
    inside one. The same holds for the worker's own .git file and its
    commondir, which name the shared Git directory that lifecycle readers of
    the worktree resolve; project_repository checks that they name the
    project's. Such a name made before the build can sit anywhere
    the worker writes, so the build stops while one exists, as for the shared
    refs above.
    """
    lifecycle = Path(common) / VERNANT_LIFECYCLE
    paths = [Path(worktree) / ".git", Path(gitdir) / "commondir"]
    if lifecycle.is_symlink():
        paths.append(lifecycle)
    else:
        for folder in (Path(common) / name for name in VERNANT_RECORDS):
            paths.append(folder)
            if not folder.is_symlink():
                for where, folders, names in os.walk(folder):
                    paths += [Path(where) / name for name in folders + names]
    found = []
    for path in paths:
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(info.st_mode):
            found.append((path, f"symbolic link to {os.readlink(path)}"))
        elif stat.S_ISREG(info.st_mode) and info.st_nlink > 1:
            found.append((path, f"{info.st_nlink} links"))
    return found


def project_repository(project, common, gitdir):
    """Refuse unless the worktree's repository is the project's own.

    The worker's own .git file and commondir decide which shared Git directory
    the build protects, so the project checkout, never the worktree, names it.
    """
    if not project:
        raise ValueError("no --project checkout was given, so the worker's repository cannot be proved to be the project's")
    expected = canonical(subprocess.check_output(
        ["git", "-C", project, "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True).strip())
    if common != expected:
        raise ValueError(f"the worktree's shared Git directory is {common}, not the project's {expected}")
    if Path(gitdir).parent != Path(common) / "worktrees":
        raise ValueError(f"the worktree's Git directory {gitdir} is not in {common}/worktrees")


def vernant_lifecycle(worktree, common):
    """Create Vernant's lifecycle folder before the launch.

    The confined worker may not create it: Seatbelt judges a folder renamed
    onto an absent path as a folder created there, so a grant to create it
    would also let a prepared folder, records and all, take its place.
    Vernant's write_manifest creates it with mkdir(parents=True,
    exist_ok=True), which passes once the folder exists. Only a project whose
    checked-out tree holds Vernant's lifecycle module gets it; any other
    project gets nothing written.
    """
    lifecycle = Path(common) / VERNANT_LIFECYCLE
    if os.path.lexists(lifecycle):
        return
    listed = subprocess.run(["git", "-C", worktree, "ls-tree", "--name-only", "HEAD", "--", VERNANT_MODULE],
                            capture_output=True, text=True, env=dict(os.environ, LC_ALL="C"))
    if listed.returncode:
        raise ValueError(f"git ls-tree HEAD -- {VERNANT_MODULE} failed (exit {listed.returncode})")
    if listed.stdout.strip() == VERNANT_MODULE:
        lifecycle.mkdir(exist_ok=True)


def build(args):
    if not re.fullmatch(TASK_ID, args.task):
        raise ValueError("invalid task id")
    home = canonical(Path.home())
    worktree = canonical(args.worktree)
    gitdir = canonical(subprocess.check_output(
        ["git", "-C", worktree, "rev-parse", "--absolute-git-dir"], text=True).strip())
    common = canonical(subprocess.check_output(
        ["git", "-C", worktree, "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True).strip())
    if gitdir == common:
        raise ValueError("worker must use an isolated linked worktree")
    project_repository(args.project, common, gitdir)
    if (Path(common) / "reftable").exists():
        # Reftable keeps every branch in files this profile cannot tell apart
        # from the task's own, so a launch over it would confine nothing.
        raise ValueError("a repository with reftable ref storage cannot be confined")
    state = canonical(args.state)
    linked = extra_links(common, gitdir, args.branch, state=state) + lifecycle_links(common, worktree, gitdir)
    if linked:
        shown = ", ".join(f"{path} ({why})" for path, why in linked[:5])
        raise ValueError(
            f"protected path has another hard link or is a symbolic link, so a confined write through that other name would bypass the profile: {shown}"
            + (f" and {len(linked) - 5} more" if len(linked) > 5 else "") + "; remove the extra link or symbolic link and launch again")
    data = canonical(args.data)
    data_root = str(Path(data).parent)
    protect = [canonical(path) for path in args.protect]
    deny = [canonical(Path(home) / name) for name in HARNESS_HOMES]
    deny += [canonical(args.home), canonical(args.config), data_root] + protect
    primaries = [canonical(path) for path in Path(args.projects).iterdir() if path.is_dir()] if Path(args.projects).is_dir() else []
    if Path(common).name == ".git":
        primaries.append(str(Path(common).parent))
    deny += primaries
    for primary in dict.fromkeys(primaries + [canonical(args.home)]):
        deny += [path for path in worktrees(primary) if path != worktree]
    # Gate repositories are named as no-mistakes names them: the first 12 hex
    # digits of the SHA-256 of the project's primary checkout path.
    gates = Path(os.environ.get("NM_HOME") or Path(home) / ".no-mistakes") / "repos"
    own_gate = hashlib.sha256(str(Path(common).parent).encode()).hexdigest()[:12] + ".git"
    if gates.is_dir():
        deny += [canonical(gate) for gate in gates.iterdir() if gate.name.endswith(".git") and gate.name != own_gate]
    others = [task for task in dict.fromkeys(task_ids(state) + [t for h in protect for t in task_ids(Path(h) / "state")]) if task != args.task]

    runtime, created = [], []
    if args.harness == "omp":
        # Match omp's macOS resolver: XDG applies only on Linux; a named
        # profile selects its own agent directory instead of the override.
        profile = os.environ.get("OMP_PROFILE", os.environ.get("PI_PROFILE", "")).strip()
        if profile == "default":
            profile = ""
        if profile and (
            not re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", profile)
            or profile.endswith(".")
            or re.fullmatch(r"(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\..*)?", profile, re.IGNORECASE)
        ):
            raise ValueError("invalid omp profile spelling")
        # Node path.join keeps a leading slash in this suffix under HOME;
        # pathlib's / operator would instead discard HOME for that spelling.
        config = Path(home + "/" + (os.environ.get("PI_CONFIG_DIR") or ".omp"))
        deny.append(canonical(config))
        if profile:
            config = config / "profiles" / profile
        agent = canonical(config / "agent" if profile else (args.agent_dir or os.environ.get("PI_CODING_AGENT_DIR") or config / "agent"))
        key = subprocess.check_output([
            "bun", "-e", "console.log(Bun.hash.wyhash(require('path').resolve(process.argv[1])).toString(16).padStart(16,'0'))",
            worktree,
        ], text=True).strip()
        if not re.fullmatch(r"[0-9a-f]{16}", key):
            raise ValueError("invalid omp daemon scope hash")
        deny.append(agent)
        runtime += [under(agent, r"(agent|models)\.db(-wal|-shm|-journal)?"), f"(subpath {quoted(agent + '/sessions')})",
                    f"(subpath {quoted(canonical(config / 'run/daemons' / key))})"]
        harness_protected = []
    else:
        claude = canonical(args.agent_dir or os.environ.get("CLAUDE_CONFIG_DIR") or "~/.claude")
        deny.append(claude)
        # Session-owned runtime state is granted for this worker's own session
        # id only, so other sessions' transcripts, edit backups, task lists and
        # hook environments stay protected.
        session = args.claude_session or ""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", session):
            raise ValueError("a confined Claude worker needs its lowercase --claude-session UUID")
        # Claude's .claude.json carries user-scoped MCP server commands that
        # later unconfined sessions run, so it stays protected in both layouts.
        runtime += [under(claude, r"history\.jsonl(\.lock(/.*)?)?")]
        runtime += [f"(subpath {quoted(claude + '/' + name)})"
                    for name in ("backups", "statsig", "debug", "session-env/" + session, "file-history/" + session, "tasks/" + session)]
        # The transcript container holds other sessions' transcripts, so the
        # worker may create it as a folder but never rename or delete it.
        for slug in slugs(worktree, args.worktree):
            project = claude + "/projects/" + slug
            created.append(f"(require-all (literal {quoted(project)}) (vnode-type DIRECTORY))")
            runtime += [f"(literal {quoted(project + '/' + session + '.jsonl')})", f"(subpath {quoted(project + '/' + session)})"]
        harness_protected = [under(claude, r"projects/[^/]+/memory(/.*)?")]

    deny = list(dict.fromkeys(deny))
    lines = ["(version 1)", "(allow default)"]
    lines += [f"(deny file-write* (subpath {quoted(path)}))" for path in deny]
    # Shared roots inside protected assets that the worker's ordinary tools
    # write: the home state directory (procevent, friction and fleet ledgers)
    # and its own repository's shared Git directory (objects, remote-tracking
    # refs, stash, config).
    for root in (state, common):
        lines.append(f"(allow file-write* (subpath {quoted(root)}))")
    # Every task's metadata and relaunch records decide its next launch's
    # confinement, so they stay protected whenever the task was created.
    lines.append("(deny file-write* " + under(state, r"[^/]+\.(meta|control-relaunch)(\.[^/]*)?(/.*)?") + ")")
    lines.append("(deny file-write* " + under(state, re.escape(args.task) + r"\..*") + ")")
    lines.append(f"(deny file-write* (literal {quoted(state + '/jev-guard.jsonl')}))")
    # The standalone landing loop stores its durable state and per-run update
    # artifacts under state/.landing-loop/; confined workers must never write there.
    lines.append(f"(deny file-write* (subpath {quoted(state + '/.landing-loop')}))")
    lines.append(f"(deny file-write* (literal {quoted(state + '/review-records.jsonl')}))")
    lines.append("(deny file-write* " + under(state, r"\.review-carry-[^/]*(/.*)?") + ")")
    # No task operation writes a replace ref, and one changes what a commit
    # holds for every Git command in the primary checkout.
    git_shared = [str(Path(common) / name) for name in ("worktrees", "refs/heads", "logs/refs/heads", "refs/replace")]
    git_shared += [str(Path(common) / name) for name in VERNANT_RECORDS]
    lines += [f"(deny file-write* (subpath {quoted(path)}))" for path in git_shared]
    # The primary checkout's own HEAD and index live in the shared Git directory.
    for name in ("HEAD", "HEAD.lock", "index", "index.lock"):
        lines.append(f"(deny file-write* (literal {quoted(Path(common) / name)}))")
    # A branch Git has packed exists only as a line in packed-refs, which the
    # refs/heads rules above never see. Git rewrites the file through
    # packed-refs.new and a rename onto packed-refs, so refusing both paths
    # refuses a write by name, a rename-over and the creation of a new link to
    # the file. An existing second hard link to the file, or a symbolic link at
    # it, reaches the file by another name, so the build refuses while one
    # exists (extra_links above). An unconfined actor can still add one after
    # the build, though that actor could write the file directly, and other
    # projects' and gate repositories' Git directories are not scanned for one.
    # packed-refs.lock stays writable: Git takes it to delete any ref, the
    # task's own archives included, and holding it changes no ref. Deleting a
    # packed ref, pruning one and gc's pack-refs step rewrite the file, so they
    # fail here; fm-spawn.sh sets fetch.prune=false for the confined launch so a
    # plain fetch prunes nothing.
    for name in ("packed-refs", "packed-refs.new"):
        lines.append(f"(deny file-write* (literal {quoted(Path(common) / name)}))")
    # A commondir file makes the primary checkout read every ref from the Git
    # directory it names, and a reftable folder holds every ref once the
    # writable config selects reftable storage. Both denies cover only these
    # default locations: an extensions.refStorage path in the writable config
    # still sends ref reads to a folder this profile does not name.
    lines.append(f"(deny file-write* (literal {quoted(Path(common) / 'commondir')}))")
    lines.append(f"(deny file-write* (subpath {quoted(Path(common) / 'reftable')}))")
    # Other tasks' state records and temp roots: /tmp/fm-<id>, its launch
    # sibling /tmp/fm-<id>+<token>, and ~/tmp entries whose name carries the id.
    tmp = canonical("/tmp")
    home_tmp = {task: "(deny file-write* " + under(home + "/tmp", "[^/]*" + re.escape(task) + "[^/]*(/.*)?") + ")" for task in others}
    for task in others:
        lines.append("(deny file-write* " + under(state, re.escape(task) + r"\..*") + ")")
        lines.append("(deny file-write* " + under(tmp, "fm-" + re.escape(task) + r"(\+[^/]*)?(/.*)?") + ")")
    # Claude's shared per-user temp root holds one directory per session
    # working directory; only this worker's own directory stays writable.
    claude_tmp = tmp + "/claude-" + str(os.getuid())
    own_slugs = {claude_tmp + "/" + slug for slug in slugs(worktree, args.worktree)}
    claude_children = child_dirs(claude_tmp, own_slugs)
    lines.append("(deny file-write* " + under(claude_tmp, "[^/]+/.*") + ")")
    # An entry carrying this task's id stays its own even when a shorter
    # foreign id is part of that id; every other foreign entry stays protected.
    lines += [rule for task, rule in home_tmp.items() if task in args.task]
    lines.append("(allow file-write* " + under(home + "/tmp", "[^/]*" + re.escape(args.task) + "[^/]*(/.*)?") + ")")
    lines += [rule for task, rule in home_tmp.items() if task not in args.task]
    for root in (worktree, gitdir, data, *sorted(own_slugs)):
        lines.append(f"(allow file-write* (subpath {quoted(root)}))")
    # Never allow a confined worker to create nested Claude worktrees inside
    # its assigned worktree/slot (which duplicates .venv/graft and leaves
    # locked nested copies). Ensure <worktree>/.claude exists as a real
    # directory at build time (an empty directory is invisible to git status)
    # and anchor it against rename, deletion, and replacement, while keeping
    # other files under <worktree>/.claude/ writable.
    nested_worktrees = [worktree + "/.claude/worktrees"]
    wt_claude = Path(worktree) / ".claude"
    if wt_claude.is_symlink():
        nested_worktrees.append(canonical(wt_claude) + "/worktrees")
    elif not wt_claude.exists():
        wt_claude.mkdir(exist_ok=True)
    wt_nested = Path(worktree) / ".claude/worktrees"
    if wt_nested.is_symlink():
        nested_worktrees.append(canonical(wt_nested))
    for path in dict.fromkeys(nested_worktrees):
        lines.append(f"(deny file-write* (subpath {quoted(path)}))")
    lines.append("(deny file-write* " + under(
        worktree, r"\.[Cc][Ll][Aa][Uu][Dd][Ee]/[Ww][Oo][Rr][Kk][Tt][Rr][Ee][Ee][Ss](/.*)?") + ")")
    # The home duration ledger, its lock and its compaction scratch file.
    for name in ("", ".lock", ".compact"):
        lines.append(f"(allow file-write* (literal {quoted(data_root + '/command-durations.jsonl' + name)}))")
    for record in WORKER_RECORDS:
        lines.append("(allow file-write* " + under(state, re.escape(args.task + ".") + record) + ")")
    # A task's declared branch and its atomic lock/reflog are separate from
    # other tasks' branches in the same shared refs directory.
    if args.branch:
        subprocess.run(["git", "check-ref-format", "--branch", args.branch],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ref = "refs/heads/" + args.branch
        for path in (Path(common) / ref, Path(common) / "logs" / ref):
            # Git must create only the declared ref and atomic lock, not gain
            # write permission to the shared parent of other tasks' refs.
            path.parent.mkdir(parents=True, exist_ok=True)
            for suffix in ("", ".lock"):
                lines.append(f"(allow file-write* (literal {quoted(str(path) + suffix)}))")
    # The custody-return route makes this task's own recovery archives:
    # archive/<task>-{submitted,pipeline}-<8 lowercase hex>, the names
    # bin/fm-teardown.sh reaps. Both names are anchored on the whole id, so a
    # task id that contains or extends this one never matches. Git may create
    # each parent only as that exact folder, never rename or delete it.
    for parent in ("refs/heads/archive", "logs/refs/heads/archive"):
        folder = Path(common) / parent
        try:
            folder.mkdir(parents=True, exist_ok=True)
        except FileExistsError:
            continue
        created.append(f"(require-all (literal {quoted(folder)}) (vnode-type DIRECTORY))")
        lines.append("(allow file-write* " + under(
            common, re.escape(parent) + "/" + re.escape(args.task) + "-(submitted|pipeline)-" + "[0-9a-f]" * 8 + r"(\.lock)?") + ")")
    vernant_lifecycle(worktree, common)
    lines += [f"(allow file-write* {item})" for item in runtime]
    lines += [f"(allow file-write-create {item})" for item in created]
    lines += [f"(deny file-write* {item})" for item in harness_protected]
    # A protected folder, a folder holding protected entries, and every folder
    # above them refuse rename and deletion; creating children stays allowed.
    anchors = deny + git_shared + claude_children + [state, common, str(gates), home + "/tmp", claude_tmp, worktree, gitdir]
    if wt_claude.is_dir() and not wt_claude.is_symlink():
        anchors.append(str(wt_claude))
    fixed = []
    for anchor in anchors:
        path = Path(anchor)
        fixed += ([str(path)] if path.is_dir() else []) + [str(parent) for parent in path.parents if str(parent) != "/"]
    lines += [f"(deny file-write* (literal {quoted(path)}))" for path in dict.fromkeys(fixed)]
    # The worker's own .git file and its commondir name the shared Git
    # directory that Git resolves for this worktree, so a reader of the
    # worktree, Vernant's lifecycle readers among them, would follow a
    # repointed one to records the worker wrote. Git writes both only when a
    # worktree is added, moved or repaired.
    for path in (Path(worktree) / ".git", Path(gitdir) / "commondir"):
        lines.append(f"(deny file-write* (literal {quoted(path)}))")
    lines.append(f"(deny file-write* (literal {quoted(str(wt_claude))}))")
    lines += startup_read_rules(home)
    Path(args.profile).write_text("\n".join(lines) + "\n")


def check_active(state, task):
    """The child inherits the guard's sandbox; an environment label alone proves nothing."""
    if sys.platform != "darwin" or not re.fullmatch(TASK_ID, task):
        return 1
    try:
        import ctypes
        target = Path(state).resolve() / (task + ".meta")
        if not stat.S_ISREG(target.lstat().st_mode):
            return 1
        library = ctypes.CDLL("/usr/lib/libsandbox.dylib", use_errno=True)
        check = library.sandbox_check
        check.restype = ctypes.c_int
        # sandbox_check is variadic; declare only its three fixed arguments.
        check.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
        if check(os.getpid(), None, 0) != 1:
            return 1
        # SANDBOX_FILTER_PATH = 1. Only an explicit deny is proof, not an error.
        return 0 if all(check(os.getpid(), operation, 1, ctypes.c_char_p(os.fsencode(target))) == 1
                        for operation in (b"file-write-data", b"file-write-unlink")) else 1
    except (OSError, AttributeError, ValueError):
        return 1


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--check-active":
        return check_active(sys.argv[2], sys.argv[3])
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("worktree", "home", "config", "projects", "data", "state", "task", "profile"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--harness", choices=("omp", "claude"), required=True)
    parser.add_argument("--agent-dir")
    parser.add_argument("--project")
    parser.add_argument("--branch", default="")
    parser.add_argument("--claude-session")
    parser.add_argument("--protect", action="append", default=[])
    args = parser.parse_args()
    try:
        build(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: cannot prepare worker write confinement: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
