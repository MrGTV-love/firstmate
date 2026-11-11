#!/usr/bin/env python3
"""Fingerprint observable local reaper inputs, never authorize copy removal.

Only metadata is walked in the copy: no payload is copied or hashed. Git's
mutable read caches (index stat data, FETCH_HEAD, logs and objects) are excluded.
The staged index and relevant stash entries are observed semantically. Linked
copies observe their own branch, its remote-tracking ref, their own pull ref,
their commits on no remote, the default branch tip, locks and operations, not other slots' local branches, other fetched
branches, registrations or leases. An independent clone inside the copy also
observes all its local refs because removal would destroy them.
Any unreadable input fails the observation so it cannot reopen an exhausted episode.
"""

from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys


def fingerprint(copy, occupancy, task, scope, state, log, inputs):
    # These exact operational roots are supplied by the caller, not guessed
    # from payload names. Their task inputs are observed separately below.
    inputs = tuple(Path(source) for source in inputs)
    state_paths = {Path(state).resolve()}
    state_paths.update(path.resolve() for path in inputs if path.name == "state")
    output_log = Path(log).resolve() if log else None
    digest = hashlib.sha256()
    common_seen = set()
    references = {}
    stashes = {}
    target = Path(copy).resolve() if copy else None

    def inside(path):
        resolved = path.resolve()
        return target is not None and (resolved == target or target in resolved.parents)

    def add(value):
        digest.update(value if isinstance(value, bytes) else os.fsencode(str(value)))
        digest.update(b"\0")

    def entry(path):
        add(path)
        try:
            info = path.lstat()
        except FileNotFoundError:
            add("absent")
            return None
        add((info.st_dev, info.st_ino, info.st_mode, info.st_size,
             info.st_mtime_ns, info.st_ctime_ns))
        if stat.S_ISLNK(info.st_mode):
            add(os.readlink(path))
        return info

    def tree(path, payload=False):
        if payload and (path in state_paths or path == output_log):
            return
        info = entry(path)
        if info is None or not stat.S_ISDIR(info.st_mode):
            return
        for child in sorted(path.iterdir()):
            if child.name == ".git":
                git_inputs(child)
            else:
                tree(child, payload)

    def git_inputs(dotgit):
        # A linked worktree's .git file and commondir are small custody records.
        if dotgit.is_file():
            text = dotgit.read_text().strip()
            add(text)
            if not text.startswith("gitdir: "):
                raise ValueError("unreadable git custody")
            admin = (dotgit.parent / text[8:]).resolve()
        else:
            admin = dotgit
        owned = inside(dotgit.parent)
        branch = ""
        if owned:
            for name in ("HEAD", "locked", "commondir", "config.worktree", "MERGE_HEAD",
                         "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                         "rebase-merge", "rebase-apply", "sequencer"):
                tree(admin / name)
            if (admin / "HEAD").is_file():
                head = (admin / "HEAD").read_text().strip()
                if head.startswith("ref: "):
                    branch = head[5:]
        common = admin
        if (admin / "commondir").is_file():
            common = (admin / (admin / "commondir").read_text().strip()).resolve()
        common = common.resolve()
        if not common.is_dir():
            add((str(common), "absent"))
            return
        # Shared local branches belong to other slots. Their commits/config and
        # ref packing must not restart this copy's failed-proof episode. An
        # independent clone inside the copy is different: all its refs are work
        # removal would destroy, matching the existing reap proof's scope.
        independent = owned and common == admin.resolve()
        if owned:
            # Ignore rules can clear an untracked regenerable directory without
            # changing the payload/index. Observe only the effective rule input,
            # not all shared config or another branch's config writes.
            repository_ignore = common / "info" / "exclude"
            entry(repository_ignore)
            if repository_ignore.is_symlink():
                entry(repository_ignore.resolve())
            excluded = subprocess.run(
                ["git", "-C", str(dotgit.parent), "config", "--null", "--path", "--get", "core.excludesfile"],
                text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
            if excluded.returncode not in (0, 1):
                raise ValueError("Git ignore configuration cannot be observed")
            if excluded.returncode == 0:
                if not excluded.stdout.endswith("\0"):
                    raise ValueError("Git ignore configuration is incomplete")
                ignore_name = excluded.stdout[:-1]
                add(("core.excludesfile", ignore_name))
                ignore_file = Path(ignore_name) if ignore_name else None
            else:
                config_home = os.environ.get("XDG_CONFIG_HOME") or str(Path.home() / ".config")
                ignore_file = Path(config_home) / "git" / "ignore"
            if ignore_file is not None:
                if not ignore_file.is_absolute():
                    ignore_file = dotgit.parent / ignore_file
                entry(ignore_file)
                # Git follows a configured file symlink. Do not recurse into
                # an invalid directory or copy/hash rule-file payloads.
                if ignore_file.is_symlink():
                    entry(ignore_file.resolve())
            # Status can change without any payload or HEAD change. Observe
            # index entries/flags, not its mutable stat cache or file times.
            add(subprocess.check_output(
                ["git", "-C", str(dotgit.parent), "ls-files", "--stage", "-v", "-z"]))
        if owned and scope == "merge-prune":
            # Only merge-prune has an owned-stash proof. Sweep observation must
            # not invent additional Git operations or proof inputs for it.
            branch_name = subprocess.run(
                ["git", "-C", str(dotgit.parent), "symbolic-ref", "-q", "--short", "HEAD"],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False)
            if branch_name.returncode not in (0, 1):
                raise ValueError("Git stash ownership cannot be observed")
            own_branch = branch_name.stdout.strip() if branch_name.returncode == 0 else ""
            if common not in stashes:
                stashes[common] = subprocess.check_output(
                    ["git", "-C", str(dotgit.parent), "stash", "list", "--format=%H%x09%gs"],
                    text=True).split("\n")
            # Match fm_mp_own_stashes: a linked copy owns only its branch's
            # entries plus unknown/detached entries; an independent clone owns
            # all entries. OIDs/subjects exclude reflog positions, so another
            # branch pushing or dropping a stash cannot rearm this copy.
            for row in stashes[common]:
                if not row:
                    continue
                _, separator, subject = row.partition("\t")
                if not separator:
                    raise ValueError("Git stash entry cannot be observed")
                name = ""
                for prefix in ("WIP on ", "On "):
                    if subject.startswith(prefix):
                        name = subject[len(prefix):].partition(":")[0]
                        break
                if independent or not own_branch or name in ("", "(no branch)", own_branch):
                    add(row)
        if common not in references:
            references[common] = subprocess.check_output(
                ["git", "--git-dir", str(common), "for-each-ref",
                 "--format=%(refname) %(objectname)"], text=True).splitlines()
        if owned:
            # Fetched refs are not this copy's work. Another branch's push must
            # not restart its episode, so only the landing proofs' own inputs
            # are observed below.
            own = {branch}
            if scope == "merge-prune":
                own.add(pull_ref())
            for row in references[common]:
                ref = row.partition(" ")[0]
                fetched = ref.startswith(("refs/remotes/", "refs/pull/"))
                tracking = branch.startswith("refs/heads/") and ref.startswith("refs/remotes/") \
                    and ref.split("/", 3)[3:] == [branch[len("refs/heads/"):]]
                if ref in own or tracking or (independent and not fetched):
                    add(row)
            landing_inputs(dotgit.parent, independent, references[common])
        if common in common_seen:
            return
        common_seen.add(common)
        config = subprocess.run(
            ["git", "--git-dir", str(common), "config", "--get-regexp",
             r"^(remote\..*\.(url|fetch)|extensions\..*|core\.(repositoryformatversion|bare|worktree))$"],
            text=True, stdout=subprocess.PIPE, check=False)
        if config.returncode not in (0, 1):
            raise ValueError("Git configuration cannot be observed")
        add(config.stdout)
        worktrees = common / "worktrees"
        if worktrees.is_dir():
            for registered in sorted(worktrees.iterdir()):
                gitdir = registered / "gitdir"
                if gitdir.is_file() and inside(Path(gitdir.read_text().strip()).parent):
                    for name in ("gitdir", "locked", "HEAD"):
                        tree(registered / name)

    def pull_ref():
        record = Path(state) / (task + ".meta")
        if not record.is_file():
            return ""
        number = ""
        for line in record.read_text().splitlines():
            if line.startswith("pr="):
                number = line.rstrip("/").rpartition("/")[2]
        return f"refs/pull/{number}/head" if number.isdigit() else ""

    def landing_inputs(worktree, independent, rows):
        # The commits the landing proofs find on no remote, and the default
        # branch tip their content check compares with.
        git = ["git", "-C", str(worktree)]
        revisions = ["--branches"] if independent else []
        resolved = subprocess.run(
            git + ["rev-parse", "--quiet", "--verify", "HEAD^{commit}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        if resolved.returncode == 0:
            revisions.insert(0, "HEAD")
        unlanded = ""
        if revisions:
            listed = subprocess.run(
                git + ["rev-list"] + revisions + ["--not", "--remotes"],
                text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
            if listed.returncode != 0:
                raise ValueError("unlanded commits cannot be observed")
            unlanded = listed.stdout
        add(("unlanded", resolved.returncode == 0))
        add(unlanded)
        if not unlanded and scope != "merge-prune":
            # The sweep asks the default branch only for commits on no remote.
            return
        tips = dict(row.split(" ", 1) for row in rows)
        named = subprocess.run(
            git + ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
            text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
        name = named.stdout.strip()
        if named.returncode == 0 and name:
            name = name[len("origin/"):] if name.startswith("origin/") else name
        else:
            name = next((n for n in ("main", "master") if f"refs/heads/{n}" in tips), "")
        origin = subprocess.run(
            git + ["remote", "get-url", "origin"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        default = f"refs/remotes/origin/{name}" if origin.returncode == 0 else f"refs/heads/{name}"
        add(("default", default, tips.get(default, "absent")))

    def pool_inputs(path):
        add(path)
        if not path.exists():
            add("absent")
            return
        rows = json.loads(path.read_text()).get("worktrees", [])
        if isinstance(rows, dict):
            rows = list(rows.values())
        if not isinstance(rows, list):
            raise ValueError("pool slots cannot be observed")
        selected = []
        for row in rows:
            value = row.get("path", "")
            if not value:
                continue
            if not isinstance(value, str) or not os.path.isabs(value) or any(c in value for c in "\\\\\t\n"):
                # The existing lease proof rejects malformed paths anywhere in
                # the pool. Keep that failure/repair observable, not other leases.
                add(("uncomparable pool path", value))
                continue
            candidate = Path(value).resolve()
            same = candidate == target
            if not same and target is not None and candidate.exists() and target.exists():
                same = os.path.samefile(candidate, target)
            if same:
                selected.append(row)
        add(json.dumps(selected, sort_keys=True))

    add(occupancy)
    if copy:
        tree(Path(copy), payload=True)
    else:
        add("no recorded copy")
    for path in inputs:
        # State directories contribute only task inputs, never the retry record,
        # wake queue, size cache, or logs produced by these reapers themselves.
        if path.is_dir() and path.resolve() in state_paths:
            owners = {task}
            target_text = str(target) if target is not None else ""
            for meta in sorted(path.glob("*.meta")):
                for line in meta.read_text().splitlines():
                    field, _, value = line.partition("=")
                    if field not in ("worktree", "prior_worktree", "home") or not value:
                        continue
                    owned = str(Path(value).resolve())
                    if target_text and (target_text == owned or target_text.startswith(owned + "/")
                                        or owned.startswith(target_text + "/")):
                        owners.add(meta.stem)
            for owner in sorted(owners):
                for suffix in (".meta", ".status", ".busy-state", ".busy-gen", ".control-exit", ".inbox"):
                    tree(path / (owner + suffix))
                for name in (f".lease-{owner}", f".control-{owner}.lock", f".fm-lease-command-{owner}.lock"):
                    tree(path / name)
        elif path.name == ".git":
            git_inputs(path)
        elif path.name == "treehouse-state.json":
            pool_inputs(path)
        else:
            tree(path)
    return digest.hexdigest()


def first_refusal_epoch(logfile):
    with open(logfile, encoding="utf-8") as stream:
        for line in stream:
            stamp, _, detail = line.partition(" ")
            if not detail.startswith(("retry in ", "retained ")):
                continue
            when = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            if when.tzinfo is None or when.timestamp() <= 0:
                raise ValueError("refusal timestamp has no reliable epoch")
            return int(when.timestamp())
    raise ValueError("no timestamped refusal in the available log")


if __name__ == "__main__":
    try:
        if sys.argv[1] == "--first-refusal":
            print(first_refusal_epoch(sys.argv[2]))
        else:
            print(fingerprint(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4],
                              sys.argv[5], sys.argv[6], sys.argv[7:]))
    except (OSError, ValueError, RecursionError, subprocess.SubprocessError) as error:
        print(f"reap-retention: input observation failed: {error}", file=sys.stderr)
        sys.exit(1)
