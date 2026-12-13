#!/usr/bin/env python3
"""Shared kernel-protected readiness custody helpers for guard readiness and auto-review.

Owns symlink-free directory/tree verification (O_NOFOLLOW), non-blocking regular-file
reads, atomic read-only writes, non-blocking per-task readiness flock coordination,
staging pack promotion, uncommitted same-head snapshot retirement with rollback,
and snapshot/ledger PASS custody checks.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess
import sys

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$")
PR_URL_RE = re.compile(r"^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)/?$")
_HELD_READINESS_LOCKS = set()


def _reject_nonstandard_json_constant(token):
    raise ValueError(f"non-standard JSON constant {token!r} is not allowed")


def _reject_duplicate_json_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON object key {key!r}")
        obj[key] = val
    return obj


def strict_json_loads(text):
    """Parse strict RFC 8259 JSON, rejecting duplicate keys and NaN/Infinity constants."""
    return json.loads(
        text,
        object_pairs_hook=_reject_duplicate_json_keys,
        parse_constant=_reject_nonstandard_json_constant,
    )


def _clean_git_env():
    strip_exact = {
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
    }
    env = {k: v for k, v in os.environ.items() if k not in strip_exact and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))}
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    return env


def _git_run(repo_dir, *args):
    return subprocess.run(["git", "-C", str(repo_dir), *args], capture_output=True, text=True, check=False, env=_clean_git_env())


def read_regular_file_stat(path):
    """Open regular non-symlink file via O_NOFOLLOW|O_NONBLOCK and return (bytes, mtime, mtime_ns)."""
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError as exc:
        raise OSError(f"{path} cannot be opened as a regular non-symlink file ({exc.strerror or exc})") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"{path} is not a regular file")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            data = stream.read()
        return data, info.st_mtime, info.st_mtime_ns
    finally:
        if fd >= 0:
            os.close(fd)


def read_regular_file(path):
    """Read regular non-symlink file and return (bytes, mtime)."""
    data, mtime, _ = read_regular_file_stat(path)
    return data, mtime


def read_regular_file_nonblocking(path):
    """Read regular non-symlink file; return (status, bytes, stat_result) with status ok|absent|fifo|bad."""
    if not os.path.lexists(str(path)):
        return "absent", None, None
    try:
        st0 = os.lstat(str(path))
    except OSError:
        return "bad", None, None
    if stat.S_ISLNK(st0.st_mode):
        return "bad", None, None
    if stat.S_ISFIFO(st0.st_mode):
        return "fifo", None, None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = -1
    try:
        fd = os.open(str(path), flags)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return ("fifo" if stat.S_ISFIFO(st.st_mode) else "bad"), None, None
        with os.fdopen(fd, "rb", closefd=True) as fh:
            fd = -1
            data = fh.read()
        return "ok", data, st
    except OSError:
        return "bad", None, None
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def atomic_write_readonly(path, content_bytes, mode=0o444):
    """Atomically write exclusive temp file and replace path with read-only permissions."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.exists() and not path.is_symlink():
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(content_bytes)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if fd >= 0:
            os.close(fd)
        if tmp.exists():
            try:
                os.unlink(tmp)
            except OSError:
                pass


def append_ledger_json_entry(path, new_entry):
    """Append one JSON entry to a read-only readiness ledger file atomically."""
    path = Path(path)
    entries = []
    if os.path.lexists(str(path)):
        st = os.lstat(str(path))
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise OSError(f"{path} is not a regular non-symlink file")
        loaded = json.loads(path.read_text(encoding="utf-8"))
        entries = list(loaded.get("entries") if isinstance(loaded, dict) else loaded)
    entries.append(new_entry)
    payload = (json.dumps({"entries": entries}, indent=2, sort_keys=True) + "\n").encode("utf-8")
    atomic_write_readonly(path, payload, mode=0o444)


def is_symlink_free_dir(path, root_boundary=None):
    """Verify path exists as a directory with zero symlink components from root_boundary downward."""
    p = Path(os.path.abspath(str(path)))
    stop = Path(os.path.abspath(str(root_boundary))) if root_boundary else None
    cur = p
    chain = []
    while True:
        chain.append(cur)
        if (stop is not None and cur == stop) or cur.parent == cur:
            break
        cur = cur.parent
    for comp in reversed(chain):
        try:
            st = os.lstat(str(comp))
        except OSError as exc:
            return False, f"{comp} is unreadable or absent ({exc})"
        if stat.S_ISLNK(st.st_mode):
            if sys.platform == "darwin" and str(comp) in ("/var", "/tmp"):
                continue
            return False, f"{comp} is a symlink"
        if not stat.S_ISDIR(st.st_mode):
            return False, f"{comp} is not a directory"
    return True, None


def scan_tree_no_symlinks(dir_path):
    """Verify directory and nested entries are regular non-symlink files/dirs via O_NOFOLLOW os.scandir(dir_fd)."""
    flags_dir = os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)

    def _walk_fd(cur_fd, rel):
        try:
            with os.scandir(cur_fd) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError as exc:
            return f"{rel} unreadable ({exc})"
        for entry in entries:
            child_rel = f"{rel}/{entry.name}" if rel else entry.name
            try:
                if entry.is_symlink():
                    return f"{child_rel} must not be a symlink"
                if entry.is_dir(follow_symlinks=False):
                    sub_fd = os.open(entry.name, flags_dir, dir_fd=cur_fd)
                    try:
                        sub_err = _walk_fd(sub_fd, child_rel)
                    finally:
                        os.close(sub_fd)
                    if sub_err:
                        return sub_err
                elif not entry.is_file(follow_symlinks=False):
                    return f"{child_rel} is not a regular file or directory"
            except OSError as exc:
                return f"{child_rel} custody check failed ({exc})"
        return None

    try:
        root_fd = os.open(str(dir_path), flags_dir)
    except OSError as exc:
        return f"{dir_path} must be a non-symlink directory ({exc})"
    try:
        return _walk_fd(root_fd, Path(dir_path).name)
    finally:
        os.close(root_fd)


def chmod_rmtree_no_symlinks(dir_path):
    """Remove a symlink-free directory tree whose read-only regular files may be 0444."""
    p = Path(dir_path)
    if not os.path.lexists(str(p)):
        return
    if os.path.islink(str(p)):
        p.unlink(missing_ok=True)
        return
    for walk_root, dirs, _ in os.walk(str(p), topdown=True, followlinks=False):
        if os.path.islink(walk_root):
            continue
        try:
            os.chmod(walk_root, 0o700)
        except OSError:
            pass
        for dn in dirs:
            dp = os.path.join(walk_root, dn)
            if not os.path.islink(dp):
                try:
                    os.chmod(dp, 0o700)
                except OSError:
                    pass
    shutil.rmtree(str(p), ignore_errors=True)


def load_ledger_rows_for_pr(state_dir, pr_url):
    """Load non-symlink review-records.jsonl rows matching pr_url."""
    ledger_path = Path(state_dir) / "review-records.jsonl"
    if not os.path.lexists(str(ledger_path)):
        return [], None
    try:
        raw, _ = read_regular_file(ledger_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return None, f"review-records.jsonl unreadable: {exc}"
    canon = pr_url.rstrip("/")
    rows = []
    for ln in text.splitlines():
        if not ln.strip():
            continue
        try:
            obj = strict_json_loads(ln)
        except ValueError as exc:
            return None, f"review-records.jsonl malformed row: {exc}"
        if not isinstance(obj, dict):
            return None, "review-records.jsonl non-object row"
        if str(obj.get("pr", "")).rstrip("/") == canon:
            rows.append(obj)
    return rows, None


def gh_pr_view_live(pr_url):
    """Query live PR head/base metadata via gh pr view."""
    gh_bin = os.environ.get("FM_PR_GH_BIN") or "gh"
    proc = subprocess.run(
        [gh_bin, "pr", "view", pr_url, "--json", "state,isDraft,mergeStateStatus,headRefOid,baseRefOid"],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        return None, f"gh pr view failed for {pr_url}: {(proc.stderr or proc.stdout).strip()[:160]}"
    try:
        view = strict_json_loads(proc.stdout)
    except ValueError as exc:
        return None, f"gh pr view returned invalid JSON: {exc}"
    if not isinstance(view, dict) or not COMMIT_SHA_RE.match(str(view.get("headRefOid", ""))):
        return None, "gh pr view missing valid headRefOid"
    return view, None


def load_committed_revoked_pending(rv_dir, sha):
    """Load <sha>.committed.json, <sha>.revoked.json, and <sha>.pending.*.json transaction sets."""
    committed_pairs = set()
    committed_p = rv_dir / f"{sha}.committed.json"
    if os.path.lexists(str(committed_p)):
        try:
            cb, _ = read_regular_file(committed_p)
            cobj = strict_json_loads(cb.decode("utf-8"))
            entries = cobj.get("entries") if isinstance(cobj, dict) else (cobj if isinstance(cobj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{committed_p} invalid committed entries list"
            for item in entries:
                if not isinstance(item, dict) or not SHA256_RE.match(str(item.get("report_sha256", ""))) or not SHA256_RE.match(str(item.get("snapshot_sha256", ""))):
                    return None, None, None, f"{committed_p} malformed entry"
                committed_pairs.add((item["report_sha256"], item["snapshot_sha256"]))
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{committed_p} unreadable or corrupt: {exc}"
    revoked_shas = set()
    revoked_p = rv_dir / f"{sha}.revoked.json"
    if os.path.lexists(str(revoked_p)):
        try:
            rb, _ = read_regular_file(revoked_p)
            robj = strict_json_loads(rb.decode("utf-8"))
            entries = robj.get("entries") if isinstance(robj, dict) else (robj if isinstance(robj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{revoked_p} invalid revoked entries list"
            for item in entries:
                if isinstance(item, dict) and isinstance(item.get("report_sha256"), str):
                    revoked_shas.add(item["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{revoked_p} unreadable or corrupt: {exc}"
    pending_shas, pending_uncommitted = set(), False
    for pfile in sorted(rv_dir.glob(f"{sha}.pending.*.json")):
        pending_uncommitted = True
        try:
            pb, _ = read_regular_file(pfile)
            pobj = strict_json_loads(pb.decode("utf-8"))
            if isinstance(pobj, dict) and isinstance(pobj.get("report_sha256"), str):
                pending_shas.add(pobj["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{pfile} unreadable or corrupt: {exc}"
    return committed_pairs, revoked_shas, (pending_shas, pending_uncommitted), None


def resolve_head_tree_sha(repo_dir, head):
    """Resolve commit head's tree SHA under clean Git env, returning (sha, error)."""
    tree_proc = _git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{tree}}")
    head_tree = tree_proc.stdout.strip()
    if tree_proc.returncode != 0 or not COMMIT_SHA_RE.match(head_tree):
        return "", "cannot resolve surface_tree_sha at head"
    return head_tree, None


def resolve_read_head_and_passes(state_dir, repo_dir, merge_base, head, head_tree, pr_url, preloaded_rows=None):
    """Resolve effective reviewed head (including clean-base D12 carry) and matching PASS rows from ledger."""
    if preloaded_rows is not None:
        all_rows, lerr = preloaded_rows, None
    elif PR_URL_RE.match((pr_url or "").strip()):
        all_rows, lerr = load_ledger_rows_for_pr(state_dir, pr_url.strip())
    else:
        all_rows, lerr = [], None
    if lerr:
        return None, head, [], lerr
    read_head = head
    if any(r.get("kind") == "review" and r.get("head") == head and not r.get("repair_lane") for r in all_rows):
        read_head = head
    else:
        prev = next((r for r in reversed(all_rows) if r.get("kind") == "review" and not r.get("repair_lane")), None)
        if prev and isinstance(prev.get("head"), str) and prev["head"] != head:
            prev_head = prev["head"]
            if _git_run(repo_dir, "cat-file", "-e", f"{prev_head}^{{commit}}").returncode == 0:
                mt = _git_run(repo_dir, "merge-tree", "--write-tree", "--no-messages", merge_base, prev_head)
                if mt.returncode == 0 and mt.stdout.strip() == head_tree:
                    read_head = prev_head
    pass_rows = [r for r in all_rows if r.get("kind") == "review" and r.get("head") == read_head and r.get("verdict") == "PASS" and not r.get("repair_lane")]
    return all_rows, read_head, pass_rows, None


def verify_pass_row_custody(
    rv_dir, read_head, read_snap, read_snap_sha, committed_pairs, revoked_shas, pending_shas, row, *,
    require_live_match=False, live_head="", live_snap_sha="",
):
    """Verify report confinement, SHA-256, pending/revoked/committed status, and verified-snapshot attestation."""
    rep_str, row_rep_sha = str(row.get("report") or ""), str(row.get("report_sha256") or "")
    if not rep_str or not SHA256_RE.match(row_rep_sha):
        return f"PASS row at {read_head[:12]} missing report path or digest"
    expected_rep_dir = os.path.realpath(str(rv_dir / read_head))
    rep_p = Path(rep_str)
    if rep_p.is_symlink() or os.path.realpath(str(rep_p.parent)) != expected_rep_dir:
        return f"PASS report {rep_str} sits outside kernel-denied {expected_rep_dir}"
    try:
        rep_bytes, _ = read_regular_file(rep_p)
    except OSError as exc:
        return f"PASS report {rep_str} unreadable: {exc}"
    actual_rep_sha = hashlib.sha256(rep_bytes).hexdigest()
    if actual_rep_sha != row_rep_sha:
        return f"PASS report {rep_str} digest mismatch against review-records.jsonl"
    if actual_rep_sha in pending_shas:
        return f"PASS report {rep_p.name} is still uncommitted in pending transaction"
    if actual_rep_sha in revoked_shas:
        return f"PASS report {rep_p.name} was revoked due to snapshot drift"
    if (actual_rep_sha, read_snap_sha) not in committed_pairs:
        return f"PASS report {rep_p.name} is missing post-record authorization in {read_head}.committed.json"
    emb = re.search(r"<!--\s*verified-snapshot:\s*([0-9a-f]{64})\s+nonce=([A-Za-z0-9._-]+)\s*-->", rep_bytes.decode("utf-8", errors="replace"))
    if not emb or emb.group(1) != read_snap_sha or emb.group(2) != str(read_snap.get("snapshot_nonce", "")):
        return f"PASS report {rep_p.name} lacks matching verified-snapshot attestation"
    if require_live_match and read_head == live_head and read_snap_sha != live_snap_sha:
        return f"PASS report {rep_p.name} snapshot digest does not match live head snapshot"
    return None


def has_head_tx_markers(rv_dir, head):
    """Return True when transaction/retirement markers exist in rv_dir for head."""
    if os.path.lexists(str(rv_dir / f"{head}.committed.json")) or os.path.lexists(str(rv_dir / f"{head}.revoked.json")):
        return True
    return bool(any(rv_dir.glob(f"{head}.pending.*.json")) or any(rv_dir.glob(f".{head}.retire-backup*")))


def scan_prior_snapshot_candidates(rv_dir, head, task_id, pr_meta, pr_is_gh):
    """Validate all non-target <other_sha>.json snapshots in rv_dir; return (files, cand_prs, error)."""
    cand_files, cand_prs = [], set()
    try:
        entries = sorted(rv_dir.iterdir(), key=lambda p: p.name)
    except OSError as exc:
        return [], set(), f"readiness-verified custody error: cannot scan {rv_dir}: {exc}"
    for cand_p in entries:
        m = re.fullmatch(r"([0-9a-f]{40}|[0-9a-f]{64})\.json", cand_p.name)
        if not m or m.group(1) == head:
            continue
        cand_sha = m.group(1)
        cand_files.append(cand_p)
        try:
            cb, _ = read_regular_file(cand_p)
            cobj = strict_json_loads(cb.decode("utf-8"))
            if not isinstance(cobj, dict) or cobj.get("schema") != "fm-readiness-snapshot.v1":
                raise ValueError("invalid snapshot schema")
        except (OSError, UnicodeError, ValueError) as exc:
            return cand_files, cand_prs, f"prior readiness snapshot {cand_p.name} unreadable or invalid: {exc}"
        if cobj.get("head_sha") != cand_sha or cobj.get("task_id") != task_id:
            return cand_files, cand_prs, f"prior readiness snapshot {cand_p.name} head_sha or task_id mismatch"
        cand_pr = str(cobj.get("pr_url") or "").strip()
        if not PR_URL_RE.match(cand_pr):
            return cand_files, cand_prs, f"prior readiness snapshot {cand_p.name} missing valid pr_url"
        if pr_is_gh and cand_pr.rstrip("/") != pr_meta.rstrip("/"):
            return cand_files, cand_prs, f"prior readiness snapshot {cand_p.name} pr_url conflicts with task metadata"
        cand_prs.add(cand_pr.rstrip("/"))
    if len(cand_prs) > 1:
        return cand_files, cand_prs, f"conflicting pr_url entries across prior readiness snapshots in {rv_dir}"
    return cand_files, cand_prs, None


def verify_prior_pass_rows_custody(rv_dir, task_id, prior_pass_rows):
    """Verify every prior-head non-repair PASS row against its frozen <ph>.json and <ph>.committed.json custody."""
    snap_cache = {}
    for row in prior_pass_rows:
        ph = row.get("head")
        if not isinstance(ph, str) or not COMMIT_SHA_RE.match(ph):
            return "prior PASS row has invalid commit sha"
        if ph not in snap_cache:
            ph_snap_p = rv_dir / f"{ph}.json"
            if not os.path.lexists(str(ph_snap_p)):
                return f"prior PASS row at {ph[:12]} is missing frozen readiness snapshot {ph_snap_p}"
            try:
                ps_bytes, _ = read_regular_file(ph_snap_p)
                ph_snap = strict_json_loads(ps_bytes.decode("utf-8"))
                if not isinstance(ph_snap, dict) or ph_snap.get("schema") != "fm-readiness-snapshot.v1":
                    raise ValueError("invalid snapshot schema")
                if ph_snap.get("head_sha") != ph or ph_snap.get("task_id") != task_id:
                    raise ValueError("head_sha or task_id mismatch")
            except (OSError, UnicodeError, ValueError) as exc:
                return f"prior PASS snapshot {ph_snap_p} unreadable or invalid: {exc}"
            ph_snap_sha = hashlib.sha256(ps_bytes).hexdigest()
            committed_pairs, revoked_shas, pending_info, st_err = load_committed_revoked_pending(rv_dir, ph)
            if st_err:
                return st_err
            pending_shas, pending_uncommitted = pending_info
            if pending_uncommitted:
                return f"pending uncommitted review transaction present for {ph}"
            snap_cache[ph] = (ph_snap, ph_snap_sha, committed_pairs, revoked_shas, pending_shas)
        ph_snap, ph_snap_sha, committed_pairs, revoked_shas, pending_shas = snap_cache[ph]
        cust_err = verify_pass_row_custody(rv_dir, ph, ph_snap, ph_snap_sha, committed_pairs, revoked_shas, pending_shas, row)
        if cust_err:
            return cust_err
    return None


class ReadinessLock:
    """Non-blocking cross-process flock on <state>/.pr-auto-review/<task>.readiness.lock with intra-process reentrancy."""

    def __init__(self, home, task):
        self.path = home.root / f"{task}.readiness.lock"
        self.key = os.path.realpath(str(self.path))
        self.fd = None
        self.owned = False
        self.busy = False

    def __enter__(self):
        if self.key in _HELD_READINESS_LOCKS:
            return self
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.fd = open(self.path, "a+")
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.fd.close()
            self.fd = None
            self.busy = True
            return self
        self.owned = True
        _HELD_READINESS_LOCKS.add(self.key)
        return self

    def __exit__(self, *_exc):
        if self.owned:
            _HELD_READINESS_LOCKS.discard(self.key)
            self.owned = False
        if self.fd is not None:
            for op in (lambda: fcntl.flock(self.fd, fcntl.LOCK_UN), lambda: self.fd.close()):
                try:
                    op()
                except OSError:
                    pass
            self.fd = None


def _copy_regular_file_stat(src, dest, mode=0o444):
    """Read regular non-symlink src non-blockingly and copy to dest preserving mtime_ns; return 'ok'|'skip'|'bad'."""
    status, raw, st = read_regular_file_nonblocking(src)
    if status == "absent":
        return "skip", status
    if status != "ok" or raw is None:
        return "bad", status
    dest.write_bytes(raw)
    if st is not None:
        try:
            os.utime(dest, ns=(st.st_atime_ns, st.st_mtime_ns))
        except OSError:
            pass
    os.chmod(dest, mode)
    return "ok", status


def promote_data_to_pack(home, task, sha, pack_dir, strict_declared):
    """Promote regular data/<task>/* files into immutable 0444 <head>.pack/ BEFORE validating."""
    rec_dir = home.data / task
    if os.path.islink(str(rec_dir)):
        return None, "task data directory cannot be a symlink"
    pack_dir = Path(pack_dir)
    stage_dir = pack_dir.with_name(f".{pack_dir.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    shutil.rmtree(stage_dir, ignore_errors=True)
    stage_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    core_names = [
        "readiness.json", "case-plan.json", "case-plan.md", "case-plan.sha256",
        "eval-plan.json", "eval-plan.sha256", "design.md", "pre-code-check.md", "brief.md", "contract.md",
    ]
    if os.path.isdir(str(rec_dir)):
        for fn in sorted(os.listdir(str(rec_dir))):
            if fn.startswith("pre-code-check-r") and fn.endswith(".md") and fn not in core_names:
                core_names.append(fn)
    unreadable_seen = []
    for name in core_names:
        res_st, status = _copy_regular_file_stat(rec_dir / name, stage_dir / name)
        if res_st == "skip":
            continue
        if status == "fifo" and not strict_declared and name != "readiness.json" and not os.path.lexists(str(rec_dir / "readiness.json")):
            continue
        if res_st != "ok":
            unreadable_seen.append(name)
    brief_pack = stage_dir / "brief.md"
    if brief_pack.is_file():
        m_con = re.search(r"^contract=(.+)$", brief_pack.read_text(encoding="utf-8", errors="replace"), re.MULTILINE)
        if m_con:
            cpath = Path(m_con.group(1).strip())
            if os.path.lexists(str(cpath)) and not (stage_dir / "contract.md").exists():
                _copy_regular_file_stat(cpath, stage_dir / "contract.md")
    shutil.rmtree(pack_dir, ignore_errors=True)
    os.replace(stage_dir, pack_dir)
    os.chmod(pack_dir, 0o700)
    return unreadable_seen, None


def snapshot_is_fresh_for_retry(home, task, sha, snap_path, pack_dir, snapshot_digest_fn):
    """Return True when existing <sha>.json and <sha>.pack still match all live data/<task> inputs."""
    st_s, raw_s, _ = read_regular_file_nonblocking(snap_path)
    if st_s != "ok" or raw_s is None:
        return False
    try:
        snap = json.loads(raw_s.decode("utf-8"))
    except (UnicodeError, ValueError):
        return False
    if not isinstance(snap, dict) or snap.get("schema") != "fm-readiness-snapshot.v1":
        return False
    if snap.get("head_sha") != sha or snap.get("task_id") != task:
        return False
    live_root = home.data / task
    file_map = {
        "case_plan": "case-plan.json", "case_plan_md": "case-plan.md", "case_plan_sha": "case-plan.sha256",
        "eval_plan": "eval-plan.json", "eval_plan_sha": "eval-plan.sha256",
        "design": "design.md", "pre_code_check": "pre-code-check.md", "readiness": "readiness.json",
    }
    live_digests = snap.get("live_input_digests")
    if isinstance(live_digests, dict) and live_digests:
        for key, exp_val in live_digests.items():
            if key in file_map and snapshot_digest_fn(live_root / file_map[key], include_mtime=key in ("case_plan_sha", "pre_code_check")) != exp_val:
                return False
    pack_digests = snap.get("pack_digests") or {}
    for bname in ("brief.md", "contract.md"):
        if bname in pack_digests and os.path.lexists(str(live_root / bname)) and snapshot_digest_fn(live_root / bname, False) != pack_digests[bname]:
            return False
    return os.path.isdir(str(pack_dir)) and not os.path.islink(str(pack_dir))


class RefreezeRollbackError(Exception):
    def __init__(self, result):
        super().__init__("re-freeze failed")
        self.result = result


def ensure_rv_clean_for_head(home, task, sha, ignore_retire_backup=""):
    """Verify readiness-verified dir for task/sha has no symlinks or interrupted/pending/revoked markers."""
    rv_dir = home.state / f"{task}.readiness-verified"
    if not os.path.lexists(str(rv_dir)):
        return None
    if os.path.islink(str(rv_dir)) or not os.path.isdir(str(rv_dir)):
        return f"readiness-verified dir {rv_dir} must be a regular non-symlink directory"
    if os.path.lexists(str(rv_dir / f"{sha}.revoked.json")):
        return f"revoked readiness review record exists for {sha[:12]}"
    if list(rv_dir.glob(f"{sha}.pending.*.json")):
        return f"pending uncommitted readiness review transaction exists for {sha[:12]}"
    if any(p.name != ignore_retire_backup for p in rv_dir.glob(f".{sha}.retire-backup*")):
        return f"interrupted readiness retirement backup exists for {sha[:12]}"
    return None


def _acquire_sibling_run_locks(task_runs_dir, sha, exclude_run_dir):
    sibling_locks = []
    if os.path.lexists(str(task_runs_dir)) and os.path.isdir(str(task_runs_dir)) and not os.path.islink(str(task_runs_dir)):
        excl_real = os.path.realpath(str(exclude_run_dir)) if exclude_run_dir else ""
        for run_cand in sorted(task_runs_dir.glob(f"{sha[:12]}-*.run")):
            if excl_real and os.path.realpath(str(run_cand)) == excl_real:
                continue
            if os.path.islink(str(run_cand)) or not os.path.isdir(str(run_cand)):
                return sibling_locks, f"guard readiness gate failed: run dir {run_cand} must not be a symlink"
            lpath = run_cand / "lock"
            if os.path.islink(str(lpath)):
                return sibling_locks, f"guard readiness gate failed: run lock {lpath} must not be a symlink"
            try:
                lfd = os.open(str(lpath), os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
            except OSError as exc:
                return sibling_locks, f"cannot probe sibling run lock {run_cand.name}: {exc}"
            sibling_locks.append(lfd)
            try:
                fcntl.flock(lfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return sibling_locks, f"cannot retire readiness snapshot while another reader holds {run_cand.name}/lock"
    return sibling_locks, None


def _release_lock_fds(lock_fds):
    for lfd in lock_fds:
        for fn in (lambda f=lfd: fcntl.flock(f, fcntl.LOCK_UN), lambda f=lfd: os.close(f)):
            try:
                fn()
            except OSError:
                pass


def retire_uncommitted_head_snapshot_before_new_read(
    home, task, url, sha, side, *, record_loader, snapshot_digest_fn,
    refresh_fn=None, exclude_run_dir=None, only_if_stale_or_retried=False,
):
    """Safely retire uncommitted <sha>.json + <sha>.pack before a same-head retry, rolling back S1/P1 on re-freeze failure."""
    def _run_refresh(bname=""):
        if refresh_fn is None:
            return None
        try:
            return refresh_fn(bname)
        except TypeError:
            return refresh_fn()

    with ReadinessLock(home, task) as rlock:
        if rlock.busy:
            return "readiness lock busy: another pass holds readiness.lock", None
        if side is None:
            return "cannot retire readiness snapshot without valid sidecar state", None
        attempts = (side.head(sha).get("attempts") or {})
        if any(isinstance(a, dict) and a.get("state") == "requested" for a in attempts.values()):
            return f"cannot retire readiness snapshot for {sha[:12]} while an attempt stays requested", None
        rv_dir = home.state / f"{task}.readiness-verified"
        if not os.path.lexists(str(rv_dir)):
            return None, _run_refresh("")
        ok_rv, err_rv = is_symlink_free_dir(rv_dir, root_boundary=home.state)
        if not ok_rv:
            return f"guard readiness gate failed: readiness-verified custody error: {err_rv}", None
        snap_path, pack_dir, committed_p = rv_dir / f"{sha}.json", rv_dir / f"{sha}.pack", rv_dir / f"{sha}.committed.json"
        if os.path.lexists(str(rv_dir / f"{sha}.revoked.json")):
            return f"revoked readiness review record exists for {sha[:12]}", None
        if list(rv_dir.glob(f"{sha}.pending.*.json")):
            return f"pending uncommitted readiness review transaction exists for {sha[:12]}", None
        if list(rv_dir.glob(f".{sha}.retire-backup*")):
            return f"interrupted readiness retirement backup exists for {sha[:12]}", None
        if os.path.lexists(str(committed_p)):
            if os.path.islink(str(committed_p)) or not os.path.isfile(str(committed_p)):
                return f"guard readiness gate failed: {committed_p} must be a regular file", None
            if os.path.lexists(str(snap_path)):
                if read_regular_file_nonblocking(snap_path)[0] != "ok":
                    return f"guard readiness gate failed: {snap_path} must be a regular non-symlink file", None
                return None, _run_refresh("")
            return f"committed readiness authorization exists without snapshot for {sha[:12]}", None
        has_snap, has_pack = os.path.lexists(str(snap_path)), os.path.lexists(str(pack_dir))
        if not has_snap and not has_pack:
            return None, _run_refresh("")
        if has_snap and read_regular_file_nonblocking(snap_path)[0] != "ok":
            return f"guard readiness gate failed: {snap_path} must be a regular non-symlink file", None
        if has_pack:
            pack_err = scan_tree_no_symlinks(pack_dir)
            if pack_err:
                return f"guard readiness gate failed: readiness pack custody error: {pack_err}", None

        sibling_locks, sib_err = _acquire_sibling_run_locks(home.root / f"{task}.d", sha, exclude_run_dir)
        try:
            if sib_err:
                return sib_err, None
            record = record_loader()
            try:
                with record.ledger(True, home.home) as fd:
                    try:
                        _, rows = record.newest(fd, record.canonical_pr(url))
                    except (record.RecordError, OSError, ValueError) as exc:
                        return f"guard readiness gate failed: cannot retire snapshot with corrupt review ledger: {exc}", None
                    if any(r.get("kind") == "review" and r.get("head") == sha and r.get("verdict") == "PASS" and not r.get("repair_lane") for r in rows):
                        return f"cannot retire readiness snapshot for {sha[:12]} after PASS was recorded", None
                    if (
                        only_if_stale_or_retried
                        and refresh_fn is not None
                        and has_snap
                        and not attempts
                        and snapshot_is_fresh_for_retry(home, task, sha, snap_path, pack_dir, snapshot_digest_fn)
                    ):
                        return None, _run_refresh("")
                    backup_dir = rv_dir / f".{sha}.retire-backup.{os.getpid()}.{secrets.token_hex(4)}.tmp"
                    backup_dir.mkdir(mode=0o700, parents=False, exist_ok=False)
                    moved_snap = moved_pack = False
                    try:
                        if has_snap:
                            os.replace(snap_path, backup_dir / "snap.json")
                            moved_snap = True
                        if has_pack:
                            os.replace(pack_dir, backup_dir / "pack")
                            moved_pack = True
                        if refresh_fn is None:
                            chmod_rmtree_no_symlinks(backup_dir)
                            return None, None
                        refreshed = _run_refresh(backup_dir.name)
                        if not isinstance(refreshed, dict) or not refreshed.get("ok"):
                            raise RefreezeRollbackError(refreshed)
                        chmod_rmtree_no_symlinks(backup_dir)
                        return None, refreshed
                    except BaseException as exc:
                        if os.path.lexists(str(snap_path)):
                            try:
                                if not os.path.islink(str(snap_path)):
                                    os.chmod(snap_path, 0o600)
                                snap_path.unlink(missing_ok=True)
                            except OSError:
                                pass
                        if os.path.lexists(str(pack_dir)):
                            chmod_rmtree_no_symlinks(pack_dir)
                        if moved_pack and os.path.lexists(str(backup_dir / "pack")):
                            os.replace(backup_dir / "pack", pack_dir)
                        if moved_snap and os.path.lexists(str(backup_dir / "snap.json")):
                            os.chmod(backup_dir / "snap.json", 0o444)
                            os.replace(backup_dir / "snap.json", snap_path)
                        if os.path.lexists(str(backup_dir)):
                            chmod_rmtree_no_symlinks(backup_dir)
                        if isinstance(exc, RefreezeRollbackError):
                            err_msg = exc.result.get("error") if isinstance(exc.result, dict) else "readiness re-freeze failed"
                            return err_msg, exc.result
                        raise
            except (record.RecordError, OSError, ValueError) as exc:
                return f"guard readiness gate failed: cannot lock review ledger for retirement: {exc}", None
        finally:
            _release_lock_fds(sibling_locks)
