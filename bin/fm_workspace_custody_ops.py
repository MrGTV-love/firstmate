#!/usr/bin/env python3
"""Operational helpers for WorkspaceCustody bare-cache CAS, seeds, snapshots, custody holds, and WAL cleanup."""

from __future__ import annotations

from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
from typing import Any, Callable

from fm_workspace_custody_fs import (
    MountSnapshot, WorkspaceRefusedError, fsync_dir, is_pid_alive, is_strict_int, mkdir_p_dirfd,
    open_dir_nofollow, open_parent_dirfd, read_regular_nofollow, revalidate_dir_tree_nofollow,
    rmtree_dirfd_confined, run_git, run_git_raw, strict_json_loads, write_atomic_dirfd, write_atomic_path,
)

SeedBuilder = Callable[[Path, Path, str, str], None]
_HARNESS_UNTRACKED = frozenset({".fm-grok-turnend", ".fm-kimi-turnend"})


@dataclass
class CustodyConfig:
    """Operational parameters for WorkspaceCustody (zero guard-disable switches)."""

    base_port: int = 20000
    port_stride: int = 20
    port_modulus: int = 2000
    default_branch: str = "main"
    seed_builder: SeedBuilder | None = None
    python_executable: str | None = None
    has_origin: bool = True
    source_repo: Path | None = None
    slot_tmpdir_override: Path | None = None
    state_dir: Path | None = None
    unmerged_grace_secs: int = 1800
    now_epoch: int | None = None


@dataclass
class LeaseReceipt:
    task_id: str
    attempt_gen: int
    repo_id: str
    branch: str
    base_sha: str
    worktree_path: str
    state: str
    fs_type: str
    seed_strategy: str
    port_base: int
    pg_database: str
    slot_tmpdir: str
    holder_pid: int | None = None
    lease_nonce: str = ""
    pr_merged: bool = False
    quarantine_bundle: str | None = None
    quarantine_ref: str | None = None
    created_at: int = 0
    merged_at: int | None = None
    holder_dead_at: int | None = None
    holder_pgid: int | None = None
    worker_token: str = ""
    state_dir: str = ""
    backend: str = ""
    endpoint_target: str = ""
    pr_url: str = ""
    fork_repo: str = ""
    reclaim_nonce: str = ""
    stage_dir: str = ""
    stage_payload: str = ""


def parse_lease_dict(data: Any) -> LeaseReceipt:
    """Validate and deserialize one strict JSON lease object."""
    if not isinstance(data, dict):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease JSON must be an object")
    req_str = ("task_id", "repo_id", "branch", "base_sha", "worktree_path", "state", "fs_type", "seed_strategy", "pg_database", "slot_tmpdir")
    for k in req_str:
        if not isinstance(data.get(k), str) or not data.get(k):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {k!r} must be a non-empty string")
    for k in ("attempt_gen", "port_base"):
        if not is_strict_int(data.get(k)):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {k!r} must be integer")
    for k in ("holder_pid", "merged_at", "holder_dead_at", "holder_pgid"):
        if data.get(k) is not None and not is_strict_int(data.get(k)):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {k!r} must be integer or null")
    if not is_strict_int(data.get("created_at", 0)):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease field 'created_at' must be integer")
    if not isinstance(data.get("pr_merged", False), bool):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease field 'pr_merged' must be boolean")
    str_opts = ("lease_nonce", "worker_token", "state_dir", "backend", "endpoint_target", "pr_url", "fork_repo", "reclaim_nonce", "stage_dir", "stage_payload")
    for k in str_opts:
        if not isinstance(data.get(k, ""), str):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {k!r} must be string")
    for k in ("quarantine_bundle", "quarantine_ref"):
        if data.get(k) is not None and not isinstance(data.get(k), str):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {k!r} must be string or null")
    kwargs = {k: data[k] for k in (*req_str, "attempt_gen", "port_base")}
    kwargs.update({k: data.get(k) for k in ("holder_pid", "merged_at", "holder_dead_at", "holder_pgid", "quarantine_bundle", "quarantine_ref")})
    kwargs.update({k: data.get(k, "") for k in str_opts})
    kwargs["created_at"] = data.get("created_at", 0)
    kwargs["pr_merged"] = data.get("pr_merged", False)
    return LeaseReceipt(**kwargs)


def build_default_seed(tmp_seed: Path, deps_key: str, python_executable: str | None) -> None:
    """Build the default 48-package immutable Python venv seed in tmp_seed."""
    py_exec = python_executable or sys.executable
    py_ver = f"python{sys.version_info.major}.{sys.version_info.minor}"
    venv_root = tmp_seed / ".venv"
    venv_lib, venv_bin = venv_root / "lib" / py_ver / "site-packages", venv_root / "bin"
    venv_lib.mkdir(parents=True, exist_ok=True)
    venv_bin.mkdir(parents=True, exist_ok=True)
    (venv_root / "pyvenv.cfg").write_text(f"home = {os.path.dirname(py_exec)}\ninclude-system-site-packages = false\n", encoding="utf-8")
    for idx in range(48):
        pkg_dir = venv_lib / f"pkg_{idx:02d}"
        pkg_dir.mkdir(exist_ok=True)
        fp = pkg_dir / "__init__.py"
        fp.write_text(
            f"import json, pathlib\nPKG_ID = {idx}\nLOCK_KEY = {deps_key!r}\nPAYLOAD = {'x' * 512!r}\n"
            "def slot_probe(slot_dir: str) -> dict:\n"
            "    env = json.loads((pathlib.Path(slot_dir) / '.fm-slot-env.json').read_text())\n"
            "    return {'pkg_id': PKG_ID, 'lock_key': LOCK_KEY, 'port_base': env['PORT_BASE'], 'pg_database': env['PGDATABASE']}\n",
            encoding="utf-8",
        )
        os.chmod(fp, 0o444)
    if not (venv_bin / "python3").exists():
        os.symlink(py_exec, venv_bin / "python3")
    probe = venv_bin / "fm-slot-probe"
    probe.write_text(
        f"#!{py_exec}\nimport json, os, sys\n"
        f"sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..', 'lib', '{py_ver}', 'site-packages')))\n"
        "import pkg_00\nprint(json.dumps(pkg_00.slot_probe(os.getcwd()), sort_keys=True))\n",
        encoding="utf-8",
    )
    os.chmod(probe, 0o755)
    (venv_bin / "activate").write_text("# isolated slot venv\n", encoding="utf-8")
    os.chmod(venv_bin / "activate", 0o644)


def advance_origin_default_monotonic(bare_path: Path, default_branch: str, base_sha: str, origin_lock: Any) -> str:
    """Monotonically advance refs/remotes/origin/<default> via merge-base ancestry and CAS old-OID check."""
    remote_ref = f"refs/remotes/origin/{default_branch}"
    fast = run_git(bare_path, "rev-parse", "--verify", remote_ref, check=False, no_optional_locks=True)
    if fast.returncode == 0 and fast.stdout.strip() == base_sha:
        return base_sha
    with origin_lock, open(bare_path / ".origin-ref.lock", "a+", encoding="utf-8") as lkf:
        fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
        try:
            for _ in range(5):
                cur = run_git(bare_path, "rev-parse", "--verify", remote_ref, check=False, no_optional_locks=True)
                if cur.returncode != 0:
                    if run_git(bare_path, "update-ref", remote_ref, base_sha, "", check=False).returncode == 0:
                        return base_sha
                    continue
                cur_oid = cur.stdout.strip()
                if cur_oid == base_sha:
                    return cur_oid
                anc = run_git(bare_path, "merge-base", "--is-ancestor", cur_oid, base_sha, check=False, no_optional_locks=True)
                if anc.returncode == 0:
                    if run_git(bare_path, "update-ref", remote_ref, base_sha, cur_oid, check=False).returncode == 0:
                        return base_sha
                    continue
                if anc.returncode != 1:
                    raise WorkspaceRefusedError("git_command_failed", f"merge-base failed on {cur_oid}: {anc.stderr.strip()}")
                return cur_oid
            return run_git(bare_path, "rev-parse", "--verify", remote_ref, no_optional_locks=True).stdout.strip()
        finally:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)


def no_local_main_candidates(bare_path: Path, default_branch: str) -> bool:
    """Return True if loose/packed refs or symlinks/reftable require git for-each-ref inspection."""
    if (bare_path / "refs").is_symlink() or (bare_path / "reftable").exists(): return True
    if any(os.path.lexists(str(bare_path / "refs" / "heads" / n)) for n in (default_branch, "main")): return True
    pr = bare_path / "packed-refs"
    if pr.is_file():
        data = pr.read_bytes()
        return f"refs/heads/{default_branch}".encode() in data or b"refs/heads/main" in data
    return False

def branch_ref_exists(bare_path: Path, branch: str) -> bool:
    """Check refs/heads/<branch> existence without spawning git on clean uncreated slots."""
    if not (bare_path / "refs").is_symlink() and not (bare_path / "reftable").exists() and not os.path.lexists(str(bare_path / "refs" / "heads" / branch)):
        pr = bare_path / "packed-refs"
        if not pr.is_file() or f"refs/heads/{branch}".encode() not in pr.read_bytes():
            return False
    return run_git(bare_path, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", check=False, no_optional_locks=True).returncode == 0

def _read_reservations(res_path: Path) -> dict[str, dict[str, Any]]:
    if not os.path.lexists(str(res_path)):
        return {}
    if os.path.islink(str(res_path)):
        raise WorkspaceRefusedError("corrupt_lease_receipt", f"symlinked reservation table {res_path}")
    raw = strict_json_loads(res_path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise WorkspaceRefusedError("corrupt_lease_receipt", f"malformed reservation table {res_path}")
    return {k: v for k, v in raw.items() if isinstance(k, str) and isinstance(v, dict)}


def allocate_slot_resources(
    leases_dir: Path, repo_id: str, task_id: str, attempt_gen: int, config: CustodyConfig,
    read_lease_fn: Callable[[Path], LeaseReceipt], slot_tmpdir: Path | None = None,
) -> tuple[int, str]:
    """Allocate globally unique (PORT_BASE, PGDATABASE, TMPDIR) across ALL repositories under custody root."""
    leases_root = leases_dir.parent
    leases_root.mkdir(parents=True, exist_ok=True)
    res_path = leases_root / ".port-reservations.json"
    digest = hashlib.sha256(f"{repo_id}:{task_id}:{attempt_gen}".encode("utf-8")).hexdigest()
    tmp_real = os.path.realpath(str(slot_tmpdir)) if slot_tmpdir is not None else ""
    with open(leases_root / ".resource-alloc.lock", "a+", encoding="utf-8") as lkf:
        fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
        try:
            used_ports, used_dbs, used_tmps, lease_states = set(), set(), set(), {}
            for repo_sub in sorted(leases_root.iterdir()):
                if not repo_sub.is_dir() or repo_sub.is_symlink() or repo_sub.name.startswith("."):
                    continue
                for lp in sorted(repo_sub.glob("*.json")):
                    if lp.name.startswith("."):
                        continue
                    rec = read_lease_fn(lp)
                    rkey = f"{rec.repo_id}/{rec.task_id}--g{rec.attempt_gen}"
                    lease_states[rkey] = rec.state
                    if rec.state != "reclaimed":
                        used_ports.add(rec.port_base)
                        used_dbs.add(rec.pg_database)
                        used_tmps.add(os.path.realpath(rec.slot_tmpdir))
            pruned: dict[str, dict[str, Any]] = {}
            for rkey, entry in _read_reservations(res_path).items():
                lstate = lease_states.get(rkey)
                if lstate == "reclaimed" or (lstate is None and not is_pid_alive(entry.get("reserver_pid"))):
                    continue
                pruned[rkey] = entry
                if is_strict_int(entry.get("port_base")):
                    used_ports.add(entry["port_base"])
                if isinstance(entry.get("pg_database"), str):
                    used_dbs.add(entry["pg_database"])
                if isinstance(entry.get("slot_tmpdir"), str) and entry["slot_tmpdir"]:
                    used_tmps.add(os.path.realpath(entry["slot_tmpdir"]))
            if tmp_real and tmp_real in used_tmps:
                raise WorkspaceRefusedError("resource_collision", f"slot_tmpdir {tmp_real!r} already in use")
            idx = int(digest[:8], 16) % config.port_modulus
            port_base = config.base_port + idx * config.port_stride
            for _ in range(config.port_modulus):
                if port_base not in used_ports:
                    break
                idx = (idx + 1) % config.port_modulus
                port_base = config.base_port + idx * config.port_stride
            else:
                raise WorkspaceRefusedError("resource_exhausted", "no free PORT_BASE available")
            pg_base = f"fm_{re.sub(r'[^A-Za-z0-9_]', '_', repo_id)}_{digest[:10]}"
            pg_db, suffix = pg_base, 1
            while pg_db in used_dbs:
                suffix += 1
                pg_db = f"{pg_base}_{suffix}"
            pruned[f"{repo_id}/{task_id}--g{attempt_gen}"] = {
                "repo_id": repo_id, "task_id": task_id, "attempt_gen": attempt_gen,
                "port_base": port_base, "pg_database": pg_db, "slot_tmpdir": tmp_real, "reserver_pid": os.getpid(),
            }
            write_atomic_path(res_path, (json.dumps(pruned, indent=2, sort_keys=True) + "\n").encode("utf-8"))
            return port_base, pg_db
        finally:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)


def release_port_reservation(leases_dir: Path, repo_id: str, task_id: str, attempt_gen: int) -> None:
    leases_root = leases_dir.parent
    res_path = leases_root / ".port-reservations.json"
    if not leases_root.is_dir() or not os.path.lexists(str(res_path)):
        return
    with open(leases_root / ".resource-alloc.lock", "a+", encoding="utf-8") as lkf:
        fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
        try:
            res = _read_reservations(res_path)
            if res.pop(f"{repo_id}/{task_id}--g{attempt_gen}", None) is not None:
                write_atomic_path(res_path, (json.dumps(res, indent=2, sort_keys=True) + "\n").encode("utf-8"))
        finally:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)


def write_info_exclude(git_dir: Path, expected_dev: int) -> None:
    info_dir = git_dir / "info"
    mkdir_p_dirfd(str(info_dir), expected_dev=expected_dev)
    info_fd, _ = open_parent_dirfd(str(info_dir), expected_dev=expected_dev)
    try:
        write_atomic_dirfd(info_fd, "exclude", b".venv/\nnode_modules/\n.fm-slot-env.json\n.fm-slot-tmp/\n", expected_dev=expected_dev)
    finally:
        os.close(info_fd)


def rollback_bare_cache(resolved_root: str, bare_name: str, *, expected_dev: int, expected_parent_identity: tuple[int, int] | None = None) -> None:
    try:
        repos_fd, fresh_id = open_parent_dirfd(f"{resolved_root}/repos", expected_dev=expected_dev)
    except WorkspaceRefusedError:
        return
    try:
        if expected_parent_identity is not None and fresh_id != expected_parent_identity:
            return
        st = os.lstat(bare_name, dir_fd=repos_fd)
        if stat.S_ISLNK(st.st_mode):
            os.unlink(bare_name, dir_fd=repos_fd)
        elif st.st_dev == expected_dev:
            rmtree_dirfd_confined(repos_fd, bare_name, expected_dev=expected_dev, make_writable=True)
    except FileNotFoundError:
        pass
    except OSError as exc:
        raise WorkspaceRefusedError("rollback_failed", f"bare-cache rollback failed: {exc}") from exc
    finally:
        os.close(repos_fd)


def rollback_worktree_registration(
    resolved_bare: str, resolved_slot: str, *, branch: str, branch_existed_before: bool,
    admin_before: set[str], expected_dev: int, expected_parent_identity: tuple[int, int] | None = None,
) -> None:
    try:
        wt_fd, _ = open_parent_dirfd(f"{resolved_bare}/worktrees", expected_dev=expected_dev)
    except WorkspaceRefusedError:
        wt_fd = -1
    if wt_fd >= 0:
        try:
            for entry in sorted(os.listdir(wt_fd)):
                est = os.lstat(entry, dir_fd=wt_fd)
                if est.st_dev != expected_dev or not stat.S_ISDIR(est.st_mode) or stat.S_ISLNK(est.st_mode):
                    continue
                gd = ""
                try:
                    efd = open_dir_nofollow(entry, dir_fd=wt_fd)
                    try:
                        gd = read_regular_nofollow(efd, "gitdir").decode("utf-8", errors="replace").strip()
                    finally:
                        os.close(efd)
                except OSError:
                    pass
                if gd == f"{resolved_slot}/.git" or (not gd and (entry not in admin_before if admin_before else entry.startswith(Path(resolved_slot).name))):
                    rmtree_dirfd_confined(wt_fd, entry, expected_dev=expected_dev, make_writable=True)
        except OSError as exc:
            raise WorkspaceRefusedError("rollback_failed", f"worktree admin rollback failed: {exc}") from exc
        finally:
            os.close(wt_fd)
    if not branch_existed_before and run_git(Path(resolved_bare), "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", check=False).returncode == 0:
        if run_git(Path(resolved_bare), "update-ref", "-d", f"refs/heads/{branch}", check=False).returncode != 0:
            raise WorkspaceRefusedError("rollback_failed", f"failed deleting rollback branch {branch}")
    slot_p = Path(resolved_slot)
    try:
        p_fd, fresh_id = open_parent_dirfd(str(slot_p.parent), expected_dev=expected_dev)
    except WorkspaceRefusedError:
        return
    try:
        if expected_parent_identity is not None and fresh_id != expected_parent_identity:
            return
        sst = os.lstat(slot_p.name, dir_fd=p_fd)
        if stat.S_ISLNK(sst.st_mode):
            os.unlink(slot_p.name, dir_fd=p_fd)
        elif sst.st_dev == expected_dev:
            rmtree_dirfd_confined(p_fd, slot_p.name, expected_dev=expected_dev, make_writable=True)
    except FileNotFoundError:
        pass
    except OSError as exc:
        raise WorkspaceRefusedError("rollback_failed", f"local slot rollback failed: {exc}") from exc
    finally:
        os.close(p_fd)


def _norm_prefix_path(raw: str, orig_raw: Path, orig_real: Path) -> Path:
    s = os.path.normpath(raw)
    for base in (orig_raw, orig_real):
        b = str(base)
        if s == b:
            return orig_real
        if s.startswith(b + os.sep):
            return orig_real / os.path.relpath(s, b)
    return Path(s)


def map_slot_path(orig_path: Path, orig_real: Path, inspect_root: Path) -> Path:
    s, o = os.path.normpath(str(orig_path)), str(orig_real)
    if s == o:
        return inspect_root
    return (inspect_root / os.path.relpath(s, o)) if s.startswith(o + os.sep) else orig_path


def unmap_slot_path(cur_path: Path, orig_raw: Path, orig_real: Path, inspect_root: Path) -> Path:
    s, i = os.path.normpath(str(cur_path)), str(inspect_root)
    if s == i:
        return orig_real
    return (orig_real / os.path.relpath(s, i)) if s.startswith(i + os.sep) else _norm_prefix_path(s, orig_raw, orig_real)


def canon_slot_id(orig_p: Path, orig_real: Path) -> str:
    s, o = os.path.normpath(str(orig_p)), str(orig_real)
    if s == o:
        return "slot:."
    return ("slot:" + Path(os.path.relpath(s, o)).as_posix()) if s.startswith(o + os.sep) else ("ext:" + os.path.realpath(s))


def _resolve_dotgit_file(active_wt: Path, orig_wt: Path, orig_raw: Path, orig_real: Path, inspect_root: Path) -> tuple[Path, Path]:
    dotgit = active_wt / ".git"
    txt = dotgit.read_text(encoding="utf-8", errors="replace").strip()
    if not txt.startswith("gitdir:"):
        raise WorkspaceRefusedError("nested_unreadable", f"malformed .git file at {dotgit}")
    raw_t = txt[len("gitdir:"):].strip()
    orig_admin = _norm_prefix_path(raw_t if os.path.isabs(raw_t) else os.path.join(str(orig_wt), raw_t), orig_raw, orig_real)
    active_admin = map_slot_path(orig_admin, orig_real, inspect_root)
    if not (active_admin / "HEAD").is_file() or (active_admin / "HEAD").is_symlink():
        raise WorkspaceRefusedError("nested_unreadable", f"missing admin HEAD at {active_admin}")
    gd_back = active_admin / "gitdir"
    if os.path.lexists(str(gd_back)):
        if os.path.islink(str(gd_back)) or not gd_back.is_file():
            raise WorkspaceRefusedError("nested_unreadable", f"invalid admin gitdir at {active_admin}")
        gd_val = _norm_prefix_path(gd_back.read_text(encoding="utf-8", errors="replace").strip(), orig_raw, orig_real)
        exp_dotgit = _norm_prefix_path(str(orig_wt / ".git"), orig_raw, orig_real)
        if os.path.normpath(str(gd_val)) != os.path.normpath(str(exp_dotgit)):
            raise WorkspaceRefusedError("nested_unreadable", f"mismatched admin gitdir {gd_val} != {exp_dotgit}")
    cfile = active_admin / "commondir"
    if not os.path.lexists(str(cfile)):
        return active_admin, active_admin
    if os.path.islink(str(cfile)):
        raise WorkspaceRefusedError("nested_unreadable", f"symlinked commondir at {active_admin}")
    cd_raw = cfile.read_text(encoding="utf-8", errors="replace").strip()
    orig_common = _norm_prefix_path(cd_raw if os.path.isabs(cd_raw) else os.path.join(str(orig_admin), cd_raw), orig_raw, orig_real)
    return active_admin, map_slot_path(orig_common, orig_real, inspect_root)


def enumerate_workspace_copies(orig_raw: Path, orig_real: Path, inspect_root: Path, bare_dir: Path) -> list[dict[str, Any]]:
    """Discover parent plus every nested independent clone and linked worktree via read-only path mapping."""
    if not inspect_root.is_dir() or inspect_root.is_symlink():
        raise WorkspaceRefusedError("worktree_missing", f"workspace missing at {inspect_root}")
    found: dict[str, dict[str, Any]] = {}
    bare_real = Path(os.path.realpath(str(bare_dir)))

    def _on_err(exc: OSError) -> None:
        raise WorkspaceRefusedError("nested_unreadable", f"unreadable workspace dir: {exc}")

    for cur_root, dirnames, _ in os.walk(str(inspect_root), followlinks=False, onerror=_on_err):
        cur_p, dotgit = Path(cur_root), Path(cur_root) / ".git"
        if ".git" in dirnames:
            dirnames.remove(".git")
        if os.path.lexists(str(dotgit)):
            if os.path.islink(str(dotgit)):
                raise WorkspaceRefusedError("nested_unreadable", f"symlinked .git at {dotgit}")
            orig_wt = unmap_slot_path(cur_p, orig_raw, orig_real, inspect_root)
            cid = canon_slot_id(orig_wt, orig_real)
            if os.path.isdir(str(dotgit)):
                active_admin = active_common = dotgit
                kind = "nested_repo"
            elif os.path.isfile(str(dotgit)):
                active_admin, active_common = _resolve_dotgit_file(cur_p, orig_wt, orig_raw, orig_real, inspect_root)
                is_bare = Path(os.path.realpath(str(active_common))) == bare_real
                kind = "parent" if cid == "slot:." else ("same_worktree" if is_bare else "foreign_worktree")
            else:
                raise WorkspaceRefusedError("nested_unreadable", f"invalid .git entry at {dotgit}")
            found[cid] = {
                "canon_id": cid, "kind": kind, "orig_wt": orig_wt, "active_wt": cur_p,
                "active_admin": active_admin, "active_common": active_common,
                "common_is_shared_bare": Path(os.path.realpath(str(active_common))) == bare_real,
            }

    def _inspect_wt_store(c: dict[str, Any]) -> Any:
        wt_store = c["active_common"] / "worktrees"
        if os.path.lexists(str(wt_store)):
            if os.path.islink(str(wt_store)) or not os.path.isdir(str(wt_store)) or not os.access(str(wt_store), os.R_OK | os.X_OK):
                raise WorkspaceRefusedError("nested_unreadable", f"unreadable worktree store {wt_store}")
            for e in os.listdir(wt_store):
                gd_p = wt_store / e / "gitdir"
                if os.path.lexists(str(gd_p)) and (os.path.islink(str(gd_p)) or not os.access(str(gd_p), os.R_OK)):
                    raise WorkspaceRefusedError("nested_unreadable", f"unreadable gitdir {gd_p}")
        return run_git_raw("worktree", "list", "--porcelain", "-z", git_dir=c["active_common"], no_optional_locks=True, check=False)

    for c in list(found.values()):
        if c["kind"] != "nested_repo" and not c["common_is_shared_bare"]:
            continue
        lk_p = bare_dir / ".worktree-add.lock" if c["common_is_shared_bare"] else None
        if lk_p and lk_p.is_file() and not lk_p.is_symlink():
            with open(lk_p, "rb") as wlk:
                fcntl.flock(wlk.fileno(), fcntl.LOCK_SH)
                try:
                    wres = _inspect_wt_store(c)
                finally:
                    fcntl.flock(wlk.fileno(), fcntl.LOCK_UN)
        else:
            wres = _inspect_wt_store(c)
        if wres.returncode != 0:
            raise WorkspaceRefusedError("nested_unreadable", f"worktree list failed for {c['active_common']}")
        for tok in wres.stdout.split("\0"):
            if tok.startswith("worktree "):
                orig_w = unmap_slot_path(Path(tok[9:]), orig_raw, orig_real, inspect_root)
                if c["kind"] == "nested_repo" and not canon_slot_id(orig_w, orig_real).startswith("slot:"):
                    raise WorkspaceRefusedError("nested_external_worktree_admin_inside_slot", f"external worktree {orig_w} relies on internal repo")
    if "slot:." not in found:
        raise WorkspaceRefusedError("worktree_missing", f"parent slot {inspect_root} lacks .git")
    return [found[k] for k in sorted(found)]


def has_matching_stash(git_dir: Path, work_tree: Path, branch: str, *, is_linked_worktree: bool, head_sha: str = "") -> bool:
    """Detect stashes belonging to this worktree's branch/HEAD without false sibling blocks."""
    st = run_git_raw("stash", "list", "--format=%H%x00%s", git_dir=git_dir, work_tree=work_tree, no_optional_locks=True, check=False)
    if st.returncode != 0:
        raise WorkspaceRefusedError("git_command_failed", f"stash list failed in {work_tree}: {st.stderr.strip()}")
    if not is_linked_worktree:
        return bool(st.stdout.strip())
    for line in st.stdout.splitlines():
        if "\x00" not in line:
            continue
        oid, subj = line.split("\x00", 1)
        if branch and (subj.startswith(f"WIP on {branch}:") or subj.startswith(f"On {branch}:")):
            return True
        if "(detached at " in subj:
            if not head_sha or f"(detached at {head_sha[:7]}" in subj:
                return True
            p1 = run_git_raw("rev-parse", "--verify", f"{oid}^1", git_dir=git_dir, no_optional_locks=True, check=False)
            if p1.returncode == 0 and p1.stdout.strip() == head_sha:
                return True
    return False


def collect_workspace_snapshot(orig_raw: Path, orig_real: Path, inspect_root: Path, bare_dir: Path, task_branch: str) -> tuple[list[dict[str, Any]], list[tuple[Any, ...]]]:
    """Build deterministic S1/S2 snapshot using --no-optional-locks and zero disk writes."""
    copies = enumerate_workspace_copies(orig_raw, orig_real, inspect_root, bare_dir)
    nested_prefixes = [c["canon_id"][5:] + "/" for c in copies if c["canon_id"].startswith("slot:") and c["canon_id"] != "slot:."]
    snap: list[tuple[Any, ...]] = []
    for c in copies:
        st = run_git_raw("status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none", git_dir=c["active_admin"], work_tree=c["active_wt"], no_optional_locks=True, check=False)
        if st.returncode != 0:
            raise WorkspaceRefusedError("git_command_failed", f"git status failed on {c['active_wt']}")
        dirty_lines: list[str] = []
        for ln in st.stdout.splitlines():
            if not ln or (c["canon_id"] == "slot:." and (any(ln.startswith(f"?? {m}") for m in _HARNESS_UNTRACKED) or ln.startswith("?? .claude/") or ln == "?? .fm-slot-tmp/")):
                continue
            if ln.startswith("?? "):
                rel_p = ("" if c["canon_id"] == "slot:." else c["canon_id"][5:] + "/") + ln[3:].rstrip("/") + "/"
                if any(np == rel_p for np in nested_prefixes):
                    continue
            dirty_lines.append(ln)
        c["dirty_lines"] = dirty_lines
        c["head"] = run_git_raw("rev-parse", "--verify", "HEAD", git_dir=c["active_admin"], no_optional_locks=True).stdout.strip()
        sym = run_git_raw("symbolic-ref", "-q", "HEAD", git_dir=c["active_admin"], no_optional_locks=True, check=False)
        c["symref"] = sym.stdout.strip() if sym.returncode == 0 else ""
        br_name = c["symref"][11:] if c["symref"].startswith("refs/heads/") else (task_branch if c["canon_id"] == "slot:." else "")
        c["branch"] = br_name
        c["has_stash"] = has_matching_stash(c["active_admin"], c["active_wt"], br_name, is_linked_worktree=(c["kind"] != "nested_repo"), head_sha=c["head"])
        ref_lines: list[str] = []
        if not c["common_is_shared_bare"]:
            rf = run_git_raw("for-each-ref", "--format=%(refname) %(objectname) %(symref)", git_dir=c["active_common"], no_optional_locks=True)
            for rl in rf.stdout.splitlines():
                if not rl.split(" ", 1)[0].startswith(("refs/fm/custody/", "refs/fm/quarantine/", "refs/fm/spawn-base/", "refs/fm/sweep-base/")):
                    ref_lines.append(rl)
        elif br_name:
            br = run_git_raw("rev-parse", "--verify", f"refs/heads/{br_name}", git_dir=c["active_common"], no_optional_locks=True, check=False)
            ref_lines.append(f"refs/heads/{br_name} {br.stdout.strip() if br.returncode == 0 else 'missing'}")
        c["refs_digest"] = hashlib.sha256("\n".join(sorted(ref_lines)).encode("utf-8")).hexdigest()
        snap.append((c["canon_id"], c["kind"], c["head"], c["symref"], tuple(sorted(dirty_lines)), c["has_stash"], c["refs_digest"]))
    return copies, snap


def _strict_merge_tree_landed(repo_git_dir: Path, default_sha: str, head_sha: str) -> bool:
    tree_res = run_git_raw("rev-parse", "--verify", f"{default_sha}^{{tree}}", git_dir=repo_git_dir, no_optional_locks=True, check=False)
    if tree_res.returncode != 0:
        return False
    drv_res = run_git_raw("config", "--name-only", "--get-regexp", r"^merge\..*\.driver$", git_dir=repo_git_dir, no_optional_locks=True, check=False)
    opts = ["-c", "merge.renormalize=false", "-c", "merge.union.driver=false"]
    if drv_res.returncode == 0:
        for k in drv_res.stdout.splitlines():
            if k.strip() and "=" not in k:
                opts.extend(["-c", f"{k.strip()}=false"])
    mt = run_git_raw(*opts, "merge-tree", "--write-tree", default_sha, head_sha, git_dir=repo_git_dir, no_optional_locks=True, check=False)
    return mt.returncode == 0 and mt.stdout.splitlines()[0].strip() == tree_res.stdout.strip()


def _is_ancestor(git_dir: Path, tip: str, target: str) -> bool:
    res = run_git_raw("merge-base", "--is-ancestor", tip, target, git_dir=git_dir, no_optional_locks=True, check=False)
    if res.returncode == 0:
        return True
    if res.returncode != 1:
        raise WorkspaceRefusedError("git_command_failed", f"merge-base failed for {tip}: {res.stderr.strip()}")
    return False


def is_landed_in_origin_main(wt: Path, origin_main_sha: str, receipt: LeaseReceipt, *, forge_evidence: dict[str, Any] | None = None, bare_dir: Path | None = None) -> bool:
    """Prove landing via Path A target-branch DAG ancestry or Path B provider-immutable boundary."""
    gdir = bare_dir or wt
    head = run_git(wt, "rev-parse", "--verify", "HEAD", no_optional_locks=True).stdout.strip()
    if origin_main_sha and _is_ancestor(gdir, head, origin_main_sha):
        return True
    if not forge_evidence or not forge_evidence.get("authenticated"):
        return False
    mc = forge_evidence.get("merge_commit_sha") or ""
    if mc and origin_main_sha and _is_ancestor(gdir, mc, origin_main_sha) and _is_ancestor(gdir, head, mc):
        return True
    if forge_evidence.get("immutable_boundary_verified") and head in (forge_evidence.get("immutable_commits") or ()):
        return bool(origin_main_sha and _strict_merge_tree_landed(gdir, origin_main_sha, head))
    return False


def _nested_clone_landed(copy_info: dict[str, Any]) -> bool:
    gcommon = copy_info["active_common"]
    if run_git_raw("remote", "get-url", "origin", git_dir=gcommon, no_optional_locks=True, check=False).returncode != 0:
        return False
    ls = run_git_raw("ls-remote", "--symref", "origin", "HEAD", git_dir=gcommon, no_optional_locks=True, check=False)
    m = re.match(r"^ref:\s+(refs/heads/\S+)\s+HEAD$", ls.stdout.splitlines()[0]) if ls.returncode == 0 and ls.stdout.splitlines() else None
    if not m:
        return False
    ls_t = run_git_raw("ls-remote", "origin", m.group(1), git_dir=gcommon, no_optional_locks=True, check=False)
    if ls_t.returncode != 0 or not ls_t.stdout.strip():
        return False
    orig_sha = ls_t.stdout.split()[0]
    if run_git_raw("cat-file", "-e", f"{orig_sha}^{{commit}}", git_dir=gcommon, no_optional_locks=True, check=False).returncode != 0:
        return False
    tips = [copy_info["head"]]
    rf = run_git_raw("for-each-ref", "--format=%(refname) %(objectname)", git_dir=gcommon, no_optional_locks=True, check=False)
    if rf.returncode != 0:
        return False
    for line in rf.stdout.splitlines():
        parts = line.split()
        if len(parts) == 2 and not parts[0].startswith(("refs/remotes/", "refs/fm/custody/", "refs/fm/quarantine/", "refs/stash")):
            tips.append(parts[1])
    return all(_is_ancestor(gcommon, t, orig_sha) for t in set(tips))


def check_git_custody_safety(
    bare_dir: Path, origin_main_sha: str, receipt: LeaseReceipt, copies: list[dict[str, Any]],
    forge_evidence: dict[str, Any] | None, *, require_auth_merge: bool = True,
) -> tuple[bool, str]:
    """Validate clean trees, matching stashes, and independent landing for parent + every nested copy."""
    parent = next(c for c in copies if c["canon_id"] == "slot:.")
    if parent["dirty_lines"] or parent["has_stash"]:
        return False, "quarantined_dirty"
    for c in copies:
        if c["canon_id"] != "slot:." and (c["dirty_lines"] or c["has_stash"]):
            return False, "quarantined_nested_dirty"
    if not is_landed_in_origin_main(parent["active_wt"], origin_main_sha, receipt, forge_evidence=forge_evidence, bare_dir=bare_dir):
        if forge_evidence and forge_evidence.get("authenticated") and forge_evidence.get("provider") == "forgejo" and not forge_evidence.get("immutable_boundary_verified"):
            return False, "forgejo_merge_boundary_unavailable"
        return False, "quarantined_unlanded"
    for c in copies:
        if c["canon_id"] == "slot:.":
            continue
        if c["common_is_shared_bare"]:
            if not origin_main_sha or not _is_ancestor(bare_dir, c["head"], origin_main_sha):
                return False, "quarantined_nested_unlanded"
        elif not _nested_clone_landed(c):
            return False, "quarantined_nested_unlanded"
    return True, ""


def _write_custody_ref(bare_dir: Path, ref_name: str, sha: str) -> None:
    if os.path.islink(str(bare_dir / ref_name)):
        raise WorkspaceRefusedError("custody_hold_failed", f"symlinked custody ref {ref_name}")
    cur = run_git(bare_dir, "show-ref", "--verify", ref_name, check=False, no_optional_locks=True)
    if cur.returncode == 0:
        if cur.stdout.split()[0] != sha:
            raise WorkspaceRefusedError("custody_hold_failed", f"custody ref {ref_name} mismatch")
    elif run_git(bare_dir, "update-ref", ref_name, sha, "", check=False).returncode != 0:
        raise WorkspaceRefusedError("custody_hold_failed", f"failed creating custody ref {ref_name}")
    for suffix in ("^{commit}", "^{tree}"):
        if run_git(bare_dir, "cat-file", "-e", f"{sha}{suffix}", check=False, no_optional_locks=True).returncode != 0:
            raise WorkspaceRefusedError("custody_hold_failed", f"missing object {sha}{suffix}")


def hold_commits_before_removal(
    bare_dir: Path, bundles_dir: Path, origin_main_sha: str, receipt: LeaseReceipt, copies: list[dict[str, Any]], *, force: bool = False,
) -> tuple[str | None, str | None]:
    """Transfer external nested objects (--no-tags), pin create-only custody refs, and create quarantine bundle on force."""
    held_refs: list[str] = []
    for c in copies:
        if not c["common_is_shared_bare"]:
            ns = f"refs/fm/tmp-xfer/{receipt.task_id}-{receipt.attempt_gen}-{hashlib.sha256(c['canon_id'].encode()).hexdigest()[:8]}"
            refspecs = [f"HEAD:{ns}/HEAD"]
            for idx, ln in enumerate(run_git_raw("for-each-ref", "--format=%(refname)", git_dir=c["active_common"], no_optional_locks=True).stdout.splitlines()):
                rn = ln.strip()
                if rn and not rn.startswith(("refs/remotes/", "refs/fm/", "refs/stash")):
                    refspecs.append(f"+{rn}:{ns}/r{idx}")
            try:
                run_git(bare_dir, "fetch", "--quiet", "--no-tags", str(c["active_common"]), *refspecs)
                for idx, line in enumerate(run_git(bare_dir, "for-each-ref", "--format=%(objectname)", ns, no_optional_locks=True).stdout.splitlines()):
                    oid = line.strip()
                    cref = f"refs/fm/custody/{receipt.task_id}/n-{idx}-{oid[:12]}"
                    _write_custody_ref(bare_dir, cref, oid)
                    held_refs.append(cref)
            finally:
                for rl in run_git(bare_dir, "for-each-ref", "--format=%(refname)", ns, check=False, no_optional_locks=True).stdout.splitlines():
                    run_git(bare_dir, "update-ref", "-d", rl.strip(), check=False)
        else:
            sha = c["head"]
            if sha != receipt.base_sha and (not origin_main_sha or not _is_ancestor(bare_dir, sha, origin_main_sha)):
                slug = sha if c["canon_id"] == "slot:." else f"n-{hashlib.sha256(c['canon_id'].encode()).hexdigest()[:6]}-{sha}"
                cref = f"refs/fm/custody/{receipt.task_id}/{slug}"
                _write_custody_ref(bare_dir, cref, sha)
                held_refs.append(cref)
    if not force:
        return None, None
    p_head = next(c["head"] for c in copies if c["canon_id"] == "slot:.")
    bundles_dir.mkdir(parents=True, exist_ok=True)
    bpath = bundles_dir / f"{receipt.task_id}-g{receipt.attempt_gen}-{p_head[:12]}.bundle"
    btmp = bundles_dir / f".{receipt.task_id}-g{receipt.attempt_gen}-{p_head[:12]}.bundle.tmp"
    qref = f"refs/fm/quarantine/{receipt.task_id}/g{receipt.attempt_gen}-{p_head[:12]}"
    _write_custody_ref(bare_dir, qref, p_head)
    bundle_refs = list(dict.fromkeys([qref, *held_refs]))
    has_orig = bool(origin_main_sha and run_git(bare_dir, "cat-file", "-e", f"{origin_main_sha}^{{commit}}", check=False, no_optional_locks=True).returncode == 0)
    try:
        if not has_orig or run_git(bare_dir, "bundle", "create", str(btmp), *bundle_refs, f"^{origin_main_sha}", check=False).returncode != 0:
            run_git(bare_dir, "bundle", "create", str(btmp), *bundle_refs)
        run_git(bare_dir, "bundle", "verify", str(btmp))
        os.replace(str(btmp), str(bpath))
        fsync_dir(bundles_dir)
    except Exception:
        if os.path.lexists(str(btmp)):
            os.unlink(str(btmp))
        raise
    return qref, str(bpath)


def create_quarantine_bundle_and_ref(bare_dir: Path, bundles_dir: Path, wt: Path, receipt: LeaseReceipt) -> tuple[str, str]:
    """Create and verify Git bundle + pin quarantine ref in bare cache."""
    head = run_git(wt, "rev-parse", "--verify", "HEAD", no_optional_locks=True).stdout.strip()
    qref = f"refs/fm/quarantine/{receipt.task_id}/g{receipt.attempt_gen}-{head[:12]}"
    bpath = bundles_dir / f"{receipt.task_id}-g{receipt.attempt_gen}-{head[:12]}.bundle"
    anc = run_git(wt, "merge-base", "--is-ancestor", receipt.base_sha, head, check=False, no_optional_locks=True)
    if anc.returncode == 0:
        run_git(wt, "bundle", "create", str(bpath), "HEAD", f"^{receipt.base_sha}")
    elif anc.returncode == 1:
        run_git(wt, "bundle", "create", str(bpath), "HEAD")
    else:
        raise WorkspaceRefusedError("git_command_failed", f"merge-base failed on {wt}")
    run_git(bare_dir, "bundle", "verify", str(bpath))
    _write_custody_ref(bare_dir, qref, head)
    return qref, str(bpath)


def finish_reclaimed_cleanup(bare_dir: Path, leases_dir: Path, receipt: LeaseReceipt, *, expected_head: str = "") -> None:
    """Idempotently finish post-commit cleanup: CAS branch delete, slot-scoped admin delete, stage/tmp purge, port release."""
    wt_real = os.path.realpath(receipt.worktree_path) if os.path.lexists(receipt.worktree_path) else os.path.normpath(receipt.worktree_path)
    br_ref = f"refs/heads/{receipt.branch}"
    wt_store = bare_dir / "worktrees"
    with open(bare_dir / ".worktree-add.lock", "a+", encoding="utf-8") as wlk:
        fcntl.flock(wlk.fileno(), fcntl.LOCK_EX)
        try:
            if run_git(bare_dir, "show-ref", "--verify", "--quiet", br_ref, check=False, no_optional_locks=True).returncode == 0:
                if expected_head:
                    run_git(bare_dir, "update-ref", "-d", br_ref, expected_head)
                else:
                    run_git(bare_dir, "branch", "-D", receipt.branch)
            if wt_store.is_dir() and not wt_store.is_symlink():
                ws_fd = open_dir_nofollow(str(wt_store))
                try:
                    ws_dev = os.fstat(ws_fd).st_dev
                    for entry in sorted(os.listdir(ws_fd)):
                        gd_file = wt_store / entry / "gitdir"
                        if not gd_file.is_file() or gd_file.is_symlink():
                            continue
                        gd = gd_file.read_text(encoding="utf-8", errors="replace").strip()
                        if gd in (f"{receipt.worktree_path}/.git", f"{wt_real}/.git") or gd.startswith((f"{receipt.worktree_path}/", f"{wt_real}/")):
                            rmtree_dirfd_confined(ws_fd, entry, expected_dev=ws_dev, make_writable=False)
                finally:
                    os.close(ws_fd)
        finally:
            fcntl.flock(wlk.fileno(), fcntl.LOCK_UN)
    for target_s in [receipt.stage_dir, receipt.worktree_path, receipt.slot_tmpdir]:
        if not target_s or not os.path.lexists(target_s):
            continue
        tp = Path(target_s)
        p_fd = open_dir_nofollow(str(tp.parent))
        try:
            rmtree_dirfd_confined(p_fd, tp.name, expected_dev=os.fstat(p_fd).st_dev, make_writable=False)
        finally:
            os.close(p_fd)
    release_port_reservation(leases_dir, receipt.repo_id, receipt.task_id, receipt.attempt_gen)


def write_slot_env_file(exact_slot: str, mount_dev: int, *, task_id: str, attempt_gen: int, port_base: int, pg_db: str, slot_tmpdir: Path, base_sha: str, worker_token: str = "") -> None:
    slot_env: dict[str, Any] = {"FM_TASK_ID": task_id, "FM_ATTEMPT_GEN": attempt_gen, "PORT_BASE": port_base, "PGDATABASE": pg_db, "TMPDIR": str(slot_tmpdir), "BASE_SHA": base_sha}
    if worker_token:
        slot_env["FM_CUSTODY_TOKEN"] = worker_token
    slot_fd, _ = open_parent_dirfd(exact_slot, expected_dev=mount_dev)
    try:
        write_atomic_dirfd(slot_fd, ".fm-slot-env.json", (json.dumps(slot_env, sort_keys=True) + "\n").encode("utf-8"), expected_dev=mount_dev)
    finally:
        os.close(slot_fd)


def revalidate_dir_tree(resolved_target: str, *, mount_info: MountSnapshot, pre_parent_id: tuple[int, int] | None, proc_mounts_text: str | None, platform_override: str | None, resolve_fn: Any, rollback_fn: Callable[[], None]) -> tuple[int, int]:
    if mount_info.mount_dev is None:
        raise WorkspaceRefusedError("mount_device_changed", f"missing mount device identity for {resolved_target!r}")
    try:
        return revalidate_dir_tree_nofollow(resolved_target, expected_mount_dev=mount_info.mount_dev, expected_parent_identity=pre_parent_id, expected_fstype=mount_info.fstype, plat=platform_override or sys.platform, resolve_fn=resolve_fn, proc_mounts_text=proc_mounts_text)
    except WorkspaceRefusedError:
        rollback_fn()
        raise
