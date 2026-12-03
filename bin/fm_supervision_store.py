#!/usr/bin/env python3
"""Durable SQLite supervision state, wake queue, status fold, and timer store.

Stores hot supervision state in `$STATE/supervision.sqlite` (WAL mode, `0600`,
symlink-free) across six cohesive operational domains:
  - wake: durable wake queue rows, coalescing, task pruning, foreign ro probes
  - recovery: recovery_episode generation state and watcher handover transitions
  - grant: branch grant ownership, eligibility classification, and wake offers
  - drain: two-phase main/branch presentation, claim holds, and inbox-gated ack
  - status: bounded O_NOFOLLOW status reading, incremental decision fold, and signals
  - timers: watcher/daemon pane timers, secondmate stall monitors, autoarm, away, KV
"""

from __future__ import annotations

import argparse
import ctypes
import dataclasses
import datetime
import errno
import fcntl
import hashlib
import json
import os
import re
import shlex
import sqlite3
import stat
import struct
import subprocess
import sys
import time
import urllib.parse
from typing import Any, Callable, Iterable, Optional, Protocol, Sequence


def _build_posix_cksum_table() -> tuple[int, ...]:
    table: list[int] = []
    for byte in range(256):
        crc = byte << 24
        for _ in range(8):
            if crc & 0x80000000:
                crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
            else:
                crc = (crc << 1) & 0xFFFFFFFF
        table.append(crc)
    return tuple(table)


_POSIX_CKSUM_TABLE = _build_posix_cksum_table()


def _posix_cksum(data: bytes) -> int:
    """Compute IEEE 802.3 / POSIX cksum 32-bit CRC matching /usr/bin/cksum."""
    crc = 0
    for b in data:
        crc = ((crc << 8) ^ _POSIX_CKSUM_TABLE[((crc >> 24) ^ b) & 0xFF]) & 0xFFFFFFFF
    n = len(data)
    while n > 0:
        crc = ((crc << 8) ^ _POSIX_CKSUM_TABLE[((crc >> 24) ^ (n & 0xFF)) & 0xFF]) & 0xFFFFFFFF
        n >>= 8
    return (~crc) & 0xFFFFFFFF


def _wait_identity_row_sum(fid: str, end: int, opener: int, line_len: int, ck: int, verb: str, key: str) -> int:
    row = f"{fid}\t{end}\t{opener}\t{line_len}\t{ck}\t{verb}\t{key}"
    return _posix_cksum(row.encode("utf-8", errors="surrogateescape"))


APPLICATION_ID = 0x464D5356  # "FMSV"
USER_VERSION = 1
OPEN_DECISIONS_FOLD_VERSION = "11"

DEFAULT_CAP_BYTES = 33554432
DEFAULT_RESERVE_BYTES = 1048576
DEFAULT_LINE_LIMIT = 32768
DEFAULT_EVENT_WINDOW_LINES = 200
DEFAULT_WINDOW_BYTES = 4194304

WAKE_KINDS = frozenset(("signal", "stale", "check", "heartbeat"))
STATUS_RECOGNIZED_CORE_VERBS = frozenset(("working", "needs-decision", "blocked", "done", "failed", "note"))
FALLBACK_NOTICE_PREFIX = "model-matrix fallback served "
DEFAULT_CAPTAIN_RE = r"done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged"
KEYLESS_PHASE_SENTINEL = "\x1edefault"
SLUG_RE = re.compile(r"^[A-Za-z0-9._-]+$")
CORR_WORD_RE = re.compile(r"^corr=[0-9a-f]{16}$", re.IGNORECASE)
UNTIL_ISO_RE = re.compile(
    r"(?:^|\s)until\s+(\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}(?::\d{2})?[Zz])",
    re.IGNORECASE,
)
AT_EPOCH_RE = re.compile(r"\[at=(\d+)\]")
KEY_TOKEN_RE = re.compile(r"\[key=([^\]]*)\]")
INBOX_NOTE_PAYLOAD_RE = re.compile(r"^check: captain inbox note ([A-Za-z0-9._-]+)")
SECONDMATE_LOOP_KEY_RE = re.compile(r"^secondmate-wake-loop-([A-Za-z0-9._-]+)-(\d+)-(\d+)$")
PROCEVENT_EVENT_KEY_RE = re.compile(r"^.*\.check\.sh#event:.*$")
VALID_TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")


class StoreError(Exception):
    """Domain or I/O error with shell-compatible exit code."""

    def __init__(self, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


class UnsafePathError(StoreError):
    """Raised when a state path is missing, non-regular, or a symbolic link."""


class SpanOpenError(StoreError):
    """Raised when a single status file cannot be opened safely by the native reader."""


class ReadLimitError(StoreError):
    """Raised before reading past status byte or line bounds."""

    def __init__(self, path: str, message: str) -> None:
        super().__init__(message, exit_code=2)
        self.path = path


class BusyLockError(StoreError):
    """Raised with exit code 75 when --no-wait encounters lock contention."""

    def __init__(self, message: str = "supervision store is busy") -> None:
        super().__init__(message, exit_code=75)


class Clock(Protocol):
    """Time source abstraction for deterministic unit testing."""

    def now_int(self) -> int:
        ...

    def now_float(self) -> float:
        ...


class SystemClock:
    """Real wall clock backed by time.time() (honor optional FM_STORE_NOW override)."""

    def now_int(self) -> int:
        raw = os.environ.get("FM_STORE_NOW", "").strip()
        if raw.isdigit():
            return int(raw)
        return int(time.time())

    def now_float(self) -> float:
        raw = os.environ.get("FM_STORE_NOW", "").strip()
        if raw.isdigit():
            return float(int(raw))
        return time.time()


class PidInspector(Protocol):
    """Process liveness and identity abstraction for deterministic unit testing."""

    def alive(self, pid: str | int) -> bool:
        ...

    def identity(self, pid: str | int) -> Optional[str]:
        ...


def _normalize_ps_line(text: str) -> str:
    stripped = text.rstrip("\r\n")
    if not stripped:
        return ""
    lines = stripped.splitlines()
    if len(lines) <= 1:
        return stripped.lstrip()
    return "\n".join(line.lstrip() for line in lines)


class SystemPidInspector:
    """Platform-accurate process liveness and identity verification."""

    def alive(self, pid: str | int) -> bool:
        pid_s = str(pid).strip()
        if not pid_s.isdigit() or int(pid_s) <= 0:
            return False
        pid_i = int(pid_s)
        proc_root = os.environ.get("FM_PROC_ROOT_OVERRIDE") or "/proc"
        proc_stat = f"{proc_root}/{pid_i}/stat"
        if os.path.exists(proc_stat):
            try:
                with open(proc_stat, "r", encoding="utf-8", errors="replace") as fh:
                    raw = fh.read()
                rparen = raw.rfind(")")
                if rparen != -1:
                    after = raw[rparen + 1 :].lstrip()
                    state_ch = after[:1]
                    if state_ch in ("Z", "X", "x"):
                        return False
                    if state_ch:
                        return True
            except OSError:
                pass
        try:
            os.kill(pid_i, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            pass
        except OSError:
            return False
        try:
            res = subprocess.run(
                ["ps", "-o", "stat=", "-p", str(pid_i)],
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode == 0:
                stat_val = res.stdout.strip()
                if stat_val and stat_val[:1] in ("Z", "X"):
                    return False
                if stat_val:
                    return True
        except (OSError, subprocess.SubprocessError):
            pass
        return True

    def identity(self, pid: str | int) -> Optional[str]:
        pid_s = str(pid).strip()
        if not pid_s.isdigit() or int(pid_s) <= 0:
            return None
        pid_i = int(pid_s)
        proc_root = os.environ.get("FM_PROC_ROOT_OVERRIDE") or "/proc"
        proc_stat = f"{proc_root}/{pid_i}/stat"
        proc_cmd = f"{proc_root}/{pid_i}/cmdline"
        if os.path.exists(proc_stat) and os.path.exists(proc_cmd):
            try:
                with open(proc_stat, "r", encoding="utf-8", errors="replace") as fh:
                    raw = fh.read()
                rparen = raw.rfind(")")
                if rparen != -1:
                    fields = raw[rparen + 2 :].split()
                    if len(fields) >= 20 and fields[19].isdigit():
                        starttime = fields[19]
                        with open(proc_cmd, "rb") as cfh:
                            cmd_hex = cfh.read().hex()
                        if cmd_hex:
                            key = "linux-starttime" if os.uname().sysname == "Linux" else "proc-starttime"
                            return f"{key}={starttime} cmdline-hex={cmd_hex}"
            except OSError:
                pass
        env = dict(os.environ, LC_ALL="C", COLUMNS="10000")
        try:
            res = subprocess.run(
                ["ps", "-p", str(pid_i), "-o", "lstart=", "-o", "command="],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            if res.returncode == 126:
                proc_info = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fm-proc-info.py")
                res = subprocess.run(
                    [sys.executable, proc_info, "identity", str(pid_i)],
                    capture_output=True,
                    text=True,
                    env=env,
                    check=False,
                )
            if res.returncode == 0:
                norm = _normalize_ps_line(res.stdout)
                if norm:
                    return norm
        except (OSError, subprocess.SubprocessError):
            pass
        return None


def _env_pos_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if raw.isdigit():
        val = int(raw)
        if val > 0:
            return val
    return default


@dataclasses.dataclass(frozen=True)
class ClassifyConfig:
    """Dynamic status parser and threshold configuration matching shell env vars."""

    resolve_verb: str
    held_verb: str
    paused_verb: str
    reserved_prefixes: tuple[str, ...]
    captain_re_raw: str
    captain_re_set: bool
    captain_re: re.Pattern[str]
    legacy_captain_re: re.Pattern[str]
    cap_bytes: int
    reserve_bytes: int
    line_limit: int
    event_window_lines: int
    window_bytes: int
    ctype: str
    collate: str
    has_fold_overrides: bool

    @property
    def is_c_locale(self) -> bool:
        return self.ctype.upper() in ("C", "POSIX", "")

    @property
    def read_limit_bytes(self) -> int:
        return self.cap_bytes + self.reserve_bytes

    def fold_signature_for_kind(self, kind: str) -> str:
        sig = f"{OPEN_DECISIONS_FOLD_VERSION}:{kind}:ctype={self.ctype}:collate={self.collate}"
        if self.has_fold_overrides:
            prefixes = " ".join(self.reserved_prefixes)
            sig = f"{sig}:{self.resolve_verb}:{self.held_verb}:{prefixes}"
        return sig

    @property
    def fold_signature(self) -> str:
        return self.fold_signature_for_kind("unknown")

    @classmethod
    def from_env(cls) -> ClassifyConfig:
        resolve_verb = os.environ.get("FM_CLASSIFY_RESOLVE_VERB") or "resolved"
        held_verb = os.environ.get("FM_CLASSIFY_CAPTAIN_HELD_VERB") or "captain-held"
        paused_verb = os.environ.get("FM_CLASSIFY_PAUSED_VERB") or "paused"
        raw_pref = os.environ.get("FM_CLASSIFY_RESERVED_KEY_PREFIXES")
        has_overrides = bool(
            os.environ.get("FM_CLASSIFY_RESOLVE_VERB")
            or os.environ.get("FM_CLASSIFY_CAPTAIN_HELD_VERB")
            or raw_pref
        )
        if raw_pref is None:
            raw_pref = "pending-reply-"
        reserved_prefixes = tuple(p for p in raw_pref.split() if p)
        captain_re_set = "FM_CAPTAIN_RE" in os.environ
        captain_re_raw = os.environ.get("FM_CAPTAIN_RE") or DEFAULT_CAPTAIN_RE
        try:
            captain_re = re.compile(captain_re_raw, re.IGNORECASE)
        except re.error:
            captain_re = re.compile(re.escape(captain_re_raw), re.IGNORECASE)
        try:
            legacy_captain_re = re.compile(rf"^\s*(?:{captain_re_raw})", re.IGNORECASE)
        except re.error:
            legacy_captain_re = re.compile(rf"^\s*(?:{re.escape(captain_re_raw)})", re.IGNORECASE)
        cap_bytes = _env_pos_int("FM_STATUS_CAP_BYTES", DEFAULT_CAP_BYTES)
        reserve_bytes = _env_pos_int("FM_STATUS_CAP_RESERVE_BYTES", DEFAULT_RESERVE_BYTES)
        line_limit = _env_pos_int("FM_STATUS_LINE_LIMIT", DEFAULT_LINE_LIMIT)
        event_win = _env_pos_int("FM_CLASSIFY_EVENT_WINDOW_LINES", DEFAULT_EVENT_WINDOW_LINES)
        win_bytes = _env_pos_int("FM_STATUS_WINDOW_BYTES", DEFAULT_WINDOW_BYTES)
        ctype = os.environ.get("LC_ALL") or os.environ.get("LC_CTYPE") or os.environ.get("LANG") or "C"
        collate = os.environ.get("LC_ALL") or os.environ.get("LC_COLLATE") or os.environ.get("LANG") or "C"
        return cls(
            resolve_verb=resolve_verb,
            held_verb=held_verb,
            paused_verb=paused_verb,
            reserved_prefixes=reserved_prefixes,
            captain_re_raw=captain_re_raw,
            captain_re_set=captain_re_set,
            captain_re=captain_re,
            legacy_captain_re=legacy_captain_re,
            cap_bytes=cap_bytes,
            reserve_bytes=reserve_bytes,
            line_limit=line_limit,
            event_window_lines=event_win,
            window_bytes=win_bytes,
            ctype=ctype,
            collate=collate,
            has_fold_overrides=has_overrides,
        )


def _lstrip_locale(text: str, *, is_c_locale: bool) -> str:
    return text.lstrip(" \t\r\n\v\f") if is_c_locale else text.lstrip()


def _strip_locale(text: str, *, is_c_locale: bool) -> str:
    return text.strip(" \t\r\n\v\f") if is_c_locale else text.strip()


def status_kind(status_path: str, explicit_kind: str = "") -> str:
    """Resolve validated task kind (`ship`, `scout`, `secondmate`, or `unknown`)."""
    kind = explicit_kind
    if not kind:
        meta = (status_path[:-7] if status_path.endswith(".status") else status_path) + ".meta"
        try:
            st = os.lstat(meta)
            if stat.S_ISREG(st.st_mode) and not stat.S_ISLNK(st.st_mode):
                with open(meta, "r", encoding="utf-8", errors="replace") as fh:
                    for ln in fh:
                        ln_s = ln.rstrip("\r\n")
                        if ln_s.startswith("kind="):
                            kind = ln_s[5:]
                kind = kind or "ship"
            else:
                kind = "unknown"
        except OSError:
            kind = "unknown"
    return kind if kind in ("ship", "scout", "secondmate") else "unknown"


# ---------------------------------------------------------------------------
# Pure status line parser & incremental fold engine
# ---------------------------------------------------------------------------


def status_line_unstamped(line: str) -> str:
    """Strip [at=...] time tags appearing before the first colon."""
    rest = line
    keep: list[str] = []
    while True:
        start = rest.find("[at=")
        if start < 0:
            break
        end = rest.find("]", start + 4)
        if end < 0:
            break
        before = rest[:start]
        if ":" in before:
            break
        if before.endswith(" "):
            keep.append(before[:-1])
        else:
            keep.append(before)
        rest = rest[end + 1 :]
    return "".join(keep) + rest


def status_stamp_line(line: str, epoch: int) -> str:
    """Stamp a new status line with [at=<epoch>] as status_stamp_line in bin/fm-status-record-lib.sh does."""
    head, sep, rest = line.partition(":")
    if not sep or "[at=" in head:
        return line
    return f"{head} [at={epoch}]:{rest}"


def status_line_at_epoch(line: str) -> Optional[int]:
    """Return integer epoch from the sole canonical [at=...] tag before colon, else None."""
    if ":" not in line:
        return None
    head = line.split(":", 1)[0]
    idx = head.find("[at=")
    if idx < 0:
        return None
    rest = head[idx + 4 :]
    end = rest.find("]")
    if end < 0 or "[at=" in rest[end + 1 :]:
        return None
    val = rest[:end]
    if not val or len(val) > 12 or val[0] not in "123456789" or not val.isdigit():
        return None
    return int(val)


def status_line_verb(line: str) -> str:
    """Extract normalized leading status verb from a status line."""
    unstamped = status_line_unstamped(line)
    before_colon = unstamped.split(":", 1)[0]
    before_bracket = before_colon.split("[", 1)[0].strip()
    words = before_bracket.split()
    if not words:
        return ""
    if any(w.lower().startswith("corr=") for w in words):
        filtered = [words[0]] + [w for w in words[1:] if not CORR_WORD_RE.match(w)]
        return " ".join(filtered)
    return " ".join(words)


def _declared_decision_key_from_unstamped(
    unstamped: str,
    *,
    is_c_locale: bool = True,
) -> tuple[Optional[str], bool]:
    """Return (raw_key_if_token_present, key_was_before_colon)."""
    colon = unstamped.find(":")
    before = unstamped if colon < 0 else unstamped[:colon]
    m_before = KEY_TOKEN_RE.search(before)
    if m_before:
        return m_before.group(1), True
    if colon < 0:
        return None, False
    after = _lstrip_locale(unstamped[colon + 1 :], is_c_locale=is_c_locale)
    m_after = KEY_TOKEN_RE.match(after)
    if m_after:
        return m_after.group(1), False
    return None, False


def status_decision_key(
    line: str,
    keyless: str = "default",
    *,
    is_c_locale: bool = True,
) -> Optional[str]:
    """Return validated decision key slug, or `keyless` if absent, or None if invalid."""
    unstamped = status_line_unstamped(line)
    raw, _ = _declared_decision_key_from_unstamped(unstamped, is_c_locale=is_c_locale)
    if raw is None:
        return keyless
    if SLUG_RE.match(raw):
        return raw
    return None


def status_line_note(line: str, *, is_c_locale: bool = True) -> str:
    """Extract note text after the first colon, stripping leading [key=...] when at note head."""
    unstamped = status_line_unstamped(line)
    colon = unstamped.find(":")
    if colon < 0:
        return _strip_locale(unstamped, is_c_locale=is_c_locale)
    note = _lstrip_locale(unstamped[colon + 1 :], is_c_locale=is_c_locale)
    _, in_before = _declared_decision_key_from_unstamped(unstamped, is_c_locale=is_c_locale)
    if not in_before:
        m = KEY_TOKEN_RE.match(note)
        if m and SLUG_RE.match(m.group(1)):
            note = _lstrip_locale(note[m.end() :], is_c_locale=is_c_locale)
    return note.rstrip("\n")


def _verb_recognized(verb: str, cfg: ClassifyConfig) -> bool:
    return verb in STATUS_RECOGNIZED_CORE_VERBS or verb in (
        cfg.paused_verb,
        cfg.resolve_verb,
        cfg.held_verb,
    )


def _is_corr_attempt(word: str) -> bool:
    return word == "corr" or word.startswith("corr=")


def status_prefix_unrecognized(line: str, cfg: ClassifyConfig) -> bool:
    """True when line declares a colon prefix that is not a recognized verb."""
    unstamped = status_line_unstamped(line)
    if ":" not in unstamped:
        return False
    after = unstamped.split(":", 1)[1]
    if after and not after[0].isspace():
        return False
    verb = status_line_verb(unstamped)
    if not verb or _verb_recognized(verb, cfg):
        return False
    words = verb.split()
    first = words[0]
    rest = words[1:]
    if not rest:
        return all("a" <= ch <= "z" or ch == "-" for ch in first) and ("a" <= first[0] <= "z")
    if _is_corr_attempt(first):
        if not rest or not _verb_recognized(rest[0], cfg):
            return False
        rest = rest[1:]
    else:
        if not _verb_recognized(first, cfg):
            return False
    return all(_is_corr_attempt(w) for w in rest)


def status_line_is_event(line: str, cfg: ClassifyConfig) -> bool:
    """True if a non-blank status line is a recognized status event."""
    if not line.strip():
        return False
    if line.startswith("note [at=") and f"]: {FALLBACK_NOTICE_PREFIX}" in line:
        return False
    verb = status_line_verb(line) if ":" in line else ""
    if _verb_recognized(verb, cfg):
        return True
    if status_prefix_unrecognized(line, cfg):
        return True
    unstamped = status_line_unstamped(line)
    return bool(cfg.legacy_captain_re.search(unstamped))


def status_is_terminal_verb(line: str) -> bool:
    return status_line_verb(line) in ("done", "needs-decision", "blocked", "failed")


def status_is_captain_relevant(line: str, cfg: ClassifyConfig) -> bool:
    if not line:
        return False
    verb = status_line_verb(line)
    if verb in ("working", "resolved", "captain-held", cfg.resolve_verb, cfg.held_verb, cfg.paused_verb):
        return False
    if status_prefix_unrecognized(line, cfg):
        return True
    if not cfg.captain_re_set and verb in ("done", "needs-decision", "blocked", "failed"):
        return True
    return bool(cfg.captain_re.search(status_line_unstamped(line)))


def status_is_paused(line: str, cfg: ClassifyConfig) -> bool:
    return bool(line) and status_line_verb(line) == cfg.paused_verb


def status_is_captain_held(line: str, cfg: ClassifyConfig) -> bool:
    return bool(line) and status_line_verb(line) == cfg.held_verb


def status_is_paused_or_captain_held(line: str, cfg: ClassifyConfig) -> bool:
    return status_is_paused(line, cfg) or status_is_captain_held(line, cfg)


def status_paused_until(line: str, cfg: ClassifyConfig) -> Optional[int]:
    """Parse UTC ISO `until YYYY-MM-DDTHH:MM[:SS]Z` on a paused status line."""
    if not status_is_paused(line, cfg):
        return None
    m = UNTIL_ISO_RE.search(line)
    if not m:
        return None
    tok = m.group(1).upper()
    fmt = "%Y-%m-%dT%H:%M:%SZ" if len(tok) == 20 else "%Y-%m-%dT%H:%MZ"
    try:
        dt = datetime.datetime.strptime(tok, fmt).replace(tzinfo=datetime.timezone.utc)
    except ValueError:
        return None
    return int(dt.timestamp())


@dataclasses.dataclass
class DecisionState:
    key: str
    verb: str
    note: str
    opened: str = ""
    opening: int = 0

    def to_dict(self) -> dict[str, Any]:
        return dataclasses.asdict(self)

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> DecisionState:
        return cls(
            key=str(raw["key"]),
            verb=str(raw["verb"]),
            note=str(raw["note"]),
            opened=str(raw.get("opened", "")),
            opening=int(raw.get("opening", 0)),
        )


def _reserved_transition_allowed(key: str, note: str, prefixes: tuple[str, ...]) -> bool:
    for prefix in prefixes:
        if key.startswith(prefix):
            return note.startswith(prefix) and ":" in note[len(prefix) :]
    return True


def _is_pending_reply_escalation(key: str, note: str) -> bool:
    if not key.startswith("pending-reply-"):
        return False
    return note.startswith((
        "pending-reply-missed:",
        "pending-reply-delivery-unknown:",
        "pending-reply-recovery-delivery-failed:",
        "pending-reply-recovery-delivery-unknown:",
    ))


def fold_decision_lines(
    lines: Iterable[str],
    cfg: ClassifyConfig,
    seed: Optional[dict[str, DecisionState]] = None,
    *,
    kind: str = "unknown",
    opening_seq_start: int = 0,
    origin_indices: Optional[dict[str, int]] = None,
) -> tuple[dict[str, DecisionState], int]:
    """Fold status lines incrementally into an ordered dict of open decisions."""
    open_map: dict[str, DecisionState] = {}
    if seed:
        for k, v in seed.items():
            open_map[k] = dataclasses.replace(v)
    opening_seq = opening_seq_start
    all_verbs = {"needs-decision", "blocked", "done", "failed", cfg.resolve_verb, cfg.held_verb}
    for line_idx, line in enumerate(lines):
        unstamped = status_line_unstamped(line)
        if ":" not in unstamped and "[key=" not in unstamped:
            continue
        verb = status_line_verb(line)
        if verb not in all_verbs:
            continue
        cur_ordinal = opening_seq
        opening_seq += 1
        if ":" in unstamped and verb in ("done", "failed") and kind in ("ship", "scout"):
            open_map.clear()
            if origin_indices is not None:
                origin_indices.clear()
            continue
        if verb not in ("needs-decision", "blocked", cfg.resolve_verb, cfg.held_verb):
            continue
        if verb not in ("needs-decision", "blocked") and not open_map:
            continue
        key = status_decision_key(line, "default", is_c_locale=cfg.is_c_locale)
        if not key:
            continue
        note = status_line_note(line, is_c_locale=cfg.is_c_locale)
        if not _reserved_transition_allowed(key, note, cfg.reserved_prefixes):
            continue
        if verb in ("needs-decision", "blocked"):
            at = status_line_at_epoch(line)
            opened = str(at) if at is not None else ""
            # Re-insertion refreshes order so most-recently-opened matches shell fold.
            open_map.pop(key, None)
            open_map[key] = DecisionState(
                key=key,
                verb=verb,
                note=note,
                opened=opened,
                opening=cur_ordinal,
            )
            if origin_indices is not None:
                origin_indices[key] = line_idx
        else:
            open_map.pop(key, None)
            if origin_indices is not None:
                origin_indices.pop(key, None)
    return open_map, opening_seq


def status_key_closing_verb(
    lines: Iterable[str],
    target_key: str,
    cfg: ClassifyConfig,
    *,
    kind: str = "unknown",
) -> str:
    """Return opening/closing verb for target_key matching shell status_key_closing_verb."""
    open_map: dict[str, DecisionState] = {}
    closing = ""
    all_verbs = {"needs-decision", "blocked", "done", "failed", cfg.resolve_verb, cfg.held_verb}
    for line in lines:
        unstamped = status_line_unstamped(line)
        if ":" not in unstamped and "[key=" not in unstamped:
            continue
        verb = status_line_verb(line)
        if verb not in all_verbs:
            continue
        was_open = target_key in open_map
        open_map, _ = fold_decision_lines([line], cfg, open_map, kind=kind)
        if was_open and target_key not in open_map:
            closing = verb
    if target_key in open_map:
        return open_map[target_key].verb
    return closing


def status_open_activities(lines: Iterable[str], cfg: ClassifyConfig) -> list[tuple[str, str, str]]:
    """Fold keyed activities across working/paused/terminal/resolved/held lines."""
    open_act: dict[str, tuple[str, str]] = {}
    relevant = {"working", cfg.paused_verb, "done", "failed", "needs-decision", "blocked", cfg.resolve_verb, cfg.held_verb}
    for line in lines:
        verb = status_line_verb(line)
        if verb not in relevant:
            continue
        key = status_decision_key(line, KEYLESS_PHASE_SENTINEL)
        if key is None:
            continue
        note = status_line_note(line)
        if verb in ("working", cfg.paused_verb):
            open_act.pop(key, None)
            open_act[key] = (verb, note)
        else:
            open_act.pop(key, None)
    out: list[tuple[str, str, str]] = []
    for key, (verb, note) in open_act.items():
        display_key = "default" if key == KEYLESS_PHASE_SENTINEL else key
        out.append((display_key, verb, note))
    return out


def _scan_latest_and_prev_events(lines: Sequence[str], cfg: ClassifyConfig) -> tuple[str, str, bool]:
    """Return (previous_event, latest_event_or_fallback, found_recognized_event)."""
    prev = ""
    last = ""
    fallback = ""
    for line in lines:
        if not line.strip():
            continue
        fallback = line
        if status_line_is_event(line, cfg):
            prev = last
            last = line
    return prev, (last or fallback), bool(last)


def _declared_wait_from_lines(lines: Sequence[str], cfg: ClassifyConfig) -> tuple[Optional[str], bool]:
    """Walk backwards from newest event to resolve active declared wait line.

    Returns `(declared_line_or_none, resolved_without_widening)`.
    """
    resolved_keys: set[str] = set()
    for line in reversed(lines):
        if not line.strip() or not status_line_is_event(line, cfg):
            continue
        verb = status_line_verb(line)
        if verb == cfg.resolve_verb:
            key = status_decision_key(line, KEYLESS_PHASE_SENTINEL) or ""
            resolved_keys.add(key)
            continue
        if verb == cfg.paused_verb:
            key = status_decision_key(line, KEYLESS_PHASE_SENTINEL) or ""
            if key in resolved_keys:
                return None, True
            return line, True
        if verb == cfg.held_verb:
            return (line, True) if not resolved_keys else (None, True)
        return None, True
    return None, False


def _line_is_unread_surface(line: str, cfg: ClassifyConfig) -> bool:
    """Informational/unread status line predicate matching status_line_is_unread_surface."""
    if not line.strip():
        return False
    verb = status_line_verb(line)
    if verb == "note":
        return True
    if verb in (cfg.resolve_verb, cfg.held_verb):
        key = status_decision_key(line, "default", is_c_locale=cfg.is_c_locale)
        if not key:
            return False
        if not any(key.startswith(p) for p in cfg.reserved_prefixes):
            return False
        note = status_line_note(line, is_c_locale=cfg.is_c_locale)
        return _reserved_transition_allowed(key, note, cfg.reserved_prefixes)
    return False


def span_first_actionable(
    lines: Sequence[str],
    cfg: ClassifyConfig,
    seed_open: Optional[dict[str, DecisionState]] = None,
    *,
    kind: str = "unknown",
) -> tuple[bool, Optional[str], bool]:
    """Classify newly appended span lines into (has_actionable, events_joined, has_needs_decision)."""
    del seed_open
    origin_indices: Optional[dict[str, int]] = None
    events: list[str] = []
    has_needs_decision = False
    for idx, line in enumerate(lines):
        if not line.strip():
            continue
        if status_is_captain_held(line, cfg):
            has_needs_decision = True
            continue
        if not status_is_captain_relevant(line, cfg):
            continue
        verb = status_line_verb(line)
        if verb in ("needs-decision", "blocked"):
            key = status_decision_key(line, "default", is_c_locale=cfg.is_c_locale)
            if key is None:
                events.append(line)
                if verb == "needs-decision":
                    has_needs_decision = True
                continue
            note = status_line_note(line, is_c_locale=cfg.is_c_locale)
            if not _reserved_transition_allowed(key, note, cfg.reserved_prefixes):
                events.append(f"reconciliation-required: {line}")
                if verb == "needs-decision":
                    has_needs_decision = True
                continue
            if origin_indices is None:
                origin_indices = {}
                fold_decision_lines(lines, cfg, kind=kind, origin_indices=origin_indices)
            if origin_indices.get(key) != idx:
                continue
            events.append(line)
            if verb == "needs-decision" or (verb == "blocked" and _is_pending_reply_escalation(key, note)):
                has_needs_decision = True
            continue
        events.append(line)
    if events:
        return True, " ; ".join(events), has_needs_decision
    return False, None, has_needs_decision


def _span_is_decision_owned(
    open_all: dict[str, DecisionState],
    presented_lines: Sequence[str],
    span_lines: Sequence[str],
    cfg: ClassifyConfig,
    *,
    kind: str = "unknown",
) -> bool:
    """True when the presented span opens, closes, holds, or touches a decision key."""
    before, _ = fold_decision_lines(presented_lines, cfg, kind=kind)
    for line in span_lines:
        verb = status_line_verb(line)
        if verb in ("needs-decision", "blocked", cfg.held_verb):
            return True
        resolved_key: Optional[str] = status_decision_key(line, "default", is_c_locale=cfg.is_c_locale) if verb == cfg.resolve_verb else None
        was_open = resolved_key is not None and resolved_key in before
        before, _ = fold_decision_lines([line], cfg, before, kind=kind)
        if resolved_key is not None and was_open and resolved_key not in before:
            return True
        unstamped = status_line_unstamped(line)
        declared, _ = _declared_decision_key_from_unstamped(unstamped, is_c_locale=cfg.is_c_locale)
        if declared is not None and declared in open_all:
            return True
    return False


# ---------------------------------------------------------------------------
# Bounded O_NOFOLLOW file stat, identity, and span reads
# ---------------------------------------------------------------------------


def _run_reader_seam(env_var: str, args: list[str]) -> Optional[str]:
    reader = os.environ.get(env_var, "").strip()
    if not reader:
        return None
    if "/" not in reader and not os.path.exists(reader):
        return None
    res = subprocess.run([reader, *args], capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise StoreError(f"{env_var} failed ({res.returncode}): {res.stderr.strip()}", exit_code=res.returncode)
    return res.stdout


def _record_open_decisions_probe(status_path: str, chunk_bytes: int) -> None:
    """Append byte count to FM_OPEN_DECISIONS_READ_PROBE when enabled by tests."""
    probe_path = os.environ.get("FM_OPEN_DECISIONS_READ_PROBE", "")
    if not probe_path:
        return
    try:
        with open(probe_path, "a", encoding="utf-8") as fh:
            fh.write(f"{status_path}\t{chunk_bytes}\n")
    except OSError:
        pass


def _read_legacy_wake_rows_ro(state_dir: str) -> list[dict[str, Any]]:
    """Read legacy .wake-queue read-only with O_NOFOLLOW when supervision.sqlite is absent."""
    q_path = os.path.join(state_dir, ".wake-queue")
    try:
        st = os.lstat(q_path)
    except FileNotFoundError:
        return []
    except OSError as exc:
        raise StoreError(f"cannot stat {q_path}: {exc}") from exc
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise UnsafePathError(f"unsafe legacy wake queue: {q_path}")
    if st.st_size == 0:
        return []
    o_nofollow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(q_path, os.O_RDONLY | o_nofollow)
    except OSError as exc:
        raise StoreError(f"cannot open {q_path}: {exc}") from exc
    rows: list[dict[str, Any]] = []
    try:
        with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                s = ln.rstrip("\r\n")
                if not s:
                    continue
                f = s.split("\t")
                if (
                    len(f) != 5
                    or not f[0].isdigit()
                    or not f[1].isdigit()
                    or f[2] not in WAKE_KINDS
                    or not f[3]
                    or not f[4]
                ):
                    raise StoreError(f"malformed legacy wake row in {q_path}")
                rows.append(
                    {
                        "epoch": int(f[0]),
                        "seq": int(f[1]),
                        "kind": f[2],
                        "wake_key": f[3],
                        "payload": f[4],
                    }
                )
    except OSError as exc:
        raise StoreError(f"cannot read {q_path}: {exc}") from exc
    return rows


def _is_usable_wake_row(row: Mapping[str, Any]) -> bool:
    """Return True iff row satisfies the 5-field wake_queue structural contract."""
    seq_v = row.get("seq")
    ep_v = row.get("epoch")
    kind_v = row.get("kind")
    key_v = row.get("wake_key")
    pay_v = row.get("payload")
    if (
        not isinstance(seq_v, int)
        or isinstance(seq_v, bool)
        or seq_v <= 0
        or not isinstance(ep_v, int)
        or isinstance(ep_v, bool)
        or ep_v < 0
        or not isinstance(kind_v, str)
        or kind_v not in WAKE_KINDS
        or not isinstance(key_v, str)
        or not key_v
        or "\t" in key_v
        or "\n" in key_v
        or "\r" in key_v
        or not isinstance(pay_v, str)
        or not pay_v
        or "\t" in pay_v
        or "\n" in pay_v
        or "\r" in pay_v
    ):
        return False
    return True


def _lstat_regular_or_missing(path: str) -> Optional[os.stat_result]:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise UnsafePathError(f"cannot stat {path}: {exc}") from exc
    if stat.S_ISLNK(st.st_mode):
        raise UnsafePathError(f"symbolic link is not allowed: {path}")
    if not stat.S_ISREG(st.st_mode):
        raise UnsafePathError(f"non-regular path is not allowed: {path}")
    return st


_DARWIN_STAT_FMT = "%d:%i|%B|%FB|%z|%m|%HT:%p"
_LINUX_STAT_FMT = "%d:%i|%W|%w|%s|%Y|%F:%f"


def _parse_stat_facts_row(facts: str) -> Optional[tuple[str, int, int, str]]:
    parts = facts.split("|", 5)
    if len(parts) != 6:
        return None
    dev_ino, epoch, birth, size_s, mtime_s, path_state = parts
    if not dev_ino or not size_s.lstrip("-").isdigit() or not mtime_s.lstrip("-").isdigit():
        return None
    if not epoch or epoch in ("0", "-") or not birth or birth == "-":
        ident = f"weak:{dev_ino}"
    else:
        ident = f"strong:{dev_ino}:{birth}"
    return ident, int(size_s), int(mtime_s), path_state


def _os_stat_facts_single(path: str) -> Optional[tuple[str, int, int, str]]:
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    if sys.platform == "darwin":
        cmd = ["/usr/bin/stat", "-f", _DARWIN_STAT_FMT, path]
    else:
        cmd = ["stat", "-c", _LINUX_STAT_FMT, path]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)
    if res.returncode != 0:
        return None
    return _parse_stat_facts_row(res.stdout.rstrip("\r\n"))


def _os_stat_facts_batch(paths: Sequence[str]) -> dict[str, tuple[str, int, int, str]]:
    clean = [p for p in paths if p and "\t" not in p and "\n" not in p]
    if not clean:
        return {}
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    if sys.platform == "darwin":
        cmd = ["/usr/bin/stat", "-f", f"%N\t{_DARWIN_STAT_FMT}", *clean]
    else:
        cmd = ["stat", "-c", f"%n\t{_LINUX_STAT_FMT}", *clean]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)
    out: dict[str, tuple[str, int, int, str]] = {}
    for line in res.stdout.splitlines():
        if "\t" not in line:
            continue
        p, row = line.split("\t", 1)
        parsed = _parse_stat_facts_row(row)
        if parsed is not None:
            out[p] = parsed
    return out


_LINUX_STATX_FN: Any = None
_LINUX_STATX_LOADED = False
_AT_FDCWD = -100
_AT_SYMLINK_NOFOLLOW = 0x100
_STATX_BTIME = 0x00000800
_STRONG_BIRTH_FLOAT_RE = re.compile(r"^(\d+)\.(\d+)$")
_STRONG_BIRTH_ISO_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.(\d+))?(?:\s*(Z|[+-]\d{2}:?\d{2}))?$"
)


def _linux_statx_birthtime(path: str) -> Optional[tuple[int, int]]:
    """Return (tv_sec, tv_nsec) from Linux statx(2) in-process, (0, 0) if unsupported, or None on error."""
    global _LINUX_STATX_FN, _LINUX_STATX_LOADED
    if not sys.platform.startswith("linux"):
        return None
    if not _LINUX_STATX_LOADED:
        _LINUX_STATX_LOADED = True
        try:
            libc = ctypes.CDLL(None)
            fn = libc.statx
            fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_uint, ctypes.c_void_p]
            fn.restype = ctypes.c_int
            _LINUX_STATX_FN = fn
        except (OSError, AttributeError):
            _LINUX_STATX_FN = None
    if _LINUX_STATX_FN is None:
        return None
    buf = ctypes.create_string_buffer(256)
    try:
        rc = _LINUX_STATX_FN(_AT_FDCWD, os.fsencode(path), _AT_SYMLINK_NOFOLLOW, _STATX_BTIME, buf)
    except OSError:
        return None
    if rc != 0:
        return None
    stx_mask = struct.unpack_from("=I", buf, 0)[0]
    tv_sec, tv_nsec = struct.unpack_from("=qI", buf, 80)
    if (stx_mask & _STATX_BTIME) and tv_sec > 0:
        return int(tv_sec), int(tv_nsec)
    return 0, 0


def _parse_strong_birth(birth: str) -> Optional[tuple[int, Optional[int]]]:
    """Parse a strong identity birth string into (epoch_sec, optional_nsec)."""
    if not birth:
        return None
    if birth.isdigit():
        return int(birth), None
    m_flt = _STRONG_BIRTH_FLOAT_RE.match(birth)
    if m_flt:
        return int(m_flt.group(1)), int(m_flt.group(2).ljust(9, "0")[:9])
    m_iso = _STRONG_BIRTH_ISO_RE.match(birth)
    if m_iso:
        date_s, time_s, frac_s, tz_s = m_iso.groups()
        if tz_s == "Z":
            tz_norm = "+00:00"
        elif tz_s and ":" not in tz_s:
            tz_norm = f"{tz_s[:3]}:{tz_s[3:]}"
        else:
            tz_norm = tz_s or ""
        try:
            dt_obj = datetime.datetime.fromisoformat(f"{date_s}T{time_s}{tz_norm}")
        except ValueError:
            return None
        nsec = int(frac_s.ljust(9, "0")[:9]) if frac_s is not None else None
        return int(dt_obj.timestamp()), nsec
    return None


def _birth_matches_in_process(birth: str, st: os.stat_result, *, path: Optional[str] = None) -> bool:
    """Compare a strong identity's birth token against in-process stat/statx metadata."""
    parsed = _parse_strong_birth(birth)
    if parsed is None:
        return False
    p_sec, p_nsec = parsed
    if hasattr(st, "st_birthtime"):
        btime = getattr(st, "st_birthtime", None)
        if btime is None or float(btime) <= 0.0:
            return False
        if p_nsec is None:
            return int(btime) == p_sec
        return abs((p_sec + p_nsec * 1e-9) - float(btime)) <= 1e-6
    if sys.platform.startswith("linux") and path is not None:
        bpair = _linux_statx_birthtime(path)
        if bpair is None:
            return False
        tv_sec, tv_nsec = bpair
        if tv_sec <= 0:
            return False
        if p_nsec is None:
            return tv_sec == p_sec
        return tv_sec == p_sec and tv_nsec == p_nsec
    return False


def _ident_matches_stat(
    ident: str,
    st: os.stat_result,
    *,
    path: Optional[str] = None,
    allow_device_shift: bool = False,
) -> bool:
    if ident.startswith("weak:"):
        return ident == f"weak:{st.st_dev}:{st.st_ino}"
    if ident.startswith("strong:"):
        parts = ident.split(":", 3)
        if len(parts) != 4 or not parts[1].isdigit() or not parts[2].isdigit() or not parts[3]:
            return False
        if int(parts[2]) != st.st_ino:
            return False
        if not allow_device_shift and int(parts[1]) != st.st_dev:
            return False
        return _birth_matches_in_process(parts[3], st, path=path)
    return False


def _identity_reader_active() -> bool:
    reader = os.environ.get("FM_STATUS_IDENTITY_READER", "").strip()
    return bool(reader) and ("/" in reader or os.path.exists(reader))


def _open_status_pin(path: str) -> Optional[tuple[Optional[int], os.stat_result]]:
    """Pin a regular status file via O_RDONLY|O_NOFOLLOW|O_NONBLOCK so its inode cannot be reused."""
    st_l = _lstat_regular_or_missing(path)
    if st_l is None:
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return None
    except OSError as exc:
        if exc.errno in (errno.EACCES, errno.EPERM):
            return None, st_l
        raise UnsafePathError(f"cannot open {path}: {exc}") from exc
    try:
        st_f = os.fstat(fd)
    except OSError as exc:
        os.close(fd)
        raise UnsafePathError(f"cannot stat {path}: {exc}") from exc
    if not stat.S_ISREG(st_f.st_mode):
        os.close(fd)
        raise UnsafePathError(f"non-regular path is not allowed: {path}")
    return fd, st_f


def _reader_identity_unchanged(path: str, ident: str) -> bool:
    """When FM_STATUS_IDENTITY_READER is configured, re-verify identity outside any SQLite lock."""
    if not _identity_reader_active():
        return True
    try:
        seam_ident = _run_reader_seam("FM_STATUS_IDENTITY_READER", [path])
    except StoreError:
        return False
    if seam_ident is None:
        return True
    current = seam_ident.strip()
    return current == ident or device_shifted(ident, current)


def file_identity_and_size(
    path: str,
    *,
    _cached: Optional[tuple[str, int, int, str]] = None,
) -> tuple[str, int, int]:
    """Return (file_ident, size_bytes, mtime_int) matching bin/fm-status-cap-lib.sh."""
    seam_ident = _run_reader_seam("FM_STATUS_IDENTITY_READER", [path])
    seam_size = _run_reader_seam("FM_STATUS_SIZE_READER", [path])
    st = _lstat_regular_or_missing(path)
    if st is None:
        raise StoreError(f"status path does not exist: {path}")
    facts: Optional[tuple[str, int, int, str]] = None
    if _cached is not None and _ident_matches_stat(_cached[0], st, path=path) and _cached[1] == int(st.st_size):
        facts = _cached
    if seam_ident is not None:
        ident = seam_ident.strip()
    else:
        if facts is None:
            facts = _os_stat_facts_single(path)
        if facts is not None:
            ident = facts[0]
        else:
            btime = getattr(st, "st_birthtime", 0)
            ident = f"strong:{st.st_dev}:{st.st_ino}:{int(btime)}" if btime else f"weak:{st.st_dev}:{st.st_ino}"
    if seam_size is not None:
        sz_s = seam_size.strip()
        if not sz_s.isdigit():
            raise StoreError(f"invalid size from reader for {path}")
        size = int(sz_s)
    elif facts is not None:
        size = facts[1]
    else:
        size = int(st.st_size)
    return ident, size, int(st.st_mtime)


def _status_file_is(
    path: str,
    ident: str,
    *,
    pinned_fd: Optional[int] = None,
    pinned_st: Optional[os.stat_result] = None,
) -> bool:
    """True while path is still the scanned file; runs strictly in-process without external readers."""
    try:
        cur_st = _lstat_regular_or_missing(path)
    except StoreError:
        return False
    if cur_st is None:
        return False
    reader_active = _identity_reader_active()
    if pinned_fd is not None and pinned_st is not None:
        try:
            fd_st = os.fstat(pinned_fd)
        except OSError:
            return False
        if fd_st.st_nlink <= 0:
            return False
        if cur_st.st_dev != pinned_st.st_dev or cur_st.st_ino != pinned_st.st_ino:
            return False
        if hasattr(cur_st, "st_birthtime") and hasattr(pinned_st, "st_birthtime"):
            if getattr(cur_st, "st_birthtime", 0) != getattr(pinned_st, "st_birthtime", 0):
                return False
        if not reader_active:
            return _ident_matches_stat(ident, cur_st, path=path, allow_device_shift=True)
        return True
    if reader_active:
        if pinned_st is None:
            return False
        if cur_st.st_dev != pinned_st.st_dev or cur_st.st_ino != pinned_st.st_ino:
            return False
        if hasattr(cur_st, "st_birthtime") and hasattr(pinned_st, "st_birthtime"):
            if getattr(cur_st, "st_birthtime", 0) != getattr(pinned_st, "st_birthtime", 0):
                return False
        return True
    return _ident_matches_stat(ident, cur_st, path=path, allow_device_shift=True)


def device_shifted(recorded: str, current: str) -> bool:
    """True when two strong identities share inode and birth and differ only in device number."""
    rec = recorded.split(":", 3)
    cur = current.split(":", 3)
    if len(rec) != 4 or len(cur) != 4 or rec[0] != "strong" or cur[0] != "strong":
        return False
    return (
        rec[1].isdigit()
        and cur[1].isdigit()
        and rec[1] != cur[1]
        and bool(rec[2])
        and bool(rec[3])
        and rec[2:] == cur[2:]
    )


def read_status_span_bytes(
    path: str,
    start: int,
    length: int,
    max_lines: int,
    cfg: ClassifyConfig,
    *,
    allow_seam: bool = True,
) -> bytes:
    """Read an exact bounded byte span [start, start + length) with O_NOFOLLOW."""
    if length < 0 or start < 0:
        raise StoreError(f"negative span for {path}: start={start} length={length}")
    if length > cfg.read_limit_bytes:
        raise ReadLimitError(
            path,
            f"{os.path.basename(path)} is past the read limits ({length} > {cfg.read_limit_bytes} bytes)",
        )
    seam = os.environ.get("FM_STATUS_SPAN_READER", "").strip() if allow_seam else ""
    if seam and ("/" in seam or os.path.exists(seam)):
        res = subprocess.run(
            [seam, path, str(start), str(length), str(max_lines)],
            capture_output=True,
            check=False,
        )
        if res.returncode != 0:
            if res.returncode == 2:
                raise ReadLimitError(
                    path,
                    res.stderr.decode("utf-8", errors="surrogateescape").strip()
                    or f"{os.path.basename(path)} is past the read limits",
                )
            raise StoreError(
                res.stderr.decode("utf-8", errors="surrogateescape").strip() or f"span read failed for {path}",
                exit_code=res.returncode,
            )
        return res.stdout

    o_nofollow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, os.O_RDONLY | o_nofollow)
    except OSError as exc:
        raise SpanOpenError(f"cannot open {path}: {exc}") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise UnsafePathError(f"non-regular file: {path}")
        if length == 0:
            if start > st.st_size:
                raise StoreError(f"short status span on {path}")
            return b""
        if start + length > st.st_size:
            raise StoreError(f"short status span on {path}")
        if st.st_size > cfg.read_limit_bytes and length > cfg.read_limit_bytes:
            raise ReadLimitError(
                path,
                f"{os.path.basename(path)} is past the read limits ({length} > {cfg.read_limit_bytes} bytes)",
            )
        os.lseek(fd, start, os.SEEK_SET)
        chunks: list[bytes] = []
        remaining = length
        while remaining > 0:
            chunk = os.read(fd, min(remaining, 65536))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        if len(data) != length:
            raise StoreError(f"short status span on {path}: got {len(data)} expected {length}")
        if max_lines > 0:
            line_count = data.count(b"\n")
            if line_count > max_lines:
                raise ReadLimitError(
                    path,
                    f"{os.path.basename(path)} is past the read limits ({line_count} > {max_lines} lines)",
                )
        return data
    finally:
        os.close(fd)


def read_status_whole_bytes(path: str, cfg: ClassifyConfig) -> tuple[bytes, str, int]:
    """Open with O_NOFOLLOW, verify size <= read_limit_bytes, and return (bytes, ident, mtime)."""
    seam_id = os.environ.get("FM_STATUS_IDENTITY_READER", "").strip()
    seam_sz = os.environ.get("FM_STATUS_SIZE_READER", "").strip()
    if seam_id or seam_sz:
        ident, size, mtime = file_identity_and_size(path)
        if size > cfg.read_limit_bytes:
            raise ReadLimitError(
                path,
                f"{os.path.basename(path)} is past the read limits ({size} > {cfg.read_limit_bytes} bytes)",
            )
        # Whole-file reads follow fm_status_cat: never invoke FM_STATUS_SPAN_READER here.
        data = read_status_span_bytes(path, 0, size, 0, cfg, allow_seam=False)
        return data, ident, mtime

    o_nofollow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, os.O_RDONLY | o_nofollow)
    except OSError as exc:
        raise SpanOpenError(f"cannot open {path}: {exc}") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise UnsafePathError(f"non-regular file: {path}")
        if st.st_size > cfg.read_limit_bytes:
            raise ReadLimitError(
                path,
                f"{os.path.basename(path)} is past the read limits ({st.st_size} > {cfg.read_limit_bytes} bytes)",
            )
        facts = _os_stat_facts_single(path)
        if facts is not None and _ident_matches_stat(facts[0], st, path=path):
            ident = facts[0]
        else:
            btime = getattr(st, "st_birthtime", 0)
            ident = f"strong:{st.st_dev}:{st.st_ino}:{int(btime)}" if btime else f"weak:{st.st_dev}:{st.st_ino}"
        chunks: list[bytes] = []
        remaining = st.st_size
        while remaining > 0:
            chunk = os.read(fd, min(remaining, 65536))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        data = b"".join(chunks)
        return data, ident, int(st.st_mtime)
    finally:
        os.close(fd)


def read_status_tail_lines(path: str, max_lines: int, cfg: ClassifyConfig) -> list[str]:
    """Read bounded tail lines within cfg.window_bytes (or whole file if smaller)."""
    _ident, size, _mtime = file_identity_and_size(path)
    if size == 0:
        return []
    win = min(size, cfg.window_bytes)
    start = size - win
    if start > 0:
        raw = read_status_span_bytes(path, start - 1, win + 1, 0, cfg, allow_seam=False)
        nl = raw.find(b"\n")
        data = raw[nl + 1 :] if nl >= 0 else b""
    else:
        data = read_status_span_bytes(path, 0, win, 0, cfg, allow_seam=False)
    lines = data.decode("utf-8", errors="surrogateescape").splitlines()
    if max_lines > 0 and len(lines) > max_lines:
        lines = lines[-max_lines:]
    return lines


def compute_observed_signature(
    path: str,
    size_override: Optional[int] = None,
    ident_override: str = "",
    *,
    _cached: Optional[tuple[str, int, int, str]] = None,
) -> str:
    """Compute canonical `r1:<hex>` status-path observation signature."""
    size_str = str(size_override) if size_override is not None else "size-error"
    ident_str = ident_override or "identity-error"
    path_state = "stat-error"
    link_target = "-"
    try:
        st_l = os.lstat(path)
    except FileNotFoundError:
        kind = "absent"
        access = "unreadable"
    except OSError:
        kind = "unreadable"
        access = "unreadable"
    else:
        if stat.S_ISLNK(st_l.st_mode):
            kind = "symlink"
            try:
                link_target = os.readlink(path)
            except OSError:
                link_target = "readlink-error"
            access = "readable" if os.access(path, os.R_OK) else "unreadable"
        elif not stat.S_ISREG(st_l.st_mode):
            kind = "nonregular"
            access = "readable" if os.access(path, os.R_OK) else "unreadable"
        else:
            access = "readable" if os.access(path, os.R_OK) else "unreadable"
            kind = "readable" if access == "readable" else "unreadable"

        seam_ident = _run_reader_seam("FM_STATUS_IDENTITY_READER", [path]) if not ident_override else None
        seam_size = _run_reader_seam("FM_STATUS_SIZE_READER", [path]) if size_override is None else None
        facts: Optional[tuple[str, int, int, str]] = None
        if _cached is not None and _ident_matches_stat(_cached[0], st_l, path=path) and _cached[1] == int(st_l.st_size):
            facts = _cached
        if facts is None:
            facts = _os_stat_facts_single(path)
        if facts is not None:
            path_state = facts[3]
            if not ident_override:
                ident_str = seam_ident.strip() if seam_ident is not None else facts[0]
            if size_override is None:
                if seam_size is not None:
                    sz_s = "".join(seam_size.split())
                    size_str = sz_s if sz_s.isdigit() else "size-error"
                else:
                    size_str = str(facts[1])
        else:
            if not ident_override and seam_ident is not None:
                ident_str = seam_ident.strip()
            if size_override is None and seam_size is not None:
                sz_s = "".join(seam_size.split())
                if sz_s.isdigit():
                    size_str = sz_s
    payload = b"\x00".join(
        p.encode("utf-8", errors="surrogateescape")
        for p in (size_str, ident_str, path_state, link_target, access, kind)
    )
    return "r1:" + payload.hex()


def _signature_differs_only_by_device(old_sig: str, new_sig: str) -> bool:
    """True when old_sig and new_sig are both valid r1: signatures whose only difference is strong dev."""
    if not old_sig.startswith("r1:") or not new_sig.startswith("r1:"):
        return False
    if old_sig == new_sig:
        return False
    try:
        old_parts = bytes.fromhex(old_sig[3:]).split(b"\x00")
        new_parts = bytes.fromhex(new_sig[3:]).split(b"\x00")
    except ValueError:
        return False
    if len(old_parts) != 6 or len(new_parts) != 6:
        return False
    if old_parts[0] != new_parts[0] or old_parts[2:] != new_parts[2:]:
        return False
    try:
        old_ident = old_parts[1].decode("utf-8", errors="surrogateescape")
        new_ident = new_parts[1].decode("utf-8", errors="surrogateescape")
    except Exception:
        return False
    return device_shifted(old_ident, new_ident)


def compute_nonstatus_sig(path: str) -> Optional[str]:
    """Return the `<size>:<mtime>` signature bin/fm-wake-lib.sh computes for markers such as .turn-ended."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    if sys.platform == "darwin":
        secs, nanos = divmod(st.st_mtime_ns, 1_000_000_000)
        return f"{st.st_size}:{secs}.{nanos:09d}"
    return f"{st.st_size}:{int(st.st_mtime)}"


# ---------------------------------------------------------------------------
# Schema DDL & Legacy Dotfile One-Time Migration
# ---------------------------------------------------------------------------

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS wake_queue (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  epoch INTEGER NOT NULL,
  kind TEXT NOT NULL,
  wake_key TEXT NOT NULL,
  payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_wake_queue_kind_key ON wake_queue(kind, wake_key);

CREATE TABLE IF NOT EXISTS recovery_episode (
  id INTEGER PRIMARY KEY CHECK(id=1),
  status TEXT NOT NULL,
  phase TEXT NOT NULL,
  generation TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS actor_state (
  id INTEGER PRIMARY KEY CHECK(id=1),
  branch_pid INTEGER,
  branch_pid_identity TEXT,
  branch_generation TEXT,
  main_hold_token TEXT
);

CREATE TABLE IF NOT EXISTS actor_claims (
  seq INTEGER PRIMARY KEY REFERENCES wake_queue(seq) ON DELETE CASCADE,
  actor TEXT NOT NULL,
  claimed_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_actor_claims_actor ON actor_claims(actor);

CREATE TABLE IF NOT EXISTS ack_batches (
  batch_id TEXT PRIMARY KEY,
  actor TEXT NOT NULL,
  owner_pid INTEGER NOT NULL,
  owner_identity TEXT NOT NULL,
  cutoff_seq INTEGER NOT NULL,
  presented_max INTEGER NOT NULL,
  seqs_json TEXT NOT NULL,
  added_main_seqs_json TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS status_cursors (
  task_id TEXT PRIMARY KEY,
  file_ident TEXT NOT NULL,
  presentation_offset INTEGER NOT NULL,
  backstop_offset INTEGER NOT NULL,
  fold_version TEXT NOT NULL,
  fold_offset INTEGER NOT NULL,
  open_decisions_json TEXT NOT NULL,
  wait_identity_json TEXT,
  watcher_seen_offset INTEGER NOT NULL,
  watcher_reported_sig TEXT NOT NULL,
  hb_surfaced_offset INTEGER NOT NULL,
  hb_reported_sig TEXT NOT NULL,
  daemon_seen_offset INTEGER NOT NULL,
  daemon_reported_sig TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS status_home_appends (
  task_id TEXT NOT NULL,
  file_ident TEXT NOT NULL,
  start_byte INTEGER NOT NULL,
  end_byte INTEGER NOT NULL,
  PRIMARY KEY(task_id, start_byte)
);

CREATE TABLE IF NOT EXISTS window_timers (
  window_key TEXT PRIMARY KEY,
  task_id TEXT NOT NULL,
  pane_hash TEXT NOT NULL,
  same_hash_count INTEGER NOT NULL,
  stale_marker TEXT NOT NULL,
  stale_since INTEGER,
  wedge_escalations INTEGER NOT NULL,
  churn_since INTEGER,
  writing_since INTEGER,
  writing_resurfaced_at INTEGER,
  waiting_resurfaced_scope TEXT,
  waiting_resurfaced_at INTEGER,
  dead_reported TEXT,
  paused_flag INTEGER NOT NULL,
  paused_rechecked_at INTEGER,
  paused_resurfaced_scope TEXT,
  paused_resurfaced_at INTEGER
);

CREATE TABLE IF NOT EXISTS secondmate_stall_monitors (
  task_id TEXT PRIMARY KEY,
  progress_at INTEGER,
  progress_row_key TEXT,
  rung_row_key TEXT,
  stalled_row_key TEXT,
  acked_receipts_json TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS supervision_kv (
  key TEXT PRIMARY KEY,
  value_text TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS away_daemon_timers (
  task_key TEXT PRIMARY KEY,
  stale_since INTEGER,
  paused_since INTEGER,
  pause_until_due INTEGER
);

CREATE TABLE IF NOT EXISTS away_escalations (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  item TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  acked_unknown INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS away_note_seen (
  note_id TEXT PRIMARY KEY
);

CREATE TABLE IF NOT EXISTS away_overdue_forwarded (
  loop_id TEXT PRIMARY KEY,
  identity TEXT NOT NULL,
  seen_at INTEGER NOT NULL
);
"""


def _read_regular_text(path: str) -> Optional[str]:
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        return None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return None


LEGACY_FLAG_FILE_TO_KV: dict[str, str] = {
    ".claude-autoarm-failure-notified": "claude_autoarm_failure_notified",
    ".claude-autoarm-failure-alarmed": "claude_autoarm_failure_alarmed",
    ".subsuper-inject-wedged": "subsuper_inject_wedged",
}

LEGACY_SCALAR_FILE_TO_KV: dict[str, str] = {
    ".reboot-recovery-tick": "reboot_recovery_tick",
    ".last-check": "last_check",
    ".last-heartbeat": "last_heartbeat",
    ".heartbeat-streak": "heartbeat_streak",
    ".idle-reap-next": "idle_reap_next",
    ".typesafe-health-next": "typesafe_health_next",
    ".memory-health-next": "memory_health_next",
    ".lavish-auto-retire-next": "lavish_auto_retire_next",
    ".github-accounting-start-failed": "github_accounting_start_failed",
    ".open-loops-started": "open_loops_started",
    ".open-loops-surfaced": "open_loops_surfaced",
    ".open-loops-resurfaced": "open_loops_resurfaced",
    ".open-loops-stale-surfaced": "open_loops_stale_surfaced",
    ".prelude-deferred": "prelude_deferred",
    ".prelude-progress": "prelude_progress",
    ".watch-late-signals": "watch_late_signals",
    ".check-sweep-resume": "check_sweep_resume",
    ".guard-watcher-stale-banner": "guard_watcher_stale_banner",
    ".secondmate-liveness-tick": "secondmate_liveness_tick",
    ".subsuper-last-scan": "subsuper_last_scan",
    ".subsuper-last-housekeep": "subsuper_last_housekeep",
    ".watchdog-episode": "watchdog_episode",
    ".seen-memory-health": "seen_memory_health",
    ".subsuper-unknown-acked": "subsuper_unknown_acked",
}

LEGACY_KV_KEY_TO_FILE: dict[str, str] = {
    **{v: k for k, v in LEGACY_FLAG_FILE_TO_KV.items()},
    **{v: k for k, v in LEGACY_SCALAR_FILE_TO_KV.items()},
}


def _parse_autoarm_epoch_txt(auto_txt: str, default_ts: int) -> dict[str, Any]:
    lines_a = auto_txt.splitlines()
    kv_a: dict[str, str] = {}
    if lines_a:
        for tok in lines_a[0].split():
            if "=" in tok:
                k, v = tok.split("=", 1)
                kv_a[k] = v
    return {
        "epoch": int(kv_a["epoch"]) if kv_a.get("epoch", "").isdigit() else 0,
        "owner_pid": int(kv_a["owner_pid"]) if kv_a.get("owner_pid", "").isdigit() else 0,
        "outcome": kv_a.get("outcome", ""),
        "updated_at": int(kv_a["updated_at"]) if kv_a.get("updated_at", "").isdigit() else default_ts,
        "identity": lines_a[1] if len(lines_a) > 1 else "",
        "session_pid": kv_a.get("session_pid", ""),
        "recovery_generation": kv_a.get("recovery_generation", ""),
    }


def _parse_seen_marker(content: str) -> tuple[str, int, str]:
    """Parse legacy v2 presentation/seen marker `<reported_sig>\\t<offset>@<ident>`."""
    stripped = content.strip()
    parts = stripped.split("\t")
    if len(parts) in (2, 3) and parts[0] == "v2":
        sig = parts[1]
        if len(parts) == 3 and "@" in parts[2]:
            off_s, ident = parts[2].split("@", 1)
            if off_s.isdigit():
                return sig, int(off_s), ident
        return sig, 0, ""
    return "", 0, ""


def _read_legacy_text(path: str) -> Optional[str]:
    """Migration read: None when absent or not a regular file; StoreError when it exists but cannot be read."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise StoreError(f"cannot stat legacy state {path}: {exc}") from exc
    if not stat.S_ISREG(st.st_mode):
        return None
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError as exc:
        raise StoreError(f"cannot read legacy state {path}: {exc}") from exc


def _remove_legacy_paths(paths: Sequence[str]) -> None:
    for path in paths:
        try:
            st = os.lstat(path)
            if stat.S_ISDIR(st.st_mode):
                os.rmdir(path)
            else:
                os.unlink(path)
        except OSError:
            pass


LEGACY_WINDOW_TIMER_FILES: tuple[tuple[str, str, str], ...] = (
    (".stale-since-", "stale_since", "epoch"),
    (".stale-", "stale_marker", "text"),
    (".hash-", "pane_hash", "text"),
    (".count-", "same_hash_count", "int"),
    (".wedge-escalations-", "wedge_escalations", "int"),
    (".churn-since-", "churn_since", "epoch"),
    (".writing-since-", "writing_since", "epoch"),
    (".writing-resurfaced-", "writing_resurfaced", "at"),
    (".waiting-resurfaced-", "waiting_resurfaced", "scope_at"),
    (".dead-reported-", "dead_reported", "text"),
    (".paused-rechecked-", "paused_rechecked_at", "epoch"),
    (".paused-resurfaced-", "paused_resurfaced", "scope_at"),
    (".paused-", "paused_flag", "flag"),
)

LEGACY_AWAY_TIMER_FILES: tuple[tuple[str, int], ...] = (
    (".subsuper-stale-", 0),
    (".subsuper-paused-", 1),
    (".subsuper-pause-until-due-", 2),
)


def _import_legacy_dotfiles_once(
    conn: sqlite3.Connection,
    state_dir: str,
    now_ts: int,
    publish_recovery: Callable[[sqlite3.Connection], Any],
) -> list[str]:
    """Import live legacy dotfiles into SQLite; return the imported paths to remove after commit."""
    imported: list[str] = []
    try:
        entries = sorted(os.listdir(state_dir))
    except OSError as exc:
        raise StoreError(f"cannot list state directory {state_dir}: {exc}") from exc

    def _take(path: str) -> Optional[str]:
        txt = _read_legacy_text(path)
        if txt is not None:
            imported.append(path)
        return txt

    def _mtime(path: str) -> int:
        try:
            return int(os.lstat(path).st_mtime)
        except OSError:
            return now_ts

    def _kv_put(key: str, value: str, updated_at: int) -> None:
        conn.execute(
            "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
            (key, value, updated_at),
        )

    current_status_info: dict[str, tuple[str, int]] = {}
    for name in entries:
        if name.endswith(".status"):
            try:
                ident, size, _ = file_identity_and_size(os.path.join(state_dir, name))
                current_status_info[name[:-7]] = (ident, size)
            except StoreError:
                pass

    # 1. .wake-queue, .wake-queue.seq, .wake-spill.<seq>
    q_path = os.path.join(state_dir, ".wake-queue")
    max_seq = 0
    for row in _read_legacy_wake_rows_ro(state_dir):
        conn.execute(
            "INSERT OR REPLACE INTO wake_queue(seq, epoch, kind, wake_key, payload) VALUES(?, ?, ?, ?, ?)",
            (row["seq"], row["epoch"], row["kind"], row["wake_key"], row["payload"]),
        )
        max_seq = max(max_seq, int(row["seq"]))
    if os.path.lexists(q_path):
        imported.append(q_path)

    seq_text = _take(os.path.join(state_dir, ".wake-queue.seq"))
    if seq_text is not None and seq_text.strip().isdigit():
        max_seq = max(max_seq, int(seq_text.strip()))

    spilled = False
    spill_names = [n for n in entries if n.startswith(".wake-spill.") and n[len(".wake-spill.") :].isdigit()]
    for name in sorted(spill_names, key=lambda n: int(n[len(".wake-spill.") :])):
        full = os.path.join(state_dir, name)
        txt = _take(full)
        if txt is None:
            continue
        parts = txt.split("\n")
        if len(parts) < 3 or parts[0] not in WAKE_KINDS or not parts[1] or not parts[2]:
            raise StoreError(f"malformed legacy wake spill {full}")
        kind, wkey, payload = parts[0], parts[1], parts[2]
        if (
            kind == "check"
            and PROCEVENT_EVENT_KEY_RE.match(wkey)
            and conn.execute(
                "SELECT 1 FROM wake_queue WHERE kind = 'check' AND wake_key = ? LIMIT 1", (wkey,)
            ).fetchone()
            is not None
        ):
            continue
        max_seq += 1
        conn.execute(
            "INSERT INTO wake_queue(seq, epoch, kind, wake_key, payload) VALUES(?, ?, ?, ?, ?)",
            (max_seq, now_ts, kind, wkey, payload),
        )
        spilled = True

    if max_seq > 0:
        if conn.execute("UPDATE sqlite_sequence SET seq = ? WHERE name = 'wake_queue'", (max_seq,)).rowcount == 0:
            conn.execute("INSERT INTO sqlite_sequence(name, seq) VALUES('wake_queue', ?)", (max_seq,))

    # 2. .watcher-down -> recovery_episode
    wd_text = _take(os.path.join(state_dir, ".watcher-down"))
    if wd_text is not None:
        tok = wd_text.strip()
        parts = tok.split(":", 2)
        if len(parts) == 3 and parts[0] in ("pending", "announced", "acked") and parts[1] in ("downtime", "handling") and parts[2]:
            st_ep, ph_ep, gen_ep = parts[0], parts[1], parts[2]
        else:
            st_ep, ph_ep, gen_ep = "pending", "downtime", "legacy"
        conn.execute(
            "INSERT OR REPLACE INTO recovery_episode(id, status, phase, generation, updated_at) VALUES(1, ?, ?, ?, ?)",
            (st_ep, ph_ep, gen_ep, now_ts),
        )
    if spilled:
        publish_recovery(conn)

    # 3. .main-eligible-rows*, .branch-eligible-* -> actor_state + actor_claims
    main_hold_token = (_take(os.path.join(state_dir, ".main-eligible-rows.held")) or "").strip() or None

    branch_pid = None
    branch_id = None
    branch_gen = None
    bo_text = _take(os.path.join(state_dir, ".branch-eligible-owner"))
    if bo_text is not None:
        lines = bo_text.splitlines()
        if (
            len(lines) == 4
            and lines[0] == "fm-branch-eligible-owner-v1"
            and lines[1].isdigit()
            and int(lines[1]) > 1
            and lines[2]
            and SLUG_RE.match(lines[3])
        ):
            branch_pid = int(lines[1])
            branch_id = lines[2]
            branch_gen = lines[3]

    if main_hold_token is not None or branch_pid is not None:
        conn.execute(
            "INSERT OR REPLACE INTO actor_state(id, branch_pid, branch_pid_identity, branch_generation, main_hold_token) VALUES(1, ?, ?, ?, ?)",
            (branch_pid, branch_id, branch_gen, main_hold_token),
        )

    mr_text = _take(os.path.join(state_dir, ".main-eligible-rows"))
    if mr_text is not None:
        for line in mr_text.splitlines():
            s = line.strip()
            if s.isdigit():
                conn.execute(
                    "INSERT OR IGNORE INTO actor_claims(seq, actor, claimed_at) SELECT seq, 'main', ? FROM wake_queue WHERE seq = ?",
                    (now_ts, int(s)),
                )

    br_text = _take(os.path.join(state_dir, ".branch-eligible-rows"))
    if br_text is not None and branch_pid is not None:
        for line in br_text.splitlines():
            s = line.strip()
            if s.isdigit():
                conn.execute(
                    "INSERT OR REPLACE INTO actor_claims(seq, actor, claimed_at) SELECT seq, 'branch', ? FROM wake_queue WHERE seq = ?",
                    (now_ts, int(s)),
                )

    # 4. status cursors: each legacy marker keeps its own recorded identity
    pieces: dict[str, list[tuple[str, dict[str, Any]]]] = {}
    sigs: dict[str, dict[str, str]] = {}

    def _piece(task_id: str, ident: str, **fields: Any) -> None:
        pieces.setdefault(task_id, []).append((ident, fields))

    def _seen(task_id: str, content: str, offset_col: str, sig_col: str) -> None:
        sig, off, fid = _parse_seen_marker(content)
        if sig:
            sigs.setdefault(task_id, {})[sig_col] = sig
        _piece(task_id, fid, **{offset_col: off})

    pres_text = _take(os.path.join(state_dir, ".status-presentation-cursor"))
    if pres_text is not None:
        _kv_put("presentation_manifest_ready", "1", now_ts)
        for row in pres_text.splitlines():
            parts = row.split("\t")
            if len(parts) >= 3 and parts[0] and parts[2].isdigit():
                _piece(
                    parts[0],
                    parts[1],
                    presentation_offset=int(parts[2]),
                    backstop_offset=int(parts[3]) if len(parts) >= 4 and parts[3].isdigit() else 0,
                )

    for name in entries:
        full = os.path.join(state_dir, name)
        if name.startswith(".") and name.endswith(".open-decisions-cursor"):
            txt = _take(full)
            if txt is not None:
                lines = txt.split("\n")
                if (
                    len(lines) >= 3
                    and lines[0].startswith("version=")
                    and lines[0][8:]
                    and lines[1].startswith("offset=")
                    and lines[1][7:].isdigit()
                    and lines[2].startswith("ident=")
                    and lines[2][6:]
                ):
                    items: list[dict[str, Any]] = []
                    for ln in lines[3:]:
                        p = ln.split("\t", 2)
                        if len(p) == 3 and p[0]:
                            items.append({"key": p[0], "verb": p[1], "note": p[2], "opened": "", "opening": len(items)})
                    _piece(
                        name[1 : -len(".open-decisions-cursor")],
                        lines[2][6:],
                        fold_version=lines[0][8:],
                        fold_offset=int(lines[1][7:]),
                        open_decisions=items,
                    )
        elif name.startswith(".") and name.endswith(".home-appends"):
            tid = name[1 : -len(".home-appends")]
            txt = _take(full)
            if txt is not None:
                lines = txt.split("\n")
                cur_ident = current_status_info.get(tid, ("", 0))[0]
                rec_ident = lines[1][6:] if len(lines) >= 2 and lines[0] == "v1" and lines[1].startswith("ident=") else ""
                if rec_ident and cur_ident and (rec_ident == cur_ident or device_shifted(rec_ident, cur_ident)):
                    for ln in lines[2:]:
                        p = ln.split("\t")
                        if len(p) == 2 and p[0].isdigit() and p[1].isdigit() and int(p[0]) < int(p[1]):
                            conn.execute(
                                "INSERT OR REPLACE INTO status_home_appends(task_id, file_ident, start_byte, end_byte) VALUES(?, ?, ?, ?)",
                                (tid, cur_ident, int(p[0]), int(p[1])),
                            )
        elif name.startswith(".seen-") and name.endswith("_status"):
            flat = name[len(".seen-") : -len("_status")]
            tid = next((cand for cand in current_status_info if cand.replace(".", "_") == flat), flat)
            txt = _take(full)
            if txt is not None:
                _seen(tid, txt, "watcher_seen_offset", "watcher_reported_sig")
        elif name.startswith(".hb-surfaced-"):
            txt = _take(full)
            if txt is not None:
                _seen(name[len(".hb-surfaced-") :], txt, "hb_surfaced_offset", "hb_reported_sig")
        elif name.startswith(".subsuper-seen-status-"):
            txt = _take(full)
            if txt is not None:
                _seen(name[len(".subsuper-seen-status-") :], txt, "daemon_seen_offset", "daemon_reported_sig")
        elif name.startswith(".") and name.endswith(".wait-identity"):
            txt = _take(full)
            if txt is not None:
                parts = txt.rstrip("\r\n").split("\t")
                if len(parts) == 8 and all(p.isdigit() for p in parts[1:5]) and parts[7].isdigit():
                    w_end, w_open, w_len, w_sum, w_rsum = int(parts[1]), int(parts[2]), int(parts[3]), int(parts[4]), int(parts[7])
                    if w_rsum == _wait_identity_row_sum(parts[0], w_end, w_open, w_len, w_sum, parts[5], parts[6]):
                        _piece(
                            name[1 : -len(".wait-identity")],
                            parts[0],
                            wait_identity={
                                "fid": parts[0],
                                "end": w_end,
                                "opener": w_open,
                                "len": w_len,
                                "sum": w_sum,
                                "verb": parts[5],
                                "key": parts[6],
                                "row_sum": w_rsum,
                            },
                        )

    for tid in sorted(set(pieces) | set(sigs)):
        task_pieces = pieces.get(tid, [])
        if tid in current_status_info:
            chosen = current_status_info[tid][0]
        else:
            chosen = next((ident for ident, _ in task_pieces if ident), "")
        c: dict[str, Any] = {
            "presentation_offset": 0,
            "backstop_offset": 0,
            "fold_version": OPEN_DECISIONS_FOLD_VERSION,
            "fold_offset": 0,
            "open_decisions": [],
            "wait_identity": None,
            "watcher_seen_offset": 0,
            "watcher_reported_sig": "",
            "hb_surfaced_offset": 0,
            "hb_reported_sig": "",
            "daemon_seen_offset": 0,
            "daemon_reported_sig": "",
        }
        for ident, fields in task_pieces:
            if ident and chosen and (ident == chosen or device_shifted(ident, chosen)):
                c.update(fields)
        c.update(sigs.get(tid, {}))
        conn.execute(
            """
            INSERT OR REPLACE INTO status_cursors(
              task_id, file_ident, presentation_offset, backstop_offset,
              fold_version, fold_offset, open_decisions_json, wait_identity_json,
              watcher_seen_offset, watcher_reported_sig,
              hb_surfaced_offset, hb_reported_sig,
              daemon_seen_offset, daemon_reported_sig
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                tid,
                chosen,
                c["presentation_offset"],
                c["backstop_offset"],
                c["fold_version"],
                c["fold_offset"],
                json.dumps(c["open_decisions"]),
                json.dumps(c["wait_identity"]) if c["wait_identity"] is not None else None,
                c["watcher_seen_offset"],
                c["watcher_reported_sig"],
                c["hb_surfaced_offset"],
                c["hb_reported_sig"],
                c["daemon_seen_offset"],
                c["daemon_reported_sig"],
            ),
        )

    # 5. away daemon escalations, timers, notes, overdue receipts, autoarm, secondmate and window markers
    since_val = _take(os.path.join(state_dir, ".subsuper-escalations.since"))
    since_epoch = int(since_val.strip()) if since_val and since_val.strip().isdigit() else now_ts
    esc_text = _take(os.path.join(state_dir, ".subsuper-escalations"))
    if esc_text is not None:
        for line in esc_text.splitlines():
            if line.strip():
                conn.execute(
                    "INSERT INTO away_escalations(item, created_at, acked_unknown) VALUES(?, ?, 0)",
                    (line.strip(), since_epoch),
                )

    auto_txt = _take(os.path.join(state_dir, ".claude-autoarm-epoch"))
    if auto_txt is not None:
        rec_a = _parse_autoarm_epoch_txt(auto_txt, now_ts)
        _kv_put("claude_autoarm_epoch", json.dumps(rec_a), rec_a["updated_at"])

    for fname, kv_key in LEGACY_FLAG_FILE_TO_KV.items():
        ftxt = _take(os.path.join(state_dir, fname))
        if ftxt is not None:
            _kv_put(kv_key, ftxt.strip() or "1", now_ts)

    bud_txt = _take(os.path.join(state_dir, ".turnend-claude-blocks"))
    if bud_txt is not None:
        bkv: dict[str, str] = {}
        for ln in bud_txt.splitlines():
            if "=" in ln:
                k, v = ln.split("=", 1)
                bkv[k] = v
        _kv_put(
            "turnend_claude_blocks",
            json.dumps(
                {
                    "session": bkv.get("session", ""),
                    "count": int(bkv["count"]) if bkv.get("count", "").isdigit() else 0,
                    "epoch": bkv.get("epoch", ""),
                }
            ),
            now_ts,
        )

    fwd_text = _take(os.path.join(state_dir, ".subsuper-open-work-forwarded"))
    if fwd_text is not None:
        for ln in fwd_text.splitlines():
            p = ln.split("\t")
            if len(p) == 3 and p[0] and p[2].isdigit():
                conn.execute(
                    "INSERT OR REPLACE INTO away_overdue_forwarded(loop_id, identity, seen_at) VALUES(?, ?, ?)",
                    (p[0], p[1], int(p[2])),
                )

    secondmates: dict[str, dict[str, Any]] = {}
    window_timers: dict[str, dict[str, Any]] = {}
    away_timers: dict[str, list[Optional[int]]] = {}
    for fname in entries:
        full = os.path.join(state_dir, fname)
        if fname in LEGACY_SCALAR_FILE_TO_KV:
            txt = _take(full)
            if txt is not None:
                mtime = _mtime(full)
                _kv_put(LEGACY_SCALAR_FILE_TO_KV[fname], txt.strip() or str(mtime), mtime)
        elif fname.startswith(".seen-procevent-"):
            txt = _take(full)
            if txt is not None:
                _kv_put(f"seen_procevent:{fname[len('.seen-procevent-'):]}", txt.strip() or "1", now_ts)
        elif fname.startswith(".seen-") and fname.endswith("_turn-ended"):
            txt = _take(full)
            if txt is not None:
                _kv_put(f"turnend_sig:{fname[len('.seen-') : -len('_turn-ended')]}", txt.strip(), now_ts)
        elif fname.startswith(".secondmate-wake-progress-"):
            txt = _take(full)
            if txt is not None:
                pts = txt.strip().split()
                mon = secondmates.setdefault(fname[len(".secondmate-wake-progress-") :], {})
                mon["progress_at"] = int(pts[0]) if len(pts) >= 1 and pts[0].isdigit() else None
                mon["progress_row_key"] = pts[1] if len(pts) >= 2 else None
        elif fname.startswith(".secondmate-wake-ring-"):
            txt = _take(full)
            if txt is not None:
                secondmates.setdefault(fname[len(".secondmate-wake-ring-") :], {})["rung_row_key"] = txt.strip() or None
        elif fname.startswith(".secondmate-wake-stall-") and fname != ".secondmate-wake-stall-receipts":
            txt = _take(full)
            if txt is not None:
                secondmates.setdefault(fname[len(".secondmate-wake-stall-") :], {})["stalled_row_key"] = txt.strip() or None
        elif fname.startswith(".subsuper-"):
            for pref, col_idx in LEGACY_AWAY_TIMER_FILES:
                if fname.startswith(pref):
                    txt = _take(full)
                    if txt is not None:
                        rec = away_timers.setdefault(fname[len(pref) :], [None, None, None])
                        rec[col_idx] = int(txt.strip()) if txt.strip().isdigit() else _mtime(full)
                    break
        else:
            for pref, col, shape in LEGACY_WINDOW_TIMER_FILES:
                if fname.startswith(pref) and len(fname) > len(pref):
                    txt = _take(full)
                    if txt is not None:
                        val = txt.strip()
                        timer = window_timers.setdefault(fname[len(pref) :], {})
                        if shape == "text":
                            timer[col] = val
                        elif shape == "int":
                            timer[col] = int(val) if val.isdigit() else 0
                        elif shape == "epoch":
                            timer[col] = int(val) if val.isdigit() else _mtime(full)
                        elif shape == "flag":
                            timer[col] = 1
                        elif shape == "at":
                            timer[f"{col}_at"] = _mtime(full)
                        else:
                            timer[f"{col}_scope"] = val
                            timer[f"{col}_at"] = _mtime(full)
                    break

    receipts_root = os.path.join(state_dir, ".secondmate-wake-stall-receipts")
    receipt_dirs: list[str] = []
    try:
        root_is_dir = stat.S_ISDIR(os.lstat(receipts_root).st_mode)
    except FileNotFoundError:
        root_is_dir = False
    except OSError as exc:
        raise StoreError(f"cannot stat legacy state {receipts_root}: {exc}") from exc
    if root_is_dir:
        try:
            for task in sorted(os.listdir(receipts_root)):
                task_dir = os.path.join(receipts_root, task)
                if not stat.S_ISDIR(os.lstat(task_dir).st_mode):
                    continue
                acked = secondmates.setdefault(task, {}).setdefault("acked", [])
                for row_key in sorted(os.listdir(task_dir)):
                    if _take(os.path.join(task_dir, row_key)) is not None and not row_key.startswith("."):
                        acked.append(row_key)
                receipt_dirs.append(task_dir)
        except OSError as exc:
            raise StoreError(f"cannot read legacy state {receipts_root}: {exc}") from exc
        receipt_dirs.append(receipts_root)

    for tid, mon in secondmates.items():
        conn.execute(
            "INSERT OR REPLACE INTO secondmate_stall_monitors(task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json) VALUES(?, ?, ?, ?, ?, ?)",
            (
                tid,
                mon.get("progress_at"),
                mon.get("progress_row_key"),
                mon.get("rung_row_key"),
                mon.get("stalled_row_key"),
                json.dumps(mon.get("acked", [])),
            ),
        )

    for wkey, timer in window_timers.items():
        conn.execute(
            """
            INSERT OR REPLACE INTO window_timers(
              window_key, task_id, pane_hash, same_hash_count, stale_marker,
              stale_since, wedge_escalations, churn_since, writing_since,
              writing_resurfaced_at, waiting_resurfaced_scope, waiting_resurfaced_at,
              dead_reported, paused_flag, paused_rechecked_at, paused_resurfaced_scope, paused_resurfaced_at
            ) VALUES (?, '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                wkey,
                timer.get("pane_hash", ""),
                timer.get("same_hash_count", 0),
                timer.get("stale_marker", ""),
                timer.get("stale_since"),
                timer.get("wedge_escalations", 0),
                timer.get("churn_since"),
                timer.get("writing_since"),
                timer.get("writing_resurfaced_at"),
                timer.get("waiting_resurfaced_scope"),
                timer.get("waiting_resurfaced_at"),
                timer.get("dead_reported"),
                timer.get("paused_flag", 0),
                timer.get("paused_rechecked_at"),
                timer.get("paused_resurfaced_scope"),
                timer.get("paused_resurfaced_at"),
            ),
        )

    for tk, (s_ts, p_ts, pu_ts) in away_timers.items():
        conn.execute(
            "INSERT OR REPLACE INTO away_daemon_timers(task_key, stale_since, paused_since, pause_until_due) VALUES(?, ?, ?, ?)",
            (tk, s_ts, p_ts, pu_ts),
        )

    note_dir = os.path.join(state_dir, ".subsuper-note-wakes")
    try:
        note_is_dir = stat.S_ISDIR(os.lstat(note_dir).st_mode)
    except FileNotFoundError:
        note_is_dir = False
    except OSError as exc:
        raise StoreError(f"cannot stat legacy state {note_dir}: {exc}") from exc
    if note_is_dir:
        try:
            note_ids = sorted(os.listdir(note_dir))
        except OSError as exc:
            raise StoreError(f"cannot read legacy state {note_dir}: {exc}") from exc
        for nid in note_ids:
            if _take(os.path.join(note_dir, nid)) is not None:
                conn.execute("INSERT OR IGNORE INTO away_note_seen(note_id) VALUES(?)", (nid,))
        imported.append(note_dir)

    imported.extend(receipt_dirs)
    return imported


# ---------------------------------------------------------------------------
# SupervisionStore
# ---------------------------------------------------------------------------


class SupervisionStore:
    """SQLite-backed state store for one Firstmate $STATE directory."""

    def __init__(
        self,
        state_dir: str,
        *,
        readonly: bool = False,
        clock: Optional[Clock] = None,
        pid_inspector: Optional[PidInspector] = None,
        timeout_ms: int = 10000,
    ) -> None:
        self.state_dir = os.path.abspath(state_dir)
        self.db_path = os.path.join(self.state_dir, "supervision.sqlite")
        self.readonly = readonly
        self.clock: Clock = clock or SystemClock()
        self.pid_inspector: PidInspector = pid_inspector or SystemPidInspector()
        self.timeout_ms = timeout_ms
        self._ro_missing = False
        self._stale_decision_cache: dict[tuple[str, str], tuple[str, str, bool]] = {}

    def _validate_dir_and_db_paths(self, create_dir: bool = False) -> None:
        try:
            st_dir = os.lstat(self.state_dir)
        except FileNotFoundError:
            if not create_dir:
                raise UnsafePathError(f"state directory does not exist: {self.state_dir}")
            os.makedirs(self.state_dir, mode=0o700, exist_ok=True)
            st_dir = os.lstat(self.state_dir)
        except OSError as exc:
            raise UnsafePathError(f"cannot stat state directory {self.state_dir}: {exc}") from exc
        if stat.S_ISLNK(st_dir.st_mode) or not stat.S_ISDIR(st_dir.st_mode):
            raise UnsafePathError(f"state directory is not a safe directory: {self.state_dir}")
        for suffix in ("", "-wal", "-shm", "-journal"):
            candidate = self.db_path + suffix
            try:
                st = os.lstat(candidate)
            except FileNotFoundError:
                continue
            except OSError as exc:
                raise UnsafePathError(f"cannot stat store path {candidate}: {exc}") from exc
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                raise UnsafePathError(f"unsafe store path (symlink or non-regular): {candidate}")

    def _open_rw(self) -> sqlite3.Connection:
        self._validate_dir_and_db_paths(create_dir=True)
        o_nofollow = getattr(os, "O_NOFOLLOW", 0)
        # Ensure initial creation respects O_NOFOLLOW + mode 0600 before sqlite3 opens.
        fd = os.open(self.db_path, os.O_RDWR | os.O_CREAT | o_nofollow, 0o600)
        try:
            os.fchmod(fd, 0o600)
        finally:
            os.close(fd)

        deadline = time.monotonic() + (self.timeout_ms / 1000.0)
        conn: Optional[sqlite3.Connection] = None
        while True:
            try:
                conn = sqlite3.connect(
                    self.db_path,
                    timeout=max(0.0, self.timeout_ms / 1000.0),
                    isolation_level=None,
                )
                conn.row_factory = sqlite3.Row
                conn.execute(f"PRAGMA busy_timeout = {int(self.timeout_ms)}")
                ver = conn.execute("PRAGMA user_version").fetchone()[0]
                if ver == 0:
                    conn.execute("PRAGMA journal_mode = WAL")
                    conn.execute("PRAGMA synchronous = NORMAL")
                    conn.execute("PRAGMA foreign_keys = ON")
                    conn.execute(f"PRAGMA application_id = {APPLICATION_ID}")
                    conn.execute("BEGIN IMMEDIATE")
                    ver2 = conn.execute("PRAGMA user_version").fetchone()[0]
                    imported: list[str] = []
                    if ver2 == 0:
                        for stmt in SCHEMA_SQL.split(";"):
                            if stmt.strip():
                                conn.execute(stmt)
                        imported = _import_legacy_dotfiles_once(
                            conn,
                            self.state_dir,
                            self.clock.now_int(),
                            lambda c: self._recovery_publish_tx(c, kind="downtime", source="append"),
                        )
                        conn.execute(f"PRAGMA user_version = {USER_VERSION}")
                    conn.execute("COMMIT")
                    _remove_legacy_paths(imported)
                else:
                    conn.execute("PRAGMA synchronous = NORMAL")
                    conn.execute("PRAGMA foreign_keys = ON")
                self._harden_mode()
                return conn
            except sqlite3.OperationalError as exc:
                if conn is not None:
                    try:
                        conn.close()
                    except sqlite3.Error:
                        pass
                    conn = None
                msg = str(exc).lower()
                if "locked" in msg or "busy" in msg:
                    if self.timeout_ms <= 0 or time.monotonic() >= deadline:
                        raise BusyLockError(f"supervision store lock timeout: {exc}") from exc
                    time.sleep(0.02)
                    continue
                raise StoreError(f"sqlite failure on {self.db_path}: {exc}") from exc
            except BaseException:
                if conn is not None:
                    try:
                        conn.close()
                    except sqlite3.Error:
                        pass
                raise

    def _harden_mode(self) -> None:
        for suffix in ("", "-wal", "-shm"):
            p = self.db_path + suffix
            try:
                st = os.lstat(p)
                if stat.S_ISREG(st.st_mode) and (st.st_mode & 0o077):
                    os.chmod(p, 0o600)
            except OSError:
                pass

    def _open_ro(self) -> Optional[sqlite3.Connection]:
        try:
            self._validate_dir_and_db_paths(create_dir=False)
        except UnsafePathError:
            # Missing directory in readonly returns empty; symlink raises.
            if not os.path.exists(self.state_dir) and not os.path.islink(self.state_dir):
                return None
            raise
        try:
            st = os.lstat(self.db_path)
        except FileNotFoundError:
            return None
        if st.st_size == 0:
            return None
        wal_path = self.db_path + "-wal"
        shm_path = self.db_path + "-shm"
        wal_missing_or_empty = True
        if os.path.exists(wal_path):
            wal_st = os.lstat(wal_path)
            if wal_st.st_size > 0:
                wal_missing_or_empty = False
        shm_missing = not os.path.exists(shm_path)

        quoted = urllib.parse.quote(self.db_path)
        conn: Optional[sqlite3.Connection] = None
        try:
            conn = sqlite3.connect(f"file:{quoted}?mode=ro", uri=True, isolation_level=None)
            conn.row_factory = sqlite3.Row
            conn.execute("SELECT name FROM sqlite_master LIMIT 1").fetchall()
            if conn.execute("PRAGMA user_version").fetchone()[0] == 0:
                conn.close()
                return None
            return conn
        except sqlite3.OperationalError as exc:
            if conn is not None:
                conn.close()
                conn = None
            if wal_missing_or_empty and shm_missing:
                try:
                    conn = sqlite3.connect(f"file:{quoted}?immutable=1", uri=True, isolation_level=None)
                    conn.row_factory = sqlite3.Row
                    conn.execute("SELECT name FROM sqlite_master LIMIT 1").fetchall()
                    if conn.execute("PRAGMA user_version").fetchone()[0] == 0:
                        conn.close()
                        return None
                    return conn
                except sqlite3.Error as exc2:
                    if conn is not None:
                        conn.close()
                    raise StoreError(f"cannot inspect readonly store {self.db_path}: {exc2}") from exc2
            raise StoreError(f"cannot inspect readonly store {self.db_path}: {exc}") from exc

    def _with_tx(self, fn: Callable[[sqlite3.Connection], Any]) -> Any:
        if self.readonly:
            raise StoreError("a read-only store cannot be modified", exit_code=2)
        conn = self._open_rw()
        deadline = time.monotonic() + (self.timeout_ms / 1000.0)
        try:
            while True:
                try:
                    conn.execute("BEGIN IMMEDIATE")
                    res = fn(conn)
                    conn.execute("COMMIT")
                    return res
                except sqlite3.OperationalError as exc:
                    try:
                        conn.execute("ROLLBACK")
                    except sqlite3.Error:
                        pass
                    msg = str(exc).lower()
                    if "locked" in msg or "busy" in msg:
                        if self.timeout_ms <= 0 or time.monotonic() >= deadline:
                            raise BusyLockError(f"supervision store lock timeout: {exc}") from exc
                        time.sleep(0.02)
                        continue
                    raise
                except Exception:
                    try:
                        conn.execute("ROLLBACK")
                    except sqlite3.Error:
                        pass
                    raise
        finally:
            conn.close()

    def _with_ro(self, fn: Callable[[sqlite3.Connection], Any], default: Any = None) -> Any:
        if self.readonly:
            conn = self._open_ro()
            if conn is None:
                return default
            try:
                return fn(conn)
            finally:
                conn.close()
        conn = self._open_rw()
        try:
            return fn(conn)
        finally:
            conn.close()

    # -----------------------------------------------------------------------
    # Internal recovery & actor helpers (run inside active RW transaction)
    # -----------------------------------------------------------------------

    def _read_recovery_row(self, conn: sqlite3.Connection) -> Optional[sqlite3.Row]:
        return conn.execute(
            "SELECT status, phase, generation, updated_at FROM recovery_episode WHERE id = 1"
        ).fetchone()

    @staticmethod
    def _format_recovery_token(row: Optional[sqlite3.Row]) -> str:
        if row is None:
            return ""
        return f"{row['status']}:{row['phase']}:{row['generation']}"

    def _new_generation(self, conn: sqlite3.Connection) -> str:
        now = self.clock.now_int()
        row = self._read_recovery_row(conn)
        prev = row["generation"] if row is not None else ""
        seq = 1
        while True:
            cand = f"{os.getpid()}.{now}.{seq}"
            if cand != prev:
                return cand
            seq += 1

    def _recovery_publish_tx(
        self,
        conn: sqlite3.Connection,
        kind: str = "downtime",
        source: str = "watcher",
    ) -> str:
        if kind not in ("handling", "downtime"):
            raise StoreError(f"invalid recovery kind: {kind}", exit_code=2)
        if source not in ("watcher", "append"):
            raise StoreError(f"invalid recovery source: {source}", exit_code=2)
        now = self.clock.now_int()
        row = self._read_recovery_row(conn)
        status = "pending"
        generation = ""
        if kind == "downtime" and row is not None:
            cur_status, cur_phase, cur_gen = row["status"], row["phase"], row["generation"]
            if cur_status == "pending":
                generation = cur_gen
                status = "pending"
            elif cur_status == "announced" and cur_phase == "handling":
                generation = cur_gen
                status = "pending"
            elif cur_status == "announced" and cur_phase == "downtime" and source == "watcher":
                generation = cur_gen
                status = "announced"
        if not generation:
            generation = self._new_generation(conn)
        conn.execute(
            """
            INSERT OR REPLACE INTO recovery_episode(id, status, phase, generation, updated_at)
            VALUES(1, ?, ?, ?, ?)
            """,
            (status, kind, generation, now),
        )
        return f"{status}:{kind}:{generation}"

    def _reclaim_stale_branch_grant_tx(self, conn: sqlite3.Connection) -> Optional[sqlite3.Row]:
        row = conn.execute(
            "SELECT branch_pid, branch_pid_identity, branch_generation, main_hold_token FROM actor_state WHERE id = 1"
        ).fetchone()
        if row is None or row["branch_pid"] is None:
            conn.execute("DELETE FROM actor_claims WHERE actor = 'branch'")
            return row
        pid = row["branch_pid"]
        rec_id = row["branch_pid_identity"] or ""
        live = pid > 1 and bool(rec_id) and self.pid_inspector.alive(pid)
        if live:
            cur_id = self.pid_inspector.identity(pid)
            live = bool(cur_id) and cur_id == rec_id
        if not live:
            conn.execute(
                "UPDATE actor_state SET branch_pid = NULL, branch_pid_identity = NULL, branch_generation = NULL WHERE id = 1"
            )
            conn.execute("DELETE FROM actor_claims WHERE actor = 'branch'")
            return conn.execute(
                "SELECT branch_pid, branch_pid_identity, branch_generation, main_hold_token FROM actor_state WHERE id = 1"
            ).fetchone()
        return row

    def _branch_owner_matches_tx(
        self,
        conn: sqlite3.Connection,
        expected_pid: Optional[int] = None,
        expected_gen: Optional[str] = None,
    ) -> bool:
        row = self._reclaim_stale_branch_grant_tx(conn)
        if row is None or row["branch_pid"] is None:
            return False
        if expected_pid is not None and row["branch_pid"] != expected_pid:
            return False
        if expected_gen is not None and row["branch_generation"] != expected_gen:
            return False
        return True

    def _autoarm_record_dict(self, conn: sqlite3.Connection) -> Optional[dict[str, Any]]:
        row = conn.execute("SELECT value_text FROM supervision_kv WHERE key = 'claude_autoarm_epoch'").fetchone()
        if row is None:
            return None
        try:
            data = json.loads(row["value_text"])
            if isinstance(data, dict):
                return data
        except json.JSONDecodeError:
            pass
        return None

    def _beacon_age(self) -> int:
        beat = os.path.join(self.state_dir, ".last-watcher-beat")
        try:
            st = os.stat(beat)
        except OSError:
            return 999999
        now = self.clock.now_int()
        m = int(st.st_mtime)
        return max(0, now - m) if m <= now else 999999

    def _beacon_mtime(self) -> Optional[int]:
        beat = os.path.join(self.state_dir, ".last-watcher-beat")
        try:
            return int(os.stat(beat).st_mtime)
        except OSError:
            return None

    def _autoarm_claim_open_tx(self, conn: sqlite3.Connection, grace: int) -> bool:
        rec = self._autoarm_record_dict(conn)
        if not rec or rec.get("outcome") != "arming":
            return False
        owner_pid = rec.get("owner_pid")
        identity = rec.get("identity") or ""
        updated_at = rec.get("updated_at")
        if not isinstance(owner_pid, int) or owner_pid <= 0 or not identity or not isinstance(updated_at, int):
            return False
        if not self.pid_inspector.alive(owner_pid):
            return False
        cur_id = self.pid_inspector.identity(owner_pid)
        if not cur_id or cur_id != identity:
            return False
        now = self.clock.now_int()
        epoch_age = max(0, now - updated_at) if updated_at <= now else 999999
        if epoch_age >= grace and self._beacon_age() >= grace:
            return False
        return True

    # -----------------------------------------------------------------------
    # Domain 1: wake
    # -----------------------------------------------------------------------

    def wake_append(
        self,
        kind: str,
        wake_key: str,
        payload: str,
        *,
        publish_recovery: Optional[str] = "downtime",
    ) -> int:
        if kind not in WAKE_KINDS:
            raise StoreError(f"invalid wake kind: {kind}", exit_code=2)
        clean_key = re.sub(r"[\t\r\n]", " ", wake_key)
        clean_payload = re.sub(r"[\t\r\n]", " ", payload)
        if not clean_key:
            raise StoreError("wake key cannot be empty", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> int:
            if kind == "check" and PROCEVENT_EVENT_KEY_RE.match(clean_key):
                existing = conn.execute(
                    "SELECT seq FROM wake_queue WHERE kind = 'check' AND wake_key = ? LIMIT 1",
                    (clean_key,),
                ).fetchone()
                if existing is not None:
                    return int(existing["seq"])
            if publish_recovery:
                self._recovery_publish_tx(conn, kind=publish_recovery, source="append")
            now = self.clock.now_int()
            cur = conn.execute(
                "INSERT INTO wake_queue(epoch, kind, wake_key, payload) VALUES(?, ?, ?, ?)",
                (now, kind, clean_key, clean_payload),
            )
            return int(cur.lastrowid)

        return self._with_tx(_tx)

    def wake_queued_keys(self, kind: str) -> list[str]:
        if kind not in WAKE_KINDS:
            raise StoreError(f"invalid wake kind: {kind}", exit_code=2)

        def _q(conn: sqlite3.Connection) -> list[str]:
            seen: set[str] = set()
            out: list[str] = []
            for row in conn.execute(
                "SELECT wake_key FROM wake_queue WHERE kind = ? ORDER BY seq ASC", (kind,)
            ):
                k = row["wake_key"]
                if k not in seen:
                    seen.add(k)
                    out.append(k)
            return out

        res = self._with_ro(_q, default=None)
        if res is None:
            res = list(dict.fromkeys(r["wake_key"] for r in self._legacy_queue_view()[0] if r["kind"] == kind))
        return res

    def wake_rows_queued(self, seqs: Sequence[int]) -> list[int]:
        if not seqs:
            return []
        want = sorted(set(seqs))

        def _q(conn: sqlite3.Connection) -> list[int]:
            placeholders = ",".join("?" for _ in want)
            rows = conn.execute(
                f"SELECT seq FROM wake_queue WHERE seq IN ({placeholders}) ORDER BY seq ASC",
                want,
            ).fetchall()
            return [int(r["seq"]) for r in rows]

        res = self._with_ro(_q, default=None)
        if res is None:
            legacy = {r["seq"] for r in self._legacy_queue_view()[0]}
            res = [s for s in want if s in legacy]
        return res

    def wake_prune_task(self, task_id: str, target: str = "") -> int:
        if not task_id:
            return 0
        signal_keys = (
            task_id,
            f"{task_id}.status",
            f"{task_id}.turn-ended",
            f"{self.state_dir}/{task_id}.status",
            f"{self.state_dir}/{task_id}.turn-ended",
        )
        check_exact = f"{self.state_dir}/{task_id}.check.sh"
        check_evt_prefix = f"{check_exact}#event:"

        def _tx(conn: sqlite3.Connection) -> int:
            deleted = 0
            if target:
                deleted += conn.execute(
                    "DELETE FROM wake_queue WHERE kind = 'stale' AND wake_key = ?",
                    (target,),
                ).rowcount
            sig_ph = ",".join("?" for _ in signal_keys)
            deleted += conn.execute(
                f"DELETE FROM wake_queue WHERE kind = 'signal' AND wake_key IN ({sig_ph})",
                signal_keys,
            ).rowcount
            deleted += conn.execute(
                "DELETE FROM wake_queue WHERE kind = 'check' AND (wake_key = ? OR substr(wake_key, 1, length(?)) = ?)",
                (check_exact, check_evt_prefix, check_evt_prefix),
            ).rowcount
            return deleted

        return self._with_tx(_tx)

    _DECLARED_EXTERNAL_PAUSE_RE = re.compile(
        r"^stale: .*\(paused [0-9]+s, awaiting external - declared (pause,|paused\))"
    )

    def wake_oldest_actionable_row(self) -> str:
        """Read oldest actionable row in foreign or local home without following symlinks or mutating."""
        if not self.readonly:
            raise StoreError("oldest-actionable-row requires --readonly", exit_code=2)

        def _is_actionable(epoch_s: str, seq_s: str, kind: str, payload: str) -> bool:
            if not (epoch_s.isdigit() and seq_s.isdigit()):
                return False
            if kind == "stale" and self._DECLARED_EXTERNAL_PAUSE_RE.match(payload):
                return False
            return True

        def _q(conn: sqlite3.Connection) -> str:
            for r in conn.execute(
                "SELECT epoch, seq, kind, wake_key, payload FROM wake_queue ORDER BY seq ASC"
            ):
                ep_s = str(r["epoch"])
                sq_s = str(r["seq"])
                if _is_actionable(ep_s, sq_s, r["kind"], r["payload"]):
                    return f"{ep_s}\t{sq_s}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}"
            return ""

        res = self._with_ro(_q, default=None)
        if res is not None:
            return res
        # Fallback for an unmigrated legacy foreign home: strictly O_NOFOLLOW read-only.
        q_path = os.path.join(self.state_dir, ".wake-queue")
        try:
            st = os.lstat(q_path)
        except OSError:
            return ""
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or st.st_size == 0:
            return ""
        o_nofollow = getattr(os, "O_NOFOLLOW", 0)
        try:
            fd = os.open(q_path, os.O_RDONLY | o_nofollow)
        except OSError:
            return ""
        best_seq: Optional[int] = None
        best_row = ""
        try:
            with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    s = line.rstrip("\r\n")
                    if not s:
                        continue
                    flds = s.split("\t")
                    if len(flds) < 5 or not _is_actionable(flds[0], flds[1], flds[2], flds[4]):
                        continue
                    seq_val = int(flds[1])
                    if best_seq is None or seq_val < best_seq:
                        best_seq = seq_val
                        best_row = s
        except OSError:
            return ""
        return best_row

    def wake_list(self) -> list[dict[str, Any]]:
        def _q(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            return [
                dict(r)
                for r in conn.execute(
                    "SELECT seq, epoch, kind, wake_key, payload FROM wake_queue ORDER BY seq ASC"
                )
            ]

        res = self._with_ro(_q, default=None)
        if res is None:
            res = [
                {"seq": r["seq"], "epoch": r["epoch"], "kind": r["kind"], "wake_key": r["wake_key"], "payload": r["payload"]}
                for r in self._legacy_queue_view()[0]
            ]
        return res

    def wake_count(self) -> int:
        def _q(conn: sqlite3.Connection) -> int:
            return int(conn.execute("SELECT COUNT(*) FROM wake_queue").fetchone()[0])

        res = self._with_ro(_q, default=None)
        if res is None:
            res = len(self._legacy_queue_view()[0])
        return res

    def wake_remove_key(self, kind: str, wake_key: str) -> None:
        if kind not in WAKE_KINDS:
            raise StoreError(f"invalid wake kind: {kind}", exit_code=2)
        clean_k = re.sub(r"[\t\r\n]", " ", wake_key)

        def _tx(conn: sqlite3.Connection) -> None:
            conn.execute(
                "DELETE FROM wake_queue WHERE kind = ? AND wake_key = ?",
                (kind, clean_k),
            )

        self._with_tx(_tx)

    # -----------------------------------------------------------------------
    # Domain 2: recovery
    # -----------------------------------------------------------------------

    def recovery_snapshot(self) -> str:
        if self._db_absent_in_readonly():
            wd_text = _read_regular_text(os.path.join(self.state_dir, ".watcher-down"))
            if wd_text is None:
                return ""
            tok = wd_text.strip()
            parts = tok.split(":", 2)
            if len(parts) == 3 and parts[0] in ("pending", "announced", "acked") and parts[1] in ("downtime", "handling") and parts[2]:
                return tok
            return "pending:downtime:legacy"

        def _q(conn: sqlite3.Connection) -> str:
            return self._format_recovery_token(self._read_recovery_row(conn))

        return self._with_ro(_q, default="")

    def recovery_publish(self, kind: str = "downtime", source: str = "watcher") -> str:
        return self._with_tx(lambda conn: self._recovery_publish_tx(conn, kind=kind, source=source))

    def recovery_arm_check(self) -> tuple[str, str]:
        def _tx(conn: sqlite3.Connection) -> tuple[str, str]:
            has_rows = conn.execute("SELECT 1 FROM wake_queue LIMIT 1").fetchone() is not None
            row = self._read_recovery_row(conn)
            now = self.clock.now_int()
            if row is None:
                if has_rows:
                    gen = self._new_generation(conn)
                    conn.execute(
                        "INSERT INTO recovery_episode(id, status, phase, generation, updated_at) VALUES(1, 'announced', 'downtime', ?, ?)",
                        (gen, now),
                    )
                    return "recover", f"announced:downtime:{gen}"
                return "none", ""
            st, ph, gen = row["status"], row["phase"], row["generation"]
            tok = f"{st}:{ph}:{gen}"
            if (
                st not in ("pending", "announced", "acked")
                or ph not in ("downtime", "handling")
                or not gen
                or not SLUG_RE.match(gen)
            ):
                new_gen = self._new_generation(conn)
                conn.execute(
                    "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('recovery_quarantined', ?, ?)",
                    (tok, now),
                )
                conn.execute(
                    "UPDATE recovery_episode SET status = 'announced', phase = 'downtime', generation = ?, updated_at = ? WHERE id = 1",
                    (new_gen, now),
                )
                return "recover", f"announced:downtime:{new_gen}"
            if st == "announced" or (st == "pending" and ph == "handling"):
                return "wait", tok
            if st == "pending" and ph == "downtime":
                conn.execute(
                    "UPDATE recovery_episode SET status = 'announced', updated_at = ? WHERE id = 1",
                    (now,),
                )
                return "recover", f"announced:downtime:{gen}"
            if st == "acked" and has_rows:
                new_gen = self._new_generation(conn)
                conn.execute(
                    "UPDATE recovery_episode SET status = 'announced', phase = 'downtime', generation = ?, updated_at = ? WHERE id = 1",
                    (new_gen, now),
                )
                return "recover", f"announced:downtime:{new_gen}"
            return "none", tok

        return self._with_tx(_tx)

    def recovery_reopen_announced(self) -> str:
        def _tx(conn: sqlite3.Connection) -> str:
            has_rows = conn.execute("SELECT 1 FROM wake_queue LIMIT 1").fetchone() is not None
            row = self._read_recovery_row(conn)
            if row is None:
                return ""
            if row["status"] == "announced" and has_rows:
                new_gen = self._new_generation(conn)
                now = self.clock.now_int()
                conn.execute(
                    "UPDATE recovery_episode SET status = 'pending', phase = 'downtime', generation = ?, updated_at = ? WHERE id = 1",
                    (new_gen, now),
                )
                return f"pending:downtime:{new_gen}"
            return self._format_recovery_token(row)

        return self._with_tx(_tx)

    def recovery_begin_handling(self, expected_gen: str = "") -> str:
        def _tx(conn: sqlite3.Connection) -> str:
            row = self._read_recovery_row(conn)
            if row is None:
                raise StoreError("no active recovery episode", exit_code=1)
            st, ph, gen = row["status"], row["phase"], row["generation"]
            if expected_gen and gen != expected_gen:
                raise StoreError(f"recovery generation mismatch: {gen} != {expected_gen}", exit_code=3)
            if ph == "handling" and st in ("pending", "announced"):
                return f"{st}:{ph}:{gen}"
            if st == "acked":
                if not expected_gen:
                    raise StoreError("recovery episode already acked", exit_code=1)
                return f"{st}:{ph}:{gen}"
            if ph == "downtime" and st in ("pending", "announced"):
                now = self.clock.now_int()
                conn.execute(
                    "UPDATE recovery_episode SET phase = 'handling', updated_at = ? WHERE id = 1",
                    (now,),
                )
                return f"{st}:handling:{gen}"
            raise StoreError("invalid recovery state", exit_code=1)

        return self._with_tx(_tx)

    def recovery_ack(self, expected_gen: str) -> str:
        if not expected_gen:
            raise StoreError("missing expected generation", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> str:
            row = self._read_recovery_row(conn)
            if row is None or row["generation"] != expected_gen:
                raise StoreError("recovery generation mismatch", exit_code=3)
            st, ph, gen = row["status"], row["phase"], row["generation"]
            if st == "acked":
                return f"acked:{ph}:{gen}"
            if st in ("pending", "announced"):
                now = self.clock.now_int()
                conn.execute(
                    "UPDATE recovery_episode SET status = 'acked', updated_at = ? WHERE id = 1",
                    (now,),
                )
                return f"acked:{ph}:{gen}"
            raise StoreError("invalid recovery state", exit_code=1)

        return self._with_tx(_tx)

    def recovery_handover_snapshot(self) -> tuple[str, int]:
        def _tx(conn: sqlite3.Connection) -> tuple[str, int]:
            tok = self._format_recovery_token(self._read_recovery_row(conn))
            r = conn.execute("SELECT seq FROM sqlite_sequence WHERE name = 'wake_queue'").fetchone()
            seq = int(r["seq"]) if r is not None else 0
            return tok, seq

        return self._with_tx(_tx)

    def recovery_handover_restore(self, token: str, seq: int) -> None:
        if not token.startswith("acked:"):
            return
        parts = token.split(":", 2)
        if len(parts) != 3 or parts[1] not in ("downtime", "handling") or not parts[2]:
            return
        snap_phase, snap_gen = parts[1], parts[2]

        def _tx(conn: sqlite3.Connection) -> None:
            r = conn.execute("SELECT seq FROM sqlite_sequence WHERE name = 'wake_queue'").fetchone()
            cur_seq = int(r["seq"]) if r is not None else 0
            if cur_seq != seq:
                return
            row = self._read_recovery_row(conn)
            if row is None:
                return
            if row["status"] == "pending" and row["phase"] == "downtime" and row["generation"] != snap_gen:
                now = self.clock.now_int()
                conn.execute(
                    "UPDATE recovery_episode SET status = 'acked', phase = ?, generation = ?, updated_at = ? WHERE id = 1",
                    (snap_phase, snap_gen, now),
                )

        self._with_tx(_tx)

    # -----------------------------------------------------------------------
    # Domain 3: grant & branch eligibility scope / offer
    # -----------------------------------------------------------------------

    def grant_activate(self, pid: int, generation: str, pid_identity: str = "") -> None:
        if pid <= 1 or not generation or not SLUG_RE.match(generation):
            raise StoreError("invalid activate arguments", exit_code=2)
        ident = pid_identity or self.pid_inspector.identity(pid)
        if not ident:
            raise StoreError(f"cannot compute identity for pid {pid}", exit_code=1)

        def _tx(conn: sqlite3.Connection) -> None:
            cur_ident = pid_identity or self.pid_inspector.identity(pid)
            if not cur_ident or cur_ident != ident:
                raise StoreError(f"pid {pid} identity changed", exit_code=1)
            row = conn.execute("SELECT main_hold_token FROM actor_state WHERE id = 1").fetchone()
            hold = row["main_hold_token"] if row is not None else None
            conn.execute("DELETE FROM actor_claims WHERE actor = 'branch'")
            conn.execute(
                """
                INSERT OR REPLACE INTO actor_state(id, branch_pid, branch_pid_identity, branch_generation, main_hold_token)
                VALUES(1, ?, ?, ?, ?)
                """,
                (pid, ident, generation, hold),
            )

        self._with_tx(_tx)

    def grant_publish(self, generation: str, seqs: Sequence[int]) -> None:
        if not generation or not SLUG_RE.match(generation) or not seqs:
            raise StoreError("invalid publish arguments", exit_code=2)
        if len(set(seqs)) != len(seqs):
            raise StoreError("duplicate sequences in branch grant", exit_code=2)
        wanted = set(seqs)

        def _tx(conn: sqlite3.Connection) -> None:
            if not self._branch_owner_matches_tx(conn, expected_gen=generation):
                raise StoreError("branch owner does not match active grant", exit_code=1)
            existing_branch = {
                int(r["seq"])
                for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")
            }
            if existing_branch and existing_branch != wanted:
                raise StoreError("active branch grant already holds different sequences", exit_code=1)
            main_claims = {
                int(r["seq"])
                for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'main'")
            }
            if wanted & main_claims:
                raise StoreError("requested sequence already claimed by main", exit_code=3)
            present = {int(r["seq"]) for r in conn.execute("SELECT seq FROM wake_queue")}
            if not wanted.issubset(present):
                raise StoreError("requested sequence not present in wake_queue", exit_code=1)
            if existing_branch != wanted:
                now = self.clock.now_int()
                conn.executemany(
                    "INSERT INTO actor_claims(seq, actor, claimed_at) VALUES(?, 'branch', ?)",
                    [(s, now) for s in sorted(wanted)],
                )

        self._with_tx(_tx)

    def grant_release(self, generation: str) -> None:
        if not generation:
            raise StoreError("missing generation", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> None:
            if not self._branch_owner_matches_tx(conn, expected_gen=generation):
                raise StoreError("branch owner mismatch", exit_code=1)
            conn.execute("DELETE FROM actor_claims WHERE actor = 'branch'")

        self._with_tx(_tx)

    def grant_deactivate(self, pid: int, generation: str) -> None:
        if pid <= 1 or not generation:
            raise StoreError("invalid deactivate arguments", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> None:
            if not self._branch_owner_matches_tx(conn, expected_pid=pid, expected_gen=generation):
                raise StoreError("branch owner mismatch", exit_code=1)
            conn.execute("DELETE FROM actor_claims WHERE actor = 'branch'")
            conn.execute(
                "UPDATE actor_state SET branch_pid = NULL, branch_pid_identity = NULL, branch_generation = NULL WHERE id = 1"
            )

        self._with_tx(_tx)

    def grant_branch_scope(
        self,
        heartbeat: bool,
        afk: bool = False,
        attended_host: bool = False,
    ) -> dict[str, Any]:
        """Compute branch-eligible wake sequences matching fm-branch-dispatch.ts."""
        unsafe_scope: dict[str, Any] = {
            "status": "unsafe",
            "eligible": False,
            "projects": [],
            "eligibleSeqs": [],
            "eligibleTasks": [],
            "corrupted": True,
            "needsDecisionKeys": [],
            "checkSeqs": [],
            "heartbeatSeqs": [],
            "taskByWakeKey": {},
        }
        empty_scope: dict[str, Any] = {
            "status": "empty",
            "eligible": False,
            "projects": [],
            "eligibleSeqs": [],
            "eligibleTasks": [],
            "corrupted": False,
            "needsDecisionKeys": [],
            "checkSeqs": [],
            "heartbeatSeqs": [],
            "taskByWakeKey": {},
        }

        def _compute(rows: list[tuple[int, str, str, str]], presentation_offsets: dict[str, tuple[str, int]]) -> dict[str, Any]:
            if not rows:
                return empty_scope
            cfg = ClassifyConfig.from_env()
            metadata: dict[str, str] = {}
            secondmates: set[str] = set()
            task_by_key: dict[str, str] = {}
            try:
                for entry in os.listdir(self.state_dir):
                    if entry.startswith(".") or not entry.endswith(".meta"):
                        continue
                    task = entry[:-5]
                    meta_path = os.path.join(self.state_dir, entry)
                    with open(meta_path, "r", encoding="utf-8", errors="replace") as mfh:
                        lines = mfh.read().splitlines()
                    project = ""
                    window = ""
                    for ln in lines:
                        if ln.startswith("project="):
                            project = ln[8:]
                        elif ln.startswith("window="):
                            window = ln[7:]
                        elif ln == "kind=secondmate":
                            secondmates.add(task)
                    if project:
                        metadata[task] = project
                        task_by_key[task] = task
                        task_by_key[f"{task}.status"] = task
                        task_by_key[f"{task}.turn-ended"] = task
                        if window:
                            metadata[window] = project
                            task_by_key[window] = task
            except OSError:
                return unsafe_scope

            projects: list[str] = []
            proj_seen: set[str] = set()
            eligible_seqs: list[str] = []
            eligible_tasks: list[str] = []
            task_seen: set[str] = set()
            needs_decision_keys: list[str] = []
            check_seqs: list[str] = []
            heartbeat_seqs: list[str] = []
            stale_decision_ownership: dict[tuple[str, str], bool] = {}

            for seq_i, kind, key, payload in rows:
                seq = str(seq_i)
                if kind == "heartbeat":
                    if heartbeat or afk:
                        eligible_seqs.append(seq)
                        heartbeat_seqs.append(seq)
                    continue
                if kind == "check":
                    if afk:
                        eligible_seqs.append(seq)
                        check_seqs.append(seq)
                    continue
                project = ""
                task = ""
                if kind == "signal":
                    if payload.startswith("needs-decision:"):
                        needs_decision_keys.append(key)
                        if not afk:
                            continue
                    if key.endswith(".status"):
                        task = key[:-7]
                    elif key.endswith(".turn-ended"):
                        task = key[:-11]
                    else:
                        task = key
                    project = metadata.get(task, "")
                elif kind == "stale":
                    stripped = key[3:] if key.startswith("fm-") else key
                    task = task_by_key.get(key) or task_by_key.get(stripped) or ""
                    project = metadata.get(key) or metadata.get(stripped) or ""
                else:
                    return unsafe_scope

                span_rule = kind == "signal" and task in secondmates
                if task and (kind == "stale" or (kind == "signal" and (attended_host or span_rule))):
                    status_path = os.path.join(self.state_dir, f"{task}.status")
                    own_key = (kind, status_path)
                    if own_key not in stale_decision_ownership:
                        try:
                            st = _lstat_regular_or_missing(status_path)
                        except StoreError:
                            return unsafe_scope
                        decision_owned = False
                        if st is not None:
                            version = f"{st.st_dev}:{st.st_ino}:{st.st_size}:{st.st_mtime_ns}:{st.st_ctime_ns}"
                            cur_rec = presentation_offsets.get(task)
                            cursor_ident = cur_rec[0] if cur_rec and span_rule else ""
                            cursor_off = cur_rec[1] if cur_rec and span_rule else 0
                            config_sig = f"{cfg.fold_signature}:{cfg.read_limit_bytes}:{cursor_ident}:{cursor_off}"
                            cached = self._stale_decision_cache.get(own_key)
                            if cached and cached[0] == version and cached[1] == config_sig:
                                decision_owned = cached[2]
                            else:
                                try:
                                    raw_bytes, live_ident, mtime = read_status_whole_bytes(status_path, cfg)
                                    st_after = _lstat_regular_or_missing(status_path)
                                    if st_after is None or f"{st_after.st_dev}:{st_after.st_ino}:{st_after.st_size}:{st_after.st_mtime_ns}:{st_after.st_ctime_ns}" != version:
                                        return unsafe_scope
                                except StoreError:
                                    return unsafe_scope
                                span_off = 0
                                if span_rule and cur_rec and cursor_off <= len(raw_bytes):
                                    if live_ident == cursor_ident or device_shifted(cursor_ident, live_ident):
                                        span_off = cursor_off
                                # Match fm-branch-dispatch.ts openDecisions (no terminal done/failed supersession).
                                text_all = raw_bytes.decode("utf-8", errors="surrogateescape")
                                lines_all = [ln for ln in text_all.splitlines() if ln.strip()]
                                open_all, _ = fold_decision_lines(lines_all, cfg, kind="unknown")
                                if span_rule:
                                    pres_txt = raw_bytes[:span_off].decode("utf-8", errors="surrogateescape")
                                    span_txt = raw_bytes[span_off:].decode("utf-8", errors="surrogateescape")
                                    pres_lines = [ln for ln in pres_txt.splitlines() if ln.strip()]
                                    span_lines = [ln for ln in span_txt.splitlines() if ln.strip()]
                                    decision_owned = _span_is_decision_owned(open_all, pres_lines, span_lines, cfg, kind="unknown")
                                else:
                                    has_nd = any(d.verb == "needs-decision" for d in open_all.values())
                                    last_verb = status_line_verb(lines_all[-1]) if lines_all else ""
                                    decision_owned = has_nd or last_verb == cfg.held_verb
                                self._stale_decision_cache[own_key] = (version, config_sig, decision_owned)
                        else:
                            self._stale_decision_cache.pop(own_key, None)
                        stale_decision_ownership[own_key] = decision_owned
                    if stale_decision_ownership[own_key]:
                        needs_decision_keys.append(key)
                        if not afk:
                            continue

                if not project or not task:
                    return unsafe_scope
                if project not in proj_seen:
                    proj_seen.add(project)
                    projects.append(project)
                if task not in task_seen:
                    task_seen.add(task)
                    eligible_tasks.append(task)
                eligible_seqs.append(seq)

            eligible = len(eligible_seqs) > 0
            return {
                "status": "safe" if eligible else "unsafe",
                "eligible": eligible,
                "projects": projects,
                "eligibleSeqs": eligible_seqs,
                "eligibleTasks": eligible_tasks,
                "corrupted": False,
                "needsDecisionKeys": needs_decision_keys,
                "checkSeqs": check_seqs,
                "heartbeatSeqs": heartbeat_seqs,
                "taskByWakeKey": task_by_key,
            }

        def _query(conn: sqlite3.Connection) -> tuple[list[tuple[int, str, str, str]], dict[str, tuple[str, int]]]:
            qrows = [
                (int(r["seq"]), r["kind"], r["wake_key"], r["payload"])
                for r in conn.execute("SELECT seq, kind, wake_key, payload FROM wake_queue ORDER BY seq ASC")
            ]
            crows = {
                r["task_id"]: (r["file_ident"], int(r["presentation_offset"]))
                for r in conn.execute("SELECT task_id, file_ident, presentation_offset FROM status_cursors")
            }
            return qrows, crows

        loaded = self._with_ro(_query, default=None)
        if loaded is None:
            # Also support unmigrated .wake-queue if present when readonly DB is absent.
            q_path = os.path.join(self.state_dir, ".wake-queue")
            q_text = _read_regular_text(q_path)
            if q_text is None:
                return unsafe_scope
            legacy_rows: list[tuple[int, str, str, str]] = []
            for ln in q_text.splitlines():
                if not ln:
                    continue
                f = ln.split("\t")
                if len(f) < 5 or not f[1].isdigit():
                    return unsafe_scope
                legacy_rows.append((int(f[1]), f[2], f[3], f[4]))
            return _compute(legacy_rows, {})
        qrows, crows = loaded
        return _compute(qrows, crows)

    def grant_branch_offer(
        self,
        message: str,
        afk: bool,
        attended_host: bool = False,
    ) -> dict[str, Any]:
        heartbeat = bool(re.match(r"^heartbeat($|:)", message))
        is_check_trigger = message.startswith("check:")
        scope = self.grant_branch_scope(heartbeat, afk, attended_host and not afk)
        trigger_keys: list[str] = []
        if message.startswith("signal:"):
            for tok in message[len("signal:") :].split():
                if tok:
                    trigger_keys.append(tok.rsplit("/", 1)[-1])
        elif message.startswith("stale:"):
            first = message[len("stale:") :].strip().split(None, 1)
            if first:
                trigger_keys.append(first[0])
        task_map: dict[str, str] = scope["taskByWakeKey"]

        def _task_id(k: str) -> str:
            if k in task_map:
                return task_map[k]
            stripped = k[3:] if k.startswith("fm-") else k
            return task_map.get(stripped, k)

        nd_tasks = {_task_id(k) for k in scope["needsDecisionKeys"]}
        is_nd_trigger = any(_task_id(k) in nd_tasks for k in trigger_keys)
        if is_check_trigger or is_nd_trigger:
            attended_eligible = False
        elif afk:
            attended_eligible = self.grant_branch_scope(heartbeat, False, False)["eligible"]
        else:
            attended_eligible = scope["eligible"]
        eligible = scope["eligible"] if afk else attended_eligible
        return {
            "scope": scope,
            "heartbeat": heartbeat,
            "eligible": bool(eligible),
            "awayOnly": bool(eligible and not attended_eligible),
        }

    # -----------------------------------------------------------------------
    # Domain 4: drain
    # -----------------------------------------------------------------------

    def _active_branch_seqs_tx(self, conn: sqlite3.Connection) -> tuple[list[int], Optional[int]]:
        row = self._reclaim_stale_branch_grant_tx(conn)
        seqs = [
            int(r["seq"])
            for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch' ORDER BY seq ASC")
        ]
        pid = int(row["branch_pid"]) if row is not None and row["branch_pid"] is not None else None
        return seqs, pid

    def drain_queued_rows(self) -> list[dict[str, Any]]:
        """Non-mutating view of main-eligible queued rows (`--queued`)."""
        def _q(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            # Read without mutation; check if live branch grant holds rows.
            st = conn.execute(
                "SELECT branch_pid, branch_pid_identity FROM actor_state WHERE id = 1"
            ).fetchone()
            reserved: set[int] = set()
            if st is not None and st["branch_pid"] is not None:
                bpid = st["branch_pid"]
                rec_id = st["branch_pid_identity"] or ""
                cur_id = self.pid_inspector.identity(bpid) if self.pid_inspector.alive(bpid) else None
                if cur_id and cur_id == rec_id:
                    reserved = {
                        int(r["seq"])
                        for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")
                    }
            rows = []
            for r in conn.execute(
                "SELECT seq, epoch, kind, wake_key, payload FROM wake_queue ORDER BY seq ASC"
            ):
                d = dict(r)
                if not _is_usable_wake_row(d):
                    raise StoreError(f"malformed wake row in {self.db_path}", exit_code=1)
                if int(d["seq"]) not in reserved:
                    rows.append(d)
            return rows

        res = self._with_ro(_q, default=None)
        if res is not None:
            return res
        rows, reserved, _ = self._legacy_queue_view()
        return [r for r in rows if r["seq"] not in reserved]

    def drain_pending_count(self, actor: str = "main") -> int:
        if actor not in ("main", "branch"):
            raise StoreError(f"invalid actor: {actor}", exit_code=2)

        def _q(conn: sqlite3.Connection) -> int:
            st = conn.execute(
                "SELECT branch_pid, branch_pid_identity FROM actor_state WHERE id = 1"
            ).fetchone()
            reserved: set[int] = set()
            if st is not None and st["branch_pid"] is not None:
                bpid = st["branch_pid"]
                rec_id = st["branch_pid_identity"] or ""
                cur_id = self.pid_inspector.identity(bpid) if self.pid_inspector.alive(bpid) else None
                if cur_id and cur_id == rec_id:
                    reserved = {
                        int(r["seq"])
                        for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")
                    }
            all_seqs = [int(r["seq"]) for r in conn.execute("SELECT seq FROM wake_queue")]
            if actor == "branch":
                return sum(1 for s in all_seqs if s in reserved)
            return sum(1 for s in all_seqs if s not in reserved)

        try:
            res = self._with_ro(_q, default=None)
            if res is None:
                rows, reserved, _ = self._legacy_queue_view()
                res = sum(1 for r in rows if (r["seq"] in reserved) == (actor == "branch"))
            return int(res)
        except StoreError:
            # Fail closed to 1 pending row when a queue exists and cannot be counted cleanly.
            return 1 if os.path.exists(self.db_path) or os.path.lexists(os.path.join(self.state_dir, ".wake-queue")) else 0

    def drain_main_unpresented(self) -> bool:
        """True if main owns a queued row not reserved by branch and not covered by an active main hold."""
        def _q(conn: sqlite3.Connection) -> bool:
            st = conn.execute(
                "SELECT branch_pid, branch_pid_identity, main_hold_token FROM actor_state WHERE id = 1"
            ).fetchone()
            reserved: set[int] = set()
            shown: set[int] = set()
            if st is not None:
                if st["branch_pid"] is not None:
                    bpid = st["branch_pid"]
                    rec_id = st["branch_pid_identity"] or ""
                    cur_id = self.pid_inspector.identity(bpid) if self.pid_inspector.alive(bpid) else None
                    if cur_id and cur_id == rec_id:
                        reserved = {
                            int(r["seq"])
                            for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")
                        }
                if st["main_hold_token"]:
                    shown = {
                        int(r["seq"])
                        for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'main'")
                    }
            for r in conn.execute("SELECT seq FROM wake_queue"):
                s = int(r["seq"])
                if s not in reserved and s not in shown:
                    return True
            return False

        try:
            res = self._with_ro(_q, default=None)
            if res is None:
                rows, reserved, shown = self._legacy_queue_view()
                res = any(r["seq"] not in reserved and r["seq"] not in shown for r in rows)
            return bool(res)
        except StoreError:
            return os.path.exists(self.db_path) or os.path.lexists(os.path.join(self.state_dir, ".wake-queue"))

    def drain_begin_overdue_recovery(self) -> str:
        """Publish downtime+handling recovery episode on empty queue when overdue open work exists."""
        def _tx(conn: sqlite3.Connection) -> str:
            rec = self._read_recovery_row(conn)
            if rec is None or rec["status"] == "acked":
                self._recovery_publish_tx(conn, kind="downtime", source="watcher")
                rec = self._read_recovery_row(conn)
            if rec is not None and rec["phase"] == "downtime" and rec["status"] in ("pending", "announced"):
                conn.execute(
                    "UPDATE recovery_episode SET phase = 'handling', updated_at = ? WHERE id = 1",
                    (self.clock.now_int(),),
                )
                return f"{rec['status']}:handling:{rec['generation']}"
            return self._format_recovery_token(rec)

        return self._with_tx(_tx)

    def _db_absent_in_readonly(self) -> bool:
        if not self.readonly:
            return False
        conn = self._open_ro()
        if conn is None:
            return True
        conn.close()
        return False

    def _legacy_queue_view(self) -> tuple[list[dict[str, Any]], set[int], set[int]]:
        """Unmigrated read-only queue: (rows, seqs a live branch grant reserves, seqs a main hold covers)."""

        def _seqs(name: str) -> set[int]:
            txt = _read_regular_text(os.path.join(self.state_dir, name)) or ""
            return {int(ln.strip()) for ln in txt.splitlines() if ln.strip().isdigit()}

        rows = sorted(_read_legacy_wake_rows_ro(self.state_dir), key=lambda r: r["seq"])
        reserved: set[int] = set()
        owner = (_read_regular_text(os.path.join(self.state_dir, ".branch-eligible-owner")) or "").splitlines()
        if len(owner) == 4 and owner[0] == "fm-branch-eligible-owner-v1" and owner[1].isdigit() and int(owner[1]) > 1 and owner[2]:
            pid = int(owner[1])
            if self.pid_inspector.alive(pid) and self.pid_inspector.identity(pid) == owner[2]:
                reserved = _seqs(".branch-eligible-rows")
        shown: set[int] = set()
        if os.path.lexists(os.path.join(self.state_dir, ".main-eligible-rows.held")):
            shown = _seqs(".main-eligible-rows")
        return rows, reserved, shown

    def drain_hold_read(self) -> str:
        if self._db_absent_in_readonly():
            txt = _read_regular_text(os.path.join(self.state_dir, ".main-eligible-rows.held"))
            return txt.strip() if txt else ""

        def _q(conn: sqlite3.Connection) -> str:
            r = conn.execute("SELECT main_hold_token FROM actor_state WHERE id = 1").fetchone()
            return (r["main_hold_token"] or "") if r is not None else ""

        return self._with_ro(_q, default="")

    def drain_hold_set(self, token: str = "") -> str:
        """Persist a new main presentation hold token and return it."""
        tok = token or f"{os.getpid()} {self.clock.now_int()} {int.from_bytes(os.urandom(2), 'big')}"

        def _tx(conn: sqlite3.Connection) -> str:
            row = conn.execute("SELECT branch_pid, branch_pid_identity, branch_generation FROM actor_state WHERE id = 1").fetchone()
            if row is not None:
                conn.execute("UPDATE actor_state SET main_hold_token = ? WHERE id = 1", (tok,))
            else:
                conn.execute(
                    "INSERT INTO actor_state(id, branch_pid, branch_pid_identity, branch_generation, main_hold_token) VALUES(1, NULL, NULL, NULL, ?)",
                    (tok,),
                )
            return tok

        return self._with_tx(_tx)

    def drain_hold_release(self, seen_token: str) -> bool:
        if not seen_token:
            return False

        def _tx(conn: sqlite3.Connection) -> bool:
            r = conn.execute("SELECT main_hold_token FROM actor_state WHERE id = 1").fetchone()
            if r is not None and r["main_hold_token"] == seen_token:
                conn.execute("UPDATE actor_state SET main_hold_token = NULL WHERE id = 1")
                return True
            return False

        return self._with_tx(_tx)

    def _reap_dead_ack_batches_tx(self, conn: sqlite3.Connection) -> None:
        rows = [
            dict(r)
            for r in conn.execute(
                "SELECT batch_id, owner_pid, owner_identity FROM ack_batches"
            )
        ]
        if not rows:
            return
        dead_ids: list[str] = []
        for r in rows:
            pid = int(r["owner_pid"])
            recorded = str(r["owner_identity"] or "")
            is_live = self.pid_inspector.alive(pid)
            if is_live and recorded and not recorded.startswith("pid:"):
                cur_ident = self.pid_inspector.identity(pid)
                if cur_ident != recorded:
                    is_live = False
            if not is_live:
                dead_ids.append(str(r["batch_id"]))
        self._discard_ack_batches_tx(conn, dead_ids)

    def _discard_ack_batches_tx(self, conn: sqlite3.Connection, batch_ids: Sequence[str]) -> None:
        """Delete unfinished ack batches; a main claim one of them added passes to a surviving main batch that still acknowledges that row, and is released otherwise."""
        orphaned: set[int] = set()
        for batch_id in batch_ids:
            row = conn.execute(
                "SELECT added_main_seqs_json FROM ack_batches WHERE batch_id = ?",
                (batch_id,),
            ).fetchone()
            if row is None:
                continue
            orphaned.update(int(s) for s in json.loads(row["added_main_seqs_json"] or "[]"))
            conn.execute("DELETE FROM ack_batches WHERE batch_id = ?", (batch_id,))
        if not orphaned:
            return
        survivors = conn.execute(
            "SELECT batch_id, seqs_json, added_main_seqs_json FROM ack_batches WHERE actor = 'main' ORDER BY created_at, batch_id"
        ).fetchall()
        for r in survivors:
            inherited = orphaned & {int(s) for s in json.loads(r["seqs_json"] or "[]")}
            if not inherited:
                continue
            added = sorted({int(s) for s in json.loads(r["added_main_seqs_json"] or "[]")} | inherited)
            conn.execute(
                "UPDATE ack_batches SET added_main_seqs_json = ? WHERE batch_id = ?",
                (json.dumps(added), r["batch_id"]),
            )
            orphaned -= inherited
        if orphaned:
            to_release = sorted(orphaned)
            ph_s = ",".join("?" for _ in to_release)
            conn.execute(
                f"DELETE FROM actor_claims WHERE actor = 'main' AND seq IN ({ph_s})",
                to_release,
            )

    def _promote_presented_main_claims_tx(self, conn: sqlite3.Connection, seqs: set[int]) -> None:
        for r in conn.execute("SELECT batch_id, added_main_seqs_json FROM ack_batches").fetchall():
            added = {int(s) for s in json.loads(r["added_main_seqs_json"] or "[]")}
            if added & seqs:
                conn.execute(
                    "UPDATE ack_batches SET added_main_seqs_json = ? WHERE batch_id = ?",
                    (json.dumps(sorted(added - seqs)), r["batch_id"]),
                )

    def drain_present(self, actor: str = "main", reemit: bool = False, grace: int = 300) -> dict[str, Any]:
        if actor not in ("main", "branch"):
            raise StoreError(f"invalid actor: {actor}", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            if reemit and self._autoarm_claim_open_tx(conn, grace):
                qlen = int(conn.execute("SELECT COUNT(*) FROM wake_queue").fetchone()[0])
                return {
                    "status": "deferred",
                    "defer_reason": "context re-emit while the Stop hook owns wake delivery",
                    "qlen": qlen,
                    "rows": [],
                    "raw_lines": [],
                    "ack_through": 0,
                    "recovery_token": self._format_recovery_token(self._read_recovery_row(conn)),
                }

            branch_seqs, branch_pid = self._active_branch_seqs_tx(conn)
            if actor == "branch" and not branch_seqs:
                return {"status": "missing_branch_grant", "qlen": 0, "rows": [], "raw_lines": []}

            self._reap_dead_ack_batches_tx(conn)

            all_rows = [
                dict(r)
                for r in conn.execute(
                    "SELECT rowid AS _rowid, seq, epoch, kind, wake_key, payload FROM wake_queue ORDER BY rowid ASC"
                )
            ]
            if not all_rows:
                rec_row = self._read_recovery_row(conn)
                tok = self._format_recovery_token(rec_row)
                ack_req = False
                if rec_row is not None and rec_row["phase"] == "downtime" and rec_row["status"] in ("pending", "announced"):
                    conn.execute(
                        "UPDATE recovery_episode SET phase = 'handling', updated_at = ? WHERE id = 1",
                        (self.clock.now_int(),),
                    )
                    tok = f"{rec_row['status']}:handling:{rec_row['generation']}"
                    ack_req = True
                elif rec_row is not None and rec_row["phase"] == "handling" and rec_row["status"] in ("pending", "announced"):
                    ack_req = True
                return {
                    "status": "empty",
                    "qlen": 0,
                    "rows": [],
                    "raw_lines": [],
                    "retired": [],
                    "ack_through": 0,
                    "recovery_token": tok,
                    "recovery_generation": tok.rsplit(":", 1)[-1] if tok else "",
                    "recovery_ack_required": ack_req,
                    "branch_held_seqs": branch_seqs,
                    "branch_held_count": len(branch_seqs),
                    "ledger_resurface": False,
                }

            branch_set = set(branch_seqs)
            now = self.clock.now_int()
            hold_token = ""
            retired_lines: list[str] = []
            if actor == "main":
                main_eligible = [
                    r
                    for r in all_rows
                    if not (isinstance(r["seq"], int) and not isinstance(r["seq"], bool) and int(r["seq"]) in branch_set)
                ]
                usable_main: list[dict[str, Any]] = []
                unusable_main: list[dict[str, Any]] = []
                for r in main_eligible:
                    if _is_usable_wake_row(r):
                        r.pop("_rowid", None)
                        usable_main.append(r)
                    else:
                        unusable_main.append(r)
                if unusable_main:
                    bad_rowids = [int(r["_rowid"]) for r in unusable_main]
                    ph_id = ",".join("?" for _ in bad_rowids)
                    conn.execute(f"DELETE FROM wake_queue WHERE rowid IN ({ph_id})", bad_rowids)
                    bad_seqs = [
                        int(r["seq"])
                        for r in unusable_main
                        if isinstance(r["seq"], int) and not isinstance(r["seq"], bool)
                    ]
                    if bad_seqs:
                        ph_s = ",".join("?" for _ in bad_seqs)
                        conn.execute(f"DELETE FROM actor_claims WHERE seq IN ({ph_s})", bad_seqs)
                    retired_lines = [
                        f"{r['epoch']}\t{r['seq']}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}"
                        for r in unusable_main
                    ]
                if not usable_main:
                    if branch_set:
                        return {
                            "status": "branch_held",
                            "qlen": len(branch_set),
                            "rows": [],
                            "raw_lines": [],
                            "retired": retired_lines,
                            "ack_through": 0,
                            "recovery_token": self._format_recovery_token(self._read_recovery_row(conn)),
                            "branch_held_count": len(branch_seqs),
                            "branch_held_seqs": branch_seqs,
                            "branch_pid": branch_pid,
                        }
                    rec_row = self._read_recovery_row(conn)
                    tok = self._format_recovery_token(rec_row)
                    ack_req = False
                    if rec_row is not None and rec_row["phase"] == "downtime" and rec_row["status"] in ("pending", "announced"):
                        conn.execute(
                            "UPDATE recovery_episode SET phase = 'handling', updated_at = ? WHERE id = 1",
                            (now,),
                        )
                        tok = f"{rec_row['status']}:handling:{rec_row['generation']}"
                        ack_req = True
                    elif rec_row is not None and rec_row["phase"] == "handling" and rec_row["status"] in ("pending", "announced"):
                        ack_req = True
                    return {
                        "status": "empty",
                        "qlen": 0,
                        "rows": [],
                        "raw_lines": [],
                        "retired": retired_lines,
                        "ack_through": 0,
                        "recovery_token": tok,
                        "recovery_generation": tok.rsplit(":", 1)[-1] if tok else "",
                        "recovery_ack_required": ack_req,
                        "branch_held_seqs": branch_seqs,
                        "branch_held_count": len(branch_seqs),
                        "ledger_resurface": False,
                    }
                # Replace/add main claims for all unreserved usable rows cleanly.
                existing_main = {
                    int(r["seq"])
                    for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'main'")
                }
                to_claim = [int(r["seq"]) for r in usable_main if int(r["seq"]) not in existing_main]
                if to_claim:
                    conn.executemany(
                        "INSERT INTO actor_claims(seq, actor, claimed_at) VALUES(?, 'main', ?)",
                        [(s, now) for s in to_claim],
                    )
                self._promote_presented_main_claims_tx(conn, {int(r["seq"]) for r in usable_main})
                hold_token = f"{os.getpid()} {now} {time.monotonic_ns() % 100000}"
                row_as = conn.execute("SELECT id FROM actor_state WHERE id = 1").fetchone()
                if row_as is None:
                    conn.execute(
                        "INSERT INTO actor_state(id, main_hold_token) VALUES(1, ?)",
                        (hold_token,),
                    )
                else:
                    conn.execute(
                        "UPDATE actor_state SET main_hold_token = ? WHERE id = 1",
                        (hold_token,),
                    )
                actor_rows = usable_main
                remaining_total = len(usable_main) + len(branch_set)
            else:
                actor_rows = []
                for r in all_rows:
                    if isinstance(r["seq"], int) and not isinstance(r["seq"], bool) and int(r["seq"]) in branch_set:
                        r.pop("_rowid", None)
                        actor_rows.append(r)
                remaining_total = len(all_rows)

            rec_row = self._read_recovery_row(conn)
            if rec_row is None or rec_row["status"] == "acked":
                self._recovery_publish_tx(conn, kind="downtime", source="watcher")
                rec_row = self._read_recovery_row(conn)
            if rec_row is not None and rec_row["phase"] == "downtime" and rec_row["status"] in ("pending", "announced"):
                conn.execute(
                    "UPDATE recovery_episode SET phase = 'handling', updated_at = ? WHERE id = 1",
                    (now,),
                )
                rec_row = self._read_recovery_row(conn)
            tok = self._format_recovery_token(rec_row)

            # Dedupe rows keeping order of first key occurrence while updating with newest payload.
            dedupe_order: list[tuple[str, str]] = []
            dedupe_latest: dict[tuple[str, str], dict[str, Any]] = {}
            for r in actor_rows:
                dkey = ("heartbeat", "") if r["kind"] == "heartbeat" else (r["kind"], r["wake_key"])
                if dkey not in dedupe_latest:
                    dedupe_order.append(dkey)
                dedupe_latest[dkey] = r
            deduped = [dedupe_latest[k] for k in dedupe_order]
            raw_lines = [
                f"{r['epoch']}\t{r['seq']}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}"
                for r in deduped
            ]
            ack_through = max((int(r["seq"]) for r in deduped), default=0)
            ledger_resurface = any(
                r["kind"] == "check" and r["wake_key"] == "open-loop-ledger-resurface"
                for r in deduped
            )
            return {
                "status": "ok",
                "qlen": remaining_total,
                "rows": deduped,
                "raw_lines": raw_lines,
                "retired": retired_lines,
                "ack_through": ack_through,
                "recovery_token": tok,
                "recovery_generation": tok.rsplit(":", 1)[-1] if tok else "",
                "recovery_ack_required": True,
                "main_hold_token": hold_token,
                "ledger_resurface": ledger_resurface,
                "branch_held_count": len(branch_seqs),
                "branch_held_seqs": branch_seqs,
            }

        return self._with_tx(_tx)

    def drain_ack_prepare(self, actor: str, cutoff: int, owner_pid: Optional[int] = None) -> dict[str, Any]:
        if actor not in ("main", "branch"):
            raise StoreError(f"invalid actor: {actor}", exit_code=2)
        if cutoff < 0:
            raise StoreError(f"invalid cutoff: {cutoff}", exit_code=2)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            branch_seqs, _ = self._active_branch_seqs_tx(conn)
            if actor == "branch" and not branch_seqs:
                return {"status": "missing_branch_grant"}

            branch_set = set(branch_seqs)
            all_rows = [
                dict(r)
                for r in conn.execute(
                    "SELECT seq, epoch, kind, wake_key, payload FROM wake_queue ORDER BY seq ASC"
                )
            ]
            added_main_seqs: list[int] = []
            now = self.clock.now_int()

            if actor == "branch":
                actor_seqs = sorted(branch_set)
                presented_max = max(actor_seqs, default=0)
            else:
                existing_main = {
                    int(r["seq"])
                    for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'main'")
                }
                present_seqs = {int(r["seq"]) for r in all_rows}
                existing_main &= present_seqs
                presented_max = max(existing_main, default=0)
                for r in all_rows:
                    s = int(r["seq"])
                    if s <= cutoff and s not in branch_set and s not in existing_main:
                        added_main_seqs.append(s)
                        existing_main.add(s)
                if added_main_seqs:
                    conn.executemany(
                        "INSERT INTO actor_claims(seq, actor, claimed_at) VALUES(?, 'main', ?)",
                        [(s, now) for s in added_main_seqs],
                    )
                actor_seqs = sorted(existing_main)

            ack_seqs = [s for s in actor_seqs if s <= cutoff]
            ack_set = set(ack_seqs)
            inbox_pairs: list[tuple[int, str]] = []
            inactive_outcomes: list[str] = []
            inactive_notices: list[str] = []
            for r in all_rows:
                s = int(r["seq"])
                if s not in ack_set:
                    continue
                if r["kind"] == "check":
                    m = INBOX_NOTE_PAYLOAD_RE.match(r["payload"])
                    if m:
                        inbox_pairs.append((s, m.group(1)))
                    wk = r["wake_key"]
                    if wk.startswith("inactive-outcome:"):
                        inactive_outcomes.append(wk[len("inactive-outcome:") :])
                    elif wk.startswith("inactive-reconcile:"):
                        inactive_notices.append(wk[len("inactive-reconcile:") :])

            pid_i = owner_pid if owner_pid and owner_pid > 0 else os.getpid()
            ident = self.pid_inspector.identity(pid_i) or f"pid:{pid_i}"
            batch_id = f"ack-{pid_i}-{now}-{time.monotonic_ns() % 1_000_000}"
            conn.execute(
                """
                INSERT INTO ack_batches(
                  batch_id, actor, owner_pid, owner_identity, cutoff_seq,
                  presented_max, seqs_json, added_main_seqs_json, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    batch_id,
                    actor,
                    pid_i,
                    ident,
                    cutoff,
                    presented_max,
                    json.dumps(ack_seqs),
                    json.dumps(added_main_seqs),
                    now,
                ),
            )
            return {
                "status": "ok",
                "batch_id": batch_id,
                "actor": actor,
                "cutoff": cutoff,
                "presented_max": presented_max,
                "seqs": ack_seqs,
                "inbox_pairs": inbox_pairs,
                "inactive_outcomes": inactive_outcomes,
                "inactive_notices": inactive_notices,
            }

        return self._with_tx(_tx)

    def drain_ack_abort(self, batch_id: str) -> None:
        self._with_tx(lambda conn: self._discard_ack_batches_tx(conn, [batch_id]))

    def drain_ack_commit(
        self,
        batch_id: str,
        recovery_generation: str,
        *,
        keep_unacked_notes: bool = False,
        held_note_ids: Sequence[str] = (),
    ) -> dict[str, Any]:
        held_note_set = set(held_note_ids)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            batch = conn.execute(
                "SELECT actor, cutoff_seq, presented_max, seqs_json FROM ack_batches WHERE batch_id = ?",
                (batch_id,),
            ).fetchone()
            if batch is None:
                return {"status": "batch_missing"}
            actor = batch["actor"]
            cutoff = int(batch["cutoff_seq"])
            presented_max = int(batch["presented_max"])
            batch_seqs = [int(s) for s in json.loads(batch["seqs_json"])]

            if actor == "branch" and not self._branch_owner_matches_tx(conn):
                return {"status": "missing_branch_grant"}

            if actor == "branch":
                actor_owned = {
                    int(r["seq"])
                    for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")
                }
                branch_reserved: set[int] = set()
            else:
                actor_owned = {
                    int(r["seq"])
                    for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'main'")
                }
                b_seqs, _ = self._active_branch_seqs_tx(conn)
                branch_reserved = set(b_seqs)

            rows_by_seq = {
                int(r["seq"]): dict(r)
                for r in conn.execute("SELECT seq, epoch, kind, wake_key, payload FROM wake_queue")
            }
            if actor == "branch":
                granted = {int(r["seq"]) for r in conn.execute("SELECT seq FROM actor_claims WHERE actor = 'branch'")}
                if any(s in rows_by_seq and s not in granted for s in batch_seqs):
                    return {"status": "missing_branch_grant"}
            to_consume: list[int] = []
            for s in batch_seqs:
                if s > cutoff or s not in rows_by_seq:
                    continue
                if s not in actor_owned or s in branch_reserved:
                    continue
                r = rows_by_seq[s]
                if keep_unacked_notes and held_note_set and r["kind"] == "check":
                    m = INBOX_NOTE_PAYLOAD_RE.match(r["payload"])
                    if m and m.group(1) in held_note_set:
                        continue
                to_consume.append(s)

            # Record secondmate stall receipts atomically before deleting rows.
            receipts_by_task: dict[str, list[str]] = {}
            for s in to_consume:
                r = rows_by_seq[s]
                if r["kind"] == "check":
                    m_sm = SECONDMATE_LOOP_KEY_RE.match(r["wake_key"])
                    if m_sm:
                        sm_task, sm_epoch, sm_seq = m_sm.group(1), m_sm.group(2), m_sm.group(3)
                        receipts_by_task.setdefault(sm_task, []).append(f"{sm_epoch}-{sm_seq}")
            for sm_task, new_receipts in receipts_by_task.items():
                cur_sm = conn.execute(
                    "SELECT progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json FROM secondmate_stall_monitors WHERE task_id = ?",
                    (sm_task,),
                ).fetchone()
                if cur_sm is not None:
                    existing = list(json.loads(cur_sm["acked_receipts_json"]))
                    for rc_k in new_receipts:
                        if rc_k not in existing:
                            existing.append(rc_k)
                    conn.execute(
                        "UPDATE secondmate_stall_monitors SET acked_receipts_json = ? WHERE task_id = ?",
                        (json.dumps(existing), sm_task),
                    )
                else:
                    conn.execute(
                        "INSERT INTO secondmate_stall_monitors(task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json) VALUES(?, NULL, NULL, NULL, NULL, ?)",
                        (sm_task, json.dumps(list(dict.fromkeys(new_receipts)))),
                    )

            removed = 0
            if to_consume:
                ph = ",".join("?" for _ in to_consume)
                removed = conn.execute(
                    f"DELETE FROM wake_queue WHERE seq IN ({ph})",
                    to_consume,
                ).rowcount
                conn.execute(
                    f"DELETE FROM actor_claims WHERE actor = ? AND seq IN ({ph})",
                    [actor, *to_consume],
                )

            conn.execute("DELETE FROM ack_batches WHERE batch_id = ?", (batch_id,))
            remaining = int(conn.execute("SELECT COUNT(*) FROM wake_queue").fetchone()[0])

            rec_row = self._read_recovery_row(conn)
            rec_tok = self._format_recovery_token(rec_row)
            rec_moved = False
            if remaining == 0:
                if rec_row is None or rec_row["generation"] != recovery_generation:
                    rec_moved = True
                else:
                    if rec_row["status"] in ("pending", "announced"):
                        conn.execute(
                            "UPDATE recovery_episode SET status = 'acked', updated_at = ? WHERE id = 1",
                            (self.clock.now_int(),),
                        )
                    rec_tok = f"acked:{rec_row['phase']}:{rec_row['generation']}"
            else:
                if rec_row is None or rec_row["generation"] != recovery_generation:
                    rec_moved = True

            return {
                "status": "ok",
                "removed": removed,
                "remaining": remaining,
                "presented_max": presented_max,
                "cutoff": cutoff,
                "recovery_moved": rec_moved,
                "recovery_token": rec_tok,
                "recovery_generation": rec_tok.rsplit(":", 1)[-1] if rec_tok else "",
            }

        return self._with_tx(_tx)

    # -----------------------------------------------------------------------
    # Domain 5: status & signal cursors
    # -----------------------------------------------------------------------

    def _load_status_cursor_tx(self, conn: sqlite3.Connection, task_id: str) -> dict[str, Any]:
        row = conn.execute("SELECT * FROM status_cursors WHERE task_id = ?", (task_id,)).fetchone()
        if row is None:
            return {
                "task_id": task_id,
                "file_ident": "",
                "presentation_offset": 0,
                "backstop_offset": 0,
                "fold_version": OPEN_DECISIONS_FOLD_VERSION,
                "fold_offset": 0,
                "open_decisions": [],
                "wait_identity": None,
                "watcher_seen_offset": 0,
                "watcher_reported_sig": "",
                "hb_surfaced_offset": 0,
                "hb_reported_sig": "",
                "daemon_seen_offset": 0,
                "daemon_reported_sig": "",
            }
        corrupt_fold = False
        try:
            open_decs = json.loads(row["open_decisions_json"] or "[]")
            if not isinstance(open_decs, list):
                open_decs = []
                corrupt_fold = True
        except (json.JSONDecodeError, TypeError, ValueError):
            open_decs = []
            corrupt_fold = True
        try:
            wait_id = json.loads(row["wait_identity_json"]) if row["wait_identity_json"] else None
            if not isinstance(wait_id, dict):
                wait_id = None
        except (json.JSONDecodeError, TypeError, ValueError):
            wait_id = None
        return {
            "task_id": task_id,
            "file_ident": row["file_ident"],
            "presentation_offset": int(row["presentation_offset"]),
            "backstop_offset": int(row["backstop_offset"]),
            "fold_version": "" if corrupt_fold else row["fold_version"],
            "fold_offset": 0 if corrupt_fold else int(row["fold_offset"]),
            "open_decisions": open_decs,
            "wait_identity": wait_id,
            "watcher_seen_offset": int(row["watcher_seen_offset"]),
            "watcher_reported_sig": row["watcher_reported_sig"],
            "hb_surfaced_offset": int(row["hb_surfaced_offset"]),
            "hb_reported_sig": row["hb_reported_sig"],
            "daemon_seen_offset": int(row["daemon_seen_offset"]),
            "daemon_reported_sig": row["daemon_reported_sig"],
        }

    def _save_status_cursor_tx(self, conn: sqlite3.Connection, c: dict[str, Any]) -> None:
        conn.execute(
            """
            INSERT OR REPLACE INTO status_cursors(
              task_id, file_ident, presentation_offset, backstop_offset,
              fold_version, fold_offset, open_decisions_json, wait_identity_json,
              watcher_seen_offset, watcher_reported_sig,
              hb_surfaced_offset, hb_reported_sig,
              daemon_seen_offset, daemon_reported_sig
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                c["task_id"],
                c["file_ident"],
                c["presentation_offset"],
                c["backstop_offset"],
                c["fold_version"],
                c["fold_offset"],
                json.dumps(c["open_decisions"]),
                json.dumps(c["wait_identity"]) if c["wait_identity"] is not None else None,
                c["watcher_seen_offset"],
                c["watcher_reported_sig"],
                c["hb_surfaced_offset"],
                c["hb_reported_sig"],
                c["daemon_seen_offset"],
                c["daemon_reported_sig"],
            ),
        )

    def _rebind_cursor_identity(self, c: dict[str, Any], ident: str) -> None:
        """Point a cursor at ident, dropping every offset and fold recorded for a different file."""
        rec = c["file_ident"]
        if rec and rec != ident and not device_shifted(rec, ident):
            c.update(self._empty_cursor(c["task_id"]))
        c["file_ident"] = ident

    def _task_id_for_path(self, status_path: str) -> str:
        base = os.path.basename(status_path)
        if base.endswith(".status"):
            return base[:-7]
        return base

    def status_fold_whole(
        self,
        status_path: str,
        kind: str = "",
        *,
        own_only: bool = False,
    ) -> list[DecisionState]:
        cfg = ClassifyConfig.from_env()
        resolved_kind = status_kind(status_path, kind)
        fold_sig = cfg.fold_signature_for_kind(resolved_kind)
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return []
        task_id = self._task_id_for_path(status_path)
        ident, size, _mtime = file_identity_and_size(status_path)
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)
        if cur and cur["fold_version"] == fold_sig:
            rec_ident = cur["file_ident"]
            rec_off = int(cur["fold_offset"])
            same_file = bool(rec_ident) and (rec_ident == ident or device_shifted(rec_ident, ident))
            if same_file and 0 <= rec_off <= size:
                boundary_ok = rec_off == 0
                if not boundary_ok:
                    try:
                        boundary_ok = read_status_span_bytes(status_path, rec_off - 1, 1, 0, cfg) == b"\n"
                    except StoreError:
                        boundary_ok = False
                if boundary_ok:
                    seed = {d["key"]: DecisionState.from_dict(d) for d in cur["open_decisions"]}
                    items_from_seed: Optional[list[DecisionState]] = None
                    if size == rec_off:
                        items_from_seed = list(seed.values())
                    else:
                        try:
                            delta_bytes = read_status_span_bytes(status_path, rec_off, size - rec_off, 0, cfg)
                        except ReadLimitError as exc:
                            suffix_msg = (
                                f"fm-status: {status_path}: unread suffix bytes {rec_off}..{size} is past the read limits; "
                                f"the open set is incomplete (checkpoint at byte {rec_off} kept)"
                            )
                            raise ReadLimitError(status_path, suffix_msg) from exc
                        except StoreError:
                            delta_bytes = None
                        if delta_bytes is not None:
                            if len(delta_bytes) > 0:
                                _record_open_decisions_probe(status_path, len(delta_bytes))
                            opening_seq = max((d.opening + 1 for d in seed.values()), default=0)
                            open_map, _ = fold_decision_lines(
                                delta_bytes.decode("utf-8", errors="surrogateescape").splitlines(),
                                cfg,
                                seed,
                                kind=resolved_kind,
                                opening_seq_start=opening_seq,
                            )
                            items_from_seed = list(open_map.values())
                    if items_from_seed is not None:
                        if own_only:
                            excl = cfg.reserved_prefixes + ("remote-reply-continuity-", "captain-hold-")
                            items_from_seed = [d for d in items_from_seed if not any(d.key.startswith(p) for p in excl)]
                        return items_from_seed

        raw_bytes, _ident, _mtime = read_status_whole_bytes(status_path, cfg)
        lines = raw_bytes.decode("utf-8", errors="surrogateescape").splitlines()
        open_map, _ = fold_decision_lines(lines, cfg, kind=resolved_kind)
        items = list(open_map.values())
        if own_only:
            excl = cfg.reserved_prefixes + ("remote-reply-continuity-", "captain-hold-")
            items = [d for d in items if not any(d.key.startswith(p) for p in excl)]
        return items

    def status_open_decisions_dated(
        self,
        status_path: str,
        kind: str = "",
        *,
        with_opening: bool = False,
        with_identity: bool = False,
    ) -> list[str]:
        """Format open decisions matching status_open_decisions_dated (--with-opening / --with-identity)."""
        cfg = ClassifyConfig.from_env()
        resolved_kind = status_kind(status_path, kind)
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return []
        raw_bytes, _ident, _mtime = read_status_whole_bytes(status_path, cfg)
        lines = raw_bytes.decode("utf-8", errors="surrogateescape").splitlines()
        open_map, _ = fold_decision_lines(lines, cfg, kind=resolved_kind)
        stream_str = f"{st.st_dev}:{st.st_ino}"
        out: list[str] = []
        for d in open_map.values():
            summary = d.note.rstrip("\t")
            if with_identity:
                out.append(f"{d.key}\t{d.verb}\t{d.opened}\t{d.opening}\t{stream_str}\t{summary}")
            elif with_opening:
                out.append(f"{d.key}\t{d.verb}\t{d.opened}\t{d.opening}\t{summary}")
            else:
                out.append(f"{d.key}\t{d.verb}\t{d.opened}\t{summary}")
        return out

    def status_scan_open_decisions_incremental(
        self,
        *,
        exclude_path: str = "",
    ) -> tuple[list[tuple[str, str, str, str]], list[str]]:
        """Scan all regular status files incrementally; return (decision_rows, skipped_warnings)."""
        try:
            entries = sorted(os.listdir(self.state_dir))
        except OSError:
            return [], []
        norm_excl = os.path.abspath(exclude_path) if exclude_path else ""
        rows: list[tuple[str, str, str, str]] = []
        warnings: list[str] = []
        for name in entries:
            if name.startswith(".") or not name.endswith(".status"):
                continue
            full = os.path.join(self.state_dir, name)
            if norm_excl and os.path.abspath(full) == norm_excl:
                continue
            tid = name[:-7]
            try:
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                    continue
            except OSError:
                continue
            try:
                items = self.status_open_decisions_incremental(full)
                for d in items:
                    rows.append((tid, d.key, d.verb, d.note))
            except ReadLimitError:
                warnings.append(f"fm-status: {name} is past the read limits; its open decisions cannot be shown and it is skipped")
            except StoreError:
                continue
        return rows, warnings

    def status_scan_open_decisions(self, *, exclude_path: str = "") -> list[tuple[str, str, str, str]]:
        """Whole-file readonly scan of all regular status files under state_dir."""
        try:
            entries = sorted(os.listdir(self.state_dir))
        except OSError:
            return []
        norm_excl = os.path.abspath(exclude_path) if exclude_path else ""
        rows: list[tuple[str, str, str, str]] = []
        for name in entries:
            if name.startswith(".") or not name.endswith(".status"):
                continue
            full = os.path.join(self.state_dir, name)
            if norm_excl and os.path.abspath(full) == norm_excl:
                continue
            tid = name[:-7]
            try:
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                    continue
                for d in self.status_fold_whole(full):
                    rows.append((tid, d.key, d.verb, d.note))
            except (OSError, StoreError):
                continue
        return rows

    def status_span_first_actionable(self, status_path: str, start_offset: int) -> dict[str, Any]:
        """Classify unread span [start_offset, end] into actionable record and needs-decision bit."""
        cfg = ClassifyConfig.from_env()
        resolved_kind = status_kind(status_path)
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return {"status": "empty", "has_actionable": False, "first_record": None, "has_needs_decision": False, "endpoint": 0, "ident": ""}
        ident, size, _ = file_identity_and_size(status_path)
        if start_offset < 0 or start_offset > size:
            start_offset = 0
        if start_offset == size:
            return {"status": "empty", "has_actionable": False, "first_record": None, "has_needs_decision": False, "endpoint": size, "ident": ident}
        span_bytes = read_status_span_bytes(status_path, start_offset, size - start_offset, 0, cfg)
        post_ident, _post_size, _post_mtime = file_identity_and_size(status_path)
        if post_ident != ident:
            raise StoreError(f"status file identity changed during span read: {status_path}")
        lines = span_bytes.decode("utf-8", errors="surrogateescape").splitlines()
        has_act, first_rec, has_nd = span_first_actionable(lines, cfg, kind=resolved_kind)
        return {
            "status": "ok" if has_act else "no_actionable",
            "has_actionable": has_act,
            "first_record": first_rec,
            "has_needs_decision": has_nd,
            "endpoint": size,
            "ident": ident,
        }

    def status_open_decisions_seed(
        self,
        status_path: str,
        kind: str = "",
    ) -> Optional[tuple[int, int, list[DecisionState]]]:
        """Return (offset, size, seed_items) when SQLite holds a verified checkpoint for bash tick folds."""
        cfg = ClassifyConfig.from_env()
        resolved_kind = status_kind(status_path, kind)
        fold_sig = cfg.fold_signature_for_kind(resolved_kind)
        if _lstat_regular_or_missing(status_path) is None:
            return None
        task_id = self._task_id_for_path(status_path)
        ident, size, _mtime = file_identity_and_size(status_path)
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)
        if not cur or cur["fold_version"] != fold_sig:
            return None
        rec_ident = cur["file_ident"]
        rec_off = int(cur["fold_offset"])
        same_file = bool(rec_ident) and (rec_ident == ident or device_shifted(rec_ident, ident))
        if not (same_file and 0 <= rec_off <= size):
            return None
        if rec_off > 0:
            try:
                if read_status_span_bytes(status_path, rec_off - 1, 1, 0, cfg) != b"\n":
                    return None
            except StoreError:
                return None
        seed = [DecisionState.from_dict(d) for d in cur["open_decisions"]]
        return rec_off, size, seed

    def status_open_decisions_incremental(
        self,
        status_path: str,
        captured_end: Optional[int] = None,
    ) -> list[DecisionState]:
        """Fold open decisions incrementally using SQLite cursor when ident & line boundary match."""
        cfg = ClassifyConfig.from_env()
        resolved_kind = status_kind(status_path)
        fold_sig = cfg.fold_signature_for_kind(resolved_kind)
        task_id = self._task_id_for_path(status_path)
        pin = _open_status_pin(status_path)
        if pin is None:
            return []
        pinned_fd, pinned_st = pin
        try:
            try:
                ident, actual_size, _mtime = file_identity_and_size(status_path)
            except StoreError:
                cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)
                if cur and cur["fold_version"] == fold_sig:
                    return [DecisionState.from_dict(d) for d in cur["open_decisions"]]
                return []
            if not ident:
                cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)
                if cur and cur["fold_version"] == fold_sig:
                    return [DecisionState.from_dict(d) for d in cur["open_decisions"]]
                return []
            can_save = _status_file_is(status_path, ident, pinned_fd=pinned_fd, pinned_st=pinned_st)
            if captured_end is not None:
                if captured_end < 0 or captured_end > actual_size:
                    cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)
                    if cur and cur["fold_version"] == fold_sig:
                        return [DecisionState.from_dict(d) for d in cur["open_decisions"]]
                    return []
                size = captured_end
            else:
                size = actual_size
            cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=None)

            seed: Optional[dict[str, DecisionState]] = None
            start_offset = 0
            opening_seq = 0
            cold = True
            if cur and cur["fold_version"] == fold_sig:
                rec_ident = cur["file_ident"]
                rec_off = cur["fold_offset"]
                same_file = bool(rec_ident) and (rec_ident == ident or device_shifted(rec_ident, ident))
                if same_file and 0 <= rec_off <= size:
                    # Verify checkpoint boundary is at start or directly after newline.
                    boundary_ok = rec_off == 0
                    if not boundary_ok:
                        try:
                            prev_byte = read_status_span_bytes(status_path, rec_off - 1, 1, 0, cfg)
                        except StoreError:
                            # IO or limit failure checking boundary: keep retained open set unchanged.
                            return [DecisionState.from_dict(d) for d in cur["open_decisions"]]
                        boundary_ok = prev_byte == b"\n"
                    if boundary_ok:
                        start_offset = rec_off
                        seed = {
                            d["key"]: DecisionState.from_dict(d)
                            for d in cur["open_decisions"]
                        }
                        opening_seq = max((d.opening + 1 for d in seed.values()), default=0)
                        cold = False

            if size == start_offset and seed is not None:
                return list(seed.values())

            try:
                delta_bytes = read_status_span_bytes(status_path, start_offset, size - start_offset, 0, cfg)
            except ReadLimitError as exc:
                suffix_msg = (
                    f"fm-status: {status_path}: unread suffix bytes {start_offset}..{size} is past the read limits; the open set is incomplete (checkpoint at byte {start_offset} kept)"
                    if not cold
                    else str(exc)
                )
                raise ReadLimitError(status_path, suffix_msg) from exc
            except StoreError:
                if not cold and cur and cur["fold_version"] == fold_sig:
                    return [DecisionState.from_dict(d) for d in cur["open_decisions"]]
                return []
            if len(delta_bytes) > 0:
                _record_open_decisions_probe(status_path, len(delta_bytes))
            delta_lines = delta_bytes.decode("utf-8", errors="surrogateescape").splitlines()
            new_map, _ = fold_decision_lines(
                delta_lines,
                cfg,
                seed,
                kind=resolved_kind,
                opening_seq_start=opening_seq,
            )
            items = list(new_map.values())

            if not self.readonly and can_save and _reader_identity_unchanged(status_path, ident):
                def _save(conn: sqlite3.Connection) -> None:
                    if not _status_file_is(status_path, ident, pinned_fd=pinned_fd, pinned_st=pinned_st):
                        return
                    c = self._load_status_cursor_tx(conn, task_id)
                    self._rebind_cursor_identity(c, ident)
                    c["fold_version"] = fold_sig
                    c["fold_offset"] = size
                    c["open_decisions"] = [d.to_dict() for d in items]
                    self._save_status_cursor_tx(conn, c)

                self._with_tx(_save)
            return items
        finally:
            if pinned_fd is not None:
                os.close(pinned_fd)

    def status_current_line(self, status_path: str, kind: str = "") -> str:
        cfg = ClassifyConfig.from_env()
        items = self.status_fold_whole(status_path, kind)
        if items:
            last = items[-1]
            return f"{last.verb} [key={last.key}]: {last.note}"
        decl, _ = self.status_declared_wait(status_path)
        if decl:
            return decl
        _prev, latest = self.status_last_line(status_path, want_prev=False)
        return latest

    def status_last_line(self, status_path: str, *, want_prev: bool = False) -> tuple[str, str]:
        cfg = ClassifyConfig.from_env()
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return "", ""
        if not want_prev:
            tail = read_status_tail_lines(status_path, cfg.event_window_lines, cfg)
            prev, latest, found = _scan_latest_and_prev_events(tail, cfg)
            if found or len(tail) < cfg.event_window_lines:
                return prev, latest
            if os.environ.get("FM_STATUS_EVENT_SCAN_TAIL", "0") == "1":
                win_lines = read_status_tail_lines(status_path, 0, cfg)
                prev, latest, _ = _scan_latest_and_prev_events(win_lines, cfg)
                return prev, latest
        whole_bytes, _, _ = read_status_whole_bytes(status_path, cfg)
        all_lines = whole_bytes.decode("utf-8", errors="surrogateescape").splitlines()
        prev, latest, _ = _scan_latest_and_prev_events(all_lines, cfg)
        return prev, latest

    def _status_declared_wait_counted(self, status_path: str, cfg: ClassifyConfig) -> tuple[Optional[str], bool, int]:
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return None, False, 0
        tail = read_status_tail_lines(status_path, cfg.event_window_lines, cfg)
        decl, resolved = _declared_wait_from_lines(tail, cfg)
        if resolved:
            return decl, True, len(tail)
        if os.environ.get("FM_STATUS_EVENT_SCAN_TAIL", "0") == "1":
            _ident, size, _ = file_identity_and_size(status_path)
            start = max(0, size - cfg.window_bytes)
            if start == 0:
                span = read_status_span_bytes(status_path, 0, size, 0, cfg)
            else:
                raw = read_status_span_bytes(status_path, start - 1, size - start + 1, 0, cfg)
                nl = raw.find(b"\n")
                span = raw[nl + 1 :] if nl >= 0 else b""
            span_lines = span.decode("utf-8", errors="surrogateescape").splitlines()
            decl, _ = _declared_wait_from_lines(span_lines, cfg)
            return decl, True, len(tail) + len(span_lines)
        whole_bytes, _, _ = read_status_whole_bytes(status_path, cfg)
        all_lines = whole_bytes.decode("utf-8", errors="surrogateescape").splitlines()
        decl, _ = _declared_wait_from_lines(all_lines, cfg)
        return decl, True, len(tail) + len(all_lines)

    def status_declared_wait(self, status_path: str) -> tuple[Optional[str], bool]:
        cfg = ClassifyConfig.from_env()
        decl, resolved, _ = self._status_declared_wait_counted(status_path, cfg)
        return decl, resolved

    def _try_cached_wait_identity(
        self,
        status_path: str,
        task_id: str,
        ident: str,
        size: int,
        cfg: ClassifyConfig,
        *,
        pinned_fd: Optional[int] = None,
        pinned_st: Optional[os.stat_result] = None,
        can_save: bool = True,
    ) -> Optional[tuple[str, int]]:
        if self.readonly:
            return None
        cur = self._with_tx(lambda conn: self._load_status_cursor_tx(conn, task_id))
        cache = cur.get("wait_identity")
        if not isinstance(cache, dict):
            return None
        try:
            fid = str(cache.get("fid", ""))
            end = int(cache["end"])
            opener = int(cache["opener"])
            line_len = int(cache["len"])
            ck = int(cache["sum"])
            verb = str(cache["verb"])
            key = str(cache["key"])
            row_sum = int(cache["row_sum"])
        except (KeyError, TypeError, ValueError):
            return None
        if _wait_identity_row_sum(fid, end, opener, line_len, ck, verb, key) != row_sum:
            return None
        if not key or fid != ident or size < end or opener < 0 or line_len < 0 or opener + line_len >= end:
            return None
        if size > cfg.read_limit_bytes and opener <= size - cfg.read_limit_bytes:
            return None
        decl, _, decl_walked = self._status_declared_wait_counted(status_path, cfg)
        if not decl or status_line_verb(decl) != verb or (status_decision_key(decl, "") or "") != key:
            return None
        check_start = opener - 1 if opener > 0 else 0
        check_len = opener + line_len + 1 - check_start
        try:
            probe = read_status_span_bytes(status_path, check_start, check_len, 0, cfg)
        except StoreError:
            return None
        if not probe.endswith(b"\n"):
            return None
        if opener > 0 and not probe.startswith(b"\n"):
            return None
        line_bytes = probe[opener - check_start : opener - check_start + line_len]
        if _posix_cksum(line_bytes) != ck:
            return None
        walked = decl_walked + 1
        if size > end:
            try:
                delta = read_status_span_bytes(status_path, end, size - end, 0, cfg)
            except StoreError:
                return None
            delta_lines = delta.splitlines()
            walked += len(delta_lines)
            for raw_ln in delta_lines:
                ln = raw_ln.decode("utf-8", errors="surrogateescape")
                if not ln.strip() or not status_line_is_event(ln, cfg):
                    continue
                v = status_line_verb(ln)
                k = status_decision_key(ln, "") or ""
                if v == cfg.resolve_verb:
                    if k == key:
                        return None
                    continue
                if v != verb or k != key:
                    return None
            if delta.endswith(b"\n") and can_save and _reader_identity_unchanged(status_path, ident):
                def _upd(conn: sqlite3.Connection) -> None:
                    if not _status_file_is(status_path, ident, pinned_fd=pinned_fd, pinned_st=pinned_st):
                        return
                    c = self._load_status_cursor_tx(conn, task_id)
                    if c["file_ident"] != fid:
                        return
                    c["wait_identity"] = {
                        "fid": fid,
                        "end": size,
                        "opener": opener,
                        "len": line_len,
                        "sum": ck,
                        "verb": verb,
                        "key": key,
                        "row_sum": _wait_identity_row_sum(fid, size, opener, line_len, ck, verb, key),
                    }
                    self._save_status_cursor_tx(conn, c)

                self._with_tx(_upd)
        return f"{key}:{ck}:{opener}", walked

    def status_declared_wait_identity_with_ticks(self, status_path: str) -> tuple[Optional[str], int]:
        """Compute canonical `<key>:<cksum>:<offset>` identity and line-walk count."""
        cfg = ClassifyConfig.from_env()
        scan_tail = os.environ.get("FM_STATUS_EVENT_SCAN_TAIL", "0") == "1"
        task_id = self._task_id_for_path(status_path)
        if not scan_tail:
            st = _lstat_regular_or_missing(status_path)
            if st is None:
                return None, 0
            whole_bytes, _ident, _mtime = read_status_whole_bytes(status_path, cfg)
            if not whole_bytes:
                return None, 0
            numbered: list[tuple[int, bytes, str]] = []
            pos = 0
            for raw_line in whole_bytes.splitlines(keepends=True):
                raw_no_eol = raw_line[:-1] if raw_line.endswith(b"\n") else raw_line
                line_s = raw_no_eol.decode("utf-8", errors="surrogateescape")
                numbered.append((pos, raw_no_eol, line_s))
                pos += len(raw_line)
            lines_only = [ln for _, _, ln in numbered]
            decl, _ = _declared_wait_from_lines(lines_only, cfg)
            walked = len(lines_only)
            if not decl:
                return None, walked
            want_verb = status_line_verb(decl)
            want_key = status_decision_key(decl, "") or ""
            first_off = -1
            first_raw = b""
            for off, raw_b, line in reversed(numbered):
                walked += 1
                if not line.strip() or not status_line_is_event(line, cfg):
                    continue
                v = status_line_verb(line)
                k = status_decision_key(line, "") or ""
                if first_off < 0:
                    if v == cfg.resolve_verb:
                        continue
                    if v != want_verb:
                        return None, walked
                    first_off = off
                    first_raw = raw_b
                    if not want_key:
                        break
                    continue
                if v == cfg.resolve_verb:
                    if k == want_key:
                        break
                    continue
                if v == want_verb and k == want_key:
                    first_off = off
                    first_raw = raw_b
                    continue
                break
            if first_off < 0:
                return None, walked
            ck = _posix_cksum(first_raw)
            return f"{want_key or '-'}:{ck}:{first_off}", walked

        # FM_STATUS_EVENT_SCAN_TAIL=1: pin inode across scan + save, try cache first, then walk.
        pin = _open_status_pin(status_path)
        if pin is None:
            return None, 0
        pinned_fd, pinned_st = pin
        try:
            ident, size, _mtime = file_identity_and_size(status_path)
            if size == 0:
                return None, 0
            can_save = _status_file_is(status_path, ident, pinned_fd=pinned_fd, pinned_st=pinned_st)
            cached = self._try_cached_wait_identity(
                status_path,
                task_id,
                ident,
                size,
                cfg,
                pinned_fd=pinned_fd,
                pinned_st=pinned_st,
                can_save=can_save,
            )
            if cached is not None:
                return cached

            floor = max(0, size - cfg.read_limit_bytes)
            end = size
            want_verb = ""
            want_key = ""
            first_off = -1
            first_raw = b""
            ended = False
            closed = False
            first_chunk = True
            walked = 0

            while not closed and end > 0:
                if end <= floor:
                    return None, walked
                start = max(floor, end - cfg.window_bytes)
                if start == 0:
                    chunk = read_status_span_bytes(status_path, 0, end, 0, cfg)
                    chunk_base = 0
                else:
                    raw = read_status_span_bytes(status_path, start - 1, end - start + 1, 0, cfg)
                    nl = raw.find(b"\n")
                    if nl < 0:
                        chunk = b""
                        chunk_base = end
                    else:
                        chunk = raw[nl + 1 :]
                        chunk_base = (start - 1) + nl + 1

                if first_chunk:
                    ended = chunk.endswith(b"\n")
                    decl_lines = chunk.decode("utf-8", errors="surrogateescape").splitlines()
                    tail_slice = decl_lines[-cfg.event_window_lines :]
                    walked += len(tail_slice)
                    decl, resolved = _declared_wait_from_lines(tail_slice, cfg)
                    if not resolved:
                        walked += len(decl_lines)
                        decl, _ = _declared_wait_from_lines(decl_lines, cfg)
                    if not decl:
                        return None, walked
                    want_verb = status_line_verb(decl)
                    want_key = status_decision_key(decl, "") or ""
                    first_chunk = False

                numbered_c: list[tuple[int, bytes, str]] = []
                pos = chunk_base
                for raw_line in chunk.splitlines(keepends=True):
                    raw_no_eol = raw_line[:-1] if raw_line.endswith(b"\n") else raw_line
                    line_s = raw_no_eol.decode("utf-8", errors="surrogateescape")
                    numbered_c.append((pos, raw_no_eol, line_s))
                    pos += len(raw_line)

                for off, raw_b, line in reversed(numbered_c):
                    walked += 1
                    if not line.strip() or not status_line_is_event(line, cfg):
                        continue
                    v = status_line_verb(line)
                    k = status_decision_key(line, "") or ""
                    if first_off < 0:
                        if v == cfg.resolve_verb:
                            continue
                        if v != want_verb:
                            return None, walked
                        first_off = off
                        first_raw = raw_b
                        if not want_key:
                            closed = True
                            break
                        continue
                    if v == cfg.resolve_verb:
                        if k == want_key:
                            closed = True
                            break
                        continue
                    if v == want_verb and k == want_key:
                        first_off = off
                        first_raw = raw_b
                        continue
                    closed = True
                    break

                next_end = chunk_base if chunk else start
                if next_end == 0:
                    closed = True
                    break
                end = next_end

            if first_off < 0 or not closed:
                return None, walked
            if size > cfg.read_limit_bytes and first_off <= size - cfg.read_limit_bytes:
                return None, walked
            ck = _posix_cksum(first_raw)
            if not self.readonly and want_key and ended and ident and can_save and _reader_identity_unchanged(status_path, ident):
                def _save_wid(conn: sqlite3.Connection) -> None:
                    if not _status_file_is(status_path, ident, pinned_fd=pinned_fd, pinned_st=pinned_st):
                        return
                    c = self._load_status_cursor_tx(conn, task_id)
                    self._rebind_cursor_identity(c, ident)
                    c["wait_identity"] = {
                        "fid": ident,
                        "end": size,
                        "opener": first_off,
                        "len": len(first_raw),
                        "sum": ck,
                        "verb": want_verb,
                        "key": want_key,
                        "row_sum": _wait_identity_row_sum(ident, size, first_off, len(first_raw), ck, want_verb, want_key),
                    }
                    self._save_status_cursor_tx(conn, c)

                self._with_tx(_save_wid)
            return f"{want_key or '-'}:{ck}:{first_off}", walked
        finally:
            if pinned_fd is not None:
                os.close(pinned_fd)

    def status_declared_wait_identity(self, status_path: str) -> Optional[str]:
        wid, _ = self.status_declared_wait_identity_with_ticks(status_path)
        return wid

    def status_has_open_needs_decision(self, status_path: str, run_id: Optional[str] = None) -> bool:
        try:
            items = self.status_fold_whole(status_path)
        except StoreError:
            return False
        if run_id is not None and not run_id:
            return False
        for d in items:
            if d.verb != "needs-decision":
                continue
            if run_id is None:
                return True
            if d.key.startswith(f"nm-{run_id}-") and len(d.key) > len(f"nm-{run_id}-"):
                return True
        return False

    def status_home_appends_covers(self, status_path: str, start: int, end: int) -> bool:
        """True if every byte in [start, end) is covered by recorded home appends for same file identity."""
        if start < 0 or start >= end:
            return False
        task_id = self._task_id_for_path(status_path)
        try:
            ident, _, _ = file_identity_and_size(status_path)
        except StoreError:
            return False

        def _q(conn: sqlite3.Connection) -> bool:
            rows = conn.execute(
                "SELECT file_ident, start_byte, end_byte FROM status_home_appends WHERE task_id = ? ORDER BY start_byte ASC",
                (task_id,),
            ).fetchall()
            covered = start
            for r in rows:
                r_id = r["file_ident"]
                if r_id and r_id != ident and not device_shifted(r_id, ident):
                    continue
                rs = int(r["start_byte"])
                re_ = int(r["end_byte"])
                if re_ <= covered:
                    continue
                if rs > covered:
                    break
                covered = re_
                if covered >= end:
                    return True
            return covered >= end

        return bool(self._with_ro(_q, default=False))

    def status_home_appends_record(self, status_path: str, start: int, end: int) -> None:
        if start < 0 or end <= start:
            return
        task_id = self._task_id_for_path(status_path)
        ident, _, _ = file_identity_and_size(status_path)

        def _tx(conn: sqlite3.Connection) -> None:
            existing = [
                (int(r["start_byte"]), int(r["end_byte"]), r["file_ident"])
                for r in conn.execute(
                    "SELECT start_byte, end_byte, file_ident FROM status_home_appends WHERE task_id = ?",
                    (task_id,),
                )
            ]
            # Drop stale ranges from a rotated/different inode.
            merged: list[tuple[int, int]] = []
            for s_b, e_b, f_id in existing:
                if not f_id or f_id == ident or device_shifted(f_id, ident):
                    merged.append((s_b, e_b))
            merged.append((start, end))
            merged.sort()
            coalesced: list[tuple[int, int]] = []
            for s_b, e_b in merged:
                if coalesced and s_b <= coalesced[-1][1]:
                    coalesced[-1] = (coalesced[-1][0], max(coalesced[-1][1], e_b))
                else:
                    coalesced.append((s_b, e_b))
            conn.execute("DELETE FROM status_home_appends WHERE task_id = ?", (task_id,))
            conn.executemany(
                "INSERT INTO status_home_appends(task_id, file_ident, start_byte, end_byte) VALUES(?, ?, ?, ?)",
                [(task_id, ident, s_b, e_b) for s_b, e_b in coalesced],
            )

        self._with_tx(_tx)

    def status_scan_signals(
        self,
        *,
        consumer: str = "watcher",
        exclude_path: str = "",
    ) -> list[dict[str, Any]]:
        """Scan *.status and *.turn-ended for unreported changes relative to DB cursors."""
        cfg = ClassifyConfig.from_env()
        try:
            entries = sorted(os.listdir(self.state_dir))
        except OSError:
            return []

        def _read_db_state(conn: sqlite3.Connection) -> tuple[dict[str, sqlite3.Row], dict[str, list[tuple[str, int, int]]], dict[str, str]]:
            cur_map = {
                r["task_id"]: r
                for r in conn.execute("SELECT * FROM status_cursors")
            }
            app_map: dict[str, list[tuple[str, int, int]]] = {}
            for r in conn.execute("SELECT task_id, file_ident, start_byte, end_byte FROM status_home_appends ORDER BY start_byte ASC"):
                app_map.setdefault(r["task_id"], []).append((r["file_ident"], int(r["start_byte"]), int(r["end_byte"])))
            turnend_sigs = {
                r["key"][len("turnend_sig:") :]: r["value_text"]
                for r in conn.execute("SELECT key, value_text FROM supervision_kv WHERE key LIKE 'turnend_sig:%'")
            }
            return cur_map, app_map, turnend_sigs

        cur_map, app_map, turnend_sigs = self._with_ro(_read_db_state, default=({}, {}, {}))
        results: list[dict[str, Any]] = []
        norm_excl = os.path.abspath(exclude_path) if exclude_path else ""
        stat_paths = [
            os.path.join(self.state_dir, n)
            for n in entries
            if not n.startswith(".")
            and n.endswith(".status")
            and (not norm_excl or os.path.abspath(os.path.join(self.state_dir, n)) != norm_excl)
        ]
        stat_cache = _os_stat_facts_batch(stat_paths)

        for name in entries:
            if name.startswith("."):
                continue
            full = os.path.join(self.state_dir, name)
            if norm_excl and os.path.abspath(full) == norm_excl:
                continue
            if name.endswith(".status"):
                task_id = name[:-7]
                cached = stat_cache.get(full)
                sig = compute_observed_signature(full, _cached=cached)
                row = cur_map.get(task_id)
                rep_col = "daemon_reported_sig" if consumer == "daemon" else ("hb_reported_sig" if consumer == "heartbeat" else "watcher_reported_sig")
                seen_col = "daemon_seen_offset" if consumer == "daemon" else ("hb_surfaced_offset" if consumer == "heartbeat" else "watcher_seen_offset")
                rec_sig = row[rep_col] if row is not None else ""
                rec_off = int(row[seen_col]) if row is not None else 0
                rec_ident = row["file_ident"] if row is not None else ""

                if consumer == "heartbeat":
                    try:
                        ident, size, _ = file_identity_and_size(full, _cached=cached)
                        same = bool(rec_ident) and (rec_ident == ident or device_shifted(rec_ident, ident))
                        off = rec_off if (same and rec_off <= size) else 0
                        if off >= size:
                            continue
                    except StoreError:
                        ident, size, off = "", 0, 0
                    results.append(
                        {
                            "kind": "status",
                            "task_id": task_id,
                            "path": full,
                            "sig": sig,
                            "seen_offset": off,
                            "reported_matches": rec_sig == sig or _signature_differs_only_by_device(rec_sig, sig),
                        }
                    )
                    continue

                if rec_sig == sig or _signature_differs_only_by_device(rec_sig, sig):
                    if _signature_differs_only_by_device(rec_sig, sig) and not self.readonly:
                        try:
                            cur_fi = file_identity_and_size(full, _cached=cached)[0]
                        except StoreError:
                            cur_fi = ""
                        self.status_commit_signal(full, sig, consumer=consumer, file_ident=cur_fi)
                        if consumer == "watcher" and row is not None and _signature_differs_only_by_device(row["hb_reported_sig"], sig):
                            self.status_commit_signal(full, sig, consumer="heartbeat", file_ident=cur_fi)
                    elif consumer == "watcher" and not self.readonly and row is not None and _signature_differs_only_by_device(row["hb_reported_sig"], sig):
                        try:
                            cur_fi = file_identity_and_size(full, _cached=cached)[0]
                        except StoreError:
                            cur_fi = ""
                        self.status_commit_signal(full, sig, consumer="heartbeat", file_ident=cur_fi)
                    continue
                # Check if growth since classified offset is wholly home-appended (watcher/daemon).
                eff_off = 0
                try:
                    ident, size, _ = file_identity_and_size(full, _cached=cached)
                    same = bool(rec_ident) and (rec_ident == ident or device_shifted(rec_ident, ident))
                    eff_off = rec_off if (same and rec_off <= size) else 0
                    if eff_off < size and (same or not rec_ident):
                        ranges = app_map.get(task_id, [])
                        covered = eff_off
                        for r_id, s_b, e_b in ranges:
                            if r_id and r_id != ident and not device_shifted(r_id, ident):
                                continue
                            if e_b <= covered:
                                continue
                            if s_b > covered:
                                break
                            covered = e_b
                        if covered >= size:
                            continue
                except StoreError:
                    pass
                results.append(
                    {
                        "kind": "status",
                        "task_id": task_id,
                        "path": full,
                        "sig": sig,
                        "seen_offset": eff_off,
                        "reported_matches": False,
                    }
                )
            elif name.endswith(".turn-ended") and consumer == "watcher":
                task_id = name[: -len(".turn-ended")]
                sig_te = compute_nonstatus_sig(full)
                if not sig_te:
                    continue
                if turnend_sigs.get(task_id) == sig_te:
                    continue
                results.append(
                    {
                        "kind": "turn-ended",
                        "task_id": task_id,
                        "path": full,
                        "sig": sig_te,
                        "seen_offset": 0,
                        "reported_matches": False,
                    }
                )
        return results

    def status_commit_signal(
        self,
        path: str,
        sig: str = "",
        *,
        consumer: str = "watcher",
        endpoint: Optional[int] = None,
        file_ident: str = "",
    ) -> None:
        name = os.path.basename(path)
        now = self.clock.now_int()
        eff_sig = sig
        eff_ident = file_ident
        if not name.endswith(".turn-ended") and endpoint is not None:
            if not eff_sig:
                cur_ident, _, _ = file_identity_and_size(path)
                if eff_ident and eff_ident != cur_ident and not device_shifted(eff_ident, cur_ident):
                    raise StoreError(f"status identity mismatch on signal commit for {path}")
                eff_ident = cur_ident
                eff_sig = compute_observed_signature(path, size_override=endpoint, ident_override=cur_ident)
            elif not eff_ident:
                try:
                    eff_ident, _, _ = file_identity_and_size(path)
                except StoreError:
                    pass

        def _tx(conn: sqlite3.Connection) -> None:
            if name.endswith(".turn-ended"):
                if not eff_sig:
                    return
                task_id = name[: -len(".turn-ended")]
                conn.execute(
                    "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
                    (f"turnend_sig:{task_id}", eff_sig, now),
                )
                return
            task_id = name[:-7] if name.endswith(".status") else name
            c = self._load_status_cursor_tx(conn, task_id)
            if eff_ident:
                self._rebind_cursor_identity(c, eff_ident)
            consumers = [part.strip() for part in consumer.split(",") if part.strip()] or ["watcher"]
            for cons in consumers:
                if cons == "daemon":
                    if eff_sig:
                        c["daemon_reported_sig"] = eff_sig
                    if endpoint is not None:
                        c["daemon_seen_offset"] = endpoint
                elif cons == "heartbeat":
                    if eff_sig:
                        c["hb_reported_sig"] = eff_sig
                    if endpoint is not None:
                        c["hb_surfaced_offset"] = endpoint
                else:
                    if eff_sig:
                        c["watcher_reported_sig"] = eff_sig
                    if endpoint is not None:
                        c["watcher_seen_offset"] = endpoint
            self._save_status_cursor_tx(conn, c)

        self._with_tx(_tx)

    def status_scan_heartbeat(self) -> list[dict[str, Any]]:
        return self.status_scan_signals(consumer="heartbeat")

    def status_seen_check(
        self,
        path: str,
        *,
        consumer: str = "watcher",
        sig: str = "",
        reported_only: bool = False,
    ) -> bool:
        """True when path is currently covered (reported sig matches or home_appends covers growth)."""
        name = os.path.basename(path)
        if name.endswith(".turn-ended"):
            tid = name[: -len(".turn-ended")]
            want_sig = sig or compute_nonstatus_sig(path)
            if not want_sig:
                return False
            rec = self._with_ro(
                lambda conn: conn.execute("SELECT value_text FROM supervision_kv WHERE key = ?", (f"turnend_sig:{tid}",)).fetchone(),
                default=None,
            )
            return rec is not None and rec["value_text"] == want_sig
        tid = name[:-7] if name.endswith(".status") else name
        want_sig = sig or compute_observed_signature(path)
        if not want_sig:
            return False
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, tid), default=None)
        if not cur:
            return False
        rep_key = "daemon_reported_sig" if consumer == "daemon" else ("hb_reported_sig" if consumer == "heartbeat" else "watcher_reported_sig")
        seen_key = "daemon_seen_offset" if consumer == "daemon" else ("hb_surfaced_offset" if consumer == "heartbeat" else "watcher_seen_offset")
        rec_sig = str(cur.get(rep_key, ""))
        if rec_sig == want_sig or _signature_differs_only_by_device(rec_sig, want_sig):
            return True
        if reported_only:
            return False
        if not name.endswith(".status"):
            return False
        if _lstat_regular_or_missing(path) is None:
            return False
        try:
            ident, size, _ = file_identity_and_size(path)
        except StoreError:
            return False
        rec_id = str(cur.get("file_ident", ""))
        rec_off = int(cur.get(seen_key, 0))
        if not rec_id or (rec_id != ident and not device_shifted(rec_id, ident)) or rec_off > size:
            rec_off = 0
        if rec_off < size:
            return self.status_home_appends_covers(path, rec_off, size)
        return False

    def status_mark_current(
        self,
        path: str,
        *,
        consumer: str = "watcher",
    ) -> None:
        """Record observed signature + full identity/size endpoint as seen & classified."""
        name = os.path.basename(path)
        if name.endswith(".turn-ended"):
            sig = compute_nonstatus_sig(path)
            if not sig:
                raise StoreError(f"cannot stat {path}")
            self.status_commit_signal(path, sig, consumer=consumer)
            return
        if _lstat_regular_or_missing(path) is None:
            raise StoreError(f"cannot stat regular {path}")
        ident, size, _ = file_identity_and_size(path)
        sig = compute_observed_signature(path)
        self.status_commit_signal(path, sig, consumer=consumer, endpoint=size, file_ident=ident)

    def status_retire_task(self, task_id: str, window_key: str = "") -> None:
        if not task_id:
            return

        def _tx(conn: sqlite3.Connection) -> None:
            conn.execute("DELETE FROM status_cursors WHERE task_id = ?", (task_id,))
            conn.execute("DELETE FROM status_home_appends WHERE task_id = ?", (task_id,))
            conn.execute("DELETE FROM secondmate_stall_monitors WHERE task_id = ?", (task_id,))
            if window_key:
                conn.execute("DELETE FROM window_timers WHERE window_key = ?", (window_key,))
            conn.execute("DELETE FROM window_timers WHERE task_id = ?", (task_id,))
            conn.execute(
                """
                DELETE FROM supervision_kv
                WHERE key IN (?, ?, ?, ?)
                """,
                (
                    f"turnend_sig:{task_id}",
                    f"secondmate_relaunch_bound:{task_id}",
                    f"session_launch_refused:{task_id}",
                    f"check_stopped:{task_id}",
                ),
            )
            conn.execute("DELETE FROM away_daemon_timers WHERE task_key = ?", (task_id,))
            if window_key:
                conn.execute("DELETE FROM away_daemon_timers WHERE task_key = ?", (window_key,))

        self._with_tx(_tx)

    def status_presentation_prepare(
        self,
        *,
        actor: str = "main",
        raw_rows: Sequence[str] = (),
        exclude_path: str = "",
    ) -> dict[str, Any]:
        """Snapshot status files safely outside DB lock contention and prepare drain sections."""
        cfg = ClassifyConfig.from_env()
        try:
            entries = sorted(os.listdir(self.state_dir))
        except OSError as exc:
            raise StoreError(f"cannot read state dir: {exc}") from exc

        norm_excl = os.path.abspath(exclude_path) if exclude_path else ""
        excl_tid = self._task_id_for_path(exclude_path) if exclude_path else ""
        status_files = [
            e for e in entries
            if not e.startswith(".")
            and e.endswith(".status")
            and (not norm_excl or os.path.abspath(os.path.join(self.state_dir, e)) != norm_excl)
        ]
        def _load_prep(conn: sqlite3.Connection) -> tuple[dict[str, dict[str, Any]], bool]:
            c_map = {r["task_id"]: self._load_status_cursor_tx(conn, r["task_id"]) for r in conn.execute("SELECT * FROM status_cursors")}
            m_row = conn.execute("SELECT value_text FROM supervision_kv WHERE key = 'presentation_manifest_ready'").fetchone()
            return c_map, bool(m_row and m_row["value_text"] == "1")

        cursors, manifest_ready = self._with_ro(_load_prep, default=({}, False))
        prune_tasks = [excl_tid] if (excl_tid and excl_tid in cursors) else []

        # Build annotation manifest from raw_rows matching fm_wake_annotation_manifest.
        ann_modes: dict[str, str] = {}
        ann_order: list[str] = []
        for rline in raw_rows:
            flds = rline.split("\t")
            if len(flds) < 5 or flds[2] != "signal":
                continue
            skey = flds[3]
            if skey.endswith(".status"):
                tid = skey[:-7]
                mode = "direct"
            elif skey.endswith(".turn-ended"):
                tid = skey[: -len(".turn-ended")]
                mode = "historical"
            else:
                continue
            if not tid or not VALID_TASK_ID_RE.match(tid) or tid.startswith(".") or len(tid) > 64:
                continue
            fname = f"{tid}.status"
            if fname not in ann_modes:
                ann_order.append(fname)
                ann_modes[fname] = mode
            elif mode == "direct":
                ann_modes[fname] = "direct"

        # Capture consistent per-file snapshots first.
        snap_cache = _os_stat_facts_batch([os.path.join(self.state_dir, f) for f in status_files])
        snap_info: dict[str, tuple[str, int, int]] = {}
        for fname in status_files:
            tid = fname[:-7]
            p = os.path.join(self.state_dir, fname)
            try:
                if _lstat_regular_or_missing(p) is None:
                    continue
                ident, size, mtime = file_identity_and_size(p, _cached=snap_cache.get(p))
                snap_info[tid] = (ident, size, mtime)
            except UnsafePathError:
                continue
            except StoreError:
                return {"status": "read_failed"}

        unread_lines_out: list[tuple[str, str]] = []
        open_decisions_out: list[dict[str, str]] = []
        skipped_warnings: list[str] = []
        over_limit_annotations: list[dict[str, Any]] = []
        over_limit_ann_names: set[str] = set()
        annotations_out: list[str] = []
        cursor_updates: dict[str, dict[str, Any]] = {}
        backstop_candidates: list[dict[str, Any]] = []
        direct_tasks = {fname[:-7] for fname, md in ann_modes.items() if md == "direct"}

        for fname in ann_order:
            tid = fname[:-7]
            if tid not in snap_info:
                continue
            ident, end_size, _ = snap_info[tid]
            p = os.path.join(self.state_dir, fname)
            cur = cursors.get(tid, {})
            if ann_modes[fname] == "historical" and self.status_seen_check(p, consumer="watcher", reported_only=True):
                continue
            cur_id = cur.get("file_ident", "")
            if manifest_ready:
                off = int(cur.get("presentation_offset", 0)) if (cur and (cur_id == ident or device_shifted(cur_id, ident))) else 0
            else:
                try:
                    off = self.status_open_decisions_cursor_offset(p)
                except StoreError:
                    off = 0
            if off >= end_size:
                continue
            try:
                span = read_status_span_bytes(p, off, end_size - off, 0, cfg)
            except ReadLimitError:
                over_limit_annotations.append({"file": fname, "bytes": end_size - off})
                over_limit_ann_names.add(fname)
                continue
            except StoreError:
                continue
            nonblank = [ln for ln in span.decode("utf-8", errors="surrogateescape").splitlines() if ln.strip()]
            if not nonblank:
                continue
            last_ev = nonblank[-1].replace("\t", " ").replace("\r", " ")
            mode_tag = "; historical / not necessarily the triggering event" if ann_modes[fname] == "historical" else ""
            for ln in nonblank:
                ev = ln.replace("\t", " ").replace("\r", " ")
                pref = (
                    "wake annotation: latest wake-EVENT observed at drain, not current state"
                    if ev == last_ev
                    else "wake annotation: unread wake-EVENT since last drain, not current state"
                )
                annotations_out.append(f"{pref}{mode_tag}: {fname}: {ev}")

        for tid, (ident, size, mtime) in sorted(snap_info.items()):
            p = os.path.join(self.state_dir, f"{tid}.status")
            fname = f"{tid}.status"
            cur = cursors.get(tid) or self._empty_cursor(tid)
            rec_id = cur["file_ident"]
            same_file = bool(rec_id) and (rec_id == ident or device_shifted(rec_id, ident))
            if manifest_ready:
                pres_off = int(cur["presentation_offset"]) if same_file and cur["presentation_offset"] <= size else 0
            else:
                try:
                    pres_off = self.status_open_decisions_cursor_offset(p)
                except StoreError:
                    return {"status": "read_failed"}
            backstop_off = int(cur["backstop_offset"]) if same_file and cur["backstop_offset"] <= size else 0

            # Track whether presentation_offset safely advances (direct annotation shown or unread line surfaced).
            pres_safe = tid in direct_tasks
            unread_over_limit = False

            if size > pres_off:
                try:
                    span = read_status_span_bytes(p, pres_off, size - pres_off, 0, cfg)
                    for ln in span.decode("utf-8", errors="surrogateescape").splitlines():
                        if _line_is_unread_surface(ln, cfg):
                            pres_safe = True
                            unread_lines_out.append((tid, ln))
                except ReadLimitError:
                    unread_over_limit = True
                    skipped_warnings.append(
                        f"fm-status: {fname} has unread status past the read limits; its presentation cursor stays at byte {pres_off} and the drain cannot show it"
                    )
                except (UnsafePathError, SpanOpenError):
                    continue
                except StoreError:
                    return {"status": "span_read_failed"}

            next_pres_off = size if (pres_safe and fname not in over_limit_ann_names and not unread_over_limit) else pres_off

            # Backstop candidate check for main actor (latest captain-relevant event beyond backstop_off).
            if actor == "main" and backstop_off < size:
                ev_line, ev_end = self._snapshot_latest_event_line(p, size, ident, mtime, cfg)
                if ev_line and ev_end > backstop_off and status_is_captain_relevant(ev_line, cfg):
                    ev_verb = status_line_verb(ev_line)
                    skip_dec = False
                    if ev_verb in ("needs-decision", "blocked"):
                        dk = status_decision_key(ev_line, "default", is_c_locale=cfg.is_c_locale)
                        if dk:
                            skip_dec = True
                    if not skip_dec:
                        backstop_candidates.append(
                            {
                                "task": tid,
                                "ident": ident,
                                "event": ev_line,
                                "endpoint": ev_end,
                            }
                        )

            # Incremental open-decisions fold over delta since fold_offset.
            resolved_kind = status_kind(p)
            fold_sig = cfg.fold_signature_for_kind(resolved_kind)
            fold_off = 0
            seed: Optional[dict[str, DecisionState]] = None
            opening_seq = 0
            cold = True
            if same_file and cur["fold_version"] == fold_sig and 0 <= cur["fold_offset"] <= size:
                if cur["fold_offset"] == 0:
                    boundary_ok = True
                else:
                    try:
                        boundary_ok = read_status_span_bytes(p, cur["fold_offset"] - 1, 1, 0, cfg) == b"\n"
                    except StoreError:
                        boundary_ok = False
                if boundary_ok:
                    fold_off = int(cur["fold_offset"])
                    seed = {d["key"]: DecisionState.from_dict(d) for d in cur["open_decisions"]}
                    opening_seq = max((d.opening + 1 for d in seed.values()), default=0)
                    cold = False

            try:
                if fold_off == size and seed is not None:
                    new_map = seed
                else:
                    delta = read_status_span_bytes(p, fold_off, size - fold_off, 0, cfg)
                    if len(delta) > 0:
                        _record_open_decisions_probe(p, len(delta))
                    new_map, _ = fold_decision_lines(
                        delta.decode("utf-8", errors="surrogateescape").splitlines(),
                        cfg,
                        seed,
                        kind=resolved_kind,
                        opening_seq_start=opening_seq,
                    )
                for d in new_map.values():
                    open_decisions_out.append(
                        {"task": tid, "key": d.key, "verb": d.verb, "note": d.note}
                    )
                cursor_updates[tid] = {
                    "file_ident": ident,
                    "presentation_offset": next_pres_off,
                    "fold_version": fold_sig,
                    "fold_offset": size,
                    "open_decisions": [d.to_dict() for d in new_map.values()],
                }
            except ReadLimitError:
                if not cold:
                    skipped_warnings.append(
                        f"fm-status: {p}: unread suffix bytes {fold_off}..{size} is past the read limits; the open set is incomplete (checkpoint at byte {fold_off} kept)"
                    )
                skipped_warnings.append(f"fm-status: {fname} is past the read limits; its open decisions cannot be shown and it is skipped")
                if next_pres_off != pres_off or not same_file:
                    cursor_updates[tid] = {
                        "file_ident": ident,
                        "presentation_offset": next_pres_off,
                    }
            except (UnsafePathError, SpanOpenError):
                continue
            except StoreError:
                return {"status": "span_read_failed"}

        return {
            "status": "ok",
            "snapshot": [[tid, ident, size] for tid, (ident, size, _m) in sorted(snap_info.items())],
            "annotations": annotations_out,
            "unread": unread_lines_out,
            "open_decisions": open_decisions_out,
            "over_limit_annotations": over_limit_annotations,
            "skipped": skipped_warnings,
            "backstop_candidates": backstop_candidates,
            "cursor_updates": cursor_updates,
            "prune_tasks": prune_tasks,
        }

    def _snapshot_latest_event_line(
        self,
        status_path: str,
        endpoint: int,
        expected_ident: str,
        expected_mtime: int,
        cfg: ClassifyConfig,
    ) -> tuple[str, int]:
        """Return (last_nonblank_line, exact_end_byte) matching status_snapshot_latest_event."""
        if endpoint <= 0:
            return "", 0
        start = endpoint - 65536 if endpoint > 65536 else 0
        try:
            data = read_status_span_bytes(status_path, start, endpoint - start, 0, cfg)
            post_ident, post_size, post_mtime = file_identity_and_size(status_path)
        except StoreError:
            return "", 0
        if post_ident != expected_ident or post_size != endpoint or post_mtime != expected_mtime:
            return "", 0
        pos = start
        first_skipped = False
        latest = ""
        latest_end = 0
        for raw_ln in data.splitlines(keepends=True):
            line_end = pos + len(raw_ln)
            pos = line_end
            if start > 0 and not first_skipped:
                first_skipped = True
                continue
            decoded = raw_ln.rstrip(b"\r\n").decode("utf-8", errors="surrogateescape")
            if decoded.strip():
                latest = decoded
                latest_end = line_end
        return latest, latest_end

    def status_cursor_offset(self, status_path: str, kind: str = "presentation") -> int:
        tid = self._task_id_for_path(status_path)
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return 0
        ident, size, _ = file_identity_and_size(status_path)

        def _q(conn: sqlite3.Connection) -> tuple[Optional[dict[str, Any]], bool]:
            row = conn.execute("SELECT 1 FROM status_cursors WHERE task_id = ?", (tid,)).fetchone()
            c = self._load_status_cursor_tx(conn, tid) if row else None
            m_row = conn.execute("SELECT value_text FROM supervision_kv WHERE key = 'presentation_manifest_ready'").fetchone()
            return c, bool(m_row and m_row["value_text"] == "1")

        cur, manifest_ready = self._with_ro(_q, default=(None, False))
        if kind != "backstop" and not manifest_ready:
            return self.status_open_decisions_cursor_offset(status_path)
        if not cur:
            return 0
        rec_id = cur["file_ident"]
        if not rec_id or (rec_id != ident and not device_shifted(rec_id, ident)):
            return 0
        col = "backstop_offset" if kind == "backstop" else "presentation_offset"
        val = int(cur[col])
        return val if val <= size else 0

    def status_seen_info(self, status_path: str, consumer: str = "watcher") -> dict[str, Any]:
        tid = self._task_id_for_path(status_path)
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, tid), default=self._empty_cursor(tid))
        if consumer == "daemon":
            off = int(cur["daemon_seen_offset"])
            sig = cur["daemon_reported_sig"]
        elif consumer == "heartbeat":
            off = int(cur["hb_surfaced_offset"])
            sig = cur["hb_reported_sig"]
        else:
            off = int(cur["watcher_seen_offset"])
            sig = cur["watcher_reported_sig"]
        rec_id = str(cur["file_ident"])
        if _lstat_regular_or_missing(status_path) is None:
            off = 0
        else:
            try:
                ident, size, _ = file_identity_and_size(status_path)
            except StoreError:
                off = 0
            else:
                if not rec_id or (rec_id != ident and not device_shifted(rec_id, ident)) or off > size:
                    off = 0
        return {"seen_offset": off, "reported_sig": sig, "file_ident": rec_id}

    def status_snapshot_all(self, *, exclude_path: str = "") -> list[tuple[str, int, str]]:
        try:
            entries = sorted(os.listdir(self.state_dir))
        except OSError as exc:
            raise StoreError(f"cannot read state dir: {exc}") from exc
        norm_excl = os.path.abspath(exclude_path) if exclude_path else ""
        stat_paths = [
            os.path.join(self.state_dir, n)
            for n in entries
            if not n.startswith(".")
            and n.endswith(".status")
            and (not norm_excl or os.path.abspath(os.path.join(self.state_dir, n)) != norm_excl)
        ]
        snap_cache = _os_stat_facts_batch(stat_paths)
        out: list[tuple[str, int, str]] = []
        for name in entries:
            if name.startswith(".") or not name.endswith(".status"):
                continue
            full = os.path.join(self.state_dir, name)
            if norm_excl and os.path.abspath(full) == norm_excl:
                continue
            try:
                st = _lstat_regular_or_missing(full)
            except UnsafePathError:
                continue
            if st is None:
                continue
            ident, size, _ = file_identity_and_size(full, _cached=snap_cache.get(full))
            out.append((name[:-7], size, ident))
        return out

    def status_unread_surface_for_file(
        self,
        status_path: str,
        captured_end: Optional[int] = None,
    ) -> list[str]:
        cfg = ClassifyConfig.from_env()
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            return []
        ident, size, _ = file_identity_and_size(status_path)
        end = min(captured_end, size) if captured_end is not None else size
        off = self.status_cursor_offset(status_path, kind="presentation")
        if end <= off:
            return []
        span = read_status_span_bytes(status_path, off, end - off, 0, cfg)
        return [
            ln
            for ln in span.decode("utf-8", errors="surrogateescape").splitlines()
            if _line_is_unread_surface(ln, cfg)
        ]

    def _empty_cursor(self, tid: str) -> dict[str, Any]:
        return {
            "task_id": tid,
            "file_ident": "",
            "presentation_offset": 0,
            "backstop_offset": 0,
            "fold_version": OPEN_DECISIONS_FOLD_VERSION,
            "fold_offset": 0,
            "open_decisions": [],
            "wait_identity": None,
            "watcher_seen_offset": 0,
            "watcher_reported_sig": "",
            "hb_surfaced_offset": 0,
            "hb_reported_sig": "",
            "daemon_seen_offset": 0,
            "daemon_reported_sig": "",
        }

    def status_presentation_commit(
        self,
        cursor_updates: dict[str, dict[str, Any]],
        backstop_updates: Optional[dict[str, int]] = None,
        prune_tasks: Optional[Sequence[str]] = None,
    ) -> None:
        backstops = backstop_updates or {}
        pruned = tuple(t for t in (prune_tasks or ()) if t and t not in cursor_updates)

        def _tx(conn: sqlite3.Connection) -> None:
            conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('presentation_manifest_ready', '1', ?)",
                (self.clock.now_int(),),
            )
            for ptid in pruned:
                conn.execute("DELETE FROM status_cursors WHERE task_id = ?", (ptid,))
            for tid, upd in cursor_updates.items():
                c = self._load_status_cursor_tx(conn, tid)
                if "file_ident" in upd:
                    self._rebind_cursor_identity(c, str(upd["file_ident"]))
                if "presentation_offset" in upd:
                    c["presentation_offset"] = int(upd["presentation_offset"])
                if "fold_version" in upd and "fold_offset" in upd:
                    c["fold_version"] = str(upd["fold_version"])
                    c["fold_offset"] = int(upd["fold_offset"])
                if "open_decisions" in upd:
                    c["open_decisions"] = list(upd["open_decisions"])
                if tid in backstops:
                    c["backstop_offset"] = max(c["backstop_offset"], int(backstops[tid]))
                self._save_status_cursor_tx(conn, c)
            for tid, b_off in backstops.items():
                if tid not in cursor_updates:
                    c = self._load_status_cursor_tx(conn, tid)
                    c["backstop_offset"] = max(c["backstop_offset"], int(b_off))
                    self._save_status_cursor_tx(conn, c)

        self._with_tx(_tx)

    def status_checkpoint_carry(self, live_path: str, copy_path: str, live_ident: str) -> None:
        """Carry live log's open-decisions checkpoint onto copy_path's store when verified."""
        if not live_ident:
            return
        if _lstat_regular_or_missing(copy_path) is None:
            return
        cfg = ClassifyConfig.from_env()
        live_state = os.path.dirname(live_path) or self.state_dir
        live_store = self if os.path.abspath(live_state) == os.path.abspath(self.state_dir) else SupervisionStore(live_state, readonly=True)
        live_tid = self._task_id_for_path(live_path)
        cur = live_store._with_ro(lambda conn: live_store._load_status_cursor_tx(conn, live_tid), default=None)
        if not cur:
            return
        expected_sig = cfg.fold_signature_for_kind(status_kind(live_path))
        if cur["fold_version"] != expected_sig or cur["file_ident"] != live_ident:
            return
        try:
            now_ident, _, _ = file_identity_and_size(live_path)
            if now_ident != live_ident:
                return
            copy_ident, copy_size, _ = file_identity_and_size(copy_path)
        except StoreError:
            return
        off = int(cur["fold_offset"])
        if off > copy_size or not copy_ident:
            return
        if off > 0:
            try:
                if read_status_span_bytes(copy_path, off - 1, 1, 0, cfg) != b"\n":
                    return
            except StoreError:
                return
        copy_tid = self._task_id_for_path(copy_path)
        copy_state = os.path.dirname(copy_path) or self.state_dir
        copy_store = SupervisionStore(copy_state, readonly=False)

        def _save_copy(conn: sqlite3.Connection) -> None:
            c = copy_store._load_status_cursor_tx(conn, copy_tid)
            copy_store._rebind_cursor_identity(c, copy_ident)
            c["fold_version"] = expected_sig
            c["fold_offset"] = off
            c["open_decisions"] = list(cur["open_decisions"])
            copy_store._save_status_cursor_tx(conn, c)

        copy_store._with_tx(_save_copy)

    def status_open_decisions_cursor_offset(self, status_path: str) -> int:
        """Read-only offset check matching legacy status_open_decisions_cursor_offset."""
        cfg = ClassifyConfig.from_env()
        st = _lstat_regular_or_missing(status_path)
        if st is None:
            raise StoreError(f"missing or symlink status path: {status_path}")
        tid = self._task_id_for_path(status_path)
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, tid), default=None)
        cur_ident, size, _ = file_identity_and_size(status_path)
        if not cur_ident:
            raise StoreError(f"empty identity for {status_path}")
        if not cur:
            return 0
        expected_sig = cfg.fold_signature_for_kind(status_kind(status_path))
        rec_ident = cur["file_ident"]
        off = int(cur["fold_offset"])
        if cur["fold_version"] != expected_sig or not rec_ident or (rec_ident != cur_ident and not device_shifted(rec_ident, cur_ident)) or off > size:
            return 0
        if off > 0:
            try:
                prev = read_status_span_bytes(status_path, off - 1, 1, 0, cfg)
            except StoreError as exc:
                raise StoreError(f"boundary check failed for {status_path}") from exc
            if prev != b"\n":
                return 0
        return off

    def status_commit_snapshot_rows(
        self,
        rows: Sequence[tuple[str, int, str]],
        backstops: Optional[dict[str, int]] = None,
    ) -> None:
        """Verified presentation commit matching status_commit_presentation_snapshot."""
        verified_updates: dict[str, dict[str, Any]] = {}
        for tid, endpoint, ident in rows:
            if endpoint < 0 or not ident:
                raise StoreError(f"invalid presentation row for {tid}")
            p = os.path.join(self.state_dir, f"{tid}.status")
            if _lstat_regular_or_missing(p) is None:
                raise StoreError(f"missing or symlink status path: {p}")
            cur_ident, size, _ = file_identity_and_size(p)
            if cur_ident != ident or endpoint > size:
                raise StoreError(f"status snapshot mismatch for {tid}")
            verified_updates[tid] = {"file_ident": ident, "presentation_offset": endpoint}
        self.status_presentation_commit(verified_updates, backstops)

    def status_append_self_announced(self, status_path: str, lines: Sequence[str]) -> int:
        """Append lines atomically under home lock, record owned byte range, and advance cursor when safe.

        Returns 0 (appended & self-announced), 1 (appended, left for watcher), 2 (append failed).
        """
        cfg = ClassifyConfig.from_env()
        task_id = self._task_id_for_path(status_path)
        script_dir = os.path.dirname(os.path.abspath(__file__))
        append_bin = os.path.join(script_dir, "fm-status-append.sh")
        stamp_epoch = self.clock.now_int()
        stamped_lines = [status_stamp_line(ln, stamp_epoch) for ln in lines]

        pre_size: Optional[int] = None
        pre_ident = ""
        try:
            st = _lstat_regular_or_missing(status_path)
            if st is not None:
                pre_ident, pre_size, _ = file_identity_and_size(status_path)
            else:
                pre_size = 0
        except StoreError:
            pre_size = None

        res = subprocess.run([append_bin, status_path, *stamped_lines], capture_output=True, text=True, check=False)
        if res.returncode != 0:
            if res.stderr:
                sys.stderr.write(res.stderr)
            return 2

        if pre_size is None:
            return 1
        try:
            post_ident, post_size, _ = file_identity_and_size(status_path)
        except StoreError:
            return 1
        if pre_ident and post_ident != pre_ident:
            return 1

        appended_bytes = sum(len(ln.encode("utf-8")) + 1 for ln in stamped_lines)
        if post_size != pre_size + appended_bytes:
            return 1

        self.status_home_appends_record(status_path, pre_size, post_size)
        cur = self._with_ro(lambda conn: self._load_status_cursor_tx(conn, task_id), default=self._empty_cursor(task_id))
        classified = int(cur["watcher_seen_offset"]) if cur["file_ident"] in ("", post_ident) or device_shifted(cur["file_ident"], post_ident) else 0
        if classified != pre_size:
            try:
                folded = self.status_open_decisions_cursor_offset(status_path)
            except StoreError:
                folded = 0
            if folded != pre_size or classified >= pre_size:
                return 1
            try:
                lag = read_status_span_bytes(status_path, classified, pre_size - classified, 0, cfg).decode("utf-8", errors="surrogateescape")
            except StoreError:
                return 1
            for ln in lag.splitlines():
                if not ln.strip():
                    continue
                if status_line_verb(ln) not in ("needs-decision", "blocked"):
                    return 1
                raw_k, _ = _declared_decision_key_from_unstamped(status_line_unstamped(ln))
                if raw_k is None or not SLUG_RE.match(raw_k):
                    return 1
        try:
            span = read_status_span_bytes(status_path, classified, post_size - classified, 0, cfg).decode("utf-8", errors="surrogateescape")
        except StoreError:
            return 1
        actionable, _, _ = span_first_actionable(span.splitlines(), cfg)
        if actionable:
            return 1
        sig = compute_observed_signature(status_path)
        self.status_commit_signal(status_path, sig, consumer="watcher", endpoint=post_size, file_ident=post_ident)
        return 0

    # -----------------------------------------------------------------------
    # Domain 6: timers (KV, pane staleness, churn, autoarm, secondmate, away)
    # -----------------------------------------------------------------------

    def _legacy_kv_get(self, key: str) -> Optional[str]:
        fname = LEGACY_KV_KEY_TO_FILE.get(key)
        if fname:
            txt = _read_regular_text(os.path.join(self.state_dir, fname))
            if txt is not None:
                if fname in LEGACY_FLAG_FILE_TO_KV:
                    return txt.strip() or "1"
                return txt.strip()
        elif key.startswith("seen_procevent:"):
            txt = _read_regular_text(os.path.join(self.state_dir, f".seen-procevent-{key[len('seen_procevent:'):]}"))
            if txt is not None:
                return txt.strip() or "1"
        return None

    def timers_kv_get(self, key: str) -> Optional[str]:
        if self._db_absent_in_readonly():
            return self._legacy_kv_get(key)

        def _q(conn: sqlite3.Connection) -> Optional[str]:
            r = conn.execute("SELECT value_text FROM supervision_kv WHERE key = ?", (key,)).fetchone()
            return r["value_text"] if r is not None else None

        return self._with_ro(_q, default=None)

    def timers_kv_set(self, key: str, value: str) -> None:
        now = self.clock.now_int()
        self._with_tx(
            lambda conn: conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
                (key, value, now),
            )
        )

    def timers_kv_del(self, key: str) -> None:
        self._with_tx(lambda conn: conn.execute("DELETE FROM supervision_kv WHERE key = ?", (key,)))

    def timers_kv_get_batch(self, keys: Sequence[str]) -> dict[str, Optional[str]]:
        if not keys:
            return {}
        if self._db_absent_in_readonly():
            return {k: self._legacy_kv_get(k) for k in keys}

        def _q(conn: sqlite3.Connection) -> dict[str, Optional[str]]:
            ph = ",".join("?" for _ in keys)
            rows = {
                r["key"]: r["value_text"]
                for r in conn.execute(f"SELECT key, value_text FROM supervision_kv WHERE key IN ({ph})", list(keys))
            }
            return {k: rows.get(k) for k in keys}

        return self._with_ro(_q, default={k: None for k in keys})

    def timers_kv_set_batch(self, mapping: dict[str, Optional[str]]) -> None:
        now = self.clock.now_int()

        def _tx(conn: sqlite3.Connection) -> None:
            for k, v in mapping.items():
                if v is None:
                    conn.execute("DELETE FROM supervision_kv WHERE key = ?", (k,))
                else:
                    conn.execute(
                        "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
                        (k, str(v), now),
                    )

        self._with_tx(_tx)

    POLL_KV_KEYS: tuple[str, ...] = (
        "prelude_deferred",
        "prelude_progress",
        "idle_reap_next",
        "typesafe_health_next",
        "memory_health_next",
        "lavish_auto_retire_next",
        "open_loops_started",
        "open_loops_surfaced",
        "open_loops_resurfaced",
        "open_loops_stale_surfaced",
        "secondmate_liveness_tick",
        "github_accounting_start_failed",
        "seen_memory_health",
        "watch_late_signals",
        "check_sweep_resume",
        "last_check",
        "heartbeat_streak",
        "last_heartbeat",
        "reboot_recovery_tick",
    )

    @staticmethod
    def _kv_row_base_ts(value_text: str, updated_at: int) -> int:
        txt = value_text.strip()
        if txt.isdigit():
            return int(txt)
        if txt.startswith("{"):
            try:
                parsed = json.loads(txt)
                ua = parsed.get("updated_at") if isinstance(parsed, dict) else None
                if isinstance(ua, int) or (isinstance(ua, str) and ua.isdigit()):
                    return int(ua)
            except (json.JSONDecodeError, ValueError, TypeError):
                pass
        return int(updated_at)

    @classmethod
    def _kv_row_age(cls, value_text: str, updated_at: int, now: int) -> int:
        ts = cls._kv_row_base_ts(value_text, updated_at)
        return max(0, now - ts) if ts <= now else 999999

    def _legacy_kv_base_ts(self, key: str) -> int:
        fname = LEGACY_KV_KEY_TO_FILE.get(key)
        if not fname and key == "claude_autoarm_epoch":
            fname = ".claude-autoarm-epoch"
        if not fname:
            return -1
        fpath = os.path.join(self.state_dir, fname)
        st = _lstat_regular_or_missing(fpath)
        if st is None:
            return -1
        txt = (_read_regular_text(fpath) or "").strip()
        return int(txt) if txt.isdigit() else int(st.st_mtime)

    def _legacy_kv_age(self, key: str, now: int) -> int:
        ts = self._legacy_kv_base_ts(key)
        if ts < 0:
            return 999999
        return max(0, now - ts) if ts <= now else 999999

    def timers_kv_age(self, key: str) -> int:
        now = self.clock.now_int()
        if self._db_absent_in_readonly():
            return self._legacy_kv_age(key, now)

        def _q(conn: sqlite3.Connection) -> int:
            r = conn.execute("SELECT value_text, updated_at FROM supervision_kv WHERE key = ?", (key,)).fetchone()
            if r is None:
                return 999999
            return self._kv_row_age(r["value_text"], int(r["updated_at"]), now)

        return int(self._with_ro(_q, default=999999))

    def timers_poll_snapshot(self) -> dict[str, Any]:
        """Read-only watcher poll snapshot: fixed timer KVs, ages, wake flags, recovery flag."""
        now = self.clock.now_int()
        keys = self.POLL_KV_KEYS
        if self._db_absent_in_readonly():
            kv = {k: self._legacy_kv_get(k) for k in keys}
            ts_map = {k: self._legacy_kv_base_ts(k) for k in keys}
            ages = {k: (max(0, now - ts_map[k]) if 0 <= ts_map[k] <= now else 999999) for k in keys}
            has_mh = False
            has_pe = False
            has_rows = False
            read_err = False
            try:
                for row in _read_legacy_wake_rows_ro(self.state_dir):
                    has_rows = True
                    if row["kind"] == "check":
                        if row["wake_key"].startswith("memory-health"):
                            has_mh = True
                        if row["wake_key"].startswith("procevent:"):
                            has_pe = True
            except StoreError:
                read_err = True
            has_rec = (
                has_rows
                or read_err
                or _lstat_regular_or_missing(os.path.join(self.state_dir, ".watcher-down")) is not None
            )
            return {
                "kv": kv,
                "ages": ages,
                "ts": ts_map,
                "has_memory_health_wake": has_mh,
                "has_procevent_wake": has_pe,
                "has_recovery": has_rec,
            }

        def _q(conn: sqlite3.Connection) -> dict[str, Any]:
            ph = ",".join("?" for _ in keys)
            kv: dict[str, Optional[str]] = {k: None for k in keys}
            ages: dict[str, int] = {k: 999999 for k in keys}
            ts_map: dict[str, int] = {k: -1 for k in keys}
            for r in conn.execute(
                f"SELECT key, value_text, updated_at FROM supervision_kv WHERE key IN ({ph})",
                list(keys),
            ):
                k = r["key"]
                v = r["value_text"]
                kv[k] = v
                ts = self._kv_row_base_ts(v, int(r["updated_at"]))
                ts_map[k] = ts if ts <= now else -1
                ages[k] = max(0, now - ts) if ts <= now else 999999
            has_mh = (
                conn.execute(
                    "SELECT 1 FROM wake_queue WHERE kind = 'check' AND wake_key LIKE 'memory-health%' LIMIT 1"
                ).fetchone()
                is not None
            )
            has_pe = (
                conn.execute(
                    "SELECT 1 FROM wake_queue WHERE kind = 'check' AND wake_key LIKE 'procevent:%' LIMIT 1"
                ).fetchone()
                is not None
            )
            has_rows = conn.execute("SELECT 1 FROM wake_queue LIMIT 1").fetchone() is not None
            rec_row = self._read_recovery_row(conn)
            if rec_row is None:
                has_rec = has_rows
            else:
                st = rec_row["status"]
                ph_val = rec_row["phase"]
                gen = rec_row["generation"]
                valid = (
                    st in ("pending", "announced", "acked")
                    and ph_val in ("downtime", "handling")
                    and bool(gen)
                    and bool(SLUG_RE.match(gen))
                )
                has_rec = (not valid) or st in ("pending", "announced") or (st == "acked" and has_rows)
            return {
                "kv": kv,
                "ages": ages,
                "ts": ts_map,
                "has_memory_health_wake": has_mh,
                "has_procevent_wake": has_pe,
                "has_recovery": has_rec,
            }

        return self._with_ro(
            _q,
            default={
                "kv": {k: None for k in keys},
                "ages": {k: 999999 for k in keys},
                "ts": {k: -1 for k in keys},
                "has_memory_health_wake": False,
                "has_procevent_wake": False,
                "has_recovery": False,
            },
        )

    def timers_kv_touch(self, key: str, value: Optional[str] = None) -> int:
        now = self.clock.now_int()
        val = value if value is not None else str(now)
        self._with_tx(
            lambda conn: conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
                (key, val, now),
            )
        )
        return now

    def timers_window_reset(self, window_key: str) -> None:
        self._with_tx(lambda conn: conn.execute("DELETE FROM window_timers WHERE window_key = ?", (window_key,)))

    def timers_autoarm_claim_open(self, grace: int = 300) -> bool:
        return bool(self._with_ro(lambda conn: self._autoarm_claim_open_tx(conn, grace), default=False))

    def timers_autoarm_ledger_read(self) -> Optional[dict[str, Any]]:
        if self._db_absent_in_readonly():
            txt = _read_regular_text(os.path.join(self.state_dir, ".claude-autoarm-epoch"))
            if txt is not None:
                return _parse_autoarm_epoch_txt(txt, self.clock.now_int())
            return None
        return self._with_ro(self._autoarm_record_dict, default=None)

    def timers_autoarm_midturn_healthy(self, lock_pid: str, recovery_gen: str = "") -> bool:
        if not lock_pid.isdigit():
            return False

        def _q(conn: sqlite3.Connection) -> tuple[Optional[dict[str, Any]], str]:
            notified = conn.execute("SELECT 1 FROM supervision_kv WHERE key = 'claude_autoarm_failure_notified'").fetchone()
            alarmed = conn.execute("SELECT 1 FROM supervision_kv WHERE key = 'claude_autoarm_failure_alarmed'").fetchone()
            if notified is not None or alarmed is not None:
                return None, ""
            rrow = self._read_recovery_row(conn)
            rgen = str(rrow["generation"]) if rrow is not None else ""
            return self._autoarm_record_dict(conn), rgen

        rec, db_gen = self._with_ro(_q, default=(None, ""))
        want_gen = recovery_gen or db_gen
        if not rec or not want_gen or rec.get("outcome") != "rewake":
            return False
        if str(rec.get("session_pid", "")) != lock_pid or str(rec.get("recovery_generation", "")) != want_gen:
            return False
        if not self.pid_inspector.alive(int(lock_pid)):
            return False
        beat_m = self._beacon_mtime()
        if beat_m is None:
            return False
        return int(rec.get("updated_at", 0)) >= beat_m

    def timers_autoarm_claim_next(self, pid: int, grace: int = 300) -> dict[str, Any]:
        identity = self.pid_inspector.identity(pid)
        if not identity:
            raise StoreError("cannot compute pid identity", exit_code=1)

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            if self._autoarm_claim_open_tx(conn, grace):
                return {"status": "open"}
            prev = self._autoarm_record_dict(conn) or {}
            prev_refused_rec = prev.get("recovery_generation", "") if prev.get("outcome") == "refused" else ""
            gen = int(prev.get("epoch", 0)) + 1 if str(prev.get("epoch", "")).isdigit() else 1
            now = self.clock.now_int()
            new_rec = {
                "epoch": gen,
                "owner_pid": pid,
                "outcome": "arming",
                "updated_at": now,
                "identity": identity,
                "session_pid": "",
                "recovery_generation": "",
            }
            conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('claude_autoarm_epoch', ?, ?)",
                (json.dumps(new_rec), now),
            )
            return {
                "status": "claimed",
                "epoch": gen,
                "previous_refused_recovery": prev_refused_rec,
            }

        return self._with_tx(_tx)

    def timers_autoarm_write_owned(
        self,
        gen: int,
        pid: int,
        outcome: str,
        *,
        marker_key: str = "",
        session_pid: str = "",
        recovery_gen: str = "",
    ) -> int:
        """Write terminal outcome while still owning `gen`. Returns 0=ok, 2=superseded."""
        def _tx(conn: sqlite3.Connection) -> int:
            rec = self._autoarm_record_dict(conn)
            if not rec or int(rec.get("epoch", 0)) != gen or int(rec.get("owner_pid", 0)) != pid:
                return 2
            now = self.clock.now_int()
            new_rec = {
                "epoch": gen,
                "owner_pid": pid,
                "outcome": outcome,
                "updated_at": now,
                "identity": rec.get("identity", ""),
                "session_pid": session_pid,
                "recovery_generation": recovery_gen,
            }
            conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('claude_autoarm_epoch', ?, ?)",
                (json.dumps(new_rec), now),
            )
            if marker_key:
                conn.execute(
                    "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, '1', ?)",
                    (marker_key, now),
                )
            return 0

        return int(self._with_tx(_tx))

    def timers_autoarm_still_owner(self, gen: int, pid: int) -> bool:
        def _q(conn: sqlite3.Connection) -> bool:
            rec = self._autoarm_record_dict(conn)
            return bool(rec and int(rec.get("epoch", 0)) == gen and int(rec.get("owner_pid", 0)) == pid)

        return bool(self._with_ro(_q, default=False))

    def timers_failure_episode_reset(self, *, expected_gen: Optional[int] = None, expected_pid: Optional[int] = None) -> int:
        def _tx(conn: sqlite3.Connection) -> int:
            if expected_gen is not None and expected_pid is not None:
                rec = self._autoarm_record_dict(conn)
                if not rec or int(rec.get("epoch", 0)) != expected_gen or int(rec.get("owner_pid", 0)) != expected_pid:
                    return 2
            conn.execute(
                "DELETE FROM supervision_kv WHERE key IN ('turnend_claude_blocks', 'claude_autoarm_failure_notified', 'claude_autoarm_failure_alarmed')"
            )
            return 0

        return int(self._with_tx(_tx))

    def timers_evaluate_pane(
        self,
        window_key: str,
        task_id: str,
        pane_hash: str,
        *,
        stale_warn_secs: int = 300,
    ) -> dict[str, Any]:
        """Update window_timers pane hash and same-hash count atomically; return full row state."""
        now = self.clock.now_int()

        def _nonneg_int(val: Any) -> Optional[int]:
            if isinstance(val, bool):
                return None
            if isinstance(val, int) and val >= 0:
                return val
            if isinstance(val, str) and val.strip().isdigit():
                return int(val.strip())
            return None

        def _row_dict(
            row: sqlite3.Row,
            action: str,
            stale_age: int,
            changed: bool,
            count: Optional[int] = None,
        ) -> dict[str, Any]:
            shc = _nonneg_int(row["same_hash_count"])
            wed = _nonneg_int(row["wedge_escalations"])
            pfg = _nonneg_int(row["paused_flag"])
            return {
                "action": action,
                "changed": changed,
                "now": now,
                "window_key": row["window_key"],
                "task_id": task_id,
                "pane_hash": pane_hash,
                "stale_marker": row["stale_marker"],
                "stale_since": _nonneg_int(row["stale_since"]),
                "stale_age": stale_age,
                "same_hash_count": count if count is not None else (shc if shc is not None else 0),
                "wedge_escalations": wed if wed is not None else 0,
                "paused_flag": pfg if pfg is not None else 0,
                "paused_rechecked_at": row["paused_rechecked_at"],
                "paused_resurfaced_scope": row["paused_resurfaced_scope"],
                "paused_resurfaced_at": row["paused_resurfaced_at"],
                "writing_since": row["writing_since"],
                "writing_resurfaced_at": row["writing_resurfaced_at"],
                "waiting_resurfaced_scope": row["waiting_resurfaced_scope"],
                "waiting_resurfaced_at": row["waiting_resurfaced_at"],
                "dead_reported": row["dead_reported"],
                "churn_since": row["churn_since"],
            }

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            row = conn.execute("SELECT * FROM window_timers WHERE window_key = ?", (window_key,)).fetchone()
            if row is None:
                conn.execute(
                    """
                    INSERT INTO window_timers(
                      window_key, task_id, pane_hash, same_hash_count, stale_marker,
                      stale_since, wedge_escalations, churn_since, writing_since,
                      writing_resurfaced_at, waiting_resurfaced_scope, waiting_resurfaced_at,
                      dead_reported, paused_flag, paused_rechecked_at, paused_resurfaced_scope, paused_resurfaced_at
                    ) VALUES (?, ?, ?, 0, '', NULL, 0, NULL, NULL, NULL, NULL, NULL, NULL, 0, NULL, NULL, NULL)
                    """,
                    (window_key, task_id, pane_hash),
                )
                return {
                    "action": "active",
                    "changed": True,
                    "now": now,
                    "window_key": window_key,
                    "task_id": task_id,
                    "pane_hash": pane_hash,
                    "stale_marker": "",
                    "stale_since": None,
                    "stale_age": 0,
                    "same_hash_count": 0,
                    "wedge_escalations": 0,
                    "paused_flag": 0,
                    "paused_rechecked_at": None,
                    "paused_resurfaced_scope": None,
                    "paused_resurfaced_at": None,
                    "writing_since": None,
                    "writing_resurfaced_at": None,
                    "waiting_resurfaced_scope": None,
                    "waiting_resurfaced_at": None,
                    "dead_reported": None,
                    "churn_since": None,
                }

            prev_hash = row["pane_hash"]
            if prev_hash != pane_hash:
                conn.execute(
                    "UPDATE window_timers SET task_id = ?, pane_hash = ?, same_hash_count = 0 WHERE window_key = ?",
                    (task_id, pane_hash, window_key),
                )
                return _row_dict(row, "changed", 0, True, count=0)

            stale_since = _nonneg_int(row["stale_since"])
            shc = _nonneg_int(row["same_hash_count"])
            count = (shc if shc is not None else 0) + 1
            conn.execute(
                "UPDATE window_timers SET task_id = ?, same_hash_count = ? WHERE window_key = ?",
                (task_id, count, window_key),
            )
            age = max(0, now - stale_since) if stale_since is not None else 0
            action = "stale" if stale_since is not None and age >= stale_warn_secs else "aging"
            return _row_dict(row, action, age, False, count=count)

        return self._with_tx(_tx)

    _WINDOW_TIMER_FIELDS = frozenset(
        (
            "pane_hash",
            "same_hash_count",
            "stale_marker",
            "stale_since",
            "wedge_escalations",
            "churn_since",
            "writing_since",
            "writing_resurfaced_at",
            "waiting_resurfaced_scope",
            "waiting_resurfaced_at",
            "dead_reported",
            "paused_flag",
            "paused_rechecked_at",
            "paused_resurfaced_scope",
            "paused_resurfaced_at",
        )
    )

    def timers_window_mark(self, window_key: str, task_id: str, updates: dict[str, Any]) -> None:
        """Update arbitrary window_timers fields atomically (ensuring row exists)."""
        filtered = {k: v for k, v in updates.items() if k in self._WINDOW_TIMER_FIELDS}
        if not filtered:
            return

        def _tx(conn: sqlite3.Connection) -> None:
            row = conn.execute("SELECT 1 FROM window_timers WHERE window_key = ?", (window_key,)).fetchone()
            if row is None:
                conn.execute(
                    """
                    INSERT INTO window_timers(
                      window_key, task_id, pane_hash, same_hash_count, stale_marker,
                      stale_since, wedge_escalations, churn_since, writing_since,
                      writing_resurfaced_at, waiting_resurfaced_scope, waiting_resurfaced_at,
                      dead_reported, paused_flag, paused_rechecked_at, paused_resurfaced_scope, paused_resurfaced_at
                    ) VALUES (?, ?, '', 0, '', NULL, 0, NULL, NULL, NULL, NULL, NULL, NULL, 0, NULL, NULL, NULL)
                    """,
                    (window_key, task_id),
                )
            set_clause = ", ".join(f"{col} = ?" for col in filtered)
            params = list(filtered.values()) + [window_key]
            conn.execute(f"UPDATE window_timers SET {set_clause} WHERE window_key = ?", params)

        self._with_tx(_tx)

    def timers_window_get(self, window_key: str) -> Optional[dict[str, Any]]:
        def _q(conn: sqlite3.Connection) -> Optional[dict[str, Any]]:
            r = conn.execute("SELECT * FROM window_timers WHERE window_key = ?", (window_key,)).fetchone()
            return dict(r) if r is not None else None

        return self._with_ro(_q, default=None)

    def timers_secondmate_stall_eval(
        self,
        task_id: str,
        phase: str,
        *,
        row_text: str = "",
        row_key: str = "",
        threshold: int = 300,
        outcome: str = "",
    ) -> dict[str, Any]:
        """Two-phase seam for secondmate_wake_stall_tick."""
        now = self.clock.now_int()
        if phase == "plan":
            if not row_text:
                def _clear(conn: sqlite3.Connection) -> dict[str, Any]:
                    conn.execute("DELETE FROM secondmate_stall_monitors WHERE task_id = ?", (task_id,))
                    return {"action": "none"}

                return self._with_tx(_clear)

            parts = row_text.split("\t")
            if len(parts) < 5 or not parts[0].isdigit() or not parts[1].isdigit():
                return {"action": "none"}
            ep_s, seq_s = parts[0], parts[1]
            rkey = f"{ep_s}-{seq_s}"

            def _plan(conn: sqlite3.Connection) -> dict[str, Any]:
                mon = conn.execute(
                    "SELECT * FROM secondmate_stall_monitors WHERE task_id = ?", (task_id,)
                ).fetchone()
                acked: list[str] = list(json.loads(mon["acked_receipts_json"])) if mon is not None else []
                obs_at = int(mon["progress_at"]) if mon is not None and mon["progress_at"] is not None else None
                obs_key = mon["progress_row_key"] if mon is not None else None
                rung_key = mon["rung_row_key"] if mon is not None else None
                stalled_key = mon["stalled_row_key"] if mon is not None else None

                if obs_at is None or not obs_key or now < obs_at or obs_key != rkey:
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO secondmate_stall_monitors(
                          task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json
                        ) VALUES (?, ?, ?, NULL, NULL, ?)
                        """,
                        (task_id, now, rkey, json.dumps(acked)),
                    )
                    return {"action": "progress_reset", "row_key": rkey, "seq": seq_s}

                if stalled_key == rkey:
                    return {"action": "already_alerted", "row_key": rkey, "seq": seq_s}
                idle = max(0, now - obs_at)
                if idle < threshold:
                    return {"action": "below_threshold", "idle": idle, "row_key": rkey, "seq": seq_s}
                if rkey in acked:
                    conn.execute(
                        "UPDATE secondmate_stall_monitors SET stalled_row_key = ? WHERE task_id = ?",
                        (rkey, task_id),
                    )
                    return {"action": "acked_receipt", "row_key": rkey, "seq": seq_s}
                action = "probe_escalate" if rung_key == rkey else "probe_ring_or_escalate"
                return {"action": action, "row_key": rkey, "seq": seq_s, "idle": idle}

            return self._with_tx(_plan)

        if phase == "commit":
            def _commit(conn: sqlite3.Connection) -> dict[str, Any]:
                mon = conn.execute(
                    "SELECT * FROM secondmate_stall_monitors WHERE task_id = ?", (task_id,)
                ).fetchone()
                acked = list(json.loads(mon["acked_receipts_json"])) if mon is not None else []
                if outcome == "ringed":
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO secondmate_stall_monitors(
                          task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json
                        ) VALUES (?, ?, ?, ?, NULL, ?)
                        """,
                        (task_id, now, row_key, row_key, json.dumps(acked)),
                    )
                    return {"action": "ringed"}
                if outcome == "escalate":
                    seq_part = row_key.rsplit("-", 1)[-1]
                    notify_key = f"secondmate-wake-loop-{task_id}-{row_key}"
                    idle = max(0, now - int(mon["progress_at"])) if mon is not None and mon["progress_at"] is not None else 0
                    reason = f"check: secondmate wake-loop stalled: mate={task_id} row={seq_part} idle={idle}s"
                    existing = conn.execute(
                        "SELECT 1 FROM wake_queue WHERE kind = 'check' AND wake_key = ? LIMIT 1",
                        (notify_key,),
                    ).fetchone()
                    if existing is None:
                        self._recovery_publish_tx(conn, kind="downtime", source="append")
                        conn.execute(
                            "INSERT INTO wake_queue(epoch, kind, wake_key, payload) VALUES(?, 'check', ?, ?)",
                            (now, notify_key, reason),
                        )
                    if row_key not in acked:
                        acked.append(row_key)
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO secondmate_stall_monitors(
                          task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json
                        ) VALUES (?, ?, ?, ?, ?, ?)
                        """,
                        (
                            task_id,
                            int(mon["progress_at"]) if mon is not None and mon["progress_at"] is not None else now,
                            row_key,
                            mon["rung_row_key"] if mon is not None else None,
                            row_key,
                            json.dumps(acked),
                        ),
                    )
                    return {"action": "escalated", "notify_key": notify_key, "reason": reason}
                return {"action": "noop"}

            return self._with_tx(_commit)

        raise StoreError(f"invalid phase: {phase}", exit_code=2)

    def timers_budget_account(
        self, session_id: str, mode: str = "observe", charged_epoch: str = ""
    ) -> dict[str, Any]:
        """Account Claude turnend-guard continuation budget atomically in SQLite."""
        now = self.clock.now_int()

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            rec = self._autoarm_record_dict(conn) or {}
            current_epoch = str(rec.get("epoch", "")) if rec.get("epoch") else ""
            outcome = str(rec.get("outcome", ""))
            has_failure_notice = (
                conn.execute("SELECT 1 FROM supervision_kv WHERE key = 'claude_autoarm_failure_notified'").fetchone()
                is not None
            )
            bud_row = conn.execute("SELECT value_text FROM supervision_kv WHERE key = 'turnend_claude_blocks'").fetchone()
            old_data: dict[str, Any] = {}
            if bud_row is not None:
                try:
                    old_data = json.loads(bud_row["value_text"])
                except json.JSONDecodeError:
                    old_data = {}

            initialized = False
            charged = False
            count = 0
            if old_data and old_data.get("session") == session_id:
                count = int(old_data.get("count", 0))
                old_epoch = str(old_data.get("epoch", ""))
                if current_epoch and old_epoch == current_epoch:
                    if mode == "block" and charged_epoch != current_epoch:
                        count += 1
                        charged = True
                else:
                    count += 1
                    charged = True
            else:
                charged = True
                if outcome in ("failed", "failed-suppressed") and has_failure_notice and mode != "block":
                    initialized = True
                    charged = False
                    count = 0
                else:
                    count = 1

            conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('turnend_claude_blocks', ?, ?)",
                (json.dumps({"session": session_id, "count": count, "epoch": current_epoch}), now),
            )
            return {"count": count, "initialized_failure": initialized, "charged": charged, "current_epoch": current_epoch}

        return self._with_tx(_tx)

    def timers_terminal_alarm_claim(self, session_id: str, block_budget: int, grace: int) -> dict[str, Any]:
        """Atomically verify block budget + failure episode + inactive recovery and claim once-per-episode alarm."""
        now = self.clock.now_int()

        def _tx(conn: sqlite3.Connection) -> dict[str, Any]:
            if self._autoarm_claim_open_tx(conn, grace):
                return {"status": "open_claim"}
            alarmed = conn.execute("SELECT 1 FROM supervision_kv WHERE key = 'claude_autoarm_failure_alarmed'").fetchone()
            notified = conn.execute("SELECT 1 FROM supervision_kv WHERE key = 'claude_autoarm_failure_notified'").fetchone()
            rec = self._autoarm_record_dict(conn) or {}
            outcome = str(rec.get("outcome", ""))
            bud_row = conn.execute("SELECT value_text FROM supervision_kv WHERE key = 'turnend_claude_blocks'").fetchone()
            bud: dict[str, Any] = json.loads(bud_row["value_text"]) if bud_row is not None else {}
            if (
                alarmed is not None
                or notified is None
                or outcome not in ("failed", "failed-suppressed")
                or bud.get("session") != session_id
                or int(bud.get("count", 0)) <= block_budget
            ):
                return {"status": "ineligible"}
            conn.execute(
                "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('claude_autoarm_failure_alarmed', '1', ?)",
                (now,),
            )
            return {"status": "claimed"}

        return self._with_tx(_tx)

    def timers_away_note_seen(self, op: str, note_id: str = "", keep_ids: Optional[Sequence[str]] = None) -> bool:
        if op == "has":
            return bool(
                self._with_ro(
                    lambda conn: conn.execute("SELECT 1 FROM away_note_seen WHERE note_id = ?", (note_id,)).fetchone() is not None,
                    default=False,
                )
            )
        if op == "add":
            self._with_tx(lambda conn: conn.execute("INSERT OR IGNORE INTO away_note_seen(note_id) VALUES(?)", (note_id,)))
            return True
        if op == "clear":
            self._with_tx(lambda conn: conn.execute("DELETE FROM away_note_seen"))
            return True
        if op == "sync":
            kept = list(keep_ids or [])

            def _sync(conn: sqlite3.Connection) -> None:
                if not kept:
                    conn.execute("DELETE FROM away_note_seen")
                else:
                    ph = ",".join("?" for _ in kept)
                    conn.execute(f"DELETE FROM away_note_seen WHERE note_id NOT IN ({ph})", kept)

            self._with_tx(_sync)
            return True
        raise StoreError(f"invalid note-seen op: {op}", exit_code=2)

    def timers_away_note_seen_list(self) -> list[str]:
        return self._with_ro(
            lambda conn: [r["note_id"] for r in conn.execute("SELECT note_id FROM away_note_seen ORDER BY note_id ASC")],
            default=[],
        )

    def timers_away_pause_all(self) -> dict[str, dict[str, Any]]:
        def _q(conn: sqlite3.Connection) -> dict[str, dict[str, Any]]:
            return {
                r["task_key"]: dict(r)
                for r in conn.execute("SELECT * FROM away_daemon_timers")
            }

        return self._with_ro(_q, default={})

    def timers_away_overdue_forwarded(self, loop_id: str, identity: str, resurface_secs: int, item: str) -> bool:
        """True if this overdue loop identity was already forwarded within resurface_secs.

        Otherwise records the receipt, buffers item as an escalation in the same transaction, and returns False.
        """
        now = self.clock.now_int()

        def _tx(conn: sqlite3.Connection) -> bool:
            row = conn.execute(
                "SELECT identity, seen_at FROM away_overdue_forwarded WHERE loop_id = ?",
                (loop_id,),
            ).fetchone()
            if row is not None and row["identity"] == identity and (now - int(row["seen_at"])) < resurface_secs:
                return True
            conn.execute(
                "INSERT OR REPLACE INTO away_overdue_forwarded(loop_id, identity, seen_at) VALUES(?, ?, ?)",
                (loop_id, identity, now),
            )
            conn.execute(
                "INSERT INTO away_escalations(item, created_at, acked_unknown) VALUES(?, ?, 0)",
                (item, now),
            )
            return False

        return bool(self._with_tx(_tx))

    def timers_away_pause_get(self, task_key: str) -> Optional[dict[str, Any]]:
        def _q(conn: sqlite3.Connection) -> Optional[dict[str, Any]]:
            r = conn.execute("SELECT * FROM away_daemon_timers WHERE task_key = ?", (task_key,)).fetchone()
            return dict(r) if r is not None else None

        return self._with_ro(_q, default=None)

    def timers_away_pause_set(
        self,
        task_key: str,
        *,
        stale_since: Optional[int] = None,
        paused_since: Optional[int] = None,
        pause_until_due: Optional[int] = None,
    ) -> None:
        self._with_tx(
            lambda conn: conn.execute(
                "INSERT OR REPLACE INTO away_daemon_timers(task_key, stale_since, paused_since, pause_until_due) VALUES(?, ?, ?, ?)",
                (task_key, stale_since, paused_since, pause_until_due),
            )
        )

    def timers_away_pause_clear(self, task_key: str) -> None:
        self._with_tx(lambda conn: conn.execute("DELETE FROM away_daemon_timers WHERE task_key = ?", (task_key,)))

    def timers_away_escalate_add(self, item: str) -> None:
        now = self.clock.now_int()
        self._with_tx(
            lambda conn: conn.execute(
                "INSERT INTO away_escalations(item, created_at, acked_unknown) VALUES(?, ?, 0)",
                (item, now),
            )
        )

    def timers_away_escalate_prepare_flush(self) -> list[dict[str, Any]]:
        if self._db_absent_in_readonly():
            esc_text = _read_regular_text(os.path.join(self.state_dir, ".subsuper-escalations"))
            if esc_text is None:
                return []
            since_val = _read_regular_text(os.path.join(self.state_dir, ".subsuper-escalations.since"))
            since_ep = int(since_val.strip()) if since_val and since_val.strip().isdigit() else self.clock.now_int()
            out: list[dict[str, Any]] = []
            idx = 1
            for line in esc_text.splitlines():
                if line.strip():
                    out.append({"id": idx, "item": line.strip(), "created_at": since_ep, "acked_unknown": 0})
                    idx += 1
            return out

        def _q(conn: sqlite3.Connection) -> list[dict[str, Any]]:
            return [
                dict(r)
                for r in conn.execute("SELECT id, item, created_at, acked_unknown FROM away_escalations ORDER BY id ASC")
            ]

        return self._with_ro(_q, default=[])

    def timers_away_escalate_commit_flush(self, max_id: int) -> None:
        self._with_tx(lambda conn: conn.execute("DELETE FROM away_escalations WHERE id <= ?", (max_id,)))

    def timers_away_overdue_prune(self, keep_ids: Sequence[str]) -> None:
        kept = list(keep_ids)

        def _tx(conn: sqlite3.Connection) -> None:
            if not kept:
                conn.execute("DELETE FROM away_overdue_forwarded")
            else:
                ph = ",".join("?" for _ in kept)
                conn.execute(f"DELETE FROM away_overdue_forwarded WHERE loop_id NOT IN ({ph})", kept)

        self._with_tx(_tx)

    def timers_away_snapshot_artifacts(self) -> dict[str, Any]:
        def _q(conn: sqlite3.Connection) -> dict[str, Any]:
            escs = [
                dict(r)
                for r in conn.execute("SELECT item, created_at, acked_unknown FROM away_escalations ORDER BY id ASC")
            ]
            kv = {
                r["key"]: (r["value_text"], int(r["updated_at"]))
                for r in conn.execute(
                    "SELECT key, value_text, updated_at FROM supervision_kv WHERE key IN ('subsuper_escalations_since', 'subsuper_inject_wedged', 'subsuper_unknown_acked')"
                )
            }
            return {"escalations": escs, "kv": kv}

        return self._with_ro(_q, default={"escalations": [], "kv": {}})

    def timers_away_restore_artifacts(self, snap: dict[str, Any]) -> None:
        def _tx(conn: sqlite3.Connection) -> None:
            conn.execute("DELETE FROM away_escalations")
            conn.execute(
                "DELETE FROM supervision_kv WHERE key IN ('subsuper_escalations_since', 'subsuper_inject_wedged', 'subsuper_unknown_acked')"
            )
            for row in snap.get("escalations") or []:
                conn.execute(
                    "INSERT INTO away_escalations(item, created_at, acked_unknown) VALUES(?, ?, ?)",
                    (str(row["item"]), int(row["created_at"]), int(row.get("acked_unknown", 0))),
                )
            for k, pair in (snap.get("kv") or {}).items():
                if k in ("subsuper_escalations_since", "subsuper_inject_wedged", "subsuper_unknown_acked") and isinstance(pair, (list, tuple)) and len(pair) == 2:
                    conn.execute(
                        "INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)",
                        (k, str(pair[0]), int(pair[1])),
                    )

        self._with_tx(_tx)

    def timers_away_clear_session_artifacts(self) -> None:
        def _tx(conn: sqlite3.Connection) -> None:
            conn.execute("DELETE FROM away_escalations")
            conn.execute(
                "DELETE FROM supervision_kv WHERE key IN ('subsuper_escalations_since', 'subsuper_inject_wedged', 'subsuper_unknown_acked')"
            )

        self._with_tx(_tx)


# ---------------------------------------------------------------------------
# CLI Driver
# ---------------------------------------------------------------------------


def _default_state_dir() -> str:
    override = os.environ.get("FM_STATE_OVERRIDE")
    if override:
        return override
    script_dir = os.path.dirname(os.path.abspath(__file__))
    root = os.environ.get("FM_HOME") or os.environ.get("FM_ROOT_OVERRIDE") or os.path.dirname(script_dir)
    return os.path.join(root, "state")


def _build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="fm_supervision_store.py")
    sub = p.add_subparsers(dest="domain", required=True)

    # --- wake ---
    pw = sub.add_parser("wake")
    sw = pw.add_subparsers(dest="action", required=True)

    pa = sw.add_parser("append")
    pa.add_argument("--state", default="")
    pa.add_argument("--no-wait", action="store_true")
    pa.add_argument("--publish-recovery", default="downtime")
    pa.add_argument("--no-publish-recovery", action="store_true")
    pa.add_argument("--print-seq", action="store_true")
    pa.add_argument("kind")
    pa.add_argument("key")
    pa.add_argument("payload")

    pqk = sw.add_parser("queued-keys")
    pqk.add_argument("--state", default="")
    pqk.add_argument("--readonly", action="store_true")
    pqk.add_argument("kind")

    prq = sw.add_parser("rows-queued")
    prq.add_argument("--state", default="")
    prq.add_argument("--readonly", action="store_true")
    prq.add_argument("seqs", nargs="*")

    ppt = sw.add_parser("prune-task")
    ppt.add_argument("--state", default="")
    ppt.add_argument("task_id")
    ppt.add_argument("target", nargs="?", default="")

    poar = sw.add_parser("oldest-actionable-row")
    poar.add_argument("--state", default="")
    poar.add_argument("--readonly", action="store_true")

    plist = sw.add_parser("list")
    plist.add_argument("--state", default="")
    plist.add_argument("--readonly", action="store_true")
    plist.add_argument("--json", action="store_true")

    pcnt = sw.add_parser("count")
    pcnt.add_argument("--state", default="")
    pcnt.add_argument("--readonly", action="store_true")

    prk = sw.add_parser("remove-key")
    prk.add_argument("--state", default="")
    prk.add_argument("kind")
    prk.add_argument("key")

    # --- recovery ---
    pr = sub.add_parser("recovery")
    sr = pr.add_subparsers(dest="action", required=True)
    for act in ("publish", "arm-check", "reopen-announced", "begin-handling", "snapshot", "ack", "handover-snapshot", "handover-restore"):
        sub_r = sr.add_parser(act)
        sub_r.add_argument("--state", default="")
        sub_r.add_argument("--readonly", action="store_true")
        sub_r.add_argument("--json", action="store_true")
        sub_r.add_argument("--timeout", type=int, default=10000)
        if act == "publish":
            sub_r.add_argument("--kind", default="downtime")
            sub_r.add_argument("--source", default="watcher")
        elif act == "begin-handling":
            sub_r.add_argument("--expected-gen", default="")
        elif act == "ack":
            sub_r.add_argument("--generation", default="")
        elif act == "handover-restore":
            sub_r.add_argument("--token", required=True)
            sub_r.add_argument("--seq", type=int, required=True)

    # --- grant ---
    pg = sub.add_parser("grant")
    sg = pg.add_subparsers(dest="action", required=True)
    pga = sg.add_parser("activate")
    pga.add_argument("--state", default="")
    pga.add_argument("pid", type=int)
    pga.add_argument("generation")
    pgp = sg.add_parser("publish")
    pgp.add_argument("--state", default="")
    pgp.add_argument("generation")
    pgp.add_argument("seqs", nargs="+", type=int)
    pgr = sg.add_parser("release")
    pgr.add_argument("--state", default="")
    pgr.add_argument("generation")
    pgd = sg.add_parser("deactivate")
    pgd.add_argument("--state", default="")
    pgd.add_argument("pid", type=int)
    pgd.add_argument("generation")
    pgs = sg.add_parser("branch-scope")
    pgs.add_argument("--state", default="")
    pgs.add_argument("--readonly", action="store_true")
    pgs.add_argument("--heartbeat", action="store_true")
    pgs.add_argument("--afk", action="store_true")
    pgs.add_argument("--attended-host", action="store_true")
    pgo = sg.add_parser("branch-offer")
    pgo.add_argument("--state", default="")
    pgo.add_argument("--readonly", action="store_true")
    pgo.add_argument("--message", required=True)
    pgo.add_argument("--afk", action="store_true")
    pgo.add_argument("--attended-host", action="store_true")

    # --- drain ---
    pd = sub.add_parser("drain")
    sd = pd.add_subparsers(dest="action", required=True)
    pdp = sd.add_parser("present")
    pdp.add_argument("--state", default="")
    pdp.add_argument("--actor", default="main")
    pdp.add_argument("--reemit", action="store_true")
    pdp.add_argument("--grace", type=int, default=300)
    pdp.add_argument("--timeout", type=int, default=10000)

    pdq = sd.add_parser("queued")
    pdq.add_argument("--state", default="")
    pdq.add_argument("--readonly", action="store_true")
    pdq.add_argument("--json", action="store_true")

    pdc = sd.add_parser("pending-count")
    pdc.add_argument("--state", default="")
    pdc.add_argument("--readonly", action="store_true")
    pdc.add_argument("--actor", default="main")

    pdm = sd.add_parser("main-unpresented")
    pdm.add_argument("--state", default="")
    pdm.add_argument("--readonly", action="store_true")

    pdmr = sd.add_parser("main-rows")
    pdmr.add_argument("--state", default="")
    pdmr.add_argument("--readonly", action="store_true")

    pdbor = sd.add_parser("begin-overdue-recovery")
    pdbor.add_argument("--state", default="")

    pdhr = sd.add_parser("hold-read")
    pdhr.add_argument("--state", default="")
    pdhr.add_argument("--readonly", action="store_true")

    pdhs = sd.add_parser("hold-set")
    pdhs.add_argument("--state", default="")
    pdhs.add_argument("--token", default="")

    pdhrel = sd.add_parser("hold-release")
    pdhrel.add_argument("--state", default="")
    pdhrel.add_argument("token", nargs="?", default="")

    pdap = sd.add_parser("ack-prepare")
    pdap.add_argument("--state", default="")
    pdap.add_argument("--actor", default="main")
    pdap.add_argument("--through", type=int, required=True)
    pdap.add_argument("--pid", type=int, default=0)

    pdac = sd.add_parser("ack-commit")
    pdac.add_argument("--state", default="")
    pdac.add_argument("--batch", required=True)
    pdac.add_argument("--recovery-generation", required=True)
    pdac.add_argument("--keep-unacked-notes", action="store_true")
    pdac.add_argument("--held-note", action="append", default=[])

    pdaa = sd.add_parser("ack-abort")
    pdaa.add_argument("--state", default="")
    pdaa.add_argument("--batch", required=True)

    # --- status ---
    ps = sub.add_parser("status")
    ss = ps.add_subparsers(dest="action", required=True)

    for act in (
        "open-decisions",
        "open-decisions-dated",
        "own-open-decisions",
        "open-decisions-seed",
        "open-decisions-incremental",
        "current-line",
        "last-line",
        "declared-wait",
        "wait-identity",
        "observed-signature",
        "has-open-needs-decision",
        "key-closing-verb",
        "open-activities",
        "paused-until",
    ):
        sp = ss.add_parser(act)
        sp.add_argument("--state", default="")
        sp.add_argument("--readonly", action="store_true")
        if act in ("open-decisions", "open-decisions-seed", "current-line"):
            sp.add_argument("path")
            sp.add_argument("kind", nargs="?", default="")
        elif act == "open-decisions-dated":
            sp.add_argument("path")
            sp.add_argument("kind", nargs="?", default="")
            sp.add_argument("--with-opening", action="store_true")
            sp.add_argument("--with-identity", action="store_true")
        elif act == "has-open-needs-decision":
            sp.add_argument("path")
            sp.add_argument("--run-id", default=None)
        elif act == "key-closing-verb":
            sp.add_argument("path")
            sp.add_argument("key")
        elif act == "paused-until":
            sp.add_argument("line")
        elif act == "last-line":
            sp.add_argument("path")
            sp.add_argument("--with-prev", action="store_true")
        elif act == "open-decisions-incremental":
            sp.add_argument("path")
            sp.add_argument("--captured-end", type=int, default=None)
        elif act == "wait-identity":
            sp.add_argument("path")
            sp.add_argument("--with-ticks", action="store_true")
        else:
            sp.add_argument("path")

    ps_scan_all = ss.add_parser("scan-open-decisions")
    ps_scan_all.add_argument("--state", default="")
    ps_scan_all.add_argument("--readonly", action="store_true")
    ps_scan_all.add_argument("--exclude", default="")

    ps_scan_inc = ss.add_parser("scan-open-decisions-incremental")
    ps_scan_inc.add_argument("--state", default="")
    ps_scan_inc.add_argument("--readonly", action="store_true")
    ps_scan_inc.add_argument("--exclude", default="")

    ps_pres_off = ss.add_parser("presentation-cursor-offset")
    ps_pres_off.add_argument("--state", default="")
    ps_pres_off.add_argument("--readonly", action="store_true")
    ps_pres_off.add_argument("path")

    ps_back_off = ss.add_parser("backstop-cursor-offset")
    ps_back_off.add_argument("--state", default="")
    ps_back_off.add_argument("--readonly", action="store_true")
    ps_back_off.add_argument("path")

    ps_seen = ss.add_parser("seen-info")
    ps_seen.add_argument("--state", default="")
    ps_seen.add_argument("--readonly", action="store_true")
    ps_seen.add_argument("--consumer", default="watcher")
    ps_seen.add_argument("--offset-only", action="store_true")
    ps_seen.add_argument("path")

    ps_snap = ss.add_parser("snapshot")
    ps_snap.add_argument("--state", default="")
    ps_snap.add_argument("--readonly", action="store_true")
    ps_snap.add_argument("--exclude", default="")

    ps_unr = ss.add_parser("unread-lines")
    ps_unr.add_argument("--state", default="")
    ps_unr.add_argument("--readonly", action="store_true")
    ps_unr.add_argument("--captured-end", type=int, default=None)
    ps_unr.add_argument("path")

    ps_span = ss.add_parser("span-first-actionable")
    ps_span.add_argument("--state", default="")
    ps_span.add_argument("path")
    ps_span.add_argument("start", type=int)

    ps_record_ha = ss.add_parser("home-appends-record")
    ps_record_ha.add_argument("--state", default="")
    ps_record_ha.add_argument("path")
    ps_record_ha.add_argument("start", type=int)
    ps_record_ha.add_argument("end", type=int)

    psa = ss.add_parser("append-self-announced")
    psa.add_argument("--state", default="")
    psa.add_argument("path")
    psa.add_argument("lines", nargs="+")

    psss = ss.add_parser("scan-signals")
    psss.add_argument("--state", default="")
    psss.add_argument("--readonly", action="store_true")
    psss.add_argument("--consumer", default="watcher")
    psss.add_argument("--exclude", default="")
    psss.add_argument("--tsv", action="store_true")

    pscs = ss.add_parser("commit-signal")
    pscs.add_argument("--state", default="")
    pscs.add_argument("--consumer", default="watcher")
    pscs.add_argument("--endpoint", type=int, default=None)
    pscs.add_argument("--ident", default="")
    pscs.add_argument("path")
    pscs.add_argument("sig", nargs="?", default="")

    pspp = ss.add_parser("presentation-prepare")
    pspp.add_argument("--state", default="")
    pspp.add_argument("--actor", default="main")
    pspp.add_argument("--exclude", default="")

    pspc = ss.add_parser("presentation-commit")
    pspc.add_argument("--state", default="")

    psrt = ss.add_parser("retire-task")
    psrt.add_argument("--state", default="")
    psrt.add_argument("task_id")
    psrt.add_argument("window_key", nargs="?", default="")

    psha = ss.add_parser("home-appends-covers")
    psha.add_argument("--state", default="")
    psha.add_argument("--readonly", action="store_true")
    psha.add_argument("path")
    psha.add_argument("start", type=int)
    psha.add_argument("end", type=int)

    pscc = ss.add_parser("checkpoint-carry")
    pscc.add_argument("--state", default="")
    pscc.add_argument("live_path")
    pscc.add_argument("copy_path")
    pscc.add_argument("live_ident")

    psodco = ss.add_parser("open-decisions-cursor-offset")
    psodco.add_argument("--state", default="")
    psodco.add_argument("--readonly", action="store_true")
    psodco.add_argument("path")

    pscsnap = ss.add_parser("commit-snapshot")
    pscsnap.add_argument("--state", default="")

    psschk = ss.add_parser("seen-check")
    psschk.add_argument("--state", default="")
    psschk.add_argument("--readonly", action="store_true")
    psschk.add_argument("--consumer", default="watcher")
    psschk.add_argument("--sig", default="")
    psschk.add_argument("--reported-only", action="store_true")
    psschk.add_argument("path")

    psmk = ss.add_parser("mark-current")
    psmk.add_argument("--state", default="")
    psmk.add_argument("--consumer", default="watcher")
    psmk.add_argument("path")

    # --- timers ---
    pt = sub.add_parser("timers")
    st = pt.add_subparsers(dest="action", required=True)

    pkvg = st.add_parser("kv-get")
    pkvg.add_argument("--state", default="")
    pkvg.add_argument("--readonly", action="store_true")
    pkvg.add_argument("key")

    pkvgb = st.add_parser("kv-get-batch")
    pkvgb.add_argument("--state", default="")
    pkvgb.add_argument("--readonly", action="store_true")
    pkvgb.add_argument("keys", nargs="+")

    pkvs = st.add_parser("kv-set")
    pkvs.add_argument("--state", default="")
    pkvs.add_argument("key")
    pkvs.add_argument("value")

    pkvsb = st.add_parser("kv-set-batch")
    pkvsb.add_argument("--state", default="")
    pkvsb.add_argument("json_map")

    pkvd = st.add_parser("kv-del")
    pkvd.add_argument("--state", default="")
    pkvd.add_argument("key")

    pkva = st.add_parser("kv-age")
    pkva.add_argument("--state", default="")
    pkva.add_argument("--readonly", action="store_true")
    pkva.add_argument("key")

    pkvt = st.add_parser("kv-touch")
    pkvt.add_argument("--state", default="")
    pkvt.add_argument("--value-stdin", action="store_true")
    pkvt.add_argument("key")
    pkvt.add_argument("value", nargs="?", default=None)

    ptps = st.add_parser("poll-snapshot")
    ptps.add_argument("--state", default="")
    ptps.add_argument("--readonly", action="store_true")
    ptps.add_argument("--sh", action="store_true")

    ptwr = st.add_parser("window-reset")
    ptwr.add_argument("--state", default="")
    ptwr.add_argument("window_key")

    ptau = st.add_parser("autoarm")
    ptau.add_argument("--state", default="")
    ptau.add_argument("--readonly", action="store_true")
    ptau.add_argument(
        "op",
        choices=(
            "claim-open",
            "midturn-healthy",
            "claim-next",
            "write-owned",
            "still-owner",
            "reset-owned",
            "ledger-read",
            "budget-account",
            "terminal-alarm-claim",
        ),
    )
    ptau.add_argument("--grace", type=int, default=300)
    ptau.add_argument("--pid", type=int, default=0)
    ptau.add_argument("--gen", type=int, default=0)
    ptau.add_argument("--outcome", default="")
    ptau.add_argument("--marker-key", default="")
    ptau.add_argument("--session-pid", default="")
    ptau.add_argument("--recovery-gen", default="")
    ptau.add_argument("--lock-pid", default="")
    ptau.add_argument("--tsv", action="store_true")
    ptau.add_argument("--usv", action="store_true")
    ptau.add_argument("--session-id", default="")
    ptau.add_argument("--mode", default="observe")
    ptau.add_argument("--charged-epoch", default="")
    ptau.add_argument("--block-budget", type=int, default=3)

    ptep = st.add_parser("evaluate-pane")
    ptep.add_argument("--state", default="")
    ptep.add_argument("window_key")
    ptep.add_argument("task_id")
    ptep.add_argument("pane_hash")
    ptep.add_argument("--stale-warn-secs", type=int, default=300)

    ptwg = st.add_parser("window-get")
    ptwg.add_argument("--state", default="")
    ptwg.add_argument("--readonly", action="store_true")
    ptwg.add_argument("window_key")

    ptwm = st.add_parser("window-mark")
    ptwm.add_argument("--state", default="")
    ptwm.add_argument("window_key")
    ptwm.add_argument("task_id")
    ptwm.add_argument("json_updates")

    ptsm = st.add_parser("secondmate-stall-eval")
    ptsm.add_argument("--state", default="")
    ptsm.add_argument("--task", required=True)
    ptsm.add_argument("--phase", choices=("plan", "commit"), required=True)
    ptsm.add_argument("--row", default="")
    ptsm.add_argument("--foreign-state", default="")
    ptsm.add_argument("--row-key", default="")
    ptsm.add_argument("--threshold", type=int, default=300)
    ptsm.add_argument("--outcome", default="")
    ptsm.add_argument("--sh", action="store_true")

    ptaw = st.add_parser("away")
    ptaw.add_argument("--state", default="")
    ptaw.add_argument("--readonly", action="store_true")
    ptaw.add_argument(
        "op",
        choices=(
            "escalate-add",
            "escalate-prepare-flush",
            "escalate-commit-flush",
            "clear-session-artifacts",
            "note-seen-has",
            "note-seen-add",
            "note-seen-clear",
            "note-seen-list",
            "note-seen-sync",
            "overdue-forwarded",
            "overdue-prune",
            "pause-get",
            "pause-set",
            "pause-clear",
            "pause-all",
            "snapshot-artifacts",
            "restore-artifacts",
        ),
    )
    ptaw.add_argument("--item", default="")
    ptaw.add_argument("--max-id", type=int, default=0)
    ptaw.add_argument("--note-id", default="")
    ptaw.add_argument("--keep-id", action="append", default=[])
    ptaw.add_argument("--loop-id", default="")
    ptaw.add_argument("--identity", default="")
    ptaw.add_argument("--resurface-secs", type=int, default=21600)
    ptaw.add_argument("--task-key", default="")
    ptaw.add_argument("--stale-since", type=int, default=None)
    ptaw.add_argument("--paused-since", type=int, default=None)
    ptaw.add_argument("--pause-until-due", type=int, default=None)
    ptaw.add_argument("--json", default="")

    return p


def _read_optional_stdin() -> str:
    return "" if sys.stdin.isatty() else sys.stdin.read()


def main(argv: Optional[Sequence[str]] = None) -> int:
    for _stream in (sys.stdin, sys.stdout, sys.stderr):
        if hasattr(_stream, "reconfigure"):
            try:
                _stream.reconfigure(encoding="utf-8", errors="surrogateescape")
            except OSError:
                pass
    args = _build_parser().parse_args(argv)
    state_dir = getattr(args, "state", "") or _default_state_dir()
    ro = bool(getattr(args, "readonly", False))
    timeout_ms = 0 if getattr(args, "no_wait", False) else int(getattr(args, "timeout", 10000))
    store = SupervisionStore(state_dir, readonly=ro, timeout_ms=timeout_ms)

    try:
        if args.domain == "wake":
            if args.action == "append":
                pub = None if args.no_publish_recovery else args.publish_recovery
                seq = store.wake_append(args.kind, args.key, args.payload, publish_recovery=pub)
                if args.print_seq:
                    print(seq)
            elif args.action == "queued-keys":
                for k in store.wake_queued_keys(args.kind):
                    print(k)
            elif args.action == "rows-queued":
                seqs = [int(s) for s in args.seqs if s.isdigit()]
                for s in store.wake_rows_queued(seqs):
                    print(s)
            elif args.action == "prune-task":
                store.wake_prune_task(args.task_id, args.target)
            elif args.action == "oldest-actionable-row":
                row = store.wake_oldest_actionable_row()
                if row:
                    print(row)
            elif args.action == "list":
                rows = store.wake_list()
                if args.json:
                    print(json.dumps(rows))
                else:
                    for r in rows:
                        print(f"{r['epoch']}\t{r['seq']}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}")
            elif args.action == "count":
                print(store.wake_count())
            elif args.action == "remove-key":
                store.wake_remove_key(args.kind, args.key)

        elif args.domain == "recovery":
            if args.action == "publish":
                print(store.recovery_publish(kind=args.kind, source=args.source))
            elif args.action == "arm-check":
                act, tok = store.recovery_arm_check()
                if args.json:
                    print(json.dumps({"action": act, "token": tok}))
                else:
                    print(f"action={act}\ntoken={tok}")
            elif args.action == "reopen-announced":
                tok = store.recovery_reopen_announced()
                if tok:
                    print(tok)
            elif args.action == "begin-handling":
                print(store.recovery_begin_handling(args.expected_gen))
            elif args.action == "snapshot":
                tok = store.recovery_snapshot()
                if tok:
                    print(tok)
            elif args.action == "ack":
                print(store.recovery_ack(args.generation))
            elif args.action == "handover-snapshot":
                tok, seq = store.recovery_handover_snapshot()
                if args.json:
                    print(json.dumps({"token": tok, "seq": seq}))
                else:
                    print(f"token={tok}\nseq={seq}")
            elif args.action == "handover-restore":
                store.recovery_handover_restore(args.token, args.seq)

        elif args.domain == "grant":
            if args.action == "activate":
                store.grant_activate(args.pid, args.generation)
            elif args.action == "publish":
                store.grant_publish(args.generation, args.seqs)
            elif args.action == "release":
                store.grant_release(args.generation)
            elif args.action == "deactivate":
                store.grant_deactivate(args.pid, args.generation)
            elif args.action == "branch-scope":
                print(json.dumps(store.grant_branch_scope(args.heartbeat, args.afk, args.attended_host)))
            elif args.action == "branch-offer":
                print(json.dumps(store.grant_branch_offer(args.message, args.afk, args.attended_host)))

        elif args.domain == "drain":
            if args.action == "present":
                print(json.dumps(store.drain_present(actor=args.actor, reemit=args.reemit, grace=args.grace)))
            elif args.action == "queued":
                rows = store.drain_queued_rows()
                if args.json:
                    print(json.dumps(rows))
                else:
                    for r in rows:
                        print(f"{r['epoch']}\t{r['seq']}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}")
            elif args.action == "pending-count":
                print(store.drain_pending_count(args.actor))
            elif args.action == "main-unpresented":
                return 0 if store.drain_main_unpresented() else 1
            elif args.action == "main-rows":
                for r in store.drain_queued_rows():
                    print(f"{r['epoch']}\t{r['seq']}\t{r['kind']}\t{r['wake_key']}\t{r['payload']}")
            elif args.action == "begin-overdue-recovery":
                print(store.drain_begin_overdue_recovery())
            elif args.action == "hold-read":
                tok = store.drain_hold_read()
                if tok:
                    print(tok)
            elif args.action == "hold-set":
                print(store.drain_hold_set(args.token))
            elif args.action == "hold-release":
                return 0 if store.drain_hold_release(args.token) else 0
            elif args.action == "ack-prepare":
                res = store.drain_ack_prepare(args.actor, args.through, args.pid or None)
                print(json.dumps(res))
                if res.get("status") != "ok":
                    return 1
            elif args.action == "ack-commit":
                res = store.drain_ack_commit(
                    args.batch,
                    args.recovery_generation,
                    keep_unacked_notes=args.keep_unacked_notes,
                    held_note_ids=args.held_note,
                )
                print(json.dumps(res))
                if res.get("status") != "ok":
                    return 1
            elif args.action == "ack-abort":
                store.drain_ack_abort(args.batch)

        elif args.domain == "status":
            cfg = ClassifyConfig.from_env()
            if args.action == "open-decisions":
                for d in store.status_fold_whole(args.path, args.kind):
                    print(f"{d.key}\t{d.verb}\t{d.note}")
            elif args.action == "open-decisions-dated":
                for row in store.status_open_decisions_dated(
                    args.path,
                    args.kind,
                    with_opening=args.with_opening,
                    with_identity=args.with_identity,
                ):
                    print(row)
            elif args.action == "own-open-decisions":
                for d in store.status_fold_whole(args.path, own_only=True):
                    print(f"{d.key}\t{d.verb}\t{d.note}")
            elif args.action == "open-decisions-seed":
                seed_res = store.status_open_decisions_seed(args.path, args.kind)
                if seed_res is not None:
                    off, sz, items = seed_res
                    print(f"SEED\t{off}\t{sz}")
                    for d in items:
                        print(f"{d.key}\t{d.verb}\t{d.note}")
            elif args.action == "open-decisions-incremental":
                for d in store.status_open_decisions_incremental(args.path, captured_end=args.captured_end):
                    print(f"{d.key}\t{d.verb}\t{d.note}")
            elif args.action == "scan-open-decisions":
                for tid, k, v, n in store.status_scan_open_decisions(exclude_path=args.exclude):
                    print(f"{tid}\t{k}\t{v}\t{n}")
            elif args.action == "scan-open-decisions-incremental":
                dec_rows, warnings = store.status_scan_open_decisions_incremental(exclude_path=args.exclude)
                for w in warnings:
                    sys.stderr.write(w + "\n")
                for tid, k, v, n in dec_rows:
                    print(f"{tid}\t{k}\t{v}\t{n}")
            elif args.action == "presentation-cursor-offset":
                print(store.status_cursor_offset(args.path, kind="presentation"))
            elif args.action == "backstop-cursor-offset":
                print(store.status_cursor_offset(args.path, kind="backstop"))
            elif args.action == "seen-info":
                info = store.status_seen_info(args.path, consumer=args.consumer)
                if args.offset_only:
                    print(info["seen_offset"])
                else:
                    print(json.dumps(info))
            elif args.action == "snapshot":
                for tid, sz, fid in store.status_snapshot_all(exclude_path=args.exclude):
                    print(f"{tid}\t{sz}\t{fid}")
            elif args.action == "unread-lines":
                for ln in store.status_unread_surface_for_file(args.path, captured_end=args.captured_end):
                    print(ln)
            elif args.action == "span-first-actionable":
                res = store.status_span_first_actionable(args.path, args.start)
                print(json.dumps(res))
            elif args.action == "home-appends-record":
                store.status_home_appends_record(args.path, args.start, args.end)
            elif args.action == "current-line":
                cur = store.status_current_line(args.path, args.kind)
                if cur:
                    print(cur)
            elif args.action == "last-line":
                prev, latest = store.status_last_line(args.path, want_prev=args.with_prev)
                if args.with_prev:
                    print(f"{prev}\n{latest}")
                elif latest:
                    print(latest)
            elif args.action == "declared-wait":
                decl, _ = store.status_declared_wait(args.path)
                if decl:
                    print(decl)
            elif args.action == "wait-identity":
                if args.with_ticks:
                    wid, walked = store.status_declared_wait_identity_with_ticks(args.path)
                    print(f"{walked}\n{wid or ''}")
                    return 0 if wid else 1
                wid = store.status_declared_wait_identity(args.path)
                if wid:
                    print(wid)
                    return 0
                return 1
            elif args.action == "observed-signature":
                print(compute_observed_signature(args.path))
            elif args.action == "has-open-needs-decision":
                return 0 if store.status_has_open_needs_decision(args.path, args.run_id) else 1
            elif args.action == "key-closing-verb":
                st = _lstat_regular_or_missing(args.path)
                if st is not None:
                    data, _, _ = read_status_whole_bytes(args.path, cfg)
                    v = status_key_closing_verb(data.decode("utf-8", errors="surrogateescape").splitlines(), args.key, cfg, kind=status_kind(args.path))
                    if v:
                        print(v)
            elif args.action == "open-activities":
                raw = sys.stdin.read() if args.path == "-" else read_status_whole_bytes(args.path, cfg)[0].decode("utf-8", errors="surrogateescape")
                for k, v, n in status_open_activities(raw.splitlines(), cfg):
                    print(f"{k}\t{v}\t{n}")
            elif args.action == "paused-until":
                ep = status_paused_until(args.line, cfg)
                if ep is not None:
                    print(ep)
                    return 0
                return 1
            elif args.action == "append-self-announced":
                return store.status_append_self_announced(args.path, args.lines)
            elif args.action == "scan-signals":
                res = store.status_scan_signals(consumer=args.consumer, exclude_path=args.exclude)
                if args.tsv:
                    for item in res:
                        rep = 1 if item.get("reported_matches") else 0
                        print(f"{item['task_id']}\t{item['sig']}\t{item['path']}\t{item['seen_offset']}\t{rep}")
                else:
                    print(json.dumps(res))
            elif args.action == "commit-signal":
                store.status_commit_signal(args.path, args.sig, consumer=args.consumer, endpoint=args.endpoint, file_ident=args.ident)
            elif args.action == "presentation-prepare":
                raw_rows = json.loads(_read_optional_stdin() or "[]")
                print(json.dumps(store.status_presentation_prepare(actor=args.actor, raw_rows=raw_rows, exclude_path=args.exclude)))
            elif args.action == "presentation-commit":
                payload = json.loads(_read_optional_stdin() or "{}")
                store.status_presentation_commit(
                    payload.get("cursor_updates", {}),
                    payload.get("backstops", {}),
                    prune_tasks=payload.get("prune_tasks", []),
                )
            elif args.action == "retire-task":
                store.status_retire_task(args.task_id, args.window_key)
            elif args.action == "home-appends-covers":
                return 0 if store.status_home_appends_covers(args.path, args.start, args.end) else 1
            elif args.action == "checkpoint-carry":
                store.status_checkpoint_carry(args.live_path, args.copy_path, args.live_ident)
            elif args.action == "open-decisions-cursor-offset":
                print(store.status_open_decisions_cursor_offset(args.path))
            elif args.action == "commit-snapshot":
                payload = json.loads(_read_optional_stdin() or "{}")
                rows = [(str(r[0]), int(r[1]), str(r[2])) for r in payload.get("rows", [])]
                bs = {str(k): int(v) for k, v in (payload.get("backstops") or {}).items()}
                store.status_commit_snapshot_rows(rows, bs)
            elif args.action == "seen-check":
                return 0 if store.status_seen_check(args.path, consumer=args.consumer, sig=args.sig, reported_only=args.reported_only) else 1
            elif args.action == "mark-current":
                store.status_mark_current(args.path, consumer=args.consumer)

        elif args.domain == "timers":
            if args.action == "kv-get":
                val = store.timers_kv_get(args.key)
                if val is not None:
                    sys.stdout.write(val)
                    return 0
                return 1
            elif args.action == "kv-get-batch":
                print(json.dumps(store.timers_kv_get_batch(args.keys)))
            elif args.action == "kv-set":
                store.timers_kv_set(args.key, args.value)
            elif args.action == "kv-set-batch":
                store.timers_kv_set_batch(json.loads(args.json_map))
            elif args.action == "kv-del":
                store.timers_kv_del(args.key)
            elif args.action == "kv-age":
                print(store.timers_kv_age(args.key))
            elif args.action == "kv-touch":
                val = sys.stdin.read() if args.value_stdin else args.value
                print(store.timers_kv_touch(args.key, val))
            elif args.action == "poll-snapshot":
                snap = store.timers_poll_snapshot()
                if args.sh:
                    print("_POLL_KV_VALID=1")
                    print(f"POLL_HAS_MEMORY_HEALTH_WAKE={1 if snap['has_memory_health_wake'] else 0}")
                    print(f"POLL_HAS_PROCEVENT_WAKE={1 if snap['has_procevent_wake'] else 0}")
                    print(f"POLL_HAS_RECOVERY={1 if snap['has_recovery'] else 0}")
                    for k in store.POLL_KV_KEYS:
                        slot = k.upper()
                        val = snap["kv"].get(k)
                        age = snap["ages"].get(k, 999999)
                        base_ts = snap.get("ts", {}).get(k, -1)
                        print(f"_POLL_SET_{slot}={1 if val is not None else 0}")
                        print(f"_POLL_VAL_{slot}={shlex.quote('' if val is None else str(val))}")
                        print(f"_POLL_AGE_{slot}={int(age)}")
                        print(f"_POLL_TS_{slot}={int(base_ts)}")
                else:
                    print(json.dumps(snap))
            elif args.action == "window-reset":
                store.timers_window_reset(args.window_key)
            elif args.action == "autoarm":
                if args.op == "claim-open":
                    return 0 if store.timers_autoarm_claim_open(args.grace) else 1
                elif args.op == "midturn-healthy":
                    return 0 if store.timers_autoarm_midturn_healthy(args.lock_pid, args.recovery_gen) else 1
                elif args.op == "claim-next":
                    res = store.timers_autoarm_claim_next(args.pid or os.getpid(), args.grace)
                    if args.usv or args.tsv:
                        sep = "\x1f" if args.usv else "\t"
                        print(f"{res.get('status', '')}{sep}{res.get('epoch', '')}{sep}{res.get('previous_refused_recovery', '')}")
                    else:
                        print(json.dumps(res))
                    return 2 if res.get("status") == "open" else 0
                elif args.op == "write-owned":
                    return store.timers_autoarm_write_owned(
                        args.gen,
                        args.pid or os.getpid(),
                        args.outcome,
                        marker_key=args.marker_key,
                        session_pid=args.session_pid,
                        recovery_gen=args.recovery_gen,
                    )
                elif args.op == "still-owner":
                    return 0 if store.timers_autoarm_still_owner(args.gen, args.pid or os.getpid()) else 1
                elif args.op == "reset-owned":
                    return store.timers_failure_episode_reset(expected_gen=args.gen or None, expected_pid=args.pid or None)
                elif args.op == "ledger-read":
                    rec = store.timers_autoarm_ledger_read()
                    if rec is not None:
                        if args.usv or args.tsv:
                            sep = "\x1f" if args.usv else "\t"
                            print(
                                f"{rec.get('epoch', '')}{sep}{rec.get('owner_pid', '')}{sep}{rec.get('outcome', '')}"
                                f"{sep}{rec.get('session_pid', '')}{sep}{rec.get('recovery_generation', '')}{sep}{rec.get('identity', '')}"
                            )
                        else:
                            print(json.dumps(rec))
                        return 0
                    return 1
                elif args.op == "budget-account":
                    print(
                        json.dumps(
                            store.timers_budget_account(
                                args.session_id, args.mode, charged_epoch=args.charged_epoch
                            )
                        )
                    )
                elif args.op == "terminal-alarm-claim":
                    print(json.dumps(store.timers_terminal_alarm_claim(args.session_id, args.block_budget, args.grace)))
            elif args.action == "evaluate-pane":
                print(
                    json.dumps(
                        store.timers_evaluate_pane(
                            args.window_key,
                            args.task_id,
                            args.pane_hash,
                            stale_warn_secs=args.stale_warn_secs,
                        )
                    )
                )
            elif args.action == "window-get":
                rec = store.timers_window_get(args.window_key)
                if rec is not None:
                    print(json.dumps(rec))
                    return 0
                return 1
            elif args.action == "window-mark":
                store.timers_window_mark(args.window_key, args.task_id, json.loads(args.json_updates))
            elif args.action == "secondmate-stall-eval":
                row_text = args.row
                if args.phase == "plan" and not row_text and args.foreign_state:
                    try:
                        row_text = SupervisionStore(
                            args.foreign_state,
                            readonly=True,
                            timeout_ms=timeout_ms,
                        ).wake_oldest_actionable_row()
                    except StoreError:
                        row_text = ""
                res = store.timers_secondmate_stall_eval(
                    args.task,
                    args.phase,
                    row_text=row_text,
                    row_key=args.row_key,
                    threshold=args.threshold,
                    outcome=args.outcome,
                )
                if args.sh:
                    print(f"SM_ACTION={shlex.quote(str(res.get('action', '')))}")
                    print(f"SM_ROW_KEY={shlex.quote(str(res.get('row_key', '')))}")
                    print(f"SM_IDLE={shlex.quote(str(res.get('idle', 0)))}")
                    print(f"SM_REASON={shlex.quote(str(res.get('reason', '')))}")
                else:
                    print(json.dumps(res))
            elif args.action == "away":
                if args.op == "escalate-add":
                    store.timers_away_escalate_add(args.item)
                elif args.op == "escalate-prepare-flush":
                    print(json.dumps(store.timers_away_escalate_prepare_flush()))
                elif args.op == "escalate-commit-flush":
                    store.timers_away_escalate_commit_flush(args.max_id)
                elif args.op == "clear-session-artifacts":
                    store.timers_away_clear_session_artifacts()
                elif args.op == "note-seen-has":
                    return 0 if store.timers_away_note_seen("has", args.note_id) else 1
                elif args.op == "note-seen-add":
                    store.timers_away_note_seen("add", args.note_id)
                elif args.op == "note-seen-clear":
                    store.timers_away_note_seen("clear")
                elif args.op == "note-seen-list":
                    for nid in store.timers_away_note_seen_list():
                        print(nid)
                elif args.op == "note-seen-sync":
                    store.timers_away_note_seen("sync", keep_ids=args.keep_id)
                elif args.op == "overdue-forwarded":
                    if not args.item:
                        raise StoreError("overdue-forwarded requires --item", exit_code=2)
                    store.timers_away_overdue_forwarded(args.loop_id, args.identity, args.resurface_secs, args.item)
                elif args.op == "overdue-prune":
                    store.timers_away_overdue_prune(args.keep_id)
                elif args.op == "pause-get":
                    rec = store.timers_away_pause_get(args.task_key)
                    if rec is not None:
                        print(json.dumps(rec))
                        return 0
                    return 1
                elif args.op == "pause-set":
                    store.timers_away_pause_set(
                        args.task_key,
                        stale_since=args.stale_since,
                        paused_since=args.paused_since,
                        pause_until_due=args.pause_until_due,
                    )
                elif args.op == "pause-clear":
                    store.timers_away_pause_clear(args.task_key)
                elif args.op == "pause-all":
                    print(json.dumps(store.timers_away_pause_all()))
                elif args.op == "snapshot-artifacts":
                    print(json.dumps(store.timers_away_snapshot_artifacts()))
                elif args.op == "restore-artifacts":
                    store.timers_away_restore_artifacts(json.loads(args.json or _read_optional_stdin() or "{}"))

        sys.stdout.flush()
        return 0
    except BrokenPipeError:
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, sys.stdout.fileno())
        os.close(devnull)
        return 141
    except StoreError as exc:
        sys.stderr.write(f"fm_supervision_store: {exc}\n")
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
