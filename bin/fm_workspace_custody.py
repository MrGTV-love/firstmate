#!/usr/bin/env python3
"""Cross-platform WorkspaceCustody deep module for isolated per-attempt Git worktrees."""

from __future__ import annotations

import argparse
from collections import deque
import dataclasses
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import threading
import time
from typing import Any
import uuid

_SELF_DIR = str(Path(__file__).resolve().parent)
if _SELF_DIR not in sys.path:
    sys.path.insert(0, _SELF_DIR)

from fm_workspace_custody_cli import check_task_supervision_state, cli_main, verify_pr_merge_authenticated  # noqa: E402
from fm_workspace_custody_fs import (  # noqa: E402
    PATH_LOOKUP_LIMITS, DarwinAPFSAdapter, MountSnapshot, WSL2Ext4Adapter, WorkspaceRefusedError,
    fsync_dir, is_pid_alive, is_strict_int, is_workspace_process_quiescent, mkdir_p_dirfd,
    open_dir_nofollow, open_parent_dirfd, read_regular_nofollow, rewrite_slot_bin_shebangs, run_git,
    singleflight_call, strict_json_loads, validate_seed_relocatability, verify_mount_cached,
    write_atomic_dirfd, write_atomic_path,
)
from fm_workspace_custody_ops import (  # noqa: E402
    CustodyConfig, LeaseReceipt, SeedBuilder, advance_origin_default_monotonic,
    allocate_slot_resources, branch_ref_exists, build_default_seed, check_git_custody_safety,
    collect_workspace_snapshot, finish_reclaimed_cleanup, hold_commits_before_removal,
    is_landed_in_origin_main, no_local_main_candidates, parse_lease_dict, revalidate_dir_tree,
    rollback_bare_cache, rollback_worktree_registration, write_info_exclude, write_slot_env_file,
)

__all__ = ["CustodyConfig", "DarwinAPFSAdapter", "LeaseReceipt", "SeedBuilder", "WSL2Ext4Adapter", "WorkspaceCustody", "WorkspaceRefusedError", "_resolve_path_for_mount_check", "main"]
_CLI_SUBCOMMANDS = frozenset({
    "resolve-provider", "resolve-root", "acquire", "set-runtime", "verify-slot",
    "abort-release", "precheck", "mark-merged", "reclaim", "sweep", "instant-eligible",
    "release-port-reservation", "audit-hygiene", "preserve-entries", "check-commit-intent",
    "find-nested", "prove-git", "content-in-default", "remove-unignored-nested",
    "pane-pid", "pane-tree", "pane-agent-gone", "prove-pane-idle", "prove-unused",
    "end-pane-shell",
})
_FAST_FM_BRANCH_RE = re.compile(r"^fm/[A-Za-z0-9][A-Za-z0-9_-]*$")


def _resolve_path_for_mount_check(target_path: str | Path, *, platform_override: str | None = None) -> tuple[str, str]:
    """Resolve '..', '.', and symlinks left-to-right (POSIX path_lookupat order) before mount check."""
    raw = str(target_path)
    if not raw or not raw.strip():
        raise WorkspaceRefusedError("unresolvable_path", "target path is empty")
    slash_norm = raw.replace("\\", "/")
    if slash_norm.lower().startswith(("//wsl$/", "//wsl.localhost/")) or slash_norm.lower() in ("//wsl$", "//wsl.localhost"):
        return slash_norm, slash_norm
    plat = platform_override or sys.platform
    queue = deque(p for p in slash_norm.split("/") if p and p != ".")
    stack: list[str] = [] if slash_norm.startswith("/") else [p for p in os.path.realpath(os.getcwd()).replace("\\", "/").split("/") if p]
    hops = 0
    while queue:
        comp = queue.popleft()
        if comp in (".", ".."):
            if comp == ".." and stack:
                stack.pop()
            continue
        stack.append(comp)
        cand = "/" + "/".join(stack)
        try:
            st = os.lstat(cand)
        except FileNotFoundError:
            continue
        except (NotADirectoryError, OSError) as exc:
            if isinstance(exc, OSError) and exc.errno == errno.ELOOP:
                raise WorkspaceRefusedError("symlink_loop", f"symlink loop resolving {raw!r}") from exc
            raise WorkspaceRefusedError("unresolvable_path", f"cannot inspect {cand!r}: {exc}") from exc
        if stat.S_ISLNK(st.st_mode):
            try:
                lt = os.readlink(cand).replace("\\", "/")
            except OSError as exc:
                raise WorkspaceRefusedError("unresolvable_path", f"cannot readlink {cand!r}: {exc}") from exc
            if sys.platform == "darwin" and plat == "linux" and cand == "/home" and "System/Volumes/Data" in lt:
                continue
            hops += 1
            if hops > PATH_LOOKUP_LIMITS["symlink_hops"]:
                raise WorkspaceRefusedError("symlink_loop", f"symlink loop resolving {raw!r}")
            if lt.lower().startswith(("//wsl$/", "//wsl.localhost/")) or lt.lower() in ("//wsl$", "//wsl.localhost"):
                return slash_norm, lt
            stack.clear() if lt.startswith("/") else stack.pop()
            for tp in reversed([p for p in lt.split("/") if p]):
                queue.appendleft(tp)
    return slash_norm, "/" + "/".join(stack)


class WorkspaceCustody:
    """Deep module owning bare object caching, OS mount checks, seed relocation, and 5-mode crash custody."""

    def __init__(self, root_dir: Path, upstream_url: str, repo_id: str = "vernant", config: CustodyConfig | None = None) -> None:
        self.root_dir, self.upstream_url, self.repo_id = Path(root_dir), upstream_url, repo_id
        self.config = config or CustodyConfig()
        self.bare_dir = self.root_dir / "repos" / f"{repo_id}.git"
        self.workspaces_dir = self.root_dir / "workspaces" / repo_id
        self.seeds_dir = self.root_dir / "seeds" / repo_id
        self.leases_dir = self.root_dir / "leases" / repo_id
        self.bundles_dir = self.root_dir / "quarantine-bundles" / repo_id
        self._mu, self._cache_lock, self._origin_lock = threading.RLock(), threading.Lock(), threading.Lock()
        self._head_cond = threading.Condition()
        self._head_inflight: dict[tuple[str, str], dict[str, Any]] = {}
        self._seed_cache: dict[tuple[str, str], tuple[Path, str]] = {}
        self._fs_cache: dict[tuple[str, str, str | None], MountSnapshot] = {}
        self._seed_locks: dict[str, threading.Lock] = {}
        self._task_locks: dict[str, threading.Lock] = {}

    def _seed_thread_lock(self, key: str) -> threading.Lock:
        with self._mu: return self._seed_locks.setdefault(key, threading.Lock())
    def _task_thread_lock(self, key: str) -> threading.Lock:
        with self._mu: return self._task_locks.setdefault(key, threading.Lock())
    def _now(self) -> int: return self.config.now_epoch if self.config.now_epoch is not None else int(time.time())
    def _verify_filesystem_info(self, target_path: str | Path, *, proc_mounts_text: str | None = None, platform_override: str | None = None) -> MountSnapshot:
        return verify_mount_cached(self._fs_cache, self._mu, target_path, resolve_fn=_resolve_path_for_mount_check, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
    def verify_filesystem(self, target_path: str | Path, *, proc_mounts_text: str | None = None, platform_override: str | None = None) -> tuple[str, str]:
        """Validate target workspace filesystem and return (fs_type, seed_strategy)."""
        snap = self._verify_filesystem_info(target_path, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        return snap.fstype, snap.seed_strategy

    def _enforce_no_local_main(self, bare_path: Path) -> None:
        if not no_local_main_candidates(bare_path, self.config.default_branch): return
        bad = {f"refs/heads/{self.config.default_branch}", "refs/heads/main"}
        refs = run_git(bare_path, "for-each-ref", "--format=%(refname)", "refs/heads/", check=False, no_optional_locks=True)
        for line in refs.stdout.splitlines():
            if line.strip() in bad: raise WorkspaceRefusedError("bare_local_main_forbidden", f"bare cache {bare_path} holds {line.strip()}")

    def ensure_bare_cache(self, *, proc_mounts_text: str | None = None, platform_override: str | None = None) -> None:
        """Initialize or verify bare object cache under dir_fd O_NOFOLLOW custody bounds."""
        mount_info = self._verify_filesystem_info(self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        assert mount_info.mount_dev is not None
        rroot = mount_info.resolved_path
        bname = f"{self.repo_id}.git"
        exact_bare = f"{rroot}/repos/{bname}"
        bare_path = Path(exact_bare)
        subdirs = (f"{rroot}/repos", f"{rroot}/workspaces/{self.repo_id}", f"{rroot}/seeds/{self.repo_id}", f"{rroot}/leases/{self.repo_id}", f"{rroot}/quarantine-bundles/{self.repo_id}")
        init_lock = Path(f"{rroot}/repos/.{self.repo_id}.init.lock")
        if all(Path(d).is_dir() and not Path(d).is_symlink() for d in subdirs) and (bare_path / "HEAD").is_file() and (bare_path / "info" / "exclude").is_file() and init_lock.is_file() and not init_lock.is_symlink():
            try:
                sh_fd = os.open(str(init_lock), os.O_RDONLY | os.O_NOFOLLOW)
            except OSError:
                sh_fd = -1
            if sh_fd >= 0:
                with os.fdopen(sh_fd, "r", encoding="utf-8") as sh_lk:
                    fcntl.flock(sh_lk.fileno(), fcntl.LOCK_SH)
                    try:
                        repos_fd, pre_id = open_parent_dirfd(f"{rroot}/repos", expected_dev=mount_info.mount_dev)
                        try:
                            bst = os.lstat(bname, dir_fd=repos_fd)
                        finally:
                            os.close(repos_fd)
                        if not stat.S_ISLNK(bst.st_mode) and bst.st_dev == mount_info.mount_dev and (bare_path / "HEAD").is_file():
                            revalidate_dir_tree(exact_bare, mount_info=mount_info, pre_parent_id=pre_id, proc_mounts_text=proc_mounts_text, platform_override=platform_override, resolve_fn=_resolve_path_for_mount_check, rollback_fn=lambda: None)
                            self._enforce_no_local_main(bare_path)
                            return
                    except FileNotFoundError:
                        pass
                    finally:
                        fcntl.flock(sh_lk.fileno(), fcntl.LOCK_UN)
        with self._cache_lock:
            for sub in subdirs: mkdir_p_dirfd(sub, expected_dev=mount_info.mount_dev)
            repos_fd, _ = open_parent_dirfd(f"{rroot}/repos", expected_dev=mount_info.mount_dev)
            lock_fd = os.open(f".{self.repo_id}.init.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644, dir_fd=repos_fd)
            os.close(repos_fd)
            with os.fdopen(lock_fd, "a+", encoding="utf-8") as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    repos_fd, pre_id = open_parent_dirfd(f"{rroot}/repos", expected_dev=mount_info.mount_dev)
                    try:
                        try: bst, exists_ok = os.lstat(bname, dir_fd=repos_fd), True
                        except FileNotFoundError: bst, exists_ok = None, False
                        if exists_ok and bst is not None and (stat.S_ISLNK(bst.st_mode) or bst.st_dev != mount_info.mount_dev):
                            raise WorkspaceRefusedError("mount_device_changed", f"bare cache {exact_bare!r} is swapped")
                    finally: os.close(repos_fd)
                    _bare_rb = lambda: rollback_bare_cache(rroot, bname, expected_dev=mount_info.mount_dev or 0, expected_parent_identity=pre_id)
                    if not exists_ok or not (bare_path / "HEAD").is_file():
                        if exists_ok: _bare_rb()
                        run_git(Path(rroot), "init", "--bare", "--quiet", exact_bare)
                        revalidate_dir_tree(exact_bare, mount_info=mount_info, pre_parent_id=pre_id, proc_mounts_text=proc_mounts_text, platform_override=platform_override, resolve_fn=_resolve_path_for_mount_check, rollback_fn=_bare_rb)
                        if self.config.has_origin and self.upstream_url:
                            run_git(bare_path, "remote", "add", "origin", self.upstream_url)
                            run_git(bare_path, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
                        elif self.config.source_repo and self.config.source_repo.is_dir():
                            run_git(bare_path, "config", "fm.sourceRepo", str(self.config.source_repo), check=False)
                    else:
                        revalidate_dir_tree(exact_bare, mount_info=mount_info, pre_parent_id=pre_id, proc_mounts_text=proc_mounts_text, platform_override=platform_override, resolve_fn=_resolve_path_for_mount_check, rollback_fn=lambda: None)
                    self._enforce_no_local_main(bare_path)
                    write_info_exclude(bare_path, mount_info.mount_dev)
                finally: fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def _ensure_seed_for_lock(self, base_sha: str, *, resolved_root: str | None = None) -> tuple[Path, str]:
        bare_path = Path(resolved_root) / "repos" / f"{self.repo_id}.git" if resolved_root else self.bare_dir
        seeds_dir = Path(resolved_root) / "seeds" / self.repo_id if resolved_root else self.seeds_dir
        with self._mu: cached = self._seed_cache.get((str(seeds_dir), base_sha))
        if cached is not None:
            seed_dir, deps_key = cached; sealed = seed_dir / ".sealed"
            if sealed.is_file() and not sealed.is_symlink(): return seed_dir, deps_key
        b1 = run_git(bare_path, "cat-file", "blob", f"{base_sha}:uv.lock", check=False, no_optional_locks=True)
        b2 = run_git(bare_path, "cat-file", "blob", f"{base_sha}:pyproject.toml", check=False, no_optional_locks=True) if b1.returncode != 0 else None
        lock_bytes = b1.stdout.encode("utf-8") if b1.returncode == 0 else (b2.stdout.encode("utf-8") if b2 and b2.returncode == 0 else b"default-lock")
        deps_key = hashlib.sha256(lock_bytes).hexdigest()[:16]
        seed_dir = seeds_dir / deps_key
        sealed = seed_dir / ".sealed"
        if sealed.is_file() and not sealed.is_symlink():
            with self._mu: self._seed_cache[(str(seeds_dir), base_sha)] = (seed_dir, deps_key)
            return seed_dir, deps_key
        with self._seed_thread_lock(deps_key):
            seeds_dir.mkdir(parents=True, exist_ok=True)
            with open(seeds_dir / f".{deps_key}.build.lock", "a+", encoding="utf-8") as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    if sealed.is_file() and not sealed.is_symlink():
                        with self._mu: self._seed_cache[(str(seeds_dir), base_sha)] = (seed_dir, deps_key)
                        return seed_dir, deps_key
                    from fm_workspace_custody_fs import rmtree_dirfd_confined
                    sfd = open_dir_nofollow(str(seeds_dir))
                    try:
                        sdev = os.fstat(sfd).st_dev
                        for e in sorted(os.listdir(sfd)):
                            if e.startswith(f".building-{deps_key}-") or e == deps_key:
                                rmtree_dirfd_confined(sfd, e, expected_dev=sdev, make_writable=True)
                    finally: os.close(sfd)
                    tmp_seed = seeds_dir / f".building-{deps_key}-{os.getpid()}-{threading.get_ident()}"
                    if self.config.seed_builder is not None: self.config.seed_builder(tmp_seed, bare_path, base_sha, deps_key)
                    else: build_default_seed(tmp_seed, deps_key, self.config.python_executable)
                    venv_root = tmp_seed / ".venv"
                    if not (venv_root / "pyvenv.cfg").is_file(): raise WorkspaceRefusedError("seed_incomplete", f"seed {tmp_seed} missing .venv/pyvenv.cfg")
                    validate_seed_relocatability(venv_root)
                    (tmp_seed / ".sealed").write_text(deps_key + "\n", encoding="utf-8")
                    os.replace(str(tmp_seed), str(seed_dir))
                    with self._mu: self._seed_cache[(str(seeds_dir), base_sha)] = (seed_dir, deps_key)
                finally: fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)
        return seed_dir, deps_key

    def _attach_seed(self, seed_dir: Path, slot_path: Path, strategy: str) -> str:
        sealed = seed_dir / ".sealed"
        if not sealed.is_file() or sealed.is_symlink():
            raise WorkspaceRefusedError("unsealed_seed", f"seed {seed_dir} lacks .sealed marker")
        actual = (DarwinAPFSAdapter() if strategy == "apfs_clonefile_cow" else WSL2Ext4Adapter()).attach(seed_dir / ".venv", slot_path / ".venv")
        rewrite_slot_bin_shebangs(slot_path / ".venv")
        return actual

    def _lease_path(self, task_id: str, attempt_gen: int = 1) -> Path:
        return self.leases_dir / f"{task_id}--g{attempt_gen}.json"

    def _task_lease_files(self, task_id: str) -> list[Path]:
        pat, items = re.compile(re.escape(task_id) + r"--g(\d+)"), []
        for p in self.leases_dir.glob(f"{task_id}--g*.json"):
            m = pat.fullmatch(p.stem)
            if m:
                items.append((int(m.group(1)), p))
        return [p for _, p in sorted(items)]

    def _read_lease_file(self, path: Path) -> LeaseReceipt:
        p_fd = open_dir_nofollow(str(path.parent))
        try:
            raw = read_regular_nofollow(p_fd, path.name).decode("utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"cannot read lease {path}: {exc}") from exc
        finally:
            os.close(p_fd)
        try:
            return parse_lease_dict(strict_json_loads(raw))
        except ValueError as exc:
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"invalid JSON in {path}: {exc}") from exc

    def _write_lease(self, receipt: LeaseReceipt) -> None:
        path = self._lease_path(receipt.task_id, receipt.attempt_gen)
        p_fd = open_dir_nofollow(str(path.parent))
        try:
            write_atomic_dirfd(p_fd, path.name, (json.dumps(dataclasses.asdict(receipt), indent=2, sort_keys=True) + "\n").encode("utf-8"), expected_dev=os.fstat(p_fd).st_dev)
        finally:
            os.close(p_fd)

    def read_lease(self, task_id: str, attempt_gen: int | None = None) -> LeaseReceipt:
        if attempt_gen is not None: return self._read_lease_file(self._lease_path(task_id, attempt_gen))
        cands = self._task_lease_files(task_id)
        return self._read_lease_file(cands[-1] if cands else (self.leases_dir / f"{task_id}.json"))

    def record_pr_url(self, task_id: str, pr_url: str) -> None:
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec = self.read_lease(task_id)
                rec.pr_url, rec.pr_merged, rec.merged_at = pr_url, True, (rec.merged_at if rec.merged_at is not None else self._now())
                self._write_lease(rec)
            finally: fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def set_runtime(self, task_id: str, *, attempt_gen: int | None = None, backend: str = "", endpoint_target: str = "", holder_pid: int | None = None) -> None:
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec = self.read_lease(task_id, attempt_gen)
                if rec.state != "active": raise WorkspaceRefusedError("stale_attempt_generation", f"{task_id} lease state={rec.state}")
                if backend: rec.backend = backend
                if endpoint_target: rec.endpoint_target = endpoint_target
                if holder_pid is not None and is_strict_int(holder_pid) and holder_pid > 0:
                    rec.holder_pid, rec.holder_pgid = holder_pid, self._pid_pgid(holder_pid)
                self._write_lease(rec)
            finally: fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def _allocate_slot_resources(self, task_id: str, attempt_gen: int, slot_tmpdir: Path) -> tuple[int, str]:
        return allocate_slot_resources(self.leases_dir, self.repo_id, task_id, attempt_gen, self.config, self._read_lease_file, slot_tmpdir=slot_tmpdir)

    def verify_ready(self, receipt: LeaseReceipt, *, resumed: bool = False) -> None:
        """Fail closed unless slot dir, branch, HEAD ancestry, clean tree, runnable .venv, and env JSON hold."""
        wt = Path(receipt.worktree_path)
        if not wt.is_dir() or wt.is_symlink():
            raise WorkspaceRefusedError("worktree_missing", f"{wt} does not exist as a directory")
        st_v2 = run_git(wt, "status", "--porcelain=v2", "--branch", "--untracked-files=all", no_optional_locks=True).stdout.splitlines()
        head = next((ln.split(" ", 2)[2] for ln in st_v2 if ln.startswith("# branch.oid ")), "")
        cur_branch = next((ln.split(" ", 2)[2] for ln in st_v2 if ln.startswith("# branch.head ")), "")
        if cur_branch != receipt.branch:
            raise WorkspaceRefusedError("branch_mismatch", f"expected {receipt.branch}, got {cur_branch}")
        if not head or head == "(initial)" or (head != receipt.base_sha and run_git(wt, "merge-base", "--is-ancestor", receipt.base_sha, head, check=False, no_optional_locks=True).returncode != 0):
            raise WorkspaceRefusedError("base_mismatch", f"HEAD {head} does not descend from {receipt.base_sha}")
        if not resumed:
            dirty = [ln for ln in st_v2 if ln and not ln.startswith("# ")]
            if dirty:
                raise WorkspaceRefusedError("dirty_on_admission", f"worktree dirty at fresh admission: {dirty[0]}")
        venv = wt / ".venv"
        if not venv.is_dir() or venv.is_symlink() or not (venv / "pyvenv.cfg").is_file():
            raise WorkspaceRefusedError("seed_incomplete", ".venv/pyvenv.cfg missing")
        if not any(os.access(venv / "bin" / n, os.X_OK) for n in ("python3", "python")) or not any(p.is_dir() and any(p.iterdir()) for ln in ("lib", "lib64") for p in (venv / ln).glob("python*/site-packages")):
            raise WorkspaceRefusedError("seed_incomplete", ".venv missing interpreter or site-packages")
        env_p = wt / ".fm-slot-env.json"
        if not env_p.is_file() or env_p.is_symlink():
            raise WorkspaceRefusedError("env_missing", ".fm-slot-env.json missing")
        try:
            env_obj = strict_json_loads(env_p.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise WorkspaceRefusedError("env_missing", f".fm-slot-env.json invalid: {exc}") from exc
        if not isinstance(env_obj, dict) or "PORT_BASE" not in env_obj or "PGDATABASE" not in env_obj:
            raise WorkspaceRefusedError("env_missing", ".fm-slot-env.json missing PORT_BASE or PGDATABASE")

    def _pid_pgid(self, pid: int) -> int | None:
        try: return os.getpgid(pid) if is_pid_alive(pid) else None
        except OSError: return None

    def _resolve_default_head(self, bare_path: Path) -> tuple[str, str]:
        return singleflight_call(self._head_inflight, self._head_cond, (str(bare_path), self.config.default_branch), lambda: self._resolve_default_head_uncached(bare_path))

    def _resolve_default_head_uncached(self, bare_path: Path) -> tuple[str, str]:
        db = self.config.default_branch
        pref = f"refs/fm/spawn-base/{self.repo_id}-{os.getpid()}-{threading.get_ident()}"
        ldef = f"refs/fm/local-default/{db}"
        orig_res = run_git(bare_path, "config", "--get", "remote.origin.url", check=False, no_optional_locks=True)
        if orig_res.returncode not in (0, 1) or orig_res.stderr.strip():
            raise WorkspaceRefusedError("git_command_failed", f"remote.origin.url probe failed in {bare_path}: {orig_res.stderr.strip()}")
        has_orig = orig_res.returncode == 0 and bool(orig_res.stdout.strip())
        fetched_pref = False
        try:
            if has_orig and self.config.has_origin:
                ls = run_git(bare_path, "ls-remote", "origin", f"refs/heads/{db}", check=False)
                ls_sha = ls.stdout.split()[0] if ls.returncode == 0 and ls.stdout.strip() else ""
                if ls_sha and run_git(bare_path, "cat-file", "-e", f"{ls_sha}^{{commit}}", check=False, no_optional_locks=True).returncode == 0:
                    return ls_sha, advance_origin_default_monotonic(bare_path, db, ls_sha, self._origin_lock)
                fetched_pref = True
                run_git(bare_path, "fetch", "--quiet", "--no-tags", "origin", f"{db}:{pref}")
                sha = run_git(bare_path, "rev-parse", "--verify", f"{pref}^{{commit}}", no_optional_locks=True).stdout.strip()
                return sha, advance_origin_default_monotonic(bare_path, db, sha, self._origin_lock)
            src = self.config.source_repo
            if src is None:
                cfg_src = run_git(bare_path, "config", "--get", "fm.sourceRepo", check=False, no_optional_locks=True)
                if cfg_src.returncode not in (0, 1) or cfg_src.stderr.strip():
                    raise WorkspaceRefusedError("git_command_failed", f"fm.sourceRepo probe failed in {bare_path}: {cfg_src.stderr.strip()}")
                if cfg_src.returncode == 0 and cfg_src.stdout.strip():
                    src = Path(cfg_src.stdout.strip())
            if src and src.is_dir():
                fetched_pref = True
                run_git(bare_path, "fetch", "--quiet", "--no-tags", str(src), f"refs/heads/{db}:{pref}")
                sha = run_git(bare_path, "rev-parse", "--verify", f"{pref}^{{commit}}", no_optional_locks=True).stdout.strip()
                run_git(bare_path, "update-ref", ldef, sha, check=False)
                return sha, sha
            cur = run_git(bare_path, "rev-parse", "--verify", ldef, check=False, no_optional_locks=True)
            if cur.returncode == 0:
                sha = cur.stdout.strip()
                return sha, sha
            if not self.config.has_origin:
                return "", ""
            raise WorkspaceRefusedError("source_repo_missing", "originless local-only repo requires source_repo")
        finally:
            if fetched_pref:
                run_git(bare_path, "update-ref", "-d", pref, check=False)

    def _task_lock(self, task_id: str):
        return open(self.leases_dir / f".{task_id}.lock", "a+", encoding="utf-8")

    def _recover_wal_state(self, receipt: LeaseReceipt) -> tuple[LeaseReceipt, str | None]:
        wt_p = Path(receipt.worktree_path)
        wt_exists = os.path.lexists(str(wt_p))
        sdir_s, spay_s = receipt.stage_dir, receipt.stage_payload
        if not sdir_s and self.workspaces_dir.is_dir():
            for cand in sorted(self.workspaces_dir.glob(f".fm-reclaim-stage-{receipt.task_id}--g{receipt.attempt_gen}-*")):
                if cand.is_dir() and not cand.is_symlink():
                    sdir_s, spay_s = str(cand), str(cand / "payload")
                    break
        sdir = Path(sdir_s) if sdir_s else None
        spay = Path(spay_s) if spay_s else None
        pay_exists = bool(spay and os.path.lexists(str(spay)))

        if receipt.state == "reclaimed":
            finish_reclaimed_cleanup(self.bare_dir, self.leases_dir, receipt)
            return receipt, "reclaimed_merged"
        if receipt.state == "reclaiming":
            if (wt_exists and pay_exists) or (not wt_exists and not pay_exists):
                return receipt, "protected_recovery_conflict"
            if pay_exists and not wt_exists and spay is not None and sdir is not None:
                os.rename(str(spay), str(wt_p))
                fsync_dir(wt_p.parent)
                fsync_dir(sdir)
            if sdir and sdir.is_dir():
                mf = sdir / "manifest.json"
                if os.path.lexists(str(mf)):
                    os.unlink(str(mf))
                if not any(sdir.iterdir()):
                    os.rmdir(str(sdir))
                    fsync_dir(wt_p.parent)
            receipt.state, receipt.reclaim_nonce, receipt.stage_dir, receipt.stage_payload = "active", "", "", ""
            self._write_lease(receipt)
            return receipt, None
        if sdir and os.path.lexists(str(sdir)):
            if pay_exists:
                return receipt, "protected_recovery_conflict"
            mf = sdir / "manifest.json"
            if os.path.lexists(str(mf)) and not mf.is_symlink():
                os.unlink(str(mf))
            if sdir.is_dir() and not any(sdir.iterdir()):
                os.rmdir(str(sdir))
                fsync_dir(sdir.parent)
            elif sdir.is_dir() and any(sdir.iterdir()):
                return receipt, "protected_recovery_conflict"
        return receipt, None

    def _atomic_stage_and_commit_reclaim(
        self, receipt: LeaseReceipt, origin_main_sha: str, copies_s1: list[dict[str, Any]], snap_s1: list[tuple[Any, ...]], *, force: bool = False
    ) -> tuple[bool, str]:
        wt_p = Path(receipt.worktree_path)
        if os.path.islink(str(wt_p)) or not wt_p.is_dir():
            return False, "worktree_missing"
        orig_raw, orig_real = wt_p, Path(os.path.realpath(str(wt_p)))
        nonce = uuid.uuid4().hex[:16]
        sdir = wt_p.parent / f".fm-reclaim-stage-{receipt.task_id}--g{receipt.attempt_gen}-{nonce}"
        manifest_p, spay = sdir / "manifest.json", sdir / "payload"
        if os.path.lexists(str(sdir)) or os.path.lexists(str(spay)):
            return False, "protected_recovery_conflict"
        prev_state = receipt.state
        expected_head = next(c["head"] for c in copies_s1 if c["canon_id"] == "slot:.")
        os.mkdir(str(sdir), 0o700)
        fsync_dir(wt_p.parent)
        write_atomic_path(manifest_p, json.dumps({"task_id": receipt.task_id, "generation": receipt.attempt_gen, "reclaim_nonce": nonce, "wt_path": str(wt_p), "stage_payload": str(spay)}, sort_keys=True).encode("utf-8"))
        receipt.state, receipt.reclaim_nonce, receipt.stage_dir, receipt.stage_payload = "reclaiming", nonce, str(sdir), str(spay)
        self._write_lease(receipt)

        def _rollback_stage() -> None:
            if not os.path.lexists(str(wt_p)) and os.path.isdir(str(spay)):
                os.rename(str(spay), str(wt_p))
                fsync_dir(wt_p.parent)
                fsync_dir(sdir)
            if os.path.lexists(str(manifest_p)):
                os.unlink(str(manifest_p))
            if sdir.is_dir() and not any(sdir.iterdir()):
                os.rmdir(str(sdir))
                fsync_dir(wt_p.parent)
            receipt.state, receipt.reclaim_nonce, receipt.stage_dir, receipt.stage_payload = prev_state, "", "", ""
            self._write_lease(receipt)

        if os.path.lexists(str(spay)):
            _rollback_stage()
            return False, "protected_recovery_conflict"
        os.rename(str(wt_p), str(spay))
        fsync_dir(wt_p.parent)
        fsync_dir(sdir)
        try:
            stmp = Path(receipt.slot_tmpdir)
            inside = wt_p in stmp.parents or orig_real in stmp.parents
            q_dirs = [spay] if inside else [spay, stmp]
            ok_q, _ = is_workspace_process_quiescent(q_dirs, holder_pid=receipt.holder_pid, holder_pgid=receipt.holder_pgid, worker_token=receipt.worker_token)
            if not ok_q:
                _rollback_stage()
                return False, "protected_active"
            copies_s2, snap_s2 = collect_workspace_snapshot(orig_raw, orig_real, spay, self.bare_dir, receipt.branch)
            if snap_s2 != snap_s1:
                _rollback_stage()
                return False, "protected_state_changed"
            qref, bpath = hold_commits_before_removal(self.bare_dir, self.bundles_dir, origin_main_sha, receipt, copies_s2, force=force)
            if qref and bpath:
                receipt.quarantine_ref, receipt.quarantine_bundle = qref, bpath
        except Exception as exc:
            _rollback_stage()
            raise WorkspaceRefusedError("custody_hold_failed", f"WAL stage rollback after custody failure: {exc}") from exc
        receipt.state = "reclaimed"
        self._write_lease(receipt)
        finish_reclaimed_cleanup(self.bare_dir, self.leases_dir, receipt, expected_head=expected_head)
        return True, "reclaimed_merged"

    def _reconcile_lease_locked(self, receipt: LeaseReceipt, origin_main: str) -> str:
        """Reconcile one lease record while holding per-task lock; enforces state, endpoint, lineage, forge, and WAL."""
        receipt, early = self._recover_wal_state(receipt)
        if early is not None:
            return early
        sdir = self.config.state_dir
        ok_st, st_reason, meta = check_task_supervision_state(sdir, receipt.task_id, receipt, require_done=True)
        if not ok_st:
            return st_reason
        ok_q, _ = is_workspace_process_quiescent([Path(receipt.worktree_path), Path(receipt.slot_tmpdir)], holder_pid=receipt.holder_pid, holder_pgid=receipt.holder_pgid, worker_token=receipt.worker_token)
        if not ok_q:
            return "protected_active"
        assert sdir is not None
        forge = verify_pr_merge_authenticated(Path(receipt.state_dir), receipt.task_id, self.bare_dir, receipt, meta)
        if not forge.get("authenticated"):
            age = self._now() - receipt.created_at if receipt.created_at > 0 else 0
            if age < self.config.unmerged_grace_secs:
                return "protected_grace"
        wt = Path(receipt.worktree_path)
        if not os.path.lexists(str(wt)):
            return "protected_recovery_conflict"
        orig_real = Path(os.path.realpath(str(wt)))
        copies_s1, snap_s1 = collect_workspace_snapshot(wt, orig_real, orig_real, self.bare_dir, receipt.branch)
        ok_cust, cust_bucket = check_git_custody_safety(self.bare_dir, origin_main, receipt, copies_s1, forge, require_auth_merge=bool(forge.get("authenticated")))
        if not ok_cust:
            if cust_bucket in ("quarantined_dirty", "quarantined_nested_dirty"):
                receipt.state = "quarantined_dirty"
                self._write_lease(receipt)
                return cust_bucket
            qref, bpath = hold_commits_before_removal(self.bare_dir, self.bundles_dir, origin_main, receipt, copies_s1, force=True)
            receipt.state, receipt.quarantine_ref, receipt.quarantine_bundle = "quarantined_unlanded", qref, bpath
            self._write_lease(receipt)
            return cust_bucket
        ok_wal, wal_bucket = self._atomic_stage_and_commit_reclaim(receipt, origin_main, copies_s1, snap_s1, force=False)
        return "reclaimed_merged" if ok_wal else wal_bucket

    def check_instant_eligible(self, task_id: str, state_dir: Path) -> dict[str, Any]:
        """Read-only eligibility classification matching automated reclaim gates."""
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec = self.read_lease(task_id)
                ok_st, st_reason, meta = check_task_supervision_state(state_dir, task_id, rec, require_done=True)
                if not ok_st:
                    return {"eligible": False, "reason": st_reason}
                ok_q, q_why = is_workspace_process_quiescent([Path(rec.worktree_path), Path(rec.slot_tmpdir)], holder_pid=rec.holder_pid, holder_pgid=rec.holder_pgid, worker_token=rec.worker_token)
                if not ok_q:
                    return {"eligible": False, "reason": q_why}
                forge = verify_pr_merge_authenticated(state_dir, task_id, self.bare_dir, rec, meta)
                if not forge.get("authenticated"):
                    age = self._now() - rec.created_at if rec.created_at > 0 else 0
                    return {"eligible": False, "reason": "protected_grace" if age < self.config.unmerged_grace_secs else (forge.get("reason") or "pr_not_merged"), "age": age}
                _, om = self._resolve_default_head(self.bare_dir)
                wt = Path(rec.worktree_path)
                copies, _ = collect_workspace_snapshot(wt, Path(os.path.realpath(str(wt))), Path(os.path.realpath(str(wt))), self.bare_dir, rec.branch)
                ok_cust, cust_b = check_git_custody_safety(self.bare_dir, om, rec, copies, forge)
                return {"eligible": ok_cust, "reason": "instant_merged" if ok_cust else cust_b}
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def _drop_file_ok(self, drop_file: str) -> bool:
        return bool(drop_file and os.path.lexists(drop_file) and not os.path.islink(drop_file) and os.path.isfile(drop_file) and os.path.getsize(drop_file) > 0)

    def _teardown_custody_gate(self, task_id: str, state_dir: Path, rec: LeaseReceipt, om: str, copies: list[dict[str, Any]], meta: dict[str, str], *, force: bool, drop_file: str, require_forge_meta: bool) -> tuple[bool, str]:
        if force:
            return (True, "forced_drop_admitted") if self._drop_file_ok(drop_file) else (False, "missing_or_invalid_drop_file")
        if meta.get("kind") == "scout":
            data_dir = Path(os.environ.get("FM_DATA_OVERRIDE") or str(Path(os.path.realpath(str(state_dir))).parent / "data"))
            rp = data_dir / task_id / "report.md"
            ok_s = os.path.lexists(str(rp)) and not rp.is_symlink() and rp.is_file() and os.path.getsize(str(rp)) > 0
            return ok_s, ("ok" if ok_s else "scout_report_missing")
        forge = verify_pr_merge_authenticated(state_dir, task_id, self.bare_dir, rec, meta) if (meta.get("pr") or rec.pr_url) else None
        ok_c, why = check_git_custody_safety(self.bare_dir, om, rec, copies, forge, require_auth_merge=False)
        return ok_c, ("ok" if ok_c else why)

    def teardown_precheck(self, task_id: str, state_dir: Path, *, force: bool = False, drop_file: str = "", origin_main_sha: str | None = None) -> dict[str, Any]:
        """Pre-closure custody safety check for explicit fm-teardown.sh before closing endpoint."""
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec = self.read_lease(task_id)
                if force:
                    ok_f, why_f = self._teardown_custody_gate(task_id, state_dir, rec, "", [], {}, force=True, drop_file=drop_file, require_forge_meta=False)
                    return {"ok": ok_f, "reason": why_f}
                wt = Path(rec.worktree_path)
                orig_real = Path(os.path.realpath(str(wt)))
                copies, _ = collect_workspace_snapshot(wt, orig_real, orig_real, self.bare_dir, rec.branch)
                om = origin_main_sha or self._resolve_default_head(self.bare_dir)[1]
                meta: dict[str, str] = {}
                if state_dir.is_dir() and not state_dir.is_symlink() and (state_dir / f"{task_id}.meta").is_file():
                    from fm_workspace_custody_cli import _read_meta_kv
                    meta = _read_meta_kv(state_dir / f"{task_id}.meta")
                ok_g, why_g = self._teardown_custody_gate(task_id, state_dir, rec, om, copies, meta, force=False, drop_file=drop_file, require_forge_meta=False)
                return {"ok": ok_g, "reason": why_g}
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def reclaim_for_teardown(self, task_id: str, state_dir: Path, *, force: bool = False, drop_file: str = "", origin_main_sha: str | None = None, require_done: bool = False) -> dict[str, Any]:
        """Operator teardown execution after endpoint close: verifies endpoint/lineage dead and commits WAL reclaim."""
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec, early = self._recover_wal_state(self.read_lease(task_id))
                if early is not None:
                    return {"ok": early == "reclaimed_merged", "reason": early}
                ok_st, st_reason, meta = check_task_supervision_state(state_dir, task_id, rec, require_done=require_done)
                if not ok_st:
                    return {"ok": False, "reason": st_reason}
                ok_q, q_why = is_workspace_process_quiescent([Path(rec.worktree_path), Path(rec.slot_tmpdir)], holder_pid=rec.holder_pid, holder_pgid=rec.holder_pgid, worker_token=rec.worker_token)
                if not ok_q:
                    return {"ok": False, "reason": q_why}
                om = origin_main_sha or self._resolve_default_head(self.bare_dir)[1]
                wt = Path(rec.worktree_path)
                orig_real = Path(os.path.realpath(str(wt)))
                copies, snap_s1 = collect_workspace_snapshot(wt, orig_real, orig_real, self.bare_dir, rec.branch)
                ok_g, why_g = self._teardown_custody_gate(task_id, state_dir, rec, om, copies, meta, force=force, drop_file=drop_file, require_forge_meta=True)
                if not ok_g:
                    return {"ok": False, "reason": why_g}
                ok_wal, wal_bucket = self._atomic_stage_and_commit_reclaim(rec, om, copies, snap_s1, force=force)
                return {"ok": ok_wal, "reason": wal_bucket}
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def abort_release_unlaunched(self, task_id: str, lease_nonce: str, *, attempt_gen: int | None = None, state_dir: Path | None = None) -> None:
        """Release strictly clean 0-commit unlaunched empty-nested slot before meta publication."""
        sdir = state_dir or self.config.state_dir
        if sdir is None or os.path.islink(str(sdir)) or not sdir.is_dir():
            raise WorkspaceRefusedError("protected_state_unreadable", "abort_release_unlaunched requires valid state_dir")
        meta_p = sdir / f"{task_id}.meta"
        if os.path.lexists(str(meta_p)):
            if "recovery=slot-provision-pending" not in meta_p.read_text(encoding="utf-8", errors="replace"):
                raise WorkspaceRefusedError("abort_rejected_published_meta", f"published metadata exists for {task_id}")
        with self._task_thread_lock(task_id), self._task_lock(task_id) as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                rec = self.read_lease(task_id, attempt_gen)
                if rec.lease_nonce != lease_nonce or rec.state != "active":
                    raise WorkspaceRefusedError("abort_nonce_mismatch", f"lease nonce/state mismatch for {task_id}")
                ok_q, q_why = is_workspace_process_quiescent([Path(rec.worktree_path), Path(rec.slot_tmpdir)], holder_pid=rec.holder_pid, holder_pgid=rec.holder_pgid, worker_token=rec.worker_token)
                if not ok_q:
                    raise WorkspaceRefusedError("protected_active", q_why)
                wt = Path(rec.worktree_path)
                orig_real = Path(os.path.realpath(str(wt)))
                copies, snap_s1 = collect_workspace_snapshot(wt, orig_real, orig_real, self.bare_dir, rec.branch)
                if len(copies) != 1 or copies[0]["dirty_lines"] or copies[0]["has_stash"] or copies[0]["head"] != rec.base_sha:
                    raise WorkspaceRefusedError("abort_rejected_unclean_or_nested", f"unlaunched slot {wt} has commits, dirt, stash, or nested copies")
                self._atomic_stage_and_commit_reclaim(rec, rec.base_sha, copies, snap_s1, force=False)
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def acquire(
        self, task_id: str, *, branch: str | None = None, attempt_gen: int = 1, holder_pid: int | None = None,
        proc_mounts_text: str | None = None, platform_override: str | None = None, target_path_override: Path | None = None,
    ) -> LeaseReceipt:
        """Acquire or resume an isolated per-attempt worktree slot under generation and PID fencing."""
        if not task_id or "/" in task_id or ".." in task_id or task_id.startswith(".") or any(ord(c) < 32 for c in task_id): raise WorkspaceRefusedError("invalid_task_id", f"invalid task_id {task_id!r}")
        if not is_strict_int(attempt_gen) or attempt_gen < 1: raise WorkspaceRefusedError("stale_attempt_generation", f"invalid attempt_gen={attempt_gen!r}")
        eff_pid = holder_pid if holder_pid is not None else os.getpid()
        if not is_strict_int(eff_pid) or eff_pid <= 0: raise WorkspaceRefusedError("invalid_holder_pid", f"invalid holder_pid={eff_pid!r}")
        db = self.config.default_branch
        if branch is not None and branch in (db, f"refs/heads/{db}", "main", "refs/heads/main"): raise WorkspaceRefusedError("main_branch_forbidden", f"cannot check out default branch {branch!r}")
        root_info = self._verify_filesystem_info(self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        slot_info = self._verify_filesystem_info(target_path_override, proc_mounts_text=proc_mounts_text, platform_override=platform_override) if target_path_override else root_info
        self.ensure_bare_cache(proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        rroot, bare_path = root_info.resolved_path, Path(root_info.resolved_path) / "repos" / f"{self.repo_id}.git"
        with self._task_thread_lock(task_id), open(Path(rroot) / "leases" / self.repo_id / f".{task_id}.lock", "a+", encoding="utf-8") as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                existing = [self._read_lease_file(p) for p in self._task_lease_files(task_id)]
                if attempt_gen < max((r.attempt_gen for r in existing), default=0):
                    raise WorkspaceRefusedError("stale_attempt_generation", f"{task_id} gen={attempt_gen} stale")
                for o in existing:
                    if o.attempt_gen != attempt_gen and o.state == "active":
                        ok_oq, _ = is_workspace_process_quiescent([Path(o.worktree_path), Path(o.slot_tmpdir)], holder_pid=o.holder_pid, holder_pgid=o.holder_pgid, worker_token=o.worker_token)
                        if not ok_oq:
                            raise WorkspaceRefusedError("active_lease_conflict", f"{task_id} gen={o.attempt_gen} active")
                exact = next((r for r in existing if r.attempt_gen == attempt_gen), None)
                if exact is not None:
                    if exact.state == "active" and Path(exact.worktree_path).is_dir():
                        alive = is_pid_alive(exact.holder_pid)
                        if alive and exact.holder_pid != eff_pid:
                            raise WorkspaceRefusedError("active_lease_conflict", f"{task_id} held by pid={exact.holder_pid}")
                        self.verify_ready(exact, resumed=True)
                        if not alive or exact.holder_pid != eff_pid:
                            exact.holder_pid, exact.lease_nonce, exact.holder_pgid = eff_pid, uuid.uuid4().hex[:16], self._pid_pgid(eff_pid)
                            self._write_lease(exact)
                        return exact
                    raise WorkspaceRefusedError("stale_attempt_generation", f"{task_id} gen={attempt_gen} is {exact.state}")

                base_sha, origin_main_sha = self._resolve_default_head(bare_path)
                for prior in existing:
                    if prior.attempt_gen < attempt_gen and prior.state != "reclaimed":
                        self._reconcile_lease_locked(prior, origin_main_sha)
                task_branch = branch or (f"fm/{task_id}" if attempt_gen == 1 else f"fm/{task_id}-g{attempt_gen}")
                if not _FAST_FM_BRANCH_RE.fullmatch(task_branch): run_git(bare_path, "check-ref-format", "--branch", task_branch)
                for prior in existing:
                    if prior.attempt_gen < attempt_gen and prior.state != "reclaimed" and prior.branch == task_branch: raise WorkspaceRefusedError("branch_in_use_by_prior_generation", f"branch {task_branch} in use")
                seed_dir, _ = self._ensure_seed_for_lock(base_sha, resolved_root=rroot)
                exact_slot = slot_info.resolved_path if target_path_override else f"{rroot}/workspaces/{self.repo_id}/{task_id}--g{attempt_gen}"
                assert slot_info.mount_dev is not None and root_info.mount_dev is not None
                mkdir_p_dirfd(str(Path(exact_slot).parent), expected_dev=slot_info.mount_dev)
                p_fd, pre_id = open_parent_dirfd(str(Path(exact_slot).parent), expected_dev=slot_info.mount_dev)
                try:
                    try:
                        os.lstat(Path(exact_slot).name, dir_fd=p_fd)
                        raise WorkspaceRefusedError("mount_device_changed", f"slot {exact_slot!r} exists pre-create")
                    except FileNotFoundError: pass
                finally: os.close(p_fd)
                br_before = branch_ref_exists(bare_path, task_branch)
                (bare_path / "worktrees").mkdir(exist_ok=True)
                def _do_rb() -> None:
                    with open(bare_path / ".worktree-add.lock", "a+", encoding="utf-8") as rlk:
                        fcntl.flock(rlk.fileno(), fcntl.LOCK_EX)
                        try: rollback_worktree_registration(str(bare_path), exact_slot, branch=task_branch, branch_existed_before=br_before, admin_before=set(), expected_dev=slot_info.mount_dev or 0, expected_parent_identity=pre_id)
                        finally: fcntl.flock(rlk.fileno(), fcntl.LOCK_UN)
                with open(bare_path / ".worktree-add.lock", "a+", encoding="utf-8") as wlk:
                    fcntl.flock(wlk.fileno(), fcntl.LOCK_EX)
                    try: add = run_git(bare_path, "-c", "core.hooksPath=/dev/null", "worktree", "add", "--quiet", "-B", task_branch, exact_slot, base_sha, check=False)
                    finally: fcntl.flock(wlk.fileno(), fcntl.LOCK_UN)
                if add.returncode != 0:
                    _do_rb()
                    raise WorkspaceRefusedError("git_command_failed", (add.stderr or add.stdout).strip())
                revalidate_dir_tree(exact_slot, mount_info=slot_info, pre_parent_id=pre_id, proc_mounts_text=proc_mounts_text, platform_override=platform_override, resolve_fn=_resolve_path_for_mount_check, rollback_fn=_do_rb)
                slot_p = Path(exact_slot)
                slot_tmp = self.config.slot_tmpdir_override or (slot_p / ".fm-slot-tmp")
                mkdir_p_dirfd(str(slot_tmp), expected_dev=slot_info.mount_dev)
                actual_strat = self._attach_seed(seed_dir, slot_p, slot_info.seed_strategy)
                git_txt = (slot_p / ".git").read_text(encoding="utf-8").strip() if (slot_p / ".git").is_file() else ""
                git_dir = Path(git_txt[8:].strip()) if git_txt.startswith("gitdir:") else Path(run_git(slot_p, "rev-parse", "--path-format=absolute", "--git-dir", no_optional_locks=True).stdout.strip())
                write_info_exclude(git_dir, root_info.mount_dev)
                lease_nonce = uuid.uuid4().hex[:16]
                worker_tok = f"{task_id}--g{attempt_gen}--{lease_nonce}"
                port_base, pg_db = self._allocate_slot_resources(task_id, attempt_gen, slot_tmp)
                write_slot_env_file(exact_slot, slot_info.mount_dev, task_id=task_id, attempt_gen=attempt_gen, port_base=port_base, pg_db=pg_db, slot_tmpdir=slot_tmp, base_sha=base_sha, worker_token=worker_tok)
                receipt = LeaseReceipt(
                    task_id=task_id, attempt_gen=attempt_gen, repo_id=self.repo_id, branch=task_branch, base_sha=base_sha,
                    worktree_path=exact_slot, state="active", fs_type=slot_info.fstype, seed_strategy=actual_strat,
                    port_base=port_base, pg_database=pg_db, slot_tmpdir=str(slot_tmp), holder_pid=eff_pid, lease_nonce=lease_nonce,
                    created_at=self._now(), holder_pgid=self._pid_pgid(eff_pid), worker_token=worker_tok, state_dir=str(self.config.state_dir) if self.config.state_dir else "",
                )
                self.verify_ready(receipt)
                self._write_lease(receipt)
                return receipt
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def sweep(self, *, _pre_lock_hook: Any | None = None, proc_mounts_text: str | None = None, platform_override: str | None = None) -> dict[str, list[str]]:
        """Reconcile all leases and orphan WAL stage dirs under per-task locks."""
        self._verify_filesystem_info(self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        _, origin_main = self._resolve_default_head(self.bare_dir)
        outcomes: dict[str, list[str]] = {
            "protected_active": [], "protected_grace": [], "protected_state_unreadable": [],
            "protected_parked": [], "protected_recovery_conflict": [], "quarantined_dirty": [],
            "quarantined_unlanded": [], "reclaimed_merged": [], "leaked_merged": [],
        }
        for lease_file in sorted(self.leases_dir.glob("*.json")):
            if lease_file.name.startswith("."):
                continue
            task_key = re.sub(r"--g\d+$", "", lease_file.stem)
            if _pre_lock_hook is not None:
                _pre_lock_hook(task_key)
            with self._task_thread_lock(task_key), self._task_lock(task_key) as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    if not os.path.lexists(str(lease_file)):
                        continue
                    rec = self._read_lease_file(lease_file)
                    if rec.state == "reclaimed":
                        finish_reclaimed_cleanup(self.bare_dir, self.leases_dir, rec)
                        continue
                    raw_b = self._reconcile_lease_locked(rec, origin_main)
                    bucket = "quarantined_dirty" if raw_b.startswith("quarantined_") and "dirty" in raw_b else ("quarantined_unlanded" if raw_b.startswith("quarantined_") or raw_b == "forgejo_merge_boundary_unavailable" else (raw_b if raw_b in outcomes else "protected_parked"))
                    outcomes[bucket].append(rec.task_id)
                finally:
                    fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)
        if self.workspaces_dir.is_dir():
            for sd in sorted(self.workspaces_dir.glob(".fm-reclaim-stage-*")):
                if sd.is_dir() and not sd.is_symlink() and not (sd / "manifest.json").exists() and not any(sd.iterdir()): os.rmdir(str(sd))
        return outcomes


def main(argv: list[str] | None = None) -> int:
    args_list = list(sys.argv[1:] if argv is None else argv)
    if args_list and args_list[0] in _CLI_SUBCOMMANDS: return cli_main(args_list)
    parser = argparse.ArgumentParser(description="Verify host filesystem eligibility for Firstmate WorkspaceCustody.")
    parser.add_argument("--verify-mount", required=True, metavar="PATH", help="Target workspace path to verify")
    args = parser.parse_args(args_list)
    try: fs_type, strategy = WorkspaceCustody(Path(args.verify_mount), upstream_url="").verify_filesystem(args.verify_mount)
    except WorkspaceRefusedError as exc:
        print(f"workspace-custody refused ({exc.code}): {exc.detail}", file=sys.stderr); return 1
    print(f"ok: fs={fs_type} strategy={strategy}"); return 0

if __name__ == "__main__": sys.exit(main())
