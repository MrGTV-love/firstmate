#!/usr/bin/env python3
"""Typed hold ledger, backlog projection adapter, and CLI for captain-held tasks."""
from __future__ import annotations

from collections.abc import Callable, Mapping, Sequence
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, Iterator, Literal, Protocol, TextIO

try:
    import tomllib
except ImportError:
    sys.stderr.write("fm-captain-hold: python3 3.11 or newer with tomllib is required\n")
    raise SystemExit(2)

HoldCategory = Literal[
    "credential",
    "spend",
    "destructive",
    "irreversible",
    "tool-denial",
    "owner-rule-change",
]
ResolutionMode = Literal[
    "answered",
    "released",
    "repaired",
    "reconciled",
    "withdrawn",
    "routed",
    "declined",
]
HoldBucket = Literal["live", "aged", "dated", "blocked"]

_LEDGER_SCHEMA = "fm-hold-ledger.v1"
_QUERY_SCHEMA = "fm-hold-query.v1"
_BINDING_SCHEMA = "fm-decision-binding.v1"
_RECONCILE_SCHEMA = "fm-reconcile-request.v1"
_BINDING_ANY = "(any)"
_RECONCILE_VALUE = "reconcile"
_HOLD_CATEGORIES: frozenset[str] = frozenset(
    {
        "credential",
        "spend",
        "destructive",
        "irreversible",
        "tool-denial",
        "owner-rule-change",
    }
)
_ANSWER_REPLAY_MODES: frozenset[str] = frozenset({"answered", "repaired", "routed"})
_RULING_ANSWER_MODES: frozenset[str] = frozenset({"answered", "routed", "repaired"})
_SLUG_RE = re.compile(r"^[A-Za-z0-9._-]+\Z")
_UTC_STAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\Z")
_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}\Z")
_KEY_SLUG_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}\Z")
_KEY_TOKEN_RE = re.compile(r"\[key=([A-Za-z0-9._-]*)\]")
_MAX_DECISION_BYTES = 8192
_MAX_REASON_CHARS = 160
_MAX_ID_LEN = 128
_MAX_SOURCE_ID_LEN = 64
_STATUS_CAP_BYTES_DEFAULT = 33554432
_STATUS_CAP_RESERVE_BYTES_DEFAULT = 1048576
_LEDGER_BODY_BEGIN = "<!-- fm-hold-ledger:begin -->"
_LEDGER_BODY_END = "<!-- fm-hold-ledger:end -->"
_LEGACY_HEADER_PREFIXES = (
    "Captain hold set: ",
    "Decision owner: ",
    "Captain hold origin: ",
    "Captain hold freezes project: ",
    "Captain hold boundary: ",
    "Captain hold if-no: ",
    "Captain hold recommendation: ",
)
# measured: value=60 date=2026-12-01 host=darwin margin=1x
_UNBIND_SLOW_ALARM_SECS = 60  # Operator wait alarm threshold matching flock delivery calls (not a cutoff).
_BIN_DIR = Path(__file__).resolve().parent


class HoldLedgerError(RuntimeError):
    """Domain or persistence refusal with an operator-facing message."""

    def __init__(self, message: str, *, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


class UsageError(HoldLedgerError):
    """Invalid CLI arguments or usage invocation."""

    def __init__(self, message: str = "") -> None:
        super().__init__(message, exit_code=2)


class BacklogWedgedError(HoldLedgerError):
    """Backlog command timed out without progress; never treated as absence."""

    def __init__(self, message: str) -> None:
        super().__init__(message, exit_code=124)


class BacklogUnavailableError(HoldLedgerError):
    """Backlog backend or configuration cannot be read or executed safely."""

    def __init__(self, message: str, *, exit_code: int = 2) -> None:
        super().__init__(message, exit_code=exit_code)


class _SignalTerminated(BaseException):
    """Internal control-flow exception raised when a guarded termination signal arrives."""

    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum


def _reap_child_group(child: subprocess.Popen[str]) -> None:
    """Terminate a child started in its own session/group and reap it."""
    if child.poll() is None:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except OSError:
            try:
                child.kill()
            except OSError:
                pass
    try:
        child.wait()
    except OSError:
        pass


@dataclass(frozen=True)
class HomeContext:
    """Resolved Firstmate home directories and canonical containment root."""

    fm_home: Path
    data_dir: Path
    state_dir: Path
    config_dir: Path

    @classmethod
    def from_env(cls, env: Mapping[str, str] | None = None) -> HomeContext:
        source = os.environ if env is None else env
        script_root = _BIN_DIR.parent
        cwd = Path.cwd()

        def _resolve_var(name: str, default: Path) -> Path:
            raw = source.get(name, "").strip()
            if not raw:
                return default
            p = Path(raw)
            return p if p.is_absolute() else (cwd / p)

        fm_root = _resolve_var("FM_ROOT_OVERRIDE", script_root)
        fm_home = _resolve_var("FM_HOME", fm_root)
        data_dir = _resolve_var("FM_DATA_OVERRIDE", fm_home / "data")
        state_dir = _resolve_var("FM_STATE_OVERRIDE", fm_home / "state")
        config_dir = _resolve_var("FM_CONFIG_OVERRIDE", fm_home / "config")
        return cls(
            fm_home=fm_home,
            data_dir=data_dir,
            state_dir=state_dir,
            config_dir=config_dir,
        )

    def home_scope(self) -> Literal["main", "mate"]:
        marker = self.fm_home / ".fm-secondmate-home"
        if not os.path.lexists(marker):
            return "main"
        try:
            st = os.lstat(marker)
        except OSError as exc:
            raise HoldLedgerError(f"secondmate identity marker cannot be checked: {marker}: {exc}") from exc
        if not stat.S_ISREG(st.st_mode):
            raise HoldLedgerError(f"secondmate identity marker is unsafe: {marker}")
        try:
            raw = _read_nofollow_bytes(marker)
        except OSError as exc:
            raise HoldLedgerError(f"secondmate identity marker cannot be read: {marker}: {exc}") from exc
        if b"\x00" in raw:
            raise HoldLedgerError(f"secondmate identity marker contains NUL bytes: {marker}")
        text = raw.decode("utf-8", errors="strict").strip()
        if not text or text.startswith(".") or "/" in text or not _SLUG_RE.match(text):
            raise HoldLedgerError(f"secondmate identity marker is invalid: {marker}")
        return "mate"

    def resolve_data_dir(self) -> Path:
        raw = str(self.data_dir)
        parent = self.data_dir.parent
        name = self.data_dir.name
        if not name or name in (".", ".."):
            name = ""
        try:
            st = os.lstat(self.data_dir)
        except FileNotFoundError:
            st = None
        except OSError as exc:
            raise BacklogUnavailableError(f"data directory cannot be checked: {raw}: {exc}") from exc
        if st is not None:
            if stat.S_ISLNK(st.st_mode):
                raise BacklogUnavailableError(f"data directory must not be a symlink: {raw}")
            if not stat.S_ISDIR(st.st_mode):
                raise BacklogUnavailableError(f"data directory is not a directory: {raw}")
            return Path(os.path.realpath(self.data_dir))
        if not parent.is_dir() or not os.access(parent, os.R_OK | os.X_OK):
            raise BacklogUnavailableError(f"data directory cannot be resolved: {raw}")
        resolved_parent = Path(os.path.realpath(parent))
        return resolved_parent / name if name else resolved_parent


@dataclass(frozen=True)
class RetainedDeliverable:
    kind: Literal["pr", "gerrit", "report", "note", "dropped", "bundle"]
    value: str
    recorded_at: str

    def to_dict(self) -> dict[str, Any]:
        return {"kind": self.kind, "value": self.value, "recorded_at": self.recorded_at}

    @classmethod
    def from_dict(cls, raw: Mapping[str, Any]) -> RetainedDeliverable:
        if not isinstance(raw, Mapping):
            raise TypeError("retained deliverable must be an object")
        kind = raw["kind"]
        value = raw["value"]
        recorded_at = raw.get("recorded_at", "")
        if not isinstance(kind, str) or kind not in ("pr", "gerrit", "report", "note", "dropped", "bundle"):
            raise ValueError(f"invalid deliverable kind: {kind!r}")
        if not isinstance(value, str) or not isinstance(recorded_at, str):
            raise TypeError("deliverable fields must be strings")
        return cls(
            kind=kind,  # type: ignore[arg-type]
            value=value,
            recorded_at=recorded_at,
        )


@dataclass(frozen=True)
class HoldResolution:
    occurrence: int
    mode: ResolutionMode
    digest: str
    resolves_hold_set: str | None
    resolved_at: str
    answered_by: str | None
    text: str
    verified_outcome: Literal["answered", "moot"] | None = None
    ruling_id: str | None = None
    filed_owner: str | None = None
    run_role: str | None = None
    delay_event: dict[str, Any] | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "occurrence": self.occurrence,
            "mode": self.mode,
            "digest": self.digest,
            "resolves_hold_set": self.resolves_hold_set,
            "resolved_at": self.resolved_at,
            "answered_by": self.answered_by,
            "text": self.text,
            "verified_outcome": self.verified_outcome,
            "ruling_id": self.ruling_id,
            "filed_owner": self.filed_owner,
            "run_role": self.run_role,
            "delay_event": self.delay_event,
        }

    @classmethod
    def from_dict(cls, raw: Mapping[str, Any]) -> HoldResolution:
        if not isinstance(raw, Mapping):
            raise TypeError("resolution must be an object")
        occ = raw["occurrence"]
        if isinstance(occ, bool) or not isinstance(occ, int):
            raise TypeError(f"invalid resolution occurrence: {occ!r}")
        mode = raw["mode"]
        if not isinstance(mode, str) or mode not in ("answered", "released", "repaired", "reconciled", "withdrawn", "routed", "declined"):
            raise ValueError(f"invalid resolution mode: {mode!r}")
        digest = raw["digest"]
        if not isinstance(digest, str):
            raise TypeError("resolution digest must be a string")
        verified = raw.get("verified_outcome")
        if verified not in (None, "answered", "moot"):
            raise ValueError(f"invalid verified_outcome: {verified!r}")
        delay_raw = raw.get("delay_event")
        if delay_raw is not None and not isinstance(delay_raw, Mapping):
            raise TypeError("delay_event must be an object or null")
        resolved_at = raw.get("resolved_at", "")
        text = raw.get("text", "")
        if not isinstance(resolved_at, str) or not isinstance(text, str):
            raise TypeError("resolution resolved_at and text must be strings")
        for opt_key in ("resolves_hold_set", "answered_by", "ruling_id", "filed_owner", "run_role"):
            opt_val = raw.get(opt_key)
            if opt_val is not None and not isinstance(opt_val, str):
                raise TypeError(f"resolution {opt_key} must be a string or null")
        return cls(
            occurrence=occ,
            mode=mode,  # type: ignore[arg-type]
            digest=digest,
            resolves_hold_set=raw.get("resolves_hold_set"),
            resolved_at=resolved_at,
            answered_by=raw.get("answered_by"),
            text=text,
            verified_outcome=verified,  # type: ignore[arg-type]
            ruling_id=raw.get("ruling_id"),
            filed_owner=raw.get("filed_owner"),
            run_role=raw.get("run_role"),
            delay_event=dict(delay_raw) if isinstance(delay_raw, Mapping) else None,
        )


@dataclass(frozen=True)
class ReconcileNote:
    at: str
    requested_at: str
    source: str
    digest: str
    text: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "at": self.at,
            "requested_at": self.requested_at,
            "source": self.source,
            "digest": self.digest,
            "text": self.text,
        }

    @classmethod
    def from_dict(cls, raw: Mapping[str, Any]) -> ReconcileNote:
        if not isinstance(raw, Mapping):
            raise TypeError("reconcile note must be an object")
        vals: dict[str, str] = {}
        for k in ("at", "requested_at", "source", "digest", "text"):
            v = raw.get(k, "")
            if not isinstance(v, str):
                raise TypeError(f"reconcile note {k} must be a string")
            vals[k] = v
        return cls(**vals)


@dataclass(frozen=True)
class HoldEntry:
    task_id: str
    title: str
    repo: str
    kind: str
    active: bool
    hold_set: str | None
    until: str | None
    reason: str
    owner: Literal["captain", "unrecorded"]
    origin: str | None
    category: HoldCategory | None
    if_no: str | None
    recommendation: str | None
    frozen_project: str | None
    resolutions: tuple[HoldResolution, ...]
    reconcile_notes: tuple[ReconcileNote, ...]
    retained_deliverable: RetainedDeliverable | None
    historical_deliverables: tuple[RetainedDeliverable, ...]

    @property
    def lifecycle_identity(self) -> str:
        return f"{self.hold_set or ''}#{len(self.resolutions)}"

    def to_dict(self) -> dict[str, Any]:
        return {
            "task_id": self.task_id,
            "title": self.title,
            "repo": self.repo,
            "kind": self.kind,
            "active": self.active,
            "hold_set": self.hold_set,
            "until": self.until,
            "reason": self.reason,
            "owner": self.owner,
            "origin": self.origin,
            "category": self.category,
            "if_no": self.if_no,
            "recommendation": self.recommendation,
            "frozen_project": self.frozen_project,
            "resolutions": [r.to_dict() for r in self.resolutions],
            "reconcile_notes": [n.to_dict() for n in self.reconcile_notes],
            "retained_deliverable": self.retained_deliverable.to_dict() if self.retained_deliverable else None,
            "historical_deliverables": [h.to_dict() for h in self.historical_deliverables],
        }

    @classmethod
    def from_dict(cls, raw: Mapping[str, Any]) -> HoldEntry:
        if not isinstance(raw, Mapping):
            raise TypeError("hold entry must be an object")
        task_id = raw["task_id"]
        if not isinstance(task_id, str) or not task_id:
            raise TypeError("hold entry task_id must be a non-empty string")
        active = raw.get("active")
        if not isinstance(active, bool):
            raise TypeError("hold entry active must be a boolean")
        owner = raw.get("owner", "unrecorded")
        if owner not in ("captain", "unrecorded"):
            raise ValueError(f"invalid hold entry owner: {owner!r}")
        for req_key, default in (("title", ""), ("repo", "firstmate"), ("kind", "captain"), ("reason", "")):
            val = raw.get(req_key, default)
            if not isinstance(val, str):
                raise TypeError(f"hold entry {req_key} must be a string")
        if "reason" not in raw:
            raise KeyError("reason")
        for opt_key in ("hold_set", "until", "origin", "category", "if_no", "recommendation", "frozen_project"):
            opt_val = raw.get(opt_key)
            if opt_val is not None and not isinstance(opt_val, str):
                raise TypeError(f"hold entry {opt_key} must be a string or null")
        category = raw.get("category")
        if category is not None and category not in _HOLD_CATEGORIES:
            raise ValueError(f"invalid hold entry category: {category!r}")
        res_raw = raw.get("resolutions")
        if res_raw is None:
            res_raw = ()
        elif not isinstance(res_raw, (list, tuple)):
            raise TypeError("resolutions must be a list")
        notes_raw = raw.get("reconcile_notes")
        if notes_raw is None:
            notes_raw = ()
        elif not isinstance(notes_raw, (list, tuple)):
            raise TypeError("reconcile_notes must be a list")
        retained_raw = raw.get("retained_deliverable")
        if retained_raw is not None and not isinstance(retained_raw, Mapping):
            raise TypeError("retained_deliverable must be an object or null")
        hist_raw = raw.get("historical_deliverables")
        if hist_raw is None:
            hist_raw = ()
        elif not isinstance(hist_raw, (list, tuple)):
            raise TypeError("historical_deliverables must be a list")
        return cls(
            task_id=task_id,
            title=raw.get("title", ""),
            repo=raw.get("repo", "firstmate"),
            kind=raw.get("kind", "captain"),
            active=active,
            hold_set=raw.get("hold_set"),
            until=raw.get("until"),
            reason=raw["reason"],
            owner=owner,  # type: ignore[arg-type]
            origin=raw.get("origin"),
            category=category,  # type: ignore[arg-type]
            if_no=raw.get("if_no"),
            recommendation=raw.get("recommendation"),
            frozen_project=raw.get("frozen_project"),
            resolutions=tuple(HoldResolution.from_dict(r) for r in res_raw),
            reconcile_notes=tuple(ReconcileNote.from_dict(n) for n in notes_raw),
            retained_deliverable=RetainedDeliverable.from_dict(retained_raw) if retained_raw is not None else None,
            historical_deliverables=tuple(RetainedDeliverable.from_dict(h) for h in hist_raw),
        )


@dataclass(frozen=True)
class BacklogRow:
    id: str
    title: str
    state: Literal["queued", "in_flight", "done"]
    kind: str | None
    repo: str | None
    held: bool
    hold_kind: str | None
    hold_until: str | None
    blocked_by: tuple[str, ...]
    pr_url: str | None
    report_path: str | None
    hold_reason: str = ""
    body: str = ""
    created: str = ""


@dataclass(frozen=True)
class HoldRequest:
    task_id: str
    reason: str | None = None
    category: HoldCategory | None = None
    if_no: str | None = None
    title: str | None = None
    repo: str | None = None
    origin: str | None = None
    until: str | None = None
    owner: Literal["captain", "unrecorded"] | None = None
    recommendation: str | None = None
    freeze_project: str | None = None
    recommendation_given: bool = False
    category_given: bool = False
    if_no_given: bool = False
    owner_given: bool = False


@dataclass(frozen=True)
class ResolveRequest:
    mode: Literal[
        "answer",
        "answers_batch",
        "withdraw",
        "reconcile_close",
        "reconcile_note",
        "reconcile_close_key",
    ]
    task_id: str | None = None
    text: str | None = None
    decision_file: Path | None = None
    release: bool = False
    auto_release: bool = False
    ruling_id: str | None = None
    verified_outcome: Literal["answered", "moot"] | None = None
    source: str | None = None
    any_origin: bool = False
    legacy_origin: str | None = None
    key_answers: Sequence[tuple[str, ...]] = ()
    owner_id: str | None = None
    key: str | None = None
    expected_identity: str | None = None


@dataclass(frozen=True)
class ResolveResult:
    ok: bool
    exit_code: int
    outcome: str
    task_id: str | None = None
    closed: int = 0
    skipped: int = 0
    occurrence: int = 0
    evidence_path: str | None = None
    entries: tuple[dict[str, Any], ...] = ()
    message: str = ""


@dataclass(frozen=True)
class AttestationResult:
    ok: bool
    origin_id: str
    keys: tuple[str, ...]
    verify_only: bool = False
    attested_by_prefix: tuple[str, ...] = ()
    attested_by_archive: tuple[str, ...] = ()
    attested_by_archive_resolved: tuple[str, ...] = ()
    unrecorded_origin: tuple[str, ...] = ()
    message: str = ""


@dataclass(frozen=True)
class ReconcileBatchResult:
    ok: bool
    created: int
    skipped: int
    results: tuple[dict[str, Any], ...] = ()


@dataclass(frozen=True)
class LedgerQuery:
    view: Literal[
        "holds",
        "open",
        "open_bound",
        "frozen",
        "bundle_call",
        "diverged",
        "reconcile_list",
    ]
    task_id: str | None = None
    project: str | None = None
    source_id: str | None = None
    card_key: str | None = None
    identity: bool = False
    distinguish_absent: bool = False
    bundle_path: str | None = None
    tips: tuple[str, ...] = ()
    now_epoch: int | None = None
    age_days: int = 14


@dataclass(frozen=True)
class LedgerView:
    ok: bool
    exit_code: int
    payload: dict[str, Any]
    error: str = ""


class BacklogAdapter(Protocol):
    def probe(self, task_id: str) -> BacklogRow | None: ...

    def list_rows(self, *, include_deps: bool = False) -> Sequence[BacklogRow]: ...

    def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> str: ...

    def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None: ...

    def release_hold(self, task_id: str, summary_body: str) -> None: ...

    def complete_task(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> tuple[str, ...]: ...

    def reopen_retained(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> None: ...

    def hydrate_legacy(
        self,
        task_id: str,
        origin: str | None = None,
        *,
        allow_archive: bool = False,
        allow_migrated: bool = True,
        migrated_only: bool = False,
    ) -> tuple[HoldEntry, str] | None: ...


# ---------------------------------------------------------------------------
# Filesystem containment, locking, and security primitives
# ---------------------------------------------------------------------------


def _read_nofollow_bytes(path: Path) -> bytes:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError(errno.EINVAL, "not a regular file")
        chunks: list[bytes] = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def _assert_parent_authorized(
    path: Path, label: str, root: Path, *, fm_home: Path | None = None, parent_only: bool = False
) -> None:
    try:
        if os.path.islink(root):
            raise HoldLedgerError(f"{label} authorized directory must not be a symlink: {root}")
        root_real = Path(os.path.realpath(root))
    except HoldLedgerError:
        raise
    except OSError as exc:
        raise HoldLedgerError(f"{label} authorized directory cannot be resolved at {root}: {exc}") from exc
    if not root_real.is_dir():
        raise HoldLedgerError(f"{label} authorized directory is not a directory at {root}")

    if fm_home is not None:
        try:
            home_str = str(fm_home)
            root_str = str(root)
            if root_str == home_str or root_str.startswith(home_str.rstrip("/") + "/"):
                home_real = Path(os.path.realpath(fm_home))
                if root_real != home_real and home_real not in root_real.parents:
                    raise HoldLedgerError(f"{label} authorized directory resolves outside this home at {root}")
        except OSError as exc:
            raise HoldLedgerError(f"{label} home directory cannot be resolved at {fm_home}: {exc}") from exc

    parent = path.parent
    try:
        if os.path.islink(parent):
            raise HoldLedgerError(f"{label} parent directory must not be a symlink: {path}")
        parent_real = Path(os.path.realpath(parent))
    except HoldLedgerError:
        raise
    except OSError as exc:
        raise HoldLedgerError(f"{label} parent directory cannot be resolved at {path}: {exc}") from exc

    expected = parent_real / path.name
    if root_real not in expected.parents:
        raise HoldLedgerError(f"{label} resolves outside its authorized directory at {path}")

    if not parent_only and os.path.lexists(path):
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise HoldLedgerError(f"{label} is unsafe: {path}")
        try:
            actual_real = Path(os.path.realpath(path))
        except OSError as exc:
            raise HoldLedgerError(f"{label} cannot be resolved at {path}: {exc}") from exc
        if actual_real != expected:
            raise HoldLedgerError(f"{label} resolves through a different final path at {path}")


def _ensure_secure_dir(path: Path, label: str, root: Path, *, fm_home: Path | None = None) -> None:
    if os.path.lexists(path):
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise HoldLedgerError(f"{label} is unsafe: {path}")
    else:
        os.makedirs(path, mode=0o700, exist_ok=True)
    # Verify final canonical parent containment if path is strictly under root.
    root_real = Path(os.path.realpath(root))
    path_real = Path(os.path.realpath(path))
    if path_real != root_real and root_real not in path_real.parents:
        raise HoldLedgerError(f"{label} resolves outside its authorized directory at {path}")
    if fm_home is not None:
        home_real = Path(os.path.realpath(fm_home))
        root_str = str(root)
        home_str = str(fm_home)
        if root_str == home_str or root_str.startswith(home_str.rstrip("/") + "/"):
            if root_real != home_real and home_real not in root_real.parents:
                raise HoldLedgerError(f"{label} resolves outside this home at {path}")


def _atomic_write_0600(
    path: Path, data: str | bytes, *, root: Path, label: str, fm_home: Path | None = None
) -> None:
    raw = data.encode("utf-8") if isinstance(data, str) else data
    _ensure_secure_dir(path.parent, f"{label} directory", root, fm_home=fm_home)
    _assert_parent_authorized(path, label, root, fm_home=fm_home, parent_only=False)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(raw)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, path)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _read_regular_text(
    path: Path, label: str, root: Path, *, fm_home: Path | None = None
) -> str | None:
    if not os.path.lexists(path):
        return None
    _assert_parent_authorized(path, label, root, fm_home=fm_home, parent_only=False)
    try:
        raw = _read_nofollow_bytes(path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise HoldLedgerError(f"{label} cannot be read: {path}: {exc}") from exc
    if b"\x00" in raw:
        raise HoldLedgerError(f"{label} contains NUL bytes: {path}")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise HoldLedgerError(f"{label} is not valid UTF-8: {path}: {exc}") from exc


def _load_duration_module() -> Any:
    path = _BIN_DIR / "fm-duration.py"
    spec = importlib.util.spec_from_file_location("fm_duration", path)
    if spec is None or spec.loader is None:
        raise BacklogUnavailableError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _validate_slug(label: str, value: str, *, max_len: int | None = _MAX_ID_LEN, reject_dots: bool = True) -> str:
    if not value or not _SLUG_RE.match(value):
        raise HoldLedgerError(f"{label} must be a non-empty privacy-safe slug: {value}")
    if reject_dots and value in (".", ".."):
        raise HoldLedgerError(f"{label} must be a non-empty privacy-safe slug: {value}")
    if max_len is not None and len(value) > max_len:
        raise HoldLedgerError(f"{label} must be at most {max_len} characters: {value}")
    return value


def _validate_source_id(source_id: str) -> str:
    return _validate_slug("source-id", source_id, max_len=_MAX_SOURCE_ID_LEN)


def _validate_one_line(label: str, value: str) -> str:
    if "\n" in value or "\r" in value:
        raise HoldLedgerError(f"{label} must fit on one line")
    return value


def _sanitize_field(text: str, *, limit: int = 512) -> str:
    cleaned = "".join(
        " " if ch in ("\n", "\r", "\t") else ("" if ord(ch) < 32 or ord(ch) == 127 else ch)
        for ch in text
    )
    return cleaned[:limit]


def _sanitize_one_line_reason(reason: str, *, limit: int | None = _MAX_REASON_CHARS) -> str:
    """Project arbitrary captain hold reason to a clean one-line scalar, <=160 chars for tasks-axi."""
    parts = [line.strip() for line in reason.replace("\r\n", "\n").replace("\r", "\n").split("\n")]
    joined = "; ".join(p for p in parts if p)
    if not joined:
        joined = reason.strip()
    out_chars: list[str] = []
    for ch in joined:
        if ch == "(":
            out_chars.append("[")
        elif ch == ")":
            out_chars.append("]")
        elif ch == "\t":
            out_chars.append(" ")
        elif ord(ch) < 32 or ord(ch) == 127:
            continue
        else:
            out_chars.append(ch)
    sanitized = re.sub(r"(blocked-by|parent|discovered-from):", r"\1 -", "".join(out_chars).strip())
    if limit is not None and len(sanitized) > limit:
        sanitized = sanitized[: limit - 3].rstrip() + "..."
    return sanitized


def _default_utc_now() -> str:
    override = os.environ.get("FM_CAPTAIN_HOLD_NOW", "").strip()
    if override:
        if not _UTC_STAMP_RE.match(override):
            raise HoldLedgerError("FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp")
        return override
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _parse_utc_epoch(stamp: str | None) -> int | None:
    if not stamp:
        return None
    s = stamp.strip()
    try:
        if _UTC_STAMP_RE.match(s):
            return int(datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())
        if _DATE_RE.match(s):
            return int(datetime.strptime(s, "%Y-%m-%d").replace(tzinfo=timezone.utc).timestamp())
    except ValueError:
        return None
    return None


def _strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text)


def _split_toon_fields(line: str) -> list[str]:
    fields: list[str] = []
    i = 0
    n = len(line)
    while i < n:
        if line[i] == '"':
            j = i + 1
            while j < n:
                ch = line[j]
                if ch == "\\":
                    j += 2
                    continue
                if ch == '"':
                    j += 1
                    break
                j += 1
            fields.append(line[i:j])
            i = j
            if i < n and line[i] == ",":
                i += 1
                if i == n:
                    fields.append("")
        else:
            j = line.find(",", i)
            if j < 0:
                fields.append(line[i:])
                break
            fields.append(line[i:j])
            i = j + 1
            if i == n:
                fields.append("")
    return fields


def _decode_toon_scalar(token: str) -> str:
    s = token.strip()
    if s.startswith('"') and s.endswith('"'):
        try:
            decoded = json.loads(s)
            if isinstance(decoded, str):
                return "" if decoded == "-" else decoded
        except json.JSONDecodeError:
            return s
    return "" if s == "-" else s


def _lf_lines(text: str) -> list[str]:
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def _decode_toon_list(token: str) -> tuple[str, ...]:
    val = _decode_toon_scalar(token)
    if not val or val == "none":
        return ()
    return tuple(item.strip() for item in val.split(",") if item.strip())


def _trim_blank_lines(text: str) -> str:
    lines = text.rstrip().split("\n")
    while lines and not lines[0].strip():
        lines.pop(0)
    return "\n".join(lines)


def _render_summary_body(entry: HoldEntry, raw_legacy_notes: str = "") -> str:
    """One-way human-readable Markdown summary projected to tasks-axi."""
    lines: list[str] = []
    if entry.hold_set:
        lines.append(f"Hold set: {entry.hold_set}")
    if entry.owner:
        lines.append(f"Decision owner: {entry.owner}")
    if entry.origin:
        lines.append(f"Origin: {entry.origin}")
    if entry.frozen_project:
        lines.append(f"Freezes project: {entry.frozen_project}")
    if entry.category:
        lines.append(f"Boundary: {entry.category}")
    if entry.if_no:
        lines.append(f"If no: {entry.if_no}")
    if entry.recommendation:
        lines.append(f"Recommendation: {entry.recommendation}")
    if entry.reason:
        lines.extend(["", entry.reason])
    for res in reversed(entry.resolutions):
        section = [
            "Resolution recorded by fm-captain-hold.",
            f"Resolution mode: {res.mode}",
        ]
        if res.resolves_hold_set:
            section.append(f"Resolves hold set: {res.resolves_hold_set}")
        if res.resolved_at:
            section.append(f"Resolved at: {res.resolved_at}")
        section.extend(["", res.text])
        lines.extend(["", *section])
    for note in entry.reconcile_notes:
        lines.extend(["", f"Reconciled ({note.at} | {note.source}):", note.text])
    for hist in entry.historical_deliverables:
        lines.append(f"Historical deliverable of the finished work: {_format_deliverable(hist)}")
    if entry.retained_deliverable is not None:
        lines.append(f"Deliverable of the finished work: {_format_deliverable(entry.retained_deliverable)}")
    content = "\n".join(lines).replace("<!-- fm-hold-ledger:", "<!-- fm-hold-ledger\\:")
    block = "\n".join([_LEDGER_BODY_BEGIN, content, _LEDGER_BODY_END]) if lines else ""
    notes = _trim_blank_lines(raw_legacy_notes)
    if notes and block:
        return f"{block}\n\n{notes}"
    return block or notes


def _preserved_user_body(raw_body: str, prev_entry: HoldEntry | None = None) -> str:
    """Keep user-authored body lines while removing only an identifiable generated ledger block."""
    if not raw_body.strip():
        return ""
    lines = _lf_lines(raw_body)
    # 1. The generated block HoldLedger writes at the head of the body.
    if lines[0].strip() == _LEDGER_BODY_BEGIN:
        for e_idx in range(1, len(lines)):
            if lines[e_idx].strip() == _LEDGER_BODY_END:
                return _trim_blank_lines("\n".join(lines[e_idx + 1 :]))
    # 2. Unmarked body with no prior HoldEntry is 100% user-authored.
    if prev_entry is None:
        return _trim_blank_lines(raw_body)
    # 3. Pre-marker legacy prose block: strip only the structured legacy header/deliverable lines,
    # never matching arbitrary user-authored lines by value.
    idx = 0
    if lines and lines[0].startswith("Captain hold set: "):
        while idx < len(lines) and lines[idx].startswith(_LEGACY_HEADER_PREFIXES):
            idx += 1
        while idx < len(lines) and not lines[idx].strip():
            idx += 1
    kept = lines[idx:]
    if prev_entry.retained_deliverable is not None:
        d_line = f"Deliverable of the finished work: {_format_deliverable(prev_entry.retained_deliverable)}"
        kept = [ln for ln in kept if ln.strip() != d_line]
    return _trim_blank_lines("\n".join(kept))


def _format_deliverable(d: RetainedDeliverable) -> str:
    if d.kind == "report":
        return f"report {d.value}"
    if d.kind == "pr":
        return f"PR {d.value}"
    if d.kind == "gerrit":
        return f"Gerrit change {d.value}"
    return d.value


# ---------------------------------------------------------------------------
# Shell / wake / lease coordination helpers
# ---------------------------------------------------------------------------


def _control_lock_held_by_ancestor(lock_path: Path) -> bool:
    """True when the recorded holder of a control lock is a process this one descends from."""
    try:
        holder = int((lock_path / "pid").read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return False
    try:
        listing = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, check=False).stdout
    except OSError:
        return False
    parents: dict[int, int] = {}
    for line in listing.splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[0].isdigit() and fields[1].isdigit():
            parents[int(fields[0])] = int(fields[1])
    pid = os.getppid()
    seen: set[int] = set()
    while pid > 1 and pid not in seen:
        if pid == holder:
            return True
        seen.add(pid)
        pid = parents.get(pid, 0)
    return False


@contextmanager
def _control_lock(context: HomeContext, task_id: str) -> Iterator[None]:
    """Acquire <state_dir>/.control-<task_id>.lock using fm-wake-lib protocol."""
    _ensure_secure_dir(context.state_dir, "state directory", context.state_dir, fm_home=context.fm_home)
    lock_path = context.state_dir / f".control-{task_id}.lock"
    yielded = False
    use_fast = os.environ.get("_fm_lock_identity_bound", "pid") != "identity"
    if use_fast:
        lock_real = Path(os.path.realpath(context.state_dir)) / lock_path.name
        owner_dir = Path(tempfile.mkdtemp(prefix=f"{lock_real.name}.owner.", dir=str(lock_real.parent)))
        pid_file = owner_dir / "pid"
        acquired_fast = False
        try:
            pid_file.write_text(f"{os.getpid()}\n", encoding="utf-8")
            os.symlink(str(owner_dir), str(lock_real))
            steal = Path(f"{lock_real}.steal")
            if os.readlink(lock_real) == str(owner_dir) and not os.path.lexists(steal):
                acquired_fast = True
        except FileExistsError:
            acquired_fast = False
        except OSError:
            acquired_fast = False

        if acquired_fast:
            try:
                yielded = True
                yield
            finally:
                try:
                    if os.path.islink(lock_real) and os.readlink(lock_real) == str(owner_dir):
                        os.unlink(lock_real)
                except OSError:
                    pass
                for name in ("pid", "role", "pid-identity"):
                    try:
                        (owner_dir / name).unlink()
                    except OSError:
                        pass
                try:
                    owner_dir.rmdir()
                except OSError:
                    pass
            return
        for name in ("pid",):
            try:
                (owner_dir / name).unlink()
            except OSError:
                pass
        try:
            owner_dir.rmdir()
        except OSError:
            pass

    if yielded:
        return
    if _control_lock_held_by_ancestor(lock_path):
        yield
        return
    # Contended, stale, or identity-bound lock: delegate acquisition/reap to fm-wake-lib.sh
    helper_script = (
        'set -u; . "$1/fm-wake-lib.sh"; '
        'if ! fm_lock_acquire_wait "$2"; then exit 1; fi; '
        'printf "ACQUIRED\\n"; read -r _ || true; fm_lock_release "$2"'
    )
    proc = subprocess.Popen(
        ["bash", "-c", helper_script, "_", str(_BIN_DIR), str(lock_path)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        line = proc.stdout.readline() if proc.stdout else ""
        if line.strip() != "ACQUIRED":
            err = proc.stderr.read().strip() if proc.stderr else ""
            proc.wait()
            raise HoldLedgerError(err or f"cannot control task {task_id}: busy")
        yield
    finally:
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.write("RELEASE\n")
                proc.stdin.flush()
                proc.stdin.close()
        except OSError:
            pass
        rc = proc.wait()
        if rc != 0:
            err = proc.stderr.read().strip() if proc.stderr else ""
            if err:
                sys.stderr.write(f"fm-captain-hold: {err}\n")


@contextmanager
def _meta_lock(context: HomeContext, origin_id: str) -> Iterator[None]:
    """Acquire <state_dir>/.meta-<origin_id>.lock when metadata exists."""
    meta = context.state_dir / f"{origin_id}.meta"
    if not os.path.isfile(meta):
        yield
        return
    lock_path = context.state_dir / f".meta-{origin_id}.lock"
    lock_real = Path(os.path.realpath(context.state_dir)) / lock_path.name
    owner_dir = Path(tempfile.mkdtemp(prefix=f"{lock_real.name}.owner.", dir=str(lock_real.parent)))
    acquired_fast = False
    if os.environ.get("_fm_lock_identity_bound", "pid") != "identity":
        try:
            (owner_dir / "pid").write_text(f"{os.getpid()}\n", encoding="utf-8")
            os.symlink(str(owner_dir), str(lock_real))
            if os.readlink(lock_real) == str(owner_dir) and not os.path.lexists(f"{lock_real}.steal"):
                acquired_fast = True
        except OSError:
            acquired_fast = False
    if acquired_fast:
        try:
            yield
        finally:
            try:
                if os.path.islink(lock_real) and os.readlink(lock_real) == str(owner_dir):
                    os.unlink(lock_real)
            except OSError:
                pass
            for name in ("pid", "role", "pid-identity"):
                try:
                    (owner_dir / name).unlink()
                except OSError:
                    pass
            try:
                owner_dir.rmdir()
            except OSError:
                pass
        return
    try:
        (owner_dir / "pid").unlink()
    except OSError:
        pass
    try:
        owner_dir.rmdir()
    except OSError:
        pass
    helper_script = (
        'set -u; . "$1/fm-wake-lib.sh"; '
        'if ! fm_lock_acquire_wait "$2"; then exit 1; fi; '
        'printf "ACQUIRED\\n"; read -r _ || true; fm_lock_release "$2"'
    )
    proc = subprocess.Popen(
        ["bash", "-c", helper_script, "_", str(_BIN_DIR), str(lock_path)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        line = proc.stdout.readline() if proc.stdout else ""
        if line.strip() != "ACQUIRED":
            proc.wait()
            raise HoldLedgerError("could not acquire task metadata lock")
        yield
    finally:
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.write("RELEASE\n")
                proc.stdin.flush()
                proc.stdin.close()
        except OSError:
            pass
        proc.wait()


def _forbid_branch_if_needed(context: HomeContext, action_label: str) -> None:
    actor = os.environ.get("FM_SUPERVISION_ACTOR", "main")
    if actor == "main":
        return
    cmd = (
        'set -u; export FM_HOME="$1" STATE="$2" FM_STATE_OVERRIDE="$2"; '
        '. "$3/fm-lease-lib.sh"; fm_lease_forbid_branch "$4" --away-relocated'
    )
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(context.fm_home), str(context.state_dir), str(_BIN_DIR), action_label],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).strip()
        if msg:
            sys.stderr.write(msg + "\n")
        raise HoldLedgerError("", exit_code=proc.returncode)


def _parent_channel_destination(context: HomeContext) -> Path | None:
    if not os.path.lexists(context.fm_home / ".fm-secondmate-home"):
        return None
    cmd = '. "$3/fm-parent-channel-lib.sh"; fm_parent_channel_destination "$1" "$2"'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(context.fm_home), str(context.state_dir), str(_BIN_DIR)],
        capture_output=True,
        text=True,
        check=False,
    )
    path = proc.stdout.rstrip("\n")
    return Path(path) if proc.returncode == 0 and path else None


def _publish_parent_channel(context: HomeContext, task_id: str, occurrence: int, verb: str, note: str) -> bool:
    """Publish status line on parent channel when home is a secondmate home."""
    if not os.path.lexists(context.fm_home / ".fm-secondmate-home"):
        return True
    key = f"captain-hold-{task_id}-{occurrence}"
    safe_note = _sanitize_field(note, limit=512)
    cmd = (
        'set -u; export FM_HOME="$1" FM_STATE_OVERRIDE="$2" FM_DATA_OVERRIDE="$3"; '
        '. "$4/fm-parent-channel-lib.sh"; '
        'clean=$(fm_parent_channel_clean_note "$7"); '
        'fm_parent_channel_report "$FM_HOME" "$2" "$5 [key=$6]: $clean"'
    )
    proc = subprocess.run(
        [
            "bash",
            "-c",
            cmd,
            "_",
            str(context.fm_home),
            str(context.state_dir),
            str(context.data_dir),
            str(_BIN_DIR),
            verb,
            key,
            safe_note,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode in (0, 1):
        return True
    if proc.stderr:
        sys.stderr.write(proc.stderr if proc.stderr.endswith("\n") else proc.stderr + "\n")
    sys.stderr.write(
        f"actionable: captain hold {task_id} is recorded in this home but its {verb} line did not reach the parent channel (rc={proc.returncode})\n"
    )
    return False


def _deliverable_ledger_args(deliverable: RetainedDeliverable | None) -> tuple[str, str]:
    if deliverable is None:
        return "none", ""
    if deliverable.kind == "report":
        return "report", ""
    if deliverable.kind in ("pr", "gerrit"):
        return "merged_pr", deliverable.value
    if deliverable.kind == "dropped":
        return "drop_file", ""
    if deliverable.kind == "bundle":
        return "none", ""
    if "preserved in bundle /" in deliverable.value or "not landed" in deliverable.value:
        return "none", ""
    return "local_main", ""


def _append_fleet_ledger(context: HomeContext, event: str, *args: str) -> None:
    config_file = context.config_dir / "fleet-ledger"
    if not os.path.lexists(config_file):
        return
    env = dict(os.environ)
    env["FM_HOME"] = str(context.fm_home)
    env["FM_STATE_OVERRIDE"] = str(context.state_dir)
    env["FM_CONFIG_OVERRIDE"] = str(context.config_dir)
    subprocess.run(
        [str(_BIN_DIR / "fm-fleet-ledger.sh"), event, *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


def _status_self_announced_append(context: HomeContext, status_file: Path, lines: Sequence[str]) -> None:
    if not lines:
        return
    cmd = (
        'set -u; . "$1/fm-wake-lib.sh"; '
        'state=$2; file=$3; shift 3; '
        'fm_wake_status_append_self_announced "$state" "$file" "$@"'
    )
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(context.state_dir), str(status_file), *lines],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 2:
        raise HoldLedgerError(proc.stderr.strip() or f"cannot append to {status_file}")


def _status_open_decisions(status_file: Path) -> list[tuple[str, str, str]]:
    cmd = 'set -u; . "$1/fm-classify-lib.sh"; status_open_decisions "$2"'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(status_file)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise HoldLedgerError(proc.stderr.strip() or f"cannot read status decisions from {status_file}")
    out: list[tuple[str, str, str]] = []
    for raw in proc.stdout.splitlines():
        if not raw.strip():
            continue
        parts = raw.split("\t")
        if len(parts) >= 2 and parts[1]:
            out.append((parts[0], parts[1], parts[-1] if len(parts) > 2 else ""))
    return out


def _status_key_closing_verb(status_file: Path, key: str) -> str:
    cmd = 'set -u; . "$1/fm-classify-lib.sh"; status_key_closing_verb "$2" "$3"'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(status_file), key],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def _status_event_recorded(status_file: Path, line: str) -> bool:
    cmd = 'set -u; . "$1/fm-classify-lib.sh"; status_event_recorded "$2" "$3"'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(status_file), line],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def _status_stamp_width() -> int:
    cmd = 'set -u; . "$1/fm-classify-lib.sh"; . "$1/fm-line-cap-lib.sh"; printf "%s\\n" "$((FM_LINE_CAP_DEFAULT - $(status_stamp_width)))"'
    proc = subprocess.run(["bash", "-c", cmd, "_", str(_BIN_DIR)], capture_output=True, text=True, check=False)
    try:
        return int(proc.stdout.strip())
    except ValueError:
        return 220


def _cap_line_matches(line: str, limit: int) -> bool:
    cmd = 'set -u; . "$1/fm-line-cap-lib.sh"; fm_cap_line_var "$2" "$3"; [ "$FM_LINE_CAP_LINE" = "$2" ]'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), line, str(limit)],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def _same_hold_opening(row_state: str, cur_set: str | None, latest_res: HoldResolution) -> bool:
    if row_state == "done" and not cur_set:
        return True
    return (latest_res.resolves_hold_set or "") == (cur_set or "")


def _status_bound_value(raw: str, default: int) -> int:
    val_str = raw.strip()
    if not val_str or not val_str.isdigit():
        return default
    val = int(val_str, 10)
    return val if val > 0 else default


def _status_read_limit_bytes() -> int:
    cap = _status_bound_value(os.environ.get("FM_STATUS_CAP_BYTES", ""), _STATUS_CAP_BYTES_DEFAULT)
    reserve = _status_bound_value(
        os.environ.get("FM_STATUS_CAP_RESERVE_BYTES", ""), _STATUS_CAP_RESERVE_BYTES_DEFAULT
    )
    return cap + reserve


def _read_status_capped(status_file: Path) -> str | None:
    """Read a status log whole only when within FM_STATUS_CAP_BYTES + reserve."""
    if os.environ.get("FM_STATUS_SIZE_READER", "").strip():
        proc = subprocess.run(
            ["bash", "-c", 'set -u; . "$1/fm-classify-lib.sh"; fm_status_cat "$2"', "_", str(_BIN_DIR), str(status_file)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 2:
            if proc.stderr:
                sys.stderr.write(proc.stderr)
            return None
        return proc.stdout if proc.returncode == 0 else None

    limit = _status_read_limit_bytes()
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(status_file, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None
        size = st.st_size
        if size > limit:
            sys.stderr.write(
                f"fm-status: refused to read {status_file.name}: a span of {size} bytes is past the read limit of {limit} bytes (cap plus reserve); nothing was read and nothing was changed. Read its tail with tail -c, or tear the lane down to retire the log\n"
            )
            return None
        if size == 0:
            return ""
        chunks: list[bytes] = []
        remaining = size
        while remaining > 0:
            chunk = os.read(fd, min(65536, remaining))
            if not chunk:
                return None
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks).decode("utf-8", errors="replace")
    except OSError:
        return None
    finally:
        os.close(fd)


def _answered_by_role(context: HomeContext) -> str:
    cmd = 'set -u; . "$1/fm-answered-by-lib.sh"; fm_answered_by_home_role "$2" "$3"'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(context.fm_home), str(context.state_dir)],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.stdout.strip() or "main"


def _local_home_chain(context: HomeContext) -> list[Path]:
    cmd = (
        'set -u; export FM_HOME="$1" FM_STATE_OVERRIDE="$2"; '
        '. "$3/fm-parent-channel-lib.sh"; '
        'rc=0; fm_parent_channel_destination "$FM_HOME" "$FM_STATE_OVERRIDE" >/dev/null || rc=$?; '
        'if [ "$rc" -eq 1 ]; then exit 10; fi; '
        'if [ "$rc" -ne 0 ]; then printf "the parent binding of secondmate home %s cannot be read\\n" "$FM_HOME" >&2; exit 2; fi; '
        '[ "$FM_PARENT_CHANNEL_ROUTE" = local ] || exit 10; '
        'fm_local_home_chain "$FM_HOME"'
    )
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(context.fm_home), str(context.state_dir), str(_BIN_DIR)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == 10:
        return []
    if proc.returncode != 0:
        detail = proc.stderr.strip() or f"the parent binding of secondmate home {context.fm_home} cannot be read"
        raise HoldLedgerError(detail, exit_code=2)
    paths = [Path(line.strip()) for line in proc.stdout.splitlines() if line.strip()]
    return paths[1:]  # skip self


def _check_ancestor_parent_binding(ctx: HomeContext) -> None:
    cmd = (
        'set -u; . "$1/fm-parent-channel-lib.sh"; '
        'rc=0; fm_parent_channel_destination "$2" "$3" >/dev/null || rc=$?; '
        '[ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]'
    )
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), str(ctx.fm_home), str(ctx.state_dir)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise HoldLedgerError(
            f"the parent binding of secondmate home {ctx.fm_home} cannot be read",
            exit_code=2,
        )


def _decision_key_transition_allowed(key: str, note: str) -> bool:
    prefixes_raw = os.environ.get("FM_CLASSIFY_RESERVED_KEY_PREFIXES", "pending-reply-")
    for prefix in prefixes_raw.split():
        if key.startswith(prefix):
            return bool(re.match(rf"^{re.escape(prefix)}[^:]*:", note))
    return True


def _is_gerrit_url(url: str) -> bool:
    cmd = 'set -u; . "$1/fm-pr-lib.sh"; fm_pr_url_parse "$2" && [ "$FM_PR_PROVIDER" = gerrit ]'
    proc = subprocess.run(
        ["bash", "-c", cmd, "_", str(_BIN_DIR), url],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def _artifact_supported(task_id: str, d: RetainedDeliverable) -> bool:
    if d.kind == "pr":
        return not _is_gerrit_url(d.value)
    if d.kind == "report":
        return d.value == f"data/{task_id}/report.md"
    return False


# ---------------------------------------------------------------------------
# TasksAxiBacklogAdapter & InMemoryBacklogAdapter
# ---------------------------------------------------------------------------


class TasksAxiBacklogAdapter:
    """Production BacklogAdapter backed by tasks-axi CLI and bounded reads."""

    def __init__(self, context: HomeContext) -> None:
        self.context = context
        self._duration_mod: Any | None = None
        self._checked_compatible = False

    def _duration(self) -> Any:
        if self._duration_mod is None:
            self._duration_mod = _load_duration_module()
        return self._duration_mod

    def _inactivity_limit(self) -> float:
        mod = self._duration()
        raw = os.environ.get("FM_BACKLOG_ROW_TIMEOUT_SECS", "").strip()
        if raw:
            try:
                val = float(raw)
                if val > 0:
                    return val
            except ValueError:
                pass
        return float(mod.NO_PROGRESS_LIMIT)

    def _addressing(self) -> tuple[Path, str, Path | None]:
        data = self.context.resolve_data_dir()
        root = data.parent
        if root.is_symlink() or not root.is_dir():
            raise BacklogUnavailableError(f"backlog root is unavailable: {root}")
        backend = self._resolve_backend(root)
        if backend == "markdown":
            backlog = data / "backlog.md"
            try:
                st = os.lstat(backlog)
            except FileNotFoundError:
                st = None
            except OSError as exc:
                raise BacklogUnavailableError(f"backlog file cannot be checked: {backlog}: {exc}") from exc
            if st is not None and stat.S_ISLNK(st.st_mode):
                raise BacklogUnavailableError(f"backlog file must not be a symlink: {backlog}")
            return root, backend, backlog
        return root, backend, None

    @staticmethod
    def _read_backend_from_toml(toml_path: Path) -> str | None:
        parent = toml_path.parent
        if parent.is_dir() and not os.access(parent, os.X_OK | os.R_OK):
            raise BacklogUnavailableError(f"tasks-axi backend configuration cannot be read at {toml_path}")
        if not os.path.lexists(toml_path):
            return None
        if not toml_path.is_file():
            raise BacklogUnavailableError(f"tasks-axi backend configuration cannot be read at {toml_path}")
        try:
            doc = tomllib.loads(toml_path.read_text(encoding="utf-8"))
        except OSError as exc:
            raise BacklogUnavailableError(f"tasks-axi backend configuration cannot be read at {toml_path}: {exc}") from exc
        except (UnicodeDecodeError, tomllib.TOMLDecodeError) as exc:
            raise BacklogUnavailableError(f"cannot parse {toml_path}: {exc}") from exc
        backend = doc.get("backend")
        if isinstance(backend, str) and backend.strip():
            return backend.strip()
        return None

    @classmethod
    def _resolve_backend(cls, root: Path) -> str:
        if "TASKS_AXI_BACKEND" in os.environ:
            env_backend = os.environ["TASKS_AXI_BACKEND"].strip()
            return env_backend or "markdown"
        cand = cls._read_backend_from_toml(root / ".tasks.toml")
        if cand:
            return cand
        home_env = os.environ.get("HOME", "").strip()
        if home_env:
            cand = cls._read_backend_from_toml(Path(home_env) / ".tasks-axi" / "config.toml")
            if cand:
                return cand
        return "markdown"

    def _ensure_compatible(self) -> None:
        if self._checked_compatible:
            return
        hint = os.environ.pop("FM_TASKS_AXI_COMPATIBLE", None)
        if hint == "1":
            self._checked_compatible = True
            return
        try:
            ver_proc = subprocess.run(["tasks-axi", "--version"], capture_output=True, text=True, check=False)
            upd_proc = subprocess.run(["tasks-axi", "update", "--help"], capture_output=True, text=True, check=False)
            mv_proc = subprocess.run(["tasks-axi", "mv", "--help"], capture_output=True, text=True, check=False)
        except FileNotFoundError as exc:
            raise BacklogUnavailableError("tasks-axi is not installed on PATH") from exc
        except OSError as exc:
            raise BacklogUnavailableError(f"cannot run tasks-axi: {exc}") from exc
        if ver_proc.returncode != 0:
            raise BacklogUnavailableError("compatible tasks-axi is required")
        m = re.search(r"(\d+)\.(\d+)\.(\d+)", ver_proc.stdout or "")
        if not m or tuple(int(g) for g in m.groups()) < (0, 2, 6):
            raise BacklogUnavailableError("compatible tasks-axi is required")
        if upd_proc.returncode != 0 or "--archive-body" not in (upd_proc.stdout + upd_proc.stderr):
            raise BacklogUnavailableError("compatible tasks-axi is required")
        if mv_proc.returncode != 0 or "[<id>...]" not in (mv_proc.stdout + mv_proc.stderr):
            raise BacklogUnavailableError("compatible tasks-axi is required")
        self._checked_compatible = True

    def _run_axi(
        self,
        args: Sequence[str],
        *,
        bounded: bool = False,
        extra_env: Mapping[str, str] | None = None,
        skip_file_flag: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        root, backend, backlog_file = self._addressing()
        cmd = ["tasks-axi", *args]
        if backlog_file is not None and not skip_file_flag:
            cmd.extend(["--file", str(backlog_file)])
        env = dict(os.environ)
        env.pop("TASKS_AXI_FILE", None)
        if extra_env:
            env.update(extra_env)
        deadline_raw = "" if bounded else os.environ.get("FM_TASKS_AXI_TIMEOUT", "").strip()
        if deadline_raw and not re.fullmatch(r"[1-9][0-9]*", deadline_raw):
            raise HoldLedgerError(f"FM_TASKS_AXI_TIMEOUT must be a positive integer: {deadline_raw}")
        if not bounded and not deadline_raw:
            try:
                return subprocess.run(cmd, cwd=str(root), env=env, capture_output=True, text=True, check=False)
            except FileNotFoundError as exc:
                raise BacklogUnavailableError("tasks-axi is not installed on PATH") from exc
            except OSError as exc:
                raise BacklogUnavailableError(f"cannot run tasks-axi: {exc}") from exc

        inactivity = self._inactivity_limit()
        guarded_signals = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP) if os.name == "posix" else ()
        can_trap = bool(guarded_signals) and threading.current_thread() is threading.main_thread()
        prev_handlers: dict[int, Any] = {}
        pending_sig = [0]
        spawning = True

        def _on_signal(signum: int, _frame: Any) -> None:
            pending_sig[0] = signum
            if not spawning:
                raise _SignalTerminated(signum)

        child: subprocess.Popen[str] | None = None
        if can_trap:
            for sig in guarded_signals:
                prev_handlers[sig] = signal.signal(sig, _on_signal)
        try:
            if pending_sig[0]:
                raise _SignalTerminated(pending_sig[0])
            try:
                child = subprocess.Popen(
                    cmd,
                    cwd=str(root),
                    env=env,
                    start_new_session=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
            except FileNotFoundError as exc:
                raise BacklogUnavailableError("tasks-axi is not installed on PATH") from exc
            except OSError as exc:
                raise BacklogUnavailableError(f"cannot run tasks-axi: {exc}") from exc
            spawning = False
            if pending_sig[0]:
                raise _SignalTerminated(pending_sig[0])
            if bounded:
                out, err = self._duration().communicate_progress(child, inactivity)
            else:
                out, err = child.communicate(timeout=int(deadline_raw))
            return subprocess.CompletedProcess(cmd, child.returncode, out, err)
        except subprocess.TimeoutExpired as exc:
            if child is not None:
                _reap_child_group(child)
            task_hint = args[1] if len(args) > 1 else ""
            if not bounded:
                raise HoldLedgerError(f"tasks-axi {' '.join(args[:2])} did not finish within {deadline_raw}s") from exc
            raise BacklogWedgedError(
                f"tasks-axi {' '.join(args[:2])} reached its {exc.timeout}s no-progress bound reading {task_hint}".strip()
            ) from exc
        except BaseException:
            if child is not None:
                _reap_child_group(child)
            raise
        finally:
            for sig, handler in prev_handlers.items():
                signal.signal(sig, handler)

    def _markdown_backlog_absent(self) -> bool:
        _, backend, backlog_file = self._addressing()
        if backend != "markdown" or backlog_file is None:
            return False
        try:
            os.lstat(backlog_file)
            return False
        except FileNotFoundError:
            pass
        except OSError as exc:
            raise BacklogUnavailableError(f"backlog file cannot be checked: {backlog_file}: {exc}") from exc
        parent = backlog_file.parent
        try:
            st = os.lstat(parent)
        except FileNotFoundError:
            return True
        except OSError as exc:
            raise BacklogUnavailableError(f"backlog data directory cannot be checked: {parent}: {exc}") from exc
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise BacklogUnavailableError(f"backlog data directory is unavailable: {parent}")
        if not os.access(parent, os.R_OK | os.X_OK):
            raise BacklogUnavailableError(f"backlog data directory cannot be read: {parent}")
        return True

    def _show_raw(self, task_id: str) -> str | None:
        if self._markdown_backlog_absent():
            return None
        self._ensure_compatible()
        proc = self._run_axi(["show", task_id, "--full"], bounded=True)
        out = _strip_ansi(proc.stdout or "")
        err = _strip_ansi(proc.stderr or "")
        combined = out + "\n" + err
        if proc.returncode == 0:
            return out
        if "code: NOT_FOUND" in _lf_lines(combined):
            return None
        msg = (err.splitlines() or out.splitlines() or [f"tasks-axi show {task_id} failed"])[0]
        raise BacklogUnavailableError(msg)

    @staticmethod
    def _parse_show_fields(show_text: str) -> dict[str, str]:
        fields: dict[str, str] = {}
        for line in _lf_lines(show_text):
            m = re.match(r"^  ([A-Za-z0-9_]+): (.*)$", line)
            if m:
                fields[m.group(1)] = _decode_toon_scalar(m.group(2))
        return fields

    def _matches_requested_id(self, requested_id: str, returned_id: str) -> bool:
        if returned_id == requested_id:
            return True
        root, backend, _ = self._addressing()
        if backend != "beads":
            return False
        prefix = _read_beads_settings(root / ".tasks.toml").get("prefix", "")
        if prefix:
            prefixed = f"{prefix}{requested_id}" if prefix.endswith("-") else f"{prefix}-{requested_id}"
            return returned_id == prefixed
        suffix = f"-{requested_id}"
        if not returned_id.endswith(suffix):
            return False
        head = returned_id[: -len(suffix)]
        return bool(head and head not in (".", "..") and _SLUG_RE.match(head))

    def _row_from_show(self, show_text: str, *, requested_id: str) -> BacklogRow:
        f = self._parse_show_fields(show_text)
        links = _decode_toon_list(f.get("links", ""))
        pr_url = next((l for l in links if "/pull/" in l or "/+/c/" in l or "gerrit" in l), None)
        report = next((l for l in links if l.endswith(".md") or "/report" in l), None)
        returned_id = f.get("id", "")
        state = f.get("state", "")
        if (
            not returned_id
            or returned_id in (".", "..")
            or not _SLUG_RE.match(returned_id)
            or state not in ("queued", "in_flight", "done")
            or f.get("held") not in ("yes", "no")
            or "hold_kind" not in f
        ):
            raise BacklogUnavailableError("incomplete tasks-axi show response")
        if not self._matches_requested_id(requested_id, returned_id):
            raise BacklogUnavailableError(
                f"tasks-axi show returned mismatched task id {returned_id!r} for {requested_id!r}"
            )
        return BacklogRow(
            id=returned_id,
            title=f.get("title", ""),
            state=state,  # type: ignore[arg-type]
            kind=f.get("kind") or None,
            repo=f.get("repo") or None,
            held=(f["held"] == "yes"),
            hold_kind=f.get("hold_kind") or None,
            hold_until=f.get("hold_until") or None,
            blocked_by=_decode_toon_list(f.get("blocked_by", "")),
            pr_url=pr_url,
            report_path=report,
            hold_reason=f.get("hold_reason", "") or "",
            body=f.get("body", "") or "",
            created=f.get("created", "") or "",
        )

    def probe(self, task_id: str) -> BacklogRow | None:
        raw = self._show_raw(task_id)
        if raw is None:
            return None
        return self._row_from_show(raw, requested_id=task_id)

    def _list_toon_dicts(self, fields: str, *, state_filter: str | None = None) -> list[dict[str, str]]:
        if self._markdown_backlog_absent():
            return []
        self._ensure_compatible()
        args = ["list"]
        if state_filter:
            args.extend(["--state", state_filter])
        args.extend(["--fields", fields, "--limit", "100000"])
        proc = self._run_axi(args, bounded=True)
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise BacklogUnavailableError(err or "could not list backlog rows")
        lines = _lf_lines(_strip_ansi(proc.stdout or ""))
        expected: int | None = None
        declared: int | None = None
        cols: list[str] = []
        rows: list[dict[str, str]] = []
        for line in lines:
            if line.startswith("count: "):
                try:
                    expected = int(line.split(":", 1)[1].strip())
                except ValueError:
                    raise BacklogUnavailableError("malformed tasks-axi count header")
                continue
            m = re.match(r"^tasks\[(\d+)\]\{([^}]*)\}:$", line)
            if m:
                declared = int(m.group(1))
                cols = [c.strip() for c in m.group(2).split(",")]
                continue
            if line.startswith("help["):
                break
            if cols and line.startswith("  ") and line[2:].strip():
                parts = _split_toon_fields(line[2:])
                if len(parts) != len(cols):
                    raise BacklogUnavailableError("malformed tasks-axi row width")
                rows.append({col: _decode_toon_scalar(val) for col, val in zip(cols, parts)})
        if expected is None or len(rows) != expected or (declared is not None and declared != len(rows)):
            raise BacklogUnavailableError("incomplete backlog listing")
        return rows

    def list_rows(self, *, include_deps: bool = False) -> Sequence[BacklogRow]:
        fields = "blocked_by,body,created,held,hold_kind,hold_reason,hold_until,links" + (",deps" if include_deps else "")
        required_cols = (
            "id",
            "state",
            "held",
            "hold_kind",
            "hold_reason",
            "hold_until",
            "blocked_by",
            "body",
            "created",
            "links",
        ) + (("deps",) if include_deps else ())
        by_id: dict[str, BacklogRow] = {}
        edges_by_id: dict[str, tuple[str, ...]] = {}
        order: list[str] = []
        for sf in (None, "held"):
            raw_rows = self._list_toon_dicts(fields, state_filter=sf)
            for r in raw_rows:
                rid = r.get("id", "")
                state = r.get("state", "")
                if (
                    not all(col in r for col in required_cols)
                    or not rid
                    or state not in ("queued", "in_flight", "done")
                    or r.get("held") not in ("yes", "no")
                ):
                    raise BacklogUnavailableError("incomplete backlog listing")
                links = _decode_toon_list(r.get("links", ""))
                pr_url = next((l for l in links if "/pull/" in l), None)
                report = next((l for l in links if l.endswith(".md")), None)
                hold_kind = r.get("hold_kind") or None
                row = BacklogRow(
                    id=rid,
                    title=r.get("title", ""),
                    state=state,  # type: ignore[arg-type]
                    kind=r.get("kind") or None,
                    repo=r.get("repo") or None,
                    held=(r["held"] == "yes"),
                    hold_kind=hold_kind,
                    hold_until=r.get("hold_until") or None,
                    blocked_by=_decode_toon_list(r.get("blocked_by", "")),
                    pr_url=pr_url,
                    report_path=report,
                    hold_reason=r.get("hold_reason", "") or "",
                    body=r.get("body", "") or "",
                    created=r.get("created", "") or "",
                )
                if rid not in by_id:
                    order.append(rid)
                by_id[rid] = row
                edges_by_id[rid] = tuple(
                    e[len("blocked-by:") :] for e in _decode_toon_list(r.get("deps", "")) if e.startswith("blocked-by:")
                )
        if include_deps:
            for rid, edges in edges_by_id.items():
                unresolved = tuple(t for t in edges if t not in by_id or by_id[t].state != "done")
                by_id[rid] = replace(by_id[rid], blocked_by=unresolved)
        _, backend, backlog_file = self._addressing()
        if backend == "markdown" and backlog_file is not None and backlog_file.is_file():
            section = "queued"
            for line in backlog_file.read_text(encoding="utf-8", errors="replace").splitlines():
                stripped = line.strip()
                if stripped.startswith("## "):
                    sec_name = stripped[3:].strip().lower()
                    if "done" in sec_name:
                        section = "done"
                    elif "flight" in sec_name:
                        section = "in_flight"
                    else:
                        section = "queued"
                    continue
                if section == "done":
                    continue
                m = re.match(r"^- \[ \] ([^\s]+) - (.*?)\s*\((.*)\)\s*$", re.sub(r"\(hold:[^)]*\)", "", stripped))
                if not m:
                    continue
                rid, title_part, attrs = m.group(1), m.group(2), m.group(3)
                if rid in by_id or "hold-kind: captain" not in attrs:
                    continue
                repo_m = re.search(r"repo:\s*([^,)]+)", attrs)
                kind_m = re.search(r"kind:\s*([^,)]+)", attrs)
                row = BacklogRow(
                    id=rid,
                    title=title_part.strip(),
                    state="in_flight" if section == "in_flight" else "queued",
                    kind=kind_m.group(1).strip() if kind_m else None,
                    repo=repo_m.group(1).strip() if repo_m else None,
                    held=False,
                    hold_kind="captain",
                    hold_until=None,
                    blocked_by=(),
                    pr_url=None,
                    report_path=None,
                    hold_reason="",
                )
                order.append(rid)
                by_id[rid] = row
        return [by_id[rid] for rid in order]

    def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> None:
        self._ensure_compatible()
        args = ["add", task_id, f"--title={title}", "--kind", "captain", f"--repo={repo}", "--json"]
        if summary_body:
            args.extend(["--body", summary_body])
        proc = self._run_axi(args, extra_env={"BD_DUE_REQUIRED": "false"})
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise HoldLedgerError(err or f"could not create task {task_id}")
        try:
            created = json.loads(proc.stdout)["task"]["id"]
        except (ValueError, KeyError, TypeError):
            return task_id
        return created if isinstance(created, str) and _SLUG_RE.match(created) else task_id

    def _update_body(self, task_id: str, summary_body: str, *, archive_body: bool = True) -> None:
        self._ensure_compatible()
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as tmp:
            tmp_path = Path(tmp.name)
            tmp.write(summary_body + ("\n" if summary_body else ""))
        os.chmod(tmp_path, 0o600)
        try:
            args = ["update", task_id, "--body-file", str(tmp_path)]
            if archive_body:
                args.append("--archive-body")
            proc = self._run_axi(args)
            if proc.returncode != 0:
                err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
                raise HoldLedgerError(err or f"could not update body for {task_id}")
        finally:
            try:
                tmp_path.unlink()
            except OSError:
                pass

    def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None:
        self._ensure_compatible()
        if summary_body:
            self._update_body(task_id, summary_body, archive_body=False)
        args = ["hold", task_id, f"--reason={one_line_reason}", "--kind", "captain"]
        if until:
            args.extend(["--until", until])
        proc = self._run_axi(args)
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise HoldLedgerError(err or f"could not hold task {task_id} for the captain")

    def release_hold(self, task_id: str, summary_body: str) -> None:
        self._ensure_compatible()
        self._update_body(task_id, summary_body, archive_body=True)
        proc = self._run_axi(["unhold", task_id])
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise HoldLedgerError(err or f"could not release task {task_id}")

    def complete_task(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> tuple[str, ...]:
        self._ensure_compatible()
        self._update_body(task_id, summary_body, archive_body=True)
        done_args: list[str] = ["done", task_id]
        if deliverable is not None:
            if deliverable.kind == "report":
                if _artifact_supported(task_id, deliverable):
                    self._run_axi(["update", task_id, f"--report={deliverable.value}"])
                    done_args.append(f"--report={deliverable.value}")
            elif deliverable.kind == "pr":
                if _artifact_supported(task_id, deliverable):
                    self._run_axi(["update", task_id, f"--pr={deliverable.value}"])
                done_args.append(f"--pr={deliverable.value}")
            elif deliverable.kind == "gerrit":
                done_args.append(f"--note=Gerrit change {deliverable.value}")
            else:
                done_args.append(f"--note={deliverable.value}")
        proc = self._run_axi(done_args)
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise HoldLedgerError(err or f"could not close task {task_id}")
        return self._unblock_dependents(task_id)

    def _unblock_dependents(self, task_id: str) -> tuple[str, ...]:
        try:
            rows = self._list_toon_dicts("deps")
        except HoldLedgerError as exc:
            return (
                f"actionable: {task_id} is done, but the items it blocked could not be listed ({exc}); clear them with tasks-axi unblock <item> --by {task_id}",
            )
        notes: list[str] = []
        edge_tok = f"blocked-by:{task_id}"
        for r in rows:
            if "id" not in r or "deps" not in r:
                return (
                    f"actionable: {task_id} is done, but the items it blocked could not be listed (incomplete backlog listing); clear them with tasks-axi unblock <item> --by {task_id}",
                )
            dep_id = r.get("id", "")
            if not dep_id or dep_id == task_id:
                continue
            edges = _decode_toon_list(r.get("deps", ""))
            if edge_tok not in edges:
                continue
            try:
                proc = self._run_axi(["unblock", dep_id, "--by", task_id])
            except BacklogWedgedError:
                raise
            except HoldLedgerError as exc:
                notes.append(
                    f"actionable: {task_id} is done, but {dep_id} could not be unblocked ({exc}); run tasks-axi unblock {dep_id} --by {task_id}"
                )
                continue
            if proc.returncode == 0:
                left = [e[len("blocked-by:") :] for e in edges if e.startswith("blocked-by:") and e != edge_tok]
                if left:
                    notes.append(f"unblocked: {dep_id} no longer waits on {task_id}; it still waits on {','.join(left)}")
                else:
                    notes.append(f"unblocked: {dep_id} no longer waits on {task_id}; no stored blocked-by edge remains")
            else:
                err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
                notes.append(
                    f"actionable: {task_id} is done, but {dep_id} could not be unblocked ({err}); run tasks-axi unblock {dep_id} --by {task_id}"
                )
        return tuple(notes)

    def reopen_retained(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> None:
        self._ensure_compatible()
        if deliverable is not None and deliverable.kind in ("report", "pr") and _artifact_supported(task_id, deliverable):
            flag = "--report" if deliverable.kind == "report" else "--pr"
            proc = self._run_axi(["update", task_id, f"{flag}={deliverable.value}"])
            if proc.returncode != 0:
                err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
                raise HoldLedgerError(err or f"could not attach {deliverable.value} to {task_id}")
        if summary_body:
            self._update_body(task_id, summary_body, archive_body=False)
        proc = self._run_axi(["reopen", task_id])
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout or "").strip()
            raise HoldLedgerError(err or f"could not reopen retained task {task_id}")

    def show_raw_body_and_state(self, task_id: str) -> tuple[BacklogRow, str] | None:
        raw = self._show_raw(task_id)
        if raw is None:
            return None
        row = self._row_from_show(raw, requested_id=task_id)
        return row, row.body

    def update_raw_body(self, task_id: str, raw_body: str) -> None:
        self._update_body(task_id, raw_body, archive_body=False)

    # --- One-way legacy prose / archive / Beads hydrator -------------------

    def hydrate_legacy(
        self,
        task_id: str,
        origin: str | None = None,
        *,
        allow_archive: bool = False,
        allow_migrated: bool = True,
        migrated_only: bool = False,
    ) -> tuple[HoldEntry, str] | None:
        """Read-through hydrator for pre-ledger tasks, done-archive.md, and Beads migrations."""
        if not migrated_only:
            raw = self._show_raw(task_id)
            if raw is not None:
                row = self._row_from_show(raw, requested_id=task_id)
                entry = _entry_from_legacy_fields(
                    task_id=row.id or task_id,
                    title=row.title,
                    repo=row.repo or "firstmate",
                    kind=row.kind or "captain",
                    active=(row.state != "done" and row.hold_kind == "captain"),
                    until=row.hold_until,
                    raw_reason=row.hold_reason,
                    raw_body=row.body,
                )
                return entry, "direct"

        # Beads migration fallback (for legacy origin/key lookups)
        root, backend, _ = self._addressing()
        if allow_migrated and backend == "beads":
            migrated = self._hydrate_beads_migrated(root, task_id, origin)
            if migrated is not None:
                return migrated

        if not migrated_only and allow_archive and backend == "markdown":
            archived = self._hydrate_markdown_archive(root, task_id)
            if archived is not None:
                return archived
        return None

    def _hydrate_beads_migrated(
        self, root: Path, entry_key: str, origin: str | None
    ) -> tuple[HoldEntry, str] | None:
        candidates = [entry_key]
        if origin and origin != _BINDING_ANY:
            derived = f"{origin}-decision-{entry_key}"
            if derived != entry_key:
                candidates.append(derived)
        toml_path = root / ".tasks.toml"
        settings = _read_beads_settings(toml_path)
        bd_bin = settings.get("binary") or "bd"
        bd_path = settings.get("path") or ""
        if not bd_path:
            raise HoldLedgerError(
                f"the beads backend carries no graph path in {toml_path}, so a migrated hold cannot be found",
                exit_code=2,
            )
        graph = Path(bd_path) if Path(bd_path).is_absolute() else root / bd_path
        bd_env = dict(os.environ)
        bd_env["BEADS_DIR"] = str(graph)
        try:
            proc = subprocess.run(
                [bd_bin, "list", "--all", "--json"], cwd=str(root), env=bd_env, capture_output=True, text=True, check=False
            )
        except FileNotFoundError as exc:
            raise HoldLedgerError(
                f"the beads binary {bd_bin} is not on PATH, so a migrated hold cannot be found", exit_code=2
            ) from exc
        except OSError as exc:
            raise HoldLedgerError(
                f"cannot run the beads binary {bd_bin} ({exc}), so a migrated hold cannot be found", exit_code=2
            ) from exc
        if proc.returncode != 0:
            raise HoldLedgerError(
                f"reading the beads graph at {graph} failed ({_sanitize_field((proc.stderr or '')[:200])}), so a migrated hold cannot be found",
                exit_code=2,
            )
        try:
            rows = json.loads(proc.stdout) if proc.stdout.strip() else []
        except json.JSONDecodeError as exc:
            raise HoldLedgerError(
                f"the beads graph scan for the migrated hold of {entry_key} could not be parsed",
                exit_code=2,
            ) from exc
        matched_ids: list[str] = []
        for cand in candidates:
            exact = f"migrated from data/backlog.md id {cand}"
            dated = f"migrated from data/backlog.md id {cand} on "
            for r in rows if isinstance(rows, list) else ():
                notes = (r.get("notes") or "") if isinstance(r, dict) else ""
                if any(line == exact or line.startswith(dated) for line in notes.splitlines()):
                    rid = r.get("id")
                    if isinstance(rid, str) and rid:
                        matched_ids.append(rid)
        if len(matched_ids) > 1:
            raise HoldLedgerError(
                f"the migrated hold of {entry_key} is ambiguous: {len(matched_ids)} rows carry its marker line",
                exit_code=2,
            )
        if len(matched_ids) == 1:
            raw = self._show_raw(matched_ids[0])
            if raw is None:
                raise HoldLedgerError(
                    f"the migrated hold of {entry_key} is unresolvable: row {matched_ids[0]} carries its marker line but cannot be shown",
                    exit_code=2,
                )
            row = self._row_from_show(raw, requested_id=matched_ids[0])
            return (
                _entry_from_legacy_fields(
                    task_id=row.id,
                    title=row.title,
                    repo=row.repo or "firstmate",
                    kind=row.kind or "captain",
                    active=(row.state != "done" and row.hold_kind == "captain"),
                    until=row.hold_until,
                    raw_reason=row.hold_reason,
                    raw_body=row.body,
                ),
                "migrated-note",
            )
        # Prefixed id check under [beads] prefix in .tasks.toml
        prefix = settings.get("prefix", "")
        if prefix:
            pref_matches: list[tuple[str, BacklogRow]] = []
            for cand in candidates:
                prefixed = f"{prefix}{cand}" if prefix.endswith("-") else f"{prefix}-{cand}"
                raw = self._show_raw(prefixed)
                if raw is None:
                    continue
                row = self._row_from_show(raw, requested_id=prefixed)
                if row.hold_kind == "captain":
                    pref_matches.append((prefixed, row))
            if len(pref_matches) > 1:
                raise HoldLedgerError(
                    f"the migrated hold of {entry_key} is ambiguous: {len(pref_matches)} captain-held rows carry the configured prefix",
                    exit_code=2,
                )
            if len(pref_matches) == 1:
                pid, row = pref_matches[0]
                return (
                    _entry_from_legacy_fields(
                        task_id=row.id or pid,
                        title=row.title,
                        repo=row.repo or "firstmate",
                        kind=row.kind or "captain",
                        active=(row.state != "done" and row.hold_kind == "captain"),
                        until=row.hold_until,
                        raw_reason=row.hold_reason,
                        raw_body=row.body,
                    ),
                    "migrated-prefix",
                )
        return None

    def _find_markdown_archive_row(self, root: Path, task_id: str) -> tuple[str, str] | None:
        data = self.context.resolve_data_dir()
        archive_rel = _read_markdown_archive_setting(root / ".tasks.toml")
        if not archive_rel:
            home_dir = os.environ.get("HOME", "")
            if home_dir:
                outside = _read_markdown_archive_setting(Path(home_dir) / ".tasks-axi/config.toml")
                if outside:
                    raise HoldLedgerError(
                        f"the done archive path is set outside this home's .tasks.toml, in {home_dir}/.tasks-axi/config.toml, and is not read; resolve the archived call by hand",
                        exit_code=2,
                    )
        if not archive_rel:
            archive_path = data / "done-archive.md"
        elif Path(archive_rel).is_absolute():
            archive_path = Path(archive_rel)
        else:
            archive_path = root / archive_rel

        if not os.path.lexists(archive_path):
            return None
        if not os.path.isfile(archive_path):
            raise HoldLedgerError(f"the done archive at {archive_path} cannot be read", exit_code=2)
        try:
            text = archive_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise HoldLedgerError(f"the done archive at {archive_path} cannot be read: {exc}", exit_code=2) from exc

        found_header = ""
        found_body = ""
        seen = False
        in_row = False
        cur_header = ""
        cur_lines: list[str] = []

        def _flush() -> None:
            nonlocal found_header, found_body, seen
            if in_row:
                found_header = cur_header
                found_body = "\n".join(cur_lines)
                seen = True

        for line in _lf_lines(text):
            if re.match(r"^- \[.\] ", line):
                _flush()
                row_id = line[6:].split(" ", 1)[0]
                in_row = row_id == task_id
                cur_header = line
                cur_lines = []
            elif line.startswith("## "):
                _flush()
                in_row = False
            elif in_row:
                cur_lines.append(line[2:] if line.startswith("  ") else line)
        _flush()
        if not seen:
            return None
        return found_header, found_body

    def _hydrate_markdown_archive(self, root: Path, task_id: str) -> tuple[HoldEntry, str] | None:
        found = self._find_markdown_archive_row(root, task_id)
        if found is None:
            return None
        found_header, found_body = found

        how = _archived_answer_state(found_body)
        if how is None:
            raise HoldLedgerError(f"captain-held task {task_id} is archived without a recorded captain answer")
        if how == "evidence":
            raise HoldLedgerError(
                f"captain-held task {task_id} was closed by reconciliation evidence without a captain answer"
            )
        head_after_id = found_header.split(f"] {task_id} - ", 1)[-1]
        title = head_after_id.split(" (", 1)[0]
        m_reason = re.search(r"\(hold:\s*([^)]*)\)", found_header)
        raw_reason = m_reason.group(1) if m_reason else ""
        entry = _entry_from_legacy_fields(
            task_id=task_id,
            title=title,
            repo="firstmate",
            kind="captain",
            active=False,
            until=None,
            raw_reason=raw_reason,
            raw_body=found_body,
        )
        return entry, ("archive-resolved" if how == "withdrawn" else "archive")


class InMemoryBacklogAdapter:
    """Fast deterministic pure-Python BacklogAdapter for unit and contract tests."""

    def __init__(
        self,
        rows: Mapping[str, BacklogRow] | None = None,
        *,
        wedge_ids: set[str] | None = None,
        fail_mutations: set[str] | None = None,
        legacy_rows: Mapping[str, tuple[HoldEntry, str]] | None = None,
    ) -> None:
        self.rows: dict[str, BacklogRow] = dict(rows or {})
        self.bodies: dict[str, str] = {}
        self.wedge_ids: set[str] = set(wedge_ids or set())
        self.fail_mutations: set[str] = set(fail_mutations or set())
        self.legacy_rows: dict[str, tuple[HoldEntry, str]] = dict(legacy_rows or {})
        self.mutations: list[tuple[str, str, Any]] = []

    def _check_wedge(self, task_id: str) -> None:
        if task_id in self.wedge_ids:
            raise BacklogWedgedError(f"backlog backend wedged reading {task_id}")

    def _check_fail(self, op: str, task_id: str) -> None:
        if op in self.fail_mutations or task_id in self.fail_mutations:
            raise HoldLedgerError(f"injected failure for {op} {task_id}")

    def probe(self, task_id: str) -> BacklogRow | None:
        self._check_wedge(task_id)
        return self.rows.get(task_id)

    def list_rows(self, *, include_deps: bool = False) -> Sequence[BacklogRow]:
        if "*" in self.wedge_ids:
            raise BacklogWedgedError("backlog backend wedged listing rows")
        return list(self.rows.values())

    def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> str:
        self._check_fail("create", task_id)
        self.rows[task_id] = BacklogRow(
            id=task_id,
            title=title,
            state="queued",
            kind="captain",
            repo=repo,
            held=False,
            hold_kind=None,
            hold_until=None,
            blocked_by=(),
            pr_url=None,
            report_path=None,
        )
        self.bodies[task_id] = summary_body
        self.mutations.append(("create", task_id, title))

    def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None:
        self._check_fail("apply_hold", task_id)
        row = self.rows.get(task_id)
        if row is None:
            raise HoldLedgerError(f"missing row {task_id}")
        self.rows[task_id] = replace(row, held=True, hold_kind="captain", hold_until=until)
        self.bodies[task_id] = summary_body
        self.mutations.append(("apply_hold", task_id, (one_line_reason, until)))

    def release_hold(self, task_id: str, summary_body: str) -> None:
        self._check_fail("release_hold", task_id)
        row = self.rows.get(task_id)
        if row is None:
            raise HoldLedgerError(f"missing row {task_id}")
        self.rows[task_id] = replace(row, held=False, hold_kind=None, hold_until=None)
        self.bodies[task_id] = summary_body
        self.mutations.append(("release_hold", task_id, None))

    def complete_task(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> tuple[str, ...]:
        self._check_fail("complete", task_id)
        row = self.rows.get(task_id)
        if row is None:
            raise HoldLedgerError(f"missing row {task_id}")
        pr_url = deliverable.value if deliverable and deliverable.kind == "pr" else row.pr_url
        report = deliverable.value if deliverable and deliverable.kind == "report" else row.report_path
        self.rows[task_id] = replace(row, state="done", held=False, pr_url=pr_url, report_path=report)
        self.bodies[task_id] = summary_body
        unblocked: list[str] = []
        for other_id, other in list(self.rows.items()):
            if task_id in other.blocked_by:
                remaining = tuple(b for b in other.blocked_by if b != task_id)
                self.rows[other_id] = replace(other, blocked_by=remaining)
                if remaining:
                    unblocked.append(
                        f"unblocked: {other_id} no longer waits on {task_id}; it still waits on {','.join(remaining)}"
                    )
                else:
                    unblocked.append(
                        f"unblocked: {other_id} no longer waits on {task_id}; no stored blocked-by edge remains"
                    )
        self.mutations.append(("complete", task_id, deliverable))
        return tuple(unblocked)

    def reopen_retained(
        self, task_id: str, summary_body: str, deliverable: RetainedDeliverable | None
    ) -> None:
        self._check_fail("reopen_retained", task_id)
        row = self.rows.get(task_id)
        if row is None:
            raise HoldLedgerError(f"missing row {task_id}")
        pr_url = deliverable.value if deliverable and deliverable.kind == "pr" else row.pr_url
        report = deliverable.value if deliverable and deliverable.kind == "report" else row.report_path
        self.rows[task_id] = replace(row, state="queued", pr_url=pr_url, report_path=report)
        self.bodies[task_id] = summary_body
        self.mutations.append(("reopen_retained", task_id, deliverable))

    def show_raw_body_and_state(self, task_id: str) -> tuple[BacklogRow, str] | None:
        self._check_wedge(task_id)
        row = self.rows.get(task_id)
        if row is None:
            return None
        return row, self.bodies.get(task_id, "")

    def update_raw_body(self, task_id: str, raw_body: str) -> None:
        self._check_fail("update_raw_body", task_id)
        if task_id not in self.rows:
            raise HoldLedgerError(f"missing row {task_id}")
        self.bodies[task_id] = raw_body
        self.mutations.append(("update_raw_body", task_id, raw_body))

    def hydrate_legacy(
        self,
        task_id: str,
        origin: str | None = None,
        *,
        allow_archive: bool = False,
        allow_migrated: bool = True,
        migrated_only: bool = False,
    ) -> tuple[HoldEntry, str] | None:
        if migrated_only:
            return None
        self._check_wedge(task_id)
        return self.legacy_rows.get(task_id)


# ---------------------------------------------------------------------------
# Legacy hydrator parsers (isolated for pre-ledger tasks/archives only)
# ---------------------------------------------------------------------------


def _read_markdown_archive_setting(toml_path: Path) -> str:
    if not toml_path.is_file():
        return ""
    try:
        raw = toml_path.read_bytes()
        doc = tomllib.loads(raw.decode("utf-8"))
    except Exception as exc:
        raise HoldLedgerError(
            f"the done archive setting in {toml_path} uses syntax the gate cannot read exactly; resolve the archived call by hand",
            exit_code=2,
        ) from exc
    section = doc.get("markdown")
    if section is None:
        return ""
    if not isinstance(section, dict):
        raise HoldLedgerError(
            f"the done archive setting in {toml_path} uses syntax the gate cannot read exactly; resolve the archived call by hand",
            exit_code=2,
        )
    if "archive" not in section:
        return ""
    value = section["archive"]
    if not isinstance(value, str) or not value or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise HoldLedgerError(
            f"the done archive setting in {toml_path} uses syntax the gate cannot read exactly; resolve the archived call by hand",
            exit_code=2,
        )
    if not re.search(rb"^[ \t]*\[[ \t]*markdown[ \t]*\][ \t]*(#[^\n]*)?\r?$", raw, re.M):
        raise HoldLedgerError(
            f"the done archive setting in {toml_path} uses syntax the gate cannot read exactly; resolve the archived call by hand",
            exit_code=2,
        )
    literal = (
        rb"^[ \t]*archive[ \t]*=[ \t]*([\"'])"
        + re.escape(value.encode("utf-8"))
        + rb"\1[ \t]*(#[^\n]*)?\r?$"
    )
    if not re.search(literal, raw, re.M):
        raise HoldLedgerError(
            f"the done archive setting in {toml_path} uses syntax the gate cannot read exactly; resolve the archived call by hand",
            exit_code=2,
        )
    return value


def _read_beads_settings(toml_path: Path) -> dict[str, str]:
    if not toml_path.is_file():
        return {}
    try:
        beads = tomllib.loads(toml_path.read_text(encoding="utf-8")).get("beads")
    except Exception:
        return {}
    if not isinstance(beads, dict):
        return {}
    return {
        key: beads[key].strip()
        for key in ("prefix", "path", "binary")
        if isinstance(beads.get(key), str) and beads[key].strip()
    }


def _legacy_text_for_digest(tail: str, digest: str) -> str:
    pos_s = 0
    while True:
        cut = tail.find("\n\n", pos_s)
        cand = tail if cut < 0 else tail[:cut]
        if _sha256_text(cand) == digest:
            return cand
        if cut < 0:
            return tail.split("\n\n", 1)[0]
        pos_s = cut + 1


def _deliverable_from_legacy_item(item: str) -> RetainedDeliverable:
    for prefix, kind in (("report ", "report"), ("PR ", "pr"), ("Gerrit change ", "gerrit")):
        if item.startswith(prefix):
            return RetainedDeliverable(kind, item[len(prefix) :], "")  # type: ignore[arg-type]
    return _deliverable_from_flag("--note", item, "")


def _deliverable_from_flag(flag: str, value: str, recorded_at: str) -> RetainedDeliverable:
    if flag == "--report":
        return RetainedDeliverable("report", value, recorded_at)
    if flag == "--pr":
        return RetainedDeliverable("gerrit" if _is_gerrit_url(value) else "pr", value, recorded_at)
    if value == "dropped":
        return RetainedDeliverable("dropped", value, recorded_at)
    if value.startswith("preserved in bundle "):
        return RetainedDeliverable("bundle", value, recorded_at)
    return RetainedDeliverable("note", value, recorded_at)


def _decode_legacy_reason(raw_reason: str) -> str:
    if not isinstance(raw_reason, str) or not raw_reason.startswith("fm-hold-v1:"):
        return raw_reason
    import base64
    import binascii

    payload = raw_reason[len("fm-hold-v1:") :]
    try:
        decoded = base64.b64decode(payload, validate=True)
        if base64.b64encode(decoded).decode("ascii") != payload:
            return raw_reason
        return decoded.decode("utf-8")
    except (binascii.Error, ValueError):
        return raw_reason


def _decode_legacy_reason_field(raw: str) -> str:
    try:
        value = json.loads(raw) if raw.startswith('"') else raw
    except json.JSONDecodeError:
        return raw
    decoded = _decode_legacy_reason(value)
    return raw if decoded == value else json.dumps(decoded, ensure_ascii=False)


def _typed_reason_field(raw: str, reason: str) -> str:
    return raw if _decode_toon_scalar(raw) == reason else json.dumps(reason, ensure_ascii=False)


def _decode_legacy_reason_stream(
    fmt: str,
    source: TextIO,
    sink: TextIO,
    typed: Mapping[str, str] | None = None,
    ledger_entries: Mapping[str, HoldEntry] | None = None,
) -> None:
    """One-way display projection of hold reasons in tasks-axi output.

    A row whose task id has a typed reason in `typed` shows that reason verbatim;
    every other row has a pre-ledger `fm-hold-v1:` reason decoded. In `json`
    format, validated `ledger_entries` are also overlaid onto structured rows.
    """
    typed = typed or {}
    if fmt == "json":
        snapshot = json.loads(source.read())
        for record in snapshot.get("records", []) if isinstance(snapshot, dict) else []:
            if not isinstance(record, dict):
                continue
            if "hold_reason" in record:
                record["hold_reason"] = _decode_legacy_reason(record["hold_reason"])
            if record.get("structured") and ledger_entries:
                rid = record.get("id")
                le = ledger_entries.get(rid) if isinstance(rid, str) else None
                if le is not None:
                    if record.get("hold_kind") == "captain":
                        if le.active:
                            if le.hold_set:
                                record["hold_set"] = le.hold_set
                            if le.reason:
                                record["hold_reason"] = le.reason
                            record["hold_until"] = le.until
                        elif record.get("state") == "done":
                            if le.hold_set:
                                record["hold_set"] = le.hold_set
                            if le.reason:
                                record["hold_reason"] = le.reason
                    record["captain_drop"] = bool(record.get("captain_drop")) or (
                        le.retained_deliverable is not None and le.retained_deliverable.kind == "dropped"
                    )
        sink.write(json.dumps(snapshot, ensure_ascii=False) + "\n")
        return
    markdown_re = re.compile(r"^([-*] .*\(hold:\s*)([^)]*)(\).*)$")
    markdown_id_re = re.compile(r"^[-*] (?:\[.\] )?(\S+) - ")
    legacy_re = re.compile(r"fm-hold-v1:[A-Za-z0-9+/]*={0,2}")
    header_re = re.compile(r"^tasks\[\d+\]\{([^}]*)\}:$")
    column: int | None = None
    id_column: int | None = None
    in_task = False
    task_id = ""
    for raw_line in source:
        line = raw_line[:-1] if raw_line.endswith("\n") else raw_line
        newline = raw_line[len(line) :]
        if fmt == "markdown":
            m = markdown_re.match(line)
            m_id = markdown_id_re.match(line)
            if m and m_id and m_id.group(1) in typed:
                line = m.group(1) + _sanitize_one_line_reason(typed[m_id.group(1)], limit=None) + m.group(3)
            elif m and legacy_re.fullmatch(m.group(2)):
                line = m.group(1) + _decode_legacy_reason_field(m.group(2)) + m.group(3)
        elif header_re.match(line):
            names = header_re.match(line).group(1).split(",")  # type: ignore[union-attr]
            column = names.index("hold_reason") if "hold_reason" in names else None
            id_column = names.index("id") if "id" in names else None
            in_task = False
        elif column is not None and line.startswith("  "):
            fields = _split_toon_fields(line[2:])
            if column < len(fields):
                row_id = _decode_toon_scalar(fields[id_column]) if id_column is not None and id_column < len(fields) else ""
                if row_id in typed and _decode_toon_scalar(fields[column]):
                    fields[column] = _typed_reason_field(fields[column], typed[row_id])
                else:
                    fields[column] = _decode_legacy_reason_field(fields[column])
            line = "  " + ",".join(fields)
        elif in_task and line.startswith("  id: "):
            task_id = _decode_toon_scalar(line[len("  id: ") :])
        elif in_task and line.startswith("  hold_reason: "):
            raw_field = line[len("  hold_reason: ") :]
            if task_id in typed and _decode_toon_scalar(raw_field):
                line = "  hold_reason: " + _typed_reason_field(raw_field, typed[task_id])
            else:
                line = "  hold_reason: " + _decode_legacy_reason_field(raw_field)
        elif not line.startswith("  "):
            column = None
            in_task = line == "task:"
            task_id = ""
        sink.write(line + newline)


def _archived_answer_state(body: str) -> Literal["answer", "evidence", "withdrawn"] | None:
    lines = _lf_lines(body)
    st = 0
    retired = False
    holdset = resolvedat = answeredby = False
    for line in lines:
        if st == 0:
            if line == "Resolution recorded by fm-captain-hold.":
                retired = False
                st = 1
            elif line == "Resolution recorded by fm-decision-hold.":
                retired = True
                st = 1
        elif st == 1:
            if line.startswith("Decision digest: ") and re.fullmatch(r"[0-9a-f]{64}", line[17:]):
                st = 2 if retired else 3
            else:
                return None
        elif st == 2:
            if line.startswith("Routed identities: ") and len(line) > 19:
                st = 3
            else:
                return None
        elif st == 3:
            if line == "Resolution mode: reconciled":
                return "evidence"
            if line in ("Resolution mode: answered", "Resolution mode: repaired", "Resolution mode: routed"):
                st = 4
            elif not retired and line == "Resolution mode: released":
                st = 4
            elif not retired and line == "Resolution mode: withdrawn":
                st = 7
            elif retired and line == "Resolution mode: declined":
                st = 4
            elif retired and line == "":
                st = 5
            else:
                return None
        elif st == 4:
            if not retired and not holdset and not resolvedat and not answeredby and line.startswith("Resolves hold set: ") and len(line) > 19:
                holdset = True
            elif not retired and not resolvedat and not answeredby and line.startswith("Resolved at: ") and len(line) > 13:
                resolvedat = True
            elif not retired and not answeredby and line.startswith("Answered by: ") and len(line) > 13:
                answeredby = True
            elif line == "":
                st = 5
            else:
                return None
        elif st == 5:
            if line == "Captain decision:":
                st = 6
            else:
                return None
        elif st == 6:
            if not line.strip():
                continue
            if line in ("Resolution recorded by fm-captain-hold.", "Resolution recorded by fm-decision-hold.") or (
                retired and line == "Routed work:"
            ):
                return None
            return "answer"
        elif st == 7:
            if line == "Not a captain answer.":
                st = 8
            elif re.match(r"^[A-Z][A-Za-z ]*: \S", line):
                continue
            else:
                return None
        elif st == 8:
            if line == "":
                st = 9
            else:
                return None
        elif st == 9:
            if line == "Withdrawal evidence:":
                st = 10
            else:
                return None
        elif st == 10:
            if not line.strip():
                continue
            if line in ("Resolution recorded by fm-captain-hold.", "Resolution recorded by fm-decision-hold."):
                return None
            return "withdrawn"
    return None


def _body_records_resolution(body: str, res: HoldResolution) -> bool:
    """True when this row incarnation's body carries the header of that resolution."""
    header = [f"Resolution mode: {res.mode}"]
    if res.resolves_hold_set:
        header.append(f"Resolves hold set: {res.resolves_hold_set}")
    if res.resolved_at:
        header.append(f"Resolved at: {res.resolved_at}")
    lines = _lf_lines(body)
    return any(lines[i : i + len(header)] == header for i in range(len(lines)))


def _entry_from_legacy_fields(
    *,
    task_id: str,
    title: str,
    repo: str,
    kind: str,
    active: bool,
    until: str | None,
    raw_reason: str,
    raw_body: str,
) -> HoldEntry:
    lines = _lf_lines(raw_body)
    hold_set: str | None = None
    origin: str | None = None
    owner: Literal["captain", "unrecorded"] = "unrecorded"
    frozen: str | None = None
    category: HoldCategory | None = None
    if_no: str | None = None
    rec: str | None = None

    if lines and lines[0].startswith("Captain hold set: "):
        hold_set = lines[0][len("Captain hold set: ") :].strip() or None
        for hline in lines[1:]:
            if not hline.strip():
                break
            if hline.startswith("Decision owner: "):
                val = hline[len("Decision owner: ") :].strip()
                owner = "captain" if val == "captain" else "unrecorded"
            elif hline.startswith("Captain hold origin: "):
                origin = hline[len("Captain hold origin: ") :].strip() or None
            elif hline.startswith("Captain hold freezes project: "):
                frozen = hline[len("Captain hold freezes project: ") :].strip() or None
            elif hline.startswith("Captain hold boundary: "):
                bval = hline[len("Captain hold boundary: ") :].strip()
                if bval in _HOLD_CATEGORIES:
                    category = bval  # type: ignore[assignment]
            elif hline.startswith("Captain hold if-no: "):
                try:
                    val_in = json.loads(hline[len("Captain hold if-no: ") :].strip())
                    if isinstance(val_in, str):
                        if_no = val_in
                except Exception:
                    if_no = hline[len("Captain hold if-no: ") :].strip()
            elif hline.startswith("Captain hold recommendation: "):
                try:
                    val_rec = json.loads(hline[len("Captain hold recommendation: ") :].strip())
                    if isinstance(val_rec, str):
                        rec = val_rec
                except Exception:
                    rec = hline[len("Captain hold recommendation: ") :].strip()

    if origin is None:
        m_origin = re.search(r"^Captain hold origin:[ \t]*([A-Za-z0-9._-]+)$", raw_body, re.M)
        if m_origin:
            origin = m_origin.group(1)

    resolutions: list[HoldResolution] = []
    block_starts = [
        i
        for i, l in enumerate(lines)
        if l in ("Resolution recorded by fm-captain-hold.", "Resolution recorded by fm-decision-hold.")
    ]
    for idx, pos in enumerate(block_starts):
        end_pos = block_starts[idx + 1] if idx + 1 < len(block_starts) else len(lines)
        block_lines = lines[pos:end_pos]
        block_text = "\n".join(block_lines)
        digest = ""
        mode: ResolutionMode = "answered"
        resolves_set: str | None = None
        resolved_at = ""
        answered_by: str | None = None
        ruling_id: str | None = None
        m_d = re.search(r"^Decision digest:\s*([0-9a-f]{64})$", block_text, re.M)
        if m_d:
            digest = m_d.group(1)
        m_m = re.search(r"^Resolution mode:\s*(\S+)$", block_text, re.M)
        if m_m and m_m.group(1) in ("answered", "released", "repaired", "reconciled", "withdrawn", "routed", "declined"):
            mode = m_m.group(1)  # type: ignore[assignment]
        m_rs = re.search(r"^Resolves hold set:\s*(.+)$", block_text, re.M)
        if m_rs:
            resolves_set = m_rs.group(1).strip()
        m_ra = re.search(r"^Resolved at:\s*(.+)$", block_text, re.M)
        if m_ra:
            resolved_at = m_ra.group(1).strip()
        m_ab = re.search(r"^Answered by:\s*(.+)$", block_text, re.M)
        if m_ab:
            answered_by = m_ab.group(1).strip()
        m_wb = re.search(r"^Withdrawn by: moot under the recorded captain ruling (\S+)\s*$", block_text, re.M)
        if m_wb:
            ruling_id = m_wb.group(1).strip()
        delay_event: dict[str, Any] | None = None
        for header_line in block_lines:
            if not header_line.strip():
                break
            if header_line.startswith("Captain hold delay: "):
                try:
                    planned = json.loads(header_line[len("Captain hold delay: ") :])
                except json.JSONDecodeError:
                    planned = None
                if isinstance(planned, dict) and planned.get("kind") == "delay" and planned.get("hold_id") == task_id:
                    delay_event = planned
                break
        answer_text = ""
        for hdr in ("Captain decision:\n", "Reconciliation evidence:\n", "Withdrawal evidence:\n"):
            if hdr in block_text:
                tail = block_text.split(hdr, 1)[1].rstrip("\n")
                answer_text = _legacy_text_for_digest(tail, digest) if digest else tail
                break
        if not digest or not answer_text.strip():
            continue
        resolutions.append(
            HoldResolution(
                occurrence=0,
                mode=mode,
                digest=digest,
                resolves_hold_set=resolves_set,
                resolved_at=resolved_at,
                answered_by=answered_by,
                text=answer_text,
                ruling_id=ruling_id,
                delay_event=delay_event,
            )
        )
    # Stored in chronological order (oldest first, newest last)
    resolutions_chrono = tuple(replace(res, occurrence=n) for n, res in enumerate(reversed(resolutions), 1))
    notes: list[ReconcileNote] = []
    for i, line in enumerate(lines[:-1]):
        if not line.startswith("Captain hold reconciled: "):
            continue
        m_note = re.match(r"^Reconcile request: (\S*) \| (.*) \| note digest: ([0-9a-f]{64})$", lines[i + 1])
        if not m_note:
            continue
        note_lines: list[str] = []
        for tail_line in lines[i + 2 :]:
            if tail_line.startswith("Captain hold reconciled: "):
                break
            note_lines.append(tail_line)
        notes.append(
            ReconcileNote(
                at=line[len("Captain hold reconciled: ") :].strip(),
                requested_at=m_note.group(1),
                source=m_note.group(2),
                digest=m_note.group(3),
                text=_legacy_text_for_digest("\n".join(note_lines).rstrip("\n"), m_note.group(3)),
            )
        )
    retained: RetainedDeliverable | None = None
    for line in lines:
        if line.startswith("Deliverable of the finished work: "):
            item = line[len("Deliverable of the finished work: ") :].split("; ", 1)[0]
            retained = _deliverable_from_legacy_item(item) if item else None
    reason = _decode_legacy_reason(raw_reason)
    if not reason and raw_body:
        for bline in lines:
            if bline.strip() not in ("", _LEDGER_BODY_BEGIN, _LEDGER_BODY_END):
                reason = bline
                break
    return HoldEntry(
        task_id=task_id,
        title=title,
        repo=repo,
        kind=kind,
        active=active,
        hold_set=hold_set,
        until=until,
        reason=reason,
        owner=owner,
        origin=origin,
        category=category,
        if_no=if_no,
        recommendation=rec,
        frozen_project=frozen,
        resolutions=resolutions_chrono,
        reconcile_notes=tuple(notes),
        retained_deliverable=retained,
        historical_deliverables=(),
    )


# ---------------------------------------------------------------------------
# HoldLedger (6 cohesive public methods)
# ---------------------------------------------------------------------------


class HoldLedger:
    """Cohesive durable ledger and lifecycle manager for captain-held tasks."""

    def __init__(
        self,
        context: HomeContext,
        backlog: BacklogAdapter | None = None,
        clock: Callable[[], str] | None = None,
    ) -> None:
        self.context = context
        self.backlog: BacklogAdapter = backlog if backlog is not None else TasksAxiBacklogAdapter(context)
        self.clock: Callable[[], str] = clock if clock is not None else _default_utc_now
        self._tx_fd = -1
        self._tx_baseline: dict[str, dict[str, Any]] = {}

    @property
    def ledger_path(self) -> Path:
        return self.context.data_dir / "hold-ledger.json"

    @property
    def _ledger_lock_path(self) -> Path:
        return self.context.data_dir / ".hold-ledger.lock"

    @property
    def _binding_dir(self) -> Path:
        return self.context.state_dir / "decision-bindings"

    @property
    def _reconcile_dir(self) -> Path:
        return self.context.state_dir / "reconcile-requests"

    @property
    def _evidence_dir(self) -> Path:
        return self.context.state_dir / "reconcile-evidence"

    def _read_entries_readonly(self) -> dict[str, HoldEntry]:
        path = self.ledger_path
        try:
            os.lstat(path)
        except FileNotFoundError:
            return {}
        except OSError as exc:
            raise HoldLedgerError(f"hold ledger cannot be checked at {path}: {exc}", exit_code=2) from exc
        try:
            data_real = self.context.resolve_data_dir()
            raw_text = _read_regular_text(path, "hold ledger", data_real, fm_home=self.context.fm_home)
        except HoldLedgerError as exc:
            raise HoldLedgerError(str(exc), exit_code=2) from exc
        if raw_text is None:
            return {}
        try:
            doc = json.loads(raw_text)
        except json.JSONDecodeError as exc:
            raise HoldLedgerError(f"hold ledger is corrupt JSON at {path}: {exc}", exit_code=2) from exc
        if not isinstance(doc, dict) or doc.get("schema") != _LEDGER_SCHEMA or not isinstance(doc.get("entries"), dict):
            raise HoldLedgerError(f"hold ledger has incompatible schema at {path}", exit_code=2)
        parsed: dict[str, HoldEntry] = {}
        try:
            for k, v in doc["entries"].items():
                if not isinstance(k, str) or not k or not isinstance(v, dict):
                    raise TypeError(f"entry {k!r} is not an object")
                entry = HoldEntry.from_dict(v)
                if entry.task_id != k:
                    raise ValueError(f"entry key {k!r} does not match task_id {entry.task_id!r}")
                parsed[k] = entry
        except (KeyError, TypeError, ValueError) as exc:
            raise HoldLedgerError(f"hold ledger has an unreadable entry at {path}: {exc}", exit_code=2) from exc
        return parsed

    def _flush_entries(self, entries: Mapping[str, HoldEntry]) -> None:
        data_real = self.context.resolve_data_dir()
        serialized = {k: entries[k].to_dict() for k in sorted(entries)}
        payload = {"schema": _LEDGER_SCHEMA, "entries": serialized}
        _atomic_write_0600(
            data_real / self.ledger_path.name,
            json.dumps(payload, indent=2, sort_keys=True) + "\n",
            root=data_real,
            label="hold ledger",
            fm_home=self.context.fm_home,
        )
        if self._tx_fd >= 0:
            self._tx_baseline = serialized

    @contextmanager
    def _ledger_tx(self) -> Iterator[dict[str, HoldEntry]]:
        _ensure_secure_dir(self.context.data_dir, "data directory", self.context.data_dir, fm_home=self.context.fm_home)
        data_real = self.context.resolve_data_dir()
        lock_file = data_real / self._ledger_lock_path.name
        _assert_parent_authorized(lock_file, "hold ledger lock", data_real, fm_home=self.context.fm_home, parent_only=False)
        flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(lock_file, flags, 0o600)
        try:
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            entries = self._read_entries_readonly()
            self._tx_fd = fd
            self._tx_baseline = {k: v.to_dict() for k, v in entries.items()}
            yield entries
            if {k: v.to_dict() for k, v in entries.items()} != self._tx_baseline:
                self._flush_entries(entries)
        finally:
            self._tx_fd = -1
            self._tx_baseline = {}
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(fd)

    @contextmanager
    def _ledger_released(self, entries: dict[str, HoldEntry]) -> Iterator[None]:
        """Run a backend transition outside .hold-ledger.lock, then reload the ledger into `entries`.

        The caller keeps the task's .control-<task-id>.lock, which is what guards that
        task's entry; other tasks' entries may change while the backend runs.
        """
        if self._tx_fd < 0:
            yield
            return
        if {k: v.to_dict() for k, v in entries.items()} != self._tx_baseline:
            self._flush_entries(entries)
        fcntl.flock(self._tx_fd, fcntl.LOCK_UN)
        try:
            yield
        finally:
            fcntl.flock(self._tx_fd, fcntl.LOCK_EX)
            fresh = self._read_entries_readonly()
            entries.clear()
            entries.update(fresh)
            self._tx_baseline = {k: v.to_dict() for k, v in fresh.items()}

    def _resolve_entry_id(
        self,
        entries: dict[str, HoldEntry],
        origin: str | None,
        raw_entry: str,
        *,
        allow_archive: bool = False,
    ) -> tuple[HoldEntry, str]:
        _validate_slug("decision-entry", raw_entry)
        candidates: list[str] = [raw_entry]
        if origin and origin != _BINDING_ANY:
            candidates.append(f"{origin}-decision-{raw_entry}")
        rowless: tuple[HoldEntry, str] | None = None
        for cand in candidates:
            entry = entries.get(cand)
            if entry is not None:
                found = entry, ("ledger" if cand == raw_entry else "legacy")
                if self.backlog.probe(cand) is not None:
                    return found
                rowless = rowless or found
                continue
            hydrated = self.backlog.hydrate_legacy(
                cand, origin=origin, allow_archive=False, allow_migrated=False
            )
            if hydrated is not None:
                h_entry, how = hydrated
                if h_entry.task_id:
                    h_entry = entries.setdefault(h_entry.task_id, h_entry)
                return h_entry, how
        if rowless is not None:
            return rowless
        if allow_archive:
            for cand in candidates:
                if isinstance(self.backlog, TasksAxiBacklogAdapter):
                    root, backend, _ = self.backlog._addressing()
                    hydrated = (
                        self.backlog._hydrate_markdown_archive(root, cand)
                        if backend == "markdown"
                        else None
                    )
                else:
                    hydrated = self.backlog.hydrate_legacy(
                        cand, origin=origin, allow_archive=True, allow_migrated=False
                    )
                if hydrated is not None:
                    h_entry, how = hydrated
                    if h_entry.task_id:
                        h_entry = entries.setdefault(h_entry.task_id, h_entry)
                    return h_entry, how
        # Migrated note / prefix scan (Beads) after direct candidates
        hydrated = self.backlog.hydrate_legacy(
            raw_entry, origin=origin, allow_archive=allow_archive, allow_migrated=True, migrated_only=True
        )
        if hydrated is not None:
            h_entry, how = hydrated
            if h_entry.task_id:
                h_entry = entries.setdefault(h_entry.task_id, h_entry)
            return h_entry, how
        if allow_archive:
            raise HoldLedgerError(f"captain-held task {raw_entry} is absent from this home's configured backlog")
        raise HoldLedgerError(f"captain-held task {raw_entry} is absent")

    def _entry_for_read(
        self, task_id: str, *, origin: str | None = None, allow_archive: bool = False
    ) -> tuple[HoldEntry, str] | None:
        entries = self._read_entries_readonly()
        if task_id in entries:
            return entries[task_id], "ledger"
        hydrated = self.backlog.hydrate_legacy(task_id, origin=origin, allow_archive=allow_archive)
        return hydrated

    def _canonical_task_id(self, label: str, raw_id: str) -> str:
        task_id = _validate_slug(label, raw_id)
        row = self.backlog.probe(task_id)
        if row is None or not row.id or row.id == task_id:
            return task_id
        return _validate_slug(label, row.id)

    def _occurrence_for_open_hold(self, entry: HoldEntry) -> int:
        res_count = len(entry.resolutions)
        if not entry.hold_set:
            if res_count > 0 and not entry.resolutions[-1].resolves_hold_set:
                if res_count >= 2:
                    raise HoldLedgerError(f"task {entry.task_id}: legacy stacked records, opening not identifiable")
                return res_count
            return res_count + 1
        same = sum(1 for r in entry.resolutions if r.resolves_hold_set == entry.hold_set)
        return res_count - same + 1

    # --- 1. hold() (hold & freeze) -----------------------------------------

    def hold(self, req: HoldRequest) -> HoldEntry:
        """Register or refresh a captain hold or declare a frozen project."""
        task_id = self._canonical_task_id("task-id", req.task_id)

        # Freeze-only path (`fm-captain-hold.sh freeze <id> --project <project>`)
        if req.freeze_project is not None and req.reason is None:
            project = _validate_slug("project", req.freeze_project)
            with _control_lock(self.context, task_id):
                with self._ledger_tx() as entries:
                    entry = entries.get(task_id)
                    with self._ledger_released(entries):
                        row = self.backlog.probe(task_id)
                        if entry is None:
                            hydrated = self.backlog.hydrate_legacy(task_id)
                            if hydrated is not None:
                                entry = hydrated[0]
                    if row is None or row.state == "done" or row.hold_kind != "captain":
                        raise HoldLedgerError(f"task {task_id} is not an open captain hold; hold it for the captain first")
                    prev_entry = entry
                    if entry is None:
                        entry = HoldEntry(
                            task_id=task_id,
                            title=row.title,
                            repo=row.repo or "firstmate",
                            kind=row.kind or "captain",
                            active=True,
                            hold_set=self.clock(),
                            until=row.hold_until,
                            reason="",
                            owner="unrecorded",
                            origin=None,
                            category=None,
                            if_no=None,
                            recommendation=None,
                            frozen_project=project,
                            resolutions=(),
                            reconcile_notes=(),
                            retained_deliverable=None,
                            historical_deliverables=(),
                        )
                    else:
                        entry = replace(entry, active=True, frozen_project=project)
                    entries[task_id] = entry
                    self._flush_entries(entries)
                if isinstance(self.backlog, TasksAxiBacklogAdapter):
                    self.backlog.update_raw_body(task_id, self._project_body(task_id, entry, prev_entry))
                return entry

        _forbid_branch_if_needed(self.context, "hold (captain-hold)")
        scope = self.context.home_scope()
        owner_arg = req.owner or ""
        if scope == "main":
            if owner_arg not in ("", "captain"):
                raise HoldLedgerError(
                    f"this home has no parent firstmate and hold files captain calls only; omit --owner or pass --owner captain: {owner_arg}"
                )
        elif owner_arg != "captain":
            raise HoldLedgerError(
                f"--owner is required in a secondmate home and must be captain, because hold files only calls that need the captain's own words (got: {owner_arg or '<none>'})"
            )

        if not req.reason:
            raise HoldLedgerError("reason must not be empty")
        if req.category_given or req.if_no_given:
            _validate_hold_authority(req.category, req.if_no)
        if req.origin:
            _validate_slug("origin-id", req.origin)
        if req.until and not _DATE_RE.match(req.until):
            raise HoldLedgerError(f"--until must be a YYYY-MM-DD date: {req.until}")

        with ExitStack() as custody:
            custody.enter_context(_control_lock(self.context, task_id))
            hold_set = self.clock()
            if not _UTC_STAMP_RE.match(hold_set):
                raise HoldLedgerError("FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp")

            with self._ledger_tx() as entries:
                with self._ledger_released(entries):
                    row = self.backlog.probe(task_id)
                    created = row is None
                    if created:
                        if not req.category_given:
                            _validate_hold_authority(req.category, req.if_no)
                        if not req.title:
                            raise HoldLedgerError(f"--title is required to create task {task_id}")
                        title = _validate_one_line("title", req.title)
                        repo = req.repo or ""
                        if not repo and req.origin:
                            meta_file = self.context.state_dir / f"{req.origin}.meta"
                            repo = _meta_project_basename(meta_file)
                        repo = _validate_one_line("repo", repo or "firstmate")
                        canonical = self.backlog.create_hold_task(task_id, title, repo, "")
                        if isinstance(self.backlog, TasksAxiBacklogAdapter):
                            _append_fleet_ledger(self.context, "filed", canonical, repo, "captain", "")
                        row = self.backlog.probe(task_id)
                        if row is not None and row.id:
                            canonical = row.id
                        if canonical != task_id:
                            task_id = canonical
                            custody.enter_context(_control_lock(self.context, task_id))
                            row = self.backlog.probe(task_id)

                # A row this call created and nobody has held since starts with no history.
                fresh = created and (row is None or row.hold_kind != "captain")
                entry = None if fresh else entries.get(task_id)
                if entry is None and row is not None and not fresh:
                    with self._ledger_released(entries):
                        hydrated = self.backlog.hydrate_legacy(task_id)
                    entry = hydrated[0] if hydrated else None

                preserve_hold_set = False
                existing_freeze: str | None = None
                prev_origin: str | None = entry.origin if entry else None

                if row is not None and not fresh:
                    if row.state == "done":
                        raise HoldLedgerError(f"task {task_id} is already closed; a new captain call needs its own task")
                    latest_resolved = entry.resolutions[-1].resolves_hold_set if (entry and entry.resolutions) else None
                    if row.hold_kind == "captain" and row.held:
                        preserve_hold_set = True
                    elif row.hold_kind == "captain":
                        if (entry and entry.hold_set and entry.hold_set != latest_resolved) or not (entry and entry.resolutions):
                            preserve_hold_set = True
                        elif entry:
                            existing_freeze = entry.frozen_project
                    if not preserve_hold_set and not req.category_given:
                        _validate_hold_authority(req.category, req.if_no)
                    if req.title and row.title != req.title:
                        raise HoldLedgerError(f"existing task {task_id} has a different title")

                latest_resolved = entry.resolutions[-1].resolves_hold_set if (entry and entry.resolutions) else None
                if not preserve_hold_set or not (entry and entry.hold_set):
                    if hold_set == latest_resolved:
                        if os.environ.get("FM_CAPTAIN_HOLD_NOW", "").strip():
                            raise HoldLedgerError(
                                f"FM_CAPTAIN_HOLD_NOW collides with the newest resolved hold for task {task_id}; choose a later timestamp"
                            )
                        with self._ledger_released(entries):
                            while hold_set == latest_resolved:
                                time.sleep(1)
                                hold_set = self.clock()

                eff_hold_set = entry.hold_set if (preserve_hold_set and entry and entry.hold_set) else hold_set
                eff_owner: Literal["captain", "unrecorded"] = (
                    "captain" if (owner_arg == "captain" or entry is None or not preserve_hold_set) else entry.owner
                )
                eff_origin = req.origin if req.origin else (entry.origin if entry else None)
                eff_category = req.category if req.category_given else (entry.category if entry else None)
                eff_if_no = req.if_no if req.if_no_given else (entry.if_no if entry else None)
                eff_rec = (
                    req.recommendation
                    if req.recommendation_given
                    else (entry.recommendation if (preserve_hold_set and entry) else None)
                )
                eff_freeze = (
                    req.freeze_project
                    if req.freeze_project is not None
                    else (entry.frozen_project if (preserve_hold_set and entry) else existing_freeze)
                )

                updated = HoldEntry(
                    task_id=task_id,
                    title=(row.title if row else (req.title or task_id)),
                    repo=(row.repo if row and row.repo else (req.repo or "firstmate")),
                    kind=(row.kind if row and row.kind else "captain"),
                    active=True,
                    hold_set=eff_hold_set,
                    until=req.until,
                    reason=req.reason,
                    owner=eff_owner,
                    origin=eff_origin,
                    category=eff_category,
                    if_no=eff_if_no,
                    recommendation=eff_rec,
                    frozen_project=eff_freeze,
                    resolutions=entry.resolutions if entry else (),
                    reconcile_notes=entry.reconcile_notes if entry else (),
                    retained_deliverable=entry.retained_deliverable if entry else None,
                    historical_deliverables=entry.historical_deliverables if entry else (),
                )
                # Persist ledger entry BEFORE applying hold to tasks-axi so no observer sees an unstamped hold.
                entries[task_id] = updated
                self._flush_entries(entries)

                one_line = _sanitize_one_line_reason(req.reason)
                prior_body: str | None = None
                try:
                    with self._ledger_released(entries):
                        raw_pair = self.backlog.show_raw_body_and_state(task_id)
                        prior_body = raw_pair[1] if raw_pair is not None else None
                        self.backlog.apply_hold(task_id, one_line, req.until, self._project_body(task_id, updated, entry))
                except Exception:
                    if entry is not None:
                        entries[task_id] = replace(entry, origin=prev_origin)
                    else:
                        entries.pop(task_id, None)
                    self._flush_entries(entries)
                    if prior_body is not None:
                        try:
                            with self._ledger_released(entries):
                                self._restore_body(task_id, prior_body)
                        except Exception as restore_exc:
                            sys.stderr.write(f"actionable: could not restore the body of {task_id}: {restore_exc}\n")
                    raise

            occ = self._occurrence_for_open_hold(updated)
            _publish_parent_channel(self.context, task_id, occ, "needs-decision", req.reason)
            return updated

    # --- 2. resolve() (answer / answers_batch / withdraw / reconcile close|note|close-key) ---

    def resolve(self, req: ResolveRequest) -> ResolveResult:
        """Unified resolution engine for captain answers, withdrawals, and reconciliations."""
        if req.mode == "reconcile_close_key":
            return self._resolve_reconcile_close_key(req)
        if req.mode == "answers_batch":
            return self._resolve_answers_batch(req)
        if req.mode == "withdraw":
            return self._resolve_withdraw(req)
        if req.mode == "reconcile_close":
            return self._resolve_reconcile_close(req)
        if req.mode == "reconcile_note":
            return self._resolve_reconcile_note(req)
        return self._resolve_answer_single(req)

    def _load_text_and_digest(
        self, file_path: Path | None, inline_text: str | None, *, label: str = "decision"
    ) -> tuple[str, str]:
        if inline_text is not None:
            raw = inline_text.rstrip("\n")
        else:
            if not file_path:
                raise HoldLedgerError(f"--{label}-file is required")
            if not os.path.isfile(file_path):
                raise HoldLedgerError(f"{label} file does not exist: {file_path}")
            raw = file_path.read_bytes().decode("utf-8").rstrip("\n")
        if not raw:
            raise HoldLedgerError(f"{label} file must not be empty")
        if len(raw.encode("utf-8")) > _MAX_DECISION_BYTES:
            raise HoldLedgerError(f"{label} file exceeds {_MAX_DECISION_BYTES} bytes")
        return raw, _sha256_text(raw)

    def _resolve_answer_single(self, req: ResolveRequest) -> ResolveResult:
        assert req.task_id is not None
        task_id = self._canonical_task_id("task-id", req.task_id)
        runtime_ids = self._runtime_ids(req.task_id, task_id)
        decision_text, digest = self._load_text_and_digest(req.decision_file, req.text, label="decision")

        with _control_lock(self.context, task_id):
            post_closed_deliv: tuple[bool, RetainedDeliverable | None] | None = None
            post_answered_source: str | None = None
            post_res: HoldResolution | None = None
            post_parent_note = ""
            result: ResolveResult | None = None
            filed_ids = self._reconcile_request_ids(task_id)

            with self._ledger_tx() as entries:
                entry = entries.get(task_id)
                with self._ledger_released(entries):
                    row = self.backlog.probe(task_id)
                    if row is not None and entry is None:
                        hydrated = self.backlog.hydrate_legacy(task_id)
                        if hydrated is not None:
                            entry = hydrated[0]
                if row is None:
                    raise HoldLedgerError(
                        f"captain-held task {task_id} is absent from this home's configured backlog (data directory {self.context.data_dir})"
                    )
                if req.expected_identity is not None and (entry.lifecycle_identity if entry else "#0") != req.expected_identity:
                    raise HoldLedgerError(
                        f"task {task_id} was held again or resolved after this answer was read; the answer was not applied"
                    )

                release = req.release
                if req.auto_release and row.state != "done":
                    live_worker = row.state == "in_flight" or self._worker_record_present(runtime_ids)
                    replay_released = bool(
                        entry
                        and entry.resolutions
                        and entry.resolutions[-1].digest == digest
                        and entry.resolutions[-1].mode == "released"
                    )
                    if live_worker or (row.hold_kind != "captain" and replay_released):
                        release = True
                outcome: Literal["released", "answered"] = "released" if release else "answered"

                latest_res = entry.resolutions[-1] if (entry and entry.resolutions) else None
                existing_count = len(entry.resolutions) if entry else 0
                cur_set = entry.hold_set if entry else None

                # Case 1: Backlog row is already done
                if row.state == "done":
                    if latest_res is not None and _same_hold_opening(row.state, cur_set, latest_res):
                        if latest_res.digest != digest:
                            raise HoldLedgerError(f"captain-held task {task_id} records a different captain decision")
                        if not (
                            latest_res.mode in _ANSWER_REPLAY_MODES
                            or (req.auto_release and latest_res.mode == "released")
                        ):
                            raise HoldLedgerError(
                                f"task {task_id} records this resolution with mode {latest_res.mode}; it is not a captain-answer replay"
                            )
                        if release:
                            raise HoldLedgerError(
                                f"task {task_id} records this answer with mode {latest_res.mode}; --release cannot reopen a closed task"
                            )
                        was_active = bool(entry is not None and entry.active)
                        if entry is not None:
                            final_entry = replace(entry, active=False, until=None, frozen_project=None)
                            if latest_res.mode == "repaired" and task_id in entries:
                                with self._ledger_released(entries):
                                    self.backlog.update_raw_body(task_id, self._project_body(task_id, final_entry, entry))
                            if final_entry != entry:
                                entries[task_id] = final_entry
                                self._flush_entries(entries)
                        if was_active and isinstance(self.backlog, TasksAxiBacklogAdapter):
                            post_closed_deliv = (True, entry.retained_deliverable if entry else None)
                            post_answered_source = _decision_source_from_text(decision_text) or ""
                        post_res = latest_res
                        post_parent_note = (
                            "answered (repaired)"
                            if latest_res.mode == "repaired"
                            else ("released" if latest_res.mode == "released" else "answered")
                        )
                        result = ResolveResult(True, 0, "answered", task_id=task_id, closed=1, occurrence=latest_res.occurrence)
                    else:
                        if release:
                            raise HoldLedgerError(f"task {task_id} is already closed; --release cannot reopen it")
                        if row.hold_kind != "captain":
                            raise HoldLedgerError(f"task {task_id} was never held for the captain; nothing to record an answer on")
                        occ = existing_count + 1
                        res_obj = self._build_resolution(
                            entry, task_id, occ, "repaired", digest, decision_text, answer_source=None
                        )
                        pending_entry = _append_resolution(entry, row, res_obj, active=True, clear_freeze=False)
                        updated = replace(pending_entry, active=False, until=None, frozen_project=None)
                        # Stays active until the body records it, so an exact retry still publishes the close.
                        entries[task_id] = pending_entry
                        self._flush_entries(entries)
                        with self._ledger_released(entries):
                            self.backlog.update_raw_body(task_id, self._project_body(task_id, updated, entry))
                        entries[task_id] = updated
                        self._flush_entries(entries)
                        if isinstance(self.backlog, TasksAxiBacklogAdapter):
                            post_closed_deliv = (True, updated.retained_deliverable)
                            post_answered_source = _decision_source_from_text(decision_text) or ""
                        post_res = res_obj
                        post_parent_note = "answered (repaired)"
                        result = ResolveResult(True, 0, "repaired", task_id=task_id, closed=1, occurrence=occ)

                # Case 2: Open captain hold
                elif row.hold_kind == "captain":
                    if (
                        latest_res is not None
                        and latest_res.digest == digest
                        and (not latest_res.resolves_hold_set or _same_hold_opening(row.state, cur_set, latest_res))
                    ):
                        if latest_res.mode == "released":
                            if not release:
                                if not req.auto_release:
                                    raise HoldLedgerError(f"task {task_id} records this answer as a release; retry with --release")
                                if not latest_res.resolves_hold_set:
                                    raise HoldLedgerError(
                                        f"task {task_id} records this answer as a release; close it with reconcile or a direct answer"
                                    )
                        elif latest_res.mode in ("answered", "routed"):
                            if release:
                                raise HoldLedgerError(f"task {task_id} records this answer as a close; retry without --release")
                        else:
                            raise HoldLedgerError(
                                f"task {task_id} records this resolution with mode {latest_res.mode}; it is not a captain-answer replay"
                            )
                        assert entry is not None
                        res_obj = latest_res
                        pending_entry = entry
                    else:
                        if latest_res is not None and _same_hold_opening(row.state, cur_set, latest_res):
                            raise HoldLedgerError(
                                f"task {task_id} records a different resolution for this hold; an interrupted answer retries only with the same decision and close mode"
                            )
                        occ = existing_count + 1
                        res_obj = self._build_resolution(
                            entry, task_id, occ, outcome, digest, decision_text, answer_source=None
                        )
                        pending_entry = _append_resolution(entry, row, res_obj, active=True, clear_freeze=False)

                    if not release:
                        with self._ledger_released(entries):
                            pending_entry = self._with_pending_retention(task_id, pending_entry, runtime_ids)
                    if entries.get(task_id) != pending_entry:
                        # Persist resolution and any consumed pending retention while keeping freeze & active
                        # intact until the backend transition succeeds.
                        entries[task_id] = pending_entry
                        self._flush_entries(entries)
                    final_entry = replace(pending_entry, active=False, until=None, frozen_project=None)
                    unblock_notes = self._apply_answer_backend(entries, task_id, final_entry, entry, release=release)
                    entries[task_id] = final_entry
                    self._flush_entries(entries)
                    if isinstance(self.backlog, TasksAxiBacklogAdapter):
                        if not release:
                            post_closed_deliv = (True, final_entry.retained_deliverable)
                        post_answered_source = _decision_source_from_text(decision_text) or ""
                    post_res = res_obj
                    post_parent_note = "released" if res_obj.mode == "released" else outcome
                    result = ResolveResult(
                        True, 0, outcome, task_id=task_id, closed=1, occurrence=res_obj.occurrence, message="\n".join(unblock_notes)
                    )

                # Case 3: Not held and not done (only exact released replay allowed)
                elif latest_res is not None:
                    if latest_res.digest != digest:
                        raise HoldLedgerError(
                            f"task {task_id} records a different captain decision with mode {latest_res.mode}"
                        )
                    if not (latest_res.mode == "released" and release):
                        raise HoldLedgerError(
                            f"task {task_id} records this answer with mode {latest_res.mode}; replay requires matching --release"
                        )
                    if entry is not None and (entry.active or entry.until is not None or entry.frozen_project is not None):
                        final_entry = replace(entry, active=False, until=None, frozen_project=None)
                        if entry.frozen_project is not None:
                            with self._ledger_released(entries):
                                self.backlog.update_raw_body(task_id, self._project_body(task_id, final_entry, entry))
                        entries[task_id] = final_entry
                        self._flush_entries(entries)
                    post_res = latest_res
                    post_parent_note = "released"
                    result = ResolveResult(True, 0, "released", task_id=task_id, closed=1, occurrence=latest_res.occurrence)
                else:
                    raise HoldLedgerError(f"task {task_id} is not held for the captain; hold it first or name the right task")

            if post_closed_deliv is not None:
                ev, pr = _deliverable_ledger_args(post_closed_deliv[1])
                _append_fleet_ledger(self.context, "closed", task_id, ev, pr)
            if post_answered_source is not None:
                _append_fleet_ledger(self.context, "answered", task_id, "hold", task_id, post_answered_source)
            assert post_res is not None and result is not None
            self._finish_resolution_side_effects(task_id, post_res, filed_ids, parent_note=post_parent_note)
            return result

    def _resolve_answers_batch(self, req: ResolveRequest) -> ResolveResult:
        if not req.source:
            raise HoldLedgerError("--source provenance is required so the durable decision records where the answer came from")
        source = _sanitize_field(req.source)
        origin = req.legacy_origin
        if origin and origin != _BINDING_ANY:
            _validate_slug("legacy-origin", origin)
        if isinstance(self.backlog, TasksAxiBacklogAdapter):
            self.backlog._ensure_compatible()

        closed = 0
        skipped = 0
        results: list[dict[str, Any]] = []
        for row_tuple in req.key_answers:
            if not row_tuple or not row_tuple[0]:
                continue
            key = row_tuple[0]
            if not _KEY_SLUG_RE.match(key):
                continue
            raw_answer = row_tuple[1] if len(row_tuple) > 1 else ""
            answer = _sanitize_field(raw_answer)
            if not answer:
                continue
            label = _sanitize_field(row_tuple[2] if len(row_tuple) > 2 else "")
            mode_str = "\t".join(row_tuple[3:])

            if answer == _RECONCILE_VALUE:
                # fm-guard: hold-reconcile-needs-bound-source
                results.append({"status": "refused", "key": key, "reason": "reconcile requests require a bound captured source"})
                skipped += 1
                continue
            if mode_str not in ("", "done", "release"):
                results.append({"status": "skipped", "key": key, "reason": f"unknown close mode {_sanitize_field(mode_str)}"})
                skipped += 1
                continue
            release = mode_str == "release"

            try:
                ro_entries = self._read_entries_readonly()
                existing_ids = set(ro_entries.keys())
                entry, how = self._resolve_entry_id(ro_entries, origin, key, allow_archive=False)
                if entry.task_id and entry.task_id not in existing_ids:
                    with self._ledger_tx() as live_entries:
                        live_entries.setdefault(entry.task_id, entry)
            except BacklogWedgedError as exc:
                raise BacklogWedgedError(f"the backlog backend exceeded its read bound resolving {key}") from exc
            except HoldLedgerError as exc:
                if exc.exit_code == 2 or "ambiguous" in str(exc) or "parsed" in str(exc):
                    results.append({"status": "skipped", "key": key, "reason": f"migrated-hold scan refused: {exc}"})
                else:
                    results.append({"status": "skipped", "key": key, "reason": "no captain-held task with that id"})
                skipped += 1
                continue

            task_id = entry.task_id
            lines = [f"Captain answered this call through {source}.", f"Task: {task_id}", f"Answer: {answer}"]
            if label:
                lines.append(f"Answer as shown to the captain: {label}")
            decision_text = "\n".join(lines)

            legacy_key = ""
            if task_id != key:
                legacy_key = key
            elif (not origin or origin == _BINDING_ANY) and "-decision-" in task_id:
                legacy_key = task_id.split("-decision-", 1)[1]
            legacy_text = ""
            if legacy_key:
                l_lines = [
                    f"Captain answered this decision through {source}.",
                    f"Decision key: {legacy_key}",
                    f"Answer: {answer}",
                ]
                if label:
                    l_lines.append(f"Answer as shown to the captain: {label}")
                legacy_text = "\n".join(l_lines)

            row = self.backlog.probe(task_id)
            if row is None:
                results.append({"status": "skipped", "key": task_id, "reason": "absent"})
                skipped += 1
                continue

            latest_res = entry.resolutions[-1] if entry.resolutions else None
            if latest_res is not None and legacy_text and latest_res.digest == _sha256_text(legacy_text):
                decision_text = legacy_text
            elif latest_res is None or latest_res.digest != _sha256_text(decision_text):
                if row.state == "done":
                    results.append({"status": "skipped", "key": task_id, "reason": "already closed"})
                    skipped += 1
                    continue
                if row.hold_kind != "captain":
                    results.append({"status": "skipped", "key": task_id, "reason": "not held for the captain"})
                    skipped += 1
                    continue

            try:
                sub_res = self._resolve_answer_single(
                    ResolveRequest(
                        mode="answer",
                        task_id=task_id,
                        text=decision_text,
                        release=release,
                        auto_release=(not release),
                        expected_identity=entry.lifecycle_identity,
                    )
                )
                results.append({"status": "closed", "key": task_id, "outcome": sub_res.outcome, "message": sub_res.message})
                closed += 1
            except HoldLedgerError as exc:
                results.append({"status": "skipped", "key": task_id, "reason": str(exc)})
                skipped += 1

        return ResolveResult(
            ok=(skipped == 0),
            exit_code=(0 if skipped == 0 else 1),
            outcome="answers",
            closed=closed,
            skipped=skipped,
            entries=tuple(results),
        )

    def _resolve_withdraw(self, req: ResolveRequest) -> ResolveResult:
        assert req.task_id is not None
        task_id = self._canonical_task_id("task-id", req.task_id)
        runtime_ids = self._runtime_ids(req.task_id, task_id)
        if not req.ruling_id:
            raise HoldLedgerError(
                "a withdrawal needs a recorded basis: --ruling <task-id>, a closed captain call that makes this one moot; nothing else releases a captain call without the captain's words"
            )
        ruling_id = self._canonical_task_id("ruling-id", req.ruling_id)
        evidence_text, digest = self._load_text_and_digest(req.decision_file, req.text, label="evidence")
        _forbid_branch_if_needed(self.context, "withdraw (captain-hold)")

        with _control_lock(self.context, task_id):
            post_closed_deliv: RetainedDeliverable | None = None
            post_append_closed = False
            post_res: HoldResolution | None = None
            post_parent_note = ""
            result: ResolveResult | None = None
            filed_ids = self._reconcile_request_ids(task_id)

            with self._ledger_tx() as entries:
                entry = entries.get(task_id)
                with self._ledger_released(entries):
                    row = self.backlog.probe(task_id)
                    if row is not None and entry is None:
                        hydrated = self.backlog.hydrate_legacy(task_id)
                        if hydrated is not None:
                            entry = hydrated[0]
                if row is None:
                    raise HoldLedgerError(
                        f"task {task_id} is absent from this home's configured backlog (data directory {self.context.data_dir})"
                    )

                latest_res = entry.resolutions[-1] if (entry and entry.resolutions) else None
                cur_set = entry.hold_set if entry else None
                replay = False
                done_replay = False
                if latest_res is not None and latest_res.mode == "withdrawn":
                    if row.hold_kind is None or row.state == "done":
                        if (
                            ((row.hold_kind is None and not cur_set) or _same_hold_opening(row.state, cur_set, latest_res))
                            and latest_res.digest == digest
                            and (not latest_res.ruling_id or latest_res.ruling_id == ruling_id)
                        ):
                            was_active = bool(entry is not None and entry.active)
                            if entry is not None and (entry.active or entry.until is not None or entry.frozen_project is not None):
                                entries[task_id] = replace(entry, active=False, until=None, frozen_project=None)
                                self._flush_entries(entries)
                            if was_active and row.state == "done" and isinstance(self.backlog, TasksAxiBacklogAdapter):
                                post_append_closed = True
                                post_closed_deliv = entry.retained_deliverable if entry else None
                            basis = f"moot under the recorded captain ruling {latest_res.ruling_id or ruling_id}"
                            post_res = latest_res
                            post_parent_note = f"withdrawn, not a captain answer: {basis}"
                            result = ResolveResult(True, 0, "withdrawn", task_id=task_id, closed=1, occurrence=latest_res.occurrence)
                            done_replay = True
                    elif (
                        _same_hold_opening(row.state, cur_set, latest_res)
                        and latest_res.digest == digest
                        and (not latest_res.ruling_id or latest_res.ruling_id == ruling_id)
                    ):
                        replay = True

                if not done_replay:
                    if row.state == "done":
                        raise HoldLedgerError(f"task {task_id} is already closed; a withdrawal releases an open hold")
                    if row.hold_kind != "captain":
                        raise HoldLedgerError(f"task {task_id} is not held for the captain; nothing to withdraw")
                    if ruling_id == task_id:
                        raise HoldLedgerError("a hold cannot be moot by its own record")

                    # Verify recorded captain ruling on live row, hold ledger, or markdown archive
                    ruling_entry = entries.get(ruling_id)
                    ruling_how = "ledger"
                    with self._ledger_released(entries):
                        if ruling_entry is None:
                            hydrated_r = self.backlog.hydrate_legacy(ruling_id, allow_archive=True)
                            if hydrated_r is not None:
                                ruling_entry, ruling_how = hydrated_r
                        if ruling_entry is not None and ruling_how not in ("archive", "archive-resolved"):
                            ruling_row = self.backlog.probe(ruling_entry.task_id or ruling_id)
                            if ruling_row is not None:
                                if ruling_row.state != "done" or ruling_row.hold_kind != "captain":
                                    ruling_entry = None
                            elif isinstance(self.backlog, TasksAxiBacklogAdapter):
                                root, backend, _ = self.backlog._addressing()
                                arch_r = (
                                    self.backlog._find_markdown_archive_row(root, ruling_id)
                                    if backend == "markdown"
                                    else None
                                )
                                if (
                                    arch_r is None
                                    or "(hold-kind: captain)" not in arch_r[0]
                                    or not ruling_entry.resolutions
                                    or not (
                                        _archived_answer_state(arch_r[1]) == "answer"
                                        or _body_records_resolution(arch_r[1], ruling_entry.resolutions[-1])
                                    )
                                ):
                                    ruling_entry = None
                            else:
                                ruling_entry = None
                    if ruling_entry is None or ruling_entry.active or not ruling_entry.resolutions:
                        # Check if ruling is done via backlog or archive
                        # fm-guard: captain-hold-withdraw-ruling
                        raise HoldLedgerError(
                            f"{ruling_id} is not a recorded captain ruling in this home (a closed captain call carrying the captain's words); refusing to withdraw {task_id}"
                        )
                    newest_ruling = ruling_entry.resolutions[-1]
                    if (
                        newest_ruling.mode not in _RULING_ANSWER_MODES
                        or not newest_ruling.text.strip()
                        or _sha256_text(newest_ruling.text) != newest_ruling.digest
                    ):
                        # fm-guard: captain-hold-withdraw-ruling
                        raise HoldLedgerError(
                            f"{ruling_id} is not a recorded captain ruling in this home (a closed captain call carrying the captain's words); refusing to withdraw {task_id}"
                        )
                    searchable = "\n".join([ruling_entry.title, ruling_entry.reason, newest_ruling.text])
                    if not _text_names_task(searchable, task_id):
                        # fm-guard: captain-hold-withdraw-ruling
                        raise HoldLedgerError(
                            f"ruling {ruling_id} does not name {task_id} in its title, its hold reason, or its recorded captain answer, so nothing shows the captain ruled on this hold; origin and owner lines, and a name written only at withdraw time, never count; refusing to withdraw {task_id}"
                        )
                    if not cur_set:
                        # fm-guard: captain-hold-withdraw-ruling
                        raise HoldLedgerError(
                            f"task {task_id} carries no hold-set stamp, so no ruling can be shown to postdate this hold; refusing to withdraw {task_id}"
                        )
                    ruling_at = newest_ruling.resolved_at
                    ruling_cmp = ruling_at if "T" in cur_set else ruling_at.split("T", 1)[0]
                    if not ruling_at or not (ruling_cmp > cur_set):
                        # fm-guard: captain-hold-withdraw-ruling
                        raise HoldLedgerError(
                            f"ruling {ruling_id} was recorded at {ruling_at or 'an unrecorded time'}, not after this hold was set at {cur_set}; a ruling made before this hold, including one an earlier withdrawal cited, does not make it moot; refusing to withdraw {task_id}"
                        )

                    if not replay and latest_res is not None and _same_hold_opening(row.state, cur_set, latest_res):
                        raise HoldLedgerError(
                            f"task {task_id} records a different resolution for this hold; an interrupted resolution retries only with its own command"
                        )
                    occ = len(entry.resolutions) + 1 if entry else 1
                    prev_entry = entry
                    if replay and latest_res is not None:
                        assert entry is not None
                        res_obj = latest_res
                        pending_entry = entry
                    else:
                        res_obj = HoldResolution(
                            occurrence=occ,
                            mode="withdrawn",
                            digest=digest,
                            resolves_hold_set=cur_set,
                            resolved_at=self.clock(),
                            answered_by=None,
                            text=evidence_text,
                            ruling_id=ruling_id,
                            filed_owner=(entry.owner if entry else "unrecorded"),
                            run_role=_answered_by_role(self.context),
                        )
                        pending_entry = _append_resolution(entry, row, res_obj, active=True, clear_freeze=False)

                    live_worker = row.state == "in_flight" or self._worker_record_present(runtime_ids)
                    if not live_worker:
                        with self._ledger_released(entries):
                            pending_entry = self._with_pending_retention(task_id, pending_entry, runtime_ids)
                    if entries.get(task_id) != pending_entry:
                        # Keep freeze & active intact until the backend release/close transition succeeds,
                        # while making the resolution and any consumed pending retention durable first.
                        entries[task_id] = pending_entry
                        self._flush_entries(entries)
                    final_entry = replace(pending_entry, active=False, until=None, frozen_project=None)
                    closes = (not live_worker) and ((row.kind == "captain") or (final_entry.retained_deliverable is not None))
                    unblock_notes = self._apply_answer_backend(entries, task_id, final_entry, prev_entry, release=(not closes))
                    entries[task_id] = final_entry
                    self._flush_entries(entries)
                    if closes and isinstance(self.backlog, TasksAxiBacklogAdapter):
                        post_append_closed = True
                        post_closed_deliv = final_entry.retained_deliverable
                    basis = f"moot under the recorded captain ruling {res_obj.ruling_id or ruling_id}"
                    post_res = res_obj
                    post_parent_note = f"withdrawn, not a captain answer: {basis}"
                    result = ResolveResult(
                        True, 0, "withdrawn", task_id=task_id, closed=1, occurrence=res_obj.occurrence, message="\n".join(unblock_notes)
                    )

            if post_append_closed:
                ev, pr = _deliverable_ledger_args(post_closed_deliv)
                _append_fleet_ledger(self.context, "closed", task_id, ev, pr)
            assert post_res is not None and result is not None
            self._finish_resolution_side_effects(task_id, post_res, filed_ids, parent_note=post_parent_note)
            return result

    def _resolve_reconcile_close(self, req: ResolveRequest) -> ResolveResult:
        assert req.task_id is not None
        task_id = self._canonical_task_id("task-id", req.task_id)
        runtime_ids = self._runtime_ids(req.task_id, task_id)
        if req.verified_outcome not in (None, "answered", "moot"):
            raise HoldLedgerError("--verified-outcome must be answered or moot; an active captain call cannot close")
        if req.verified_outcome:
            _forbid_branch_if_needed(self.context, "decision answer (captain-hold reconcile close)")
        ev_text, _ = self._load_text_and_digest(req.decision_file, req.text, label="evidence")
        if not ev_text.strip():
            raise HoldLedgerError("evidence file must contain verified facts, not only whitespace")
        if ev_text.strip() == _RECONCILE_VALUE:
            raise HoldLedgerError("reconcile requests verification; it is not evidence that a call is settled")
        full_text = f"Verified outcome: {req.verified_outcome}\n\n{ev_text}" if req.verified_outcome else ev_text
        digest = _sha256_text(full_text)

        with _control_lock(self.context, task_id):
            post_append_closed = False
            post_closed_deliv: RetainedDeliverable | None = None
            post_res: HoldResolution | None = None
            result: ResolveResult | None = None

            filed_ids = self._reconcile_request_ids(task_id)
            if self._read_reconcile_request(task_id, filed_ids) is None and not req.verified_outcome:
                raise HoldLedgerError(
                    f"task {task_id} has no pending board-created reconcile request; verify the recorded answers or moot premise and supply --verified-outcome answered|moot"
                )

            with self._ledger_tx() as entries:
                entry = entries.get(task_id)
                with self._ledger_released(entries):
                    row = self.backlog.probe(task_id)
                    if row is not None and entry is None:
                        hydrated = self.backlog.hydrate_legacy(task_id)
                        if hydrated is not None:
                            entry = hydrated[0]
                if row is None:
                    raise HoldLedgerError(
                        f"captain-held task {task_id} is absent from this home's configured backlog (data directory {self.context.data_dir})"
                    )
                latest_res = entry.resolutions[-1] if (entry and entry.resolutions) else None
                cur_set = entry.hold_set if entry else None

                if row.state == "done":
                    if latest_res is None:
                        raise HoldLedgerError(f"task {task_id} is already closed with no resolution record; use answer to record what closed it")
                    if latest_res.digest != digest:
                        raise HoldLedgerError(f"task {task_id} records a different resolution; it cannot be reconciled again")
                    if latest_res.mode != "reconciled":
                        raise HoldLedgerError(f"task {task_id} was not closed by reconciliation")
                    if latest_res.verified_outcome is not None and latest_res.verified_outcome != req.verified_outcome:
                        raise HoldLedgerError(f"task {task_id} records a different resolution; it cannot be reconciled again")
                    if not _same_hold_opening(row.state, cur_set, latest_res):
                        raise HoldLedgerError(f"task {task_id} has a newer or unidentifiable hold; old evidence cannot resolve it")
                    was_active = bool(entry is not None and entry.active)
                    if entry is not None and (entry.active or entry.until is not None or entry.frozen_project is not None):
                        entries[task_id] = replace(entry, active=False, until=None, frozen_project=None)
                        self._flush_entries(entries)
                    if was_active and isinstance(self.backlog, TasksAxiBacklogAdapter):
                        post_append_closed = True
                        post_closed_deliv = entry.retained_deliverable if entry else None
                    post_res = latest_res
                    result = ResolveResult(True, 0, "reconciled", task_id=task_id, closed=1, occurrence=latest_res.occurrence)
                else:
                    if row.hold_kind != "captain":
                        raise HoldLedgerError(f"task {task_id} is not held for the captain; there is no captain call to reconcile")
                    live_worker = row.state == "in_flight" or self._worker_record_present(runtime_ids)
                    if req.verified_outcome and live_worker:
                        raise HoldLedgerError(
                            f"task {task_id} still owns unfinished work; use answer --release with the captain's words rather than completing it"
                        )

                    if latest_res is not None and latest_res.digest == digest:
                        if latest_res.mode != "reconciled":
                            raise HoldLedgerError(
                                f"task {task_id} records this resolution with mode {latest_res.mode}; it is not a reconciliation retry"
                            )
                        if latest_res.verified_outcome is not None and latest_res.verified_outcome != req.verified_outcome:
                            raise HoldLedgerError(
                                f"task {task_id} records a different resolution for this hold; an interrupted close retries only with the same evidence and verified outcome"
                            )
                        if not _same_hold_opening(row.state, cur_set, latest_res):
                            raise HoldLedgerError(f"task {task_id} has a newer or unidentifiable hold; old evidence cannot resolve it")
                        assert entry is not None
                        occ = latest_res.occurrence
                        res_obj = latest_res
                        pending_entry = entry
                    else:
                        if latest_res is not None and _same_hold_opening(row.state, cur_set, latest_res):
                            raise HoldLedgerError(
                                f"task {task_id} records a different resolution for this hold; an interrupted close retries only with the same evidence and verified outcome"
                            )
                        occ = self._occurrence_for_open_hold(entry) if entry else 1
                        res_obj = HoldResolution(
                            occurrence=occ,
                            mode="reconciled",
                            digest=digest,
                            resolves_hold_set=cur_set,
                            resolved_at=self.clock(),
                            answered_by=None,
                            text=full_text,
                            verified_outcome=req.verified_outcome,
                        )
                        pending_entry = _append_resolution(entry, row, res_obj, active=True, clear_freeze=False)

                    with self._ledger_released(entries):
                        pending_entry = self._with_pending_retention(task_id, pending_entry, runtime_ids)
                    if entries.get(task_id) != pending_entry:
                        # Keep freeze & active intact until the backend close transition succeeds,
                        # while making the resolution and any consumed pending retention durable first.
                        entries[task_id] = pending_entry
                        self._flush_entries(entries)
                    final_entry = replace(pending_entry, active=False, until=None, frozen_project=None)
                    unblock_notes = self._apply_answer_backend(entries, task_id, final_entry, entry, release=False)
                    entries[task_id] = final_entry
                    self._flush_entries(entries)
                    if isinstance(self.backlog, TasksAxiBacklogAdapter):
                        post_append_closed = True
                        post_closed_deliv = final_entry.retained_deliverable
                    post_res = res_obj
                    result = ResolveResult(
                        True, 0, "reconciled", task_id=task_id, closed=1, occurrence=occ, message="\n".join(unblock_notes)
                    )

            if post_append_closed:
                ev, pr = _deliverable_ledger_args(post_closed_deliv)
                _append_fleet_ledger(self.context, "closed", task_id, ev, pr)
                _append_fleet_ledger(self.context, "answered", task_id, "hold", task_id, "reconciled")
            assert post_res is not None and result is not None
            self._finish_resolution_side_effects(
                task_id, post_res, filed_ids, parent_note="reconciled", require_parent=True
            )
            return result

    def _resolve_reconcile_note(self, req: ResolveRequest) -> ResolveResult:
        assert req.task_id is not None
        task_id = self._canonical_task_id("task-id", req.task_id)
        note_text, note_digest = self._load_text_and_digest(req.decision_file, req.text, label="note")
        with _control_lock(self.context, task_id):
            filed_ids = self._reconcile_request_ids(task_id)
            pending = self._read_reconcile_request(task_id, filed_ids)
            if pending is None:
                raise HoldLedgerError(f"task {task_id} has no pending board-created reconcile request")
            with self._ledger_tx() as entries:
                entry = entries.get(task_id)
                with self._ledger_released(entries):
                    row = self.backlog.probe(task_id)
                    if row is not None and row.state != "done" and row.hold_kind == "captain" and entry is None:
                        hydrated = self.backlog.hydrate_legacy(task_id)
                        entry = hydrated[0] if hydrated else None
                if row is None or row.state == "done" or row.hold_kind != "captain":
                    raise HoldLedgerError(f"task {task_id} is not an open captain call; a note cannot keep a closed call open")
                if entry is None:
                    entry = _entry_from_legacy_fields(
                        task_id=task_id,
                        title=row.title,
                        repo=row.repo or "firstmate",
                        kind=row.kind or "captain",
                        active=True,
                        until=row.hold_until,
                        raw_reason="",
                        raw_body="",
                    )
                already = any(
                    n.requested_at == pending["requested"] and n.source == pending["source"] and n.digest == note_digest
                    for n in entry.reconcile_notes
                )
                prev_entry = entry
                if not already:
                    new_note = ReconcileNote(
                        at=self.clock(),
                        requested_at=pending["requested"],
                        source=pending["source"],
                        digest=note_digest,
                        text=note_text,
                    )
                    entry = replace(entry, reconcile_notes=(*entry.reconcile_notes, new_note))
                    entries[task_id] = entry
                    self._flush_entries(entries)
            if isinstance(self.backlog, TasksAxiBacklogAdapter):
                self.backlog.update_raw_body(task_id, self._project_body(task_id, entry, prev_entry))
            self._retire_reconcile_request(task_id, filed_ids)
            row_after = self.backlog.probe(task_id)
            if row_after is None or row_after.state == "done" or row_after.hold_kind != "captain":
                raise HoldLedgerError(f"recording the reconcile note released captain-held task {task_id}")
            return ResolveResult(True, 0, "still-open", task_id=task_id)

    def _resolve_reconcile_close_key(self, req: ResolveRequest) -> ResolveResult:
        _forbid_branch_if_needed(self.context, "decision answer (captain-hold reconcile close)")
        owner = _validate_slug("owner-id", req.owner_id or "")
        key = _validate_slug("key", req.key or "")
        if len(owner) > _MAX_ID_LEN or len(key) > _MAX_ID_LEN:
            raise HoldLedgerError("owner-id and key must be at most 128 characters")
        if not req.verified_outcome:
            raise HoldLedgerError("--verified-outcome answered|moot is required; an unanswered call cannot close")
        if req.verified_outcome not in ("answered", "moot"):
            raise HoldLedgerError("--verified-outcome must be answered or moot; an active captain call cannot close")
        ev_text, _ = self._load_text_and_digest(req.decision_file, req.text, label="evidence")
        if not ev_text.strip():
            raise HoldLedgerError("evidence file must contain verified facts, not only whitespace")
        if ev_text.strip() == _RECONCILE_VALUE:
            raise HoldLedgerError("reconcile requests verification; it is not evidence that a call is settled")
        full_text = f"Verified outcome: {req.verified_outcome}\n\n{ev_text}"
        digest = _sha256_text(full_text)

        if key.startswith("captain-hold-"):
            raise HoldLedgerError(f"key {key} belongs to a captain-held task; reconcile that task in its owning home")
        note = f"reconciled: outcome={req.verified_outcome} evidence-sha256={digest}"
        if not _decision_key_transition_allowed(key, note):
            raise HoldLedgerError(f"key {key} is reserved for its owning library")
        line = f"resolved [key={key}]: {note}"
        if not _cap_line_matches(line, _status_stamp_width()):
            raise HoldLedgerError(f"key {key} exceeds the status-line cap; nothing was closed")

        with _control_lock(self.context, owner):
            status_file = self.context.state_dir / f"{owner}.status"
            if not (os.path.isfile(status_file) and os.access(status_file, os.R_OK) and not os.path.islink(status_file)):
                raise HoldLedgerError(f"owner {owner} has no readable local regular status file")
            # Ensure key does not belong to an open captain-held task
            ids_to_check = [key, f"{owner}-decision-{key}"]
            entries = self._read_entries_readonly()
            hydrated = self.backlog.hydrate_legacy(key, origin=owner, migrated_only=True)
            if hydrated is not None and hydrated[0].task_id not in ids_to_check:
                ids_to_check.append(hydrated[0].task_id)
            for check_id in ids_to_check:
                view = self.inspect(LedgerQuery(view="open", task_id=check_id, distinguish_absent=True))
                if view.exit_code == 0:
                    raise HoldLedgerError(f"key {key} belongs to captain-held task {check_id}; reconcile that task instead")
                if view.exit_code not in (1, 3):
                    raise HoldLedgerError(f"cannot establish whether key {key} belongs to captain-held task {check_id}; nothing was closed")

            open_items = _status_open_decisions(status_file)
            open_keys = {k for k, _, _ in open_items}
            if _status_event_recorded(status_file, line):
                if key in open_keys:
                    raise HoldLedgerError(f"key {key} was reopened; old evidence cannot resolve a new call")
                ev_path = self._record_key_evidence(owner, key, "", full_text, digest)
                return ResolveResult(True, 0, "reconciled-key-replay", task_id=owner, evidence_path=str(ev_path))
            if key not in open_keys:
                raise HoldLedgerError(f"key {key} is not open in {owner}; no matching evidence-backed close to replay")
            opening = self._key_opening_line(status_file, key)
            if not opening:
                raise HoldLedgerError(f"cannot establish the opening of key {key} in {owner}; nothing was closed")
            ev_path = self._record_key_evidence(owner, key, opening, full_text, digest)
            _status_self_announced_append(self.context, status_file, [line])
            post_open = {k for k, _, _ in _status_open_decisions(status_file)}
            if key in post_open:
                raise HoldLedgerError(f"key {key} remains open in {owner}; it may have reopened concurrently")
            return ResolveResult(True, 0, "reconciled-key", task_id=owner, evidence_path=str(ev_path))

    def _key_opening_line(self, status_file: Path, key: str) -> str:
        cmd = (
            'set -u; . "$1/fm-classify-lib.sh"; '
            'f=$2; key=$3; open=""; kind=""; _fm_status_kind "$f" "" kind; '
            'resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}; '
            'held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}; '
            'while IFS= read -r line || [ -n "$line" ]; do '
            '  n=${line%%:*}; line=${line#*:}; status_line_verb "$line" verb; '
            '  case "$verb" in needs-decision|blocked|done|failed|"$resolve"|"$held") '
            '    _fm_decision_fold_line_into "$open" "$line" "$resolve" "$held" "$kind" open "$n" ;; '
            '  esac; '
            'done < <(fm_status_cat "$f" | LC_ALL=C grep -naF -e needs-decision -e blocked -e done -e failed -e "$resolve" -e "$held"); '
            'tab=$(printf "\\t"); '
            'while IFS= read -r row; do '
            '  case "$row" in "$key$tab"*) row=${row#*"$tab"}; printf "%s" "${row#*"$tab"}"; exit 0 ;; esac; '
            'done <<EOF\n$open\nEOF'
        )
        proc = subprocess.run(
            ["bash", "-c", cmd, "_", str(_BIN_DIR), str(status_file), key],
            capture_output=True,
            text=True,
            check=False,
        )
        return proc.stdout.strip()

    def _record_key_evidence(
        self, owner: str, key: str, opening: str, evidence_text: str, digest: str
    ) -> Path:
        _ensure_secure_dir(self.context.state_dir, "state directory", self.context.state_dir, fm_home=self.context.fm_home)
        _ensure_secure_dir(self._evidence_dir, "reconciliation evidence base", self.context.state_dir, fm_home=self.context.fm_home)
        owner_dir = self._evidence_dir / owner
        _ensure_secure_dir(owner_dir, "reconciliation evidence directory", self._evidence_dir, fm_home=self.context.fm_home)
        ev_path = owner_dir / f"{key}-{digest}.txt"
        binding_path = owner_dir / f"{key}-{digest}.opening"
        if os.path.lexists(ev_path):
            existing = _read_regular_text(ev_path, "recorded reconciliation evidence", owner_dir, fm_home=self.context.fm_home)
            if existing is None or existing.rstrip("\n") != evidence_text:
                raise HoldLedgerError(f"recorded reconciliation evidence is unreadable or changed: {ev_path}")
            if opening:
                b_txt = _read_regular_text(binding_path, "evidence opening", owner_dir, fm_home=self.context.fm_home)
                if b_txt is None or b_txt.rstrip("\n") != opening:
                    raise HoldLedgerError(
                        f"staged evidence for key {key} was recorded against an earlier or unidentifiable opening of the key; it cannot close this call"
                    )
            return ev_path
        if opening:
            _atomic_write_0600(binding_path, opening + "\n", root=owner_dir, label="evidence opening", fm_home=self.context.fm_home)
        _atomic_write_0600(ev_path, evidence_text + "\n", root=owner_dir, label="reconciliation evidence", fm_home=self.context.fm_home)
        return ev_path

    def _build_resolution(
        self,
        entry: HoldEntry | None,
        task_id: str,
        occurrence: int,
        mode: ResolutionMode,
        digest: str,
        text: str,
        *,
        answer_source: str | None,
    ) -> HoldResolution:
        delay_event = None
        if mode in ("answered", "released", "repaired") and entry and entry.recommendation is not None and entry.hold_set:
            opened = _parse_utc_epoch(entry.hold_set)
            candidate = text
            m = re.match(r"^Captain answered this call through [^\n]*\nTask: [^\n]+\nAnswer: ([^\n]*)(?:\n|$)", text)
            if m:
                candidate = m.group(1)
            if candidate.strip() == entry.recommendation.strip() and opened is not None:
                now = time.time()
                sec = int(now)
                at_ts = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(sec)) + f".{int((now - sec) * 1000000):06d}Z"
                delay_event = {
                    "kind": "delay",
                    "hold_id": task_id,
                    "hours_open": round((now - opened) / 3600.0, 2),
                    "answer": candidate[:200],
                    "at": at_ts,
                }
        return HoldResolution(
            occurrence=occurrence,
            mode=mode,
            digest=digest,
            resolves_hold_set=entry.hold_set if entry else None,
            resolved_at=self.clock(),
            answered_by=answer_source,
            text=text,
            filed_owner=entry.owner if entry else "unrecorded",
            run_role=_answered_by_role(self.context),
            delay_event=delay_event,
        )

    def _restore_body(self, task_id: str, prior_body: str) -> None:
        # tasks-axi cannot write an empty body, so an empty generated block stands for one.
        self.backlog.update_raw_body(task_id, prior_body or f"{_LEDGER_BODY_BEGIN}\n{_LEDGER_BODY_END}")

    def _project_body(self, task_id: str, entry: HoldEntry, prev_entry: HoldEntry | None) -> str:
        preserved = ""
        if isinstance(self.backlog, (TasksAxiBacklogAdapter, InMemoryBacklogAdapter)):
            raw_pair = self.backlog.show_raw_body_and_state(task_id)
            if raw_pair is not None:
                preserved = _preserved_user_body(raw_pair[1], prev_entry)
        return _render_summary_body(entry, raw_legacy_notes=preserved)

    def _runtime_ids(self, raw_id: str, task_id: str) -> tuple[str, ...]:
        return tuple(dict.fromkeys((task_id, raw_id)))

    def _worker_record_present(self, runtime_ids: Sequence[str]) -> bool:
        return any(os.path.isfile(self.context.state_dir / f"{rid}.meta") for rid in runtime_ids)

    def _with_pending_retention(self, task_id: str, entry: HoldEntry, runtime_ids: Sequence[str] = ()) -> HoldEntry:
        for rid in dict.fromkeys((task_id, *runtime_ids)):
            updated = self._pending_retention_for(rid, entry)
            if updated is not entry:
                return updated
        return entry

    def _pending_retention_for(self, task_id: str, entry: HoldEntry) -> HoldEntry:
        marker_path = self.context.state_dir / f"{task_id}.backlog-close"
        if not os.path.lexists(marker_path):
            return entry
        cmd = (
            'set -u; . "$1/fm-backlog-transition-lib.sh"; '
            'state=$2; data=$3; id=$4; '
            'marker=$(fm_backlog_close_marker_path "$state" "$id") || exit 2; '
            '[ -e "$marker" ] || [ -L "$marker" ] || exit 0; '
            'fm_backlog_close_marker_validate "$marker" "$data" "$id" "$state" '
            '|| { printf "%s\\n" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2; exit 2; }; '
            'meta="$state/$id.meta"; '
            'if [ -e "$meta" ] || [ -L "$meta" ]; then '
            '  if ! fm_backlog_record_present "$meta" "task record" "$state"; then '
            '    printf "%s\\n" "${FM_BACKLOG_TRANSITION_ERROR:-unsafe interrupted task record at $meta}" >&2; exit 2; '
            '  fi; '
            '  fm_backlog_meta_spawn_gen "$meta" "$state" '
            '    || { printf "%s\\n" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2; exit 2; }; '
            '  if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$FM_BACKLOG_CLOSE_VALIDATED_SPAWN_GEN" ]; then '
            '    fm_backlog_close_marker_remove "$marker" "$state" '
            '      || { printf "%s\\n" "${FM_BACKLOG_TRANSITION_ERROR:-cannot remove stale pending-close record}" >&2; exit 2; }; '
            '    exit 0; '
            '  fi; '
            'fi; '
            '[ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = retain ] || [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = close ] || exit 0; '
            '[ "${#FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}" -eq 2 ] || exit 0; '
            'printf "%s\\n" "${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"'
        )
        proc = subprocess.run(
            ["bash", "-c", cmd, "_", str(_BIN_DIR), str(self.context.state_dir), str(self.context.data_dir), task_id],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise HoldLedgerError(
                f"cannot apply the artifact recorded for {task_id} in its pending-close record: {proc.stderr.strip() or 'no reason reported'}"
            )
        fields = proc.stdout.split("\n")
        if len(fields) < 2 or fields[0] not in ("--pr", "--report", "--note"):
            return entry
        value = "local main" if (fields[0], fields[1]) == ("--note", "local%20main") else fields[1]
        new_deliv = _deliverable_from_flag(fields[0], value, self.clock())
        prior = entry.retained_deliverable
        if prior is not None:
            if prior.kind == new_deliv.kind and prior.value == new_deliv.value:
                return entry
            return replace(
                entry,
                retained_deliverable=new_deliv,
                historical_deliverables=(*entry.historical_deliverables, prior),
            )
        return replace(entry, retained_deliverable=new_deliv)

    def _apply_answer_backend(
        self,
        entries: dict[str, HoldEntry],
        task_id: str,
        entry: HoldEntry,
        prev_entry: HoldEntry | None,
        *,
        release: bool,
    ) -> tuple[str, ...]:
        with self._ledger_released(entries):
            summary = self._project_body(task_id, entry, prev_entry)
            if release:
                self.backlog.release_hold(task_id, summary)
                return ()
            return self.backlog.complete_task(task_id, summary, entry.retained_deliverable)

    def _finish_resolution_side_effects(
        self,
        task_id: str,
        res: HoldResolution,
        filed_ids: Sequence[str],
        *,
        parent_note: str,
        require_parent: bool = False,
    ) -> None:
        if res.delay_event is not None:
            self._append_delay_event(task_id, res.delay_event)
        published = _publish_parent_channel(self.context, task_id, res.occurrence, "resolved", parent_note)
        for alias in self._opened_parent_aliases(task_id, res.occurrence):
            published = _publish_parent_channel(self.context, alias, res.occurrence, "resolved", parent_note) and published
        if not published and (require_parent or filed_ids):
            raise HoldLedgerError(f"could not publish captain-held task {task_id} resolution to its parent")
        self._retire_reconcile_request(task_id, filed_ids)

    def _opened_parent_aliases(self, task_id: str, occurrence: int) -> list[str]:
        """Bare ids of this row under which the parent channel holds this opening."""
        destination = _parent_channel_destination(self.context)
        if destination is None or not os.path.isfile(destination):
            return []
        opened = re.findall(
            rf"^needs-decision \[key=captain-hold-([A-Za-z0-9._-]+)-{occurrence}\]",
            _read_status_capped(destination) or "",
            re.M,
        )
        aliases: list[str] = []
        for alias in sorted(set(opened)):
            if alias in (".", "..") or not task_id.endswith(f"-{alias}"):
                continue
            row = self.backlog.probe(alias)
            if row is not None and row.id == task_id:
                aliases.append(alias)
        return aliases

    def _append_delay_event(self, task_id: str, event: dict[str, Any]) -> None:
        _ensure_secure_dir(self.context.data_dir, "data directory", self.context.data_dir, fm_home=self.context.fm_home)
        log_path = self.context.data_dir / "error-log.jsonl"
        _assert_parent_authorized(log_path, "delay log", self.context.data_dir, fm_home=self.context.fm_home, parent_only=False)
        encoded = json.dumps(event, separators=(",", ":"), sort_keys=True, ensure_ascii=True)
        flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(log_path, flags, 0o600)
        try:
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            with os.fdopen(fd, "r+b", closefd=False) as fh:
                content = fh.read()
                for line in content.split(b"\n"):
                    if not line.strip():
                        continue
                    try:
                        row = json.loads(line.decode("utf-8"))
                    except ValueError:
                        continue
                    if (
                        isinstance(row, dict)
                        and row.get("kind") == "delay"
                        and row.get("hold_id") == task_id
                        and row.get("at") == event.get("at")
                    ):
                        if json.dumps(row, separators=(",", ":"), sort_keys=True, ensure_ascii=True) != encoded:
                            raise HoldLedgerError(f"conflicting delay event for {task_id}")
                        return
                prefix = b"" if (not content or content.endswith(b"\n")) else b"\n"
                fh.seek(0, os.SEEK_END)
                fh.write(prefix + encoded.encode("ascii") + b"\n")
                fh.flush()
                os.fsync(fh.fileno())
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(fd)

    # --- 3. attest_origin() (complete & verify) ----------------------------

    def attest_origin(
        self, origin_id: str, task_ids: Sequence[str] | None = None, *, verify_only: bool = False
    ) -> AttestationResult:
        """Verify or record the reviewed captain-call inventory for an origin task."""
        origin = _validate_slug("origin-id", origin_id)
        meta_path = self.context.state_dir / f"{origin}.meta"
        if verify_only:
            if not os.path.isfile(meta_path):
                raise HoldLedgerError(f"origin metadata is absent: {meta_path}")
            meta_txt = _read_regular_text(meta_path, "origin metadata", self.context.state_dir, fm_home=self.context.fm_home) or ""
            if _meta_get(meta_txt, "decisions_reviewed") != "1":
                raise HoldLedgerError(f"origin {origin} has no completed captain-call inventory")
            keys_str = _meta_get(meta_txt, "decision_keys")
            keys = tuple(k for k in keys_str.split(",") if k)
            entries = self._read_entries_readonly()
            for key in keys:
                self._verify_origin_entry(entries, origin, key)
            open_decisions = _status_open_decisions(self.context.state_dir / f"{origin}.status") if os.path.isfile(self.context.state_dir / f"{origin}.status") else []
            if open_decisions:
                first_k = open_decisions[0][0]
                raise HoldLedgerError(
                    f"open captain decision {origin}/{first_k} is not transferred to the captain-held inventory; re-run complete"
                )
            return AttestationResult(ok=True, origin_id=origin, keys=keys, verify_only=True)

        # `complete`: check origin exists here
        with _meta_lock(self.context, origin):
            has_meta = os.path.isfile(meta_path)
            origin_exists = has_meta or os.path.isfile(self.context.data_dir / origin / "report.md") or (self.backlog.probe(origin) is not None)
            if not origin_exists:
                raise HoldLedgerError(f"origin {origin} is not owned by the active home {self.context.fm_home}")

            supplied: list[str] = []
            for tid in task_ids or ():
                supplied.append(_validate_slug("task-id", tid))

            previous = ""
            meta_txt = ""
            if has_meta:
                meta_txt = _read_regular_text(meta_path, "origin metadata", self.context.state_dir, fm_home=self.context.fm_home) or ""
                previous = _meta_get(meta_txt, "decision_keys")
            prev_keys = {k for k in previous.split(",") if k}
            all_keys = tuple(sorted(prev_keys | set(supplied)))

            by_prefix: list[str] = []
            by_archive: list[str] = []
            by_archive_resolved: list[str] = []
            unrec: list[str] = []

            entries = self._read_entries_readonly()
            existing_keys = set(entries.keys())
            for k in all_keys:
                resolved_id, how, o_state = self._verify_origin_entry(entries, origin, k, meta_txt=meta_txt)
                if o_state == "unrecorded":
                    unrec.append(resolved_id)
                if how == "migrated-prefix":
                    by_prefix.append(f"{k}={resolved_id}")
                elif how == "archive":
                    by_archive.append(resolved_id)
                elif how == "archive-resolved":
                    by_archive_resolved.append(resolved_id)
            hydrated_new = {k: v for k, v in entries.items() if k not in existing_keys}
            if hydrated_new:
                with self._ledger_tx() as live_entries:
                    for k, v in hydrated_new.items():
                        live_entries.setdefault(k, v)

            status_file = self.context.state_dir / f"{origin}.status"
            open_decisions = _status_open_decisions(status_file) if os.path.lexists(status_file) else []
            if open_decisions and not supplied:
                raise HoldLedgerError(
                    f"origin {origin} still has open captain decisions in its status stream; hold a captain task for what remains, or answer them, before attesting --none"
                )

            keys_joined = ",".join(all_keys)
            if has_meta:
                if _meta_get(meta_txt, "decisions_reviewed") != "1" or previous != keys_joined:
                    # Preserve field order and trailing PR poll identity footers
                    kept_lines = [
                        line
                        for line in meta_txt.splitlines()
                        if not line.startswith(("decisions_reviewed=", "decision_keys="))
                    ]
                    new_meta = "\n".join([f"decisions_reviewed=1", f"decision_keys={keys_joined}", *kept_lines]) + "\n"
                    _atomic_write_0600(
                        meta_path, new_meta, root=self.context.state_dir, label="origin metadata", fm_home=self.context.fm_home
                    )
                if all_keys and open_decisions:
                    transfers = [f"captain-held [key={k}]: tracked by {keys_joined}" for k, _, _ in open_decisions if k]
                    _status_self_announced_append(self.context, status_file, transfers)

            return AttestationResult(
                ok=True,
                origin_id=origin,
                keys=all_keys,
                verify_only=False,
                attested_by_prefix=tuple(by_prefix),
                attested_by_archive=tuple(by_archive),
                attested_by_archive_resolved=tuple(by_archive_resolved),
                unrecorded_origin=tuple(unrec),
            )

    def _verify_origin_entry(
        self, entries: dict[str, HoldEntry], origin: str, entry_key: str, *, meta_txt: str = ""
    ) -> tuple[str, str, str]:
        if origin and origin != _BINDING_ANY and entry_key == origin:
            # fm-guard: hold-origin-not-own-inventory
            self._refuse_self_inventory(origin, entry_key, meta_txt=meta_txt)

        entry, how = self._resolve_entry_id(entries, origin, entry_key, allow_archive=True)
        resolved_id = entry.task_id or entry_key
        if how in ("archive", "archive-resolved"):
            pass  # Already verified durable captain/answered state in archive
        else:
            row = self.backlog.probe(resolved_id)
            if row is None and isinstance(self.backlog, TasksAxiBacklogAdapter):
                root, backend, _ = self.backlog._addressing()
                if backend == "markdown":
                    archived = self.backlog._find_markdown_archive_row(root, resolved_id)
                    if archived is not None:
                        arch_header, arch_body = archived
                        arch_how = _archived_answer_state(arch_body)
                        if arch_how is None:
                            newest = entry.resolutions[-1] if entry.resolutions else None
                            if newest is not None and not _body_records_resolution(arch_body, newest):
                                newest = None
                            released_durable = bool(
                                not entry.active
                                and newest is not None
                                and newest.mode in ("released", "withdrawn")
                                and newest.text.strip()
                                and (not entry.hold_set or newest.resolves_hold_set == entry.hold_set)
                            )
                            if "(hold-kind: captain)" not in arch_header and not released_durable:
                                raise HoldLedgerError(f"captain-held task {resolved_id} does not exist as a captain hold")
                            if newest is not None and newest.mode == "reconciled":
                                arch_how = "evidence"
                            elif newest is None or not newest.text.strip():
                                raise HoldLedgerError(
                                    f"captain-held task {resolved_id} is archived without a recorded captain answer"
                                )
                            else:
                                arch_how = "withdrawn" if newest.mode == "withdrawn" else "answer"
                        if arch_how == "evidence":
                            raise HoldLedgerError(
                                f"captain-held task {resolved_id} was closed by reconciliation evidence without a captain answer"
                            )
                        how = "archive-resolved" if arch_how == "withdrawn" else "archive"
                    else:
                        raise HoldLedgerError(f"captain-held task {resolved_id} does not exist as a captain hold")
                else:
                    raise HoldLedgerError(f"captain-held task {resolved_id} does not exist as a captain hold")
            elif row is None:
                raise HoldLedgerError(f"captain-held task {resolved_id} does not exist as a captain hold")
            elif row.hold_kind != "captain":
                newest = entry.resolutions[-1] if entry.resolutions else None
                if (
                    entry.active
                    or newest is None
                    or newest.mode not in ("released", "withdrawn")
                    or not newest.text.strip()
                    or (entry.hold_set and newest.resolves_hold_set != entry.hold_set)
                    or not _body_records_resolution(
                        (self.backlog.show_raw_body_and_state(resolved_id) or (row, ""))[1], newest
                    )
                ):
                    raise HoldLedgerError(f"captain-held task {resolved_id} does not exist as a captain hold")
            elif row.state == "done":
                if not entry.resolutions:
                    raise HoldLedgerError(
                        f"captain-held task {resolved_id} is closed without a recorded captain answer"
                    )
                newest = entry.resolutions[-1]
                if newest.mode == "reconciled":
                    raise HoldLedgerError(
                        f"captain-held task {resolved_id} was closed by reconciliation evidence without a captain answer"
                    )
            else:
                if not row.held and not entry.until:
                    raise HoldLedgerError(f"captain-held task {resolved_id} is neither held nor closed")

        origin_id = origin
        if origin and origin != _BINDING_ANY:
            o_row = self.backlog.probe(origin)
            origin_id = o_row.id if (o_row and o_row.id) else origin
            if resolved_id == origin_id:
                # fm-guard: hold-origin-not-own-inventory
                self._refuse_self_inventory(origin, entry_key, meta_txt=meta_txt)

        stored_origin = entry.origin
        if stored_origin:
            if origin and origin != _BINDING_ANY:
                s_row = self.backlog.probe(stored_origin)
                stored_id = s_row.id if (s_row and s_row.id) else stored_origin
                if stored_id != origin_id:
                    raise HoldLedgerError(
                        f"captain-held task {resolved_id} was held for origin {stored_origin}, not {origin}; hold a task for {origin} or list the right one"
                    )
            return resolved_id, how, "recorded"
        return resolved_id, how, "unrecorded"

    def _refuse_self_inventory(self, origin: str, entry: str, *, meta_txt: str = "") -> None:
        if not meta_txt:
            meta_file = self.context.state_dir / f"{origin}.meta"
            if os.path.isfile(meta_file):
                meta_txt = meta_file.read_text(encoding="utf-8", errors="replace")
        prev_keys = _meta_get(meta_txt, "decision_keys").split(",")
        if entry in prev_keys:
            raise HoldLedgerError(
                f"origin {origin} cannot be its own captain-call inventory entry; historical decision_keys in {self.context.state_dir}/{origin}.meta still contains {entry}; hold a separate captain task with --origin {origin}, replace only {entry} in the final decision_keys= line with that task id while preserving all other entries, then re-run complete {origin} <task-id>"
            )
        raise HoldLedgerError(
            f"origin {origin} cannot be its own captain-call inventory entry; hold a separate captain task for the call and list that task"
        )

    # --- 4. manage_source_binding() & intake_reconcile_requests() ----------

    def manage_source_binding(
        self,
        action: Literal["bind", "unbind", "get"],
        source_id: str,
        legacy_origin: str = _BINDING_ANY,
    ) -> str | None:
        source = _validate_source_id(source_id)
        dest = self._binding_dir / f"{source}.origin"

        if action == "get":
            try:
                os.lstat(dest)
            except FileNotFoundError:
                return None
            except OSError as exc:
                raise HoldLedgerError(f"decision binding cannot be checked: {dest}: {exc}") from exc
            raw = _read_regular_text(dest, "decision binding", self._binding_dir, fm_home=self.context.fm_home)
            if raw is None:
                return None
            schema = _kv_value(raw, "schema")
            origin_val = _kv_value(raw, "origin")
            if schema != _BINDING_SCHEMA:
                raise HoldLedgerError(f"decision binding has an incompatible schema: {dest}", exit_code=2)
            if not origin_val or (origin_val != _BINDING_ANY and not _SLUG_RE.match(origin_val)):
                raise HoldLedgerError(f"decision binding has an invalid origin id: {dest}", exit_code=2)
            return origin_val

        if action == "bind":
            origin_val = _BINDING_ANY if legacy_origin in ("", "--any-origin", _BINDING_ANY) else _validate_slug("legacy-origin", legacy_origin)
            _ensure_secure_dir(self.context.state_dir, "state directory", self.context.state_dir, fm_home=self.context.fm_home)
            _ensure_secure_dir(self._binding_dir, "decision binding dir", self.context.state_dir, fm_home=self.context.fm_home)
            content = f"schema={_BINDING_SCHEMA}\norigin={origin_val}\n"
            _atomic_write_0600(
                dest, content, root=self._binding_dir, label="decision binding", fm_home=self.context.fm_home
            )
            return origin_val

        if action == "unbind":
            alarm_after = _UNBIND_SLOW_ALARM_SECS
            try:
                st = os.stat(self._binding_dir)
            except FileNotFoundError:
                return None
            except OSError as exc:
                # fm-guard: slack-dm-unbind-refuses-an-unreadable-folder
                raise HoldLedgerError(f"cannot examine the decision binding folder: {self._binding_dir}: {exc}") from exc
            if not stat.S_ISDIR(st.st_mode) or os.path.islink(self._binding_dir):
                # fm-guard: slack-dm-unbind-refuses-an-unreadable-folder
                raise HoldLedgerError(f"decision binding dir is unsafe: {self._binding_dir}")
            try:
                fd = os.open(self._binding_dir, os.O_RDONLY)
            except OSError as exc:
                # fm-guard: slack-dm-unbind-refuses-an-unreadable-folder
                raise HoldLedgerError(f"cannot open the decision binding folder: {self._binding_dir}: {exc}") from exc
            try:
                tries = 0
                while True:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        tries += 1
                        if tries == alarm_after * 10:
                            sys.stderr.write(
                                f"fm-captain-hold: unbind is slow: a delivery that began earlier is still running and holds the binding after {alarm_after}s; it keeps waiting, and the binding is unchanged until that delivery ends\n"
                            )
                            sys.stderr.flush()
                        time.sleep(0.1)
                try:
                    dest.unlink()
                except FileNotFoundError:
                    pass
                except OSError as exc:
                    raise HoldLedgerError(f"cannot remove the decision binding: {dest}: {exc}") from exc
            finally:
                try:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except OSError:
                    pass
                os.close(fd)
            return None

        raise UsageError(f"unknown binding action: {action}")

    def intake_reconcile_requests(
        self, source_id: str, provenance: str, rows: Sequence[tuple[str, ...]]
    ) -> ReconcileBatchResult:
        _validate_source_id(source_id)
        if not provenance:
            raise HoldLedgerError("--source provenance is required")
        origin = self.manage_source_binding("get", source_id)
        if not origin:
            raise HoldLedgerError(f"source {source_id} is not bound; no reconcile requests were created")
        if isinstance(self.backlog, TasksAxiBacklogAdapter):
            self.backlog._ensure_compatible()

        created = 0
        skipped = 0
        results: list[dict[str, Any]] = []
        for item in rows:
            if not item or not item[0]:
                continue
            tid = item[0]
            note = item[1] if len(item) > 1 else ""
            if not _SLUG_RE.match(tid) or tid in (".", ".."):
                # fm-guard: hold-reconcile-needs-bound-source
                results.append({"status": "refused", "task_id": tid, "reason": "invalid task id"})
                skipped += 1
                continue
            if len(tid) > _MAX_ID_LEN:
                # fm-guard: hold-reconcile-needs-bound-source
                results.append({"status": "refused", "task_id": tid, "reason": "task id is too long"})
                skipped += 1
                continue
            canonical = self._canonical_task_id("task-id", tid)
            with _control_lock(self.context, canonical):
                row = self.backlog.probe(canonical)
                if row is None:
                    # fm-guard: hold-reconcile-needs-bound-source
                    results.append({"status": "refused", "task_id": tid, "reason": "absent"})
                    skipped += 1
                elif row.state == "done":
                    # fm-guard: hold-reconcile-needs-bound-source
                    results.append({"status": "refused", "task_id": tid, "reason": "already closed"})
                    skipped += 1
                elif row.hold_kind != "captain":
                    # fm-guard: hold-reconcile-needs-bound-source
                    results.append({"status": "refused", "task_id": tid, "reason": "not held for the captain"})
                    skipped += 1
                else:
                    full_prov = provenance if not note else f"{provenance}; captain note: {_sanitize_field(note)}"
                    try:
                        self._write_reconcile_request(canonical, full_prov)
                        results.append({"status": "reconcile", "task_id": tid})
                        created += 1
                    except HoldLedgerError:
                        # fm-guard: hold-reconcile-needs-bound-source
                        results.append({"status": "refused", "task_id": tid, "reason": "cannot record the reconcile request"})
                        skipped += 1
        return ReconcileBatchResult(ok=(skipped == 0), created=created, skipped=skipped, results=tuple(results))

    def _reconcile_request_path(self, task_id: str) -> Path:
        return self._reconcile_dir / f"{task_id}.request"

    def _reconcile_request_ids(self, task_id: str) -> list[str]:
        """Ids a pending request for this task is filed under: its own, then pre-canonical aliases."""
        ids = [task_id] if os.path.lexists(self._reconcile_request_path(task_id)) else []
        if os.path.isdir(self._reconcile_dir):
            for path in sorted(self._reconcile_dir.glob("*.request")):
                alias = path.stem
                if not task_id.endswith(f"-{alias}") or not _SLUG_RE.match(alias) or alias in (".", ".."):
                    continue
                row = self.backlog.probe(alias)
                if row is not None and row.id == task_id:
                    ids.append(alias)
        return ids

    def _write_reconcile_request(self, task_id: str, provenance: str) -> None:
        path = self._reconcile_request_path(task_id)
        if self._reconcile_request_ids(task_id):
            return
        _ensure_secure_dir(self.context.state_dir, "state directory", self.context.state_dir, fm_home=self.context.fm_home)
        _ensure_secure_dir(self._reconcile_dir, "reconcile request directory", self.context.state_dir, fm_home=self.context.fm_home)
        sanitized = _sanitize_field(provenance, limit=1024)
        content = (
            f"schema={_RECONCILE_SCHEMA}\n"
            f"task={task_id}\n"
            f"requested={self.clock()}\n"
            f"source={sanitized}\n"
        )
        _atomic_write_0600(
            path, content, root=self._reconcile_dir, label="reconcile request", fm_home=self.context.fm_home
        )

    def _read_reconcile_request_file(self, filed_id: str) -> dict[str, str] | None:
        path = self._reconcile_request_path(filed_id)
        if not os.path.lexists(path):
            return None
        raw = _read_regular_text(path, "reconcile request", self._reconcile_dir, fm_home=self.context.fm_home)
        if raw is None:
            return None
        schema = _kv_value(raw, "schema")
        if schema != _RECONCILE_SCHEMA:
            raise HoldLedgerError(f"reconcile request has an incompatible schema: {path}")
        if _kv_value(raw, "task") != filed_id:
            raise HoldLedgerError(f"reconcile request names a different task: {path}")
        return {"requested": _kv_value(raw, "requested"), "source": _kv_value(raw, "source")}

    def _read_reconcile_request(self, task_id: str, filed_ids: Sequence[str]) -> dict[str, str] | None:
        for filed_id in filed_ids:
            rec = self._read_reconcile_request_file(filed_id)
            if rec is not None:
                return rec
        if filed_ids:
            raise HoldLedgerError(f"cannot read the pending reconcile request for {task_id}")
        return None

    def _retire_reconcile_request(self, task_id: str, filed_ids: Sequence[str]) -> None:
        for filed_id in filed_ids:
            try:
                self._reconcile_request_path(filed_id).unlink()
            except FileNotFoundError:
                pass
            except OSError as exc:
                raise HoldLedgerError(f"could not retire the pending reconcile request for {task_id}: {exc}") from exc

    # --- 5. record_deliverable_retention() ---------------------------------

    def record_deliverable_retention(
        self, task_id: str, deliverable: RetainedDeliverable | None, *, clear_for_new_work: bool = False
    ) -> HoldEntry | None:
        """Record retained finished-work deliverable on teardown or archive it on new-work restart.

        Runs under .control-<task_id>.lock (taken here, or already held by a calling
        process such as bin/fm-backlog-transition-lib.sh) and .hold-ledger.lock.
        """
        task_id = self._canonical_task_id("task-id", task_id)
        with _control_lock(self.context, task_id):
            return self._record_deliverable_retention_locked(task_id, deliverable, clear_for_new_work=clear_for_new_work)

    def _record_deliverable_retention_locked(
        self,
        task_id: str,
        deliverable: RetainedDeliverable | None,
        *,
        clear_for_new_work: bool,
        prefetched: tuple[BacklogRow, str] | None = None,
    ) -> HoldEntry | None:
        with self._ledger_tx() as entries:
            entry = entries.get(task_id)
            stored = entry is not None
            raw_body = ""
            if prefetched is not None:
                row: BacklogRow | None = prefetched[0]
                raw_body = prefetched[1]
            else:
                with self._ledger_released(entries):
                    if isinstance(self.backlog, TasksAxiBacklogAdapter):
                        raw_pair = self.backlog.show_raw_body_and_state(task_id)
                        row = raw_pair[0] if raw_pair is not None else None
                        raw_body = raw_pair[1] if raw_pair is not None else ""
                        if row is not None and entry is None and (raw_body or row.hold_kind == "captain"):
                            entry = _entry_from_legacy_fields(
                                task_id=row.id or task_id,
                                title=row.title,
                                repo=row.repo or "firstmate",
                                kind=row.kind or "captain",
                                active=(row.state != "done" and row.hold_kind == "captain"),
                                until=row.hold_until,
                                raw_reason=row.hold_reason,
                                raw_body=raw_body,
                            )
                    else:
                        row = self.backlog.probe(task_id)
                        if row is not None and entry is None:
                            hydrated = self.backlog.hydrate_legacy(task_id)
                            entry = hydrated[0] if hydrated else None
            if row is None:
                raise HoldLedgerError(f"task {task_id} not found; its deliverable retention was not applied")

            if clear_for_new_work:
                if stored and entry is not None and entry.retained_deliverable is not None:
                    updated = replace(
                        entry,
                        historical_deliverables=(*entry.historical_deliverables, entry.retained_deliverable),
                        retained_deliverable=None,
                    )
                    if isinstance(self.backlog, (TasksAxiBacklogAdapter, InMemoryBacklogAdapter)):
                        prior_body: str | None = raw_body if prefetched is not None or isinstance(self.backlog, TasksAxiBacklogAdapter) else None
                        with self._ledger_released(entries):
                            if prior_body is None:
                                raw_pair = self.backlog.show_raw_body_and_state(task_id)
                                prior_body = raw_pair[1] if raw_pair is not None else None
                            new_body = _retire_legacy_deliverable_lines(self._project_body(task_id, updated, entry))
                            self.backlog.update_raw_body(task_id, new_body)
                        try:
                            entries[task_id] = updated
                            self._flush_entries(entries)
                        except Exception:
                            entries[task_id] = entry
                            if prior_body is not None:
                                try:
                                    with self._ledger_released(entries):
                                        self._restore_body(task_id, prior_body)
                                except Exception:
                                    pass
                            raise
                    else:
                        entries[task_id] = updated
                        self._flush_entries(entries)
                    return updated
                if isinstance(self.backlog, TasksAxiBacklogAdapter):
                    retired_body = _retire_legacy_deliverable_lines(raw_body)
                    if retired_body != raw_body:
                        with self._ledger_released(entries):
                            self.backlog.update_raw_body(task_id, retired_body)
                return entry

            prev_entry = entry
            if entry is None:
                new_entry = HoldEntry(
                    task_id=task_id,
                    title=row.title,
                    repo=row.repo or "firstmate",
                    kind=row.kind or "captain",
                    active=(row.state != "done" and row.hold_kind == "captain"),
                    hold_set=None,
                    until=row.hold_until,
                    reason="",
                    owner="unrecorded",
                    origin=None,
                    category=None,
                    if_no=None,
                    recommendation=None,
                    frozen_project=None,
                    resolutions=(),
                    reconcile_notes=(),
                    retained_deliverable=deliverable,
                    historical_deliverables=(),
                )
            elif deliverable is not None:
                new_entry = replace(entry, retained_deliverable=deliverable)
            else:
                new_entry = entry

            # The ledger is written first: a failed flush changes nothing in the backlog.
            entries[task_id] = new_entry
            self._flush_entries(entries)
            prior_body: str | None = None
            try:
                with self._ledger_released(entries):
                    if isinstance(self.backlog, TasksAxiBacklogAdapter):
                        has_ledger_shape = bool(
                            _LEDGER_BODY_BEGIN in raw_body
                            or new_entry.hold_set
                            or new_entry.resolutions
                            or new_entry.frozen_project
                            or new_entry.historical_deliverables
                        )
                        if has_ledger_shape:
                            cur_body = self._project_body(task_id, new_entry, prev_entry)
                        elif deliverable is not None:
                            d_line = f"Deliverable of the finished work: {_format_deliverable(deliverable)}"
                            if d_line not in _lf_lines(raw_body):
                                cur_body = f"{raw_body}\n\n{d_line}" if raw_body else d_line
                            else:
                                cur_body = raw_body
                        else:
                            cur_body = raw_body
                        summary_body = cur_body if cur_body != raw_body else ""
                        prior_body = raw_body if summary_body else None
                    else:
                        raw_pair = self.backlog.show_raw_body_and_state(task_id)
                        prior_body = raw_pair[1] if raw_pair is not None else None
                        summary_body = self._project_body(task_id, new_entry, prev_entry)
                    self.backlog.reopen_retained(task_id, summary_body, deliverable)
            except Exception:
                if stored and prev_entry is not None:
                    entries[task_id] = prev_entry
                else:
                    entries.pop(task_id, None)
                self._flush_entries(entries)
                if prior_body is not None:
                    try:
                        with self._ledger_released(entries):
                            self._restore_body(task_id, prior_body)
                    except Exception as restore_exc:
                        sys.stderr.write(f"actionable: could not restore the body of {task_id}: {restore_exc}\n")
                raise
            return new_entry

    # --- 6. inspect() (unified typed read-only query engine) ---------------

    def inspect(self, query: LedgerQuery) -> LedgerView:
        """Read-only typed query engine serving Python callers and shell views."""
        view = query.view
        if view == "open":
            return self._inspect_open(query)
        if view == "open_bound":
            return self._inspect_open_bound(query)
        if view == "frozen":
            return self._inspect_frozen(query)
        if view == "holds":
            return self._inspect_holds(query)
        if view == "bundle_call":
            return self._inspect_bundle_call(query)
        if view == "diverged":
            return self._inspect_diverged()
        if view == "reconcile_list":
            return self._inspect_reconcile_list()
        raise UsageError(f"unknown query view: {view}")

    def _inspect_open(self, query: LedgerQuery) -> LedgerView:
        if not query.task_id or not _SLUG_RE.match(query.task_id) or query.task_id in (".", ".."):
            return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open"}, error=f"task id must be a non-empty privacy-safe slug: {query.task_id or ''}")
        task_id = query.task_id
        data_real = self.context.resolve_data_dir()
        row = self.backlog.probe(task_id)
        if row is None:
            rc = 3 if query.distinguish_absent else 1
            return LedgerView(False, rc, {"schema": _QUERY_SCHEMA, "view": "open", "task_id": task_id, "open": False, "absent": True})
        if row.state == "done" or row.hold_kind != "captain":
            return LedgerView(False, 1, {"schema": _QUERY_SCHEMA, "view": "open", "task_id": task_id, "open": False, "absent": False})

        try:
            entry_res = self._entry_for_read(row.id or task_id)
        except BacklogWedgedError:
            raise
        except HoldLedgerError as exc:
            return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open", "task_id": task_id}, error=str(exc))
        entry = entry_res[0] if entry_res else None
        identity = entry.lifecycle_identity if entry else "#0"
        return LedgerView(
            True,
            0,
            {
                "schema": _QUERY_SCHEMA,
                "view": "open",
                "task_id": task_id,
                "open": True,
                "identity": identity,
                "hold_set": entry.hold_set if entry else None,
                "until": entry.until if entry else row.hold_until,
                "reason": entry.reason if entry else "",
                "card_fields": _extract_card_fields(entry, row) if entry else {},
            },
        )

    def _inspect_open_bound(self, query: LedgerQuery) -> LedgerView:
        try:
            source = _validate_source_id(query.source_id or "")
            key = _validate_slug("card-key", query.card_key or "")
        except HoldLedgerError as exc:
            return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open_bound"}, error=str(exc))
        try:
            origin = self.manage_source_binding("get", source)
            entries = self._read_entries_readonly()
            entry, _ = self._resolve_entry_id(entries, origin, key, allow_archive=False)
            sub = self._inspect_open(LedgerQuery(view="open", task_id=entry.task_id, distinguish_absent=True))
        except BacklogWedgedError:
            return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open_bound"}, error="backend wedged")
        except HoldLedgerError as exc:
            return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open_bound"}, error=str(exc))
        if sub.exit_code in (0, 1):
            return sub
        return LedgerView(False, 2, {"schema": _QUERY_SCHEMA, "view": "open_bound"}, error=sub.error)

    def _inspect_frozen(self, query: LedgerQuery) -> LedgerView:
        project = query.project
        if not project and query.task_id:
            task_id = _validate_slug("task-id", query.task_id)
            meta = self.context.state_dir / f"{task_id}.meta"
            if os.path.isfile(meta):
                raw_proj = _meta_get(meta.read_text(encoding="utf-8", errors="replace"), "project").rstrip("/")
                project = raw_proj.rsplit("/", 1)[-1] if raw_proj else ""
        if not project:
            return LedgerView(False, 1, {"schema": _QUERY_SCHEMA, "view": "frozen", "frozen": False})

        # Walk local home and ancestor local secondmate parent chain
        try:
            match = self._freeze_hold_in_home(self.context, project)
        except BacklogWedgedError:
            raise
        except HoldLedgerError as exc:
            raise HoldLedgerError(f"the captain holds of this home cannot be read: {exc}", exit_code=2) from exc
        if match:
            return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "frozen", "frozen": True, "hold_id": match, "project": project})

        for ancestor_home in _local_home_chain(self.context):
            anc_ctx = HomeContext(
                fm_home=ancestor_home,
                data_dir=ancestor_home / "data",
                state_dir=ancestor_home / "state",
                config_dir=ancestor_home / "config",
            )
            _check_ancestor_parent_binding(anc_ctx)
            anc_ledger = HoldLedger(anc_ctx)
            try:
                match = anc_ledger._freeze_hold_in_home(anc_ctx, project)
            except HoldLedgerError as exc:
                raise HoldLedgerError(
                    f"the captain holds of parent home {ancestor_home} cannot be read: {exc}",
                    exit_code=2,
                ) from exc
            if match:
                return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "frozen", "frozen": True, "hold_id": match, "project": project})

        return LedgerView(False, 1, {"schema": _QUERY_SCHEMA, "view": "frozen", "frozen": False, "project": project})

    def _freeze_hold_in_home(self, ctx: HomeContext, project: str) -> str | None:
        if os.path.islink(ctx.data_dir) or not ctx.data_dir.is_dir():
            raise HoldLedgerError(f"captain holds data directory cannot be read at {ctx.data_dir}", exit_code=2)
        entries = self._read_entries_readonly()
        rows = self.backlog.list_rows()
        for row in rows:
            if row.state == "done" or row.hold_kind != "captain":
                continue
            entry = entries.get(row.id)
            if entry is None:
                hydrated = self.backlog.hydrate_legacy(row.id)
                entry = hydrated[0] if hydrated else None
            if entry and entry.frozen_project == project:
                return row.id
        return None

    def _inspect_holds(self, query: LedgerQuery) -> LedgerView:
        rows = self.backlog.list_rows(include_deps=True)
        entries = self._read_entries_readonly()
        row_by_id = {r.id: r for r in rows}
        now_ep = query.now_epoch if query.now_epoch is not None else int(time.time())
        items: list[dict[str, Any]] = []
        seen_tids: set[str] = set()
        ordered_tids: list[str] = []
        for tid in [r.id for r in rows] + sorted(set(entries) - set(row_by_id)):
            if tid and tid not in seen_tids:
                seen_tids.add(tid)
                ordered_tids.append(tid)
        for tid in ordered_tids:
            row = row_by_id.get(tid)
            entry = entries.get(tid)
            if entry is None and row is not None and row.hold_kind == "captain":
                if _SLUG_RE.match(tid) and tid not in (".", ".."):
                    try:
                        hydrated = self.backlog.hydrate_legacy(tid)
                        entry = hydrated[0] if hydrated else None
                    except BacklogWedgedError:
                        raise
                    except HoldLedgerError:
                        entry = None
                if entry is None:
                    entry = _entry_from_legacy_fields(
                        task_id=row.id,
                        title=row.title,
                        repo=row.repo or "firstmate",
                        kind=row.kind or "captain",
                        active=(row.state != "done" and row.hold_kind == "captain"),
                        until=row.hold_until,
                        raw_reason=row.hold_reason,
                        raw_body="",
                    )
            if entry is None:
                continue
            state = row.state if row is not None else ("queued" if entry.active else "done")
            hold_kind = row.hold_kind if row is not None else ("captain" if entry.active else None)
            until = entry.until if entry.active else (row.hold_until if row else entry.until)
            blockers = row.blocked_by if row else ()
            age_days = _days_between(entry.hold_set or (row.created if row else None), now_ep)
            bucket = _compute_bucket(state, hold_kind, until, blockers, age_days, query.age_days, now_ep)
            raw_body = row.body if row is not None else ""
            if (
                raw_body
                and "... (truncated," in raw_body
                and "--full to see complete text)" in raw_body
                and _SLUG_RE.match(tid)
                and tid not in (".", "..")
                and isinstance(self.backlog, TasksAxiBacklogAdapter)
            ):
                pair = self.backlog.show_raw_body_and_state(tid)
                if pair is not None:
                    raw_body = pair[1]
            items.append(
                {
                    **entry.to_dict(),
                    "title": (row.title if row is not None else "") or entry.title,
                    "state": state,
                    "hold_kind": hold_kind,
                    "hold_bucket": bucket,
                    "hold_age_days": age_days,
                    "captain_actionable": (bucket == "live"),
                    "unresolved_blocker_ids": list(blockers),
                    "body_lines": _preserved_user_body(raw_body).splitlines(),
                    "card_fields": _extract_card_fields(entry, row),
                }
            )
        return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "holds", "holds": items})

    def _inspect_bundle_call(self, query: LedgerQuery) -> LedgerView:
        bundle = query.bundle_path or ""
        tips = query.tips
        if not bundle:
            raise UsageError("--bundle is required for query --view bundle-call")
        entries = self._read_entries_readonly()
        rows = self.backlog.list_rows()
        matched_id: str | None = None
        for row in rows:
            if row.state == "done" or row.hold_kind != "captain" or not row.held:
                continue
            entry = entries.get(row.id)
            if entry is None:
                hydrated = self.backlog.hydrate_legacy(row.id)
                entry = hydrated[0] if hydrated else None
            if entry is None:
                continue
            reason = entry.reason
            if bundle in reason and all(tip in reason for tip in tips):
                matched_id = row.id
                break
        return LedgerView(
            True,
            0 if matched_id else 1,
            {"schema": _QUERY_SCHEMA, "view": "bundle_call", "task_id": matched_id},
        )

    def _inspect_diverged(self) -> LedgerView:
        if os.path.realpath(self.context.state_dir) != os.path.realpath(self.context.fm_home / "state"):
            return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "diverged", "items": []})
        try:
            rows = self.backlog.list_rows()
        except HoldLedgerError:
            return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "diverged", "items": []})
        open_rows = {r.id: r for r in rows if r.state != "done"}
        if not open_rows:
            return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "diverged", "items": []})
        resolve_verb = os.environ.get("FM_CLASSIFY_RESOLVE_VERB", "resolved")
        found: list[dict[str, str]] = []
        if os.path.isdir(self.context.state_dir):
            for status_file in sorted(self.context.state_dir.glob("*.status")):
                if not os.path.isfile(status_file) or os.path.islink(status_file):
                    continue
                origin = status_file.stem
                raw_status = _read_status_capped(status_file)
                if not raw_status:
                    continue
                tokens = set(_KEY_TOKEN_RE.findall(raw_status))
                if not tokens:
                    continue
                for tid, row in open_rows.items():
                    if row.hold_kind != "captain":
                        continue
                    cand_keys = [tid]
                    if tid.startswith(f"{origin}-decision-"):
                        cand_keys.append(tid[len(f"{origin}-decision-") :])
                    for k in cand_keys:
                        if k not in tokens:
                            continue
                        if _status_key_closing_verb(status_file, k) == resolve_verb:
                            found.append(
                                {
                                    "task_id": tid,
                                    "origin": origin,
                                    "key": k,
                                    "title": _sanitize_field(row.title),
                                }
                            )
                            break
        return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "diverged", "items": found})

    def _inspect_reconcile_list(self) -> LedgerView:
        items: list[dict[str, str]] = []
        if os.path.isdir(self._reconcile_dir):
            for path in sorted(self._reconcile_dir.glob("*.request")):
                tid = path.stem
                try:
                    rec = self._read_reconcile_request_file(tid)
                except HoldLedgerError as exc:
                    items.append({"task_id": tid, "requested": "", "source": "", "error": _sanitize_field(str(exc))})
                    continue
                if rec is not None:
                    items.append({"task_id": tid, "requested": rec["requested"], "source": rec["source"]})
        return LedgerView(True, 0, {"schema": _QUERY_SCHEMA, "view": "reconcile_list", "items": items})


# ---------------------------------------------------------------------------
# Pure helper functions
# ---------------------------------------------------------------------------


def _validate_hold_authority(category: str | None, if_no: str | None) -> None:
    if category not in _HOLD_CATEGORIES:
        raise HoldLedgerError(
            "Main decides: a new captain hold requires --boundary credential, spend, destructive, irreversible, tool-denial, or owner-rule-change"
        )
    if not if_no or not if_no.strip():
        raise HoldLedgerError("Main decides: a captain hold requires a nonempty --if-no action")


def _meta_get(meta_text: str, key: str) -> str:
    prefix = f"{key}="
    val = ""
    for line in meta_text.splitlines():
        if line.startswith(prefix):
            val = line[len(prefix) :]
    return val


def _meta_project_basename(meta_path: Path) -> str:
    if not os.path.isfile(meta_path):
        return ""
    try:
        raw = _meta_get(meta_path.read_text(encoding="utf-8", errors="replace"), "project").rstrip("/")
        return raw.rsplit("/", 1)[-1] if raw else ""
    except OSError:
        return ""


def _kv_value(text: str, key: str) -> str:
    prefix = f"{key}="
    for line in text.splitlines():
        if line.startswith(prefix):
            return line[len(prefix) :]
    return ""


def _decision_source_from_text(text: str) -> str | None:
    first = text.splitlines()[0] if text else ""
    m = re.match(r"^Captain answered this (?:call|decision) through (.*)\.$", first)
    return m.group(1) if m else None


def _text_names_task(text: str, task_id: str) -> bool:
    pat = re.compile(rf"(?<![A-Za-z0-9._-]){re.escape(task_id)}(?![A-Za-z0-9_-]|\.[A-Za-z0-9_-])")
    return bool(pat.search(text))


def _append_resolution(
    entry: HoldEntry | None,
    row: BacklogRow,
    res: HoldResolution,
    *,
    active: bool,
    clear_freeze: bool = False,
) -> HoldEntry:
    if entry is None:
        return HoldEntry(
            task_id=row.id,
            title=row.title,
            repo=row.repo or "firstmate",
            kind=row.kind or "captain",
            active=active,
            hold_set=None,
            until=None if not active else row.hold_until,
            reason="",
            owner="unrecorded",
            origin=None,
            category=None,
            if_no=None,
            recommendation=None,
            frozen_project=None,
            resolutions=(res,),
            reconcile_notes=(),
            retained_deliverable=None,
            historical_deliverables=(),
        )
    return replace(
        entry,
        active=active,
        until=None if not active else entry.until,
        frozen_project=None if clear_freeze else entry.frozen_project,
        resolutions=(*entry.resolutions, res),
    )


def _retire_legacy_deliverable_lines(body: str) -> str:
    out_lines: list[str] = []
    for line in _lf_lines(body):
        m_drop = re.match(r"^([^\S\n]*)dropped([^\S\n]*)$", line)
        if m_drop:
            out_lines.append(f"{m_drop.group(1)}Historical captain disposition: dropped{m_drop.group(2)}")
            continue
        m_deliv = re.match(r"^([^\S\n]*)Deliverable of the finished work:(.*)$", line)
        if m_deliv:
            out_lines.append(f"{m_deliv.group(1)}Historical deliverable of the finished work:{m_deliv.group(2)}")
            continue
        m_bundle = re.match(r"^([^\S\n]*)(preserved in bundle /[^\n]*, not landed)([^\S\n]*)$", line)
        if m_bundle:
            out_lines.append(f"{m_bundle.group(1)}Historical {m_bundle.group(2)}{m_bundle.group(3)}")
            continue
        out_lines.append(line)
    return "\n".join(out_lines)


def _days_between(hold_set: str | None, now_ep: int) -> int | None:
    start = _parse_utc_epoch(hold_set)
    if start is None or now_ep < start:
        return None
    return (now_ep - start) // 86400


def _compute_bucket(
    state: str,
    hold_kind: str | None,
    until: str | None,
    blockers: tuple[str, ...],
    age_days: int | None,
    threshold: int,
    now_ep: int,
) -> HoldBucket | None:
    if hold_kind != "captain" or state == "done":
        return None
    if blockers:
        return "blocked"
    today = datetime.fromtimestamp(now_ep, timezone.utc).strftime("%Y-%m-%d")
    if until and until > today:
        return "dated"
    if not until and age_days is not None and age_days >= threshold:
        return "aged"
    return "live"


def _extract_card_fields(entry: HoldEntry, row: BacklogRow | None) -> dict[str, Any]:
    """Structured card fields for Slack mirror surfaces."""
    reason = entry.reason or ""
    return {
        "task_id": entry.task_id,
        "title": (row.title if row else "") or entry.title,
        "boundary": entry.category or "",
        "if_no": entry.if_no or "",
        "recommendation": entry.recommendation or "",
        "reason": reason,
        "origin": entry.origin or "",
    }


# ---------------------------------------------------------------------------
# CLI entrypoint (exact compatibility with bin/fm-captain-hold.sh)
# ---------------------------------------------------------------------------


_HELP_TEXT = """fm-captain-hold.sh - deterministic mechanics for tasks held for the captain.

bin/fm-captain-hold.sh executes bin/fm_hold_ledger.py. The typed record of every
captain call lives in <data>/hold-ledger.json (schema fm-hold-ledger.v1, mode
0600), written atomically under <data>/.hold-ledger.lock and the task's
<state>/.control-<task-id>.lock. The task body is a one-way summary projection;
user-authored body lines are kept. The policy is owned by
.agents/skills/captain-hold-lifecycle/SKILL.md; docs/captain-hold-lifecycle.md
owns the lifecycle.

Usage:
  fm-captain-hold.sh hold <task-id> --reason <reason> --boundary <name> --if-no <action>
      [--title <title>] [--repo <repo>] [--origin <origin-id>] [--until YYYY-MM-DD]
      [--owner captain] [--recommendation <exact-answer-text>]
  fm-captain-hold.sh withdraw <task-id> --evidence-file <path> --ruling <ruling-task-id>
  fm-captain-hold.sh freeze <task-id> --project <project>
  fm-captain-hold.sh frozen <task-id>
  fm-captain-hold.sh answer <task-id> --decision-file <path> [--release]
  fm-captain-hold.sh answers [<legacy-origin> | --any-origin] --source <provenance>   (keyed answers on stdin)
  fm-captain-hold.sh reconcile-requests --source-id <source-id> --source <provenance>   (task ids on stdin)
  fm-captain-hold.sh bind <source-id> [<legacy-origin> | --any-origin]
  fm-captain-hold.sh unbind <source-id>
  fm-captain-hold.sh binding <source-id>
  fm-captain-hold.sh complete <origin-id> (--none | <task-id>...)
  fm-captain-hold.sh verify <origin-id>
  fm-captain-hold.sh open <task-id> [--identity] [--distinguish-absent]
  fm-captain-hold.sh open-bound <source-id> <card-key>
  fm-captain-hold.sh diverged
  fm-captain-hold.sh reconcile list
  fm-captain-hold.sh reconcile close <task-id> --evidence-file <path> [--verified-outcome answered|moot]
  fm-captain-hold.sh reconcile close-key <owner-id> --key <key> --verified-outcome answered|moot --evidence-file <path>
  fm-captain-hold.sh reconcile note <task-id> --note-file <path>
  fm-captain-hold.sh query --view <holds|open|open-bound|frozen|bundle-call|diverged|reconcile-list> [...]
  fm-captain-hold.sh retain-deliverable <task-id> [--report <path> | --pr <url> | --note <text>]
  fm-captain-hold.sh prepare-new-work <task-id> [--target-state <state>] [--snapshot-out <path> | --restore <path>]
  fm-captain-hold.sh legacy-reasons [toon|markdown|json]   (filter: stdin to stdout)

hold: places an existing task under an active captain hold, or creates it
  (--title required; --origin supplies the default repo from that origin's
  metadata). A new hold requires --boundary to be exactly credential, spend,
  destructive, irreversible, tool-denial, or owner-rule-change, and --if-no to
  name the action the fleet takes if the answer is no; otherwise Main decides.
  An unresolved hold may be re-held or deferred without them and keeps its
  fields and hold-set stamp; a released task starts a new hold. A closed task is
  refused. In a main home the owner is the captain and --owner may be omitted;
  in a secondmate home --owner captain is required. --recommendation records the
  exact answer value; an answer equal to it after trimming appends one delay
  line to data/error-log.jsonl with kind="delay", hold_id, hours_open, answer
  (first 200 characters), and at. --until records the captain's deferral date.

withdraw: releases a captain hold made moot by --ruling <task-id>, a closed
  captain call in this home (live or archived) carrying the captain's recorded
  words, whose title, hold reason, or recorded answer names the withdrawn task,
  and whose answer was recorded after this hold was set. It never records the
  captain's words; the record is marked as not a captain answer.

freeze / frozen: freeze records the one project an open captain hold freezes.
  frozen exits 0 and prints the freezing hold id, 1 when no open hold in this
  home or any local parent home freezes the task's project, and 2 when the
  answer cannot be established; a mechanical closer treats 2 as frozen.

answer: records the captain's exact words from a non-empty decision file of at
  most 8192 bytes and closes the call (tasks-axi done, then unblocks dependents),
  or with --release lifts the hold so held work resumes. The resolution is
  durable in the ledger before the backlog changes, so an exact retry (same
  decision, same close mode) finishes an interrupted close; a changed decision
  or a mode mismatch is refused. On a task already closed outside this script,
  answer records the missing resolution as repaired.

answers: reads `<task-id>\t<answer>\t<label>[\t<mode>]` lines on stdin and
  resolves each key through the answer path. Mode empty or `done` selects
  automatic resolution, which never completes work a worker still owns;
  `release` lifts the hold; anything else is skipped. The answer value
  `reconcile` is refused, never treated as an answer. Output is one
  `closed:`, `skipped:`, or `refused:` line per key and a final
  `answers: closed=<n> skipped=<n>` line; exit 1 when any key was skipped.
  --source is provenance text only. A legacy origin (positional or bound) lets
  a key resolve through `<origin>-decision-<key>`.

reconcile-requests: reads `<task-id>[\t<note>]` lines on stdin for a bound
  --source-id and records a request under state/reconcile-requests/ for each
  open captain-held task; exit 1 when any line was refused.

reconcile: close normally needs a pending board request; --verified-outcome
  answered|moot closes without one. The evidence file is required, non-empty,
  at most 8192 bytes, and must show that no unanswered captain choice remains.
  A retry is accepted only as an exact replay of the newest record (same
  evidence digest and outcome, same hold stamp); a different digest is refused
  and old evidence never closes a newer or reopened hold. note appends one
  dated note and leaves the hold open. close-key closes a status-owned key in
  this home's <owner-id>.status after saving the evidence under
  state/reconcile-evidence/<owner-id>/; it refuses keys backed by an open
  captain-held task. list prints pending board requests.

bind / unbind / binding: record, remove, or print the source binding under
  state/decision-bindings/. unbind waits for a delivery already under way and
  refuses (exit 1) when the binding folder cannot be examined.

complete / verify: complete records the reviewed captain-call inventory in the
  origin's metadata; --none attests none remains and is refused while a keyed
  status decision is open. verify is read-only and re-checks every recorded
  entry; it exits nonzero when any entry fails.

open: read-only predicate. Exit 0 means an open captain call (not done, hold
  kind captain), 1 means not open, 2 means the answer could not be established
  (unreadable ledger or backlog); with --distinguish-absent an absent task exits
  3. --identity prints the lifecycle identity on exit 0. A wedged backend exits
  124.

open-bound: read-only board-key predicate through the source binding. Only
  confirmed binding-file absence is unbound, which resolves the exact key. Exit
  0 means open, 1 means known closed or no longer captain-held, and 2 means the
  key is unresolved, ambiguous, absent, or unreadable, including binding
  failures. Only exit 1 is evidence that a card is closed.

retain-deliverable / prepare-new-work: the teardown and new-work transitions
  of bin/fm-backlog-transition-lib.sh. Both run under the task's control lock,
  taken here or already held by a calling process.

legacy-reasons: display filter for hold reasons in tasks-axi TOON (default),
  backlog markdown, or fleet-snapshot JSON. In TOON and markdown a row with an
  active ledger entry shows that entry's full reason; in JSON validated ledger
  entries overlay hold_set, hold_reason, hold_until, and retained drop state;
  every other row has a pre-ledger `fm-hold-v1:` reason decoded.

Exit status: 0 success, 1 refusal, 2 usage or unreadable state, 124 when the
backlog backend reached its no-progress bound.
"""


def _need_val(args: Sequence[str], i: int, flag: str) -> tuple[str, int]:
    if i + 1 >= len(args):
        raise HoldLedgerError(f"{flag} requires a value", exit_code=2)
    return args[i + 1], i + 2


def main(argv: Sequence[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] in ("-h", "--help"):
        sys.stdout.write(_HELP_TEXT)
        return 0
    cmd, rest = args[0], args[1:]
    predicate = cmd in ("open", "open-bound", "frozen")
    if cmd == "legacy-reasons":
        if len(rest) > 1 or (rest and rest[0] not in ("toon", "markdown", "json")):
            sys.stderr.write(_HELP_TEXT)
            return 2
        fmt = rest[0] if rest else "toon"
        try:
            ledger_entries = HoldLedger(HomeContext.from_env())._read_entries_readonly()
        except HoldLedgerError as exc:
            sys.stderr.write(f"fm-captain-hold: {exc}\n")
            return exc.exit_code
        typed = {k: e.reason for k, e in ledger_entries.items() if e.active and e.reason}
        _decode_legacy_reason_stream(fmt, sys.stdin, sys.stdout, typed, ledger_entries=ledger_entries)
        return 0
    try:
        return _dispatch_cli(HoldLedger(HomeContext.from_env()), cmd, rest)
    except UsageError as exc:
        if str(exc):
            sys.stderr.write(f"fm-captain-hold: {exc}\n")
        else:
            sys.stderr.write(_HELP_TEXT)
        return 2
    except BacklogWedgedError as exc:
        sys.stderr.write(f"fm-captain-hold: {exc}\n")
        return 124
    except HoldLedgerError as exc:
        if str(exc):
            sys.stderr.write(f"fm-captain-hold: {exc}\n")
        return 2 if predicate and exc.exit_code == 1 else exc.exit_code
    except _SignalTerminated as exc:
        signal.signal(exc.signum, signal.SIG_DFL)
        os.kill(os.getpid(), exc.signum)
        return 128 + exc.signum
    except Exception as exc:
        sys.stderr.write(f"fm-captain-hold: unexpected error: {exc}\n")
        return 2 if predicate else 1


def _dispatch_cli(ledger: HoldLedger, cmd: str, rest: list[str]) -> int:
    if cmd == "binding":
        if len(rest) != 1:
            raise UsageError()
        origin = ledger.manage_source_binding("get", rest[0])
        if origin is None:
            return 1
        sys.stdout.write(f"{origin}\n")
        return 0

    if cmd == "bind":
        if not (1 <= len(rest) <= 2):
            raise UsageError()
        bound = ledger.manage_source_binding("bind", rest[0], rest[1] if len(rest) == 2 else _BINDING_ANY)
        sys.stdout.write(f"bound: {rest[0]} -> {bound}\n")
        return 0

    if cmd == "unbind":
        if len(rest) != 1:
            raise UsageError()
        ledger.manage_source_binding("unbind", rest[0])
        sys.stdout.write(f"unbound: {rest[0]}\n")
        return 0

    if cmd == "hold":
        if not rest:
            raise UsageError()
        tid = rest[0]
        i = 1
        kwargs: dict[str, Any] = {}
        while i < len(rest):
            a = rest[i]
            if a == "--title":
                kwargs["title"], i = _need_val(rest, i, a)
            elif a == "--reason":
                kwargs["reason"], i = _need_val(rest, i, a)
            elif a == "--repo":
                kwargs["repo"], i = _need_val(rest, i, a)
            elif a == "--origin":
                kwargs["origin"], i = _need_val(rest, i, a)
            elif a == "--until":
                kwargs["until"], i = _need_val(rest, i, a)
            elif a == "--owner":
                kwargs["owner"], i = _need_val(rest, i, a)
                kwargs["owner_given"] = True
            elif a == "--boundary":
                kwargs["category"], i = _need_val(rest, i, a)
                kwargs["category_given"] = True
            elif a == "--if-no":
                kwargs["if_no"], i = _need_val(rest, i, a)
                kwargs["if_no_given"] = True
            elif a == "--recommendation":
                kwargs["recommendation"], i = _need_val(rest, i, a)
                kwargs["recommendation_given"] = True
            else:
                raise UsageError()
        entry = ledger.hold(HoldRequest(task_id=tid, **kwargs))
        sys.stdout.write(f"{entry.task_id}\n")
        return 0

    if cmd == "freeze":
        if not rest:
            raise UsageError()
        tid = rest[0]
        project: str | None = None
        i = 1
        while i < len(rest):
            if rest[i] == "--project":
                project, i = _need_val(rest, i, "--project")
            else:
                raise UsageError()
        if project is None:
            raise UsageError()
        entry = ledger.hold(HoldRequest(task_id=tid, freeze_project=project))
        sys.stdout.write(f"{entry.task_id}\n")
        return 0

    if cmd == "frozen":
        if len(rest) != 1:
            raise UsageError()
        view = ledger.inspect(LedgerQuery(view="frozen", task_id=rest[0]))
        if view.exit_code == 0 and view.payload.get("hold_id"):
            sys.stdout.write(f"{view.payload['hold_id']}\n")
        elif view.error:
            sys.stderr.write(f"fm-captain-hold: {view.error}\n")
        return view.exit_code

    if cmd == "answer":
        if not rest:
            raise UsageError()
        tid = rest[0]
        decision_file: Path | None = None
        release = False
        auto_release = False
        i = 1
        while i < len(rest):
            a = rest[i]
            if a == "--decision-file":
                val, i = _need_val(rest, i, a)
                decision_file = Path(val)
            elif a == "--release":
                release = True
                i += 1
            elif a == "--auto-release":
                auto_release = True
                i += 1
            else:
                raise UsageError()
        res = ledger.resolve(
            ResolveRequest(mode="answer", task_id=tid, decision_file=decision_file, release=release, auto_release=auto_release)
        )
        if res.message:
            sys.stderr.write(res.message + "\n")
        sys.stdout.write(f"{res.outcome}: {tid}\n")
        return res.exit_code

    if cmd == "answers":
        origin: str | None = None
        source: str | None = None
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--source":
                source, i = _need_val(rest, i, a)
            elif a == "--any-origin":
                origin = _BINDING_ANY
                i += 1
            elif a.startswith("--"):
                raise UsageError()
            else:
                if origin is not None:
                    raise UsageError()
                origin = a
                i += 1
        rows = [tuple(line.split("\t")) for line in sys.stdin.buffer.read().decode("utf-8").split("\n") if line]
        res = ledger.resolve(
            ResolveRequest(mode="answers_batch", source=source, legacy_origin=origin, any_origin=(origin == _BINDING_ANY), key_answers=rows)
        )
        for item in res.entries:
            if item["status"] == "refused":
                sys.stdout.write(f"refused: {item['key']} ({item['reason']})\n")
            elif item["status"] == "closed":
                if item.get("message"):
                    sys.stderr.write(item["message"] + "\n")
                sys.stdout.write(f"closed: {item['key']}\n")
            else:
                sys.stdout.write(f"skipped: {item['key']} ({item['reason']})\n")
        sys.stdout.write(f"answers: closed={res.closed} skipped={res.skipped}\n")
        return res.exit_code

    if cmd == "withdraw":
        if not rest:
            raise UsageError()
        tid = rest[0]
        ev_file: Path | None = None
        ruling: str | None = None
        i = 1
        while i < len(rest):
            a = rest[i]
            if a == "--evidence-file":
                val, i = _need_val(rest, i, a)
                ev_file = Path(val)
            elif a == "--ruling":
                ruling, i = _need_val(rest, i, a)
            else:
                raise UsageError()
        res = ledger.resolve(ResolveRequest(mode="withdraw", task_id=tid, decision_file=ev_file, ruling_id=ruling))
        if res.message:
            sys.stderr.write(res.message + "\n")
        sys.stdout.write(f"withdrawn: {tid}\n")
        return res.exit_code

    if cmd == "reconcile-requests":
        source_id: str | None = None
        source: str | None = None
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--source-id":
                source_id, i = _need_val(rest, i, a)
            elif a == "--source":
                source, i = _need_val(rest, i, a)
            else:
                raise UsageError()
        rows = [tuple(line.split("\t", 1)) for line in sys.stdin.buffer.read().decode("utf-8").split("\n") if line]
        batch = ledger.intake_reconcile_requests(source_id or "", source or "", rows)
        for item in batch.results:
            if item["status"] == "reconcile":
                sys.stdout.write(f"reconcile: {item['task_id']}\n")
            else:
                sys.stdout.write(f"refused: {item['task_id']} ({item['reason']})\n")
        sys.stdout.write(f"reconcile-requests: created={batch.created} skipped={batch.skipped}\n")
        return 0 if batch.ok else 1

    if cmd == "reconcile":
        if not rest:
            raise UsageError()
        sub, srest = rest[0], rest[1:]
        if sub == "list":
            if srest:
                raise UsageError()
            view = ledger.inspect(LedgerQuery(view="reconcile_list"))
            items = view.payload["items"]
            for it in items:
                if "error" in it:
                    sys.stdout.write(f"{it['task_id']}\tinvalid={it['error']}\n")
                else:
                    sys.stdout.write(f"{it['task_id']}\trequested={it['requested']}\tsource={it['source']}\n")
            sys.stdout.write(f"reconcile-requests: {len(items)}\n")
            return 1 if any("error" in it for it in items) else 0
        if sub == "close":
            if not srest:
                raise UsageError()
            tid = srest[0]
            ev_file = None
            outcome: Literal["answered", "moot"] | None = None
            i = 1
            while i < len(srest):
                a = srest[i]
                if a == "--evidence-file":
                    val, i = _need_val(srest, i, a)
                    ev_file = Path(val)
                elif a == "--verified-outcome":
                    val, i = _need_val(srest, i, a)
                    if not val:
                        raise HoldLedgerError("--verified-outcome requires answered or moot")
                    outcome = val  # type: ignore[assignment]
                else:
                    raise UsageError()
            res = ledger.resolve(
                ResolveRequest(mode="reconcile_close", task_id=tid, decision_file=ev_file, verified_outcome=outcome)
            )
            if res.message:
                sys.stderr.write(res.message + "\n")
            sys.stdout.write(f"reconciled: {tid}\n")
            return res.exit_code
        if sub == "close-key":
            if not srest:
                raise UsageError()
            owner = srest[0]
            key = None
            ev_file = None
            outcome = None
            i = 1
            while i < len(srest):
                a = srest[i]
                if a == "--key":
                    key, i = _need_val(srest, i, a)
                elif a == "--evidence-file":
                    val, i = _need_val(srest, i, a)
                    ev_file = Path(val)
                elif a == "--verified-outcome":
                    val, i = _need_val(srest, i, a)
                    outcome = val  # type: ignore[assignment]
                else:
                    raise UsageError()
            res = ledger.resolve(
                ResolveRequest(
                    mode="reconcile_close_key",
                    owner_id=owner,
                    key=key,
                    decision_file=ev_file,
                    verified_outcome=outcome,
                )
            )
            suffix = " (already closed)" if res.outcome == "reconciled-key-replay" else ""
            sys.stdout.write(f"reconciled-key: {owner} {key}{suffix}\nevidence: {res.evidence_path}\n")
            return res.exit_code
        if sub == "note":
            if not srest:
                raise UsageError()
            tid = srest[0]
            note_file = None
            i = 1
            while i < len(srest):
                if srest[i] == "--note-file":
                    val, i = _need_val(srest, i, "--note-file")
                    note_file = Path(val)
                else:
                    raise UsageError()
            res = ledger.resolve(ResolveRequest(mode="reconcile_note", task_id=tid, decision_file=note_file))
            sys.stdout.write(f"still-open: {tid}\n")
            return res.exit_code
        raise UsageError()

    if cmd == "complete":
        if len(rest) < 2:
            raise UsageError()
        origin = rest[0]
        if rest[1:] == ["--none"]:
            ids: list[str] = []
        else:
            if "--none" in rest[1:]:
                raise HoldLedgerError("--none cannot be combined with task ids")
            ids = rest[1:]
        att = ledger.attest_origin(origin, ids, verify_only=False)
        notes = [f"complete: {att.origin_id} captain-call inventory reviewed"]
        if att.keys:
            notes[0] += f" ({','.join(att.keys)})"
        if att.attested_by_prefix:
            notes[0] += f" [attested through the configured prefix: {' '.join(att.attested_by_prefix)}]"
        if att.attested_by_archive:
            notes[0] += f" [answered and archived: {' '.join(att.attested_by_archive)}]"
        if att.attested_by_archive_resolved:
            notes[0] += f" [withdrawn, not a captain answer, and archived: {' '.join(att.attested_by_archive_resolved)}]"
        if att.unrecorded_origin:
            notes[0] += f" [no recorded origin on: {' '.join(att.unrecorded_origin)}; not checked against {att.origin_id}]"
        sys.stdout.write(notes[0] + "\n")
        return 0

    if cmd == "verify":
        if len(rest) != 1:
            raise UsageError()
        att = ledger.attest_origin(rest[0], verify_only=True)
        sys.stdout.write(f"verified: {att.origin_id} captain-call inventory\n")
        return 0

    if cmd == "open":
        tid = None
        identity = False
        distinguish_absent = False
        for a in rest:
            if a == "--identity":
                identity = True
            elif a == "--distinguish-absent":
                distinguish_absent = True
            elif a.startswith("-"):
                raise UsageError()
            else:
                if tid is not None:
                    raise UsageError()
                tid = a
        view = ledger.inspect(
            LedgerQuery(view="open", task_id=tid or "", identity=identity, distinguish_absent=distinguish_absent)
        )
        if view.error:
            sys.stderr.write(f"fm-captain-hold: {view.error}\n")
        if view.exit_code == 0 and identity:
            sys.stdout.write(f"{view.payload['identity']}\n")
        return view.exit_code

    if cmd == "open-bound":
        if len(rest) != 2:
            raise UsageError()
        view = ledger.inspect(LedgerQuery(view="open_bound", source_id=rest[0], card_key=rest[1]))
        if view.exit_code == 2 and view.error:
            sys.stderr.write(f"fm-captain-hold: {view.error}\n")
        return view.exit_code

    if cmd == "diverged":
        if rest:
            raise UsageError()
        view = ledger.inspect(LedgerQuery(view="diverged"))
        for it in view.payload["items"]:
            sys.stdout.write(f"{it['task_id']}\t{it['origin']}\t{it['key']}\t{it['title']}\n")
        return 0

    if cmd == "query":
        q_view: str | None = None
        q_task: str | None = None
        q_project: str | None = None
        q_bundle: str | None = None
        q_tips: tuple[str, ...] = ()
        q_now: int | None = None
        q_source: str | None = None
        q_key: str | None = None
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--view":
                val, i = _need_val(rest, i, a)
                q_view = val.replace("-", "_")
            elif a == "--task":
                q_task, i = _need_val(rest, i, a)
            elif a == "--project":
                q_project, i = _need_val(rest, i, a)
            elif a == "--bundle":
                q_bundle, i = _need_val(rest, i, a)
            elif a == "--tips":
                val, i = _need_val(rest, i, a)
                q_tips = tuple(val.split())
            elif a == "--now-epoch":
                val, i = _need_val(rest, i, a)
                q_now = int(val)
            elif a == "--source-id":
                q_source, i = _need_val(rest, i, a)
            elif a == "--card-key":
                q_key, i = _need_val(rest, i, a)
            else:
                raise UsageError()
        if not q_view:
            raise UsageError("--view is required")
        view = ledger.inspect(
            LedgerQuery(
                view=q_view,  # type: ignore[arg-type]
                task_id=q_task,
                project=q_project,
                bundle_path=q_bundle,
                tips=q_tips,
                now_epoch=q_now,
                source_id=q_source,
                card_key=q_key,
            )
        )
        sys.stdout.write(json.dumps(view.payload, indent=2, sort_keys=True) + "\n")
        if view.error:
            sys.stderr.write(f"fm-captain-hold: {view.error}\n")
        return 0 if view.exit_code in (0, 1, 3) else view.exit_code

    if cmd == "retain-deliverable":
        if not rest:
            raise UsageError()
        tid = rest[0]
        deliv: RetainedDeliverable | None = None
        now_str = ledger.clock()
        i = 1
        while i < len(rest):
            a = rest[i]
            if a in ("--report", "--pr", "--note"):
                val, i = _need_val(rest, i, a)
                deliv = _deliverable_from_flag(a, val, now_str)
            else:
                raise UsageError()
        ledger.record_deliverable_retention(tid, deliv, clear_for_new_work=False)
        return 0

    if cmd == "prepare-new-work":
        if not rest:
            raise UsageError()
        tid = _validate_slug("task-id", rest[0])
        target_state = "in_flight"
        snapshot_out: Path | None = None
        restore_from: Path | None = None
        i = 1
        while i < len(rest):
            a = rest[i]
            if a == "--target-state":
                target_state, i = _need_val(rest, i, a)
            elif a == "--snapshot-out":
                val, i = _need_val(rest, i, a)
                snapshot_out = Path(val)
            elif a == "--restore":
                val, i = _need_val(rest, i, a)
                restore_from = Path(val)
            else:
                raise UsageError()

        try:
            tid = ledger._canonical_task_id("task-id", tid)
        except HoldLedgerError as exc:
            if restore_from is None:
                raise
            raise HoldLedgerError(
                f"prior drop provenance was not restored: restart outcome could not be verified ({exc})"
            ) from exc
        with _control_lock(ledger.context, tid):
            return _prepare_new_work(ledger, tid, target_state, snapshot_out, restore_from)

    raise UsageError()


def _prepare_new_work(
    ledger: HoldLedger, tid: str, target_state: str, snapshot_out: Path | None, restore_from: Path | None
) -> int:
    if restore_from is not None:
        snap = json.loads(restore_from.read_text(encoding="utf-8"))
        prior_row = snap.get("prior_row")
        prior_state = snap.get("prior_state", "")
        try:
            cur_row = ledger.backlog.probe(tid)
        except HoldLedgerError as exc:
            raise HoldLedgerError(
                f"prior drop provenance was not restored: restart outcome could not be verified ({exc})"
            ) from exc
        if cur_row is None:
            raise HoldLedgerError("prior drop provenance was not restored: restart outcome could not be verified (absent)")
        cur_desc = [cur_row.state, cur_row.held, cur_row.hold_kind or "", list(cur_row.blocked_by)]
        if not prior_state or prior_state == target_state or cur_desc != prior_row:
            raise HoldLedgerError("prior drop provenance was not restored: new work applied or the row changed")
        with ledger._ledger_tx() as entries:
            if snap.get("prior_entry") is None:
                entries.pop(tid, None)
            else:
                entries[tid] = HoldEntry.from_dict(snap["prior_entry"])
        if isinstance(ledger.backlog, TasksAxiBacklogAdapter) and snap.get("prior_body") is not None:
            ledger._restore_body(tid, snap["prior_body"])
        return 0

    entries_ro = ledger._read_entries_readonly()
    cur_entry = entries_ro.get(tid)
    prior_body: str | None = None
    if isinstance(ledger.backlog, TasksAxiBacklogAdapter):
        raw_pair = ledger.backlog.show_raw_body_and_state(tid)
        if raw_pair is None:
            raise HoldLedgerError(f"task {tid} not found")
        prior_row_obj, prior_body = raw_pair
    else:
        probed = ledger.backlog.probe(tid)
        if probed is None:
            raise HoldLedgerError(f"task {tid} not found")
        prior_row_obj = probed
    needs_retire = (cur_entry is not None and cur_entry.retained_deliverable is not None) or (
        isinstance(ledger.backlog, TasksAxiBacklogAdapter)
        and prior_body is not None
        and _retire_legacy_deliverable_lines(prior_body) != prior_body
    )
    if snapshot_out is not None:
        if needs_retire:
            snap_payload = {
                "prior_state": prior_row_obj.state,
                "prior_row": [prior_row_obj.state, prior_row_obj.held, prior_row_obj.hold_kind or "", list(prior_row_obj.blocked_by)],
                "prior_entry": cur_entry.to_dict() if cur_entry is not None else None,
                "prior_body": prior_body,
            }
            snapshot_out.write_text(json.dumps(snap_payload), encoding="utf-8")
            os.chmod(snapshot_out, 0o600)
        else:
            snapshot_out.write_text("", encoding="utf-8")
            os.chmod(snapshot_out, 0o600)
    if needs_retire:
        prefetched_pair = (prior_row_obj, prior_body) if prior_body is not None else None
        ledger._record_deliverable_retention_locked(
            tid, None, clear_for_new_work=True, prefetched=prefetched_pair
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
