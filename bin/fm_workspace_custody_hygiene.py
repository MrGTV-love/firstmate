"""Unified CopyHygiene and LandedWorkProof implementation for WorkspaceCustody."""

from __future__ import annotations

import dataclasses
import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys

from fm_core.safe_io import SafeIOError, read_regular_bytes

_SCRATCH_BASENAMES = frozenset({
    ".venv",
    "venv",
    "node_modules",
    "__pycache__",
    ".pytest_cache",
    ".ruff_cache",
    ".mypy_cache",
    ".DS_Store",
    ".fm-grok-turnend",
    ".fm-kimi-turnend",
    ".next",
    "graphify-out",
    ".import_linter_cache",
})

_GRAFT_IGNORE_EXPECTED = (
    b"# graft's cards are gitignored but should stay greppable: ripgrep reads\n"
    b"# .ignore before .gitignore, so this re-admits the tree to search only.\n"
    b"!graft/\n"
    b"graft/.cache/\n"
    b"graft/.graph/\n"
)

_TOOLING_REGULAR_FILES = frozenset({
    "data/command-durations.jsonl",
    "data/command-durations.jsonl.lock",
    "state/.omp-live-model",
    "state/.omp-turnend-extension-loaded",
    "state/.omp-watch-extension-loaded",
    "state/guard-events.jsonl",
})

_OPEN_ONE_LEVEL_DIRS = frozenset({
    ".claude",
    ".opencode",
    ".claude/worktrees",
    ".opencode/plugins",
    ".tac",
    "data",
    "state",
    "state/extensions",
})


@dataclasses.dataclass
class HygieneAudit:
    """Result of classifying ignored entries in a Task Copy."""

    verdict: str  # "ok" | "keep"
    reason: str = ""
    preserve: list[str] = dataclasses.field(default_factory=list)


@dataclasses.dataclass
class GitProofResult:
    """Result of unified clean-tree, own-stash, and LandedWorkProof verification."""

    verdict: str  # "ok" | "keep" | "transient"
    reason: str = ""
    pr_head_sha: str = ""
    default_branch: str = ""


def is_scratch_basename(name: str) -> bool:
    return name in _SCRATCH_BASENAMES or name.endswith(".tsbuildinfo")


def is_graft_generated(copy_root: Path, rel_entry: str) -> bool:
    """Return True when rel_entry matches Graft's exact .ignore file or git-free graft/ tree."""
    if rel_entry == ".ignore":
        target = copy_root / ".ignore"
        if not target.is_file() or target.is_symlink():
            return False
        try:
            return read_regular_bytes(target) == _GRAFT_IGNORE_EXPECTED
        except SafeIOError:
            return False
    if rel_entry == "graft":
        gdir = copy_root / "graft"
        if not gdir.is_dir() or gdir.is_symlink():
            return False
        for _root, dirs, files in os.walk(gdir):
            if ".git" in dirs or ".git" in files:
                return False
        return True
    return False


def is_tooling_scratch_path(copy_root: Path, rel_path: str) -> bool:
    """Match exact Firstmate runtime telemetry files and omp-primary-watch directory tree."""
    if rel_path in _TOOLING_REGULAR_FILES:
        target = copy_root / rel_path
        return target.is_file() and not target.is_symlink()
    omp_watch = copy_root / "state/extensions/omp-primary-watch"
    if rel_path == "state/extensions/omp-primary-watch":
        return omp_watch.is_dir() and not omp_watch.is_symlink()
    if rel_path.startswith("state/extensions/omp-primary-watch/"):
        return omp_watch.is_dir() and not omp_watch.is_symlink()
    return False


def check_commit_intent_spent(
    path: str | Path,
    task_branch: str = "",
    *,
    now_utc: datetime.datetime | None = None,
) -> tuple[bool, str]:
    """Verify whether a CommitIntent file is valid and either expired or bound to task_branch."""
    if tuple(sys.version_info[:2]) < (3, 11):
        return False, "the prune's python3 is older than 3.11, so it does not judge the expiry"
    try:
        raw = read_regular_bytes(path)
        doc = json.loads(raw.decode("utf-8"))
        if not isinstance(doc, dict) or doc.get("artifacttype") != "CommitIntent":
            return False, ""
        for key in ("schemaversion", "branch", "head_sha"):
            val = doc.get(key)
            if not isinstance(val, str) or not val.strip():
                return False, ""
        for key in ("owned_paths", "validators"):
            val = doc.get(key)
            if not isinstance(val, list) or not val or not all(isinstance(x, str) and x.strip() for x in val):
                return False, ""
        for item in doc["owned_paths"]:
            rel = item.strip()
            if rel.startswith("./"):
                rel = rel[2:]
            pure = PurePosixPath(rel)
            if pure.is_absolute() or ".." in pure.parts or pure.as_posix() in ("", "."):
                return False, ""
        stamp = doc.get("expires_at_iso")
        if not isinstance(stamp, str) or not stamp.strip():
            return False, ""
        expires = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        if expires.tzinfo is None:
            return False, ""
        ref_now = now_utc or datetime.datetime.now(datetime.timezone.utc)
        if expires.astimezone(datetime.timezone.utc) <= ref_now:
            return True, ""
        if task_branch and doc["branch"] == task_branch:
            return True, ""
        return False, ""
    except (SafeIOError, ValueError, KeyError, TypeError, OSError):
        return False, ""


def _classify_ignored_entry(
    copy_root: Path,
    rel: str,
    preserve: list[str],
    *,
    task_branch: str,
    from_opened: bool = False,
) -> tuple[bool, str]:
    full = copy_root / rel
    if os.path.islink(str(full)) or is_graft_generated(copy_root, rel):
        return True, ""

    if rel in (".claude/bug-evidence", ".claude/channel-outbox") or rel.startswith(
        (".claude/bug-evidence/", ".claude/channel-outbox/")
    ):
        top = ".claude/" + rel[len(".claude/") :].split("/", 1)[0]
        if top not in preserve:
            preserve.append(top)
        return True, ""

    if rel in _OPEN_ONE_LEVEL_DIRS and full.is_dir() and not os.path.islink(str(full)):
        try:
            children = sorted(os.listdir(full))
        except OSError:
            return False, f"cannot list {rel} in {copy_root}"
        child_opened = rel in ("data", "state", "state/extensions")
        for child in children:
            ok, reason = _classify_ignored_entry(
                copy_root,
                f"{rel}/{child}",
                preserve,
                task_branch=task_branch,
                from_opened=child_opened,
            )
            if not ok:
                return False, reason
        return True, ""

    if rel in (".tac/tmp", ".tac/uv-cache") or rel.startswith((".tac/tmp/", ".tac/uv-cache/")):
        return True, ""
    if rel == "scripts/hooks/_conformance_manifest.json":
        return True, ""
    if rel in (".claude/settings.local.json", ".opencode/plugins/fm-busy-state.js"):
        return True, ""
    if rel == ".claude/commit-intent.json":
        spent, why = check_commit_intent_spent(full, task_branch)
        if spent:
            return True, ""
        if why:
            return False, f"{copy_root} holds {rel} and {why}"
        return False, f"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}"
    if rel.startswith(".claude/worktrees/") and "/" not in rel[len(".claude/worktrees/") :]:
        if os.path.lexists(str(full / ".git")):
            return True, ""
    if rel.startswith(("data/", "state/")):
        if is_tooling_scratch_path(copy_root, rel):
            return True, ""
        if from_opened:
            return False, f"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}"

    name = rel.rsplit("/", 1)[-1]
    if is_scratch_basename(name):
        return True, ""
    return False, f"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}"


def audit_copy_hygiene(copy_path: str | Path, *, task_branch: str = "") -> HygieneAudit:
    """Classify every gitignored entry in copy_path under the unified fail-closed CopyHygiene policy."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    proc = subprocess.run(
        ["git", "-C", str(copy_root), "ls-files", "-o", "-i", "--exclude-standard", "--directory", "-z"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return HygieneAudit(verdict="keep", reason=f"cannot list ignored files in {copy_root}")
    raw_items = [item.decode("utf-8", "surrogateescape").rstrip("/") for item in proc.stdout.split(b"\x00") if item]
    preserve: list[str] = []
    for rel in raw_items:
        if not rel:
            continue
        ok, reason = _classify_ignored_entry(copy_root, rel, preserve, task_branch=task_branch)
        if not ok:
            return HygieneAudit(verdict="keep", reason=reason)
    return HygieneAudit(verdict="ok", preserve=preserve)


def archive_preserved_entries(copy_path: str | Path, preserve_entries: list[str], dest_dir: str | Path) -> tuple[bool, str]:
    """Copy preserve-list paths into dest_dir with SHA256SUMS and verify every copied regular file."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    dest = Path(dest_dir)
    sums_lines: list[tuple[str, str]] = []
    try:
        for rel in preserve_entries:
            src = copy_root / rel
            dst = dest / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            if src.is_dir() and not src.is_symlink():
                shutil.copytree(src, dst, symlinks=True, dirs_exist_ok=True)
                files: list[str] = []
                for root_s, _dirs, fnames in os.walk(src, followlinks=False):
                    for fn in fnames:
                        cand = Path(root_s) / fn
                        if cand.is_file() and not cand.is_symlink():
                            files.append(cand.relative_to(copy_root).as_posix())
                for rel_file in sorted(files):
                    digest = hashlib.sha256((copy_root / rel_file).read_bytes()).hexdigest()
                    sums_lines.append((digest, rel_file))
            elif src.is_file() and not src.is_symlink():
                shutil.copy2(src, dst)
                digest = hashlib.sha256(src.read_bytes()).hexdigest()
                sums_lines.append((digest, rel))
        if sums_lines:
            dest.mkdir(parents=True, exist_ok=True)
            sums_path = dest / "SHA256SUMS"
            with open(sums_path, "a", encoding="utf-8") as fh:
                for digest, rel_file in sums_lines:
                    fh.write(f"{digest}  {rel_file}\n")
            for line in sums_path.read_text(encoding="utf-8").splitlines():
                if not line.strip():
                    continue
                expected, rel_file = line.split("  ", 1)
                actual = hashlib.sha256((dest / rel_file).read_bytes()).hexdigest()
                if actual != expected:
                    return False, f"checksum mismatch for preserved record {rel_file}"
    except OSError as exc:
        return False, str(exc)
    return True, ""


def find_nested_copies(copy_path: str | Path) -> tuple[str, str, list[str]]:
    """Find every nested directory holding .git below copy_path except tracked gitlink submodules."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    ls_proc = subprocess.run(
        ["git", "-C", str(copy_root), "ls-files", "-s"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if ls_proc.returncode != 0:
        return "keep", f"cannot list the tracked files of {copy_root}", []
    gitlinks: set[str] = set()
    for line in ls_proc.stdout.splitlines():
        if line.startswith("160000 ") and "\t" in line:
            gitlinks.add(line.split("\t", 1)[1])

    nested: list[str] = []
    walk_errors: list[OSError] = []

    def _on_error(err: OSError) -> None:
        walk_errors.append(err)

    for root_s, dirs, files in os.walk(copy_root, topdown=True, onerror=_on_error, followlinks=False):
        cur = Path(root_s)
        if cur == copy_root:
            if ".git" in dirs:
                dirs.remove(".git")
            continue
        has_git = ".git" in dirs or ".git" in files
        if has_git:
            if ".git" in dirs:
                dirs.remove(".git")
            rel = cur.relative_to(copy_root).as_posix()
            if rel not in gitlinks:
                nested.append(str(cur))
                sub_ls = subprocess.run(
                    ["git", "-C", str(cur), "ls-files", "-s"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if sub_ls.returncode == 0:
                    for sline in sub_ls.stdout.splitlines():
                        if sline.startswith("160000 ") and "\t" in sline:
                            gitlinks.add(f"{rel}/{sline.split(chr(9), 1)[1]}")
    if walk_errors:
        return "keep", f"cannot search {copy_root} for nested copies", []
    return "ok", "", nested


def count_own_stashes(copy_root: Path, scope: str = "all") -> int | None:
    """Count stashes belonging to copy_root (all entries for clones; matching/unbranched entries for linked slots)."""
    sym = subprocess.run(
        ["git", "-C", str(copy_root), "symbolic-ref", "-q", "--short", "HEAD"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    branch = sym.stdout.strip() if sym.returncode == 0 else ""
    st = subprocess.run(
        ["git", "-C", str(copy_root), "stash", "list", "--format=%gs"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode != 0:
        return None
    count = 0
    for subj in st.stdout.splitlines():
        if not subj:
            continue
        if scope == "all":
            count += 1
            continue
        name = ""
        if subj.startswith("WIP on "):
            name = subj[len("WIP on ") :].split(":", 1)[0]
        elif subj.startswith("On "):
            name = subj[len("On ") :].split(":", 1)[0]
        if not branch or not name or name == "(no branch)" or name == branch:
            count += 1
    return count


def resolve_default_ref_and_tree(
    worktree: Path,
    project: Path | None = None,
    default_branch: str = "",
    *,
    fetch: bool = True,
    fetch_timeout_s: int = 120,
) -> tuple[str, str, str, str, tuple[str, ...]]:
    """Resolve (status, reason, default_commit, default_tree, merge_driver_keys) for LandedWorkProof."""
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    has_origin = (
        subprocess.run(
            ["git", "-C", str(worktree), "remote", "get-url", "origin"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )
    name = default_branch.strip()
    if not name and has_origin and fetch:
        try:
            ls_rem = subprocess.run(
                ["git", "-C", str(worktree), "ls-remote", "--symref", "origin", "HEAD"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                env=env,
                timeout=fetch_timeout_s,
                check=False,
            )
        except subprocess.TimeoutExpired:
            return "transient", "origin's default branch could not be read and fetched", "", "", ()
        first = ls_rem.stdout.splitlines()[0] if ls_rem.returncode == 0 and ls_rem.stdout.splitlines() else ""
        if first.startswith("ref: refs/heads/") and first.endswith("\tHEAD"):
            name = first[len("ref: refs/heads/") : -len("\tHEAD")]
        else:
            return "transient", "origin's default branch could not be read and fetched", "", "", ()

    if not name:
        probe_repo = project if (project and project.is_dir()) else worktree
        sym = subprocess.run(
            ["git", "-C", str(probe_repo), "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if sym.returncode == 0 and sym.stdout.strip().startswith("origin/"):
            name = sym.stdout.strip()[len("origin/") :]
        else:
            for cand in ("main", "master"):
                chk = subprocess.run(
                    ["git", "-C", str(probe_repo), "show-ref", "--verify", "--quiet", f"refs/heads/{cand}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    check=False,
                )
                if chk.returncode == 0:
                    name = cand
                    break
                chk_rem = subprocess.run(
                    ["git", "-C", str(probe_repo), "show-ref", "--verify", "--quiet", f"refs/remotes/origin/{cand}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    check=False,
                )
                if chk_rem.returncode == 0:
                    name = cand
                    break
    if not name:
        return "keep", "the content check could not compare with the default branch", "", "", ()

    if has_origin:
        if fetch:
            try:
                ft = subprocess.run(
                    ["git", "-C", str(worktree), "fetch", "--quiet", "origin", f"+refs/heads/{name}:refs/remotes/origin/{name}"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    env=env,
                    timeout=fetch_timeout_s,
                    check=False,
                )
            except subprocess.TimeoutExpired:
                return "transient", f"origin/{name} could not be fetched", "", "", ()
            if ft.returncode != 0:
                return "transient", "origin's default branch could not be read and fetched", "", "", ()
        ref = f"refs/remotes/origin/{name}"
    else:
        ref = f"refs/heads/{name}"

    rev = subprocess.run(
        ["git", "-C", str(worktree), "rev-parse", f"{ref}^{{commit}}", f"{ref}^{{tree}}"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    lines = [ln.strip() for ln in rev.stdout.splitlines() if ln.strip()]
    if rev.returncode != 0 or len(lines) < 2:
        return "keep", "the content check could not compare with the default branch", "", "", ()

    drv = subprocess.run(
        ["git", "-C", str(worktree), "config", "--name-only", "--get-regexp", r"^merge\..*\.driver$"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if drv.returncode not in (0, 1):
        return "keep", "the content check could not compare with the default branch", "", "", ()
    drivers: list[str] = []
    for k in drv.stdout.splitlines():
        ks = k.strip()
        if not ks:
            continue
        if "=" in ks:
            return "keep", "the content check could not compare with the default branch", "", "", ()
        drivers.append(ks)
    return "ok", name, lines[0], lines[1], tuple(drivers)


def content_in_resolved_tree(
    worktree: Path,
    default_commit: str,
    default_tree: str,
    drivers: tuple[str, ...],
    head_ref: str,
) -> bool:
    """True when merging head_ref into default_commit with custom drivers disabled produces default_tree."""
    if subprocess.run(
        ["git", "-C", str(worktree), "merge-base", "--is-ancestor", head_ref, default_commit],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
    ).returncode == 0:
        return True
    opts = ["-c", "merge.renormalize=false", "-c", "merge.union.driver=false"]
    for drv in drivers:
        opts.extend(["-c", f"{drv}=false"])
    mt = subprocess.run(
        ["git", "-C", str(worktree), *opts, "merge-tree", "--write-tree", default_commit, head_ref],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if mt.returncode != 0 or not mt.stdout.splitlines():
        return False
    return mt.stdout.splitlines()[0].strip() == default_tree


def prove_copy_git(
    copy_path: str | Path,
    *,
    pr_number: str = "",
    cached_pr_head: str = "",
    cached_default_branch: str = "",
    fetch: bool = True,
    scope: str = "all",
    nested_copies: list[str] | tuple[str, ...] = (),
    preserved_shas: set[str] | frozenset[str] = frozenset(),
    fetch_timeout_s: int = 120,
) -> GitProofResult:
    """Prove copy_path is a clean git root with 0 own stashes and every in-scope commit landed."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    top = subprocess.run(
        ["git", "-C", str(copy_root), "rev-parse", "--show-toplevel"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if top.returncode != 0 or not top.stdout.strip() or os.path.realpath(top.stdout.strip()) != str(copy_root):
        return GitProofResult(verdict="keep", reason=f"{copy_root} is not a git work tree root")

    st = subprocess.run(
        ["git", "-C", str(copy_root), "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode != 0:
        return GitProofResult(verdict="transient", reason=f"git status failed in {copy_root}")
    ignored_nested_lines: set[str] = set()
    prefix = str(copy_root) + "/"
    for npath in nested_copies:
        nreal = os.path.realpath(npath)
        if nreal.startswith(prefix):
            rel_n = nreal[len(prefix) :]
            ignored_nested_lines.add(f"?? {rel_n}/")
    dirty = [ln for ln in st.stdout.splitlines() if ln and ln not in ignored_nested_lines]
    if dirty:
        return GitProofResult(
            verdict="keep",
            reason=f"{copy_root} has changed or untracked files ({len(dirty)} entries, first: {dirty[0]})",
        )

    stashes = count_own_stashes(copy_root, scope)
    if stashes is None:
        return GitProofResult(verdict="transient", reason=f"git stash list failed in {copy_root}")
    if stashes != 0:
        return GitProofResult(verdict="keep", reason=f"{copy_root} holds {stashes} stash entries of its own work")

    pr_sha = cached_pr_head if not fetch else ""
    if fetch and pr_number:
        env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
        try:
            fp = subprocess.run(
                ["git", "-C", str(copy_root), "fetch", "-q", "origin", f"refs/pull/{pr_number}/head"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                env=env,
                timeout=fetch_timeout_s,
                check=False,
            )
            if fp.returncode == 0:
                fh = subprocess.run(
                    ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", "FETCH_HEAD"],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if fh.returncode == 0:
                    pr_sha = fh.stdout.strip()
        except subprocess.TimeoutExpired:
            pr_sha = ""

    with_head = True
    if not pr_number:
        sym = subprocess.run(
            ["git", "-C", str(copy_root), "symbolic-ref", "-q", "HEAD"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if sym.returncode == 0 and sym.stdout.strip():
            headref = sym.stdout.strip()
            if subprocess.run(
                ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", headref],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            ).returncode != 0:
                with_head = False

    tips: list[tuple[str, str]] = []
    if with_head:
        hd = subprocess.run(
            ["git", "-C", str(copy_root), "rev-parse", "-q", "--verify", "HEAD^{commit}"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if hd.returncode != 0 or not hd.stdout.strip():
            return GitProofResult(verdict="keep", reason=f"cannot read the HEAD of {copy_root}", pr_head_sha=pr_sha)
        tips.append((hd.stdout.strip(), "HEAD"))

    if scope == "all":
        refs = subprocess.run(
            ["git", "-C", str(copy_root), "for-each-ref", "--format=%(objectname) %(refname:short)", "refs/heads/"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if refs.returncode != 0:
            return GitProofResult(verdict="keep", reason=f"cannot list the branches of {copy_root}", pr_head_sha=pr_sha)
        for line in refs.stdout.splitlines():
            parts = line.split(" ", 1)
            if len(parts) == 2 and parts[0]:
                tips.append((parts[0], f"branch {parts[1]}"))

    proved: set[str] = set()
    resolved = False
    def_branch = cached_default_branch
    def_commit = ""
    def_tree = ""
    drivers: tuple[str, ...] = ()

    for tip, what in tips:
        if tip in proved or tip in preserved_shas:
            proved.add(tip)
            continue
        if pr_sha and subprocess.run(
            ["git", "-C", str(copy_root), "merge-base", "--is-ancestor", tip, pr_sha],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        ).returncode == 0:
            proved.add(tip)
            continue
        if not resolved:
            if subprocess.run(
                ["git", "-C", str(copy_root), "remote", "get-url", "origin"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            ).returncode != 0:
                return GitProofResult(
                    verdict="keep",
                    reason=f"cannot compare {copy_root} with its default branch: it has no origin",
                    pr_head_sha=pr_sha,
                )
            if not fetch and not def_branch:
                return GitProofResult(
                    verdict="keep",
                    reason=f"cannot compare {copy_root} with its default branch: origin's default branch was not cached",
                    pr_head_sha=pr_sha,
                )
            status, info, def_commit, def_tree, drivers = resolve_default_ref_and_tree(
                copy_root,
                default_branch=def_branch,
                fetch=fetch,
                fetch_timeout_s=fetch_timeout_s,
            )
            if status != "ok":
                reason = (
                    f"cannot compare {copy_root} with its default branch: origin's default branch could not be read and fetched"
                    if status == "transient"
                    else f"cannot compare {copy_root} with its default branch: {info}"
                )
                return GitProofResult(verdict=status, reason=reason, pr_head_sha=pr_sha)
            def_branch = info
            resolved = True
        if content_in_resolved_tree(copy_root, def_commit, def_tree, drivers, tip):
            proved.add(tip)
            continue
        if pr_number:
            msg = (
                f"{copy_root} has commits that are not in the merged pull request: "
                f"its {what} {tip[:12]} is not in the pull request's head and the default branch does not carry its content"
            )
        else:
            msg = (
                f"{copy_root} has commits that are not landed: "
                f"its {what} {tip[:12]} is in no merged pull request and the default branch does not carry its content"
            )
        return GitProofResult(verdict="keep", reason=msg, pr_head_sha=pr_sha, default_branch=def_branch)

    return GitProofResult(verdict="ok", pr_head_sha=pr_sha, default_branch=def_branch)
