#!/usr/bin/env python3
"""Memory-calibrated no-mistakes pipeline admission, routing, launch-gate, and activation.

Usage (through fm-cpu-pass.sh):
  fm-cpu-pass.sh pipeline-start [--priority CLASS] [--only-fresh] -- COMMAND [ARGS...]
  fm-cpu-pass.sh launch-gate -- AGENT [ARGS...]
  fm-cpu-pass.sh activate --gate GATE_FILE

docs/cpu-pass-pool.md owns the start policy, rule and class order. This header
owns each command's own behavior below. Every host fact a decision reads comes
through the AdmissionTelemetry seam: LiveHostTelemetry in production, and
FixtureTelemetry only when FM_CPU_PASS_ALLOW_TEST_FIXTURE=1 names a fixture.
bin/fm_cpu_semaphore.py owns the CPU pass pool and its `run` command.

Pipeline starts:
  - `pipeline-start` uses this pool directory's pipeline-start.lock and locked
    priority waiter files. The start policy, rule and class order are owned
    by docs/cpu-pass-pool.md. The counted runs always come from the host's
    ~/.no-mistakes/state.sqlite, opened only with mode=ro (plus immutable=1 when
    mode=ro cannot open a stopped WAL database with no -wal file): status = 'running'
    AND ci_ready_at IS NULL AND awaiting_agent_since IS NULL. Each run's open
    step is its highest-ordered step_results row in running or fixing; an
    unreadable step table reads no run as idle, and unreadable invocation rows
    leave no history complete: either makes the decision wait. Notices go to stderr.
  - Admission is by measured memory, never by load average. The first waiter is
    admitted when the projection fits the budget, available memory plus the
    resident memory the counted runs hold (never capped), or when no other run
    is counted (a one-start minimum). The projection is S for the new run plus,
    per counted run: only what it holds when it waits on remote CI (open step ci
    in running, no held attempt record, and positive proof that no agent
    lives: no process of it is visible, and its recorded agent pid is absent
    or dead; a visible tree keeps A whatever its processes are named and
    whatever its recorded pid) or while its launch gate waits in
    this queue with no held attempt record; its resident memory or A,
    whichever is larger, when the reading sees it; R while the reading cannot see it.
    Beside that, each run created after activation whose launch history is not
    shown complete is charged one more R. A history is complete only when the pool's
    gate-activation.json (activated_at and gate_sha256, written once by
    `activate`) is dated before the run's creation, every invocation row of the
    run names a gated agent, and its rows and attempt records bind one to one by
    session key. A run created before activation (every run while no record
    exists) is instead charged the larger of its demand and R while it is
    counted, queued or holds an attempt. Until activation exists and every such
    run has left the census, a start is also admitted when the base rule admits
    it (base_rule: (counted + pending + 1) x R + S against available plus each
    counted run's resident memory up to R), so the interim is never stricter
    than the base rule; after that the projection stands alone. S is the largest per-run peak of every recorded
    no-mistakes run with at least 2 readings, and R the 75th percentile (nearest
    rank) of those peaks leaving out runs that are status-running with
    ci_ready_at IS NULL, read from the root home's .memory-calibration.json
    (written by fm-mem-guard.sh probe). A is the largest (sum - largest) /
    (count - 1) of no-mistakes run memory over the error-free readings of this
    host and RAM size with at least 2 runs in the root home's
    memory-readings.jsonl, so k x A + S covers every recorded k-run total. The
    root home comes from fm_firstmate_root_home in fm-secondmate-parent-lib.sh,
    kept once resolved, and a failed walk falls back. available and each run's
    resident memory come from one fm-mem-guard.py admission_sample reading,
    re-taken at most every 2 s while waiting and always taken anew at the moment
    of a grant (both backstop signals included). With no qualifying reading for A,
    A is R, so every visible active run counts at least R. With fewer than 2
    recorded runs left to rank for R, or no native memory facts on this platform,
    the start falls back to counted < max(1, floor(logical CPUs / 3)); a missing
    record never refuses a start and never reads as an empty host.
  - Pause-only backstop: while that reading is unreadable or reports a reason to
    defer (the same list that makes fm-mem-guard.sh admit exit 75, such as native
    pressure level 2 or higher) or fm-proc-guard.py reports a pile-up (user
    process count above its warning line) or cannot be read, no start is
    admitted. Nothing running is stopped, and waiting here only delays the start.
  - Admission is before COMMAND (including any measured execution wrapper).
    No burst passes or FM_CPU_PASS_HELD budget are assigned to pipeline starts.
    With --only-fresh, a COMMAND that start_route does not judge a new run runs
    at once without admission. start_route follows only the executable
    position (transparent wrappers with their options, env -S strings, an
    interpreter or shell running a script, a shell's -c command line and the
    admission routes themselves); any other program's arguments are data.
    A COMMAND it does not judge a new run runs with the exec interception
    first on PATH (fm-mem-guard.sh run, and fm-duration.py run under any
    key): a
    private 0700 directory in the user's temporary directory holding one
    symlink named no-mistakes to fm-cpu-pass.sh, which runs exec-intercept: it
    judges the client's own argv by the same facts, admits a new run in the
    route's class (FM_PIPELINE_START_PRIORITY), and runs the real client with
    every such directory removed from PATH. An admitted command keeps the
    interception unless it runs the client directly (runs_client_directly), so
    each further fresh client in it is admitted on its own. When the directory
    cannot be placed the route says why; a command no word of which names
    no-mistakes, and the no-mistakes client itself on a call that is no new
    run, runs at once, and any other command is held as one start. Limit: a fresh start no wrapper here can see, the real client called
    by its absolute path past the interception, a PATH reset (sudo, env -i) or a
    start outside every route, is admitted only by run-creation admission in
    the no-mistakes fork (backlog task nm-run-creation-admission).
  - The start lock serializes each decision with the publication of its
    admitted start's pending reservation (a locked pending-*.lock naming the
    admitting pid, the admitted no-mistakes arguments and where they were
    read from: real arguments, a shell's command string, which the shell
    expands later, or an env -S string (ENV_SPLIT), the running run IDs of the decision and the start's
    binding, read from the directory its client runs in: the admitting one, or
    the one env -C/--chdir names), then is released. Every later decision counts each
    admitted start at the full R, and as one run in the count fallback and the
    one-start minimum, except while a run that decision counts
    as active is on the repository and branch the start was bound to when it
    was admitted or claimed. The daemon keeps
    one active run per repository and branch (it cancels the old run and waits
    for it to end before it writes the new row), and a client with no launch
    nonce reattaches to that branch's active run, so that run is the one the
    start's client drives or replaces. A covered start adds nothing only when
    it is a proven reattach (proven_reattach): `axi run` with no --launch-nonce
    whose recorded HEAD is the run's head_sha or submitted_head_sha. Every other
    covered start (a rerun, a caller's own --launch-nonce, a HEAD that differs
    or is not known, a word read from a shell's command string that the shell
    expands later, which may hide a nonce, and every start through env -S,
    whose escapes and ${VAR} the admission does not read as env does, whatever
    its words hold; a word of a real argument vector is never refused for its
    characters) may replace the run, whose own charge can be far below R
    (a CI waiter is charged what it holds), so the branch carries the larger
    of the run's demand and R, once per branch however many such starts it
    has. The cost: while such a start's command runs, a run it only drives is
    charged R rather than the larger of its size and A, an overcharge, never
    an undercount; the exact rule needs a launch identity in the no-mistakes
    fork. Coverage is read again at every decision: in the gap between a
    replaced run's end and its replacement's row, or once the run is CI-ready,
    parked or ended, the start counts at R again. A start with no binding (a directory that is no registered
    repository's, a detached HEAD) is covered by no run; its client starts no
    run there, so it is charged once, by its reservation. A pending start ends
    when its COMMAND returns, or when the client that claimed it through the
    interception has exited (its run, if any, is then in the run database).
    It does not reserve a run's lifetime; status changes release capacity. A
    registered run whose process tree the reading cannot
    see yet reserves its full R in the next decision.
    The admitted client itself, reached through a nested route or the
    interception, claims its own pending start: same arguments,
    (same_start_args), the admitting pid among its ancestors, and either unclaimed or claimed by
    itself or an ancestor, and every run created since its admission covers
    another start; it runs
    without queueing again. Every other start, a sibling, a second client or
    the same arguments run again, is decided on its own with the pending start
    counted, except that a start nested in the admitted command does not count
    that command's own pending start while it is unclaimed and no process in
    the command runs the admitted client: that client ended
    without a run, so counting it could hold the nested start until the
    command it runs in ends.
    Bypassing this owner or external daemon status changes cannot be made
    atomic with a read-only external database; deployment must route starts here.
  - A SIGINT while a start waits ends it with 130 and never runs COMMAND,
    also when it lands inside a Python callback that drops the
    KeyboardInterrupt: the signal is recorded and every round, and the grant
    itself, checks it.
  - A run database that cannot be opened at all (missing, unreadable or not
    SQLite) or an unreadable CPU count refuses with 125 instead of guessing
    headroom; a failed read of the run rows of a database that opens, such as
    a locked one, waits with a named reason. If a read
    fails after launch, keep the pending
    reservation until COMMAND returns; never stop running work because the
    observer lost its source.

Launch gate:
  - `launch-gate -- AGENT [ARGS...]` is the no-mistakes agent launcher's final
    exec. It first maps its working directory to exactly one runs.worktree_dir
    (the directory or its real path). A directory that is no run's worktree but
    a registered repository's checkout (repos.working_path, the attach wizard)
    execs AGENT unchanged; none, more than one, or an unreadable database
    refuses. A step it cannot establish (step facts unreadable, no open step,
    an unrecognized step name) refuses. A counted run's launch at a step other
    than ci starts AGENT at once with no hold, as a watched child whose passive
    attempt record is published under the start lock. Every other launch (ci,
    or any step of a run that is not counted) queues as a pipeline-start waiter
    in class other and asks the same rule for one more active run, its own run
    counted as a waiter. On a grant, still under the start lock, it publishes
    the attempt's record (attempt-*.json in the pool, rewritten whole through a
    temporary file), starts AGENT at once as its child in its own process group,
    then releases the lock; it never waits for AGENT to appear in memory. An
    attempt is held while a process of it is proven or possibly alive, and ends
    only when two successive censuses in one decision show none. Held records of
    one run that share one session key (a resumed session) are one attempt and
    are charged once; each other held attempt reserves its own R (A once
    visible). A refusal also comes from an attempt that cannot be recorded
    (process facts unreadable) and a first hold whose wake cannot be written
    (hold line not recorded).
  - Hold bound: the daemon's per-invocation budget (agent_timeout in
    ~/.no-mistakes/config.yaml, else the daemon's 30-minute default) minus the
    nearest-rank 99th percentile of completed (exit_status ok) agent_invocations
    durations of step ci; no hold when that is not positive or either input is
    unreadable. Only completed invocations count (Main 3210): the daemon also
    records refused and held launches and timed-out runs as step ci, and
    counting them would let holds shrink their own bound and pull it to zero
    (on this host 2026-11-03: ok rows p99 152.45 min, bound about 87.5 min of
    240; all rows 156.83 min, about 83.2 min). At the bound, or on any refusal, it does not start AGENT,
    prints one "launch-gate refused: <cause>: run <id>; <detail>; next action:
    <action>" line and exits 75; every number in it carries a unit suffix and
    it uses none of the daemon's retry or fallback phrases. A fit reached only
    after a wait past the bound is refused too; a fit at the very first decision
    is admitted, so a bound of 0 holds not at all. A hold (the first time the
    gate is not admitted, whatever the cause: a decision that does not fit, a
    start ahead of it, or start-lock contention however short), an admission
    after a hold and every refusal each append one check wake
    (launch-gate-<run>, naming the run, the reason and the time waited) to the
    root home's wake queue through fm_wake_pending_settle, which never waits
    for the queue lock: when it is busy the wake is spilled to the root home's
    state/.wake-spill.<seq>, never over another producer's spill, and the next
    append to that queue, or the watcher's next start, replays it.
  - AGENT keeps stdin, stdout and stderr; SIGTERM, SIGINT and SIGHUP sent to the
    gate are forwarded to it; its exit status is returned. A death by signal is
    re-raised when the gate can reset that signal on itself, and is otherwise
    returned as 128 + the signal number (137 for SIGKILL), never as a refusal.
    A missing or non-executable AGENT returns 127 or 126. A
    forked watcher, holding only a pipe the gate writes, SIGKILLs AGENT (and the
    process group the gate leads) if the gate dies without finishing; the agent's
    process execs only after the watcher holds its pid, so a gate that dies at
    the handoff leaves no agent; an internal error after the start kills AGENT
    before the gate exits.

Activation:
  - `activate --gate GATE_FILE` is the deployment step that follows the
    launcher line. It writes the pool's gate-activation.json once, with
    activated_at (now, epoch seconds) and gate_sha256 (the sha256 of
    GATE_FILE), through a temporary file hard-linked into place, so it never
    replaces a record. It writes nothing and exits 1 with one "activate
    refused: <reason>" line when the record exists, GATE_FILE cannot be read,
    the waiters cannot be read, a live waiter of the earlier engine (an entry
    with no pid) is queued, or the pool cannot be used or written; on success
    it prints the record.

Disk floor:
  - Before it queues, `pipeline-start` asks bin/fm-disk-floor-lib.sh whether the volume holding
    the current directory still has the free-disk floor. Below it, nothing is queued and the
    status is 75 (deferred, never a failure) with the library's one `deferred:` line; a malformed
    config/disk-free-floor returns 2; an unreadable meter admits with a warning. A command that
    --only-fresh passes through unqueued is not checked.

Exit status of `pipeline-start` and `launch-gate`: COMMAND's own status; 126 when
COMMAND cannot be executed, 127 when it is not found, 125 for a usage error; 75 when the
disk floor defers a start; launch-gate returns 75 when it refuses.
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
import contextlib
from contextlib import suppress
from dataclasses import dataclass, field
import errno
import fnmatch
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import sqlite3
import stat
import struct
import subprocess
import tempfile
import threading
import time
from typing import Callable, Iterator, Literal, Mapping, Protocol, Sequence

try:
    import fcntl  # type: ignore[import-not-found]
except ImportError:  # pragma: no cover
    fcntl = None  # type: ignore[assignment]

_BIN_DIR = Path(__file__).resolve().parent
if str(_BIN_DIR) not in sys.path:
    sys.path.insert(0, str(_BIN_DIR))

from fm_cpu_semaphore import (  # noqa: E402
    ALLOW_FIXTURE_ENV,
    FIRST_NOTICE_SECS,
    NOTICE_EVERY_SECS,
    POLL_MAX_SECS,
    POLL_MIN_SECS,
    PoolUnavailable,
    ensure_pool_dir,
    exec_direct,
    open_lock,
    resolve_pool_dir,
    resolve_pool_size,
    try_lock,
)

FIXTURE_PATH_ENV = "FM_PIPELINE_ADMISSION_FIXTURE"
INTERCEPT_PRIORITY_ENV = "FM_PIPELINE_START_PRIORITY"
INTERCEPT_TARGET = os.path.join(os.path.dirname(os.path.realpath(__file__)), "fm-cpu-pass.sh")

PIPELINE_PRIORITIES = ("merge-train", "machinery", "vernant-build", "other")
INTENT_OPTIONS = ("--intent", "--intent-file")
SHELLS = ("sh", "bash", "zsh", "dash", "ksh")
ENV_SPLIT = "env-S"
SHELL_OPERATOR_CHARS = "();<>|&\n"
SHELL_EXPANSION_CHARS = "$`*?[~{"

TRANSPARENT: dict[str, tuple[str, tuple[str, ...]]] = {
    "env": ("uCPS", ("--unset", "--chdir", "--split-string")),
    "nice": ("n", ("--adjustment",)),
    "nohup": ("", ()),
    "command": ("", ()),
    "exec": ("a", ()),
    "time": ("of", ("--output", "--format")),
    "stdbuf": ("ioe", ("--input", "--output", "--error")),
}
ROUTES = (
    "fm-mem-guard.sh",
    "fm-duration.py",
    "fm-cpu-pass.sh",
    "fm-cpu-pass.py",
    "fm_pipeline_admission.py",
    "fm_cpu_semaphore.py",
)

CI_STEP = "ci"
RESERVATION_QUANTILE = 0.75
CI_FIX_QUANTILE = 0.99
MIN_QUALIFYING_RUNS = 2
GIB_BYTES = float(1024**3)

# Cadence for re-reading the host while a start waits, not a deadline; no command is stopped by it.
# measured: value=2.0 date=2026-11-01 host=Mac-Studio.local margin=10
OBSERVE_EVERY_SECS = 2.0

# Bound for local root-home walk and start_binding git reads.
# measured: value=10 date=2026-11-01 host=Mac-Studio.local margin=285
LOCAL_READ_TIMEOUT_SECS = 10

# How long the gate keeps relaying agent output after the agent exits.
# measured: value=5.0 date=2026-11-15 host=Mac-Studio.local margin=1 (copies the daemon's documented constant; not timed here)
RELAY_AFTER_EXIT_SECS = 5.0

# Default daemon agent budget when config.yaml omits agent_timeout.
# measured: value=30m date=2026-11-03 host=Mac-Studio.local margin=1
DEFAULT_AGENT_TIMEOUT_SECS = 30 * 60

COALITION_READ_TRIES = 3
ATTEMPT_PREFIX = "attempt-"
ACTIVATION_RECORD = "gate-activation.json"
HOLDS_RECORD = "launch-holds.jsonl"
GATED_AGENTS = ("claude",)
ATTEMPT_FIELDS = (
    "id",
    "run",
    "repo",
    "step",
    "reserves",
    "t0_us",
    "root",
    "gate",
    "watcher",
    "coalition",
    "session_key",
    "members",
    "ended_us",
)
CORE_STEPS = ("intent", "rebase", "review", "test", "document", "lint", "push", "pr", "ci")
GATE_ANCHORS = ("rebase", "review", "test", "document", "lint")
GATE_LABEL_MAX = 40


class SourceUnreadableError(RuntimeError):
    """Raised when state.sqlite or required configuration is missing, unreadable, or corrupt."""


class LaunchRefused(Exception):
    """Raised when launch-gate cannot start the agent."""

    def __init__(self, cause: str, detail: str, action: str) -> None:
        super().__init__(cause)
        self.cause = cause
        self.detail = detail
        self.action = action


class HoldBound(Exception):
    """Raised when a queued launch-gate reaches its hold bound without capacity."""


class PassThrough(Exception):
    """Raised when launch-gate runs in a registered checkout outside any run worktree."""


@dataclass(frozen=True)
class ProcessSnapshot:
    pid: int
    ppid: int | None
    start_ticks: int
    cputime_ns: int = 0
    rss_bytes: int = 0
    rss_source: str = "task"
    coalition: int | None = None
    argv: tuple[str, ...] = ()
    uid: int | None = None
    is_zombie: bool = False


@dataclass(frozen=True)
class HostSnapshot:
    avail_gib: float
    total_gib: float
    swap_used_gib: float = 0.0
    pressure_level: int = 0
    cpu_count: int = 4
    processes: tuple[ProcessSnapshot, ...] = ()
    avail_bytes_exact: int | None = None
    total_bytes_exact: int | None = None
    run_rss: Mapping[str, Mapping[str, int]] = field(default_factory=dict)
    defer_reasons: tuple[str, ...] = ()
    host_name: str = "fixture-host"
    memory_observed: bool = True
    proc_table_error: str | None = None

    @property
    def avail_bytes(self) -> int:
        if self.avail_bytes_exact is not None:
            return self.avail_bytes_exact
        return int(round(self.avail_gib * GIB_BYTES))

    @property
    def total_bytes(self) -> int:
        if self.total_bytes_exact is not None:
            return self.total_bytes_exact
        return int(round(self.total_gib * GIB_BYTES))


@dataclass(frozen=True)
class RunRecord:
    id: str
    repo_id: str
    branch: str = "main"
    status: str = "running"
    counted: bool = True
    ci_ready: bool = False
    worktree_dir: str | None = None
    head_sha: str | None = None
    submitted_head_sha: str | None = None
    created_at: int | None = None


@dataclass(frozen=True)
class StepRecord:
    run_id: str
    step_name: str
    status: str = "running"
    agent_pid: int | None = None
    round_started_at: int | None = None


@dataclass(frozen=True)
class InvocationRecord:
    rowid: int
    run_id: str
    step_name: str
    session_key: str | None = None
    agent: str = "claude"
    exit_status: str = "ok"
    started_at: int = 0
    completed_at: int = 0
    duration_ms: int = 0


@dataclass(frozen=True)
class RunStateSnapshot:
    runs: tuple[RunRecord, ...] = ()
    open_steps: Mapping[str, StepRecord] | None = field(default_factory=dict)
    invocations: tuple[InvocationRecord, ...] | None = ()
    repos: Mapping[str, str] | None = field(default_factory=dict)
    calibration_peaks: Mapping[str, tuple[int, int]] = field(default_factory=dict)
    active_term_bytes: tuple[int, int] | None = None
    agent_timeout_secs: float | None = float(DEFAULT_AGENT_TIMEOUT_SECS)
    census_error: str | None = None
    invocation_run_ids: frozenset[str] | None = None


@dataclass(frozen=True)
class FixtureSnapshot:
    run_state: RunStateSnapshot = field(default_factory=RunStateSnapshot)
    host: HostSnapshot = field(default_factory=lambda: HostSnapshot(avail_gib=32.0, total_gib=64.0, cpu_count=8))
    run_state_sequence: tuple[RunStateSnapshot, ...] = ()
    host_sequence: tuple[HostSnapshot, ...] = ()
    initial_now: float = 1000.0
    unreadable_error: str | None = None
    wake_writable: bool = True
    status_writable: bool = True


class AdmissionTelemetry(Protocol):
    def read_run_state(self) -> RunStateSnapshot: ...
    def probe_host(self, *, fresh: bool = False) -> HostSnapshot: ...
    def now(self) -> float: ...
    def sleep(self, seconds: float) -> None: ...
    def emit_supervision_event(
        self,
        kind: str,
        message: str,
        *,
        key: str = "",
        branch: str | None = None,
    ) -> bool: ...


@dataclass(frozen=True)
class RouteDecision:
    kind: Literal["fresh_pipeline_start", "transparent_subcommand", "non_pipeline"]
    nm_args: tuple[str, ...] | None = None
    routed_between: bool = False
    arg_source: bool | str = False
    chdir: str | None = None
    runs_directly: bool = False
    effective_cwd: Path | None = None

    @property
    def is_fresh_start(self) -> bool:
        return self.kind == "fresh_pipeline_start"

    @property
    def client_args(self) -> tuple[str, ...] | None:
        return self.nm_args

    @property
    def source_kind(self) -> str:
        if self.arg_source == ENV_SPLIT:
            return "env-S"
        if self.arg_source is True:
            return "shell-c"
        return "argv"


@dataclass(frozen=True)
class PendingCensus:
    pending_count: int = 0
    replaced_runs: frozenset[str] = frozenset()
    queued_pids: Mapping[str, set[int]] = field(default_factory=dict)
    attempt_states: Mapping[str, dict[str, object]] = field(default_factory=dict)
    activation_epoch: int | None = None
    unknown_reasons: tuple[str, ...] = ()


@dataclass(frozen=True)
class AdmissionRequest:
    priority: str = "other"
    self_run: str | None = None
    waiting_runs: frozenset[str] = frozenset()
    pool_dir: Path | None = None
    fresh: bool = False
    passes_needed: int = 1


@dataclass(frozen=True)
class AdmissionVerdict:
    action: Literal["admit", "wait", "refuse"]
    reason: str
    passes_needed: int
    projected_avail_gib: float
    diagnostic: dict[str, object]

    @property
    def outcome(self) -> Literal["admit", "wait", "refuse"]:
        return self.action

    @property
    def projected_bytes(self) -> int | None:
        val = self.diagnostic.get("projected_bytes")
        if isinstance(val, int) and not isinstance(val, bool):
            return val
        for tok in self.reason.split():
            if tok.startswith("projected=") and tok[len("projected=") :].isdigit():
                return int(tok[len("projected=") :])
        return None

    @property
    def exit_code(self) -> int:
        return 125 if self.action == "refuse" else 0


AdmissionDecision = AdmissionVerdict


def _log(message: str, fd: int = 2) -> None:
    line = f"fm-cpu-pass: {message}\n"
    if fd == 2 and sys.stderr is not None:
        with suppress(OSError, ValueError):
            sys.stderr.write(line)
            sys.stderr.flush()
            return
    with suppress(OSError):
        os.write(fd, line.encode("utf-8", "replace"))


def _sibling_module(module_name: str, filename: str):
    loaded = sys.modules.get(module_name)
    if loaded is not None:
        return loaded
    target = Path(__file__).with_name(filename)
    spec = importlib.util.spec_from_file_location(module_name, target)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {target}")
    loaded = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = loaded
    spec.loader.exec_module(loaded)
    return loaded


def go_duration_secs(text: str) -> float:
    units = {"h": 3600.0, "m": 60.0, "s": 1.0, "ms": 0.001}
    parts = re.findall(r"(\d+(?:\.\d+)?)(ms|h|m|s)", text)
    if not parts or "".join(num + unit for num, unit in parts) != text:
        raise ValueError(f"not a duration: {text!r}")
    return sum(float(num) * units[unit] for num, unit in parts)


def rank_quantile(values: Sequence[int], quantile: float) -> int:
    ordered = sorted(values)
    return ordered[max(0, math.ceil(quantile * len(ordered)) - 1)]


def active_term_from_readings(lines: Iterator[str] | Sequence[str], host: str, total: int) -> tuple[int, int] | None:
    best: int | None = None
    used = 0
    for line in lines:
        try:
            reading = json.loads(line)
            if reading.get("errors") or reading.get("host") != host or reading.get("total_bytes") != total:
                continue
            sizes = [
                run["rss_bytes"]
                for name, run in reading["runs"].items()
                if name.startswith("no-mistakes:")
            ]
        except (ValueError, KeyError, TypeError, AttributeError):
            continue
        if len(sizes) < MIN_QUALIFYING_RUNS or any(type(sz) is not int or sz < 0 for sz in sizes):
            continue
        value = -(-(sum(sizes) - max(sizes)) // (len(sizes) - 1))
        best = value if best is None else max(best, value)
        used += 1
    return None if best is None else (best, used)


class _SQLiteRunStore:
    """Private read-only adapter over ~/.no-mistakes/state.sqlite (?mode=ro / ?mode=ro&immutable=1)."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path

    def database_opens(self) -> bool:
        try:
            resolved = self.db_path.expanduser().resolve()
            if not resolved.is_file():
                return False
            with open(resolved, "rb") as fh:
                if fh.read(16) != b"SQLite format 3\x00":
                    return False
            wal_path = str(resolved) + "-wal"
            with suppress(FileNotFoundError):
                with open(wal_path, "rb"):
                    pass
            self._connect_and_query("PRAGMA database_list")
            return True
        except (OSError, sqlite3.Error, ValueError):
            return False

    def _connect_and_query(self, sql: str, params: tuple[object, ...] = ()) -> list[tuple[object, ...]]:
        resolved = self.db_path.expanduser().resolve()

        def run_uri(suffix: str) -> list[tuple[object, ...]]:
            with contextlib.closing(sqlite3.connect(resolved.as_uri() + suffix, uri=True)) as conn:
                return conn.execute(sql, params).fetchall()

        try:
            return run_uri("?mode=ro")
        except sqlite3.OperationalError as exc:
            if str(exc) != "unable to open database file":
                raise
            try:
                os.lstat(str(resolved) + "-wal")
                raise
            except FileNotFoundError:
                pass
        return run_uri("?mode=ro&immutable=1")

    def query(self, sql: str, params: tuple[object, ...] = ()) -> list[tuple[object, ...]]:
        return self._connect_and_query(sql, params)


class LiveHostTelemetry:
    """Production telemetry reading read-only state.sqlite, config.yaml, and host memory/process guards."""

    def __init__(
        self,
        nm_dir: Path | None = None,
        fm_home: Path | None = None,
        *,
        db_path: Path | None = None,
        config_path: Path | None = None,
        require_config: bool = True,
    ) -> None:
        self.nm_dir = (nm_dir if nm_dir is not None else (Path.home() / ".no-mistakes")).expanduser()
        self._explicit_fm_home = fm_home
        self._resolved_fm_home: Path | None = None
        self._require_config = require_config
        self._config_path = config_path if config_path is not None else (self.nm_dir / "config.yaml")
        eff_db = db_path if db_path is not None else (self.nm_dir / "state.sqlite")
        self._store = _SQLiteRunStore(eff_db)
        self._cached_host: tuple[float, HostSnapshot] | None = None
        self._active_term_cache: dict[str, object] = {}

    def resolve_root_home(self) -> Path:
        if self._explicit_fm_home is not None:
            return self._explicit_fm_home
        if self._resolved_fm_home is not None:
            return self._resolved_fm_home
        start = (
            os.environ.get("FM_HOME")
            or os.environ.get("FM_DURATION_HOME")
            or str(Path(__file__).resolve().parent.parent)
        )
        walk = subprocess.run(
            [
                "bash",
                "-c",
                '. "$1" && fm_firstmate_root_home "$2"',
                "bash",
                str(Path(__file__).with_name("fm-secondmate-parent-lib.sh")),
                start,
            ],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=LOCAL_READ_TIMEOUT_SECS,
            check=True,
        )
        home = walk.stdout.strip()
        if not home.startswith("/"):
            raise ValueError(f"no root home resolved from {start}")
        self._resolved_fm_home = Path(home)
        return self._resolved_fm_home

    def _read_agent_timeout(self) -> float | None:
        cfg_path = self._config_path
        if not cfg_path.exists():
            if self._require_config:
                raise SourceUnreadableError(f"missing config.yaml: {cfg_path}")
            return None
        try:
            text = cfg_path.read_text(encoding="utf-8")
            match = re.search(r'^agent_timeout:[ \t]*["\']?([^"\'\s#]+)', text, re.MULTILINE)
            return go_duration_secs(match.group(1)) if match else float(DEFAULT_AGENT_TIMEOUT_SECS)
        except (OSError, ValueError) as exc:
            if self._require_config:
                raise SourceUnreadableError(f"unreadable or invalid config.yaml {cfg_path}: {exc}") from exc
            return None

    def _read_calibration_and_term(self, host_snap: HostSnapshot | None) -> tuple[dict[str, tuple[int, int]], tuple[int, int] | None]:
        peaks: dict[str, tuple[int, int]] = {}
        term: tuple[int, int] | None = None
        if host_snap is None or not host_snap.memory_observed:
            return peaks, term
        report_stub = {
            "errors": [],
            "host": host_snap.host_name,
            "total_bytes": host_snap.total_bytes,
        }
        try:
            home = self.resolve_root_home()
            mem_guard = _sibling_module("fm_mem_guard", "fm-mem-guard.py")
            record, _ = mem_guard.host_record(
                home / "state" / ".memory-calibration.json",
                report_stub,
                "calibration",
                "fm-memory-calibration.v1",
                (),
            )
            if record is not None and isinstance(record.get("runs"), dict):
                for name, row in record["runs"].items():
                    if (
                        isinstance(name, str)
                        and name.startswith("no-mistakes:")
                        and isinstance(row, dict)
                        and type(row.get("samples")) is int
                        and type(row.get("peak_bytes")) is int
                        and row["peak_bytes"] > 0
                    ):
                        peaks[name] = (row["peak_bytes"], row["samples"])
        except Exception:
            pass

        try:
            home = self.resolve_root_home()
            readings_path = home / "state" / "memory-readings.jsonl"
            info = readings_path.stat()
            cache_key = (str(readings_path), info.st_size, info.st_mtime_ns, host_snap.host_name, host_snap.total_bytes)
            if self._active_term_cache.get("key") != cache_key:
                with open(readings_path, "r", encoding="utf-8", errors="replace") as fh:
                    val = active_term_from_readings(fh, host_snap.host_name, host_snap.total_bytes)
                self._active_term_cache = {"key": cache_key, "value": val}
            term = self._active_term_cache.get("value")  # type: ignore[assignment]
        except Exception:
            term = None
        return peaks, term

    def read_run_state(self) -> RunStateSnapshot:
        db_file = self.nm_dir / "state.sqlite"
        if not self._store.database_opens():
            raise SourceUnreadableError(f"cannot open SQLite state database {db_file}")

        agent_timeout = self._read_agent_timeout()

        try:
            run_rows = self._store.query(
                "SELECT id, repo_id, branch, status,"
                " status = 'running' AND ci_ready_at IS NULL AND awaiting_agent_since IS NULL,"
                " ci_ready_at IS NOT NULL, worktree_dir, head_sha, submitted_head_sha, created_at"
                " FROM runs"
            )
        except sqlite3.Error as exc:
            if not self._store.database_opens():
                raise SourceUnreadableError(f"cannot open SQLite state database {db_file}: {exc}") from exc
            return RunStateSnapshot(
                agent_timeout_secs=agent_timeout,
                census_error=f"run rows of {db_file} unreadable: {exc}",
            )

        runs = tuple(
            RunRecord(
                id=str(r[0]),
                repo_id=str(r[1] or ""),
                branch=str(r[2] or ""),
                status=str(r[3] or ""),
                counted=bool(r[4]),
                ci_ready=bool(r[5]),
                worktree_dir=str(r[6]) if isinstance(r[6], str) else None,
                head_sha=str(r[7]) if isinstance(r[7], str) else None,
                submitted_head_sha=str(r[8]) if isinstance(r[8], str) else None,
                created_at=r[9] if type(r[9]) is int else None,
            )
            for r in run_rows
        )

        open_steps: dict[str, StepRecord] | None = {}
        try:
            step_rows = self._store.query(
                "SELECT s.run_id, s.step_name, s.status, s.agent_pid, s.round_started_at"
                " FROM step_results s JOIN runs r ON r.id = s.run_id"
                " WHERE r.status = 'running' AND s.status IN ('running', 'fixing')"
                " ORDER BY s.run_id, s.step_order"
            )
            for sr in step_rows:
                open_steps[str(sr[0])] = StepRecord(
                    run_id=str(sr[0]),
                    step_name=str(sr[1]),
                    status=str(sr[2]),
                    agent_pid=sr[3] if type(sr[3]) is int else None,
                    round_started_at=sr[4] if type(sr[4]) is int else None,
                )
        except (OSError, sqlite3.Error, ValueError):
            open_steps = None

        running_ids = frozenset(r.id for r in runs if r.status == "running")
        invocations_list: list[InvocationRecord] | None = []
        if running_ids:
            try:
                inv_rows = self._store.query(
                    "SELECT i.rowid, i.run_id, i.step_name, i.session_key, i.agent,"
                    " i.exit_status, i.started_at, i.completed_at, i.duration_ms"
                    " FROM agent_invocations i JOIN runs r ON r.id = i.run_id"
                    " WHERE r.status = 'running'"
                )
                for ir in inv_rows:
                    invocations_list.append(
                        InvocationRecord(
                            rowid=int(ir[0]),  # type: ignore[arg-type]
                            run_id=str(ir[1] or ""),
                            step_name=str(ir[2] or ""),
                            session_key=str(ir[3]) if isinstance(ir[3], str) else None,
                            agent=str(ir[4] or ""),
                            exit_status=str(ir[5] or ""),
                            started_at=ir[6] if type(ir[6]) is int else 0,
                            completed_at=ir[7] if type(ir[7]) is int else 0,
                            duration_ms=ir[8] if type(ir[8]) is int else 0,
                        )
                    )
            except (OSError, sqlite3.Error, ValueError, TypeError):
                invocations_list = None

        repos_map: dict[str, str] | None = {}
        try:
            for repo_id, wpath in self._store.query("SELECT id, working_path FROM repos"):
                if isinstance(repo_id, str) and isinstance(wpath, str):
                    repos_map[repo_id] = wpath
        except (OSError, sqlite3.Error, ValueError):
            repos_map = None

        peaks, term = self._read_calibration_and_term(self.probe_host())

        return RunStateSnapshot(
            runs=runs,
            open_steps=open_steps,
            invocations=None if invocations_list is None else tuple(invocations_list),
            repos=repos_map,
            calibration_peaks=peaks,
            active_term_bytes=term,
            agent_timeout_secs=agent_timeout,
            census_error=None,
            invocation_run_ids=running_ids,
        )

    def read_step_invocations(self, step: str) -> tuple[InvocationRecord, ...] | None:
        try:
            inv_rows = self._store.query(
                "SELECT rowid, run_id, step_name, session_key, agent,"
                " exit_status, started_at, completed_at, duration_ms"
                " FROM agent_invocations"
                " WHERE step_name = ? AND exit_status = 'ok' AND duration_ms > 0",
                (step,),
            )
            return tuple(
                InvocationRecord(
                    rowid=int(ir[0]),  # type: ignore[arg-type]
                    run_id=str(ir[1] or ""),
                    step_name=str(ir[2] or ""),
                    session_key=str(ir[3]) if isinstance(ir[3], str) else None,
                    agent=str(ir[4] or ""),
                    exit_status=str(ir[5] or ""),
                    started_at=ir[6] if type(ir[6]) is int else 0,
                    completed_at=ir[7] if type(ir[7]) is int else 0,
                    duration_ms=ir[8] if type(ir[8]) is int else 0,
                )
                for ir in inv_rows
            )
        except (OSError, sqlite3.Error, ValueError, TypeError):
            return None

    @staticmethod
    def _parse_linux_proc_stat(stat_bytes: bytes) -> tuple[int, bool]:
        fields = stat_bytes.rsplit(b")", 1)[1].split()
        state = fields[0]
        ppid = int(fields[1])
        return ppid, state == b"Z"

    def _probe_processes(self, rss_by_ident: dict[tuple[int, int], tuple[int, str]]) -> tuple[tuple[ProcessSnapshot, ...], str | None]:
        if os.path.isdir("/proc/self") and sys.platform != "darwin":
            procs: list[ProcessSnapshot] = []
            for name in os.listdir("/proc"):
                if not name.isdigit():
                    continue
                pid = int(name)
                with suppress(OSError, IndexError, ValueError):
                    stat_bytes = Path(f"/proc/{pid}/stat").read_bytes()
                    ppid, is_zombie = self._parse_linux_proc_stat(stat_bytes)
                    argv: tuple[str, ...] = ()
                    if not is_zombie:
                        with suppress(OSError):
                            raw_cmd = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")[:-1]
                            argv = tuple(w.decode("utf-8", "surrogateescape") for w in raw_cmd)
                    procs.append(
                        ProcessSnapshot(
                            pid=pid,
                            ppid=ppid,
                            start_ticks=pid,
                            argv=argv,
                            is_zombie=is_zombie,
                        )
                    )
            return tuple(procs), f"no kernel process identity and coalition facts on {sys.platform}"

        if sys.platform != "darwin":
            return (), f"no kernel process identity and coalition facts on {sys.platform}"

        try:
            info = _sibling_module("fm_proc_info", "fm-proc-info.py")
            found: dict[int, list[object]] = {}
            all_pids_uid_zomb: list[tuple[int, int, int, bool]] = []
            for record in info.kinfo_table():
                pid = struct.unpack_from("i", record, info.P_PID)[0]
                if pid <= 0:
                    continue
                is_zomb = record[info.P_STAT] == info.SZOMB
                uid = struct.unpack_from("I", record, info.E_UID)[0]
                ppid_raw = struct.unpack_from("i", record, info.E_PPID)[0]
                if is_zomb:
                    all_pids_uid_zomb.append((pid, ppid_raw, uid, True))
                    continue
                seconds, micros = info.process_identity(record)
                traced = struct.unpack_from("i", record, info.P_FLAG)[0] & info.P_TRACED
                parent = None if traced else ppid_raw
                found[pid] = [parent, seconds * 1000000 + micros, info.coalition(pid), uid]

            for _ in range(1, COALITION_READ_TRIES):
                missing = [pid for pid, entry in found.items() if entry[2] is None]
                if not missing:
                    break
                time.sleep(0.01)
                for pid in missing:
                    found[pid][2] = info.coalition(pid)

            after_idents: dict[int, int] = {}
            with suppress(Exception):
                for rec2 in info.kinfo_table():
                    p2 = struct.unpack_from("i", rec2, info.P_PID)[0]
                    if p2 <= 0 or rec2[info.P_STAT] == info.SZOMB:
                        continue
                    s2, m2 = info.process_identity(rec2)
                    after_idents[p2] = s2 * 1000000 + m2

            out: list[ProcessSnapshot] = []
            for pid, entry in found.items():
                parent, start_us, coal, uid = entry[0], int(entry[1]), entry[2], int(entry[3])  # type: ignore[arg-type]
                same = after_idents.get(pid) == start_us
                rss_val, rss_src = rss_by_ident.get((pid, start_us), (0, "none"))
                argv_tuple: tuple[str, ...] = ()
                with suppress(Exception):
                    data = info.sysctl(info.CTL_KERN, info.KERN_PROCARGS2, pid)
                    argc = struct.unpack_from("i", data, 0)[0]
                    words = data[4:].split(b"\0", 1)[1].lstrip(b"\0").split(b"\0")[:argc]
                    if argc >= 1 and len(words) >= argc:
                        argv_tuple = tuple(w.decode("utf-8", "surrogateescape") for w in words)
                out.append(
                    ProcessSnapshot(
                        pid=pid,
                        ppid=parent if isinstance(parent, int) else None,
                        start_ticks=start_us,
                        rss_bytes=rss_val,
                        rss_source=rss_src,
                        coalition=coal if (same and isinstance(coal, int)) else None,
                        argv=argv_tuple,
                        uid=uid,
                        is_zombie=False,
                    )
                )
            for pid, ppid_raw, uid, _ in all_pids_uid_zomb:
                out.append(
                    ProcessSnapshot(
                        pid=pid,
                        ppid=ppid_raw,
                        start_ticks=0,
                        rss_bytes=0,
                        rss_source="none",
                        coalition=None,
                        argv=(),
                        uid=uid,
                        is_zombie=True,
                    )
                )
            if not found:
                return tuple(out), "empty kernel process table"
            return tuple(out), None
        except Exception as exc:
            return (), str(exc)

    def probe_host(self, *, fresh: bool = False) -> HostSnapshot:
        now_mono = time.monotonic()
        if not fresh and self._cached_host is not None and (now_mono - self._cached_host[0]) < OBSERVE_EVERY_SECS:
            return self._cached_host[1]

        raw_cpus = os.cpu_count()
        if raw_cpus is None or raw_cpus < 1:
            raise SourceUnreadableError("cannot read a positive native CPU count")
        cores = resolve_pool_size()
        if cores < 1:
            raise SourceUnreadableError("cannot read a positive native CPU count")
        reasons: list[str] = []
        avail_b = 0
        total_b = 0
        swap_gib = 0.0
        pressure = 0
        host_name = "unknown"
        mem_ok = False
        run_rss_map: dict[str, dict[str, int]] = {}
        rss_by_ident: dict[tuple[int, int], tuple[int, str]] = {}

        if sys.platform == "darwin" or os.environ.get("FM_MEMORY_FIXTURE_DIR"):
            try:
                guard = _sibling_module("fm_mem_guard", "fm-mem-guard.py")
                report = guard.admission_sample()
                deferred, _, _ = guard.admission_evaluate(report, None)
                reasons.extend(f"memory: {text}" for text in deferred)
                if not report.get("errors"):
                    mem_ok = True
                    avail_b = int(report.get("available_bytes") or 0)
                    total_b = int(report.get("total_bytes") or 0)
                    host_name = str(report.get("host") or "unknown")
                    pressure = int(report.get("pressure_level") or 0)
                    swap_gib = float(report.get("swap_used_bytes") or 0) / GIB_BYTES
                    raw_runs = report.get("runs") or {}
                    if isinstance(raw_runs, dict):
                        for k, row in raw_runs.items():
                            if isinstance(row, dict) and type(row.get("rss_bytes")) is int:
                                run_rss_map[str(k)] = {
                                    "rss_bytes": row["rss_bytes"],
                                    "processes": int(row.get("processes") or 0),
                                }
                            else:
                                reasons.append(f"unknown_mem_row:{k}")
                    for prow in report.get("processes") or []:
                        if (
                            isinstance(prow, dict)
                            and type(prow.get("pid")) is int
                            and type(prow.get("start_us")) is int
                            and type(prow.get("rss_bytes")) is int
                        ):
                            rss_by_ident[(prow["pid"], prow["start_us"])] = (
                                prow["rss_bytes"],
                                str(prow.get("rss_source") or "none"),
                            )
            except Exception as exc:
                reasons.append(f"memory: observation failed: {exc}")

        try:
            proc_guard = _sibling_module("fm_proc_guard", "fm-proc-guard.py")
            source = proc_guard.open_source()
            limit, limit_source = source.limit()
            count = source.count()
            if limit is None and source.name != "linux":
                reasons.append(f"process limit unreadable: {limit_source}")
            elif limit and count > limit * proc_guard.WARN_PERCENT / 100.0:
                reasons.append(f"process pile-up: {count} of {limit} user processes")
        except Exception as exc:
            reasons.append(f"process count unreadable: {exc}")

        procs, proc_err = self._probe_processes(rss_by_ident)
        snap = HostSnapshot(
            avail_gib=avail_b / GIB_BYTES,
            total_gib=total_b / GIB_BYTES,
            swap_used_gib=swap_gib,
            pressure_level=pressure,
            cpu_count=cores,
            processes=procs,
            avail_bytes_exact=avail_b,
            total_bytes_exact=total_b,
            run_rss=run_rss_map,
            defer_reasons=tuple(reasons),
            host_name=host_name,
            memory_observed=mem_ok,
            proc_table_error=proc_err,
        )
        self._cached_host = (now_mono, snap)
        return snap

    def now(self) -> float:
        return time.monotonic()

    def epoch_now(self) -> float:
        return time.time()

    def sleep(self, seconds: float) -> None:
        time.sleep(seconds)

    def emit_supervision_event(
        self,
        kind: str,
        message: str,
        *,
        key: str = "",
        branch: str | None = None,
    ) -> bool:
        if kind == "status_log":
            if not isinstance(branch, str) or not branch.startswith("fm/") or not branch[3:] or "/" in branch[3:]:
                return False
            try:
                state_dir = self.resolve_root_home() / "state"
            except Exception:
                return False
            task = branch[3:]
            if not (state_dir / f"{task}.meta").exists():
                return False
            line = f"launch-gate [at={int(self.epoch_now())}] [key={key}]: {message}"
            try:
                done = subprocess.run(
                    [
                        "bash",
                        str(Path(__file__).with_name("fm-status-append.sh")),
                        str(state_dir / f"{task}.status"),
                        line,
                    ],
                    # fm-status-append.sh waits at most 10 s for the log's lock; five uncontended appends took at most 0.01 s.
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.PIPE,
                    # measured: value=30 date=2026-11-15 host=Mac-Studio.local margin=3
                    timeout=30,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                _log(f"launch-gate: status-log line not recorded ({exc}): {message}")
                return False
            if done.returncode != 0:
                _log(f"launch-gate: status-log line not recorded (exit {done.returncode}): {message}")
            return done.returncode == 0

        payload = f"launch-gate: {message}" if kind.startswith("launch_gate") else message
        eff_key = key or kind
        try:
            home = self.resolve_root_home()
            subprocess.run(
                [
                    "bash",
                    "-c",
                    '. "$1" && FM_WAKE_PENDING_KIND=check FM_WAKE_PENDING_KEY=$2 FM_WAKE_PENDING_PAYLOAD=$3'
                    " && fm_wake_pending_settle",
                    "bash",
                    str(Path(__file__).with_name("fm-wake-lib.sh")),
                    eff_key,
                    f"check: {payload}",
                ],
                env=dict(os.environ, FM_HOME=str(home)),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                check=True,
            )
            return True
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            _log(f"check not recorded ({exc}): {payload}")
            return False


def _parse_run_state_dict(data: Mapping[str, object]) -> RunStateSnapshot:
    runs_raw = data.get("runs") or []
    runs = tuple(
        RunRecord(
            id=str(r["id"]),
            repo_id=str(r.get("repo_id", "repo-1")),
            branch=str(r.get("branch", "main")),
            status=str(r.get("status", "running")),
            counted=bool(r.get("counted", r.get("status", "running") == "running")),
            ci_ready=bool(r.get("ci_ready", False)),
            worktree_dir=str(r["worktree_dir"]) if isinstance(r.get("worktree_dir"), str) else None,
            head_sha=str(r["head_sha"]) if isinstance(r.get("head_sha"), str) else None,
            submitted_head_sha=str(r["submitted_head_sha"]) if isinstance(r.get("submitted_head_sha"), str) else None,
            created_at=int(r["created_at"]) if isinstance(r.get("created_at"), int) else None,
        )
        for r in runs_raw  # type: ignore[union-attr]
        if isinstance(r, Mapping)
    )
    if data.get("open_steps") is None and "open_steps" in data:
        open_steps: dict[str, StepRecord] | None = None
    else:
        open_steps = {}
        raw_steps = data.get("open_steps") or {}
        if isinstance(raw_steps, Mapping):
            for run_id, sr in raw_steps.items():
                if isinstance(sr, Mapping):
                    open_steps[str(run_id)] = StepRecord(
                        run_id=str(run_id),
                        step_name=str(sr.get("step_name", "test")),
                        status=str(sr.get("status", "running")),
                        agent_pid=int(sr["agent_pid"]) if isinstance(sr.get("agent_pid"), int) else None,
                        round_started_at=int(sr["round_started_at"]) if isinstance(sr.get("round_started_at"), int) else None,
                    )
    inv_list: list[InvocationRecord] | None = None if "invocations" in data and data["invocations"] is None else []
    for idx, ir in enumerate(data.get("invocations") or (), start=1):  # type: ignore[arg-type]
        if isinstance(ir, Mapping) and inv_list is not None:
            inv_list.append(
                InvocationRecord(
                    rowid=int(ir.get("rowid", idx)),
                    run_id=str(ir.get("run_id", "")),
                    step_name=str(ir.get("step_name", "ci")),
                    session_key=str(ir["session_key"]) if isinstance(ir.get("session_key"), str) else None,
                    agent=str(ir.get("agent", "claude")),
                    exit_status=str(ir.get("exit_status", "ok")),
                    started_at=int(ir.get("started_at", 0)),
                    completed_at=int(ir.get("completed_at", 0)),
                    duration_ms=int(ir.get("duration_ms", 0)),
                )
            )
    repos: dict[str, str] | None = (
        None
        if "repos" in data and data["repos"] is None
        else {str(k): str(v) for k, v in (data.get("repos") or {}).items()}  # type: ignore[union-attr]
    )
    peaks: dict[str, tuple[int, int]] = {}
    raw_peaks = data.get("calibration_peaks")
    if isinstance(raw_peaks, Mapping):
        for k, v in raw_peaks.items():
            if isinstance(v, (list, tuple)) and len(v) == 2:
                peaks[str(k)] = (int(v[0]), int(v[1]))
            elif isinstance(v, int):
                peaks[str(k)] = (int(v), 2)
    elif isinstance(raw_peaks, (list, tuple)):
        for idx, pval in enumerate(raw_peaks):
            if isinstance(pval, (int, float)):
                peaks[f"no-mistakes:repo/run-{idx}"] = (int(pval), 2)
    at_raw = data.get("active_term_bytes")
    if isinstance(at_raw, (list, tuple)) and len(at_raw) == 2:
        active_term: tuple[int, int] | None = (int(at_raw[0]), int(at_raw[1]))
    elif isinstance(at_raw, int) and not isinstance(at_raw, bool):
        active_term = (int(at_raw), 2)
    else:
        active_term = None
    timeout_raw = data.get("agent_timeout_secs", float(DEFAULT_AGENT_TIMEOUT_SECS))
    timeout_val = float(timeout_raw) if isinstance(timeout_raw, (int, float)) else None
    census_err = str(data["census_error"]) if isinstance(data.get("census_error"), str) else None
    return RunStateSnapshot(
        runs=runs,
        open_steps=open_steps,
        invocations=None if inv_list is None else tuple(inv_list),
        repos=repos,
        calibration_peaks=peaks,
        active_term_bytes=active_term,
        agent_timeout_secs=timeout_val,
        census_error=census_err,
    )


def _parse_host_dict(data: Mapping[str, object]) -> HostSnapshot:
    avail_exact = int(data["avail_bytes"]) if isinstance(data.get("avail_bytes"), int) else None
    total_exact = int(data["total_bytes"]) if isinstance(data.get("total_bytes"), int) else None
    avail_gib = float(data.get("avail_gib", (avail_exact / GIB_BYTES) if avail_exact is not None else 32.0))  # type: ignore[arg-type]
    total_gib = float(data.get("total_gib", (total_exact / GIB_BYTES) if total_exact is not None else 64.0))  # type: ignore[arg-type]
    procs = tuple(
        ProcessSnapshot(
            pid=int(p["pid"]),
            ppid=int(p["ppid"]) if isinstance(p.get("ppid"), int) else None,
            start_ticks=int(p.get("start_ticks", p.get("start_us", 100))),
            cputime_ns=int(p.get("cputime_ns", 0)),
            rss_bytes=int(p.get("rss_bytes", 0)),
            rss_source=str(p.get("rss_source", "task")),
            coalition=int(p["coalition"]) if isinstance(p.get("coalition"), int) else None,
            argv=tuple(str(x) for x in (p.get("argv") or ())),
            uid=int(p["uid"]) if isinstance(p.get("uid"), int) else None,
            is_zombie=bool(p.get("is_zombie", False)),
        )
        for p in (data.get("processes") or ())  # type: ignore[arg-type]
        if isinstance(p, Mapping)
    )
    run_rss: dict[str, dict[str, int]] = {}
    for k, row in (data.get("run_rss") or {}).items():  # type: ignore[union-attr]
        if isinstance(row, Mapping):
            run_rss[str(k)] = {
                "rss_bytes": int(row.get("rss_bytes", 0)),
                "processes": int(row.get("processes", 1)),
            }
        elif isinstance(row, int):
            run_rss[str(k)] = {"rss_bytes": row, "processes": 1}
    return HostSnapshot(
        avail_gib=avail_gib,
        total_gib=total_gib,
        swap_used_gib=float(data.get("swap_used_gib", 0.0)),  # type: ignore[arg-type]
        pressure_level=int(data.get("pressure_level", 0)),  # type: ignore[arg-type]
        cpu_count=int(data.get("cpu_count", 4)),  # type: ignore[arg-type]
        processes=procs,
        avail_bytes_exact=avail_exact,
        total_bytes_exact=total_exact,
        run_rss=run_rss,
        defer_reasons=tuple(str(x) for x in (data.get("defer_reasons") or ())),  # type: ignore[arg-type]
        host_name=str(data.get("host_name", "fixture-host")),
        memory_observed=bool(data.get("memory_observed", True)),
        proc_table_error=str(data["proc_table_error"]) if isinstance(data.get("proc_table_error"), str) else None,
    )


class FixtureTelemetry:
    """Deterministic in-memory or JSON-backed adapter with programmable snapshots and virtual clock."""

    def __init__(self, snapshot: FixtureSnapshot | Mapping[str, object] | Path) -> None:
        self._path: Path | None = None
        self._raw_cfg: dict[str, object] = {}
        self.events: list[dict[str, object]] = []
        self._run_idx = 0
        self._host_idx = 0
        self._last_cfg_now: float | None = None

        if isinstance(snapshot, Path):
            self._path = snapshot
            self._reload_from_path(initial=True)
        elif isinstance(snapshot, Mapping):
            self._raw_cfg = dict(snapshot)
            self._snap = self._build_fixture_snapshot(self._raw_cfg)
            self._clock = self._snap.initial_now
            self._last_cfg_now = self._snap.initial_now
        else:
            self._snap = snapshot
            self._clock = snapshot.initial_now
            self._last_cfg_now = snapshot.initial_now

    def _build_fixture_snapshot(self, cfg: Mapping[str, object]) -> FixtureSnapshot:
        rs_raw = cfg.get("run_state") if isinstance(cfg.get("run_state"), Mapping) else cfg
        host_raw = cfg.get("host") if isinstance(cfg.get("host"), Mapping) else cfg
        rs_seq = tuple(
            _parse_run_state_dict(item)
            for item in (cfg.get("run_state_sequence") or ())  # type: ignore[arg-type]
            if isinstance(item, Mapping)
        )
        host_seq = tuple(
            _parse_host_dict(item)
            for item in (cfg.get("host_sequence") or ())  # type: ignore[arg-type]
            if isinstance(item, Mapping)
        )
        return FixtureSnapshot(
            run_state=_parse_run_state_dict(rs_raw),  # type: ignore[arg-type]
            host=_parse_host_dict(host_raw),  # type: ignore[arg-type]
            run_state_sequence=rs_seq,
            host_sequence=host_seq,
            initial_now=float(cfg.get("now", 1000.0)),  # type: ignore[arg-type]
            unreadable_error=str(cfg["unreadable_error"]) if isinstance(cfg.get("unreadable_error"), str) else None,
            wake_writable=bool(cfg.get("wake_writable", True)),
            status_writable=bool(cfg.get("status_writable", True)),
        )

    def _reload_from_path(self, *, initial: bool = False) -> None:
        assert self._path is not None
        try:
            cfg = json.loads(self._path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise SourceUnreadableError(f"cannot read fixture {self._path}: {exc}") from exc
        if not isinstance(cfg, dict):
            raise SourceUnreadableError(f"fixture {self._path} must be a JSON object")
        self._raw_cfg = cfg
        self._snap = self._build_fixture_snapshot(cfg)
        if initial:
            self._clock = self._snap.initial_now
            self._last_cfg_now = self._snap.initial_now
        elif "now" in cfg and isinstance(cfg["now"], (int, float)):
            new_now = float(cfg["now"])
            if new_now != self._last_cfg_now:
                self._clock = new_now
                self._last_cfg_now = new_now
        clock_file = cfg.get("clock_file")
        if isinstance(clock_file, str) and Path(clock_file).is_file():
            with suppress(OSError, ValueError):
                self._clock = float(Path(clock_file).read_text(encoding="utf-8").strip())

    def read_run_state(self) -> RunStateSnapshot:
        if self._path is not None:
            self._reload_from_path()
        if self._snap.unreadable_error:
            raise SourceUnreadableError(self._snap.unreadable_error)
        nm_dir = self._raw_cfg.get("nm_dir")
        if isinstance(nm_dir, str) and nm_dir:
            fm_home_raw = self._raw_cfg.get("fm_home")
            live = LiveHostTelemetry(
                nm_dir=Path(nm_dir),
                fm_home=Path(fm_home_raw) if isinstance(fm_home_raw, str) and fm_home_raw else None,
            )
            live_host = self.probe_host(fresh=False)
            live._cached_host = (time.monotonic(), live_host)
            return live.read_run_state()
        if self._snap.run_state_sequence:
            idx = min(self._run_idx, len(self._snap.run_state_sequence) - 1)
            self._run_idx += 1
            return self._snap.run_state_sequence[idx]
        return self._snap.run_state

    def read_step_invocations(self, step: str) -> tuple[InvocationRecord, ...] | None:
        if self._path is not None:
            self._reload_from_path()
        nm_dir = self._raw_cfg.get("nm_dir")
        if isinstance(nm_dir, str) and nm_dir:
            fm_home_raw = self._raw_cfg.get("fm_home")
            live = LiveHostTelemetry(
                nm_dir=Path(nm_dir),
                fm_home=Path(fm_home_raw) if isinstance(fm_home_raw, str) and fm_home_raw else None,
            )
            return live.read_step_invocations(step)
        return self._snap.run_state.invocations

    def probe_host(self, *, fresh: bool = False) -> HostSnapshot:
        _ = fresh
        if self._path is not None:
            self._reload_from_path()
        if self._snap.host_sequence:
            idx = min(self._host_idx, len(self._snap.host_sequence) - 1)
            self._host_idx += 1
            return self._snap.host_sequence[idx]
        base_host = self._snap.host
        if self._raw_cfg.get("include_live_processes"):
            live = LiveHostTelemetry()
            live_procs, _ = live._probe_processes({})
            merged = list(base_host.processes) + list(live_procs)
            return HostSnapshot(
                avail_gib=base_host.avail_gib,
                total_gib=base_host.total_gib,
                swap_used_gib=base_host.swap_used_gib,
                pressure_level=base_host.pressure_level,
                cpu_count=base_host.cpu_count,
                processes=tuple(merged),
                avail_bytes_exact=base_host.avail_bytes_exact,
                total_bytes_exact=base_host.total_bytes_exact,
                run_rss=base_host.run_rss,
                defer_reasons=base_host.defer_reasons,
                host_name=base_host.host_name,
                memory_observed=base_host.memory_observed,
                proc_table_error=base_host.proc_table_error,
            )
        return base_host

    def now(self) -> float:
        if self._path is not None:
            with suppress(SourceUnreadableError):
                self._reload_from_path()
        return self._clock

    def epoch_now(self) -> float:
        return self.now()

    def sleep(self, seconds: float) -> None:
        if self._raw_cfg.get("real_sleep"):
            time.sleep(min(seconds, 0.05))
        self._clock += max(0.0, float(seconds))

    def record_wait_reason(self, reason: str) -> None:
        if self._path is not None:
            with suppress(SourceUnreadableError):
                self._reload_from_path()
        target = self._raw_cfg.get("sleep_reasons_file")
        if isinstance(target, str) and target:
            with suppress(OSError):
                with open(target, "a", encoding="utf-8") as fh:
                    fh.write(f"{reason}\n")

    def emit_supervision_event(
        self,
        kind: str,
        message: str,
        *,
        key: str = "",
        branch: str | None = None,
    ) -> bool:
        if self._path is not None:
            with suppress(SourceUnreadableError):
                self._reload_from_path()
        allowed = self._snap.status_writable if kind == "status_log" else self._snap.wake_writable
        rec = {"kind": kind, "message": message, "key": key, "branch": branch, "ok": allowed, "at": self._clock}
        self.events.append(rec)
        events_file = self._raw_cfg.get("events_file")
        if isinstance(events_file, str) and events_file:
            with suppress(OSError):
                with open(events_file, "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(rec, sort_keys=True) + "\n")
        fm_home_raw = self._raw_cfg.get("fm_home")
        if allowed and isinstance(fm_home_raw, str) and fm_home_raw:
            live = LiveHostTelemetry(fm_home=Path(fm_home_raw))
            return live.emit_supervision_event(kind, message, key=key, branch=branch)
        return allowed


def _resolve_default_telemetry() -> AdmissionTelemetry:
    if os.environ.get(ALLOW_FIXTURE_ENV) == "1":
        fx = os.environ.get(FIXTURE_PATH_ENV, "").strip()
        if fx:
            return FixtureTelemetry(Path(fx))
    return LiveHostTelemetry()


def _wrapper_operands(
    name: str,
    rest: list[str],
) -> tuple[list[str], str | None, str | None] | None:
    short, valued = TRANSPARENT[name]
    chdir: str | None = None
    while rest:
        word = rest[0]
        if word == "--":
            return rest[1:], None, chdir
        if name == "env" and (word == "-" or (not word.startswith("-") and "=" in word)):
            rest = rest[1:]
            continue
        if not word.startswith("-") or word == "-":
            return rest, None, chdir
        rest = rest[1:]
        if word.startswith("--"):
            option, equals, value = word.partition("=")
            if option in valued and not equals:
                value, rest = (rest[0] if rest else ""), rest[1:]
            if option == "--split-string":
                return rest, value, chdir
            if name == "env" and option == "--chdir":
                chdir = value
            continue
        for index, letter in enumerate(word[1:], 1):
            if name == "command" and letter in "vV":
                return None
            if letter in short:
                value = word[index + 1 :]
                if not value:
                    value, rest = (rest[0] if rest else ""), rest[1:]
                if name == "env" and letter == "S":
                    return rest, value, chdir
                if name == "env" and letter == "C":
                    chdir = value
                break
    return rest, None, chdir


def _shell_command_string(command: Sequence[str], index: int) -> str | None:
    pos = index + 1
    while pos < len(command):
        opt = command[pos]
        if opt in ("-", "--") or opt[:1] not in ("-", "+"):
            return None
        if opt.startswith("-") and not opt.startswith("--") and "c" in opt[1:]:
            return command[pos + 1] if pos + 1 < len(command) else None
        takes_val = opt in ("--rcfile", "--init-file") or (not opt.startswith("--") and opt[-1] in "oO")
        pos += 2 if takes_val else 1
    return None


def _without_shell_comments(string: str) -> str:
    kept: list[str] = []
    quote, index, word_start = "", 0, True
    while index < len(string):
        ch = string[index]
        if ch == "#" and word_start:
            end = string.find("\n", index)
            index = len(string) if end < 0 else end
            continue
        step = 2 if ch == "\\" and quote != "'" else 1
        kept.append(string[index : index + step])
        if ch in "'\"" and quote in ("", ch):
            quote = "" if quote else ch
        word_start = not quote and ch in (" \t\r" + SHELL_OPERATOR_CHARS)
        index += step
    return "".join(kept)


def _shell_string_start(string: str) -> tuple[list[str], bool, bool | str, str | None] | None:
    try:
        lexer = shlex.shlex(_without_shell_comments(string), posix=True, punctuation_chars=SHELL_OPERATOR_CHARS)
        lexer.whitespace = " \t\r"
        lexer.whitespace_split = True
        lexer.commenters = ""
        words = list(lexer)
    except ValueError:
        return None
    simple: list[str] = []
    target = False
    for word in words + [";"]:
        operator = bool(word) and not word.strip(SHELL_OPERATOR_CHARS)
        if operator and ("<" in word or ">" in word):
            if simple and simple[-1].isdigit():
                simple.pop()
            target = True
        elif operator:
            found = start_route(simple)
            if found is not None:
                return found
            simple, target = [], False
        elif target:
            target = False
        else:
            simple.append(word)
    return None


def start_route(command: Sequence[str]) -> tuple[list[str], bool, bool | str, str | None] | None:
    routed = False
    expanded = False
    chdir: str | None = None
    words = list(command)
    while words:
        while words and "=" in words[0] and words[0].split("=", 1)[0].isidentifier():
            words = words[1:]
        if not words:
            return None
        name = os.path.basename(words[0])
        rest = words[1:]
        if name == "no-mistakes":
            fresh = rest[:1] == ["rerun"] or (
                rest[:2] == ["axi", "run"]
                and any(
                    opt in INTENT_OPTIONS or opt.startswith(tuple(i + "=" for i in INTENT_OPTIONS))
                    for opt in rest[2:]
                )
            )
            return (rest, routed, ENV_SPLIT if expanded else False, chdir) if fresh else None
        if name in TRANSPARENT:
            operands = _wrapper_operands(name, rest)
            if operands is None:
                return None
            words, split, into = operands
            if into is not None:
                chdir = os.path.join(chdir or "", into)
            if split is not None:
                try:
                    words = ["env"] + shlex.split(split) + words
                except ValueError:
                    return None
                expanded = True
            continue
        if name.rstrip("0123456789.").lower() == "python":
            while rest and rest[0].startswith("-"):
                if rest[0] in ("-c", "-m"):
                    return None
                rest = rest[1:]
            words = rest
            continue
        if name in SHELLS:
            cmd_str = _shell_command_string(words, 0)
            if cmd_str is None:
                while rest and rest[0].startswith(("-", "+")) and rest[0] not in ("-", "--"):
                    rest = rest[2:] if rest[0] in ("-o", "+o", "--rcfile", "--init-file") else rest[1:]
                words = rest[1:] if rest[:1] == ["--"] else rest
                continue
            found = _shell_string_start(cmd_str)
            if found is None:
                return None
            src: bool | str = ENV_SPLIT if expanded or found[2] == ENV_SPLIT else True
            merged_dir = os.path.join(chdir or "", found[3] or "") or None
            return found[0], routed or found[1], src, merged_dir
        if name in ROUTES:
            if name == "fm-mem-guard.sh" and rest[:2] == ["run", "--"]:
                words, routed = rest[2:], True
                continue
            if name == "fm-duration.py" and rest[:1] == ["run"] and "--" in rest:
                own = "--pipeline-admitted" in rest[: rest.index("--")]
                words, routed = rest[rest.index("--") + 1 :], routed or not own
                continue
            if (name.startswith("fm-cpu-pass.") or name == "fm_pipeline_admission.py") and rest[:1] == ["pipeline-start"] and "--" in rest:
                words, routed = rest[rest.index("--") + 1 :], True
                continue
        return None
    return None


def runs_client_directly(command: Sequence[str]) -> bool:
    words = list(command)
    while words:
        while words and "=" in words[0] and words[0].split("=", 1)[0].isidentifier():
            words = words[1:]
        if not words:
            return False
        name, rest = os.path.basename(words[0]), words[1:]
        if name == "no-mistakes":
            return True
        if name in TRANSPARENT:
            operands = _wrapper_operands(name, rest)
            if operands is None:
                return False
            words, split, _ = operands
            if split is not None:
                try:
                    words = ["env"] + shlex.split(split) + words
                except ValueError:
                    return False
            continue
        if name == "fm-mem-guard.sh" and rest[:2] == ["run", "--"]:
            words = rest[2:]
            continue
        if name == "fm-duration.py" and rest[:1] == ["run"] and "--" in rest:
            words = rest[rest.index("--") + 1 :]
            continue
        if (name.startswith("fm-cpu-pass.") or name == "fm_pipeline_admission.py") and rest[:1] == ["pipeline-start"] and "--" in rest:
            words = rest[rest.index("--") + 1 :]
            continue
        if (
            name.rstrip("0123456789.").lower() == "python"
            and rest
            and os.path.basename(rest[0]) in ("fm-duration.py", "fm-cpu-pass.py", "fm_pipeline_admission.py")
        ):
            words = rest
            continue
        return False
    return False


def inspect_route(
    argv: Sequence[str],
    *,
    env: Mapping[str, str] | None = None,
    cwd: Path | None = None,
) -> RouteDecision:
    _ = env
    cmd = list(argv)
    route = start_route(cmd)
    direct = runs_client_directly(cmd)
    if route is not None:
        eff_cwd = (cwd / route[3]) if (cwd is not None and route[3]) else cwd
        return RouteDecision(
            kind="fresh_pipeline_start",
            nm_args=tuple(route[0]),
            routed_between=route[1],
            arg_source=route[2],
            chdir=route[3],
            runs_directly=direct,
            effective_cwd=eff_cwd,
        )
    if direct or (bool(cmd) and os.path.basename(cmd[0]) == "no-mistakes"):
        return RouteDecision(
            kind="transparent_subcommand",
            nm_args=tuple(cmd[1:]) if cmd and os.path.basename(cmd[0]) == "no-mistakes" else None,
            runs_directly=True,
        )
    return RouteDecision(
        kind="non_pipeline",
        runs_directly=False,
    )


def fresh_pipeline_start(command: Sequence[str]) -> bool:
    return inspect_route(command).is_fresh_start


def _is_intercept_dir(entry: str) -> bool:
    link = os.path.join(entry, "no-mistakes")
    return os.path.islink(link) and os.path.basename(os.path.realpath(link)) == "fm-cpu-pass.sh"


def without_intercept(env: Mapping[str, str]) -> dict[str, str]:
    out = dict(env)
    out.pop(INTERCEPT_PRIORITY_ENV, None)
    if "PATH" in out:
        out["PATH"] = os.pathsep.join(
            entry for entry in out["PATH"].split(os.pathsep) if not (entry and _is_intercept_dir(entry))
        )
    return out


def intercept_dir() -> str:
    digest = hashlib.sha256(INTERCEPT_TARGET.encode()).hexdigest()[:12]
    candidates = [tempfile.gettempdir()]
    with suppress(ValueError, OSError, AttributeError):
        candidates.append(os.confstr("CS_DARWIN_USER_TEMP_DIR") or "")
    candidates.append("/tmp")
    outside = [
        path
        for path in candidates
        if path
        and not any(
            os.path.exists(os.path.join(parent, ".git"))
            for parent in [os.path.realpath(path)] + [str(p) for p in Path(os.path.realpath(path)).parents]
        )
    ]
    if not outside:
        raise OSError("every temporary directory is inside a git work tree")
    directory = os.path.join(outside[0], f"fm-exec-intercept-{os.getuid()}-{digest}")
    with suppress(FileExistsError):
        os.mkdir(directory, 0o700)
    info = os.lstat(directory)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or (info.st_mode & 0o022):
        raise OSError(f"{directory} is not a private directory of this user")
    link = os.path.join(directory, "no-mistakes")
    if not (os.path.islink(link) and os.readlink(link) == INTERCEPT_TARGET):
        temp_link = f"{link}.{os.getpid()}"
        with suppress(FileNotFoundError):
            os.unlink(temp_link)
        os.symlink(INTERCEPT_TARGET, temp_link)
        os.replace(temp_link, link)
    return directory


def with_intercept(
    env: Mapping[str, str],
    priority: str,
    *,
    telemetry: AdmissionTelemetry | None = None,
) -> dict[str, str] | None:
    out = without_intercept(env)
    try:
        directory = intercept_dir()
    except OSError as exc:
        text = (
            f"the no-mistakes exec interception is unavailable in this home ({exc}): a command naming no-mistakes is "
            "admitted as one fresh start; any other command runs at once, and a fresh start inside it is admitted "
            "only by run-creation admission (nm-run-creation-admission)"
        )
        _log("pipeline-start: " + text)
        tel = telemetry or _resolve_default_telemetry()
        tel.emit_supervision_event("exec-interception-unavailable", "pipeline-start: " + text, key="exec-interception-unavailable")
        return None
    out["PATH"] = directory + (os.pathsep + out["PATH"] if out.get("PATH") else "")
    out[INTERCEPT_PRIORITY_ENV] = priority
    return out


def intercept_unavailable_passes(command: Sequence[str]) -> bool:
    if not any("no-mistakes" in word for word in command):
        return True
    return os.path.basename(command[0]) == "no-mistakes" and not fresh_pipeline_start(command)


def _pid_dead(pid: int | None, host: HostSnapshot | None = None) -> bool | None:
    if type(pid) is not int or pid <= 0:
        return None
    if host is not None and host.processes:
        live = {p.pid for p in host.processes if not p.is_zombie}
        zomb = {p.pid for p in host.processes if p.is_zombie}
        if pid in zomb:
            return True
        return pid not in live
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    except OSError:
        return None
    return False


def base_rule(
    available: int,
    counted_rss: Mapping[str, int],
    reservation: int,
    slack: int,
    pending: int = 0,
) -> tuple[int, int]:
    need = (len(counted_rss) + pending + 1) * reservation + slack
    return need, available + sum(min(reservation, sz) for sz in counted_rss.values())


def project_demand(
    *,
    available: int,
    run_rss: Mapping[str, Mapping[str, int]],
    counted: Mapping[str, str],
    steps: Mapping[str, StepRecord] | None,
    launches: Mapping[str, dict[str, object]],
    reservation: int,
    slack: int,
    term: int,
    self_run: str | None = None,
    waiting: frozenset[str] = frozenset(),
    pending: int = 0,
    history: Mapping[str, int] | None = None,
    queued_pids: Mapping[str, set[int]] | None = None,
    replaced: frozenset[str] = frozenset(),
    before_activation: frozenset[str] = frozenset(),
    host: HostSnapshot | None = None,
) -> dict[str, object]:
    entries: list[tuple[str, str, int, bool]] = []
    q_pids = queued_pids or {}
    population = set(counted) | set(launches) | set(waiting) | ({self_run} if self_run else set())
    held = 0
    others = pending
    for run in sorted(population):
        repo = counted.get(run) or str((launches.get(run) or {}).get("repo") or "")
        seen = run_rss.get(f"no-mistakes:{repo}/{run}")
        size = int(seen["rss_bytes"]) if seen and type(seen.get("rss_bytes")) is int else 0
        visible = bool(seen) and int(seen.get("processes", 0)) > 0
        raw_attempts = list((launches.get(run) or {}).get("attempts") or [])  # type: ignore[arg-type]
        passive = [a for a in raw_attempts if a.get("passive")] if run in counted else []
        attempts = [a for a in raw_attempts if not (run in counted and a.get("passive"))]
        units = history[run] if history is not None and type(history.get(run)) is int else 1
        held += size
        step = None if steps is None else steps.get(run)
        agentless = step is not None and step.agent_pid is not None and _pid_dead(step.agent_pid, host) is True

        if attempts:
            kind = "launched"
            demand = sum(max(int(a["own"]), term) if a["seen"] else max(int(a["own"]), reservation) for a in attempts)
            demand += max(0, size - sum(int(a["own"]) for a in attempts))
            visible = visible or any(bool(a["seen"]) for a in attempts)
        elif run not in counted:
            kind, demand = "uncounted", size
        elif step is None:
            kind, demand = "step-unknown", max(reservation + size, term)
        elif passive:
            kind = "active"
            demand = (
                max(size, sum(int(a["own"]) for a in passive), term)
                if visible or all(bool(a["seen"]) for a in passive)
                else reservation
            )
            visible = visible or all(bool(a["seen"]) for a in passive)
        elif (
            step.step_name == CI_STEP
            and (run == self_run or run in waiting)
            and (
                step.agent_pid is None
                or agentless
                or step.agent_pid in q_pids.get(run, set())
                or (run == self_run and step.agent_pid == os.getpid())
            )
        ):
            kind, demand = "waiter", size
        elif (
            step.step_name == CI_STEP
            and step.status == "running"
            and not visible
            and (step.agent_pid is None or agentless)
        ):
            kind, demand = "ci-waiting", size
        else:
            kind, demand = "active", (max(size, term) if visible else reservation)

        if units:
            base_kind = "ci-unproven" if step is not None and step.step_name == CI_STEP and not attempts else kind
            kind = base_kind + (f"+{units}" if units > 1 or attempts else "")
            demand = max(demand, reservation) if run in before_activation else demand + reservation * units

        entries.append((run, kind, demand, visible))
        starts = len(attempts) + units
        others += starts if run == self_run else max(1 if run in counted else 0, starts)

    demands = {run: d for run, _, d, _ in entries}
    for run in sorted(replaced):
        entries.append((f"replace-{run}", "replacing", max(0, reservation - demands.get(run, 0)), False))
    for index in range(pending):
        entries.append((f"start-{index + 1}", "pending", reservation, False))

    projected = sum(d for _, _, d, _ in entries) + slack
    budget = available + held
    counted_rss = {
        run: int((run_rss.get(f"no-mistakes:{repo}/{run}") or {}).get("rss_bytes") or 0)
        for run, repo in sorted(counted.items())
    }
    base = base_rule(available, counted_rss, reservation, slack, pending) if before_activation else None
    admit = (projected <= budget) or (others == 0) or (base is not None and base[0] <= base[1])
    return {
        "admit": admit,
        "projected": projected,
        "budget": budget,
        "held": held,
        "available": available,
        "entries": entries,
        "counted": len(counted),
        "others": others,
        "counted_rss": counted_rss,
        "base": base,
    }


def _projection_text(
    fit: Mapping[str, object],
    reservation: int,
    slack: int,
    term: int,
    runs_measured: int,
    readings: int,
) -> str:
    entries = fit["entries"]  # type: ignore[index]

    def fmt_items(pred) -> str:
        return (
            ",".join(
                f"{run}:{kind}:{demand}{'' if vis else ':unseen'}"
                for run, kind, demand, vis in entries  # type: ignore[misc]
                if pred(kind)
            )
            or "none"
        )

    reserved = fmt_items(lambda k: k not in ("ci-waiting", "waiter"))
    unreserved = fmt_items(lambda k: k in ("ci-waiting", "waiter"))
    counted_rss = fit.get("counted_rss") or {}
    counted_runs = ",".join(f"{k}:{v}" for k, v in counted_rss.items()) or "none"  # type: ignore[union-attr]
    base = fit.get("base")
    b_need = "none" if base is None else base[0]  # type: ignore[index]
    b_bud = "none" if base is None else base[1]  # type: ignore[index]
    return (
        f"counted={fit['counted']} projected={fit['projected']} budget={fit['budget']} "
        f"available={fit['available']} held={fit['held']} reservation={reservation} active_term={term} "
        f"slack={slack} runs_measured={runs_measured} readings_measured={readings} "
        f"reserved=[{reserved}] holding_only=[{unreserved}] counted_runs=[{counted_runs}] "
        f"base_need={b_need} base_budget={b_bud}"
    )


def _list_pool(directory: str, pattern: str) -> list[str]:
    return sorted(os.path.join(directory, name) for name in os.listdir(directory) if fnmatch.fnmatch(name, pattern))


def valid_attempt(record: object) -> bool:
    def ident(v: object) -> bool:
        return isinstance(v, list) and len(v) == 2 and all(type(part) is int for part in v)

    def opt_int(v: object) -> bool:
        return v is None or type(v) is int

    return (
        isinstance(record, dict)
        and all(name in record for name in ATTEMPT_FIELDS)
        and isinstance(record["id"], str)
        and isinstance(record["run"], str)
        and isinstance(record["repo"], str)
        and isinstance(record["step"], str)
        and type(record["t0_us"]) is int
        and ident(record["root"])
        and (record["gate"] is None or ident(record["gate"]))
        and (record["watcher"] is None or ident(record["watcher"]))
        and isinstance(record["members"], list)
        and all(ident(m) for m in record["members"])
        and opt_int(record["coalition"])
        and opt_int(record["ended_us"])
        and (record["session_key"] is None or isinstance(record["session_key"], str))
        and type(record["reserves"]) is bool
    )


def _read_attempt(path: str) -> dict[str, object] | None:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            if fcntl is not None:
                fcntl.flock(fh.fileno(), fcntl.LOCK_SH)
            return json.loads(fh.read())
    except (OSError, ValueError):
        return None


def _update_attempt(path: str, mutator) -> dict[str, object] | None:
    if fcntl is None:
        return None
    try:
        for _ in range(64):
            with open(path, "r", encoding="utf-8") as fh:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
                opened = os.fstat(fh.fileno())
                current = os.stat(path)
                if (opened.st_dev, opened.st_ino) != (current.st_dev, current.st_ino):
                    continue
                record = json.loads(fh.read())
                mutator(record)
                fd, temp_p = tempfile.mkstemp(prefix="." + ATTEMPT_PREFIX, dir=os.path.dirname(path) or ".")
                try:
                    with os.fdopen(fd, "w", encoding="utf-8") as out:
                        out.write(json.dumps(record, sort_keys=True))
                        out.flush()
                        os.fsync(out.fileno())
                    os.rename(temp_p, path)
                except BaseException:
                    with suppress(OSError):
                        os.unlink(temp_p)
                    raise
                return record
        return None
    except (OSError, ValueError):
        return None


def _write_attempt(directory: str, record: Mapping[str, object]) -> str:
    fd, temp_p = tempfile.mkstemp(prefix="." + ATTEMPT_PREFIX, dir=directory)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(dict(record), sort_keys=True))
    final = os.path.join(directory, f"{ATTEMPT_PREFIX}{record['id']}.json")
    os.rename(temp_p, final)
    return final


def _kernel_map_from_host(host: HostSnapshot) -> tuple[dict[int, tuple[int | None, int, int | None]], dict[int, tuple[str, ...]]]:
    if host.proc_table_error:
        raise OSError(host.proc_table_error)
    table: dict[int, tuple[int | None, int, int | None]] = {}
    argv_map: dict[int, tuple[str, ...]] = {}
    for p in host.processes:
        if p.is_zombie or p.pid <= 0:
            continue
        table[p.pid] = (p.ppid, p.start_ticks, p.coalition)
        argv_map[p.pid] = p.argv
    return table, argv_map


def _judge_once(
    pending: Sequence[tuple[str, dict[str, object]]],
    snapshot: Mapping[int, tuple[int | None, int, int | None]],
    argv_map: Mapping[int, tuple[str, ...]],
) -> dict[str, tuple[list[tuple[int, int]], str | None, list[tuple[int, int]]]]:
    def is_alive(ident: Sequence[int]) -> bool:
        entry = snapshot.get(ident[0])
        return entry is not None and entry[1] == ident[1]

    own: dict[int, set[str]] = {}
    for path, record in pending:
        for ident in [record["root"]] + list(record["members"]):  # type: ignore[arg-type]
            if is_alive(ident):  # type: ignore[arg-type]
                own.setdefault(ident[0], set()).add(path)  # type: ignore[index]
    changed = True
    while changed:
        changed = False
        for pid, (parent, _, _) in snapshot.items():
            if parent in own and not own[parent] <= own.get(pid, set()):
                own.setdefault(pid, set()).update(own[parent])
                changed = True

    out: dict[str, tuple[list[tuple[int, int]], str | None, list[tuple[int, int]]]] = {}
    for path, record in pending:
        mine = sorted((pid, snapshot[pid][1]) for pid, owners in own.items() if path in owners)
        mine_pids = {pid for pid, _ in mine}
        t0 = int(record["t0_us"])  # type: ignore[arg-type]
        coalition = record["coalition"]
        possible: list[tuple[int, int]] = []
        first: str | None = None
        for pid, (parent, start, where) in snapshot.items():
            if pid in mine_pids or pid == 1 or start < t0:
                continue
            if where is not None and coalition is not None and where != coalition:
                continue
            cursor, steps_cnt, anchored = parent, 0, False
            while cursor is not None and cursor not in (0, 1) and steps_cnt < 4096:
                ent = snapshot.get(cursor)
                if ent is None:
                    break
                if ent[1] < t0:
                    anchored = True
                    break
                cursor, steps_cnt = ent[0], steps_cnt + 1
            if anchored:
                continue
            possible.append((pid, start))
            if first is None:
                if where is None or coalition is None:
                    which = "its" if where is None else "the launch"
                    first = f"process {pid} could be its ({which} coalition unknown)"
                else:
                    words = list(argv_map.get(pid) or ("unreadable",))
                    first = (
                        f"process {pid} ({' '.join(words[:3])[:120]}; parent {parent}) "
                        "could be its (launch coalition, started after it, no older ancestor)"
                    )
        reason = f"its process {mine[0][0]} lives" if mine else first
        out[path] = (mine, reason, sorted(possible))
    return out


def judge_attempts_with_telemetry(
    directory: str,
    running: set[str],
    telemetry: AdmissionTelemetry,
    unknown_out: list[str],
    *,
    first_host: HostSnapshot | None = None,
) -> dict[str, dict[str, object]]:
    states: dict[str, dict[str, object]] = {}
    try:
        paths = _list_pool(directory, ATTEMPT_PREFIX + "*.json")
    except OSError as exc:
        unknown_out.append(f"attempt listing of {directory} unreadable: {exc}")
        unk = os.path.join(directory, ATTEMPT_PREFIX + "*.json")
        return {unk: {"record": None, "path": unk, "state": "held", "reason": "attempt listing unreadable", "processes": []}}

    records: dict[str, dict[str, object] | None] = {}
    for p in paths:
        rec = _read_attempt(p)
        records[p] = rec if valid_attempt(rec) else None
        if records[p] is None:
            unknown_out.append(f"attempt record {p} unreadable or malformed")
            states[p] = {"record": None, "path": p, "state": "held", "reason": "attempt record unreadable", "processes": []}

    pending = [(p, rec) for p, rec in records.items() if rec is not None and rec["ended_us"] is None]
    if pending:
        try:
            h1 = first_host if first_host is not None else telemetry.probe_host(fresh=True)
            snap1, argv1 = _kernel_map_from_host(h1)
            judged = _judge_once(pending, snap1, argv1)
            quiet = [(p, rec) for p, rec in pending if judged[p][1] is None]
            if quiet:
                h2 = telemetry.probe_host(fresh=True)
                snap2, argv2 = _kernel_map_from_host(h2)
                again = _judge_once(quiet, snap2, argv2)
                for p, (mine, reason, poss) in again.items():
                    judged[p] = (
                        sorted(set(judged[p][0]) | set(mine)),
                        reason,
                        sorted(set(judged[p][2]) | set(poss)),
                    )
        except (OSError, ValueError, AttributeError) as exc:
            unknown_out.append(f"process table unreadable: {exc}")
            judged = {p: ([], f"process table unreadable: {exc}", []) for p, _ in pending}

        now_us = int(getattr(telemetry, "epoch_now", telemetry.now)() * 1000000)
        for p, rec in pending:
            mine, reason, poss = judged[p]
            if mine:
                new_members = [list(it) for it in mine if list(it) not in rec["members"] and list(it) != rec["root"]]  # type: ignore[operator]
                if new_members:
                    written = _update_attempt(p, lambda r, nm=new_members: r["members"].extend(nm))
                    if written is None:
                        unknown_out.append(f"attempt record {p}: its members could not be written")
                    else:
                        rec = written
            if reason is None:
                written = _update_attempt(p, lambda r: r.__setitem__("ended_us", r["ended_us"] or now_us))
                if written is None or not valid_attempt(written):
                    unknown_out.append(f"attempt record {p}: its end could not be written")
                    states[p] = {
                        "record": rec,
                        "path": p,
                        "state": "held",
                        "processes": [],
                        "reason": "attempt record could not be reread to write its end",
                    }
                    continue
                states[p] = {
                    "record": written,
                    "path": p,
                    "state": "ended",
                    "processes": [],
                    "reason": "no process of it, none could be, at two successive censuses",
                }
            else:
                states[p] = {
                    "record": rec,
                    "path": p,
                    "state": "held",
                    "reason": reason,
                    "processes": mine,
                    "possible": poss,
                }

    for p, rec in records.items():
        if rec is not None and rec["ended_us"] is not None and p not in states:
            states[p] = {"record": rec, "path": p, "state": "ended", "reason": "ended", "processes": []}

    still_held = {
        str(st["record"]["run"])  # type: ignore[index]
        for st in states.values()
        if st["state"] == "held" and st["record"] is not None
    }
    for p, st in list(states.items()):
        rec = st["record"]
        if st["state"] == "ended" and isinstance(rec, dict) and rec["run"] not in running and rec["run"] not in still_held:
            with suppress(FileNotFoundError):
                os.unlink(p)
            del states[p]
    return states


def _attempt_reservations(
    states: Mapping[str, dict[str, object]],
    host: HostSnapshot,
    unknown_out: list[str],
) -> tuple[dict[str, dict[str, object]], frozenset[str]]:
    proc_rss: dict[tuple[int, int], int] = {
        (p.pid, p.start_ticks): p.rss_bytes
        for p in host.processes
        if not p.is_zombie and p.rss_source == "task"
    }
    groups: dict[tuple[str, str], dict[str, object]] = {}
    held_runs: set[str] = set()
    for st in states.values():
        rec = st.get("record")
        if st.get("state") != "held" or not isinstance(rec, dict):
            continue
        run_id = str(rec["run"])
        held_runs.add(run_id)
        skey = str(rec["session_key"]) if rec.get("session_key") else f"record:{st['path']}"
        grp = groups.setdefault(
            (run_id, skey),
            {"repo": str(rec["repo"]), "proven": set(), "possible": set(), "passive": True},
        )
        grp["proven"].update(tuple(it) for it in (st.get("processes") or ()))  # type: ignore[union-attr]
        grp["possible"].update(tuple(it) for it in (st.get("possible") or ()))  # type: ignore[union-attr]
        grp["passive"] = bool(grp["passive"]) and not bool(rec["reserves"])

    launches: dict[str, dict[str, object]] = {}
    for (run_id, _), grp in sorted(groups.items()):
        procs = set(grp["proven"]) | set(grp["possible"])  # type: ignore[arg-type]
        if host.memory_observed:
            unjoined = sorted(ident for ident in grp["possible"] if ident not in proc_rss)  # type: ignore[union-attr]
            if unjoined:
                unknown_out.append(f"process {unjoined[0][0]} could be run {run_id}'s attempt and its memory is not joined")
        joined = [proc_rss[ident] for ident in procs if ident in proc_rss]
        ent = launches.setdefault(run_id, {"repo": grp["repo"], "attempts": []})
        ent["attempts"].append(  # type: ignore[union-attr]
            {
                "seen": bool(procs) and len(joined) == len(procs),
                "own": sum(joined),
                "passive": grp["passive"],
            }
        )
    return launches, frozenset(held_runs)


def _read_activation(directory: str, unknown_out: list[str]) -> int | None:
    try:
        record = json.loads(Path(directory, ACTIVATION_RECORD).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as exc:
        unknown_out.append(f"activation record unreadable: {exc}")
        return None
    sha = record.get("gate_sha256") if isinstance(record, dict) else None
    activated = record.get("activated_at") if isinstance(record, dict) else None
    if (
        type(activated) is not int
        or not isinstance(sha, str)
        or len(sha) != 64
        or any(c not in "0123456789abcdef" for c in sha)
    ):
        unknown_out.append("activation record malformed")
        return None
    return activated


def _history_units(
    run_state: RunStateSnapshot,
    states: Mapping[str, dict[str, object]],
    population: set[str],
    activated: int | None,
    unknown_out: list[str],
    *,
    has_pool_dir: bool = True,
) -> tuple[dict[str, int], frozenset[str]]:
    if not population:
        return {}, frozenset()
    if not has_pool_dir:
        created_by_id = {r.id: r.created_at for r in run_state.runs}
        before = frozenset(
            run for run in population if activated is None or (type(created_by_id.get(run)) is int and created_by_id[run] <= activated)  # type: ignore[operator]
        )
        return {run: 1 for run in population}, before
    if run_state.invocations is None:
        unknown_out.append("invocation rows unreadable")
        return {run: 1 for run in population}, frozenset()

    doubt = any(st.get("record") is None for st in states.values())
    created_map = {r.id: r.created_at for r in run_state.runs}
    inv_by_run: dict[str, list[InvocationRecord]] = {}
    for inv in run_state.invocations:
        inv_by_run.setdefault(inv.run_id, []).append(inv)

    units: dict[str, int] = {}
    before_set: set[str] = set()
    for run in population:
        run_invs = inv_by_run.get(run, [])
        keys = [inv.session_key for inv in run_invs]
        agents = [inv.agent for inv in run_invs]
        recs = [st for st in states.values() if isinstance(st.get("record"), dict) and st["record"]["run"] == run]  # type: ignore[index]
        rec_keys = [st["record"]["session_key"] for st in recs]  # type: ignore[index]

        def one_to_one(k: object) -> bool:
            return isinstance(k, str) and bool(k) and keys.count(k) == 1 and rec_keys.count(k) == 1

        if run not in created_map:
            unknown_out.append(f"run {run} has no run row: its history cannot be built")
        rows_loaded = run_state.invocation_run_ids is None or run in run_state.invocation_run_ids
        c_at = created_map.get(run)
        complete = (
            rows_loaded
            and not doubt
            and activated is not None
            and type(c_at) is int
            and activated < c_at
            and all(ag in GATED_AGENTS for ag in agents)
            and all(one_to_one(k) for k in keys)
            and all(one_to_one(st["record"]["session_key"]) for st in recs if st["state"] == "ended")  # type: ignore[index]
        )
        units[run] = 0 if complete else 1
        if not complete and (activated is None or (type(c_at) is int and c_at <= activated)):
            before_set.add(run)
    return units, frozenset(before_set)


def _measured_from_snapshots(
    run_state: RunStateSnapshot,
    host: HostSnapshot,
) -> tuple[tuple[int, int, int], tuple[int, int]] | None:
    if not host.memory_observed or not run_state.calibration_peaks:
        return None
    young = {
        f"no-mistakes:{r.repo_id}/{r.id}"
        for r in run_state.runs
        if r.status == "running" and not r.ci_ready
    }
    qualifying = {
        name: peak
        for name, (peak, samples) in run_state.calibration_peaks.items()
        if samples >= MIN_QUALIFYING_RUNS and peak > 0
    }
    ranked = [peak for name, peak in qualifying.items() if name not in young]
    if len(ranked) < MIN_QUALIFYING_RUNS:
        return None
    r_val = rank_quantile(ranked, RESERVATION_QUANTILE)
    s_val = max(qualifying.values())
    term = run_state.active_term_bytes if run_state.active_term_bytes is not None else (r_val, 0)
    return (r_val, s_val, len(ranked)), term


def evaluate_admission(
    request: AdmissionRequest | None = None,
    telemetry: AdmissionTelemetry | None = None,
    *,
    priority: str = "other",
    self_run: str | None = None,
    waiting_runs: frozenset[str] = frozenset(),
    pool_dir: Path | None = None,
    run_state: RunStateSnapshot | None = None,
) -> AdmissionVerdict:
    if telemetry is None:
        raise TypeError("evaluate_admission requires telemetry")
    if request is None:
        request = AdmissionRequest(
            priority=priority,
            self_run=self_run,
            waiting_runs=waiting_runs,
            pool_dir=pool_dir,
        )
    if run_state is None:
        try:
            run_state = telemetry.read_run_state()
        except SourceUnreadableError as exc:
            return AdmissionVerdict(
                action="refuse",
                reason=f"source unreadable: {exc}",
                passes_needed=request.passes_needed,
                projected_avail_gib=0.0,
                diagnostic={"error": str(exc)},
            )

    try:
        host = telemetry.probe_host(fresh=request.fresh)
    except SourceUnreadableError as exc:
        return AdmissionVerdict(
            action="refuse",
            reason=f"source unreadable: {exc}",
            passes_needed=request.passes_needed,
            projected_avail_gib=0.0,
            diagnostic={"error": str(exc)},
        )
    if host.cpu_count < 1:
        return AdmissionVerdict(
            action="refuse",
            reason="cannot read a positive native CPU count",
            passes_needed=request.passes_needed,
            projected_avail_gib=0.0,
            diagnostic={"cpu_count": host.cpu_count},
        )

    if run_state.census_error:
        return AdmissionVerdict(
            action="wait",
            reason=f"unknown: {run_state.census_error}; priority={request.priority} (a decision waits until every fact reads)",
            passes_needed=request.passes_needed,
            projected_avail_gib=host.avail_gib,
            diagnostic={"census_error": run_state.census_error},
        )

    running_map = {
        r.id: (r.repo_id, r.counted, r.ci_ready)
        for r in run_state.runs
        if r.status == "running"
    }
    counted = {r_id: repo_id for r_id, (repo_id, is_cnt, _) in running_map.items() if is_cnt}

    pool_str = str(request.pool_dir) if request.pool_dir is not None else None
    pending = _build_pending_census(pool_str, run_state, host, telemetry) if pool_str is not None else None
    unknown: list[str] = list(pending.unknown_reasons) if pending is not None else []
    for reason in host.defer_reasons:
        if reason.startswith("unknown_mem_row:"):
            unknown.append(f"memory reading row {reason.split(':', 1)[1]} malformed")
    defer_reasons = [r for r in host.defer_reasons if not r.startswith("unknown_mem_row:")]
    if host.pressure_level >= 2 and not any("memory pressure" in r for r in defer_reasons):
        defer_reasons.append(f"memory: native memory pressure level {host.pressure_level}")

    states = dict(pending.attempt_states) if pending is not None else {}

    launches, _ = _attempt_reservations(states, host, unknown)
    pend_cnt = pending.pending_count if pending is not None else 0
    replaced = pending.replaced_runs if pending is not None else frozenset()
    q_pids = pending.queued_pids if pending is not None else {}

    if host.memory_observed and run_state.open_steps is None:
        unknown.append("step table unreadable")

    population = set(counted) | set(request.waiting_runs) | ({request.self_run} if request.self_run else set()) | set(launches)
    activated = pending.activation_epoch if pending is not None else None

    history, before = _history_units(
        run_state, states, population, activated, unknown, has_pool_dir=pending is not None
    )

    if unknown:
        reason = (
            f"unknown: {'; '.join(sorted(set(unknown)))[:1500]}; counted={len(counted)} "
            f"priority={request.priority} (a decision waits until every fact reads)"
        )
        return AdmissionVerdict(
            action="wait",
            reason=reason,
            passes_needed=request.passes_needed,
            projected_avail_gib=host.avail_gib,
            diagnostic={"unknown": unknown, "counted": len(counted)},
        )

    if defer_reasons:
        reason = f"overload: {'; '.join(defer_reasons)} counted={len(counted)} priority={request.priority}"
        return AdmissionVerdict(
            action="wait",
            reason=reason,
            passes_needed=request.passes_needed,
            projected_avail_gib=host.avail_gib,
            diagnostic={"defer_reasons": defer_reasons, "counted": len(counted)},
        )

    measured = _measured_from_snapshots(run_state, host)
    if measured is None:
        limit = max(1, host.cpu_count // 3)
        others = int(
            project_demand(
                available=0,
                run_rss={},
                counted=counted,
                steps=run_state.open_steps,
                launches=launches,
                reservation=0,
                slack=0,
                term=0,
                self_run=request.self_run,
                waiting=request.waiting_runs,
                pending=pend_cnt,
                history=history,
                queued_pids=q_pids,
                host=host,
            )["others"]
        )
        launched = len([r for r in launches if r not in counted and r != request.self_run])
        admit = others < limit
        reason = (
            f"counted={len([r for r in counted if r != request.self_run])} limit={limit} "
            f"basis=fallback launched={launched} pending={pend_cnt} starts={others} priority={request.priority}"
        )
        return AdmissionVerdict(
            action="admit" if admit else "wait",
            reason=reason,
            passes_needed=request.passes_needed,
            projected_avail_gib=host.avail_gib,
            diagnostic={"basis": "fallback", "limit": limit, "starts": others, "counted": len(counted)},
        )

    (reservation, slack, qualifying), (term, readings) = measured
    fit = project_demand(
        available=host.avail_bytes,
        run_rss=host.run_rss,
        counted=counted,
        steps=run_state.open_steps,
        launches=launches,
        reservation=reservation,
        slack=slack,
        term=term,
        self_run=request.self_run,
        waiting=request.waiting_runs,
        pending=pend_cnt,
        history=history,
        queued_pids=q_pids,
        replaced=replaced,
        before_activation=before,
        host=host,
    )
    reason = _projection_text(fit, reservation, slack, term, qualifying, readings) + f" priority={request.priority}"
    rem_bytes = int(fit["budget"]) - int(fit["projected"])  # type: ignore[arg-type]
    return AdmissionVerdict(
        action="admit" if bool(fit["admit"]) else "wait",
        reason=reason,
        passes_needed=request.passes_needed,
        projected_avail_gib=rem_bytes / GIB_BYTES,
        diagnostic=dict(fit),
    )


@contextlib.contextmanager
def _start_lock(directory: str) -> Iterator[None]:
    if fcntl is None:
        raise PoolUnavailable("this platform has no fcntl file locks")
    fd = open_lock(os.path.join(directory, "pipeline-start.lock"))
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _publish_locked(directory: str, prefix: str, entry: Mapping[str, object]) -> tuple[int, str]:
    assert fcntl is not None
    fd, temp_p = tempfile.mkstemp(prefix="." + prefix, dir=directory)
    fcntl.flock(fd, fcntl.LOCK_EX)
    os.set_inheritable(fd, False)
    os.write(fd, json.dumps(dict(entry)).encode("utf-8"))
    final = str(Path(directory) / (Path(temp_p).name[1:] + ".lock"))
    os.rename(temp_p, final)
    return fd, final


def _read_locked_json(fd: int) -> dict[str, object] | None:
    try:
        size = os.fstat(fd).st_size
        data = os.pread(fd, max(size, 1), 0)
        if len(data) != size:
            return None
        parsed = json.loads(data)
    except (OSError, ValueError):
        return None
    return parsed if isinstance(parsed, dict) else None


def _waiter_census(directory: str) -> list[dict[str, object]]:
    found: list[dict[str, object]] = []
    for path in _list_pool(directory, "pipeline-waiter-*.lock"):
        try:
            fd = os.open(path, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
        except FileNotFoundError:
            continue
        try:
            if try_lock(fd):
                with suppress(FileNotFoundError):
                    os.unlink(path)
                continue
            entry = _read_locked_json(fd)
        finally:
            os.close(fd)
        if (
            entry is None
            or entry.get("priority") not in PIPELINE_PRIORITIES
            or type(entry.get("queued_ns")) is not int
            or not (entry.get("run") is None or isinstance(entry.get("run"), str))
            or not (entry.get("pid") is None or type(entry.get("pid")) is int)
        ):
            raise ValueError(f"waiter {path} unreadable or malformed")
        found.append(dict(entry, path=path))
    return found


def _first_pipeline_waiter(directory: str) -> tuple[str, frozenset[str], dict[str, set[int]]]:
    census = _waiter_census(directory)
    first = min(
        ((PIPELINE_PRIORITIES.index(str(e["priority"])), int(e["queued_ns"]), str(e["path"])) for e in census),  # type: ignore[arg-type]
        default=(0, 0, ""),
    )
    waiting_runs = frozenset(str(e["run"]) for e in census if e.get("run"))
    q_pids: dict[str, set[int]] = {}
    for e in census:
        if e.get("run") and type(e.get("pid")) is int:
            q_pids.setdefault(str(e["run"]), set()).add(int(e["pid"]))  # type: ignore[arg-type]
    return first[2], waiting_runs, q_pids


def same_start_args(admitted: object, args: Sequence[str]) -> bool:
    if not isinstance(admitted, list):
        return False
    arg_list = list(args)
    if admitted == arg_list:
        return True
    for idx, word in enumerate(admitted):
        if isinstance(word, str) and any(ch in word for ch in SHELL_EXPANSION_CHARS):
            return arg_list[:idx] == admitted[:idx]
    return False


def proven_reattach(args: object, shell: object, binding: object, heads: frozenset[str]) -> bool:
    if not isinstance(args, list) or args[:2] != ["axi", "run"] or shell == ENV_SPLIT:
        return False
    if any(
        isinstance(w, str)
        and (
            w == "--launch-nonce"
            or w.startswith("--launch-nonce=")
            or (shell is not False and any(ch in w for ch in SHELL_EXPANSION_CHARS))
        )
        for w in args[2:]
    ):
        return False
    head = binding.get("head") if isinstance(binding, dict) else None
    return isinstance(head, str) and head in heads


def _binding_key(binding: object) -> tuple[str, str] | None:
    if not isinstance(binding, dict):
        return None
    repo, branch = binding.get("repo"), binding.get("branch")
    if isinstance(repo, str) and repo and isinstance(branch, str) and branch:
        return repo, branch
    return None


def _start_binding(cwd: str | None, run_state: RunStateSnapshot) -> dict[str, str | None] | None:
    if not cwd:
        return None

    def git_out(*words: str) -> str | None:
        try:
            done = subprocess.run(
                ["git", "-C", cwd, *words],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=LOCAL_READ_TIMEOUT_SECS,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return None
        return done.stdout.strip() if done.returncode == 0 and done.stdout.strip() else None

    top = git_out("rev-parse", "--show-toplevel")
    common = git_out("rev-parse", "--path-format=absolute", "--git-common-dir")
    branch = git_out("symbolic-ref", "--quiet", "--short", "HEAD")
    if top is None or branch is None:
        return None
    roots = [top] + ([os.path.dirname(common)] if common and os.path.basename(common) == ".git" else [])
    for root in roots:
        for repo_id, wpath in (run_state.repos or {}).items():
            if os.path.realpath(wpath) == os.path.realpath(root):
                return {"repo": repo_id, "branch": branch, "head": git_out("rev-parse", "--verify", "--quiet", "HEAD")}
    return None


def _ancestors_from_host(pid: int, host: HostSnapshot) -> list[int]:
    parent_map = {p.pid: p.ppid for p in host.processes if not p.is_zombie}
    if not parent_map:
        return []
    chain: list[int] = []
    cur: int | None = pid
    while cur is not None and cur > 1 and len(chain) < 256:
        nxt = parent_map.get(cur)
        if nxt is None:
            break
        chain.append(nxt)
        cur = nxt
    return chain


def _admitted_client_running(
    holder: int,
    admitted: object,
    host: HostSnapshot,
    *,
    exclude: frozenset[int] = frozenset(),
) -> bool:
    if not isinstance(admitted, list):
        return False
    if host.proc_table_error and not host.processes:
        return True
    children: dict[int, list[ProcessSnapshot]] = {}
    for p in host.processes:
        if p.ppid is not None:
            children.setdefault(p.ppid, []).append(p)
    stack = [holder]
    seen: set[int] = set()
    euid = os.geteuid() if hasattr(os, "geteuid") else None
    while stack:
        cur = stack.pop()
        for child in children.get(cur, ()):
            if child.pid in seen:
                continue
            seen.add(child.pid)
            stack.append(child.pid)
            if child.pid in exclude or child.is_zombie:
                continue
            words = list(child.argv)
            if not words:
                if euid is not None and child.uid is not None and child.uid != euid:
                    continue
                return True
            if os.path.basename(words[0]) != "no-mistakes" and len(words) > 1 and os.path.basename(words[1]) == "no-mistakes":
                words = words[1:]
            if os.path.basename(words[0]) == "no-mistakes" and same_start_args(admitted, words[1:]):
                return True
    return False


def _scan_pending_entries(
    directory: str,
    run_state: RunStateSnapshot,
    host: HostSnapshot,
    unknown_out: list[str],
) -> list[dict[str, object]]:
    found: list[dict[str, object]] = []
    for path in _list_pool(directory, "pending-*.lock"):
        try:
            fd = os.open(path, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
        except FileNotFoundError:
            continue
        try:
            if try_lock(fd):
                for stale in (path, path + ".claimed"):
                    with suppress(FileNotFoundError):
                        os.unlink(stale)
                continue
            entry = _read_locked_json(fd)
        finally:
            os.close(fd)
        valid_e = (
            isinstance(entry, dict)
            and type(entry.get("holder")) is int
            and type(entry.get("created_ns")) is int
            and isinstance(entry.get("before"), list)
            and all(isinstance(r, str) for r in entry["before"])
            and "args" in entry
            and (entry["args"] is None or (isinstance(entry["args"], list) and all(isinstance(w, str) for w in entry["args"])))
        )
        entry = entry if valid_e else None
        try:
            os.lstat(path + ".claimed")
            claimed: bool | None = True
        except FileNotFoundError:
            claimed = False
        except OSError as exc:
            claimed = None
            unknown_out.append(f"claim {path}.claimed unreadable: {exc}")

        claim: dict[str, object] | None = None
        if claimed:
            with suppress(OSError, ValueError):
                raw_c = json.loads(Path(path + ".claimed").read_bytes().decode("utf-8"))
                if isinstance(raw_c, dict):
                    claim = raw_c
        if entry is None:
            unknown_out.append(f"pending start {path} unreadable or malformed")
            known = False
        elif claimed is None:
            known = False
        elif claimed:
            known = (
                isinstance(claim, dict)
                and type(claim.get("pid")) is int
                and type(claim.get("direct")) is bool
                and (claim.get("client") is None or type(claim.get("client")) is int)
                and "client" in claim
            )
            if not known:
                unknown_out.append(f"claim {path}.claimed unreadable or malformed")
        else:
            known = True
        binding = (claim.get("binding") if claimed and claim else (entry.get("binding") if entry else None)) if known else None
        found.append(
            {
                "path": path,
                "entry": entry,
                "claim": claim if known else None,
                "known": known,
                "claimed": claimed,
                "key": _binding_key(binding),
                "binding": binding,
                "order": (int(entry["created_ns"]) if entry else 0, path),  # type: ignore[arg-type]
            }
        )
    found.sort(key=lambda it: it["order"])  # type: ignore[arg-type,return-value]
    all_known = all(bool(it["known"]) for it in found)
    places: dict[str, tuple[tuple[str, str], frozenset[str]]] = {}
    if all_known and any(it["key"] for it in found):
        for r in run_state.runs:
            if r.status == "running" and r.counted:
                heads = frozenset(h for h in (r.head_sha, r.submitted_head_sha) if isinstance(h, str) and h)
                places[r.id] = ((r.repo_id, r.branch), heads)
    cover: dict[tuple[str, str], str] = {}
    for r_id, (place, _) in sorted(places.items()):
        cover.setdefault(place, r_id)
    for it in found:
        claim_d = it["claim"]
        entry_d = it["entry"]
        key_t = it["key"]
        covered = cover.get(key_t) if isinstance(key_t, tuple) else None
        it["covered"] = covered
        it["replacing"] = covered is not None and isinstance(entry_d, dict) and not proven_reattach(
            entry_d["args"], entry_d.get("shell"), it["binding"], places[covered][1]
        )
        target_pid = (
            (claim_d["client"] if claim_d.get("client") is not None else claim_d.get("pid"))
            if isinstance(claim_d, dict)
            else None
        )
        it["ended"] = bool(it["known"]) and isinstance(claim_d, dict) and _pid_dead(target_pid, host) is True  # type: ignore[arg-type]
        it["released"] = bool(it["ended"]) or covered is not None
    return found


def _build_pending_census(
    directory: str,
    run_state: RunStateSnapshot,
    host: HostSnapshot,
    telemetry: AdmissionTelemetry,
) -> PendingCensus:
    unknown: list[str] = []
    running_ids = {r.id for r in run_state.runs if r.status == "running"}
    states = judge_attempts_with_telemetry(directory, running_ids, telemetry, unknown, first_host=host)
    activated = _read_activation(directory, unknown)
    q_pids: dict[str, set[int]] = {}
    try:
        _, _, q_pids = _first_pipeline_waiter(directory)
    except (OSError, ValueError) as exc:
        unknown.append(f"waiter listing of {directory} unreadable: {exc}")

    pend_count = 0
    replaced: set[str] = set()
    try:
        entries = _scan_pending_entries(directory, run_state, host, unknown)
        mine: list[int] | None = None
        for it in entries:
            if it["ended"] or (it["covered"] is not None and not it["replacing"]):
                continue
            ent = it["entry"]
            if (
                isinstance(ent, dict)
                and it["known"]
                and it["claim"] is None
                and it["claimed"] is False
                and isinstance(ent.get("args"), list)
            ):
                if mine is None:
                    mine = _ancestors_from_host(os.getpid(), host)
                if ent["holder"] in mine and not _admitted_client_running(
                    int(ent["holder"]),  # type: ignore[arg-type]
                    ent["args"],
                    host,
                    exclude=frozenset(mine) | {os.getpid()},
                ):
                    continue
            if isinstance(it["covered"], str):
                replaced.add(it["covered"])
            else:
                pend_count += 1
    except (OSError, ValueError) as exc:
        unknown.append(f"pending starts of {directory} unreadable: {exc}")

    return PendingCensus(
        pending_count=pend_count,
        replaced_runs=frozenset(replaced),
        queued_pids=q_pids,
        attempt_states=states,
        activation_epoch=activated,
        unknown_reasons=tuple(unknown),
    )


def _publish_claim_file(path: str, claim: Mapping[str, object], *, new: bool = False) -> bool:
    temp_p: str | None = f"{path}.claimed.{os.getpid()}"
    try:
        assert temp_p is not None
        with open(temp_p, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(dict(claim)))
        if new:
            try:
                os.link(temp_p, path + ".claimed")
            except FileExistsError:
                return False
        else:
            os.replace(temp_p, path + ".claimed")
            temp_p = None
        return True
    finally:
        if temp_p is not None:
            with suppress(FileNotFoundError):
                os.unlink(temp_p)


def _runs_since(run_state: RunStateSnapshot, since_ns: int) -> set[str]:
    cutoff = since_ns // 1000000000 - 1
    return {
        r.id
        for r in run_state.runs
        if r.status == "running" or (r.created_at is not None and r.created_at >= cutoff)
    }


def _claim_pending(
    directory: str,
    args: Sequence[str],
    telemetry: AdmissionTelemetry,
    *,
    direct: bool = True,
    cwd: str | None = None,
    requested_priority: str = "other",
) -> int | None:
    claimed_info: tuple[str, set[str], int, str | None] | None = None
    found_holder: int | None = None

    with _start_lock(directory):
        try:
            rs = telemetry.read_run_state()
            if rs.census_error:
                return None
            host = telemetry.probe_host(fresh=False)
            unk: list[str] = []
            census = _scan_pending_entries(directory, rs, host, unk)
        except (SourceUnreadableError, OSError, ValueError):
            return None
        if unk or not all(bool(it["known"]) for it in census):
            return None

        covering: dict[str, set[str]] = {}
        for it in census:
            if isinstance(it["covered"], str):
                covering.setdefault(it["covered"], set()).add(str(it["path"]))

        me = os.getpid()
        eff_cwd = os.getcwd() if cwd is None else cwd
        mine = _ancestors_from_host(me, host)

        for match_same in (True, False):
            for it in census:
                ent = it["entry"]
                path = str(it["path"])
                if it["ended"] or not isinstance(ent, dict):
                    continue
                holder = int(ent["holder"])  # type: ignore[arg-type]
                admitted = ent["args"]
                if match_same != same_start_args(admitted, args):
                    continue
                if holder not in mine:
                    continue
                claim = it["claim"]
                if isinstance(claim, dict):
                    if claim["pid"] == me or claim["client"] == me:
                        found_holder = holder
                        break
                    if claim["pid"] in mine and claim["direct"]:
                        found_holder = holder
                        break
                    if claim["pid"] in mine and claim["client"] is None:
                        try:
                            _publish_claim_file(
                                path,
                                dict(claim, client=me, binding=_start_binding(eff_cwd, rs)),
                                new=False,
                            )
                        except OSError:
                            return None
                        found_holder = holder
                        break
                    continue
                if it["claimed"] is not False:
                    continue
                if not isinstance(admitted, list) or _admitted_client_running(
                    holder, admitted, host, exclude=frozenset(mine) | {me}
                ):
                    continue
                created_ns = int(ent["created_ns"])  # type: ignore[arg-type]
                rows = _runs_since(rs, created_ns)
                before = set(ent["before"])  # type: ignore[arg-type]
                if any(r not in before and not (covering.get(r, set()) - {path}) for r in rows):
                    continue
                new_claim = {
                    "pid": me,
                    "direct": direct,
                    "client": me if direct else None,
                    "binding": _start_binding(eff_cwd, rs),
                }
                try:
                    if not _publish_claim_file(path, new_claim, new=True):
                        continue
                except OSError:
                    return None
                claimed_info = (path, rows, created_ns, str(ent["priority"]) if ent.get("priority") else None)
                found_holder = holder
                break
            if found_holder is not None:
                break

        if found_holder is not None and claimed_info is not None:
            c_path, c_rows, c_ns, admitted_prio = claimed_info
            try:
                rs_again = telemetry.read_run_state()
                again = None if rs_again.census_error else _runs_since(rs_again, c_ns)
            except SourceUnreadableError:
                again = None
            if again is None or (again - c_rows):
                with suppress(FileNotFoundError):
                    os.unlink(c_path + ".claimed")
                return None
        else:
            admitted_prio = None

    if (
        found_holder is not None
        and admitted_prio in PIPELINE_PRIORITIES
        and requested_priority != "other"
        and requested_priority != admitted_prio
    ):
        _log(
            f"pipeline-start: enclosing start already admitted with admitted_priority={admitted_prio}; "
            f"requested_priority={requested_priority} did not requeue"
        )
    return found_holder


def _decision_context(directory: str, repo_id: str | None, branch: str | None) -> str:
    checkout = Path(__file__).resolve().parent.parent
    return f"checkout={checkout} pool={directory} start_repo={repo_id or 'unknown'} start_branch={branch or 'unknown'}"


def _wait_for_admission(
    directory: str,
    priority: str,
    telemetry: AdmissionTelemetry,
    *,
    self_run: str | None = None,
    bound: float | None = None,
    on_wait=None,
    context: str = "",
) -> tuple[int, set[str], str, float]:
    waiter_fd: int | None = None
    admission_fd: int | None = None
    waiter_path: str | None = None
    started = telemetry.now()
    interrupted: list[int] = []
    prev_handler = None
    if signal.getsignal(signal.SIGINT) is signal.default_int_handler:
        def on_int(signum: int, _frame: object) -> None:
            interrupted.append(signum)
            raise KeyboardInterrupt

        with suppress(ValueError):
            prev_handler = signal.signal(signal.SIGINT, on_int)

    try:
        epoch_ns = int(getattr(telemetry, "epoch_now", telemetry.now)() * 1_000_000_000)
        waiter_fd, waiter_path = _publish_locked(
            directory,
            "pipeline-waiter-",
            {"priority": priority, "queued_ns": epoch_ns, "run": self_run, "pid": os.getpid()},
        )
        admission_fd = open_lock(os.path.join(directory, "pipeline-start.lock"))
        next_notice = started + FIRST_NOTICE_SECS
        delay = POLL_MIN_SECS
        waited = False
        decided = False

        while True:
            if interrupted:
                raise KeyboardInterrupt
            reason = "another start is registering"
            if try_lock(admission_fd):
                decided = True
                rs = telemetry.read_run_state()
                running_before = {r.id for r in rs.runs if r.status == "running"}
                counted_cnt = sum(1 for r in rs.runs if r.status == "running" and r.counted)
                if rs.census_error:
                    reason = f"unknown: {rs.census_error}; priority={priority} (a decision waits until every fact reads)"
                else:
                    try:
                        first_path, waiting_runs, _ = _first_pipeline_waiter(directory)
                    except (OSError, ValueError) as exc:
                        first_path = ""
                        waiting_runs = frozenset()
                        reason = f"unknown: {exc}; counted={counted_cnt} priority={priority} (a decision waits until every fact reads)"

                    if first_path and first_path == waiter_path:
                        verdict = evaluate_admission(
                            AdmissionRequest(
                                priority=priority,
                                self_run=self_run,
                                waiting_runs=waiting_runs,
                                pool_dir=Path(directory),
                                fresh=False,
                            ),
                            telemetry,
                            run_state=rs,
                        )
                        if verdict.action == "refuse":
                            raise SourceUnreadableError(verdict.reason)
                        reason = verdict.reason
                        if verdict.action == "admit":
                            verdict = evaluate_admission(
                                AdmissionRequest(
                                    priority=priority,
                                    self_run=self_run,
                                    waiting_runs=waiting_runs,
                                    pool_dir=Path(directory),
                                    fresh=True,
                                ),
                                telemetry,
                                run_state=rs,
                            )
                            if verdict.action == "refuse":
                                raise SourceUnreadableError(verdict.reason)
                            reason = verdict.reason

                        if verdict.action == "admit":
                            try:
                                first_now, _, _ = _first_pipeline_waiter(directory)
                            except (OSError, ValueError):
                                first_now = ""
                            if first_now != waiter_path:
                                reason = (
                                    f"counted={counted_cnt} priority={priority} "
                                    "behind a higher-priority or earlier start"
                                )
                                verdict = AdmissionVerdict(
                                    action="wait",
                                    reason=reason,
                                    passes_needed=1,
                                    projected_avail_gib=verdict.projected_avail_gib,
                                    diagnostic={},
                                )

                        if verdict.action == "admit" and waited and bound is not None and (telemetry.now() - started) > bound:
                            raise HoldBound("a fit came only after the hold bound passed: " + reason)
                        if verdict.action == "admit" and interrupted:
                            raise KeyboardInterrupt
                        if verdict.action == "admit":
                            ret_fd = admission_fd
                            admission_fd = None
                            return ret_fd, running_before, reason, telemetry.now() - started
                    elif first_path:
                        reason = f"counted={counted_cnt} priority={priority} behind a higher-priority or earlier start"

                if fcntl is not None:
                    fcntl.flock(admission_fd, fcntl.LOCK_UN)

            if bound == 0 and decided:
                raise HoldBound(reason)
            if on_wait is not None:
                on_wait(reason, telemetry.now() - started)
                on_wait = None
            now_val = telemetry.now()
            if bound is not None and (now_val - started) >= bound and (bound > 0 or decided):
                raise HoldBound(reason)
            if now_val >= next_notice:
                who = "launch-gate" if self_run else "pipeline-start"
                ctx_str = f" {context}" if context else ""
                _log(f"{who} waiting: {reason}{ctx_str}")
                next_notice = now_val + NOTICE_EVERY_SECS
            waited = True
            if isinstance(telemetry, FixtureTelemetry):
                telemetry.record_wait_reason(reason)
            telemetry.sleep(delay)
            delay = min(POLL_MAX_SECS, delay * 2)
    finally:
        if prev_handler is not None:
            signal.signal(signal.SIGINT, prev_handler)
        if waiter_path is not None:
            with suppress(FileNotFoundError):
                os.unlink(waiter_path)
        for fd in (waiter_fd, admission_fd):
            if fd is not None:
                with suppress(OSError):
                    os.close(fd)


def _restore_default_signals() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)


def _restore_exec_signals() -> None:
    for name in ("SIGPIPE", "SIGXFSZ"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), signal.SIG_DFL)


def _spawn_after_go(command: Sequence[str], env: Mapping[str, str]) -> tuple[int, int, int]:
    go_read, go_write = os.pipe()
    err_read, err_write = os.pipe()
    os.set_inheritable(err_write, False)
    child = os.fork()
    if child == 0:  # pragma: no cover
        try:
            os.close(go_write)
            os.close(err_read)
            _restore_default_signals()
            _restore_exec_signals()
            if os.read(go_read, 1) != b"g":
                os._exit(125)
            os.closerange(3, err_write)
            os.closerange(err_write + 1, 65536)
            os.execvpe(command[0], list(command), dict(env))
        except OSError as exc:
            with suppress(OSError):
                os.write(err_write, str(exc.errno).encode("ascii"))
        finally:
            os._exit(127)
    os.close(go_read)
    os.close(err_write)
    return child, go_write, err_read


def _run_cancellable_child(command: Sequence[str], env: Mapping[str, str]) -> int:
    previous: dict[int, object] = {}
    received: list[int] = []
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        previous[signum] = signal.signal(signum, lambda num, _f: received.append(num))
    try:
        if received:
            return 128 + received[0]
        pid, go_write, err_read = _spawn_after_go(command, env)
        if received:
            os.close(go_write)
            os.close(err_read)
            os.waitpid(pid, 0)
            return 128 + received[0]
        for signum in previous:
            signal.signal(signum, signal.SIG_IGN)
        os.write(go_write, b"g")
        os.close(go_write)
        failure = os.read(err_read, 32)
        os.close(err_read)
        if failure:
            os.waitpid(pid, 0)
            missing = int(failure) == errno.ENOENT
            _log(f"command {'not found' if missing else 'not executable'}: {command[0]}")
            return 127 if missing else 126
        while True:
            finished, status = os.waitpid(pid, 0)
            if finished:
                code = os.waitstatus_to_exitcode(status)
                return (128 - code) if code < 0 else code
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)  # type: ignore[arg-type]


def _disk_floor_status(step: str) -> int:
    lib = Path(__file__).resolve().parent / "fm-disk-floor-lib.sh"
    try:
        return subprocess.run(["bash", str(lib), "admit", step, os.getcwd()], check=False).returncode
    except OSError as exc:
        _log(f"warning: disk free floor not enforced for {step}: {exc}; admitted")
        return 0


def _cmd_pipeline_start(args: argparse.Namespace, telemetry: AdmissionTelemetry) -> int:
    command = list(args.command)
    if command[:1] == ["--"]:
        command = command[1:]
    if not command:
        _log("pipeline-start needs a command after --")
        return 125

    environment = dict(os.environ)
    route = start_route(command)
    unplaced = False
    if args.only_fresh and route is None:
        intercepted = (
            environment
            if getattr(args, "intercepted", False)
            else with_intercept(environment, args.priority, telemetry=telemetry)
        )
        if intercepted is not None or intercept_unavailable_passes(command):
            _restore_exec_signals()
            return exec_direct(command, without_intercept(environment) if intercepted is None else intercepted, 2)
        unplaced = True

    floor_rc = _disk_floor_status("no-mistakes run start")
    if floor_rc:
        return floor_rc

    if unplaced or (route is not None and runs_client_directly(command)):
        child_env = without_intercept(environment)
    else:
        child_env = with_intercept(environment, args.priority, telemetry=telemetry) or without_intercept(environment)

    admission_fd: int | None = None
    pending_fd: int | None = None
    pending_path: str | None = None
    directory = ""

    def release_pending() -> None:
        nonlocal pending_fd, pending_path
        if pending_path is not None and directory:
            with _start_lock(directory):
                for p in (pending_path, pending_path + ".claimed"):
                    with suppress(FileNotFoundError):
                        os.unlink(p)
            pending_path = None
        if pending_fd is not None:
            with suppress(OSError):
                os.close(pending_fd)
            pending_fd = None

    try:
        directory = str(ensure_pool_dir(resolve_pool_dir()))
        cwd = None if route is None else (os.path.join(os.getcwd(), route[3]) if route[3] else os.getcwd())
        if route is not None:
            holder = _claim_pending(
                directory,
                route[0],
                telemetry,
                direct=runs_client_directly(command),
                cwd=cwd,
                requested_priority=args.priority,
            )
            if holder is not None:
                _log(f"pipeline-start: this start was admitted by its enclosing start (pid {holder}); not queued again")
                _restore_exec_signals()
                return exec_direct(command, child_env, 2)

        rs_initial = telemetry.read_run_state()
        binding = _start_binding(cwd, rs_initial) if route is not None else None
        context = _decision_context(
            directory,
            (binding or {}).get("repo"),
            (binding or {}).get("branch"),
        )
        admission_fd, before, reason, _ = _wait_for_admission(
            directory, args.priority, telemetry, context=context
        )
        _log(f"pipeline-start admitted: {reason} {context}")
        created_ns = int(getattr(telemetry, "epoch_now", telemetry.now)() * 1_000_000_000)
        pending_fd, pending_path = _publish_locked(
            directory,
            "pending-",
            {
                "holder": os.getpid(),
                "args": None if route is None else list(route[0]),
                "shell": route is None or route[2],
                "before": sorted(before),
                "created_ns": created_ns,
                "binding": binding,
                "priority": args.priority,
            },
        )
        if fcntl is not None:
            fcntl.flock(admission_fd, fcntl.LOCK_UN)
        os.close(admission_fd)
        admission_fd = None
        return _run_cancellable_child(command, child_env)
    except KeyboardInterrupt:
        return 130
    except (PoolUnavailable, SourceUnreadableError, OSError, sqlite3.Error, ValueError, KeyError) as exc:
        _log("pipeline-start refused: %s" % exc)
        return 125
    finally:
        if admission_fd is not None:
            with suppress(OSError):
                os.close(admission_fd)
            admission_fd = None
        release_pending()


def _cmd_exec_intercept(args: argparse.Namespace, telemetry: AdmissionTelemetry) -> int:
    command = list(args.command)
    if command[:1] == ["--"]:
        command = command[1:]
    priority = os.environ.get(INTERCEPT_PRIORITY_ENV, "other")
    cleaned = without_intercept(dict(os.environ))
    real = shutil.which("no-mistakes", path=cleaned.get("PATH", ""))
    if real is None:
        _log("command not found: no-mistakes")
        return 127
    os.environ.clear()
    os.environ.update(cleaned)
    return _cmd_pipeline_start(
        argparse.Namespace(
            command=[real] + command,
            only_fresh=True,
            intercepted=True,
            priority=priority if priority in PIPELINE_PRIORITIES else "other",
        ),
        telemetry,
    )


def _recognized_step(name: object) -> bool:
    if not isinstance(name, str):
        return False
    if name in CORE_STEPS:
        return True
    if not name.startswith("gate."):
        return False
    anchor, _, label = name[len("gate.") :].partition(".")
    return (
        anchor in GATE_ANCHORS
        and 0 < len(label) <= GATE_LABEL_MAX
        and all(
            (c.islower() and c.isascii()) or c.isdigit() or (c == "-" and 0 < i < len(label) - 1)
            for i, c in enumerate(label)
        )
    )


def _map_worktree(cwd: str, run_state: RunStateSnapshot) -> tuple[str, str, str, bool]:
    paths = {cwd, os.path.realpath(cwd)}
    matched = [
        r
        for r in run_state.runs
        if r.worktree_dir is not None and (r.worktree_dir in paths or os.path.realpath(r.worktree_dir) in paths)
    ]
    if not matched:
        if run_state.repos is None:
            raise LaunchRefused(
                "run database unreadable",
                "registered repositories unreadable",
                "restore read access to the run database; the next fix round enters the gate again",
            )
        for wpath in run_state.repos.values():
            if wpath in paths or os.path.realpath(wpath) in paths:
                raise PassThrough()
        raise LaunchRefused(
            "unmapped worktree",
            f"no run records {cwd}",
            "launch the agent from a run worktree; a launch outside any run is not gated work",
        )
    unique_by_id = {r.id: r for r in matched}
    if len(unique_by_id) > 1:
        ids = ",".join(sorted(unique_by_id.keys()))
        raise LaunchRefused(
            "ambiguous worktree",
            f"runs {ids} all record {cwd}",
            "resolve which run owns this worktree; the next fix round enters the gate again",
        )
    row = next(iter(unique_by_id.values()))
    return row.id, row.repo_id, row.branch, row.counted


def _held_launches(directory: str) -> list[dict[str, object]]:
    path = os.path.join(directory, HOLDS_RECORD)
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return []
    out: list[dict[str, object]] = []
    for line in lines:
        try:
            entry = json.loads(line)
            out.append({"run": str(entry["run"]), "step": str(entry["step"]), "gate_started": float(entry["gate_started"])})
        except (ValueError, KeyError, TypeError) as exc:
            raise OSError(f"unreadable hold record line in {path}") from exc
    return out


def _record_hold(directory: str, run: str, step: str, gate_started: float, attempt: str) -> None:
    line = json.dumps({"run": run, "step": step, "gate_started": gate_started, "attempt": attempt}) + "\n"
    fd = os.open(
        os.path.join(directory, HOLDS_RECORD),
        os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_CLOEXEC", 0),
        0o600,
    )
    try:
        os.write(fd, line.encode("utf-8"))
    finally:
        os.close(fd)


def _step_p99(
    step: str,
    invocations: Sequence[InvocationRecord],
    holds: Sequence[Mapping[str, object]],
) -> tuple[float | None, int, int, int]:
    rows = [
        inv
        for inv in invocations
        if inv.step_name == step and inv.exit_status == "ok" and inv.duration_ms > 0
    ]
    excluded: set[int] = set()
    ambiguous = 0
    choices: list[list[tuple[int, int]]] = []
    for hold in holds:
        if hold["step"] != step:
            continue
        gs = float(hold["gate_started"])  # type: ignore[arg-type]
        cands = sorted(
            (inv.duration_ms, inv.rowid)
            for inv in rows
            if inv.run_id == hold["run"]
            and inv.started_at <= math.ceil(gs)
            and inv.completed_at >= math.floor(gs)
        )
        if len(cands) > 1:
            ambiguous += 1
        if cands:
            choices.append(cands)
    for cands in sorted(choices, key=lambda found: (len(found) > 1, found[0])):
        for _, rowid in cands:
            if rowid not in excluded:
                excluded.add(rowid)
                break
    values = [inv.duration_ms for inv in rows if inv.rowid not in excluded]
    p99 = (rank_quantile(values, CI_FIX_QUANTILE) / 1000.0) if values else None
    return p99, len(values), len(excluded), ambiguous


def _hold_bound(
    directory: str,
    step: str,
    round_started: int | None,
    run_state: RunStateSnapshot,
    telemetry: AdmissionTelemetry,
) -> tuple[float, str]:
    budget = run_state.agent_timeout_secs
    now_epoch = getattr(telemetry, "epoch_now", telemetry.now)()
    elapsed = None if type(round_started) is not int else max(0.0, now_epoch - round_started)
    p99, counted, held_cnt, ambiguous = None, 0, 0, 0
    step_inv_reader = getattr(telemetry, "read_step_invocations", None)
    step_invocations = step_inv_reader(step) if callable(step_inv_reader) else run_state.invocations
    if step_invocations is not None:
        with suppress(OSError, ValueError):
            p99, counted, held_cnt, ambiguous = _step_p99(step, step_invocations, _held_launches(directory))
    label = "ci_fix_p99" if step == CI_STEP else f"{step}_p99"

    def show(v: float | None) -> str:
        return "unreadable" if v is None else f"{int(v)}s"

    text = f"budget={show(budget)} round_elapsed={show(elapsed)} {label}={show(p99)} n={counted} held={held_cnt} ambiguous={ambiguous}"
    if budget is None or elapsed is None or p99 is None or (budget - elapsed - p99) <= 0:
        return 0.0, "hold_bound=0s " + text
    rem = budget - elapsed - p99
    return rem, f"hold_bound={int(rem)}s {text}"


def _resume_session_key(command: Sequence[str]) -> str | None:
    for idx, word in enumerate(command):
        if word == "--resume" and idx + 1 < len(command) and command[idx + 1]:
            return hashlib.sha256(command[idx + 1].encode("utf-8")).hexdigest()[:16]
        if word.startswith("--resume="):
            return hashlib.sha256(word.split("=", 1)[1].encode("utf-8")).hexdigest()[:16]
    return None


def _relay_output(relay_fd: int, record_path: str, known: bool) -> None:
    pending = b""
    while True:
        try:
            chunk = os.read(relay_fd, 65536)
        except InterruptedError:  # pragma: no cover
            continue
        except OSError:
            break
        if not chunk:
            break
        view = memoryview(chunk)
        while view:
            try:
                written = os.write(1, view)
            except OSError:
                written = len(view)
            view = view[written:]
        if not known:
            pending += chunk
            while b"\n" in pending and not known:
                line, pending = pending.split(b"\n", 1)
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                if isinstance(msg, dict) and msg.get("type") == "system" and isinstance(msg.get("session_id"), str):
                    skey = hashlib.sha256(msg["session_id"].encode("utf-8")).hexdigest()[:16]
                    _update_attempt(record_path, lambda r: r.__setitem__("session_key", skey))
                    known = True
            if len(pending) > 1048576:
                known = True
    with suppress(OSError):
        os.close(relay_fd)


def _restore_signal_handlers(prev_handlers: Mapping[int, object]) -> None:
    """Restore previously installed termination signal handlers."""
    for signum, prev in prev_handlers.items():
        with suppress(OSError, ValueError):
            signal.signal(signum, prev)  # type: ignore[arg-type]


def _install_signal_forwarder(child: int, *, buffered: bool = False) -> tuple[dict[int, object], Callable[[], None]]:
    """Install termination forwarding to child (or its process group), optionally buffering until ready."""
    leads = os.getpgid(0) == os.getpid()
    pending: list[int] = []
    ready = not buffered

    def forward(signum: int, _frame: object) -> None:
        if not ready:
            pending.append(signum)
            return
        prev = signal.signal(signum, signal.SIG_IGN)
        try:
            with suppress(OSError):
                if leads:
                    os.killpg(os.getpid(), signum)
                else:
                    os.kill(child, signum)
        finally:
            signal.signal(signum, prev)

    prev_handlers: dict[int, object] = {}
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        prev_handlers[signum] = signal.signal(signum, forward)

    def mark_ready() -> None:
        nonlocal ready
        ready = True
        while pending:
            forward(pending.pop(0), None)

    return prev_handlers, mark_ready


def _start_watched(
    command: Sequence[str],
    directory: str,
    base: Mapping[str, object],
    telemetry: AdmissionTelemetry,
) -> tuple[int, int, str, int, int, dict[int, object]]:
    gate_pid = os.getpid()
    t0_us = int(getattr(telemetry, "epoch_now", telemetry.now)() * 1000000)
    read_end, write_end = os.pipe()
    watcher = os.fork()
    if watcher == 0:  # pragma: no cover
        try:
            os.close(write_end)
            null = os.open(os.devnull, os.O_RDWR)
            for fd in (0, 1, 2):
                os.dup2(null, fd)
            os.closerange(3, read_end)
            os.closerange(read_end + 1, 65536)
            for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
                signal.signal(signum, signal.SIG_IGN)
            agent_pid = int(os.read(read_end, 32).decode("ascii", "ignore").strip() or 0)
            if os.read(read_end, 1) != b"d":
                if agent_pid:
                    with suppress(OSError):
                        os.kill(agent_pid, signal.SIGKILL)
                if os.getpgid(0) == gate_pid:
                    with suppress(OSError):
                        os.killpg(gate_pid, signal.SIGKILL)
        finally:
            os._exit(0)
    os.close(read_end)
    relay_read, relay_write = os.pipe()
    go_read, go_write = os.pipe()
    err_read, err_write = os.pipe()
    child = os.fork()
    if child == 0:  # pragma: no cover
        try:
            os.close(go_write)
            os.close(err_read)
            os.close(write_end)
            os.close(relay_read)
            os.dup2(relay_write, 1)
            os.close(relay_write)
            _restore_default_signals()
            _restore_exec_signals()
            if os.read(go_read, 1) != b"g":
                os._exit(125)
            os.execvp(command[0], list(command))
        except OSError as exc:
            with suppress(OSError):
                os.write(err_write, str(exc.errno).encode("ascii"))
        finally:
            os._exit(127)
    for fd in (go_read, err_write, relay_write):
        os.close(fd)

    try:
        host = telemetry.probe_host(fresh=True)
        snap, _ = _kernel_map_from_host(host)
        root_ent = snap[child]
        gate_ent = snap[gate_pid]
        watcher_ent = snap.get(watcher)
    except (OSError, ValueError, KeyError, AttributeError) as exc:
        os.close(go_write)
        os.waitpid(child, 0)
        os.write(write_end, b"d")
        os.close(write_end)
        os.close(err_read)
        os.close(relay_read)
        os.waitpid(watcher, 0)
        raise LaunchRefused(
            "process facts unreadable",
            f"the attempt cannot be recorded before its agent runs: {exc}",
            "restore read access to the kernel process table; the next launch enters the gate again",
        ) from exc

    record = dict(
        base,
        id=os.urandom(16).hex(),
        t0_us=t0_us,
        root=[child, root_ent[1]],
        gate=[gate_pid, gate_ent[1]],
        watcher=[watcher, watcher_ent[1]] if watcher_ent else None,
        coalition=gate_ent[2],
        session_key=_resume_session_key(command),
        members=[],
        ended_us=None,
    )
    rec_path = _write_attempt(directory, record)
    published_ns = time.time_ns()

    # Install forwarding before releasing child so SIGTERM/SIGINT/SIGHUP arriving
    # while the gate finishes unlocking and logging cannot hit SIG_DFL.
    prev_handlers, mark_ready = _install_signal_forwarder(child, buffered=True)

    try:
        os.write(write_end, str(child).encode("ascii").ljust(32))
        os.write(go_write, b"g")
        os.close(go_write)
        failure = os.read(err_read, 32)
        os.close(err_read)
        if failure:
            os.waitpid(child, 0)
            os.write(write_end, b"d")
            os.close(write_end)
            os.close(relay_read)
            os.waitpid(watcher, 0)
            code = int(failure)
            raise (FileNotFoundError if code == errno.ENOENT else PermissionError)(
                code, os.strerror(code), command[0]
            )
    except BaseException:
        _restore_signal_handlers(prev_handlers)
        raise
    mark_ready()
    return child, write_end, rec_path, relay_read, published_ns, prev_handlers


def _wait_child_status(pid: int) -> int:
    while True:
        _, status = os.waitpid(pid, 0)
        if os.WIFEXITED(status):
            return os.WEXITSTATUS(status)
        if os.WIFSIGNALED(status):
            return -os.WTERMSIG(status)


def _wait_agent(
    child: int,
    watch_fd: int,
    relay_fd: int,
    record_path: str,
    session_known: bool,
    prev_handlers: Mapping[int, object] | None = None,
) -> int:
    relay = threading.Thread(target=_relay_output, args=(relay_fd, record_path, session_known), daemon=True)
    relay.start()
    active_prev = dict(prev_handlers) if prev_handlers is not None else _install_signal_forwarder(child)[0]

    try:
        code = _wait_child_status(child)
        ends = time.monotonic() + RELAY_AFTER_EXIT_SECS
        while relay.is_alive() and time.monotonic() < ends:
            relay.join(0.2)
    except BaseException:
        with suppress(OSError):
            os.kill(child, signal.SIGKILL)
        with suppress(OSError):
            os.waitpid(child, 0)
        raise
    finally:
        _restore_signal_handlers(active_prev)
        with suppress(OSError):
            os.write(watch_fd, b"d")
        os.close(watch_fd)
    if code < 0:
        with suppress(OSError, ValueError):
            signal.signal(-code, signal.SIG_DFL)
            os.kill(os.getpid(), -code)
        return 128 - code
    return code


def refuse_visibly(text: str, key: str, branch: str | None, telemetry: AdmissionTelemetry) -> None:
    _log(text)
    telemetry.emit_supervision_event("launch_gate_refusal", text, key=key, branch=branch)
    telemetry.emit_supervision_event("status_log", text, key=key, branch=branch)


def _cmd_launch_gate(args: argparse.Namespace, telemetry: AdmissionTelemetry) -> int:
    command = list(args.command)
    if command[:1] == ["--"]:
        command = command[1:]
    if not command:
        _log("launch-gate needs an agent command after --")
        return 125

    started = telemetry.now()
    run: str | None = None
    branch: str | None = None
    cwd = "unknown"
    attempt = f"{os.getpid()}:{time.time_ns()}"

    try:
        cwd = os.getcwd()
        try:
            rs = telemetry.read_run_state()
        except SourceUnreadableError as exc:
            raise LaunchRefused(
                "run database unreadable",
                str(exc),
                "restore read access to the run database; the next fix round enters the gate again",
            ) from exc
        if rs.census_error:
            raise LaunchRefused(
                "run database unreadable",
                rs.census_error,
                "restore read access to the run database; the next fix round enters the gate again",
            )

        try:
            run, repo, branch, counted = _map_worktree(cwd, rs)
        except PassThrough:
            _restore_exec_signals()
            return exec_direct(command, dict(os.environ), 2)

        if rs.open_steps is None:
            raise LaunchRefused(
                "step not established: step facts unreadable",
                f"run {run}",
                "restore read access to the run database's step table; the next fix round enters the gate again",
            )
        step = rs.open_steps.get(run)
        if step is None:
            raise LaunchRefused(
                f"step not established: no open step for run {run}",
                "no running or fixing step row",
                "check the run's step state in no-mistakes; a launch whose step cannot be established is never started",
            )
        if not _recognized_step(step.step_name):
            raise LaunchRefused(
                f"step not established: unrecognized step {step.step_name!r}",
                f"run {run}",
                "update the gate's step list to the daemon's; a launch whose step cannot be established is never started",
            )

        directory = str(ensure_pool_dir(resolve_pool_dir()))
        base = {"run": run, "repo": repo, "step": step.step_name, "round_started": step.round_started_at}

        if counted and step.step_name != CI_STEP:
            passive = None
            again: tuple[str, str, str, bool] | None = None
            step_now: StepRecord | None = None
            with _start_lock(directory):
                rs_again = telemetry.read_run_state()
                try:
                    again = _map_worktree(cwd, rs_again)
                except PassThrough:
                    again = None
                if again is not None:
                    step_now = None if rs_again.open_steps is None else rs_again.open_steps.get(again[0])
                    if (
                        again[0] == run
                        and again[3]
                        and step_now is not None
                        and _recognized_step(step_now.step_name)
                        and step_now.step_name != CI_STEP
                    ):
                        try:
                            passive = _start_watched(
                                command,
                                directory,
                                dict(base, step=step_now.step_name, round_started=step_now.round_started_at, reserves=False),
                                telemetry,
                            )
                        except (FileNotFoundError, PermissionError, NotADirectoryError) as exc:
                            kind_str = "not found" if isinstance(exc, FileNotFoundError) else "not executable"
                            _log(f"command {kind_str}: {command[0]}")
                            return 127 if isinstance(exc, FileNotFoundError) else 126
            if again is None:
                _restore_exec_signals()
                return exec_direct(command, dict(os.environ), 2)
            if passive is not None:
                child, watch_fd, rec_path, relay_fd, _, prev_handlers = passive
                return _wait_agent(
                    child,
                    watch_fd,
                    relay_fd,
                    rec_path,
                    _resume_session_key(command) is not None,
                    prev_handlers=prev_handlers,
                )
            if step_now is None or not _recognized_step(step_now.step_name):
                raise LaunchRefused(
                    "step not established: the run's step changed and cannot be read",
                    f"run {run}",
                    "check the run's step state in no-mistakes; a launch whose step cannot be established is never started",
                )
            run, repo, branch, counted = again
            step = step_now
            base = {"run": run, "repo": repo, "step": step.step_name, "round_started": step.round_started_at}
            rs = rs_again

        _log(
            f"launch-gate run={run} branch={branch} step={step.step_name}:{step.status} "
            f"counted={'yes' if counted else 'no'} agent_pid={step.agent_pid} attempt={attempt}"
        )
        bound, bound_text = _hold_bound(directory, step.step_name, step.round_started_at, rs, telemetry)
        gate_started = getattr(telemetry, "epoch_now", telemetry.now)()
        held: list[str] = []

        def on_wait(reason: str, waited: float) -> None:
            held.append(reason)
            assert run is not None
            _record_hold(directory, run, step.step_name, gate_started, attempt)
            msg = (
                f"run {run} ({branch}) held for capacity before its {step.step_name} agent starts, "
                f"waited {waited:.2f}s so far: {reason}; {bound_text}"
            )
            if not telemetry.emit_supervision_event("launch_gate_hold", msg, key="launch-gate-" + run, branch=branch):
                raise LaunchRefused(
                    "hold line not recorded",
                    "the first record (the root home's wake queue) is unwritable",
                    "restore the root home's state directory; the next launch enters the gate again",
                )

        try:
            admission_fd, _, reason, waited = _wait_for_admission(
                directory,
                "other",
                telemetry,
                self_run=run,
                bound=bound,
                on_wait=on_wait,
                context=_decision_context(directory, repo, branch),
            )
        except HoldBound as reached:
            action_msg = (
                "this fix attempt ends and the run keeps its CI step; the daemon retries while auto_fix.ci allows, then "
                "parks the CI findings as an ask-user decision; answer it once capacity has returned"
                if counted and step.step_name == CI_STEP
                else "this launch fails and its run fails with it (Main 1838: the run is outside the counted set, so it is "
                "never started without capacity); restart the run once capacity has returned"
            )
            raise LaunchRefused(
                "hold bound reached",
                f"{bound_text}; held {int(telemetry.now() - started)}s; last reading: {reached}",
                action_msg,
            ) from reached

        admitted_ns = time.time_ns()
        try:
            try:
                child, watch_fd, rec_path, relay_fd, published_ns, prev_handlers = _start_watched(
                    command, directory, dict(base, reserves=True), telemetry
                )
            except (FileNotFoundError, PermissionError, NotADirectoryError) as exc:
                kind_str = "not found" if isinstance(exc, FileNotFoundError) else "not executable"
                _log(f"launch-gate: agent {kind_str}: {command[0]}")
                return 127 if isinstance(exc, FileNotFoundError) else 126
            started_ns = time.time_ns()
        finally:
            os.close(admission_fd)
        try:
            unlocked_ns = time.time_ns()
            _log(
                f"launch-gate admitted: {reason} {_decision_context(directory, repo, branch)} {bound_text} "
                f"admitted_ns={admitted_ns} published_ns={published_ns} agent_started_ns={started_ns} unlocked_ns={unlocked_ns}"
            )
            if held:
                telemetry.emit_supervision_event(
                    "launch_gate_admitted",
                    f"run {run} ({branch}) admitted after {waited:.2f}s held: {reason}",
                    key="launch-gate-" + run,
                    branch=branch,
                )
        except BaseException:
            _restore_signal_handlers(prev_handlers)
            with suppress(OSError):
                os.kill(child, signal.SIGKILL)
            with suppress(OSError):
                os.waitpid(child, 0)
            with suppress(OSError):
                os.write(watch_fd, b"d")
            with suppress(OSError):
                os.close(watch_fd)
            with suppress(OSError):
                os.close(relay_fd)
            raise
        return _wait_agent(
            child,
            watch_fd,
            relay_fd,
            rec_path,
            _resume_session_key(command) is not None,
            prev_handlers=prev_handlers,
        )

    except LaunchRefused as refused:
        who = f"run {run}" if run else f"worktree {cwd}, attempt {attempt}"
        text = "launch-gate refused: %s: %s; %s; next action: %s" % (
            refused.cause,
            who,
            refused.detail,
            refused.action,
        )
        refuse_visibly(text, "launch-gate-" + (run or "unmapped"), branch, telemetry)
        return 75
    except KeyboardInterrupt:
        return 130
    except (PoolUnavailable, SourceUnreadableError, OSError, sqlite3.Error, ValueError, KeyError) as exc:
        who = f"run {run}" if run else f"worktree {cwd}, attempt {attempt}"
        text = (
            "launch-gate refused: gate error: %s; %s; next action: repair the gate source named here; "
            "the next fix round enters the gate again" % (who, exc)
        )
        refuse_visibly(text, "launch-gate-" + (run or "unmapped"), branch, telemetry)
        return 75


def write_activation(
    directory: str,
    gate_file: str,
    *,
    epoch_now: int | None = None,
) -> tuple[bool, str]:
    final = os.path.join(directory, ACTIVATION_RECORD)
    if os.path.lexists(final):
        return False, f"record exists: {final}"
    try:
        digest = hashlib.sha256(Path(gate_file).read_bytes()).hexdigest()
    except OSError as exc:
        return False, f"gate file unreadable: {exc}"
    try:
        old = [str(e["path"]) for e in _waiter_census(directory) if "pid" not in e or e["pid"] is None]
    except (OSError, ValueError) as exc:
        return False, f"waiters unreadable: {exc}"
    if old:
        return False, f"a waiter of the earlier engine is queued: {old[0]}; its owner re-issues that start first"
    ts = int(time.time()) if epoch_now is None else int(epoch_now)
    text = json.dumps({"activated_at": ts, "gate_sha256": digest})
    fd, temp_p = tempfile.mkstemp(prefix="." + ACTIVATION_RECORD + ".", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.link(temp_p, final)
    except FileExistsError:
        return False, f"record exists: {final}"
    finally:
        with suppress(OSError):
            os.unlink(temp_p)
    return True, text


def _cmd_activate(args: argparse.Namespace, telemetry: AdmissionTelemetry) -> int:
    try:
        directory = str(ensure_pool_dir(resolve_pool_dir()))
        now_ts = int(getattr(telemetry, "epoch_now", telemetry.now)())
        written, text = write_activation(directory, args.gate, epoch_now=now_ts)
    except PoolUnavailable as exc:
        written, text = False, f"pool unavailable: {exc}"
    except OSError as exc:
        written, text = False, f"record write failed: {exc}"
    if not written:
        _log("activate refused: %s; no record written" % text)
        return 1
    print(f"fm-cpu-pass: activate wrote {os.path.join(directory, ACTIVATION_RECORD)}: {text}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-cpu-pass.sh",
        description="Memory-calibrated no-mistakes pipeline admission and launch gate.",
    )
    sub = parser.add_subparsers(dest="action")

    start_p = sub.add_parser("pipeline-start", help="queue a fresh pipeline start before its execution clock")
    start_p.add_argument("--priority", choices=PIPELINE_PRIORITIES, default="other")
    start_p.add_argument("--only-fresh", action="store_true")
    start_p.add_argument("command", nargs=argparse.REMAINDER)

    inter_p = sub.add_parser("exec-intercept", help="run as no-mistakes from a route's exec interception")
    inter_p.add_argument("command", nargs=argparse.REMAINDER)

    gate_p = sub.add_parser("launch-gate", help="secure capacity for a CI fix agent before it starts")
    gate_p.add_argument("command", nargs=argparse.REMAINDER)

    act_p = sub.add_parser("activate", help="write the pool's gate activation record once")
    act_p.add_argument("--gate", required=True)

    return parser


def main(
    argv: Sequence[str] | None = None,
    *,
    telemetry: AdmissionTelemetry | None = None,
) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 125

    tel = telemetry if telemetry is not None else _resolve_default_telemetry()
    if args.action == "pipeline-start":
        return _cmd_pipeline_start(args, tel)
    if args.action == "exec-intercept":
        return _cmd_exec_intercept(args, tel)
    if args.action == "launch-gate":
        return _cmd_launch_gate(args, tel)
    if args.action == "activate":
        return _cmd_activate(args, tel)
    parser.print_help(sys.stderr)
    return 125


if __name__ == "__main__":
    sys.exit(main())
