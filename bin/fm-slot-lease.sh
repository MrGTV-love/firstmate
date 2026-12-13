#!/usr/bin/env bash
# Crash-recoverable external worktree slot lease and reaper CLI.
#
# Usage:
#   fm-slot-lease.sh lease [--repo DIR] [--base REF] [--ttl SEC] [--owner-pid PID] [--tmux-pane ID] [--slug SLUG] [--json]
#   fm-slot-lease.sh release (--lease-id ID | --slot PATH) [--repo DIR] [--json]
#   fm-slot-lease.sh reap [--repo DIR] [--json]
#   fm-slot-lease.sh status [--repo DIR] [--json]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CALLER_PPID="${PPID:-0}"

main() {
  exec python3 - "$SCRIPT_DIR" "$CALLER_PPID" "$@" <<'PY'
from __future__ import annotations
import argparse
import errno
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
SCRIPT_DIR = Path(sys.argv[1]).resolve()
FM_HOME = Path(os.environ.get("FM_HOME", str(SCRIPT_DIR.parent))).resolve()
CALLER_PPID = int(sys.argv[2]) if sys.argv[2].isdigit() else 0
CLI_ARGS = sys.argv[3:]
DEFAULT_PRIMARY_POOL = "/Volumes/Mac-HD-extension/treehouse"
DEFAULT_TTL_SECONDS = 0
# measured: value=15 date=2026-12-12 host=Mac-Studio.local margin=7x samples=5 max=2.0745 stopped=0 runaway=hung_external_volume_lsof_scan
LSOF_TIMEOUT_SECONDS = 15
# measured: value=15 date=2026-12-12 host=Mac-Studio.local margin=180x samples=5 max=0.0795 stopped=0 runaway=wedged_local_git_worktree_subcommand
CMD_TIMEOUT_SECONDS = 15
SLUG_RE = re.compile(r"[^A-Za-z0-9._-]+")

def _die(msg: str, code: int = 1) -> None:
    sys.stderr.write(f"fm-slot-lease: refused: {msg}\n")
    raise SystemExit(code)

def _iso_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def _fsync_dir(directory: Path) -> None:
    fd = os.open(str(directory), os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def _ensure_dir_fsync(directory: Path) -> None:
    if directory.is_symlink():
        _die(f"WAL directory path is a symlink: {directory}")
    parent = directory.parent
    created = not directory.exists()
    directory.mkdir(parents=True, exist_ok=True)
    if created and parent.is_dir():
        _fsync_dir(parent)
    _fsync_dir(directory)

def _write_wal_atomic(wal_dir: Path, lease_id: str, record: dict[str, object]) -> Path:
    target = wal_dir / f"{lease_id}.json"
    tmp = wal_dir / f".{lease_id}.json.tmp.{os.getpid()}"
    payload = (json.dumps(record, indent=2, sort_keys=True) + "\n").encode("utf-8")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, payload)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(str(tmp), str(target))
    _fsync_dir(wal_dir)
    return target

def _unlink_wal_fsync(wal_dir: Path, lease_id: str) -> None:
    target = wal_dir / f"{lease_id}.json"
    try:
        os.unlink(str(target))
    except FileNotFoundError:
        return
    _fsync_dir(wal_dir)

def _has_git_ancestor(target: Path, *, include_self: bool = True) -> Path | None:
    norm = Path(os.path.normpath(str(target)))
    parts = norm.parts
    resolved = norm
    for idx in range(len(parts), 0, -1):
        pref = Path(*parts[:idx])
        if os.path.lexists(pref):
            resolved = Path(os.path.realpath(str(pref))).joinpath(*parts[idx:])
            break
    cands = [resolved, *resolved.parents] if include_self else list(resolved.parents)
    for anc in cands:
        if str(anc) == anc.anchor:
            continue
        if os.path.lexists(anc / ".git"):
            return anc
    return None

def _run_git(cwd: Path, args: list[str], *, timeout: int = CMD_TIMEOUT_SECONDS) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
        env.pop(k, None)
    return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, env=env, check=False, timeout=timeout)

def _resolve_repo_context(repo_arg: str | None) -> tuple[Path, Path]:
    base = Path(repo_arg).resolve() if repo_arg else Path.cwd().resolve()
    if not base.is_dir():
        _die(f"repository directory does not exist: {base}")
    cd_proc = _run_git(base, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
    if cd_proc.returncode != 0 or not cd_proc.stdout.strip():
        _die(f"cannot resolve git-common-dir for {base}: {cd_proc.stderr.strip()}")
    common_dir = Path(cd_proc.stdout.strip()).resolve()
    wt_proc = _run_git(base, ["worktree", "list", "--porcelain"])
    if wt_proc.returncode != 0:
        _die(f"cannot list worktrees for {base}: {wt_proc.stderr.strip()}")
    primary: Path | None = None
    for line in wt_proc.stdout.splitlines():
        if line.startswith("worktree "):
            primary = Path(line[9:].strip()).resolve()
            break
    if primary is None or not primary.is_dir():
        _die(f"cannot determine primary checkout for {base}")
    return primary, common_dir

def _load_pool_config() -> tuple[Path, Path, Path]:
    pool_str = os.environ.get("FM_POOL_ROOT", "").strip()
    if not pool_str:
        conf = FM_HOME / "config" / "repair-session" / "repair-session.conf"
        if conf.is_file():
            for line in conf.read_text(encoding="utf-8", errors="replace").splitlines():
                s = line.strip()
                if s.startswith("REPAIR_POOL_ROOT="):
                    val = s.split("=", 1)[1].strip().strip('"').strip("'")
                    if val:
                        pool_str = val
                        break
    primary_pool = Path(pool_str or DEFAULT_PRIMARY_POOL)
    sentinel_str = os.environ.get("FM_TREEHOUSE_SENTINEL", "").strip()
    sentinel = Path(sentinel_str) if sentinel_str else (primary_pool / ".treehouse")
    fb_str = os.environ.get("FM_SLOT_FALLBACK_POOL", "").strip()
    fallback_pool = Path(fb_str) if fb_str else (Path.home() / ".fm-slot-pool")
    return primary_pool, sentinel, fallback_pool

def _treehouse_bin() -> str:
    return os.environ.get("FM_TREEHOUSE_BIN", "treehouse")

def _preflight_treehouse(th_bin: str) -> None:
    if not shutil.which(th_bin) and not os.access(th_bin, os.X_OK):
        _die(f"treehouse binary not found: {th_bin}")
    try:
        # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=212x (treehouse status --help measured 0.0235s)
        st_help = subprocess.run([th_bin, "status", "--help"], capture_output=True, text=True, check=False, timeout=5)
        # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=212x (treehouse return --help measured 0.0235s)
        rt_help = subprocess.run([th_bin, "return", "--help"], capture_output=True, text=True, check=False, timeout=5)
    except (OSError, subprocess.SubprocessError) as exc:
        _die(f"treehouse capability preflight failed: {exc}")
    st_text = (st_help.stdout or "") + (st_help.stderr or "")
    rt_text = (rt_help.stdout or "") + (rt_help.stderr or "")
    if "--json" not in st_text:
        _die(f"{th_bin} status lacks required --json support")
    if "--if-lease-holder" not in rt_text or "--if-lease-id" not in rt_text:
        _die(f"{th_bin} return lacks required --if-lease-holder / --if-lease-id flags")

def _resolve_owner_identity(explicit_pid: int | None, explicit_pane: str | None) -> tuple[int, str]:
    pane = (explicit_pane if explicit_pane is not None else os.environ.get("TMUX_PANE", "")).strip()
    env_pid = os.environ.get("FM_LEASE_OWNER_PID", "").strip()
    if explicit_pid is not None and explicit_pid > 0:
        return explicit_pid, pane
    if env_pid.isdigit() and int(env_pid) > 0:
        return int(env_pid), pane
    if pane:
        try:
            proc = subprocess.run(
                ["tmux", "display-message", "-p", "-t", pane, "#{pane_pid}"],
                capture_output=True,
                text=True,
                check=False,
                # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=224x (local tmux display-message/list-panes measured 0.0223s)
                timeout=5,
            )
            out = proc.stdout.strip()
            if proc.returncode == 0 and out.isdigit() and int(out) > 0:
                return int(out), pane
        except (OSError, subprocess.SubprocessError):
            pass
    if CALLER_PPID > 1:
        return CALLER_PPID, pane
    _die("cannot determine stable owner_pid; pass --owner-pid")
    return 0, pane

def _maybe_test_seam_hook(stage: str) -> None:
    if os.environ.get("FM_TEST_SEAM") != "1":
        return
    hook = os.environ.get("FM_SLOT_LEASE_TEST_CRASH_AT", "").strip()
    if hook == stage:
        os._exit(99)
    if stage == "pause_during_release" and hook == "pause_during_release_fifo":
        ready_fifo = os.environ.get("FM_SLOT_LEASE_TEST_READY_FIFO", "").strip()
        resume_fifo = os.environ.get("FM_SLOT_LEASE_TEST_RESUME_FIFO", "").strip()
        if ready_fifo:
            with open(ready_fifo, "w", encoding="utf-8") as rf:
                rf.write("holding_flock\n")
        if resume_fifo:
            with open(resume_fifo, "r", encoding="utf-8") as wf:
                wf.readline()
        return
    if stage == "pause_during_release" and hook.startswith("pause_during_release_ms:"):
        ms = int(hook.split(":", 1)[1])
        marker = os.environ.get("FM_SLOT_LEASE_TEST_PAUSE_MARKER", "").strip()
        if marker:
            Path(marker).write_text("holding_flock\n", encoding="utf-8")
        time.sleep(ms / 1000.0)

def _record_sentinel_marker(common_dir: Path, sentinel: Path) -> None:
    marker = common_dir / "treehouse-sentinel"
    s_str = str(sentinel)
    existing: list[str] = []
    if marker.is_file():
        existing = [ln.strip() for ln in marker.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
    if s_str not in existing:
        existing.append(s_str)
        marker.write_text("\n".join(existing) + "\n", encoding="utf-8")

def _check_pid_terminated(pid: int) -> tuple[bool, str]:
    if pid <= 1:
        return False, "invalid_owner_pid"
    try:
        os.kill(pid, 0)
        return False, "owner_pid_alive"
    except PermissionError:
        return False, "owner_pid_eperm_alive"
    except ProcessLookupError:
        pass
    except OSError as exc:
        if exc.errno != errno.ESRCH:
            return False, f"kill_error:{exc.errno}"
    try:
        ps_proc = subprocess.run(
            ["ps", "-p", str(pid), "-o", "pid="],
            capture_output=True,
            text=True,
            check=False,
            # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=204x (ps -p <pid> -o pid= measured 0.0245s)
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return False, "ps_probe_failed"
    if ps_proc.returncode not in (0, 1):
        return False, f"ps_probe_rc_{ps_proc.returncode}"
    if ps_proc.stdout.strip():
        return False, "owner_pid_ps_alive"
    return True, "owner_pid_terminated"

def _tmux_server_absent(stderr: str) -> bool:
    low = stderr.lower()
    return any(tok in low for tok in ("no server running", "error connecting to", "no such file or directory"))

def _check_tmux_pane_terminated(pane: str) -> tuple[bool, str]:
    if not pane:
        return True, "no_tmux_pane"
    try:
        proc = subprocess.run(
            ["tmux", "list-panes", "-a", "-F", "#{pane_id}"],
            capture_output=True,
            text=True,
            check=False,
            # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=224x (tmux list-panes -a measured 0.0223s)
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return False, "tmux_probe_failed"
    if proc.returncode != 0:
        if _tmux_server_absent(proc.stderr or ""):
            return True, "tmux_server_absent"
        return False, "tmux_probe_error"
    panes = {ln.strip() for ln in proc.stdout.splitlines() if ln.strip()}
    if pane in panes:
        return False, "tmux_pane_alive"
    return True, "tmux_pane_terminated"

def _check_slot_unoccupied(slot_path: Path) -> tuple[bool, str]:
    if not slot_path.exists() and not slot_path.is_symlink():
        return True, "slot_absent"
    slot_real = Path(os.path.realpath(str(slot_path)))
    try:
        lsof_proc = subprocess.run(
            ["lsof", "-nP", "-w", "+D", str(slot_real)],
            capture_output=True,
            text=True,
            check=False,
            timeout=LSOF_TIMEOUT_SECONDS,
        )
    except (OSError, subprocess.SubprocessError):
        return False, "liveness_unknown_lsof_error"
    if lsof_proc.returncode not in (0, 1) or lsof_proc.stdout.strip() != "" or lsof_proc.stderr.strip() != "":
        return False, "liveness_unknown_lsof_busy_or_failed"
    if shutil.which("tmux"):
        try:
            tm_proc = subprocess.run(
                ["tmux", "list-panes", "-a", "-F", "#{pane_current_path}"],
                capture_output=True,
                text=True,
                check=False,
                # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=224x (tmux list-panes -a measured 0.0223s)
                timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            return False, "liveness_unknown_tmux_cwd_error"
        if tm_proc.returncode != 0 and not _tmux_server_absent(tm_proc.stderr or ""):
            return False, "liveness_unknown_tmux_cwd_rc"
        if tm_proc.returncode == 0:
            for raw in tm_proc.stdout.splitlines():
                p = raw.strip()
                if not p:
                    continue
                pr = Path(os.path.realpath(p))
                if pr == slot_real or slot_real in pr.parents:
                    return False, "occupied_tmux_cwd"
    return True, "unoccupied"

def _check_clean_and_merged(primary_repo: Path, slot_path: Path, base_ref: str) -> tuple[bool, str]:
    if not slot_path.exists():
        return True, "slot_absent"
    st = _run_git(slot_path, ["status", "--porcelain", "--untracked-files=all"])
    if st.returncode != 0:
        return False, "git_status_failed"
    if st.stdout.strip():
        return False, "dirty_worktree"
    hd = _run_git(slot_path, ["rev-parse", "HEAD"])
    if hd.returncode != 0 or not hd.stdout.strip():
        return False, "head_unresolvable"
    anc = _run_git(primary_repo, ["merge-base", "--is-ancestor", hd.stdout.strip(), base_ref])
    if anc.returncode != 0:
        return False, f"unmerged_into_{base_ref}"
    return True, "clean_and_merged"

def _query_treehouse_status(primary_repo: Path, pool_root: Path) -> tuple[bool, list[dict[str, object]], str]:
    th_bin = _treehouse_bin()
    _preflight_treehouse(th_bin)
    try:
        proc = subprocess.run(
            [th_bin, "status", "--root", str(pool_root), "--json"],
            cwd=str(primary_repo),
            capture_output=True,
            text=True,
            check=False,
            # measured: value=30 date=2026-12-12 host=Mac-Studio.local margin=143x (treehouse status --json measured 0.2090s on external SSD pool)
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return False, [], f"treehouse_status_exec_error:{exc}"
    if proc.returncode != 0:
        return False, [], f"treehouse_status_rc_{proc.returncode}"
    raw_out = (proc.stdout or "").strip()
    if not raw_out:
        return False, [], "treehouse_status_empty_stdout"
    try:
        parsed = json.loads(raw_out)
    except json.JSONDecodeError:
        return False, [], "treehouse_status_invalid_json"
    if isinstance(parsed, dict):
        key = "worktrees" if "worktrees" in parsed else ("slots" if "slots" in parsed else "")
        if not key or not isinstance(parsed[key], list) or not all(isinstance(x, dict) for x in parsed[key]):
            return False, [], "treehouse_status_bad_shape"
        return True, list(parsed[key]), "ok"
    if isinstance(parsed, list) and all(isinstance(x, dict) for x in parsed):
        return True, parsed, "ok"
    return False, [], "treehouse_status_bad_type"

def _entry_fields(item: dict[str, object]) -> tuple[str, str, str]:
    p = str(item.get("path") or item.get("worktree") or "")
    holder = str(item.get("lease_holder") or item.get("holder") or "")
    lid = str(item.get("lease_id") or item.get("id") or "")
    return (os.path.realpath(p) if p else ""), holder, lid

def _retire_worktree_and_branch(
    primary_repo: Path,
    wal_dir: Path,
    rec: dict[str, object],
) -> tuple[bool, str]:
    lease_id = str(rec["lease_id"])
    pool_kind = str(rec.get("pool_kind", "fallback"))
    base_ref = str(rec.get("base_ref") or "origin/main")
    branch = str(rec.get("branch") or "")
    holder = str(rec.get("holder") or f"fm-slot-{lease_id}")
    slot_str = str(rec.get("slot_path") or "")
    stage = str(rec.get("release_stage") or "worktree_remove")
    _maybe_test_seam_hook("pause_during_release")
    if rec.get("status") != "releasing":
        rec = {**rec, "status": "releasing", "release_stage": "worktree_remove", "updated_at": _iso_now()}
        _write_wal_atomic(wal_dir, lease_id, rec)
        stage = "worktree_remove"
    th_items: list[dict[str, object]] = []
    pool_root = Path(str(rec.get("pool_root") or DEFAULT_PRIMARY_POOL))
    if pool_kind == "treehouse":
        sentinel = Path(str(rec.get("sentinel") or ""))
        if not sentinel.is_dir():
            return False, "sentinel_unmounted_preserved"
        ok_st, th_items, st_err = _query_treehouse_status(primary_repo, pool_root)
        if not ok_st:
            return False, st_err
    if stage == "worktree_remove":
        exp_sha = str(rec.get("expected_branch_sha") or rec.get("base_sha") or "")
        if pool_kind == "treehouse":
            slot_real = os.path.realpath(slot_str) if slot_str else ""
            matched: tuple[str, str, str, str] | None = None
            reassigned = False
            for item in th_items:
                ip, ih, ilid = _entry_fields(item)
                ibr = str(item.get("branch") or "")
                if ih == holder:
                    matched = (ip, ih, ilid, ibr)
                    break
                if slot_real and ip == slot_real and ih and ih != holder:
                    reassigned = True
            if reassigned:
                return False, "slot_reassigned_holder_mismatch"
            if matched is not None and matched[0]:
                if branch and matched[3] and matched[3] != branch:
                    return False, "slot_reassigned_branch_mismatch"
                m_path = Path(matched[0])
                unocc, u_why = _check_slot_unoccupied(m_path)
                if not unocc:
                    return False, u_why
                cm_ok, cm_why = _check_clean_and_merged(primary_repo, m_path, base_ref)
                if not cm_ok:
                    return False, cm_why
                hd_m = _run_git(m_path, ["rev-parse", "HEAD"])
                if hd_m.returncode == 0 and hd_m.stdout.strip():
                    exp_sha = hd_m.stdout.strip()
                cmd = [_treehouse_bin(), "return", str(m_path), "--root", str(pool_root), "--if-clean", "--if-lease-holder", holder]
                rec_th_id = str(rec.get("treehouse_lease_id") or matched[2] or "")
                if rec_th_id:
                    cmd.extend(["--if-lease-id", rec_th_id])
                # measured: value=60 date=2026-12-12 host=Mac-Studio.local margin=17x (treehouse return of an external pool copy measured 3.44s per fm-skipped-copy-lib.sh)
                ret = subprocess.run(cmd, cwd=str(primary_repo), capture_output=True, text=True, check=False, timeout=60)
                if ret.returncode != 0:
                    return False, f"treehouse_return_failed_rc_{ret.returncode}"
            elif slot_real and Path(slot_real).exists():
                cur_th_br = _run_git(Path(slot_real), ["branch", "--show-current"])
                if branch and cur_th_br.returncode == 0 and cur_th_br.stdout.strip() == branch:
                    return False, "treehouse_slot_still_present_unmatched"
        else:
            if slot_str:
                slot_p = Path(slot_str)
                if slot_p.exists() or slot_p.is_symlink():
                    gd_p = _run_git(slot_p, ["rev-parse", "--path-format=absolute", "--git-dir"])
                    cur_br = _run_git(slot_p, ["branch", "--show-current"])
                    if gd_p.returncode != 0 or not gd_p.stdout.strip():
                        return False, "slot_gitdir_unresolvable"
                    locked_f = Path(gd_p.stdout.strip()) / "locked"
                    if locked_f.is_file():
                        l_reason = locked_f.read_text(encoding="utf-8", errors="replace").strip()
                        if l_reason and l_reason != holder:
                            return False, "slot_reassigned_lock_mismatch"
                    if branch and (cur_br.returncode != 0 or cur_br.stdout.strip() != branch):
                        return False, "slot_reassigned_branch_mismatch"
                    unocc, u_why = _check_slot_unoccupied(slot_p)
                    if not unocc:
                        return False, u_why
                    cm_ok, cm_why = _check_clean_and_merged(primary_repo, slot_p, base_ref)
                    if not cm_ok:
                        return False, cm_why
                    hd_f = _run_git(slot_p, ["rev-parse", "HEAD"])
                    if hd_f.returncode == 0 and hd_f.stdout.strip():
                        exp_sha = hd_f.stdout.strip()
                    ul = _run_git(primary_repo, ["worktree", "unlock", str(slot_p)])
                    if ul.returncode != 0 and "is not locked" not in (ul.stderr or "").lower():
                        return False, f"worktree_unlock_failed:{ul.stderr.strip()}"
                    rm = _run_git(primary_repo, ["worktree", "remove", str(slot_p)])
                    if rm.returncode != 0 and slot_p.exists():
                        return False, f"worktree_remove_failed:{rm.stderr.strip()}"
        rec = {**rec, "status": "releasing", "release_stage": "branch_delete", "expected_branch_sha": exp_sha, "updated_at": _iso_now()}
        _write_wal_atomic(wal_dir, lease_id, rec)
        _maybe_test_seam_hook("releasing_post_remove")
    if branch and rec.get("branch_owned", True) is not False:
        ref_chk = _run_git(primary_repo, ["rev-parse", "--verify", f"refs/heads/{branch}"])
        if ref_chk.returncode == 0 and ref_chk.stdout.strip():
            cur_ref_sha = ref_chk.stdout.strip()
            exp_b_sha = str(rec.get("expected_branch_sha") or rec.get("base_sha") or "")
            wt_ls = _run_git(primary_repo, ["worktree", "list", "--porcelain"])
            if wt_ls.returncode != 0 or f"branch refs/heads/{branch}" in wt_ls.stdout.splitlines():
                return False, "branch_reassigned_checked_out"
            if not exp_b_sha or cur_ref_sha != exp_b_sha:
                return False, "branch_reassigned_sha_mismatch"
            br_del = _run_git(primary_repo, ["branch", "-d", branch])
            if br_del.returncode != 0:
                return False, f"branch_delete_held:{br_del.stderr.strip()}"
    _unlink_wal_fsync(wal_dir, lease_id)
    return True, "released"

def _load_all_wals(wal_dir: Path) -> list[dict[str, object]]:
    records: list[dict[str, object]] = []
    if not wal_dir.is_dir():
        return records
    for p in sorted(wal_dir.glob("*.json")):
        if p.name.startswith("."):
            continue
        try:
            obj = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(obj, dict) and "lease_id" in obj:
                records.append(obj)
        except (OSError, json.JSONDecodeError):
            continue
    return records

def _do_lease(args: argparse.Namespace, primary_repo: Path, common_dir: Path, wal_dir: Path) -> int:
    primary_pool, sentinel, fallback_pool = _load_pool_config()
    owner_pid, tmux_pane = _resolve_owner_identity(args.owner_pid, args.tmux_pane)
    base_ref = args.base
    base_proc = _run_git(primary_repo, ["rev-parse", "--verify", f"{base_ref}^{{commit}}"])
    if base_proc.returncode != 0 or not base_proc.stdout.strip():
        _die(f"cannot resolve --base {base_ref!r} in {primary_repo}: {base_proc.stderr.strip()}")
    base_sha = base_proc.stdout.strip()
    lease_id = str(uuid.uuid4())
    holder = f"fm-slot-{lease_id}"
    repo_slug = SLUG_RE.sub("-", primary_repo.name).strip("-") or "repo"
    topic_slug = SLUG_RE.sub("-", args.slug or "work").strip("-") or "work"
    branch = args.branch or f"repair/session-{topic_slug}-{lease_id[:8]}"
    branch_owned = (_run_git(primary_repo, ["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"]).returncode != 0)
    now_epoch = int(time.time())
    force_fb = os.environ.get("FM_SLOT_FORCE_FALLBACK", "").strip() == "1"
    use_treehouse = (not force_fb) and sentinel.is_dir()
    if use_treehouse:
        th_bin = _treehouse_bin()
        _preflight_treehouse(th_bin)
        if _has_git_ancestor(primary_pool, include_self=True) is not None:
            _die(f"Treehouse pool root {primary_pool} resides inside a git checkout")
        _record_sentinel_marker(common_dir, sentinel)
        rec: dict[str, object] = {
            "schema": "fm-slot-lease.v1",
            "lease_id": lease_id,
            "status": "creating",
            "pool_kind": "treehouse",
            "pool_root": str(primary_pool),
            "sentinel": str(sentinel),
            "slot_path": "",
            "treehouse_lease_id": "",
            "holder": holder,
            "branch": branch,
            "branch_owned": branch_owned,
            "base_ref": base_ref,
            "base_sha": base_sha,
            "owner_pid": owner_pid,
            "tmux_pane": tmux_pane,
            "created_at": _iso_now(),
            "created_epoch": now_epoch,
            "ttl": args.ttl,
        }
        _write_wal_atomic(wal_dir, lease_id, rec)
        th_base = base_ref.removeprefix("refs/remotes/origin/").removeprefix("origin/")
        th_proc = subprocess.run(
            [th_bin, "get", "--root", str(primary_pool), "--lease", "--json", "--lease-holder", holder, "--base", th_base, "-b", branch],
            cwd=str(primary_repo),
            capture_output=True,
            text=True,
            check=False,
            # measured: value=120 date=2026-12-12 host=Mac-Studio.local margin=34x (treehouse get --lease checkout on external volume measured 3.5s)
            timeout=120,
        )
        if th_proc.returncode != 0:
            _retire_worktree_and_branch(primary_repo, wal_dir, rec)
            _die(f"treehouse get --lease failed (rc={th_proc.returncode}): {th_proc.stderr.strip()}")
        try:
            th_json = json.loads(th_proc.stdout.strip())
        except json.JSONDecodeError:
            _die(f"treehouse get --lease returned non-JSON stdout: {th_proc.stdout!r}")
        slot_raw = str(th_json.get("path") or th_json.get("worktree") or "")
        th_lid = str(th_json.get("lease_id") or th_json.get("id") or "")
        if not slot_raw:
            _die("treehouse get --lease JSON omitted slot path")
        slot_path = Path(os.path.realpath(slot_raw))
        if _has_git_ancestor(slot_path, include_self=False) is not None:
            _die(f"allocated Treehouse slot {slot_path} is nested inside a git checkout")
        _maybe_test_seam_hook("creating_post_add")
        rec = {**rec, "status": "active", "slot_path": str(slot_path), "treehouse_lease_id": th_lid, "updated_at": _iso_now()}
        _write_wal_atomic(wal_dir, lease_id, rec)
    else:
        anc = _has_git_ancestor(fallback_pool, include_self=True)
        if anc is not None:
            _die(
                f"fallback pool root {fallback_pool} resides inside git checkout {anc}; "
                "set FM_SLOT_FALLBACK_POOL to an external non-git directory"
            )
        ws_root = fallback_pool / "workspaces" / repo_slug
        ws_root.mkdir(parents=True, exist_ok=True)
        slot_path = (ws_root / f"slot-{lease_id[:12]}").resolve()
        rec = {
            "schema": "fm-slot-lease.v1",
            "lease_id": lease_id,
            "status": "creating",
            "pool_kind": "fallback",
            "pool_root": str(fallback_pool.resolve()),
            "sentinel": "",
            "slot_path": str(slot_path),
            "treehouse_lease_id": "",
            "holder": holder,
            "branch": branch,
            "branch_owned": branch_owned,
            "base_ref": base_ref,
            "base_sha": base_sha,
            "owner_pid": owner_pid,
            "tmux_pane": tmux_pane,
            "created_at": _iso_now(),
            "created_epoch": now_epoch,
            "ttl": args.ttl,
        }
        _write_wal_atomic(wal_dir, lease_id, rec)
        add_proc = _run_git(
            primary_repo,
            ["worktree", "add", "--lock", "--reason", holder, "-b", branch, str(slot_path), base_sha],
            # measured: value=120 date=2026-12-12 host=Mac-Studio.local margin=35x (large-worktree git worktree add checkout measured 3.4s on APFS SSD)
            timeout=120,
        )
        if add_proc.returncode != 0:
            _retire_worktree_and_branch(primary_repo, wal_dir, rec)
            _die(f"fallback git worktree add failed: {add_proc.stderr.strip()}")
        _maybe_test_seam_hook("creating_post_add")
        rec = {**rec, "status": "active", "slot_path": str(os.path.realpath(str(slot_path))), "updated_at": _iso_now()}
        _write_wal_atomic(wal_dir, lease_id, rec)
    if args.json:
        sys.stdout.write(json.dumps(rec, sort_keys=True) + "\n")
    else:
        sys.stdout.write(str(rec["slot_path"]) + "\n")
    return 0

def _do_release(args: argparse.Namespace, primary_repo: Path, wal_dir: Path) -> int:
    records = _load_all_wals(wal_dir)
    target_rec: dict[str, object] | None = None
    want_slot = os.path.realpath(args.slot) if args.slot else ""
    for rec in records:
        if args.lease_id and str(rec.get("lease_id")) == args.lease_id:
            target_rec = rec
            break
        rec_slot = str(rec.get("slot_path") or "")
        if want_slot and rec_slot and os.path.realpath(rec_slot) == want_slot:
            target_rec = rec
            break
    if target_rec is None:
        _die(f"no tracked slot lease matches lease_id={args.lease_id!r} slot={args.slot!r}")
    ok, why = _retire_worktree_and_branch(primary_repo, wal_dir, target_rec)
    out = {"ok": ok, "lease_id": target_rec["lease_id"], "result": why}
    if args.json:
        sys.stdout.write(json.dumps(out, sort_keys=True) + "\n")
    elif not ok:
        _die(f"release held for lease {target_rec['lease_id']}: {why}")
    else:
        sys.stdout.write(f"released {target_rec['lease_id']}\n")
    return 0 if ok else 1

def _do_reap(args: argparse.Namespace, primary_repo: Path, wal_dir: Path) -> int:
    primary_pool, sentinel, fallback_pool = _load_pool_config()
    now_epoch = int(time.time())
    records = _load_all_wals(wal_dir)
    reaped: list[str] = []
    held: list[dict[str, object]] = []
    known_holders = {str(r.get("holder") or "") for r in records}
    known_fb_paths = {os.path.realpath(str(r.get("slot_path"))) for r in records if r.get("slot_path")}
    for rec in records:
        lid = str(rec["lease_id"])
        st = str(rec.get("status") or "")
        owner_pid = int(rec.get("owner_pid") or 0)
        tmux_pane = str(rec.get("tmux_pane") or "")
        created_ep = int(rec.get("created_epoch") or 0)
        ttl = int(rec.get("ttl") or DEFAULT_TTL_SECONDS)
        if st == "releasing":
            ok, why = _retire_worktree_and_branch(primary_repo, wal_dir, rec)
            if ok:
                reaped.append(lid)
            else:
                held.append({"lease_id": lid, "status": st, "reason": why})
            continue
        pid_dead, pid_why = _check_pid_terminated(owner_pid)
        pane_dead, pane_why = _check_tmux_pane_terminated(tmux_pane)
        if st == "creating":
            if not (pid_dead and pane_dead):
                held.append({"lease_id": lid, "status": st, "reason": f"creator_alive:{pid_why}:{pane_why}"})
                continue
            ok, why = _retire_worktree_and_branch(primary_repo, wal_dir, rec)
            if ok:
                reaped.append(lid)
            else:
                held.append({"lease_id": lid, "status": st, "reason": why})
            continue
        if ttl > 0 and now_epoch < created_ep + ttl:
            held.append({"lease_id": lid, "status": st, "reason": "ttl_active"})
            continue
        if not (pid_dead and pane_dead):
            held.append({"lease_id": lid, "status": st, "reason": f"owner_alive:{pid_why}:{pane_why}"})
            continue
        ok, why = _retire_worktree_and_branch(primary_repo, wal_dir, rec)
        if ok:
            reaped.append(lid)
        else:
            held.append({"lease_id": lid, "status": st, "reason": why})
    unknown_preserved: list[dict[str, str]] = []
    repo_slug = SLUG_RE.sub("-", primary_repo.name).strip("-") or "repo"
    fb_ws = fallback_pool / "workspaces" / repo_slug
    if fb_ws.is_dir():
        for entry in sorted(fb_ws.iterdir()):
            er = os.path.realpath(str(entry))
            if er not in known_fb_paths:
                unknown_preserved.append({"kind": "fallback_directory", "path": er, "reason": "unknown_provenance_preserved"})
    force_fb = os.environ.get("FM_SLOT_FORCE_FALLBACK", "").strip() == "1"
    if (not force_fb) and sentinel.is_dir() and (shutil.which(_treehouse_bin()) or os.access(_treehouse_bin(), os.X_OK)):
        ok_st, items, _ = _query_treehouse_status(primary_repo, primary_pool)
        if ok_st:
            for item in items:
                if not isinstance(item, dict):
                    continue
                ip, ih, _ = _entry_fields(item)
                if ih and ih not in known_holders:
                    unknown_preserved.append({"kind": "treehouse_holder", "holder": ih, "path": ip, "reason": "unknown_provenance_preserved"})
    report = {"reaped": reaped, "held": held, "unknown_provenance_preserved": unknown_preserved}
    if args.json:
        sys.stdout.write(json.dumps(report, sort_keys=True) + "\n")
    else:
        sys.stdout.write(f"reaped={len(reaped)} held={len(held)} unknown_preserved={len(unknown_preserved)}\n")
    return 0

def _do_status(args: argparse.Namespace, wal_dir: Path) -> int:
    records = _load_all_wals(wal_dir)
    if args.json:
        sys.stdout.write(json.dumps({"leases": records}, sort_keys=True) + "\n")
    else:
        for r in records:
            sys.stdout.write(
                f"{r.get('lease_id')}\t{r.get('status')}\t{r.get('pool_kind')}\t{r.get('slot_path')}\towner_pid={r.get('owner_pid')}\n"
            )
    return 0

def py_main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="fm-slot-lease.sh")
    sub = parser.add_subparsers(dest="action", required=True)
    p_lease = sub.add_parser("lease")
    p_lease.add_argument("--repo", default=None)
    p_lease.add_argument("--base", default="origin/main")
    p_lease.add_argument("--ttl", type=int, default=DEFAULT_TTL_SECONDS)
    p_lease.add_argument("--owner-pid", type=int, default=None)
    p_lease.add_argument("--tmux-pane", default=None)
    p_lease.add_argument("--slug", default="work")
    p_lease.add_argument("--branch", default=None)
    p_lease.add_argument("--json", action="store_true")
    p_rel = sub.add_parser("release")
    p_rel.add_argument("--repo", default=None)
    p_rel.add_argument("--lease-id", default=None)
    p_rel.add_argument("--slot", default=None)
    p_rel.add_argument("--json", action="store_true")
    p_reap = sub.add_parser("reap")
    p_reap.add_argument("--repo", default=None)
    p_reap.add_argument("--json", action="store_true")
    p_stat = sub.add_parser("status")
    p_stat.add_argument("--repo", default=None)
    p_stat.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    if args.action == "release" and not args.lease_id and not args.slot:
        _die("release requires --lease-id or --slot", code=2)
    primary_repo, common_dir = _resolve_repo_context(args.repo)
    wal_dir = common_dir / "fm-slot-leases"
    _ensure_dir_fsync(wal_dir)
    lock_path = wal_dir / ".leases.lock"
    lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        if args.action == "lease":
            return _do_lease(args, primary_repo, common_dir, wal_dir)
        if args.action == "release":
            return _do_release(args, primary_repo, wal_dir)
        if args.action == "reap":
            return _do_reap(args, primary_repo, wal_dir)
        return _do_status(args, wal_dir)
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)
raise SystemExit(py_main(CLI_ARGS))
PY
}

main "$@"
