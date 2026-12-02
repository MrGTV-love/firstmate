#!/usr/bin/env python3
"""Host-wide K-token flock CPU semaphore, nested token leasing, and lifetime guard.

Usage (through fm-cpu-pass.sh):
  fm-cpu-pass.sh run [--passes K] [--label TEXT] [--log-fd N] [--wait-file PATH] -- COMMAND [ARGS...]
  fm-cpu-pass.sh status [--json]
  fm-cpu-pass.sh size

`run` waits for K passes from the pool, runs COMMAND while holding them, and
exits with COMMAND's status (128+n when a signal n ended it).
`status` reports how many passes are held and by whom; `size` prints the pool
size so a caller can size its own worker count (for example pytest -n).

The pool bounds CPU-heavy bursts (test suites, their workers and lint roots), not agents
or sessions: interactive work never asks for a pass and is never queued.
docs/cpu-pass-pool.md owns the cross-repository protocol this module
implements: pool directory and size, slot and turnstile locks, the
FM_CPU_PASS_HELD nested marker, and degrading without a pass.
This header owns the command's own behavior below. This module has no SQLite
or pipeline dependency; bin/fm_pipeline_admission.py owns pipeline admission.

Waiting:
  - A waiter polls with backoff (50 ms growing to 500 ms) and never times out:
    a pass request queues, it does not fail. Time spent waiting is outside
    COMMAND, so a bound the caller places inside COMMAND (for example a
    per-script timeout) does not start until the passes are held.
  - After 2 s of waiting it writes one notice, then one every 60 s, to the log
    fd, naming the pool size and the current holders; on acquisition after a
    notice it writes the wait time.
  - --wait-file PATH writes the milliseconds spent queued (0 when no wait, nested
    or degraded) before COMMAND starts, so a caller can leave the wait out of its
    own timing; a path that cannot be written never changes COMMAND's status.
  - K must be a positive integer no larger than size; otherwise exit 125.
  - SIGTERM or SIGHUP while waiting ends the waiter with 128+n; SIGINT with 130.

Running:
  - COMMAND runs as a child in the caller's process group, so a group signal
    reaches it directly. The holder ignores SIGTERM, SIGINT and SIGHUP while
    the child runs and keeps the passes until the child exits: passes stay with
    running work and are never forwarded or doubled.
  - The child's environment gains FM_CPU_PASS_HELD=<K> (0 when degraded) and
    FM_CPU_PASS_TOKENS, a private directory that is the mini pool of K tokens of
    this reservation, removed when COMMAND ends.
  - Nested work takes no new passes and may request at most the inherited count.
    FM_CPU_PASS_HELD must be a nonnegative decimal integer or run exits 125,
    including without Python; 0 denotes degraded work and imposes no budget.
    When FM_CPU_PASS_TOKENS names a live directory, a nested run LEASES its
    --passes (default 1) tokens from it, waiting while sibling work holds them,
    so every descendant draws on the one reservation and workers alive together
    never exceed the passes held. COMMAND then sees FM_CPU_PASS_HELD=<leased
    count> and a token directory of its own with exactly that many tokens. With
    no token directory (a holder that only exports the marker, or a hand-set
    marker) a nested run executes COMMAND unchanged and the marker is trusted.
  - Only this owner retains slot descriptors; close-on-exec/close_fds prevents
    COMMAND and its descendants retaining passes after COMMAND exits. The passes
    (and leased tokens) stay held until COMMAND itself ends: a guard process
    started before COMMAND keeps the descriptors open, ignores TERM, INT and
    HUP, polls COMMAND's pid at the waiters' own poll cap, and exits when it is
    gone, so killing only this owner does not free a pass for a second worker.
    COMMAND's other descendants hold nothing; a reused pid keeps the pass a
    little longer. ordinary TERM/INT/HUP still keep the owner until COMMAND ends.
    The guard is started before COMMAND and has said it is ready before COMMAND
    starts, never after: no moment exists in which COMMAND runs and nothing but its
    starter holds the passes. COMMAND writes its own pid into the pipe the guard
    reads, between fork and exec, so the guard knows it whatever happens to the
    starter or to COMMAND's descriptors. When the guard cannot be started or dies
    before it is ready, or the token directory cannot be created, the passes are
    returned and COMMAND runs without one with FM_CPU_PASS_HELD=0, said once. A nested
    request that cannot lease (no file locks) runs under the inherited marker and says so once.
    The log fd is closed; stdout and stderr carry only COMMAND's own output.
  - A degraded run (the protocol's rule 7) writes one notice to the log fd.

Python callers:
  - acquire_passes and start_guard follow the same rules: a positive inherited
    count is leased from the token directory when one is live and trusted when
    only the marker is set, so neither takes a host slot under a reservation; a
    request above a positive inherited count raises ValueError, and an inherited
    FM_CPU_PASS_HELD=0 preserves degraded execution without taking host slots.
    A token directory that cannot be created returns every pass taken for it.

Exit status of `run`: COMMAND's own status; 126 when COMMAND cannot be executed,
127 when it is not found, 125 for a usage error.
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
from contextlib import AbstractContextManager, contextmanager, suppress
from dataclasses import dataclass
import errno
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import tempfile
import time
from typing import Iterator, Literal, Mapping, Sequence, TextIO

try:
    import fcntl  # type: ignore[import-not-found]
except ImportError:  # pragma: no cover
    fcntl = None  # type: ignore[assignment]

HELD_ENV = "FM_CPU_PASS_HELD"
TOKENS_ENV = "FM_CPU_PASS_TOKENS"
ALLOW_FIXTURE_ENV = "FM_CPU_PASS_ALLOW_TEST_FIXTURE"
TEST_CPUS_ENV = "FM_CPU_PASS_TEST_CPUS"

# Notice cadence and polling backoff for pass waiters; queuing never times out.
# measured: value=2.0 date=2026-11-01 host=Mac-Studio.local margin=1
FIRST_NOTICE_SECS = 2.0
# measured: value=60.0 date=2026-11-01 host=Mac-Studio.local margin=1
NOTICE_EVERY_SECS = 60.0
# measured: value=0.05 date=2026-11-01 host=Mac-Studio.local margin=1
POLL_MIN_SECS = 0.05
# measured: value=0.5 date=2026-11-01 host=Mac-Studio.local margin=1
POLL_MAX_SECS = 0.5


class PoolUnavailable(Exception):
    """Raised when the host semaphore directory or POSIX file locks cannot be used."""


@dataclass(frozen=True)
class SlotHolder:
    slot: int
    holder: str


@dataclass(frozen=True)
class PoolStatus:
    available: bool
    dir: Path | None
    size: int
    held: int
    free: int
    holders: tuple[SlotHolder, ...]
    reason: str | None = None


@dataclass(frozen=True)
class PassLease:
    held: int
    pool_size: int
    source: Literal["host", "nested"]
    slots: tuple[int, ...]
    token_dir: Path | None

    def child_env(self, base_env: Mapping[str, str] | None = None) -> dict[str, str]:
        out = dict(os.environ if base_env is None else base_env)
        out[HELD_ENV] = str(self.held)
        if self.token_dir is not None:
            out[TOKENS_ENV] = str(self.token_dir)
        else:
            out.pop(TOKENS_ENV, None)
        return out


class GuardHandle:
    """Process-lifetime holder keeping pass descriptors locked until the target PID exits."""

    def __init__(
        self,
        child: subprocess.Popen[bytes],
        write_fd: int,
        *,
        held: int,
        source: str,
        parent_fds: list[int] | None = None,
        token_dir: Path | None = None,
    ) -> None:
        self._child = child
        self._write_fd = write_fd
        self.pid = child.pid
        self.held = held
        self.source = source
        self._parent_fds = list(parent_fds or [])
        self.token_dir = token_dir

    def inherit_fds(self) -> tuple[int, ...]:
        return (self._write_fd,) if self._write_fd >= 0 else ()

    def announce_in_child(self) -> None:
        if self._write_fd >= 0:
            with suppress(OSError):
                os.write(self._write_fd, f"{os.getpid()}\n".encode("ascii"))

    def close_parent_pipe(self) -> None:
        if self._write_fd >= 0:
            with suppress(OSError):
                os.close(self._write_fd)
            self._write_fd = -1

    def hand_off_to_pid(self, target_pid: int) -> None:
        if target_pid <= 0:
            raise ValueError(f"target_pid must be positive, got {target_pid}")
        if self._write_fd >= 0:
            with suppress(OSError):
                os.write(self._write_fd, f"{target_pid}\n".encode("ascii"))
            self.close_parent_pipe()
        release_fds(self._parent_fds)
        self._parent_fds.clear()

    def release(self) -> None:
        self.close_parent_pipe()
        with suppress(OSError):
            self._child.kill()
        with suppress(OSError):
            self._child.wait()
        release_fds(self._parent_fds)
        self._parent_fds.clear()
        if self.token_dir is not None:
            drop_tokens_dir(str(self.token_dir))


def _write_notice(log_fd: int | None, stream: TextIO | None, message: str) -> None:
    formatted = f"fm-cpu-pass: {message}\n"
    if stream is not None:
        with suppress(OSError, ValueError):
            stream.write(formatted)
            stream.flush()
        return
    if log_fd is not None:
        with suppress(OSError):
            os.write(log_fd, formatted.encode("utf-8", "replace"))


def resolve_pool_size(
    cpu_count: int | None = None,
    env: Mapping[str, str] | None = None,
) -> int:
    if cpu_count is not None:
        if cpu_count < 1:
            raise ValueError(f"cpu_count must be >= 1, got {cpu_count}")
        return int(cpu_count)
    effective_env = os.environ if env is None else env
    if effective_env.get(ALLOW_FIXTURE_ENV) == "1":
        raw_override = effective_env.get(TEST_CPUS_ENV, "").strip()
        if raw_override and raw_override.isascii() and raw_override.isdecimal():
            parsed = int(raw_override)
            if parsed >= 1:
                return parsed
    return max(1, os.cpu_count() or 1)


def resolve_pool_dir(
    pool_dir: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> Path:
    if pool_dir is not None:
        return Path(pool_dir)
    effective_env = os.environ if env is None else env
    explicit = effective_env.get("FM_CPU_POOL_DIR", "").strip()
    if explicit:
        return Path(explicit)
    home = effective_env.get("HOME", "").strip()
    if not home:
        raise PoolUnavailable("HOME and FM_CPU_POOL_DIR are both unset")
    return Path(home) / ".cache" / "fm-cpu-pool"


def _test_fault(env: Mapping[str, str] | None = None) -> str:
    effective_env = os.environ if env is None else env
    if effective_env.get(ALLOW_FIXTURE_ENV) == "1":
        return effective_env.get("FM_CPU_PASS_TEST_FAULT", "").strip()
    return ""


def ensure_pool_dir(directory: Path | str) -> Path:
    fault = _test_fault()
    if fcntl is None or fault == "no-fcntl":
        raise PoolUnavailable("this platform has no POSIX file locks")
    path_str = str(directory)
    try:
        os.makedirs(path_str, mode=0o700, exist_ok=True)
        info = os.lstat(path_str)
    except OSError as exc:
        raise PoolUnavailable(f"pool directory {path_str} is unusable: {exc}") from exc
    if not stat.S_ISDIR(info.st_mode):
        raise PoolUnavailable(f"pool path {path_str} is not a directory")
    if fault == "foreign-owner" or (hasattr(os, "getuid") and info.st_uid != os.getuid()):
        raise PoolUnavailable(f"pool directory {path_str} is owned by another user")
    return Path(path_str)


def open_lock(path: str) -> int:
    return os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_CLOEXEC", 0), 0o600)


def try_lock(fd: int) -> bool:
    if fcntl is None or _test_fault() == "no-fcntl":
        raise PoolUnavailable("this platform has no POSIX file locks")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except OSError as exc:
        if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
            return False
        raise


def _entry_lock_path(directory: str, index: int) -> str:
    return os.path.join(directory, f"slot-{index}.lock")


def _read_holder(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def probe_slots(directory: str, size: int) -> list[tuple[int, bool, str]]:
    result: list[tuple[int, bool, str]] = []
    for index in range(size):
        path = _entry_lock_path(directory, index)
        fd = open_lock(path)
        try:
            free = try_lock(fd)
        finally:
            os.close(fd)
        result.append((index, not free, "" if free else _read_holder(path)))
    return result


def _holders_summary(directory: str, size: int) -> str:
    labels = [text for _, is_held, text in probe_slots(directory, size) if is_held and text]
    if not labels:
        return "holders unknown"
    shown = labels[:5]
    more = len(labels) - len(shown)
    summary = "; ".join(shown)
    if more > 0:
        summary += f"; and {more} more"
    return "holders: " + summary


def acquire_raw_fds(
    directory: str,
    size: int,
    passes: int,
    label: str,
    *,
    log_fd: int | None = 2,
    notice_stream: TextIO | None = None,
) -> tuple[list[int], tuple[int, ...]]:
    """Serialize multi-slot acquisition on turnstile.lock and lock slot indices in ascending order."""
    if fcntl is None:
        raise PoolUnavailable("this platform has no fcntl file locks")
    started = time.monotonic()
    next_notice = started + FIRST_NOTICE_SECS
    noticed = False
    delay = POLL_MIN_SECS

    def maybe_notice(what: str) -> None:
        nonlocal next_notice, noticed
        now = time.monotonic()
        if now < next_notice:
            return
        _write_notice(
            log_fd,
            notice_stream,
            f"waiting {int(now - started)}s for {passes} CPU pass(es) for {label}: "
            f"{what}; pool size {size}; {_holders_summary(directory, size)}",
        )
        noticed = True
        next_notice = now + NOTICE_EVERY_SECS

    turnstile = open_lock(os.path.join(directory, "turnstile.lock"))
    try:
        while not try_lock(turnstile):
            maybe_notice("another request is collecting passes")
            time.sleep(delay)
            delay = min(POLL_MAX_SECS, delay * 2)

        held_by_slot: dict[int, int] = {}
        delay = POLL_MIN_SECS
        clean_label = label.replace("\n", " ")
        record = f"pid={os.getpid()} passes={passes} since={int(time.time())} label={clean_label}\n".encode(
            "utf-8", "replace"
        )
        try:
            while len(held_by_slot) < passes:
                for index in range(size):
                    if len(held_by_slot) >= passes:
                        break
                    if index in held_by_slot:
                        continue
                    fd = open_lock(_entry_lock_path(directory, index))
                    if try_lock(fd):
                        held_by_slot[index] = fd
                        with suppress(OSError):
                            os.ftruncate(fd, 0)
                            os.pwrite(fd, record, 0)
                    else:
                        os.close(fd)
                if len(held_by_slot) >= passes:
                    break
                maybe_notice("all passes in use")
                time.sleep(delay)
                delay = min(POLL_MAX_SECS, delay * 2)
        except BaseException:
            release_fds(list(held_by_slot.values()))
            raise
    finally:
        os.close(turnstile)

    if noticed:
        _write_notice(
            log_fd,
            notice_stream,
            f"got {passes} CPU pass(es) for {label} after {int(time.monotonic() - started)}s",
        )
    ordered_slots = tuple(sorted(held_by_slot.keys()))
    ordered_fds = [held_by_slot[idx] for idx in ordered_slots]
    return ordered_fds, ordered_slots


def make_tokens_dir() -> str:
    if _test_fault() == "token-fail":
        raise PermissionError(13, "injected: token storage is not writable")
    return tempfile.mkdtemp(prefix="fm-cpu-tokens-")


def drop_tokens_dir(path: str) -> None:
    if path:
        shutil.rmtree(path, ignore_errors=True)


def release_fds(fds: Sequence[int]) -> None:
    for fd in fds:
        with suppress(OSError):
            os.close(fd)


def _parse_inherited_held(env: Mapping[str, str]) -> int | None:
    if HELD_ENV not in env:
        return None
    raw = env[HELD_ENV]
    if not raw or not raw.isascii() or not raw.isdecimal():
        raise ValueError(f"{HELD_ENV} must be a nonnegative decimal integer")
    return int(raw)


def _ignore_signals() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_IGN)


def _restore_default_signals() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)


def _restore_exec_signals() -> None:
    for name in ("SIGPIPE", "SIGXFSZ"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), signal.SIG_DFL)


def start_guard_for_fds(
    fds: Sequence[int],
    *,
    token_dir: Path | str | None = None,
    source: str = "host",
    parent_owns_fds: bool = True,
) -> GuardHandle:
    fault = _test_fault()
    if fault == "guard-fail":
        raise OSError(35, "injected: the guard cannot be started")
    tokens_str = str(token_dir) if token_dir else ""
    read_fd, write_fd = os.pipe()
    ready_read, ready_write = os.pipe()
    guard_argv = (
        [sys.executable or "python3", "-c", "import os; os._exit(3)"]
        if fault == "guard-exit"
        else [
            sys.executable or "python3",
            os.path.abspath(__file__),
            "guard",
            "--fd",
            str(read_fd),
            "--ready-fd",
            str(ready_write),
            "--tokens",
            tokens_str,
        ]
    )
    try:
        child = subprocess.Popen(
            guard_argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            close_fds=True,
            pass_fds=tuple(fds) + (read_fd, ready_write),
            preexec_fn=_ignore_signals,
        )
    except BaseException:
        for fd in (read_fd, write_fd, ready_read, ready_write):
            with suppress(OSError):
                os.close(fd)
        raise
    os.close(read_fd)
    os.close(ready_write)
    try:
        ready = os.read(ready_read, 1) == b"R"
    finally:
        os.close(ready_read)
    if not ready:
        os.close(write_fd)
        child.wait()
        raise OSError(errno.EIO, "the pass guard exited before it was ready")
    return GuardHandle(
        child,
        write_fd,
        held=len(fds),
        source=source,
        parent_fds=list(fds) if not parent_owns_fds else [],
        token_dir=Path(tokens_str) if tokens_str else None,
    )


@contextmanager
def acquire_passes(
    passes: int,
    *,
    label: str = "",
    pool_dir: Path | None = None,
    cpu_count: int | None = None,
    env: Mapping[str, str] | None = None,
    notice_stream: TextIO | None = None,
) -> Iterator[PassLease]:
    effective_env = os.environ if env is None else env
    size = resolve_pool_size(cpu_count=cpu_count, env=effective_env)
    if not 1 <= passes <= size:
        raise ValueError(f"--passes must be between 1 and the pool size ({size})")

    inherited = _parse_inherited_held(effective_env)
    tokens_raw = effective_env.get(TOKENS_ENV, "")
    eff_label = label or "python-caller"
    log_fd = None if notice_stream is not None else 2

    fds: list[int] = []
    slots: tuple[int, ...] = tuple(range(passes))
    source: Literal["host", "nested"] = "nested"
    if inherited is not None:
        if inherited == 0:
            yield PassLease(
                held=0,
                pool_size=size,
                source="nested",
                slots=(),
                token_dir=None,
            )
            return
        if passes > inherited:
            raise ValueError(f"--passes must not exceed {HELD_ENV} ({inherited})")
        if tokens_raw and os.path.isdir(tokens_raw):
            fds, slots = acquire_raw_fds(
                tokens_raw, inherited, passes, eff_label, log_fd=log_fd, notice_stream=notice_stream
            )
    else:
        directory = ensure_pool_dir(resolve_pool_dir(pool_dir=pool_dir, env=effective_env))
        fds, slots = acquire_raw_fds(
            str(directory), size, passes, eff_label, log_fd=log_fd, notice_stream=notice_stream
        )
        source = "host"

    tok_dir = ""
    try:
        tok_dir = make_tokens_dir()
        yield PassLease(
            held=passes,
            pool_size=size,
            source=source,
            slots=slots,
            token_dir=Path(tok_dir),
        )
    finally:
        drop_tokens_dir(tok_dir)
        release_fds(fds)


def start_guard(
    passes: int,
    *,
    label: str = "",
    pool_dir: Path | None = None,
    cpu_count: int | None = None,
    env: Mapping[str, str] | None = None,
) -> GuardHandle:
    effective_env = os.environ if env is None else env
    size = resolve_pool_size(cpu_count=cpu_count, env=effective_env)
    if not 1 <= passes <= size:
        raise ValueError(f"--passes must be between 1 and the pool size ({size})")

    inherited = _parse_inherited_held(effective_env)
    tokens_raw = effective_env.get(TOKENS_ENV, "")
    eff_label = label or "guard-caller"

    fds: list[int] = []
    source = "nested"
    if inherited is not None:
        if inherited == 0:
            handle = start_guard_for_fds(
                [],
                token_dir=None,
                source="nested",
                parent_owns_fds=False,
            )
            handle.held = 0
            return handle
        if passes > inherited:
            raise ValueError(f"--passes must not exceed {HELD_ENV} ({inherited})")
        if tokens_raw and os.path.isdir(tokens_raw):
            fds, _ = acquire_raw_fds(tokens_raw, inherited, passes, eff_label)
    else:
        directory = ensure_pool_dir(resolve_pool_dir(pool_dir=pool_dir, env=effective_env))
        fds, _ = acquire_raw_fds(str(directory), size, passes, eff_label)
        source = "host"

    tok_dir = ""
    try:
        tok_dir = make_tokens_dir()
        handle = start_guard_for_fds(
            fds,
            token_dir=tok_dir,
            source=source,
            parent_owns_fds=False,
        )
    except BaseException:
        release_fds(fds)
        drop_tokens_dir(tok_dir)
        raise
    handle.held = passes
    return handle


def pool_status(
    *,
    pool_dir: Path | None = None,
    cpu_count: int | None = None,
    env: Mapping[str, str] | None = None,
) -> PoolStatus:
    effective_env = os.environ if env is None else env
    size = resolve_pool_size(cpu_count=cpu_count, env=effective_env)
    try:
        resolved = ensure_pool_dir(resolve_pool_dir(pool_dir=pool_dir, env=effective_env))
    except PoolUnavailable as exc:
        return PoolStatus(
            available=False,
            dir=None,
            size=size,
            held=0,
            free=0,
            holders=(),
            reason=str(exc),
        )
    probed = probe_slots(str(resolved), size)
    holders = tuple(SlotHolder(slot=idx, holder=text) for idx, is_held, text in probed if is_held)
    held_cnt = len(holders)
    return PoolStatus(
        available=True,
        dir=resolved,
        size=size,
        held=held_cnt,
        free=size - held_cnt,
        holders=holders,
        reason=None,
    )


def _exit_code_for(returncode: int) -> int:
    if returncode < 0:
        return 128 + (-returncode)
    return returncode


def exec_direct(command: Sequence[str], env: Mapping[str, str], log_fd: int) -> int:
    if log_fd > 2:
        with suppress(OSError):
            os.close(log_fd)
    try:
        os.execvpe(command[0], list(command), dict(env))
    except FileNotFoundError:
        _write_notice(2, None, f"command not found: {command[0]}")
        return 127
    except PermissionError:
        _write_notice(2, None, f"command not executable: {command[0]}")
        return 126
    return 126  # pragma: no cover


def _write_wait_ms(path: str, started: float) -> None:
    if not path:
        return
    with suppress(OSError):
        Path(path).write_text(f"{round((time.monotonic() - started) * 1000)}\n", encoding="utf-8")


def run_guarded_child(
    command: Sequence[str],
    env: Mapping[str, str],
    log_fd: int,
    guard: GuardHandle | None = None,
) -> int:
    previous: dict[int, object] = {}
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        previous[signum] = signal.signal(signum, signal.SIG_IGN)
    try:
        def preexec() -> None:
            if guard is not None:
                guard.announce_in_child()
            _restore_default_signals()
            _restore_exec_signals()

        try:
            child = subprocess.Popen(
                list(command),
                env=dict(env),
                close_fds=True,
                pass_fds=guard.inherit_fds() if guard is not None else (),
                preexec_fn=preexec,
            )
        except FileNotFoundError:
            _write_notice(log_fd, None, f"command not found: {command[0]}")
            return 127
        except PermissionError:
            _write_notice(log_fd, None, f"command not executable: {command[0]}")
            return 126
        if guard is not None:
            guard.close_parent_pipe()
        while True:
            try:
                return _exit_code_for(child.wait())
            except InterruptedError:  # pragma: no cover
                continue
    finally:
        if guard is not None:
            guard.release()
        for signum, handler in previous.items():
            signal.signal(signum, handler)  # type: ignore[arg-type]


def _lease_nested_cli(
    command: list[str],
    env: dict[str, str],
    log_fd: int,
    tokens_dir: str,
    held_count: int,
    passes: int,
    label: str,
    wait_file: str,
) -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)
    queued_at = time.monotonic()
    if fcntl is None or _test_fault(env) == "no-fcntl":
        _write_notice(log_fd, None, f"running {label} without leasing from its reservation: this platform has no POSIX file locks")
        _write_wait_ms(wait_file, queued_at)
        return exec_direct(command, env, log_fd)
    try:
        leased, _ = acquire_raw_fds(tokens_dir, held_count, passes, label, log_fd=log_fd)
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        _write_notice(log_fd, None, f"running {label} without leasing from its reservation: {exc}")
        _write_wait_ms(wait_file, queued_at)
        return exec_direct(command, env, log_fd)
    _write_wait_ms(wait_file, queued_at)
    sub = ""
    guard: GuardHandle | None = None
    try:
        sub = make_tokens_dir()
        guard = start_guard_for_fds(leased, token_dir=sub, source="nested")
    except OSError as exc:
        release_fds(leased)
        drop_tokens_dir(sub)
        _write_notice(log_fd, None, f"running {label} without leasing from its reservation: cannot set up what keeps the lease: {exc}")
        return exec_direct(command, env, log_fd)
    env[HELD_ENV] = str(passes)
    env[TOKENS_ENV] = sub
    try:
        return run_guarded_child(command, env, log_fd, guard=guard)
    finally:
        drop_tokens_dir(sub)
        release_fds(leased)


def _cmd_run(args: argparse.Namespace) -> int:
    command = list(args.command)
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        _write_notice(2, None, "run needs a command after --")
        return 125
    log_fd = args.log_fd
    env = dict(os.environ)
    size = resolve_pool_size(env=env)
    passes = args.passes
    if not 1 <= passes <= size:
        _write_notice(log_fd, None, f"--passes must be between 1 and the pool size ({size})")
        return 125

    label = args.label or os.path.basename(command[0])
    if HELD_ENV in env:
        inherited_raw = env[HELD_ENV]
        if not inherited_raw or not inherited_raw.isascii() or not inherited_raw.isdecimal():
            _write_notice(log_fd, None, f"{HELD_ENV} must be a nonnegative decimal integer")
            return 125
        held_count = int(inherited_raw)
        if held_count and passes > held_count:
            _write_notice(log_fd, None, f"--passes must not exceed {HELD_ENV} ({held_count})")
            return 125
        tokens_dir = env.get(TOKENS_ENV, "")
        if held_count and tokens_dir and os.path.isdir(tokens_dir):
            return _lease_nested_cli(
                command, env, log_fd, tokens_dir, held_count, passes, label, args.wait_file
            )
        _write_wait_ms(args.wait_file, time.monotonic())
        return exec_direct(command, env, log_fd)

    try:
        directory = ensure_pool_dir(resolve_pool_dir(env=env))
    except PoolUnavailable as exc:
        _write_notice(log_fd, None, f"running {label} without a CPU pass: {exc}")
        env[HELD_ENV] = "0"
        env.pop(TOKENS_ENV, None)
        _write_wait_ms(args.wait_file, time.monotonic())
        return exec_direct(command, env, log_fd)

    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)
    queued_at = time.monotonic()
    try:
        held_fds, _ = acquire_raw_fds(str(directory), size, passes, label, log_fd=log_fd)
    except KeyboardInterrupt:
        return 130
    except OSError as exc:
        _write_notice(log_fd, None, f"running {label} without a CPU pass: {exc}")
        env[HELD_ENV] = "0"
        env.pop(TOKENS_ENV, None)
        _write_wait_ms(args.wait_file, queued_at)
        return exec_direct(command, env, log_fd)

    _write_wait_ms(args.wait_file, queued_at)
    tokens_dir = ""
    guard: GuardHandle | None = None
    try:
        tokens_dir = make_tokens_dir()
        guard = start_guard_for_fds(held_fds, token_dir=tokens_dir, source="host")
    except OSError as exc:
        release_fds(held_fds)
        drop_tokens_dir(tokens_dir)
        _write_notice(log_fd, None, f"running {label} without a CPU pass: cannot set up what keeps it: {exc}")
        env[HELD_ENV] = "0"
        env.pop(TOKENS_ENV, None)
        return exec_direct(command, env, log_fd)

    env[HELD_ENV] = str(passes)
    env[TOKENS_ENV] = tokens_dir
    try:
        return run_guarded_child(command, env, log_fd, guard=guard)
    finally:
        drop_tokens_dir(tokens_dir)
        release_fds(held_fds)


def _cmd_status(args: argparse.Namespace) -> int:
    st = pool_status()
    if not st.available:
        if args.json:
            print(json.dumps({"available": False, "reason": st.reason or ""}, sort_keys=True))
        else:
            print(f"pool unavailable: {st.reason}")
        return 0
    if args.json:
        print(
            json.dumps(
                {
                    "available": True,
                    "dir": str(st.dir),
                    "size": st.size,
                    "held": st.held,
                    "free": st.free,
                    "holders": [{"slot": h.slot, "holder": h.holder} for h in st.holders],
                },
                sort_keys=True,
            )
        )
    else:
        print(f"pool={st.size} held={st.held} free={st.free} dir={st.dir}")
        for h in st.holders:
            print(f"slot-{h.slot} {h.holder or '(holder unknown)'}")
    return 0


def _cmd_size(_args: argparse.Namespace) -> int:
    print(resolve_pool_size())
    return 0


def _cmd_guard(args: argparse.Namespace) -> int:
    try:
        os.write(args.ready_fd, b"R")
        os.close(args.ready_fd)
    except OSError:
        return 1
    pid_text = b""
    while not pid_text.endswith(b"\n"):
        chunk = os.read(args.fd, 64)
        if not chunk:
            break
        pid_text += chunk
    with suppress(OSError):
        os.close(args.fd)
    if pid_text.endswith(b"\n"):
        pid = int(pid_text)
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                pass
            time.sleep(POLL_MAX_SECS)
    drop_tokens_dir(args.tokens)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-cpu-pass.sh",
        description="Host-wide CPU pass semaphore for CPU-heavy test and lint bursts.",
    )
    sub = parser.add_subparsers(dest="action")

    run_p = sub.add_parser("run", help="hold passes while running a command")
    run_p.add_argument("--passes", type=int, default=1)
    run_p.add_argument("--label", default="")
    run_p.add_argument("--log-fd", type=int, default=2)
    run_p.add_argument("--wait-file", default="")
    run_p.add_argument("command", nargs=argparse.REMAINDER)

    status_p = sub.add_parser("status", help="report held and free passes")
    status_p.add_argument("--json", action="store_true")

    sub.add_parser("size", help="print the pool size")

    guard_p = sub.add_parser("guard", help=argparse.SUPPRESS)
    guard_p.add_argument("--fd", type=int, required=True)
    guard_p.add_argument("--ready-fd", type=int, required=True)
    guard_p.add_argument("--tokens", default="")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 125
    if args.action == "run":
        return _cmd_run(args)
    if args.action == "status":
        return _cmd_status(args)
    if args.action == "size":
        return _cmd_size(args)
    if args.action == "guard":
        return _cmd_guard(args)
    parser.print_help(sys.stderr)
    return 125


if __name__ == "__main__":
    sys.exit(main())
