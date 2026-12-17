"""Unified CopyHygiene and LandedWorkProof implementation for WorkspaceCustody."""

from __future__ import annotations

import dataclasses
import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import subprocess
import sys
import uuid

from fm_core.safe_io import SafeIOError, read_regular_bytes
from fm_workspace_custody_git_proof import (
    GitProofResult,
    content_in_resolved_tree,
    count_own_stashes,
    prove_copy_git as _prove_copy_git,
    resolve_default_ref_and_tree,
)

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
    if os.path.islink(str(full)):
        # The one disposable scratch symlink is the CommitIntent path; every
        # other symlink under .claude, .opencode, data, state, or anywhere else
        # is unproven custody and keeps the copy. It is never copied or skipped.
        if rel == ".claude/commit-intent.json":
            return True, ""
        return False, f"{copy_root} holds a symlink that is neither scratch nor on the preserve list: {rel}"
    if is_graft_generated(copy_root, rel):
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
        if full.is_dir():
            return False, f"{copy_root} holds a directory at regular-file scratch path: {rel}"
        return True, ""
    if rel in (".claude/settings.local.json", ".opencode/plugins/fm-busy-state.js"):
        if full.is_dir():
            return False, f"{copy_root} holds a directory at regular-file scratch path: {rel}"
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
            if full.is_dir():
                bad_sub = _first_symlink_or_err_under(full, copy_root)
                if bad_sub is not None:
                    return False, bad_sub
            return True, ""
        if from_opened:
            return False, f"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}"

    name = rel.rsplit("/", 1)[-1]
    if is_scratch_basename(name):
        if rel.startswith((".claude/", ".opencode/", "data/", "state/")) and full.is_dir():
            bad_sub = _first_symlink_or_err_under(full, copy_root)
            if bad_sub is not None:
                return False, bad_sub
        return True, ""
    return False, f"{copy_root} holds an ignored file that is neither scratch nor on the preserve list: {rel}"


def _first_symlink_or_err_under(directory: Path, copy_root: Path) -> str | None:
    walk_err: list[OSError] = []
    for root_s, dirs, files in os.walk(directory, topdown=True, onerror=walk_err.append, followlinks=False):
        root_p = Path(root_s)
        for entry_name in sorted([*dirs, *files]):
            cand = root_p / entry_name
            if os.path.islink(str(cand)):
                rel_cand = cand.relative_to(copy_root).as_posix()
                return f"{copy_root} holds a symlink that is neither scratch nor on the preserve list: {rel_cand}"
    if walk_err:
        return f"cannot list {directory.relative_to(copy_root).as_posix()} in {copy_root}"
    return None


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


def _lstat_nofollow(path: Path) -> os.stat_result:
    return os.lstat(str(path))


def _read_regular_nofollow(path: Path) -> bytes:
    """Read a regular non-symlink file through O_NOFOLLOW | O_NONBLOCK and fstat S_ISREG."""
    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(path), flags)
    except OSError as exc:
        raise SafeIOError("open_failed", f"cannot open preserved source {path}: {exc}") from exc
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise SafeIOError("not_regular_file", f"preserved source {path} is not a regular file")
        chunks: list[bytes] = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


_OS_ROOT_SYMLINKS = frozenset({Path("/tmp"), Path("/var"), Path("/etc")})


def _assert_no_symlink_ancestors(existing_dir: Path) -> None:
    """Reject any symlink at existing_dir or any of its ancestors (except OS root links)."""
    anc = Path(os.path.abspath(str(existing_dir)))
    while True:
        if anc not in _OS_ROOT_SYMLINKS:
            st = _lstat_nofollow(anc)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
                raise SafeIOError(
                    "non_regular_dest_dir",
                    f"refusing to write preserved data through a symlink or non-directory {anc}",
                )
        if anc.parent == anc:
            break
        anc = anc.parent


def _mkdirs_nofollow(path: Path) -> None:
    """Create path and missing parents without writing through any symlinked ancestor or component."""
    missing: list[Path] = []
    cur = Path(os.path.abspath(str(path)))
    while not os.path.lexists(str(cur)):
        missing.append(cur)
        cur = cur.parent
    _assert_no_symlink_ancestors(cur)
    for directory in reversed(missing):
        os.mkdir(str(directory), 0o700)


def _write_regular_nofollow(dst: Path, data: bytes, expected_sha256: str) -> None:
    """Write data to dst via an O_NOFOLLOW temp file, re-read it, and compare SHA-256."""
    _mkdirs_nofollow(dst.parent)
    tmp = dst.parent / f".{dst.name}.tmp.{os.getpid()}.{uuid.uuid4().hex[:10]}"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(tmp), flags, 0o600)
    try:
        view = memoryview(data)
        written = 0
        while written < len(data):
            written += os.write(fd, view[written:])
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        try:
            os.unlink(str(tmp))
        except OSError:
            pass
        raise
    os.close(fd)
    if os.path.lexists(str(dst)):
        st = _lstat_nofollow(dst)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            os.unlink(str(tmp))
            raise SafeIOError(
                "non_regular_dest_refused",
                f"refusing to replace a non-regular preserved destination {dst}",
            )
    os.replace(str(tmp), str(dst))
    verify_flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(dst), verify_flags)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise SafeIOError("not_regular_file", f"preserved destination {dst} is not a regular file")
        chunks: list[bytes] = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
    finally:
        os.close(fd)
    if hashlib.sha256(b"".join(chunks)).hexdigest() != expected_sha256:
        raise SafeIOError("checksum_mismatch", f"checksum mismatch for preserved record {dst}")


def _archive_dir(src_dir: Path, dst_dir: Path, copy_root: Path, sums: list[tuple[str, str]]) -> None:
    """Recursively copy src_dir into dst_dir without following any symlink."""
    with os.scandir(str(src_dir)) as entries:
        ordered = sorted(entries, key=lambda entry: entry.name)
    for entry in ordered:
        src = Path(entry.path)
        dst = dst_dir / entry.name
        st = _lstat_nofollow(src)
        if stat.S_ISLNK(st.st_mode):
            raise SafeIOError("symlink_in_preserved_dir", f"preserved directory {src_dir} contains a symlink")
        if stat.S_ISDIR(st.st_mode):
            _mkdirs_nofollow(dst)
            _archive_dir(src, dst, copy_root, sums)
            continue
        if not stat.S_ISREG(st.st_mode):
            raise SafeIOError("non_regular_in_preserved_dir", f"preserved directory {src_dir} contains a non-regular file")
        data = _read_regular_nofollow(src)
        digest = hashlib.sha256(data).hexdigest()
        _write_regular_nofollow(dst, data, digest)
        sums.append((digest, src.relative_to(copy_root).as_posix()))


def _verify_no_symlink_components(root: Path, rel: str) -> None:
    """Reject a preserved entry whose own path or any parent below root is a symlink."""
    cur = root
    for part in PurePosixPath(rel).parts:
        cur = cur / part
        if os.path.islink(str(cur)):
            raise SafeIOError("symlink_in_preserved_path", f"preserved path {cur} is or crosses a symlink")


def archive_preserved_entries(copy_path: str | Path, preserve_entries: list[str], dest_dir: str | Path) -> tuple[bool, str]:
    """Copy preserve-list paths into dest_dir with SHA256SUMS and verify every copied regular file."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    dest = Path(os.path.abspath(str(dest_dir)))
    sums_lines: list[tuple[str, str]] = []
    try:
        if os.path.lexists(str(dest)):
            _assert_no_symlink_ancestors(dest)
        for rel in preserve_entries:
            _verify_no_symlink_components(copy_root, rel)
            src = copy_root / rel
            dst = dest / rel
            if not os.path.lexists(str(src)):
                return False, f"preserved entry {rel} does not exist in {copy_root}"
            st = _lstat_nofollow(src)
            if stat.S_ISLNK(st.st_mode):
                return False, f"preserved entry {rel} is a symlink"
            if stat.S_ISDIR(st.st_mode):
                _mkdirs_nofollow(dst)
                _archive_dir(src, dst, copy_root, sums_lines)
            elif stat.S_ISREG(st.st_mode):
                data = _read_regular_nofollow(src)
                digest = hashlib.sha256(data).hexdigest()
                _write_regular_nofollow(dst, data, digest)
                sums_lines.append((digest, rel))
            else:
                return False, f"preserved entry {rel} is not a regular file or directory"
        if sums_lines:
            sums_path = dest / "SHA256SUMS"
            merged: dict[str, str] = {}
            if os.path.lexists(str(sums_path)):
                for line in _read_regular_nofollow(sums_path).decode("utf-8").splitlines():
                    if "  " in line:
                        digest, rel_file = line.split("  ", 1)
                        merged[rel_file] = digest
            for digest, rel_file in sums_lines:
                merged[rel_file] = digest
            payload = "".join(
                f"{merged[rel_file]}  {rel_file}\n" for rel_file in sorted(merged)
            ).encode("utf-8")
            _write_regular_nofollow(sums_path, payload, hashlib.sha256(payload).hexdigest())
    except (OSError, SafeIOError) as exc:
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
        failed = getattr(walk_errors[0], "filename", "") or str(copy_root)
        return "keep", f"cannot search {failed} for nested copies", []
    if any("\n" in p or "\r" in p for p in nested):
        return "keep", f"nested copy path in {copy_root} contains a control newline", []
    return "ok", "", nested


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
    return _prove_copy_git(
        copy_path,
        pr_number=pr_number,
        cached_pr_head=cached_pr_head,
        cached_default_branch=cached_default_branch,
        fetch=fetch,
        scope=scope,
        nested_copies=nested_copies,
        preserved_shas=preserved_shas,
        fetch_timeout_s=fetch_timeout_s,
    )
