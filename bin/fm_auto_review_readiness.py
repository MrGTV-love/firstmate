#!/usr/bin/python3 -IB
"""Immutable readiness-pack promotion and two-phase review snapshot commit helpers for bin/fm-pr-auto-review.py."""
import fcntl
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path

_HELD_READINESS_LOCKS = set()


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
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                self.fd.close()
            except OSError:
                pass
            self.fd = None


def write_readonly_atomic(path, data_bytes, mode=0o444):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    tmp.write_bytes(data_bytes)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def append_ledger_json_entry(path, new_entry):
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
    write_readonly_atomic(path, payload, mode=0o444)


def read_regular_file_nonblocking(path):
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


def promote_data_to_pack(home, task, _sha, pack_dir, strict_declared):
    rec_dir = home.data / task
    if not os.path.lexists(str(rec_dir)) or os.path.islink(str(rec_dir)):
        if os.path.islink(str(rec_dir)):
            return None, "task data directory cannot be a symlink"
    pack_dir = Path(pack_dir)
    stage_dir = pack_dir.with_name(f".{pack_dir.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    shutil.rmtree(stage_dir, ignore_errors=True)
    stage_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    core_names = [
        "readiness.json", "case-plan.json", "case-plan.md", "case-plan.sha256",
        "eval-plan.json", "eval-plan.sha256", "design.md", "pre-code-check.md",
        "brief.md", "contract.md",
    ]
    if os.path.isdir(str(rec_dir)):
        for fn in sorted(os.listdir(str(rec_dir))):
            if fn.startswith("pre-code-check-r") and fn.endswith(".md") and fn not in core_names:
                core_names.append(fn)
    unreadable_seen = []
    for name in core_names:
        src = rec_dir / name
        status, raw, st = read_regular_file_nonblocking(src)
        if status == "absent":
            continue
        if status == "fifo" and not strict_declared and name != "readiness.json" and not os.path.lexists(str(rec_dir / "readiness.json")):
            continue
        if status != "ok" or raw is None:
            unreadable_seen.append(name)
            continue
        dest = stage_dir / name
        dest.write_bytes(raw)
        if st is not None:
            try:
                os.utime(dest, ns=(st.st_atime_ns, st.st_mtime_ns))
            except OSError:
                pass
        os.chmod(dest, 0o444)
    brief_pack = stage_dir / "brief.md"
    if brief_pack.is_file():
        m_con = re.search(r"^contract=(.+)$", brief_pack.read_text(encoding="utf-8", errors="replace"), re.MULTILINE)
        if m_con:
            cpath = Path(m_con.group(1).strip())
            if os.path.lexists(str(cpath)) and not (stage_dir / "contract.md").exists():
                cst, craw, cstat = read_regular_file_nonblocking(cpath)
                if cst == "ok" and craw is not None:
                    cdest = stage_dir / "contract.md"
                    cdest.write_bytes(craw)
                    if cstat is not None:
                        try:
                            os.utime(cdest, ns=(cstat.st_atime_ns, cstat.st_mtime_ns))
                        except OSError:
                            pass
                    os.chmod(cdest, 0o444)
    shutil.rmtree(pack_dir, ignore_errors=True)
    os.replace(stage_dir, pack_dir)
    os.chmod(pack_dir, 0o700)
    return unreadable_seen, None


def ensure_rv_clean_for_head(home, task, sha):
    rv_dir = home.state / f"{task}.readiness-verified"
    if not os.path.lexists(str(rv_dir)):
        return None
    if os.path.islink(str(rv_dir)) or not os.path.isdir(str(rv_dir)):
        return f"readiness-verified dir {rv_dir} must be a regular non-symlink directory"
    if os.path.lexists(str(rv_dir / f"{sha}.revoked.json")):
        return f"revoked readiness review record exists for {sha[:12]}"
    if list(rv_dir.glob(f"{sha}.pending.*.json")):
        return f"pending uncommitted readiness review transaction exists for {sha[:12]}"
    return None


def is_governed_remote_repo(bin_dir, home, sha, base, meta):
    helper = Path(bin_dir) / "fm-guard-readiness.py"
    if not helper.is_file():
        helper = home.home / "bin" / "fm-guard-readiness.py"
    candidates = [meta.get("worktree", ""), meta.get("project", ""), str(home.home)]
    repo_dir = next((c for c in candidates if c and os.path.isabs(c) and os.path.isdir(c)), "")
    if not repo_dir or not helper.is_file():
        return True
    eng = subprocess.run(
        ["/usr/bin/python3", "-I", "-B", str(helper), "resolve-engine", "--repo-dir", repo_dir],
        capture_output=True, text=True, check=False, env=home.env(),
    )
    readiness_py = eng.stdout.strip() if eng.returncode == 0 and eng.stdout.strip() else str(helper)
    refs = []
    for r in (base, sha):
        if r and re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}", str(r)):
            refs.extend(["--ref", str(r)])
    if not refs:
        refs = ["--ref", "HEAD"]
    res = subprocess.run(
        ["/usr/bin/python3", "-I", "-B", readiness_py, "check-repo-governed", "--repo-dir", repo_dir, *refs, "--json"],
        capture_output=True, text=True, check=False, env=home.env(),
    )
    if res.returncode != 0:
        return True
    try:
        parsed = json.loads(res.stdout)
    except ValueError:
        return True
    if not isinstance(parsed, dict) or parsed.get("ok") is not True:
        return True
    return bool(parsed.get("governed"))


def verify_non_repair_readiness(ar, home, task, url, sha, base, _side, meta, _view=None, author_families=None, freeze=True):
    worktree = (meta or {}).get("worktree", "")
    if not worktree or not os.path.isdir(worktree):
        return {"ok": False, "error": "diff unavailable: task metadata missing valid worktree"}
    with ReadinessLock(home, task) as rlock:
        if rlock.busy:
            return {"ok": False, "error": "readiness lock busy: another pass holds readiness.lock"}
        scopes, scope_err = ar.read_meta_all_scopes(home, task)
        if scope_err:
            return {"ok": False, "error": f"guard readiness gate failed: {scope_err}"}
        guard_sc = scopes.get("guard_design_scope", "")
        eval_sc = scopes.get("eval_design_scope", "")
        hook_sc = scopes.get("hook_design_scope", "")

        rv_dir = home.state / f"{task}.readiness-verified"
        rv_created = not os.path.lexists(str(rv_dir))
        if not rv_created and (os.path.islink(str(rv_dir)) or not os.path.isdir(str(rv_dir))):
            return {"ok": False, "error": "guard readiness gate failed: readiness-verified directory is symlink or non-dir"}
        rv_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        err_head = ensure_rv_clean_for_head(home, task, sha)
        if err_head:
            return {"ok": False, "error": f"guard readiness gate failed: {err_head}"}

        snap_path = rv_dir / f"{sha}.json"
        pack_dir = rv_dir / f"{sha}.pack"
        if os.path.lexists(str(snap_path)):
            res, _, err = ar.check_guard_readiness(home, task, worktree, base, sha, author_families)
            if err:
                return {"ok": False, "error": err}
            snap_bytes = snap_path.read_bytes()
            snap_doc = json.loads(snap_bytes.decode("utf-8"))
            live_err = ar._verify_live_readiness_digests(home, task, home.data / task, res, scopes)
            if live_err:
                return {"ok": False, "error": live_err}
            return {
                "ok": True,
                "in_scope": bool(res.get("in_scope")),
                "snapshot_path": str(snap_path),
                "snapshot_sha256": hashlib.sha256(snap_bytes).hexdigest(),
                "snapshot_nonce": snap_doc.get("snapshot_nonce", ""),
                "pack_dir": str(pack_dir),
                "author_families": sorted(author_families) if author_families else [],
                "parsed": res,
            }

        strict_decl = any(v == "strict" for v in (guard_sc, eval_sc, hook_sc))
        unreadable, prom_err = promote_data_to_pack(home, task, sha, pack_dir, strict_decl)
        if prom_err:
            if rv_created:
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": f"guard readiness gate failed: {prom_err}"}

        if unreadable:
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": f"guard readiness gate failed: unreadable or symlinked input(s): {', '.join(unreadable)}"}

        nonce = secrets.token_hex(16)
        tmp_snap = rv_dir / f".{sha}.json.{os.getpid()}.{nonce[:8]}.tmp"
        extra = []
        if freeze:
            extra = [
                "--freeze-snapshot", str(tmp_snap),
                "--pr-url", url,
                "--base-tip", base,
                "--live-data-dir", str(home.data / task),
                "--snapshot-nonce", nonce,
            ]
        res, _, err = ar.check_guard_readiness(home, task, worktree, base, sha, author_families, record_dir=pack_dir, extra_args=extra)
        if err:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": err}

        if not res.get("in_scope"):
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": True, "in_scope": False, "parsed": res}

        live_err = ar._verify_live_readiness_digests(home, task, home.data / task, res, scopes)
        if live_err:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": live_err}
        live_view = ar.gh_view(url)
        if not live_view or live_view.get("headRefOid") != sha or live_view.get("baseRefOid") != base:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            return {"ok": False, "error": "PR head or base moved while readiness snapshot was verified"}

        if freeze and tmp_snap.exists():
            os.chmod(tmp_snap, 0o444)
            os.replace(tmp_snap, snap_path)
            snap_sha = hashlib.sha256(snap_path.read_bytes()).hexdigest()
        else:
            snap_sha = ""
        return {
            "ok": True,
            "in_scope": True,
            "snapshot_path": str(snap_path),
            "snapshot_sha256": snap_sha,
            "snapshot_nonce": nonce,
            "pack_dir": str(pack_dir),
            "author_families": sorted(author_families) if author_families else [],
            "parsed": res,
        }


def commit_snapshot_pass_review(ar, home, task, url, sha, base, worktree, snap_info, final_report_path, report_bytes, build_record_cmds):
    with ReadinessLock(home, task) as rlock:
        if rlock.busy:
            return False, "busy", "readiness lock busy during review commit"
        rv_dir = home.state / f"{task}.readiness-verified"
        snap_path = rv_dir / f"{sha}.json"
        if not snap_path.is_file() or snap_path.is_symlink():
            return False, "missing-snapshot", f"missing frozen readiness snapshot {snap_path}"
        nonce = snap_info.get("snapshot_nonce") or secrets.token_hex(12)
        snap_sha = snap_info.get("snapshot_sha256") or hashlib.sha256(snap_path.read_bytes()).hexdigest()
        write_readonly_atomic(final_report_path, report_bytes, mode=0o444)
        rep_sha = hashlib.sha256(report_bytes).hexdigest()
        tx_nonce = f"{nonce}-{secrets.token_hex(4)}"
        pending_path = rv_dir / f"{sha}.pending.{tx_nonce}.json"
        pending_doc = {
            "schema": "fm-readiness-pending.v1",
            "head": sha,
            "nonce": nonce,
            "tx_nonce": tx_nonce,
            "report_path": str(final_report_path),
            "report_sha256": rep_sha,
            "snapshot_sha256": snap_sha,
        }
        write_readonly_atomic(pending_path, (json.dumps(pending_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)

        cmds = build_record_cmds(str(final_report_path))
        for cmd in cmds:
            done = ar.run(cmd, home)
            if done.returncode != 0:
                detail = (done.stdout or done.stderr).strip()[:200]
                try:
                    append_ledger_json_entry(
                        rv_dir / f"{sha}.revoked.json",
                        {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "reason": f"record-failed: {detail}"},
                    )
                    pending_path.unlink(missing_ok=True)
                except OSError:
                    pass
                return False, "record-failed", detail

        drift_reason = None
        live_view = ar.gh_view(url)
        if not live_view or live_view.get("headRefOid") != sha or live_view.get("baseRefOid") != base:
            drift_reason = f"PR head/base moved during review commit ({live_view.get('baseRefOid') if live_view else 'unreadable'})"
        else:
            scopes, scope_err = ar.read_meta_all_scopes(home, task)
            if scope_err:
                drift_reason = scope_err
            else:
                parsed = snap_info.get("parsed")
                if parsed:
                    drift_reason = ar._verify_live_readiness_digests(home, task, home.data / task, parsed, scopes)
                orig_snap = None
                if not drift_reason:
                    try:
                        snap_now_bytes = snap_path.read_bytes()
                        if hashlib.sha256(snap_now_bytes).hexdigest() != snap_sha:
                            drift_reason = "frozen readiness snapshot digest changed during review commit"
                        else:
                            orig_snap = json.loads(snap_now_bytes.decode("utf-8"))
                    except (OSError, UnicodeError, ValueError) as exc:
                        drift_reason = f"frozen readiness snapshot unreadable during review commit: {exc}"
                if not drift_reason and (rv_dir / f"{sha}.revoked.json").exists():
                    drift_reason = "revoked readiness review record appeared during commit"
                if not drift_reason:
                    with tempfile.TemporaryDirectory(prefix="fm-reverify-") as tmp_dir:
                        tmp_reverify = Path(tmp_dir) / "reverify.json"
                        reverify_args = [
                            "--freeze-snapshot", str(tmp_reverify),
                            "--pr-url", url,
                            "--base-tip", base,
                            "--live-data-dir", str(home.data / task),
                            "--snapshot-nonce", nonce,
                        ]
                        res2, _, err2 = ar.check_guard_readiness(
                            home, task, worktree, base, sha,
                            snap_info.get("author_families") or None,
                            record_dir=Path(snap_info["pack_dir"]),
                            extra_args=reverify_args,
                        )
                        if err2 or not res2 or not res2.get("ok") or not tmp_reverify.is_file():
                            drift_reason = err2 or "post-record readiness check failed"
                        elif parsed and res2.get("inputs_sha256") != parsed.get("inputs_sha256"):
                            drift_reason = "readiness inputs_sha256 drifted during review commit"
                        else:
                            try:
                                new_snap = json.loads(tmp_reverify.read_text(encoding="utf-8"))
                            except (OSError, UnicodeError, ValueError) as exc:
                                drift_reason = f"post-record snapshot unreadable: {exc}"
                            else:
                                for cmp_key in ("head_sha", "base_sha", "base_tip_sha", "surface_tree_sha", "pack_digests", "input_digests", "live_input_digests"):
                                    if new_snap.get(cmp_key) != orig_snap.get(cmp_key):
                                        drift_reason = f"readiness snapshot {cmp_key} drifted during review commit"
                                        break
                        if tmp_reverify.exists():
                            try:
                                os.chmod(tmp_reverify, 0o600)
                            except OSError:
                                pass

        if drift_reason:
            append_ledger_json_entry(
                rv_dir / f"{sha}.revoked.json",
                {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "reason": drift_reason},
            )
            pending_path.unlink(missing_ok=True)
            snap_path.unlink(missing_ok=True)
            return False, "revoked", drift_reason

        append_ledger_json_entry(
            rv_dir / f"{sha}.committed.json",
            {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "nonce": nonce},
        )
        pending_path.unlink(missing_ok=True)
        return True, "", ""
