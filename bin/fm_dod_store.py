#!/usr/bin/env python3
"""Single DoD contract store, immutable 0444 regression-fixture custody, and Lock 1->2 coordinator."""

from __future__ import annotations

import contextlib
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import sys
import threading
import time

import fm_review_policy as policy

BIN = Path(__file__).resolve().parent
REPO = BIN.parent
SCHEMA_VERSION = "fm-dod-registry.v1"
FIXTURE_SCHEMA_VERSION = "fm-regression-fixture.v1"
REVIEW_SCHEMA_VERSION = "fm-review-record.v1"
VALID_STAGES = ("design", "prototype", "test-lock", "implementation", "live-activation")
VALID_VERDICTS = ("PASS", "FAIL", "BLOCKED", "UNVERIFIED")
DOD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}|[0-9a-f]{64}$")
HEX_SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
O_NOFOLLOW, O_NONBLOCK = getattr(os, "O_NOFOLLOW", 0), getattr(os, "O_NONBLOCK", 0)
_LOCK_CTX = threading.local()
build_fixture_payload = policy.build_fixture_payload


class RegistryError(Exception):
    """Typed registry/custody error with machine code and exit status."""

    def __init__(self, code: str, message: str, exit_code: int = 1):
        super().__init__(message)
        self.code, self.exit_code = code, exit_code


def _read_checked_fd(fd: int, path: Path, label: str, *, require_0444: bool = False, allow_nul: bool = False) -> bytes:
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode): raise RegistryError("NOT_REGULAR_FILE", f"{label} must be a regular non-symlink file: {path}", 2)
        if require_0444 and (st.st_mode & 0o222): raise RegistryError("FIXTURE_INVALID", f"supplied --regression-fixture-path must be read-only (0444): {path}", 2)
        with os.fdopen(fd, "rb", closefd=True) as fh: fd = -1; data = fh.read()
        if b"\x00" in data and not allow_nul: raise RegistryError("NUL_BYTES", f"{label} contains NUL bytes: {path}", 2)
        return data
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError): os.close(fd)


def read_regular_file_bytes(path: Path, label: str = "file", *, allow_nul: bool = False) -> bytes:
    try: fd = os.open(str(path), os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    except FileNotFoundError as exc: raise RegistryError("FILE_NOT_FOUND", f"{label} does not exist: {path}", 1) from exc
    except OSError as exc: raise RegistryError("FILE_UNREADABLE", f"{label} cannot be opened safely (symlink or permission error): {path} ({exc})", 1) from exc
    return _read_checked_fd(fd, path, label, allow_nul=allow_nul)


def _abs_dir(raw: str, label: str) -> Path:
    if not (p := Path(raw)).is_absolute() or p.is_symlink(): raise RegistryError("INVALID_INPUT", f"{label} must be absolute and not a symlink: {raw}", 2)
    return p


def resolve_state_dir(home: Path | None = None) -> Path | None:
    if (ovr := os.environ.get("FM_STATE_OVERRIDE", "").strip()): return _abs_dir(ovr, "FM_STATE_OVERRIDE")
    if home is not None: return _abs_dir(str(Path(home) / "state"), "state directory")
    return _abs_dir(str(Path(v) / "state"), "state directory") if (v := os.environ.get("FM_HOME", "").strip()) else None


def resolve_storage_paths(scope: str = "home", repo_root: str | None = None, registry_override: str | None = None, home: Path | str | None = None) -> tuple[Path, Path, Path]:
    data_ovr = os.environ.get("FM_DATA_OVERRIDE", "").strip()
    if scope == "repo":
        if not repo_root or not (root := Path(repo_root).resolve()).is_dir():
            raise RegistryError("INVALID_INPUT", f"--repo-root missing or nonexistent for --scope repo: {repo_root}", 2)
        dod_dir, fixtures_dir = root / "docs" / "canon" / ".build-ledger" / "dod", root / "docs" / "canon" / ".build-ledger" / "regression-fixtures"
    else:
        fm_home = str(home) if home else os.environ.get("FM_HOME", "").strip()
        data_dir = _abs_dir(data_ovr, "FM_DATA_OVERRIDE") if data_ovr else (_abs_dir(fm_home, "FM_HOME") / "data" if fm_home else REPO / "data")
        dod_dir, fixtures_dir = data_dir / "dod", data_dir / "regression-fixtures"
    if (reg_raw := registry_override or os.environ.get("FM_DOD_REGISTRY", "").strip()):
        registry_path = Path(reg_raw) if Path(reg_raw).is_absolute() else (Path.cwd() / reg_raw)
        dod_dir = registry_path.parent
        if scope != "repo" and not data_ovr: fixtures_dir = dod_dir.parent / "regression-fixtures"
    else:
        registry_path = dod_dir / "dod-registry.jsonl"
    return dod_dir, registry_path, fixtures_dir


def resolve_fixtures_dir(scope: str = "home", repo_root: str | None = None, registry_override: str | None = None, home: Path | str | None = None) -> Path:
    return resolve_storage_paths(scope=scope, repo_root=repo_root, registry_override=registry_override, home=home)[2]


def _prepare_store_ctx(scope: str, repo_root: str | None, registry_override: str | None, home: Path | str | None, *, write_repo: bool = False, ack_tracked_ledger: bool = False) -> tuple[Path | None, Path | None, Path, Path, Path]:
    repo_root_path = Path(repo_root).resolve() if repo_root else None
    if write_repo and scope == "repo": enforce_repo_ledger_gitignore(repo_root_path, ack_tracked_ledger=ack_tracked_ledger)
    dod_dir, reg_path, fx_dir = resolve_storage_paths(scope, repo_root, registry_override, home)
    hdir = None if scope == "repo" else (Path(home) if home else (Path(v) if (v := os.environ.get("FM_HOME", "").strip()) else None))
    return hdir, repo_root_path, dod_dir, reg_path, fx_dir


def resolve_contract_disk_path(stored_path: str, repo_root: Path | None = None, registry_path: Path | None = None) -> Path:
    if (cpath := Path(stored_path)).is_absolute(): return cpath
    if repo_root is not None: return (repo_root / cpath).resolve()
    if registry_path is not None:
        parts = (rp := registry_path.resolve()).parts
        if (len(parts) >= 5 and parts[-4:-1] == ("docs", "canon", ".build-ledger")) or (len(parts) >= 5 and parts[-5:-1] == ("docs", "canon", ".build-ledger", "dod")):
            return (rp.parents[4] / cpath).resolve()
        return (rp.parent / cpath).resolve()
    return cpath.resolve()


@contextlib.contextmanager
def _open_locked_jsonl(path: Path | None, exclusive: bool, create: bool, err_open: str, err_unsafe: str, dir_mode: int):
    if path is None: yield None; return
    if create and exclusive: path.parent.mkdir(mode=dir_mode, parents=True, exist_ok=True)
    flags = ((os.O_RDWR | os.O_APPEND | (os.O_CREAT if create else 0)) if exclusive else os.O_RDONLY) | O_NOFOLLOW | O_NONBLOCK
    try: fd = os.open(str(path), flags, 0o600)
    except FileNotFoundError:
        if create and exclusive: raise RegistryError(err_open, f"cannot create ledger {path}", 1)
        yield None; return
    except OSError as exc: raise RegistryError(err_open, f"cannot open ledger {path}: {exc}", 1) from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1: raise RegistryError(err_unsafe, f"ledger must be a regular single-link file: {path}", 1)
        fcntl.flock(fd, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH); yield fd
    finally: os.close(fd)


@contextlib.contextmanager
def open_registry(registry_path: Path, write: bool):
    with _open_locked_jsonl(registry_path, write, write, "REGISTRY_UNAVAILABLE", "REGISTRY_UNSAFE", 0o755) as fd:
        if write and fd is not None:
            read_all_rows(fd)  # settle never reads, so refuse invalid complete lines here
            _set_aside_torn_tail(fd, registry_path)
        yield fd


def _torn_prefix(registry_path: Path) -> str:
    return f"{registry_path.name}.torn-"


def _set_aside_torn_tail(fd: int, registry_path: Path) -> None:
    """Under Lock 2, move an unterminated last line into a 0444 `.torn-<sha256>` file beside the registry, then cut it off.

    A writer that died mid-append left it. The copy must survive a crash before the registry is cut.
    """
    with os.fdopen(os.dup(fd), "rb") as stream:
        stream.seek(0)
        data = stream.read()
    keep = data.rfind(b"\n") + 1
    fragment = data[keep:]
    if not fragment:
        return
    torn = registry_path.parent / f"{_torn_prefix(registry_path)}{hashlib.sha256(fragment).hexdigest()}"
    _atomic_link_0444(torn, fragment, staging_path=None, allow_identical=True, any_bytes=True,
                      exists_code="REGISTRY_UNAVAILABLE", exists_msg=f"{torn} already holds other bytes; move it away before retrying",
                      staging_code="REGISTRY_UNAVAILABLE", io_code="REGISTRY_UNAVAILABLE")

    def check_saved() -> None:
        # Lock 2 does not cover the directory: whoever can write there can put another file or link at this name.
        if not (stat.S_ISREG(os.fstat(sfd).st_mode) and os.pread(sfd, len(fragment) + 1, 0) == fragment
                and (st := os.fstat(sfd)).st_nlink == 1 and os.path.samestat(st, os.lstat(torn))):
            raise OSError(f"{torn} is not a regular single-link file holding exactly that line; move it away before retrying")

    try:
        # A recovery that died before unlinking its staging name left a second link. Only Lock 2's holder stages here.
        for left in [p for p in torn.parent.iterdir() if p.name.startswith(f".{torn.name}.") and p.name.endswith(".tmp")]:
            os.unlink(left)
        with os.fdopen(os.open(torn, os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK), "rb") as saved:
            sfd = saved.fileno()
            check_saved()
            os.fchmod(sfd, 0o444)
            os.fsync(sfd)  # a copy reused from a recovery that died may never have been synced
            _sync_dir(torn.parent)
            try:
                fcntl.fcntl(sfd, fcntl.F_FULLFSYNC)  # fsync stops at the drive's cache on macOS
            except AttributeError:
                pass  # no such flush on this platform
            except OSError as exc:
                # These three mean this file system has no such flush, so fsync is all it offers.
                if exc.errno not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOTTY):
                    raise
            check_saved()
            os.ftruncate(fd, keep)
            try:
                check_saved()
            except OSError:  # the copy went in the instant before the cut: put the line back and refuse
                _write_and_fsync_ledger_line(fd, fragment)
                raise
            os.fsync(fd)
    except OSError as exc:
        raise RegistryError("REGISTRY_UNAVAILABLE", f"cannot set aside the torn last line of {registry_path}: {exc}", 1) from exc


def _has_torn_line(dod_fd: int | None, registry_path: Path) -> bool:
    """Whether the registry's last line is half-written, or one set aside earlier is still beside it."""
    try:
        size = os.fstat(dod_fd).st_size if dod_fd is not None else 0
        if size and os.pread(dod_fd, 1, size - 1) != b"\n":
            return True
        return any(p.name.startswith(_torn_prefix(registry_path)) for p in registry_path.parent.iterdir())
    except FileNotFoundError:
        return False  # no registry directory yet
    except OSError as exc:
        raise RegistryError("REGISTRY_UNAVAILABLE", f"cannot look for a half-written line of {registry_path}: {exc}", 1) from exc


@contextlib.contextmanager
def _acquire_custody_locks(home_dir: Path | str | None, registry_path: Path, *, exclusive: bool = False,
                           create_review_ledger: bool = False, create_registry: bool = False, use_state_lock: bool = True):
    """Universal custody coordinator enforcing Lock 1 (review-records) -> Lock 2 (dod-registry)."""
    if (active := getattr(_LOCK_CTX, "state", None)) is not None:
        if exclusive and not active["exclusive"]: raise RegistryError("LOCK_UPGRADE_FORBIDDEN", "cannot upgrade shared custody lock to exclusive", 1)
        yield active["review_fd"], active["dod_fd"]; return
    state_dir = resolve_state_dir(Path(home_dir) if home_dir else None) if use_state_lock else None
    with _open_locked_jsonl((state_dir / "review-records.jsonl") if state_dir is not None else None,
                            exclusive, create_review_ledger, "REVIEW_LEDGER_UNAVAILABLE", "REVIEW_LEDGER_UNAVAILABLE", 0o700) as rfd:
        with open_registry(registry_path, write=create_registry) as dfd:
            _LOCK_CTX.state = {"exclusive": exclusive, "review_fd": rfd, "dod_fd": dfd}
            try: yield rfd, dfd
            finally: _LOCK_CTX.state = None


def _read_jsonl_fd(fd, err_code: str, label: str, validator, skip_torn_tail: bool = False) -> list[dict]:
    if fd is None: return []
    rows = []
    with os.fdopen(os.dup(fd), "rb") as stream:
        stream.seek(0)
        for lineno, raw in enumerate(stream, start=1):
            if skip_torn_tail and not raw.endswith(b"\n"):
                break  # only the last line can lack "\n": an uncommitted append
            if not raw.endswith(b"\n"): raise RegistryError(err_code, f"{label} line {lineno} is incomplete (missing newline)", 1)
            try: row = json.loads(raw.decode("utf-8")); validator(row, lineno)
            except (UnicodeError, ValueError, TypeError) as exc: raise RegistryError(err_code, f"{label} is invalid at line {lineno} ({exc}); preserve history before retrying", 1) from exc
            rows.append(row)
    return rows


def read_all_rows(fd) -> list[dict]:
    return _read_jsonl_fd(fd, "REGISTRY_CORRUPT", "dod-registry.jsonl",
                          lambda r, ln: None if isinstance(r, dict) and r.get("schema_version") == SCHEMA_VERSION else (_ for _ in ()).throw(ValueError(f"unsupported schema_version at line {ln}")), skip_torn_tail=True)


def read_review_rows(fd, validator=None) -> list[dict]:
    def _v(row, _):
        if validator is not None: validator(row)
        elif not isinstance(row, dict) or row.get("schema") != REVIEW_SCHEMA_VERSION: raise ValueError("review record schema is invalid")
    return _read_jsonl_fd(fd, "REVIEW_LEDGER_CORRUPT", "review record history", _v)


def _write_and_fsync_ledger_line(fd: int, payload: bytes) -> None:
    if os.write(fd, payload) != len(payload): raise RegistryError("PARTIAL_WRITE", "partial ledger write; preserve history before retrying", 1)
    os.fsync(fd)


def _sync_dir(path: Path) -> None:
    dfd = os.open(str(path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def append_row(fd: int, row: dict) -> None:
    _write_and_fsync_ledger_line(fd, (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii"))


def _atomic_link_0444(dest: Path, raw_bytes: bytes, *, staging_path: Path | None, exists_code: str,
                      exists_msg: str, staging_code: str, io_code: str, allow_identical: bool, any_bytes: bool = False) -> Path:
    dest.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    def _existing() -> Path:
        if allow_identical and read_regular_file_bytes(dest, "existing file", allow_nul=any_bytes) == raw_bytes: return dest
        raise RegistryError(exists_code, exists_msg, 1 if exists_code == "FIXTURE_COLLISION" else 2)
    if os.path.lexists(str(dest)): return _existing()
    tmp = Path(staging_path) if staging_path is not None else dest.parent / f".{dest.name}.{os.getpid()}.{secrets.token_hex(6)}.tmp"
    fd, created = -1, False
    try:
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW, 0o444); created = True
        with os.fdopen(fd, "wb", closefd=True) as fh:
            fd = -1; fh.write(raw_bytes); fh.flush(); os.fchmod(fh.fileno(), 0o444); os.fsync(fh.fileno())
        try: os.link(str(tmp), str(dest))
        except FileExistsError: return _existing()
        with contextlib.suppress(OSError): _sync_dir(dest.parent)
        return dest
    except RegistryError: raise
    except FileExistsError as exc: raise RegistryError(staging_code, f"staging collision at {tmp}: {exc}", 1) from exc
    except OSError as exc: raise RegistryError(io_code, f"cannot write immutable {dest}: {exc}", 1) from exc
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError): os.close(fd)
        if created:
            with contextlib.suppress(OSError): os.unlink(str(tmp))


def write_immutable_contract(dest: Path, raw_bytes: bytes) -> None:
    _atomic_link_0444(dest, raw_bytes, staging_path=None, exists_code="DOD_REVISION_IMMUTABLE",
                      exists_msg=f"contract revision already exists at {dest}; mint a new -r<N> DOD-ID with --supersedes-dod-id",
                      staging_code="DOD_REVISION_IMMUTABLE", io_code="REGISTRY_UNAVAILABLE", allow_identical=False)


def _holds_exactly(path: Path, raw_bytes: bytes) -> bool:
    """Whether path is a regular file, not a link, with exactly these bytes."""
    try:
        return read_regular_file_bytes(path, "stored contract", allow_nul=True) == raw_bytes
    except RegistryError:
        return False


def write_regression_fixture(fixtures_dir: Path, dest_name: str, raw_bytes: bytes, staging_path: Path | None = None) -> Path:
    if os.path.islink(str(fixtures_dir)): raise RegistryError("FIXTURE_UNWRITABLE", f"fixtures directory must not be a symlink: {fixtures_dir}", 1)
    try:
        return _atomic_link_0444(fixtures_dir / dest_name, raw_bytes, staging_path=staging_path, exists_code="FIXTURE_COLLISION",
                                 exists_msg=f"existing fixture at {fixtures_dir / dest_name} differs from new fixture bytes",
                                 staging_code="FIXTURE_STAGING_COLLISION", io_code="FIXTURE_UNWRITABLE", allow_identical=True)
    except OSError as exc: raise RegistryError("FIXTURE_UNWRITABLE", f"cannot prepare fixtures dir {fixtures_dir}: {exc}", 1) from exc


def verify_fixture_identity(fx_doc: dict, expected_dod_id: str = "", expected_contract_sha256: str = "", expected_surface_tree_sha: str = "",
                            expected_commit_sha: str = "", expected_verdict: str = "", expected_override_reason: str | None = None) -> None:
    if not isinstance(fx_doc, dict) or fx_doc.get("schema_version") != FIXTURE_SCHEMA_VERSION:
        raise RegistryError("FIXTURE_INVALID", "supplied --regression-fixture-path lacks fm-regression-fixture.v1 schema", 2)
    csec, isec, bsec = fx_doc.get("contract") or {}, fx_doc.get("input_state") or {}, fx_doc.get("bad_output") or {}
    for bad, msg in (
        (expected_dod_id and fx_doc.get("dod_id") != expected_dod_id, f"fixture dod_id '{fx_doc.get('dod_id')}' does not match '{expected_dod_id}'"),
        (expected_contract_sha256 and csec.get("contract_sha256") != expected_contract_sha256, "fixture contract_sha256 mismatch"),
        (expected_surface_tree_sha and str(isec.get("surface_tree_sha", "")).lower() != expected_surface_tree_sha.lower(), "fixture surface_tree_sha mismatch"),
        (expected_commit_sha and str(isec.get("commit_sha", "")).lower() != expected_commit_sha.lower(), "fixture commit_sha mismatch"),
        (expected_verdict and bsec.get("verdict") != expected_verdict, f"fixture bad_output.verdict '{bsec.get('verdict')}' does not match '{expected_verdict}'"),
        (expected_override_reason is not None and (fx_doc.get("override_reason") or "") != expected_override_reason, "fixture override_reason mismatch"),
    ):
        if bad: raise RegistryError("FIXTURE_INVALID", msg, 2)


def validate_supplied_regression_fixture(fixture_path: str | Path, *, home_dir: Path | str | None = None,
                                         registry_path: Path | None = None, scope: str = "home", **expected) -> tuple[dict, str]:
    fpath = Path(fixture_path)
    def _check() -> tuple[dict, str]:
        try: fd = os.open(str(fpath), os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        except FileNotFoundError as exc: raise RegistryError("FILE_NOT_FOUND", f"regression fixture does not exist: {fpath}", 1) from exc
        except OSError as exc: raise RegistryError("FILE_UNREADABLE", f"regression fixture cannot be opened safely (symlink or permission error): {fpath} ({exc})", 1) from exc
        data = _read_checked_fd(fd, fpath, "regression fixture", require_0444=True)
        try: fx_doc = json.loads(data.decode("utf-8"))
        except (UnicodeError, ValueError) as exc: raise RegistryError("FIXTURE_INVALID", f"supplied --regression-fixture-path is invalid JSON: {exc}", 2) from exc
        verify_fixture_identity(fx_doc, **expected); return fx_doc, hashlib.sha256(data).hexdigest()
    if registry_path is not None:
        with _acquire_custody_locks(home_dir, registry_path, exclusive=False, use_state_lock=(scope != "repo")): return _check()
    return _check()


def _norm_fx(p: str) -> str:
    return os.path.normpath(os.path.realpath(p)) if os.path.lexists(p) else os.path.normpath(p)


def is_fixture_settlement_verified(dod_rows: list[dict], review_rows: list[dict] | None, state_dir: Path | None,
                                   pr_url: str, head: str = "") -> bool:
    settled_prs = {str(r["pr_url"]) for r in (dod_rows or ()) if r.get("event") == "pr-settled" and r.get("pr_url")}
    if state_dir and state_dir.is_dir():
        for marker in state_dir.glob("*.pr-poll-merge-notified"):
            with contextlib.suppress(OSError):
                if len(lines := marker.read_text(encoding="utf-8", errors="replace").splitlines()) >= 5 and lines[0].strip() == "fm-pr-poll-merge-notified-v1":
                    prov, host, path, num = (l.strip() for l in lines[1:5])
                    if (url := {"github": f"https://{host}/{path}/pull/{num}", "gitlab": f"https://{host}/{path}/-/merge_requests/{num}", "forgejo": f"https://{host}/{path}/pulls/{num}"}.get(prov)): settled_prs.add(url)
    if pr_url and pr_url in settled_prs: return True
    if pr_url and review_rows:
        pr_rows = [r for r in review_rows if str(r.get("pr") or "") == pr_url and (not head or str(r.get("head") or "") == head)]
        clean_idx = max((i for i, r in enumerate(pr_rows) if r.get("kind") == "review" and r.get("verdict") == "PASS" and not r.get("override_reason")), default=-1)
        last_cw = max((i for i, r in enumerate(pr_rows) if r.get("kind") in ("captain-word", "review")), default=-1)
        if clean_idx >= 0 and clean_idx >= last_cw: return True
    return False


def find_tombstone_for_fixture(dod_rows: list[dict], fixture_path: str, fixture_sha256: str = "", *,
                               pr_url: str = "", head: str = "", review_rows: list[dict] | None = None,
                               state_dir: Path | None = None, require_settled: bool = False) -> dict | None:
    target, target_real = os.path.normpath(fixture_path), _norm_fx(fixture_path)
    if require_settled and (not fixture_sha256 or not pr_url or not head): return None
    row = next((row for row in reversed(dod_rows or ()) if row.get("event") == "fixture-retired" and str(row.get("reason") or "").startswith("settled")
                and (os.path.normpath(rp := str(row.get("fixture_path") or "")) == target or _norm_fx(rp) == target_real)
                and (not fixture_sha256 or str(row.get("fixture_sha256") or "").lower() == fixture_sha256.lower())), None)
    if row is None or not require_settled: return row
    if str(row.get("pr_url") or "") != pr_url or str(row.get("head") or "") != head: return None
    return row if is_fixture_settlement_verified(dod_rows, review_rows, state_dir, pr_url, head) else None


def collect_protected_fixture_refs(review_rows: list[dict], dod_rows: list[dict], state_dir: Path | None = None,
                                   extra_settled_prs: set[str] | None = None) -> tuple[set[str], set[str], list[dict]]:
    settled_prs = set(extra_settled_prs or ())
    for marker in (state_dir.glob("*.pr-poll-merge-notified") if state_dir and state_dir.is_dir() else ()):
        with contextlib.suppress(OSError):
            if len(lines := marker.read_text(encoding="utf-8", errors="replace").splitlines()) >= 5 and lines[0].strip() == "fm-pr-poll-merge-notified-v1":
                prov, host, path, num = (l.strip() for l in lines[1:5])
                if (url := {"github": f"https://{host}/{path}/pull/{num}", "gitlab": f"https://{host}/{path}/-/merge_requests/{num}", "forgejo": f"https://{host}/{path}/pulls/{num}"}.get(prov)): settled_prs.add(url)
    settled_dods = {str(r["dod_id"]) for r in dod_rows if r.get("event") == "pr-settled" and r.get("dod_id")}
    settled_prs |= {str(r["pr_url"]) for r in dod_rows if r.get("event") == "pr-settled" and r.get("pr_url")}
    retired = {_norm_fx(str(r.get("fixture_path") or "")) for r in dod_rows if r.get("event") == "fixture-retired" and str(r.get("reason") or "").startswith("settled")}
    parent = {str(r["dod_id"]): str((r.get("adoption") or {}).get("supersedes_dod_id") or "") for r in dod_rows if r.get("event") == "registered" and r.get("dod_id")}
    roots, by_pr, referenced, protected, settled_meta = {}, {}, set(), set(), {}
    for did in parent:
        cur, seen = did, set()
        while parent.get(cur) and parent[cur] not in seen: seen.add(cur); cur = parent[cur]
        roots[did] = cur
    for r in review_rows:
        if r.get("pr"): by_pr.setdefault(str(r["pr"]), []).append(r)
    for pr, rows in by_pr.items():
        clean_head = {str(r.get("head") or ""): i for i, r in enumerate(rows) if r.get("kind") == "review" and r.get("verdict") == "PASS" and not r.get("override_reason")}
        for i, r in enumerate(rows):
            if (fpath := str(r.get("override_fixture_path") or "")) and (nf := _norm_fx(fpath)) not in retired:
                referenced.add(nf); h = str(r.get("head") or "")
                (protected.add(nf) if pr not in settled_prs and clean_head.get(h, -1) < i else settled_meta.setdefault(nf, {"fixture_path": fpath, "pr_url": pr, "dod_id": str(r.get("dod_id") or ""), "head": h, "reason": "settled:pr"}))
    assessed = [(i, r) for i, r in enumerate(dod_rows) if r.get("event") == "assessed"]
    for pos, (_, row) in enumerate(assessed):
        if not (fpath := str(row.get("regression_fixture_path") or "")) or (nf := _norm_fx(fpath)) in retired: continue
        referenced.add(nf); tb = row.get("target_binding") or {}
        pr, did, tsha, csha = str(tb.get("pr_url") or ""), str(row.get("dod_id") or ""), str(tb.get("surface_tree_sha") or ""), str(tb.get("commit_sha") or "")
        root_did = roots.get(did, did)
        if pr:
            pr_revs = [r2 for r2 in by_pr.get(pr, []) if r2.get("kind") == "review" and not r2.get("repair_lane") and csha and r2.get("head") == csha]
            pr_latest_pass = bool(pr_revs and pr_revs[-1].get("verdict") == "PASS" and not pr_revs[-1].get("override_reason"))
            same_pass = pr_latest_pass or any(
                r2.get("verdict") == "PASS" and not r2.get("override_reason") and str((r2.get("target_binding") or {}).get("pr_url") or "") == pr and csha and str((r2.get("target_binding") or {}).get("commit_sha") or "") == csha for _, r2 in assessed[pos + 1:])
            (protected.add(nf) if pr not in settled_prs and (row.get("override_reason") or not same_pass) else settled_meta.setdefault(nf, {"fixture_path": fpath, "pr_url": pr, "dod_id": did, "head": csha, "reason": "settled:pr"}))
        else:
            later_pass = any(r2.get("verdict") == "PASS" and not r2.get("override_reason") and roots.get(str(r2.get("dod_id") or ""), str(r2.get("dod_id") or "")) == root_did and (not tsha or str((r2.get("target_binding") or {}).get("surface_tree_sha") or "") == tsha) for _, r2 in assessed[pos + 1:])
            (protected.add(nf) if did not in settled_dods and root_did not in settled_dods and not later_pass else settled_meta.setdefault(nf, {"fixture_path": fpath, "pr_url": "", "dod_id": did, "head": csha, "reason": "settled:standalone"}))
    return referenced, protected, [m for nf, m in settled_meta.items() if nf not in protected]


def prune_orphan_fixtures(fixtures_dir: Path, referenced_paths: set[str], *, keep_unreferenced: bool = False) -> list[str]:
    if not fixtures_dir.exists(): return []
    if not os.access(str(fixtures_dir), os.W_OK | os.X_OK): raise RegistryError("FIXTURE_UNWRITABLE", f"fixtures directory is not writable: {fixtures_dir}", 1)
    removed = []
    for entry in sorted(fixtures_dir.iterdir()):
        try: st = entry.lstat()
        except OSError as exc: raise RegistryError("FIXTURE_UNWRITABLE", f"cannot stat fixture entry {entry}: {exc}", 1) from exc
        if not stat.S_ISLNK(st.st_mode) and stat.S_ISREG(st.st_mode) and ((entry.name.startswith(".") and ".tmp" in entry.name) or (entry.suffix == ".json" and not keep_unreferenced and not entry.name.startswith(".") and _norm_fx(str(entry)) not in referenced_paths)):
            try: os.unlink(str(entry)); removed.append(str(entry))
            except OSError as exc: raise RegistryError("FIXTURE_UNWRITABLE", f"cannot remove orphan fixture {entry}: {exc}", 1) from exc
    return removed


def retire_settled_fixtures(dod_fd: int, fixtures_dir: Path, settled_entries: list[dict], protected_paths: set[str],
                            limit_count: int | None = None, limit_bytes: int | None = None, retention_days: int | None = None,
                            retire_all_settled: bool = False, now_epoch: float | None = None) -> list[str]:
    if not fixtures_dir.exists(): return []
    if not os.access(str(fixtures_dir), os.W_OK | os.X_OK): raise RegistryError("FIXTURE_UNWRITABLE", f"fixtures directory is not writable: {fixtures_dir}", 1)
    active = [e.lstat().st_size for e in fixtures_dir.iterdir()
              if not os.path.islink(str(e)) and e.is_file() and e.suffix == ".json" and not e.name.startswith(".") and _norm_fx(str(e)) in protected_paths]
    settled_disk = []
    for meta in settled_entries:
        try: st = (p := Path(meta["fixture_path"])).lstat()
        except FileNotFoundError: continue
        except OSError as exc: raise RegistryError("FIXTURE_UNWRITABLE", f"cannot inspect settled fixture {p}: {exc}", 1) from exc
        if not stat.S_ISLNK(st.st_mode) and stat.S_ISREG(st.st_mode): settled_disk.append((st.st_mtime_ns, p.name, p, st, meta))
    settled_disk.sort(key=lambda x: (x[0], x[1]))
    now_s, retire_list, kept = (time.time() if now_epoch is None else now_epoch), [], []
    if retire_all_settled and limit_count is None and limit_bytes is None and retention_days is None:
        retire_list = [(p, "settled:explicit", meta) for _, _, p, _, meta in settled_disk]
    else:
        for _, _, p, st, meta in settled_disk:
            (retire_list.append((p, "settled:retention-days", meta)) if retention_days is not None and (now_s - st.st_mtime) >= (retention_days * 86400) else kept.append((st.st_size, p, meta)))
        total_cnt, total_bytes = len(active) + len(kept), sum(active) + sum(x[0] for x in kept)
        for size, p, meta in kept:
            if not ((over_cnt := limit_count is not None and total_cnt > limit_count) or (limit_bytes is not None and total_bytes > limit_bytes)): break
            retire_list.append((p, "settled:max-fixtures" if over_cnt else "settled:max-bytes", meta)); total_cnt -= 1; total_bytes -= size
    retired = []
    for p, reason, meta in retire_list:
        append_row(dod_fd, {"schema_version": SCHEMA_VERSION, "event": "fixture-retired", "fixture_path": str(p),
                            "fixture_sha256": hashlib.sha256(read_regular_file_bytes(p, "settled regression fixture")).hexdigest(),
                            "reason": reason, "retired_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                            "pr_url": meta.get("pr_url", ""), "dod_id": meta.get("dod_id", ""), "head": meta.get("head", "")})
        try: os.unlink(str(p)); retired.append(str(p))
        except OSError as exc: raise RegistryError("FIXTURE_UNWRITABLE", f"cannot unlink retired fixture {p}: {exc}", 1) from exc
    return retired


def enforce_fixture_store_capacity(fixtures_dir: Path, limit_count: int | None = None, limit_bytes: int | None = None, adding_bytes: int = 0, existing_dest: Path | None = None) -> None:
    if (limit_count is None and limit_bytes is None) or (existing_dest is not None and os.path.lexists(str(existing_dest))): return
    sizes = [e.lstat().st_size for e in (fixtures_dir.iterdir() if fixtures_dir.exists() else ())
             if not os.path.islink(str(e)) and e.is_file() and e.suffix == ".json" and not e.name.startswith(".")]
    if (limit_count is not None and (len(sizes) + 1) > limit_count) or (limit_bytes is not None and (sum(sizes) + adding_bytes) > limit_bytes):
        raise RegistryError("REGISTRY_CAPACITY_EXCEEDED", f"fixture store capacity exceeded (count={len(sizes)}, bytes={sum(sizes)}); settle, raise the limit, or move away a saved half-written registry line, which pauses cleanup", 1)


def enforce_repo_ledger_gitignore(repo_root: Path | None, ack_tracked_ledger: bool = False) -> None:
    if repo_root is None: raise RegistryError("INVALID_INPUT", "--repo-root is required when --scope repo", 2)
    if not ack_tracked_ledger and subprocess.run(
        ["git", "-C", str(repo_root), "check-ignore", "-q", "docs/canon/.build-ledger/regression-fixtures/probe.json"], capture_output=True, text=True, check=False,
    ).returncode != 0:
        raise RegistryError("REPO_LEDGER_UNIGNORED", "docs/canon/.build-ledger/ is not ignored by git; add it to .gitignore or pass --ack-tracked-ledger", 1)


def _prune_under_locks(review_fd, dod_fd: int | None, registry_path: Path, fixtures_dir: Path, state_dir: Path | None, *, limit_count: int | None = None,
                       limit_bytes: int | None = None, retention_days: int | None = None, retire_settled: bool = False, settled_prs: set[str] | None = None) -> dict:
    referenced, protected, settled = collect_protected_fixture_refs(read_review_rows(review_fd), read_all_rows(dod_fd), state_dir=state_dir, extra_settled_prs=settled_prs)
    # A half-written row may name a fixture no other row names, or protect one that looks settled, and may stop short of the
    # name. So it pauses both kinds of cleanup until someone has read it and moved it away.
    paused = _has_torn_line(dod_fd, registry_path)
    orphans = prune_orphan_fixtures(fixtures_dir, referenced, keep_unreferenced=paused)
    retired = (retire_settled_fixtures(dod_fd, fixtures_dir, settled, protected, limit_count, limit_bytes, retention_days, retire_all_settled=retire_settled)
               if dod_fd is not None and not paused and (retire_settled or any(v is not None for v in (limit_count, limit_bytes, retention_days))) else [])
    return {"ok": True, "orphans_removed": orphans, "cleanup_paused_by_torn_line": paused, "retired_fixtures": retired, "protected_count": len(protected)}


def prune_regression_fixtures(scope: str = "home", repo_root: str | None = None, registry_override: str | None = None, home: Path | str | None = None,
                              max_fixtures: int | None = None, max_bytes: int | None = None, retention_days: int | None = None,
                              retire_settled: bool = False, settled_prs: set[str] | None = None, ack_tracked_ledger: bool = False) -> dict:
    hdir, _, _, reg_path, fx_dir = _prepare_store_ctx(scope, repo_root, registry_override, home, write_repo=True, ack_tracked_ledger=ack_tracked_ledger)
    with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=bool(retire_settled or any(v is not None for v in (max_fixtures, max_bytes, retention_days))), use_state_lock=(scope != "repo")) as (rfd, dfd):
        result = _prune_under_locks(rfd, dfd, reg_path, fx_dir, resolve_state_dir(hdir) if scope != "repo" else None,
                                    limit_count=max_fixtures, limit_bytes=max_bytes, retention_days=retention_days, retire_settled=retire_settled, settled_prs=settled_prs)
    if result["cleanup_paused_by_torn_line"]:
        print(f"note: no fixture was removed: a half-written line at the end of {reg_path}, or saved as {reg_path.parent / _torn_prefix(reg_path)}*, "
              "may name one; read the saved line, then move it away to let cleanup resume", file=sys.stderr)
    return result


maintain_regression_store = prune_regression_fixtures


def resolve_registered(rows: list[dict], dod_id: str, repo_root: Path | None = None, registry_path: Path | None = None) -> dict:
    if (reg := next((r for r in rows if r.get("event") == "registered" and r.get("dod_id") == dod_id), None)) is None:
        raise RegistryError("DOD_NOT_REGISTERED", f"DOD-ID '{dod_id}' is not registered in dod-registry.jsonl", 1)
    cpath = resolve_contract_disk_path(reg["contract_path"], repo_root=repo_root, registry_path=registry_path)
    try: actual_sha = hashlib.sha256(read_regular_file_bytes(cpath, f"registered contract for {dod_id}")).hexdigest()
    except RegistryError as exc: raise RegistryError("CONTRACT_DRIFT_UNREGISTERED", f"CONTRACT_DRIFT_UNREGISTERED: registered contract for {dod_id} is missing or unreadable at {cpath} ({exc})", 1) from exc
    if actual_sha != reg["contract_sha256"]:
        raise RegistryError("CONTRACT_DRIFT_UNREGISTERED", f"CONTRACT_DRIFT_UNREGISTERED: {dod_id} at {cpath} changed on disk (expected {reg['contract_sha256']}, got {actual_sha}); register a new -r<N> revision with --supersedes-dod-id {dod_id}", 1)
    return {**reg, "resolved_contract_path": str(cpath)}


def register_contract(*, dod_id: str, contract_path: Path, raw_bytes: bytes, stage: str, repo: str, criteria_manifest: list[dict], assumptions: list[str],
                      review_exit: str, doc_reviewer: str = "", reviewer_model: str = "", approved_by: str = "", supersedes_dod_id: str = "",
                      linear_id: str = "", task_id: str = "", capability_ids: list[str] | None = None, slice_id: str = "", tier0: bool = False,
                      scope: str = "home", repo_root: str | None = None, registry_override: str | None = None, home: Path | str | None = None, ack_tracked_ledger: bool = False) -> dict:
    hdir, repo_root_path, dod_dir, reg_path, _ = _prepare_store_ctx(scope, repo_root, registry_override, home, write_repo=True, ack_tracked_ledger=ack_tracked_ledger)
    dest_path = (dod_dir / f"{dod_id}.md").resolve()
    with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=True, use_state_lock=(scope != "repo")) as (_, dfd):
        rows = read_all_rows(dfd)
        if any(r.get("event") == "registered" and r.get("dod_id") == dod_id for r in rows):
            raise RegistryError("DOD_ALREADY_REGISTERED", f"DOD-ID '{dod_id}' is already registered; mint a new -r<N> revision with --supersedes-dod-id {dod_id}", 2)
        if supersedes_dod_id and not any(r.get("event") == "registered" and r.get("dod_id") == supersedes_dod_id for r in rows):
            raise RegistryError("SUPERSEDED_DOD_NOT_FOUND", f"--supersedes-dod-id '{supersedes_dod_id}' is not registered", 2)
        created = contract_path.resolve() != dest_path
        # A registration that died before its row left its contract at this ID's name. That file is only ever read, since
        # anyone may have put another there by now: this call's copy goes beside it. Any other file there is refused, as always.
        name = dod_dir / f"{dod_id}.md"
        beside = created and _holds_exactly(name, raw_bytes)
        if beside: dest_path = dod_dir.resolve() / f"{dod_id}.{secrets.token_hex(6)}.md"
        write_immutable_contract(dest_path, raw_bytes) if created else os.chmod(str(dest_path), 0o444)
        stored_path = str(dest_path)
        if scope == "repo" and repo_root_path is not None:
            with contextlib.suppress(ValueError): stored_path = dest_path.relative_to(repo_root_path).as_posix()
        row = {"schema_version": SCHEMA_VERSION, "event": "registered", "dod_id": dod_id,
               "work_ref": {"repo": repo, "linear_id": linear_id, "task_id": task_id, "capability_ids": capability_ids or [], "slice_id": slice_id},
               "stage": stage, "contract_path": stored_path, "contract_sha256": hashlib.sha256(raw_bytes).hexdigest(),
               "criteria_manifest": criteria_manifest, "assumptions": assumptions,
               "adoption": {"contract_review_exit": review_exit, "reviewer_model": reviewer_model or doc_reviewer or ("tier0-fast-path" if tier0 else ""),
                            "approved_by": approved_by, "supersedes_dod_id": supersedes_dod_id},
               "registered_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
        try:
            if beside and not _holds_exactly(name, raw_bytes):
                raise RegistryError("DOD_REVISION_IMMUTABLE", f"contract revision at {name} changed while registering; mint a new -r<N> DOD-ID with --supersedes-dod-id", 2)
            append_row(dfd, row)
        except Exception:
            if created:
                with contextlib.suppress(OSError): os.chmod(str(dest_path), 0o644); os.unlink(str(dest_path))
            raise
    return {"ok": True, "record": row, "registry_path": str(reg_path)}


def record_outcome(*, dod_id: str, verdict: str, repo: str, commit_sha: str, base_sha: str, surface_tree_sha: str, reader_model: str,
                   author_families: list[str], isolated: bool, skill_receipt_sha256: str, round_num: int, criteria_grades: dict[str, str],
                   assumption_grades: dict[str, str], failure_fingerprints: list[str], pr_url: str = "", v3_evidence_receipt_sha: str = "",
                   regression_fixture_path: str = "", override_reason: str = "", report_path: str = "", diff_path: str = "",
                   serialize_fixture: bool = False, scope: str = "home", repo_root: str | None = None, registry_override: str | None = None,
                   home: Path | str | None = None, max_fixtures: int | None = None, max_bytes: int | None = None,
                   retention_days: int | None = None, staging_path: Path | None = None, ack_tracked_ledger: bool = False) -> dict:
    hdir, repo_root_path, _, reg_path, fx_dir = _prepare_store_ctx(scope, repo_root, registry_override, home, write_repo=True, ack_tracked_ledger=ack_tracked_ledger)
    with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=True, use_state_lock=(scope != "repo")) as (rfd, dfd):
        reg = resolve_registered(read_all_rows(dfd), dod_id, repo_root=repo_root_path, registry_path=reg_path)
        try:
            row = policy.prepare_assessed_outcome(
                schema_version=SCHEMA_VERSION, reg=reg, dod_id=dod_id, verdict=verdict, repo=repo, commit_sha=commit_sha, base_sha=base_sha,
                surface_tree_sha=surface_tree_sha, reader_model=reader_model, author_families=author_families, isolated=isolated,
                skill_receipt_sha256=skill_receipt_sha256, round_num=round_num, criteria_grades=criteria_grades, assumption_grades=assumption_grades,
                failure_fingerprints=failure_fingerprints, pr_url=pr_url, v3_evidence_receipt_sha=v3_evidence_receipt_sha,
                regression_fixture_path=regression_fixture_path, override_reason=override_reason, report_path=report_path,
            )
        except policy.PolicyError as exc: raise RegistryError(exc.code, str(exc), exc.exit_code) from exc
        if serialize_fixture or verdict == "FAIL" or bool(override_reason):
            if regression_fixture_path:
                validate_supplied_regression_fixture(regression_fixture_path, expected_dod_id=dod_id, expected_contract_sha256=reg["contract_sha256"],
                                                     expected_surface_tree_sha=surface_tree_sha.lower(), expected_commit_sha=commit_sha.lower(),
                                                     expected_verdict=verdict, expected_override_reason=override_reason or "")
            else:
                fx_bytes, _, fx_name = policy.build_fixture_payload(
                    dod_id, {"contract_path": reg["contract_path"], "contract_sha256": reg["contract_sha256"], "stage": reg["stage"], "criteria_manifest": reg["criteria_manifest"]},
                    row["target_binding"], verdict, reader_model, skill_receipt_sha256.lower(), override_reason=override_reason,
                    grades=row["grades"], fingerprints=failure_fingerprints, report_path=report_path, diff_path=diff_path, created_at=row["assessed_at"])
                _prune_under_locks(rfd, dfd, reg_path, fx_dir, resolve_state_dir(hdir) if scope != "repo" else None, limit_count=max_fixtures, limit_bytes=max_bytes, retention_days=retention_days)
                enforce_fixture_store_capacity(fx_dir, max_fixtures, max_bytes, len(fx_bytes), fx_dir / fx_name)
                row["regression_fixture_path"] = str(write_regression_fixture(fx_dir, fx_name, fx_bytes, staging_path=staging_path))
        append_row(dfd, row)
    return {"ok": True, "record": row, "registry_path": str(reg_path)}


def verify_carryover(*, dod_id: str = "", contract_sha256: str = "", surface_tree_sha: str = "", base_sha: str = "", commit: str = "",
                     author_families: list[str] | None = None, scope: str = "home", repo_root: str | None = None,
                     registry_override: str | None = None, home: Path | str | None = None) -> dict:
    if not (tree_sha := surface_tree_sha.lower()):
        proc = subprocess.run(["git", "-C", str(Path(repo_root).resolve()), "rev-parse", "--verify", f"{commit}^{{tree}}"],
                              capture_output=True, text=True, check=False, env={**os.environ, "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull})
        if proc.returncode != 0 or not proc.stdout.strip(): raise RegistryError("GIT_REV_ERROR", f"git rev-parse {commit}^{{tree}} failed in {repo_root}: {proc.stderr.strip()}", 2)
        tree_sha = proc.stdout.strip().lower()
    hdir, repo_root_path, _, reg_path, _ = _prepare_store_ctx(scope, repo_root, registry_override, home)
    with _acquire_custody_locks(hdir, reg_path, exclusive=False, use_state_lock=(scope != "repo")) as (_, dfd):
        rows = read_all_rows(dfd)
        if dod_id:
            reg = resolve_registered(rows, dod_id, repo_root=repo_root_path, registry_path=reg_path); target_csha, regs = reg["contract_sha256"], {dod_id: reg}
            if contract_sha256 and contract_sha256.lower() != target_csha: raise RegistryError("CONTRACT_SHA_MISMATCH", f"supplied --contract-sha256 does not match registered {dod_id} ({target_csha})", 1)
        else:
            target_csha, regs, drift_exc = contract_sha256.lower(), {}, None
            for r in rows:
                if r.get("event") == "registered" and r.get("contract_sha256") == target_csha:
                    try: regs[r["dod_id"]] = resolve_registered(rows, r["dod_id"], repo_root=repo_root_path, registry_path=reg_path)
                    except RegistryError as exc:
                        if exc.code == "CONTRACT_DRIFT_UNREGISTERED": drift_exc = exc
                        else: raise
            if not regs: raise drift_exc or RegistryError("DOD_NOT_REGISTERED", f"no registered contract matches contract_sha256 {target_csha}", 1)
        try: chosen, fam, models = policy.qualify_carryover_passes(rows, regs, target_csha, tree_sha, base_sha, author_families or [])
        except policy.PolicyError as exc: raise RegistryError(exc.code, str(exc), exc.exit_code) from exc
        rcpt = chosen["reviewer_receipt"]
        return {"ok": True, "dod_id": chosen["dod_id"], "contract_sha256": target_csha, "surface_tree_sha": tree_sha,
                "commit_sha": (chosen.get("target_binding") or {}).get("commit_sha", ""), "reader_model": rcpt["reader_model"],
                "reader_family": fam, "all_reader_models": models, "skill_receipt_sha256": rcpt["skill_receipt_sha256"],
                "assessed_at": chosen["assessed_at"], "grades": chosen.get("grades", {}), "report_path": chosen.get("report_path", ""), "registry_path": str(reg_path)}


def settle_entry(*, pr_url: str = "", dod_id: str = "", scope: str = "home", repo_root: str | None = None,
                 registry_override: str | None = None, home: Path | str | None = None, ack_tracked_ledger: bool = False) -> dict:
    if not pr_url and not dod_id:
        raise RegistryError("INVALID_INPUT", "supply --pr-url or --dod-id to settle", 2)
    hdir, _, _, reg_path, _ = _prepare_store_ctx(scope, repo_root, registry_override, home, write_repo=True, ack_tracked_ledger=ack_tracked_ledger)
    with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=True, use_state_lock=(scope != "repo")) as (_, dfd):
        row = {"schema_version": SCHEMA_VERSION, "event": "pr-settled", "pr_url": pr_url, "dod_id": dod_id,
               "settled_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}
        append_row(dfd, row)
    return {"ok": True, "record": row, "registry_path": str(reg_path)}


def record_unregistered_fail_fixture(home: Path, dod_id: str, contract_info: dict, input_state: dict, reader_model: str, receipt_sha256: str, report_path: str = "", diff_path: str = "") -> Path:
    _, reg_path, fx_dir = resolve_storage_paths(scope="home", home=home)
    with _acquire_custody_locks(home, reg_path, exclusive=True, create_registry=False, use_state_lock=True):
        raw, _, name = policy.build_fixture_payload(dod_id, contract_info, input_state, "FAIL", reader_model, receipt_sha256, report_path=report_path, diff_path=diff_path)
        return write_regression_fixture(fx_dir, name, raw)


def record_override_transaction(home: Path, review_validator, pre_check_fn, build_row_fn, *, dod_id: str = "", max_fixtures: int | None = None,
                                max_bytes: int | None = None, retention_days: int | None = None, staging_path: Path | None = None) -> dict:
    _, reg_path, fx_dir = resolve_storage_paths(scope="home", home=home)
    with _acquire_custody_locks(
        home, reg_path, exclusive=True, create_review_ledger=True,
        create_registry=bool(dod_id or any(v is not None for v in (max_fixtures, max_bytes, retention_days))),
        use_state_lock=True,
    ) as (rfd, dfd):
        review_rows, dod_rows = read_review_rows(rfd, validator=review_validator), read_all_rows(dfd)
        tx = pre_check_fn(review_rows, dod_rows, reg_path); fx_bytes, fx_path_str, fx_sha = tx.get("fixture_bytes"), "", ""
        if fx_bytes is not None:
            fx_name = tx["fixture_name"]
            _prune_under_locks(rfd, dfd, reg_path, fx_dir, resolve_state_dir(home), limit_count=max_fixtures, limit_bytes=max_bytes, retention_days=retention_days)
            enforce_fixture_store_capacity(fx_dir, max_fixtures, max_bytes, len(fx_bytes), fx_dir / fx_name)
            fx_path_str = str(write_regression_fixture(fx_dir, fx_name, fx_bytes, staging_path=staging_path)); fx_sha = hashlib.sha256(fx_bytes).hexdigest()
            if dod_id and dfd is not None and tx.get("dod_assessed_row") is not None:
                dod_row = tx["dod_assessed_row"](fx_path_str); tb = dod_row["target_binding"]
                if not any(r.get("event") == "assessed" and r.get("dod_id") == dod_id and r.get("verdict") == "FAIL"
                           and r.get("override_reason") == dod_row["override_reason"] and r.get("regression_fixture_path") == fx_path_str
                           and (r.get("target_binding") or {}).get("pr_url") == tb["pr_url"]
                           and (r.get("target_binding") or {}).get("commit_sha") == tb["commit_sha"] for r in dod_rows):
                    append_row(dfd, dod_row)
        row = build_row_fn(fx_path_str, fx_sha); review_validator(row)
        _write_and_fsync_ledger_line(rfd, (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii"))
        return {"ok": True, "row": row, "fixture_path": fx_path_str, "fixture_sha256": fx_sha}
