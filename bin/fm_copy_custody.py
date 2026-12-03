#!/usr/bin/env python3
"""Deep transactional owner of worktree, pool slot-lease, and landed-work custody.

Consolidates pool-slot acquisition, read-only pool classification, copy/manifest
repointing, task release/teardown preparation and finalization, nested copy sweeps,
explicit-ID orphan slot return, and interrupted-teardown lease derivation behind
one cohesive interface backed by injected external ports.
"""
from __future__ import annotations

import argparse
import ast
import base64
import contextlib
import dataclasses
from dataclasses import dataclass, field
import datetime
from enum import StrEnum
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import uuid
from typing import Any, Callable, Iterable, Iterator, Literal, NoReturn, Protocol, Sequence

BIN_DIR = Path(__file__).resolve().parent
if str(BIN_DIR) not in sys.path:
    sys.path.insert(0, str(BIN_DIR))

from fm_refuse import fm_refuse, fm_refuse_text  # noqa: E402


# ---------------------------------------------------------------------------
# Public value types, exceptions, and protocol ports
# ---------------------------------------------------------------------------


class SlotClass(StrEnum):
    """Exact 9-value precedence order for pool slot classification."""

    OTHER_HOME = "OTHER-HOME"
    FINISHED = "FINISHED"
    FAILED = "FAILED"
    HELD = "HELD"
    LIVE = "LIVE"
    QUIET = "QUIET"
    DEAD = "DEAD"
    ORPHAN = "ORPHAN"
    HELD_UNVERIFIED = "HELD-UNVERIFIED"


Ownership = Literal["this-home", "other-home", "none", "unverified"]
Preservation = Literal["clean", "unlanded-dirty", "unlanded-unpushed", "unverifiable"]
LandedMethod = Literal[
    "local_default_ancestor",
    "remote_branch",
    "merged_pr_ancestor",
    "merged_pr_patch_id",
    "merged_pr_rebased",
    "pipeline_submitted_input",
    "content_in_default",
    "verified_bundle",
]


class CustodyRefusal(Exception):
    """Fail-closed custody refusal carrying semantic guard binding and remedy."""

    def __init__(
        self,
        guard_id: str,
        rule: str,
        message: str,
        remedy: str = "",
        exit_code: int = 1,
        retryable_busy: bool = False,
        *,
        raw_verbatim: str | None = None,
    ) -> None:
        super().__init__(message)
        self.guard_id = guard_id
        self.rule = rule
        self.message = message
        self.remedy = remedy
        self.exit_code = exit_code
        self.retryable_busy = retryable_busy
        self.raw_verbatim = raw_verbatim

    def formatted(self) -> str:
        """Render refusal text, honoring verbatim legacy lines when required."""
        if self.raw_verbatim is not None:
            text = self.raw_verbatim
            if self.remedy:
                text += f"\nremedy: {fm_refuse_text(self.remedy)}"
            return text
        return fm_refuse(
            self.guard_id,
            self.message,
            remedy=self.remedy or None,
            file=None,
        )


class CustodyUnaskedError(Exception):
    """External forge, kernel, lsof, or governance probe failed or timed out."""


@dataclass(frozen=True)
class PrRecord:
    provider: Literal["github", "forgejo"]
    url: str
    number: int
    merged: bool
    head_sha: str
    merge_commit_sha: str | None
    head_branch: str | None


@dataclass(frozen=True)
class EndpointAnchor:
    state: Literal["proven", "absent", "ambiguous", "unreadable", "noreader"]
    shell_pid: int | None
    birth_identity: str | None
    note: str = ""


@dataclass(frozen=True)
class ProcessEntry:
    pid: int
    ppid: int | None
    pgid: int | None
    cwd: str | None
    held_path: str | None
    birth_identity: str | None
    comm: str
    cmdline_sha256: str | None


@dataclass(frozen=True)
class TaskRuntimeFacts:
    crew_state: str
    busy_state: str
    endpoint_alive: str
    last_evidence_epoch: int | None
    declared_wait: bool
    has_unhandled_inbox: bool
    has_open_hold: bool
    project_frozen_reason: str | None
    open_decisions: bool


@dataclass(frozen=True)
class LaunchAgentHit:
    label: str
    plist_path: str
    loaded: bool
    pid: int | None = None
    root_path: str | None = None


@dataclass(frozen=True)
class ProvisionSlotSpec:
    project: Path
    copy: Path
    task_id: str
    branch: str
    owned_paths: tuple[str, ...]
    report_path: Path | None
    base_branch: str | None
    base_sha: str | None = None
    source_ref: str | None = None
    source_kind: str = "local-default"
    source_declaration_sha256: str | None = None
    source_evidence_sha256: str | None = None
    relaunch_primary_allowed: bool = False
    force_json: bool = False
    prepared_head_file: Path | None = None


@dataclass(frozen=True)
class ProvisionAttestation:
    status: str
    manifest_path: str | None
    base_sha: str | None
    owned_paths: tuple[str, ...]
    reused: bool = False
    prepared_head: str | None = None
    raw: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class CloseoutPlan:
    eligible: bool
    action: str
    verdict: str
    reason: str
    detail: str
    retains_tree: bool = False
    head_sha: str = ""
    raw: dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class CloseoutOutcome:
    released: bool
    verdict: str
    reason: str
    detail: str
    retained: bool = False
    archived_paths: tuple[str, ...] = ()
    raw: dict[str, Any] = field(default_factory=dict)
    raw_stdout: str = ""
    combined_output: str = ""
    exit_code: int = 0


@dataclass(frozen=True)
class LandedVerdict:
    landed: bool
    method: LandedMethod | None
    head_sha: str
    detail: str
    pr_record: PrRecord | None = None
    unasked_reason: str | None = None
    bundle_stored: Path | None = None
    bundle_source: str | None = None
    bundle_sha256: str | None = None
    bundle_tips: tuple[str, ...] = ()
    unproven_commits: tuple[str, ...] = ()
    pipeline_input_reason: str | None = None
    pipeline_input_silent: bool = False


@dataclass(frozen=True)
class OwedSlotStatus:
    owed: bool
    slot_path: str | None
    lease_holder: str | None
    source: str
    reason: str


@dataclass(frozen=True)
class SkippedCopyRecord:
    path: str
    lease_holder: str
    reason: str


@dataclass(frozen=True)
class AcquireCopyRequest:
    home: Path
    task_id: str
    project: Path
    mode: Literal["fresh", "relaunch", "relocate", "seed-home"]
    base_branch: str | None = None
    branch: str | None = None
    worktree: Path | None = None
    owned_paths: tuple[str, ...] = ()
    kind: Literal["ship", "scout", "secondmate"] = "ship"
    delivery_mode: str = "no-mistakes"
    base_sha: str | None = None
    source_ref: str | None = None
    source_kind: str = "local-default"
    source_declaration_sha256: str | None = None
    source_evidence_sha256: str | None = None
    prior_harness: str | None = None
    adopt_route: bool = False
    project_lock_held: bool = False
    defer_provision: bool = False
    defer_move: bool = False
    check_only: bool = False
    acquisition_endpoint: str = ""
    state_dir: Path | None = None
    data_dir: Path | None = None
    config_dir: Path | None = None


@dataclass(frozen=True)
class AcquireCopyResult:
    worktree: Path
    branch: str | None
    pool_slot: bool
    lease_id: str | None
    lease_holder: str | None
    slot_manifest: str | None
    slot_base_sha: str | None
    slot_source_ref: str | None
    skipped_copies: tuple[SkippedCopyRecord, ...] = ()
    governed: bool = False
    prepared_head: str | None = None
    prepared_detached: bool = False
    relocation_from: str | None = None
    relocation_head: str | None = None
    relocation_head_source: str | None = None
    refusal_reason: str | None = None
    refusal_detail: str | None = None
    warnings: tuple[str, ...] = ()
    newly_leased: bool = False
    branch_created: bool = False


@dataclass(frozen=True)
class ClassifyPoolRequest:
    home: Path
    pool_roots: tuple[Path, ...] = ()
    state_dir: Path | None = None
    data_dir: Path | None = None
    config_dir: Path | None = None


@dataclass(frozen=True)
class PoolSlotReport:
    pool_dir: Path
    slot_name: str
    slot_path: Path
    slot_class: SlotClass
    ownership: Ownership
    preservation: Preservation
    blocker: str
    reap_ready: bool
    leased: bool
    lease_holder: str | None
    lease_id: str | None
    task_id: str | None
    owner_home: str | None
    age_secs: int | None
    detail: str


@dataclass(frozen=True)
class PoolHeartbeatSummary:
    total_slots: int
    leased_slots: int
    available_slots: int
    in_use_slots: int
    destroying_slots: int
    finished: int
    failed: int
    held: int
    live: int
    quiet: int
    dead: int
    orphan: int
    other_home: int
    unverified: int
    clean: int
    unlanded_dirty: int
    unlanded_unpushed: int
    unverifiable: int

    def format_lines(self) -> tuple[str, str, str]:
        """Render the exact 3-line sum-invariant pool heartbeat summary."""
        line1 = (
            f"pool (treehouse): total={self.total_slots} leased={self.leased_slots} "
            f"available={self.available_slots} in_use={self.in_use_slots} "
            f"destroying={self.destroying_slots}"
        )
        line2 = (
            f"pool (this home and visible, lifecycle): finished={self.finished} "
            f"failed={self.failed} held={self.held} live={self.live} "
            f"quiet={self.quiet} dead={self.dead} orphan={self.orphan} "
            f"other_home={self.other_home} unverified={self.unverified}"
        )
        line3 = (
            f"pool (this home, blockers): clean={self.clean} "
            f"unlanded_dirty={self.unlanded_dirty} "
            f"unlanded_unpushed={self.unlanded_unpushed} "
            f"unverifiable={self.unverifiable}"
        )
        return (line1, line2, line3)


@dataclass(frozen=True)
class PoolClassificationReport:
    t_quiet: int
    t_dead: int
    t_rewake: int
    visibility_complete: bool
    visibility_notes: tuple[str, ...]
    slots: tuple[PoolSlotReport, ...]
    heartbeat: PoolHeartbeatSummary
    pool_roots: tuple[str, ...] = ()


@dataclass(frozen=True)
class RepointCopyRequest:
    home: Path
    task_id: str
    mode: Literal["reassociate", "rerecord-slot"]
    worktree: Path | None = None
    also: tuple[tuple[str, Path], ...] = ()
    manifest_sha: str | None = None
    note: str | None = None
    check_only: bool = False
    project_lock_held: bool = False
    state_dir: Path | None = None
    data_dir: Path | None = None
    skip_reassociate_archive: bool = False


@dataclass(frozen=True)
class RepointCopyResult:
    mode: str
    task_id: str
    worktree: str | None
    branch: str | None
    slot_action: str | None
    released_slots: tuple[str, ...] = ()
    lines: tuple[str, ...] = ()


@dataclass(frozen=True)
class ReleaseTaskRequest:
    home: Path
    task_id: str | None = None
    stage: Literal["prepare", "mark-closing", "reap", "finalize", "all"] = "all"
    copy: Path | None = None
    record_id: str | None = None
    plan_file: Path | None = None
    force: bool = False
    drop_file: Path | None = None
    bundle_file: Path | None = None
    idle_reap_admission: bool = False
    actor: str = "main"
    project_lock_held: bool = False
    state_dir: Path | None = None
    data_dir: Path | None = None
    config_dir: Path | None = None
    task_tmp: Path | None = None
    run_dir: Path | None = None
    skip_skipped_copies: bool = False


@dataclass(frozen=True)
class ReleaseTaskResult:
    stage: str
    task_id: str
    route: str
    plan_file: Path | None
    returned_slot: str | None
    lost_slot: bool = False
    landed_method: str | None = None
    held_copies: tuple[str, ...] = ()
    held_copy_details: tuple[tuple[str, str, str], ...] = ()
    retained_copies: tuple[str, ...] = ()
    retained_receipts: tuple[tuple[str, str, str | None], ...] = ()
    reaped_pids: tuple[int, ...] = ()
    messages: tuple[str, ...] = ()
    bundle_stored: str | None = None
    bundle_source: str | None = None
    bundle_sha256: str | None = None
    bundle_tips: tuple[str, ...] = ()
    recorded_pr_only: bool = False
    head_sha: str = ""
    other_owner: str | None = None
    other_owner_home: str | None = None
    prior_copies_left: tuple[str, ...] = ()
    enclosing_slot: str | None = None
    peer_ids: tuple[str, ...] = ()
    slot_custody: str | None = None
    lease_holder: str | None = None
    held_slot: str | None = None
    held_notices: tuple[str, ...] = ()
    reaped_done: bool = False
    needs_reassigned_reproof: bool = False


@dataclass(frozen=True)
class SweepNestedRequest:
    home: Path
    mode: Literal["report", "check", "apply"] = "report"
    driver_limit: int = 10
    pool_roots: tuple[Path, ...] = ()
    projects_dir: Path | None = None
    state_dir: Path | None = None
    data_dir: Path | None = None
    config_dir: Path | None = None


@dataclass(frozen=True)
class SweepNestedItem:
    copy: str
    clone: str
    status: str
    reason: str
    preserved_dir: str | None = None


@dataclass(frozen=True)
class SweepNestedResult:
    mode: str
    items: tuple[SweepNestedItem, ...]
    removed_count: int = 0
    retained_count: int = 0
    skipped_count: int = 0
    error_count: int = 0


@dataclass(frozen=True)
class ReturnOrphanSlotRequest:
    home: Path
    slot: Path
    approved_id: str
    project_lock_held: bool = False
    state_dir: Path | None = None
    data_dir: Path | None = None
    config_dir: Path | None = None


@dataclass(frozen=True)
class ReturnOrphanSlotResult:
    slot: Path
    slot_name: str
    returned: bool
    detail: str


class ForgePort(Protocol):
    def read_pr(self, project: Path, target: str | None, branch: str | None) -> PrRecord | None: ...


class RuntimeObserverPort(Protocol):
    def endpoint_anchor(self, backend: str, target: str) -> EndpointAnchor: ...

    def is_endpoint_stopped(
        self, backend: str, target: str, worktree: Path | None = None, *, home: Path | None = None
    ) -> tuple[bool, str]: ...

    def rerecord_authorized(self, state_dir: Path) -> tuple[bool, str, str]: ...

    def process_snapshot(self, roots: Sequence[Path], include_open_files: bool = False) -> Sequence[ProcessEntry]: ...

    def task_liveness(
        self, home: Path, task_id: str, *, state_dir: Path, data_dir: Path, config_dir: Path
    ) -> TaskRuntimeFacts: ...

    def launch_agents_in_roots(self, roots: Sequence[Path]) -> Sequence[LaunchAgentHit]: ...

    def conclude_parked_pipeline(
        self, copy: Path, task_id: str, force: bool, *, data_dir: Path | None = None
    ) -> None: ...


class ProjectGovernancePort(Protocol):
    def is_governed(self, project: Path, copy: Path) -> bool: ...

    def provision_slot(self, spec: ProvisionSlotSpec) -> ProvisionAttestation: ...

    def retire_slot_manifest(
        self,
        project: Path,
        slot: Path,
        owner_id: str,
        branch: str,
        proof: LandedVerdict | None,
        keep_reason: str | None,
        state_dir: Path | None = None,
    ) -> None: ...

    def plan_closeout(self, clone: Path, copy: Path, timeout_secs: int) -> CloseoutPlan: ...

    def execute_closeout(self, clone: Path, copy: Path) -> CloseoutOutcome: ...


# ---------------------------------------------------------------------------
# Internal telemetry & low-level filesystem / Git helpers
# ---------------------------------------------------------------------------

SHA_RE = re.compile(r"^[0-9a-fA-F]{40}(?:[0-9a-fA-F]{24})?\Z")
SHA40_64_LOWER_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?\Z")
SHA256_RE = re.compile(r"^[0-9a-f]{64}\Z")
TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\Z")
RFC3339_RE = re.compile(
    r"([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|[+-]([0-9]{2}):([0-9]{2}))\Z"
)

RECOVERED_HOLDER = "recovered: state file was corrupt or truncated; verify before reuse"
GRAFT_IGNORE_CONTENT = (
    "# graft's cards are gitignored but should stay greppable: ripgrep reads\n"
    "# .ignore before .gitignore, so this re-admits the tree to search only.\n"
    "!graft/\n"
    "graft/.cache/\n"
    "graft/.graph/\n"
)
REGENERABLE_DIR_NAMES = frozenset(
    {
        "node_modules",
        ".venv",
        "venv",
        "__pycache__",
        ".pytest_cache",
        ".mypy_cache",
        ".ruff_cache",
        ".next",
        ".turbo",
        ".cache",
    }
)
SCRATCH_NAMES = frozenset(
    {
        ".venv",
        "venv",
        "node_modules",
        "__pycache__",
        ".pytest_cache",
        ".ruff_cache",
        ".mypy_cache",
        ".next",
        ".DS_Store",
        ".fm-grok-turnend",
        ".fm-kimi-turnend",
        ".import_linter_cache",
        "graphify-out",
    }
)
SYSTEM_INDEXER_COMMS = frozenset({"mds", "mds_stores", "mdworker", "mdworker_shared", "Spotlight"})


def _fm_guard_event_bin() -> Path:
    return BIN_DIR / "fm-guard-event.sh"


def fm_guard_event(
    guard_id: str,
    decision: str,
    *,
    rule: str | None = None,
    task: str | None = None,
    source_ok: bool = True,
    head: str = "",
    base: str = "",
    override: bool = False,
    cleared_by: str | None = None,
    actor: str | None = None,
    home: Path | None = None,
    state_dir: Path | None = None,
) -> None:
    """Best-effort emission to bin/fm-guard-event.sh; never alters custody policy."""
    writer = _fm_guard_event_bin()
    if not writer.is_file():
        return
    cmd = [
        str(writer),
        guard_id,
        decision,
        "--rule",
        rule or guard_id,
        "--source-ok",
        "true" if source_ok else "false",
    ]
    if task:
        cmd.extend(["--task", task])
    if head:
        cmd.extend(["--head", head])
    if base:
        cmd.extend(["--base", base])
    if override:
        cmd.append("--override")
    if cleared_by:
        cmd.extend(["--cleared-by", cleared_by])
    if actor:
        cmd.extend(["--actor", actor])
    env = os.environ.copy()
    if home is not None:
        env["FM_HOME"] = str(home)
    if state_dir is not None:
        env.setdefault("FM_GUARD_EVENT_LOG", str(state_dir / "guard-events.jsonl"))
    try:
        subprocess.run(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        pass


def _clean_git_env(extra: dict[str, str] | None = None, *, optional_locks: bool = True) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX")
    }
    env["GIT_TERMINAL_PROMPT"] = "0"
    if optional_locks:
        env["GIT_OPTIONAL_LOCKS"] = "0"
    if extra:
        env.update(extra)
    return env


def _git(
    repo: Path | str,
    *args: str,
    optional_locks: bool = True,
    text: bool = True,
    timeout: float | None = None,
) -> subprocess.CompletedProcess[Any]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=_clean_git_env(optional_locks=optional_locks),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=text,
        timeout=timeout,
        check=False,
    )


def _locked_allocation_timeout() -> float:
    # measured: value=120.0 date=2026-12-02 host=Mac-Studio.local margin=164 (three local treehouse get --no-fetch --lease runs, slowest 0.730s; 120s bounds git worktree reset/lock stalls)
    default_timeout = 120.0
    try:
        parsed_to = float(os.environ.get("FM_TREEHOUSE_GET_TIMEOUT", ""))
    except ValueError:
        return default_timeout
    return parsed_to if parsed_to > 0 else default_timeout


def _run_group_bounded(args: Sequence[str], *, cwd: str, env: dict[str, str], timeout: float) -> subprocess.CompletedProcess[str]:
    proc = subprocess.Popen(
        args,
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
    except BaseException:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        for stream in (proc.stdout, proc.stderr):
            if stream is not None:
                stream.close()
        raise
    return subprocess.CompletedProcess(args, proc.returncode, out, err)


def canonical_dir(path: Path | str) -> Path | None:
    """Resolve an existing directory path without creating or traversing broken targets."""
    if not path:
        return None
    p = Path(path)
    try:
        if not p.is_dir():
            return None
        return Path(os.path.realpath(p))
    except OSError:
        return None


def normalize_nonexistent_path(path: Path | str) -> str:
    """Canonical textual path matching resolved existing parents."""
    s = str(path)
    if not s:
        return ""
    try:
        p = Path(s)
        parts: list[str] = []
        cur = p
        while not os.path.lexists(cur):
            parent = cur.parent
            if parent == cur:
                break
            parts.append(cur.name)
            cur = parent
        if os.path.lexists(cur):
            base = os.path.realpath(cur)
            if parts:
                return os.path.join(base, *reversed(parts))
            return base
        return os.path.normpath(s)
    except OSError:
        return os.path.normpath(s)


def same_path(a: Path | str, b: Path | str) -> bool:
    """Compare two paths by real path and device/inode equality."""
    try:
        if str(a) == str(b):
            return True
        if os.path.exists(a) and os.path.exists(b):
            return os.path.samefile(a, b)
        return os.path.realpath(a) == os.path.realpath(b)
    except OSError:
        return False


def paths_overlap(a: Path | str, b: Path | str) -> bool:
    """True when a and b name the same directory or one contains the other."""
    ra = str(canonical_dir(a) or normalize_nonexistent_path(a))
    rb = str(canonical_dir(b) or normalize_nonexistent_path(b))
    if not ra or not rb:
        return False
    try:
        common = os.path.commonpath([ra, rb])
        return common == ra or common == rb
    except ValueError:
        return False


def is_strict_subpath(child: Path | str, parent: Path | str) -> bool:
    rc = str(canonical_dir(child) or normalize_nonexistent_path(child))
    rp = str(canonical_dir(parent) or normalize_nonexistent_path(parent))
    if not rc or not rp or rc == rp:
        return False
    try:
        return os.path.commonpath([rc, rp]) == rp
    except ValueError:
        return False


def is_at_or_under(path: Path | str, root: Path | str) -> bool:
    """True when path equals root or lies strictly beneath root (never when path is a strict ancestor)."""
    rp = str(canonical_dir(path) or normalize_nonexistent_path(path))
    rr = str(canonical_dir(root) or normalize_nonexistent_path(root))
    if not rp or not rr:
        return False
    try:
        return os.path.commonpath([rp, rr]) == rr
    except ValueError:
        return False


def _read_regular_bytes(path: Path, max_bytes: int | None = None) -> bytes:
    """Open regular non-symlink file with O_NOFOLLOW | O_NONBLOCK."""
    if not os.path.lexists(path):
        raise FileNotFoundError(str(path))
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise OSError(f"{path} is not a regular file (symlink, directory, or special file)")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(path, flags)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            raise OSError(f"{path} is not a regular file")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            if max_bytes is not None:
                data = stream.read(max_bytes + 1)
                if len(data) > max_bytes:
                    raise OSError(f"{path} exceeds {max_bytes} byte limit")
                return data
            return stream.read()
    finally:
        if fd >= 0:
            os.close(fd)


def _atomic_write_text(path: Path, content: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, path)
    except Exception:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


def _read_meta(meta_path: Path) -> dict[str, str]:
    """Read key=value lines from a regular non-symlink meta file (last value wins like fm_meta_get)."""
    raw = _read_regular_bytes(meta_path).decode("utf-8", errors="replace")
    result: dict[str, str] = {}
    for line in raw.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            result[k] = v
    return result


def _read_meta_list(meta_path: Path, key: str) -> list[str]:
    raw = _read_regular_bytes(meta_path).decode("utf-8", errors="replace")
    prefix = f"{key}="
    return [line[len(prefix) :] for line in raw.splitlines() if line.startswith(prefix) and line[len(prefix) :]]


def _resolve_dirs(
    home: Path,
    state_dir: Path | None = None,
    data_dir: Path | None = None,
    config_dir: Path | None = None,
) -> tuple[Path, Path, Path, Path]:
    eff_home = Path(home)
    eff_state = Path(state_dir or os.environ.get("FM_STATE_OVERRIDE") or (eff_home / "state"))
    eff_data = Path(data_dir or os.environ.get("FM_DATA_OVERRIDE") or (eff_home / "data"))
    eff_config = Path(config_dir or os.environ.get("FM_CONFIG_OVERRIDE") or (eff_home / "config"))
    return eff_home, eff_state, eff_data, eff_config


# ---------------------------------------------------------------------------
# Git predicates: default branch, isolated worktree, same repo, cleanliness
# ---------------------------------------------------------------------------


def default_branch(repo: Path) -> str:
    """Resolve the repository's default branch name without guessing across unrelated refs."""
    p = _git(repo, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD")
    if p.returncode == 0 and p.stdout.strip().startswith("origin/"):
        return p.stdout.strip()[len("origin/") :]
    p2 = _git(repo, "config", "--get", "init.defaultBranch")
    cand = p2.stdout.strip() if p2.returncode == 0 else ""
    if cand:
        c = _git(repo, "rev-parse", "--verify", "--quiet", f"refs/heads/{cand}^{{commit}}")
        if c.returncode == 0:
            return cand
    for name in ("main", "master"):
        c = _git(repo, "rev-parse", "--verify", "--quiet", f"refs/heads/{name}^{{commit}}")
        if c.returncode == 0:
            return name
    return "main"


def same_repository(copy: Path, project: Path) -> bool:
    """True when copy and project share the exact Git common directory."""
    c1 = _git(copy, "rev-parse", "--path-format=absolute", "--git-common-dir")
    c2 = _git(project, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if c1.returncode != 0 or c2.returncode != 0:
        return False
    d1 = canonical_dir(c1.stdout.strip())
    d2 = canonical_dir(c2.stdout.strip())
    return d1 is not None and d2 is not None and same_path(d1, d2)


def isolated_check(copy: Path, project: Path, *, allow_primary_error: bool = False) -> tuple[bool, str]:
    """Verify copy is an isolated linked worktree root, distinct from project's primary checkout."""
    real_copy = canonical_dir(copy)
    if real_copy is None:
        return False, f"{copy} is not an existing readable directory"
    real_proj = canonical_dir(project)
    if real_proj is None and not allow_primary_error:
        return False, f"project directory {project} is not readable"

    top = _git(real_copy, "rev-parse", "--show-toplevel")
    if top.returncode != 0 or not top.stdout.strip():
        return False, f"{real_copy} is not inside a Git worktree"
    real_top = canonical_dir(top.stdout.strip())
    if real_top is None or not same_path(real_top, real_copy):
        return False, f"{real_copy} is not a worktree root (top level is {top.stdout.strip()})"

    gdir = _git(real_copy, "rev-parse", "--path-format=absolute", "--git-dir")
    cdir = _git(real_copy, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if gdir.returncode != 0 or cdir.returncode != 0:
        return False, f"cannot inspect git directories of {real_copy}"
    rg = canonical_dir(gdir.stdout.strip())
    rc = canonical_dir(cdir.stdout.strip())
    if rg is None or rc is None:
        return False, f"git directory missing for {real_copy}"
    if same_path(rg, rc):
        return False, f"{real_copy} uses the primary git directory ({rc}), not an isolated worktree"
    if real_proj is not None and same_path(real_copy, real_proj):
        return False, f"{real_copy} is the project's primary checkout {real_proj}"
    if not (real_copy / ".git").exists():
        return False, f"{real_copy} has no .git file"
    return True, "isolated linked worktree root"


def is_pool_slot(project: Path, worktree: Path) -> bool:
    """True when worktree has <pool>/<slot>/<repo> layout beside a regular treehouse-state.json."""
    slot = canonical_dir(worktree)
    proj = canonical_dir(project)
    if proj is None:
        return False
    if slot is not None:
        pool = slot.parent.parent
        state_file = pool / "treehouse-state.json"
        if not state_file.is_file() or state_file.is_symlink():
            return False
        return same_repository(slot, proj)
    norm_s = normalize_nonexistent_path(worktree)
    if not norm_s:
        return False
    norm = Path(norm_s)
    state_file = norm.parent.parent / "treehouse-state.json"
    if not state_file.is_file() or state_file.is_symlink():
        return False
    try:
        st = parse_treehouse_state_strict(state_file, require_created_at=False)
    except ValueError:
        return False
    return bool(_match_slot_rows(st, norm))


def _enclosing_pool_slot(project: Path, worktree: Path) -> Path | None:
    """Return enclosing <pool>/<slot>/<repo> if worktree sits strictly inside one."""
    cur = (canonical_dir(worktree) or Path(normalize_nonexistent_path(worktree))).parent
    while cur != cur.parent:
        if is_pool_slot(project, cur):
            return cur
        cur = cur.parent
    return None


def _hidden_index_flags(copy: Path) -> list[str]:
    """Return index-flagged paths with hidden changes in copy, plus any index flag in nested submodules."""
    flagged = [os.fsdecode(p) for p in _flagged_changed_bytes(copy)]
    stack: list[tuple[Path, str]] = [(copy, "")]
    while stack:
        cur_repo, prefix = stack.pop()
        ls_st = _git_bytes(cur_repo, "ls-files", "--stage", "-z")
        if ls_st.returncode != 0:
            raise CustodyUnaskedError(f"cannot inspect submodule entries of {cur_repo}")
        for raw_ent in ls_st.stdout.split(b"\0"):
            if not raw_ent.startswith(b"160000 ") or b"\t" not in raw_ent:
                continue
            sub_rel = os.fsdecode(raw_ent.split(b"\t", 1)[1])
            sub_dir = cur_repo / sub_rel
            if not os.path.lexists(sub_dir / ".git"):
                continue
            full_prefix = f"{prefix}/{sub_rel}" if prefix else sub_rel
            sub_flags = _git(sub_dir, "ls-files", "-v", "-t", "-z")
            if sub_flags.returncode != 0:
                raise CustodyUnaskedError(f"cannot inspect index flags of submodule {sub_dir}")
            for ent in sub_flags.stdout.split("\0"):
                if not ent or len(ent) < 2:
                    continue
                if ent[0] != "H":
                    p_txt = ent[2:] if ent[1] == " " else ent
                    flagged.append(f"{full_prefix}/{p_txt}")
            stack.append((sub_dir, full_prefix))
    return flagged


def _submodule_status_lines(copy: Path) -> list[str]:
    p = _git(copy, "submodule", "status", "--recursive")
    if p.returncode != 0:
        # Repositories without .gitmodules return 0 with empty stdout; nonzero fails closed.
        raise CustodyUnaskedError(f"cannot inspect submodule status of {copy}")
    bad: list[str] = []
    for line in p.stdout.splitlines():
        if not line:
            continue
        # '-' marks an uninitialized submodule (standard in fresh worktree checkouts; holds no worktree/commit delta);
        # '+' (pinned commit mismatch) and 'U' (merge conflict) indicate modified/unmerged submodule state.
        if line[0] in ("+", "U"):
            bad.append(line.strip())
    return bad


def _is_inside_rel(path_rel: str, parent_rels: Sequence[str]) -> bool:
    clean = path_rel.rstrip("/")
    for pr in parent_rels:
        p = pr.rstrip("/")
        if clean == p or clean.startswith(p + "/"):
            return True
    return False


def _worktree_dirty_entries(
    copy: Path,
    exempt_abs_paths: Sequence[Path | str] = (),
    *,
    allow_claude_untracked: bool = True,
    check_index_flags: bool = False,
) -> tuple[bool, list[str], str | None]:
    """Return (clean, dirty_descriptions, error_note). Exempts registered child copies and known markers."""
    real_copy = canonical_dir(copy)
    if real_copy is None:
        return False, [], f"{copy} is not a readable directory"

    exempt_rels: list[str] = []
    for ep in exempt_abs_paths:
        rep = canonical_dir(ep) or Path(normalize_nonexistent_path(ep))
        try:
            rel = os.path.relpath(str(rep), str(real_copy))
        except ValueError:
            continue
        if rel not in (".", "") and not rel.startswith(".."):
            exempt_rels.append(rel.replace(os.sep, "/"))

    if check_index_flags:
        try:
            flagged = _hidden_index_flags(real_copy)
        except CustodyUnaskedError as exc:
            return False, [], str(exc)
        if flagged:
            return False, [f"index-flag:{p}" for p in flagged[:10]], None

    try:
        subs = _submodule_status_lines(real_copy)
    except CustodyUnaskedError as exc:
        return False, [], str(exc)
    if subs:
        return False, subs[:10], None

    st = _git(real_copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none")
    if st.returncode != 0:
        return False, [], f"git status failed in {real_copy}"

    dirty: list[str] = []
    tokens = st.stdout.split("\0")
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        if len(entry) < 4:
            dirty.append(entry)
            continue
        xy = entry[:2]
        path = entry[3:].replace(os.sep, "/")
        if xy[0] in ("R", "C") and i < len(tokens):
            i += 1
        if _is_inside_rel(path, exempt_rels):
            continue
        if xy == "??":
            if path in (".fm-grok-turnend", ".fm-kimi-turnend"):
                continue
            if allow_claude_untracked and (path == ".claude" or path.startswith(".claude/")):
                continue
        dirty.append(f"{xy} {path}")
    return len(dirty) == 0, dirty, None


# ---------------------------------------------------------------------------
# Strict treehouse-state.json parser & CLI runner
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class StrictStateRow:
    name: str
    path: str
    real_path: Path | None
    created_at: str | None
    leased: bool
    lease_id: str | None
    lease_holder: str | None
    destroying: bool
    owner_pid: int | None
    owner_started_at: int | None
    raw: dict[str, Any]


@dataclass(frozen=True)
class StrictPoolState:
    state_file: Path
    raw_bytes_sha256: str
    version: int | None
    rows: tuple[StrictStateRow, ...]


class _JsonFraction:
    """Preserves exact float lexemes so int_within rejects 1.0 and 1e3 cleanly."""

    def __init__(self, text: str) -> None:
        self.text = text


def _is_rfc3339(val: Any) -> bool:
    if type(val) is not str:
        return False
    m = RFC3339_RE.fullmatch(val)
    if not m:
        return False
    try:
        datetime.datetime(*(int(g) for g in m.groups()[:6]))
    except ValueError:
        return False
    return m.group(8) == "Z" or (int(m.group(9)) <= 23 and int(m.group(10)) <= 59)


def parse_treehouse_state_strict(state_file: Path, *, require_created_at: bool = False) -> StrictPoolState:
    """Strictly parse pool/treehouse-state.json with O_NOFOLLOW and full schema proof."""
    try:
        raw = _read_regular_bytes(state_file)
    except OSError as exc:
        raise ValueError(f"cannot read Treehouse state {state_file}: {exc}") from exc
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError(f"Treehouse state {state_file} is not UTF-8 text") from exc
    if text.startswith("\ufeff"):
        raise ValueError(f"Treehouse state {state_file} starts with a BOM")

    def no_dupe_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        seen: dict[str, Any] = {}
        for k, v in pairs:
            if k in seen:
                raise ValueError(f"duplicate key {k!r} in JSON object")
            seen[k] = v
        return seen

    def no_const(tok: str) -> Any:
        raise ValueError(f"{tok!r} is not a valid JSON value")

    try:
        doc = json.loads(
            text,
            object_pairs_hook=no_dupe_keys,
            parse_float=_JsonFraction,
            parse_int=int,
            parse_constant=no_const,
        )
    except ValueError as exc:
        raise ValueError(f"Treehouse state {state_file} is not valid single-document JSON ({exc})") from exc

    # Reject lone UTF-16 surrogates anywhere in the JSON tree.
    stack: list[Any] = [doc]
    while stack:
        item = stack.pop()
        if type(item) is dict:
            stack.extend(item.keys())
            stack.extend(item.values())
        elif type(item) is list:
            stack.extend(item)
        elif type(item) is str:
            try:
                item.encode("utf-8")
            except UnicodeEncodeError as exc:
                raise ValueError("Treehouse state holds a lone UTF-16 surrogate") from exc

    if type(doc) is not dict:
        raise ValueError("Treehouse state top-level JSON value must be an object")

    top_known = ("version", "worktrees")
    for k in doc:
        if any(ord(c) > 127 for c in k):
            raise ValueError(f"non-ASCII key {k!r} at document root")
        if k.lower() in top_known and k != k.lower():
            raise ValueError(f"mixed-case key {k!r} at document root")

    ver = doc.get("version")
    if "version" in doc:
        if type(ver) is not int or not (0 <= ver <= 4):
            raise ValueError(f"unsupported Treehouse state version {ver!r}")

    rows_raw = doc.get("worktrees")
    if type(rows_raw) is not list:
        raise ValueError("Treehouse state has no 'worktrees' array")

    row_validators: dict[str, Callable[[Any], bool]] = {
        "name": lambda v: type(v) is str,
        "path": lambda v: type(v) is str and v != "",
        "created_at": _is_rfc3339,
        "leased": lambda v: type(v) is bool,
        "destroying": lambda v: type(v) is bool,
        "seed_inventory_known": lambda v: type(v) is bool,
        "lease_id": lambda v: type(v) is str,
        "lease_holder": lambda v: type(v) is str,
        "seed_inventory_digest": lambda v: type(v) is str,
        "seed_auth_identity": lambda v: type(v) is str,
        "seed_backend": lambda v: type(v) is str,
        "base_branch": lambda v: type(v) is str,
        "leased_at": _is_rfc3339,
        "owner_pid": lambda v: type(v) is int and -(1 << 31) <= v < (1 << 31),
        "owner_started_at": lambda v: type(v) is int and -(1 << 63) <= v < (1 << 63),
        "seeded_paths": lambda v: type(v) is list and all(type(x) is str for x in v),
    }
    required = ("name", "path", "created_at") if require_created_at else ("name", "path")

    parsed_rows: list[StrictStateRow] = []
    for idx, row in enumerate(rows_raw):
        if type(row) is not dict:
            raise ValueError(f"row {idx} is not an object")
        for k in row:
            if any(ord(c) > 127 for c in k):
                raise ValueError(f"row {idx} has non-ASCII key {k!r}")
            if k.lower() in row_validators and k != k.lower():
                raise ValueError(f"row {idx} has mixed-case key {k!r}")
        for req in required:
            if req not in row:
                raise ValueError(f"row {idx} missing required {req!r}")
        for k, ok_fn in row_validators.items():
            if k in row and not ok_fn(row[k]):
                raise ValueError(f"row {idx} field {k!r} has invalid type or format")

        rpath = row["path"]
        rname = str(row.get("name") or "")
        if any(ch in rpath for ch in ("\\", "\t", "\n", "\r")):
            disp = rpath.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")
            raise ValueError(
                f"Treehouse state {state_file} contains an escaped entry path for entry '{rname}': '{disp}' (TSV-escaped), which cannot be compared safely"
            )
        if not rpath.startswith("/"):
            raise ValueError(
                f"Treehouse state {state_file} contains a relative entry path for entry '{rname}': '{rpath}'"
            )

        parsed_rows.append(
            StrictStateRow(
                name=row["name"],
                path=rpath,
                real_path=canonical_dir(rpath),
                created_at=row.get("created_at"),
                leased=bool(row.get("leased", False)),
                lease_id=row.get("lease_id"),
                lease_holder=row.get("lease_holder"),
                destroying=bool(row.get("destroying", False)),
                owner_pid=row.get("owner_pid"),
                owner_started_at=row.get("owner_started_at"),
                raw=row,
            )
        )

    return StrictPoolState(
        state_file=state_file,
        raw_bytes_sha256=hashlib.sha256(raw).hexdigest(),
        version=ver,
        rows=tuple(parsed_rows),
    )


def _match_slot_rows(state: StrictPoolState, slot: Path) -> list[StrictStateRow]:
    real_slot = canonical_dir(slot) or Path(normalize_nonexistent_path(slot))
    matches: list[StrictStateRow] = []
    for r in state.rows:
        if r.real_path is not None and same_path(r.real_path, real_slot):
            matches.append(r)
        elif normalize_nonexistent_path(r.path) == str(real_slot):
            matches.append(r)
    return matches


def _sole_slot_row(state: StrictPoolState, slot: Path) -> StrictStateRow:
    """Return the one state row that is this slot; ValueError when it is absent, aliased, name-shared, or destroying."""
    rows = _match_slot_rows(state, slot)
    if not rows:
        raise ValueError(f"pool slot {slot} has no entry in Treehouse state {state.state_file}")
    row = rows[0]
    if len(rows) > 1 or sum(1 for r in state.rows if r.name == row.name) > 1:
        raise ValueError(f"pool slot {slot} has conflicting entries in Treehouse state {state.state_file}")
    if row.destroying:
        raise ValueError(f"pool slot {slot} is being destroyed according to Treehouse state {state.state_file}")
    return row


def _classify_slot_rows(
    state: StrictPoolState,
    slot: Path,
    known_homes: Sequence[Path] = (),
) -> tuple[str, list[StrictStateRow], str, str | None, str | None]:
    """Classify a pool slot's rows in Treehouse state matching legacy conflict/recovered rules.

    Returns `(slot_state, matched_rows, slot_name, lease_holder, lease_id)`.
    """
    rows = _match_slot_rows(state, slot)
    if not rows:
        return "unrecorded", [], "", None, None
    canon_slot = canonical_dir(slot) or Path(normalize_nonexistent_path(slot))
    is_home = any(same_path(h, canon_slot) for h in known_homes)
    unleased_rows = [r for r in rows if not r.leased]
    has_recovered = any(r.leased and r.lease_holder == RECOVERED_HOLDER and not is_home for r in rows)
    matched_names = {r.name for r in rows}
    same_name_count = sum(1 for r in state.rows if r.name in matched_names)
    slot_name = rows[-1].name

    if unleased_rows:
        slot_name = unleased_rows[0].name
        if len(rows) > 1 or same_name_count > 1:
            return "conflicting", rows, slot_name, None, None
        return "unleased", rows, slot_name, None, None
    if has_recovered:
        rec_row = next(r for r in rows if r.leased and r.lease_holder == RECOVERED_HOLDER)
        return "recovered", rows, rec_row.name, RECOVERED_HOLDER, rec_row.lease_id
    r_leased = next(r for r in rows if r.leased)
    return "held", rows, r_leased.name, r_leased.lease_holder, r_leased.lease_id


def _pool_slot_currency(
    th: _TreehouseRunner | _CachedTreehouse,
    project: Path,
    slot: Path,
    recorded_name: str = "",
) -> tuple[Literal["current", "superseded", "unknown"], str]:
    """Place slot in the project's current Treehouse pool directory (or cached `treehouse status`)."""
    canon_slot = canonical_dir(slot) or Path(normalize_nonexistent_path(slot))
    pdir = th.pool_dir(project)
    if pdir is not None:
        canon_pool = canonical_dir(pdir) or pdir
        if is_at_or_under(canon_slot, canon_pool):
            return "current", recorded_name or canon_slot.parent.name
        return "superseded", ""
    st_kind, st_rows = th.pool_status_rows(project)
    if st_kind == "ok":
        for r in st_rows:
            rp = r.get("path")
            if rp and same_path(canonical_dir(rp) or rp, canon_slot):
                nm = str(r.get("name") or recorded_name or canon_slot.parent.name)
                return "current", nm
        return "superseded", ""
    return "unknown", ""


def _check_pool_state_rows_unique(state: StrictPoolState) -> None:
    """Reject duplicate slot names or duplicate/aliased physical paths across the whole state file."""
    seen_names: set[str] = set()
    seen_paths: set[str] = set()
    for row in state.rows:
        if row.name in seen_names:
            raise ValueError(f"conflicting duplicate slot name {row.name!r} in Treehouse state {state.state_file}")
        seen_names.add(row.name)
        canon = str(row.real_path) if row.real_path is not None else normalize_nonexistent_path(row.path)
        if canon in seen_paths:
            raise ValueError(f"conflicting duplicate or aliased path {canon!r} in Treehouse state {state.state_file}")
        seen_paths.add(canon)


def _state_file_presence(state_file: Path) -> Literal["present", "absent", "unreadable"]:
    try:
        os.lstat(state_file)
        return "present"
    except FileNotFoundError:
        return "absent"
    except OSError:
        return "unreadable"


def _validate_pool_state_consistent(
    state_file: Path,
    *,
    require_created_at: bool = True,
) -> StrictPoolState:
    """Strictly validate an entire treehouse-state.json across two independent O_NOFOLLOW reads."""
    s1 = parse_treehouse_state_strict(state_file, require_created_at=require_created_at)
    _check_pool_state_rows_unique(s1)
    s2 = parse_treehouse_state_strict(state_file, require_created_at=require_created_at)
    _check_pool_state_rows_unique(s2)
    return s2


def _linked_worktree_paths(project: Path) -> list[Path]:
    """Return canonical paths of linked git worktrees of project (excluding the primary checkout)."""
    proj_real = canonical_dir(project) or project
    res = _git(project, "worktree", "list", "--porcelain")
    if res.returncode != 0:
        return []
    out: list[Path] = []
    for ln in res.stdout.splitlines():
        if not ln.startswith("worktree "):
            continue
        raw = ln[len("worktree ") :].strip()
        if not raw:
            continue
        wt = canonical_dir(raw) or Path(raw)
        if not same_path(wt, proj_real):
            out.append(wt)
    return out


def _preflight_pool_state_before_get(project: Path, ports: CustodyPorts) -> None:
    """Strictly verify existing pool state before `treehouse get --lease` can touch or rebuild it."""
    pdir = ports.treehouse.pool_dir(project)
    linked_wts = _linked_worktree_paths(project)
    if pdir is not None:
        sf = pdir / "treehouse-state.json"
        pres = _state_file_presence(sf)
        if pres == "unreadable":
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "corrupt-treehouse-state",
                f"Treehouse pool state {sf} does not show copy consistently before allocation: state path cannot be inspected",
                remedy="Repair permissions or treehouse-state.json before retrying allocation.",
            )
        if pres == "present":
            try:
                _validate_pool_state_consistent(sf, require_created_at=True)
            except ValueError as exc:
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "corrupt-treehouse-state",
                    f"Treehouse pool state {sf} does not show copy consistently before allocation: {exc}",
                    remedy="Repair treehouse-state.json before retrying allocation.",
                ) from exc
        elif any(is_at_or_under(wt, pdir) for wt in linked_wts):
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "missing-pool-state",
                f"Treehouse pool state {sf} does not show copy: state file is missing for populated pool {pdir}",
                remedy="Inspect and repair treehouse-state.json before retrying allocation.",
            )
        return

    # pool_dir() returned None (brand-new pool directory or failed/empty/relative `treehouse pool-dir`).
    checked_states: set[Path] = set()
    valid_pool_seen = False
    for wt in linked_wts:
        wt_sf = wt.parent.parent / "treehouse-state.json"
        if wt_sf in checked_states:
            continue
        pres = _state_file_presence(wt_sf)
        if pres == "unreadable":
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "corrupt-treehouse-state",
                f"Treehouse pool state {wt_sf} does not show copy consistently before allocation: state path cannot be inspected",
                remedy="Repair permissions or treehouse-state.json before retrying allocation.",
            )
        if pres == "present":
            checked_states.add(wt_sf)
            try:
                _validate_pool_state_consistent(wt_sf, require_created_at=True)
            except ValueError as exc:
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "corrupt-treehouse-state",
                    f"Treehouse pool state {wt_sf} does not show copy consistently before allocation: {exc}",
                    remedy="Repair treehouse-state.json before retrying allocation.",
                ) from exc
            valid_pool_seen = True

    if not valid_pool_seen:
        th_root_env = os.environ.get("TREEHOUSE_ROOT")
        th_root = canonical_dir(th_root_env) if th_root_env else None
        for wt in linked_wts:
            pool_parent = wt.parent.parent.parent
            is_pool_layout = pool_parent.name == ".treehouse" or (
                th_root is not None and (same_path(pool_parent, th_root) or same_path(pool_parent, th_root / ".treehouse"))
            )
            if is_pool_layout:
                wt_sf = wt.parent.parent / "treehouse-state.json"
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "missing-pool-state",
                    f"Treehouse pool state {wt_sf} does not show copy: state file is missing while pool worktree {wt} exists and treehouse pool-dir did not name this project's pool directory",
                    remedy="Inspect and repair treehouse-state.json before retrying allocation.",
                )


def _double_read_strict_state(
    state_file: Path,
    slot: Path,
    *,
    require_created_at: bool = False,
) -> tuple[StrictPoolState, list[StrictStateRow]]:
    """Prove pool/treehouse-state.json identically across two independent O_NOFOLLOW reads."""
    s1 = parse_treehouse_state_strict(state_file, require_created_at=require_created_at)
    s2 = parse_treehouse_state_strict(state_file, require_created_at=require_created_at)
    m1 = _match_slot_rows(s1, slot)
    m2 = _match_slot_rows(s2, slot)
    if len(m1) != len(m2):
        raise ValueError("slot row count changed between double-read snapshots")
    for r1, r2 in zip(m1, m2):
        if (r1.name, r1.path, r1.leased, r1.lease_id, r1.lease_holder) != (
            r2.name,
            r2.path,
            r2.leased,
            r2.lease_id,
            r2.lease_holder,
        ):
            raise ValueError(f"slot row {r1.name!r} mutated during double-read check")
    return s2, m2


class _TreehouseRunner:
    """Thin local-substitutable seam over treehouse CLI calls."""

    def _base_cmd(self, extra_root: Path | None = None) -> list[str]:
        cmd = [os.environ.get("FM_TREEHOUSE_BIN", "treehouse")]
        root = extra_root or os.environ.get("TREEHOUSE_ROOT")
        if root:
            cmd.extend(["--root", str(root)])
        return cmd

    def pool_dir(self, project: Path) -> Path | None:
        cmd = [*self._base_cmd(), "pool-dir"]
        res = subprocess.run(
            cmd,
            cwd=str(project),
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            return None
        lines = [ln for ln in res.stdout.splitlines() if ln]
        if len(lines) != 1 or not lines[0].startswith("/"):
            return None
        p = Path(lines[0])
        return p if p.is_dir() else None

    def get_lease(
        self,
        project: Path,
        *,
        lease_holder: str,
        base_branch: str | None = None,
        no_fetch: bool = False,
        timeout_secs: float | None = None,
    ) -> dict[str, Any]:
        cmd = [*self._base_cmd(), "get", "--lease", "--lease-holder", lease_holder, "--json"]
        if base_branch:
            cmd.extend(["--base", base_branch])
        if no_fetch:
            cmd.append("--no-fetch")
        eff_timeout = timeout_secs if timeout_secs is not None else _locked_allocation_timeout()
        try:
            res = subprocess.run(
                cmd,
                cwd=str(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
                timeout=eff_timeout,
            )
        except subprocess.TimeoutExpired as exc:
            raise CustodyUnaskedError(
                f"treehouse get --lease timed out after {eff_timeout:g}s"
            ) from exc
        if res.returncode != 0:
            raise CustodyUnaskedError(
                f"treehouse get --lease failed (exit {res.returncode}): {(res.stderr or res.stdout).strip()}"
            )
        try:
            data = json.loads(res.stdout)
        except ValueError:
            # Older builds printing only the path on stdout fail cleanly when JSON requested,
            # or fall back if bare path returned.
            out = res.stdout.strip()
            if out.startswith("/") and Path(out).is_dir():
                return {"path": out, "lease_holder": lease_holder, "lease_id": None}
            raise CustodyUnaskedError(f"unexpected treehouse get --lease output: {res.stdout.strip()!r}")
        if not isinstance(data, dict) or not data.get("path"):
            raise CustodyUnaskedError(f"treehouse get --lease --json lacked path: {data!r}")
        return data

    def lease_support(self, project: Path | None = None) -> tuple[bool, bool, str]:
        """Return `(supports_lease, supports_path, note)` for the installed `treehouse` CLI."""
        cwd_dir = str(project) if project and project.is_dir() else None
        help_res = subprocess.run(
            [*self._base_cmd(), "lease", "--help"],
            cwd=cwd_dir,
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        help_txt = help_res.stdout + "\n" + help_res.stderr
        if help_res.returncode != 0 or not re.search(r"(?:^|[^A-Za-z0-9_-])--lease-holder(?:[^A-Za-z0-9_-]|$)", help_txt):
            return False, False, (help_res.stderr or help_res.stdout).strip()
        supports_path = bool(re.search(r"(?:^|[^A-Za-z0-9_-])--path(?:[^A-Za-z0-9_-]|$)", help_txt))
        return True, supports_path, ""

    def lease_path(
        self,
        slot: Path,
        *,
        lease_holder: str,
        recover_from_holder: str | None = None,
        project: Path | None = None,
        slot_name: str | None = None,
        superseded: bool | None = None,
    ) -> dict[str, Any]:
        cwd_dir = str(project or slot.parent.parent)
        supports_lease, supports_path, note = self.lease_support(project or slot.parent.parent)
        if not supports_lease:
            raise CustodyUnaskedError(f"installed treehouse has no lease command to reserve it: {note}")
        if supports_path:
            cmd = [*self._base_cmd(), "lease", "--path", str(slot), "--lease-holder", lease_holder, "--json"]
            if recover_from_holder is not None:
                cmd.extend(["--recover", "--if-lease-holder", recover_from_holder])
        else:
            if recover_from_holder is not None:
                raise CustodyUnaskedError("needs treehouse v3.1.7-fm or later (treehouse lease --path --recover)")
            is_sup = superseded
            if is_sup is None and project is not None:
                canon_slot = canonical_dir(slot) or Path(normalize_nonexistent_path(slot))
                pdir = self.pool_dir(project)
                if pdir is not None:
                    is_sup = not is_at_or_under(canon_slot, canonical_dir(pdir) or pdir)
                else:
                    st_kind, st_rows = self.pool_status_rows(project)
                    if st_kind != "ok":
                        raise CustodyUnaskedError(
                            "pool slot cannot be placed in the project's current Treehouse pool because treehouse status cannot be read, so it is not leased by slot name"
                        )
                    is_sup = not any(
                        r.get("path") and same_path(canonical_dir(r["path"]) or r["path"], canon_slot)
                        for r in st_rows
                    )
            if is_sup:
                raise CustodyUnaskedError(
                    f"pool slot {slot} is not in the project's current Treehouse pool, so it is not leased by slot name, which would hold a different copy"
                )
            name_arg = slot_name or slot.parent.name
            cmd = [*self._base_cmd(), "lease", name_arg, "--lease-holder", lease_holder]
        res = subprocess.run(
            cmd,
            cwd=cwd_dir,
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise CustodyUnaskedError(
                f"treehouse lease {'--path ' if supports_path else ''}failed (exit {res.returncode}): {(res.stderr or res.stdout).strip()}"
            )
        try:
            return json.loads(res.stdout)
        except ValueError:
            return {"path": str(slot), "lease_holder": lease_holder}

    def return_slot(
        self,
        slot: Path,
        *,
        if_lease_holder: str | None = None,
        if_lease_id: str | None = None,
        if_head: str | None = None,
        if_reset_ref: str | None = None,
        force: bool = False,
        cwd: Path | None = None,
    ) -> subprocess.CompletedProcess[str]:
        cmd = [*self._base_cmd(), "return"]
        if force:
            cmd.append("--force")
        cmd.append(str(slot))
        if if_lease_holder:
            cmd.extend(["--if-lease-holder", if_lease_holder])
        if if_lease_id:
            cmd.extend(["--if-lease-id", if_lease_id])
        if if_head and if_reset_ref:
            cmd.extend(["--if-head", if_head, "--if-reset-ref", if_reset_ref])
        return subprocess.run(
            cmd,
            cwd=str(cwd) if cwd and cwd.is_dir() else None,
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )

    def pool_status_rows(self, project: Path) -> tuple[Literal["ok", "invalid", "unavailable"], list[dict[str, Any]]]:
        """Read `treehouse status` JSON when checking skipped copies outside project locks."""
        for sub in (["status", "--json"], ["status"]):
            cmd = [*self._base_cmd(), *sub]
            r = subprocess.run(
                cmd,
                cwd=str(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if r.returncode != 0:
                continue
            raw = r.stdout.strip()
            if not raw:
                return "unavailable", []
            if sub == ["status"] and not (raw.startswith("[") or raw.startswith("{")):
                return "unavailable", []
            try:
                data = json.loads(raw)
            except ValueError:
                return "invalid", []
            if not isinstance(data, list) or not all(isinstance(row, dict) for row in data):
                return "invalid", []
            return "ok", data
        return "unavailable", []


# ---------------------------------------------------------------------------
# Lease-holder naming & local Firstmate home visibility
# ---------------------------------------------------------------------------


def format_lease_holder(home: Path, task_id: str, *, kind: str = "crew", skipped: bool = False) -> str:
    canon = canonical_dir(home) or Path(normalize_nonexistent_path(home))
    if skipped:
        return f"firstmate-skipped:{canon}:{task_id}"
    if kind == "secondmate":
        return f"{canon}:secondmate:{task_id}"
    return f"{canon}:{task_id}"


def parse_lease_holder(
    holder: str | None,
    *,
    this_home: Path | None = None,
    known_homes: Sequence[Path] = (),
    this_state_dir: Path | None = None,
    known_state_dirs: Sequence[Path] = (),
) -> tuple[Ownership, str | None, str | None, bool]:
    """Decode `<canonical-home>:<task>`, `<canonical-home>:secondmate:<id>`, `firstmate-skipped:...`, and legacy holders.

    Returns (ownership, owner_home_str, task_id, is_skipped).
    """
    if not holder:
        return "none", None, None, False
    if holder == RECOVERED_HOLDER or holder.startswith("recovered:"):
        return "unverified", None, None, False

    is_skipped = False
    body = holder
    if body.startswith("firstmate-skipped:"):
        is_skipped = True
        body = body[len("firstmate-skipped:") :]

    canon_this = canonical_dir(this_home) if this_home else None
    canon_known = [canonical_dir(h) or Path(normalize_nonexistent_path(h)) for h in known_homes]

    # <canonical-home>:secondmate:<id> or <canonical-home>:<task-id>
    if ":secondmate:" in body:
        home_part, _, task_part = body.rpartition(":secondmate:")
        if home_part.startswith("/") and task_part:
            own_path = canonical_dir(home_part) or Path(normalize_nonexistent_path(home_part))
            if canon_this is not None and same_path(own_path, canon_this):
                return "this-home", str(own_path), task_part, is_skipped
            return "other-home", str(own_path), task_part, is_skipped

    if body.startswith("/") and ":" in body:
        home_part, _, task_part = body.rpartition(":")
        if home_part.startswith("/") and task_part:
            own_path = canonical_dir(home_part) or Path(normalize_nonexistent_path(home_part))
            if canon_this is not None and same_path(own_path, canon_this):
                return "this-home", str(own_path), task_part, is_skipped
            return "other-home", str(own_path), task_part, is_skipped

    # Legacy unprefixed holders like "<task-id>" or "fm-<task-id>" or "parked"
    task_candidate = body
    this_sdirs: list[Path] = []
    if this_state_dir is not None:
        this_sdirs.append(this_state_dir)
    if canon_this is not None:
        this_sdirs.append(canon_this / "state")
    for sdir in this_sdirs:
        meta = sdir / f"{task_candidate}.meta"
        if meta.is_file() and not meta.is_symlink():
            own_lbl = str(canon_this) if canon_this is not None else str(sdir.parent)
            return "this-home", own_lbl, task_candidate, is_skipped
    for sdir in known_state_dirs:
        meta = sdir / f"{task_candidate}.meta"
        if meta.is_file() and not meta.is_symlink():
            kh_est = sdir.parent
            if canon_this is not None and (same_path(kh_est, canon_this) or (this_state_dir is not None and same_path(sdir, this_state_dir))):
                return "this-home", str(canon_this), task_candidate, is_skipped
            return "other-home", str(kh_est), task_candidate, is_skipped
    for kh in canon_known:
        meta = kh / "state" / f"{task_candidate}.meta"
        if meta.is_file() and not meta.is_symlink():
            if canon_this is not None and same_path(kh, canon_this):
                return "this-home", str(kh), task_candidate, is_skipped
            return "other-home", str(kh), task_candidate, is_skipped

    return "unverified", None, task_candidate, is_skipped


def _read_legacy_slot_owner(slot: Path) -> tuple[str, str | None, str | None]:
    """Read-only migration fallback for legacy `<slot>/../.fm-slot-owner` markers."""
    marker = slot.parent / ".fm-slot-owner"
    if not os.path.lexists(marker):
        return "absent", None, None
    try:
        raw = _read_regular_bytes(marker, max_bytes=4096).decode("utf-8")
    except (OSError, UnicodeDecodeError):
        return "unreadable", None, None
    task = None
    home = None
    for line in raw.splitlines():
        if line.startswith("task="):
            task = line[5:]
        elif line.startswith("home="):
            home = line[5:]
    if not task:
        return "unreadable", None, None
    return "present", task, home


def _unlink_legacy_slot_owner(slot: Path, task_id: str | None = None, home: Path | None = None) -> None:
    """Clean up legacy `.fm-slot-owner` only on verified return of a slot."""
    marker = slot.parent / ".fm-slot-owner"
    if not os.path.lexists(marker):
        return
    status, owner_task, owner_home = _read_legacy_slot_owner(slot)
    if status == "unreadable":
        return
    if task_id and owner_task and owner_task != task_id:
        return
    if home and owner_home:
        ch = canonical_dir(home)
        oh = canonical_dir(owner_home)
        if ch and oh and not same_path(ch, oh):
            return
    with contextlib.suppress(OSError):
        os.unlink(marker)


@dataclass(frozen=True)
class LocalHomeInventory:
    homes: tuple[Path, ...]
    state_dirs: tuple[Path, ...]
    records: tuple[tuple[Path, str, Path, dict[str, str]], ...]  # (home, task_id, meta_path, fields)
    complete: bool
    notes: tuple[str, ...]


_SM_LOCAL_RE = re.compile(
    r"^- ([A-Za-z0-9._-]+) - .+ \(home:\s*([^;)]*);\s*scope:\s*.*;\s*projects:\s*[^;)]*;\s*added\s+[0-9]{4}-[0-9]{2}-[0-9]{2}\)\s*$"
)
_SM_REMOTE_RE = re.compile(
    r"^- ([A-Za-z0-9._-]+) - .+ \(host:\s*([^;)]*);\s*root:\s*([^;)]*);\s*home:\s*([^;)]*);\s*scope:\s*.*;\s*projects:\s*[^;)]*;\s*added\s+[0-9]{4}-[0-9]{2}-[0-9]{2}\)\s*$"
)


def _parse_secondmate_parent_record(marker: Path) -> tuple[str, str] | None:
    """Parse fm-secondmate-parent.v1 strictly per bin/fm-secondmate-parent-lib.sh; return (route, parent_home) or None."""
    if not os.path.lexists(marker) or marker.is_symlink() or not marker.is_file():
        return None
    try:
        raw = _read_regular_bytes(marker, max_bytes=4096)
    except OSError:
        return None
    if b"\x00" in raw:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None
    schema_cnt = route_cnt = phome_cnt = phost_cnt = 0
    schema = route = parent_home = ""
    for line in text.splitlines():
        if line.startswith("schema="):
            schema_cnt += 1
            schema = line[len("schema=") :]
        elif line.startswith("route="):
            route_cnt += 1
            route = line[len("route=") :]
        elif line.startswith("parent_home="):
            phome_cnt += 1
            parent_home = line[len("parent_home=") :]
        elif line.startswith("parent_host="):
            phost_cnt += 1
    if schema_cnt != 1 or route_cnt != 1 or schema != "fm-secondmate-parent.v1":
        return None
    if route == "local":
        if phome_cnt != 1 or phost_cnt != 0 or not parent_home.startswith("/"):
            return None
        return "local", parent_home
    if route == "remote":
        if phome_cnt != 0:
            return None
        return "remote", ""
    return None


def _resolve_root_home(home: Path) -> Path | None:
    cur = canonical_dir(home)
    if cur is None:
        return None
    seen: set[str] = set()
    depth = 0
    while True:
        s = str(cur)
        if s in seen:
            return None
        seen.add(s)
        marker = cur / ".fm-secondmate-parent"
        if not os.path.lexists(marker):
            return cur
        parsed = _parse_secondmate_parent_record(marker)
        if parsed is None:
            return None
        route, parent_raw = parsed
        if route == "remote":
            return cur
        nxt = canonical_dir(parent_raw)
        if nxt is None or str(nxt) in seen:
            return None
        depth += 1
        if depth > 64:
            return None
        cur = nxt


def scan_deadline() -> float:
    try:
        secs = int(os.environ.get("FM_TEARDOWN_SCAN_DEADLINE_SECS") or "")
    except ValueError:
        secs = 0
    if secs <= 0:
        secs = 600
    return time.monotonic() + secs


def enumerate_local_homes(
    home: Path, state_dir: Path | None = None, *, tolerant: bool = False, deadline: float = 0.0
) -> LocalHomeInventory:
    """Enumerate all local Firstmate homes and readable `.meta` records."""
    notes: list[str] = []
    complete = True
    homes: list[Path] = []
    state_dirs: list[Path] = []
    state_pairs: list[tuple[Path, Path]] = []
    records: list[tuple[Path, str, Path, dict[str, str]]] = []

    eff_home = canonical_dir(home) or Path(normalize_nonexistent_path(home))
    eff_state = Path(state_dir or (eff_home / "state"))

    def add_home_state(h: Path, s: Path) -> None:
        if not any(same_path(x, h) for x in homes):
            homes.append(h)
        if not any(same_path(x, s) for x in state_dirs):
            state_dirs.append(s)
            state_pairs.append((h, s))

    add_home_state(eff_home, eff_state)
    root = _resolve_root_home(eff_home)
    if root is None:
        notes.append(f"cannot resolve the root Firstmate home above {eff_home}")
        complete = False
        if not tolerant:
            return LocalHomeInventory(tuple(homes), tuple(state_dirs), (), False, tuple(notes))
    else:
        queue: list[Path] = [root]
        idx = 0
        while idx < len(queue):
            cur = queue[idx]
            idx += 1
            add_home_state(cur, cur / "state")
            reg = cur / "data" / "secondmates.md"
            if not os.path.lexists(reg):
                continue
            if reg.is_symlink() or not reg.is_file():
                notes.append(f"local Firstmate registry is unsafe at {reg}")
                complete = False
                if not tolerant:
                    return LocalHomeInventory(tuple(homes), tuple(state_dirs), (), False, tuple(notes))
                continue
            try:
                reg_text = _read_regular_bytes(reg).decode("utf-8")
            except (OSError, UnicodeDecodeError) as exc:
                notes.append(f"local Firstmate registry cannot be read at {reg}: {exc}")
                complete = False
                if not tolerant:
                    return LocalHomeInventory(tuple(homes), tuple(state_dirs), (), False, tuple(notes))
                continue
            for raw_line in reg_text.splitlines():
                if not raw_line.startswith("- "):
                    continue
                if _SM_REMOTE_RE.match(raw_line):
                    continue
                m = _SM_LOCAL_RE.match(raw_line)
                if not m:
                    notes.append(f"malformed local Firstmate registry entry in {reg}")
                    complete = False
                    if not tolerant:
                        return LocalHomeInventory(tuple(homes), tuple(state_dirs), (), False, tuple(notes))
                    continue
                child_raw = m.group(2).strip()
                child = canonical_dir(child_raw)
                if child is None:
                    notes.append(f"registered local Firstmate home is unavailable: {child_raw}")
                    complete = False
                    if not tolerant:
                        return LocalHomeInventory(tuple(homes), tuple(state_dirs), (), False, tuple(notes))
                    continue
                if not any(same_path(q, child) for q in queue):
                    queue.append(child)

    for hdir, sdir in state_pairs:
        if not os.path.lexists(sdir):
            continue
        if not sdir.is_dir() or sdir.is_symlink():
            notes.append(f"state dir unavailable: {sdir}")
            complete = False
            continue
        try:
            entries = sorted(os.listdir(sdir))
        except OSError as exc:
            notes.append(f"cannot list state dir {sdir}: {exc}")
            complete = False
            continue
        for name in entries:
            if not name.endswith(".meta"):
                continue
            if deadline and time.monotonic() >= deadline:
                notes.append("the task record scan ran past its deadline (FM_TEARDOWN_SCAN_DEADLINE_SECS)")
                return LocalHomeInventory(tuple(homes), tuple(state_dirs), tuple(records), False, tuple(notes))
            mp = sdir / name
            try:
                fields = _read_meta(mp)
            except (OSError, UnicodeDecodeError) as exc:
                notes.append(f"task record unreadable ({mp}): {exc}")
                complete = False
                continue
            records.append((hdir, name[: -len(".meta")], mp, fields))

    return LocalHomeInventory(
        homes=tuple(homes),
        state_dirs=tuple(state_dirs),
        records=tuple(records),
        complete=complete,
        notes=tuple(notes),
    )


def _is_secondmate_ancestor_current(
    other_meta: Path,
    other_fields: dict[str, str],
    cur_state_dir: Path,
    field: str,
    other_real: Path,
    target_real: Path,
) -> bool:
    """Mirror fm_task_copy_ancestor_current: ignore an enclosing local secondmate home record only along a valid registered chain."""
    if field not in ("worktree", "home") or not is_strict_subpath(target_real, other_real):
        return False
    if (other_fields.get("kind") or "") != "secondmate":
        return False
    owner_raw = other_fields.get("home") or other_fields.get("worktree") or ""
    owner = canonical_dir(owner_raw)
    st_canon = canonical_dir(cur_state_dir)
    if owner is None or st_canon is None:
        return False
    cur_home = st_canon.parent
    for _ in range(64):
        parsed = _parse_secondmate_parent_record(cur_home / ".fm-secondmate-parent")
        if parsed is None:
            return False
        route, parent_raw = parsed
        if route != "local":
            return False
        parent = canonical_dir(parent_raw)
        if parent is None:
            return False
        if same_path(cur_home, owner):
            if not same_path(other_meta.parent, parent / "state"):
                return False
            sm_id = other_meta.stem
            reg = parent / "data" / "secondmates.md"
            if not os.path.lexists(reg) or reg.is_symlink() or not reg.is_file():
                return False
            try:
                reg_text = _read_regular_bytes(reg).decode("utf-8")
            except (OSError, UnicodeDecodeError):
                return False
            seen_ids: set[str] = set()
            seen_homes: list[Path] = []
            matched_local = False
            for raw_line in reg_text.splitlines():
                if not raw_line.startswith("- "):
                    continue
                if m_r := _SM_REMOTE_RE.match(raw_line):
                    rid, rhome = m_r.group(1), m_r.group(4).strip()
                    if not rhome.startswith("/") or rid in seen_ids:
                        return False
                    seen_ids.add(rid)
                    if rid == sm_id:
                        return False
                    continue
                m_l = _SM_LOCAL_RE.match(raw_line)
                if not m_l:
                    return False
                lid, lhome_raw = m_l.group(1), m_l.group(2).strip()
                if not lhome_raw.startswith("/") or lid in seen_ids:
                    return False
                seen_ids.add(lid)
                lh_norm = canonical_dir(lhome_raw) or Path(normalize_nonexistent_path(lhome_raw))
                if any(paths_overlap(lh_norm, ex) for ex in seen_homes):
                    return False
                seen_homes.append(lh_norm)
                if lid == sm_id and same_path(lh_norm, cur_home):
                    matched_local = True
            return matched_local
        cur_home = parent
    return False


def _is_prior_root_released(
    other_meta: Path,
    other_fields: dict[str, str],
    root_real: Path,
    target_real: Path,
    retiring_meta: Path,
    inv: LocalHomeInventory,
    deadline: float,
) -> Literal["released", "keep", "timeout"]:
    """Mirror fm_task_copy_prior_root_released for paired copies split out of one slot root."""
    if not is_strict_subpath(target_real, root_real):
        return "keep"
    okind = other_fields.get("kind") or "ship"
    if okind not in ("ship", "scout") or other_fields.get("orca_worktree_id"):
        return "keep"
    proj_raw = other_fields.get("project") or ""
    if not proj_raw or not is_pool_slot(Path(proj_raw), root_real):
        return "keep"
    owt = canonical_dir(other_fields.get("worktree") or "")
    if owt is None or not is_strict_subpath(owt, root_real) or paths_overlap(owt, target_real):
        return "keep"
    ret_priors = _read_meta_list(retiring_meta, "prior_worktree")
    if not any((rp := canonical_dir(p)) is not None and same_path(rp, root_real) for p in ret_priors):
        return "keep"
    for _hdir, _tid, mpath, mfields in inv.records:
        if deadline and time.monotonic() >= deadline:
            return "timeout"
        if same_path(mpath, other_meta) or same_path(mpath, retiring_meta):
            continue
        for fld in ("worktree", "home"):
            val = mfields.get(fld)
            if not val:
                continue
            rpath = canonical_dir(val)
            if rpath is None or not paths_overlap(rpath, root_real):
                continue
            if not is_strict_subpath(rpath, root_real):
                return "keep"
    return "released"


def project_lock_path(home: Path, project: Path) -> Path:
    """Resolve the shared Treehouse project lock in the local root home's state dir."""
    root = _resolve_root_home(home) or canonical_dir(home) or home
    origin_res = _git(project, "remote", "get-url", "origin")
    origin = origin_res.stdout.strip() if origin_res.returncode == 0 else ""
    if origin:
        if origin.startswith("/") and Path(origin).is_dir():
            ident = str(canonical_dir(origin) or origin)
        elif "://" in origin or ":" in origin:
            ident = origin
        elif (project / origin).is_dir():
            ident = str(canonical_dir(project / origin) or (project / origin))
        else:
            ident = origin
    else:
        top = _git(project, "rev-parse", "--show-toplevel")
        if top.returncode != 0:
            raise CustodyUnaskedError(f"cannot resolve repository lock identity for {project}")
        ident = str(canonical_dir(top.stdout.strip()) or top.stdout.strip())
    # Match `printf '%s' "$ident" | git hash-object --stdin` outside repo (SHA-1).
    blob = f"blob {len(ident.encode('utf-8'))}\0".encode("utf-8") + ident.encode("utf-8")
    digest = hashlib.sha1(blob).hexdigest()
    return root / "state" / f".treehouse-project-{digest}.lock"


def _symlink_lock_try_acquire(lock_path: Path, operation: str) -> tuple[bool, Path | None, str | None]:
    """Acquire a symlink-to-ownerdir lock compatible with fm_lock_try_acquire."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    owner_dir = Path(tempfile.mkdtemp(prefix=f"{lock_path.name}.owner.", dir=str(lock_path.parent)))
    pid = os.getpid()
    try:
        (owner_dir / "pid").write_text(f"{pid}\n", encoding="utf-8")
        (owner_dir / "role").write_text(f"{operation}\n", encoding="utf-8")
        ident = _query_pid_identity(pid)
        if ident:
            (owner_dir / "pid-identity").write_text(f"{ident}\n", encoding="utf-8")
        try:
            os.symlink(str(owner_dir), str(lock_path))
            return True, owner_dir, str(pid)
        except FileExistsError:
            if _try_reclaim_stale_lock(lock_path):
                try:
                    os.symlink(str(owner_dir), str(lock_path))
                    return True, owner_dir, str(pid)
                except OSError:
                    pass
    except OSError:
        _symlink_lock_release(lock_path, owner_dir, acquired=False)
        return False, None, None
    holder_pid: str | None = None
    with contextlib.suppress(OSError):
        raw_p = (lock_path / "pid").read_text(encoding="utf-8", errors="replace").strip()
        if raw_p.isdigit():
            holder_pid = raw_p
    _symlink_lock_release(lock_path, owner_dir, acquired=False)
    return False, None, holder_pid


def _symlink_lock_release(lock_path: Path, owner_dir: Path | None, *, acquired: bool = True) -> None:
    if acquired and owner_dir is not None:
        with contextlib.suppress(OSError):
            if os.path.islink(lock_path) and os.readlink(lock_path) == str(owner_dir):
                role_p = owner_dir / "role"
                pid_p = owner_dir / "pid"
                with contextlib.suppress(OSError):
                    mtime = int(role_p.stat().st_mtime)
                    now = int(time.time())
                    label = role_p.read_text(encoding="utf-8", errors="replace").strip()
                    pid_s = pid_p.read_text(encoding="utf-8", errors="replace").strip() or str(os.getpid())
                    holds_path = Path(f"{lock_path}.holds")
                    with holds_path.open("a", encoding="utf-8") as fh:
                        fh.write(f"start={mtime} end={now} seconds={max(0, now - mtime)} pid={pid_s} operation={label}\n")
                os.unlink(lock_path)
    if owner_dir is not None:
        for fname in ("pid", "pid-identity", "role"):
            with contextlib.suppress(OSError):
                (owner_dir / fname).unlink()
        with contextlib.suppress(OSError):
            owner_dir.rmdir()


@contextlib.contextmanager
def _project_lock(
    home: Path,
    project: Path,
    operation: str,
    *,
    already_held: bool = False,
    wait: bool = True,
    busy_exit_code: int = 75,
    busy_message: str | None = None,
) -> Iterator[None]:
    """Acquire or verify compatible directory lock matching bin/fm-project-lock-lib.sh."""
    if already_held:
        yield
        return
    lock_path = project_lock_path(home, project)
    owner_dir: Path | None = None
    acquired = False
    try:
        deadline = time.monotonic() + int(os.environ.get("FM_PROJECT_LOCK_SERVICE_SECS", "600"))
        while True:
            acquired, owner_dir, _ = _symlink_lock_try_acquire(lock_path, operation)
            if acquired:
                break
            if not wait:
                # fm-guard: treehouse-slot-lock-serialization
                msg = busy_message or f"another operation holds {lock_path}; {operation} does not wait"
                raise CustodyRefusal(
                    "treehouse-slot-lock-serialization",
                    "project-lock-busy",
                    msg,
                    remedy="Retry once the active pool operation finishes.",
                    exit_code=busy_exit_code,
                    retryable_busy=(busy_exit_code == 75),
                )
            if time.monotonic() >= deadline:
                # fm-guard: treehouse-slot-lock-serialization
                raise CustodyRefusal(
                    "treehouse-slot-lock-serialization",
                    "project-lock-timeout",
                    f"project lock wait exceeded allowance for {operation}",
                    remedy="Inspect active pool lock holders before retrying.",
                    exit_code=1,
                )
            time.sleep(0.25)
        yield
    finally:
        _symlink_lock_release(lock_path, owner_dir, acquired=acquired)


@contextlib.contextmanager
def _task_meta_lock(state_dir: Path, task_id: str, operation: str) -> Iterator[None]:
    """Hold the task metadata lock named by bin/fm-wake-lib.sh fm_meta_lock_path."""
    lock_path = state_dir / f".meta-{task_id}.lock"
    deadline = time.monotonic() + int(os.environ.get("FM_PROJECT_LOCK_SERVICE_SECS", "600"))
    while True:
        acquired, owner_dir, _ = _symlink_lock_try_acquire(lock_path, operation)
        if acquired:
            break
        if time.monotonic() >= deadline:
            raise _rerecord_refusal("metadata_lock_busy", f"the task metadata lock {lock_path} stayed held")
        time.sleep(0.25)
    try:
        yield
    finally:
        _symlink_lock_release(lock_path, owner_dir, acquired=True)


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _decode_lsof_name(raw: str) -> str:
    """Decode lsof -F octal/hex/control escapes matching bin/fm-wake-lib.sh fm_lsof_name_to."""
    ctrl_map = {"n": b"\n", "t": b"\t", "r": b"\r", "b": b"\b", "f": b"\f", "\\": b"\\"}
    buf = bytearray()
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch == "\\" and i + 1 < n:
            nxt = raw[i + 1]
            if nxt == "x" and i + 3 < n and all(c in "0123456789abcdefABCDEF" for c in raw[i + 2 : i + 4]):
                buf.append(int(raw[i + 2 : i + 4], 16))
                i += 4
                continue
            if i + 3 < n and all(c in "01234567" for c in raw[i + 1 : i + 4]):
                buf.append(int(raw[i + 1 : i + 4], 8) & 0xFF)
                i += 4
                continue
            if nxt in ctrl_map:
                buf.extend(ctrl_map[nxt])
                i += 2
                continue
        buf.extend(ch.encode("utf-8", errors="surrogateescape"))
        i += 1
    return bytes(buf).decode("utf-8", errors="surrogateescape")


def _printf_q(text: str) -> str:
    """Escape text cleanly matching bash/zsh `printf %q` for plain ASCII/control safety."""
    if text == "":
        return "''"
    safe = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_@%+=:,./-")
    if all(ch in safe for ch in text):
        return text
    ctrl_map = {"\a": "\\a", "\b": "\\b", "\f": "\\f", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\v": "\\v", "\\": "\\\\"}
    if any(ch in ctrl_map or ord(ch) < 32 or ord(ch) == 127 for ch in text):
        parts: list[str] = ["$'"]
        for ch in text:
            if ch in ctrl_map:
                parts.append(ctrl_map[ch])
            elif ch == "'":
                parts.append("\\'")
            elif ord(ch) < 32 or ord(ch) == 127:
                parts.append(f"\\x{ord(ch):02x}")
            else:
                parts.append(ch)
        parts.append("'")
        return "".join(parts)
    out: list[str] = []
    for ch in text:
        if ch in safe:
            out.append(ch)
        else:
            out.append("\\" + ch)
    return "".join(out)


def _ps_or_proc_info(ps_args: list[str], proc_info_args: list[str]) -> tuple[int, str, str]:
    """Run ps first (respecting fakebin overrides) and fall back to fm-proc-info.py only on exit 126 or missing ps."""
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    try:
        res = subprocess.run(
            ["ps", *ps_args],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 126:
            return res.returncode, res.stdout, res.stderr
    except FileNotFoundError:
        pass
    proc_info = BIN_DIR / "fm-proc-info.py"
    if not proc_info.is_file():
        return 127, "", "fm-proc-info.py unavailable"
    res2 = subprocess.run(
        [sys.executable, "-I", str(proc_info), *proc_info_args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    return res2.returncode, res2.stdout, res2.stderr


def _query_pid_identity(pid: int) -> str | None:
    """Query birth identity via /proc, ps (respecting fakebin races), or fm-proc-info.py on confinement 126."""
    proc_root = Path(os.environ.get("FM_PROC_ROOT_OVERRIDE", "/proc"))
    stat_file = proc_root / str(pid) / "stat"
    if proc_root.is_dir() and os.path.lexists(stat_file):
        try:
            stat_line = stat_file.read_text(encoding="utf-8", errors="replace")
            idx = stat_line.rfind(")")
            fields = stat_line[idx + 1 :].split() if idx >= 0 else []
            if len(fields) >= 20 and fields[19].isdigit():
                return f"starttime={fields[19]}"
        except OSError:
            return None
        return None
    rc, out, _ = _ps_or_proc_info(["-p", str(pid), "-o", "lstart="], ["lstart", str(pid)])
    if rc == 0:
        val = out.strip()
        if val and "\n" not in val and "\r" not in val:
            return f"lstart={val}"
    return None


class _AuditCollectionError(Exception):
    """Raised when live-process audit fields cannot be safely read."""


def _collect_proc_audit_fields(pid: int, birth_identity: str, comm_hint: str) -> tuple[str, str, str, str] | None:
    """Return (exe, start_lstart, cmd_sha256, command) or None if exited/recycled; raise on live failure."""
    rc_cmd, out_cmd, _ = _ps_or_proc_info(["-ww", "-p", str(pid), "-o", "command="], ["args", str(pid)])
    cmd_val = out_cmd.rstrip("\n")
    if rc_cmd != 0 or not cmd_val.strip():
        cur_ident = _query_pid_identity(pid)
        if cur_ident is not None and cur_ident != birth_identity:
            return None
        if not _pid_alive(pid):
            return None
        raise _AuditCollectionError(f"cannot read command for pid {pid}")

    rc_st, out_st, _ = _ps_or_proc_info(["-p", str(pid), "-o", "lstart="], ["lstart", str(pid)])
    st_val = out_st.strip()
    if rc_st != 0 or not st_val or "\n" in st_val or "\r" in st_val:
        cur_ident = _query_pid_identity(pid)
        if cur_ident is not None and cur_ident != birth_identity:
            return None
        if not _pid_alive(pid):
            return None
        raise _AuditCollectionError(f"cannot read lstart for pid {pid}")

    rc_comm, out_comm, _ = _ps_or_proc_info(["-p", str(pid), "-o", "comm="], ["comm", str(pid)])
    comm_raw = out_comm.strip() if rc_comm == 0 else ""
    exe = os.path.basename(comm_raw) if comm_raw else os.path.basename((cmd_val.strip().split() or [comm_hint])[0])
    exe = exe or comm_hint or f"pid-{pid}"
    sha = hashlib.sha256(cmd_val.encode("utf-8", errors="surrogateescape")).hexdigest()
    return exe, st_val, sha, cmd_val


def _try_reclaim_stale_lock(lock_path: Path) -> bool:
    """Reclaim lock only when owner PID is provably dead and lock dir is aged >= 2s."""
    try:
        pid_file = lock_path / "pid"
        if not pid_file.exists():
            st = os.lstat(lock_path)
            if time.time() - st.st_mtime >= 2.0 and os.path.islink(lock_path):
                os.unlink(lock_path)
                return True
            return False
        raw_pid = pid_file.read_text(encoding="utf-8").strip()
        if not raw_pid.isdigit():
            return False
        pid = int(raw_pid)
        if _pid_alive(pid):
            ident_file = lock_path / "pid-identity"
            if ident_file.is_file():
                rec = ident_file.read_text(encoding="utf-8").strip()
                cur = _query_pid_identity(pid)
                if not cur or not rec or cur == rec:
                    return False
            else:
                return False
        target = os.readlink(lock_path) if os.path.islink(lock_path) else None
        if os.path.islink(lock_path):
            os.unlink(lock_path)
        if target:
            tpath = Path(target)
            for fname in ("pid", "pid-identity", "role"):
                with contextlib.suppress(OSError):
                    (tpath / fname).unlink()
            with contextlib.suppress(OSError):
                tpath.rmdir()
        return True
    except OSError:
        return False


# ---------------------------------------------------------------------------
# Production Adapters (Forge, RuntimeObserver, ProjectGovernance)
# ---------------------------------------------------------------------------


def _parse_github_pr_url(url: str) -> tuple[str, int] | None:
    m = re.fullmatch(r"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)", url.strip())
    return (m.group(1), int(m.group(2))) if m else None


def _parse_forgejo_pr_url(url: str) -> tuple[str, str, int] | None:
    m = re.fullmatch(r"(https?://[^/]+)/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pulls/([1-9][0-9]*)", url.strip())
    return (m.group(1), m.group(2), int(m.group(3))) if m else None


def _parse_single_json_dict(raw: str) -> dict[str, Any] | None:
    """Parse strictly one top-level JSON object (no trailing garbage or second JSON document)."""
    text = raw.strip()
    if not text:
        return None
    dec = json.JSONDecoder()
    try:
        obj, end = dec.raw_decode(text)
    except ValueError:
        return None
    if text[end:].strip() or not isinstance(obj, dict):
        return None
    return obj


class CliForgeAdapter:
    """Production ForgePort driving gh-axi / gh / tea outside project locks."""

    @staticmethod
    def _extract_host(url_str: str) -> str:
        s = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://", "", url_str)
        s = re.split(r"[/?#]", s, maxsplit=1)[0]
        if "@" in s:
            s = s.rsplit("@", 1)[1]
        if ":" in s:
            s = s.split(":", 1)[0]
        return s

    @staticmethod
    def _gh_shadowed_axi() -> tuple[str | None, str | None]:
        """Return `(gh_cli, gh_axi)`, suppressing system `gh-axi` when shadowed by an earlier fake `gh` dir."""
        gh_cli = shutil.which("gh")
        gh_axi = shutil.which("gh-axi")
        if gh_cli and gh_axi:
            path_dirs = [os.path.normpath(d or ".") for d in os.environ.get("PATH", "").split(os.pathsep)]
            gh_dir = os.path.normpath(os.path.dirname(gh_cli))
            axi_dir = os.path.normpath(os.path.dirname(gh_axi))
            try:
                if path_dirs.index(gh_dir) < path_dirs.index(axi_dir):
                    return gh_cli, None
            except ValueError:
                pass
        return gh_cli, gh_axi

    @staticmethod
    def _forge_cwd(project: Path | None) -> str | None:
        return str(project) if project is not None and project.is_dir() else None

    def read_pr_state_only(self, project: Path, target: str) -> PrRecord | None:
        """Read minimal MERGED status for missing-worktree / shared-or-reassigned PR-only checks."""
        gh_cli, gh_axi = self._gh_shadowed_axi()
        gh_parsed = _parse_github_pr_url(target)
        if gh_cli and (gh_parsed or (target.strip().isdigit() and project.is_dir())):
            res = subprocess.run(
                [gh_cli, "pr", "view", target, "--json", "state", "-q", ".state"],
                cwd=self._forge_cwd(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode == 0:
                st = res.stdout.strip().upper()
                if st:
                    num = gh_parsed[1] if gh_parsed else int(target.strip())
                    return PrRecord("github", target, num, st == "MERGED", "", None, None)
        if gh_axi or gh_cli:
            return self.read_pr(project, target, None)
        return None

    def read_pr(self, project: Path, target: str | None, branch: str | None) -> PrRecord | None:
        _gh_cli, gh_axi = self._gh_shadowed_axi()
        if target:
            gh = _parse_github_pr_url(target)
            if gh:
                repo_slug, num = gh
                return self._read_github_pr(project, target, repo_slug=repo_slug, num=num)
            fj = _parse_forgejo_pr_url(target)
            if fj:
                base_url, repo_slug, num = fj
                return self._read_forgejo_pr(project, self._extract_host(base_url), repo_slug, num, target)
            if target.strip().isdigit():
                if not project.is_dir():
                    raise CustodyUnaskedError(f"project directory {project} is absent for PR #{target.strip()}")
                return self._read_github_pr(project, target.strip(), repo_slug=None, num=int(target.strip()))
            return None
        if branch and branch != "HEAD":
            if not gh_axi or not project.is_dir():
                return None
            res = subprocess.run(
                [gh_axi, "pr", "list", "--state", "all", "--head", branch, "--limit", "1"],
                cwd=str(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                return None
            pr_num: int | None = None
            for ln in res.stdout.splitlines():
                m = re.match(r"^\s*([1-9][0-9]*),", ln)
                if m:
                    pr_num = int(m.group(1))
                    break
            if pr_num is None:
                return None
            return self._read_github_pr(project, str(pr_num), repo_slug=None, num=pr_num)
        return None

    def _read_github_pr(
        self,
        project: Path,
        target: str,
        *,
        repo_slug: str | None,
        num: int | None,
    ) -> PrRecord:
        gh_cli, gh_axi = self._gh_shadowed_axi()
        if gh_axi and repo_slug and num is not None:
            res = subprocess.run(
                [
                    gh_axi,
                    "api",
                    f"/repos/{repo_slug}/pulls/{num}",
                    "--jq",
                    "{merged: .merged, head: .head.sha, merge: .merge_commit_sha, branch: .head.ref}",
                ],
                cwd=self._forge_cwd(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                raise CustodyUnaskedError(f"command failed: gh-axi api: {res.stderr.strip()}")
            raw = res.stdout.strip()
            if raw:
                if raw.startswith("{"):
                    try:
                        data = json.loads(raw)
                    except ValueError as exc:
                        raise CustodyUnaskedError(f"invalid forge JSON for {target}: {exc}") from exc
                else:
                    data = {}
                    for ln in raw.splitlines():
                        if ": " not in ln:
                            raise CustodyUnaskedError(f"unexpected forge output for {target}")
                        k, v = ln.split(": ", 1)
                        data[k.strip()] = json.loads(v) if v.startswith('"') else v.strip()
                merged_raw = data.get("merged")
                merged = merged_raw is True or merged_raw == "true"
                head_sha = str(data.get("head") or "")
                merge_sha = data.get("merge")
                if merge_sha in ("null", "None", ""):
                    merge_sha = None
                br = data.get("branch")
                return PrRecord(
                    provider="github",
                    url=target,
                    number=num,
                    merged=merged,
                    head_sha=head_sha,
                    merge_commit_sha=str(merge_sha) if merge_sha else None,
                    head_branch=str(br) if br else None,
                )

        if not gh_cli:
            if gh_axi and repo_slug and num is not None:
                raise CustodyUnaskedError("command failed: gh-axi api: empty response")
            raise CustodyUnaskedError("gh-axi / gh CLI unavailable to verify PR state")
        if repo_slug is None and not project.is_dir():
            raise CustodyUnaskedError(f"project directory {project} is absent to query PR {target}")
        res = subprocess.run(
            [gh_cli, "pr", "view", target, "--json", "state,headRefOid,url", "-q", '.state + "\t" + .headRefOid + "\t" + .url'],
            cwd=self._forge_cwd(project),
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise CustodyUnaskedError(f"gh pr view {target} failed (exit {res.returncode})")
        line = res.stdout.strip().splitlines()[0] if res.stdout.strip() else ""
        parts = line.split("\t")
        if len(parts) >= 3:
            state_s, head_sha, resolved_url = parts[0].strip(), parts[1].strip(), parts[2].strip()
        elif parts and parts[0].strip():
            state_s, head_sha, resolved_url = parts[0].strip(), "", target
        else:
            raise CustodyUnaskedError(f"gh pr view {target} returned empty state")
        merged = state_s.upper() == "MERGED"
        merge_sha: str | None = None
        if merged:
            mres = subprocess.run(
                [
                    gh_cli,
                    "pr",
                    "view",
                    target,
                    "--json",
                    "state,headRefOid,mergeCommit",
                    "-q",
                    '[.state, .headRefOid, (.mergeCommit.oid // "")] | join("\t")',
                ],
                cwd=self._forge_cwd(project),
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if mres.returncode == 0 and mres.stdout.strip():
                mparts = mres.stdout.strip().splitlines()[0].split("\t")
                if len(mparts) >= 2 and SHA_RE.match(mparts[1].strip()):
                    head_sha = mparts[1].strip()
                if len(mparts) >= 3 and SHA_RE.match(mparts[2].strip()):
                    merge_sha = mparts[2].strip()
        parsed_res = _parse_github_pr_url(resolved_url)
        eff_num = num if num is not None else (parsed_res[1] if parsed_res else 0)
        return PrRecord(
            provider="github",
            url=resolved_url or target,
            number=eff_num,
            merged=merged,
            head_sha=head_sha,
            merge_commit_sha=merge_sha,
            head_branch=None,
        )

    def _read_forgejo_pr(self, project: Path, host: str, repo_slug: str, num: int, url: str) -> PrRecord:
        tea = shutil.which("tea")
        if not tea:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read (tea missing)")
        lres = subprocess.run(
            [tea, "login", "list", "--output", "json"],
            cwd=self._forge_cwd(project),
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if lres.returncode != 0:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read")
        try:
            logins = json.loads(lres.stdout)
        except ValueError as exc:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read ({exc})") from exc
        if not isinstance(logins, list):
            raise CustodyUnaskedError(f"the forge record of {url} could not be read")
        matches = [
            str(item["name"])
            for item in logins
            if isinstance(item, dict)
            and isinstance(item.get("name"), str)
            and item["name"]
            and isinstance(item.get("url"), str)
            and self._extract_host(item["url"]) == host
        ]
        if len(matches) != 1:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read (no unique login for {host})")
        res = subprocess.run(
            [tea, "api", "--login", matches[0], "--repo", repo_slug, f"/repos/{{owner}}/{{repo}}/pulls/{num}"],
            cwd=self._forge_cwd(project),
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0 or not res.stdout.strip():
            raise CustodyUnaskedError(f"the forge record of {url} could not be read")
        try:
            data = json.loads(res.stdout)
        except ValueError as exc:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read ({exc})") from exc
        if not isinstance(data, dict) or type(data.get("merged")) is not bool:
            raise CustodyUnaskedError(f"the forge record of {url} could not be read")
        head_obj = data.get("head") if isinstance(data.get("head"), dict) else {}
        return PrRecord(
            provider="forgejo",
            url=url,
            number=num,
            merged=bool(data["merged"]),
            head_sha=str(head_obj.get("sha") or ""),
            merge_commit_sha=data.get("merge_commit_sha"),
            head_branch=head_obj.get("ref"),
        )


def _nm_state_sqlite_path(copy: Path) -> Path:
    root = os.environ.get("NM_HOME") or ""
    if not root:
        p = Path.home() / ".no-mistakes"
    elif os.path.isabs(root):
        p = Path(root)
    else:
        p = copy / root
    return p / "state.sqlite"


class HostRuntimeAdapter:
    """Production RuntimeObserverPort using bin/fm-proc-info.py, /proc, and lsof -F."""

    def endpoint_anchor(self, backend: str, target: str) -> EndpointAnchor:
        if not target:
            return EndpointAnchor("absent", None, None, "no target recorded")
        if backend == "tmux":
            if ":" not in target:
                return EndpointAnchor("unreadable", None, None, f"malformed tmux target {target!r}")
            session, window = target.split(":", 1)
            if not session or not window:
                return EndpointAnchor("unreadable", None, None, f"malformed tmux target {target!r}")
            inv_res = subprocess.run(
                [
                    "bash",
                    "-c",
                    '. "$1/fm-backend.sh"; fm_backend_source tmux && fm_backend_tmux_window_inventory "$2"',
                    "_",
                    str(BIN_DIR),
                    f"={session}",
                ],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if inv_res.returncode == 2:
                return EndpointAnchor("absent", None, None, "tmux session or window absent")
            if inv_res.returncode != 0:
                return EndpointAnchor("unreadable", None, None, inv_res.stderr.strip() or f"tmux inventory exit {inv_res.returncode}")
            listed_windows = inv_res.stdout.splitlines()
            if window not in listed_windows:
                return EndpointAnchor("absent", None, None, "tmux window not listed")
            res = subprocess.run(
                ["tmux", "list-panes", "-s", "-t", f"={session}", "-F", "#{window_name}\t#{pane_id}\t#{pane_pid}"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                return EndpointAnchor("unreadable", None, None, res.stderr.strip() or f"tmux list-panes exit {res.returncode}")
            matches: list[int] = []
            for ln in res.stdout.splitlines():
                parts = ln.split("\t")
                if len(parts) != 3:
                    continue
                if parts[0] == window:
                    if not parts[2].isdigit() or int(parts[2]) <= 1:
                        return EndpointAnchor("unreadable", None, None, f"invalid tmux pane pid {parts[2]!r}")
                    matches.append(int(parts[2]))
            if not matches:
                return EndpointAnchor("unreadable", None, None, f"tmux window {target} lists zero panes")
            if len(matches) > 1:
                return EndpointAnchor("ambiguous", None, None, f"multiple panes matched {target}")
            pid = matches[0]
            ident = _query_pid_identity(pid)
            if ident is None:
                return EndpointAnchor("unreadable", None, None, f"tmux pane shell pid {pid} birth identity unreadable")
            return EndpointAnchor("proven", pid, ident, "tmux")
        # Delegate generic backend anchor resolution to bash fm-backend.sh (and read-only Herdr process-info)
        if backend == "herdr" and ":" in target:
            sess, pane = target.split(":", 1)
            script = (
                'set -u; . "$1/fm-backend.sh"; fm_backend_source herdr; '
                'out=$(fm_backend_herdr_cli "$2" pane process-info --pane "$3" 2>/dev/null || true); '
                'pid=$(printf "%s" "$out" | jq -r --arg p "$3" "select(.result.process_info.pane_id == \\$p) | .result.process_info.shell_pid // empty" 2>/dev/null || true); '
                'if [ -n "$pid" ]; then printf "proven\\t%s\\n" "$pid"; '
                'elif declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1 && fm_backend_herdr_endpoint_confirmed_gone "$4" >/dev/null 2>&1; then printf "absent\\t\\n"; '
                'else printf "unreadable\\t\\n"; fi'
            )
            res = subprocess.run(
                ["bash", "-c", script, "_", str(BIN_DIR), sess, pane, target],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            parts = res.stdout.strip().split("\t") if res.returncode == 0 else ["unreadable", ""]
            st = parts[0] if parts else "unreadable"
            pid_s = parts[1] if len(parts) > 1 else ""
            if st == "proven" and pid_s.isdigit() and int(pid_s) > 1:
                pid = int(pid_s)
                ident = _query_pid_identity(pid)
                if ident is None:
                    return EndpointAnchor("unreadable", None, None, "herdr shell pid identity unreadable")
                return EndpointAnchor("proven", pid, ident, "herdr")
            return EndpointAnchor(st if st in ("absent", "unreadable") else "unreadable", None, None, "herdr")
        return EndpointAnchor("noreader", None, None, f"backend {backend} has no pane-shell reader")

    def is_endpoint_stopped(
        self, backend: str, target: str, worktree: Path | None = None, *, home: Path | None = None
    ) -> tuple[bool, str]:
        script = (
            'set -u; . "$1/fm-backend.sh"; . "$1/fm-control-lib.sh"; '
            'fm_control_backend_state_verified "$2" || { printf "unverified\\tbackend %s has no recovery-grade agent-state classifier\\n" "$2"; exit 0; }; '
            'st=$(fm_backend_agent_state "$2" "$3" 2>/dev/null || printf unknown); '
            'case "$st" in '
            'dead) printf "ok\\tdead\\n" ;; '
            'missing) '
            '  abs=$(fm_control_endpoint_absence_verdict "$2" "$3" "$4" 2>/dev/null || true); '
            '  case "${abs%%$\'\\t\'*}" in '
            '    dead|gone) printf "ok\\tmissing-%s\\n" "${abs%%$\'\\t\'*}" ;; '
            '    *) printf "active\\tthe endpoint %s reads missing and its absence is not proven (%s)\\n" "$3" "${abs#*$\'\\t\'}" ;; '
            '  esac ;; '
            '*) printf "active\\tthe endpoint %s reads \'%s\'; stop it with fm-control.sh <id> exit, then re-record\\n" "$3" "$st" ;; '
            'esac'
        )
        env = os.environ.copy()
        if home is not None:
            env["FM_HOME"] = str(home)
        res = subprocess.run(
            ["bash", "-c", script, "_", str(BIN_DIR), backend, target, str(worktree or "")],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        line = res.stdout.strip()
        if "\t" in line:
            status, detail = line.split("\t", 1)
            return status == "ok", detail
        return False, f"unable to classify endpoint {target}"

    def rerecord_authorized(self, state_dir: Path) -> tuple[bool, str, str]:
        if os.environ.get("FM_TASK_ID"):
            return False, "actor_not_main", "a worker (FM_TASK_ID is set) never re-records slot identity"
        script = (
            'set -u; . "$1/fm-wake-lib.sh"; . "$1/fm-lease-lib.sh"; . "$1/fm-session-lock-lib.sh"; '
            'actor=$(fm_lease_actor 2>/dev/null) || { printf "actor_not_main\\tthe supervision actor \'%s\' is not recognised\\n" "${FM_SUPERVISION_ACTOR:-}"; exit 0; }; '
            '[ "$actor" = main ] || { printf "actor_not_main\\tthe supervision branch never re-records slot identity; leave it to main (role partition: docs/pi-supervision-branch.md)\\n"; exit 0; }; '
            'fm_session_lock_owned_by_self "$2" || { printf "session_lock_not_owned\\tre-recording slot identity requires the actual lock-owning main Firstmate\\n"; exit 0; }; '
            'printf "ok\\tmain\\n"'
        )
        res = subprocess.run(
            ["bash", "-c", script, "_", str(BIN_DIR), str(state_dir)],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        line = res.stdout.strip()
        if "\t" in line:
            tag, detail = line.split("\t", 1)
            return tag == "ok", tag, detail
        return False, "session_lock_not_owned", "session lock ownership verification failed"

    def parent_map(self) -> dict[int, int]:
        """Return full host {pid: ppid} mapping for #464 parent-chain ancestry walks."""
        table = self._read_proc_table()
        return {pid: vals[0] for pid, vals in table.items()}

    def _read_proc_table(self) -> dict[int, tuple[int, int, str, str]]:
        """Return {pid: (ppid, pgid, comm, cmd_sha256)} from /proc or bin/fm-proc-info.py."""
        proc_root = Path(os.environ.get("FM_PROC_ROOT_OVERRIDE", "/proc"))
        table: dict[int, tuple[int, int, str, str]] = {}
        if proc_root.is_dir():
            try:
                numeric_dirs = [d for d in os.listdir(proc_root) if d.isdigit()]
            except OSError:
                numeric_dirs = []
            if numeric_dirs:
                for d in numeric_dirs:
                    pid = int(d)
                    try:
                        st = (proc_root / d / "stat").read_text(encoding="utf-8", errors="replace")
                        i0 = st.find("(")
                        i1 = st.rfind(")")
                        if i0 < 0 or i1 < i0:
                            continue
                        comm = st[i0 + 1 : i1]
                        rest = st[i1 + 2 :].split()
                        if len(rest) < 3:
                            continue
                        ppid = int(rest[1])
                        pgid = int(rest[2])
                        cmd_bytes = b""
                        with contextlib.suppress(OSError):
                            cmd_bytes = (proc_root / d / "cmdline").read_bytes()
                        cmdline_text = cmd_bytes.replace(b"\x00", b" ").decode("utf-8", errors="surrogateescape").strip() if cmd_bytes else ""
                        sha = hashlib.sha256(cmdline_text.encode("utf-8", errors="surrogateescape")).hexdigest() if cmdline_text else ""
                        table[pid] = (ppid, pgid, comm, sha)
                    except (OSError, ValueError):
                        continue
                return table

        proc_info = BIN_DIR / "fm-proc-info.py"
        if not proc_info.is_file():
            raise CustodyUnaskedError("fm-proc-info.py unavailable for process table inspection")
        res = subprocess.run(
            [sys.executable, "-I", str(proc_info), "table", "pid,ppid,pgid,stat,lstart,command"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise CustodyUnaskedError(f"fm-proc-info.py table failed: {res.stderr.strip()}")
        for line in res.stdout.splitlines():
            parts = line.split(None, 9)
            if len(parts) < 10 or not parts[0].isdigit():
                continue
            pid = int(parts[0])
            ppid = int(parts[1]) if parts[1].lstrip("-").isdigit() else 0
            pgid = int(parts[2]) if parts[2].lstrip("-").isdigit() else 0
            cmdline = parts[9]
            comm = os.path.basename(cmdline.split(" ", 1)[0])
            sha = hashlib.sha256(cmdline.encode("utf-8", errors="surrogateescape")).hexdigest()
            table[pid] = (ppid, pgid, comm, sha)
        return table

    def process_snapshot(self, roots: Sequence[Path], include_open_files: bool = False) -> Sequence[ProcessEntry]:
        clean_roots = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
        if not clean_roots:
            return ()
        lsof_bin = os.environ.get("FM_LSOF_CMD") or os.environ.get("FM_TEARDOWN_LSOF_CMD") or shutil.which("lsof")
        if not lsof_bin:
            raise CustodyUnaskedError("lsof is unavailable to inspect processes holding roots")

        if include_open_files:
            args = [lsof_bin, "-nP", "-w", "-Fpcfn"]
        else:
            args = [lsof_bin, "-a", "-d", "cwd", "-Fpn"]

        res = subprocess.run(
            args,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode not in (0, 1) or (res.returncode == 1 and (res.stderr.strip() or res.stdout.strip())):
            raise CustodyUnaskedError(f"lsof query failed (exit {res.returncode}): {res.stderr.strip()}")
        if not res.stdout.strip():
            return ()

        clean_root_set = set(clean_roots)
        clean_root_prefixes = tuple(("/" if r == "/" else r.rstrip("/") + "/") for r in clean_roots)
        clean_parents = {os.path.dirname(r) for r in clean_roots}
        dir_cache: dict[str, str] = {}
        in_roots_cache: dict[str, bool] = {}

        def _matches_roots(candidate_path: str, *, is_cwd: bool) -> bool:
            if candidate_path in clean_root_set or candidate_path.startswith(clean_root_prefixes):
                return True
            if not is_cwd:
                parent = os.path.dirname(candidate_path)
                p_real = dir_cache.get(parent)
                if p_real is None:
                    p_real = os.path.realpath(parent)
                    dir_cache[parent] = p_real
                if p_real in clean_root_set or p_real.startswith(clean_root_prefixes):
                    return True
                if p_real not in clean_parents:
                    return False
            cached = in_roots_cache.get(candidate_path)
            if cached is not None:
                return cached
            rp = str(canonical_dir(candidate_path) or normalize_nonexistent_path(candidate_path))
            hit = bool(rp) and (rp in clean_root_set or rp.startswith(clean_root_prefixes))
            in_roots_cache[candidate_path] = hit
            return hit

        proc_table: dict[int, tuple[int, int, str, str]] | None = None
        entries: list[ProcessEntry] = []
        cur_pid: int | None = None
        cur_comm = ""
        cur_fd = ""
        saw_n_for_cur = True
        my_pid = os.getpid()
        for raw_ln in res.stdout.splitlines():
            if not raw_ln:
                continue
            tag, val = raw_ln[0], raw_ln[1:]
            if tag == "p":
                if cur_pid is not None and cur_pid != my_pid and not include_open_files and not saw_n_for_cur:
                    raise CustodyUnaskedError(f"lsof row for pid {cur_pid} has no readable working directory")
                if not val.isdigit():
                    raise CustodyUnaskedError(f"malformed lsof pid record {raw_ln!r}")
                cur_pid = int(val)
                cur_comm = ""
                cur_fd = ""
                saw_n_for_cur = False
            elif tag == "c":
                cur_comm = val
            elif tag == "f":
                cur_fd = val
            elif tag == "n" and cur_pid is not None:
                saw_n_for_cur = True
                if cur_pid == my_pid:
                    continue
                if not include_open_files and cur_fd not in ("", "cwd"):
                    raise CustodyUnaskedError(f"unexpected lsof fd {cur_fd!r} on cwd scan")
                if include_open_files and cur_fd != "cwd" and (not val or (val[0] != "/" and "\\" not in val)):
                    continue
                decoded = _decode_lsof_name(val) if "\\" in val else val
                if not decoded or not decoded.startswith("/"):
                    # Fail closed when lsof reports unreadable/empty/relative cwd (e.g. Permission denied).
                    if not include_open_files or cur_fd == "cwd":
                        raise CustodyUnaskedError(f"unreadable lsof path {val!r} for pid {cur_pid}")
                    continue
                is_cwd_fd = not include_open_files or cur_fd in ("", "cwd")
                if not _matches_roots(decoded, is_cwd=is_cwd_fd):
                    # Also handle '(deleted)' suffix on Linux when path sits inside root
                    stripped = decoded[:-10] if decoded.endswith(" (deleted)") else ""
                    if not stripped or not _matches_roots(stripped, is_cwd=is_cwd_fd):
                        continue
                if proc_table is None:
                    proc_table = self._read_proc_table()
                ppid, pgid, tcomm, cmd_sha = proc_table.get(cur_pid, (None, None, cur_comm, ""))
                ident = _query_pid_identity(cur_pid)
                entries.append(
                    ProcessEntry(
                        pid=cur_pid,
                        ppid=ppid,
                        pgid=pgid,
                        cwd=decoded if cur_fd in ("", "cwd") else None,
                        held_path=decoded,
                        birth_identity=ident,
                        comm=tcomm or cur_comm,
                        cmdline_sha256=cmd_sha or None,
                    )
                )
        if cur_pid is not None and cur_pid != my_pid and not include_open_files and not saw_n_for_cur:
            raise CustodyUnaskedError(f"lsof row for pid {cur_pid} has no readable working directory")
        return tuple(entries)

    def task_liveness(
        self, home: Path, task_id: str, *, state_dir: Path, data_dir: Path, config_dir: Path
    ) -> TaskRuntimeFacts:
        env = os.environ.copy()
        env["FM_HOME"] = str(home)
        env["FM_CREW_STATE_NO_FORGE"] = "1"
        env["FM_STATE_OVERRIDE"] = str(state_dir)
        env["FM_DATA_OVERRIDE"] = str(data_dir)
        env["FM_CONFIG_OVERRIDE"] = str(config_dir)

        crew_state_bin = BIN_DIR / "fm-crew-state.sh"
        crew_state = "unknown"
        if crew_state_bin.is_file():
            cs = subprocess.run(
                ["bash", str(crew_state_bin), task_id],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if cs.returncode == 0:
                m = re.search(r"state:\s*([A-Za-z0-9_-]+)", cs.stdout)
                if m:
                    crew_state = m.group(1)

        busy_res = subprocess.run(
            [
                "bash",
                "-c",
                '. "$1/fm-busy-lib.sh"; fm_busy_classify_meta "$2" "$3" "$4"',
                "_",
                str(BIN_DIR),
                str(state_dir / f"{task_id}.meta"),
                task_id,
                str(state_dir),
            ],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        busy_state = busy_res.stdout.strip() if busy_res.returncode == 0 and busy_res.stdout.strip() else "unknown"

        meta = {}
        with contextlib.suppress(OSError, UnicodeDecodeError):
            meta = _read_meta(state_dir / f"{task_id}.meta")
        backend = meta.get("backend") or "tmux"
        window = meta.get("window") or ""
        ep_res = subprocess.run(
            [
                "bash",
                "-c",
                '. "$1/fm-backend.sh"; fm_backend_agent_alive "$2" "$3"',
                "_",
                str(BIN_DIR),
                backend,
                window,
            ],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        endpoint_alive = ep_res.stdout.strip() if ep_res.returncode == 0 else "unknown"

        status_path = state_dir / f"{task_id}.status"
        last_epoch: int | None = None
        declared_wait = False
        open_decisions = False
        if status_path.is_file() and not status_path.is_symlink():
            try:
                lines = status_path.read_text(encoding="utf-8", errors="replace").splitlines()
                if lines:
                    m_ep = re.search(r"\[at=([0-9]+)\]", lines[-1])
                    if m_ep:
                        last_epoch = int(m_ep.group(1))
                    else:
                        last_epoch = int(status_path.stat().st_mtime)
                sd_res = subprocess.run(
                    [
                        "bash",
                        "-c",
                        '. "$1/fm-status-decision-lib.sh"; '
                        'd=$(status_declared_wait_line "$2" 2>/dev/null || true); '
                        'status_is_paused_or_captain_held "$d" && echo wait=1 || echo wait=0; '
                        'o=$(status_open_decisions "$2" "$3" 2>/dev/null || true); '
                        '[ -n "$o" ] && echo open=1 || echo open=0',
                        "_",
                        str(BIN_DIR),
                        str(status_path),
                        meta.get("kind") or "ship",
                    ],
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                declared_wait = "wait=1" in sd_res.stdout
                open_decisions = "open=1" in sd_res.stdout
            except OSError:
                pass

        inbox_dir = state_dir / f"{task_id}.inbox"
        has_inbox = inbox_dir.is_dir() and any(p.name.endswith(".msg") for p in inbox_dir.iterdir())

        hold_bin = BIN_DIR / "fm-captain-hold.sh"
        has_open_hold = False
        frozen_reason: str | None = None
        if hold_bin.is_file():
            hr = subprocess.run(
                [str(hold_bin), "open", task_id],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            has_open_hold = hr.returncode != 1
            fr = subprocess.run(
                [str(hold_bin), "frozen", task_id],
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if fr.returncode == 0:
                frozen_reason = fr.stdout.strip() or "project frozen"
            elif fr.returncode not in (0, 1):
                frozen_reason = fr.stderr.strip() or "freeze state unreadable"

        if last_epoch is None and (state_dir / f"{task_id}.meta").exists():
            with contextlib.suppress(OSError):
                last_epoch = int((state_dir / f"{task_id}.meta").stat().st_mtime)

        return TaskRuntimeFacts(
            crew_state=crew_state,
            busy_state=busy_state,
            endpoint_alive=endpoint_alive,
            last_evidence_epoch=last_epoch,
            declared_wait=declared_wait,
            has_unhandled_inbox=has_inbox,
            has_open_hold=has_open_hold,
            project_frozen_reason=frozen_reason,
            open_decisions=open_decisions,
        )

    def launch_agents_in_roots(self, roots: Sequence[Path]) -> Sequence[LaunchAgentHit]:
        la_dir = Path(
            os.environ.get("FM_LAUNCH_AGENTS_DIR")
            or os.environ.get("FM_LAUNCHAGENTS_DIR_OVERRIDE")
            or (Path.home() / "Library" / "LaunchAgents")
        )
        if not la_dir.is_dir():
            return ()
        norm_roots = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
        loaded_labels: dict[str, int | None] = {}
        lc = shutil.which("launchctl")
        if lc:
            res = subprocess.run([lc, "list"], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
            if res.returncode == 0:
                for ln in res.stdout.splitlines()[1:]:
                    cols = ln.split("\t")
                    if len(cols) >= 3:
                        pid_val = int(cols[0]) if cols[0].isdigit() else None
                        loaded_labels[cols[2].strip()] = pid_val

        hits: list[LaunchAgentHit] = []
        for plist in sorted(la_dir.iterdir()):
            if not plist.name.endswith(".plist"):
                continue
            is_nm_daemon = plist.name.startswith("com.kunchenguid.no-mistakes.daemon.")
            is_sym = os.path.islink(plist)
            doc = self._read_plist_json(plist)
            if doc is None:
                if is_nm_daemon and is_sym:
                    # fm-guard: nm-launch-agent-unloaded-first
                    raise CustodyRefusal(
                        "nm-launch-agent-unloaded-first",
                        "unreadable-launch-agent-symlink",
                        f"REFUSED: no-mistakes launch agent plist {plist} is a symbolic link whose target cannot be read or parsed",
                        raw_verbatim=f"REFUSED: no-mistakes launch agent plist {plist} is a symbolic link to {os.readlink(plist)} whose target cannot be read or parsed, so whether its agent is rooted in this copy cannot be decided; teardown neither unloads nor archives it and keeps the copy.",
                    )
                continue
            label = str(doc.get("Label") or plist.stem)
            if is_nm_daemon and not is_sym and label != plist.stem:
                continue
            pargs = doc.get("ProgramArguments")
            if is_nm_daemon and isinstance(pargs, list):
                # Fix 3: check `daemon run --root <path>` on private no-mistakes agents
                for i in range(max(0, len(pargs) - 3)):
                    if pargs[i] == "daemon" and pargs[i + 1] == "run" and pargs[i + 2] == "--root" and isinstance(pargs[i + 3], str):
                        rpath = pargs[i + 3]
                        if not rpath.startswith("/"):
                            continue
                        canon_r = str(canonical_dir(rpath) or normalize_nonexistent_path(rpath))
                        if any(is_at_or_under(canon_r, nr) for nr in norm_roots):
                            hits.append(LaunchAgentHit(label=label, plist_path=str(plist), loaded=(label in loaded_labels), pid=loaded_labels.get(label), root_path=canon_r))
                continue
            candidate_paths: list[str] = []
            wd = doc.get("WorkingDirectory")
            if isinstance(wd, str):
                candidate_paths.append(wd)
            prog = doc.get("Program")
            if isinstance(prog, str):
                candidate_paths.append(prog)
            if isinstance(pargs, list):
                candidate_paths.extend(str(x) for x in pargs if isinstance(x, str))
            overlaps = False
            matched_root: str | None = None
            for cp in candidate_paths:
                if cp.startswith("/"):
                    ccp = str(canonical_dir(cp) or normalize_nonexistent_path(cp))
                    if any(is_at_or_under(ccp, nr) for nr in norm_roots):
                        overlaps = True
                        matched_root = ccp
                        break
            if overlaps and label in loaded_labels:
                hits.append(
                    LaunchAgentHit(
                        label=label,
                        plist_path=str(plist),
                        loaded=True,
                        pid=loaded_labels[label],
                        root_path=matched_root,
                    )
                )
        return tuple(hits)

    @staticmethod
    def _read_plist_json(plist: Path) -> dict[str, Any] | None:
        plutil = Path("/usr/bin/plutil") if Path("/usr/bin/plutil").exists() else shutil.which("plutil")
        if plutil:
            res = subprocess.run(
                [str(plutil), "-convert", "json", "-o", "-", str(plist)],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode == 0:
                try:
                    data = json.loads(res.stdout)
                    return data if isinstance(data, dict) else None
                except ValueError:
                    return None
        try:
            # Follow valid symlinks so symlinked LaunchAgent plists are inspected by target content.
            text = plist.read_text(encoding="utf-8", errors="replace")
            doc: dict[str, Any] = dict(re.findall(r"<key>([^<]+)</key>\s*<string>([^<]*)</string>", text))
            arr_m = re.search(r"<key>ProgramArguments</key>\s*<array>(.*?)</array>", text, re.S)
            if arr_m:
                doc["ProgramArguments"] = re.findall(r"<string>([^<]*)</string>", arr_m.group(1))
            return doc if doc else None
        except OSError:
            return None

    @staticmethod
    def _nm_field(text: str, key: str) -> str:
        m = re.search(rf"(?m)^[ \t]*{re.escape(key)}:[ \t]*(.+?)[ \t]*$", text)
        if not m:
            return ""
        val = m.group(1).strip()
        if (val.startswith('"') and val.endswith('"')) or (val.startswith("'") and val.endswith("'")):
            val = val[1:-1]
        return val

    @staticmethod
    def _nm_progress_bounds() -> tuple[int, int]:
        def _pos_int(raw: str | None) -> int | None:
            if not raw or not raw.isdigit():
                return None
            val = int(raw)
            return val if val > 0 else None

        quiet_secs = _pos_int(os.environ.get("FM_DURATION_NO_PROGRESS_SECS")) or 900
        stall_secs = (
            _pos_int(os.environ.get("FM_TEARDOWN_NM_STALL_SECS"))
            or _pos_int(os.environ.get("NM_TEARDOWN_STALL_SECS"))
            or _pos_int(os.environ.get("FM_NM_READ_STALL_SECS"))
            or quiet_secs
        )
        return quiet_secs, stall_secs

    @staticmethod
    def _run_nm_keep_going(
        cmd: Sequence[str],
        *,
        cwd: Path,
        stall_secs: int,
        quiet_secs: int,
        task_id: str | None = None,
        merge_stderr: bool = False,
        input_text: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        dur = BIN_DIR / "fm-duration.py"
        full_cmd = [sys.executable, str(dur), "keep-going", str(stall_secs), "--", *cmd] if dur.is_file() else list(cmd)
        stop_evt = threading.Event()
        beat_thread: threading.Thread | None = None
        if task_id:
            every = max(1, quiet_secs // 10)

            def _beat() -> None:
                while not stop_evt.wait(every):
                    print(f"teardown: {task_id} is still waiting on a no-mistakes read", file=sys.stderr, flush=True)

            beat_thread = threading.Thread(target=_beat, daemon=True)
            beat_thread.start()
        try:
            return subprocess.run(
                full_cmd,
                cwd=str(cwd),
                input=input_text,
                stdin=None if input_text is not None else subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT if merge_stderr else subprocess.PIPE,
                text=True,
                check=False,
            )
        finally:
            if beat_thread is not None:
                stop_evt.set()
                # measured: value=1.0 date=2026-12-01 host=Mac-Studio.local margin=100 (stop_evt wakes Event.wait immediately; local thread join completes in <0.01s)
                beat_thread.join(timeout=1.0)

    @staticmethod
    def _record_nm_unknown(task_id: str, what: str, stall_secs: int, *, data_dir: Path | None) -> None:
        why = f"the no-mistakes daemon went silent (no output or CPU progress for {stall_secs}s), so {what}"
        print(f"warning: {why}; --force goes on with the no-mistakes run state unknown.", file=sys.stderr)
        os.environ["FM_NM_READ_STALLED"] = "1"
        eff_data = data_dir
        if eff_data is None:
            ov = os.environ.get("FM_DATA_OVERRIDE")
            eff_data = Path(ov) if ov else (Path(os.environ.get("FM_HOME") or ".") / "data")
        task_data = eff_data / task_id
        log_file = task_data / "no-mistakes-unknown.log"
        ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        try:
            if os.path.lexists(task_data) and task_data.is_symlink():
                raise OSError(f"{task_data} is a symlink")
            task_data.mkdir(parents=True, exist_ok=True)
            if os.path.lexists(log_file) and log_file.is_symlink():
                raise OSError(f"{log_file} is a symlink")
            with open(log_file, "a", encoding="utf-8") as fh:
                fh.write(f"{ts} forced teardown went on with the no-mistakes run state unknown: {why}\n")
            print(f"teardown: recorded the unknown no-mistakes run state in {log_file}", file=sys.stderr)
        except OSError:
            print(f"warning: could not record the unknown no-mistakes run state in {log_file}", file=sys.stderr)

    def conclude_parked_pipeline(
        self, copy: Path, task_id: str, force: bool, *, data_dir: Path | None = None
    ) -> None:
        # 1. Check whether an active/parked no-mistakes run is executing in SQLite DB.
        db_path = _nm_state_sqlite_path(copy)
        br = _git(copy, "symbolic-ref", "--quiet", "--short", "HEAD")
        branch = br.stdout.strip() if br.returncode == 0 else ""
        sql_timeout = float(os.environ.get("FM_NM_SQLITE_TIMEOUT", "2.0"))
        if branch and db_path.is_file():
            with contextlib.suppress(sqlite3.Error, ValueError):
                with contextlib.closing(sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=sql_timeout)) as db:
                    db.row_factory = sqlite3.Row
                    cols = {r[1] for r in db.execute("PRAGMA table_info(runs)")}
                    if {"id", "status", "branch"}.issubset(cols):
                        rows = db.execute(
                            "SELECT id, status FROM runs WHERE branch = ? ORDER BY created_at DESC LIMIT 5",
                            (branch,),
                        ).fetchall()
                        for row in rows:
                            st = str(row["status"] or "")
                            if st in ("pending", "running", "fixing", "ci") and not force:
                                # fm-guard: nm-run-stopped-first
                                raise CustodyRefusal(
                                    "nm-run-stopped-first",
                                    "active-pipeline-run",
                                    f"active no-mistakes run {row['id']} ({st}) is running for branch {branch}",
                                    remedy="Stop or conclude the active run before teardown.",
                                )

        # 2. Conclude the task's no-mistakes run via `no-mistakes axi status` + `axi abort --run`.
        nm_bin = shutil.which("no-mistakes")
        if not nm_bin or not copy.is_dir() or not branch:
            return
        quiet_secs, stall_secs = self._nm_progress_bounds()
        if os.environ.get("FM_NM_READ_STALLED") == "1":
            what_prev = f"whether a run for {task_id} in {copy} is parked is unknown"
            if not force:
                msg_u = f"UNKNOWN: the no-mistakes daemon went silent (no output or CPU progress for {stall_secs}s), so {what_prev}; nothing more was closed, retry teardown."
                # fm-guard: nm-run-stopped-first
                raise CustodyRefusal("nm-run-stopped-first", "nm-status-timeout", msg_u, exit_code=75, retryable_busy=True, raw_verbatim=msg_u)
            self._record_nm_unknown(task_id, what_prev, stall_secs, data_dir=data_dir)
            return

        head_res = _git(copy, "rev-parse", "--verify", "HEAD^{commit}")
        head_sha = head_res.stdout.strip() if head_res.returncode == 0 else ""
        st_res = self._run_nm_keep_going(
            [nm_bin, "axi", "status"],
            cwd=copy,
            stall_secs=stall_secs,
            quiet_secs=quiet_secs,
            task_id=task_id,
        )
        if st_res.returncode == 124:
            what_st = f"whether a run for {task_id} in {copy} is parked is unknown"
            if not force:
                msg_st = f"UNKNOWN: the no-mistakes daemon went silent (no output or CPU progress for {stall_secs}s), so {what_st}; nothing more was closed, retry teardown."
                # fm-guard: nm-run-stopped-first
                raise CustodyRefusal(
                    "nm-run-stopped-first",
                    "nm-status-timeout",
                    msg_st,
                    exit_code=75,
                    retryable_busy=True,
                    raw_verbatim=msg_st,
                )
            self._record_nm_unknown(task_id, what_st, stall_secs, data_dir=data_dir)
            return
        if st_res.returncode != 0 or not st_res.stdout.strip():
            return
        out = st_res.stdout
        run_id = self._nm_field(out, "id")
        run_branch = self._nm_field(out, "branch")
        run_head = self._nm_field(out, "head")
        outcome = self._nm_field(out, "outcome")
        status = self._nm_field(out, "status")
        if not run_id or run_branch != branch or outcome or not status:
            return
        if status in ("completed", "failed", "cancelled", "passed", "checks-passed", "running", "fixing", "ci"):
            return
        head_ok = bool(head_sha and run_head and (run_head == head_sha or run_head.startswith(head_sha) or head_sha.startswith(run_head)))
        if not head_ok:
            if not run_head or _git(copy, "rev-parse", "--verify", "--quiet", f"{run_head}^{{commit}}").returncode == 0:
                return
            runs_limit = os.environ.get("FM_TEARDOWN_NM_RUNS_LIMIT") or "200"
            lr = self._run_nm_keep_going(
                [nm_bin, "runs", "--limit", runs_limit],
                cwd=copy,
                stall_secs=stall_secs,
                quiet_secs=quiet_secs,
                task_id=task_id,
            )
            if lr.returncode == 124:
                what_lr = f"whether run {run_id} for {task_id} owns this copy is unknown"
                if not force:
                    msg_lr = f"UNKNOWN: the no-mistakes daemon went silent (no output or CPU progress for {stall_secs}s), so {what_lr}; nothing more was closed, retry teardown."
                    # fm-guard: nm-run-stopped-first
                    raise CustodyRefusal(
                        "nm-run-stopped-first",
                        "nm-runs-timeout",
                        msg_lr,
                        exit_code=75,
                        retryable_busy=True,
                        raw_verbatim=msg_lr,
                    )
                self._record_nm_unknown(task_id, what_lr, stall_secs, data_dir=data_dir)
                return
            if not any(branch in ln and run_head[:8] in ln and "running" in ln for ln in lr.stdout.splitlines()):
                return
        awaiting = bool(re.search(r"(?m)^[ \t]*(awaiting_agent|gate):", out))
        if status not in ("awaiting_approval", "fix_review") and not awaiting:
            return

        print(f"teardown: no-mistakes run for {task_id} is parked at a gate; aborting before the worker is removed", file=sys.stderr)
        abort_timeout = float(os.environ.get("NM_TEARDOWN_TIMEOUT") or "30")
        with contextlib.suppress(subprocess.TimeoutExpired):
            subprocess.run(
                [nm_bin, "axi", "abort", "--run", run_id],
                cwd=str(copy),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=abort_timeout,
                check=False,
            )
        chk = self._run_nm_keep_going(
            [nm_bin, "axi", "status", "--run", run_id],
            cwd=copy,
            stall_secs=stall_secs,
            quiet_secs=quiet_secs,
            task_id=task_id,
            merge_stderr=True,
        )
        if chk.returncode == 124:
            what_chk = f"whether run {run_id} for {task_id} stopped after the abort is unknown"
            if not force:
                msg_chk = f"UNKNOWN: the no-mistakes daemon went silent (no output or CPU progress for {stall_secs}s), so {what_chk}; nothing more was closed, retry teardown."
                # fm-guard: nm-run-stopped-first
                raise CustodyRefusal(
                    "nm-run-stopped-first",
                    "nm-verify-timeout",
                    msg_chk,
                    exit_code=75,
                    retryable_busy=True,
                    raw_verbatim=msg_chk,
                )
            self._record_nm_unknown(task_id, what_chk, stall_secs, data_dir=data_dir)
            return
        merged_out = chk.stdout.strip()
        chk_id = self._nm_field(chk.stdout, "id")
        chk_out = self._nm_field(chk.stdout, "outcome")
        if chk.returncode == 0 and chk_id == run_id and chk_out in (
            "cancelled",
            "failed",
            "passed",
            "checks-passed",
            "passed-with-override",
            "passed-with-skips",
        ):
            return
        if merged_out == f'error: "run \\"{run_id}\\" not found"':
            return
        # fm-guard: nm-run-stopped-first
        raise CustodyRefusal(
            "nm-run-stopped-first",
            "parked-run-not-stopped",
            f"REFUSED: no-mistakes run for {task_id} is still parked after axi abort; confirm it stopped (no-mistakes axi status) or abort it manually (no-mistakes axi abort --run <id>) before retrying teardown.",
            raw_verbatim=f"REFUSED: no-mistakes run for {task_id} is still parked after axi abort; confirm it stopped (no-mistakes axi status) or abort it manually (no-mistakes axi abort --run <id>) before retrying teardown.",
        )


class VernantGovernanceAdapter:
    """Production ProjectGovernancePort driving Vernant's scripts/git-stability/*.py."""

    @staticmethod
    def _stores(project: Path, state_dir: Path | None = None) -> tuple[Path, Path, Path]:
        res = _git(project, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if res.returncode != 0:
            raise CustodyUnaskedError(f"cannot resolve git common dir for {project}")
        common = Path(res.stdout.strip()).resolve()
        default = Path(f"/tmp/vernant-codex-hooks-{os.getuid()}")
        hook_state = Path(state_dir or os.environ.get("CODEX_HOOK_STATE_DIR") or default)
        durable = Path(os.environ.get("WORKTREE_LIFECYCLE_STORE_DIR") or (common / "vernant-worktree-lifecycle"))
        if "WORKTREE_LIFECYCLE_STORE_DIR" not in os.environ and hook_state.resolve() != default.resolve():
            durable = hook_state / "worktree-lifecycle"
        return common, durable, hook_state / "worktree-lifecycle"

    @classmethod
    def slot_record_paths(cls, project: Path, copy: Path, state_dir: Path | None = None) -> tuple[Path, Path]:
        _, durable, legacy = cls._stores(project, state_dir)
        name = hashlib.sha256(os.fsencode(os.path.realpath(copy))).hexdigest()[:16] + ".json"
        return durable / name, legacy / name

    def is_governed(self, project: Path, copy: Path) -> bool:
        if (copy / "scripts" / "git-stability" / "provision_existing_slot.py").is_file():
            return True
        if (project / "scripts" / "git-stability" / "provision_existing_slot.py").is_file():
            return True
        try:
            durable, legacy = self.slot_record_paths(project, copy)
            return os.path.lexists(durable) or os.path.lexists(legacy)
        except CustodyUnaskedError:
            return False

    @staticmethod
    def _python_for(project: Path) -> str:
        override = os.environ.get("FM_TEARDOWN_VERNANT_PYTHON")
        if override:
            return override
        venv_py = project / ".venv" / "bin" / "python"
        if venv_py.is_file():
            return str(venv_py)
        return sys.executable

    @staticmethod
    def _trace_primary_closure(root: Path, entry: Path) -> list[str]:
        seen: set[Path] = set()
        queue: list[Path] = [entry]
        real_root = root.resolve()

        def _inside_root(candidate: Path) -> bool:
            try:
                return os.path.commonpath([str(real_root), str(candidate.resolve())]) == str(real_root)
            except OSError:
                return False

        def _ancestor_inits(fpath: Path) -> None:
            anc = fpath.parent
            while _inside_root(anc) and anc.resolve() != real_root:
                init_p = anc / "__init__.py"
                if init_p.is_file() and init_p not in seen:
                    queue.append(init_p)
                anc = anc.parent

        def _candidates(mod: str, base_dir: Path) -> Iterable[Path]:
            parts = mod.split(".")
            for start in (base_dir, real_root):
                stem = start.joinpath(*parts)
                yield Path(f"{stem}.py")
                yield stem / "__init__.py"

        while queue:
            cur = queue.pop()
            if cur in seen:
                continue
            seen.add(cur)
            _ancestor_inits(cur)
            try:
                tree = ast.parse(cur.read_text(encoding="utf-8"))
            except (OSError, SyntaxError, UnicodeDecodeError) as exc:
                raise CustodyRefusal(
                    "slot-provision-attestation",
                    "primary-provisioner-unreadable",
                    f"error: slot provisioner source is not the primary clone's current main: {cur.relative_to(real_root)} unreadable ({exc})",
                ) from exc
            abs_names: list[str] = []
            rel_imports: list[tuple[Path, str, list[str]]] = []
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    abs_names.extend(alias.name for alias in node.names)
                elif isinstance(node, ast.ImportFrom):
                    if not node.level and node.module:
                        abs_names.append(node.module)
                        abs_names.extend(f"{node.module}.{alias.name}" for alias in node.names)
                    elif node.level:
                        pkg = cur.parent
                        for _ in range(node.level - 1):
                            pkg = pkg.parent
                        rel_imports.append((pkg, node.module or "", [alias.name for alias in node.names]))
            for nm in abs_names:
                for cand in _candidates(nm, cur.parent):
                    if cand.is_file() and _inside_root(cand):
                        queue.append(cand)
                        break
            for pkg, mod, imported in rel_imports:
                targets = ([mod] if mod else []) + [f"{mod}.{nm}" if mod else nm for nm in imported]
                for tgt in targets:
                    stem = pkg.joinpath(*tgt.split("."))
                    for cand in (Path(f"{stem}.py"), stem / "__init__.py"):
                        if cand.is_file() and _inside_root(cand):
                            queue.append(cand)
                            break

        ordered: list[str] = []
        seen_rel: set[str] = set()
        for p in sorted(seen, key=lambda x: str(x)):
            anc = p.parent
            inits: list[Path] = []
            while _inside_root(anc) and anc.resolve() != real_root:
                init_p = anc / "__init__.py"
                if init_p.is_file():
                    inits.append(init_p)
                anc = anc.parent
            for item in [*reversed(inits), p]:
                rel = item.resolve().relative_to(real_root).as_posix()
                if rel not in seen_rel:
                    seen_rel.add(rel)
                    ordered.append(rel)
        return ordered

    @staticmethod
    def _fingerprint_tree(root: Path) -> dict[str, tuple[str, int, int]]:
        snap: dict[str, tuple[str, int, int]] = {}
        for dirpath, _dirnames, filenames in os.walk(root):
            for fn in filenames:
                fp = Path(dirpath) / fn
                st = os.lstat(fp)
                digest = hashlib.sha256(fp.read_bytes()).hexdigest()
                snap[fp.relative_to(root).as_posix()] = (digest, st.st_ino, int(st.st_ctime_ns))
        return snap

    @classmethod
    def _export_primary_provisioner(cls, project: Path) -> tuple[Path, Path, Path, dict[str, tuple[str, int, int]]]:
        cdir = _git(project, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if cdir.returncode != 0 or not cdir.stdout.strip():
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "provisioner-unreadable",
                "error: slot provisioner source is not the primary clone's current main: the project's repository is unreadable",
            )
        primary = Path(cdir.stdout.strip()).parent
        top = _git(primary, "rev-parse", "--show-toplevel")
        entry = primary / "scripts" / "git-stability" / "provision_existing_slot.py"
        if top.returncode != 0 or top.stdout.strip() != str(primary) or not entry.is_file():
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "provisioner-missing",
                f"error: slot provisioner source is not the primary clone's current main: {primary} is not a checkout holding the provisioner",
            )
        def_br = default_branch(primary)
        tip_res = _git(primary, "rev-parse", "--verify", "--quiet", f"refs/heads/{def_br}^{{commit}}")
        tip = tip_res.stdout.strip()
        if tip_res.returncode != 0 or not tip:
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "provisioner-tip-unreadable",
                "error: slot provisioner source is not the primary clone's current main: the default branch tip cannot be read",
            )
        closure = cls._trace_primary_closure(primary, entry)
        for rel in closure:
            wt_hash = _git(primary, "hash-object", "--", rel).stdout.strip()
            tip_hash = _git(primary, "rev-parse", "--verify", "--quiet", f"{tip}:{rel}").stdout.strip()
            if not wt_hash or wt_hash != tip_hash:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal(
                    "slot-provision-attestation",
                    "primary-provisioner-mismatch",
                    f"error: slot provisioner source is not the primary clone's current main: {rel} differs from {def_br}'s tip in {primary}",
                )
        export_dir = Path(tempfile.mkdtemp(prefix="fm-slot-export."))
        pycache_dir = Path(tempfile.mkdtemp(prefix="fm-slot-pycache."))
        try:
            os.chmod(export_dir, 0o700)
            for rel in closure:
                blob = _git_bytes(primary, "show", f"{tip}:{rel}")
                if blob.returncode != 0:
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "primary-provisioner-export-failed",
                        f"error: slot provisioner source is not the primary clone's current main: {rel} could not be exported from {def_br}'s tip",
                    )
                dest = export_dir / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(blob.stdout)
            for dp, dns, fns in os.walk(export_dir, topdown=False):
                for fn in fns:
                    os.chmod(Path(dp) / fn, 0o444)
                for dn in dns:
                    os.chmod(Path(dp) / dn, 0o555)
            snap = cls._fingerprint_tree(export_dir)
        except Exception:
            for dp, dns, fns in os.walk(export_dir, topdown=True):
                with contextlib.suppress(OSError):
                    os.chmod(dp, 0o700)
                for fn in fns:
                    with contextlib.suppress(OSError):
                        os.chmod(Path(dp) / fn, 0o600)
            shutil.rmtree(export_dir, ignore_errors=True)
            shutil.rmtree(pycache_dir, ignore_errors=True)
            raise
        return export_dir, pycache_dir, export_dir / "scripts" / "git-stability" / "provision_existing_slot.py", snap

    def provision_slot(self, spec: ProvisionSlotSpec) -> ProvisionAttestation:
        _governed_slot_check_copy(spec.project, spec.copy)
        script = spec.copy / "scripts" / "git-stability" / "provision_existing_slot.py"
        export_dir: Path | None = None
        pycache_dir: Path | None = None
        pre_snap: dict[str, tuple[str, int, int]] | None = None
        extra_pyargs: list[str] = []
        if not script.is_file():
            if not spec.relaunch_primary_allowed:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal(
                    "slot-provision-attestation",
                    "provisioner-missing",
                    f"slot provisioner is missing from assigned copy {spec.copy}",
                    remedy="Use a base branch carrying scripts/git-stability/provision_existing_slot.py.",
                )
            export_dir, pycache_dir, script, pre_snap = self._export_primary_provisioner(spec.project)
            extra_pyargs = ["-X", f"pycache_prefix={pycache_dir}"]
        try:
            if _git(spec.copy, "check-ref-format", "--branch", spec.branch).returncode != 0:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "invalid-branch", f"invalid branch {spec.branch!r}")
            old_branch = _git(spec.copy, "branch", "--show-current").stdout.strip()
            old_head = _git(spec.copy, "rev-parse", "--verify", "HEAD").stdout.strip()
            if not old_head:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "unreadable-head", f"cannot read HEAD in {spec.copy}")
            if spec.source_ref:
                if not spec.source_ref.startswith("refs/heads/") or _git(spec.copy, "check-ref-format", spec.source_ref).returncode != 0:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal("slot-provision-attestation", "invalid-source-ref", "error: invalid qualified local-default ref")
                base = _git(spec.copy, "rev-parse", "--verify", "--quiet", f"{spec.base_sha or ''}^{{commit}}").stdout.strip()
                anc = _git(spec.copy, "merge-base", "--is-ancestor", base, old_head) if base else None
                if not spec.base_sha or base != spec.base_sha or anc is None or anc.returncode != 0:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "invalid-local-default-base",
                        "error: selected local-default baseline is not an immutable ancestor of the task; no manifest was changed",
                    )
            else:
                if spec.source_kind == "reconciled-successor":
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "missing-reconciled-evidence",
                        "error: a reconciled-successor slot source needs its source ref, declaration and evidence identities",
                    )
                mb = _git(spec.copy, "merge-base", "origin/main", "HEAD")
                if mb.returncode != 0 or not mb.stdout.strip():
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "merge-base-missing",
                        "slot provisioning requires a resolvable merge-base with origin/main; no manifest was changed",
                    )
                base = mb.stdout.strip()

            if old_branch != spec.branch:
                br_res = _git(spec.copy, "rev-parse", "--verify", "--quiet", f"refs/heads/{spec.branch}^{{commit}}")
                if br_res.returncode == 0:
                    if br_res.stdout.strip() != old_head:
                        # fm-guard: slot-provision-attestation
                        raise CustodyRefusal(
                            "slot-provision-attestation",
                            "branch-head-mismatch",
                            f"error: existing task branch {spec.branch} is not at the assigned copy's HEAD; refusing to reset or overwrite it",
                        )
                    co = _git(spec.copy, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", spec.branch, "--")
                else:
                    co = _git(spec.copy, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "-b", spec.branch, "--")
                if co.returncode != 0:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "branch-checkout-failed",
                        f"cannot check out {spec.branch} in {spec.copy}: {co.stderr.strip()}",
                    )
            if spec.prepared_head_file is not None:
                _atomic_write_text(spec.prepared_head_file, f"{old_head}\n", mode=0o600)

            args = [
                self._python_for(spec.project),
                *extra_pyargs,
                str(script),
                "--repo-root",
                str(spec.project),
                "--worktree-path",
                str(spec.copy),
                "--owner-id",
                spec.task_id,
                "--branch",
                spec.branch,
                "--base-sha",
                base,
            ]
            if spec.source_ref:
                if spec.source_kind == "reconciled-successor":
                    if not spec.source_declaration_sha256 or not spec.source_evidence_sha256:
                        # fm-guard: slot-provision-attestation
                        raise CustodyRefusal(
                            "slot-provision-attestation",
                            "missing-reconciled-evidence",
                            "error: a reconciled-successor slot source needs its source ref, declaration and evidence identities",
                        )
                    args.extend(
                        [
                            "--base-source",
                            "reconciled-successor",
                            "--source-declaration-sha256",
                            spec.source_declaration_sha256,
                            "--source-evidence-sha256",
                            spec.source_evidence_sha256,
                        ]
                    )
                else:
                    args.extend(["--base-source", "local-default"])
            for p in spec.owned_paths:
                args.extend(["--owned-path", p])
            env = os.environ.copy()
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            bound = _locked_allocation_timeout()
            try:
                res = _run_group_bounded(args, cwd=str(spec.project), env=env, timeout=bound)
            except subprocess.TimeoutExpired as exc:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal(
                    "slot-provision-attestation",
                    "provisioner-timeout",
                    f"slot provisioner timed out after {bound:g}s for task {spec.task_id}; no agent or ship transition admitted",
                ) from exc
            if export_dir is not None and pre_snap is not None:
                if self._fingerprint_tree(export_dir) != pre_snap:
                    if spec.report_path:
                        _atomic_write_text(spec.report_path, '{"state": "BLOCKED", "reason": "provisioner_source_changed"}\n')
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "provisioner-source-changed",
                        "error: primary provisioner source changed during execution; blocked",
                    )
            if spec.report_path:
                _atomic_write_text(spec.report_path, res.stdout + res.stderr)
            if res.stdout or res.stderr:
                print(res.stdout + res.stderr, end="", file=sys.stderr)
            if res.returncode != 0:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal(
                    "slot-provision-attestation",
                    "provisioner-refused",
                    f"slot provisioner refused task {spec.task_id} (exit {res.returncode}); no agent or ship transition admitted",
                )
            try:
                report = json.loads(res.stdout)
            except ValueError as exc:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "invalid-report", f"invalid slot provisioner JSON: {exc}") from exc
            manifest_path = str(report.get("manifest_path") or "")
            if report.get("state") != "PASS" or not manifest_path:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "non-pass-state", f"provisioner did not attest PASS ({report!r})")
            try:
                manifest = json.loads(_read_regular_bytes(Path(manifest_path)).decode("utf-8"))
            except (OSError, ValueError) as exc:
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "manifest-unreadable", f"cannot validate written manifest {manifest_path}: {exc}") from exc
            common_dir = _git(spec.project, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.strip()
            exp_root = os.path.realpath(Path(common_dir).parent) if common_dir else os.path.realpath(spec.project)
            expected: dict[str, Any] = {
                "worktree_path": os.path.realpath(spec.copy),
                "owner_id": spec.task_id,
                "branch": spec.branch,
                "base_sha": base,
                "owned_paths": list(spec.owned_paths),
            }
            if spec.source_ref:
                expected["base_ref"] = spec.source_ref
                if report.get("base_source") != spec.source_kind:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "attestation-mismatch",
                        f"provisioner did not attest {spec.source_kind} source",
                    )
            if spec.source_kind == "reconciled-successor":
                expected["base_source"] = "reconciled-successor"
                expected["source_declaration_sha256"] = spec.source_declaration_sha256
                expected["source_evidence_sha256"] = spec.source_evidence_sha256
            for rec in (report, manifest):
                if "repo_root" in rec:
                    got_root = rec.get("repo_root")
                    if not isinstance(got_root, str) or (
                        os.path.realpath(got_root) != exp_root and os.path.realpath(got_root) != os.path.realpath(spec.project)
                    ):
                        # fm-guard: slot-provision-attestation
                        raise CustodyRefusal("slot-provision-attestation", "attestation-mismatch", "provisioner identity mismatch: repo_root")
                for key, want_v in expected.items():
                    got_v = rec.get(key)
                    if key == "owned_paths" and isinstance(got_v, list):
                        if sorted(got_v) != sorted(want_v):
                            # fm-guard: slot-provision-attestation
                            raise CustodyRefusal("slot-provision-attestation", "attestation-mismatch", f"provisioner identity mismatch: {key}")
                    elif key == "worktree_path" and isinstance(got_v, str):
                        if os.path.realpath(got_v) != want_v:
                            # fm-guard: slot-provision-attestation
                            raise CustodyRefusal("slot-provision-attestation", "attestation-mismatch", f"provisioner identity mismatch: {key}")
                    elif got_v != want_v:
                        # fm-guard: slot-provision-attestation
                        raise CustodyRefusal("slot-provision-attestation", "attestation-mismatch", f"provisioner identity mismatch: {key}")
            if manifest.get("lifecycle_state") != "worktree_active":
                # fm-guard: slot-provision-attestation
                raise CustodyRefusal("slot-provision-attestation", "attestation-mismatch", "manifest is not worktree_active")
            return ProvisionAttestation(
                status="PASS",
                manifest_path=manifest_path,
                base_sha=base,
                owned_paths=tuple(spec.owned_paths),
                prepared_head=old_head,
                raw=report,
            )
        finally:
            if export_dir is not None:
                for dp, _dns, fns in os.walk(export_dir, topdown=True):
                    with contextlib.suppress(OSError):
                        os.chmod(dp, 0o700)
                    for fn in fns:
                        with contextlib.suppress(OSError):
                            os.chmod(Path(dp) / fn, 0o600)
                shutil.rmtree(export_dir, ignore_errors=True)
            if pycache_dir is not None:
                shutil.rmtree(pycache_dir, ignore_errors=True)

    def retire_slot_manifest(
        self,
        project: Path,
        slot: Path,
        owner_id: str,
        branch: str,
        proof: LandedVerdict | None,
        keep_reason: str | None,
        state_dir: Path | None = None,
    ) -> None:
        durable, legacy = self.slot_record_paths(project, slot, state_dir)
        existing = [p for p in (durable, legacy) if os.path.lexists(p)]
        if not existing:
            return
        script = project / "scripts" / "git-stability" / "retire_slot_manifest.py"
        if not script.is_file():
            script = slot / "scripts" / "git-stability" / "retire_slot_manifest.py"
        if not script.is_file():
            print("warning: missing scripts/git-stability/retire_slot_manifest.py; lifecycle records unchanged")
            return
        source = durable if durable.exists() else legacy
        if keep_reason:
            print(f"{source.name} stayed: {keep_reason}")
            return
        try:
            rec_branch = json.loads(source.read_text(encoding="utf-8")).get("branch")
        except (OSError, ValueError):
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest-unreadable",
                f"slot manifest {source} cannot be parsed before retirement; branch preserved",
            )
        if not branch:
            print(f"{source.name} stayed: task records no branch")
            return
        if rec_branch != branch:
            print(f"{source.name} stayed: record names branch {rec_branch}; task records branch {branch}")
            return
        if proof is None or not proof.landed or proof.pr_record is None:
            print(f"{source.name} stayed: {proof.detail if proof else 'no Firstmate-recorded PR; landing unproven'}")
            return
        if not proof.pr_record.merged:
            print(f"{source.name} stayed: recorded PR is not MERGED; landing unproven")
            return
        proof_obj = {
            "pr_url": proof.pr_record.url,
            "merged_pr_head_sha": proof.pr_record.head_sha,
            "merge_commit_sha": proof.pr_record.merge_commit_sha,
        }
        hook_state = Path(state_dir or os.environ.get("CODEX_HOOK_STATE_DIR") or f"/tmp/vernant-codex-hooks-{os.getuid()}")
        with tempfile.TemporaryDirectory(prefix="fm-retire-proof-") as td:
            pf = Path(td) / "proof.json"
            pf.write_text(json.dumps(proof_obj) + "\n", encoding="utf-8")
            cmd = [
                self._python_for(project),
                str(script),
                "retire",
                "--slot-path",
                str(os.path.realpath(slot)),
                "--repo-root",
                str(os.path.realpath(project)),
                "--owner-id",
                owner_id,
                "--owner-branch",
                branch,
                "--proof-file",
                str(pf),
                "--state-dir",
                str(hook_state),
            ]
            res = subprocess.run(
                cmd,
                cwd=str(script.parents[2]),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
        if res.returncode != 0:
            detail_msg = (res.stdout or res.stderr).strip()
            if res.stdout.strip():
                print(res.stdout.strip())
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest-retire-refused",
                f"Vernant retirement exited {res.returncode}: {detail_msg}; resolve reason/next_step above; branch preserved",
            )
        try:
            rep = json.loads(res.stdout)
        except ValueError as exc:
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest-retire-invalid",
                f"entry point did not return JSON retirement attestation ({exc}); branch preserved",
            ) from exc
        if rep.get("status") not in ("retired", "already_retired"):
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest-retire-unattested",
                "entry point did not attest retirement; branch preserved",
            )
        still = [str(p) for p in (durable, legacy) if os.path.lexists(p)]
        if still:
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest-stayed-active",
                f"entry point returned success but active record remains ({', '.join(still)}); branch preserved",
            )

    def _closeout_script(self, clone: Path) -> Path:
        return clone / "scripts" / "git-stability" / "closeout_pr.py"

    @staticmethod
    def _closeout_python(clone: Path) -> str:
        return os.environ.get("FM_TEARDOWN_VERNANT_PYTHON") or str(clone / ".venv" / "bin" / "python")

    @staticmethod
    def _missing_closeout_msg(script: Path, py: str) -> str:
        return f"Vernant's closeout driver {script} or its interpreter {py} is not available, so it cannot be released"

    def plan_closeout(self, clone: Path, copy: Path, timeout_secs: int) -> CloseoutPlan:
        script = self._closeout_script(clone)
        py = self._closeout_python(clone)
        if not script.is_file() or not os.access(py, os.X_OK):
            msg = self._missing_closeout_msg(script, py)
            return CloseoutPlan(False, "none", "missing", "missing-driver", msg)
        env = os.environ.copy()
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        try:
            res = subprocess.run(
                [py, str(script), "--cleanup-worktree", str(copy), "--plan"],
                cwd=str(clone),
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=timeout_secs if timeout_secs > 0 else None,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            msg = f"Vernant's closeout driver could not run ({exc})"
            return CloseoutPlan(False, "none", "refused", "driver-exec-failed", msg)
        data = _parse_single_json_dict(res.stdout) or {}
        allowed = res.returncode == 0 and data.get("allowed") is True
        disp = str(data.get("ignored_payload_disposition") or "")
        retains = disp == "archive_then_retain_tree"
        reason = str(data.get("reason") or f"exit {res.returncode}")
        combined = (res.stdout + res.stderr).strip()
        detail = res.stderr.strip() or res.stdout.strip()
        return CloseoutPlan(
            eligible=allowed and not retains,
            action=str(data.get("action") or disp or "closeout"),
            verdict="allowed" if allowed else "refused",
            reason=reason,
            detail=combined or detail,
            retains_tree=retains,
            head_sha=str(data.get("head_sha") or ""),
            raw=data,
        )

    def execute_closeout(self, clone: Path, copy: Path) -> CloseoutOutcome:
        script = self._closeout_script(clone)
        py = self._closeout_python(clone)
        if not script.is_file() or not os.access(py, os.X_OK):
            msg = self._missing_closeout_msg(script, py)
            return CloseoutOutcome(False, "refused", "missing-driver", msg, False, (), {}, "", msg, 127)
        env = os.environ.copy()
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        try:
            res = subprocess.run(
                [py, str(script), "--cleanup-worktree", str(copy), "--execute-cleanup"],
                cwd=str(clone),
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
        except OSError as exc:
            msg = f"Vernant's closeout driver could not run ({exc})"
            return CloseoutOutcome(False, "refused", "driver-exec-failed", msg, False, (), {}, "", msg, 1)
        data = _parse_single_json_dict(res.stdout) or {}
        reason = str(data.get("reason") or "")
        retained = res.returncode == 3 and reason == "cleanup_ignored_payload_archived_tree_retained"
        archived = tuple(str(x) for x in data.get("archived_paths", ()) if isinstance(x, str))
        combined = res.stdout + (("\n" + res.stderr) if (res.stdout and not res.stdout.endswith("\n") and res.stderr) else res.stderr)
        if res.returncode == 0:
            return CloseoutOutcome(
                True,
                "released",
                reason or "released",
                res.stderr.strip() or res.stdout.strip(),
                False,
                archived,
                data,
                res.stdout,
                combined,
                res.returncode,
            )
        if retained:
            return CloseoutOutcome(
                False,
                "retained",
                reason,
                res.stderr.strip() or res.stdout.strip(),
                True,
                archived,
                data,
                res.stdout,
                combined,
                res.returncode,
            )
        return CloseoutOutcome(
            False,
            "refused",
            reason or f"exit-{res.returncode}",
            combined.strip(),
            False,
            archived,
            data,
            res.stdout,
            combined,
            res.returncode,
        )


# ---------------------------------------------------------------------------
# Test Fakes & CustodyPorts container
# ---------------------------------------------------------------------------


class FakeForgeAdapter:
    """In-memory ForgePort for deterministic unit testing."""

    def __init__(self, records: dict[tuple[str | None, str | None], PrRecord | Exception] | None = None) -> None:
        self.records: dict[tuple[str | None, str | None], PrRecord | Exception] = dict(records or {})
        self.calls: list[tuple[Path, str | None, str | None]] = []

    def read_pr(self, project: Path, target: str | None, branch: str | None) -> PrRecord | None:
        self.calls.append((project, target, branch))
        item = self.records.get((target, branch)) or self.records.get((target, None)) or self.records.get((None, branch))
        if isinstance(item, Exception):
            raise item
        return item


class FakeRuntimeAdapter:
    """Deterministic RuntimeObserverPort for #464, endpoint, LaunchAgent, and liveness tests."""

    def __init__(
        self,
        *,
        anchors: dict[tuple[str, str], EndpointAnchor] | None = None,
        processes: Sequence[ProcessEntry] | Exception = (),
        parents: dict[int, int] | None = None,
        liveness: dict[str, TaskRuntimeFacts] | None = None,
        launch_agents: Sequence[LaunchAgentHit] = (),
        active_runs: dict[str, str] | None = None,
        stopped: dict[tuple[str, str], tuple[bool, str]] | None = None,
        authorized_session: tuple[bool, str, str] | None = None,
    ) -> None:
        self.anchors = dict(anchors or {})
        self.processes = processes
        self.parents = dict(parents or {})
        self.liveness = dict(liveness or {})
        self.launch_agents = tuple(launch_agents)
        self.active_runs = dict(active_runs or {})
        self.stopped = dict(stopped or {})
        self.authorized_session = authorized_session or (True, "ok", "main")
        self.concluded: list[tuple[Path, str, bool]] = []

    def parent_map(self) -> dict[int, int]:
        return dict(self.parents)

    def endpoint_anchor(self, backend: str, target: str) -> EndpointAnchor:
        return self.anchors.get((backend, target), EndpointAnchor("absent", None, None, "fake-absent"))

    def is_endpoint_stopped(
        self, backend: str, target: str, worktree: Path | None = None, *, home: Path | None = None
    ) -> tuple[bool, str]:
        if (backend, target) in self.stopped:
            return self.stopped[(backend, target)]
        anc = self.endpoint_anchor(backend, target)
        if anc.state == "absent":
            return True, "missing-gone"
        return False, f"the endpoint {target} reads '{anc.state}'"

    def rerecord_authorized(self, state_dir: Path) -> tuple[bool, str, str]:
        return self.authorized_session

    def process_snapshot(self, roots: Sequence[Path], include_open_files: bool = False) -> Sequence[ProcessEntry]:
        if isinstance(self.processes, Exception):
            raise self.processes
        norm_roots = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
        out: list[ProcessEntry] = []
        for p in self.processes:
            candidate = p.held_path or p.cwd
            if candidate and any(is_at_or_under(candidate, nr) for nr in norm_roots):
                out.append(p)
        return tuple(out)

    def task_liveness(
        self, home: Path, task_id: str, *, state_dir: Path, data_dir: Path, config_dir: Path
    ) -> TaskRuntimeFacts:
        if task_id in self.liveness:
            return self.liveness[task_id]
        return TaskRuntimeFacts("unknown", "unknown", "unknown", None, False, False, False, None, False)

    def launch_agents_in_roots(self, roots: Sequence[Path]) -> Sequence[LaunchAgentHit]:
        return self.launch_agents

    def conclude_parked_pipeline(
        self, copy: Path, task_id: str, force: bool, *, data_dir: Path | None = None
    ) -> None:
        self.concluded.append((copy, task_id, force))
        if task_id in self.active_runs and not force:
            raise CustodyRefusal(
                "nm-run-stopped-first",
                "active-pipeline-run",
                f"active no-mistakes run {self.active_runs[task_id]} running",
            )


class FakeGovernanceAdapter:
    """In-memory ProjectGovernancePort for deterministic tests."""

    def __init__(
        self,
        *,
        governed: bool = False,
        plan: CloseoutPlan | None = None,
        outcome: CloseoutOutcome | None = None,
    ) -> None:
        self.governed = governed
        self.plan = plan or CloseoutPlan(True, "release", "allowed", "ok", "fake")
        self.outcome = outcome or CloseoutOutcome(True, "released", "ok", "fake")
        self.provisions: list[ProvisionSlotSpec] = []
        self.retires: list[tuple[Path, Path, str, str]] = []
        self.closeouts: list[tuple[Path, Path]] = []

    def is_governed(self, project: Path, copy: Path) -> bool:
        return self.governed

    def provision_slot(self, spec: ProvisionSlotSpec) -> ProvisionAttestation:
        self.provisions.append(spec)
        return ProvisionAttestation(
            status="PASS",
            manifest_path=str(spec.copy / ".fake-manifest.json"),
            base_sha=spec.base_sha or "0" * 40,
            owned_paths=spec.owned_paths,
        )

    def retire_slot_manifest(
        self,
        project: Path,
        slot: Path,
        owner_id: str,
        branch: str,
        proof: LandedVerdict | None,
        keep_reason: str | None,
        state_dir: Path | None = None,
    ) -> None:
        self.retires.append((project, slot, owner_id, branch))

    def plan_closeout(self, clone: Path, copy: Path, timeout_secs: int) -> CloseoutPlan:
        return self.plan

    def execute_closeout(self, clone: Path, copy: Path) -> CloseoutOutcome:
        self.closeouts.append((clone, copy))
        return self.outcome


@dataclass
class CustodyPorts:
    forge: ForgePort
    runtime: RuntimeObserverPort
    governance: ProjectGovernancePort
    clock: Callable[[], int] = field(default_factory=lambda: (lambda: int(time.time())))
    treehouse: _TreehouseRunner = field(default_factory=_TreehouseRunner)

    @classmethod
    def production(cls, clock: Callable[[], int] | None = None) -> CustodyPorts:
        def _default_clock() -> int:
            ov = os.environ.get("FM_CUSTODY_NOW_OVERRIDE")
            if ov and ov.isdigit():
                return int(ov)
            return int(time.time())

        return cls(
            forge=CliForgeAdapter(),
            runtime=HostRuntimeAdapter(),
            governance=VernantGovernanceAdapter(),
            clock=clock or _default_clock,
            treehouse=_TreehouseRunner(),
        )


# ---------------------------------------------------------------------------
# 5-Way Landed-Work Proof Engine
# ---------------------------------------------------------------------------


def _patch_ids_for_range(repo: Path, rev_range: str) -> tuple[bool, set[str], str]:
    """Compute normalized git patch-id --stable values for every non-merge commit in rev_range."""
    rev_res = _git(repo, "rev-list", "--no-merges", rev_range)
    if rev_res.returncode != 0:
        return False, set(), f"rev-list {rev_range} failed"
    commits = [c.strip() for c in rev_res.stdout.splitlines() if c.strip()]
    if not commits:
        return True, set(), ""
    pids: set[str] = set()
    for c in commits:
        diff_res = _git(repo, "diff-tree", "--no-commit-id", "-p", "--binary", c, text=False)
        if diff_res.returncode != 0:
            return False, set(), f"diff-tree {c} failed"
        if not diff_res.stdout:
            # Empty commit
            pids.add(f"empty:{c}")
            continue
        pid_res = subprocess.run(
            ["git", "patch-id", "--stable"],
            cwd="/",
            input=diff_res.stdout,
            env=_clean_git_env(),
            capture_output=True,
            check=False,
        )
        if pid_res.returncode != 0 or not pid_res.stdout.strip():
            return False, set(), f"patch-id failed for {c}"
        tok = pid_res.stdout.decode("utf-8", errors="replace").strip().split()[0]
        pids.add(tok)
    return True, pids, ""


def _merge_tree_isolated(copy: Path, left: str, right: str) -> subprocess.CompletedProcess[str]:
    objects = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", "objects")
    if objects.returncode != 0 or not objects.stdout.strip():
        return objects
    with tempfile.TemporaryDirectory(prefix="fm-merge-tree.") as quarantine:
        return subprocess.run(
            ["git", "-C", str(copy), "merge-tree", "--write-tree", left, right],
            env=_clean_git_env(
                {"GIT_OBJECT_DIRECTORY": quarantine, "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects.stdout.strip()}
            ),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )


def _prove_content_in_default(copy: Path, target_ref: str, head: str) -> tuple[bool, str, str | None]:
    """Prove via merge-tree --write-tree equality (no path-set or cherry heuristics). Returns (ok, detail, unasked)."""
    t_res = _git(copy, "rev-parse", "--verify", "--quiet", f"{target_ref}^{{tree}}")
    if t_res.returncode != 0 or not t_res.stdout.strip():
        return False, f"target ref {target_ref} not present locally", f"the content check could not resolve {target_ref}"
    default_tree = t_res.stdout.strip()
    mt = _merge_tree_isolated(copy, target_ref, head)
    if mt.returncode == 0:
        merged_tree = mt.stdout.splitlines()[0].strip() if mt.stdout.strip() else ""
        if merged_tree == default_tree:
            return True, f"merge-tree into {target_ref} equals {default_tree[:12]}", None
        return False, f"unlanded content delta remains against {target_ref}", None
    if mt.returncode == 1:
        return False, f"merge conflict between HEAD {head[:12]} and {target_ref}", None
    return False, f"merge-tree comparison failed for {target_ref}", "the content check could not compare with the default branch"


def _rebased_commits_are_in_pr_head(
    copy: Path, pr_head: str, current: str, default_ref: str | None
) -> tuple[bool, list[str]]:
    """Verify every commit in current not in pr_head or default_ref via patch-id (1-parent) or merge-tree (2-parent)."""
    has_def = bool(default_ref and _git(copy, "rev-parse", "--verify", "--quiet", f"{default_ref}^{{commit}}").returncode == 0)
    if has_def and default_ref:
        pr_range = _git(copy, "rev-list", "--no-merges", pr_head, "--not", default_ref, "--")
        cand_res = _git(copy, "rev-list", current, "--not", pr_head, default_ref, "--")
    else:
        mb = _git(copy, "merge-base", current, pr_head)
        if mb.returncode != 0 or not mb.stdout.strip():
            return False, []
        pr_range = _git(copy, "rev-list", "--no-merges", f"{mb.stdout.strip()}..{pr_head}", "--")
        cand_res = _git(copy, "rev-list", current, "--not", pr_head, "--")
    if pr_range.returncode != 0 or cand_res.returncode != 0:
        return False, []
    pr_commits = [c.strip() for c in pr_range.stdout.splitlines() if c.strip()]
    pr_pids: set[str] = set()
    for c in pr_commits:
        ok_p, pids, _ = _patch_ids_for_range(copy, f"{c}^..{c}" if _git(copy, "rev-parse", "--verify", "--quiet", f"{c}^").returncode == 0 else c)
        if ok_p:
            pr_pids.update(pids)
    candidates = [c.strip() for c in cand_res.stdout.splitlines() if c.strip()]
    if not candidates:
        return False, []
    unproven: list[str] = []
    for c in candidates:
        par = _git(copy, "rev-list", "--parents", "-n", "1", c)
        if par.returncode != 0:
            return False, []
        fields = par.stdout.strip().split()
        proven = False
        if len(fields) in (1, 2):
            diff_res = _git(copy, "show", "--pretty=medium", "--no-ext-diff", c, text=False)
            if diff_res.returncode == 0 and diff_res.stdout:
                pid_res = subprocess.run(
                    ["git", "patch-id", "--stable"],
                    cwd="/",
                    input=diff_res.stdout,
                    env=_clean_git_env(),
                    capture_output=True,
                    check=False,
                )
                if pid_res.returncode == 0 and pid_res.stdout.strip():
                    tok = pid_res.stdout.decode("utf-8", errors="replace").strip().split()[0]
                    proven = tok in pr_pids
        elif len(fields) == 3:
            tr = _git(copy, "rev-parse", "--verify", f"{c}^{{tree}}")
            mt = _merge_tree_isolated(copy, fields[1], fields[2])
            if tr.returncode == 0 and mt.returncode == 0 and mt.stdout.strip():
                proven = mt.stdout.splitlines()[0].strip() == tr.stdout.strip()
        if not proven:
            subj = _git(copy, "log", "-1", "--format=%h %s", c).stdout.strip() or c[:12]
            unproven.append(subj)
    return not unproven, unproven


_PIPELINE_SQLITE_PROBE_SCRIPT = r'''
import re
import sqlite3
import sys
from contextlib import closing
from pathlib import Path

database, branch, pr_url, pr_head, head, check_pr = sys.argv[1:7]
try:
    # measured: value=30 date=2026-12-01 host=Mac-Studio.local margin=300 (read-only local SQLite state.db connect and PRAGMA/SELECT complete in <0.1s; 30s bounds writer lock contention)
    with closing(sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True, timeout=30)) as db:
        cols = {r[1] for r in db.execute("PRAGMA table_info(runs)")}
        order_asc = "ORDER BY created_at, id" if "created_at" in cols else "ORDER BY rowid, id"
        order_desc = "ORDER BY created_at DESC" if "created_at" in cols else "ORDER BY rowid DESC"
        if "status" in cols and "id" in cols and branch:
            live_rows = db.execute(
                f"SELECT id, status FROM runs WHERE branch = ? {order_desc} LIMIT 10",
                (branch,),
            ).fetchall()
            if live_rows:
                st = "" if live_rows[0][1] is None else str(live_rows[0][1])
                if st in ("pending", "running", "fixing", "ci"):
                    rid_live = "" if live_rows[0][0] is None else str(live_rows[0][0])
                    print(f"busy|{rid_live}|{st}")
                    sys.exit(0)
        if check_pr == "1":
            needed = ("id", "pr_url", "submitted_head_sha", "last_pushed_sha")
            missing = [c for c in needed if c not in cols]
            if missing:
                print("missing-column|" + ",".join(missing))
                sys.exit(0)
            pr_rows = db.execute(
                f"SELECT id, submitted_head_sha, last_pushed_sha FROM runs WHERE pr_url = ? {order_asc}",
                (pr_url,),
            ).fetchall()
            for row in pr_rows:
                rid = "" if row[0] is None else str(row[0])
                if re.fullmatch(r"[A-Za-z0-9_-]+", rid):
                    sub = "" if row[1] is None else str(row[1])
                    push = "" if row[2] is None else str(row[2])
                    print("run|" + "|".join((rid, sub, push)))
            sys.exit(0)
        if "status" in cols and "id" in cols and branch:
            cur = db.execute(
                f"SELECT * FROM runs WHERE branch = ? {order_desc} LIMIT 10",
                (branch,),
            )
            b_rows = cur.fetchall()
            if b_rows:
                dcols = [d[0] for d in cur.description]
                row0 = dict(zip(dcols, b_rows[0]))
                if str(row0.get("status") or "") == "passed":
                    for col in ("submitted_input_sha", "head_sha", "input_sha"):
                        val = row0.get(col)
                        if val:
                            print(f"passed|{row0.get('id') or ''}|{val}")
                            break
except sqlite3.OperationalError as exc:
    msg = str(exc)
    if "locked" in msg.lower() or "busy" in msg.lower():
        print("busy_locked|")
    else:
        print("unreadable|" + msg.replace("\n", " "))
except (OSError, ValueError, sqlite3.Error) as exc:
    print("unreadable|" + str(exc).replace("\n", " "))
'''


def _prove_pipeline_submitted_input(
    copy: Path, pr_rec: PrRecord | None, branch: str | None, head: str
) -> tuple[str, str]:
    """Query <NM_HOME>/state.sqlite under CPU/output progress bounds. Returns (status, detail)."""
    db_path = _nm_state_sqlite_path(copy)
    if not db_path.is_file():
        return "unlanded", f"no no-mistakes state database at {db_path}"
    quiet_secs, stall_secs = HostRuntimeAdapter._nm_progress_bounds()
    py_bin = shutil.which("python3") or sys.executable
    check_pr = pr_rec is not None and pr_rec.merged and bool(pr_rec.url) and bool(pr_rec.head_sha)
    res = HostRuntimeAdapter._run_nm_keep_going(
        [
            py_bin,
            "-I",
            "-",
            str(db_path),
            branch or "",
            pr_rec.url if pr_rec else "",
            pr_rec.head_sha if pr_rec else "",
            head,
            "1" if check_pr else "0",
        ],
        cwd=copy,
        stall_secs=stall_secs,
        quiet_secs=quiet_secs,
        input_text=_PIPELINE_SQLITE_PROBE_SCRIPT,
    )
    if res.returncode != 0:
        return "silent", "the no-mistakes run record did not answer"
    reasons: list[str] = []
    runs = 0
    tied = 0
    for ln in res.stdout.splitlines():
        if not ln:
            continue
        kind, _, rest = ln.partition("|")
        if kind == "busy":
            rid_l, _, st_l = rest.partition("|")
            return "busy", f"pipeline run {rid_l} is still {st_l}"
        if kind == "busy_locked":
            return "silent", "the no-mistakes run record did not answer"
        if kind == "missing-column" and check_pr and pr_rec is not None:
            return (
                "unlanded",
                f"the no-mistakes run table in {db_path} is missing column(s) {rest}, so no run record ties this copy to {pr_rec.url}",
            )
        if kind == "unreadable":
            return "unreadable", f"sqlite3 read failed: {rest}"
        if kind == "run" and check_pr and pr_rec is not None:
            parts = rest.split("|", 2)
            rid = parts[0]
            submitted = parts[1] if len(parts) > 1 else ""
            pushed = parts[2] if len(parts) > 2 else ""
            runs += 1
            if not pushed:
                reasons.append(
                    f"run {rid} records no pushed head (last_pushed_sha), so it cannot be tied to the merged PR head {pr_rec.head_sha[:12]}"
                )
                continue
            if pushed != pr_rec.head_sha:
                reasons.append(
                    f"run {rid} pushed {pushed[:12]}, not the merged PR head {pr_rec.head_sha[:12]}"
                )
                continue
            tied += 1
            if not SHA_RE.match(submitted):
                reasons.append(
                    f"run {rid} records no input head (submitted_head_sha), so this copy's HEAD cannot be placed in what the run started from"
                )
                continue
            if submitted == head:
                return "landed", f"run {rid} started from {submitted[:12]} and pushed merged PR head {pr_rec.head_sha[:12]}"
            reasons.append(
                f"run {rid} started from {submitted[:12]}; this copy's HEAD {head[:12]} is not that head, so this copy is not the input the run started from"
            )
        if kind == "passed":
            rid_p, _, rec_sha = rest.partition("|")
            if rec_sha == head or _git(copy, "merge-base", "--is-ancestor", head, rec_sha).returncode == 0:
                return "landed", f"passed pipeline run {rid_p} submitted {rec_sha[:12]}"
    if check_pr and pr_rec is not None:
        if runs == 0:
            reasons.append(f"no no-mistakes run record names the merged PR {pr_rec.url}")
        elif tied == 0:
            reasons.append(f"no recorded run pushed the merged PR head {pr_rec.head_sha[:12]}")
        return "unlanded", "\n".join(reasons)
    return "unlanded", "no matching pipeline run record"


_RESTORED_BUNDLE_CACHE: set[tuple[str, str, tuple[str, ...]]] = set()


def _bundle_locally_only_tips(copy: Path, refs: Sequence[str]) -> list[str] | None:
    """Compute maximal locally-only commit tips reachable from refs using `git rev-list --stdin --children --not --remotes`."""
    if not refs:
        return []
    res = subprocess.run(
        ["git", "-C", str(copy), "rev-list", "--stdin", "--children", "--not", "--remotes"],
        input="\n".join(refs) + "\n",
        env=_clean_git_env(),
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        return None
    tips: list[str] = []
    for ln in res.stdout.splitlines():
        parts = ln.split()
        if len(parts) == 1:
            tips.append(parts[0])
    return tips


def _backlog_hold_matches_bundle(
    data_dir: Path,
    bundle_src: str,
    tips: Sequence[str],
    *,
    task_id: str = "",
    cleanup_recovery: str = "",
    by_path: bool = False,
) -> tuple[str, str | None, bool, bool]:
    """Return (status: 'found'|'other_question'|'unheld'|'done_row'|'absent'|'unreadable', hold_id, applies, row_exists_or_done).

    Delegates backlog query to `bin/fm-backlog-transition-lib.sh` so markdown / axiom / stubs match seamlessly.
    """
    if cleanup_recovery == "orca":
        return "absent", None, False, False
    script = r'''
set -u
BIN_D=$1
. "$BIN_D/fm-tasks-axi-lib.sh"
. "$BIN_D/fm-hold-reason-lib.sh"
. "$BIN_D/fm-backlog-transition-lib.sh"
DATA=$2
TASK_ID=$3
BY_PATH=$4
BUNDLE=$5
shift 5
CFG=${FM_CONFIG_OVERRIDE:-${DATA%/data}/config}
applies_rc=0
fm_backlog_transition_applies "$CFG" "$DATA" ship >/dev/null 2>&1 || applies_rc=$?
if [ "$applies_rc" -ne 0 ]; then
  [ "$applies_rc" -eq 1 ] && { printf 'EXEMPT\n'; exit 0; }
  printf 'UNREADABLE\n'
  exit 0
fi
held=0
if [ -n "$TASK_ID" ] && [ "$BY_PATH" != 1 ]; then
  FM_STATE_OVERRIDE=${FM_STATE_OVERRIDE:-${DATA%/data}/state} \
  FM_DATA_OVERRIDE=$DATA \
  FM_CONFIG_OVERRIDE=$CFG \
  "$BIN_D/fm-captain-hold.sh" open "$TASK_ID" >/dev/null 2>&1
  hrc=$?
  if [ "$hrc" -eq 0 ]; then
    held=1
  elif [ "$hrc" -ne 1 ]; then
    printf 'UNREADABLE\n'
    exit 0
  fi
fi
listed=$(fm_backlog_row_list "$DATA" --state held --fields hold_kind,hold_reason 2>/dev/null) || { printf 'UNREADABLE\n'; exit 0; }
match=$(printf '%s\n' "$listed" | fm_hold_reason_decode_stream toon | perl -MJSON::PP -e '
  use strict; use warnings;
  my ($bundle, @tips) = @ARGV;
  my $json = JSON::PP->new->allow_nonref;
  my (@names, $count, $declared, $match);
  my $parsed = 0;
  while (my $line = <STDIN>) {
    chomp $line;
    if ($line =~ /^count: (\d+)$/) { $count = $1; next; }
    if ($line =~ /^tasks\[(\d+)\]\{([^}]*)\}:$/) { $declared = $1; @names = split /,/, $2; next; }
    if ($line !~ /^  (.*)$/) { @names = (); next; }
    next unless @names;
    my @fields = $1 =~ /("(?:[^"\\]|\\.)*"|[^,]+)/g;
    exit 2 unless @fields == @names;
    $parsed++;
    my %row;
    @row{@names} = map { /^"/ ? $json->decode($_) : $_ } @fields;
    next if ($row{state} // "") eq "done" || ($row{hold_kind} // "") ne "captain";
    my $reason = $row{hold_reason} // "";
    next if index($reason, $bundle) < 0 || grep { index($reason, $_) < 0 } @tips;
    $match //= $row{id};
  }
  exit 2 unless defined $count && $parsed == $count && (!defined $declared || $declared == $parsed);
  if (defined $match) { print "$match\n"; exit 0; }
  exit 1;
' "$BUNDLE" "$@")
mrc=$?
if [ "$mrc" -ge 2 ]; then
  printf 'UNREADABLE\n'
  exit 0
fi
if [ "$mrc" -eq 0 ] && [ "$held" -eq 1 ]; then
  printf 'FOUND\t%s\n' "$match"
  exit 0
fi
if [ "$mrc" -eq 0 ] && [ "$BY_PATH" = 1 ]; then
  printf 'FOUND\t%s\n' "$match"
  exit 0
fi
if [ "$held" -eq 1 ]; then
  printf 'OTHER_QUESTION\n'
  exit 0
fi
if [ -n "$TASK_ID" ] && fm_backlog_row_probe "$DATA" "$TASK_ID"; then
  case "${FM_BACKLOG_ROW_STATE%% *}" in
    done) printf 'DONE_ROW\n' ;;
    *) printf 'UNHELD\n' ;;
  esac
  exit 0
fi
if [ "${FM_BACKLOG_ROW_RESULT:-}" = not_found ]; then
  printf 'ABSENT\n'
  exit 0
fi
printf 'UNREADABLE\n'
'''
    res = subprocess.run(
        ["bash", "-c", script, "_", str(BIN_DIR), str(data_dir), task_id, "1" if by_path else "0", bundle_src, *tips],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    out = res.stdout.strip()
    if out.startswith("FOUND\t"):
        return "found", out.split("\t", 1)[1], True, True
    if out == "OTHER_QUESTION":
        return "other_question", None, True, True
    if out == "UNHELD":
        return "unheld", None, True, True
    if out == "DONE_ROW":
        return "done_row", None, True, True
    if out == "ABSENT":
        return "absent", None, True, False
    if out == "EXEMPT":
        return "absent", None, False, False
    return "unreadable", None, True, False


def bundle_restorable(
    copy: Path,
    bundle_path: Path,
    expected_hash: str,
    tips: Sequence[str],
    *,
    memo_dir: Path | None = None,
) -> bool:
    """Prove bundle_path restores cleanly in an isolated repo matching copy's object format (memoized by hash/format/tips)."""
    fmt_res = _git(copy, "rev-parse", "--show-object-format")
    obj_fmt = fmt_res.stdout.strip() if fmt_res.returncode == 0 and fmt_res.stdout.strip() else "sha1"
    tips_t = tuple(tips)
    cache_key = (expected_hash, obj_fmt, tips_t)
    if cache_key in _RESTORED_BUNDLE_CACHE:
        return True
    memo_payload = "\0".join([expected_hash, obj_fmt, *tips_t])
    memo_digest = hashlib.sha256(memo_payload.encode("utf-8")).hexdigest()
    memo_file = (memo_dir / f"bundle-restored-{memo_digest}") if memo_dir is not None and memo_dir.is_dir() else None
    if memo_file is not None and os.path.lexists(memo_file) and not memo_file.is_symlink() and memo_file.is_file():
        with contextlib.suppress(OSError):
            if _read_regular_bytes(memo_file, max_bytes=8192).decode("utf-8", errors="ignore") == memo_digest:
                _RESTORED_BUNDLE_CACHE.add(cache_key)
                return True
    canon = canonical_dir(bundle_path) or bundle_path
    with tempfile.TemporaryDirectory(prefix="fm-teardown-bundle-restore.") as scratch:
        r1 = subprocess.run(
            ["git", "init", "--quiet", "--bare", f"--object-format={obj_fmt}", scratch],
            env=_clean_git_env(),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        )
        specs = [f"{t}:refs/restore/{idx}" for idx, t in enumerate(tips_t, 1)]
        r2 = (
            subprocess.run(
                ["git", "-C", scratch, "fetch", "--quiet", str(canon), *specs],
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            )
            if r1.returncode == 0
            else r1
        )
        r3 = (
            subprocess.run(
                ["git", "-C", scratch, "fsck", "--strict", "--no-dangling"],
                env=_clean_git_env(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
            )
            if r2.returncode == 0
            else r2
        )
        if r1.returncode != 0 or r2.returncode != 0 or r3.returncode != 0:
            return False
    _RESTORED_BUNDLE_CACHE.add(cache_key)
    if memo_file is not None:
        with contextlib.suppress(OSError):
            _atomic_write_text(memo_file, memo_digest, mode=0o600)
    return True


def git_copy_protects(copy: Path) -> bool:
    """Public check mirroring whether Git refuses to remove copy without --force."""
    return _git_copy_protects(copy)


def retained_snapshot(copy: Path) -> tuple[str, str, str]:
    """Public snapshot returning `(head_sha, status_sha256, ignored_payload_sha256)` for copy."""
    return _retained_snapshot(copy)


def _prove_preservation_bundle_tsv(
    copy: Path,
    head: str,
    data_dir: Path,
    task_id: str,
    *,
    project: Path | None = None,
    removal_roots: Sequence[Path] = (),
    removed_refs: Sequence[str] = (),
    idle_reap_admission: bool = False,
    actor: str = "main",
    away_or_quiet: bool = False,
    retry_action: str = "retry ordinary teardown",
    require_captain_call: bool = True,
    store_bundle: bool = True,
    bundle_stage_dir: Path | None = None,
    bundle_memo_dir: Path | None = None,
    cleanup_recovery: str = "",
    by_path: bool = False,
) -> tuple[bool, str, Path | None, str | None, str | None, tuple[str, ...]]:
    """Verify & store $DATA/$ID/preservation-bundles.tsv per bin/fm-teardown.sh contract."""
    record = data_dir / task_id / "preservation-bundles.tsv"
    if idle_reap_admission or actor == "branch" or away_or_quiet:
        own = _bundle_locally_only_tips(copy, [head])
        if os.path.lexists(record) and not record.is_symlink() and record.is_file() and own:
            return (
                False,
                "recorded bundles require attended teardown; unattended cleanup still requires landing",
                None,
                None,
                None,
                (),
            )
        return False, "verified_bundle exception is disabled outside direct attended main invocation", None, None, None, ()

    own = _bundle_locally_only_tips(copy, [head])
    if own is None:
        return False, f"copy's unlanded commits cannot be inspected: {copy}", None, None, None, ()
    if not own:
        return False, "copy has no unlanded tips of its own; existing delivery proof is still required", None, None, None, ()

    all_refs = [head, *removed_refs]
    required_tips = _bundle_locally_only_tips(copy, all_refs)
    if required_tips is None:
        return False, f"copy's unlanded commits cannot be inspected: {copy}", None, None, None, ()

    hint = (
        f"Create a self-contained external bundle with git -C <copy> bundle create <external-bundle> --all, "
        f"then record its path, SHA-256 and advertised tips in {record} using bin/fm-teardown.sh's header recipe; {retry_action}."
    )
    if not os.path.lexists(record) or record.is_symlink() or not record.is_file():
        return False, f"missing preservation record (regular nonsymlink file required): {record}. {hint}", None, None, None, ()
    try:
        raw_text = _read_regular_bytes(record, max_bytes=1024 * 1024).decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        return False, f"unreadable preservation record {record}: {exc}. {hint}", None, None, None, ()
    lines = raw_text.splitlines()
    if not raw_text or not lines:
        return False, f"empty preservation record: {record}. {hint}", None, None, None, ()
    if len(lines) > 1 or "\r" in raw_text:
        return False, f"malformed preservation record in {record} (exactly one line required). {hint}", None, None, None, ()
    line = lines[0]
    parts = line.split("\t")
    if len(parts) != 3 or not parts[0] or not parts[1] or not parts[2]:
        return False, f"malformed preservation record in {record} (expected absolute path, SHA-256 and full tips in three TAB-separated fields). {hint}", None, None, None, ()
    bundle_src, expected_hash, tips_str = parts
    if not SHA256_RE.fullmatch(expected_hash):
        return False, f"malformed preservation record in {record} (expected 64-hex SHA-256). {hint}", None, None, None, ()
    recorded_tips = [t for t in tips_str.split() if t]
    if not recorded_tips:
        return False, f"malformed preservation record in {record} (no commit tips). {hint}", None, None, None, ()
    if any(not SHA_RE.fullmatch(t) for t in recorded_tips):
        return False, f"malformed preservation record in {record} (invalid full commit tip). {hint}", None, None, None, ()

    stored = data_dir / task_id / "preserved-bundles" / f"{expected_hash}.bundle"
    bundle_use = Path(bundle_src)
    if not os.path.lexists(bundle_use) and os.path.lexists(stored) and not stored.is_symlink() and stored.is_file():
        bundle_use = stored

    if not str(bundle_use).startswith("/"):
        return False, f"{bundle_use}: bundle path is not absolute. {hint}", None, None, None, ()
    if not os.path.lexists(bundle_use) or bundle_use.is_symlink() or not bundle_use.is_file():
        return False, f"{bundle_use}: bundle is not a regular nonsymlink file. {hint}", None, None, None, ()
    parent_c = canonical_dir(bundle_use.parent)
    if parent_c is None:
        return False, f"{bundle_use}: bundle parent cannot be resolved. {hint}", None, None, None, ()
    canon_use = parent_c / bundle_use.name
    if not store_bundle:
        for rroot in removal_roots:
            r_c = canonical_dir(rroot)
            if r_c is not None and is_at_or_under(canon_use, r_c):
                return False, f"{bundle_use}: bundle is inside task removal root {r_c}. {hint}", None, None, None, ()

    try:
        actual_hash = hashlib.sha256(_read_regular_bytes(canon_use)).hexdigest()
    except OSError as exc:
        return False, f"{bundle_use}: bundle sha256 cannot be read ({exc}). {hint}", None, None, None, ()
    if actual_hash != expected_hash:
        return False, f"{bundle_use}: bundle sha256 does not match record. {hint}", None, None, None, ()

    ver = _git(copy, "bundle", "verify", str(canon_use))
    if ver.returncode != 0:
        return False, f"{bundle_use}: git bundle verify failed. {hint}", None, None, None, ()
    lh = _git(copy, "bundle", "list-heads", str(canon_use))
    if lh.returncode != 0:
        return False, f"{bundle_use}: bundle advertised tips cannot be read. {hint}", None, None, None, ()
    advertised = {ln.split()[0] for ln in lh.stdout.splitlines() if ln.strip()}
    for tip in required_tips:
        if tip not in advertised:
            return False, f"{bundle_use}: bundle does not list unlanded tip {tip}. {hint}", None, None, None, ()
        if tip not in recorded_tips:
            return False, f"{bundle_use}: record does not list unlanded tip {tip}. {hint}", None, None, None, ()
    for tip in recorded_tips:
        if tip not in advertised:
            return False, f"{bundle_use}: recorded tip {tip} is not advertised by bundle. {hint}", None, None, None, ()

    if not bundle_restorable(copy, canon_use, expected_hash, recorded_tips, memo_dir=bundle_memo_dir or bundle_stage_dir):
        return False, f"{bundle_use}: bundle cannot be restored in an isolated repository. {hint}", None, None, None, ()

    hold_id: str | None = None
    if require_captain_call:
        st, hid, applies, _ = _backlog_hold_matches_bundle(
            data_dir,
            bundle_src,
            recorded_tips,
            task_id=task_id,
            cleanup_recovery=cleanup_recovery,
            by_path=by_path,
        )
        if not applies:
            return False, f"{bundle_src}: no backlog row can hold the captain's land-or-drop call in this home", None, None, None, ()
        if st == "unreadable":
            return False, f"{bundle_src}: the captain's held calls cannot be read completely", None, None, None, ()
        if st == "done_row":
            return False, f"{bundle_src}: task {task_id}'s backlog row is closed, so it cannot hold the captain's land-or-drop call", None, None, None, ()
        if st != "found":
            reason = (
                f"Land or drop the unlanded commits of {task_id}, tips {' '.join(required_tips)}: "
                f"they are preserved in bundle {bundle_src}, whose record lists advertised tips {' '.join(recorded_tips)}; "
                f"an advertised tip may already be landed."
            )
            title = f"Land or drop the bundle-preserved commits of {task_id}"
            if st == "other_question":
                cmd_hint = (
                    f"bin/fm-captain-hold.sh hold {_printf_q(task_id + '-bundle')} --title {_printf_q(title)} "
                    f"--origin {_printf_q(task_id)} --owner captain --reason {_printf_q(reason)} --boundary destructive "
                    f"--if-no 'Keep the copy and bundle; do not discard the commits'"
                )
                print(f"File the land-or-drop call as its own task, then {retry_action}: {cmd_hint}", file=sys.stderr)
                return False, f"{bundle_src}: task {task_id} is held for the captain on another question, and no open captain-held task's hold reason names the bundle and every recorded tip", None, None, None, ()
            if st == "unheld":
                cmd_hint = (
                    f"bin/fm-captain-hold.sh hold {_printf_q(task_id)} "
                    f"--owner captain --reason {_printf_q(reason)} --boundary destructive "
                    f"--if-no 'Keep the copy and bundle; do not discard the commits'"
                )
                print(f"Hold it for the captain, then {retry_action}: {cmd_hint}", file=sys.stderr)
                return False, f"{bundle_src}: task {task_id} is not held for the captain's land-or-drop call naming the bundle and every recorded tip", None, None, None, ()
            repo_opt = f"--repo {_printf_q(project.name)} " if project is not None and project.name else ""
            cmd_hint = (
                f"bin/fm-captain-hold.sh hold {_printf_q(task_id)} --title {_printf_q(title)} {repo_opt}"
                f"--owner captain --reason {_printf_q(reason)} --boundary destructive "
                f"--if-no 'Keep the copy and bundle; do not discard the commits'"
            )
            print(f"File the land-or-drop call as its row, then {retry_action}: {cmd_hint}", file=sys.stderr)
            return False, f"{bundle_src}: task {task_id} has no backlog row to hold the captain's land-or-drop call naming the bundle and every recorded tip", None, None, None, ()
        hold_id = hid
        print(f"teardown: the captain's land-or-drop call for bundle {bundle_src} is held on task {hold_id}", file=sys.stderr)

    # Store verified immutable copy at data/<id>/preserved-bundles/<sha256>.bundle (mode 0600)
    store_root = data_dir / task_id / "preserved-bundles"
    store_check_p = canonical_dir(store_root) or (
        (canonical_dir(store_root.parent) or store_root.parent) / store_root.name
    )
    for rroot in removal_roots:
        r_c = canonical_dir(rroot)
        if r_c is not None and is_at_or_under(store_check_p, r_c):
            return False, f"{stored}: bundle is inside task removal root {r_c}", None, None, None, ()
    if not store_bundle:
        return True, f"verified bundle {bundle_use} covers {' '.join(recorded_tips)}", stored, bundle_src, expected_hash, tuple(recorded_tips)

    if not store_root.is_dir():
        try:
            store_root.mkdir(parents=True, exist_ok=True)
        except OSError:
            return False, f"bundle storage directory cannot be created: {store_root}", None, None, None, ()
    if os.path.lexists(stored) and (stored.is_symlink() or not stored.is_file()):
        return False, f"stored bundle {stored} is not a regular nonsymlink file", None, None, None, ()
    store_ok = False
    if stored.is_file() and not stored.is_symlink():
        with contextlib.suppress(OSError):
            if hashlib.sha256(_read_regular_bytes(stored)).hexdigest() == expected_hash:
                store_ok = True
    if not store_ok:
        st_tmp = ""
        try:
            if bundle_stage_dir is not None and bundle_stage_dir.is_dir():
                st_tmp_p = bundle_stage_dir / f"bundle-{expected_hash}"
                with contextlib.suppress(OSError):
                    st_tmp_p.unlink()
                fd_s = os.open(
                    st_tmp_p,
                    os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0),
                    0o600,
                )
                st_tmp = str(st_tmp_p)
            else:
                fd_s, st_tmp = tempfile.mkstemp(prefix=".bundle.", dir=str(store_root))
            os.fchmod(fd_s, 0o600)
            os.close(fd_s)
            cp_res = subprocess.run(
                ["cp", str(canon_use), st_tmp],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if cp_res.returncode != 0:
                raise OSError("bundle cannot be copied into task data")
            if stat.S_IMODE(os.lstat(st_tmp).st_mode) != 0o600:
                raise OSError("stored bundle staging file is not mode 0600")
            st_c = (canonical_dir(Path(st_tmp).parent) or Path(st_tmp).parent) / Path(st_tmp).name
            for rroot in removal_roots:
                r_c = canonical_dir(rroot)
                if r_c is not None and is_at_or_under(st_c, r_c):
                    raise OSError(f"{st_tmp}: bundle is inside task removal root {r_c}")
            if hashlib.sha256(_read_regular_bytes(Path(st_tmp))).hexdigest() != expected_hash:
                raise OSError("stored bundle sha256 does not match record")
            if _git(copy, "bundle", "verify", st_tmp).returncode != 0:
                raise OSError("stored git bundle verify failed")
            os.replace(st_tmp, stored)
        except OSError as exc:
            if st_tmp:
                with contextlib.suppress(OSError):
                    os.unlink(st_tmp)
            return False, f"cannot store verified bundle {stored}: {exc}. {hint}", None, None, None, ()

    print(
        f"teardown: preserved unlanded commits in bundle {stored} sha256={expected_hash} tips={' '.join(recorded_tips)} (source {bundle_src})",
        file=sys.stderr,
    )
    return True, f"verified bundle {stored} covers {' '.join(recorded_tips)}", stored, bundle_src, expected_hash, tuple(recorded_tips)


def _prove_verified_bundle(copy: Path, head: str, bundle_path: Path) -> tuple[bool, str]:
    """Prove bundle_path (regular file) verifies against copy and has valid matching .sha256 covering head."""
    if not os.path.lexists(bundle_path) or bundle_path.is_symlink() or not bundle_path.is_file():
        return False, f"bundle {bundle_path} is not a regular file"
    sha_file = Path(str(bundle_path) + ".sha256")
    if not os.path.lexists(sha_file) or sha_file.is_symlink() or not sha_file.is_file():
        return False, f"bundle digest file {sha_file} missing"
    try:
        digest_raw = _read_regular_bytes(sha_file, max_bytes=1024).decode("utf-8").strip().split()
        expected = digest_raw[0].lower() if digest_raw else ""
        if not SHA256_RE.match(expected):
            return False, f"invalid SHA-256 format in {sha_file}"
        actual = hashlib.sha256(_read_regular_bytes(bundle_path)).hexdigest()
        if actual != expected:
            return False, f"bundle digest mismatch in {sha_file}"
    except (OSError, UnicodeDecodeError) as exc:
        return False, f"cannot verify bundle digest: {exc}"

    ver = _git(copy, "bundle", "verify", str(bundle_path))
    if ver.returncode != 0:
        return False, f"git bundle verify failed: {ver.stderr.strip()}"
    lh = _git(copy, "bundle", "list-heads", str(bundle_path))
    if lh.returncode != 0:
        return False, f"git bundle list-heads failed: {lh.stderr.strip()}"
    for ln in lh.stdout.splitlines():
        parts = ln.split()
        if not parts:
            continue
        bhead = parts[0]
        if bhead == head or _git(copy, "merge-base", "--is-ancestor", head, bhead).returncode == 0:
            return True, f"verified bundle {bundle_path} contains {head[:12]}"
    return False, f"verified bundle {bundle_path} does not reach HEAD {head[:12]}"


def prove_landed(
    project: Path,
    copy: Path,
    *,
    pr_url: str | None = None,
    branch: str | None = None,
    base_branch: str | None = None,
    delivery_mode: str = "no-mistakes",
    ports: CustodyPorts | None = None,
    fetch: bool = True,
    allow_verified_bundle: bool = False,
    bundle_file: Path | None = None,
    data_dir: Path | None = None,
    task_id: str | None = None,
    removal_roots: Sequence[Path] = (),
    removed_refs: Sequence[str] = (),
    require_captain_call: bool = True,
    retry_action: str = "retry ordinary teardown",
    idle_reap_admission: bool = False,
    actor: str = "main",
    away_or_quiet: bool = False,
    ref_target: str = "HEAD",
    store_bundle: bool = True,
    bundle_stage_dir: Path | None = None,
    bundle_memo_dir: Path | None = None,
    cleanup_recovery: str = "",
    by_path: bool = False,
) -> LandedVerdict:
    """Unified 5-way landed-work proof engine. Fails closed when any required source is unreadable."""
    p = ports or CustodyPorts.production()
    head_res = _git(copy, "rev-parse", "--verify", "--quiet", f"{ref_target}^{{commit}}")
    if head_res.returncode != 0 or not SHA_RE.match(head_res.stdout.strip()):
        return LandedVerdict(False, None, "", f"cannot resolve {ref_target} commit", unasked_reason=f"{ref_target} unreadable")
    head = head_res.stdout.strip()

    def_br = base_branch or default_branch(project)
    target_ref = f"refs/remotes/origin/{def_br}"
    local_def_ref = f"refs/heads/{def_br}"
    has_origin = _git(copy, "remote", "get-url", "origin").returncode == 0

    # 1. Local default ancestor proof (local-only repos or repos without origin)
    if _git(copy, "rev-parse", "--verify", "--quiet", f"{local_def_ref}^{{commit}}").returncode == 0:
        anc_local = _git(copy, "merge-base", "--is-ancestor", head, local_def_ref)
        if anc_local.returncode == 0 and (delivery_mode == "local-only" or not has_origin):
            return LandedVerdict(True, "local_default_ancestor", head, f"{head[:12]} is in {local_def_ref}")

    fetch_unasked: str | None = None
    if fetch and has_origin:
        f_res = _git(copy, "fetch", "--quiet", "--no-tags", "origin", f"+refs/heads/{def_br}:{target_ref}")
        if f_res.returncode != 0:
            fetch_unasked = f"origin/{def_br} could not be fetched"

    if fetch_unasked is None and _git(copy, "rev-parse", "--verify", "--quiet", f"{target_ref}^{{commit}}").returncode == 0:
        anc_rem = _git(copy, "merge-base", "--is-ancestor", head, target_ref)
        if anc_rem.returncode == 0:
            return LandedVerdict(True, "local_default_ancestor", head, f"{head[:12]} is in {target_ref}")

    # 2. Merged PR lineage (direct ancestor, unpushed patch-id, or rebased/squashed tree/patches)
    pr_rec: PrRecord | None = None
    unasked: str | None = None
    reb_unproven: list[str] = []
    if pr_url or branch:
        try:
            pr_rec = p.forge.read_pr(project, pr_url, branch)
        except CustodyUnaskedError as exc:
            unasked = str(exc)

    if pr_rec is not None and pr_rec.merged:
        for sha in (pr_rec.head_sha, pr_rec.merge_commit_sha):
            if not sha or not SHA_RE.match(sha):
                continue
            if _git(copy, "cat-file", "-e", f"{sha}^{{commit}}").returncode != 0 and fetch and has_origin:
                if _git(copy, "fetch", "--quiet", "--no-tags", "origin", sha).returncode != 0 and pr_rec.number:
                    _git(copy, "fetch", "--quiet", "--no-tags", "origin", f"refs/pull/{pr_rec.number}/head")
            if _git(copy, "cat-file", "-e", f"{sha}^{{commit}}").returncode == 0:
                if head == sha or _git(copy, "merge-base", "--is-ancestor", head, sha).returncode == 0:
                    return LandedVerdict(
                        True,
                        "merged_pr_ancestor",
                        head,
                        f"merged PR {pr_rec.url} ({sha[:12]}) covers {head[:12]}",
                        pr_record=pr_rec,
                    )

        # Unpushed patch-id / rebased commit equivalence against pr_rec.head_sha
        if pr_rec.head_sha and SHA_RE.match(pr_rec.head_sha):
            if _git(copy, "cat-file", "-e", f"{pr_rec.head_sha}^{{commit}}").returncode != 0:
                if unasked is None:
                    unasked = f"the merged head of {pr_rec.url or pr_url or branch} could not be fetched"
            else:
                if _git(copy, "diff", "--quiet", head, pr_rec.head_sha).returncode == 0:
                    return LandedVerdict(
                        True,
                        "merged_pr_rebased",
                        head,
                        f"HEAD tree matches merged PR {pr_rec.url} head {pr_rec.head_sha[:12]}",
                        pr_record=pr_rec,
                    )
                unp_res = _git(copy, "rev-list", head, "--not", "--remotes", "--")
                if unp_res.returncode == 0 and unp_res.stdout.strip():
                    has_merges = _git(copy, "rev-list", "--merges", head, "--not", "--remotes", "--").stdout.strip()
                    if not has_merges:
                        mb_res = _git(copy, "merge-base", pr_rec.head_sha, head)
                        if mb_res.returncode == 0:
                            mb = mb_res.stdout.strip()
                            ok_head, head_pids, _ = _patch_ids_for_range(copy, f"{head} --not --remotes")
                            if not ok_head:
                                # Fallback for exact unpushed commits list
                                unp_commits = [c.strip() for c in unp_res.stdout.splitlines() if c.strip()]
                                head_pids = set()
                                ok_head = bool(unp_commits)
                                for uc in unp_commits:
                                    ok_u, u_pids, _ = _patch_ids_for_range(copy, f"-n1 {uc}" if False else f"{uc}^..{uc}" if _git(copy, "rev-parse", "--verify", "--quiet", f"{uc}^").returncode == 0 else uc)
                                    if not ok_u or not u_pids:
                                        ok_head = False
                                        break
                                    head_pids.update(u_pids)
                            ok_pr, pr_pids, _ = _patch_ids_for_range(copy, f"{mb}..{pr_rec.head_sha}")
                            if ok_head and ok_pr and head_pids and head_pids.issubset(pr_pids):
                                return LandedVerdict(
                                    True,
                                    "merged_pr_patch_id",
                                    head,
                                    f"every unpushed commit patch-id in HEAD matches merged PR {pr_rec.url}",
                                    pr_record=pr_rec,
                                )
                ok_reb, reb_unproven = _rebased_commits_are_in_pr_head(copy, pr_rec.head_sha, head, target_ref if fetch_unasked is None else None)
                if ok_reb:
                    return LandedVerdict(
                        True,
                        "merged_pr_rebased",
                        head,
                        f"every commit above {pr_rec.url} / default is replayed cleanly in merged PR head",
                        pr_record=pr_rec,
                    )
                if fetch_unasked is None:
                    ok_in_def, def_detail, def_unasked_2 = _prove_content_in_default(copy, target_ref, head)
                    if ok_in_def:
                        return LandedVerdict(
                            True,
                            "merged_pr_rebased",
                            head,
                            f"merged PR {pr_rec.url}; {def_detail}",
                            pr_record=pr_rec,
                        )
                    if def_unasked_2 and unasked is None:
                        unasked = def_unasked_2

    # 3. Pipeline submitted-input proof (SQLite <NM_HOME>/state.sqlite)
    nm_status, nm_detail = _prove_pipeline_submitted_input(copy, pr_rec, branch, head)
    if nm_status == "landed":
        return LandedVerdict(True, "pipeline_submitted_input", head, nm_detail, pr_record=pr_rec)
    if nm_status == "busy":
        return LandedVerdict(False, None, head, nm_detail, pr_record=pr_rec, unasked_reason=nm_detail)
    if nm_status in ("unreadable", "silent") and unasked is None:
        unasked = nm_detail

    # 4. Content-in-default tree/patch equivalence (fail closed if origin fetch failed)
    if fetch_unasked is None:
        ref_for_content = target_ref if (has_origin or _git(copy, "rev-parse", "--verify", "--quiet", f"{target_ref}^{{commit}}").returncode == 0) else local_def_ref
        ok_def, def_detail, def_unasked = _prove_content_in_default(copy, ref_for_content, head)
        if ok_def:
            return LandedVerdict(True, "content_in_default", head, def_detail, pr_record=pr_rec, unasked_reason=unasked)
        if unasked is None:
            unasked = def_unasked
    elif unasked is None:
        unasked = fetch_unasked

    if nm_status == "silent":
        return LandedVerdict(
            False,
            None,
            head,
            nm_detail,
            pr_record=pr_rec,
            unasked_reason=nm_detail,
            unproven_commits=tuple(reb_unproven),
            pipeline_input_silent=True,
        )

    pip_reason = nm_detail if (nm_status == "unlanded" and pr_rec is not None and pr_rec.merged and nm_detail) else None
    reb_tuple = tuple(reb_unproven)

    # 5. Attended verified git bundle (strictly disabled on idle-reap, branch actor, or away/quiet)
    if bundle_file is not None:
        if idle_reap_admission or actor == "branch" or away_or_quiet or not allow_verified_bundle:
            return LandedVerdict(
                False,
                None,
                head,
                "verified_bundle exception is disabled outside direct attended main invocation",
                pr_record=pr_rec,
                unasked_reason=unasked,
                unproven_commits=reb_tuple,
                pipeline_input_reason=pip_reason,
            )
        ok_b, b_detail = _prove_verified_bundle(copy, head, bundle_file)
        if ok_b:
            return LandedVerdict(True, "verified_bundle", head, b_detail, pr_record=pr_rec)
        return LandedVerdict(
            False,
            None,
            head,
            b_detail,
            pr_record=pr_rec,
            unasked_reason=unasked,
            unproven_commits=reb_tuple,
            pipeline_input_reason=pip_reason,
        )

    if allow_verified_bundle and data_dir is not None and task_id:
        ok_tsv, tsv_detail, b_stored, b_src, b_sha, b_tips = _prove_preservation_bundle_tsv(
            copy,
            head,
            data_dir,
            task_id,
            project=project,
            removal_roots=removal_roots,
            removed_refs=removed_refs,
            idle_reap_admission=idle_reap_admission,
            actor=actor,
            away_or_quiet=away_or_quiet,
            retry_action=retry_action,
            require_captain_call=require_captain_call,
            store_bundle=store_bundle,
            bundle_stage_dir=bundle_stage_dir,
            bundle_memo_dir=bundle_memo_dir,
            cleanup_recovery=cleanup_recovery,
            by_path=by_path,
        )
        if ok_tsv:
            return LandedVerdict(
                True,
                "verified_bundle",
                head,
                tsv_detail,
                pr_record=pr_rec,
                bundle_stored=b_stored,
                bundle_source=b_src,
                bundle_sha256=b_sha,
                bundle_tips=b_tips,
            )
        extra = f"; {pip_reason}" if pip_reason else ""
        return LandedVerdict(
            False,
            None,
            head,
            tsv_detail + extra,
            pr_record=pr_rec,
            unasked_reason=unasked,
            unproven_commits=reb_tuple,
            pipeline_input_reason=pip_reason,
        )

    ref_desc = target_ref if fetch_unasked is None else def_br
    reason = f"HEAD {head[:12]} is not landed in {ref_desc}"
    if pip_reason:
        reason = f"{reason}; {pip_reason}"
    if unasked:
        reason = f"{reason}; {unasked}"
    return LandedVerdict(
        False,
        None,
        head,
        reason,
        pr_record=pr_rec,
        unasked_reason=unasked,
        unproven_commits=reb_tuple,
        pipeline_input_reason=pip_reason,
    )


# ---------------------------------------------------------------------------
# Entry Point 1: classify_pool (STRICTLY READ-ONLY)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class PoolLivenessConfig:
    t_quiet: int = 1800
    t_dead: int = 3600
    t_rewake: int = 14400


def _pool_belongs_to_home(pool_dir: Path, eff_home: Path, eff_state: Path) -> bool:
    """When falling back to global ~/.treehouse, include only pools linked to eff_home."""
    home_canon = canonical_dir(eff_home) or Path(normalize_nonexistent_path(eff_home))
    if (eff_home / ".git").exists() and (eff_home / "projects").is_dir():
        # Primary git-cloned firstmate home
        proj_root = canonical_dir(eff_home / "projects")
    else:
        proj_root = canonical_dir(eff_home / "projects")
    sf = pool_dir / "treehouse-state.json"
    try:
        st = parse_treehouse_state_strict(sf)
    except ValueError:
        return True
    for r in st.rows:
        if r.lease_holder:
            own, _, _, _ = parse_lease_holder(r.lease_holder, this_home=eff_home)
            if own == "this-home":
                return True
        wt = r.real_path or Path(normalize_nonexistent_path(r.path))
        git_ptr = wt / ".git"
        if git_ptr.is_file() and not git_ptr.is_symlink():
            with contextlib.suppress(OSError):
                txt = git_ptr.read_text(encoding="utf-8", errors="replace").strip()
                if txt.startswith("gitdir:") and proj_root is not None:
                    gdir = Path(txt[7:].strip())
                    if paths_overlap(gdir, proj_root):
                        return True
        if proj_root is not None and (proj_root / pool_dir.name).exists():
            return True
    for mp in eff_state.glob("*.meta"):
        with contextlib.suppress(OSError):
            m = _read_meta(mp)
            wt_m = m.get("worktree") or ""
            if wt_m and paths_overlap(wt_m, pool_dir):
                return True
            prj_m = m.get("project") or ""
            if prj_m and prj_m.rstrip("/").endswith(f"/{pool_dir.name}"):
                return True
    if same_path(home_canon, Path.home()):
        return True
    return False


def _discover_pool_dirs(req: ClassifyPoolRequest, *, eff_home: Path | None = None, eff_state: Path | None = None) -> list[Path]:
    pools: list[Path] = []
    seen_pools: set[str] = set()

    def _add_pool(cand: Path, *, explicit: bool) -> None:
        key = str(canonical_dir(cand) or normalize_nonexistent_path(cand))
        if key in seen_pools:
            return
        if explicit or eff_home is None or eff_state is None or _pool_belongs_to_home(cand, eff_home, eff_state):
            seen_pools.add(key)
            pools.append(cand)

    def _scan_root(root: Path, *, explicit: bool) -> None:
        if os.path.lexists(root / "treehouse-state.json"):
            _add_pool(root, explicit=explicit)
            return
        scan_bases: list[Path] = [root]
        nested_th = root / ".treehouse"
        if nested_th.is_dir():
            scan_bases.append(nested_th)
        for base in scan_bases:
            with contextlib.suppress(OSError):
                for child in sorted(base.iterdir()):
                    if child.is_dir() and os.path.lexists(child / "treehouse-state.json"):
                        _add_pool(child, explicit=explicit)

    if req.pool_roots:
        for pr in req.pool_roots:
            _scan_root(pr, explicit=True)
        return pools
    env_roots = [os.environ.get("FM_COPY_SWEEP_TREEHOUSE_ROOT"), os.environ.get("TREEHOUSE_ROOT")]
    seen_roots: list[Path] = []
    explicit_env = False
    for er in env_roots:
        if er and Path(er).is_dir():
            seen_roots.append(Path(er))
            explicit_env = True
    default_th = Path.home() / ".treehouse"
    if not seen_roots and default_th.is_dir():
        seen_roots.append(default_th)
    for root in seen_roots:
        _scan_root(root, explicit=explicit_env)
    return pools


def _assess_slot_preservation(slot_path: Path) -> Preservation:
    """Strictly read-only (fetch=False) preservation check returning Preservation."""
    if not slot_path.is_dir() or slot_path.is_symlink():
        return "unverifiable"
    clean, _dirty, err = _worktree_dirty_entries(slot_path, check_index_flags=True)
    if err is not None:
        return "unverifiable"
    if not clean:
        return "unlanded-dirty"
    head_res = _git(slot_path, "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    if head_res.returncode != 0:
        return "unverifiable"
    head = head_res.stdout.strip()
    def_br = default_branch(slot_path)
    for ref in (f"refs/remotes/origin/{def_br}", f"refs/heads/{def_br}"):
        if _git(slot_path, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").returncode == 0:
            anc = _git(slot_path, "merge-base", "--is-ancestor", head, ref)
            if anc.returncode == 0:
                return "clean"
            if anc.returncode not in (0, 1):
                return "unverifiable"
            ok_c, _, _ = _prove_content_in_default(slot_path, ref, head)
            if ok_c:
                return "clean"
    # Detached HEAD equal to origin/<default> already passed above; otherwise unpushed/unlanded commits exist.
    return "unlanded-unpushed"


def _find_overlapping_record(
    slot_path: Path,
    ref_map: dict[str, tuple[Path, str, dict[str, str]]],
    overlap_records: Sequence[tuple[Path, str, dict[str, str], Path]],
) -> tuple[Path, str, dict[str, str]] | None:
    exact = ref_map.get(str(slot_path))
    if exact is not None:
        return exact
    for hdir, tid, fields, rpath in overlap_records:
        if paths_overlap(rpath, slot_path):
            return (hdir, tid, fields)
    return None


def _compute_slot_report(
    *,
    pool_dir: Path,
    row: StrictStateRow,
    inv: LocalHomeInventory,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    cfg: PoolLivenessConfig,
    ports: CustodyPorts,
    now: int,
    ref_map: dict[str, tuple[Path, str, dict[str, str]]],
    current_records: Sequence[tuple[Path, str, dict[str, str], Path]] = (),
    prior_records: Sequence[tuple[Path, str, dict[str, str], Path]] = (),
    preloaded_procs: tuple[Sequence[ProcessEntry], str | None] | None = None,
    ambiguous_rows: bool = False,
) -> PoolSlotReport:
    slot_path = row.real_path or Path(normalize_nonexistent_path(row.path))

    # Determine ownership from lease_holder + local task records + prior_worktree records + legacy fallback
    ownership: Ownership = "none"
    owner_home: str | None = None
    task_id: str | None = None
    is_skipped = False

    if row.leased:
        ownership, owner_home, task_id, is_skipped = parse_lease_holder(
            row.lease_holder,
            this_home=eff_home,
            known_homes=inv.homes,
            this_state_dir=eff_state,
            known_state_dirs=inv.state_dirs,
        )

    rec_match = _find_overlapping_record(slot_path, ref_map, current_records)
    prior_match: tuple[Path, str, dict[str, str]] | None = None
    if rec_match is not None:
        r_home, r_task, _ = rec_match
        owner_home = str(r_home)
        task_id = r_task
        ownership = "this-home" if same_path(r_home, eff_home) else "other-home"
    else:
        for hdir, tid, fields, ppath in prior_records:
            if paths_overlap(ppath, slot_path):
                prior_match = (hdir, tid, fields)
                owner_home = str(hdir)
                task_id = tid
                ownership = "this-home" if same_path(hdir, eff_home) else "other-home"
                break
        if prior_match is None and ownership == "none":
            # Check legacy .fm-slot-owner read-only fallback
            leg_status, leg_task, leg_home = _read_legacy_slot_owner(slot_path)
            if leg_status == "unreadable":
                ownership = "unverified"
            elif leg_status == "present" and leg_task:
                task_id = leg_task
                if leg_home:
                    owner_home = leg_home
                    ownership = "this-home" if same_path(leg_home, eff_home) else "other-home"
                else:
                    ownership = "unverified"

    if ambiguous_rows or (not inv.complete and ownership == "none"):
        ownership = "unverified"

    # Check live/open processes via RuntimeObserverPort
    proc_err: str | None = None
    procs: Sequence[ProcessEntry] = ()
    if preloaded_procs is not None:
        procs, proc_err = preloaded_procs
    else:
        try:
            procs = ports.runtime.process_snapshot([slot_path], include_open_files=True)
        except CustodyUnaskedError as exc:
            proc_err = str(exc)

    pres = _assess_slot_preservation(slot_path)

    # Determine TaskRuntimeFacts if this-home recorded task exists
    facts: TaskRuntimeFacts | None = None
    owed: OwedSlotStatus | None = None
    if ownership == "this-home" and task_id and rec_match is not None:
        facts = ports.runtime.task_liveness(eff_home, task_id, state_dir=eff_state, data_dir=eff_data, config_dir=eff_config)
        owed = owes_slot_return(eff_home, eff_state, task_id)

    age_secs: int | None = None
    if facts and facts.last_evidence_epoch is not None and facts.last_evidence_epoch <= now:
        age_secs = now - facts.last_evidence_epoch
    elif not row.leased and row.created_at:
        try:
            dt = datetime.datetime.fromisoformat(row.created_at.replace("Z", "+00:00"))
            age_secs = max(0, now - int(dt.timestamp()))
        except ValueError:
            pass

    # Exact 9-class precedence:
    # OTHER-HOME -> FINISHED -> FAILED -> HELD -> LIVE -> QUIET -> DEAD -> ORPHAN -> HELD-UNVERIFIED
    slot_class: SlotClass
    blocker = "none"
    reap_ready = False
    detail = ""

    if ownership == "other-home":
        slot_class = SlotClass.OTHER_HOME
        blocker = "other-home"
        detail = f"owned by {owner_home}:{task_id or 'unknown'}"
    elif proc_err is not None or ownership == "unverified" or pres == "unverifiable":
        slot_class = SlotClass.HELD_UNVERIFIED
        blocker = "process-unreadable" if proc_err else ("unverified-ownership" if ownership == "unverified" else "unverifiable-git")
        detail = proc_err or ("; ".join(inv.notes) if not inv.complete else f"preservation={pres} ownership={ownership}")
    elif is_skipped:
        slot_class = SlotClass.HELD
        blocker = "skipped-preservation"
        detail = f"skipped preserve slot held by {row.lease_holder}"
    elif prior_match is not None and ownership == "this-home":
        slot_class = SlotClass.HELD
        blocker = "prior-worktree-preserved"
        detail = f"preserved prior_worktree of task {task_id}"
    elif ownership == "this-home" and task_id and rec_match is not None and facts is not None:
        status_file = eff_state / f"{task_id}.status"
        last_line = ""
        if status_file.is_file() and not status_file.is_symlink():
            with contextlib.suppress(OSError):
                lns = status_file.read_text(encoding="utf-8", errors="replace").splitlines()
                last_line = lns[-1] if lns else ""
        if owed and owed.owed and not facts.busy_state.startswith("busy"):
            slot_class = SlotClass.DEAD
            blocker = "interrupted-teardown"
            reap_ready = not facts.project_frozen_reason
            detail = "closed by teardown; pool slot return is pending"
        elif facts.crew_state == "failed" or last_line.startswith("failed"):
            slot_class = SlotClass.FAILED
            blocker = pres if pres != "clean" else "failed"
            detail = f"task failed ({pres})"
        elif facts.crew_state == "done" or last_line.startswith("done"):
            if facts.has_open_hold or facts.open_decisions or facts.project_frozen_reason or facts.declared_wait:
                slot_class = SlotClass.HELD
                blocker = "open-hold" if facts.has_open_hold else ("frozen" if facts.project_frozen_reason else "open-decision")
                detail = facts.project_frozen_reason or f"finished task held ({blocker})"
            else:
                slot_class = SlotClass.FINISHED
                blocker = pres if pres != "clean" else "finished"
                reap_ready = (
                    pres == "clean"
                    and facts.busy_state.startswith("idle")
                    and not facts.has_unhandled_inbox
                    and (age_secs is not None and age_secs >= cfg.t_quiet)
                )
                detail = f"finished task ({pres}, age={age_secs}s)"
        elif facts.has_open_hold or facts.declared_wait or facts.open_decisions or facts.project_frozen_reason or facts.has_unhandled_inbox:
            slot_class = SlotClass.HELD
            blocker = (
                "open-hold"
                if facts.has_open_hold
                else "declared-wait"
                if facts.declared_wait
                else "open-decision"
                if facts.open_decisions
                else "unhandled-inbox"
                if facts.has_unhandled_inbox
                else "frozen"
            )
            detail = f"task held ({blocker})"
        elif facts.endpoint_alive == "dead" and not facts.busy_state.startswith("busy"):
            slot_class = SlotClass.DEAD
            blocker = pres if pres != "clean" else "dead-endpoint"
            detail = f"endpoint dead ({pres})"
        elif facts.busy_state.startswith("busy") or (age_secs is not None and age_secs < cfg.t_quiet):
            slot_class = SlotClass.LIVE
            blocker = "none"
            detail = f"active worker ({facts.busy_state})"
        elif age_secs is not None and age_secs >= cfg.t_dead:
            slot_class = SlotClass.DEAD
            blocker = pres if pres != "clean" else "dead-timeout"
            detail = f"silent {age_secs}s >= t_dead ({cfg.t_dead}s)"
        elif age_secs is not None and age_secs >= cfg.t_quiet:
            slot_class = SlotClass.QUIET
            blocker = pres if pres != "clean" else "quiet"
            detail = f"quiet {age_secs}s >= t_quiet ({cfg.t_quiet}s)"
        else:
            slot_class = SlotClass.HELD_UNVERIFIED
            blocker = "unknown-liveness"
            detail = f"crew={facts.crew_state} busy={facts.busy_state} ep={facts.endpoint_alive}"
    elif ownership == "this-home" and task_id and rec_match is None:
        # Check if an active task in this home recorded this slot in data/<id>/skipped-copies.tsv.
        tsv = eff_data / task_id / "skipped-copies.tsv"
        is_recorded_skipped = False
        if (eff_state / f"{task_id}.meta").is_file() and tsv.is_file() and not tsv.is_symlink():
            with contextlib.suppress(OSError, UnicodeDecodeError):
                for ln in tsv.read_text(encoding="utf-8", errors="replace").splitlines():
                    sp = ln.split("\t", 1)[0]
                    if sp and same_path(canonical_dir(sp) or sp, slot_path):
                        is_recorded_skipped = True
                        break
        if is_recorded_skipped:
            slot_class = SlotClass.HELD
            blocker = "skipped-preservation"
            detail = f"skipped preserve slot held by {row.lease_holder}"
        elif inv.complete and not procs:
            slot_class = SlotClass.ORPHAN
            blocker = pres if pres != "clean" else "orphan-ready"
            detail = f"lease {row.lease_holder} has no matching active record in visible homes ({pres})"
        elif procs:
            slot_class = SlotClass.HELD_UNVERIFIED
            blocker = "process-live"
            detail = f"unrecorded slot has live processes ({len(procs)})"
        else:
            slot_class = SlotClass.HELD_UNVERIFIED
            blocker = "incomplete-visibility"
            detail = "visibility incomplete"
    else:
        # ownership == "none"
        if row.destroying or row.owner_pid is not None:
            if procs:
                slot_class = SlotClass.LIVE
                blocker = "process-live"
                detail = f"process-leased/active ({len(procs)} proc(s))"
            elif inv.complete:
                slot_class = SlotClass.ORPHAN
                blocker = pres if pres != "clean" else "orphan-ready"
                detail = f"no active home record or live process ({pres})"
            else:
                slot_class = SlotClass.HELD_UNVERIFIED
                blocker = "incomplete-visibility"
                detail = "cannot prove ORPHAN with incomplete home visibility"
        elif inv.complete and not procs:
            slot_class = SlotClass.ORPHAN
            blocker = pres if pres != "clean" else "orphan-ready"
            detail = f"in-use row with no owner record or process ({pres})"
        else:
            slot_class = SlotClass.HELD_UNVERIFIED
            blocker = "process-live" if procs else "incomplete-visibility"
            detail = "process active or incomplete visibility"

    return PoolSlotReport(
        pool_dir=pool_dir,
        slot_name=row.name,
        slot_path=slot_path,
        slot_class=slot_class,
        ownership=ownership,
        preservation=pres,
        blocker=blocker,
        reap_ready=reap_ready,
        leased=row.leased,
        lease_holder=row.lease_holder,
        lease_id=row.lease_id,
        task_id=task_id,
        owner_home=owner_home,
        age_secs=age_secs,
        detail=detail,
    )


def classify_pool(req: ClassifyPoolRequest, ports: CustodyPorts) -> PoolClassificationReport:
    """Strictly read-only classification of all pool slots and single-snapshot heartbeat summary."""
    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    cfg = PoolLivenessConfig()
    now = ports.clock()
    inv = enumerate_local_homes(eff_home, eff_state, tolerant=True)
    pools = _discover_pool_dirs(req, eff_home=eff_home, eff_state=eff_state)

    # Map canonical copy/worktree/prior_worktree paths -> owning (home, task_id, fields)
    ref_map: dict[str, tuple[Path, str, dict[str, str]]] = {}
    current_records: list[tuple[Path, str, dict[str, str], Path]] = []
    prior_records: list[tuple[Path, str, dict[str, str], Path]] = []
    for hdir, tid, mpath, fields in inv.records:
        for k in ("worktree", "home"):
            val = fields.get(k)
            if val:
                cv = canonical_dir(val) or Path(normalize_nonexistent_path(val))
                ref_map.setdefault(str(cv), (hdir, tid, fields))
                current_records.append((hdir, tid, fields, cv))
        for pval in _read_meta_list(mpath, "prior_worktree"):
            pv = canonical_dir(pval) or Path(normalize_nonexistent_path(pval))
            prior_records.append((hdir, tid, fields, pv))

    slot_reports: list[PoolSlotReport] = []
    notes = list(inv.notes)
    visibility_complete = inv.complete

    total_slots = 0
    leased_slots = 0
    available_slots = 0
    in_use_slots = 0
    destroying_slots = 0

    parsed_pools: list[tuple[Path, StrictPoolState]] = []
    unleased_probe_paths: list[Path] = []
    pool_row_meta: list[tuple[Path, StrictStateRow, Path, bool]] = []
    ambiguous_slots: set[tuple[str, str]] = set()

    for pool_dir in pools:
        state_file = pool_dir / "treehouse-state.json"
        try:
            st = parse_treehouse_state_strict(state_file)
        except ValueError as exc:
            visibility_complete = False
            notes.append(f"corrupt state {state_file}: {exc}")
            # Record one synthetic unverified entry if state cannot be parsed
            slot_reports.append(
                PoolSlotReport(
                    pool_dir=pool_dir,
                    slot_name="<corrupt>",
                    slot_path=pool_dir,
                    slot_class=SlotClass.HELD_UNVERIFIED,
                    ownership="unverified",
                    preservation="unverifiable",
                    blocker="state-corrupt",
                    reap_ready=False,
                    leased=False,
                    lease_holder=None,
                    lease_id=None,
                    task_id=None,
                    owner_home=None,
                    age_secs=None,
                    detail=str(exc),
                )
            )
            in_use_slots += 1
            total_slots += 1
            continue
        parsed_pools.append((pool_dir, st))
        rows_by_slot: dict[str, list[StrictStateRow]] = {}
        for state_row in st.rows:
            rows_by_slot.setdefault(str(state_row.real_path or Path(normalize_nonexistent_path(state_row.path))), []).append(state_row)
        for slot_key, slot_rows in rows_by_slot.items():
            slot_path = Path(slot_key)
            row = (
                next((r for r in slot_rows if r.leased), None)
                or next((r for r in slot_rows if r.destroying or r.owner_pid is not None), None)
                or slot_rows[0]
            )
            total_slots += 1
            if any(r.destroying for r in slot_rows):
                destroying_slots += 1
            if any(r.leased for r in slot_rows):
                leased_slots += 1
            base_in_use = (
                any(r.leased or r.owner_pid is not None or r.destroying for r in slot_rows)
                or _find_overlapping_record(slot_path, ref_map, current_records) is not None
                or any(paths_overlap(ppath, slot_path) for _, _, _, ppath in prior_records)
            )
            if not base_in_use:
                leg_st, _, _ = _read_legacy_slot_owner(slot_path)
                if leg_st != "absent":
                    base_in_use = True
                else:
                    unleased_probe_paths.append(slot_path)
            if len(slot_rows) > 1 or any(sum(1 for other in st.rows if other.name == r.name) > 1 for r in slot_rows):
                ambiguous_slots.add((str(pool_dir), str(slot_path)))
                base_in_use = True
            pool_row_meta.append((pool_dir, row, slot_path, base_in_use))

    base_active = [m for m in pool_row_meta if m[3]]
    unleased_cwd_err = False
    unleased_cwd_procs: Sequence[ProcessEntry] = ()
    prefetched_open_err: str | None = None
    prefetched_open_procs: Sequence[ProcessEntry] = ()
    prefetched_done = False
    if unleased_probe_paths and base_active:
        # Combine cwd + open-file probe into a single system-wide lsof pass when active rows already require open files.
        try:
            all_paths = list(unleased_probe_paths) + [m[2] for m in base_active]
            prefetched_open_procs = ports.runtime.process_snapshot(all_paths, include_open_files=True)
            unleased_cwd_procs = tuple(p for p in prefetched_open_procs if p.cwd is not None)
            prefetched_done = True
        except CustodyUnaskedError as exc:
            unleased_cwd_err = True
            prefetched_open_err = str(exc)
            prefetched_done = True
    elif unleased_probe_paths:
        try:
            unleased_cwd_procs = ports.runtime.process_snapshot(unleased_probe_paths, include_open_files=False)
        except CustodyUnaskedError:
            unleased_cwd_err = True

    active_rows: list[tuple[Path, StrictStateRow, Path]] = []
    for pool_dir, row, slot_path, base_in_use in pool_row_meta:
        in_use_candidate = base_in_use
        if not in_use_candidate:
            if unleased_cwd_err:
                in_use_candidate = True
            else:
                in_use_candidate = any(
                    is_at_or_under(p.held_path or p.cwd or "", slot_path) for p in unleased_cwd_procs
                )
        if not in_use_candidate:
            available_slots += 1
            continue
        in_use_slots += 1
        active_rows.append((pool_dir, row, slot_path))

    bulk_proc_err: str | None = prefetched_open_err
    bulk_procs: Sequence[ProcessEntry] = prefetched_open_procs
    if active_rows and not prefetched_done:
        try:
            bulk_procs = ports.runtime.process_snapshot([sp for _, _, sp in active_rows], include_open_files=True)
        except CustodyUnaskedError as exc:
            bulk_proc_err = str(exc)

    for pool_dir, row, slot_path in active_rows:
        slot_procs: Sequence[ProcessEntry] = ()
        if bulk_proc_err is None:
            slot_procs = tuple(
                p for p in bulk_procs if is_at_or_under(p.held_path or p.cwd or "", slot_path)
            )
        slot_reports.append(
            _compute_slot_report(
                pool_dir=pool_dir,
                row=row,
                inv=inv,
                eff_home=eff_home,
                eff_state=eff_state,
                eff_data=eff_data,
                eff_config=eff_config,
                cfg=cfg,
                ports=ports,
                now=now,
                ref_map=ref_map,
                current_records=current_records,
                prior_records=prior_records,
                preloaded_procs=(slot_procs, bulk_proc_err),
                ambiguous_rows=(str(pool_dir), str(slot_path)) in ambiguous_slots,
            )
        )

    counts = {c: 0 for c in SlotClass}
    pres_counts: dict[Preservation, int] = {
        "clean": 0,
        "unlanded-dirty": 0,
        "unlanded-unpushed": 0,
        "unverifiable": 0,
    }
    for sr in slot_reports:
        counts[sr.slot_class] += 1
        if sr.ownership != "other-home":
            pres_counts[sr.preservation] += 1

    heartbeat = PoolHeartbeatSummary(
        total_slots=total_slots,
        leased_slots=leased_slots,
        available_slots=available_slots,
        in_use_slots=in_use_slots,
        destroying_slots=destroying_slots,
        finished=counts[SlotClass.FINISHED],
        failed=counts[SlotClass.FAILED],
        held=counts[SlotClass.HELD],
        live=counts[SlotClass.LIVE],
        quiet=counts[SlotClass.QUIET],
        dead=counts[SlotClass.DEAD],
        orphan=counts[SlotClass.ORPHAN],
        other_home=counts[SlotClass.OTHER_HOME],
        unverified=counts[SlotClass.HELD_UNVERIFIED],
        clean=pres_counts["clean"],
        unlanded_dirty=pres_counts["unlanded-dirty"],
        unlanded_unpushed=pres_counts["unlanded-unpushed"],
        unverifiable=pres_counts["unverifiable"],
    )

    return PoolClassificationReport(
        t_quiet=cfg.t_quiet,
        t_dead=cfg.t_dead,
        t_rewake=cfg.t_rewake,
        visibility_complete=visibility_complete,
        visibility_notes=tuple(notes),
        slots=tuple(slot_reports),
        heartbeat=heartbeat,
        pool_roots=tuple(str(p) for p in pools),
    )


# ---------------------------------------------------------------------------
# Entry Point 2: owes_slot_return (pure derived query)
# ---------------------------------------------------------------------------


def _custody_close_marker_path(state_dir: Path, task_id: str) -> Path:
    return state_dir / f"{task_id}.custody-close"


def _write_custody_close_marker(
    state_dir: Path,
    task_id: str,
    *,
    spawn_gen: str,
    route: str,
    return_slot: str | None,
    finalize_started: bool,
) -> None:
    marker = _custody_close_marker_path(state_dir, task_id)
    if os.path.lexists(marker) and marker.is_symlink():
        raise CustodyRefusal("teardown-entry-preflight", "close-marker-symlink", f"close marker {marker} is a symlink")
    payload = {
        "spawn_gen": spawn_gen,
        "route": route,
        "return_slot": return_slot,
        "finalize_started": bool(finalize_started),
    }
    _atomic_write_text(marker, json.dumps(payload, indent=2) + "\n", mode=0o600)


def _clear_custody_close_marker(state_dir: Path, task_id: str) -> None:
    marker = _custody_close_marker_path(state_dir, task_id)
    if os.path.lexists(marker) and not marker.is_symlink():
        with contextlib.suppress(OSError):
            marker.unlink()


def owes_slot_return(home: Path, state_dir: Path, task_id: str) -> OwedSlotStatus:
    """Derive interrupted-teardown slot debt solely from (meta, state/<id>.custody-close, backlog-close, treehouse-state.json)."""
    if not TASK_ID_RE.match(task_id):
        return OwedSlotStatus(False, None, None, "invalid-id", "invalid task id")
    meta_path = state_dir / f"{task_id}.meta"
    if not os.path.lexists(meta_path) or meta_path.is_symlink() or not meta_path.is_file():
        return OwedSlotStatus(False, None, None, "no-meta", "no regular meta record")
    try:
        meta = _read_meta(meta_path)
    except (OSError, UnicodeDecodeError) as exc:
        return OwedSlotStatus(True, None, None, "unreadable-meta", str(exc))

    kind = meta.get("kind") or "ship"
    if kind == "secondmate" or meta.get("remote_host"):
        return OwedSlotStatus(False, None, None, "non-local-worker", "not a local pool crewmate")

    worktree = meta.get("worktree") or ""
    project = meta.get("project") or ""
    spawn_gen = meta.get("spawn_gen") or ""

    # Legacy fallback recognition for pre-C01 interrupted teardowns
    legacy_marker = state_dir / f"{task_id}.teardown-return-pending"
    if os.path.lexists(legacy_marker):
        if legacy_marker.is_symlink():
            return OwedSlotStatus(True, worktree or None, None, "legacy-symlink", "legacy return-pending symlink present")
        try:
            lmeta = _read_meta(legacy_marker)
            if lmeta.get("spawn_gen", "") == spawn_gen:
                return OwedSlotStatus(True, lmeta.get("slot") or worktree or None, None, "legacy-marker", "legacy return-pending marker matches spawn_gen")
        except (OSError, UnicodeDecodeError):
            return OwedSlotStatus(True, worktree or None, None, "legacy-unreadable", "unreadable legacy return-pending marker")

    if not worktree or not project:
        return OwedSlotStatus(False, None, None, "no-worktree", "no worktree/project recorded")

    # Derive interrupted finalize from Firstmate-owned state/<id>.custody-close OR backlog-close marker + pool lease.
    # Never read worker-writable data/<id>/custody-plan.json.
    finalize_active = False
    source = "none"
    plan_return_slot: str | None = None
    close_marker = _custody_close_marker_path(state_dir, task_id)
    if os.path.lexists(close_marker):
        if close_marker.is_symlink() or not close_marker.is_file():
            return OwedSlotStatus(True, worktree or None, None, "unreadable-close-marker", "custody-close marker is not a regular file")
        try:
            pdata = json.loads(_read_regular_bytes(close_marker).decode("utf-8"))
        except (OSError, ValueError) as exc:
            return OwedSlotStatus(True, worktree or None, None, "unreadable-close-marker", str(exc))
        if isinstance(pdata, dict) and pdata.get("spawn_gen", "") == spawn_gen:
            if pdata.get("route") in ("held", "shared", "keep", "reassigned"):
                return OwedSlotStatus(False, None, None, "custody-close", f"route={pdata.get('route')} retains/leaves slot intentionally")
            if pdata.get("return_slot"):
                plan_return_slot = str(pdata["return_slot"])
            if pdata.get("finalize_started"):
                finalize_active = True
                source = "custody-close"
    backlog_close = state_dir / f"{task_id}.backlog-close"
    if not finalize_active and os.path.lexists(backlog_close):
        finalize_active = True
        source = "backlog-close"

    if not finalize_active:
        return OwedSlotStatus(False, None, None, "active-task", "teardown finalize has not reserved/begun")

    wt_canon = canonical_dir(worktree) or Path(normalize_nonexistent_path(worktree))
    slot_canon: Path | None = None
    if plan_return_slot:
        slot_canon = canonical_dir(plan_return_slot) or Path(normalize_nonexistent_path(plan_return_slot))
    elif is_pool_slot(Path(project), wt_canon):
        slot_canon = wt_canon
    else:
        enc = _enclosing_pool_slot(Path(project), wt_canon)
        slot_canon = enc if enc is not None else wt_canon

    state_json = slot_canon.parent.parent / "treehouse-state.json"
    if not os.path.lexists(state_json):
        if plan_return_slot:
            return OwedSlotStatus(True, str(slot_canon), None, "pool-state-unavailable", f"recorded return slot has no readable {state_json}")
        return OwedSlotStatus(False, None, None, source, "recorded copy has no sibling treehouse-state.json")
    try:
        st = parse_treehouse_state_strict(state_json)
        rows = _match_slot_rows(st, slot_canon)
        if rows and any(r.leased for r in rows):
            leased_row = next((r for r in rows if r.leased), None)
            holder = leased_row.lease_holder if leased_row else None
            own, _, tid, _ = parse_lease_holder(holder, this_home=home)
            if (own == "this-home" and tid == task_id) or holder == task_id:
                return OwedSlotStatus(True, str(slot_canon), holder, source, f"slot still leased to {holder}")
            if holder:
                inv_ow = enumerate_local_homes(home, state_dir, tolerant=True)
                matched_ho, _, _ = _find_matching_peer_handoff(
                    inv_ow,
                    slot=slot_canon,
                    lease_holder=holder,
                    lease_id=leased_row.lease_id if leased_row else None,
                    target_home=home,
                    target_task=task_id,
                )
                if matched_ho:
                    return OwedSlotStatus(True, str(slot_canon), holder, source, f"slot still leased to handed-off holder {holder}")
    except ValueError as exc:
        return OwedSlotStatus(True, str(slot_canon), None, "corrupt-pool-state", str(exc))
    leg_st, leg_task, _ = _read_legacy_slot_owner(slot_canon)
    if leg_st == "present" and leg_task == task_id:
        return OwedSlotStatus(True, str(slot_canon), None, source, "legacy .fm-slot-owner claim still held")
    return OwedSlotStatus(False, None, None, source, "pool slot already released")


# ---------------------------------------------------------------------------
# Entry Point 3: acquire_copy (programmatic get --lease, idle proof, skip, provision/adopt)
# ---------------------------------------------------------------------------


def pool_slots_hold_no_current_copy(
    home: Path,
    project: Path,
    state_dir: Path,
    *,
    ports: CustodyPorts | None = None,
) -> list[str]:
    """Fail closed if any current pool slot strictly contains any live local record's worktree= unleased."""
    p = ports or CustodyPorts.production()
    inv = enumerate_local_homes(home, state_dir, tolerant=True)
    cached_th = _CachedTreehouse(p.treehouse)
    warnings = [f"warning: {n}; its task records were not checked for a current copy inside a Treehouse pool slot" for n in inv.notes]

    for hdir, tid, _, fields in inv.records:
        copy_raw = fields.get("worktree")
        if not copy_raw:
            continue
        copy_real = canonical_dir(copy_raw)
        if copy_real is None:
            continue
        # Walk enclosing parents looking for a pool slot
        enc: Path | None = None
        cur = copy_real.parent
        while cur != cur.parent:
            if (cur.parent.parent / "treehouse-state.json").is_file() and is_pool_slot(project, cur):
                enc = cur
                break
            cur = cur.parent
        if enc is None:
            continue
        state_file = enc.parent.parent / "treehouse-state.json"
        try:
            st = parse_treehouse_state_strict(state_file)
        except ValueError as exc:
            msg_exc = str(exc)
            if "escaped entry path for entry" in msg_exc or "relative entry path for entry" in msg_exc:
                rem_s = (
                    f"Have the pool owner remove or rename the offending entry so its recorded path is absolute "
                    f"and contains no TSV-escaped characters, then retry; a lease does not clear this refusal. "
                    f"(cd '{project}' && treehouse status)"
                )
            else:
                rem_s = f"A lease does not clear this refusal; inspect the pool with: (cd '{project}' && treehouse status)"
            # fm-guard: pool-slot-allocation-live-copy
            raise CustodyRefusal(
                "pool-slot-allocation-live-copy",
                "corrupt-pool-state",
                f"Treehouse pool slot {enc} contains task {tid}'s current copy {copy_real} and Treehouse state {state_file} cannot be read: {exc}; refusing allocation before treehouse get",
                remedy=rem_s,
            )
        s_state, _rows, slot_name, _lh, _lid = _classify_slot_rows(st, enc, inv.homes)
        if s_state == "held":
            continue
        if s_state == "unrecorded":
            # fm-guard: pool-slot-allocation-live-copy
            raise CustodyRefusal(
                "pool-slot-allocation-live-copy",
                "unrecorded-enclosing-slot",
                f"Treehouse pool slot {enc} contains task {tid}'s current copy {copy_real} and has no entry in Treehouse state {state_file}; refusing allocation before treehouse get",
                remedy=f"A lease does not clear this refusal; inspect the pool with: (cd '{project}' && treehouse status)",
            )
        if s_state == "conflicting":
            # fm-guard: pool-slot-allocation-live-copy
            raise CustodyRefusal(
                "pool-slot-allocation-live-copy",
                "conflicting-enclosing-slot",
                f"Treehouse pool slot {enc} contains task {tid}'s current copy {copy_real} and has conflicting lease records in Treehouse state {state_file}, including an unleased entry, so its hold cannot be proved; refusing allocation before treehouse get",
                remedy=f"Inspect the pool with: (cd '{project}' && treehouse status); report the conflicting entries for repair before retrying. A lease cannot reliably clear this conflict.",
            )
        if s_state == "recovered":
            # fm-guard: pool-slot-allocation-live-copy
            raise CustodyRefusal(
                "pool-slot-allocation-live-copy",
                "recovered-enclosing-slot",
                f"Treehouse pool slot {enc} contains task {tid}'s current copy {copy_real} and is not a Firstmate home and carries Treehouse's recovered-state lease in {state_file}; refusing allocation before treehouse get",
                remedy=f"treehouse lease refuses a slot that is already leased; inspect it with: (cd '{project}' && treehouse status)",
            )
        currency, cur_name = _pool_slot_currency(cached_th, project, enc, slot_name)
        if currency == "superseded":
            continue  # Superseded unleased slot is not handed out by fresh get
        lease_holder_s = format_lease_holder(hdir, tid)
        if currency == "current":
            remedy_u = f"To hold that slot in place without touching its contents, run: (cd '{project}' && treehouse lease '{cur_name}' --lease-holder '{lease_holder_s}')"
        else:
            remedy_u = f"To hold that slot in place without touching its contents, confirm that treehouse status run from {project} lists slot {slot_name} at {enc}, then run: (cd '{project}' && treehouse lease '{slot_name}' --lease-holder '{lease_holder_s}')"
        # fm-guard: pool-slot-allocation-live-copy
        raise CustodyRefusal(
            "pool-slot-allocation-live-copy",
            "unleased-enclosing-slot",
            f"Treehouse pool slot {enc} contains task {tid}'s current copy {copy_real} and is not leased in Treehouse state {state_file}; refusing allocation before treehouse get",
            remedy=remedy_u,
        )
    return warnings


def _wiring_sha(path: Path) -> str:
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        body = b"link:" + os.fsencode(os.readlink(path))
    elif stat.S_ISREG(st.st_mode):
        body = path.read_bytes()
    else:
        body = b"other"
    return f"{hashlib.sha256(body).hexdigest()}:{stat.S_IFMT(st.st_mode):o}:{stat.S_IMODE(st.st_mode):o}"


def _exclude_rel_path(worktree: Path, rel: str) -> None:
    ex = _git(worktree, "rev-parse", "--git-path", "info/exclude")
    if ex.returncode != 0 or not ex.stdout.strip():
        return
    ep = Path(ex.stdout.strip())
    if not ep.is_absolute():
        ep = worktree / ep
    ep.parent.mkdir(parents=True, exist_ok=True)
    existing = ep.read_text(encoding="utf-8", errors="replace").splitlines() if ep.exists() else []
    if rel not in existing:
        with ep.open("a", encoding="utf-8") as fh:
            fh.write(rel + "\n")


def merge_kept_settings(kept_path: Path, active_path: Path, task_id: str, worktree: Path) -> str:
    """Preserve foreign hook and permission entries into active settings file without keeping override keys."""
    try:
        old = json.loads(kept_path.read_text(encoding="utf-8"))
        if not isinstance(old, dict):
            raise ValueError("not a JSON object")
        source_desc = ""
    except (OSError, ValueError) as exc:
        old = None
        source_desc = ""
        rel = os.path.relpath(active_path, worktree)
        for ref in (f":{rel}", f"HEAD:{rel}"):
            shown = _git(worktree, "show", ref)
            if shown.returncode != 0:
                continue
            try:
                cand = json.loads(shown.stdout)
            except ValueError:
                continue
            if isinstance(cand, dict):
                old = cand
                source_desc = "the version staged in the index" if ref.startswith(":") else "the committed version"
                break
        if old is None:
            return (
                f"the kept settings {kept_path} do not parse ({exc}): they stay byte for byte at that path, "
                "the fresh wiring is written without them, and protections that exist only in those bytes are NOT effective"
            )
    fresh = json.loads(active_path.read_text(encoding="utf-8"))
    ours = ("fm-busy-event.sh", "fm-jev-guard-hook.sh")

    def is_foreign(entry: Any) -> bool:
        hooks = entry.get("hooks") if isinstance(entry, dict) else None
        if not isinstance(hooks, list):
            return True
        return not all(
            isinstance(h, dict) and any(m in str(h.get("command", "")) for m in ours) and task_id in str(h.get("command", ""))
            for h in hooks
        )

    merged = dict(fresh)
    merged_hooks = dict(old.get("hooks") if isinstance(old.get("hooks"), dict) else {})
    for event, entries in (fresh.get("hooks") or {}).items():
        cur_list = merged_hooks.get(event, [])
        kept_entries = [e for e in cur_list if is_foreign(e)] if isinstance(cur_list, list) else []
        merged_hooks[event] = kept_entries + entries
    merged["hooks"] = merged_hooks
    rules = old.get("permissions") if isinstance(old.get("permissions"), dict) else {}
    filtered_rules = {k: rules[k] for k in ("allow", "deny", "ask") if k in rules}
    if filtered_rules:
        merged["permissions"] = filtered_rules
    _atomic_write_text(active_path, json.dumps(merged, separators=(",", ":")) + "\n", mode=stat.S_IMODE(os.stat(kept_path).st_mode))
    if source_desc:
        return (
            f"the kept settings {kept_path} did not parse; merged hook and permission entries from {source_desc} "
            f"into the fresh wiring at {active_path}"
        )
    return f"merged the worker's kept hook and permission entries into the fresh wiring at {active_path}; its other keys are not carried over"


def _wiring_paths_for_harness(harness: str, wt: Path, state_dir: Path, task_id: str, kind: str) -> list[Path]:
    res = subprocess.run(
        [
            "bash",
            "-c",
            '. "$1/fm-control-lib.sh"; fm_control_harness_wiring_paths "$2" "$3" "$4" "$5" "$6"',
            "_",
            str(BIN_DIR),
            harness,
            str(wt),
            str(state_dir),
            task_id,
            kind,
        ],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    return [Path(ln) for ln in res.stdout.splitlines() if ln]


def keep_edited_wiring(harness: str, wt: Path, state_dir: Path, task_id: str, kind: str) -> tuple[Path | None, list[str]]:
    """Save worker-edited launch artifacts beside regenerated wiring on adopted relaunch."""
    notes: list[str] = []
    kept_settings: Path | None = None
    wiring_sha_file = state_dir / f"{task_id}.wiring-sha"
    prior_map: dict[str, tuple[str, str]] = {}
    if wiring_sha_file.is_file():
        for ln in wiring_sha_file.read_text(encoding="utf-8", errors="replace").splitlines():
            parts = ln.split()
            if len(parts) >= 2:
                prior_map[parts[1]] = (parts[0], parts[2] if len(parts) > 2 else "")
    wt_real = canonical_dir(wt) or wt
    for path in _wiring_paths_for_harness(harness, wt_real, state_dir, task_id, kind):
        try:
            rel = os.path.relpath(path, wt_real)
        except ValueError:
            continue
        if rel.startswith(".."):
            continue
        if not os.path.lexists(path):
            continue
        got = _wiring_sha(path)
        want, tag = prior_map.get(rel, ("", ""))
        if want and want == got:
            if rel == ".claude/settings.local.json" and tag == "merged":
                merge_base = state_dir / f"{task_id}.settings-merge-base"
                shutil.copy2(path, merge_base)
                kept_settings = merge_base
            continue
        n = 0
        ts = int(time.time())
        while True:
            kept = Path(f"{path}.fm-kept.{ts}.{n}")
            if not os.path.lexists(kept):
                break
            n += 1
        shutil.copy2(path, kept, follow_symlinks=False)
        if _wiring_sha(kept) != got:
            # fm-guard: slot-adopt-kept-wiring
            raise CustodyRefusal(
                "slot-adopt-kept-wiring",
                "kept-copy-verify-failed",
                f"kept copy {kept} digest did not match {path}",
            )
        if rel == ".claude/settings.local.json":
            kept_settings = kept
        kept_rel = os.path.relpath(kept, wt_real)
        _exclude_rel_path(wt_real, kept_rel)
        notes.append(f"kept the worker's edited launch artifact {rel} byte for byte at {kept_rel}; the fresh wiring is written beside it")
        if rel != ".claude/settings.local.json":
            if not want:
                notes.append(f"kept aside; no prior launch record to compare: {rel} is set aside at {kept} and the regenerated {rel} replaced it")
            else:
                notes.append(f"WARNING: the worker's edits to {rel} are set aside at {kept} and are no longer active; the regenerated {rel} replaced them")
    return kept_settings, notes


def record_wiring(harness: str, wt: Path, state_dir: Path, task_id: str, kind: str, *, merged_settings: bool = False) -> None:
    wt_real = canonical_dir(wt) or wt
    lines: list[str] = []
    for path in _wiring_paths_for_harness(harness, wt_real, state_dir, task_id, kind):
        try:
            rel = os.path.relpath(path, wt_real)
        except ValueError:
            continue
        if rel.startswith("..") or not os.path.lexists(path):
            continue
        suffix = " merged" if (merged_settings and rel == ".claude/settings.local.json") else ""
        lines.append(f"{_wiring_sha(path)} {rel}{suffix}")
    _atomic_write_text(state_dir / f"{task_id}.wiring-sha", ("\n".join(lines) + "\n") if lines else "")


def _relaunch_journal_verdict(journal_path: Path, task_id: str) -> tuple[str, str]:
    """Classify state/<id>.control-relaunch matching bin/fm-control-lib.sh fm_control_relaunch_journal_verdict."""
    if not os.path.lexists(journal_path):
        return "absent", ""
    if journal_path.is_symlink() or not journal_path.is_file():
        return "unreadable", "not a regular file or is a symlink"
    try:
        raw = _read_regular_bytes(journal_path).decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        return "unreadable", str(exc)
    fields: dict[str, list[str]] = {}
    for ln in raw.splitlines():
        if "=" in ln:
            k, v = ln.split("=", 1)
            fields.setdefault(k, []).append(v)

    def exact(key: str) -> str | None:
        vals = fields.get(key)
        return vals[0] if vals and len(vals) == 1 and vals[0] else None

    if exact("task") != task_id:
        return "unreadable", "task= does not match"
    phase = exact("phase") or ""
    if phase == "complete":
        return "complete", phase
    if phase.startswith("failed:") and len(phase) > len("failed:"):
        rb = exact("rollback") or ""
        if rb.startswith("instructions-restored-agent-state-"):
            st_tail = rb[len("instructions-restored-agent-state-") :]
            if not st_tail or not re.fullmatch(r"[A-Za-z0-9._-]+", st_tail):
                rb = ""
        if rb in ("prior-record-kept", "prior-record-kept-agent-dead", "instructions-restored"):
            return "failed-closed", phase
        if rb == "instructions-restored-agent-alive" or rb.startswith("instructions-restored-agent-state-"):
            return "failed-needs-stopped", phase
        return "failed-open", phase
    return "in-flight", phase


def _wiring_free_for_relocation(wt: Path, state_dir: Path, task_id: str) -> None:
    """Refuse relocation onto a copy that already holds any harness launch artifact."""
    script = (
        'set -u; . "$1/fm-control-lib.sh"; '
        'while IFS= read -r h; do '
        '  while IFS= read -r path; do '
        '    case "$path" in "$2/"*) rel=${path#"$2/"} ;; *) continue ;; esac; '
        '    if [ -e "$path" ] || [ -L "$path" ]; then printf "%s\\n" "$rel"; exit 0; fi; '
        '  done < <(fm_control_harness_wiring_paths "$h" "$2" "$3" "$4"); '
        'done < <(fm_control_harnesses)'
    )
    res = subprocess.run(
        ["bash", "-c", script, "_", str(BIN_DIR), str(wt), str(state_dir), task_id],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    found = res.stdout.strip().splitlines()[0] if res.stdout.strip() else ""
    if found:
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal(
            "pooled-copy-no-discard",
            "relocate-wiring-exists",
            f"the fresh copy {wt} already holds harness file {found}, which relocation would overwrite or delete; use a clean pool slot",
        )


def _git_bytes(copy: Path, *args: str) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        ["git", "-C", str(copy), *args],
        env=_clean_git_env(optional_locks=True),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
    )


def _status_entries_bytes(raw: bytes) -> Iterator[tuple[bytes, bytes, bytes | None]]:
    """Parse git status --porcelain=v1 -z output yielding (code, path, other)."""
    fields = raw.split(b"\0")
    i = 0
    while i < len(fields):
        entry = fields[i]
        i += 1
        if len(entry) < 4:
            continue
        code, path = entry[:2], entry[3:]
        if b"R" in code or b"C" in code:
            other = fields[i] if i < len(fields) else b""
            i += 1
            yield code, path, other
            continue
        yield code, path, None


def _own_line_paths_bytes(copy: Path, tip: str, head: str) -> set[bytes]:
    """First-parent commit-line touched paths from tip to head (ignoring side-branch merge trees)."""
    r1 = _git_bytes(
        copy,
        "-c",
        "diff.ignoreSubmodules=none",
        "log",
        "--first-parent",
        "--no-merges",
        "--no-renames",
        "--ignore-submodules=none",
        "--name-only",
        "-z",
        "--format=",
        head,
        "--not",
        tip,
    )
    if r1.returncode != 0:
        raise CustodyUnaskedError(f"git log failed in {copy}: {r1.stderr.decode('utf-8', 'replace')}")
    own = {part for part in r1.stdout.split(b"\0") if part}
    revs = _git_bytes(copy, "rev-list", "--first-parent", "--merges", head, "--not", tip)
    if revs.returncode != 0:
        raise CustodyUnaskedError(f"git rev-list failed in {copy}: {revs.stderr.decode('utf-8', 'replace')}")
    for merge in revs.stdout.decode("utf-8", "replace").split():
        sh = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "show", "--cc", "--ignore-submodules=none", "--name-only", "-z", "--format=", merge)
        if sh.returncode in (0, 128):
            own.update(part for part in sh.stdout.split(b"\0") if part)
    return own


def _flagged_changed_bytes(copy: Path) -> list[bytes]:
    """Return index-flagged paths (assume-unchanged / skip-worktree) whose working state differs."""
    ls_v = _git_bytes(copy, "ls-files", "-v", "-z")
    if ls_v.returncode != 0:
        raise CustodyUnaskedError(f"git ls-files -v failed in {copy}")
    flagged: list[tuple[bytes, bytes]] = []
    for row in ls_v.stdout.split(b"\0"):
        if len(row) < 2:
            continue
        tag, path = row[:1], row[2:]
        if tag.islower() or tag == b"S":
            flagged.append((tag, path))
    if not flagged:
        return []

    ls_s = _git_bytes(copy, "ls-files", "-s", "-z")
    if ls_s.returncode != 0:
        raise CustodyUnaskedError(f"git ls-files -s failed in {copy}")
    index: dict[bytes, list[bytes]] = {}
    for row in ls_s.stdout.split(b"\0"):
        if not row:
            continue
        fields, _, path = row.partition(b"\t")
        index.setdefault(path, fields.split())
    algo_res = _git_bytes(copy, "rev-parse", "--show-object-format")
    algo = algo_res.stdout.decode("utf-8", "replace").strip() if algo_res.returncode == 0 else "sha1"
    if not algo:
        algo = "sha1"

    def blob_id(data: bytes) -> str:
        h = hashlib.new(algo)
        h.update(f"blob {len(data)}\0".encode("ascii") + data)
        return h.hexdigest()

    found: list[bytes] = []
    regular: list[tuple[bytes, str, str, str]] = []
    copy_b = os.fsencode(copy)
    for tag, path in flagged:
        full = os.path.join(copy_b, path)
        if not os.path.lexists(full):
            if tag.islower() and tag != b"s":
                found.append(path)
            continue
        entry = index.get(path, [])
        if len(entry) < 2:
            found.append(path)
            continue
        mode, want = entry[0].decode("ascii", "replace"), entry[1].decode("ascii", "replace")
        if os.path.islink(full):
            if mode != "120000" or blob_id(os.readlink(full)) != want:
                found.append(path)
        elif not os.path.isfile(full):
            found.append(path)
        else:
            mode_have = "100755" if (os.stat(full).st_mode & 0o100) else "100644"
            regular.append((path, mode, want, mode_have))

    if regular:
        batch = [p for p, _, _, _ in regular if b"\n" not in p and not p.startswith(b'"') and not p.endswith(b"\r")]
        ids: dict[bytes, str] = {}
        if batch:
            hp = subprocess.run(
                ["git", "-C", str(copy), "hash-object", "--stdin-paths"],
                input=b"".join(p + b"\n" for p in batch),
                capture_output=True,
                env=_clean_git_env(optional_locks=True),
                check=False,
            )
            rows = hp.stdout.decode("utf-8", "replace").split()
            if hp.returncode == 0 and len(rows) == len(batch):
                ids.update(zip(batch, rows))
        for p, mode, want, mode_have in regular:
            if p not in ids:
                one = subprocess.run(
                    ["git", "-C", str(copy), "hash-object", "--", os.fsdecode(p)],
                    capture_output=True,
                    stdin=subprocess.DEVNULL,
                    env=_clean_git_env(optional_locks=True),
                    check=False,
                )
                ids[p] = one.stdout.decode("utf-8", "replace").strip()
            if ids.get(p, "") != want or mode_have != mode:
                found.append(p)
    return found


def _escape_drift_path(path_b: bytes) -> str:
    out: list[str] = []
    for byte in path_b:
        ch = chr(byte)
        if ch == "\\":
            out.append("\\\\")
        elif 0x20 <= byte < 0x7F:
            out.append(ch)
        else:
            out.append(f"\\x{byte:02x}")
    return "".join(out)


def _slot_drift_report(
    copy: Path,
    task_id: str,
    branch: str,
    base_sha: str,
    scope: Sequence[str],
    *,
    state_dir: Path | None = None,
    emit_stderr: bool = True,
) -> str:
    """Compute and optionally write/emit relaunch out-of-scope drift report."""
    scope_b = [s.encode("utf-8").rstrip(b"/") for s in scope if s]

    def in_scope(path_b: bytes) -> bool:
        return any(path_b == it or path_b.startswith(it + b"/") for it in scope_b)

    recorded: set[bytes] = set()
    if state_dir is not None:
        wf = state_dir / f"{task_id}.wiring-sha"
        if wf.is_file():
            for row in wf.read_bytes().splitlines():
                parts = row.split(None, 2)
                if len(parts) >= 2:
                    recorded.add(parts[1])

    def written(path_b: bytes) -> bool:
        m = re.fullmatch(rb"(.+)\.fm-kept\.[0-9]+\.[0-9]+", path_b, re.S)
        return path_b in recorded or bool(m and m.group(1) in recorded)

    copy_b = os.fsencode(copy)

    def wiring_only(path_b: bytes) -> bool:
        if written(path_b):
            return True
        full = os.path.join(copy_b, path_b)
        if not os.path.isdir(full) or os.path.islink(full):
            return False
        found = False
        for bdir, _dirs, files in os.walk(full):
            for name in files:
                found = True
                rel = os.path.relpath(os.path.join(bdir, name), copy_b)
                if not written(rel):
                    return False
        return found

    limits: list[str] = []
    proven: dict[bytes, str] = {}
    statuses: dict[bytes, set[str]] = {}

    def add(p_b: bytes, *labels: str) -> None:
        if in_scope(p_b):
            return
        proven.setdefault(p_b, "proven")
        for lb in labels:
            statuses.setdefault(p_b, set()).add(lb)

    def uncertain(p_b: bytes, *labels: str) -> None:
        if in_scope(p_b):
            return
        proven.setdefault(p_b, "uncertain")
        for lb in labels:
            statuses.setdefault(p_b, set()).add(lb)

    err_msg: str | None = None
    try:
        tip = _git(copy, "rev-parse", "--verify", "--quiet", "origin/main^{commit}").stdout.strip()
        hr = _git(copy, "rev-parse", "--verify", "HEAD")
        if hr.returncode != 0:
            raise CustodyUnaskedError("git rev-parse HEAD failed")
        heads = [hr.stdout.strip()]
        for marker in ("rebase-merge/orig-head", "rebase-apply/orig-head"):
            gp = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", marker)
            if gp.returncode == 0 and gp.stdout.strip():
                mp_o = Path(gp.stdout.strip())
                if mp_o.is_file():
                    orig = mp_o.read_text(encoding="utf-8", errors="replace").strip()
                    if orig and orig not in heads:
                        heads.append(orig)
        shallow = _git(copy, "rev-parse", "--is-shallow-repository").stdout.strip() == "true"
        for tip_head in heads:
            fork = _git(copy, "merge-base", tip, tip_head).stdout.strip() if tip else ""
            known = bool(fork)
            if not known:
                fork = base_sha
                limits.append(
                    f"the default branch tip or the fork point is unavailable; the recorded base {base_sha[:12]} is the reference, so inherited upstream paths may be listed as uncertain"
                )
            net_res = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "diff", "--no-renames", "-z", "--name-only", "--ignore-submodules=none", fork, tip_head)
            if net_res.returncode != 0:
                raise CustodyUnaskedError(f"git diff failed in {copy}")
            net = {p for p in net_res.stdout.split(b"\0") if p}
            own = _own_line_paths_bytes(copy, tip, tip_head) if known else set()
            for p_b in net:
                (add if known and p_b in own else uncertain)(p_b)
            if known:
                ex_res = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "log", "--cc", "--ignore-submodules=none", "--name-only", "-z", "--format=", tip_head, "--not", tip)
                if ex_res.returncode == 0:
                    exclusive = {p for p in ex_res.stdout.split(b"\0") if p}
                    for p_b in exclusive - net:
                        (add if p_b in own else uncertain)(p_b, "reverted-to-base")

        reflog = _git_bytes(copy, "reflog", "show", "--format=%H%x09%gs", f"refs/heads/{branch}")
        if reflog.returncode != 0:
            limits.append("the task branch reflog cannot be read, so a change the default branch absorbed and reverted may be missing from the list")
        else:
            seen_commits: set[str] = set()
            for row in reflog.stdout.decode("utf-8", "replace").splitlines():
                sha, _, subj = row.partition("\t")
                if not (subj.startswith("commit") or subj.startswith("cherry-pick")) or sha in seen_commits:
                    continue
                seen_commits.add(sha)
                sh = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "show", "--cc", "--ignore-submodules=none", "--name-only", "-z", "--format=", sha)
                if sh.returncode not in (0, 128):
                    continue
                for p_b in (x for x in sh.stdout.split(b"\0") if x):
                    if in_scope(p_b):
                        continue
                    now_b = _git_bytes(copy, "rev-parse", "--verify", "--quiet", "HEAD:" + os.fsdecode(p_b)).stdout.strip()
                    then_b = _git_bytes(copy, "rev-parse", "--verify", "--quiet", base_sha + ":" + os.fsdecode(p_b)).stdout.strip()
                    add(p_b, *(("reverted-to-base",) if now_b == then_b else ()))
        if shallow:
            limits.append("the copy is a shallow clone, so history before its cut-off cannot show who changed a path; the list may be incomplete")
        st_raw = _git_bytes(copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none", "--ignored=traditional")
        if st_raw.returncode != 0:
            raise CustodyUnaskedError(f"git status failed in {copy}")
        for code, path_b, other_b in _status_entries_bytes(st_raw.stdout):
            if other_b is not None:
                add(path_b)
                if other_b:
                    add(other_b)
                continue
            if code == b"!!":
                clean_p = path_b.rstrip(b"/")
                if wiring_only(clean_p):
                    continue
                if path_b.endswith(b"/"):
                    uncertain(clean_p, "ignored", "generated")
                else:
                    uncertain(path_b, "ignored")
            else:
                add(path_b.rstrip(b"/") if code == b"??" and path_b.endswith(b"/") else path_b)
        for p_b in _flagged_changed_bytes(copy):
            add(p_b)
    except (OSError, CustodyUnaskedError) as exc:
        err_msg = str(exc)

    lines: list[str] = []
    if err_msg is not None:
        lines.append(
            f"relaunch drift report for {task_id}: could not be produced ({err_msg.splitlines()[-1] if err_msg else 'error'}); this is a limitation of the report, not a statement that the task stayed in scope"
        )
    else:
        if not proven:
            lines.append(f"relaunch drift report for {task_id}: no out-of-scope path changed by this task's own work; the recorded scope is unchanged")
        else:
            lines.append(
                f"relaunch drift report for {task_id}: {len(proven)} out-of-scope path(s) changed by this task's own work; the recorded scope is unchanged (label = provenance[,status]; unusual bytes in a path are written as a doubled backslash or a backslash, x and two hex digits)"
            )
        for p_b in sorted(proven):
            labels = [proven[p_b]] + sorted(statuses.get(p_b, ()))
            lines.append(f"  drift: {','.join(labels)} {_escape_drift_path(p_b)}")
        for lim in dict.fromkeys(limits):
            lines.append(f"  limitation: {lim}")
        lines.append(
            "  a relaunch is not a new scope declaration: Vernant's push-time owned_paths gate stays the enforcement point, and a pool slot another task claims refuses the relaunch by name unless that task's record places its copy inside the slot"
        )
    full_report = "\n".join(lines) + "\n"

    written_file: Path | None = None
    if state_dir is not None and state_dir.is_dir():
        target_f = state_dir / f"{task_id}.drift-report.txt"
        drift_leftover_re = re.compile(rf"^\.{re.escape(task_id)}\.drift-report\.[A-Za-z0-9]{{6}}$")
        for leftover in state_dir.glob(f".{task_id}.drift-report.*"):
            if not drift_leftover_re.match(leftover.name):
                continue
            with contextlib.suppress(OSError):
                if not leftover.is_dir():
                    leftover.unlink()
        if not target_f.is_dir():
            with contextlib.suppress(OSError):
                _atomic_write_text(target_f, full_report, mode=0o600)
                written_file = target_f

    if emit_stderr:
        sample_keep = int(os.environ.get("FM_SLOT_DRIFT_SAMPLE", "20"))
        if written_file is None:
            sys.stderr.write(full_report)
        else:
            ign_count = 0
            summarized = False
            for idx_l, ln in enumerate(lines):
                if ln.startswith("  drift: "):
                    lbl = ln[9:].split(" ", 1)[0]
                    lbl_parts = set(lbl.split(","))
                    if (lbl == "uncertain" or lbl.startswith("uncertain,")) and "ignored" in lbl_parts:
                        ign_count += 1
                        if ign_count > sample_keep:
                            continue
                    print(ln, file=sys.stderr)
                    continue
                if not summarized and idx_l > 0:
                    if ign_count > sample_keep:
                        print(
                            f"  sampled: {ign_count} uncertain,ignored path(s); the first {sample_keep} are shown in this report, and every path of this report is listed in {written_file}",
                            file=sys.stderr,
                        )
                    summarized = True
                print(ln, file=sys.stderr)
            if not summarized and ign_count > sample_keep:
                print(
                    f"  sampled: {ign_count} uncertain,ignored path(s); the first {sample_keep} are shown in this report, and every path of this report is listed in {written_file}",
                    file=sys.stderr,
                )
    return full_report


def _check_slot_custody(
    project: Path,
    copy: Path,
    task_id: str,
    home: Path,
    state_dir: Path,
) -> tuple[bool, str, str]:
    """Fail-closed ownership & slot-lease verification before adopting or re-provisioning a copy."""
    real_copy = canonical_dir(copy)
    if real_copy is None:
        return False, "copy_unreadable", str(copy)
    inv = enumerate_local_homes(home, state_dir, tolerant=False)
    if not inv.complete:
        return False, "custody_unreadable", "a registered home or task record could not be read, so no other holder is proved absent"
    for hdir, otid, ompath, ofields in inv.records:
        if same_path(hdir, home) and otid == task_id:
            continue
        for fk in ("worktree", "home", "prior_worktree"):
            for val in _read_meta_list(ompath, fk):
                oc = canonical_dir(val)
                if oc is None or not paths_overlap(oc, real_copy):
                    continue
                if _is_secondmate_ancestor_current(ompath, ofields, state_dir, fk, oc, real_copy):
                    continue
                return False, "custody_other_record", f"task {otid}'s record names this copy as its {fk}"

    slot = real_copy if is_pool_slot(project, real_copy) else _enclosing_pool_slot(project, real_copy)
    if slot is not None:
        sf = slot.parent.parent / "treehouse-state.json"
        try:
            st, _ = _double_read_strict_state(sf, slot)
            sole_row = _sole_slot_row(st, slot)
        except ValueError as exc:
            return False, "custody_slot_claim", str(exc)
        for r in (sole_row,):
            if r.leased:
                own, oh, otid, _ = parse_lease_holder(
                    r.lease_holder,
                    this_home=home,
                    known_homes=inv.homes,
                    this_state_dir=state_dir,
                    known_state_dirs=inv.state_dirs,
                )
                if _holder_handed_to_task(inv, slot, r, home, task_id):
                    continue
                if own == "unverified":
                    return False, "custody_slot_claim", f"pool slot {slot} carries unverified lease holder {r.lease_holder}"
                if own == "other-home":
                    return False, "custody_slot_claim", f"pool slot {slot} is claimed by another home ({oh})"
                if own == "this-home" and otid != task_id:
                    # Sibling claim allowed only if otid lives inside slot cleanly
                    sibling_meta = state_dir / f"{otid}.meta"
                    if not sibling_meta.is_file():
                        return False, "custody_slot_claim", f"pool slot {slot} is claimed by task {otid}"
                    sfields = _read_meta(sibling_meta)
                    swt = canonical_dir(sfields.get("worktree") or "")
                    spriors = _read_meta_list(sibling_meta, "prior_worktree")
                    inside = bool(swt and is_strict_subpath(swt, slot)) or any(
                        bool(canonical_dir(p) and is_strict_subpath(canonical_dir(p) or p, slot)) for p in spriors
                    )
                    if not inside:
                        return False, "custody_slot_claim", f"pool slot {slot} is claimed by task {otid}"
        leg_st, leg_task, leg_home = _read_legacy_slot_owner(slot)
        if leg_st == "unreadable":
            return False, "custody_slot_claim", f"the owner claim of pool slot {slot} cannot be read"
        if leg_st == "present" and leg_task:
            if leg_task == task_id and (not leg_home or not same_path(leg_home, home)):
                return False, "custody_slot_claim", f"pool slot {slot} is claimed for task {task_id} by another home ({leg_home or '<missing>'})"
            if leg_task != task_id:
                sibling_meta = state_dir / f"{leg_task}.meta"
                if not sibling_meta.is_file():
                    return False, "custody_slot_claim", f"pool slot {slot} is claimed by task {leg_task}"
                sfields = _read_meta(sibling_meta)
                swt = canonical_dir(sfields.get("worktree") or "")
                if not (swt and is_strict_subpath(swt, slot)):
                    return False, "custody_slot_claim", f"pool slot {slot} is claimed by task {leg_task}"
    return True, "ok", ""


def _foresee_refusals(
    project: Path,
    copy: Path,
    task_id: str,
    branch: str,
    meta: dict[str, str],
    scope: Sequence[str],
    state_dir: Path | None = None,
) -> None:
    """Preview predictable provisioner refusals before relaunch kills the live agent."""
    clean, dirty, derr = _worktree_dirty_entries(copy, allow_claude_untracked=False)
    for marker in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"):
        gp = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", marker)
        if gp.returncode == 0 and gp.stdout.strip() and os.path.lexists(gp.stdout.strip()):
            _slot_drift_report(copy, task_id, branch, _git(copy, "rev-parse", "--verify", "HEAD").stdout.strip(), scope, state_dir=state_dir)
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal("slot-provision-attestation", "operation_in_progress", f"error: slot provisioning refused: operation_in_progress ({marker})")
    if derr or not clean:
        base_f = _git(copy, "merge-base", "origin/main", "HEAD").stdout.strip() or _git(copy, "rev-parse", "HEAD").stdout.strip()
        _slot_drift_report(copy, task_id, branch, base_f, scope, state_dir=state_dir)
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "dirty_worktree", f"error: slot provisioning refused: dirty_worktree ({derr or dirty[:3]})")
    if meta.get("slot_source_ref"):
        return
    mb = _git(copy, "merge-base", "origin/main", "HEAD")
    if mb.returncode != 0 or not mb.stdout.strip():
        return
    base = mb.stdout.strip()
    for p in scope:
        lt = _git(copy, "ls-tree", "-r", "--name-only", base, "--", f":(literal){p.rstrip('/')}")
        if lt.returncode != 0 or not lt.stdout.strip():
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal("slot-provision-attestation", "scope_not_tracked", f"error: slot provisioning refused: scope_not_tracked: {p} is not tracked at the base {base}")
    df = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "diff", "--name-only", "--no-renames", "--ignore-submodules=none", "-z", base, "HEAD")
    outside: list[str] = []
    if df.returncode == 0:
        for p_b in df.stdout.split(b"\0"):
            if not p_b:
                continue
            ps = p_b.decode("utf-8", "surrogateescape")
            if not any(ps == s.rstrip("/") or ps.startswith(s.rstrip("/") + "/") for s in scope):
                outside.append(ps)
    if outside:
        _slot_drift_report(copy, task_id, branch, base, scope, state_dir=state_dir)
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "scope_mismatch", f"error: slot provisioning refused: scope_mismatch: {', '.join(outside)} changed outside the recorded scope")

    script = copy / "scripts" / "git-stability" / "provision_existing_slot.py"
    export_dir: Path | None = None
    pycache_dir: Path | None = None
    pre_snap: dict[str, tuple[str, int, int]] | None = None
    extra_pyargs: list[str] = []
    if not script.is_file() and meta.get("recovery") != "slot-provision-refused":
        export_dir, pycache_dir, script, pre_snap = VernantGovernanceAdapter._export_primary_provisioner(project)
        extra_pyargs = ["-X", f"pycache_prefix={pycache_dir}"]
    try:
        if script.is_file():
            stext = script.read_text(encoding="utf-8", errors="replace")
            if "--check-manifest-only" not in stext:
                if "_same_owner_outcome" not in stext:
                    dur, leg = VernantGovernanceAdapter.slot_record_paths(project, copy)
                    for cand in (dur, leg):
                        if os.path.lexists(cand):
                            # fm-guard: slot-provision-attestation
                            raise CustodyRefusal(
                                "slot-provision-attestation",
                                "manifest_exists",
                                f'error: slot provisioning refused: manifest_exists: a lifecycle manifest is already at "{cand}" ("manifest_path": {json.dumps(str(cand))})',
                            )
            else:
                cmd = [
                    VernantGovernanceAdapter._python_for(project),
                    *extra_pyargs,
                    str(script),
                    "--check-manifest-only",
                    "--repo-root",
                    str(project),
                    "--worktree-path",
                    str(copy),
                    "--owner-id",
                    task_id,
                    "--branch",
                    branch,
                    "--base-sha",
                    base,
                ]
                for s in scope:
                    cmd.extend(["--owned-path", s])
                env_chk = os.environ.copy()
                env_chk["PYTHONDONTWRITEBYTECODE"] = "1"
                chk = subprocess.run(cmd, cwd=str(project), env=env_chk, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
                if export_dir is not None and pre_snap is not None and VernantGovernanceAdapter._fingerprint_tree(export_dir) != pre_snap:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal("slot-provision-attestation", "provisioner-source-changed", "error: primary provisioner source changed during preview")
                with contextlib.suppress(ValueError):
                    r = json.loads(chk.stdout)
                    if isinstance(r, dict) and r.get("state") == "BLOCKED" and r.get("reason") == "manifest_exists":
                        mp_str = r.get("manifest_path") or ""
                        # fm-guard: slot-provision-attestation
                        raise CustodyRefusal(
                            "slot-provision-attestation",
                            "manifest_exists",
                            f'error: slot provisioning refused: manifest_exists: a lifecycle manifest is already at {mp_str or "lifecycle store"}'
                            + (f' ("manifest_path": {json.dumps(str(mp_str))})' if mp_str else ""),
                        )
    finally:
        if export_dir is not None:
            for dp, _dns, fns in os.walk(export_dir, topdown=True):
                with contextlib.suppress(OSError):
                    os.chmod(dp, 0o700)
                for fn in fns:
                    with contextlib.suppress(OSError):
                        os.chmod(Path(dp) / fn, 0o600)
            shutil.rmtree(export_dir, ignore_errors=True)
        if pycache_dir is not None:
            shutil.rmtree(pycache_dir, ignore_errors=True)


def _validate_owned_scope(owned_paths: Sequence[str]) -> None:
    if not owned_paths:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "missing-owned-scope",
            "error: governed slot provisioning requires --owned-path <tracked-path> (repeatable)",
        )
    for entry in owned_paths:
        if not entry or "\n" in entry or "\r" in entry:
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "scope_invalid",
                "error: --owned-path must be a nonempty single-line tracked path",
            )


def _governed_slot_check_copy(project: Path, copy: Path) -> None:
    """Re-verify governed copy isolation, cleanliness (without -z), and git operation markers before preparation."""
    iso_ok, iso_r = isolated_check(copy, project)
    if not iso_ok:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "not_isolated", f"error: slot provisioning refused: {iso_r}")
    if not same_repository(copy, project):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "repository_mismatch",
            "error: slot provisioning refused: repository_mismatch",
        )
    st = _git(copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none")
    if st.returncode != 0 or st.stdout.strip("\r\n"):
        detail = st.stderr.strip() if st.returncode != 0 else "; ".join(st.stdout.splitlines()[:5])
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "dirty_worktree",
            f"error: slot provisioning refused: dirty_worktree; preserve and reconcile the scratch state before retrying ({detail})",
        )
    for marker in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"):
        gp_r = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", marker)
        gp = gp_r.stdout.strip()
        if gp_r.returncode != 0 or (gp and os.path.lexists(gp)):
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "operation_in_progress",
                f"error: slot provisioning refused: operation_in_progress ({marker})",
            )


def _check_slot_adopt(
    project: Path,
    copy: Path,
    task_id: str,
    branch: str,
    meta: dict[str, str],
    home: Path,
    state_dir: Path,
    *,
    relocating: bool = False,
    wired: bool = False,
) -> dict[str, Any]:
    """Validate adoption of an existing governed slot manifest without mutating manifest/scope/record."""
    eff_wired = wired or (os.environ.get("FM_SLOT_ADOPT_WIRED") == "1")
    tail = (
        "the launch wiring in the copy and the task record were already written by this relaunch; the recorded manifest and scope were not changed"
        if eff_wired
        else "no manifest, scope, record or copy was changed"
    )
    raw_owned = meta.get("slot_owned_paths", "").splitlines() if meta.get("slot_owned_paths") else _read_meta_list(state_dir / f"{task_id}.meta", "slot_owned_path")
    if not raw_owned or any(not p or "\n" in p or "\r" in p for p in raw_owned):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "scope_invalid", f"error: slot adoption refused: scope_invalid: the recorded scope is not valid; {tail}")
    iso_ok, iso_reason = isolated_check(copy, project)
    if not iso_ok:
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal("spawn-worktree-isolation", "not_isolated", f"error: slot adoption refused: not_isolated: {iso_reason}; {tail}")
    if not same_repository(copy, project):
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal("spawn-worktree-isolation", "repository_mismatch", f"error: slot adoption refused: repository_mismatch: {copy} is not a checkout of {project}; {tail}")
    sym = _git(copy, "symbolic-ref", "-q", "HEAD")
    head_ok = sym.returncode == 0 and sym.stdout.strip() == f"refs/heads/{branch}"
    if not head_ok:
        for marker in ("rebase-merge/head-name", "rebase-apply/head-name"):
            gp = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", marker)
            if gp.returncode == 0 and gp.stdout.strip() and Path(gp.stdout.strip()).is_file():
                if Path(gp.stdout.strip()).read_text(encoding="utf-8", errors="replace").strip() == f"refs/heads/{branch}":
                    head_ok = True
                    break
    if not head_ok:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "branch_not_checked_out",
            f"error: slot adoption refused: branch_not_checked_out: {copy} is not on refs/heads/{branch}; {tail}",
        )
    cust_ok, cust_reason, cust_detail = _check_slot_custody(project, copy, task_id, home, state_dir)
    if not cust_ok:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            cust_reason,
            f"error: slot adoption refused: {cust_reason}: {cust_detail}; {tail}",
        )
    manifest_ptr = meta.get("slot_manifest") or ""
    if not manifest_ptr:
        # fm-guard: slot-adopt-kept-wiring
        raise CustodyRefusal("slot-adopt-kept-wiring", "no-manifest", f"task {task_id} has no recorded slot_manifest to adopt; {tail}")
    durable, legacy = VernantGovernanceAdapter.slot_record_paths(project, copy)
    existing = [p for p in (durable, legacy) if os.path.lexists(p)]
    mp = Path(manifest_ptr)
    if re.fullmatch(r"[0-9a-f]{16}\.json", mp.name):
        if not any(same_path(mp.parent, store.parent) for store in (durable, legacy)):
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal(
                "slot-provision-attestation",
                "manifest_store_unknown",
                f"error: slot adoption refused: manifest_store_unknown: {manifest_ptr} is outside current lifecycle stores; {tail}",
            )
    if os.path.lexists(durable) and not same_path(mp, durable):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "manifest_shadowed",
            f"error: slot adoption refused: manifest_shadowed: {manifest_ptr} is not the authoritative durable record {durable}; {tail}",
        )
    if existing and not any(same_path(mp, ex) for ex in existing):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "manifest_shadowed",
            f"error: slot adoption refused: manifest_shadowed: {manifest_ptr} is not {existing[0]}; {tail}",
        )
    if not os.path.lexists(mp) or mp.is_symlink() or not mp.is_file():
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "manifest_missing",
            f"error: slot adoption refused: manifest_missing: {manifest_ptr}; {tail}",
        )
    try:
        want = json.loads(_read_regular_bytes(mp).decode("utf-8"))
    except (OSError, ValueError) as exc:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal(
            "slot-provision-attestation",
            "manifest_unreadable",
            f"error: slot adoption refused: manifest_unreadable: {exc}; {tail}",
        ) from exc
    if not isinstance(want, dict):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "manifest_unreadable", "error: slot adoption refused: manifest_unreadable")
    for other in existing:
        if same_path(other, mp):
            continue
        other_rec = json.loads(_read_regular_bytes(other).decode("utf-8"))
        for key in ("repo_root", "worktree_path", "branch", "base_ref", "base_sha", "owner_id", "owned_paths"):
            if key in want and key in other_rec:
                a, b = want[key], other_rec[key]
                if key == "owned_paths" and isinstance(a, list) and isinstance(b, list):
                    a, b = sorted(a), sorted(b)
                if a != b:
                    # fm-guard: slot-provision-attestation
                    raise CustodyRefusal(
                        "slot-provision-attestation",
                        "manifest_records_disagree",
                        f"error: slot adoption refused: manifest_records_disagree: {mp} and {other} differ in {key}",
                    )
    real_copy = str(canonical_dir(copy) or os.path.realpath(copy))
    base_sha = meta.get("slot_base_sha") or ""
    if not base_sha:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "base_not_recorded", "error: slot adoption refused: base_not_recorded: the task record names no slot base")
    owned = list(raw_owned)
    if not owned and isinstance(want.get("owned_paths"), list):
        owned = [str(x) for x in want["owned_paths"]]
    if os.path.realpath(str(want.get("worktree_path") or "")) != real_copy:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "worktree_path_mismatch", "error: slot adoption refused: worktree_path_mismatch")
    if want.get("owner_id") != task_id:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "owner_mismatch", f"error: slot adoption refused: owner_mismatch: manifest owner {want.get('owner_id')!r} != {task_id!r}")
    want_root = str(want.get("repo_root") or "")
    proj_common = _git(project, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.strip()
    if not want_root or not (
        same_path(Path(proj_common).parent, want_root)
        or same_repository(Path(want_root), project)
    ):
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal(
            "spawn-worktree-isolation",
            "repository_mismatch",
            f"error: slot adoption refused: repository_mismatch: manifest repo_root {want_root!r} belongs to another repository",
        )
    if want.get("lifecycle_state") != "worktree_active":
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "lifecycle_state_mismatch", "error: slot adoption refused: lifecycle_state_mismatch")
    if want.get("branch") != branch:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "branch_mismatch", "error: slot adoption refused: branch_mismatch")
    if want.get("base_sha") != base_sha:
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "base_mismatch", "error: slot adoption refused: base_mismatch")
    if sorted(str(x) for x in want.get("owned_paths", [])) != sorted(owned):
        # fm-guard: slot-provision-attestation
        raise CustodyRefusal("slot-provision-attestation", "scope_mismatch", "error: slot adoption refused: scope_mismatch")
    return want


def _is_worktree_locked(copy: Path) -> bool:
    wt_list = _git(copy, "worktree", "list", "--porcelain")
    if wt_list.returncode != 0:
        raise CustodyUnaskedError("git worktree list failed")
    cur_path = ""
    for ln in wt_list.stdout.splitlines():
        if ln.startswith("worktree "):
            cur_path = ln[9:]
        elif (ln == "locked" or ln.startswith("locked ")) and cur_path and same_path(cur_path, copy):
            return True
    return False


def _has_vernant_lease_or_contention(copy: Path, now_epoch: int) -> str | None:
    """Read-only Vernant co-tenant lease & 24h contention check matching fm_slot_holders_or_skip."""
    cdir = _git(copy, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if cdir.returncode != 0 or not cdir.stdout.strip():
        return "git common dir unreadable"
    store = Path(cdir.stdout.strip()) / "vernant-worktree-leases"
    real_s = os.path.realpath(copy)
    for cand_s in sorted({str(copy), real_s}):
        digest = hashlib.sha256(("worktree:" + cand_s).encode("utf-8")).hexdigest()[:16]
        lfile = store / f"lease-{digest}.json"
        if not os.path.lexists(lfile):
            continue
        try:
            doc = json.loads(_read_regular_bytes(lfile).decode("utf-8"))
        except (OSError, ValueError) as exc:
            return f"unreadable lease {lfile.name}: {exc}"
        if doc.get("status") == "released":
            continue
        pid = doc.get("owner_pid")
        if type(pid) is int and pid > 0 and _pid_alive(pid):
            return f"live lease held by {doc.get('owner_id')} (pid {pid})"
        exp = doc.get("expires_at_iso")
        try:
            dt = datetime.datetime.fromisoformat(str(exp).replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=datetime.timezone.utc)
            if dt.timestamp() > now_epoch:
                return f"lease {lfile.name} has not expired"
        except (ValueError, TypeError):
            return f"lease {lfile.name} has unreadable expiry"
    cfile = store / "contention.jsonl"
    if os.path.lexists(cfile):
        try:
            text = _read_regular_bytes(cfile).decode("utf-8", errors="replace")
        except OSError as exc:
            return f"contention.jsonl unreadable: {exc}"
        for ln in text.splitlines():
            if not ln.strip():
                continue
            try:
                row = json.loads(ln)
                tree = str(row["worktree_id"])
                ts = str(row["ts_iso"])
                dt = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=datetime.timezone.utc)
            except (ValueError, KeyError, TypeError):
                return "malformed co-tenant contention row counts as held"
            if os.path.realpath(tree) == real_s or tree in (str(copy), real_s):
                if max(0.0, now_epoch - dt.timestamp()) <= 24 * 60 * 60:
                    return "recent co-tenant contention row within 24 hours"
    return None


def _has_ignored_tree_collision(copy: Path, target_sha: str) -> tuple[bool, str | None, str | None]:
    """Return (has_collision, colliding_relpath, error_msg). Case-folding safe."""
    ls_ign = _git(copy, "ls-files", "--others", "--ignored", "--exclude-standard", "-z")
    if ls_ign.returncode != 0:
        return True, None, "cannot inspect ignored files of candidate copy"
    ignored_paths = [p.rstrip("/") for p in ls_ign.stdout.split("\0") if p]
    if not ignored_paths:
        return False, None, None
    tree_res = _git(copy, "ls-tree", "-r", "--name-only", "-z", target_sha)
    if tree_res.returncode != 0:
        return True, None, f"cannot list target base tree {target_sha[:12]}"
    ic_res = _git(copy, "config", "--bool", "--get", "core.ignorecase")
    ignorecase = ic_res.stdout.strip().lower() == "true"
    norm_fn = (lambda s: s.casefold()) if ignorecase else (lambda s: s)
    tracked_set = {norm_fn(x) for x in tree_res.stdout.split("\0") if x}
    below_dirs = {
        norm_fn("/".join(parts[:i]))
        for tp in tree_res.stdout.split("\0")
        if tp
        for parts in [tp.split("/")]
        for i in range(1, len(parts))
    }
    for ip in ignored_paths:
        nip = norm_fn(ip)
        if nip in tracked_set or nip in below_dirs or any(t.startswith(nip + "/") for t in tracked_set) or any(nip.startswith(t + "/") for t in tracked_set):
            return True, ip, None
    return False, None, None


_AGENT_FREE_SHELL_COMMS = frozenset({"zsh", "bash", "sh", "dash", "ash", "ksh", "mksh", "tcsh", "csh", "fish"})


def _is_agent_free_shell_proc(proc: ProcessEntry) -> bool:
    """True iff proc's kernel command name is an interactive login/subshell (never an agent or tool)."""
    base = os.path.basename((proc.comm or "").strip()).lstrip("-")
    return base in _AGENT_FREE_SHELL_COMMS


def _pid_in_allowed_lineage(pid: int, allow_roots: set[int], pmap: dict[int, int]) -> bool:
    if pid in allow_roots:
        return True
    cur = pid
    seen: set[int] = set()
    for _ in range(64):
        if cur in seen or cur <= 1:
            return False
        seen.add(cur)
        parent = pmap.get(cur)
        if parent is None or parent <= 0:
            return False
        if parent in allow_roots:
            return True
        cur = parent
    return False


def _describe_stale_submodule_pins(copy: Path) -> str | None:
    """Return a stale-submodule-only diagnosis when every dirty entry in copy is solely a pushed-history submodule pin lag."""
    st = _git(copy, "-c", "core.quotePath=false", "status", "--porcelain")
    if st.returncode != 0:
        return None
    lines = [ln for ln in st.stdout.splitlines() if ln]
    if not lines:
        return None
    details: list[str] = []
    for line in lines:
        if not line.startswith(" M "):
            return None
        path = line[3:]
        ls_r = _git(copy, "ls-files", "--stage", "--", path)
        if ls_r.returncode != 0 or not ls_r.stdout.startswith("160000 "):
            return None
        sub_dir = copy / path
        sub_st = _git(sub_dir, "status", "--porcelain")
        if sub_st.returncode != 0 or sub_st.stdout.strip():
            return None
        want_r = _git(copy, "rev-parse", "--verify", "--quiet", f"HEAD:{path}")
        have_r = _git(sub_dir, "rev-parse", "--verify", "--quiet", "HEAD")
        if want_r.returncode != 0 or have_r.returncode != 0:
            return None
        want = want_r.stdout.strip()
        have = have_r.stdout.strip()
        if not want or not have or want == have:
            return None
        unpushed_r = _git(sub_dir, "log", "--format=%H", "--max-count=1", have, "--not", "--remotes", "--")
        if unpushed_r.returncode != 0 or unpushed_r.stdout.strip():
            return None
        details.append(f"submodule '{path}' is checked out at {have}, but this base records {want}")
    if not details:
        return None
    return f"(stale_submodule) stale submodule checkout: {'; '.join(details)}"


def _post_move_unexpected_dirt(copy: Path, old_head: str, new_head: str) -> tuple[list[str], str | None]:
    """Check for dirty entries after a clean fast-forward, allowing only clean submodule pin drift from old_head..new_head."""
    st = _git(copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none")
    if st.returncode != 0:
        return [], f"git status failed after move in {copy}"
    dirty: list[str] = []
    tokens = st.stdout.split("\0")
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        if len(entry) < 4:
            dirty.append(entry)
            continue
        xy = entry[:2]
        path = entry[3:].replace(os.sep, "/")
        if xy[0] in ("R", "C") and i < len(tokens):
            i += 1
        if xy == " M":
            ls_r = _git(copy, "ls-files", "--stage", "--", path)
            if ls_r.returncode == 0 and ls_r.stdout.startswith("160000 "):
                old_pin = _git(copy, "rev-parse", "--verify", "--quiet", f"{old_head}:{path}").stdout.strip()
                new_pin = _git(copy, "rev-parse", "--verify", "--quiet", f"{new_head}:{path}").stdout.strip()
                sub_have = _git(copy / path, "rev-parse", "--verify", "--quiet", "HEAD").stdout.strip()
                sub_st = _git(copy / path, "status", "--porcelain")
                if old_pin and new_pin and old_pin != new_pin and sub_have == old_pin and sub_st.returncode == 0 and not sub_st.stdout.strip():
                    continue
        dirty.append(f"{xy} {path}")
    return dirty, None


def _prove_copy_idle_for_acquire(
    req: AcquireCopyRequest,
    copy: Path,
    ports: CustodyPorts,
    *,
    allowed_pids: set[int] | None = None,
) -> tuple[bool, str, bool]:
    """Return (ok, reason, skippable). skippable=False on unknown/unreadable failures -> fail closed!"""
    clean, dirty, err = _worktree_dirty_entries(copy, allow_claude_untracked=False, check_index_flags=True)
    if err is not None:
        return False, err, False
    if not clean:
        stale_msg = _describe_stale_submodule_pins(copy)
        if stale_msg is not None:
            return False, stale_msg, True
        return False, f"(dirty_tree) copy is not clean, it holds uncommitted work: {', '.join(dirty[:5])}", True

    try:
        if _is_worktree_locked(copy):
            return False, "git worktree lock is set on slot", True
    except CustodyUnaskedError as exc:
        return False, str(exc), False

    if ports.governance.is_governed(req.project, copy):
        vhit = _has_vernant_lease_or_contention(copy, ports.clock())
        if vhit:
            return False, vhit, True

    # Verify HEAD ancestor of target base if base resolves locally
    def_br = req.base_branch or default_branch(req.project)
    head_res = _git(copy, "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    if head_res.returncode != 0:
        return False, "cannot resolve HEAD commit of candidate copy", False
    head = head_res.stdout.strip()
    target_sha = req.base_sha
    if not target_sha:
        for ref in (f"refs/remotes/origin/{def_br}", f"refs/heads/{def_br}"):
            r = _git(req.project, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
            if r.returncode == 0:
                target_sha = r.stdout.strip()
                break
    if target_sha:
        anc = _git(copy, "merge-base", "--is-ancestor", head, target_sha)
        if anc.returncode == 1:
            return False, f"(not_fast_forward) HEAD {head[:12]} contains commits absent from base {target_sha[:12]}", True
        if anc.returncode != 0:
            return False, f"cannot compare HEAD {head[:12]} against base {target_sha[:12]}", False
        collides, col_ip, col_err = _has_ignored_tree_collision(copy, target_sha)
        if col_err is not None:
            return False, col_err, False
        if collides:
            return False, f"ignored file(s) collide with target base tree: {col_ip}", True

    # Check live foreign process holders (allowing only the verified agent-free shell tree rooted at allowed_pids)
    try:
        procs = ports.runtime.process_snapshot([copy], include_open_files=False)
    except CustodyUnaskedError as exc:
        return False, f"process snapshot unavailable ({exc})", False
    allow_roots = {int(p) for p in (allowed_pids or set()) if int(p) > 1}
    pmap: dict[int, int] = {}
    if allow_roots and procs:
        if hasattr(ports.runtime, "parent_map"):
            try:
                pmap.update(ports.runtime.parent_map())
            except CustodyUnaskedError as exc:
                return False, f"process ancestry unavailable ({exc})", False
        for pr in procs:
            if pr.ppid is not None:
                pmap.setdefault(pr.pid, pr.ppid)
    foreign: list[ProcessEntry] = []
    for pr in procs:
        if pr.pid == os.getpid():
            continue
        if allow_roots and _pid_in_allowed_lineage(pr.pid, allow_roots, pmap) and _is_agent_free_shell_proc(pr):
            continue
        foreign.append(pr)
    if foreign:
        pids_str = ", ".join(str(f.pid) for f in foreign[:5])
        return False, f"(live_holder) live process holder(s) inside {copy}: pid {pids_str}", True

    return True, "idle and clean", True


def _record_skipped_copy(
    data_dir: Path,
    task_id: str,
    path: Path,
    holder: str,
    *,
    reason: str = "skipped",
    epoch: int | None = None,
    endpoint: str = "",
) -> None:
    tsv = data_dir / task_id / "skipped-copies.tsv"
    tsv.parent.mkdir(parents=True, exist_ok=True)
    if os.path.lexists(tsv) and tsv.is_symlink():
        raise OSError(f"{tsv} is a symlink")
    clean_reason = reason.replace("\t", " ").replace("\r", " ").replace("\n", " ") or "skipped"
    clean_holder = holder.replace("\t", " ").replace("\r", " ").replace("\n", " ")
    ts = str(epoch if epoch is not None else int(time.time()))
    cols = [str(path), clean_reason, clean_holder, ts]
    if endpoint:
        cols.append(endpoint.replace("\t", " ").replace("\r", " ").replace("\n", " "))
    row = "\t".join(cols) + "\n"
    existing = tsv.read_text(encoding="utf-8") if tsv.exists() else ""
    if row not in existing:
        _atomic_write_text(tsv, existing + row)
    if row not in tsv.read_text(encoding="utf-8"):
        raise OSError(f"skipped-copies verification failed on {tsv}")


def _registered_worktree_head(common_dir: Path, old_wt: str) -> tuple[str | None, str | None]:
    """Read last reflog HEAD commit of a vanished registered worktree from <common>/worktrees/*/gitdir."""
    wt_root = common_dir / "worktrees"
    if wt_root.is_dir() and not os.access(wt_root, os.R_OK | os.X_OK):
        return None, f"worktree registrations in {wt_root} cannot be read"
    if not wt_root.is_dir():
        return None, None
    want_git = f"{old_wt.rstrip('/')}/.git"
    for admin in sorted(wt_root.iterdir()):
        if not admin.is_dir():
            continue
        if not os.access(admin, os.R_OK | os.X_OK):
            return None, f"worktree registration {admin} cannot be read"
        gd = admin / "gitdir"
        if not os.path.lexists(gd):
            continue
        try:
            reg = gd.read_text(encoding="utf-8").strip()
        except OSError:
            return None, f"worktree registration {gd} cannot be read"
        if reg != want_git:
            continue
        logs_dir = admin / "logs"
        if logs_dir.is_dir() and not os.access(logs_dir, os.R_OK | os.X_OK):
            return None, f"recorded worktree reflog {logs_dir} cannot be read"
        head_log = logs_dir / "HEAD"
        if not os.path.lexists(head_log):
            return None, None
        try:
            lines = [ln for ln in head_log.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
        except OSError:
            return None, f"recorded worktree reflog {head_log} cannot be read"
        if not lines:
            return None, None
        parts = lines[-1].split()
        if len(parts) >= 2:
            return parts[1], None
    return None, None


def _validate_relocate_target(req: AcquireCopyRequest) -> tuple[Path, str, str, str]:
    """Enforce relocation contract onto an isolated pool slot containing recorded work."""
    eff_home, eff_state, _, _ = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    if req.kind != "ship":
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-ship-only", f"--worktree relocation is for ships only, not {req.kind}")
    meta_path = eff_state / f"{req.task_id}.meta"
    meta = _read_meta(meta_path)
    rec_kind = meta.get("kind") or "ship"
    if rec_kind != "ship":
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-ship-only", f"--worktree relocation is for ships only, not {rec_kind}")
    old_wt = meta.get("worktree") or ""
    branch = meta.get("branch") or req.branch or f"fm/{req.task_id}"
    if not old_wt.startswith("/") or any(tok in old_wt for tok in ("/../", "/./")) or old_wt.endswith(("/..", "/.")):
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-noncanonical-old", f"task {req.task_id}'s recorded worktree {old_wt!r} cannot be proven absent")

    probe = Path(old_wt)
    while not os.path.lexists(probe):
        parent = probe.parent
        if parent == probe:
            break
        if parent.is_dir():
            if not os.access(parent, os.R_OK | os.X_OK):
                # fm-guard: slot-owner-claim
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "relocate-unreadable-parent",
                    f"ancestor {parent} of {old_wt} is unreadable, so absence cannot be proven",
                )
            break
        probe = parent
    if os.path.lexists(probe):
        if req.worktree is not None and str(req.worktree).rstrip("/") == old_wt.rstrip("/"):
            msg_ex = (
                f"task {req.task_id}'s recorded worktree {old_wt} still exists; "
                f"run 'git checkout --ignore-other-worktrees {branch}' in it, then relaunch without --worktree"
            )
        else:
            msg_ex = f"task {req.task_id}'s recorded worktree {old_wt} still exists or {probe} is present; --worktree replaces a vanished copy only"
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-old-still-exists", msg_ex)

    if req.worktree is None or not os.path.isabs(str(req.worktree)):
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal("spawn-worktree-isolation", "missing-worktree", "relocation requires --worktree with an absolute path")
    dest_real = canonical_dir(req.worktree)
    if dest_real is None:
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal("spawn-worktree-isolation", "unreadable-worktree", f"destination {req.worktree} is not a readable directory")
    iso_ok, iso_reason = isolated_check(dest_real, req.project)
    same_repo = same_repository(dest_real, req.project)
    if not iso_ok or not same_repo:
        fm_guard_event("spawn-worktree-isolation", "deny", task=req.task_id, home=eff_home, state_dir=eff_state)
        reason_iso = iso_reason if not iso_ok else f"destination is not in the same repository as {req.project}"
        # fm-guard: spawn-worktree-isolation
        raise CustodyRefusal("spawn-worktree-isolation", "not-isolated-repo", f"{dest_real}: {reason_iso}")
    lease_remedy = f"run 'treehouse get' (without -b) from {req.project} and run 'git checkout --ignore-other-worktrees {branch}' in the slot it enters"
    if not is_pool_slot(req.project, dest_real):
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal(
            "pooled-copy-no-discard",
            "relocate-requires-pool-slot",
            f"destination {dest_real} is not a Treehouse pool slot allocated by a lease",
            remedy=lease_remedy,
        )
    cur_br = _git(dest_real, "symbolic-ref", "--quiet", "--short", "HEAD")
    if cur_br.returncode != 0 or cur_br.stdout.strip() != branch:
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-branch-mismatch", f"destination branch does not equal the recorded branch '{branch}'")
    clean, dirty, derr = _worktree_dirty_entries(dest_real, allow_claude_untracked=False)
    if derr or not clean:
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-dirty-dest", f"destination {dest_real} has uncommitted changes: {derr or dirty[:5]}")

    # Check ALL recorded head sources: registered-worktree reflog, control-relaunch journal, meta pr_head
    cdir_res = _git(dest_real, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if cdir_res.returncode != 0 or not cdir_res.stdout.strip():
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-no-common-dir", f"cannot read common git dir of {dest_real}")
    common_dir = canonical_dir(cdir_res.stdout.strip()) or Path(cdir_res.stdout.strip())
    reg_head, reg_err = _registered_worktree_head(common_dir, old_wt)
    if reg_err:
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "relocate-unreadable-reflog", reg_err)

    heads: list[tuple[str, str]] = []
    if reg_head:
        heads.append((reg_head, "registered-worktree"))

    journal = eff_state / f"{req.task_id}.control-relaunch"
    if os.path.lexists(journal):
        j_ok = not journal.is_symlink() and journal.is_file()
        jfields: dict[str, str] = {}
        if j_ok:
            try:
                jfields = _read_meta(journal)
            except OSError:
                j_ok = False
        if not j_ok:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "relocate-unreadable-journal", f"control journal {journal} cannot be read cleanly")
        if jfields.get("task") == req.task_id:
            if jfields.get("relocation_from") == old_wt or jfields.get("relocation_to") == old_wt:
                rh = jfields.get("relocation_head") or ""
                if rh:
                    heads.append((rh, "journal-relocation_head"))
            if jfields.get("worktree") == old_wt:
                wh = jfields.get("worktree_head") or ""
                if wh:
                    heads.append((wh, "journal-worktree_head"))

    pr_head = meta.get("pr_head") or ""
    if pr_head:
        heads.append((pr_head, "meta-pr_head"))

    if not heads:
        if meta.get("pr"):
            head_hint = f"record task={req.task_id}, worktree={old_wt}, worktree_head=<sha> into the control journal {eff_state / f'{req.task_id}.control-relaunch'}"
        else:
            head_hint = f"record pr_head=<sha>, into the task record {eff_state / f'{req.task_id}.meta'}"
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal(
            "pooled-copy-no-discard",
            "relocate-no-recorded-head",
            f"no recorded head exists for branch '{branch}', so {dest_real} cannot be proved to retain task {req.task_id}'s work; "
            f"if recreating from a kept registration, do not run 'git worktree prune' first — run 'treehouse get' (without -b) from {req.project} "
            f"and run 'git checkout --ignore-other-worktrees {branch}' in it, or {head_hint}",
        )

    sources_seen: list[str] = []
    for hsha, hsrc in heads:
        if not SHA_RE.match(hsha):
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "relocate-invalid-head", f"recorded head '{hsha}' ({hsrc}) is not a full commit id")
        if _git(dest_real, "cat-file", "-e", f"{hsha}^{{commit}}").returncode != 0:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "relocate-missing-head", f"recorded head {hsha} ({hsrc}) is not in the repository")
        if _git(dest_real, "merge-base", "--is-ancestor", hsha, "HEAD").returncode != 0:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "relocate-drops-head", f"destination HEAD does not contain recorded head {hsha} ({hsrc})")
        sources_seen.append(hsrc)

    dest_head = _git(dest_real, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()

    # Check cross-home ownership
    inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
    if not inv.complete:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-unreadable-home", "; ".join(inv.notes))
    for hdir, tid, ompath, fields in inv.records:
        if same_path(hdir, eff_home) and tid == req.task_id:
            continue
        for k in ("worktree", "home", "prior_worktree"):
            for val in _read_meta_list(ompath, k):
                oc = canonical_dir(val)
                if oc and paths_overlap(oc, dest_real):
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal(
                        "slot-owner-claim",
                        "relocate-other-task-owns",
                        f"{dest_real} is already recorded by another task ({hdir}:{tid}, {k})",
                    )

    # Lease / state verification
    state_file = dest_real.parent.parent / "treehouse-state.json"
    state_remedy = "the pool's treehouse-state.json must be inspected, because another entry cannot be compared, then retry; a new lease slot does not clear this refusal"
    try:
        dest_state, rows = _double_read_strict_state(state_file, dest_real)
    except ValueError as exc:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-corrupt-pool-state", str(exc), remedy=state_remedy) from exc
    if not rows:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            "relocate-unrecorded-slot",
            f"{dest_real} has no entry in Treehouse state {state_file}",
            remedy=lease_remedy,
        )
    try:
        _sole_slot_row(dest_state, dest_real)
    except ValueError as exc:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-conflicting-slot", str(exc), remedy=state_remedy) from exc
    for r in rows:
        if r.leased:
            own, oh, otid, _ = parse_lease_holder(
                r.lease_holder,
                this_home=eff_home,
                known_homes=inv.homes,
                this_state_dir=eff_state,
                known_state_dirs=inv.state_dirs,
            )
            if own == "other-home" or (own == "this-home" and otid != req.task_id) or own == "unverified":
                # fm-guard: slot-owner-claim
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "relocate-slot-leased-other",
                    f"slot {dest_real} is claimed by task {otid or r.lease_holder} ({r.lease_holder})",
                )
    leg_st, leg_task, leg_home = _read_legacy_slot_owner(dest_real)
    if leg_st == "unreadable":
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-unreadable-slot-owner", f"slot {dest_real} carries an unreadable claim")
    if leg_st == "present" and leg_task and (leg_task != req.task_id or not leg_home or not same_path(leg_home, eff_home)):
        leg_msg = (
            f"slot {dest_real} is claimed by task {leg_task}"
            if leg_task != req.task_id
            else f"slot {dest_real} is claimed by task {leg_task} for {leg_home or '(empty home)'}, not this home"
        )
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "relocate-legacy-slot-leased-other", leg_msg)

    _wiring_free_for_relocation(dest_real, eff_state, req.task_id)

    return dest_real, dest_head, ",".join(sources_seen), old_wt


class _AcquirePartialRefusal(Exception):
    """Carries chosen slot state back to CLI result-file writer on post-selection governed refusals."""

    def __init__(self, refusal: CustodyRefusal, result: AcquireCopyResult) -> None:
        super().__init__(str(refusal))
        self.refusal = refusal
        self.result = result


def acquire_copy(req: AcquireCopyRequest, ports: CustodyPorts) -> AcquireCopyResult:
    """Programmatic atomic copy acquisition (replaces pane-typed treehouse get, acquisition-pane.tsv, and .fm-slot-owner)."""
    eff_home, eff_state, eff_data, _ = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    skipped_list: list[SkippedCopyRecord] = []
    if req.check_only and req.mode in ("fresh", "seed-home"):
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "check-only-unsupported", f"acquire --check-only does not support mode {req.mode}: it would lease a pool slot")

    with _project_lock(
        eff_home,
        req.project,
        f"acquire {req.task_id}",
        already_held=(req.project_lock_held or req.check_only),
        wait=(req.mode != "relocate"),
        busy_exit_code=1 if req.mode == "relocate" else 75,
        busy_message=(
            f"another spawn or cleanup holds the shared project lock for {req.project}; refusing to race relocation ownership"
            if req.mode == "relocate"
            else None
        ),
    ):
        acq_warnings: tuple[str, ...] = ()
        if req.mode in ("fresh", "seed-home"):
            acq_warnings = tuple(pool_slots_hold_no_current_copy(eff_home, req.project, eff_state, ports=ports))
            _preflight_pool_state_before_get(req.project, ports)
            holder = format_lease_holder(eff_home, req.task_id, kind=req.kind)
            max_tries = int(os.environ.get("FM_POOL_SKIP_MAX", "12"))
            chosen_slot: Path | None = None
            lease_id: str | None = None
            chosen_lease_holder: str | None = None
            governed = False
            chosen_branch: str | None = req.branch if req.kind == "ship" else None
            branch_created = False
            branch_prepared_head: str | None = None
            prepared_head: str | None = None
            prepared_detached = False
            seen_skipped: set[str] = set()

            def _record_skip_or_refuse(c_path: Path, c_holder: str, c_reason: str) -> None:
                try:
                    _record_skipped_copy(
                        eff_data,
                        req.task_id,
                        c_path,
                        c_holder,
                        reason=c_reason,
                        epoch=ports.clock(),
                        endpoint=req.acquisition_endpoint,
                    )
                except OSError as exc:
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "skipped-record-write-failed",
                        f"could not write and read back the record {eff_data / req.task_id / 'skipped-copies.tsv'}: {exc}",
                    ) from exc

            for _ in range(max_tries):
                try:
                    get_info = ports.treehouse.get_lease(
                        req.project,
                        lease_holder=holder,
                        base_branch=req.base_branch,
                        no_fetch=True,
                    )
                except CustodyUnaskedError as exc:
                    if skipped_list:
                        listed = "; ".join(f"{s.path} ({s.reason})" for s in skipped_list)
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "pool-skip-exhausted",
                            f"copies skipped by this spawn: {listed}; {exc}",
                        ) from exc
                    # fm-guard: pool-slot-allocation-live-copy
                    raise CustodyRefusal("pool-slot-allocation-live-copy", "treehouse-get-failed", str(exc)) from exc

                cand = canonical_dir(str(get_info["path"]))
                if cand is None:
                    # fm-guard: spawn-worktree-isolation
                    fm_guard_event("spawn-worktree-isolation", "deny", task=req.task_id, home=eff_home, state_dir=eff_state)
                    raise CustodyRefusal("spawn-worktree-isolation", "missing-acquired-dir", f"acquired worktree {get_info['path']} is missing")

                if str(cand) in seen_skipped:
                    listed = "; ".join(f"{s.path} ({s.reason})" for s in skipped_list)
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "pool-skip-repeated",
                        f"pool returned an already-skipped copy {cand}; copies skipped by this spawn: {listed}; aborting acquisition",
                    )

                iso_ok, iso_reason = isolated_check(cand, req.project)
                if not iso_ok or not same_repository(cand, req.project):
                    fm_guard_event("spawn-worktree-isolation", "deny", task=req.task_id, home=eff_home, state_dir=eff_state)
                    # fm-guard: spawn-worktree-isolation
                    raise CustodyRefusal("spawn-worktree-isolation", "not-isolated", f"acquired copy {cand} failed isolation: {iso_reason}")

                state_file = cand.parent.parent / "treehouse-state.json"
                rows: list[StrictStateRow] = []
                sf_pres = _state_file_presence(state_file)
                if sf_pres == "unreadable":
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "corrupt-treehouse-state",
                        f"Treehouse pool state {state_file} does not show copy {cand}: state path cannot be inspected",
                        remedy="Repair permissions or treehouse-state.json before retrying allocation.",
                    )
                if sf_pres == "present":
                    try:
                        st_post, rows = _double_read_strict_state(state_file, cand, require_created_at=True)
                        _check_pool_state_rows_unique(st_post)
                        row = _sole_slot_row(st_post, cand)
                    except ValueError as exc:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "corrupt-treehouse-state",
                            f"Treehouse pool state {state_file} does not show copy {cand}: {exc}",
                            remedy="Repair treehouse-state.json before retrying allocation.",
                        ) from exc
                    if len(rows) != 1:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "ambiguous-slot-row",
                            f"Treehouse pool state {state_file} does not show copy {cand}: expected 1 consistent row, found {len(rows)}",
                        )
                    if row.leased and row.lease_holder not in (holder, None, ""):
                        _record_skip_or_refuse(cand, row.lease_holder, "foreign lease in pool state")
                        seen_skipped.add(str(cand))
                        skipped_list.append(SkippedCopyRecord(str(cand), row.lease_holder, "foreign lease in pool state"))
                        continue
                    if not row.leased or row.lease_holder != holder:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "fresh-lease-not-proved",
                            f"Treehouse pool state {state_file} does not prove slot {cand} is durably leased to {holder} (leased={row.leased}, lease_holder={row.lease_holder!r})",
                            remedy="Ensure Treehouse writes a durable lease for the requested holder before retrying allocation.",
                        )
                    cur_leased = True
                    cur_lease_holder = row.lease_holder
                    cur_lease_id = row.lease_id or get_info.get("lease_id")
                    cur_slot_name: str | None = row.name
                else:
                    # Non-pool copy: ordinary worktree outside Treehouse pool (check pool_dir boundaries!)
                    pdir = ports.treehouse.pool_dir(req.project)
                    if pdir is None:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "unnamed-pool-dir",
                            f"treehouse pool-dir did not name this project's pool directory; cannot prove copy {cand} lies outside the pool without a treehouse-state.json",
                        )
                    if is_at_or_under(cand, pdir):
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "missing-pool-state",
                            f"Treehouse pool state {state_file} does not show copy {cand}: copy lies in pool {pdir} without a valid treehouse-state.json",
                        )
                    cur_leased = False
                    cur_lease_holder = None
                    cur_lease_id = get_info.get("lease_id")
                    cur_slot_name = None

                def _keep_skipped_lease(
                    c_path: Path = cand,
                    c_leased: bool = cur_leased,
                    c_holder: str | None = cur_lease_holder,
                    c_sname: str | None = cur_slot_name,
                ) -> str:
                    if c_leased and c_holder:
                        return c_holder
                    sh = format_lease_holder(eff_home, req.task_id, kind=req.kind, skipped=True)
                    try:
                        ports.treehouse.lease_path(c_path, lease_holder=sh, project=req.project, slot_name=c_sname)
                    except CustodyUnaskedError as exc:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "skip-lease-failed",
                            f"could not lease skipped copy {c_path} durably: {exc}",
                        ) from exc
                    return sh

                if req.mode == "seed-home":
                    clean, dirty, derr = _worktree_dirty_entries(cand, allow_claude_untracked=False, check_index_flags=True)
                    if derr or not clean:
                        skip_holder = _keep_skipped_lease()
                        skip_rsn = derr or ", ".join(dirty[:3])
                        _record_skip_or_refuse(cand, skip_holder, skip_rsn)
                        seen_skipped.add(str(cand))
                        skipped_list.append(SkippedCopyRecord(str(cand), skip_holder, skip_rsn))
                        continue
                    chosen_slot = cand
                    lease_id = cur_lease_id
                    chosen_lease_holder = cur_lease_holder if cur_leased else None
                    break

                idle_ok, idle_reason, skippable = _prove_copy_idle_for_acquire(req, cand, ports)
                if not idle_ok:
                    if not skippable:
                        held_h: str | None = None
                        with contextlib.suppress(CustodyRefusal, CustodyUnaskedError):
                            held_h = _keep_skipped_lease()
                        if held_h is not None:
                            with contextlib.suppress(CustodyRefusal):
                                _record_skip_or_refuse(cand, held_h, idle_reason)
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal("pooled-copy-no-discard", "unprovable-copy", idle_reason)
                    skip_holder = _keep_skipped_lease()
                    _record_skip_or_refuse(cand, skip_holder, idle_reason)
                    seen_skipped.add(str(cand))
                    skipped_list.append(SkippedCopyRecord(str(cand), skip_holder, idle_reason))
                    continue

                def _partial_result(
                    c_path: Path,
                    *,
                    eff_br: str | None,
                    p_head: str | None,
                    p_det: bool,
                    rsn: str,
                    dtl: str,
                ) -> AcquireCopyResult:
                    return AcquireCopyResult(
                        worktree=c_path,
                        branch=eff_br,
                        pool_slot=is_pool_slot(req.project, c_path),
                        lease_id=cur_lease_id,
                        lease_holder=cur_lease_holder if cur_leased else None,
                        slot_manifest=None,
                        slot_base_sha=None,
                        slot_source_ref=req.source_ref,
                        skipped_copies=tuple(skipped_list),
                        governed=True,
                        prepared_head=p_head,
                        prepared_detached=p_det,
                        refusal_reason=rsn,
                        refusal_detail=dtl,
                        warnings=acq_warnings,
                    )

                early_gov = req.mode == "fresh" and req.kind != "secondmate" and ports.governance.is_governed(req.project, cand)
                eff_branch = (req.branch or f"fm/{req.task_id}") if early_gov else None
                governed = early_gov
                prepared = False
                if req.defer_move:
                    chosen_slot = cand
                    chosen_branch = None
                    lease_id = cur_lease_id
                    chosen_lease_holder = cur_lease_holder if cur_leased else None
                    break
                if early_gov:
                    try:
                        _validate_owned_scope(req.owned_paths)
                        _governed_slot_check_copy(req.project, cand)
                    except CustodyRefusal as exc:
                        raise _AcquirePartialRefusal(
                            exc,
                            _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=False, rsn=exc.rule, dtl=exc.message),
                        ) from exc
                    # Prepare base on governed copy: detach HEAD BEFORE ff-only so previous branches never move.
                    cur_sym = _git(cand, "symbolic-ref", "--quiet", "--short", "HEAD")
                    cur_head = _git(cand, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                    if cur_sym.returncode != 0 or not cur_sym.stdout.strip():
                        if cur_head:
                            _git(req.project, "update-ref", f"refs/fm/anchor/{req.task_id}-{cur_head[:12]}", cur_head, optional_locks=False)
                        prepared_detached = False
                    else:
                        prepared_detached = True
                    det = _git(cand, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach")
                    if det.returncode != 0:
                        dtl = f"cannot detach {cand} before move: {det.stderr.strip()}"
                        raise _AcquirePartialRefusal(
                            CustodyRefusal("pooled-copy-no-discard", "prepare-detach-failed", dtl),
                            _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=False, rsn="prepare_detach_failed", dtl=dtl),
                        )
                    prepared = True
                    prepared_head = cur_head or None

                if req.mode == "fresh" and req.base_sha:
                    now_head = _git(cand, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                    if now_head != req.base_sha:
                        ff = _git(cand, "-c", "core.hooksPath=/dev/null", "merge", "--ff-only", req.base_sha)
                        if ff.returncode != 0:
                            if prepared:
                                dtl = f"git refused fast-forward move of governed copy {cand} to {req.base_sha}; copy is left exactly as it is"
                                raise _AcquirePartialRefusal(
                                    # fm-guard: pooled-copy-no-discard
                                    CustodyRefusal("pooled-copy-no-discard", "refused_after_preparation", dtl),
                                    _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=prepared_detached, rsn="refused_after_preparation", dtl=dtl),
                                )
                            skip_holder = _keep_skipped_lease()
                            skip_rsn = f"fast-forward refused after idle proof: {ff.stderr.strip()}"
                            _record_skip_or_refuse(cand, skip_holder, skip_rsn)
                            # fm-guard: pooled-copy-no-discard
                            raise CustodyRefusal(
                                "pooled-copy-no-discard",
                                "move-refused",
                                f"copy {cand} changed or git refused fast-forward move to {req.base_sha}; copy is leased in place and left as found: {ff.stderr.strip()}",
                            )
                        moved_head = _git(cand, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                        if moved_head != req.base_sha:
                            skip_holder = _keep_skipped_lease()
                            skip_rsn = f"copy HEAD is {moved_head or 'unreadable'} after the move, not the pinned {req.base_sha}"
                            _record_skip_or_refuse(cand, skip_holder, skip_rsn)
                            # fm-guard: pooled-copy-no-discard
                            raise CustodyRefusal(
                                "pooled-copy-no-discard",
                                "move-head-mismatch",
                                f"copy {cand} did not land on {req.base_sha} after the fast-forward move; copy is leased in place and left as found ({skip_rsn})",
                            )
                        post_dirty, post_err = _post_move_unexpected_dirt(cand, now_head, req.base_sha)
                        if post_err is not None or post_dirty:
                            skip_holder = _keep_skipped_lease()
                            skip_rsn = post_err or f"copy changed during fast-forward move: {', '.join(post_dirty[:5])}"
                            _record_skip_or_refuse(cand, skip_holder, skip_rsn)
                            # fm-guard: pooled-copy-no-discard
                            raise CustodyRefusal(
                                "pooled-copy-no-discard",
                                "move-dirty-after-ff",
                                f"copy {cand} changed during fast-forward move to {req.base_sha}; copy is leased in place and left as found ({skip_rsn})",
                            )

                # Re-check post-move governance: ff-only may introduce or remove provisioner script; keep early_gov sticky.
                post_gov = req.mode == "fresh" and req.kind != "secondmate" and ports.governance.is_governed(req.project, cand)
                governed = early_gov or post_gov
                eff_branch = (req.branch or f"fm/{req.task_id}") if governed else None
                if post_gov and not early_gov:
                    cur_head_post = _git(cand, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() or prepared_head
                    try:
                        _validate_owned_scope(req.owned_paths)
                        _governed_slot_check_copy(req.project, cand)
                    except CustodyRefusal as exc:
                        raise _AcquirePartialRefusal(
                            exc,
                            _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=prepared_detached, rsn=exc.rule, dtl=exc.message),
                        ) from exc
                    if not prepared:
                        det2 = _git(cand, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach")
                        if det2.returncode != 0:
                            dtl = f"cannot detach newly governed {cand}: {det2.stderr.strip()}"
                            raise _AcquirePartialRefusal(
                                CustodyRefusal("pooled-copy-no-discard", "prepare-detach-failed", dtl),
                                _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=False, rsn="prepare_detach_failed", dtl=dtl),
                            )
                        prepared = True
                        prepared_head = cur_head_post

                if req.mode == "fresh" and governed and eff_branch:
                    cur_head_for_branch = _git(cand, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                    chk = _git(cand, "rev-parse", "--verify", "--quiet", f"refs/heads/{eff_branch}^{{commit}}")
                    if chk.returncode == 0:
                        if not cur_head_for_branch or chk.stdout.strip() != cur_head_for_branch:
                            dtl = f"error: existing task branch {eff_branch} is not at the assigned copy's HEAD; refusing to reset or overwrite it"
                            raise _AcquirePartialRefusal(
                                # fm-guard: slot-provision-attestation
                                CustodyRefusal("slot-provision-attestation", "branch-head-mismatch", dtl),
                                _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=prepared_detached, rsn="branch_head_mismatch", dtl=dtl),
                            )
                        co = _git(cand, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", eff_branch, "--")
                        cand_branch_created = False
                    else:
                        co = _git(cand, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "-b", eff_branch, "--")
                        cand_branch_created = True
                    if co.returncode != 0:
                        if prepared or governed:
                            dtl = f"cannot check out branch {eff_branch} in {cand}; copy is left exactly as it is"
                            raise _AcquirePartialRefusal(
                                CustodyRefusal("pooled-copy-no-discard", "branch-checkout-failed", dtl),
                                _partial_result(cand, eff_br=eff_branch, p_head=None, p_det=prepared_detached, rsn="branch_checkout_failed", dtl=dtl),
                            )
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal("pooled-copy-no-discard", "branch-checkout-failed", f"cannot check out branch {eff_branch}: {co.stderr.strip()}")
                    branch_created = cand_branch_created
                    branch_prepared_head = cur_head_for_branch or None

                chosen_slot = cand
                chosen_branch = eff_branch if governed else None
                lease_id = cur_lease_id
                chosen_lease_holder = cur_lease_holder if cur_leased else None
                break

            if chosen_slot is None:
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "pool-skip-exhausted",
                    f"skipped {len(skipped_list)} pool slots without finding a clean idle copy",
                )

            fm_guard_event("spawn-worktree-isolation", "allow", task=req.task_id, home=eff_home, state_dir=eff_state)
            pool_slot = is_pool_slot(req.project, chosen_slot)
            if pool_slot and chosen_lease_holder != holder:
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "fresh-lease-not-proved",
                    f"pool slot {chosen_slot} is not proved durably leased to {holder} (observed {chosen_lease_holder!r})",
                )
            att_manifest: str | None = None
            att_base_sha: str | None = req.base_sha
            final_head = branch_prepared_head if (governed and not req.defer_move) else None
            if governed and not req.defer_provision:
                branch_eff = chosen_branch or req.branch or f"fm/{req.task_id}"
                try:
                    att = ports.governance.provision_slot(
                        ProvisionSlotSpec(
                            project=req.project,
                            copy=chosen_slot,
                            task_id=req.task_id,
                            branch=branch_eff,
                            owned_paths=req.owned_paths,
                            report_path=eff_data / req.task_id / f"slot-provision-spawn.{os.getpid()}.json",
                            base_branch=req.base_branch,
                            base_sha=req.base_sha,
                            source_ref=req.source_ref,
                            source_kind=req.source_kind,
                            source_declaration_sha256=req.source_declaration_sha256,
                            source_evidence_sha256=req.source_evidence_sha256,
                        )
                    )
                    att_manifest = att.manifest_path
                    att_base_sha = att.base_sha
                except CustodyRefusal as exc:
                    partial = AcquireCopyResult(
                        worktree=chosen_slot,
                        branch=branch_eff,
                        pool_slot=pool_slot,
                        lease_id=lease_id,
                        lease_holder=chosen_lease_holder,
                        slot_manifest=None,
                        slot_base_sha=None,
                        slot_source_ref=req.source_ref,
                        skipped_copies=tuple(skipped_list),
                        governed=True,
                        prepared_head=final_head,
                        prepared_detached=prepared_detached,
                        refusal_reason=exc.rule,
                        refusal_detail=exc.message,
                        warnings=acq_warnings,
                        branch_created=branch_created,
                    )
                    raise _AcquirePartialRefusal(exc, partial) from exc
            return AcquireCopyResult(
                worktree=chosen_slot,
                branch=chosen_branch,
                pool_slot=pool_slot,
                lease_id=lease_id,
                lease_holder=chosen_lease_holder,
                slot_manifest=att_manifest,
                slot_base_sha=att_base_sha,
                slot_source_ref=req.source_ref,
                skipped_copies=tuple(skipped_list),
                governed=governed,
                prepared_head=final_head,
                prepared_detached=prepared_detached,
                warnings=acq_warnings,
                branch_created=branch_created,
            )

        # Relaunch / Relocate mode
        rel_from: str | None = None
        rel_head: str | None = None
        rel_src: str | None = None
        if req.mode == "relocate":
            chosen, rel_head, rel_src, rel_from = _validate_relocate_target(req)
        else:
            if req.worktree is None:
                # fm-guard: spawn-worktree-isolation
                raise CustodyRefusal("spawn-worktree-isolation", "missing-worktree", "relaunch requires --worktree")
            chosen = canonical_dir(req.worktree) or req.worktree
            iso_ok, iso_reason = isolated_check(chosen, req.project)
            if not iso_ok or not same_repository(chosen, req.project):
                fm_guard_event("spawn-worktree-isolation", "deny", task=req.task_id, home=eff_home, state_dir=eff_state)
                # fm-guard: spawn-worktree-isolation
                raise CustodyRefusal("spawn-worktree-isolation", "not-isolated", f"{chosen}: {iso_reason}")

        pool_slot = is_pool_slot(req.project, chosen)
        enc_slot = None if pool_slot else _enclosing_pool_slot(req.project, chosen)
        holder = format_lease_holder(eff_home, req.task_id) if pool_slot else None
        lease_id = None
        newly_leased = False
        if pool_slot:
            state_file = chosen.parent.parent / "treehouse-state.json"
            try:
                chosen_state, _ = _double_read_strict_state(state_file, chosen)
                row = _sole_slot_row(chosen_state, chosen)
            except ValueError as exc:
                # fm-guard: slot-owner-claim
                raise CustodyRefusal("slot-owner-claim", "corrupt-pool-state", str(exc)) from exc
            lease_id = row.lease_id
            if row.leased:
                own, _, tid, _ = parse_lease_holder(row.lease_holder, this_home=eff_home, this_state_dir=eff_state)
                if own != "this-home" or not tid or tid != req.task_id:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "foreign-lease", f"pool slot {chosen} leased to {row.lease_holder}")
                holder = row.lease_holder
            elif not req.check_only:
                if hasattr(ports.treehouse, "lease_support"):
                    supports_lease, supports_path, sup_note = ports.treehouse.lease_support(req.project)
                else:
                    supports_lease, supports_path, sup_note = True, True, ""
                if not supports_lease:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal(
                        "slot-owner-claim",
                        "lease-unsupported",
                        f"pool slot {chosen} is unleased and treehouse cannot reserve it ({sup_note})",
                    )
                if not supports_path:
                    cur_st, _ = _release_slot_currency(req.project, chosen, ports)
                    if cur_st != "current":
                        # fm-guard: teardown-superseded-slot-lease
                        raise CustodyRefusal(
                            "teardown-superseded-slot-lease",
                            "superseded-destination-unleasable",
                            f"destination pool slot {chosen} is not proven in the current pool and treehouse lacks lease --path",
                        )
                lres = ports.treehouse.lease_path(chosen, lease_holder=holder or "", project=req.project, slot_name=row.name)
                try:
                    post_state, _ = _double_read_strict_state(state_file, chosen)
                    post_row = _sole_slot_row(post_state, chosen)
                except ValueError as exc:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "corrupt-pool-state-after-lease", str(exc)) from exc
                if not post_row.leased:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "lease-not-recorded", f"treehouse lease did not record a durable lease on {chosen}")
                p_own, _, p_tid, _ = parse_lease_holder(post_row.lease_holder, this_home=eff_home, this_state_dir=eff_state)
                if p_own != "this-home" or not p_tid or p_tid != req.task_id:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal(
                        "slot-owner-claim",
                        "foreign-lease-after-reserve",
                        f"pool slot {chosen} is leased to {post_row.lease_holder}, not {req.task_id}",
                    )
                lease_id = post_row.lease_id or lres.get("lease_id")
                holder = post_row.lease_holder or holder
                newly_leased = True
        elif enc_slot is not None and req.mode == "relaunch":
            enc_sf = enc_slot.parent.parent / "treehouse-state.json"
            try:
                enc_state, _ = _double_read_strict_state(enc_sf, enc_slot)
                enc_row = _sole_slot_row(enc_state, enc_slot)
            except ValueError as exc:
                # fm-guard: slot-owner-claim
                raise CustodyRefusal("slot-owner-claim", "corrupt-pool-state", str(exc)) from exc
            enc_inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
            if enc_row.leased and not (enc_inv.complete and _holder_handed_to_task(enc_inv, enc_slot, enc_row, eff_home, req.task_id)):
                own, _, tid, _ = parse_lease_holder(enc_row.lease_holder, this_home=eff_home, this_state_dir=eff_state)
                if own == "unverified" or own == "other-home":
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "foreign-lease", f"enclosing pool slot {enc_slot} leased to {enc_row.lease_holder}")
                if own == "this-home" and tid and tid != req.task_id:
                    sib_meta = eff_state / f"{tid}.meta"
                    sib_ok = False
                    if sib_meta.is_file() and not sib_meta.is_symlink():
                        sfields = _read_meta(sib_meta)
                        swt = canonical_dir(sfields.get("worktree") or "")
                        spriors = _read_meta_list(sib_meta, "prior_worktree")
                        sib_ok = bool(swt and is_strict_subpath(swt, enc_slot)) or any(
                            bool(canonical_dir(p) and is_strict_subpath(canonical_dir(p) or p, enc_slot)) for p in spriors
                        )
                    if not sib_ok:
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "foreign-lease", f"enclosing pool slot {enc_slot} leased to {enc_row.lease_holder}")

        meta_path = eff_state / f"{req.task_id}.meta"
        meta = _read_meta(meta_path) if meta_path.is_file() else {}
        att_manifest = meta.get("slot_manifest")
        att_base = meta.get("slot_base_sha")
        gov = ports.governance.is_governed(req.project, chosen) or req.adopt_route
        if not req.check_only and not req.defer_provision and gov:
            branch_eff = req.branch or meta.get("branch") or f"fm/{req.task_id}"
            if req.adopt_route:
                meta_for_adopt = dict(meta)
                if req.owned_paths:
                    meta_for_adopt["slot_owned_paths"] = "\n".join(req.owned_paths)
                want = _check_slot_adopt(req.project, chosen, req.task_id, branch_eff, meta_for_adopt, eff_home, eff_state, relocating=(req.mode == "relocate"))
                att_base = want.get("base_sha")
            else:
                att = ports.governance.provision_slot(
                    ProvisionSlotSpec(
                        project=req.project,
                        copy=chosen,
                        task_id=req.task_id,
                        branch=branch_eff,
                        owned_paths=req.owned_paths,
                        report_path=eff_data / req.task_id / f"slot-provision-relaunch.{os.getpid()}.json",
                        base_branch=req.base_branch,
                        base_sha=req.base_sha,
                        source_ref=req.source_ref,
                        source_kind=req.source_kind,
                        relaunch_primary_allowed=meta.get("recovery") != "slot-provision-refused",
                    )
                )
                att_manifest = att.manifest_path
                att_base = att.base_sha

        fm_guard_event("spawn-worktree-isolation", "allow", task=req.task_id, home=eff_home, state_dir=eff_state)
        return AcquireCopyResult(
            worktree=chosen,
            branch=req.branch,
            pool_slot=pool_slot,
            lease_id=lease_id,
            lease_holder=holder,
            slot_manifest=att_manifest,
            slot_base_sha=att_base,
            slot_source_ref=req.source_ref,
            governed=gov,
            relocation_from=rel_from,
            relocation_head=rel_head,
            relocation_head_source=rel_src,
            newly_leased=newly_leased,
        )


# ---------------------------------------------------------------------------
# Entry Point 4: repoint_copy (reassociate + rerecord-slot)
# ---------------------------------------------------------------------------


def repoint_copy(req: RepointCopyRequest, ports: CustodyPorts) -> RepointCopyResult:
    """Execute multi-task `reassociate` or governed `rerecord-slot` with full transaction rollback."""
    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir)
    if req.mode == "rerecord-slot":
        return _execute_rerecord_slot(req, eff_home, eff_state, eff_data, ports)
    return _execute_reassociate(req, eff_home, eff_state, eff_data, ports)


def _execute_reassociate(
    req: RepointCopyRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    ports: CustodyPorts,
) -> RepointCopyResult:
    if req.worktree is None:
        raise CustodyRefusal("pooled-copy-no-discard", "missing-worktree", "reassociate requires --worktree <replacement copy>")
    if not req.note or not req.note.strip():
        raise CustodyRefusal("pooled-copy-no-discard", "missing-note", "reassociate requires --note (or --note-file) saying why work moved")

    tasks: list[tuple[str, Path]] = [(req.task_id, req.worktree), *req.also]
    inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
    if not inv.complete:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "unreadable-home-inventory", "; ".join(inv.notes))

    metas: list[dict[str, str]] = []
    new_wts: list[Path] = []
    projects: list[Path] = []
    for tid, wt in tasks:
        canon_new = canonical_dir(wt)
        if canon_new is None:
            # fm-guard: spawn-worktree-isolation
            raise CustodyRefusal("spawn-worktree-isolation", "bad-replacement", f"replacement copy {wt} is not an existing directory")
        new_wts.append(canon_new)
        mp = eff_state / f"{tid}.meta"
        if not mp.is_file() or mp.is_symlink():
            raise CustodyRefusal("slot-owner-claim", "missing-meta", f"no regular task record for {tid}")
        meta = _read_meta(mp)
        metas.append(meta)
        proj = meta.get("project") or ""
        if not proj or not Path(proj).is_dir():
            raise CustodyRefusal("slot-owner-claim", "missing-project", f"task {tid}'s project {proj!r} is not a directory")
        projects.append(canonical_dir(proj) or Path(proj))
        if not same_path(projects[0], projects[-1]):
            raise CustodyRefusal("slot-owner-claim", "mixed-projects", "reassociate requires all tasks to belong to one project")

    project = projects[0]
    lines_out: list[str] = []
    sibling_ids = {t for t, _ in tasks}

    with _project_lock(eff_home, project, f"reassociate {req.task_id}", already_held=req.project_lock_held, wait=False):
        planned: list[dict[str, Any]] = []
        # Phase 1: read-only validation of all tasks & PR head proof
        for (tid, _), new_wt, meta in zip(tasks, new_wts, metas):
            mp = eff_state / f"{tid}.meta"
            meta_raw_lines = _read_regular_bytes(mp).decode("utf-8", errors="replace").splitlines()
            kind_count = sum(1 for ln in meta_raw_lines if ln.startswith("kind="))
            if kind_count > 1:
                raise CustodyRefusal("slot-owner-claim", "multiple-kinds", f"task {tid} records more than one kind")
            kind = meta.get("kind") or "ship"
            if kind not in ("ship", "scout"):
                raise CustodyRefusal("slot-owner-claim", "non-worker-kind", f"reassociate applies to ship/scout, not {kind}")
            if meta.get("remote_host"):
                raise CustodyRefusal("slot-owner-claim", "remote-secondmate", f"task {tid} is remote")
            if meta.get("backend") == "orca":
                raise CustodyRefusal("slot-owner-claim", "orca-unsupported", f"task {tid} uses Orca; cannot re-point worktree=")
            if os.path.lexists(eff_state / f"{tid}.backlog-close"):
                raise CustodyRefusal(
                    "backlog-close-recorded-first",
                    "pending-backlog-close",
                    f"task {tid} has a pending authoritative backlog close at {eff_state / f'{tid}.backlog-close'}",
                )

            jpath = eff_state / f"{tid}.control-relaunch"
            jclass, _ = _relaunch_journal_verdict(jpath, tid)
            archive_journal: Path | None = None
            if jclass in ("absent", "complete"):
                pass
            elif jclass == "failed-closed":
                archive_journal = jpath
            elif jclass == "failed-needs-stopped":
                stopped, sdet = ports.runtime.is_endpoint_stopped(
                    meta.get("backend") or "tmux",
                    meta.get("window") or "",
                    Path(meta.get("worktree") or new_wt),
                    home=eff_home,
                )
                if not stopped:
                    raise CustodyRefusal(
                        "slot-owner-claim",
                        "journal-agent-alive",
                        f"task {tid}'s agent is not proven stopped ({sdet}); reconcile before reassociating",
                    )
                archive_journal = jpath
            else:
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "journal-unfinished",
                    f"task {tid} has an unfinished relaunch transaction at {jpath} ({jclass})",
                )

            brief_path = eff_data / tid / "brief.md"
            if not brief_path.is_file() or brief_path.is_symlink():
                raise CustodyRefusal("slot-owner-claim", "missing-brief", f"task {tid} lacks regular brief {brief_path}")

            iso_ok, iso_reason = isolated_check(new_wt, project)
            if not iso_ok or not same_repository(new_wt, project):
                fm_guard_event("spawn-worktree-isolation", "deny", task=tid, home=eff_home, state_dir=eff_state)
                # fm-guard: spawn-worktree-isolation
                raise CustodyRefusal("spawn-worktree-isolation", "not-isolated", f"replacement copy {new_wt}: {iso_reason}")

            old_wt_raw = meta.get("worktree") or ""
            old_real = canonical_dir(old_wt_raw)
            if os.path.lexists(old_wt_raw) and old_real is None:
                raise CustodyRefusal("slot-owner-claim", "unreadable-old", f"current copy {old_wt_raw} is not a directory")
            if old_real is None and kind == "ship":
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal("pooled-copy-no-discard", "ship-old-missing", f"recorded copy {old_wt_raw} is gone; use relaunch --worktree instead")
            if old_real is not None and same_path(old_real, new_wt):
                raise CustodyRefusal("slot-owner-claim", "same-copy", f"task {tid} already names {new_wt}")
            if old_real is not None and not same_repository(old_real, project):
                # fm-guard: spawn-worktree-isolation
                raise CustodyRefusal("spawn-worktree-isolation", "different-repo", f"current copy {old_real} does not share {project}'s ref store")

            new_branch = None
            old_branch = meta.get("branch") or f"fm/{tid}"
            set_branch = False
            branch_count = sum(1 for ln in meta_raw_lines if ln.startswith("branch="))
            if kind == "ship":
                cur_br = _git(new_wt, "symbolic-ref", "--quiet", "--short", "HEAD")
                if cur_br.returncode != 0 or not cur_br.stdout.strip():
                    raise CustodyRefusal("pooled-copy-no-discard", "detached-head", f"replacement copy {new_wt} has detached HEAD")
                new_branch = cur_br.stdout.strip()
                if branch_count > 1:
                    raise CustodyRefusal("slot-owner-claim", "multiple-branches", f"task {tid} records more than one branch")
                set_branch = new_branch != old_branch
                for bln in brief_path.read_text(encoding="utf-8", errors="replace").splitlines():
                    if bln.startswith("Ship branch: ") and bln != f"Ship branch: {old_branch}":
                        raise CustodyRefusal("slot-owner-claim", "brief-branch-conflict", f"task {tid}'s brief names conflicting '{bln}' != {old_branch}")

            pr_url = meta.get("pr") or ""
            if pr_url:
                gh_parsed = _parse_github_pr_url(pr_url)
                if not gh_parsed:
                    raise CustodyRefusal("teardown-unlanded", "unsupported-pr", f"recorded PR {pr_url} is not a GitHub PR")
                pr_number = gh_parsed[1]
                pr_heads = _read_meta_list(mp, "pr_head")
                has_pr_head_line = any(ln.startswith("pr_head=") for ln in meta_raw_lines)
                if len(pr_heads) > 1 or (has_pr_head_line and not pr_heads):
                    raise CustodyRefusal("teardown-unlanded", "invalid-pr-head", f"task {tid} has no single nonempty recorded PR head")
                heads_to_check: list[str] = []
                if pr_heads:
                    rec_h = pr_heads[0]
                    if not SHA_RE.match(rec_h):
                        raise CustodyRefusal("teardown-unlanded", "invalid-pr-head", f"recorded PR head {rec_h!r} is not a full commit SHA")
                    heads_to_check.append(rec_h)
                pr_rec: PrRecord | None = None
                try:
                    pr_rec = ports.forge.read_pr(project, pr_url, old_branch)
                except CustodyUnaskedError as exc:
                    if not heads_to_check:
                        raise CustodyRefusal("teardown-unlanded", "missing-pr-head", f"task {tid} records PR {pr_url} with no provable head commit ({exc})") from exc
                if pr_rec is not None:
                    if not pr_rec.head_sha or not SHA_RE.match(pr_rec.head_sha):
                        raise CustodyRefusal("teardown-unlanded", "invalid-forge-pr-head", f"forge returned invalid PR head for {pr_url}")
                    if pr_rec.head_sha not in heads_to_check:
                        heads_to_check.append(pr_rec.head_sha)
                if not heads_to_check:
                    raise CustodyRefusal("teardown-unlanded", "missing-pr-head", f"task {tid} records PR {pr_url} with no provable head commit")
                for hsha in heads_to_check:
                    if _git(project, "cat-file", "-e", f"{hsha}^{{commit}}").returncode != 0:
                        _git(project, "fetch", "--quiet", "--no-tags", "origin", f"refs/pull/{pr_number}/head")
                    if _git(new_wt, "merge-base", "--is-ancestor", hsha, "HEAD").returncode != 0:
                        raise CustodyRefusal(
                            "teardown-unlanded",
                            "pr-head-missing",
                            f"replacement copy {new_wt} does not contain PR head {hsha} for {pr_url}",
                        )

            for hdir, otid, ompath, _ in inv.records:
                if same_path(hdir, eff_home) and otid in sibling_ids:
                    continue
                for fk in ("worktree", "home", "prior_worktree"):
                    for val in _read_meta_list(ompath, fk):
                        oc = canonical_dir(val)
                        if oc and (paths_overlap(oc, new_wt) or (old_real and paths_overlap(oc, old_real))):
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal("slot-owner-claim", "overlap-other-record", f"{new_wt} overlaps task {otid} ({fk})")

            left_slots: list[Path] = []
            new_slots: list[Path] = []
            vanished_slot: Path | None = None
            reg_wt = _git(project, "worktree", "list", "--porcelain")
            if reg_wt.returncode == 0:
                for ln in reg_wt.stdout.splitlines():
                    if not ln.startswith("worktree "):
                        continue
                    slot = canonical_dir(ln[9:])
                    if slot is None or not is_pool_slot(project, slot):
                        continue
                    if paths_overlap(slot, new_wt):
                        new_slots.append(slot)
                    elif old_real is not None and paths_overlap(slot, old_real):
                        left_slots.append(slot)

            # Vanished scout inside `<pool>/<slot>/<repo>` layout releases lease/history cleanly.
            if old_real is None and old_wt_raw:
                old_norm = Path(normalize_nonexistent_path(old_wt_raw))
                sf_old = old_norm.parent.parent / "treehouse-state.json"
                if sf_old.is_file() and not sf_old.is_symlink() and not os.path.lexists(old_norm):
                    vanished_slot = old_norm

            new_slot_plans: list[tuple[Path, str, bool]] = []
            vanished_leases: list[tuple[str, str, str | None]] = []
            for s in [*new_slots, *left_slots, *([vanished_slot] if vanished_slot is not None else [])]:
                sf = s.parent.parent / "treehouse-state.json"
                st = parse_treehouse_state_strict(sf)
                is_new_s = any(same_path(s, ns) for ns in new_slots)
                is_vanished_s = vanished_slot is not None and same_path(s, vanished_slot)
                if is_new_s:
                    try:
                        sole_ns = _sole_slot_row(st, s)
                    except ValueError as exc:
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "replacement-slot-unproved", str(exc)) from exc
                    if not sole_ns.leased and hasattr(ports.treehouse, "lease_support"):
                        sup_l, sup_p, sup_note = ports.treehouse.lease_support(project)
                        if not sup_l:
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal(
                                "slot-owner-claim",
                                "replacement-slot-lease-unsupported",
                                f"replacement pool slot {s} is unleased and treehouse cannot reserve it ({sup_note})",
                            )
                        if not sup_p:
                            cur_s, _ = _release_slot_currency(project, s, ports)
                            if cur_s != "current":
                                # fm-guard: teardown-superseded-slot-lease
                                raise CustodyRefusal(
                                    "teardown-superseded-slot-lease",
                                    "superseded-replacement-unleasable",
                                    f"replacement pool slot {s} is outside the current pool and treehouse lacks lease --path",
                                )
                    new_slot_plans.append((s, sole_ns.name, sole_ns.leased))
                if is_new_s:
                    leg_st_n, leg_task_n, leg_home_n = _read_legacy_slot_owner(s)
                    if leg_st_n == "unreadable":
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "slot-claim-unreadable", f"the owner claim of replacement pool slot {s} cannot be read")
                    if leg_st_n == "present" and (
                        leg_task_n not in sibling_ids or (leg_home_n and not same_path(leg_home_n, eff_home))
                    ):
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "slot-leased-other", f"pool slot {s} is claimed by task {leg_task_n} for {leg_home_n or '(empty home)'}")
                for r in _match_slot_rows(st, s):
                    if r.leased:
                        own, _, otid, _ = parse_lease_holder(
                            r.lease_holder,
                            this_home=eff_home,
                            known_homes=inv.homes,
                            this_state_dir=eff_state,
                            known_state_dirs=inv.state_dirs,
                        )
                        if (own == "other-home" or (own == "this-home" and otid not in sibling_ids) or own == "unverified") and not any(
                            _holder_handed_to_task(inv, s, r, eff_home, sid) for sid in sibling_ids
                        ):
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal("slot-owner-claim", "slot-leased-other", f"pool slot {s} is claimed by {r.lease_holder}")
                        if is_vanished_s and r.lease_holder:
                            vanished_leases.append((r.name, r.lease_holder, r.lease_id))

            # Collect all own copies + all reachable proof roots (old_real, left_slots, priors inside left_slots)
            own_copies: list[Path] = [new_wt]
            if old_real is not None:
                own_copies.append(old_real)
            for p_raw in _read_meta_list(mp, "prior_worktree"):
                pc = canonical_dir(p_raw)
                if pc is not None:
                    own_copies.append(pc)
            for j_id, j_wt in tasks:
                if j_id == tid:
                    continue
                own_copies.append(canonical_dir(j_wt) or j_wt)
                j_mp = eff_state / f"{j_id}.meta"
                if j_mp.is_file():
                    for p_raw in _read_meta_list(j_mp, "prior_worktree"):
                        pc = canonical_dir(p_raw)
                        if pc is not None:
                            own_copies.append(pc)

            proof_roots: list[Path] = []
            if old_real is not None:
                proof_roots.append(old_real)
            for ls in left_slots:
                if ls.is_dir() and not any(same_path(ls, x) for x in proof_roots):
                    proof_roots.append(ls)
                for p_raw in _read_meta_list(mp, "prior_worktree"):
                    pc = canonical_dir(p_raw)
                    if pc is not None and is_at_or_under(pc, ls) and not any(same_path(pc, x) for x in proof_roots):
                        proof_roots.append(pc)

            anchor_ref = ""
            anchor_sha = ""
            anchors: list[tuple[str, str]] = []
            for pr_copy in proof_roots:
                clean, dirty, derr = _worktree_dirty_entries(pr_copy, exempt_abs_paths=own_copies, allow_claude_untracked=True)
                if derr or not clean:
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal("pooled-copy-no-discard", "dirty-left-copy", f"copy {pr_copy} is not clean: {derr or dirty[:5]}")
                ph_sha = _git(pr_copy, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                if ph_sha:
                    anchors.append((f"refs/fm/anchor/{tid}-{ph_sha[:12]}", ph_sha))
                    if old_real is not None and same_path(pr_copy, old_real):
                        anchor_ref = f"refs/fm/anchor/{tid}-{ph_sha[:12]}"
                        anchor_sha = ph_sha

            planned.append(
                {
                    "task_id": tid,
                    "new_wt": new_wt,
                    "old_wt_raw": old_wt_raw,
                    "old_real": old_real,
                    "vanished_slot": vanished_slot,
                    "vanished_leases": vanished_leases,
                    "meta_path": mp,
                    "brief_path": brief_path,
                    "new_branch": new_branch,
                    "old_branch": old_branch,
                    "set_branch": set_branch,
                    "new_slots": new_slots,
                    "new_slot_plans": new_slot_plans,
                    "left_slots": left_slots,
                    "anchor_ref": anchor_ref,
                    "anchor_sha": anchor_sha,
                    "anchors": anchors,
                    "archive_journal": archive_journal,
                }
            )

        # Group pairwise check across sibling --also tasks
        for i in range(len(planned)):
            for j in range(len(planned)):
                if i == j:
                    continue
                if i < j and paths_overlap(planned[i]["new_wt"], planned[j]["new_wt"]):
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "replacement-overlap", f"replacements for {planned[i]['task_id']} and {planned[j]['task_id']} overlap")
                mp_j: Path = planned[j]["meta_path"]
                j_paths: list[tuple[str, str]] = []
                jm = _read_meta(mp_j)
                for fk in ("worktree", "home"):
                    if jm.get(fk):
                        j_paths.append((fk, jm[fk]))
                for pv in _read_meta_list(mp_j, "prior_worktree"):
                    j_paths.append(("prior_worktree", pv))
                for fk, pval in j_paths:
                    pr_j = canonical_dir(pval)
                    if pr_j is None:
                        continue
                    for lbl, target_p in (("replacement copy", planned[i]["new_wt"]), ("current copy", planned[i]["old_real"])):
                        if target_p is None or not paths_overlap(pr_j, target_p):
                            continue
                        old_i = planned[i]["old_real"]
                        if old_i is not None and same_path(pr_j, old_i):
                            if lbl == "current copy" or is_strict_subpath(target_p, pr_j):
                                continue
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "group-overlap", f"{lbl} {target_p} overlaps sibling {planned[j]['task_id']} ({fk})")

        # Phase 2: transactional publish with lease-before-publish, staged writes, and truthful post-commit vanished-slot release.
        # Replacement slots hold live task work, so newly acquired replacement leases are never destructively returned on rollback;
        # instead we stage all brief/meta writes before acquiring any lease, lease all unleased replacements before atomic publish,
        # and only upgrade a vanished slot from prior_worktree= to released_worktree= after its exact Phase-1 lease is confirmed released.
        backups: list[tuple[Path, bytes | None]] = []
        moved_journals: list[tuple[Path, Path]] = []
        acquired_new_leases: list[tuple[Path, str, str]] = []
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        arc_stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H%M%SZ")
        released_all: list[str] = []

        def _render_item_records(item: dict[str, Any], old_brief_b: bytes, old_meta_b: bytes, *, mark_vanished_released: bool) -> tuple[str, str]:
            brief_text = old_brief_b.decode("utf-8")
            if item["set_branch"] and item["new_branch"]:
                brief_lines = [
                    (f"Ship branch: {item['new_branch']}" if ln == f"Ship branch: {item['old_branch']}" else ln)
                    for ln in brief_text.splitlines()
                ]
                brief_text = "\n".join(brief_lines) + "\n"
            loc_line = f"Work only in {item['new_wt']}, on branch {item['new_branch']}." if item["new_branch"] else f"Work only in {item['new_wt']}."
            if item["vanished_slot"] is not None and mark_vanished_released:
                prior_line = (
                    f"It replaces {item['old_wt_raw']}, whose pool slot was released for reuse"
                    + (f"; its commits are preserved at {item['anchor_ref']}." if item["anchor_ref"] else ".")
                )
            elif item["vanished_slot"] is not None:
                prior_line = f"It replaces {item['old_wt_raw']}, which is absent on disk pending verified lease release; do not reuse it until released."
            else:
                prior_line = f"It replaces {item['old_wt_raw']}, which is preserved exactly as it was; do not change it."
            brief_text += f"\n## Copy reassociation ({stamp})\n\nThis task's work moved to a replacement local copy.\n{loc_line}\n{prior_line}\n\n{req.note}\n"

            meta_lines: list[str] = []
            seen_branch = False
            kept_priors: set[str] = set()
            for ln in old_meta_b.decode("utf-8").splitlines():
                if ln.startswith("worktree="):
                    meta_lines.append(f"worktree={item['new_wt']}")
                elif ln.startswith("branch=") and item["set_branch"] and item["new_branch"]:
                    meta_lines.append(f"branch={item['new_branch']}")
                    seen_branch = True
                elif ln.startswith("prior_worktree="):
                    pval = ln[len("prior_worktree=") :]
                    pcanon = canonical_dir(pval) or Path(normalize_nonexistent_path(pval))
                    if same_path(pcanon, item["new_wt"]):
                        continue
                    if mark_vanished_released and item["vanished_slot"] is not None and paths_overlap(pcanon, item["vanished_slot"]):
                        meta_lines.append(f"released_worktree={pval}")
                    else:
                        kept_priors.add(str(pcanon))
                        meta_lines.append(ln)
                else:
                    meta_lines.append(ln)
            if item["set_branch"] and item["new_branch"] and not seen_branch:
                meta_lines.append(f"branch={item['new_branch']}")
            if item["vanished_slot"] is not None and mark_vanished_released:
                meta_lines.append(f"released_worktree={item['old_wt_raw']}")
            else:
                old_key = str(item["old_real"] or normalize_nonexistent_path(item["old_wt_raw"]))
                if old_key not in kept_priors:
                    meta_lines.append(f"prior_worktree={item['old_wt_raw']}")
            return brief_text, "\n".join(meta_lines) + "\n"

        # Pre-read original records and verify target writability before mutating any lease.
        for item in planned:
            bp: Path = item["brief_path"]
            mp: Path = item["meta_path"]
            item["orig_brief"] = bp.read_bytes()
            item["orig_meta"] = mp.read_bytes()
            if not os.access(bp.parent, os.W_OK | os.X_OK) or not os.access(mp.parent, os.W_OK | os.X_OK):
                # fm-guard: slot-owner-claim
                raise CustodyRefusal("slot-owner-claim", "record-dir-unwritable", f"cannot write reassociation records for {item['task_id']}")

        # Step 2a: acquire all unleased replacement slot leases BEFORE publishing any record.
        try:
            for item in planned:
                tid = item["task_id"]
                slot_tag = "none"
                for ns, _sname, _was_leased in item["new_slot_plans"]:
                    sf = ns.parent.parent / "treehouse-state.json"
                    row = _sole_slot_row(parse_treehouse_state_strict(sf), ns)
                    if not row.leased:
                        holder = format_lease_holder(eff_home, tid)
                        ports.treehouse.lease_path(ns, lease_holder=holder, project=project, slot_name=row.name)
                        post_row = _sole_slot_row(parse_treehouse_state_strict(sf), ns)
                        if not post_row.leased:
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal(
                                "slot-owner-claim",
                                "replacement-lease-unrecorded",
                                f"treehouse lease did not mark replacement pool slot {ns} leased for {tid}",
                            )
                        p_own, _, p_tid, _ = parse_lease_holder(
                            post_row.lease_holder,
                            this_home=eff_home,
                            known_homes=inv.homes,
                            this_state_dir=eff_state,
                            known_state_dirs=inv.state_dirs,
                        )
                        if p_own != "this-home" or p_tid not in sibling_ids:
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal(
                                "slot-owner-claim",
                                "replacement-slot-stolen",
                                f"replacement pool slot {ns} is leased to {post_row.lease_holder}, not {tid}",
                            )
                        acquired_new_leases.append((ns, tid, post_row.lease_holder or holder))
                        slot_tag = "claimed"
                    else:
                        own, _, otid, _ = parse_lease_holder(
                            row.lease_holder,
                            this_home=eff_home,
                            known_homes=inv.homes,
                            this_state_dir=eff_state,
                            known_state_dirs=inv.state_dirs,
                        )
                        if own != "this-home" or otid not in sibling_ids:
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal("slot-owner-claim", "slot-leased-other", f"pool slot {ns} is claimed by {row.lease_holder}")
                        if slot_tag == "none":
                            slot_tag = "kept"
                item["slot_tag"] = slot_tag
        except Exception as exc:
            if acquired_new_leases:
                held_desc = ", ".join(f"{p} ({h})" for p, _, h in acquired_new_leases)
                detail_msg = (
                    f"{exc}; no task record or brief was changed; already-acquired replacement lease(s) stay held for retry: {held_desc}"
                )
                if isinstance(exc, CustodyRefusal):
                    raise CustodyRefusal(exc.guard_id, exc.rule, detail_msg, remedy="Resolve the refusal and re-run reassociate.") from exc
                raise CustodyRefusal("slot-owner-claim", "replacement-lease-failed", detail_msg) from exc
            raise

        # Step 2b: copy-archive journals, anchor left copies, publish records, then retire active journals.
        # Copy-archiving before anchoring/publishing guarantees a crash or write failure retains both archive and active journal.
        archived_journals: list[tuple[Path, Path, bytes]] = []
        try:
            for item in planned:
                aj: Path | None = item["archive_journal"]
                if aj is not None and os.path.lexists(aj):
                    j_bytes = _read_regular_bytes(aj)
                    n = 0
                    while True:
                        cand_j = aj.parent / f"{aj.name}.archived-{arc_stamp}.{n}"
                        try:
                            fd_j = os.open(cand_j, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
                        except FileExistsError:
                            n += 1
                            continue
                        try:
                            os.write(fd_j, j_bytes)
                        finally:
                            os.close(fd_j)
                        archived_journals.append((aj, cand_j, j_bytes))
                        break

            for item in planned:
                for aref, asha in item["anchors"]:
                    ares = _git(project, "update-ref", aref, asha, optional_locks=False)
                    if ares.returncode != 0:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "anchor-write-failed",
                            f"failed to anchor left copy at {aref}: {(ares.stderr or ares.stdout).strip()}",
                        )

            for item in planned:
                bp = item["brief_path"]
                mp = item["meta_path"]
                backups.append((bp, item["orig_brief"]))
                backups.append((mp, item["orig_meta"]))
                vanished_already_unleased = item["vanished_slot"] is not None and not item["vanished_leases"]
                brief_text, meta_text = _render_item_records(
                    item, item["orig_brief"], item["orig_meta"], mark_vanished_released=vanished_already_unleased
                )
                _atomic_write_text(bp, brief_text)
                _atomic_write_text(mp, meta_text)

            for aj, _cand_j, j_bytes in archived_journals:
                aj.unlink()
                moved_journals.append((aj, _cand_j))
        except Exception as exc:
            restore_failures: list[str] = []
            for orig_path, orig_bytes in reversed(backups):
                if orig_bytes is not None:
                    try:
                        _atomic_write_text(orig_path, orig_bytes.decode("utf-8"))
                    except (OSError, UnicodeDecodeError) as rexc:
                        restore_failures.append(f"{orig_path}: {rexc}")
            for orig_j, arc_j in reversed(moved_journals):
                try:
                    if os.path.lexists(arc_j) and not os.path.lexists(orig_j):
                        _atomic_write_text(orig_j, _read_regular_bytes(arc_j).decode("utf-8", errors="replace"), mode=0o600)
                except OSError as rexc:
                    restore_failures.append(f"{orig_j}: {rexc}")
            if restore_failures:
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "reassociate-restore-failed",
                    f"reassociate record publication failed ({exc}) and these records could NOT be restored: {'; '.join(restore_failures)}",
                ) from exc
            if acquired_new_leases:
                held_desc = ", ".join(f"{p} ({h})" for p, _, h in acquired_new_leases)
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "reassociate-publish-failed",
                    f"reassociate record publication failed ({exc}); records and briefs were restored; replacement lease(s) remain held for retry: {held_desc}",
                ) from exc
            raise

        # Step 2c: post-commit release of vanished scout pool slots bound strictly to Phase-1 validated leases.
        # Records are already committed with prior_worktree=; only promote to released_worktree= after verified release.
        vanished_failures: list[str] = []
        for item in planned:
            tid = item["task_id"]
            rel_tag = ""
            vs: Path | None = item["vanished_slot"]
            vleases: list[tuple[str, str, str | None]] = item["vanished_leases"]
            if vs is not None and vleases:
                if os.path.lexists(vs):
                    vanished_failures.append(
                        f"{tid}: vanished pool slot {vs} reappeared on disk after planning; left recorded as prior_worktree without calling treehouse return"
                    )
                else:
                    sf_vs = vs.parent.parent / "treehouse-state.json"
                    try:
                        st_vs = parse_treehouse_state_strict(sf_vs)
                    except ValueError as exc:
                        vanished_failures.append(f"{tid}: pool state {sf_vs} unreadable before vanished-slot release ({exc}); left as prior_worktree")
                        st_vs = None
                    if st_vs is not None:
                        cur_rows = _match_slot_rows(st_vs, vs)
                        item_failed = False
                        for orig_name, orig_holder, orig_id in vleases:
                            matched_row = next(
                                (
                                    r
                                    for r in cur_rows
                                    if r.name == orig_name
                                    and r.leased
                                    and r.lease_holder == orig_holder
                                    and (orig_id is None or r.lease_id == orig_id)
                                ),
                                None,
                            )
                            if matched_row is None:
                                still_leased_other = [r for r in cur_rows if r.leased]
                                if still_leased_other:
                                    vanished_failures.append(
                                        f"{tid}: vanished pool slot {vs} lease changed from {orig_holder!r}/{orig_id!r} to {still_leased_other[0].lease_holder!r}; refused destructive return and kept prior_worktree"
                                    )
                                    item_failed = True
                                    break
                                continue
                            if os.path.lexists(vs):
                                vanished_failures.append(
                                    f"{tid}: vanished pool slot {vs} reappeared on disk before return; refused return and kept prior_worktree"
                                )
                                item_failed = True
                                break
                            ret = ports.treehouse.return_slot(vs, if_lease_holder=orig_holder, if_lease_id=orig_id)
                            if ret.returncode != 0:
                                vanished_failures.append(
                                    f"{tid}: treehouse return failed for vanished pool slot {vs} ({orig_holder}): {(ret.stderr or ret.stdout).strip()}; kept prior_worktree"
                                )
                                item_failed = True
                                break
                        if not item_failed:
                            brief_rel, meta_rel = _render_item_records(
                                item, item["orig_brief"], item["orig_meta"], mark_vanished_released=True
                            )
                            _atomic_write_text(item["brief_path"], brief_rel)
                            _atomic_write_text(item["meta_path"], meta_rel)
                            _unlink_legacy_slot_owner(vs, tid, eff_home)
                            if str(vs) not in released_all:
                                released_all.append(str(vs))
                            rel_tag = f" released_slot={vs}"
            elif vs is not None:
                _unlink_legacy_slot_owner(vs, tid, eff_home)
            prior_st = " prior_state=absent" if item["old_real"] is None else ""
            lines_out.append(
                f"reassociated {tid} worktree={item['new_wt']}"
                f"{(' branch=' + item['new_branch']) if item['new_branch'] else ''} "
                f"prior={item['old_wt_raw']} slot={item['slot_tag']}{rel_tag}{prior_st}"
            )
        if vanished_failures:
            released_note = f"; released slot(s): {', '.join(released_all)}" if released_all else ""
            # fm-guard: slot-owner-claim
            raise CustodyRefusal(
                "slot-owner-claim",
                "vanished-slot-release-failed",
                f"reassociation records were committed to the leased replacement copy{released_note}, but vanished pool slot lease release was incomplete: "
                + "; ".join(vanished_failures),
            )

    last = planned[0]
    return RepointCopyResult(
        mode="reassociate",
        task_id=req.task_id,
        worktree=str(last["new_wt"]),
        branch=last["new_branch"],
        slot_action="repointed",
        released_slots=tuple(released_all),
        lines=tuple(lines_out),
    )


def _rerecord_refusal(reason: str, detail: str, tail: str = "no record, manifest, copy or journal was changed") -> CustodyRefusal:
    msg = f"error: slot rerecord refused: {reason}: {detail}; {tail}"
    # fm-guard: slot-rerecord-identity
    return CustodyRefusal("slot-rerecord-identity", reason, msg, raw_verbatim=msg)


def _execute_rerecord_slot(
    req: RepointCopyRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    ports: CustodyPorts,
) -> RepointCopyResult:
    """Full 10-step governed slot metadata re-recording with atomic archive & rollback."""
    tid = req.task_id
    mp = eff_state / f"{tid}.meta"

    # Step 1 (A1): Only the lock-owning main Firstmate may re-record.
    auth_ok, auth_reason, auth_detail = ports.runtime.rerecord_authorized(eff_state)
    if not auth_ok:
        raise _rerecord_refusal(auth_reason, auth_detail)

    if not mp.is_file() or mp.is_symlink():
        raise _rerecord_refusal("not_recorded", f"no task record {mp}")
    meta = _read_meta(mp)
    project_raw = meta.get("project") or ""
    copy_raw = meta.get("worktree") or ""
    project = Path(project_raw) if project_raw else Path()
    copy = Path(copy_raw) if copy_raw else Path()

    # Step 2: Check per-task spawn lock (never wait, compatible with fm_lock_try_acquire).
    spawn_lock_path = eff_state / f".spawn-{tid}.lock"
    spawn_lock_held, spawn_owner_dir, existing_pid = _symlink_lock_try_acquire(spawn_lock_path, f"rerecord-slot {tid}")
    launch_proof = "ok"
    if not spawn_lock_held:
        launch_proof = "launch_in_progress"
        if not req.check_only:
            if existing_pid:
                raise _rerecord_refusal("launch_in_progress", f"the holder of the task's spawn lock {spawn_lock_path} (pid {existing_pid}) is still running")
            raise _rerecord_refusal("launch_in_progress", f"the task's spawn lock {spawn_lock_path} could not be acquired, so no launch owner is proved absent")
    elif req.check_only:
        _symlink_lock_release(spawn_lock_path, spawn_owner_dir, acquired=True)
        spawn_lock_held = False
        spawn_owner_dir = None

    @contextlib.contextmanager
    def _spawn_lock_guard() -> Iterator[None]:
        try:
            yield
        finally:
            _symlink_lock_release(spawn_lock_path, spawn_owner_dir, acquired=spawn_lock_held)

    meta_guard = contextlib.nullcontext() if req.check_only else _task_meta_lock(eff_state, tid, f"rerecord-slot {tid}")

    with _spawn_lock_guard(), meta_guard, _project_lock(eff_home, project, f"rerecord-slot {tid}", already_held=req.project_lock_held, wait=(not req.check_only)):

        rr_dir = eff_data / tid / "slot-rerecord"

        def block_sha(b: bytes) -> str:
            blk = b"".join(ln for ln in b.splitlines(keepends=True) if ln.startswith((b"slot_base_sha=", b"slot_owned_path=")))
            return hashlib.sha256(blk).hexdigest()

        def read_audit_fields(apath: Path) -> dict[str, str]:
            out_f: dict[str, str] = {}
            text = _read_regular_bytes(apath).decode("utf-8")
            for ln in text.splitlines():
                if "=" in ln:
                    k, v = ln.split("=", 1)
                    out_f[k] = v
            if not out_f.get("result") or not out_f.get("prior_sha256") or not out_f.get("staged_sha256"):
                raise ValueError("missing required audit keys")
            return out_f

        def set_audit_result(apath: Path, new_res: str) -> None:
            lines_a = apath.read_text(encoding="utf-8").splitlines()
            replaced = False
            new_lns: list[str] = []
            for ln in lines_a:
                if not replaced and ln.startswith("result="):
                    new_lns.append(f"result={new_res}")
                    replaced = True
                else:
                    new_lns.append(ln)
            _atomic_write_text(apath, "\n".join(new_lns) + "\n", mode=0o600)

        # Step 3: Sweep temp leftovers and inspect/reconcile pending audit records
        pending_audits: list[str] = []
        reconciled_notes: list[str] = []
        if not req.check_only:
            for pat in (f".{tid}.meta.rerecord.*", f".{tid}.meta.rerecord-restore.*", f".{tid}.meta.rerecord-snap.*"):
                for leftover in eff_state.glob(pat):
                    with contextlib.suppress(OSError):
                        if leftover.is_dir() and not leftover.is_symlink():
                            shutil.rmtree(leftover)
                        else:
                            leftover.unlink()
        if rr_dir.is_dir():
            for aud in sorted(rr_dir.glob("*.record")):
                if aud.is_symlink() or not aud.is_file():
                    raise _rerecord_refusal("rerecord_audit_unreadable", f"audit record {aud} cannot be read")
                try:
                    af = read_audit_fields(aud)
                except (OSError, UnicodeDecodeError, ValueError) as exc:
                    raise _rerecord_refusal("rerecord_audit_unreadable", f"audit record {aud} unreadable: {exc}") from exc
                if af["result"] not in ("pending", "rolling-back"):
                    continue
                cur_meta_bytes = _read_regular_bytes(mp)
                cur_sha = hashlib.sha256(cur_meta_bytes).hexdigest()
                if cur_sha == af["prior_sha256"]:
                    pstate = "untouched-prior"
                elif cur_sha == af["staged_sha256"]:
                    pstate = "untouched-staged"
                elif block_sha(cur_meta_bytes) == af.get("staged_block_sha256"):
                    pstate = "superseded-new"
                elif block_sha(cur_meta_bytes) == af.get("prior_block_sha256"):
                    pstate = "superseded-prior"
                else:
                    pstate = "superseded-other"

                if req.check_only:
                    pending_audits.append(f"pending_audit={aud} result={af['result']} state={pstate}")
                    continue

                if pstate == "untouched-prior":
                    closed_val = "abandoned" if af["result"] == "pending" else "rolled-back"
                    set_audit_result(aud, closed_val)
                    reconciled_notes.append(f"audit {aud} {closed_val} (the task record was left unchanged)")
                elif pstate == "untouched-staged":
                    adopted_ok = False
                    if af["result"] == "pending":
                        try:
                            cur_m = _read_meta(mp)
                            cur_wt = Path(cur_m.get("worktree") or "")
                            aud_man = Path(af.get("manifest") or "")
                            aud_msha = af.get("manifest_sha256") or ""
                            aud_head = af.get("head") or ""
                            cur_head = _git(cur_wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() if cur_wt.is_dir() else ""
                            if (
                                aud_man.is_file()
                                and not aud_man.is_symlink()
                                and hashlib.sha256(_read_regular_bytes(aud_man)).hexdigest() == aud_msha
                                and cur_head
                                and cur_head == aud_head
                            ):
                                _check_slot_adopt(project, cur_wt, tid, cur_m.get("branch") or f"fm/{tid}", cur_m, eff_home, eff_state)
                                adopted_ok = True
                        except (OSError, CustodyRefusal):
                            adopted_ok = False
                    if adopted_ok:
                        set_audit_result(aud, "published-recovered")
                        reconciled_notes.append(f"audit {aud} published-recovered (the audit was closed with the record left as published)")
                    else:
                        set_audit_result(aud, "rolling-back")
                        arc = Path(af.get("archive") or "")
                        arc_bytes = _read_regular_bytes(arc)
                        if hashlib.sha256(arc_bytes).hexdigest() != af["prior_sha256"]:
                            raise _rerecord_refusal("archive_unverified", f"archive {arc} failed verification during rollback")
                        _atomic_write_text(mp, arc_bytes.decode("utf-8"), mode=0o600)
                        set_audit_result(aud, "rolled-back")
                        reconciled_notes.append(f"audit {aud} rolled-back (the task record was restored to the prior record's bytes)")
                else:
                    set_audit_result(aud, pstate)
                    note_txt = (
                        "the audit was closed with the record left as published"
                        if pstate == "superseded-new"
                        else "the audit was closed with the task record left unchanged"
                    )
                    reconciled_notes.append(f"audit {aud} {pstate} ({note_txt})")

        changes_suffix = (
            f"before refusing, this run reconciled earlier interrupted runs: {', '.join(reconciled_notes)}; no manifest, copy or journal was changed"
            if reconciled_notes
            else "no record, manifest, copy or journal was changed"
        )

        # Step 4 & Proof 1: snapshot & prove shape
        prior_bytes = _read_regular_bytes(mp)
        prior_sha = hashlib.sha256(prior_bytes).hexdigest()
        snap_lines = prior_bytes.decode("utf-8").splitlines()
        kind_vals = [ln[5:] for ln in snap_lines if ln.startswith("kind=")]
        if len(kind_vals) != 1 or kind_vals[0] not in ("ship", "scout"):
            raise _rerecord_refusal("not_ship_or_scout", f"record has kind={kind_vals!r}", changes_suffix)
        meta = _read_meta(mp)
        manifest_ptr = meta.get("slot_manifest") or ""
        old_base = meta.get("slot_base_sha") or ""
        prior_scope = _read_meta_list(mp, "slot_owned_path")
        if not manifest_ptr or not old_base or not prior_scope:
            raise _rerecord_refusal("not_recorded", "the record does not name a slot manifest, base, and scope", changes_suffix)
        if meta.get("recovery") == "slot-provision-refused":
            raise _rerecord_refusal("not_adoption_route", "the record carries recovery=slot-provision-refused", changes_suffix)
        if meta.get("slot_source_ref"):
            raise _rerecord_refusal("local_only_source_unsupported", "the record declares slot_source_ref=", changes_suffix)

        branch = meta.get("branch") or f"fm/{tid}"
        if not os.path.lexists(manifest_ptr) or Path(manifest_ptr).is_symlink() or not Path(manifest_ptr).is_file():
            raise _rerecord_refusal("manifest_missing", f"{manifest_ptr} is not a regular file", changes_suffix)

        # Proof 4: durable/legacy manifest store identity & agreement
        try:
            durable, legacy = VernantGovernanceAdapter.slot_record_paths(project, copy)
        except CustodyUnaskedError as exc:
            raise _rerecord_refusal("manifest_store_unknown", str(exc), changes_suffix) from exc
        mpath = Path(manifest_ptr)
        if re.fullmatch(r"[0-9a-f]{16}\.json", mpath.name):
            if not any(same_path(mpath.parent, stp.parent) for stp in (durable, legacy)):
                raise _rerecord_refusal("manifest_store_unknown", f"{manifest_ptr} outside stores", changes_suffix)
        if os.path.lexists(durable) and not same_path(mpath, durable):
            raise _rerecord_refusal("manifest_shadowed", f"{manifest_ptr} is not durable {durable}", changes_suffix)

        try:
            mbytes = _read_regular_bytes(mpath)
            manifest_obj = json.loads(mbytes.decode("utf-8"))
        except (OSError, ValueError) as exc:
            raise _rerecord_refusal("manifest_unreadable", f"{manifest_ptr}: {exc}", changes_suffix) from exc
        if not isinstance(manifest_obj, dict):
            raise _rerecord_refusal("manifest_unreadable", "manifest is not a JSON object", changes_suffix)
        msha = hashlib.sha256(mbytes).hexdigest()

        for other in (durable, legacy):
            if not os.path.lexists(other) or same_path(other, mpath):
                continue
            try:
                other_obj = json.loads(_read_regular_bytes(other).decode("utf-8"))
            except (OSError, ValueError) as exc:
                raise _rerecord_refusal("manifest_unreadable", str(exc), changes_suffix) from exc
            for k in ("repo_root", "worktree_path", "branch", "base_ref", "base_sha", "owner_id", "owned_paths"):
                if k in manifest_obj and k in other_obj:
                    va, vb = manifest_obj[k], other_obj[k]
                    if k == "owned_paths" and isinstance(va, list) and isinstance(vb, list):
                        va, vb = sorted(va), sorted(vb)
                    if va != vb:
                        raise _rerecord_refusal("manifest_records_disagree", f"manifest records differ in {k}", changes_suffix)

        # Proof 5a: Manifest identity fields
        if manifest_obj.get("lifecycle_state") != "worktree_active":
            raise _rerecord_refusal("lifecycle_state_mismatch", f"manifest state is {manifest_obj.get('lifecycle_state')!r}", changes_suffix)
        m_wt = str(manifest_obj.get("worktree_path") or "")
        if not m_wt or os.path.realpath(m_wt) != os.path.realpath(copy):
            raise _rerecord_refusal("worktree_path_mismatch", f"manifest names {m_wt!r}, copy is {copy}", changes_suffix)
        if manifest_obj.get("branch") != branch:
            raise _rerecord_refusal("branch_mismatch", f"manifest branch is {manifest_obj.get('branch')!r}, expected {branch!r}", changes_suffix)
        if manifest_obj.get("owner_id") != tid:
            raise _rerecord_refusal("owner_mismatch", f"manifest owner is {manifest_obj.get('owner_id')!r}, expected {tid!r}", changes_suffix)

        # Proof 5b: Copy isolation, repo, branch, no operation in progress, custody
        iso_ok, iso_reason = isolated_check(copy, project)
        if not iso_ok:
            raise _rerecord_refusal("not_isolated", iso_reason, changes_suffix)
        if not same_repository(copy, project):
            raise _rerecord_refusal("repository_mismatch", f"{copy} is not a checkout of {project}", changes_suffix)
        m_repo_root = str(manifest_obj.get("repo_root") or "")
        if not m_repo_root or not same_repository(Path(m_repo_root), copy):
            raise _rerecord_refusal("repository_mismatch", f"manifest repo_root {m_repo_root!r} mismatch", changes_suffix)
        sym = _git(copy, "symbolic-ref", "-q", "HEAD")
        if sym.returncode != 0 or sym.stdout.strip() != f"refs/heads/{branch}":
            raise _rerecord_refusal("operation_in_progress", f"copy is not on refs/heads/{branch}", changes_suffix)
        for marker in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer"):
            gp = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", marker)
            if gp.returncode != 0 or not gp.stdout.strip() or os.path.lexists(gp.stdout.strip()):
                raise _rerecord_refusal("operation_in_progress", f"copy has operation marker {marker}", changes_suffix)
        cust_ok, cust_r, cust_d = _check_slot_custody(project, copy, tid, eff_home, eff_state)
        if not cust_ok:
            raise _rerecord_refusal(cust_r, cust_d, changes_suffix)

        # Proof 6: Forward base against origin/<default> merge-base
        head_res = _git(copy, "rev-parse", "--verify", "HEAD^{commit}")
        head = head_res.stdout.strip() if head_res.returncode == 0 else ""
        def_br = default_branch(project)
        tip_res = _git(copy, "rev-parse", "--verify", "--quiet", f"refs/remotes/origin/{def_br}^{{commit}}")
        tip = tip_res.stdout.strip() if tip_res.returncode == 0 else ""
        if not tip:
            raise _rerecord_refusal("default_branch_unreadable", f"refs/remotes/origin/{def_br} does not resolve", changes_suffix)
        new_base = str(manifest_obj.get("base_sha") or "")
        if manifest_obj.get("base_ref") != f"origin/{def_br}":
            raise _rerecord_refusal("base_ref_mismatch", f"manifest base_ref is {manifest_obj.get('base_ref')!r}, not origin/{def_br!r}", changes_suffix)
        if not SHA40_64_LOWER_RE.match(new_base):
            raise _rerecord_refusal("base_invalid", f"manifest base_sha {new_base!r} invalid", changes_suffix)
        if _git(copy, "merge-base", "--is-ancestor", old_base, new_base).returncode != 0:
            raise _rerecord_refusal("base_not_forward", f"recorded base {old_base} is not an ancestor of {new_base}", changes_suffix)
        if _git(copy, "merge-base", "--is-ancestor", new_base, tip).returncode != 0:
            raise _rerecord_refusal("base_not_on_default", f"manifest base {new_base} is not on origin/{def_br}", changes_suffix)
        if not head or _git(copy, "merge-base", "--is-ancestor", new_base, head).returncode != 0:
            raise _rerecord_refusal("base_not_in_head", f"manifest base {new_base} is not in copy HEAD {head}", changes_suffix)
        mb = _git(copy, "merge-base", tip, head).stdout.strip()
        if mb != new_base:
            raise _rerecord_refusal("base_not_merge_base", f"manifest base {new_base} != merge-base(origin/{def_br}, HEAD) = {mb or 'none'}", changes_suffix)

        # Proof 7: Canonical scope + coverage + rules (a/b/c) + strand check (with core.fileMode=true & diff.ignoreSubmodules=none)
        new_scope_raw = manifest_obj.get("owned_paths")
        if not isinstance(new_scope_raw, list) or not new_scope_raw or not all(isinstance(x, str) for x in new_scope_raw):
            raise _rerecord_refusal("scope_invalid", "owned_paths must be a nonempty list of strings", changes_suffix)
        if len(set(new_scope_raw)) != len(new_scope_raw):
            raise _rerecord_refusal("scope_invalid", "owned_paths carries a duplicate entry", changes_suffix)
        for entry in new_scope_raw:
            if not entry or "\n" in entry or "\r" in entry:
                raise _rerecord_refusal("scope_invalid", "owned_paths entry empty or multiline", changes_suffix)
            if entry == "." or entry.startswith("/") or ".." in PurePosixPath(entry).parts:
                raise _rerecord_refusal("scope_invalid", f"{entry} is '.', absolute, or has '..'", changes_suffix)
            if PurePosixPath(entry).as_posix() != entry:
                raise _rerecord_refusal("scope_not_canonical", f"{entry} is not canonical", changes_suffix)

        df_r = _git_bytes(copy, "-c", "diff.ignoreSubmodules=none", "diff", "--name-only", "--no-renames", "--ignore-submodules=none", "-z", new_base, head)
        ls_r = _git_bytes(copy, "ls-tree", "-r", "-z", "--name-only", new_base)
        if df_r.returncode != 0 or ls_r.returncode != 0:
            raise _rerecord_refusal("scope_invalid", "git diff or ls-tree failed", changes_suffix)
        changed_s = {p.decode("utf-8", "surrogateescape") for p in df_r.stdout.split(b"\0") if p}
        tracked_s = {p.decode("utf-8", "surrogateescape") for p in ls_r.stdout.split(b"\0") if p}
        tracked_dirs: set[str] = set()
        for tp in tracked_s:
            parts = tp.split("/")
            for i in range(1, len(parts)):
                tracked_dirs.add("/".join(parts[:i]))

        def covers(entry_p: str, target_p: str) -> bool:
            return target_p == entry_p or target_p.startswith(entry_p + "/")

        for entry in new_scope_raw:
            if entry not in tracked_s and entry not in tracked_dirs:
                raise _rerecord_refusal("scope_not_tracked", f"{entry} is not tracked at {new_base}", changes_suffix)
        uncovered = sorted(p for p in changed_s if not any(covers(e, p) for e in new_scope_raw))
        if uncovered:
            raise _rerecord_refusal("scope_uncovered_change", ", ".join(uncovered), changes_suffix)

        old_norm = [PurePosixPath(e).as_posix() for e in prior_scope]
        added_paths = changed_s - tracked_s

        def deepest_tracked_dir(p: str) -> str | None:
            pts = p.split("/")
            for i in range(len(pts) - 1, 0, -1):
                c = "/".join(pts[:i])
                if c in tracked_dirs:
                    return c
            return None

        ancestors = {deepest_tracked_dir(p) for p in added_paths} - {None}
        rules: dict[str, str] = {}
        for entry in new_scope_raw:
            if any(covers(eo, entry) for eo in old_norm):
                rules[entry] = "a"
            elif entry in changed_s:
                rules[entry] = "b"
            elif entry in ancestors:
                rules[entry] = "c"
            else:
                raise _rerecord_refusal("scope_entry_not_own_work", f"{entry} is outside recorded scope, changed files, and added parents", changes_suffix)

        try:
            own_line_s = {p.decode("utf-8", "surrogateescape") for p in _own_line_paths_bytes(copy, tip, head)}
        except CustodyUnaskedError as exc_own:
            raise _rerecord_refusal(
                "scope_entry_not_own_work",
                "the task's own first-parent line could not be read from the copy, so no entry can be attributed",
                changes_suffix,
            ) from exc_own
        st_unc = _git_bytes(copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none")
        if st_unc.returncode != 0:
            raise _rerecord_refusal("scope_release_strands_work", "git status failed computing uncommitted set", changes_suffix)
        uncommitted_b: set[bytes] = set()
        for _, p_b, o_b in _status_entries_bytes(st_unc.stdout):
            uncommitted_b.add(p_b)
            if o_b:
                uncommitted_b.add(o_b)
        uncommitted_b.update(_flagged_changed_bytes(copy))
        uncommitted_s = {p.decode("utf-8", "surrogateescape") for p in uncommitted_b}

        stranded = sorted(p for p in uncommitted_s if any(covers(eo, p) for eo in old_norm) and not any(covers(e, p) for e in new_scope_raw))
        if stranded:
            raise _rerecord_refusal("scope_release_strands_work", ", ".join(stranded), changes_suffix)

        # Build exact report lines matching old fm_slot_rerecord_scope_verdict
        side = changed_s - own_line_s

        def newly(p: str) -> bool:
            return not any(covers(eo, p) for eo in old_norm)
        report_lines: list[str] = []
        added_entries = [e for e in new_scope_raw if rules[e] in ("b", "c")]
        for e in added_entries:
            report_lines.append(f"added_scope={e} rule={rules[e]}")
        for e in new_scope_raw:
            if rules[e] != "c":
                continue
            breadth = [p for p in tracked_s if covers(e, p) and newly(p)]
            report_lines.append(
                f"rule_c_entry={e} added={len([p for p in added_paths if covers(e, p)])} "
                f"tracked_newly_covered={len(breadth)} untouched={len([p for p in breadth if p not in changed_s])} "
                f"uncommitted_newly_covered={len([p for p in uncommitted_s if covers(e, p) and newly(p)])}"
            )
        report_lines.append(f"added_uncommitted_newly_covered={len({p for p in uncommitted_s for e in added_entries if covers(e, p) and newly(p)})}")
        for e in added_entries:
            cov = [p for p in changed_s if covers(e, p)]
            k = len([p for p in cov if p in side])
            if cov and k == len(cov):
                report_lines.append(f"side_branch_only={e} paths={k}/{len(cov)}")
            elif k:
                report_lines.append(f"side_branch_mixed={e} paths={k}/{len(cov)}")
        for raw_e, norm_e in zip(prior_scope, old_norm):
            if not any(covers(e, norm_e) for e in new_scope_raw):
                report_lines.append(f"released_scope={raw_e}")
        report_lines.append(
            f"scope_split=prior:{len([e for e in new_scope_raw if rules[e] == 'a'])} "
            f"changed:{len([e for e in new_scope_raw if rules[e] == 'b'])} "
            f"ancestor:{len([e for e in new_scope_raw if rules[e] == 'c'])}"
        )

        # Step 6: No-op check (pending audits disable noop in --check mode)
        noop = old_base == new_base and sorted(prior_scope) == sorted(new_scope_raw)
        if req.check_only and pending_audits:
            noop = False

        # Step 7: Proof 3 (journal, backlog close) & Proof 2 (agent stopped)
        jclass, _ = _relaunch_journal_verdict(eff_state / f"{tid}.control-relaunch", tid)
        backlog_close_exists = os.path.lexists(eff_state / f"{tid}.backlog-close")
        stopped_ok, stopped_detail = ports.runtime.is_endpoint_stopped(
            meta.get("backend") or "tmux",
            meta.get("window") or "",
            copy,
            home=eff_home,
        )

        if req.check_only or noop:
            out_lines: list[str] = list(pending_audits) + report_lines
            if noop and not pending_audits:
                out_lines.append(f"rerecord-slot {tid}: already recorded")
            else:
                out_lines.append(f"manifest_sha256={msha}")
                out_lines.append(f"base={old_base} -> {new_base}")
            journal_ok = jclass in ("absent", "complete", "failed-closed", "failed-needs-stopped", "failed-open")
            backlog_proof = "backlog_close_pending" if backlog_close_exists else "ok"
            stopped_proof = "ok" if stopped_ok else "agent_not_proven_stopped"
            would = "pass"
            if not journal_ok:
                would = "refuse:relaunch_unfinished"
            elif launch_proof != "ok":
                would = f"refuse:{launch_proof}"
            elif backlog_close_exists:
                would = "refuse:backlog_close_pending"
            elif not stopped_ok:
                would = "refuse:agent_not_proven_stopped"
            out_lines.extend(
                [
                    f"launch_proof={launch_proof}",
                    f"journal_proof={jclass}",
                    f"backlog_close_proof={backlog_proof}",
                    f"stopped_proof={stopped_proof}",
                ]
            )
            if req.check_only:
                if noop and launch_proof == "ok":
                    would = "already recorded"
                if pending_audits:
                    pend_names = ",".join(pa.split()[0].split("/")[-1] for pa in pending_audits)
                    out_lines.append(
                        f"verdict_basis=pre-reconcile: the proof lines and the base and scope lines describe the current record before reconciliation; run --check again after a write run reconciles {pend_names} to see the verdict it would then reach"
                    )
                    if launch_proof == "ok":
                        would = f"reconcile-pending:{pend_names}"
            out_lines.append(f"write_would={would}")
            if req.check_only and (not noop or pending_audits):
                out_lines.append(f"command: bin/fm-control.sh {tid} rerecord-slot --manifest-sha {msha} --note '<the ruling this carries out>'")
            if reconciled_notes:
                out_lines.append(
                    f"rerecord-slot {tid}: before finding it already recorded, this run reconciled earlier interrupted runs: {', '.join(reconciled_notes)}; no manifest, copy or journal was changed"
                )
            return RepointCopyResult("rerecord-slot", tid, str(copy), branch, "check" if req.check_only else "noop", lines=tuple(out_lines))

        if jclass not in ("absent", "complete", "failed-closed", "failed-needs-stopped", "failed-open"):
            raise _rerecord_refusal(
                "relaunch_unfinished",
                f"relaunch journal at {eff_state / f'{tid}.control-relaunch'} is {jclass} (see fm-relaunch-inflight-journal-recovery in docs/agent-control.md)",
                changes_suffix,
            )
        if backlog_close_exists:
            raise _rerecord_refusal("backlog_close_pending", f"task {tid} has pending {tid}.backlog-close", changes_suffix)
        if not stopped_ok:
            raise _rerecord_refusal("agent_not_proven_stopped", stopped_detail, changes_suffix)

        # Step 8: Validate note and operator digest binding
        if not req.note or not req.note.strip():
            raise _rerecord_refusal("note_required", "a write needs --note (or --note-file)", changes_suffix)
        if not req.manifest_sha or req.manifest_sha != msha:
            raise _rerecord_refusal("manifest_sha_mismatch", f"the manifest sha256 is {msha}, not {req.manifest_sha or 'nothing'}", changes_suffix)

        # Step 9: Stage, verify byte-for-byte outside slot block, archive & atomic audit, rebind, publish, postcheck, commit
        staged_block = f"slot_base_sha={new_base}\n" + "".join(f"slot_owned_path={s}\n" for s in new_scope_raw)
        staged_out: list[bytes] = []
        block_written = False
        for raw_ln in prior_bytes.splitlines(keepends=True):
            if raw_ln.startswith((b"slot_base_sha=", b"slot_owned_path=")):
                if not block_written:
                    staged_out.append(staged_block.encode("utf-8"))
                    block_written = True
                continue
            staged_out.append(raw_ln)
        staged_bytes = b"".join(staged_out)
        if (
            [ln for ln in staged_bytes.splitlines(keepends=True) if not ln.startswith((b"slot_base_sha=", b"slot_owned_path="))]
            != [ln for ln in prior_bytes.splitlines(keepends=True) if not ln.startswith((b"slot_base_sha=", b"slot_owned_path="))]
        ):
            raise _rerecord_refusal("adopt_precheck_failed", "staged record differs outside slot lines", changes_suffix)
        staged_sha = hashlib.sha256(staged_bytes).hexdigest()

        rr_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(rr_dir, 0o700)
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        n = 0
        while True:
            archive_path = rr_dir / f"prior-meta.{stamp}.{prior_sha[:12]}.{n}"
            if not os.path.lexists(archive_path):
                fd_a = os.open(archive_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd_a, "wb") as fh:
                    fh.write(prior_bytes)
                break
            n += 1
        if hashlib.sha256(_read_regular_bytes(archive_path)).hexdigest() != prior_sha:
            raise _rerecord_refusal("archive_unverified", f"archive {archive_path} failed readback verification", changes_suffix)

        audit_body = "\n".join(
            [
                "v1",
                "result=pending",
                f"archive={archive_path}",
                f"task={tid}",
                f"prior_sha256={prior_sha}",
                f"staged_sha256={staged_sha}",
                f"prior_block_sha256={block_sha(prior_bytes)}",
                f"staged_block_sha256={block_sha(staged_bytes)}",
                f"manifest={manifest_ptr}",
                f"manifest_sha256={msha}",
                f"old_base={old_base}",
                f"new_base={new_base}",
                f"head={head}",
                *report_lines,
                f"note={json.dumps(req.note)}",
            ]
        ) + "\n"
        fd_tmp, tmp_aud = tempfile.mkstemp(prefix=".audit.", dir=str(rr_dir))
        os.fchmod(fd_tmp, 0o600)
        with os.fdopen(fd_tmp, "w", encoding="utf-8") as fh:
            fh.write(audit_body)
        n = 0
        while True:
            audit_path = rr_dir / f"{stamp}.{prior_sha[:12]}.{n}.record"
            if not os.path.lexists(audit_path):
                try:
                    os.link(tmp_aud, audit_path)
                    break
                except FileExistsError:
                    pass
            n += 1
        with contextlib.suppress(OSError):
            os.unlink(tmp_aud)

        # Rebind check before publish
        if hashlib.sha256(_read_regular_bytes(mp)).hexdigest() != prior_sha:
            set_audit_result(audit_path, "refused")
            raise _rerecord_refusal("input_changed_during_rerecord", "task record changed before publish", changes_suffix)
        if hashlib.sha256(_read_regular_bytes(mpath)).hexdigest() != msha:
            set_audit_result(audit_path, "refused")
            raise _rerecord_refusal("input_changed_during_rerecord", "manifest changed before publish", changes_suffix)
        if _git(copy, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() != head:
            set_audit_result(audit_path, "refused")
            raise _rerecord_refusal("input_changed_during_rerecord", "copy HEAD moved before publish", changes_suffix)

        _atomic_write_text(mp, staged_bytes.decode("utf-8"), mode=0o600)

        def _rollback_published() -> str:
            _atomic_write_text(mp, _read_regular_bytes(archive_path).decode("utf-8"), mode=0o600)
            set_audit_result(audit_path, "rolled-back")
            return f"this run published task {tid}'s record and then restored the prior record from {archive_path}; the audit record {audit_path} is rolled-back; no manifest, copy or journal was changed"

        # Post-publish verification + live owner re-read + real adoption verdict
        try:
            if hashlib.sha256(_read_regular_bytes(mp)).hexdigest() != staged_sha:
                raise _rerecord_refusal("adopt_postcheck_failed", "published meta digest mismatch", _rollback_published())
            live_m = json.loads(_read_regular_bytes(mpath).decode("utf-8"))
            if hashlib.sha256(_read_regular_bytes(mpath)).hexdigest() != msha:
                raise _rerecord_refusal("adopt_postcheck_failed", "manifest changed after publish", _rollback_published())
            if _git(copy, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() != head:
                raise _rerecord_refusal("adopt_postcheck_failed", "copy HEAD moved after publish", _rollback_published())
            if live_m.get("owner_id") != tid or live_m.get("branch") != branch or live_m.get("lifecycle_state") != "worktree_active":
                raise _rerecord_refusal("adopt_postcheck_failed", f"the live manifest no longer names this task's lease (owner={live_m.get('owner_id')!r})", _rollback_published())
            new_meta = _read_meta(mp)
            new_meta["slot_owned_paths"] = "\n".join(new_scope_raw)
            try:
                _check_slot_adopt(project, copy, tid, branch, new_meta, eff_home, eff_state)
            except CustodyRefusal as exc:
                raise _rerecord_refusal("adopt_postcheck_failed", f"adoption refuses the published record ({exc.rule})", _rollback_published()) from exc
            set_audit_result(audit_path, "published")
        except CustodyRefusal:
            raise
        except Exception as exc:
            raise _rerecord_refusal("adopt_postcheck_failed", str(exc), _rollback_published()) from exc

        added_cnt = sum(1 for ln in report_lines if ln.startswith("added_scope="))
        rel_cnt = sum(1 for ln in report_lines if ln.startswith("released_scope="))
        side_cnt = sum(1 for ln in report_lines if ln.startswith("side_branch_"))
        summary = (
            f"rerecord-slot {tid}: base {old_base} -> {new_base}; scope {len(new_scope_raw)} entries "
            f"({added_cnt} added, {rel_cnt} released, {side_cnt} side-branch); prior record archived at {archive_path}"
        )
        final_lines = [*report_lines, summary]
        if reconciled_notes:
            final_lines.append(
                f"rerecord-slot {tid}: before publishing, this run reconciled earlier interrupted runs: {', '.join(reconciled_notes)}; no manifest, copy or journal was changed"
            )
        return RepointCopyResult(
            mode="rerecord-slot",
            task_id=tid,
            worktree=str(copy),
            branch=branch,
            slot_action="rerecorded",
            lines=tuple(final_lines),
        )


# ---------------------------------------------------------------------------
# Ignored-file classification, SHA-256 preservation, and foreign/nested disposal
# ---------------------------------------------------------------------------


def _graft_generated(copy: Path, entry: str) -> bool:
    if entry == ".ignore":
        p = copy / ".ignore"
        if not p.is_file() or p.is_symlink():
            return False
        with contextlib.suppress(OSError):
            return p.read_bytes() == GRAFT_IGNORE_CONTENT.encode("utf-8")
        return False
    if entry == "graft":
        gd = copy / "graft"
        if not gd.is_dir() or gd.is_symlink():
            return False
        for _, dirnames, filenames in os.walk(gd, followlinks=False):
            if ".git" in dirnames or ".git" in filenames:
                return False
        return True
    return False


def _entry_without_regenerable(copy: Path, rel_entry: str) -> list[str]:
    full = copy / rel_entry
    if os.path.islink(full) or not os.path.isdir(full):
        return [rel_entry]
    if full.name in REGENERABLE_DIR_NAMES:
        return []
    # Check if any regenerable subdir exists beneath full
    has_regen = False
    for _, dirnames, _ in os.walk(full, followlinks=False):
        if any(d in REGENERABLE_DIR_NAMES for d in dirnames):
            has_regen = True
            break
    if not has_regen:
        return [rel_entry]
    out: list[str] = []
    for child in sorted(os.listdir(full)):
        out.extend(_entry_without_regenerable(copy, f"{rel_entry}/{child}"))
    return out


def _regenerable_ignored_entries(copy: Path) -> list[str]:
    """List regenerable ignored directories (node_modules, .venv, etc.) relative to copy."""
    res = _git(copy, "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z")
    if res.returncode != 0:
        raise CustodyUnaskedError(f"cannot list ignored files of {copy}")
    found: list[str] = []
    for raw_entry in res.stdout.split("\0"):
        if not raw_entry:
            continue
        entry = raw_entry.rstrip("/")
        full = copy / entry
        if os.path.islink(full) or not os.path.isdir(full):
            continue
        if full.name in REGENERABLE_DIR_NAMES:
            found.append(entry)
            continue
        for dirpath, dirnames, _ in os.walk(full, followlinks=False):
            matched = [d for d in dirnames if d in REGENERABLE_DIR_NAMES]
            for md in sorted(matched):
                found.append(os.path.relpath(os.path.join(dirpath, md), copy))
            dirnames[:] = [d for d in dirnames if d not in REGENERABLE_DIR_NAMES]
    return found


def preservable_ignored_entries(copy: Path, mode: Literal["default", "all", "releasable", "retained"] = "default") -> list[str]:
    """List non-regenerable ignored paths relative to copy (mirrors teardown_preservable_ignored_z)."""
    res = _git(copy, "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z")
    if res.returncode != 0:
        raise CustodyUnaskedError(f"cannot list ignored files of {copy}")
    results: list[str] = []
    for raw_entry in res.stdout.split("\0"):
        if not raw_entry:
            continue
        entry = raw_entry.rstrip("/")
        if mode in ("all", "retained"):
            if mode == "retained" and (entry in (".claude", ".opencode") or entry.startswith((".claude/", ".opencode/"))):
                results.append(entry)
                continue
            results.extend(_entry_without_regenerable(copy, entry))
            continue
        full = copy / entry
        if os.path.islink(full):
            continue
        if _graft_generated(copy, entry):
            continue
        if entry in (".claude", ".opencode") or entry.startswith((".claude/", ".opencode/")):
            continue
        if entry in ("scripts/hooks/_conformance_manifest.json", ".tac/tmp", ".tac/uv-cache") or entry.startswith((".tac/tmp/", ".tac/uv-cache/")):
            continue
        if entry == ".tac" and full.is_dir():
            for child in sorted(os.listdir(full)):
                cfull = full / child
                if os.path.islink(cfull) or child in ("tmp", "uv-cache"):
                    continue
                if mode == "releasable":
                    results.extend(_entry_without_regenerable(copy, f".tac/{child}"))
                else:
                    results.append(f".tac/{child}")
            continue
        base = os.path.basename(entry)
        if base in SCRATCH_NAMES or base.endswith(".tsbuildinfo"):
            continue
        if mode == "releasable":
            results.extend(_entry_without_regenerable(copy, entry))
        else:
            results.append(entry)
    return results


def _sha256sum_line(sha: str, rel: str) -> str:
    esc = rel.replace("\\", "\\\\").replace("\n", "\\n")
    prefix = "\\" if esc != rel else ""
    return f"{prefix}{sha}  {esc}\n"


def _preserve_parent_safe(
    dest_parent: Path,
    copy: Path,
    removal_roots: Sequence[Path] = (),
    project: Path | None = None,
) -> tuple[bool, str]:
    """Verify dest_parent is not a symlink/non-dir, resolves outside removal_roots, and is writable."""
    if os.path.islink(dest_parent) or (os.path.lexists(dest_parent) and not dest_parent.is_dir()):
        return False, f"preservation directory {dest_parent} is not a real directory"
    probe = dest_parent
    rest = ""
    while not os.path.lexists(probe):
        rest = f"/{probe.name}{rest}"
        parent = probe.parent
        if parent == probe:
            break
        probe = parent
    if not probe.is_dir() or not os.access(probe, os.W_OK | os.X_OK):
        return False, f"preservation directory {dest_parent} cannot be written through {probe}"
    resolved_probe = canonical_dir(probe)
    if resolved_probe is None:
        return False, f"preservation directory {dest_parent} cannot be written through {probe}"
    phys = Path(f"{str(resolved_probe).rstrip('/')}{rest}") if rest else resolved_probe
    eff_roots: list[Path] = []
    if project is None or not same_path(copy, project):
        eff_roots.append(copy)
    eff_roots.extend(removal_roots)
    for rr in eff_roots:
        if not os.path.lexists(rr):
            continue
        rr_c = canonical_dir(rr) or Path(normalize_nonexistent_path(rr))
        if is_at_or_under(phys, rr_c):
            return False, f"preservation directory {dest_parent} resolves inside removal root {rr}, which this teardown removes"
    return True, ""


def _read_existing_preserve_sums(dest_dir: Path) -> set[tuple[str, str]]:
    """Best-effort existing regular-file entries under dest_dir/files."""
    sums: set[tuple[str, str]] = set()
    files_root = dest_dir / "files"
    if not files_root.is_dir():
        return sums
    for dp, _, fns in os.walk(files_root, followlinks=False):
        for fn in fns:
            fp = Path(dp) / fn
            if fp.is_file() and not fp.is_symlink():
                rel = os.path.relpath(str(fp), str(files_root))
                sums.add((rel, hashlib.sha256(fp.read_bytes()).hexdigest()))
    return sums


def preserve_ignored_with_sha256(
    copy: Path,
    dest_dir: Path,
    entries: Sequence[str],
    *,
    verify_against_source: bool = True,
) -> tuple[Path, list[tuple[str, str]]]:
    """Copy non-regenerable ignored entries via cp -RPp into dest_dir/files with SHA256SUMS."""
    if not entries:
        return dest_dir, []
    files_root = dest_dir / "files"
    meta_root = dest_dir / "meta"
    files_root.mkdir(parents=True, exist_ok=True)
    meta_root.mkdir(parents=True, exist_ok=True)
    (meta_root / "copy-path").write_text(f"{copy}\n", encoding="utf-8")

    norm_entries: list[str] = []
    for rel in entries:
        rel_norm = rel[:-1] if len(rel) > 1 and rel.endswith("/") else rel
        if not rel_norm or rel_norm.startswith("/") or ".." in Path(rel_norm).parts:
            # fm-guard: nested-copy-ignored-bytes-preserved
            raise CustodyRefusal(
                "nested-copy-ignored-bytes-preserved",
                "unsafe-rel-path",
                f"unsafe relative ignored path {rel!r} in {copy}",
            )
        norm_entries.append(rel_norm)

    for rel_norm in norm_entries:
        src = copy / rel_norm
        try:
            os.lstat(src)
        except OSError as exc:
            # fm-guard: nested-copy-ignored-bytes-preserved
            raise CustodyRefusal(
                "nested-copy-ignored-bytes-preserved",
                "source-unreadable",
                f"cannot read ignored source {src}: {exc}",
            ) from exc
        dst = files_root / rel_norm
        if os.path.lexists(dst):
            if os.path.isdir(dst) and not os.path.islink(dst):
                shutil.rmtree(dst)
            else:
                dst.unlink()
        dst.parent.mkdir(parents=True, exist_ok=True)
        cp_res = subprocess.run(["cp", "-RPp", str(src), str(dst)], capture_output=True, text=True)
        if cp_res.returncode != 0:
            # fm-guard: nested-copy-ignored-bytes-preserved
            raise CustodyRefusal(
                "nested-copy-ignored-bytes-preserved",
                "copy-failed",
                f"cannot copy ignored entry {rel_norm} from {copy}: {cp_res.stderr.strip() or f'exit {cp_res.returncode}'}",
            )

    if verify_against_source:
        seen_rels: set[str] = set()
        for rel_norm in norm_entries:
            src = copy / rel_norm
            try:
                st = os.lstat(src)
            except OSError as exc:
                # fm-guard: nested-copy-ignored-bytes-preserved
                raise CustodyRefusal(
                    "nested-copy-ignored-bytes-preserved",
                    "source-unreadable",
                    f"cannot read ignored source {src}: {exc}",
                ) from exc
            if stat.S_ISLNK(st.st_mode) or stat.S_ISFIFO(st.st_mode) or stat.S_ISREG(st.st_mode):
                rel_list = [rel_norm]
            elif stat.S_ISDIR(st.st_mode):
                rel_list = []
                for dirpath, _, filenames in os.walk(src, followlinks=False):
                    for fn in sorted(filenames):
                        rel_list.append(os.path.relpath(os.path.join(dirpath, fn), copy))
            else:
                continue
            for frel in rel_list:
                if frel in seen_rels:
                    continue
                seen_rels.add(frel)
                fsrc = copy / frel
                fdst = files_root / frel
                try:
                    fst = os.lstat(fsrc)
                except OSError as exc:
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "source-unreadable",
                        f"cannot read ignored source {fsrc}: {exc}",
                    ) from exc
                if stat.S_ISLNK(fst.st_mode):
                    target = os.readlink(fsrc)
                    if not os.path.islink(fdst) or os.readlink(fdst) != target:
                        raise CustodyRefusal(
                            "nested-copy-ignored-bytes-preserved",
                            "checksum-mismatch",
                            f"preserved symlink mismatch for {frel} from {copy}",
                        )
                    continue
                if stat.S_ISFIFO(fst.st_mode):
                    if not os.path.lexists(fdst) or not stat.S_ISFIFO(os.lstat(fdst).st_mode):
                        raise CustodyRefusal(
                            "nested-copy-ignored-bytes-preserved",
                            "checksum-mismatch",
                            f"preserved FIFO mismatch for {frel} from {copy}",
                        )
                    continue
                if not stat.S_ISREG(fst.st_mode):
                    continue
                try:
                    dst_st = os.lstat(fdst)
                except OSError as exc:
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "checksum-mismatch",
                        f"preserved copy missing for {frel} from {copy}: {exc}",
                    ) from exc
                if not stat.S_ISREG(dst_st.st_mode):
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "checksum-mismatch",
                        f"preserved copy type mismatch for {frel} from {copy}",
                    )
                try:
                    src_sha = hashlib.sha256(fsrc.read_bytes()).hexdigest()
                    dst_sha = hashlib.sha256(fdst.read_bytes()).hexdigest()
                except OSError as exc:
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "checksum-mismatch",
                        f"preserved copy unreadable for {frel} from {copy}: {exc}",
                    ) from exc
                if src_sha != dst_sha:
                    # fm-guard: nested-copy-ignored-bytes-preserved
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "checksum-mismatch",
                        f"preserved copy mismatch for {frel} from {copy}",
                    )

    manifest_rows: list[tuple[str, str]] = []
    file_rels: list[str] = []
    for dirpath, _, filenames in os.walk(files_root, followlinks=False):
        for fn in filenames:
            fp = Path(dirpath) / fn
            try:
                st = os.lstat(fp)
            except OSError as exc:
                raise CustodyRefusal(
                    "nested-copy-ignored-bytes-preserved",
                    "checksum-mismatch",
                    f"preserved file unreadable {fp}: {exc}",
                ) from exc
            if stat.S_ISREG(st.st_mode):
                file_rels.append(os.path.relpath(str(fp), str(files_root)))
    for frel in sorted(file_rels):
        fp = files_root / frel
        try:
            digest = hashlib.sha256(fp.read_bytes()).hexdigest()
        except OSError as exc:
            raise CustodyRefusal(
                "nested-copy-ignored-bytes-preserved",
                "checksum-mismatch",
                f"preserved file unreadable {fp}: {exc}",
            ) from exc
        manifest_rows.append((digest, frel))

    sums_text = "".join(_sha256sum_line(sha, rel) for sha, rel in manifest_rows)
    _atomic_write_text(meta_root / "SHA256SUMS", sums_text)
    return dest_dir, manifest_rows


def _preserve_ignored_tree_digest(files_root: Path) -> str:
    """Order-independent canonical tree description matching teardown_preserve_tree."""
    lines: list[str] = []
    if not files_root.is_dir():
        return ""
    for dp, dns, fns in os.walk(files_root, followlinks=False):
        for dn in dns:
            p = Path(dp) / dn
            rel = "./" + os.path.relpath(str(p), str(files_root))
            if os.path.islink(p):
                lines.append(f"l {os.readlink(p)} {rel}")
            else:
                lines.append(f"d - {rel}")
        for fn in fns:
            p = Path(dp) / fn
            rel = "./" + os.path.relpath(str(p), str(files_root))
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                lines.append(f"l {os.readlink(p)} {rel}")
            elif stat.S_ISREG(st.st_mode):
                lines.append(f"f {hashlib.sha256(p.read_bytes()).hexdigest()} {rel}")
            else:
                lines.append(f"o - {rel}")
    return "\n".join(sorted(lines))


def _preserve_ignored_safe(
    copy: Path,
    dest_parent: Path,
    entries: Sequence[str],
    *,
    hash_len: int = 64,
    run_dir: Path | None = None,
    removal_roots: Sequence[Path] = (),
    project: Path | None = None,
    verify_against_source: bool = True,
) -> Path:
    """Stage SHA-256 preserved ignored files and publish collision-safely into dest_parent."""
    if not entries:
        return dest_parent
    cp = canonical_dir(copy) or copy
    safe_ok, safe_err = _preserve_parent_safe(dest_parent, cp, removal_roots=removal_roots, project=project)
    if not safe_ok:
        # fm-guard: nested-copy-ignored-bytes-preserved
        raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "unsafe-preserve-parent", safe_err)
    h = hashlib.sha256(str(cp).encode("utf-8")).hexdigest()[:hash_len]
    dest = dest_parent / h
    dest_parent.mkdir(parents=True, exist_ok=True)
    eff_run = run_dir or (Path(os.environ["FM_TEARDOWN_RUN_DIR"]) if os.environ.get("FM_TEARDOWN_RUN_DIR") else None)
    use_run = False
    if eff_run is not None and eff_run.is_dir():
        with contextlib.suppress(OSError):
            use_run = os.stat(eff_run).st_dev == os.stat(dest_parent).st_dev
    stage = (eff_run / f"ignored-{h}.{os.getpid()}") if use_run and eff_run is not None else (dest_parent / f".staging-{h}.{os.getpid()}")
    if os.path.lexists(stage):
        shutil.rmtree(stage)
    try:
        preserve_ignored_with_sha256(cp, stage, entries, verify_against_source=verify_against_source)
        if os.path.lexists(dest):
            if (
                os.path.isdir(dest)
                and not os.path.islink(dest)
                and os.path.isfile(dest / "meta" / "copy-path")
                and (dest / "meta" / "copy-path").read_bytes() == (stage / "meta" / "copy-path").read_bytes()
                and _preserve_ignored_tree_digest(dest / "files") == _preserve_ignored_tree_digest(stage / "files")
            ):
                shutil.rmtree(stage, ignore_errors=True)
                return dest
            n = 2
            while os.path.lexists(dest_parent / f"{h}.next{n}"):
                n += 1
            suffix = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + f".{os.getpid()}.{n}"
            dest = dest_parent / f"{h}.{suffix}"
        os.replace(stage, dest)
        return dest
    except Exception:
        shutil.rmtree(stage, ignore_errors=True)
        raise


def _registrations_readable(repo_or_slot: Path) -> tuple[bool, str]:
    """Fail-closed check of <common-dir>/worktrees/* and gitdir before `git worktree list`."""
    cdir = _git(repo_or_slot, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if cdir.returncode != 0 or not cdir.stdout.strip():
        return False, ""
    common = cdir.stdout.strip()
    store = Path(common) / "worktrees"
    if not os.path.lexists(store):
        return True, ""
    if os.path.islink(store) and not os.path.exists(store):
        return False, str(store)
    if not store.is_dir() or not os.access(store, os.R_OK | os.X_OK):
        return False, str(store)
    try:
        entries = sorted(os.listdir(store))
    except OSError:
        return False, str(store)
    for name in entries:
        ep = store / name
        if os.path.islink(ep) and not os.path.exists(ep):
            return False, str(ep)
        if not ep.is_dir():
            continue
        if not os.access(ep, os.R_OK | os.X_OK):
            return False, str(ep)
        gd = ep / "gitdir"
        if os.path.islink(gd) and not os.path.exists(gd):
            return False, str(gd)
        if os.path.lexists(gd) and (not os.access(gd, os.R_OK) or (gd.is_file() and not _readable_regular_file(gd))):
            return False, str(gd)
    return True, ""


def _readable_regular_file(path: Path) -> bool:
    try:
        with open(path, "rb") as fh:
            fh.read(1)
        return True
    except OSError:
        return False


class _UnreadableRegistrationError(CustodyUnaskedError):
    """Carries the unreadable worktree registration path discovered before git worktree list."""

    def __init__(self, msg: str, registration_path: str = "") -> None:
        super().__init__(msg)
        self.registration_path = registration_path


def _find_registered_nested_copies(slot: Path) -> list[Path]:
    """List canonical registered linked worktrees strictly inside slot."""
    real_slot = canonical_dir(slot)
    if real_slot is None:
        return []
    ok_reg, unreg = _registrations_readable(real_slot)
    if not ok_reg:
        raise _UnreadableRegistrationError(
            f"worktree registration {unreg or real_slot} cannot be read",
            unreg,
        )
    res = _git(real_slot, "worktree", "list", "--porcelain", "-z")
    if res.returncode != 0:
        raise CustodyUnaskedError(f"cannot list registered worktrees of {real_slot}")
    copies: list[Path] = []
    for tok in res.stdout.split("\0"):
        if not tok.startswith("worktree "):
            continue
        cand = canonical_dir(tok[9:]) or Path(normalize_nonexistent_path(tok[9:]))
        if is_strict_subpath(cand, real_slot):
            copies.append(cand)
    return copies


def _read_vernant_creation_lock(copy: Path) -> tuple[str, int | None, Path | None]:
    """Return ('absent'|'vernant'|'other'|'unreadable', launcher_pid, lock_file)."""
    git_file = copy / ".git"
    if not git_file.is_file() or git_file.is_symlink():
        return "unreadable", None, None
    gdir_res = _git(copy, "rev-parse", "--absolute-git-dir")
    if gdir_res.returncode != 0 or not gdir_res.stdout.strip():
        return "unreadable", None, None
    lock_file = Path(gdir_res.stdout.strip()) / "locked"
    if not os.path.lexists(lock_file):
        return "absent", None, None
    if lock_file.is_symlink() or not lock_file.is_file():
        return "unreadable", None, lock_file
    try:
        text = lock_file.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return "unreadable", None, lock_file
    parts = text.split()
    if (
        len(parts) == 3
        and parts[0] == "vernant-session-active"
        and parts[1].startswith("owner=")
        and len(parts[1]) > 6
        and parts[2].startswith("launcher=")
    ):
        pid_s = parts[2][len("launcher=") :]
        if pid_s.isdigit() and not pid_s.startswith("0"):
            return "vernant", int(pid_s), lock_file
    return "other", None, lock_file


# ---------------------------------------------------------------------------
# Entry Point 5: release_task (teardown prepare & finalize + by-path)
# ---------------------------------------------------------------------------


def _registered_lanes_under_roots(
    roots: Sequence[Path],
    *,
    project: Path | None = None,
    home: Path | None = None,
    state_dir: Path | None = None,
) -> list[str]:
    """Collect canonical registered linked worktrees strictly beneath roots from relevant clones."""
    root_strs = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
    if not root_strs:
        return []
    sources: list[Path] = []
    seen: set[str] = set()

    def _add_src(p: Path | str | None) -> None:
        if not p:
            return
        rp = canonical_dir(p)
        if rp is None:
            return
        sr = str(rp)
        if sr in seen:
            return
        seen.add(sr)
        if _git(rp, "rev-parse", "--show-toplevel").returncode == 0:
            sources.append(rp)

    for r in roots:
        _add_src(r)
    _add_src(project)
    if home is not None and state_dir is not None:
        inv = enumerate_local_homes(home, state_dir, tolerant=False)
        if not inv.complete:
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal(
                "teardown-process-reap-custody",
                "incomplete-home-inventory",
                f"REFUSED: {'; '.join(inv.notes)}; nothing was changed",
                raw_verbatim=f"REFUSED: {'; '.join(inv.notes)}; nothing was changed",
            )
        for _h, _t, _m, fields in inv.records:
            _add_src(fields.get("project"))

    lanes: list[str] = []
    for src in sources:
        wt_res = _git(src, "worktree", "list", "--porcelain")
        if wt_res.returncode != 0:
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal(
                "teardown-process-reap-custody",
                "worktree-registry-unreadable",
                f"REFUSED: worktree registration in {src} could not be read; nothing was signalled",
            )
        for ln in wt_res.stdout.splitlines():
            if not ln.startswith("worktree "):
                continue
            raw_lane = ln[9:].strip()
            canon_lane = str(canonical_dir(raw_lane) or normalize_nonexistent_path(raw_lane))
            if not canon_lane:
                continue
            if any(is_strict_subpath(canon_lane, rs) for rs in root_strs):
                lanes.append(canon_lane)
    return list(dict.fromkeys(lanes))


def _nested_lane_for_path(scan_root: str, raw_path: str, registered_lanes: Sequence[str]) -> tuple[bool, str]:
    """Return (ok, lane_path_or_empty) classifying nested linked worktree holding raw_path beneath scan_root."""
    clean_p = raw_path[:-10] if raw_path.endswith(" (deleted)") else raw_path
    for lane in registered_lanes:
        if is_at_or_under(clean_p, lane):
            return True, lane
    cur = clean_p
    while not os.path.isdir(cur):
        if same_path(cur, scan_root):
            return True, ""
        if not is_strict_subpath(cur, scan_root):
            return False, ""
        cur = str(Path(cur).parent)
    while True:
        top_res = _git(cur, "rev-parse", "--show-toplevel")
        if top_res.returncode != 0 or not top_res.stdout.strip():
            if _git(scan_root, "rev-parse", "--show-toplevel").returncode == 0:
                return False, ""
            return True, ""
        top_c = canonical_dir(top_res.stdout.strip())
        if top_c is None:
            return False, ""
        top_s = str(top_c)
        if not is_strict_subpath(top_s, scan_root):
            return True, ""
        gd = _git(top_c, "rev-parse", "--path-format=absolute", "--git-dir")
        cd = _git(top_c, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if gd.returncode != 0 or cd.returncode != 0:
            return False, ""
        g_real = canonical_dir(gd.stdout.strip())
        c_real = canonical_dir(cd.stdout.strip())
        if g_real is None or c_real is None:
            return False, ""
        if not same_path(g_real, c_real):
            return True, top_s
        cur = str(top_c.parent)


def _prove_proc_descends_from_anchor_or_owned(
    pid: int,
    endpoint: EndpointAnchor,
    parent_map: dict[int, int],
    ports: CustodyPorts,
    owned_pid_map: dict[int, str],
) -> bool:
    ep_pid = endpoint.shell_pid if endpoint.state == "proven" else None
    ep_ident = endpoint.birth_identity if endpoint.state == "proven" else None
    cur_pid: int | None = pid
    hops = 0
    while cur_pid is not None and cur_pid > 1 and hops < 64:
        if ep_pid is not None and endpoint.state == "proven" and cur_pid == ep_pid:
            if ep_ident is None or isinstance(ports.runtime, FakeRuntimeAdapter):
                return True
            return _query_pid_identity(ep_pid) == ep_ident
        if cur_pid in owned_pid_map:
            if isinstance(ports.runtime, FakeRuntimeAdapter):
                return True
            return _query_pid_identity(cur_pid) == owned_pid_map[cur_pid]
        cur_pid = parent_map.get(cur_pid)
        hops += 1
    return False


def _collect_own_root_anchors(
    roots: Sequence[Path],
    endpoint: EndpointAnchor,
    ports: CustodyPorts,
    *,
    already_owned: Sequence[tuple[int, str]] = (),
) -> tuple[list[tuple[int, str, str]], dict[int, int]]:
    """Collect [(pid, birth_identity, exact_root_cwd), ...] for Fix 2 owned processes at roots."""
    clean_roots = [canonical_dir(r) for r in roots if r and Path(r).exists()]
    clean_roots = [r for r in clean_roots if r is not None]
    if not clean_roots:
        return [], {}
    try:
        entries = list(ports.runtime.process_snapshot(clean_roots, include_open_files=False))
    except CustodyUnaskedError:
        return [], {}
    parent_map: dict[int, int] = {}
    if hasattr(ports.runtime, "parent_map"):
        with contextlib.suppress(CustodyUnaskedError):
            parent_map = dict(ports.runtime.parent_map())
    for e in entries:
        if e.ppid is not None:
            parent_map.setdefault(e.pid, e.ppid)
    owned_pid_map = {int(p): str(i) for p, i in already_owned if int(p) > 0 and i}
    anchors: list[tuple[int, str, str]] = []
    root_strs = [str(r) for r in clean_roots]
    for ent in entries:
        if ent.pid == os.getpid() or ent.comm in SYSTEM_INDEXER_COMMS:
            continue
        if not ent.cwd or not ent.birth_identity:
            continue
        if not any(same_path(ent.cwd, r) for r in root_strs):
            continue
        if (ent.pid, ent.birth_identity) in {(int(p), str(i)) for p, i in already_owned} or _prove_proc_descends_from_anchor_or_owned(
            ent.pid, endpoint, parent_map, ports, owned_pid_map
        ):
            anchors.append((ent.pid, ent.birth_identity, ent.cwd))
            owned_pid_map[ent.pid] = ent.birth_identity
    return anchors, parent_map


def _prove_pid_descends_from_own_anchors(
    pid: int,
    own_anchors: Sequence[tuple[int, str, str]],
    parent_map: dict[int, int],
    ports: CustodyPorts,
) -> tuple[str, int, str] | None:
    """Return (own_cwd, anchor_pid, anchor_identity) if pid equals or descends from own_anchors."""
    if not own_anchors:
        return None
    anchor_map = {ap: (acwd, aident) for ap, aident, acwd in own_anchors}
    cur_pid: int | None = pid
    hops = 0
    while cur_pid is not None and cur_pid > 1 and hops < 64:
        if cur_pid in anchor_map:
            acwd, aident = anchor_map[cur_pid]
            if isinstance(ports.runtime, FakeRuntimeAdapter) or _query_pid_identity(cur_pid) == aident:
                return acwd, cur_pid, aident
            return None
        cur_pid = parent_map.get(cur_pid)
        hops += 1
    return None


def _prove_process_custody_ancestry(
    roots: Sequence[Path],
    endpoint: EndpointAnchor | Callable[[], EndpointAnchor],
    ports: CustodyPorts,
    *,
    task_id: str = "",
    project: Path | None = None,
    home: Path | None = None,
    state_dir: Path | None = None,
    already_owned: Sequence[tuple[int, str]] = (),
    ignore_nested_queued: set[tuple[int, str]] = frozenset(),  # type: ignore[assignment]
    ignore_pids: set[int] = frozenset(),  # type: ignore[assignment]
) -> tuple[list[ProcessEntry], list[tuple[ProcessEntry, str]]]:
    """Classify all processes under roots using #464 parent-chain + birth identity.

    A cwd at a root is only where to look, NEVER proof of ownership: only processes
    whose parent chain reaches the proven endpoint shell (with verified birth identity)
    or an already-proved process are owned. Nested worktree lanes, descendant cwds, and
    unreadable/recycled/ancestorless processes fail closed with verbatim refusals.
    """
    registered_lanes = _registered_lanes_under_roots(roots, project=project, home=home, state_dir=state_dir)
    try:
        entries = list(ports.runtime.process_snapshot(roots, include_open_files=False))
    except CustodyUnaskedError as exc:
        root_lbl = str(roots[0]) if roots else ""
        tid_lbl = task_id or "task"
        exc_s = str(exc)
        reason_tok = "lsof failed" if "lsof" in exc_s.lower() else exc_s
        detail_s = "" if reason_tok == exc_s else f" ({exc_s})"
        msg_snap = f"REFUSED: cannot prove every process under {root_lbl} belongs to {tid_lbl} ({reason_tok}); nothing was signalled{detail_s}"
        # fm-guard: teardown-process-reap-custody
        raise CustodyRefusal(
            "teardown-process-reap-custody",
            "process-snapshot-unreadable",
            msg_snap,
            raw_verbatim=msg_snap,
        ) from exc

    if not entries:
        if not callable(endpoint) and endpoint.state == "ambiguous":
            tid_lbl = task_id or "task"
            msg_amb = (
                f"REFUSED: endpoint anchor for {tid_lbl} is ambiguous ({endpoint.note}); "
                "preserving endpoint and worktree without signalling."
            )
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal(
                "teardown-process-reap-custody",
                "ambiguous-endpoint-anchor",
                msg_amb,
                raw_verbatim=msg_amb,
            )
        return [], []

    endpoint = endpoint() if callable(endpoint) else endpoint

    parent_map: dict[int, int] = {}
    if hasattr(ports.runtime, "parent_map"):
        with contextlib.suppress(CustodyUnaskedError):
            parent_map = dict(ports.runtime.parent_map())
    for e in entries:
        if e.ppid is not None:
            parent_map.setdefault(e.pid, e.ppid)

    root_strs = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
    ep_pid = endpoint.shell_pid if endpoint.state == "proven" else None
    ep_ident = endpoint.birth_identity if endpoint.state == "proven" else None
    owned_set = {(int(p), str(i)) for p, i in already_owned if int(p) > 0 and i}
    owned_pid_map = {p: i for p, i in owned_set}
    tid_label = task_id or "task"

    owned: list[ProcessEntry] = []
    foreign: list[tuple[ProcessEntry, str]] = []

    for ent in entries:
        if ent.pid == os.getpid() or (ignore_pids and ent.pid in ignore_pids):
            continue
        if ent.comm in SYSTEM_INDEXER_COMMS:
            continue
        raw_path = ent.cwd or ent.held_path or ""
        matching_roots = [r for r in root_strs if raw_path and is_at_or_under(raw_path[:-10] if raw_path.endswith(" (deleted)") else raw_path, r)]
        scan_root = max(matching_roots, key=len) if matching_roots else (root_strs[0] if root_strs else "")

        lane_ok, lane = _nested_lane_for_path(scan_root, raw_path, registered_lanes) if scan_root and raw_path else (True, "")
        if not lane_ok:
            msg = f"REFUSED: git could not classify the worktree holding process {ent.pid}'s cwd ({raw_path}); preserving it and task {tid_label} without signalling."
            foreign.append((ent, msg))
            continue
        is_nested_lane = bool(lane and not any(same_path(lane, r) for r in root_strs))
        at_root = bool(ent.cwd and any(same_path(ent.cwd, r) for r in root_strs))
        if (is_nested_lane or not at_root) and ignore_nested_queued and ent.birth_identity and (ent.pid, ent.birth_identity) in ignore_nested_queued:
            continue
        if is_nested_lane:
            ident_s = ent.birth_identity or "identity unavailable"
            msg = (
                f"REFUSED: process {ent.pid} ({ident_s}) matched path {raw_path} inside registered nested worktree lane {lane}, "
                f"whose ownership by {tid_label} is not proven; preserving it and task {tid_label} without signalling."
            )
            foreign.append((ent, msg))
            continue

        if not at_root:
            ident_s = ent.birth_identity or "identity unavailable"
            msg = (
                f"REFUSED: process {ent.pid} ({ident_s}) matched path {raw_path} beneath scan root {scan_root}, "
                f"whose ownership by {tid_label} is not proven; preserving it and task {tid_label} without signalling."
            )
            foreign.append((ent, msg))
            continue

        if ent.birth_identity is None:
            if not _pid_alive(ent.pid):
                continue
            msg = (
                f"REFUSED: process {ent.pid} has its cwd at {scan_root} but no readable birth identity, "
                f"so its ownership by {tid_label} cannot be proven; preserving it and task {tid_label} without signalling."
            )
            foreign.append((ent, msg))
            continue

        # Accept exact previously-proven identity or ancestry descending from endpoint shell / previously-proven ancestor
        is_owned = False
        if (ent.pid, ent.birth_identity) in owned_set:
            is_owned = True
        else:
            cur_pid: int | None = ent.pid
            hops = 0
            while cur_pid is not None and cur_pid > 1 and hops < 64:
                if ep_pid is not None and endpoint.state == "proven" and cur_pid == ep_pid:
                    if ep_ident is None or isinstance(ports.runtime, FakeRuntimeAdapter):
                        is_owned = True
                    else:
                        cur_ep_ident = _query_pid_identity(ep_pid)
                        is_owned = (cur_ep_ident == ep_ident)
                    break
                if cur_pid in owned_pid_map:
                    if isinstance(ports.runtime, FakeRuntimeAdapter):
                        is_owned = True
                    else:
                        is_owned = (_query_pid_identity(cur_pid) == owned_pid_map[cur_pid])
                    break
                cur_pid = parent_map.get(cur_pid)
                hops += 1

        if is_owned:
            owned.append(ent)
        elif (ep_pid is None or endpoint.state != "proven") and not owned_set:
            msg = (
                f"REFUSED: process {ent.pid} ({ent.birth_identity}, {ent.comm}) has its cwd at {scan_root}, "
                f"but nothing proves it belongs to {tid_label}: endpoint anchor is {endpoint.state} ({endpoint.note})."
            )
            foreign.append((ent, msg))
        else:
            msg = (
                f"REFUSED: process {ent.pid} ({ent.birth_identity}, {ent.comm}) has its cwd at {scan_root}, "
                f"but nothing proves it belongs to {tid_label}: it does not descend from pane shell {ep_pid if ep_pid is not None else endpoint.state}."
            )
            foreign.append((ent, msg))

    return owned, foreign


def _assert_process_audit_writable(state_dir: Path, task_id: str, sample_pid: int) -> None:
    """Verify state/<id>.teardown-processes can be safely created/appended BEFORE closing endpoints or signalling."""
    record = state_dir / f"{task_id}.teardown-processes"
    if os.path.lexists(record):
        if os.path.islink(record) or not record.is_file() or not os.access(record, os.W_OK):
            msg = f"REFUSED: cannot durably record leaked process {sample_pid} identity for {task_id}; preserving the worktree/tasktmp without signalling it."
            # fm-guard: signal-only-recorded-process
            raise CustodyRefusal("signal-only-recorded-process", "unsafe-audit-record", msg, raw_verbatim=msg)
    elif not state_dir.is_dir() or os.path.islink(state_dir) or not os.access(state_dir, os.W_OK):
        msg = f"REFUSED: cannot durably record leaked process {sample_pid} identity for {task_id}; preserving the worktree/tasktmp without signalling it."
        # fm-guard: signal-only-recorded-process
        raise CustodyRefusal("signal-only-recorded-process", "unwritable-audit-dir", msg, raw_verbatim=msg)


def _audit_and_reap_processes(
    state_dir: Path,
    task_id: str,
    targets: Sequence[ProcessEntry],
    ports: CustodyPorts,
) -> list[int]:
    """Record SHA-256 cmdline audit to state/<id>.teardown-processes before signalling TERM -> KILL."""
    if not targets:
        return []
    record = state_dir / f"{task_id}.teardown-processes"
    _assert_process_audit_writable(state_dir, task_id, targets[0].pid)

    def _append_audit_row(proc: ProcessEntry, sig_name: str, fields: tuple[str, str, str, str]) -> None:
        exe, start_s, sha, _ = fields
        cwd_s = proc.cwd or proc.held_path or "-"
        epoch = str(ports.clock())
        row = "\t".join(
            _printf_q(x)
            for x in (epoch, sig_name, str(proc.pid), proc.birth_identity or "", exe, start_s, cwd_s, cwd_s, f"cmdline-sha256={sha}")
        ) + "\n"
        try:
            fd = os.open(record, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0), 0o600)
            try:
                os.write(fd, row.encode("utf-8"))
            finally:
                os.close(fd)
        except OSError as exc:
            msg = f"REFUSED: cannot durably record leaked process {proc.pid} identity for {task_id}: {exc}; preserving the worktree/tasktmp without signalling it."
            # fm-guard: signal-only-recorded-process
            raise CustodyRefusal("signal-only-recorded-process", "audit-write-failed", msg, raw_verbatim=msg) from exc

    def _collect_or_refuse(proc: ProcessEntry) -> tuple[str, str, str, str] | None:
        if isinstance(ports.runtime, FakeRuntimeAdapter):
            sha = proc.cmdline_sha256 or hashlib.sha256(proc.comm.encode("utf-8")).hexdigest()
            return proc.comm, str(ports.clock()), sha, proc.comm
        try:
            return _collect_proc_audit_fields(proc.pid, proc.birth_identity or "", proc.comm)
        except _AuditCollectionError as exc:
            msg = f"REFUSED: cannot durably record leaked process {proc.pid} identity for {task_id} ({exc}); preserving the worktree/tasktmp without signalling it."
            # fm-guard: signal-only-recorded-process
            raise CustodyRefusal("signal-only-recorded-process", "audit-collection-failed", msg, raw_verbatim=msg) from exc

    reaped: list[int] = []
    surviving_targets: list[ProcessEntry] = []
    print(f"teardown: reaping leaked worktree process(es) for {task_id}: {' '.join(str(t.pid) for t in targets)}", file=sys.stderr)
    for proc in targets:
        if not proc.birth_identity:
            continue
        cur_ident = _query_pid_identity(proc.pid)
        if cur_ident is not None and cur_ident != proc.birth_identity:
            continue
        fields = _collect_or_refuse(proc)
        if fields is None:
            continue
        _append_audit_row(proc, "TERM", fields)
        cur_ident2 = _query_pid_identity(proc.pid)
        if cur_ident2 is not None and cur_ident2 != proc.birth_identity:
            continue
        with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
            os.kill(proc.pid, signal.SIGTERM)
            reaped.append(proc.pid)
            surviving_targets.append(proc)

    if surviving_targets:
        deadline = time.monotonic() + float(os.environ.get("FM_TEARDOWN_TERM_WAIT", "1.5"))
        still: list[ProcessEntry] = []
        for proc in surviving_targets:
            while time.monotonic() < deadline and _pid_alive(proc.pid):
                cur_ident = _query_pid_identity(proc.pid)
                if cur_ident is not None and cur_ident != proc.birth_identity:
                    break
                time.sleep(0.05)
            cur_ident = _query_pid_identity(proc.pid)
            if _pid_alive(proc.pid) and (cur_ident is None or cur_ident == proc.birth_identity):
                still.append(proc)
        if still:
            print(f"teardown: force-killing leaked worktree process(es) for {task_id}: {' '.join(str(p.pid) for p in still)}", file=sys.stderr)
            for proc in still:
                cur_ident = _query_pid_identity(proc.pid)
                if cur_ident is not None and proc.birth_identity and cur_ident != proc.birth_identity:
                    continue
                fields = _collect_or_refuse(proc)
                if fields is None:
                    continue
                _append_audit_row(proc, "KILL", fields)
                cur_ident2 = _query_pid_identity(proc.pid)
                if cur_ident2 is not None and cur_ident2 != proc.birth_identity:
                    continue
                with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                    os.kill(proc.pid, signal.SIGKILL)
    return reaped


def prove_worktree_processes(
    roots: Sequence[Path],
    endpoint: EndpointAnchor,
    *,
    task_id: str = "",
    project: Path | None = None,
    home: Path | None = None,
    state_dir: Path | None = None,
    ports: CustodyPorts | None = None,
) -> tuple[list[ProcessEntry], list[tuple[ProcessEntry, str]]]:
    """Classify processes under `roots` using #464 parent-chain ancestry + birth identity."""
    eff_ports = ports or CustodyPorts.production()
    return _prove_process_custody_ancestry(
        roots,
        endpoint,
        eff_ports,
        task_id=task_id,
        project=project,
        home=home,
        state_dir=state_dir,
    )


def reap_worktree_processes(
    roots: Sequence[Path],
    endpoint: EndpointAnchor,
    *,
    task_id: str,
    state_dir: Path,
    project: Path | None = None,
    home: Path | None = None,
    ports: CustodyPorts | None = None,
) -> list[int]:
    """Prove ownership and durably audit/reap processes under `roots`, refusing unproved processes."""
    eff_ports = ports or CustodyPorts.production()
    owned, foreign_hits = _prove_process_custody_ancestry(
        roots,
        endpoint,
        eff_ports,
        task_id=task_id,
        project=project,
        home=home,
        state_dir=state_dir,
    )
    if foreign_hits:
        _fp, msg = foreign_hits[0]
        # fm-guard: teardown-process-reap-custody
        raise CustodyRefusal("teardown-process-reap-custody", "unproved-process", msg, raw_verbatim=msg)
    return _audit_and_reap_processes(state_dir, task_id, owned, eff_ports)


_PRESERVATION_GUARD = "FM-TEARDOWN-PRESERVATION"
_RETAINED_REASON = "cleanup_ignored_payload_archived_tree_retained"
_FRICTION_OP_ID: str | None = None


def _friction_session_ids() -> tuple[str, str]:
    global _FRICTION_OP_ID
    op = os.environ.get("FM_FRICTION_OPERATION_ID") or _FRICTION_OP_ID
    if not op:
        op = str(uuid.uuid4())
    _FRICTION_OP_ID = op
    ep = os.environ.get("FM_FRICTION_EPISODE_ID") or op
    return op, ep


def _preservation_copy_question(rule: str, copy_str: str, *, pid: int | None = None, holder_file: str | None = None, why: str = "") -> str:
    pid_s = str(pid) if pid else "unknown"
    if rule == "copy-worktree-root":
        return f"What owner-approved repair, removal or retained ownership applies to {copy_str} ({why})? Keep it; no removal or forced cleanup is authorized."
    if rule == "copy-head-resolved":
        return f"Which verified commit holds the work in {copy_str} ({why})? Keep the copy; no discard is authorized."
    if rule == "copy-ignored-files":
        return f"What owner-approved disposition covers the ignored files only {copy_str} holds ({why})? Keep the copy; no removal or discard is authorized."
    if rule == "copy-anchor-commit":
        return f"Which commit does the existing preservation anchor protect, and does it cover {copy_str} ({why})? Keep the copy and the anchor; no overwrite is authorized."
    if rule == "process-cwd-owner":
        if holder_file:
            return f"Which task or person owns process {pid_s}, which holds {holder_file} open in {copy_str}? Stop it or tell me it is yours."
        return f"Which task or person owns process {pid_s}, which is running in {copy_str}? Stop it or tell me it is yours."
    if rule == "lock-launcher-owner":
        return f"Is launcher {pid_s}, named in the creation lock on {copy_str}, still running, and who owns it?"
    if rule == "creation-lock-owner":
        return f"Who owns the creation lock on {copy_str}, and may it be released?"
    if rule == "nonforced-removal":
        return f"What retained disposition covers the contents Git still protects in {copy_str}? Preserve this copy; no forced removal is authorized."
    if rule == "registered-copy-proven":
        return f"Which task and home retain the work in {copy_str}, or what verified landing covers it? No discard or forced removal is authorized."
    if rule == "ignored-bytes-preserved":
        return "This run was forced or used a legacy record, so no completing command is printed. Once readable source and writable preservation storage are restored, which of the owner's own flags apply when the owner re-runs this teardown?"
    return f"What verified landing or retained ownership covers {copy_str} ({why})? Keep this copy until that evidence exists; no discard is authorized."


def _emit_preservation_refusal(
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    task_id: str,
    rule: str,
    missing: str,
    copy_str: str,
    *,
    why: str = "",
    pid: int | None = None,
    holder_file: str | None = None,
    force: bool = False,
    legacy: bool = False,
    by_path_copy: str | None = None,
) -> str:
    """Format FM-TEARDOWN-PRESERVATION refusal envelope and record friction telemetry when typed."""
    if rule == "inspection-unavailable":
        return f"error: {fm_refuse_text(missing)}"
    kind = "human-only"
    exit_text = _preservation_copy_question(rule, copy_str, pid=pid, holder_file=holder_file, why=why)
    if rule == "ignored-bytes-preserved" and not force and not legacy:
        import shlex

        kind = "machine"
        abs_home = str(canonical_dir(eff_home) or normalize_nonexistent_path(eff_home))
        roots_cmd = ""
        for rname, rpath in (("state", eff_state), ("data", eff_data), ("config", eff_config)):
            rc = str(canonical_dir(rpath) or normalize_nonexistent_path(rpath))
            if rc != f"{abs_home.rstrip('/')}/{rname}":
                roots_cmd += f" FM_{rname.upper()}_OVERRIDE={shlex.quote(rc)}"
        td_script = shlex.quote(str(BIN_DIR / "fm-teardown.sh"))
        if by_path_copy is not None:
            cmd = f"FM_HOME={shlex.quote(abs_home)}{roots_cmd} bash {td_script} --copy {shlex.quote(by_path_copy)} --record-id {shlex.quote(task_id)}"
        else:
            cmd = f"FM_HOME={shlex.quote(abs_home)}{roots_cmd} bash {td_script} {shlex.quote(task_id)}"
        exit_text = cmd
        missing = f"{missing} Restore readable source and writable preservation storage, then run the completing command."

    op, ep = _friction_session_ids()
    ledger = BIN_DIR / "fm-friction-ledger.py"
    if ledger.is_file():
        env = os.environ.copy()
        env["FM_HOME"] = str(eff_home)
        env["FM_FRICTION_OPERATION_ID"] = op
        env["FM_FRICTION_EPISODE_ID"] = ep
        rev = os.environ.get("FM_FRICTION_REVISION_FILE") or str(BIN_DIR / "fm_copy_custody.py")
        with contextlib.suppress(OSError):
            subprocess.run(
                [sys.executable, str(ledger), "refusal", _PRESERVATION_GUARD, rule, "nested-copy", copy_str, kind, task_id, rev],
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
    if kind == "machine":
        cmd_line = f"completing-command: FM_FRICTION_OPERATION_ID={op} FM_FRICTION_EPISODE_ID={ep} {fm_refuse_text(exit_text)}"
    else:
        cmd_line = f"human-only-exit: {fm_refuse_text(exit_text)}"
    return f"REFUSED: guard={fm_refuse_text(_PRESERVATION_GUARD)} rule={fm_refuse_text(rule)} missing={fm_refuse_text(missing)}\n{cmd_line}"


def _emit_preservation_outcome(eff_home: Path, outcome: str, copy_str: str, task_id: str) -> None:
    op = os.environ.get("FM_FRICTION_OPERATION_ID") or _FRICTION_OP_ID
    if not op:
        return
    ledger = BIN_DIR / "fm-friction-ledger.py"
    if not ledger.is_file():
        return
    env = os.environ.copy()
    env["FM_HOME"] = str(eff_home)
    env["FM_FRICTION_OPERATION_ID"] = op
    with contextlib.suppress(OSError):
        subprocess.run(
            [sys.executable, str(ledger), "outcome", outcome, _PRESERVATION_GUARD, "nested-copy", copy_str, task_id],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )


def _check_lock_launcher_live(pid: int, lock_file: Path) -> tuple[Literal["live", "gone", "unproved"], str]:
    """Fail-closed Vernant creation-lock launcher liveness check (mirrors teardown_lock_launcher_may_be_live)."""
    ps_res = subprocess.run(["ps", "-p", str(pid), "-o", "pid="], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if ps_res.returncode == 1 and not ps_res.stderr.strip():
        return "gone", ""
    if ps_res.returncode != 0 or ps_res.stdout.strip() != str(pid):
        return (
            "unproved",
            f"; ps could not show that it is gone, so the copy is kept: run this teardown again where ps can answer for pid {pid}; end that process only after you confirm pid {pid} is the launcher named by the lock (a pid can be reused)",
        )
    et_res = subprocess.run(["ps", "-p", str(pid), "-o", "etime="], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if et_res.returncode != 0 or not et_res.stdout.strip():
        return "live", ""
    et_raw = "".join(et_res.stdout.split())
    days = 0
    if "-" in et_raw:
        d_s, et_raw = et_raw.split("-", 1)
        if not d_s.isdigit():
            return "live", ""
        days = int(d_s)
    parts = et_raw.split(":")
    if len(parts) == 3 and all(p.isdigit() for p in parts):
        hours, mins, secs = int(parts[0]), int(parts[1]), int(parts[2])
    elif len(parts) == 2 and all(p.isdigit() for p in parts):
        hours, mins, secs = 0, int(parts[0]), int(parts[1])
    else:
        return "live", ""
    age = ((days * 24 + hours) * 60 + mins) * 60 + secs
    try:
        mtime = int(os.stat(lock_file).st_mtime)
    except OSError:
        return "live", ""
    now = int(time.time())
    return ("live", "") if age >= (now - mtime - 2) else ("gone", "")


def _git_copy_protects(copy: Path) -> bool:
    """Mirror teardown_copy_git_protects: status non-empty, gitdir/modules exists, or initialized submodule."""
    st = _git(copy, "status", "--porcelain", "--ignore-submodules=none")
    if st.returncode != 0:
        return False
    if st.stdout:
        return True
    gdir = _git(copy, "rev-parse", "--path-format=absolute", "--git-dir")
    if gdir.returncode != 0 or not gdir.stdout.strip():
        return False
    if (Path(gdir.stdout.strip()) / "modules").is_dir():
        return True
    ls = _git(copy, "ls-files", "--stage", "-z")
    if ls.returncode == 0:
        for ent in ls.stdout.split("\0"):
            if ent.startswith("160000 ") and "\t" in ent:
                rel = ent.split("\t", 1)[1]
                if os.path.lexists(copy / rel / ".git"):
                    return True
    return False


def _copy_identity_str(copy: Path) -> str | None:
    gp = copy / ".git"
    try:
        st = os.lstat(gp)
    except OSError:
        return None
    btime = getattr(st, "st_birthtime", None)
    if btime is None:
        res = subprocess.run(["stat", "-c", "%i:%W", str(gp)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
        if res.returncode == 0 and re.fullmatch(r"\d+:\d+", res.stdout.strip()):
            return res.stdout.strip()
        btime = int(st.st_mtime)
    return f"{st.st_ino}:{int(btime)}"


def _retained_receipt_path(data_dir: Path, copy: Path) -> Path:
    return data_dir / "copy-sweep" / "retained" / hashlib.sha256(str(copy).encode("utf-8")).hexdigest()


def _retained_refused_path(data_dir: Path, task_id: str, copy: Path) -> Path:
    return data_dir / task_id / "closeout-refused" / hashlib.sha256(str(copy).encode("utf-8")).hexdigest()


def _retained_fields(record: Path, key: str) -> list[str]:
    lines = _read_regular_bytes(record).decode("utf-8", errors="replace").splitlines()
    prefix = f"{key}="
    return [ln[len(prefix) :] for ln in lines[3:] if ln.startswith(prefix)]


def _retained_field(record: Path, key: str) -> str:
    vals = _retained_fields(record, key)
    return vals[0] if vals else ""


def _retained_files_list(copy: Path, entries: Sequence[str]) -> list[str]:
    """Collect relative paths of every regular file, symlink, and FIFO under entries (skipping dirs & sockets)."""
    out: list[str] = []
    seen: set[str] = set()
    for ent in entries:
        rel_e = ent[:-1] if len(ent) > 1 and ent.endswith("/") else ent
        full = copy / rel_e
        if os.path.isdir(full) and not os.path.islink(full):
            for dp, dns, fns in os.walk(full, followlinks=False):
                # Also check directory entries inside walk that might be symlinks to dirs!
                for dn in list(dns):
                    dp_sub = Path(dp) / dn
                    if os.path.islink(dp_sub):
                        rel = os.path.relpath(str(dp_sub), str(copy))
                        if rel not in seen:
                            seen.add(rel)
                            out.append(rel)
                        dns.remove(dn)
                for fn in sorted(fns):
                    fp = Path(dp) / fn
                    st = os.lstat(fp)
                    if stat.S_ISSOCK(st.st_mode):
                        continue
                    rel = os.path.relpath(str(fp), str(copy))
                    if rel not in seen:
                        seen.add(rel)
                        out.append(rel)
        else:
            st = os.lstat(full)
            if not stat.S_ISSOCK(st.st_mode) and rel_e not in seen:
                seen.add(rel_e)
                out.append(rel_e)
    return sorted(out)


def _retained_digest(root: Path, rels: Sequence[str]) -> str:
    d = hashlib.sha256()
    for rel in sorted(dict.fromkeys(rels)):
        rel_b = rel.encode("utf-8", errors="surrogateescape")
        f = root / rel
        st = os.lstat(f)
        if stat.S_ISLNK(st.st_mode):
            tgt = os.readlink(f).encode("utf-8", errors="surrogateescape")
            d.update(b"L" + str(len(rel_b)).encode("ascii") + b":" + rel_b + b"\0" + str(len(tgt)).encode("ascii") + b":" + tgt + b"\0")
        elif stat.S_ISREG(st.st_mode):
            h = hashlib.sha256()
            with open(f, "rb") as fh:
                while chunk := fh.read(65536):
                    h.update(chunk)
            d.update(b"F" + str(len(rel_b)).encode("ascii") + b":" + rel_b + b"\0" + h.hexdigest().encode("ascii") + b"\0")
        elif stat.S_ISFIFO(st.st_mode):
            d.update(b"P" + str(len(rel_b)).encode("ascii") + b":" + rel_b + b"\0")
        else:
            raise OSError(f"unsupported preserved object type at {f}")
    return d.hexdigest()


def _retained_payload_sha256(copy: Path) -> str:
    entries = preservable_ignored_entries(copy, mode="retained")
    rels = _retained_files_list(copy, entries) if entries else []
    return _retained_digest(copy, rels)


def _retained_snapshot(copy: Path) -> tuple[str, str, str]:
    h_res = _git(copy, "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
    if h_res.returncode != 0 or not SHA_RE.match(h_res.stdout.strip()):
        raise ValueError(f"cannot read HEAD of {copy}")
    head = h_res.stdout.strip()
    st_res = _git(copy, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none")
    if st_res.returncode != 0:
        raise ValueError(f"cannot read git status of {copy}")
    # Match bash: printf '%s\n' "$status"
    trimmed = st_res.stdout[:-1] if st_res.stdout.endswith("\n") else st_res.stdout
    status_sha = hashlib.sha256((trimmed + "\n").encode("utf-8", errors="surrogateescape")).hexdigest()
    payload_sha = _retained_payload_sha256(copy)
    return head, status_sha, payload_sha


def _own_preserve_list(copy: Path, mode: Literal["selected", "wide"], named: Sequence[str] = ()) -> list[str]:
    entries = list(preservable_ignored_entries(copy, mode="default"))
    if mode == "wide":
        entries.extend(preservable_ignored_entries(copy, mode="retained"))
        entries.extend(named)
    return _retained_files_list(copy, entries) if entries else []


def _own_preserve_holds(copy: Path, preserve_dir: Path, rels: Sequence[str]) -> bool:
    files_root = preserve_dir / "files"
    if not files_root.is_dir() or files_root.is_symlink():
        return False
    for rel in rels:
        parts = rel.split("/")
        cur = files_root
        for dp in parts[:-1]:
            cur = cur / dp
            if cur.is_symlink() or not cur.is_dir():
                return False
        s = copy / rel
        d = files_root / rel
        try:
            sst = os.lstat(s)
            dst = os.lstat(d)
        except OSError:
            return False
        if stat.S_ISLNK(sst.st_mode):
            if not stat.S_ISLNK(dst.st_mode) or os.readlink(s) != os.readlink(d):
                return False
        elif stat.S_ISREG(sst.st_mode):
            if not stat.S_ISREG(dst.st_mode):
                return False
            if hashlib.sha256(s.read_bytes()).hexdigest() != hashlib.sha256(d.read_bytes()).hexdigest():
                return False
        elif stat.S_ISFIFO(sst.st_mode):
            if not stat.S_ISFIFO(dst.st_mode):
                return False
        else:
            return False
    return True


def _own_preserve_current_rels(copy: Path, preserve_dir: Path) -> list[str]:
    rels = set(_own_preserve_list(copy, "selected"))
    files_root = preserve_dir / "files"
    if files_root.is_dir() and not files_root.is_symlink():
        for dp, dns, fns in os.walk(files_root, followlinks=False):
            for dn in list(dns):
                p = Path(dp) / dn
                if p.is_symlink():
                    r = os.path.relpath(str(p), str(files_root))
                    if os.path.lexists(copy / r):
                        rels.add(r)
                    dns.remove(dn)
            for fn in fns:
                r = os.path.relpath(os.path.join(dp, fn), str(files_root))
                if os.path.lexists(copy / r):
                    rels.add(r)
    return sorted(rels)


def _own_preserve_new_dir(copy: Path, dest_parent: Path) -> Path:
    base_name = hashlib.sha256(str(copy).encode("utf-8")).hexdigest()
    cand = dest_parent / base_name
    if not os.path.lexists(cand):
        return cand
    payload = _retained_payload_sha256(copy)
    prefix = f"{base_name}.{payload[:16]}"
    cand = dest_parent / prefix
    if not os.path.lexists(cand):
        return cand
    n = 2
    while os.path.lexists(dest_parent / f"{prefix}.{n}"):
        n += 1
    return dest_parent / f"{prefix}.{n}"


def _own_preserve_build(copy: Path, dest_dir: Path, rels: Sequence[str], *, run_dir: Path | None = None) -> Path:
    dest_parent = dest_dir.parent
    dest_parent.mkdir(parents=True, exist_ok=True)
    use_run = False
    if run_dir is not None and run_dir.is_dir():
        with contextlib.suppress(OSError):
            use_run = os.stat(run_dir).st_dev == os.stat(dest_parent).st_dev
    stage = (run_dir / f"ignored-own-{dest_dir.name}.{os.getpid()}") if use_run and run_dir is not None else (dest_parent / f".staging-own-{dest_dir.name}.{os.getpid()}")
    if os.path.lexists(stage):
        shutil.rmtree(stage)
    try:
        preserve_ignored_with_sha256(copy, stage, rels)
        if not _own_preserve_holds(copy, stage, rels):
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "checksum-mismatch", f"preserved copy mismatch for {copy}")
        os.replace(stage, dest_dir)
        return dest_dir
    except Exception:
        shutil.rmtree(stage, ignore_errors=True)
        raise


def _own_preserve_prepare(
    copy: Path,
    dest_parent: Path,
    *,
    removal_roots: Sequence[Path] = (),
    project: Path | None = None,
    run_dir: Path | None = None,
) -> Path | None:
    """Preserve selected ignored files monotonically before Closeout driver runs (mirrors teardown_own_preserve)."""
    sel = _own_preserve_list(copy, "selected")
    if os.path.islink(dest_parent) or (os.path.lexists(dest_parent) and not dest_parent.is_dir()):
        safe_ok, safe_err = _preserve_parent_safe(dest_parent, copy, removal_roots=removal_roots, project=project)
        if not safe_ok:
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "unsafe-preserve-parent", safe_err)
    if sel:
        safe_ok, safe_err = _preserve_parent_safe(dest_parent, copy, removal_roots=removal_roots, project=project)
        if not safe_ok:
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "unsafe-preserve-parent", safe_err)
    base_name = hashlib.sha256(str(copy).encode("utf-8")).hexdigest()
    cands: list[Path] = []
    if (dest_parent / base_name).is_dir() and not (dest_parent / base_name).is_symlink():
        cands.append(dest_parent / base_name)
    if dest_parent.is_dir():
        for ch in sorted(dest_parent.iterdir()):
            if ch.name.startswith(base_name + ".") and ch.is_dir() and not ch.is_symlink():
                cands.append(ch)
    for cand in cands:
        cp_file = cand / "meta" / "copy-path"
        if not cp_file.is_file() or cp_file.is_symlink():
            continue
        with contextlib.suppress(OSError):
            if cp_file.read_text(encoding="utf-8", errors="replace").strip() != str(copy):
                continue
        cur_rels = _own_preserve_current_rels(copy, cand)
        if _own_preserve_holds(copy, cand, cur_rels):
            print(f"teardown: preserved ignored files from {fm_refuse_text(str(copy))} in {cand} (an earlier preserve that already holds them; nothing in it was rebuilt)", file=sys.stderr)
            return cand
    if not sel:
        return None
    new_dir = _own_preserve_new_dir(copy, dest_parent)
    _own_preserve_build(copy, new_dir, sel, run_dir=run_dir)
    print(f"teardown: preserved ignored files from {fm_refuse_text(str(copy))} in {new_dir}", file=sys.stderr)
    return new_dir


def _own_preserve_widen(
    copy: Path,
    preserve_dir: Path | None,
    dest_parent: Path,
    named_entries: Sequence[str],
    *,
    removal_roots: Sequence[Path] = (),
    project: Path | None = None,
    run_dir: Path | None = None,
) -> Path | None:
    if preserve_dir is not None:
        cur_rels = _own_preserve_current_rels(copy, preserve_dir)
        if not _own_preserve_holds(copy, preserve_dir, cur_rels):
            raise ValueError(f"existing preserve {preserve_dir} no longer matches copy {copy}")
    wide = _own_preserve_list(copy, "wide", named_entries)
    if not wide:
        return preserve_dir
    safe_ok, safe_err = _preserve_parent_safe(dest_parent, copy, removal_roots=removal_roots, project=project)
    if not safe_ok:
        raise ValueError(safe_err)
    if preserve_dir is None:
        preserve_dir = _own_preserve_new_dir(copy, dest_parent)
        _own_preserve_build(copy, preserve_dir, _own_preserve_list(copy, "selected"), run_dir=run_dir)
    files_root = preserve_dir / "files"
    meta_root = preserve_dir / "meta"
    files_root.mkdir(parents=True, exist_ok=True)
    meta_root.mkdir(parents=True, exist_ok=True)
    if not os.path.lexists(meta_root / "copy-path"):
        (meta_root / "copy-path").write_text(f"{copy}\n", encoding="utf-8")
    sums_file = meta_root / "SHA256SUMS"
    added_lines: list[str] = []
    for frel in wide:
        fsrc = copy / frel
        fdst = files_root / frel
        if os.path.lexists(fdst):
            continue
        fdst.parent.mkdir(parents=True, exist_ok=True)
        fst = os.lstat(fsrc)
        if stat.S_ISLNK(fst.st_mode):
            os.symlink(os.readlink(fsrc), fdst)
        elif stat.S_ISFIFO(fst.st_mode):
            os.mkfifo(fdst)
        elif stat.S_ISREG(fst.st_mode):
            shutil.copy2(fsrc, fdst, follow_symlinks=False)
            sha = hashlib.sha256(fdst.read_bytes()).hexdigest()
            added_lines.append(_sha256sum_line(sha, frel))
    if added_lines:
        with open(sums_file, "a", encoding="utf-8") as sf:
            sf.writelines(added_lines)
    if not _own_preserve_holds(copy, preserve_dir, wide):
        raise ValueError(f"widened preserve {preserve_dir} failed byte-for-byte verification")
    return preserve_dir


def _retained_write(
    data_dir: Path,
    task_id: str,
    slot: Path,
    copy: Path,
    lock_sha: str,
    identity: str,
    preserve_dir: Path | None,
    head_sha: str,
    status_sha: str,
    payload_sha: str,
    raw_stdout: str,
) -> Path:
    rec = _retained_receipt_path(data_dir, copy)
    ans_b64 = base64.b64encode(raw_stdout.encode("utf-8", errors="surrogateescape")).decode("ascii")
    pres_str = str(preserve_dir or (data_dir / task_id / "nested-copy-preserved" / hashlib.sha256(str(copy).encode("utf-8")).hexdigest()))
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    body = (
        f"lock-sha256={lock_sha}\n"
        f"copy={copy}\n"
        f"identity={identity}\n"
        f"the closeout driver kept this copy (exit 3, {_RETAINED_REASON}) for task {task_id}; teardown changes nothing in it and closes the task only when the copy is landed and clean and the driver's verified archive and the task's preserve hold its unique ignored files; the driver's --execute-cleanup keeps the tree and writes another archive, so it is not run again for an unchanged copy; removing the copy depends on Vernant's driver\n"
        f"task={task_id}\n"
        f"slot={slot}\n"
        f"preserve={pres_str}\n"
        f"reason={_RETAINED_REASON}\n"
        f"recorded-at={stamp}\n"
        f"head={head_sha}\n"
        f"status-sha256={status_sha}\n"
        f"payload-sha256={payload_sha}\n"
        f"answer-base64={ans_b64}\n"
    )
    _atomic_write_text(rec, body, mode=0o600)
    return rec


def _retained_refused_write(
    data_dir: Path,
    task_id: str,
    copy: Path,
    lock_sha: str,
    identity: str,
    cause: str,
    head_sha: str,
    status_sha: str,
    payload_sha: str,
    answer_stdout: str | None = None,
) -> Path | None:
    rec = _retained_refused_path(data_dir, task_id, copy)
    ans_b64 = ""
    if answer_stdout:
        ans_b64 = base64.b64encode(answer_stdout.encode("utf-8", errors="surrogateescape")).decode("ascii")
    elif rec.is_file() and not rec.is_symlink():
        with contextlib.suppress(OSError):
            lns = rec.read_text(encoding="utf-8", errors="replace").splitlines()
            if lns[:3] == [f"lock-sha256={lock_sha}", f"copy={copy}", f"identity={identity}"]:
                if (
                    _retained_field(rec, "head") == head_sha
                    and _retained_field(rec, "status-sha256") == status_sha
                    and _retained_field(rec, "payload-sha256") == payload_sha
                ):
                    ans_b64 = _retained_field(rec, "answer-base64")
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    body = (
        f"lock-sha256={lock_sha}\n"
        f"copy={copy}\n"
        f"identity={identity}\n"
        f"teardown of task {task_id} refused to close around this own nested copy because {cause}; the copy is not changed, and Vernant's closeout driver is not asked again while the cause holds\n"
        f"task={task_id}\n"
        f"cause={cause}\n"
        f"refused-at={stamp}\n"
        f"head={head_sha}\n"
        f"status-sha256={status_sha}\n"
        f"payload-sha256={payload_sha}\n"
        + (f"answer-base64={ans_b64}\n" if ans_b64 else "")
    )
    try:
        _atomic_write_text(rec, body, mode=0o600)
        return rec
    except OSError:
        return None


def _retained_refused_clear(data_dir: Path, task_id: str, copy: Path) -> None:
    with contextlib.suppress(OSError):
        _retained_refused_path(data_dir, task_id, copy).unlink()


def _retained_preserve_note(record: Path, preserve_dir: Path) -> None:
    if _retained_field(record, "preserve") == str(preserve_dir):
        return
    lines = _read_regular_bytes(record).decode("utf-8", errors="replace").splitlines()
    new_lines: list[str] = []
    for idx, ln in enumerate(lines):
        if idx >= 3 and ln.startswith("preserve="):
            new_lines.append(f"preserve={preserve_dir}")
        else:
            new_lines.append(ln)
    _atomic_write_text(record, "\n".join(new_lines) + "\n", mode=0o600)


def _retained_matches(data_dir: Path, task_id: str, copy: Path) -> tuple[bool, Path | None, str | None]:
    """Return (matched, record_path, decoded_answer_stdout)."""
    rec = _retained_receipt_path(data_dir, copy)
    if not rec.is_file() or rec.is_symlink() or not os.access(rec, os.R_OK):
        return False, None, None
    try:
        lines = _read_regular_bytes(rec).decode("utf-8", errors="replace").splitlines()
    except OSError:
        return False, None, None
    if len(lines) < 4 or lines[1] != f"copy={copy}":
        return False, None, None
    ident = _copy_identity_str(copy)
    if not ident or lines[2] != f"identity={ident}":
        return False, None, None
    lk_kind, _, lk_file = _read_vernant_creation_lock(copy)
    if lk_kind != "vernant" or lk_file is None:
        return False, None, None
    try:
        lk_sha = hashlib.sha256(lk_file.read_bytes()).hexdigest()
    except OSError:
        return False, None, None
    if lines[0] != f"lock-sha256={lk_sha}":
        return False, None, None
    if _retained_field(rec, "task") != task_id or _retained_field(rec, "reason") != _RETAINED_REASON:
        return False, None, None
    ans_b64 = _retained_field(rec, "answer-base64")
    if not ans_b64:
        return False, None, None
    try:
        head_s, st_s, pl_s = _retained_snapshot(copy)
    except (CustodyUnaskedError, ValueError, OSError):
        return False, None, None
    if (
        _retained_field(rec, "head") != head_s
        or _retained_field(rec, "status-sha256") != st_s
        or _retained_field(rec, "payload-sha256") != pl_s
    ):
        return False, None, None
    try:
        decoded = base64.b64decode(ans_b64, validate=True).decode("utf-8", errors="surrogateescape")
    except (ValueError, UnicodeDecodeError):
        return False, None, None
    return True, rec, decoded


def _retained_named_ok(copy: Path, raw: str) -> bool:
    if not raw or raw.startswith("/") or "\0" in raw:
        return False
    slash = raw.endswith("/")
    body = raw[:-1] if slash else raw
    if not body or body.endswith("/") or "//" in body:
        return False
    parts = body.split("/")
    cur = copy
    for i, part in enumerate(parts):
        if part in ("", ".", ".."):
            return False
        cur = cur / part
        if i < len(parts) - 1 and os.path.islink(cur):
            return False
    if os.path.islink(cur):
        if slash or not os.path.exists(cur):
            return False
        copy_real = canonical_dir(copy)
        real_t = os.path.realpath(cur)
        return copy_real is not None and is_at_or_under(real_t, copy_real)
    if not os.path.lexists(cur):
        return False
    return (not slash) or os.path.isdir(cur)


def _retained_judge(
    *,
    project: Path,
    copy: Path,
    record: Path,
    answer_stdout: str,
    preserve_dir: Path | None,
    dest_parent: Path,
    own_nested_copies: Sequence[Path],
    task_id: str,
    pr_url: str | None,
    branch: str,
    base_branch: str | None,
    delivery_mode: str,
    bundle_file: Path | None,
    data_dir: Path,
    removal_roots: Sequence[Path],
    removed_refs: Sequence[str],
    idle_reap_admission: bool,
    actor: str,
    away_flag: bool,
    ports: CustodyPorts,
    run_dir: Path | None = None,
) -> Path | None:
    """Judge (a) clean+landed, (b) archive+preserve, update preserve= note, and return preserve_dir."""
    # Check other repos inside own nested copies
    for own_c in own_nested_copies:
        if not own_c.is_dir():
            continue
        ok_r, bad_r, err_r = _scan_other_repos_in_copy(own_c)
        if not ok_r:
            msg = (
                f"REFUSED: own nested copy {fm_refuse_text(str(copy))} was kept by Vernant's closeout driver "
                f"(record {fm_refuse_text(str(record))}), but the task's nested copies hold another Git repository "
                f"({fm_refuse_text(bad_r or err_r or '')}) or could not be scanned for one; the task was not closed, and a retry asks the driver nothing."
            )
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-other-repo", msg, raw_verbatim=msg)

    # (a) Strict clean (no .claude/ exemption) + landed WITHOUT anchor shortcut
    clean, dirty, derr = _worktree_dirty_entries(copy, exempt_abs_paths=own_nested_copies, allow_claude_untracked=False)
    if derr:
        msg = f"REFUSED: the state of own nested copy {fm_refuse_text(str(copy))} could not be read, so it is not proved clean; the task was not closed."
        raise CustodyRefusal("teardown-unlanded", "retained-status-unreadable", msg, raw_verbatim=msg)
    if not clean:
        msg = f"REFUSED: own nested copy {fm_refuse_text(str(copy))} has uncommitted or untracked changes ({', '.join(dirty[:5])}), so it is not clean and its work is not landed; the task was not closed."
        raise CustodyRefusal("teardown-unlanded", "retained-dirty", msg, raw_verbatim=msg)
    lv = prove_landed(
        project,
        copy,
        pr_url=pr_url,
        branch=branch,
        base_branch=base_branch,
        delivery_mode=delivery_mode,
        ports=ports,
        fetch=True,
        allow_verified_bundle=not idle_reap_admission,
        bundle_file=bundle_file,
        data_dir=data_dir,
        task_id=task_id,
        removal_roots=removal_roots,
        removed_refs=removed_refs,
        require_captain_call=True,
        idle_reap_admission=idle_reap_admission,
        actor=actor,
        away_or_quiet=away_flag,
        bundle_memo_dir=run_dir,
    )
    if not lv.landed:
        msg = f"REFUSED: own nested copy {fm_refuse_text(str(copy))} has HEAD {lv.head_sha}, which is not landed (a refs/fm/anchor ref alone does not land it) and is held by no recorded verified bundle; the task was not closed."
        raise CustodyRefusal("teardown-unlanded", "retained-not-landed", msg, raw_verbatim=msg)

    # (b) Validate recorded kept answer + archive integrity + unique paths + widened preserve
    doc = _parse_single_json_dict(answer_stdout)
    pres_list = doc.get("ignored_payload_preservation") if isinstance(doc, dict) else None
    uniq = doc.get("unique_ignored_paths") if isinstance(doc, dict) else None
    last_pres = pres_list[-1] if isinstance(pres_list, list) and pres_list and isinstance(pres_list[-1], dict) else None
    valid_shape = (
        isinstance(doc, dict)
        and doc.get("allowed") is False
        and doc.get("reason") == _RETAINED_REASON
        and doc.get("ignored_payload_disposition") == "archive_then_retain_tree"
        and doc.get("tracked_uncovered_paths") == []
        and doc.get("uncovered_paths") == []
        and (doc.get("untracked_uncovered_paths") or []) == []
        and isinstance(uniq, list)
        and len(uniq) > 0
        and all(type(x) is str and len(x) > 0 and "\0" not in x for x in uniq)
        and isinstance(doc.get("retained_worktree_path"), str)
        and last_pres is not None
        and last_pres.get("restore_verified") is True
        and isinstance(last_pres.get("archive_path"), str)
        and str(last_pres.get("archive_path")).startswith("/")
        and isinstance(last_pres.get("archive_sha256"), str)
        and bool(SHA_RE.fullmatch(str(last_pres.get("archive_sha256"))))
        and last_pres.get("path_count") == len(uniq)
    )
    if not valid_shape:
        msg = f"REFUSED: Vernant's closeout driver kept own nested copy {fm_refuse_text(str(copy))}, but its recorded answer does not name a restore-verified archive of every unique ignored file it lists (or lists an empty, uncovered or non-string path); its unique ignored files are not proved saved, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "invalid-retained-answer", msg, raw_verbatim=msg)
    assert doc is not None and last_pres is not None and isinstance(uniq, list)

    copy_canon = canonical_dir(copy)
    ret_canon = canonical_dir(str(doc["retained_worktree_path"]))
    if copy_canon is None or ret_canon is None or not same_path(copy_canon, ret_canon):
        msg = f"REFUSED: Vernant's closeout driver's recorded answer keeps a tree other than own nested copy {fm_refuse_text(str(copy))}; its unique ignored files are not proved saved, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-wrong-tree", msg, raw_verbatim=msg)

    archive_s = str(last_pres["archive_path"])
    archive_sha = str(last_pres["archive_sha256"])
    archive_p = Path(archive_s)
    arch_parent_real = canonical_dir(archive_p.parent)
    archive_real = (arch_parent_real / archive_p.name) if arch_parent_real is not None else None
    if archive_real is None or not archive_p.is_file() or archive_p.is_symlink():
        msg = f"REFUSED: the archive {fm_refuse_text(archive_s)} that Vernant's closeout driver recorded for own nested copy {fm_refuse_text(str(copy))} is not a regular file; its unique ignored files are not proved saved, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "archive-not-regular", msg, raw_verbatim=msg)
    if is_at_or_under(archive_real, copy_canon):
        msg = f"REFUSED: the archive {fm_refuse_text(archive_s)} that Vernant's closeout driver recorded for own nested copy {fm_refuse_text(str(copy))} is inside the copy; its unique ignored files are not proved saved apart from it, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "archive-inside-copy", msg, raw_verbatim=msg)
    try:
        actual_arch_sha = hashlib.sha256(archive_p.read_bytes()).hexdigest()
    except OSError:
        actual_arch_sha = ""
    if actual_arch_sha != archive_sha:
        msg = f"REFUSED: the archive {fm_refuse_text(archive_s)} that Vernant's closeout driver recorded for own nested copy {fm_refuse_text(str(copy))} does not have the SHA-256 it recorded ({archive_sha}); its unique ignored files are not proved saved, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "archive-sha-mismatch", msg, raw_verbatim=msg)

    named_trimmed: list[str] = []
    for raw_n in uniq:
        if not _retained_named_ok(copy, raw_n):
            msg = f"REFUSED: Vernant's closeout driver names ignored path {fm_refuse_text(raw_n)} of own nested copy {fm_refuse_text(str(copy))}, which is not a plain path inside the copy, resolves outside it or nowhere, or no longer exists, so its bytes cannot be checked against the copy; the task was not closed, and a retry asks the driver nothing while the copy is unchanged."
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-bad-path", msg, raw_verbatim=msg)
        named_trimmed.append(raw_n.rstrip("/"))

    try:
        preserve_dir = _own_preserve_widen(
            copy, preserve_dir, dest_parent, named_trimmed, removal_roots=removal_roots, project=project, run_dir=run_dir
        )
    except (CustodyRefusal, OSError, ValueError) as exc:
        msg = f"REFUSED: the preserve {fm_refuse_text(str(preserve_dir or dest_parent))} does not hold every ignored file of own nested copy {fm_refuse_text(str(copy))} that preservation selects, that its payload holds or that the driver names, byte for byte ({exc}); the task was not closed, and a retry asks the driver nothing, keeps an earlier preserve that agrees with the unchanged copy and otherwise preserves it in the next free name beside it, never over an earlier preserve."
        raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "retained-preserve-failed", msg, raw_verbatim=msg) from exc

    if preserve_dir is not None:
        try:
            _retained_preserve_note(record, preserve_dir)
        except OSError as exc:
            msg = f"REFUSED: the record {fm_refuse_text(str(record))} of own nested copy {fm_refuse_text(str(copy))} could not be updated to name its preserve {fm_refuse_text(str(preserve_dir))} ({exc}); the task was not closed, and a retry asks the driver nothing."
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-note-failed", msg, raw_verbatim=msg) from exc
    return preserve_dir


def mark_retained_closed(data_dir: Path, task_id: str, retained_copies: Sequence[str] = ()) -> None:
    """Stamp task-closed=<task_id> onto every kept copy receipt for this closed task."""
    ret_dir = data_dir / "copy-sweep" / "retained"
    targets: list[Path] = []
    if retained_copies:
        targets = [_retained_receipt_path(data_dir, Path(c)) for c in retained_copies]
    elif ret_dir.is_dir():
        targets = sorted(ret_dir.iterdir())
    for rec in targets:
        if not rec.is_file() or rec.is_symlink():
            continue
        with contextlib.suppress(OSError):
            if _retained_field(rec, "task") != task_id:
                continue
            lines = _read_regular_bytes(rec).decode("utf-8", errors="replace").splitlines()
            new_lines = [ln for idx, ln in enumerate(lines) if not (idx >= 3 and ln.startswith("task-closed="))]
            new_lines.append(f"task-closed={task_id}")
            _atomic_write_text(rec, "\n".join(new_lines) + "\n", mode=0o600)


def retained_closed_note(meta_path: Path, state_dir: Path, data_dir: Path, task_id: str) -> str | None:
    """Return closed notice when .meta is ENOENT/ENOTDIR, .backlog-close is ENOENT/ENOTDIR, and task-closed=<id> receipt exists."""
    for p in (meta_path, state_dir / f"{task_id}.backlog-close"):
        try:
            os.lstat(p)
            return None
        except (FileNotFoundError, NotADirectoryError):
            pass
        except OSError:
            return None
    ret_dir = data_dir / "copy-sweep" / "retained"
    if not ret_dir.is_dir():
        return None
    for rec in sorted(ret_dir.iterdir()):
        if not rec.is_file() or rec.is_symlink() or not os.access(rec, os.R_OK):
            continue
        with contextlib.suppress(OSError):
            if _retained_field(rec, "task") == task_id and _retained_field(rec, "task-closed") == task_id:
                return f"teardown {task_id}: already closed; its own nested copy was kept by Vernant's closeout driver and stays recorded in {rec}; nothing was changed and the driver was not asked."
    return None


def _held_copies_record_writable(
    data_dir: Path,
    task_id: str,
    slot: Path,
    held_details: Sequence[tuple[str, str, str]],
) -> bool:
    if not held_details:
        return True
    record = data_dir / "held-foreign-copies.log"
    slot_s = fm_refuse_text(str(slot))
    existing_lines: list[list[str]] = []
    if record.is_file():
        with contextlib.suppress(OSError):
            existing_lines = [ln.split("\t") for ln in record.read_text(encoding="utf-8", errors="replace").splitlines()]
    missing = False
    for copy_s, _kind, why_s in held_details:
        cs, ws = fm_refuse_text(copy_s), fm_refuse_text(why_s)
        if not any(len(c) >= 5 and c[1] == task_id and c[2] == slot_s and c[3] == cs and c[4] == ws for c in existing_lines):
            missing = True
            break
    if not missing:
        return True
    if os.path.lexists(record):
        return record.is_file() and os.access(record, os.W_OK)
    probe = data_dir
    while not os.path.lexists(probe) and probe != probe.parent:
        probe = probe.parent
    return probe.is_dir() and os.access(probe, os.W_OK | os.X_OK)


def _held_copies_record_write(
    data_dir: Path,
    task_id: str,
    slot: Path,
    held_details: Sequence[tuple[str, str, str]],
) -> None:
    if not held_details:
        return
    record = data_dir / "held-foreign-copies.log"
    try:
        data_dir.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(record) and not record.is_file():
            raise OSError(f"{record} is not a regular file")
        existing_lines: list[list[str]] = []
        if record.is_file():
            existing_lines = [ln.split("\t") for ln in record.read_text(encoding="utf-8", errors="replace").splitlines()]
        slot_s = fm_refuse_text(str(slot))
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        to_append: list[str] = []
        for copy_s, _kind, why_s in held_details:
            cs, ws = fm_refuse_text(copy_s), fm_refuse_text(why_s)
            if any(len(c) >= 5 and c[1] == task_id and c[2] == slot_s and c[3] == cs and c[4] == ws for c in existing_lines):
                continue
            row = f"{stamp}\t{task_id}\t{slot_s}\t{cs}\t{ws}\n"
            to_append.append(row)
            existing_lines.append([stamp, task_id, slot_s, cs, ws])
        if to_append:
            with open(record, "a", encoding="utf-8") as af:
                af.writelines(to_append)
    except OSError as exc:
        msg = f"REFUSED: the held-copy record {record} could not be written ({exc}), and a held close never closes without its inventory of the foreign copies it leaves; nothing was removed."
        # fm-guard: held-close-inventory-first
        raise CustodyRefusal("held-close-inventory-first", "held-record-unwritable", msg, raw_verbatim=msg) from exc


def _slot_is_durably_leased(slot_p: Path) -> bool:
    sf = slot_p.parent.parent / "treehouse-state.json"
    if not os.path.lexists(sf):
        return False
    try:
        st = parse_treehouse_state_strict(sf)
    except ValueError:
        return False
    rows = _match_slot_rows(st, slot_p)
    if not rows:
        return False
    if any(r.lease_holder == RECOVERED_HOLDER or (r.lease_holder or "").startswith("recovered:") for r in rows):
        return False
    slot_name = next((r.name for r in rows if r.name), None)
    same_name_rows = [r for r in st.rows if slot_name and r.name == slot_name]
    if any(not r.leased for r in [*rows, *same_name_rows]):
        return False
    return all(r.leased for r in rows)


def _release_misdirected_leases(
    project: Path,
    task_id: str,
    slot_name: str,
    eff_home: Path,
    eff_state: Path,
    ports: CustodyPorts,
    *,
    preloaded_status: tuple[str, list[dict[str, Any]]] | None = None,
) -> None:
    if not slot_name:
        print(
            f"warning: the recorded copy's slot has no name in its pool folder's Treehouse state, so the lease an earlier teardown may have taken for {task_id} by that name in the current pool cannot be singled out; inspect with (cd '{project}' && treehouse status)",
            file=sys.stderr,
        )
        return
    status_kind, rows = preloaded_status if preloaded_status is not None else ports.treehouse.pool_status_rows(project)
    if status_kind != "ok":
        print(
            f"warning: treehouse status cannot be read from {project}, so a lease an earlier teardown may have taken for {task_id} by slot name in the current pool cannot be found; inspect with (cd '{project}' && treehouse status)",
            file=sys.stderr,
        )
        return
    inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
    rec_copies: list[Path] = []
    if inv.complete:
        for _h, _t, mpath, _fields in inv.records:
            for fk in ("worktree", "home", "prior_worktree"):
                for val in _read_meta_list(mpath, fk):
                    rc = canonical_dir(val) or Path(normalize_nonexistent_path(val))
                    rec_copies.append(rc)
    for row in rows:
        if str(row.get("name") or "") != slot_name:
            continue
        lh = str(row.get("lease_holder") or "")
        own, _, otid, _ = parse_lease_holder(lh, this_home=eff_home, known_homes=inv.homes)
        if not (lh == task_id or (own == "this-home" and otid == task_id)):
            continue
        p_raw = str(row.get("path") or "")
        if not p_raw:
            continue
        p_path = canonical_dir(p_raw) or Path(normalize_nonexistent_path(p_raw))
        try:
            nested = _find_registered_nested_copies(p_path)
        except CustodyUnaskedError:
            nested = [p_path]
        if nested:
            print(f"warning: leaving {p_raw} leased to {task_id}: copies are registered inside it, or its copies cannot be listed", file=sys.stderr)
            continue
        if not inv.complete or any(paths_overlap(rc, p_path) for rc in rec_copies):
            print(f"warning: leaving {p_raw} leased to {task_id}: a local task record names a copy in it, or the local task records cannot be read", file=sys.stderr)
            continue
        leg_st, leg_task, leg_home = _read_legacy_slot_owner(p_path)
        if leg_st == "unreadable" or (leg_st == "present" and leg_task and (leg_task != task_id or (leg_home and not same_path(leg_home, eff_home)))):
            print(f"warning: leaving {p_raw} leased to {task_id}: its slot claim is not this task's", file=sys.stderr)
            continue
        procs = row.get("processes") if isinstance(row.get("processes"), list) else []
        if procs:
            print(f"warning: leaving {p_raw} leased to {task_id}: {len(procs)} process(es) are running inside it", file=sys.stderr)
            continue
        res = ports.treehouse.return_slot(p_path, if_lease_holder=lh, cwd=project)
        if res.returncode == 0:
            print(f"teardown: released the lease on {p_raw} that an earlier teardown took by slot name in the project's current pool", file=sys.stderr)
        else:
            print(f"warning: could not release the lease on {p_raw} that an earlier teardown took by slot name", file=sys.stderr)


def _check_launch_agents_unloaded(
    roots: Sequence[Path],
    ports: CustodyPorts,
    *,
    project: Path | None = None,
    home: Path | None = None,
    state_dir: Path | None = None,
) -> None:
    hits = ports.runtime.launch_agents_in_roots(roots)
    if not hits:
        return
    norm_roots = [str(canonical_dir(r) or normalize_nonexistent_path(r)) for r in roots if r]
    registered_lanes: list[str] = []
    with contextlib.suppress(CustodyRefusal):
        registered_lanes = _registered_lanes_under_roots(roots, project=project, home=home, state_dir=state_dir)
    filtered: list[LaunchAgentHit] = []
    for h in hits:
        if h.root_path and norm_roots:
            # Exclude hits strictly inside a subordinate registered nested lane not itself in roots
            sub_lanes = [ln for ln in registered_lanes if is_at_or_under(h.root_path, ln) and not any(same_path(ln, nr) for nr in norm_roots)]
            covering_explicit = [nr for nr in norm_roots if is_at_or_under(h.root_path, nr)]
            deepest_lane = max(sub_lanes, key=len) if sub_lanes else ""
            deepest_exp = max(covering_explicit, key=len) if covering_explicit else ""
            if len(deepest_lane) > len(deepest_exp):
                continue
        filtered.append(h)
    if not filtered:
        return
    first = filtered[0]
    if first.label.startswith("com.kunchenguid.no-mistakes.daemon."):
        # fm-guard: nm-launch-agent-unloaded-first
        raise CustodyRefusal(
            "nm-launch-agent-unloaded-first",
            "launchagent-loaded",
            f"REFUSED: no-mistakes launch agent {first.label} ({first.plist_path}) has its daemon root {first.root_path} inside task copy, so teardown leaves it unloaded and keeps the copy",
            remedy=f"Run launchctl bootout on: {', '.join(h.plist_path for h in filtered)}",
            raw_verbatim=f"REFUSED: no-mistakes launch agent {first.label} ({first.plist_path}) has its daemon root {first.root_path} inside copy; unload and move aside before teardown",
        )
    names = ", ".join(h.label for h in filtered)
    # fm-guard: nm-launch-agent-unloaded-first
    raise CustodyRefusal(
        "nm-launch-agent-unloaded-first",
        "launchagent-loaded",
        f"LaunchAgent(s) {names} remain loaded under task copy; unload them before teardown",
        remedy=f"Run launchctl unload on: {', '.join(h.plist_path for h in filtered)}",
    )


def _is_git_worktree(path: Path | None) -> bool:
    return path is not None and path.is_dir() and _git(path, "rev-parse", "--is-inside-work-tree").stdout.strip() == "true"


def _peer_lease_handoffs_path(state_dir: Path) -> Path:
    return state_dir / "peer-lease-handoffs.json"


def _read_peer_lease_handoffs(state_dir: Path) -> tuple[dict[str, dict[str, Any]], str | None]:
    p = _peer_lease_handoffs_path(state_dir)
    if not os.path.lexists(p):
        return {}, None
    if os.path.islink(p) or not p.is_file():
        return {}, f"peer lease handoff record {p} is not a regular file"
    try:
        raw = json.loads(_read_regular_bytes(p).decode("utf-8"))
    except (OSError, ValueError) as exc:
        return {}, f"peer lease handoff record {p} is unreadable: {exc}"
    if not isinstance(raw, dict):
        return {}, f"peer lease handoff record {p} must be a JSON object"
    out: dict[str, dict[str, Any]] = {}
    for k, v in raw.items():
        if isinstance(k, str) and isinstance(v, dict):
            out[k] = v
    return out, None


def _record_peer_lease_handoff(
    state_dir: Path,
    *,
    slot: Path,
    lease_holder: str,
    lease_id: str | None,
    from_home: Path,
    from_task: str,
    to_peers: Sequence[tuple[Path, str]],
    epoch: int,
) -> None:
    p = _peer_lease_handoffs_path(state_dir)
    if not state_dir.is_dir() or os.path.islink(state_dir) or not os.access(state_dir, os.W_OK):
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            "peer-handoff-unwritable",
            f"REFUSED: cannot record durable peer lease handoff in {state_dir}; leaving {from_task}'s copy and record intact",
        )
    data, err = _read_peer_lease_handoffs(state_dir)
    if err is not None:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            "peer-handoff-corrupt",
            f"REFUSED: {err}; leaving {from_task}'s copy and record intact",
        )
    slot_canon = str(canonical_dir(slot) or normalize_nonexistent_path(slot))
    from_home_canon = str(canonical_dir(from_home) or normalize_nonexistent_path(from_home))
    peers_payload = [
        {"home": str(canonical_dir(ph) or normalize_nonexistent_path(ph)), "task_id": ptid}
        for ph, ptid in sorted(to_peers, key=lambda x: (str(x[0]), x[1]))
    ]
    data[slot_canon] = {
        "slot": slot_canon,
        "lease_holder": lease_holder,
        "lease_id": lease_id,
        "from_home": from_home_canon,
        "from_task": from_task,
        "to_peers": peers_payload,
        "handed_off_at": epoch,
    }
    try:
        _atomic_write_text(p, json.dumps(data, indent=2, sort_keys=True) + "\n", mode=0o600)
    except OSError as exc:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            "peer-handoff-write-failed",
            f"REFUSED: could not write durable peer lease handoff {p}: {exc}; leaving {from_task}'s copy and record intact",
        ) from exc


def _holder_handed_to_task(
    inv: LocalHomeInventory,
    slot: Path,
    row: StrictStateRow,
    home: Path,
    task_id: str,
) -> bool:
    if not row.leased or not row.lease_holder:
        return False
    own, owner_home, owner_task, _ = parse_lease_holder(
        row.lease_holder, this_home=home, known_homes=inv.homes, known_state_dirs=inv.state_dirs
    )
    if owner_task and any(
        otid == owner_task and (not owner_home or same_path(hdir, owner_home)) for hdir, otid, _, _ in inv.records
    ):
        return False
    ok, _, err = _find_matching_peer_handoff(
        inv, slot=slot, lease_holder=row.lease_holder, lease_id=row.lease_id, target_home=home, target_task=task_id
    )
    return ok and err is None


def _find_matching_peer_handoff(
    inv: HomeInventory,
    *,
    slot: Path,
    lease_holder: str,
    lease_id: str | None,
    target_home: Path,
    target_task: str,
) -> tuple[bool, Path | None, str | None]:
    target_home_canon = canonical_dir(target_home) or Path(normalize_nonexistent_path(target_home))
    for sdir in inv.state_dirs:
        data, err = _read_peer_lease_handoffs(sdir)
        if err is not None:
            return False, None, err
        for entry in data.values():
            eslot = entry.get("slot")
            if not isinstance(eslot, str) or not same_path(eslot, slot):
                continue
            if entry.get("lease_holder") != lease_holder:
                continue
            eid = entry.get("lease_id")
            if lease_id and eid != lease_id:
                continue
            if not lease_id and eid:
                continue
            peers = entry.get("to_peers")
            if not isinstance(peers, list):
                continue
            for item in peers:
                if not isinstance(item, dict):
                    continue
                ph = item.get("home")
                pt = item.get("task_id")
                if isinstance(ph, str) and pt == target_task and same_path(ph, target_home_canon):
                    return True, sdir, None
    return False, None, None


def _prune_peer_lease_handoff(
    inv: HomeInventory,
    *,
    slot: Path,
    lease_holder: str | None,
    lease_id: str | None,
) -> None:
    if not lease_holder:
        return
    for sdir in inv.state_dirs:
        p = _peer_lease_handoffs_path(sdir)
        if not os.path.lexists(p) or os.path.islink(p) or not p.is_file():
            continue
        data, err = _read_peer_lease_handoffs(sdir)
        if err is not None or not data:
            continue
        removed = False
        new_data: dict[str, dict[str, Any]] = {}
        for k, entry in data.items():
            eslot = entry.get("slot")
            eid = entry.get("lease_id")
            if (
                isinstance(eslot, str)
                and same_path(eslot, slot)
                and entry.get("lease_holder") == lease_holder
                and (not lease_id or eid == lease_id)
            ):
                removed = True
                continue
            new_data[k] = entry
        if not removed:
            continue
        with contextlib.suppress(OSError):
            if new_data:
                _atomic_write_text(p, json.dumps(new_data, indent=2, sort_keys=True) + "\n", mode=0o600)
            else:
                p.unlink()


def _resolve_teardown_route_detail(
    eff_home: Path,
    eff_state: Path,
    task_id: str,
    meta: dict[str, str],
    ports: CustodyPorts,
    *,
    deadline: float = 0.0,
) -> tuple[str, Path | None, str | None, str | None, str | None, str | None, tuple[str, ...]]:
    """Determine (route, return_slot, lease_id, lease_holder, other_owner_task, other_owner_home, peer_ids)."""
    wt_raw = meta.get("worktree") or ""
    proj_raw = meta.get("project") or ""
    backend = meta.get("backend") or "tmux"
    if backend == "orca":
        return "orca", None, None, None, None, None, ()
    wt = canonical_dir(wt_raw) or (Path(normalize_nonexistent_path(wt_raw)) if wt_raw else None)
    proj = Path(proj_raw) if proj_raw else None
    if wt is None or proj is None:
        return "keep", None, None, None, None, None, ()

    direct_slot = is_pool_slot(proj, wt)
    enc_slot = None if direct_slot else _enclosing_pool_slot(proj, wt)
    if not direct_slot and enc_slot is not None and (meta.get("kind") or "ship") == "scout":
        mpath_self = eff_state / f"{task_id}.meta"
        self_priors = _read_meta_list(mpath_self, "prior_worktree") if mpath_self.is_file() else ([meta["prior_worktree"]] if meta.get("prior_worktree") else [])
        if not any(same_path(canonical_dir(p) or p, enc_slot) for p in self_priors):
            enc_slot = None
    if not direct_slot and enc_slot is None:
        if meta.get("prior_worktree") or meta.get("released_worktree"):
            return "keep", None, None, None, None, None, ()
        plain_inv = enumerate_local_homes(eff_home, eff_state, tolerant=False, deadline=deadline)
        if not plain_inv.complete:
            # fm-guard: slot-owner-claim
            raise CustodyRefusal("slot-owner-claim", "incomplete-home-inventory", "; ".join(plain_inv.notes))
        for hdir, otid, ompath, _ofields in plain_inv.records:
            if same_path(hdir, eff_home) and otid == task_id:
                continue
            for fk in ("worktree", "home", "prior_worktree"):
                for val in _read_meta_list(ompath, fk):
                    oc = canonical_dir(val)
                    if oc is None or not is_at_or_under(oc, wt):
                        continue
                    msg_np = f"REFUSED: worktree {wt} is also task {otid}'s recorded {fk} {oc} (home {hdir}); nothing was removed."
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "shared-worktree-collision", msg_np, raw_verbatim=msg_np)
        return "worktree", None, None, None, None, None, ()
    slot = wt if direct_slot else enc_slot
    assert slot is not None

    state_file = slot.parent.parent / "treehouse-state.json"
    st_parse_err: str | None = None
    rows: list[StrictStateRow] = []
    if os.path.lexists(state_file):
        try:
            st = parse_treehouse_state_strict(state_file)
            rows = _match_slot_rows(st, slot)
        except ValueError as exc:
            st_parse_err = str(exc)

    inv = enumerate_local_homes(eff_home, eff_state, tolerant=False, deadline=deadline)
    if not inv.complete:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "incomplete-home-inventory", "; ".join(inv.notes))

    other_root_owners: list[tuple[Path, str, str]] = []
    other_nested_peers: list[tuple[Path, str]] = []
    for hdir, otid, ompath, ofields in inv.records:
        if same_path(hdir, eff_home) and otid == task_id:
            continue
        owt_raw = ofields.get("worktree") or ""
        owt = canonical_dir(owt_raw)
        ohome_raw = ofields.get("home") or ""
        ohome = canonical_dir(ohome_raw)
        if ohome and same_path(ohome, slot):
            other_root_owners.append((hdir, otid, "home"))
        elif owt and same_path(owt, slot):
            other_root_owners.append((hdir, otid, "worktree"))
        elif owt and is_strict_subpath(owt, slot):
            priors = _read_meta_list(ompath, "prior_worktree")
            if any(same_path(canonical_dir(p) or p, slot) for p in priors):
                other_nested_peers.append((hdir, otid))

    if st_parse_err and other_root_owners:
        # Fail closed when shared slot state cannot be parsed.
        raise CustodyRefusal("slot-owner-claim", "corrupt-pool-state", st_parse_err)

    leg_st, leg_task, leg_home = _read_legacy_slot_owner(slot)
    if leg_st == "unreadable":
        claim_path = slot.parent / ".fm-slot-owner"
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            "unreadable-slot-owner",
            f"REFUSED: task {task_id}'s recorded worktree {slot} carries a slot-owner claim at {claim_path} that cannot be read, so the slot cannot be proved to still be this task's; nothing was changed - not even with --force.",
            raw_verbatim=f"REFUSED: task {task_id}'s recorded worktree {slot} carries a slot-owner claim at {claim_path} that cannot be read, so the slot cannot be proved to still be this task's; nothing was changed - not even with --force.",
        )

    lease_holder = None
    lease_id = None
    peer_ids = tuple(otid for _, otid in other_nested_peers)
    peer_set = set(peer_ids)
    leg_foreign = bool(
        leg_st == "present"
        and leg_task
        and (leg_task != task_id or (leg_home and not same_path(leg_home, eff_home)))
        and leg_task not in peer_set
    )
    conflicting = bool(rows and any(r.leased for r in rows) and any(not r.leased for r in rows))
    if rows and not conflicting:
        for r in rows:
            if not r.leased:
                continue
            lh_cur = r.lease_holder or ""
            if lh_cur == RECOVERED_HOLDER or lh_cur.startswith("recovered:") or not lh_cur:
                continue
            lease_holder = lh_cur
            lease_id = r.lease_id
            own, oh, otid, _ = parse_lease_holder(
                lh_cur,
                this_home=eff_home,
                known_homes=inv.homes,
                this_state_dir=eff_state,
                known_state_dirs=inv.state_dirs,
            )
            if own == "other-home" or (own == "this-home" and otid != task_id) or own == "unverified":
                if otid and otid in peer_set:
                    continue
                if own == "unverified" and leg_foreign:
                    break
                if enc_slot is not None:
                    holder_still_live = any(
                        otid == rtid and (not oh or same_path(rhdir, oh))
                        for rhdir, rtid, _, _ in inv.records
                    )
                    if not holder_still_live:
                        ho_ok, _, ho_err = _find_matching_peer_handoff(
                            inv,
                            slot=slot,
                            lease_holder=lh_cur,
                            lease_id=r.lease_id,
                            target_home=eff_home,
                            target_task=task_id,
                        )
                        if ho_err is not None:
                            # fm-guard: slot-owner-claim
                            raise CustodyRefusal("slot-owner-claim", "peer-handoff-unreadable", ho_err)
                        if ho_ok:
                            continue
                if enc_slot is not None and not wt.is_dir():
                    return "keep", slot, lease_id, lease_holder, otid, oh, peer_ids
                if not other_root_owners or (len(other_root_owners) == 1 and other_root_owners[0][1] == otid):
                    return "reassigned", slot, lease_id, lease_holder, otid, oh, peer_ids
                o_h, o_tid, o_fk = other_root_owners[0]
                # fm-guard: slot-owner-claim
                raise CustodyRefusal(
                    "slot-owner-claim",
                    "foreign-slot-claim",
                    f"pool slot {slot} is held by {lh_cur} and is also task {o_tid}'s recorded {o_fk} (home {o_h})",
                )

    if leg_foreign and leg_task:
        if enc_slot is not None and not wt.is_dir():
            return "keep", slot, lease_id, lease_holder, leg_task, leg_home, peer_ids
        return "reassigned", slot, lease_id, lease_holder, leg_task, leg_home, peer_ids

    if enc_slot is not None:
        if other_nested_peers:
            return "peer", enc_slot, lease_id, lease_holder, None, None, peer_ids
        if other_root_owners:
            return "shared", enc_slot, lease_id, lease_holder, other_root_owners[0][1], str(other_root_owners[0][0]), peer_ids
        return "enclosed", enc_slot, lease_id, lease_holder, None, None, peer_ids

    if other_root_owners:
        o_h, o_tid, o_fk = other_root_owners[0]
        msg_sh = f"REFUSED: pool slot {slot} is also task {o_tid}'s recorded {o_fk} (home {o_h}); nothing was removed."
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "shared-slot-collision", msg_sh, raw_verbatim=msg_sh)
    return "exclusive", slot, lease_id, lease_holder, None, None, peer_ids


def _resolve_teardown_route(
    eff_home: Path,
    eff_state: Path,
    task_id: str,
    meta: dict[str, str],
    ports: CustodyPorts,
) -> tuple[str, Path | None, str | None, str | None]:
    rt, slot, lid, lh, _, _, _ = _resolve_teardown_route_detail(eff_home, eff_state, task_id, meta, ports)
    return rt, slot, lid, lh


def _bare_repo_landed_in_copy(copy: Path, bare: Path) -> bool:
    """True iff every file under bare is tracked in copy, has no index flags hiding edits, and has clean status."""
    try:
        rel = os.path.relpath(str(bare), str(copy))
    except ValueError:
        return False
    if rel in (".", "") or rel.startswith(".."):
        return False
    spec = f":(literal){rel.replace(os.sep, '/')}"
    tr = _git(copy, "ls-files", "-z", "--", spec)
    if tr.returncode != 0 or not tr.stdout:
        return False
    fl = _git(copy, "ls-files", "-v", "-z", "--", spec)
    if fl.returncode != 0 or not fl.stdout:
        return False
    for ent in fl.stdout.split("\0"):
        if not ent:
            continue
        if not ent.startswith("H "):
            return False
    st = _git(copy, "-c", "core.fileMode=true", "status", "--porcelain=v1", "-z", "-uall", "--ignored=traditional", "--", spec)
    return st.returncode == 0 and not st.stdout


def _scan_other_repos_in_copy(copy: Path) -> tuple[bool, str | None, str | None]:
    """Scan copy for foreign Git repos, linked worktrees, or non-landed bare repos.

    Returns (ok, found_repo_path, unreadable_error).
    """
    own_res = _git(copy, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if own_res.returncode != 0 or not own_res.stdout.strip():
        return False, None, f"cannot inspect git common dir of {copy}"
    own_common = str(canonical_dir(own_res.stdout.strip()) or normalize_nonexistent_path(own_res.stdout.strip()))
    copy_s = str(canonical_dir(copy) or copy)

    scan_errors: list[str] = []

    def _on_err(exc: OSError) -> None:
        scan_errors.append(str(exc))

    dotgit_dirs: list[Path] = []
    bare_cands: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(copy_s, followlinks=False, onerror=_on_err):
        rel = os.path.relpath(dirpath, copy_s)
        if rel == ".git" or rel.startswith(f".git{os.sep}"):
            dirnames[:] = []
            continue
        depth = 0 if rel == "." else len(Path(rel).parts)
        if depth >= 1 and (".git" in dirnames or ".git" in filenames):
            dotgit_dirs.append(Path(dirpath))
            if ".git" in dirnames:
                dirnames.remove(".git")
        if depth >= 1 and "objects" in dirnames and os.path.basename(dirpath) != ".git":
            obj_p = Path(dirpath)
            if (obj_p / "HEAD").is_file() and (obj_p / "refs").is_dir():
                bare_cands.append(obj_p)

    for d in sorted(dotgit_dirs):
        if same_path(d, copy_s):
            continue
        res = _git(d, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if res.returncode == 0 and res.stdout.strip():
            cand_c = str(canonical_dir(res.stdout.strip()) or normalize_nonexistent_path(res.stdout.strip()))
            if cand_c == own_common or cand_c.startswith(own_common + "/modules/") or (
                cand_c.startswith(own_common + "/worktrees/") and "/modules/" in cand_c[len(own_common) :]
            ):
                continue
        return False, str(d), None

    for bare in sorted(bare_cands):
        if not _bare_repo_landed_in_copy(Path(copy_s), bare):
            return False, str(bare), None

    if scan_errors:
        return False, None, scan_errors[0]
    return True, None, None


def _by_path_check_holders(copy: Path, ports: CustodyPorts) -> tuple[bool, str]:
    """Refuse while any process has copy as cwd or holds an open file inside copy."""
    try:
        procs = ports.runtime.process_snapshot([copy], include_open_files=True)
    except CustodyUnaskedError as exc:
        return False, f"{copy} cannot be proved idle: {exc}"
    live = [p for p in procs if p.pid != os.getpid() and p.comm not in SYSTEM_INDEXER_COMMS]
    if not live:
        return True, ""
    first = live[0]
    via = "cwd" if first.cwd else "an open file"
    held_n = first.held_path or first.cwd or str(copy)
    pids_s = " ".join(str(x) for x in dict.fromkeys(p.pid for p in live))
    return False, f"{copy} is in use: process {first.pid} ({first.comm}) holds {held_n} through {via} (processes holding it: {pids_s})"


def _by_path_audit_shape_ok(record: Path) -> tuple[bool, str]:
    if os.path.lexists(record):
        if os.path.islink(record) or not record.is_file():
            return False, f"{record} is not a regular nonsymlink file"
        try:
            text = _read_regular_bytes(record).decode("utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            return False, f"cannot read {record}: {exc}"
        for ln in text.splitlines():
            cols = ln.split("\t")
            if len(cols) != 6 or any(not c for c in cols):
                return False, f"malformed line in {record}"
    return True, ""


def _release_by_path(req: ReleaseTaskRequest, ports: CustodyPorts) -> ReleaseTaskResult:
    """Recordless nested worktree removal (`teardown --copy <path> --record-id <id>`)."""
    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    if req.copy is None:
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "missing-copy", "teardown --copy requires an isolated worktree path", exit_code=2)
    if req.force or req.drop_file is not None:
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "by-path-forbids-force", "teardown --copy never accepts --force or --drop-file", exit_code=2)

    raw_str = str(req.copy)
    if not raw_str.startswith("/"):
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "relative-path", f"teardown --copy needs an absolute path, not {raw_str}", exit_code=2)
    if any(ch in raw_str for ch in ("\t", "\n", "\r")):
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "control-chars", "teardown --copy path holds a tab or line break", exit_code=2)
    while len(raw_str) > 1 and raw_str.endswith("/"):
        raw_str = raw_str[:-1]
    if os.path.islink(raw_str):
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "symlink-copy", f"teardown --copy takes the copy's own path, and {raw_str} is a symbolic link", exit_code=2)

    canon_dir = canonical_dir(raw_str)
    canon_str = str(canon_dir) if canon_dir is not None else normalize_nonexistent_path(raw_str)
    copy_p = Path(canon_str)
    path_hash = hashlib.sha256(canon_str.encode("utf-8")).hexdigest()[:16]
    rid = req.record_id or f"copy-{path_hash}"
    if not TASK_ID_RE.fullmatch(rid):
        # fm-guard: teardown-by-path
        raise CustodyRefusal("teardown-by-path", "bad-record-id", f"invalid --record-id {rid!r}", exit_code=2)
    if os.path.lexists(eff_state / f"{rid}.meta"):
        # fm-guard: teardown-by-path
        raise CustodyRefusal(
            "teardown-by-path",
            "live-task-id-collision",
            f"record id {rid} names a live task record in {eff_state}, so teardown --copy never takes it as a bundle record id",
            exit_code=2,
        )

    def _refuse(
        rule: str,
        reason_msg: str,
        *,
        guard: str = "teardown-by-path",
        why: str = "",
        pid: int | None = None,
        holder_file: str | None = None,
    ) -> NoReturn:
        if guard != "teardown-by-path" or rule in (
            "copy-worktree-root",
            "copy-head-resolved",
            "copy-ignored-files",
            "copy-anchor-commit",
            "process-cwd-owner",
            "lock-launcher-owner",
            "creation-lock-owner",
            "nonforced-removal",
            "registered-copy-proven",
            "ignored-bytes-preserved",
            "copy-landed",
            "active-record-owner",
            "copy-unowned",
            "inspection-unavailable",
        ):
            env_text = _emit_preservation_refusal(
                eff_home,
                eff_state,
                eff_data,
                eff_config,
                rid,
                rule,
                f"{reason_msg} nothing was removed.",
                canon_str,
                why=why or reason_msg,
                pid=pid,
                holder_file=holder_file,
                by_path_copy=canon_str,
            )
            raw = f"{env_text}\nREFUSED: {reason_msg}; nothing was removed." if env_text else f"REFUSED: {reason_msg}; nothing was removed."
        else:
            raw = f"REFUSED: {reason_msg}; nothing was removed."
        # fm-guard: teardown-by-path
        raise CustodyRefusal(guard, rule, reason_msg, raw_verbatim=raw)

    lock_file = eff_state / f".teardown-copy-{path_hash}.lock"
    with contextlib.ExitStack() as stack:
        # Acquire non-waiting symlink lock compatible with bin/fm-lock.sh
        eff_state.mkdir(parents=True, exist_ok=True)
        lock_tmp = Path(tempfile.mkdtemp(prefix=f".lock-{path_hash}.", dir=str(eff_state)))
        (lock_tmp / "pid").write_text(f"{os.getpid()}\n", encoding="utf-8")
        try:
            os.symlink(str(lock_tmp), lock_file)
        except FileExistsError:
            _try_reclaim_stale_lock(lock_file)
            try:
                os.symlink(str(lock_tmp), lock_file)
            except FileExistsError:
                shutil.rmtree(lock_tmp, ignore_errors=True)
                _refuse("by-path-locked", f"another teardown --copy run holds {canon_str} ({lock_file})")

        def _unlock() -> None:
            with contextlib.suppress(OSError):
                if os.path.islink(lock_file):
                    os.unlink(lock_file)
            shutil.rmtree(lock_tmp, ignore_errors=True)

        stack.callback(_unlock)

        def _locate_registering_clone() -> tuple[str, Path | None, Path | None, str]:
            proj_parent = eff_home / "projects"
            unreadable = ""
            if os.path.lexists(proj_parent):
                try:
                    entries = sorted(os.listdir(proj_parent))
                except OSError:
                    unreadable = f"the project folder {proj_parent} could not be read"
                    entries = []
            else:
                entries = []
            if not os.path.isdir(proj_parent) and os.path.lexists(proj_parent):
                unreadable = f"the project folder {proj_parent} could not be read"

            for nm in entries:
                cand_proj = proj_parent / nm
                if not os.path.isdir(cand_proj):
                    continue
                rc_p = canonical_dir(cand_proj)
                if rc_p is None:
                    unreadable = unreadable or f"the project directory {cand_proj} could not be read"
                    continue
                top_res = _git(rc_p, "rev-parse", "--show-toplevel")
                if top_res.returncode != 0:
                    if os.path.lexists(rc_p / ".git"):
                        unreadable = unreadable or f"the Git repository {rc_p} could not be read"
                    continue
                top_c = canonical_dir(top_res.stdout.strip())
                if top_c is None or not same_path(top_c, rc_p):
                    continue
                clone_cand: Path | None = None
                if is_strict_subpath(copy_p, rc_p):
                    clone_cand = rc_p
                else:
                    enc = _enclosing_pool_slot(rc_p, copy_p)
                    if enc is not None:
                        clone_cand = enc
                if clone_cand is None:
                    continue
                try:
                    reg_list = _find_registered_nested_copies(clone_cand)
                except CustodyUnaskedError:
                    unreadable = unreadable or f"the clone {clone_cand}'s registered worktrees could not be read"
                    continue
                if any(same_path(r, copy_p) for r in reg_list):
                    return "found", rc_p, clone_cand, ""
            if unreadable:
                return "unreadable", None, None, unreadable
            return "absent", None, None, ""

        audit_log = eff_data / "record-less-copy-removals.log"
        loc_st, proj_root, clone_root, loc_err = _locate_registering_clone()
        if not os.path.lexists(copy_p):
            if loc_st == "found":
                _refuse(
                    "missing-still-registered",
                    f"{canon_str} is gone but {clone_root} still registers it; this mode never prunes a registration - once it is checked, git -C {clone_root} worktree prune clears it",
                )
            if loc_st == "unreadable":
                _refuse("inspection-unavailable", f"{canon_str} is gone, but {loc_err}, so whether a clone still registers it is unknown")
            matched_row: str | None = None
            if audit_log.is_file() and not audit_log.is_symlink():
                for ln in _read_regular_bytes(audit_log).decode("utf-8", errors="replace").splitlines():
                    cols = ln.split("\t")
                    if len(cols) >= 6 and cols[3] == canon_str:
                        matched_row = ln
            if matched_row is None:
                _refuse("missing-no-audit", f"there is no copy at {canon_str}, and no audit record in {audit_log} names it")
            cols = matched_row.split("\t")
            print(
                f"teardown: {canon_str} is already gone, and this run removed nothing: the audit record in {audit_log} shows its removal was authorized at {cols[0]} for HEAD {cols[4]} (proof: {cols[5]}).",
                file=sys.stderr,
            )
            return ReleaseTaskResult("by-path", rid, "by-path", None, None, messages=(f"{canon_str} already absent (audited)",))

        if loc_st == "unreadable":
            _refuse("inspection-unavailable", f"{loc_err}, so whether it registers {canon_str} is unknown")
        if loc_st != "found" or proj_root is None or clone_root is None:
            _refuse(
                "not-registered-copy",
                f"{canon_str} is not a worktree registered strictly inside a project clone of this home ({eff_home}/projects) or a Treehouse slot of one; a slot, a clone, an unregistered directory and a path elsewhere are never removed here",
            )

        def _check_all_by_path_proofs(*, allow_bundle: bool, store_bundle: bool) -> tuple[LandedVerdict, list[str], str]:
            inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
            if not inv.complete:
                _refuse("inspection-unavailable", "; ".join(inv.notes))
            for hdir, tid_rec, mp_rec, _fields in inv.records:
                for k in ("worktree", "home", "prior_worktree"):
                    for val in _read_meta_list(mp_rec, k):
                        if val and paths_overlap(val, copy_p):
                            _refuse(
                                "active-record-owner",
                                f"copy {canon_str} is not removed (rule=active-record-owner): task {tid_rec}'s active record names it as its {k}",
                            )

            # Pool slot claim / lease check on enclosing slot
            if is_pool_slot(proj_root, clone_root):
                sf = clone_root.parent.parent / "treehouse-state.json"
                if os.path.lexists(sf):
                    try:
                        st = parse_treehouse_state_strict(sf)
                    except ValueError as exc:
                        _refuse("inspection-unavailable", str(exc))
                    for r in _match_slot_rows(st, clone_root):
                        if r.leased:
                            own, oh, otid, _ = parse_lease_holder(
                                r.lease_holder,
                                this_home=eff_home,
                                known_homes=inv.homes,
                                this_state_dir=eff_state,
                                known_state_dirs=inv.state_dirs,
                            )
                            if otid and any(o_tid == otid for _, o_tid, _, _ in inv.records):
                                _refuse("active-record-owner", f"pool slot {clone_root} is claimed by task {otid}; tear that task down with bin/fm-teardown.sh {otid}")
                            if own == "unverified":
                                _refuse("inspection-unavailable", f"pool slot {clone_root} carries unverified lease {r.lease_holder}")
                lst, ltask, _lhome = _read_legacy_slot_owner(clone_root)
                if lst == "unreadable":
                    _refuse("inspection-unavailable", f"the owner claim of pool slot {clone_root} cannot be read, so who the slot belongs to is unknown")
                if lst == "present" and ltask:
                    for _, o_tid, o_state, _ in [(h, ot, mp.parent, f) for h, ot, mp, f in inv.records]:
                        if o_tid == ltask:
                            _refuse("active-record-owner", f"pool slot {clone_root} is claimed by task {ltask}, whose record is live in {o_state}; tear that task down with bin/fm-teardown.sh {ltask}")

            # Holders (cwd and open files via lsof -nP)
            hok, hmsg = _by_path_check_holders(copy_p, ports)
            if not hok:
                _refuse("process-cwd-owner", hmsg, guard="teardown-process-reap-custody")

            # LaunchAgents
            _check_launch_agents_unloaded([copy_p], ports, project=proj_root, home=eff_home, state_dir=eff_state)

            # Inner registered worktrees & unregistered/bare repos
            try:
                inner = _find_registered_nested_copies(copy_p)
            except CustodyUnaskedError as exc:
                _refuse("inspection-unavailable", f"registered worktrees inside {canon_str} cannot be listed: {exc}")
            for inc in inner:
                if os.path.exists(inc):
                    _refuse("registered-copy-proven", f"{canon_str} holds registered worktree {inc}, which removing it would delete; remove or prove that worktree first")
            o_ok, o_repo, o_err = _scan_other_repos_in_copy(copy_p)
            if not o_ok:
                if o_repo:
                    _refuse("registered-copy-proven", f"{canon_str} holds Git repository {o_repo} that no clone registers, which removing it would delete with its commits; remove it or land its commits first")
                _refuse("inspection-unavailable", f"{canon_str} could not be scanned for other Git repositories ({o_err})")

            # Cleanliness (strict: allow .claude untracked or match foreign copy cleanliness)
            clean, dirty, derr = _worktree_dirty_entries(copy_p, allow_claude_untracked=True)
            if derr:
                _refuse("inspection-unavailable", derr)
            if not clean:
                _refuse("copy-preserved", f"copy {canon_str} is not removed: it has uncommitted or untracked-unignored changes ({', '.join(dirty[:5])})", guard="pooled-copy-no-discard")

            # Unique ignored files outside .claude / .opencode / regenerable are refused by foreign-copy rules
            try:
                uniq_ign = preservable_ignored_entries(copy_p, mode="default")
            except CustodyUnaskedError as exc:
                _refuse("inspection-unavailable", f"its ignored files could not be listed: {exc}")
            if uniq_ign:
                why_ign = f"it holds ignored files that exist nowhere else: {' '.join(sorted(set(uniq_ign)))}"
                _refuse("copy-ignored-files", f"copy {canon_str} is not removed (rule=copy-ignored-files): {why_ign}", guard="nested-copy-ignored-bytes-preserved", why=why_ign)

            lk_cur, lpid_cur, lfile_cur = _read_vernant_creation_lock(copy_p)
            if lk_cur == "vernant":
                if lpid_cur and lfile_cur is not None:
                    lst_cur, lnote_cur = _check_lock_launcher_live(lpid_cur, lfile_cur)
                    if lst_cur != "gone":
                        _refuse(
                            "lock-launcher-owner",
                            f"creation-lock launcher process {lpid_cur} may still be running{lnote_cur}",
                            pid=lpid_cur,
                        )
            elif lk_cur == "other":
                _refuse("creation-lock-owner", f"{canon_str} is locked by something other than Vernant's creation lock", guard="nested-copy-vernant-closeout")
            elif lk_cur != "absent":
                _refuse("inspection-unavailable", f"{canon_str} has an unreadable creation lock ({lk_cur})", guard="nested-copy-vernant-closeout")

            away_flag = (eff_state / ".afk").exists() or (eff_state / ".afk-contract").exists()
            lv = prove_landed(
                proj_root,
                copy_p,
                ports=ports,
                fetch=True,
                allow_verified_bundle=allow_bundle,
                bundle_file=req.bundle_file,
                data_dir=eff_data,
                task_id=rid,
                removal_roots=(copy_p,),
                require_captain_call=True,
                retry_action="run the same teardown --copy command again",
                idle_reap_admission=req.idle_reap_admission,
                actor=req.actor,
                away_or_quiet=away_flag,
                store_bundle=store_bundle,
                bundle_stage_dir=req.run_dir if store_bundle else None,
                by_path=True,
            )
            if not lv.landed:
                if lv.unasked_reason:
                    _refuse("inspection-unavailable", f"its landing could not be checked ({lv.unasked_reason})")
                fm_guard_event("teardown-unlanded", "deny", task=rid, head=lv.head_sha, home=eff_home, state_dir=eff_state)
                if lv.detail:
                    print(f"teardown: bundle preservation unavailable: {lv.detail}", file=sys.stderr)
                why_land = f"its HEAD {lv.head_sha[:12]} is not proved landed"
                _refuse("copy-landed", f"copy {canon_str} is not removed (rule=copy-landed): {why_land} ({lv.detail})", guard="teardown-unlanded", why=why_land)

            ret_ign = preservable_ignored_entries(copy_p, mode="retained")
            return lv, ret_ign, lk_cur

        # Pass 1: proof check + closeout readiness check BEFORE audit write or bundle store
        _lv1, _, lock_kind = _check_all_by_path_proofs(allow_bundle=not req.idle_reap_admission, store_bundle=False)
        if lock_kind == "vernant":
            pl = ports.governance.plan_closeout(clone_root, copy_p, timeout_secs=int(os.environ.get("FM_COPY_SWEEP_PLAN_TIMEOUT", "60") or "60"))
            if not pl.eligible:
                if pl.reason == "missing-driver":
                    _refuse("nested-copy-vernant-closeout", f"Vernant's creation lock holds {canon_str}, and {pl.detail}", guard="nested-copy-vernant-closeout")
                _refuse(
                    "nested-copy-vernant-closeout",
                    f"Vernant's creation lock holds {canon_str}, and Vernant's closeout driver would not release it ({pl.reason}: {pl.detail})",
                    guard="nested-copy-vernant-closeout",
                )

        # Pass 2: final re-proof + re-holder check RIGHT BEFORE bundle store + audit log + removal
        lv2, ret_ign, lock_kind = _check_all_by_path_proofs(allow_bundle=not req.idle_reap_admission, store_bundle=True)

        # Preserve .claude/.opencode retained ignored entries if present before disposal
        if ret_ign:
            try:
                _preserve_ignored_safe(
                    copy_p,
                    eff_data / rid / "nested-copy-preserved",
                    ret_ign,
                    hash_len=64,
                    run_dir=req.run_dir,
                    removal_roots=(copy_p,),
                    project=proj_root,
                )
            except (CustodyRefusal, OSError, ValueError) as exc:
                _refuse(
                    "ignored-bytes-preserved",
                    f"the ignored files of copy {canon_str} could not be preserved in {eff_data / rid / 'nested-copy-preserved'}: {exc}",
                    guard="nested-copy-ignored-bytes-preserved",
                )

        # Write durable audit line in data/record-less-copy-removals.log BEFORE removal
        proof_col = f"bundle {lv2.bundle_stored}" if lv2.method == "verified_bundle" and lv2.bundle_stored else "landed"
        eff_data.mkdir(parents=True, exist_ok=True)
        shape_ok, shape_err = _by_path_audit_shape_ok(audit_log)
        if not shape_ok:
            _refuse("inspection-unavailable", f"the audit record {audit_log} cannot be written ({shape_err}), and nothing is removed without it")
        existing_rows = _read_regular_bytes(audit_log).decode("utf-8", errors="replace").splitlines() if audit_log.is_file() else []
        already = any(
            len(c := r.split("\t")) >= 6 and c[1] == rid and c[3] == canon_str and c[4] == lv2.head_sha
            for r in existing_rows
        )
        if already:
            print(f"teardown: the audit record for this copy and HEAD is already in {audit_log}", file=sys.stderr)
        else:
            utc_ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            clone_s = fm_refuse_text(str(clone_root))
            new_line = f"{utc_ts}\t{rid}\t{clone_s}\t{canon_str}\t{lv2.head_sha}\t{proof_col}\n"
            try:
                with open(audit_log, "a", encoding="utf-8") as af:
                    af.write(new_line)
            except OSError as exc:
                _refuse("inspection-unavailable", f"the audit record {audit_log} cannot be written ({exc}), and nothing is removed without it")

        # Execute removal via Vernant driver (when locked by Vernant) or git worktree remove
        if lock_kind == "vernant":
            out = ports.governance.execute_closeout(clone_root, copy_p)
            if not out.released:
                ref_msg = _save_closeout_refusal_output("foreign", copy_p, out, eff_data, rid)
                # fm-guard: nested-copy-vernant-closeout
                raise CustodyRefusal(
                    "nested-copy-vernant-closeout",
                    "vernant-closeout-refused",
                    ref_msg,
                    raw_verbatim=ref_msg,
                )
        else:
            protected = _git_copy_protects(copy_p)
            rem = _git(clone_root, "worktree", "remove", canon_str)
            if rem.returncode != 0:
                if protected and rem.returncode == 128:
                    _refuse("nonforced-removal", f"git worktree remove would not remove copy {canon_str} without force", guard="nested-copy-vernant-closeout")
                _refuse("inspection-unavailable", f"git worktree remove failed for copy {canon_str} (exit {rem.returncode}): {rem.stderr.strip()}")

        if os.path.lexists(copy_p) or any(same_path(r, copy_p) for r in _find_registered_nested_copies(clone_root)):
            _refuse("teardown-by-path", f"{canon_str} is still present or registered after its release")

        print(
            f"teardown: removed record-less copy {canon_str} (HEAD {lv2.head_sha}, proof: {proof_col}); audit record: {audit_log}",
            file=sys.stderr,
        )
        return ReleaseTaskResult(
            stage="by-path",
            task_id=rid,
            route="by-path",
            plan_file=None,
            returned_slot=None,
            landed_method=lv2.method,
            messages=(f"removed isolated copy {canon_str}",),
            bundle_stored=str(lv2.bundle_stored) if lv2.bundle_stored else None,
            bundle_source=lv2.bundle_source,
            bundle_sha256=lv2.bundle_sha256,
            bundle_tips=lv2.bundle_tips,
        )


def _pr_record_from_plan(plan_obj: dict[str, Any]) -> PrRecord | None:
    raw = plan_obj.get("pr_record")
    if not isinstance(raw, dict):
        return None
    prov = raw.get("provider")
    url = raw.get("url")
    num = raw.get("number")
    if prov not in ("github", "forgejo") or not url or not isinstance(num, int):
        return None
    return PrRecord(
        provider=prov,
        url=str(url),
        number=num,
        merged=bool(raw.get("merged")),
        head_sha=str(raw.get("head_sha") or ""),
        merge_commit_sha=str(raw["merge_commit_sha"]) if raw.get("merge_commit_sha") else None,
        head_branch=str(raw["head_branch"]) if raw.get("head_branch") else None,
    )


def _save_closeout_refusal_output(
    kind_label: str,
    copy: Path,
    out: CloseoutOutcome,
    data_dir: Path,
    task_id: str,
) -> str:
    """Save full closeout driver refusal output cleanly under data_dir/<task_id> and format refusal."""
    full_out = out.combined_output or out.detail or ""
    rc = out.exit_code if out.exit_code is not None and out.exit_code != 0 else 1
    task_dir = data_dir / task_id
    saved_note = f"full output could not be saved under {fm_refuse_text(str(task_dir))}"
    try:
        task_dir.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix="vernant-closeout.", dir=str(task_dir))
        try:
            os.chmod(fd, 0o600)
            os.write(fd, full_out.encode("utf-8", errors="surrogateescape"))
        finally:
            os.close(fd)
        saved_note = f"full output: {fm_refuse_text(tmp_name)}"
    except OSError:
        pass
    lines = [
        f"REFUSED: Vernant's closeout driver did not release {kind_label} copy {fm_refuse_text(str(copy))} (exit {rc}): {saved_note}"
    ]
    tail_lines = full_out.splitlines()[-20:] if full_out else ([out.detail] if out.detail else [])
    for ln in tail_lines:
        lines.append(f"  {fm_refuse_text(ln)}")
    return "\n".join(lines)


def _release_slot_currency(
    project: Path | None,
    slot_p: Path,
    ports: CustodyPorts,
) -> tuple[Literal["current", "superseded", "unreadable"], tuple[str, list[dict[str, Any]]] | None]:
    """Classify whether slot_p sits in project's current pool without reading status when pool-dir suffices."""
    if project is None or not project.is_dir():
        return "current", None
    canon_s = canonical_dir(slot_p) or Path(normalize_nonexistent_path(slot_p))
    cur_pool = ports.treehouse.pool_dir(project)
    if cur_pool is not None:
        cur_c = canonical_dir(cur_pool) or cur_pool
        if is_strict_subpath(canon_s, cur_c):
            return "current", None
        return "superseded", None
    st_kind, st_rows = ports.treehouse.pool_status_rows(project)
    if st_kind != "ok":
        return "unreadable", (st_kind, st_rows)
    if any(r.get("path") and same_path(canonical_dir(r["path"]) or r["path"], canon_s) for r in st_rows):
        return "current", (st_kind, st_rows)
    return "superseded", (st_kind, st_rows)


def _is_superseded_pool_slot(project: Path | None, slot_p: Path, ports: CustodyPorts) -> bool:
    cur, _ = _release_slot_currency(project, slot_p, ports)
    return cur == "superseded"


def _ensure_durable_lease_detailed(
    eff_home: Path,
    tid: str,
    slot_p: Path,
    desired_holder: str,
    ports: CustodyPorts,
    *,
    project: Path | None = None,
    check_currency: bool = True,
    allow_holders: Sequence[str] = (),
    holder_home: Path | None = None,
) -> tuple[bool, str | None, str | None, str, bool, str | None, tuple[str, list[dict[str, Any]]] | None]:
    """Ensure slot_p carries a durable lease; return `(held_ok, lease_id, lease_holder, err, project_fallback, superseded_slot_name, preloaded_status)`."""
    sf = slot_p.parent.parent / "treehouse-state.json"
    if not os.path.lexists(sf):
        return False, None, None, f"pool slot {slot_p} has 'unknown' pool state at {sf} (missing)", True, None, None
    try:
        st = parse_treehouse_state_strict(sf)
    except ValueError as exc:
        return False, None, None, f"pool slot {slot_p} has 'unknown' pool state ({exc})", True, None, None
    rows = _match_slot_rows(st, slot_p)
    if not rows:
        return False, None, None, f"pool slot {slot_p} has 'unknown' pool state (missing in {sf})", True, None, None
    slot_name = next((r.name for r in rows if r.name), None)
    same_name_rows = [r for r in st.rows if slot_name and r.name == slot_name]
    if any(r.lease_holder == RECOVERED_HOLDER or (r.lease_holder or "").startswith("recovered:") for r in rows):
        return False, None, None, f"pool slot {slot_p} carries 'recovered' lease state in {sf}", True, None, None
    if (len(rows) > 1 or len(same_name_rows) > 1) and any(r.leased for r in rows) and any(not r.leased for r in [*rows, *same_name_rows]):
        return False, None, None, f"pool slot {slot_p} has 'conflicting' lease records in {sf}", True, None, None

    check_home = holder_home or eff_home
    allowed_set = set(allow_holders)

    def _holder_ok(lh_val: str) -> tuple[bool, str, str | None]:
        own_c, _, otid_c, _ = parse_lease_holder(lh_val, this_home=check_home)
        if own_c != "this-home" and holder_home is not None and not same_path(holder_home, eff_home):
            own_e, _, otid_e, _ = parse_lease_holder(lh_val, this_home=eff_home)
            if own_e == "this-home" and otid_e in allowed_set:
                return True, own_e, otid_e
        ok = (
            lh_val == tid
            or lh_val == desired_holder
            or lh_val in allowed_set
            or (own_c == "this-home" and (otid_c == tid or otid_c in allowed_set))
        )
        return ok, own_c, otid_c

    if all(r.leased for r in rows):
        rp = rows[0]
        lh = rp.lease_holder or ""
        holder_matches, own, otid = _holder_ok(lh)
        if not holder_matches:
            return False, None, None, f"pool slot {slot_p} is already leased to {lh!r}, not {tid!r}", False, None, None
        sup_name: str | None = None
        pre_st: tuple[str, list[dict[str, Any]]] | None = None
        if check_currency and project is not None and (lh == tid or (own == "this-home" and otid == tid)):
            cur, pre_st = _release_slot_currency(project, slot_p, ports)
            if cur == "superseded":
                sup_name = slot_name or ""
        return True, rp.lease_id, rp.lease_holder, "", False, sup_name, pre_st
    if len(rows) > 1 or (slot_name and len(same_name_rows) > 1 and any(r.leased for r in same_name_rows)):
        return False, None, None, f"pool slot {slot_p} has 'conflicting' lease records in {sf}", True, None, None

    if hasattr(ports.treehouse, "lease_support"):
        supports_lease, supports_path, sup_note = ports.treehouse.lease_support(project or slot_p.parent.parent)
    else:
        supports_lease, supports_path, sup_note = True, True, ""
    if not supports_lease:
        return (
            False,
            None,
            None,
            f"pool slot {slot_p} is unleased and the installed treehouse has no lease command to reserve it ({sup_note})",
            True,
            None,
            None,
        )

    pre_st = None
    is_sup = False
    if not supports_path:
        cur, pre_st = _release_slot_currency(project, slot_p, ports)
        if cur == "superseded":
            # fm-guard: teardown-superseded-slot-lease
            return (
                False,
                None,
                None,
                f"pool slot {slot_p} is not in the project's current Treehouse pool, so it is not leased by slot name, which would hold a different copy",
                True,
                slot_name or "",
                pre_st,
            )
        if cur == "unreadable":
            return (
                False,
                None,
                None,
                f"pool slot {slot_p} cannot be placed in the project's current Treehouse pool because treehouse status cannot be read, so it is not leased by slot name",
                True,
                None,
                pre_st,
            )
    else:
        is_sup = False

    try:
        lres = ports.treehouse.lease_path(
            slot_p,
            lease_holder=desired_holder,
            project=project,
            slot_name=slot_name,
            superseded=is_sup,
        )
        try:
            st_post = parse_treehouse_state_strict(sf)
            post_rows = _match_slot_rows(st_post, slot_p)
            if post_rows and all(rp.leased for rp in post_rows) and not any(
                rp.lease_holder == RECOVERED_HOLDER or (rp.lease_holder or "").startswith("recovered:") for rp in post_rows
            ):
                rp = post_rows[0]
                post_lh = rp.lease_holder or ""
                if post_lh:
                    post_ok, _, _ = _holder_ok(post_lh)
                    if not post_ok:
                        return False, None, None, f"pool slot {slot_p} is leased to {post_lh!r}, not {tid!r}", False, None, pre_st
                return True, rp.lease_id or lres.get("lease_id"), rp.lease_holder or desired_holder, "", False, None, pre_st
        except ValueError as exc:
            return False, None, None, f"unknown pool state after lease ({exc})", False, None, pre_st
        return False, None, None, f"treehouse lease did not mark {slot_p} leased in {sf}", False, None, pre_st
    except CustodyUnaskedError as exc:
        msg_e = str(exc)
        is_fb = (
            "no lease command" in msg_e
            or "treehouse status cannot be read" in msg_e
            or "current Treehouse pool" in msg_e
            or "treehouse lease --path" in msg_e
        )
        return False, None, None, msg_e, is_fb, (slot_name or "" if is_sup else None), pre_st


def _ensure_durable_lease(
    eff_home: Path,
    tid: str,
    slot_p: Path,
    desired_holder: str,
    ports: CustodyPorts,
    *,
    project: Path | None = None,
) -> tuple[bool, str | None, str | None, str]:
    """Ensure slot_p carries a durable lease in treehouse-state.json; return (held_ok, lease_id, lease_holder, err)."""
    ok_l, lid, lhold, err_l, _fb, _sup, _pre = _ensure_durable_lease_detailed(
        eff_home, tid, slot_p, desired_holder, ports, project=project
    )
    return ok_l, lid, lhold, err_l


def _dispose_own_locked_copy(
    *,
    proj: Path,
    slot_pre: Path,
    copy: Path,
    own_nested_copies: Sequence[Path],
    tid: str,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    pr_url: str | None,
    branch: str,
    base_branch: str | None,
    delivery_mode: str,
    bundle_file: Path | None,
    removal_roots: Sequence[Path],
    removed_refs: Sequence[str],
    idle_reap_admission: bool,
    actor: str,
    away_flag: bool,
    run_dir: Path | None,
    ports: CustodyPorts,
) -> tuple[bool, Path | None]:
    """Dispose one Vernant-locked own nested copy cleanly or judge retained receipt.

    Returns `(kept_retained, receipt_path)`.
    """
    canon_c = canonical_dir(copy) or copy
    lk_kind, lk_pid, lk_file = _read_vernant_creation_lock(canon_c)
    if lk_kind != "vernant" or lk_file is None:
        # fm-guard: nested-copy-vernant-closeout
        raise CustodyRefusal(
            "nested-copy-vernant-closeout",
            "lock-changed",
            f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))} is not locked by Vernant's creation lock any more; it was not removed.",
            raw_verbatim=f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))} is not locked by Vernant's creation lock any more; it was not removed.",
        )
    if lk_pid:
        lst, lnote = _check_lock_launcher_live(lk_pid, lk_file)
        if lst != "gone":
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal(
                "teardown-process-reap-custody",
                "lock-launcher-live",
                f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))}'s creation-lock launcher process {lk_pid} may still be running{lnote}; it was not removed.",
            )

    dest_parent = eff_data / tid / "nested-copy-preserved"
    try:
        preserve_dir = _own_preserve_prepare(
            canon_c,
            dest_parent,
            removal_roots=removal_roots,
            project=proj,
            run_dir=run_dir,
        )
    except (CustodyRefusal, OSError, ValueError) as exc:
        env = _emit_preservation_refusal(
            eff_home,
            eff_state,
            eff_data,
            eff_config,
            tid,
            "ignored-bytes-preserved",
            f"the ignored files of own nested copy {canon_c} could not be preserved in {dest_parent} ({exc}); it was not removed.",
            str(canon_c),
        )
        msg = f"{env}\nREFUSED: the ignored files of own nested copy {fm_refuse_text(str(canon_c))} could not be preserved in {fm_refuse_text(str(dest_parent))}: {exc}; it was not removed."
        # fm-guard: nested-copy-ignored-bytes-preserved
        raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "ignored-bytes-preserved", msg, raw_verbatim=msg) from exc

    matched, rec_p, ans_stdout = _retained_matches(eff_data, tid, canon_c)
    if matched and rec_p is not None and ans_stdout is not None:
        _retained_judge(
            project=proj,
            copy=canon_c,
            record=rec_p,
            answer_stdout=ans_stdout,
            preserve_dir=preserve_dir,
            dest_parent=dest_parent,
            own_nested_copies=own_nested_copies,
            task_id=tid,
            pr_url=pr_url,
            branch=branch,
            base_branch=base_branch,
            delivery_mode=delivery_mode,
            bundle_file=bundle_file,
            data_dir=eff_data,
            removal_roots=removal_roots,
            removed_refs=removed_refs,
            idle_reap_admission=idle_reap_admission,
            actor=actor,
            away_flag=away_flag,
            ports=ports,
            run_dir=run_dir,
        )
        return True, rec_p

    record = _retained_receipt_path(eff_data, canon_c)
    try:
        rec_exists = os.lstat(record) is not None
    except (FileNotFoundError, NotADirectoryError):
        rec_exists = False
    except OSError as exc:
        msg = f"REFUSED: the record {fm_refuse_text(str(record))} of own nested copy {fm_refuse_text(str(canon_c))} cannot be read ({exc}), so what Vernant's closeout driver already answered is unknown; the driver was not asked, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-record-unreadable", msg, raw_verbatim=msg) from exc
    if rec_exists and (record.is_symlink() or not record.is_file() or not os.access(record, os.R_OK)):
        msg = f"REFUSED: the record {fm_refuse_text(str(record))} of own nested copy {fm_refuse_text(str(canon_c))} cannot be read, so what Vernant's closeout driver already answered is unknown; the driver was not asked, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-record-unreadable", msg, raw_verbatim=msg)

    try:
        lock_sha = hashlib.sha256(lk_file.read_bytes()).hexdigest()
        identity = _copy_identity_str(canon_c)
        if not identity:
            raise ValueError("missing copy identity")
        head_s, st_s, pl_s = _retained_snapshot(canon_c)
    except (CustodyUnaskedError, OSError, ValueError) as exc:
        msg = f"REFUSED: the identity, creation lock or state of own nested copy {fm_refuse_text(str(canon_c))} cannot be read ({exc}), so an answer of Vernant's closeout driver could not be recorded against it; the driver was not asked, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-metadata-unreadable", msg, raw_verbatim=msg) from exc

    refused_p = _retained_refused_path(eff_data, tid, canon_c)

    def _dir_writable_for_new(p: Path) -> bool:
        try:
            p.parent.mkdir(parents=True, exist_ok=True)
        except OSError:
            return False
        if os.path.lexists(p):
            return not p.is_symlink() and p.is_file() and os.access(p, os.W_OK)
        return p.parent.is_dir() and not p.parent.is_symlink() and os.access(p.parent, os.W_OK | os.X_OK)

    if not _dir_writable_for_new(refused_p):
        msg = f"REFUSED: neither the record {fm_refuse_text(str(record))} nor the refusal record {fm_refuse_text(str(refused_p))} of own nested copy {fm_refuse_text(str(canon_c))} is proved writable, so an answer of Vernant's closeout driver could not be recorded; the driver was not asked, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-refused-unwritable", msg, raw_verbatim=msg)
    if not _dir_writable_for_new(record):
        _retained_refused_write(
            eff_data, tid, canon_c, lock_sha, identity,
            f"its record {record} cannot be written (its folder does not take a new file)",
            head_s, st_s, pl_s,
        )
        msg = f"REFUSED: the record {fm_refuse_text(str(record))} of own nested copy {fm_refuse_text(str(canon_c))} cannot be written, so an answer of Vernant's closeout driver could not be recorded; the driver was not asked, the refusal is recorded in {fm_refuse_text(str(refused_p))}, and the task was not closed."
        raise CustodyRefusal("nested-copy-vernant-closeout", "retained-record-unwritable", msg, raw_verbatim=msg)

    at_driver_digest: str | None = None
    driver_rels: list[str] = []
    if preserve_dir is not None:
        driver_rels = _own_preserve_current_rels(canon_c, preserve_dir)
        if not _own_preserve_holds(canon_c, preserve_dir, driver_rels):
            msg = f"REFUSED: the ignored files of own nested copy {fm_refuse_text(str(canon_c))} changed after they were preserved in {fm_refuse_text(str(preserve_dir))}; the driver was not asked, the copy was not removed, and a retry preserves it cleanly."
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "preserve-drifted-before-driver", msg, raw_verbatim=msg)
        at_driver_digest = _retained_digest(canon_c, driver_rels)
    else:
        if _own_preserve_list(canon_c, "selected"):
            msg = f"REFUSED: new ignored files appeared in own nested copy {fm_refuse_text(str(canon_c))} after preserve check; the driver was not asked and the copy was not removed."
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "preserve-appeared-before-driver", msg, raw_verbatim=msg)

    out = ports.governance.execute_closeout(slot_pre, canon_c)
    if out.retained:
        try:
            rec_written = _retained_write(
                eff_data, tid, slot_pre, canon_c, lock_sha, identity, preserve_dir, head_s, st_s, pl_s, out.raw_stdout
            )
        except OSError as exc:
            _retained_refused_write(
                eff_data, tid, canon_c, lock_sha, identity,
                f"Vernant's closeout driver kept it, but its record {record} could not be written ({exc})",
                head_s, st_s, pl_s, answer_stdout=out.raw_stdout,
            )
            msg = f"REFUSED: Vernant's closeout driver kept own nested copy {fm_refuse_text(str(canon_c))}, but its record {fm_refuse_text(str(record))} could not be written ({exc}); the refusal and the driver's answer are recorded in {fm_refuse_text(str(refused_p))}, the task was not closed, and a retry asks the driver nothing while the record cannot be written."
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-write-failed", msg, raw_verbatim=msg) from exc

        _retained_refused_clear(eff_data, tid, canon_c)
        print(
            f"teardown: Vernant's closeout driver kept own nested copy {fm_refuse_text(str(canon_c))}; its answer is recorded in {fm_refuse_text(str(rec_written))}, and the copy is not changed",
            file=sys.stderr,
        )
        try:
            head_s2, st_s2, pl_s2 = _retained_snapshot(canon_c)
        except (CustodyUnaskedError, OSError, ValueError) as exc:
            msg = f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))} could not be read again after Vernant's closeout driver ran ({exc}); the task was not closed."
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-reread-failed", msg, raw_verbatim=msg) from exc
        if (head_s2, st_s2, pl_s2) != (head_s, st_s, pl_s):
            msg = f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))} changed while Vernant's closeout driver ran; the task was not closed, and a retry assesses the changed copy afresh."
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-changed-during-driver", msg, raw_verbatim=msg)

        _retained_judge(
            project=proj,
            copy=canon_c,
            record=rec_written,
            answer_stdout=out.raw_stdout,
            preserve_dir=preserve_dir,
            dest_parent=dest_parent,
            own_nested_copies=own_nested_copies,
            task_id=tid,
            pr_url=pr_url,
            branch=branch,
            base_branch=base_branch,
            delivery_mode=delivery_mode,
            bundle_file=bundle_file,
            data_dir=eff_data,
            removal_roots=removal_roots,
            removed_refs=removed_refs,
            idle_reap_admission=idle_reap_admission,
            actor=actor,
            away_flag=away_flag,
            ports=ports,
            run_dir=run_dir,
        )
        return True, rec_written

    if not out.released:
        ref_msg = _save_closeout_refusal_output("own nested", canon_c, out, eff_data, tid)
        # fm-guard: nested-copy-vernant-closeout
        raise CustodyRefusal("nested-copy-vernant-closeout", "vernant-closeout-failed", ref_msg, raw_verbatim=ref_msg)

    if os.path.lexists(canon_c) or any(same_path(r, canon_c) for r in _find_registered_nested_copies(slot_pre)):
        msg = f"REFUSED: own nested copy {fm_refuse_text(str(canon_c))} is still present or registered after its release; the pool slot was not returned."
        raise CustodyRefusal("nested-copy-vernant-closeout", "still-present-after-release", msg, raw_verbatim=msg)

    if preserve_dir is not None and driver_rels:
        try:
            after_d = _retained_digest(preserve_dir / "files", driver_rels)
        except OSError:
            after_d = ""
        if after_d != at_driver_digest:
            msg = f"REFUSED: Vernant's closeout driver released own nested copy {fm_refuse_text(str(canon_c))}, but its preserve {fm_refuse_text(str(preserve_dir))} no longer holds the bytes the copy held when the driver was asked; the task was not closed."
            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "preserve-tampered-after-driver", msg, raw_verbatim=msg)

    _retained_refused_clear(eff_data, tid, canon_c)
    _emit_preservation_outcome(eff_home, "retry-succeeded", str(canon_c), tid)
    print(f"teardown: removed landed own nested copy {fm_refuse_text(str(canon_c))} from pool slot {fm_refuse_text(str(slot_pre))}", file=sys.stderr)
    return False, None


def release_task(req: ReleaseTaskRequest, ports: CustodyPorts) -> ReleaseTaskResult:
    """Sole atomic custody-disposal transaction (`prepare` -> `mark-closing` -> `reap` -> endpoint close -> `finalize` before meta/status removal)."""
    if req.copy is not None:
        return _release_by_path(req, ports)
    if not req.task_id:
        # fm-guard: teardown-entry-preflight
        raise CustodyRefusal("teardown-entry-preflight", "missing-task-id", "release_task requires task_id or --copy")

    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    tid = req.task_id
    meta_path = eff_state / f"{tid}.meta"
    if not os.path.lexists(meta_path) or meta_path.is_symlink() or not meta_path.is_file():
        # fm-guard: teardown-entry-preflight
        raise CustodyRefusal("teardown-entry-preflight", "missing-meta", f"no regular task record at {meta_path}")
    meta = _read_meta(meta_path)
    plan_path = req.plan_file or (eff_state / f".{tid}.custody-plan.json")

    if req.stage == "prepare":
        return _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    if req.stage == "mark-closing":
        return _release_mark_closing(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    if req.stage == "reap":
        return _release_reap(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    if req.stage == "finalize":
        return _release_finalize(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)

    prep_res = _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    mc_res = _release_mark_closing(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports, prior_prepare=prep_res)
    if mc_res.needs_reassigned_reproof:
        prep_res = _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    _release_reap(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports, prior_prepare=prep_res)
    return _release_finalize(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports, prior_prepare=prep_res)


def _own_copy_anchored(proj: Path, task_id: str, head_sha: str) -> bool:
    if not head_sha or not SHA_RE.match(head_sha):
        return False
    refs_r = _git(proj, "for-each-ref", "--format=%(objectname)", f"refs/fm/anchor/{task_id}-*")
    if refs_r.returncode != 0:
        return False
    for sha in refs_r.stdout.splitlines():
        s = sha.strip()
        if s == head_sha or (s and _git(proj, "merge-base", "--is-ancestor", head_sha, s).returncode == 0):
            return True
    return False


def _raise_if_pipeline_silent(lv: LandedVerdict) -> None:
    """Exit 75 without firing teardown-unlanded when the SQLite pipeline run read remained silent/locked."""
    if lv.pipeline_input_silent:
        msg_silent = "unknown: the no-mistakes run record did not answer; retry teardown"
        raise CustodyRefusal(
            "teardown-unlanded",
            "pipeline-input-silent",
            msg_silent,
            exit_code=75,
            retryable_busy=True,
            raw_verbatim=msg_silent,
        )


def _emit_landed_failure_details(lv: LandedVerdict) -> None:
    """Print structured unlanded diagnostics (missing PR-head commits, pipeline input mismatch, bundle hint)."""
    if lv.unproven_commits:
        print(
            "commits whose change is not proven present in the merged PR head:\n" + "\n".join(lv.unproven_commits),
            file=sys.stderr,
        )
    if lv.pipeline_input_reason:
        print(
            "this copy is not proven to be the input of the pipeline run that produced the merged PR head:\n"
            + lv.pipeline_input_reason,
            file=sys.stderr,
        )
    if lv.detail and "bundle preservation unavailable" not in lv.detail:
        print(f"teardown: bundle preservation unavailable: {lv.detail}", file=sys.stderr)


def _refuse_unlanded_ship_verdict(
    lv: LandedVerdict,
    tid: str,
    eff_home: Path,
    eff_state: Path,
) -> NoReturn:
    """Emit structured unlanded verdict diagnostics or exit 75 if the pipeline run record stayed silent."""
    _raise_if_pipeline_silent(lv)
    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=lv.head_sha, home=eff_home, state_dir=eff_state)
    if lv.unasked_reason and "still " in lv.unasked_reason:
        # fm-guard: teardown-unlanded
        raise CustodyRefusal("teardown-unlanded", "pipeline-running", lv.unasked_reason, retryable_busy=True)
    _emit_landed_failure_details(lv)
    # fm-guard: teardown-unlanded
    raise CustodyRefusal(
        "teardown-unlanded",
        "not-landed",
        "REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion.",
        remedy=lv.detail,
        raw_verbatim="REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion.",
    )


def _plan_finalize_started(plan_path: Path, spawn_gen: str, *, state_dir: Path | None = None, task_id: str | None = None) -> bool:
    """True when an earlier teardown of this same spawn generation reserved the slot and did not finish."""
    if state_dir is not None and task_id is not None:
        marker = _custody_close_marker_path(state_dir, task_id)
        if marker.is_file() and not marker.is_symlink():
            try:
                mdata = json.loads(_read_regular_bytes(marker).decode("utf-8"))
                if isinstance(mdata, dict) and mdata.get("spawn_gen", "") == spawn_gen and bool(mdata.get("finalize_started")):
                    return True
            except (OSError, ValueError):
                pass
    if not plan_path.is_file() or plan_path.is_symlink():
        return False
    try:
        prior = json.loads(_read_regular_bytes(plan_path).decode("utf-8"))
    except (OSError, ValueError):
        return False
    return isinstance(prior, dict) and prior.get("spawn_gen", "") == spawn_gen and bool(prior.get("finalize_started"))


def _release_prepare(
    req: ReleaseTaskRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    tid: str,
    meta: dict[str, str],
    plan_path: Path,
    ports: CustodyPorts,
) -> ReleaseTaskResult:
    kind = meta.get("kind") or "ship"
    proj_raw = meta.get("project") or ""
    wt_raw = meta.get("worktree") or ""
    recorded_branch = meta.get("branch") or ""
    branch = recorded_branch or (f"fm/{tid}" if kind == "ship" else "")
    pr_url = meta.get("pr") or None
    delivery_mode = meta.get("mode") or "no-mistakes"
    base_branch = meta.get("base_branch") or None
    backend = meta.get("backend") or "tmux"
    window = meta.get("window") or ""
    spawn_gen = meta.get("spawn_gen") or ""

    if not wt_raw:
        away_empty = (eff_state / ".afk").exists() or (eff_state / ".afk-contract").exists()
        cleanup_rec_empty = meta.get("cleanup_recovery") or ""
        bundle_empty = req.bundle_file or ((eff_state / f"{tid}.teardown-bundle") if (eff_state / f"{tid}.teardown-bundle").exists() else None)
        dropping_empty = bool(req.force and req.drop_file is not None)
        lv_empty: LandedVerdict | None = None
        rec_pr_only_empty = False
        proj_empty = Path(proj_raw) if proj_raw else Path()
        if kind == "scout":
            rep_e = eff_data / tid / "report.md"
            if (not os.path.lexists(rep_e) or rep_e.is_symlink() or not rep_e.is_file() or rep_e.stat().st_size == 0) and not req.force:
                # fm-guard: teardown-unlanded
                raise CustodyRefusal("teardown-unlanded", "scout-report-required", f"scout {tid} lacks nonempty {rep_e}")
            lv_empty = LandedVerdict(True, None, "", "scout report verified (empty worktree)")
        elif kind == "ship" and not dropping_empty:
            rem_roots_empty: list[Path] = []
            if req.task_tmp:
                rem_roots_empty.append(req.task_tmp)
            for st_p in (eff_state / f"{tid}.inbox", eff_state / f"{tid}.git-hooks", eff_state / f".nm-read-cache-{tid}", eff_state / f"{tid}.dsh"):
                rem_roots_empty.append(st_p)
            rem_refs_empty = (
                [ln.strip() for ln in _git(proj_empty, "for-each-ref", "--format=%(refname)", f"refs/heads/archive/{tid}-submitted-*", f"refs/heads/archive/{tid}-pipeline-*").stdout.splitlines() if ln.strip()]
                if proj_raw and proj_empty.is_dir()
                else []
            )
            if proj_raw and proj_empty.is_dir() and branch and _git(proj_empty, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}").returncode == 0:
                lv_empty = prove_landed(
                    proj_empty,
                    proj_empty,
                    ref_target=f"refs/heads/{branch}",
                    pr_url=pr_url,
                    branch=branch,
                    base_branch=base_branch,
                    delivery_mode=delivery_mode,
                    ports=ports,
                    fetch=True,
                    allow_verified_bundle=True,
                    bundle_file=bundle_empty,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_empty,
                    removed_refs=rem_refs_empty,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_empty,
                    bundle_memo_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec_empty,
                )
                if not lv_empty.landed:
                    _raise_if_pipeline_silent(lv_empty)
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=lv_empty.head_sha, home=eff_home, state_dir=eff_state)
                    _emit_landed_failure_details(lv_empty)
                    msg_eu = f"REFUSED: task {tid} records no worktree and its branch {branch} is not proved landed; completion requires a landed branch, a merged PR, or an authorized --force --drop."
                    raise CustodyRefusal("teardown-unlanded", "empty-worktree-unlanded", msg_eu, remedy=lv_empty.detail, raw_verbatim=msg_eu)
            else:
                pr_rec_empty: PrRecord | None = None
                if pr_url:
                    with contextlib.suppress(CustodyUnaskedError):
                        if hasattr(ports.forge, "read_pr_state_only"):
                            pr_rec_empty = ports.forge.read_pr_state_only(proj_empty, pr_url)  # type: ignore[attr-defined]
                        else:
                            pr_rec_empty = ports.forge.read_pr(proj_empty, pr_url, branch)
                if pr_rec_empty is not None and pr_rec_empty.merged:
                    lv_empty = LandedVerdict(True, "merged_pr_ancestor", pr_rec_empty.head_sha, f"merged PR {pr_rec_empty.url}", pr_record=pr_rec_empty)
                    rec_pr_only_empty = True
                else:
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, home=eff_home, state_dir=eff_state)
                    msg_eu2 = f"REFUSED: task {tid} records no worktree and its deliverable is not proved landed; completion requires a landed branch, a recorded PR confirmed merged by the forge, or an authorized --force --drop."
                    raise CustodyRefusal("teardown-unlanded", "empty-worktree-unlanded", msg_eu2, raw_verbatim=msg_eu2)
        plan_obj = {
            "task_id": tid,
            "spawn_gen": spawn_gen,
            "kind": kind,
            "delivery_mode": delivery_mode,
            "project": proj_raw,
            "worktree": "",
            "branch": branch,
            "recorded_branch": recorded_branch,
            "route": "none",
            "landed_method": lv_empty.method if lv_empty else None,
            "recorded_pr_only": rec_pr_only_empty,
            "pr_record": _serialize_report_json(lv_empty.pr_record) if (lv_empty and lv_empty.pr_record is not None) else None,
            "head_sha": lv_empty.head_sha if lv_empty else "",
            "return_slot": None,
            "enclosing_slot": None,
            "enclosing_slot_head": "",
            "own_copy_heads": {},
            "finalize_started": False,
            "owned_pids": [],
            "nested_copies": [],
            "own_nested_copies": [],
            "foreign_copies": [],
            "held_copies": [],
            "held_copy_details": [],
            "matching_retained_copies": [],
            "superseded_slot_name": None,
            "slot_custody": None,
            "peer_ids": [],
            "prior_copies_left": [],
            "bundle_stored": str(lv_empty.bundle_stored) if (lv_empty and lv_empty.bundle_stored) else None,
            "bundle_source": lv_empty.bundle_source if lv_empty else None,
            "bundle_sha256": lv_empty.bundle_sha256 if lv_empty else None,
            "bundle_tips": list(lv_empty.bundle_tips) if lv_empty else [],
        }
        _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
        return ReleaseTaskResult(
            "prepare",
            tid,
            "none",
            plan_path,
            None,
            landed_method=lv_empty.method if lv_empty else None,
            bundle_stored=str(lv_empty.bundle_stored) if (lv_empty and lv_empty.bundle_stored) else None,
            bundle_source=lv_empty.bundle_source if lv_empty else None,
            bundle_sha256=lv_empty.bundle_sha256 if lv_empty else None,
            bundle_tips=lv_empty.bundle_tips if lv_empty else (),
            recorded_pr_only=rec_pr_only_empty,
            head_sha=lv_empty.head_sha if lv_empty else "",
        )

    proj = Path(proj_raw) if proj_raw else Path()
    wt = canonical_dir(wt_raw)
    route, return_slot, lease_id, lease_holder, other_owner, other_home, peer_ids = _resolve_teardown_route_detail(
        eff_home, eff_state, tid, meta, ports
    )
    meta_path = eff_state / f"{tid}.meta"
    prior_raws = _read_meta_list(meta_path, "prior_worktree")
    prior_copies_left: list[str] = []
    prior_inside: list[Path] = []
    if return_slot is not None:
        for pr_s in prior_raws:
            pc = canonical_dir(pr_s) or Path(normalize_nonexistent_path(pr_s))
            if is_at_or_under(pc, return_slot):
                if not same_path(pc, return_slot) and all(not same_path(pc, ex) for ex in prior_inside):
                    prior_inside.append(pc)
            else:
                prior_copies_left.append(pr_s)
    else:
        prior_copies_left = list(prior_raws)

    away_flag = (eff_state / ".afk").exists() or (eff_state / ".afk-contract").exists()
    cleanup_rec = meta.get("cleanup_recovery") or ""
    bundle_cand = req.bundle_file or ((eff_state / f"{tid}.teardown-bundle") if (eff_state / f"{tid}.teardown-bundle").exists() else None)
    lv: LandedVerdict | None = None
    any_bundle_admitted = False
    bundle_slot_tip_admitted = False
    bundle_admitted_path: Path | None = None
    recorded_pr_only = False
    nested_copies: list[str] = []
    own_nested_paths: list[Path] = []
    own_copy_heads: dict[str, str] = {}
    enclosing_slot_head = ""
    foreign_copies: list[str] = []
    held_copies: list[str] = []
    held_copy_details: list[tuple[str, str, str]] = []
    matching_retained_copies: list[str] = []
    owned_procs: list[ProcessEntry] = []
    foreign_owned_procs: list[dict[str, Any]] = []
    la_roots: list[Path] = []
    dropping = bool(req.force and req.drop_file is not None)
    wt_norm = wt or Path(normalize_nonexistent_path(wt_raw))
    enc_slot = _enclosing_pool_slot(proj, wt_norm) if proj_raw else None
    superseded_slot_name: str | None = None

    root_shared_or_reassigned = (route == "reassigned") or (
        route == "shared" and return_slot is not None and wt is not None and same_path(wt, return_slot)
    )

    if route == "reassigned" and other_owner:
        home_note = f" (home {other_home})" if other_home else ""
        print(
            f"warning: task {tid}'s recorded worktree {return_slot or wt_raw} was reassigned to task {other_owner}{home_note}, which claimed that pool slot after this record was written; that slot is no longer {tid}'s, so its processes, copy, and claim are left untouched and only {tid}'s own cleanup runs.",
            file=sys.stderr,
        )

    if root_shared_or_reassigned:
        # Never inspect dirt/HEAD/nested/processes inside a reassigned or shared slot root.
        if kind == "ship" and not dropping:
            pr_rec_rs: PrRecord | None = None
            unasked_rs: str | None = None
            if pr_url:
                try:
                    if hasattr(ports.forge, "read_pr_state_only"):
                        pr_rec_rs = ports.forge.read_pr_state_only(proj, pr_url)  # type: ignore[attr-defined]
                    else:
                        pr_rec_rs = ports.forge.read_pr(proj, pr_url, branch)
                except CustodyUnaskedError as exc:
                    unasked_rs = str(exc)
            if pr_rec_rs is not None and pr_rec_rs.merged:
                lv = LandedVerdict(True, "merged_pr_ancestor", pr_rec_rs.head_sha, f"merged PR {pr_rec_rs.url}", pr_record=pr_rec_rs)
                recorded_pr_only = True
            elif proj_raw and Path(proj_raw).is_dir() and branch and _git(proj, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}").returncode == 0:
                lv = prove_landed(
                    proj,
                    proj,
                    ref_target=f"refs/heads/{branch}",
                    pr_url=pr_url,
                    branch=branch,
                    base_branch=base_branch,
                    delivery_mode=delivery_mode,
                    ports=ports,
                    fetch=True,
                    allow_verified_bundle=False,
                )
                if not lv.landed:
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=lv.head_sha, home=eff_home, state_dir=eff_state)
                    if route == "reassigned" and other_owner:
                        msg_rs = f"REFUSED: task {tid}'s recorded copy {wt_raw} was reassigned to task {other_owner}, but its recorded PR is not confirmed merged and its own branch {branch} is not proved landed; its records stay in place."
                    else:
                        msg_rs = f"REFUSED: task {tid} shares pool slot {return_slot or wt_raw}, but its recorded PR is not confirmed merged and its own branch {branch} is not proved landed; its record and slot claim stay in place."
                    raise CustodyRefusal(
                        "teardown-unlanded",
                        "shared-or-reassigned-unlanded",
                        msg_rs,
                        remedy=lv.detail,
                        raw_verbatim=msg_rs,
                    )
            else:
                fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, home=eff_home, state_dir=eff_state)
                if route == "reassigned" and other_owner:
                    msg_rs2 = f"REFUSED: task {tid}'s recorded copy {wt_raw} was reassigned to task {other_owner}, but its recorded PR is not confirmed merged and its own branch {branch} is not proved landed; its records stay in place."
                else:
                    msg_rs2 = f"REFUSED: task {tid} shares pool slot {return_slot or wt_raw}, but its recorded PR is not confirmed merged and its own branch {branch} is not proved landed; its record and slot claim stay in place."
                raise CustodyRefusal(
                    "teardown-unlanded",
                    "shared-or-reassigned-unlanded",
                    msg_rs2,
                    remedy=unasked_rs or "Land the deliverable before tearing down.",
                    raw_verbatim=msg_rs2,
                )
        if req.task_tmp and req.task_tmp.exists():
            anchor = ports.runtime.endpoint_anchor(backend, window)
            try:
                owned_procs, foreign_hits = _prove_process_custody_ancestry(
                    [req.task_tmp], anchor, ports, task_id=tid, project=proj, home=eff_home, state_dir=eff_state
                )
            except CustodyRefusal:
                if anchor.state != "proven":
                    raise
                owned_procs, foreign_hits = [], []
            if foreign_hits:
                if anchor.state == "proven":
                    print(f"teardown: leaving tasktmp process(es) running in {req.task_tmp} and continuing", file=sys.stderr)
                else:
                    _fp, msg = foreign_hits[0]
                    # fm-guard: teardown-process-reap-custody
                    raise CustodyRefusal("teardown-process-reap-custody", "unproved-process", msg, raw_verbatim=msg)
            elif owned_procs:
                _assert_process_audit_writable(eff_state, tid, owned_procs[0].pid)
    elif wt is None or not _is_git_worktree(wt):
        for pp in prior_inside:
            if (pp.is_dir() or os.path.lexists(pp)) and all(not same_path(pp, ex) for ex in own_nested_paths):
                own_nested_paths.append(pp)
        if kind == "scout":
            rep = eff_data / tid / "report.md"
            if (not os.path.lexists(rep) or rep.is_symlink() or not rep.is_file() or rep.stat().st_size == 0) and not req.force:
                # fm-guard: teardown-unlanded
                raise CustodyRefusal("teardown-unlanded", "scout-report-required", f"scout {tid} lacks nonempty {rep}")
            lv = LandedVerdict(True, None, "", "scout report verified (worktree missing)")
        elif kind == "ship" and not dropping:
            rem_roots_abs: list[Path] = []
            if return_slot:
                rem_roots_abs.append(return_slot)
            rem_roots_abs.extend([op for op in own_nested_paths if all(not same_path(op, r) for r in rem_roots_abs)])
            if req.task_tmp:
                rem_roots_abs.append(req.task_tmp)
            for st_p in (eff_state / f"{tid}.inbox", eff_state / f"{tid}.git-hooks", eff_state / f".nm-read-cache-{tid}", eff_state / f"{tid}.dsh"):
                rem_roots_abs.append(st_p)
            rem_refs_abs = (
                [ln.strip() for ln in _git(proj, "for-each-ref", "--format=%(refname)", f"refs/heads/archive/{tid}-submitted-*", f"refs/heads/archive/{tid}-pipeline-*").stdout.splitlines() if ln.strip()]
                if proj_raw and Path(proj_raw).is_dir()
                else []
            )
            if proj_raw and Path(proj_raw).is_dir() and branch and _git(proj, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}").returncode == 0 and (enc_slot is not None or return_slot is not None):
                lv = prove_landed(
                    proj,
                    proj,
                    ref_target=f"refs/heads/{branch}",
                    pr_url=pr_url,
                    branch=branch,
                    base_branch=base_branch,
                    delivery_mode=delivery_mode,
                    ports=ports,
                    fetch=True,
                    allow_verified_bundle=True,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_abs,
                    removed_refs=rem_refs_abs,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_memo_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec,
                )
                if not lv.landed:
                    _raise_if_pipeline_silent(lv)
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=lv.head_sha, home=eff_home, state_dir=eff_state)
                    _emit_landed_failure_details(lv)
                    raise CustodyRefusal(
                        "teardown-unlanded",
                        "removed-nested-copy-unlanded",
                        f"REFUSED: task {tid}'s copy {wt_raw} is already removed and its branch is not landed ({branch}).",
                        remedy=lv.detail,
                        raw_verbatim=f"REFUSED: task {tid}'s copy {wt_raw} is already removed and its branch is not landed ({branch}).",
                    )
                if lv.method == "verified_bundle":
                    any_bundle_admitted = True
            else:
                pr_rec_abs: PrRecord | None = None
                if pr_url:
                    with contextlib.suppress(CustodyUnaskedError):
                        if hasattr(ports.forge, "read_pr_state_only"):
                            pr_rec_abs = ports.forge.read_pr_state_only(proj, pr_url)  # type: ignore[attr-defined]
                        else:
                            pr_rec_abs = ports.forge.read_pr(proj, pr_url, branch)
                if pr_rec_abs is not None and pr_rec_abs.merged:
                    lv = LandedVerdict(True, "merged_pr_ancestor", pr_rec_abs.head_sha, f"merged PR {pr_rec_abs.url}", pr_record=pr_rec_abs)
                    recorded_pr_only = True
                else:
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, home=eff_home, state_dir=eff_state)
                    raise CustodyRefusal(
                        "teardown-unlanded",
                        "no-worktree-unlanded",
                        f"REFUSED: task {tid}'s copy {wt_raw} is already removed and its branch is not landed; completion requires a recorded GitHub PR confirmed merged by the forge.",
                    )
            if proj_raw and Path(proj_raw).is_dir() and route not in ("peer", "shared", "reassigned", "keep", "orca"):
                own_disposable_abs: list[tuple[Path, str, bool]] = []
                if return_slot is not None and return_slot.is_dir():
                    own_disposable_abs.append((return_slot, f"task {tid}'s claimed pool slot {return_slot}", True))
                for op in prior_inside:
                    if op.is_dir():
                        own_disposable_abs.append((op, f"task {tid}'s recorded prior_worktree {op}", False))
                for op_p, op_lbl, is_slot_root_abs in own_disposable_abs:
                    op_top = _git(op_p, "rev-parse", "--show-toplevel")
                    op_top_c = canonical_dir(op_top.stdout.strip()) if op_top.returncode == 0 and op_top.stdout.strip() else None
                    if op_top_c is None or not same_path(op_top_c, op_p):
                        msg_nr = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, which is not a Git worktree root, so its contents cannot be proved preserved."
                        raise CustodyRefusal("pooled-copy-no-discard", "own-prior-not-worktree-root", msg_nr, raw_verbatim=msg_nr)
                    op_clean, op_dirty, op_err = _worktree_dirty_entries(op_p, exempt_abs_paths=own_nested_paths, allow_claude_untracked=True)
                    if op_err or not op_clean:
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "own-prior-dirty",
                            f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, which has uncommitted or untracked-unignored changes ({op_err or op_dirty[:4]}).",
                        )
                    op_head = _git(op_p, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                    if not op_head:
                        msg_uh = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, whose HEAD cannot be resolved."
                        raise CustodyRefusal("pooled-copy-no-discard", "own-prior-unreadable-head", msg_uh, raw_verbatim=msg_uh)
                    if not _own_copy_anchored(proj, tid, op_head):
                        op_lv = prove_landed(
                            proj,
                            op_p,
                            pr_url=pr_url,
                            branch=branch,
                            base_branch=base_branch,
                            delivery_mode=delivery_mode,
                            ports=ports,
                            fetch=True,
                            allow_verified_bundle=True,
                            bundle_file=bundle_cand,
                            data_dir=eff_data,
                            task_id=tid,
                            removal_roots=rem_roots_abs,
                            removed_refs=rem_refs_abs,
                            require_captain_call=True,
                            idle_reap_admission=req.idle_reap_admission,
                            actor=req.actor,
                            away_or_quiet=away_flag,
                            cleanup_recovery=cleanup_rec,
                        )
                        if not op_lv.landed:
                            if op_lv.detail and "bundle preservation unavailable" not in op_lv.detail:
                                print(f"teardown: bundle preservation unavailable: {op_lv.detail}", file=sys.stderr)
                            msg_op = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, whose HEAD {op_head} is neither landed nor held by a refs/fm/anchor/{tid}-<sha> preservation anchor"
                            raise CustodyRefusal("teardown-unlanded", "own-prior-unlanded", msg_op, remedy=op_lv.detail, raw_verbatim=msg_op)
                        if op_lv.method == "verified_bundle":
                            any_bundle_admitted = True
                    own_copy_heads[str(canonical_dir(op_p) or op_p)] = op_head
                    if is_slot_root_abs:
                        enclosing_slot_head = op_head
            if any_bundle_admitted and not req.force:
                for bcp in own_nested_paths:
                    if not bcp.is_dir() or (return_slot is not None and same_path(bcp, return_slot)):
                        continue
                    lk_b, _, _ = _read_vernant_creation_lock(bcp)
                    if lk_b == "vernant":
                        continue
                    try:
                        b_ign = preservable_ignored_entries(bcp, mode="default")
                    except CustodyUnaskedError as exc:
                        raise CustodyRefusal(
                            "nested-copy-ignored-bytes-preserved",
                            "bundle-ignored-unreadable",
                            f"REFUSED: bundle-admitted teardown would remove copy {bcp}, during cleanup admitted by recorded bundle {lv.bundle_stored if lv else ''}, but its ignored files cannot be listed ({exc}).",
                        ) from exc
                    if b_ign:
                        raise CustodyRefusal(
                            "nested-copy-ignored-bytes-preserved",
                            "bundle-ignored-kept",
                            f"REFUSED: bundle-admitted teardown would remove copy {bcp}, during cleanup admitted by recorded bundle {lv.bundle_stored if lv else ''}, but it holds ignored files no hash record preserves: {' '.join(b_ign)}.",
                        )
        if req.task_tmp and req.task_tmp.exists():
            anchor = ports.runtime.endpoint_anchor(backend, window)
            owned_procs, foreign_hits = _prove_process_custody_ancestry(
                [req.task_tmp], anchor, ports, task_id=tid, project=proj, home=eff_home, state_dir=eff_state
            )
            if foreign_hits:
                _fp, msg = foreign_hits[0]
                # fm-guard: teardown-process-reap-custody
                raise CustodyRefusal("teardown-process-reap-custody", "unproved-process", msg, raw_verbatim=msg)
            if owned_procs:
                _assert_process_audit_writable(eff_state, tid, owned_procs[0].pid)
    elif proj_raw and Path(proj_raw).is_dir():
        nested_paths = _find_registered_nested_copies(wt)
        nested_copies = [str(p) for p in nested_paths]
        if route in ("enclosed", "peer"):
            own_nested_paths.append(wt)
        for pp in prior_inside:
            if (pp.is_dir() or os.path.lexists(pp)) and all(not same_path(pp, ex) for ex in own_nested_paths):
                own_nested_paths.append(pp)

        wt_exempt = list(nested_paths) + [pp for pp in prior_inside if pp.is_dir()]
        clean, dirty, derr = _worktree_dirty_entries(wt, exempt_abs_paths=wt_exempt, allow_claude_untracked=True)
        if derr and not dropping and kind != "scout":
            idx_chk = _git_index_lock_path(wt)
            if idx_chk is not None and os.path.lexists(idx_chk):
                print(
                    f"teardown: cannot inspect worktree {wt} for uncommitted changes while git lock {idx_chk} is present; checking whether the lock is stale",
                    file=sys.stderr,
                )
                wait_s_raw = os.environ.get("FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS") or os.environ.get("FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS") or "1"
                wait_s_val = float(wait_s_raw) if re.fullmatch(r"(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)", wait_s_raw) else 1.0
                print(
                    f"teardown: worktree safety check blocked by git lock {idx_chk}; waiting {wait_s_raw}s and retrying (owning process may be exiting)",
                    file=sys.stderr,
                )
                if wait_s_val > 0:
                    time.sleep(wait_s_val)
                if not os.path.lexists(idx_chk):
                    print("teardown: worktree safety check lock cleared on its own; retrying safety checks", file=sys.stderr)
                else:
                    try:
                        age_chk = int(os.environ.get("FM_STALE_WORKTREE_LOCK_AGE_SECS") or "30")
                    except ValueError:
                        age_chk = 30
                    stale_r = subprocess.run(
                        ["bash", "-c", '. "$1/fm-lock-lib.sh"; fm_lock_is_provably_stale "$2" "$3" "$4"', "_", str(BIN_DIR), str(idx_chk), str(age_chk), str(wt)],
                        stdin=subprocess.DEVNULL,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if stale_r.stderr.strip():
                        print(stale_r.stderr.rstrip(), file=sys.stderr)
                    if stale_r.returncode == 0:
                        subprocess.run(["rm", "-f", str(idx_chk)], check=False)
                        print(
                            f"teardown: removed provably-stale git lock {idx_chk} (age >= {age_chk}s, no live holder) and retrying worktree safety checks",
                            file=sys.stderr,
                        )
                    else:
                        msg_sl = f"teardown: worktree safety check blocked by git lock {idx_chk} that is not provably stale (may belong to a live process); leaving it in place"
                        raise CustodyRefusal("teardown-entry-preflight", "status-lock-refused", msg_sl, raw_verbatim=msg_sl)
                clean, dirty, derr = _worktree_dirty_entries(wt, exempt_abs_paths=wt_exempt, allow_claude_untracked=True)
        if derr and kind != "scout":
            # fm-guard: teardown-entry-preflight
            raise CustodyRefusal("teardown-entry-preflight", "status-unreadable", derr)
        if not clean and not dropping and kind != "scout":
            fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
            untracked_d = [d[3:] for d in dirty if d.startswith("?? ")]
            has_tracked_d = any(not d.startswith("?? ") for d in dirty)
            cls_d = (
                "uncommitted changes present (includes tracked edits)"
                if has_tracked_d
                else "uncommitted changes present (untracked-only leftovers)"
            )
            msg_lines = [f"REFUSED: worktree {wt} has {cls_d}"]
            if untracked_d:
                msg_lines.append("untracked paths (up to 10):")
                for up in untracked_d[:10]:
                    msg_lines.append(f"  {up}")
                if len(untracked_d) > 10:
                    msg_lines.append("  ... additional untracked paths omitted")
            msg_dirty = "\n".join(msg_lines)
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "dirty-worktree",
                msg_dirty,
                remedy="Commit, push, and land work before teardown.",
                raw_verbatim=msg_dirty,
            )

        rem_roots = [wt]
        if return_slot and route != "shared":
            rem_roots.append(return_slot)
        rem_roots.extend(nested_paths)
        rem_roots.extend([op for op in own_nested_paths if all(not same_path(op, r) for r in rem_roots)])
        if req.task_tmp:
            rem_roots.append(req.task_tmp)
        for st_p in (eff_state / f"{tid}.inbox", eff_state / f"{tid}.git-hooks", eff_state / f".nm-read-cache-{tid}", eff_state / f"{tid}.dsh"):
            rem_roots.append(st_p)
        rem_refs = [ln.strip() for ln in _git(wt, "for-each-ref", "--format=%(refname)", f"refs/heads/archive/{tid}-submitted-*", f"refs/heads/archive/{tid}-pipeline-*").stdout.splitlines() if ln.strip()]

        if kind == "scout":
            rep = eff_data / tid / "report.md"
            if (not os.path.lexists(rep) or rep.is_symlink() or not rep.is_file() or rep.stat().st_size == 0) and not req.force:
                # fm-guard: teardown-unlanded
                raise CustodyRefusal("teardown-unlanded", "scout-report-required", f"scout {tid} lacks nonempty {rep}")
            head_sha = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
            lv = LandedVerdict(True, None, head_sha, "scout report verified")
        elif kind == "ship":
            if not dropping:
                _git(wt, "log", "--oneline", "HEAD", "--not", "--remotes", "--")
            lv = prove_landed(
                proj,
                wt,
                pr_url=pr_url,
                branch=branch,
                base_branch=base_branch,
                delivery_mode=delivery_mode,
                ports=ports,
                fetch=True,
                allow_verified_bundle=True,
                bundle_file=bundle_cand,
                data_dir=eff_data,
                task_id=tid,
                removal_roots=rem_roots,
                removed_refs=rem_refs,
                require_captain_call=True,
                idle_reap_admission=req.idle_reap_admission,
                actor=req.actor,
                away_or_quiet=away_flag,
                bundle_memo_dir=req.run_dir,
                cleanup_recovery=cleanup_rec,
            )
            if not lv.landed and not dropping:
                _refuse_unlanded_ship_verdict(lv, tid, eff_home, eff_state)
            if lv.landed and lv.method == "verified_bundle":
                any_bundle_admitted = True
        if lv is not None and lv.head_sha and wt is not None:
            own_copy_heads[str(wt)] = lv.head_sha

        # Prove disposable own slot / prior copies inside return_slot (if not wt), even with --force
        bundle_slot_tip_admitted = False
        if route not in ("shared", "reassigned", "keep", "orca"):
            own_disposable: list[tuple[Path, str, bool]] = []
            if route != "peer" and return_slot is not None and return_slot.is_dir() and not same_path(return_slot, wt):
                own_disposable.append((return_slot, f"task {tid}'s claimed pool slot {return_slot}", True))
            for op in prior_inside:
                if not op.is_dir() or (wt is not None and same_path(op, wt)):
                    continue
                own_disposable.append((op, f"task {tid}'s recorded prior_worktree {op}", False))
            for op, op_lbl, is_slot_root in own_disposable:
                op_top = _git(op, "rev-parse", "--show-toplevel")
                op_top_c = canonical_dir(op_top.stdout.strip()) if op_top.returncode == 0 and op_top.stdout.strip() else None
                if op_top_c is None or not same_path(op_top_c, op):
                    msg_nr2 = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, which is not a Git worktree root, so its contents cannot be proved preserved."
                    raise CustodyRefusal("pooled-copy-no-discard", "own-prior-not-worktree-root", msg_nr2, raw_verbatim=msg_nr2)
                ex_list = own_nested_paths
                op_clean, op_dirty, op_err = _worktree_dirty_entries(op, exempt_abs_paths=ex_list, allow_claude_untracked=True)
                if op_err or not op_clean:
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "own-prior-dirty",
                        f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, which has uncommitted or untracked-unignored changes ({op_err or op_dirty[:4]}).",
                    )
                op_head = _git(op, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                if not op_head:
                    msg_uh2 = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, whose HEAD cannot be resolved."
                    raise CustodyRefusal("pooled-copy-no-discard", "own-prior-unreadable-head", msg_uh2, raw_verbatim=msg_uh2)
                if not _own_copy_anchored(proj, tid, op_head):
                    op_lv = prove_landed(
                        proj,
                        op,
                        pr_url=pr_url,
                        branch=branch,
                        base_branch=base_branch,
                        delivery_mode=delivery_mode,
                        ports=ports,
                        fetch=True,
                        allow_verified_bundle=True,
                        bundle_file=bundle_cand,
                        data_dir=eff_data,
                        task_id=tid,
                        removal_roots=rem_roots,
                        removed_refs=rem_refs,
                        require_captain_call=True,
                        idle_reap_admission=req.idle_reap_admission,
                        actor=req.actor,
                        away_or_quiet=away_flag,
                        bundle_memo_dir=req.run_dir,
                        cleanup_recovery=cleanup_rec,
                    )
                    if not op_lv.landed:
                        if op_lv.detail and "bundle preservation unavailable" not in op_lv.detail:
                            print(f"teardown: bundle preservation unavailable: {op_lv.detail}", file=sys.stderr)
                        msg_op = f"REFUSED: returning pool slot {return_slot} would sweep away {op_lbl}, whose HEAD {op_head} is neither landed nor held by a refs/fm/anchor/{tid}-<sha> preservation anchor"
                        raise CustodyRefusal(
                            "teardown-unlanded",
                            "own-prior-unlanded",
                            msg_op,
                            remedy=op_lv.detail,
                            raw_verbatim=msg_op,
                        )
                    if op_lv.method == "verified_bundle":
                        any_bundle_admitted = True
                        if is_slot_root:
                            bundle_slot_tip_admitted = True
                own_copy_heads[str(canonical_dir(op) or op)] = op_head
                if is_slot_root:
                    enclosing_slot_head = op_head

        inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
        _anchor_cache: list[EndpointAnchor] = []
        _own_anchors_cache: list[tuple[list[tuple[int, str, str]], dict[int, int]]] = []

        def _get_anchor_pre() -> EndpointAnchor:
            if not _anchor_cache:
                _anchor_cache.append(ports.runtime.endpoint_anchor(backend, window))
            return _anchor_cache[0]

        def _get_own_anchors() -> tuple[list[tuple[int, str, str]], dict[int, int]]:
            if not _own_anchors_cache:
                pre_ret_set: set[str] = set()
                for ow in own_nested_paths:
                    if ow.is_dir():
                        lk_chk, _, _ = _read_vernant_creation_lock(ow)
                        if lk_chk == "vernant":
                            matched_pre, _, _ = _retained_matches(eff_data, tid, ow)
                            if matched_pre:
                                pre_ret_set.add(str(canonical_dir(ow) or ow))
                own_scan_roots: list[Path] = []
                if str(wt) not in pre_ret_set:
                    own_scan_roots.append(wt)
                if return_slot and route in ("exclusive", "enclosed") and not same_path(return_slot, wt) and str(return_slot) not in pre_ret_set:
                    own_scan_roots.append(return_slot)
                for op in own_nested_paths:
                    if str(op) not in pre_ret_set and all(not same_path(op, ex) for ex in own_scan_roots):
                        own_scan_roots.append(op)
                if req.task_tmp and req.task_tmp.exists():
                    own_scan_roots.append(req.task_tmp)
                oa, cpm = _collect_own_root_anchors(own_scan_roots, _get_anchor_pre(), ports)
                if hasattr(ports.runtime, "parent_map"):
                    with contextlib.suppress(CustodyUnaskedError):
                        for kp, vp in ports.runtime.parent_map().items():
                            cpm.setdefault(kp, vp)
                _own_anchors_cache.append((oa, cpm))
            return _own_anchors_cache[0]

        # Inspect registered nested / foreign copies (not peer route, which never drops foreign copies or slot)
        if route not in ("peer", "shared", "reassigned", "keep", "orca"):
            inspect_target = return_slot or wt
            reg_copies: list[Path] = []
            if inspect_target is not None:
                for rc_p in _find_registered_nested_copies(inspect_target):
                    if all(not same_path(rc_p, ow) for ow in own_nested_paths) and (wt is None or not same_path(rc_p, wt)):
                        reg_copies.append(rc_p)

            # Deferred refusals: [(rule, why, copy_str, pid, holder_file, diag_note)]
            deferred_refusals: list[tuple[str, str, str, int | None, str | None, str]] = []
            held_cands: list[tuple[str, str, str]] = []  # (copy_str, hold_kind, why)
            non_holdable_count = 0
            foreign_procs_for_copy: list[dict[str, Any]] = []

            def _record_foreign_fail(
                copy_p: Path,
                rule: str,
                why: str,
                *,
                holdable_kind: str = "",
                pid: int | None = None,
                holder_file: str | None = None,
                diag: str = "",
            ) -> None:
                nonlocal non_holdable_count
                deferred_refusals.append((rule, why, str(copy_p), pid, holder_file, diag))
                inside_own = any(is_strict_subpath(copy_p, ow) for ow in own_nested_paths)
                hold_applies = (
                    not req.force
                    and kind != "secondmate"
                    and not inside_own
                    and not any(ch in f"{copy_p}{tid}{return_slot or ''}" for ch in ("\t", "\n"))
                )
                if holdable_kind and hold_applies:
                    if foreign_procs_for_copy:
                        pids_s = " ".join(dict.fromkeys(str(fp["pid"]) for fp in foreign_procs_for_copy))
                        first_fp = int(foreign_procs_for_copy[0]["pid"])
                        foreign_procs_for_copy.clear()
                        non_holdable_count += 1
                        deferred_refusals[-1] = (
                            "process-cwd-owner",
                            f"process {pids_s} of this teardown runs in it or launched its creation lock",
                            str(copy_p),
                            first_fp,
                            None,
                            diag,
                        )
                        return
                    # Verify no process (even own) runs in copy_p
                    try:
                        procs_in = ports.runtime.process_snapshot([copy_p], include_open_files=False)
                        procs_in = [p for p in procs_in if p.pid != os.getpid() and p.comm not in SYSTEM_INDEXER_COMMS]
                    except CustodyUnaskedError:
                        procs_in = []
                        non_holdable_count += 1
                        deferred_refusals[-1] = ("inspection-unavailable", "its processes could not be listed", str(copy_p), None, None, diag)
                        return
                    if procs_in:
                        non_holdable_count += 1
                        deferred_refusals[-1] = (
                            "process-cwd-owner",
                            f"process {procs_in[0].pid} runs in it",
                            str(copy_p),
                            procs_in[0].pid,
                            None,
                            diag,
                        )
                        return
                    held_cands.append((str(copy_p), holdable_kind, why))
                else:
                    foreign_procs_for_copy.clear()
                    non_holdable_count += 1

            for nc in reg_copies:
                foreign_procs_for_copy.clear()
                nc_str = str(nc)
                # 1. Overlapping live task record
                record_owner_hit: tuple[Path, str, str] | None = None
                for hdir, otid, _, ofields in inv.records:
                    if same_path(hdir, eff_home) and otid == tid:
                        continue
                    for fk in ("worktree", "home", "prior_worktree"):
                        if ofields.get(fk) and paths_overlap(ofields[fk], nc):
                            record_owner_hit = (hdir, otid, fk)
                            break
                    if record_owner_hit is not None:
                        break
                if record_owner_hit is not None:
                    # fm-guard: cleanup-target-custody-overlap
                    _record_foreign_fail(
                        nc,
                        "active-record-owner",
                        f"task {record_owner_hit[1]}'s active record names it as its {record_owner_hit[2]}",
                    )
                    continue

                # 2. Live worktree cleanliness
                if not nc.is_dir() or not _is_git_worktree(nc):
                    _record_foreign_fail(nc, "copy-worktree-root", f"{nc} is not a readable Git worktree")
                    continue
                nc_clean, nc_dirty, nc_err = _worktree_dirty_entries(nc, allow_claude_untracked=True)
                if nc_err:
                    _record_foreign_fail(nc, "inspection-unavailable", f"its status cannot be read: {nc_err}")
                    continue
                if not nc_clean:
                    _record_foreign_fail(nc, "copy-preserved", f"it has uncommitted or untracked changes ({', '.join(nc_dirty[:4])})")
                    continue

                # 3. Processes in nc: task-owned descendants queued for retire; any other refuses
                try:
                    nc_procs = [
                        p
                        for p in ports.runtime.process_snapshot([nc], include_open_files=False)
                        if p.pid != os.getpid() and p.comm not in SYSTEM_INDEXER_COMMS
                    ]
                except CustodyUnaskedError as exc_p:
                    _record_foreign_fail(nc, "inspection-unavailable", f"a scan for processes running in it failed ({exc_p})")
                    continue
                proc_refused = False
                for fp_ent in nc_procs:
                    own_anchors, combined_pmap = _get_own_anchors()
                    if fp_ent.ppid is not None:
                        combined_pmap.setdefault(fp_ent.pid, fp_ent.ppid)
                    fp_ident = fp_ent.birth_identity
                    anchor_hit = _prove_pid_descends_from_own_anchors(fp_ent.pid, own_anchors, combined_pmap, ports)
                    if fp_ident and anchor_hit is not None:
                        acwd, ap_pid, ap_ident = anchor_hit
                        cur_fp_ident = fp_ident if isinstance(ports.runtime, FakeRuntimeAdapter) else _query_pid_identity(fp_ent.pid)
                        if cur_fp_ident == fp_ident:
                            foreign_procs_for_copy.append(
                                {
                                    "pid": fp_ent.pid,
                                    "birth_identity": fp_ident,
                                    "cwd": acwd,
                                    "anchor_pid": ap_pid,
                                    "anchor_identity": ap_ident,
                                    "comm": fp_ent.comm,
                                }
                            )
                            continue
                    _record_foreign_fail(nc, "process-cwd-owner", f"process {fp_ent.pid} is running in it", pid=fp_ent.pid)
                    proc_refused = True
                    break
                if proc_refused:
                    continue

                # 4. Lock check on foreign copy
                nc_lk, nc_lpid, nc_lfile = _read_vernant_creation_lock(nc)
                if nc_lk == "other":
                    _record_foreign_fail(nc, "creation-lock-owner", "it is locked by something other than Vernant's creation lock")
                    continue
                if nc_lk == "unreadable":
                    _record_foreign_fail(nc, "inspection-unavailable", "its lock state cannot be read")
                    continue
                if nc_lk == "vernant" and nc_lpid and nc_lfile is not None:
                    lst_f, lnote_f = _check_lock_launcher_live(nc_lpid, nc_lfile)
                    if lst_f != "gone":
                        queued_l = False
                        if lst_f == "live":
                            l_ident = _query_pid_identity(nc_lpid)
                            own_anchors, combined_pmap = _get_own_anchors()
                            l_anchor = _prove_pid_descends_from_own_anchors(nc_lpid, own_anchors, combined_pmap, ports)
                            if l_ident and l_anchor is not None and _query_pid_identity(nc_lpid) == l_ident:
                                acwd, ap_pid, ap_ident = l_anchor
                                foreign_procs_for_copy.append(
                                    {
                                        "pid": nc_lpid,
                                        "birth_identity": l_ident,
                                        "cwd": acwd,
                                        "anchor_pid": ap_pid,
                                        "anchor_identity": ap_ident,
                                        "comm": "",
                                    }
                                )
                                queued_l = True
                        if not queued_l:
                            _record_foreign_fail(nc, "lock-launcher-owner", f"its creation-lock launcher process {nc_lpid} may still be running{lnote_f}", pid=nc_lpid)
                            continue

                # 5. Ignored files outside exempt dirs
                try:
                    nc_ign = preservable_ignored_entries(nc, mode="default")
                except CustodyUnaskedError as exc_i:
                    _record_foreign_fail(nc, "inspection-unavailable", f"its ignored files could not be listed: {exc_i}")
                    continue
                inside_own_nc = any(is_strict_subpath(nc, ow) for ow in own_nested_paths)
                hold_applies_nc = not req.force and kind != "secondmate" and not inside_own_nc
                if nc_ign and hold_applies_nc:
                    why_ig = f"it holds ignored files that exist nowhere else: {' '.join(sorted(set(nc_ign)))}"
                    _record_foreign_fail(nc, "copy-ignored-files", why_ig, holdable_kind="ignored")
                    continue

                # 6. Landing proof (`branch=None`, `pr_url=pr_url` for foreign nested copies)
                nc_lv = prove_landed(
                    proj,
                    nc,
                    pr_url=pr_url,
                    branch=None,
                    ports=ports,
                    fetch=True,
                    allow_verified_bundle=True,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots,
                    removed_refs=rem_refs,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_memo_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec,
                )
                if not nc_lv.landed:
                    if nc_lv.unasked_reason:
                        _record_foreign_fail(nc, "inspection-unavailable", f"its landing could not be checked ({nc_lv.unasked_reason})")
                    else:
                        _record_foreign_fail(nc, "copy-landed", f"its HEAD {nc_lv.head_sha[:12]} is not proved landed", holdable_kind="commits", diag=nc_lv.detail)
                    continue
                if nc_lv.method == "verified_bundle":
                    any_bundle_admitted = True
                    bundle_admitted_path = bundle_admitted_path or nc_lv.bundle_stored

                foreign_copies.append(nc_str)
                foreign_procs_for_copy_list = list(foreign_procs_for_copy)
                foreign_owned_procs.extend(foreign_procs_for_copy_list)
                foreign_procs_for_copy.clear()

            swept_conflict = bool(
                held_cands and any(any(is_strict_subpath(Path(fc), ow) for ow in own_nested_paths) for fc in foreign_copies)
            )
            if non_holdable_count > 0 or swept_conflict or (held_cands and (return_slot is None or route == "shared")):
                ref_lines: list[str] = []
                for r_rule, r_why, r_cp, r_pid, r_hfile, r_diag in deferred_refusals:
                    if r_diag:
                        print(r_diag, file=sys.stderr)
                    slot_lbl = str(return_slot or wt)
                    env = _emit_preservation_refusal(
                        eff_home,
                        eff_state,
                        eff_data,
                        eff_config,
                        tid,
                        r_rule,
                        f"foreign copy {r_cp} stays in pool slot {slot_lbl}: {r_why}.",
                        r_cp,
                        why=r_why,
                        pid=r_pid,
                        holder_file=r_hfile,
                        force=req.force,
                    )
                    ref_lines.append(env)
                ref_lines.append(
                    f"REFUSED: pool slot {fm_refuse_text(str(return_slot or wt))} contains registered copy {fm_refuse_text(deferred_refusals[0][2])}; Keep each listed copy and its records. For each one, if an active task record owns a listed copy's work, reassociate that task to it first with FM_HOME=/path/to/owning-home bin/fm-control.sh <owning-task> reassociate --worktree <copy> --note <why>."
                )
                # fm-guard: slot-registered-copies-proven
                raise CustodyRefusal(
                    "slot-registered-copies-proven",
                    "foreign-copies-unprovable",
                    "\n".join(ref_lines),
                    raw_verbatim="\n".join(ref_lines),
                )

            if held_cands:
                assert return_slot is not None
                held_copies = [c for c, _, _ in held_cands]
                held_copy_details = list(held_cands)
                foreign_copies = []
                route = "held"
                if not _held_copies_record_writable(eff_data, tid, return_slot, held_copy_details):
                    msg_hw = f"REFUSED: the held-copy record {eff_data / 'held-foreign-copies.log'} could not be written, and a held close never closes without its inventory of the foreign copies it leaves; nothing was removed."
                    # fm-guard: held-close-inventory-first
                    raise CustodyRefusal("held-close-inventory-first", "held-record-unwritable", msg_hw, raw_verbatim=msg_hw)
                for ow in own_nested_paths:
                    if not ow.is_dir():
                        continue
                    ok_ro, bad_ro, err_ro = _scan_other_repos_in_copy(ow)
                    if not ok_ro:
                        msg_ro = f"REFUSED: pool slot {return_slot} would lose Git repository {bad_ro or err_ro} inside task {tid}'s nested copy {ow}, which holds work no task record proves landed; nothing was removed."
                        raise CustodyRefusal("slot-registered-copies-proven", "own-nested-other-repo", msg_ro, raw_verbatim=msg_ro)
            else:
                # Non-held foreign copies will be released: check closeout plan + preserve parent writability NOW
                plan_to = int(os.environ.get("FM_COPY_SWEEP_PLAN_TIMEOUT", "60") or "60")
                for fc_s in foreign_copies:
                    fc_p = Path(fc_s)
                    fc_lk, _, _ = _read_vernant_creation_lock(fc_p)
                    if fc_lk == "vernant" and return_slot is not None:
                        pl_f = ports.governance.plan_closeout(return_slot, fc_p, timeout_secs=plan_to)
                        if not pl_f.eligible or pl_f.retains_tree:
                            env_f = _emit_preservation_refusal(
                                eff_home,
                                eff_state,
                                eff_data,
                                eff_config,
                                tid,
                                "inspection-unavailable",
                                f"foreign copy {fc_p} stays in pool slot {return_slot}: {pl_f.detail or pl_f.reason}.",
                                fc_s,
                            )
                            raise CustodyRefusal("nested-copy-vernant-closeout", "foreign-closeout-plan-refused", env_f, raw_verbatim=env_f)
                    ign_rel = preservable_ignored_entries(fc_p, mode="releasable")
                    if ign_rel:
                        s_ok, s_err = _preserve_parent_safe(eff_data / tid / "nested-copy-preserved", fc_p, removal_roots=rem_roots, project=proj)
                        if not s_ok:
                            raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "unsafe-preserve-parent", s_err)

        # Verify bundle-admitted teardown does not sweep unpreserved ignored files in removed own copies
        if (any_bundle_admitted or (lv is not None and lv.method == "verified_bundle")) and not req.force:
            bundle_proof_p = (lv.bundle_stored if lv and lv.bundle_stored else bundle_admitted_path) or ""
            bundle_check_copies: list[Path] = []
            if return_slot is None or not same_path(wt, return_slot):
                bundle_check_copies.append(wt)
            for op in own_nested_paths:
                if (return_slot is None or not same_path(op, return_slot)) and all(not same_path(op, x) for x in bundle_check_copies):
                    bundle_check_copies.append(op)
            for bcp in bundle_check_copies:
                if not bcp.is_dir():
                    continue
                lk_b, _, _ = _read_vernant_creation_lock(bcp)
                if lk_b == "vernant":
                    continue
                try:
                    b_ign = preservable_ignored_entries(bcp, mode="default")
                except CustodyUnaskedError as exc:
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "bundle-ignored-unreadable",
                        f"REFUSED: bundle-admitted teardown would remove copy {bcp}, during cleanup admitted by recorded bundle {bundle_proof_p}, but its ignored files cannot be listed ({exc}).",
                    ) from exc
                if b_ign:
                    raise CustodyRefusal(
                        "nested-copy-ignored-bytes-preserved",
                        "bundle-ignored-kept",
                        f"REFUSED: bundle-admitted teardown would remove copy {bcp}, during cleanup admitted by recorded bundle {bundle_proof_p}, but it holds ignored files no hash record preserves: {' '.join(b_ign)}.",
                    )

        # Verify no other active task record preserves return_slot (e.g., as its prior_worktree=, worktree=, or home=).
        if return_slot is not None and route in ("exclusive", "enclosed", "held"):
            for hdir, otid, ompath, _ofields in inv.records:
                if same_path(hdir, eff_home) and otid == tid:
                    continue
                for fk in ("worktree", "home", "prior_worktree"):
                    for val in _read_meta_list(ompath, fk):
                        oc = canonical_dir(val)
                        if oc is None or not paths_overlap(oc, return_slot):
                            continue
                        if fk == "worktree" and same_path(oc, return_slot):
                            continue
                        msg_pc = f"REFUSED: pool slot {return_slot} is also task {otid}'s recorded {fk}; nothing was removed."
                        # fm-guard: cleanup-target-custody-overlap
                        raise CustodyRefusal(
                            "cleanup-target-custody-overlap",
                            "slot-other-record",
                            msg_pc,
                            raw_verbatim=msg_pc,
                        )

        # Verify no other active task record names any own nested copy we would dispose of or hand to closeout.
        if own_nested_paths and route not in ("shared", "reassigned", "keep", "orca") and not dropping:
            retiring_has_enc_prior = enc_slot is not None and any(
                same_path(canonical_dir(p) or p, enc_slot) for p in prior_raws
            )
            for ow in own_nested_paths:
                if not ow.is_dir():
                    continue
                for hdir, otid, ompath, ofields in inv.records:
                    if same_path(hdir, eff_home) and otid == tid:
                        continue
                    for fk in ("worktree", "home", "prior_worktree"):
                        for val in _read_meta_list(ompath, fk):
                            oc = canonical_dir(val)
                            if oc is None or not paths_overlap(oc, ow):
                                continue
                            if (
                                fk == "prior_worktree"
                                and enc_slot is not None
                                and same_path(oc, enc_slot)
                                and retiring_has_enc_prior
                            ):
                                owt_c = canonical_dir(ofields.get("worktree") or "")
                                if owt_c is not None and is_strict_subpath(owt_c, enc_slot) and not paths_overlap(owt_c, ow):
                                    continue
                            if (
                                fk == "worktree"
                                and enc_slot is not None
                                and same_path(oc, enc_slot)
                                and is_strict_subpath(ow, enc_slot)
                            ):
                                continue
                            msg_or = f"REFUSED: task {otid}'s active record names {ow} as its {fk}; nothing was removed."
                            # fm-guard: cleanup-target-custody-overlap
                            raise CustodyRefusal(
                                "cleanup-target-custody-overlap",
                                "own-copy-other-record",
                                msg_or,
                                raw_verbatim=msg_or,
                            )

        # Inspect task's own Vernant-locked nested copies (both retained matches and closeout readiness)
        own_plan_to = int(os.environ.get("FM_COPY_SWEEP_PLAN_TIMEOUT", "60") or "60")
        slot_for_own = return_slot or enc_slot
        for ow in own_nested_paths:
            if not ow.is_dir():
                continue
            lk_ow, pid_ow, lfile_ow = _read_vernant_creation_lock(ow)
            if lk_ow == "vernant":
                matched, _, _ = _retained_matches(eff_data, tid, ow)
                if matched:
                    matching_retained_copies.append(str(ow))
                    ok_ro, bad_ro, err_ro = _scan_other_repos_in_copy(ow)
                    if not ok_ro:
                        raise CustodyRefusal(
                            "slot-registered-copies-proven",
                            "retained-other-repo",
                            f"REFUSED: own nested copy {ow} was kept by Vernant's closeout driver, but the task's nested copies hold another Git repository ({bad_ro or err_ro}).",
                        )
                    continue
                if pid_ow and lfile_ow is not None:
                    lst_ow, lnote_ow = _check_lock_launcher_live(pid_ow, lfile_ow)
                    if lst_ow != "gone":
                        queued_ow = False
                        if lst_ow == "live":
                            l_ident_o = _query_pid_identity(pid_ow)
                            own_anchors, combined_pmap = _get_own_anchors()
                            l_anchor_o = _prove_pid_descends_from_own_anchors(pid_ow, own_anchors, combined_pmap, ports)
                            if l_ident_o and l_anchor_o is not None and _query_pid_identity(pid_ow) == l_ident_o:
                                acwd, ap_pid, ap_ident = l_anchor_o
                                foreign_owned_procs.append(
                                    {
                                        "pid": pid_ow,
                                        "birth_identity": l_ident_o,
                                        "cwd": acwd,
                                        "anchor_pid": ap_pid,
                                        "anchor_identity": ap_ident,
                                        "comm": "",
                                    }
                                )
                                queued_ow = True
                        if not queued_ow:
                            raise CustodyRefusal(
                                "teardown-process-reap-custody",
                                "own-lock-launcher-live",
                                f"REFUSED: own nested copy {ow}'s creation-lock launcher process {pid_ow} may still be running{lnote_ow}.",
                            )
                if slot_for_own is not None and route not in ("shared", "reassigned", "keep"):
                    pl_ow = ports.governance.plan_closeout(slot_for_own, ow, timeout_secs=own_plan_to)
                    if not pl_ow.eligible and not (pl_ow.verdict == "allowed" and pl_ow.retains_tree):
                        env_ow = _emit_preservation_refusal(
                            eff_home,
                            eff_state,
                            eff_data,
                            eff_config,
                            tid,
                            "inspection-unavailable",
                            f"own nested copy {ow} stays in pool slot {slot_for_own}: {pl_ow.detail or pl_ow.reason}.",
                            str(ow),
                        )
                        # fm-guard: nested-copy-vernant-closeout
                        raise CustodyRefusal("nested-copy-vernant-closeout", "own-closeout-plan-refused", env_ow, raw_verbatim=env_ow)
                if _own_preserve_list(ow, "selected"):
                    s_ok, s_err = _preserve_parent_safe(eff_data / tid / "nested-copy-preserved", ow, removal_roots=rem_roots, project=proj)
                    if not s_ok:
                        raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "unsafe-preserve-parent", s_err)
            elif lk_ow == "other" or lk_ow == "unreadable":
                raise CustodyRefusal(
                    "nested-copy-vernant-closeout",
                    "own-unknown-lock",
                    f"REFUSED: own nested copy {ow} carries an unreadable or non-Vernant creation lock ({lk_ow}).",
                )

        if (held_copies or matching_retained_copies) and return_slot is not None and route not in ("shared", "peer"):
            route = "held"
            foreign_copies = []

        ret_match_set = {str(canonical_dir(p) or p) for p in matching_retained_copies}
        la_roots = []
        if str(wt) not in ret_match_set:
            la_roots.append(wt)
        if return_slot and route not in ("held", "shared"):
            la_roots.append(return_slot)
        for fp_str in foreign_copies:
            la_roots.append(Path(fp_str))
        # Scan ONLY task's own unswept roots (never matching_retained_copies or foreign nested lanes)
        roots: list[Path] = []
        if str(wt) not in ret_match_set:
            roots.append(wt)
        if return_slot and route in ("exclusive", "enclosed") and not same_path(return_slot, wt) and str(return_slot) not in ret_match_set:
            roots.append(return_slot)
        for op in own_nested_paths:
            if str(op) not in ret_match_set and all(not same_path(op, ex) for ex in roots):
                roots.append(op)
        if req.task_tmp and req.task_tmp.exists():
            roots.append(req.task_tmp)
        _check_launch_agents_unloaded(la_roots, ports, project=proj, home=eff_home, state_dir=eff_state)

        queued_nested_set = {(int(fp["pid"]), str(fp["birth_identity"])) for fp in foreign_owned_procs}
        if roots:
            owned_procs, foreign_hits = _prove_process_custody_ancestry(
                roots,
                _get_anchor_pre,
                ports,
                task_id=tid,
                project=proj,
                home=eff_home,
                state_dir=eff_state,
                ignore_nested_queued=queued_nested_set,
            )
            if foreign_hits:
                _fp, msg = foreign_hits[0]
                # fm-guard: teardown-process-reap-custody
                raise CustodyRefusal("teardown-process-reap-custody", "unproved-process", msg, raw_verbatim=msg)
        sample_audit_pid = owned_procs[0].pid if owned_procs else (int(foreign_owned_procs[0]["pid"]) if foreign_owned_procs else None)
        if sample_audit_pid is not None:
            _assert_process_audit_writable(eff_state, tid, sample_audit_pid)
    elif kind == "scout" and route not in ("keep", "orca"):
        rep_np = eff_data / tid / "report.md"
        if (not os.path.lexists(rep_np) or rep_np.is_symlink() or not rep_np.is_file() or rep_np.stat().st_size == 0) and not req.force:
            # fm-guard: teardown-unlanded
            raise CustodyRefusal("teardown-unlanded", "scout-report-required", f"scout {tid} lacks nonempty {rep_np}")
        lv = LandedVerdict(True, None, "", "scout report verified (project unavailable)")
    elif not dropping and route not in ("keep", "orca"):
        msg_np = f"REFUSED: task {tid}'s copy {wt} survives but its project {proj_raw or '<unrecorded>'} is unavailable, so its work cannot be proved landed; its records stay in place."
        # fm-guard: teardown-unlanded
        raise CustodyRefusal("teardown-unlanded", "project-unavailable", msg_np, raw_verbatim=msg_np)

    if (held_copies or matching_retained_copies) and return_slot is not None and route not in ("shared", "peer"):
        route = "held"

    pr_rec_obj: PrRecord | None = lv.pr_record if lv else None
    slot_manifest_keep_reason: str | None = None
    slot_for_manifest = return_slot or wt or (proj if proj_raw and proj.is_dir() else None)
    has_retire_script = bool(
        proj_raw
        and proj.is_dir()
        and (
            (proj / "scripts" / "git-stability" / "retire_slot_manifest.py").is_file()
            or (slot_for_manifest is not None and (slot_for_manifest / "scripts" / "git-stability" / "retire_slot_manifest.py").is_file())
            or (slot_for_manifest is not None and ports.governance.is_governed(proj, slot_for_manifest))
        )
    )
    if (
        proj_raw
        and proj.is_dir()
        and kind == "ship"
        and delivery_mode != "local-only"
        and not req.force
        and not dropping
        and (has_retire_script or bool(_git(proj, "for-each-ref", "--format=%(refname)", f"refs/heads/archive/{tid}-submitted-*", f"refs/heads/archive/{tid}-pipeline-*").stdout.strip()))
    ):
        if not recorded_branch:
            slot_manifest_keep_reason = "task records no branch"
        elif pr_rec_obj is None:
            if pr_url:
                if lv and lv.unasked_reason:
                    slot_manifest_keep_reason = lv.unasked_reason
                else:
                    try:
                        pr_rec_obj = ports.forge.read_pr(proj, pr_url, recorded_branch)
                    except CustodyUnaskedError as exc:
                        slot_manifest_keep_reason = str(exc)
            else:
                slot_manifest_keep_reason = "no Firstmate-recorded PR; landing unproven"
        if pr_rec_obj is not None:
            if not pr_rec_obj.merged:
                slot_manifest_keep_reason = "recorded PR is not MERGED; landing unproven"
            else:
                for sha_chk in (pr_rec_obj.head_sha, pr_rec_obj.merge_commit_sha):
                    if not sha_chk or not SHA_RE.match(sha_chk):
                        slot_manifest_keep_reason = "merged PR lacks valid immutable SHAs"
                        break
                    if _git(proj, "cat-file", "-e", f"{sha_chk}^{{commit}}").returncode != 0:
                        _git(proj, "fetch", "--quiet", "--no-tags", "origin", sha_chk)
                    if _git(proj, "cat-file", "-e", f"{sha_chk}^{{commit}}").returncode != 0:
                        slot_manifest_keep_reason = f"merged PR commit {sha_chk[:12]} is not present locally"
                        break

    pr_rec_serialized = _serialize_report_json(pr_rec_obj) if pr_rec_obj is not None else None
    plan_obj = {
        "task_id": tid,
        "spawn_gen": spawn_gen,
        "kind": kind,
        "delivery_mode": delivery_mode,
        "project": proj_raw,
        "worktree": str(wt) if wt else wt_raw,
        "branch": branch,
        "recorded_branch": recorded_branch,
        "route": route,
        "return_slot": str(return_slot) if return_slot else None,
        "enclosing_slot": str(enc_slot) if enc_slot else None,
        "enclosing_slot_head": enclosing_slot_head,
        "own_copy_heads": own_copy_heads,
        "lease_id": lease_id,
        "lease_holder": lease_holder,
        "other_owner": other_owner,
        "other_owner_home": other_home,
        "peer_ids": list(peer_ids),
        "prior_copies_left": prior_copies_left,
        "landed_method": lv.method if lv else None,
        "recorded_pr_only": recorded_pr_only,
        "pr_record": pr_rec_serialized,
        "slot_manifest_keep_reason": slot_manifest_keep_reason,
        "head_sha": lv.head_sha if lv else "",
        "nested_copies": nested_copies,
        "own_nested_copies": [str(op) for op in own_nested_paths],
        "foreign_copies": foreign_copies,
        "held_copies": held_copies,
        "held_copy_details": [list(item) for item in held_copy_details],
        "matching_retained_copies": matching_retained_copies,
        "superseded_slot_name": superseded_slot_name,
        "slot_custody": "lease" if lease_id else None,
        "owned_pids": [{"pid": p.pid, "birth_identity": p.birth_identity, "comm": p.comm, "cwd": p.cwd, "cmdline_sha256": p.cmdline_sha256} for p in owned_procs],
        "foreign_owned_procs": foreign_owned_procs,
        "la_roots": [str(p) for p in la_roots],
        "reap_done": False,
        "reaped_pids": [],
        "bundle_stored": str(lv.bundle_stored) if lv and lv.bundle_stored else None,
        "bundle_source": lv.bundle_source if lv else None,
        "bundle_sha256": lv.bundle_sha256 if lv else None,
        "bundle_tips": list(lv.bundle_tips) if lv else [],
        "any_bundle_admitted": bool(any_bundle_admitted),
        "bundle_slot_tip_admitted": bool(bundle_slot_tip_admitted),
        "finalize_started": _plan_finalize_started(plan_path, spawn_gen, state_dir=eff_state, task_id=tid),
        "prepared_at": ports.clock(),
    }
    _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)

    return ReleaseTaskResult(
        stage="prepare",
        task_id=tid,
        route=route,
        plan_file=plan_path,
        returned_slot=str(return_slot) if return_slot else None,
        landed_method=lv.method if lv else None,
        held_copies=tuple(held_copies),
        held_copy_details=tuple(held_copy_details),
        bundle_stored=str(lv.bundle_stored) if lv and lv.bundle_stored else None,
        bundle_source=lv.bundle_source if lv else None,
        bundle_sha256=lv.bundle_sha256 if lv else None,
        bundle_tips=lv.bundle_tips if lv else (),
        recorded_pr_only=recorded_pr_only,
        head_sha=lv.head_sha if lv else "",
        other_owner=other_owner,
        other_owner_home=other_home,
        prior_copies_left=tuple(prior_copies_left),
        enclosing_slot=str(enc_slot) if enc_slot else None,
        peer_ids=peer_ids,
        slot_custody=plan_obj.get("slot_custody"),
        lease_holder=lease_holder,
    )


def _release_mark_closing(
    req: ReleaseTaskRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    tid: str,
    meta: dict[str, str],
    plan_path: Path,
    ports: CustodyPorts,
    *,
    prior_prepare: ReleaseTaskResult | None = None,
) -> ReleaseTaskResult:
    """Reserve durable pool lease, write held-copy inventory if held, and mark finalize_started=True."""
    if not plan_path.is_file() or plan_path.is_symlink():
        _ = prior_prepare or _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    plan_obj = json.loads(_read_regular_bytes(plan_path).decode("utf-8"))
    route = plan_obj.get("route") or "none"
    proj_raw = plan_obj.get("project") or meta.get("project") or ""
    return_slot_raw = plan_obj.get("return_slot")

    needs_reassigned_reproof = False
    if proj_raw and Path(proj_raw).is_dir() and return_slot_raw and Path(return_slot_raw).is_dir():
        proj = Path(proj_raw)
        slot_p = Path(return_slot_raw)
        preloaded_st: tuple[str, list[dict[str, Any]]] | None = None
        with _project_lock(eff_home, proj, f"teardown reserve {tid}", already_held=req.project_lock_held):
            fresh_mc_meta_p = eff_state / f"{tid}.meta"
            fresh_mc_meta = meta
            if fresh_mc_meta_p.is_file():
                fresh_mc_meta = _read_meta(fresh_mc_meta_p)
                f_proj = fresh_mc_meta.get("project") or ""
                f_wt = fresh_mc_meta.get("worktree") or ""
                p_wt = plan_obj.get("worktree") or meta.get("worktree") or ""
                if (f_proj != proj_raw and not (f_proj and proj_raw and same_path(f_proj, proj_raw))) or (
                    f_wt != p_wt and not (f_wt and p_wt and same_path(f_wt, p_wt))
                ):
                    # fm-guard: task-record-changed-under-lock
                    raise CustodyRefusal(
                        "task-record-changed-under-lock",
                        "record-changed",
                        f"REFUSED: task {tid}'s Treehouse project identity changed while teardown acquired its locks; nothing was changed",
                    )
            live_route, live_slot, _live_lid, _live_lh, live_other, live_other_home, _live_peers = _resolve_teardown_route_detail(
                eff_home, eff_state, tid, fresh_mc_meta, ports
            )
            wt_mc = canonical_dir(plan_obj.get("worktree") or meta.get("worktree") or "")
            if route in ("exclusive", "enclosed", "held") and live_route in ("reassigned", "shared"):
                route = live_route
                plan_obj["route"] = live_route
                plan_obj["other_owner"] = live_other
                plan_obj["other_owner_home"] = live_other_home
                plan_obj["slot_custody"] = None
                plan_obj["finalize_started"] = False
                if live_route == "shared" or live_slot is None or wt_mc is None or same_path(wt_mc, live_slot):
                    needs_reassigned_reproof = True
                elif live_route == "reassigned" and live_other:
                    home_note = f" (home {live_other_home})" if live_other_home else ""
                    print(
                        f"warning: task {tid}'s recorded worktree {live_slot or wt_mc} was reassigned to task {live_other}{home_note}, which claimed that pool slot after this record was written; that slot is no longer {tid}'s, so its processes, copy, and claim are left untouched and only {tid}'s own cleanup runs.",
                        file=sys.stderr,
                    )
            elif route in ("exclusive", "enclosed", "held"):
                desired = format_lease_holder(eff_home, tid)
                mc_allow_holders: tuple[str, ...] = ()
                if route in ("enclosed", "held") and _live_lh and _live_lh not in (tid, desired):
                    mc_inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
                    if mc_inv.complete:
                        ho_mc_ok, _, _ho_mc_err = _find_matching_peer_handoff(
                            mc_inv,
                            slot=slot_p,
                            lease_holder=_live_lh,
                            lease_id=_live_lid,
                            target_home=eff_home,
                            target_task=tid,
                        )
                        if ho_mc_ok:
                            mc_allow_holders = (_live_lh,)
                ok_l, lid, lhold, err_l, is_fb, sup_name, preloaded_st = _ensure_durable_lease_detailed(
                    eff_home, tid, slot_p, desired, ports, project=proj, allow_holders=mc_allow_holders
                )
                if ok_l:
                    plan_obj["lease_id"] = lid
                    plan_obj["lease_holder"] = lhold
                    plan_obj["slot_custody"] = "lease"
                    if sup_name:
                        plan_obj["superseded_slot_name"] = sup_name
                elif route == "held":
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "held-requires-durable-lease",
                        f"REFUSED: pool slot {slot_p} could not be durably leased ({err_l}), and a held close never leaves a pool slot without a durable lease; nothing was removed.",
                        raw_verbatim=f"REFUSED: pool slot {slot_p} could not be durably leased ({err_l}), and a held close never leaves a pool slot without a durable lease; nothing was removed.",
                    )
                elif is_fb:
                    print(
                        f"warning: {err_l}; keeping project custody through its return instead of reserving it",
                        file=sys.stderr,
                    )
                    plan_obj["slot_custody"] = "project"
                    if sup_name:
                        plan_obj["superseded_slot_name"] = sup_name
                else:
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "pool-slot-unverified-lease",
                        f"REFUSED: pool slot {slot_p} was not proved durably leased after reservation ({err_l}); retaining its task record and contents",
                        raw_verbatim=f"REFUSED: pool slot {slot_p} was not proved durably leased after reservation ({err_l}); retaining its task record and contents",
                    )
            elif route == "shared" and plan_obj.get("other_owner"):
                oh = Path(plan_obj["other_owner_home"]) if plan_obj.get("other_owner_home") else eff_home
                desired = format_lease_holder(oh, str(plan_obj["other_owner"]))
                ok_l, lid, lhold, err_l, _is_fb, sup_name, preloaded_st = _ensure_durable_lease_detailed(
                    eff_home,
                    str(plan_obj["other_owner"]),
                    slot_p,
                    desired,
                    ports,
                    project=proj,
                    check_currency=False,
                    allow_holders=(tid, format_lease_holder(eff_home, tid)),
                    holder_home=oh,
                )
                if ok_l and sup_name:
                    plan_obj["superseded_slot_name"] = sup_name
                if not ok_l and not is_pool_slot(proj, slot_p):
                    pass
                elif not ok_l:
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "shared-requires-durable-lease",
                        f"REFUSED: shared pool slot {slot_p} cannot confirm a durable lease ({err_l}); nothing was removed.",
                    )
            if route == "held" and plan_obj.get("held_copy_details"):
                _held_copies_record_write(
                    eff_data, tid, slot_p, [tuple(x) for x in plan_obj["held_copy_details"]]
                )
            if route not in ("reassigned", "shared") and plan_obj.get("superseded_slot_name"):
                _release_misdirected_leases(
                    proj,
                    tid,
                    str(plan_obj["superseded_slot_name"]),
                    eff_home,
                    eff_state,
                    ports,
                    preloaded_status=preloaded_st,
                )

    if route not in ("held", "shared", "keep", "reassigned"):
        plan_obj["finalize_started"] = True
    _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
    if route in ("reassigned", "shared", "keep"):
        _clear_custody_close_marker(eff_state, tid)
    else:
        _write_custody_close_marker(
            eff_state,
            tid,
            spawn_gen=str(plan_obj.get("spawn_gen") or meta.get("spawn_gen") or ""),
            route=route,
            return_slot=return_slot_raw,
            finalize_started=bool(plan_obj.get("finalize_started")),
        )
    return ReleaseTaskResult(
        stage="mark-closing",
        task_id=tid,
        route=route,
        plan_file=plan_path,
        returned_slot=return_slot_raw,
        landed_method=plan_obj.get("landed_method"),
        held_copies=tuple(plan_obj.get("held_copies") or ()),
        held_copy_details=tuple(tuple(x) for x in plan_obj.get("held_copy_details") or ()),
        recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
        head_sha=plan_obj.get("head_sha") or "",
        other_owner=plan_obj.get("other_owner"),
        other_owner_home=plan_obj.get("other_owner_home"),
        prior_copies_left=tuple(plan_obj.get("prior_copies_left") or ()),
        enclosing_slot=plan_obj.get("enclosing_slot"),
        peer_ids=tuple(plan_obj.get("peer_ids") or ()),
        slot_custody=plan_obj.get("slot_custody"),
        lease_holder=plan_obj.get("lease_holder"),
        needs_reassigned_reproof=needs_reassigned_reproof,
    )


def _retire_foreign_owned_procs(
    eff_state: Path,
    tid: str,
    foreign_procs: Sequence[dict[str, Any]],
    ports: CustodyPorts,
) -> list[int]:
    """Audit and send SIGTERM (never SIGKILL) to task-owned processes queued inside nested copies/locks, then wait boundedly."""
    if not foreign_procs:
        return []
    targets: list[ProcessEntry] = []
    live_pids_ident: list[tuple[int, str]] = []
    signalled_anchors: set[int] = set()
    sample_pid = int(foreign_procs[0]["pid"])
    _assert_process_audit_writable(eff_state, tid, sample_pid)

    record = eff_state / f"{tid}.teardown-processes"
    reaped: list[int] = []
    for fp in foreign_procs:
        pid = int(fp["pid"])
        ident = str(fp.get("birth_identity") or "")
        cwd_s = str(fp.get("cwd") or "-")
        ap_pid = int(fp.get("anchor_pid") or 0)
        ap_ident = str(fp.get("anchor_identity") or "")
        comm = str(fp.get("comm") or "")
        if not ident or pid <= 0:
            continue
        cur_ident = _query_pid_identity(pid) if not isinstance(ports.runtime, FakeRuntimeAdapter) else ident
        if cur_ident is None:
            if not _pid_alive(pid):
                continue
            msg = f"REFUSED: process {pid} inside nested copy lost readable birth identity; preserving it without signalling."
            raise CustodyRefusal("teardown-process-reap-custody", "foreign-proc-unreadable", msg, raw_verbatim=msg)
        if cur_ident != ident:
            continue
        if ap_pid > 0 and ap_pid not in signalled_anchors and not isinstance(ports.runtime, FakeRuntimeAdapter):
            cur_ap_ident = _query_pid_identity(ap_pid)
            if cur_ap_ident != ap_ident:
                msg = f"REFUSED: support anchor process {ap_pid} for {pid} changed identity before signal; preserving {pid}."
                raise CustodyRefusal("teardown-process-reap-custody", "anchor-changed", msg, raw_verbatim=msg)
        targets.append(
            ProcessEntry(
                pid=pid,
                ppid=None,
                pgid=None,
                cwd=cwd_s,
                held_path=None,
                birth_identity=ident,
                comm=comm,
                cmdline_sha256=None,
            )
        )
        live_pids_ident.append((pid, ident))
        if pid not in signalled_anchors:
            signalled_anchors.add(pid)

    if not targets:
        return []

    print(f"teardown: signalling nested-copy owned process(es) for {tid}: {' '.join(str(t.pid) for t in targets)}", file=sys.stderr)
    surviving: list[tuple[int, str]] = []
    for proc in targets:
        cur_ident = _query_pid_identity(proc.pid) if not isinstance(ports.runtime, FakeRuntimeAdapter) else proc.birth_identity
        if cur_ident != proc.birth_identity:
            continue
        if isinstance(ports.runtime, FakeRuntimeAdapter):
            fields = (proc.comm, str(ports.clock()), hashlib.sha256(proc.comm.encode("utf-8")).hexdigest(), proc.comm)
        else:
            try:
                fields = _collect_proc_audit_fields(proc.pid, proc.birth_identity or "", proc.comm)
            except _AuditCollectionError as exc:
                msg = f"REFUSED: cannot durably record leaked process {proc.pid} identity for {tid} ({exc}); preserving nested copy without signalling."
                raise CustodyRefusal("signal-only-recorded-process", "audit-collection-failed", msg, raw_verbatim=msg) from exc
        exe, start_s, sha, _ = fields
        epoch = str(ports.clock())
        row = "\t".join(
            _printf_q(x)
            for x in (epoch, "TERM", str(proc.pid), proc.birth_identity or "", exe, start_s, proc.cwd or "-", proc.cwd or "-", f"cmdline-sha256={sha}")
        ) + "\n"
        try:
            fd = os.open(record, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0), 0o600)
            try:
                os.write(fd, row.encode("utf-8"))
            finally:
                os.close(fd)
        except OSError as exc:
            msg = f"REFUSED: cannot durably record leaked process {proc.pid} identity for {tid}: {exc}; preserving nested copy without signalling."
            raise CustodyRefusal("signal-only-recorded-process", "audit-write-failed", msg, raw_verbatim=msg) from exc
        cur_ident2 = _query_pid_identity(proc.pid) if not isinstance(ports.runtime, FakeRuntimeAdapter) else proc.birth_identity
        if cur_ident2 != proc.birth_identity:
            continue
        with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
            os.kill(proc.pid, signal.SIGTERM)
            reaped.append(proc.pid)
            surviving.append((proc.pid, proc.birth_identity or ""))

    if surviving:
        wait_s = float(os.environ.get("FM_TEARDOWN_NESTED_RETIRE_WAIT", os.environ.get("FM_TEARDOWN_TERM_WAIT", "1.5")))
        deadline = time.monotonic() + max(0.0, wait_s)
        while time.monotonic() < deadline:
            still_up = False
            for spid, sident in surviving:
                if _pid_alive(spid):
                    ci = _query_pid_identity(spid) if not isinstance(ports.runtime, FakeRuntimeAdapter) else sident
                    if ci is None or ci == sident:
                        still_up = True
                        break
            if not still_up:
                break
            time.sleep(0.05)
    return reaped


def _release_reap(
    req: ReleaseTaskRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    tid: str,
    meta: dict[str, str],
    plan_path: Path,
    ports: CustodyPorts,
    *,
    prior_prepare: ReleaseTaskResult | None = None,
) -> ReleaseTaskResult:
    """Execute LaunchAgent check, Fix 1 no-mistakes conclusion, nested TERM retire, and Fix 2 reap BEFORE endpoint close."""
    if not plan_path.is_file() or plan_path.is_symlink():
        _ = prior_prepare or _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    plan_obj = json.loads(_read_regular_bytes(plan_path).decode("utf-8"))
    route = plan_obj.get("route") or "none"
    proj_raw = plan_obj.get("project") or meta.get("project") or ""
    wt_raw = plan_obj.get("worktree") or meta.get("worktree") or ""
    return_slot_raw = plan_obj.get("return_slot")
    proj = Path(proj_raw) if proj_raw else Path()
    wt = canonical_dir(wt_raw) if wt_raw else None
    kind = plan_obj.get("kind") or meta.get("kind") or "ship"
    ret_match_set = {str(canonical_dir(p) or p) for p in (plan_obj.get("matching_retained_copies") or [])}
    root_shared_or_reassigned = route in ("shared", "reassigned") and (
        not return_slot_raw or wt is None or same_path(wt, return_slot_raw)
    )

    la_roots = [Path(p) for p in (plan_obj.get("la_roots") or []) if p]
    if la_roots and not root_shared_or_reassigned:
        _check_launch_agents_unloaded(
            la_roots,
            ports,
            project=proj if proj_raw else None,
            home=eff_home,
            state_dir=eff_state,
        )

    if kind == "ship" and not root_shared_or_reassigned and route not in ("none", "orca"):
        conclude_roots: list[Path] = []
        conclude_cands = [wt, Path(return_slot_raw) if (return_slot_raw and route in ("exclusive", "enclosed")) else None]
        if route not in ("reassigned", "shared"):
            conclude_cands.extend(Path(p) for p in (plan_obj.get("own_nested_copies") or []))
        for cand in conclude_cands:
            if cand is None:
                continue
            canon_c = canonical_dir(cand) or cand
            if str(canon_c) in ret_match_set:
                continue
            if all(not same_path(canon_c, ex) for ex in conclude_roots) and _is_git_worktree(canon_c):
                conclude_roots.append(canon_c)
        prev_nm_stalled = os.environ.get("FM_NM_READ_STALLED")
        try:
            for cr in conclude_roots:
                ports.runtime.conclude_parked_pipeline(cr, tid, req.force, data_dir=eff_data)
        finally:
            if prev_nm_stalled is None:
                os.environ.pop("FM_NM_READ_STALLED", None)
            else:
                os.environ["FM_NM_READ_STALLED"] = prev_nm_stalled

    reaped_pids: list[int] = list(plan_obj.get("reaped_pids") or [])
    foreign_owned = list(plan_obj.get("foreign_owned_procs") or [])
    if foreign_owned:
        reaped_pids.extend(_retire_foreign_owned_procs(eff_state, tid, foreign_owned, ports))

    already_owned = [
        (int(op["pid"]), str(op["birth_identity"]))
        for op in plan_obj.get("owned_pids", [])
        if isinstance(op, dict) and op.get("pid") and op.get("birth_identity")
    ]
    reap_roots: list[Path] = []
    if not root_shared_or_reassigned and wt is not None:
        if str(wt) not in ret_match_set:
            reap_roots.append(wt)
        if return_slot_raw and route in ("exclusive", "enclosed") and not same_path(return_slot_raw, wt) and str(return_slot_raw) not in ret_match_set:
            reap_roots.append(Path(return_slot_raw))
        if route not in ("reassigned", "shared"):
            for op_s in plan_obj.get("own_nested_copies") or []:
                op_p = canonical_dir(op_s) or Path(op_s)
                if str(op_p) not in ret_match_set and all(not same_path(op_p, ex) for ex in reap_roots):
                    reap_roots.append(op_p)
    if req.task_tmp and req.task_tmp.exists():
        reap_roots.append(req.task_tmp)

    if reap_roots:
        backend = meta.get("backend") or "tmux"
        window = meta.get("window") or ""
        anchor = ports.runtime.endpoint_anchor(backend, window)
        if root_shared_or_reassigned:
            try:
                owned_now, _ = _prove_process_custody_ancestry(
                    reap_roots,
                    anchor,
                    ports,
                    task_id=tid,
                    project=proj if proj_raw else None,
                    home=eff_home,
                    state_dir=eff_state,
                    already_owned=already_owned,
                )
            except CustodyRefusal:
                if anchor.state != "proven":
                    raise
                owned_now = []
            if owned_now:
                reaped_pids.extend(_audit_and_reap_processes(eff_state, tid, owned_now, ports))
        else:
            for _pass in range(3):
                owned_now, foreign_hits = _prove_process_custody_ancestry(
                    reap_roots,
                    anchor,
                    ports,
                    task_id=tid,
                    project=proj if proj_raw else None,
                    home=eff_home,
                    state_dir=eff_state,
                    already_owned=already_owned,
                )
                if foreign_hits:
                    _fp, msg = foreign_hits[0]
                    # fm-guard: teardown-process-reap-custody
                    raise CustodyRefusal("teardown-process-reap-custody", "unproved-process-reap", msg, raw_verbatim=msg)
                if not owned_now:
                    break
                reaped_pids.extend(_audit_and_reap_processes(eff_state, tid, owned_now, ports))
            else:
                owned_chk, foreign_chk = _prove_process_custody_ancestry(
                    reap_roots,
                    anchor,
                    ports,
                    task_id=tid,
                    project=proj if proj_raw else None,
                    home=eff_home,
                    state_dir=eff_state,
                    already_owned=already_owned,
                )
                if foreign_chk:
                    _fp, msg = foreign_chk[0]
                    # fm-guard: teardown-process-reap-custody
                    raise CustodyRefusal("teardown-process-reap-custody", "unproved-process-reap", msg, raw_verbatim=msg)
                if owned_chk:
                    msg = f"REFUSED: leaked processes for {tid} remain after 3 reap attempts (pid {owned_chk[0].pid}); preserving worktree for retry."
                    raise CustodyRefusal("teardown-process-reap-custody", "process-survived-reap", msg, raw_verbatim=msg)

    plan_obj["reap_done"] = True
    plan_obj["reaped_pids"] = reaped_pids
    _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
    return ReleaseTaskResult(
        stage="reap",
        task_id=tid,
        route=route,
        plan_file=plan_path,
        returned_slot=return_slot_raw,
        landed_method=plan_obj.get("landed_method"),
        held_copies=tuple(plan_obj.get("held_copies") or ()),
        held_copy_details=tuple(tuple(x) for x in plan_obj.get("held_copy_details") or ()),
        reaped_pids=tuple(reaped_pids),
        recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
        head_sha=plan_obj.get("head_sha") or "",
        other_owner=plan_obj.get("other_owner"),
        other_owner_home=plan_obj.get("other_owner_home"),
        prior_copies_left=tuple(plan_obj.get("prior_copies_left") or ()),
        enclosing_slot=plan_obj.get("enclosing_slot"),
        peer_ids=tuple(plan_obj.get("peer_ids") or ()),
        slot_custody=plan_obj.get("slot_custody"),
        lease_holder=plan_obj.get("lease_holder"),
        reaped_done=True,
    )


def _held_copies_notices(
    proj: Path,
    data_dir: Path,
    slot: Path,
    lease_holder: str | None,
    held_details: Sequence[tuple[str, str, str]],
    retained_receipts: Sequence[tuple[str, str, str | None]],
) -> list[str]:
    """Build exact operator notice lines matching teardown_held_copies_report semantics."""
    import shlex

    lines: list[str] = []
    record = data_dir / "held-foreign-copies.log"
    slot_s = str(slot)
    slot_q = shlex.quote(slot_s)
    proj_q = shlex.quote(str(proj))
    holder_q = shlex.quote(lease_holder) if lease_holder else "'<the lease holder that treehouse status shows for the slot>'"
    return_cmd = f"(cd {proj_q} && treehouse return {slot_q} --if-lease-holder {holder_q} </dev/null)"
    if retained_receipts:
        for cp_s, rec_s, pres_s in retained_receipts:
            lines.append(
                f"notice: own nested copy {fm_refuse_text(cp_s)} was kept by Vernant's closeout driver and stays untouched in pool slot {fm_refuse_text(slot_s)} under a durable lease; "
                f"its unique ignored files are in the driver's verified archive and in the preserve {fm_refuse_text(pres_s or '')}, and it is recorded in {fm_refuse_text(rec_s)}."
            )
        lines.append(
            "notice: no command removes a creation-locked retained copy today: its release depends on Vernant's closeout driver (owner: the Vernant lane, through Main), "
            "and the driver's --execute-cleanup only writes another archive and keeps the tree, so do not run it for this copy; nothing returns the slot automatically."
        )
        if not held_details:
            return lines
    lines.append(
        "notice: the slot return is deferred: the foreign copies listed below hold work that exists nowhere else, and teardown never deletes, moves or rewrites a foreign copy."
    )
    for cp_s, h_kind, h_why in held_details:
        cp_q = shlex.quote(cp_s)
        lines.append(
            f"notice: held foreign copy {fm_refuse_text(cp_s)} stays in pool slot {fm_refuse_text(slot_s)}: {fm_refuse_text(h_why)}."
        )
        if h_kind == "ignored":
            lines.append(
                f"notice: next step for the owner of {fm_refuse_text(cp_s)}: review its ignored files with git -C {cp_q} status --ignored and save the ones you need, "
                f"with any commits only it holds (git -C {cp_q} log --oneline HEAD --not --remotes), before the copy is removed in any way, and when no copy is left in the slot return it with {return_cmd}."
            )
        else:
            lines.append(
                f"notice: next step for the owner of {fm_refuse_text(cp_s)}: list the commits only it holds with git -C {cp_q} log --oneline HEAD --not --remotes, land them, "
                f"remove the copy with git -C {slot_q} worktree remove {cp_q} (a copy locked by Vernant's creation lock goes through scripts/git-stability/closeout_pr.py --cleanup-worktree {cp_q} --execute-cleanup, run from the slot), "
                f"and when no copy is left in the slot return it with {return_cmd}."
            )
    sweep_note = (
        "; the nested task copy sweep, when it is armed, also removes an unlocked copy held for commits once its HEAD is landed, "
        "and may release a copy locked by Vernant's creation lock only through Vernant's closeout driver, only when its launcher is gone and every proof passes, "
        "including every commit on a remote; it never removes an unlocked copy held for unique ignored files"
        if any(hk == "commits" for _, hk, _ in held_details)
        else ""
    )
    lines.append(
        f"notice: pool slot {slot_s} is reserved under a durable lease and stays claimed, and nothing returns it automatically; a held copy is removed only on the owner's word naming it{sweep_note}."
    )
    lines.append(f"notice: each held copy is also listed in {record}.")
    return lines


def _retire_manifest_for_release(
    proj: Path,
    slot_target: Path,
    tid: str,
    branch: str,
    meta: dict[str, str],
    plan_obj: dict[str, Any],
    eff_home: Path,
    eff_state: Path,
    ports: CustodyPorts,
) -> None:
    has_script = (
        ports.governance.is_governed(proj, slot_target)
        or (proj / "scripts" / "git-stability" / "retire_slot_manifest.py").is_file()
        or (slot_target / "scripts" / "git-stability" / "retire_slot_manifest.py").is_file()
    )
    if not has_script:
        return
    kind = plan_obj.get("kind") or meta.get("kind") or "ship"
    dmode = plan_obj.get("delivery_mode") or meta.get("mode") or "no-mistakes"
    manifest_branch = str(plan_obj["recorded_branch"]) if "recorded_branch" in plan_obj else (meta.get("branch") or "")
    pr_obj = _pr_record_from_plan(plan_obj)
    keep_reason: str | None = plan_obj.get("slot_manifest_keep_reason") or None
    if keep_reason is None:
        if kind == "scout":
            keep_reason = "scout task records no merged PR"
        elif dmode == "local-only":
            keep_reason = "local-only ship records no merged PR"
        elif not manifest_branch:
            keep_reason = "task records no branch"
        elif pr_obj is None:
            keep_reason = "no Firstmate-recorded PR; landing unproven"
        elif not pr_obj.merged:
            keep_reason = "recorded PR is not MERGED; landing unproven"
    lv = LandedVerdict(True, plan_obj.get("landed_method"), plan_obj.get("head_sha") or "", "finalized", pr_record=pr_obj)
    try:
        ports.governance.retire_slot_manifest(proj, slot_target, tid, manifest_branch, lv, keep_reason)
    except CustodyRefusal:
        fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=plan_obj.get("head_sha") or "", home=eff_home, state_dir=eff_state)
        raise


def _is_index_lock_error(text: str) -> bool:
    low = text.lower()
    return "index.lock" in low or ("unable to create" in low and ".lock" in low)


def _git_index_lock_path(copy: Path) -> Path | None:
    res = _git(copy, "rev-parse", "--path-format=absolute", "--git-path", "index.lock")
    if res.returncode != 0 or not res.stdout.strip():
        return None
    p = Path(res.stdout.strip())
    return p if os.path.isabs(str(p)) else None


def _execute_treehouse_return_with_lock_retry(
    slot_p: Path,
    *,
    cwd: Path | None = None,
    label: str = "worktree",
    task_id: str = "",
    if_lease_holder: str | None = None,
    if_lease_id: str | None = None,
    force: bool = True,
    check_custody: bool = True,
    allowed_nested: Sequence[Path | str] = (),
    custody_exit_code: int = 1,
    lock_exit_code: int = 1,
    post_lock_check: Callable[[Path], None] | None = None,
    ports: CustodyPorts,
) -> subprocess.CompletedProcess[str]:
    wait_raw = os.environ.get("FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS") or os.environ.get("FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS") or "1"
    if not re.fullmatch(r"(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)", wait_raw):
        print(f"teardown: invalid treehouse return lock retry wait '{wait_raw}'; using 1s", file=sys.stderr)
        wait_raw = "1"
    lock_retry_wait = float(wait_raw)
    try:
        retries = int(os.environ.get("FM_TREEHOUSE_RETURN_LOCK_RETRIES") or "3")
    except ValueError:
        retries = 3
    try:
        stale_age = int(os.environ.get("FM_STALE_WORKTREE_LOCK_AGE_SECS") or "30")
    except ValueError:
        stale_age = 30

    def _preflight() -> Path:
        canon = canonical_dir(slot_p)
        if canon is None:
            raise CustodyRefusal(
                "copy-gone-before-slot-return",
                "cannot-canonicalize",
                f"REFUSED: cannot canonicalize pool slot {slot_p}; retain its records and lease and inspect the slot path before retrying.",
                raw_verbatim=f"REFUSED: cannot canonicalize pool slot {slot_p}; retain its records and lease and inspect the slot path before retrying.",
                exit_code=1,
            )
        if check_custody and _git(canon, "rev-parse", "--git-dir").returncode == 0:
            allowed_list = [canonical_dir(a) or Path(normalize_nonexistent_path(a)) for a in allowed_nested]
            try:
                reg = _find_registered_nested_copies(canon)
            except CustodyUnaskedError as exc:
                raise CustodyRefusal(
                    "slot-registered-copies-proven",
                    "registered-copies-unreadable",
                    f"REFUSED: cannot inspect registered copies in pool slot {canon}; retain its records and lease and report the Git inspection failure ({exc}).",
                    exit_code=custody_exit_code,
                ) from exc
            extra = [r for r in reg if all(not same_path(r, a) for a in allowed_list)]
            if extra:
                c_str = str(extra[0])
                msg = (
                    f"REFUSED: pool slot {fm_refuse_text(str(canon))} contains registered copy {fm_refuse_text(c_str)} "
                    f"that is not one of task {task_id or 'task'}'s proven copies; its record and lease must stay in place, even with --force. "
                    "Keep each listed copy and its records. If an active task record owns a listed copy's work, "
                    "reassociate that task to it first with FM_HOME=/path/to/owning-home bin/fm-control.sh <owning-task> reassociate --worktree <copy> --note <why>."
                )
                raise CustodyRefusal("slot-registered-copies-proven", "registered-copy-remained", msg, raw_verbatim=msg, exit_code=custody_exit_code)
        if post_lock_check is not None:
            post_lock_check(canon)
        return canon

    canon = _preflight()
    eff_holder = None if force else if_lease_holder
    eff_id = None if force else if_lease_id
    res = ports.treehouse.return_slot(
        canon,
        if_lease_holder=eff_holder,
        if_lease_id=eff_id,
        force=force,
        cwd=cwd,
    )
    if res.stdout.strip():
        print(res.stdout.rstrip(), file=sys.stderr)
    if res.returncode == 0:
        return res
    if res.stderr.strip():
        print(res.stderr.rstrip(), file=sys.stderr)
    out_txt = (res.stderr or "") + "\n" + (res.stdout or "")
    if not _is_index_lock_error(out_txt):
        return res

    idx_lock = _git_index_lock_path(canon)
    lock_desc = str(idx_lock) if idx_lock is not None else "index.lock"

    for attempt in range(1, retries + 1):
        print(
            f"teardown: {label} return failed with transient git lock ({lock_desc}); waiting {wait_raw}s and retrying ({attempt}/{retries})",
            file=sys.stderr,
        )
        if lock_retry_wait > 0:
            time.sleep(lock_retry_wait)
        cur_idx_lock = _git_index_lock_path(canon)
        if cur_idx_lock is not None and os.path.lexists(cur_idx_lock):
            continue
        canon = _preflight()
        res = ports.treehouse.return_slot(
            canon,
            if_lease_holder=eff_holder,
            if_lease_id=eff_id,
            force=force,
            cwd=cwd,
        )
        if res.stdout.strip():
            print(res.stdout.rstrip(), file=sys.stderr)
        if res.returncode == 0:
            print(f"teardown: {label} return succeeded on retry; lock cleared on its own", file=sys.stderr)
            return res
        if res.stderr.strip():
            print(res.stderr.rstrip(), file=sys.stderr)
        out_txt = (res.stderr or "") + "\n" + (res.stdout or "")
        if not _is_index_lock_error(out_txt):
            print(f"teardown: {label} return failed with a non-lock error after retry; aborting", file=sys.stderr)
            return res

    canon = canonical_dir(slot_p) or canon
    idx_lock = _git_index_lock_path(canon)
    if idx_lock is not None and os.path.lexists(idx_lock):
        stale_chk = subprocess.run(
            [
                "bash",
                "-c",
                '. "$1/fm-lock-lib.sh"; fm_lock_is_provably_stale "$2" "$3" "$4"',
                "_",
                str(BIN_DIR),
                str(idx_lock),
                str(stale_age),
                str(canon),
            ],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if stale_chk.stderr.strip():
            print(stale_chk.stderr.rstrip(), file=sys.stderr)
        if stale_chk.returncode == 0:
            subprocess.run(["rm", "-f", str(idx_lock)], check=False)
            print(
                f"teardown: removed provably-stale git lock {idx_lock} (age >= {stale_age}s, no live holder) and retrying {label} return",
                file=sys.stderr,
            )
            canon = _preflight()
            res = ports.treehouse.return_slot(
                canon,
                if_lease_holder=eff_holder,
                if_lease_id=eff_id,
                force=force,
                cwd=cwd,
            )
            if res.stdout.strip():
                print(res.stdout.rstrip(), file=sys.stderr)
            if res.returncode == 0:
                print(f"teardown: {label} return succeeded after stale-lock cleanup", file=sys.stderr)
                return res
            if res.stderr.strip():
                print(res.stderr.rstrip(), file=sys.stderr)
            print(f"teardown: {label} return still failing after stale-lock cleanup", file=sys.stderr)
            return res
        lock_desc = str(idx_lock)
        msg_l = (
            f"teardown: {label} return failed: git lock {lock_desc} persisted across {retries} retries "
            f"(waiting {wait_raw}s each) and is not provably stale (may belong to a live process); leaving it in place"
        )
        raise CustodyRefusal("copy-gone-before-slot-return", "treehouse-lock-refused", msg_l, raw_verbatim=msg_l, exit_code=lock_exit_code)

    print(
        f"teardown: {label} return failed: git index.lock signature persisted across {retries} retries (waiting {wait_raw}s each) even after the lock file disappeared",
        file=sys.stderr,
    )
    return res


def _strip_worktree_hook_artifacts(target: Path) -> None:
    if not target.is_dir():
        return
    for hk in (
        ".claude/settings.local.json",
        ".opencode/plugins/fm-turn-end.js",
        ".opencode/plugins/fm-busy-state.js",
        ".fm-grok-turnend",
        ".fm-kimi-turnend",
    ):
        if _git(target, "ls-files", "--error-unmatch", "--", hk).returncode != 0:
            with contextlib.suppress(OSError):
                (target / hk).unlink()


def _branch_tip_proved_disposable(
    proj: Path,
    br: str,
    *,
    def_br: str,
    proved_heads: Sequence[str] = (),
    pr_record: PrRecord | None = None,
    bundle_tips: Sequence[str] = (),
) -> bool:
    """True iff refs/heads/<br> resolves to a commit proved covered by landing/drop/bundle/default."""
    if not br or br == "HEAD" or br == def_br:
        return False
    tip_res = _git(proj, "rev-parse", "--verify", "--quiet", f"refs/heads/{br}^{{commit}}")
    if tip_res.returncode != 0:
        return False
    tip_sha = tip_res.stdout.strip()
    if not tip_sha:
        return False
    allowed_targets: list[str] = []
    for h in proved_heads:
        if h and h not in allowed_targets:
            allowed_targets.append(h)
    for tip in bundle_tips:
        if tip and tip not in allowed_targets:
            allowed_targets.append(tip)
    if pr_record is not None and pr_record.merged:
        for ph in (pr_record.head_sha, pr_record.merge_commit_sha):
            if ph and ph not in allowed_targets:
                allowed_targets.append(ph)
    for ref in (f"refs/heads/{def_br}", f"refs/remotes/origin/{def_br}"):
        r = _git(proj, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}")
        if r.returncode == 0 and r.stdout.strip() and r.stdout.strip() not in allowed_targets:
            allowed_targets.append(r.stdout.strip())
    for anc_target in allowed_targets:
        if tip_sha == anc_target:
            return True
        if _git(proj, "merge-base", "--is-ancestor", tip_sha, anc_target).returncode == 0:
            return True
    return False


def _detach_and_delete_task_branch(
    proj: Path,
    target: Path,
    recorded_branch: str,
    *,
    extra_branches: Sequence[str] = (),
    detach_target: bool = True,
    strip_hooks: bool = True,
    proved_heads: Sequence[str] = (),
    pr_record: PrRecord | None = None,
    bundle_tips: Sequence[str] = (),
) -> None:
    """Detach target worktree (if requested), delete proved-covered branches (unless default), and strip hook artifacts."""
    def_br = default_branch(proj)
    checked_br = ""
    if detach_target and target.is_dir():
        cur_res = _git(target, "rev-parse", "--abbrev-ref", "HEAD")
        checked_br = cur_res.stdout.strip() if cur_res.returncode == 0 else ""
        if checked_br and checked_br != "HEAD":
            _git(target, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach")
    candidates: list[str] = []
    for br in (checked_br, *extra_branches, recorded_branch):
        if br and br != "HEAD" and br != def_br and br not in candidates:
            candidates.append(br)
    for br in candidates:
        if _branch_tip_proved_disposable(
            proj,
            br,
            def_br=def_br,
            proved_heads=proved_heads,
            pr_record=pr_record,
            bundle_tips=bundle_tips,
        ):
            _git(proj, "branch", "-D", br)
        elif _git(proj, "rev-parse", "--verify", "--quiet", f"refs/heads/{br}^{{commit}}").returncode == 0:
            print(
                f"teardown: keeping branch {br} because its tip is not covered by the landing proof",
                file=sys.stderr,
            )
    if strip_hooks:
        _strip_worktree_hook_artifacts(target)


def _require_legacy_return_settled(
    state_dir: Path,
    task_id: str,
    spawn_gen: str,
    settles_slot: str | None,
    home: Path,
) -> None:
    marker = state_dir / f"{task_id}.teardown-return-pending"
    if not os.path.lexists(marker):
        return
    msg_pending = f"REFUSED: task {task_id} has a legacy return-pending record {marker} whose slot is not proved settled; its records stay in place"
    if marker.is_symlink():
        # fm-guard: copy-gone-before-slot-return
        raise CustodyRefusal("copy-gone-before-slot-return", "legacy-return-pending", msg_pending, raw_verbatim=msg_pending)
    try:
        lmeta = _read_meta(marker)
    except (OSError, UnicodeDecodeError) as exc:
        # fm-guard: copy-gone-before-slot-return
        raise CustodyRefusal("copy-gone-before-slot-return", "legacy-return-pending", msg_pending, raw_verbatim=msg_pending) from exc
    if lmeta.get("spawn_gen", "") != spawn_gen:
        return
    slot_raw = lmeta.get("slot") or ""
    if not slot_raw:
        return
    slot = canonical_dir(slot_raw) or Path(normalize_nonexistent_path(slot_raw))
    if settles_slot and same_path(slot, canonical_dir(settles_slot) or Path(normalize_nonexistent_path(settles_slot))):
        return
    try:
        st = parse_treehouse_state_strict(slot.parent.parent / "treehouse-state.json")
        leased_to_task = any(
            r.leased and (r.lease_holder == task_id or parse_lease_holder(r.lease_holder, this_home=home)[2:3] == (task_id,))
            for r in _match_slot_rows(st, slot)
        )
    except ValueError:
        leased_to_task = True
    if leased_to_task:
        # fm-guard: copy-gone-before-slot-return
        raise CustodyRefusal("copy-gone-before-slot-return", "legacy-return-pending", msg_pending, raw_verbatim=msg_pending)


def _release_finalize(
    req: ReleaseTaskRequest,
    eff_home: Path,
    eff_state: Path,
    eff_data: Path,
    eff_config: Path,
    tid: str,
    meta: dict[str, str],
    plan_path: Path,
    ports: CustodyPorts,
    *,
    prior_prepare: ReleaseTaskResult | None = None,
) -> ReleaseTaskResult:
    """Finalize teardown under project lock BEFORE deleting state/<id>.status and .meta."""
    if not plan_path.is_file() or plan_path.is_symlink():
        _ = prior_prepare or _release_prepare(req, eff_home, eff_state, eff_data, eff_config, tid, meta, plan_path, ports)
    plan_obj = json.loads(_read_regular_bytes(plan_path).decode("utf-8"))
    route = plan_obj.get("route") or "none"
    if route not in ("held", "shared", "keep", "reassigned"):
        plan_obj["finalize_started"] = True
        _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
        _write_custody_close_marker(
            eff_state,
            tid,
            spawn_gen=str(plan_obj.get("spawn_gen") or meta.get("spawn_gen") or ""),
            route=route,
            return_slot=plan_obj.get("return_slot"),
            finalize_started=True,
        )

    proj_raw = plan_obj.get("project") or meta.get("project") or ""
    wt_raw = plan_obj.get("worktree") or meta.get("worktree") or ""
    branch = plan_obj.get("branch") or meta.get("branch") or ""
    expected_head = plan_obj.get("head_sha") or ""
    return_slot_raw = plan_obj.get("return_slot")
    prior_copies_left = tuple(plan_obj.get("prior_copies_left") or ())
    already_owned = [
        (int(op["pid"]), str(op["birth_identity"]))
        for op in plan_obj.get("owned_pids", [])
        if isinstance(op, dict) and op.get("pid") and op.get("birth_identity")
    ]

    proj = Path(proj_raw) if proj_raw else Path()
    wt = canonical_dir(wt_raw) if wt_raw else None
    _require_legacy_return_settled(
        eff_state,
        tid,
        str(plan_obj.get("spawn_gen") or meta.get("spawn_gen") or ""),
        return_slot_raw if route in ("exclusive", "enclosed", "held", "peer", "shared") else None,
        eff_home,
    )

    # 1. Reap owned processes BEFORE taking long project lock (max 3 passes).
    reaped_pids: list[int] = [int(p) for p in (plan_obj.get("reaped_pids") or [])]
    ret_match_set = {str(canonical_dir(p) or p) for p in (plan_obj.get("matching_retained_copies") or [])}
    root_shared_or_reassigned = route in ("shared", "reassigned") and (
        not return_slot_raw or wt is None or same_path(wt, return_slot_raw)
    )
    reap_roots: list[Path] = []
    if not root_shared_or_reassigned and wt is not None:
        if str(wt) not in ret_match_set:
            reap_roots.append(wt)
        if return_slot_raw and route in ("exclusive", "enclosed") and not same_path(return_slot_raw, wt) and str(return_slot_raw) not in ret_match_set:
            reap_roots.append(Path(return_slot_raw))
        if route not in ("reassigned", "shared"):
            for op_s in plan_obj.get("own_nested_copies") or []:
                op_p = canonical_dir(op_s) or Path(op_s)
                if str(op_p) not in ret_match_set and all(not same_path(op_p, ex) for ex in reap_roots):
                    reap_roots.append(op_p)
    if req.task_tmp and req.task_tmp.exists():
        reap_roots.append(req.task_tmp)

    if reap_roots:
        backend = meta.get("backend") or "tmux"
        window = meta.get("window") or ""
        anchor = ports.runtime.endpoint_anchor(backend, window)
        if root_shared_or_reassigned:
            # Best-effort tasktmp reap; unproven tasktmp holders left untouched if endpoint anchor was proven or reap already ran
            try:
                owned_now, _ = _prove_process_custody_ancestry(
                    reap_roots, anchor, ports, task_id=tid, project=proj if proj_raw else None, home=eff_home, state_dir=eff_state, already_owned=already_owned
                )
            except CustodyRefusal:
                if anchor.state != "proven" and not plan_obj.get("reap_done"):
                    raise
                owned_now = []
            if owned_now:
                reaped_pids.extend(_audit_and_reap_processes(eff_state, tid, owned_now, ports))
        else:
            for _pass in range(3):
                owned_now, foreign_hits = _prove_process_custody_ancestry(
                    reap_roots,
                    anchor,
                    ports,
                    task_id=tid,
                    project=proj if proj_raw else None,
                    home=eff_home,
                    state_dir=eff_state,
                    already_owned=already_owned,
                )
                if foreign_hits:
                    _fp, msg = foreign_hits[0]
                    # fm-guard: teardown-process-reap-custody
                    raise CustodyRefusal("teardown-process-reap-custody", "unproved-process-finalize", msg, raw_verbatim=msg)
                if not owned_now:
                    break
                reaped_pids.extend(_audit_and_reap_processes(eff_state, tid, owned_now, ports))
            else:
                owned_chk, foreign_chk = _prove_process_custody_ancestry(
                    reap_roots,
                    anchor,
                    ports,
                    task_id=tid,
                    project=proj if proj_raw else None,
                    home=eff_home,
                    state_dir=eff_state,
                    already_owned=already_owned,
                )
                if foreign_chk:
                    _fp, msg = foreign_chk[0]
                    # fm-guard: teardown-process-reap-custody
                    raise CustodyRefusal("teardown-process-reap-custody", "unproved-process-finalize", msg, raw_verbatim=msg)
                if owned_chk:
                    msg = f"REFUSED: leaked processes for {tid} remain after 3 reap attempts (pid {owned_chk[0].pid}); preserving worktree for retry."
                    raise CustodyRefusal("teardown-process-reap-custody", "process-survived-reap", msg, raw_verbatim=msg)

    pr_rec_cached = _pr_record_from_plan(plan_obj)
    kind = plan_obj.get("kind") or meta.get("kind") or "ship"

    def _prove_return_holders(c: Path) -> None:
        _, foreign_ret = _prove_process_custody_ancestry(
            [c],
            lambda: ports.runtime.endpoint_anchor(meta.get("backend") or "tmux", meta.get("window") or ""),
            ports,
            task_id=tid,
            project=proj if proj_raw else None,
            home=eff_home,
            state_dir=eff_state,
            already_owned=already_owned,
        )
        if foreign_ret:
            _fp, msg = foreign_ret[0]
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal("teardown-process-reap-custody", "return-holder-unproved", msg, raw_verbatim=msg)

    def _emit_final_landed_event() -> None:
        if kind != "ship":
            return
        if req.force:
            fm_guard_event(
                "teardown-unlanded",
                "bypass",
                rule="landed-work",
                task=tid,
                head=expected_head,
                override=True,
                cleared_by="force",
                home=eff_home,
                state_dir=eff_state,
            )
        elif not req.force:
            fm_guard_event(
                "teardown-unlanded",
                "allow",
                rule="landed-work",
                task=tid,
                head=expected_head,
                override=False,
                home=eff_home,
                state_dir=eff_state,
            )

    if not proj_raw or not Path(proj_raw).is_dir() or route in ("none", "keep", "reassigned"):
        if not req.skip_skipped_copies:
            _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=(proj if proj_raw and proj.is_dir() else None))
        with contextlib.suppress(OSError):
            (eff_state / f"{tid}.teardown-return-pending").unlink()
        _clear_custody_close_marker(eff_state, tid)
        if route != "none":
            _emit_final_landed_event()
        return ReleaseTaskResult(
            "finalize",
            tid,
            route,
            plan_path,
            None,
            landed_method=plan_obj.get("landed_method"),
            reaped_pids=tuple(reaped_pids),
            recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
            head_sha=expected_head,
            other_owner=plan_obj.get("other_owner"),
            other_owner_home=plan_obj.get("other_owner_home"),
            prior_copies_left=prior_copies_left,
            enclosing_slot=plan_obj.get("enclosing_slot"),
            peer_ids=tuple(plan_obj.get("peer_ids") or ()),
        )

    if route == "orca":
        if wt is not None and _is_git_worktree(wt):
            if kind != "scout" and not req.force:
                clean, dirty, derr = _worktree_dirty_entries(wt, allow_claude_untracked=True)
                if derr or (not clean and not req.drop_file):
                    fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
                    raise CustodyRefusal("pooled-copy-no-discard", "dirty-under-lock", f"{wt} became dirty before finalize: {derr or dirty[:4]}")
            if expected_head and not req.force and kind != "scout":
                cur_head = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                if cur_head != expected_head:
                    fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=cur_head, home=eff_home, state_dir=eff_state)
                    raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", f"HEAD moved from {expected_head} to {cur_head}")
            if not req.force:
                _retire_manifest_for_release(proj, wt, tid, branch, meta, plan_obj, eff_home, eff_state, ports)
            orca_heads = [h for h in (expected_head,) if h]
            if req.force or kind == "scout":
                oh = _git(wt, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                if oh:
                    orca_heads.append(oh)
            _detach_and_delete_task_branch(
                proj,
                wt,
                branch,
                proved_heads=orca_heads,
                pr_record=pr_rec_cached,
                bundle_tips=tuple(plan_obj.get("bundle_tips") or ()),
            )
        if not req.skip_skipped_copies:
            _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=proj)
        _reap_archive_branches(proj, tid, pr_record=pr_rec_cached, force=req.force, kind=kind)
        with contextlib.suppress(OSError):
            (eff_state / f"{tid}.teardown-return-pending").unlink()
        _clear_custody_close_marker(eff_state, tid)
        _emit_final_landed_event()
        return ReleaseTaskResult(
            "finalize",
            tid,
            "orca",
            plan_path,
            None,
            landed_method=plan_obj.get("landed_method"),
            reaped_pids=tuple(reaped_pids),
            recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
            head_sha=expected_head,
            prior_copies_left=prior_copies_left,
        )

    # 2. Slow nested / foreign closeout OUTSIDE project lock (with durable slot lease when available).
    away_flag = (eff_state / ".afk").exists() or (eff_state / ".afk-contract").exists()
    bundle_cand = req.bundle_file or ((eff_state / f"{tid}.teardown-bundle") if (eff_state / f"{tid}.teardown-bundle").exists() else None)
    pr_url_fin = meta.get("pr") or None
    delivery_mode_fin = plan_obj.get("delivery_mode") or meta.get("mode") or "no-mistakes"
    base_branch_fin = meta.get("base_branch") or None
    enc_slot_raw = plan_obj.get("enclosing_slot")
    slot_for_own = Path(return_slot_raw) if return_slot_raw else (Path(enc_slot_raw) if enc_slot_raw else None)
    own_nested_list = [Path(p) for p in (plan_obj.get("own_nested_copies") or [])]
    rem_roots_fin: list[Path] = []
    if wt is not None:
        rem_roots_fin.append(wt)
    if return_slot_raw and route != "shared":
        rem_roots_fin.append(Path(return_slot_raw))
    rem_roots_fin.extend([op for op in own_nested_list if all(not same_path(op, r) for r in rem_roots_fin)])
    if req.task_tmp:
        rem_roots_fin.append(req.task_tmp)
    rem_refs_fin = (
        [ln.strip() for ln in _git(proj, "for-each-ref", "--format=%(refname)", f"refs/heads/archive/{tid}-submitted-*", f"refs/heads/archive/{tid}-pipeline-*").stdout.splitlines() if ln.strip()]
        if proj_raw and proj.is_dir()
        else []
    )

    retained_copies: list[str] = []
    retained_receipts: list[tuple[str, str, str | None]] = []
    held_copies = list(plan_obj.get("held_copies") or [])
    held_copy_details_list = [tuple(x) for x in (plan_obj.get("held_copy_details") or ())]
    matching_ret = list(plan_obj.get("matching_retained_copies") or [])
    foreign_list = [fc for fc in (plan_obj.get("foreign_copies") or []) if not held_copies and not matching_ret]

    if (
        route in ("exclusive", "enclosed")
        and return_slot_raw
        and not held_copies
        and not matching_ret
        and plan_obj.get("slot_custody") == "lease"
        and Path(return_slot_raw).is_dir()
        and not _slot_is_durably_leased(Path(return_slot_raw))
    ):
        slot_lost_p = Path(return_slot_raw)
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal(
            "pooled-copy-no-discard",
            "lost-durable-lease",
            f"REFUSED: reserved pool slot {slot_lost_p} lost its durable lease; retaining the task record and contents",
            raw_verbatim=f"REFUSED: reserved pool slot {slot_lost_p} lost its durable lease; retaining the task record and contents",
        )

    cleanup_rec_fin = meta.get("cleanup_recovery") or ""
    if (
        route not in ("shared", "reassigned", "keep", "orca", "none")
        and kind == "ship"
        and not req.force
    ):
        if expected_head and wt is not None and wt.is_dir() and _is_git_worktree(wt):
            cur_fin_h = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
            if cur_fin_h != expected_head:
                fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=cur_fin_h, home=eff_home, state_dir=eff_state)
                msg_hm = f"REFUSED: {wt} changed to HEAD {cur_fin_h} after its landing proof; retain the lease and task record and retry for a fresh proof"
                raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", msg_hm, raw_verbatim=msg_hm)
        if plan_obj.get("landed_method") == "verified_bundle":
            if wt is not None and _is_git_worktree(wt):
                lv_fin = prove_landed(
                    proj,
                    wt,
                    pr_url=pr_url_fin,
                    branch=branch,
                    base_branch=base_branch_fin,
                    delivery_mode=delivery_mode_fin,
                    ports=ports,
                    fetch=False,
                    allow_verified_bundle=True,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_fin,
                    removed_refs=rem_refs_fin,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_stage_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec_fin,
                )
            elif branch and proj_raw and proj.is_dir() and _git(proj, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}").returncode == 0:
                lv_fin = prove_landed(
                    proj,
                    proj,
                    ref_target=f"refs/heads/{branch}",
                    pr_url=pr_url_fin,
                    branch=branch,
                    base_branch=base_branch_fin,
                    delivery_mode=delivery_mode_fin,
                    ports=ports,
                    fetch=False,
                    allow_verified_bundle=True,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_fin,
                    removed_refs=rem_refs_fin,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_stage_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec_fin,
                )
            else:
                lv_fin = None
            if lv_fin is not None and not lv_fin.landed:
                _refuse_unlanded_ship_verdict(lv_fin, tid, eff_home, eff_state)
        if plan_obj.get("bundle_slot_tip_admitted") and return_slot_raw and Path(return_slot_raw).is_dir():
            sr_p = Path(return_slot_raw)
            if wt is None or not same_path(sr_p, wt):
                sr_lv = prove_landed(
                    proj,
                    sr_p,
                    pr_url=pr_url_fin,
                    branch=branch,
                    base_branch=base_branch_fin,
                    delivery_mode=delivery_mode_fin,
                    ports=ports,
                    fetch=False,
                    allow_verified_bundle=True,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_fin,
                    removed_refs=rem_refs_fin,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_stage_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec_fin,
                )
                if not sr_lv.landed:
                    if sr_lv.detail and "bundle preservation unavailable" not in sr_lv.detail:
                        print(f"teardown: bundle preservation unavailable: {sr_lv.detail}", file=sys.stderr)
                    raise CustodyRefusal(
                        "teardown-unlanded",
                        "own-slot-unlanded-finalize",
                        f"REFUSED: pool slot {sr_p} failed final bundle preservation proof.",
                        remedy=sr_lv.detail,
                    )

    # 2a. Dispose proved non-held foreign copies in reverse path order (each re-proved first).
    if return_slot_raw and route in ("exclusive", "enclosed") and foreign_list and Path(return_slot_raw).is_dir():
        slot_pre = Path(return_slot_raw)
        pre_route, _, _, _, _, _, _ = _resolve_teardown_route_detail(eff_home, eff_state, tid, meta, ports)
        if pre_route == route:
            if plan_obj.get("slot_custody") is None:
                _ensure_durable_lease(eff_home, tid, slot_pre, format_lease_holder(eff_home, tid), ports, project=proj)
            ordered_foreign = sorted(dict.fromkeys(foreign_list), reverse=True)
            foreign_inv = enumerate_local_homes(eff_home, eff_state, tolerant=False, deadline=scan_deadline())
            if not foreign_inv.complete:
                # fm-guard: slot-owner-claim
                raise CustodyRefusal("slot-owner-claim", "incomplete-home-inventory", "; ".join(foreign_inv.notes))
            # Re-prove every foreign copy before changing any
            for fc_s in ordered_foreign:
                fc_p = Path(fc_s)
                for fo_home, fo_tid, fo_meta, _fo_fields in foreign_inv.records:
                    if same_path(fo_home, eff_home) and fo_tid == tid:
                        continue
                    for fo_key in ("worktree", "home", "prior_worktree"):
                        for fo_val in _read_meta_list(fo_meta, fo_key):
                            fo_real = canonical_dir(fo_val)
                            if fo_real is not None and paths_overlap(fo_real, fc_p):
                                # fm-guard: slot-owner-claim
                                raise CustodyRefusal(
                                    "slot-owner-claim",
                                    "foreign-copy-claimed",
                                    f"foreign copy {fc_p} is now task {fo_tid}'s recorded {fo_key} (home {fo_home}); nothing was removed",
                                )
                if not os.path.lexists(fc_p):
                    if any(same_path(r, fc_p) for r in _find_registered_nested_copies(slot_pre)):
                        # fm-guard: nested-copy-reproof
                        raise CustodyRefusal("nested-copy-reproof", "foreign-missing-registered", f"foreign nested copy {fc_p} is missing on disk yet still registered")
                    continue
                try:
                    fc_procs = [
                        p
                        for p in ports.runtime.process_snapshot([fc_p], include_open_files=False)
                        if p.pid != os.getpid() and p.comm not in SYSTEM_INDEXER_COMMS
                    ]
                except CustodyUnaskedError as exc_p:
                    env = _emit_preservation_refusal(eff_home, eff_state, eff_data, eff_config, tid, "inspection-unavailable", f"foreign copy {fc_p} in pool slot {slot_pre}: process scan failed ({exc_p})", fc_s, force=req.force)
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-proc-scan-failed", env, raw_verbatim=env) from exc_p
                if fc_procs:
                    env = _emit_preservation_refusal(
                        eff_home,
                        eff_state,
                        eff_data,
                        eff_config,
                        tid,
                        "process-cwd-owner",
                        f"foreign copy {fc_p} in pool slot {slot_pre}: process {fc_procs[0].pid} is running in it",
                        fc_s,
                        why=f"process {fc_procs[0].pid} is running in it",
                        pid=fc_procs[0].pid,
                        force=req.force,
                    )
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-proc-finalize", env, raw_verbatim=env)
                fc_clean, fc_dirty, fc_err = _worktree_dirty_entries(fc_p, allow_claude_untracked=True)
                if fc_err or not fc_clean:
                    env = _emit_preservation_refusal(eff_home, eff_state, eff_data, eff_config, tid, "copy-preserved", f"foreign copy {fc_p} in pool slot {slot_pre} is dirty: {fc_err or fc_dirty[:4]}", fc_s, force=req.force)
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-dirty-finalize", env, raw_verbatim=env)
                fc_lk_chk, fc_lpid_chk, fc_lfile_chk = _read_vernant_creation_lock(fc_p)
                if fc_lk_chk == "other":
                    env = _emit_preservation_refusal(eff_home, eff_state, eff_data, eff_config, tid, "creation-lock-owner", f"foreign copy {fc_p} in pool slot {slot_pre}: locked by something other than Vernant's creation lock", fc_s, force=req.force)
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-other-lock-finalize", env, raw_verbatim=env)
                if fc_lk_chk == "unreadable":
                    env = _emit_preservation_refusal(eff_home, eff_state, eff_data, eff_config, tid, "inspection-unavailable", f"foreign copy {fc_p} in pool slot {slot_pre}: its lock state cannot be read", fc_s, force=req.force)
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-lock-unreadable-finalize", env, raw_verbatim=env)
                if fc_lk_chk == "vernant" and fc_lpid_chk and fc_lfile_chk is not None:
                    lst_chk, lnote_chk = _check_lock_launcher_live(fc_lpid_chk, fc_lfile_chk)
                    if lst_chk != "gone":
                        env = _emit_preservation_refusal(
                            eff_home,
                            eff_state,
                            eff_data,
                            eff_config,
                            tid,
                            "lock-launcher-owner",
                            f"foreign copy {fc_p} stays in pool slot {slot_pre}: its creation-lock launcher process {fc_lpid_chk} may still be running{lnote_chk}.",
                            fc_s,
                            why=f"its creation-lock launcher process {fc_lpid_chk} may still be running{lnote_chk}",
                            pid=fc_lpid_chk,
                            force=req.force,
                        )
                        # fm-guard: nested-copy-reproof
                        raise CustodyRefusal("nested-copy-reproof", "foreign-launcher-live-finalize", env, raw_verbatim=env)
                fc_lv = prove_landed(
                    proj,
                    fc_p,
                    pr_url=pr_url_fin,
                    branch=None,
                    ports=ports,
                    fetch=False,
                    allow_verified_bundle=not req.idle_reap_admission,
                    bundle_file=bundle_cand,
                    data_dir=eff_data,
                    task_id=tid,
                    removal_roots=rem_roots_fin,
                    removed_refs=rem_refs_fin,
                    require_captain_call=True,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_or_quiet=away_flag,
                    bundle_stage_dir=req.run_dir,
                    cleanup_recovery=cleanup_rec_fin,
                )
                if not fc_lv.landed:
                    r_rule = "inspection-unavailable" if fc_lv.unasked_reason else "copy-landed"
                    env = _emit_preservation_refusal(eff_home, eff_state, eff_data, eff_config, tid, r_rule, f"foreign copy {fc_p} in pool slot {slot_pre}: {fc_lv.detail}", fc_s, force=req.force)
                    # fm-guard: nested-copy-reproof
                    raise CustodyRefusal("nested-copy-reproof", "foreign-unlanded-finalize", env, raw_verbatim=env)
            for fc_s in ordered_foreign:
                fc_p = Path(fc_s)
                if not os.path.lexists(fc_p):
                    continue
                entries_f = preservable_ignored_entries(fc_p, mode="releasable")
                if entries_f:
                    try:
                        _preserve_ignored_safe(
                            fc_p,
                            eff_data / tid / "nested-copy-preserved",
                            entries_f,
                            hash_len=64,
                            run_dir=req.run_dir,
                            removal_roots=rem_roots_fin,
                            project=proj,
                        )
                    except (CustodyRefusal, OSError, ValueError) as exc:
                        env = _emit_preservation_refusal(
                            eff_home,
                            eff_state,
                            eff_data,
                            eff_config,
                            tid,
                            "ignored-bytes-preserved",
                            f"the ignored files of foreign copy {fc_p} could not be preserved in {eff_data / tid / 'nested-copy-preserved'}: {exc}; it was not removed.",
                            fc_s,
                            force=req.force,
                        )
                        raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "foreign-preserve-failed", env, raw_verbatim=env) from exc
                lk_f, _, _ = _read_vernant_creation_lock(fc_p)
                if lk_f == "vernant":
                    out = ports.governance.execute_closeout(slot_pre, fc_p)
                    if not out.released:
                        ref_msg = _save_closeout_refusal_output("foreign", fc_p, out, eff_data, tid)
                        # fm-guard: nested-copy-vernant-closeout
                        raise CustodyRefusal("nested-copy-vernant-closeout", "closeout-failed", ref_msg, raw_verbatim=ref_msg)
                elif lk_f == "absent":
                    protected = _git_copy_protects(fc_p)
                    rem_f = _git(slot_pre, "worktree", "remove", fc_s)
                    if rem_f.returncode != 0:
                        if protected and rem_f.returncode == 128:
                            env = _emit_preservation_refusal(
                                eff_home,
                                eff_state,
                                eff_data,
                                eff_config,
                                tid,
                                "nonforced-removal",
                                f"git worktree remove would not remove foreign copy {fc_p} without force",
                                fc_s,
                                force=req.force,
                            )
                            raise CustodyRefusal("nested-copy-vernant-closeout", "nonforced-removal", env, raw_verbatim=env)
                        raise CustodyRefusal("slot-registered-copies-proven", "foreign-remove-failed", f"git worktree remove failed for {fc_p}: {rem_f.stderr.strip()}")
                else:
                    raise CustodyRefusal("nested-copy-vernant-closeout", "unknown-lock", f"cannot release unknown-locked foreign copy {fc_p}")
                if os.path.lexists(fc_p) or any(same_path(r, fc_p) for r in _find_registered_nested_copies(slot_pre)):
                    raise CustodyRefusal("slot-registered-copies-proven", "foreign-still-present", f"foreign copy {fc_p} is still present or registered after release")
                _emit_preservation_outcome(eff_home, "retry-succeeded", fc_s, tid)
                print(f"teardown: removed landed foreign copy {fm_refuse_text(fc_s)} from pool slot {fm_refuse_text(str(slot_pre))}", file=sys.stderr)

    # 2b. Dispose task's own nested copies (Vernant-locked copies first; also runs for held and peer routes).
    held_canon_set = {str(canonical_dir(p) or p) for p in held_copies}
    foreign_canon_set = {str(canonical_dir(p) or p) for p in foreign_list}
    own_to_dispose = [
        cp_s
        for cp_s in sorted(
            dict.fromkeys([*plan_obj.get("own_nested_copies", []), *([str(wt)] if route in ("enclosed", "peer") and wt is not None else [])]),
            reverse=True,
        )
        if str(canonical_dir(cp_s) or cp_s) not in held_canon_set and str(canonical_dir(cp_s) or cp_s) not in foreign_canon_set
    ]
    def _reprove_own_copy(cp: Path) -> None:
        own_heads_proof = plan_obj.get("own_copy_heads") if isinstance(plan_obj.get("own_copy_heads"), dict) else {}
        cp_canon_s = str(canonical_dir(cp) or cp)
        is_wt_cp = wt is not None and same_path(cp, wt)
        if is_wt_cp and (req.force or kind == "scout"):
            return
        cp_nested_ex = _find_registered_nested_copies(cp)
        cp_cl, cp_di, cp_de = _worktree_dirty_entries(cp, exempt_abs_paths=cp_nested_ex, allow_claude_untracked=True)
        if cp_de or (not cp_cl and not (is_wt_cp and req.drop_file)):
            fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "own-copy-dirty-before-remove",
                f"REFUSED: {tid}'s own nested copy {cp} became dirty after prepare ({cp_de or cp_di[:4]}); nothing was removed",
            )
        cp_expected_head = str(own_heads_proof.get(cp_canon_s) or (expected_head if is_wt_cp else "") or "")
        cp_head_now = _git(cp, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
        if not cp_expected_head or not cp_head_now or cp_head_now != cp_expected_head:
            fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=cp_head_now, home=eff_home, state_dir=eff_state)
            msg_oh = f"REFUSED: {cp} changed to HEAD {cp_head_now or 'unreadable'} after its landing proof ({cp_expected_head or 'unproved'}); retain the lease and task record and retry for a fresh proof"
            # fm-guard: teardown-slot-route-reproof
            raise CustodyRefusal("teardown-slot-route-reproof", "own-copy-head-moved", msg_oh, raw_verbatim=msg_oh)

    if own_to_dispose and route in ("exclusive", "enclosed", "held", "peer"):
        slot_target_own = slot_for_own if (slot_for_own is not None and slot_for_own.is_dir()) else proj
        if return_slot_raw and route in ("exclusive", "enclosed", "held") and Path(return_slot_raw).is_dir():
            if plan_obj.get("slot_custody") is None:
                _ensure_durable_lease(eff_home, tid, Path(return_slot_raw), format_lease_holder(eff_home, tid), ports, project=proj)
        for cp_str in own_to_dispose:
            cp = Path(cp_str)
            if not cp.is_dir() or (return_slot_raw and same_path(cp, return_slot_raw)):
                continue
            lk_ow, _, _ = _read_vernant_creation_lock(cp)
            if lk_ow == "vernant":
                _reprove_own_copy(cp)
                kept, rec_p = _dispose_own_locked_copy(
                    proj=proj,
                    slot_pre=slot_target_own,
                    copy=cp,
                    own_nested_copies=own_nested_list,
                    tid=tid,
                    eff_home=eff_home,
                    eff_state=eff_state,
                    eff_data=eff_data,
                    eff_config=eff_config,
                    pr_url=pr_url_fin,
                    branch=branch,
                    base_branch=base_branch_fin,
                    delivery_mode=delivery_mode_fin,
                    bundle_file=bundle_cand,
                    removal_roots=rem_roots_fin,
                    removed_refs=rem_refs_fin,
                    idle_reap_admission=req.idle_reap_admission,
                    actor=req.actor,
                    away_flag=away_flag,
                    run_dir=req.run_dir,
                    ports=ports,
                )
                if kept:
                    retained_copies.append(cp_str)
                    rec_eff = rec_p if rec_p is not None else _retained_receipt_path(eff_data, cp)
                    pres_v = _retained_field(rec_eff, "preserve") or None if rec_eff.is_file() else None
                    retained_receipts.append((cp_str, str(rec_eff), pres_v))
            elif lk_ow in ("other", "unreadable"):
                raise CustodyRefusal("nested-copy-vernant-closeout", "unknown-lock", f"cannot release unknown-locked own nested copy {cp}")

    if retained_copies:
        if route == "peer" or not return_slot_raw:
            peer_sl = plan_obj.get("enclosing_slot") or ""
            msg_rp = (
                f"REFUSED: own nested copy {fm_refuse_text(retained_copies[0])} was kept by Vernant's closeout driver "
                f"(record {fm_refuse_text(retained_receipts[0][1] if retained_receipts else '')}) in pool slot {fm_refuse_text(str(peer_sl))}, "
                "which another live task still works in, so this task cannot hold the slot under its lease; "
                "the copy, the slot and the record stay as they are, the task was not closed, and a retry asks the driver nothing."
            )
            raise CustodyRefusal("nested-copy-vernant-closeout", "retained-in-peer-slot", msg_rp, raw_verbatim=msg_rp)
        slot_ret_p = Path(return_slot_raw)
        if not _slot_is_durably_leased(slot_ret_p):
            msg_rl = (
                f"REFUSED: pool slot {fm_refuse_text(str(slot_ret_p))} could not be durably leased, and a close that keeps "
                f"own nested copy {fm_refuse_text(retained_copies[0])} never leaves its slot without a durable lease, "
                "since a later treehouse get could reset it over the copy; the copy, the slot and the record stay as they are, "
                "and a retry asks the driver nothing."
            )
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "retained-requires-durable-lease", msg_rl, raw_verbatim=msg_rl)

    # Remove unlocked own nested copies unless held as retained (still runs inside held/exclusive/enclosed; peer removes in lock section)
    if route in ("exclusive", "enclosed", "held"):
        ret_set_fin = {str(canonical_dir(p) or p) for p in retained_copies}
        own_heads_map = plan_obj.get("own_copy_heads") if isinstance(plan_obj.get("own_copy_heads"), dict) else {}
        if (
            route in ("exclusive", "enclosed")
            and not retained_copies
            and return_slot_raw
            and Path(return_slot_raw).is_dir()
            and not (req.force and req.drop_file)
            and kind != "scout"
        ):
            slot_pre_own = Path(return_slot_raw)
            slot_ex = list(_find_registered_nested_copies(slot_pre_own)) + [Path(p) for p in own_to_dispose if Path(p).is_dir()]
            s_cl, s_di, s_de = _worktree_dirty_entries(slot_pre_own, exempt_abs_paths=slot_ex, allow_claude_untracked=True)
            if s_de or not s_cl:
                fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
                # fm-guard: pooled-copy-no-discard
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "enclosing-slot-dirty-before-own-remove",
                    f"REFUSED: pool slot {slot_pre_own} became dirty after prepare ({s_de or s_di[:4]}); nothing was removed",
                )
            enc_exp_pre = str(plan_obj.get("enclosing_slot_head") or (expected_head if wt is not None and same_path(wt, slot_pre_own) else "") or "")
            enc_now_pre = _git(slot_pre_own, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
            if enc_exp_pre and (not enc_now_pre or enc_now_pre != enc_exp_pre):
                fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=enc_now_pre, home=eff_home, state_dir=eff_state)
                msg_eh = f"REFUSED: {slot_pre_own} changed to HEAD {enc_now_pre or 'unreadable'} after its landing proof ({enc_exp_pre}); retain the lease and task record and retry for a fresh proof"
                # fm-guard: teardown-slot-route-reproof
                raise CustodyRefusal("teardown-slot-route-reproof", "enclosing-slot-head-moved", msg_eh, raw_verbatim=msg_eh)
        for cp_str in own_to_dispose:
            cp = Path(cp_str)
            if not cp.is_dir() or (return_slot_raw and same_path(cp, return_slot_raw)):
                continue
            cp_canon_s = str(canonical_dir(cp) or cp)
            if cp_canon_s in ret_set_fin:
                continue
            _reprove_own_copy(cp)
            rm_own = _git(proj, "worktree", "remove", "--force", cp_str)
            if rm_own.returncode != 0:
                raise CustodyRefusal("nested-copy-vernant-closeout", "own-remove-failed", f"could not remove {tid}'s nested copy {cp}: {rm_own.stderr.strip()}")

    if retained_copies or (route == "held" and held_copies):
        assert return_slot_raw
        slot_held_p = Path(return_slot_raw)
        if not _slot_is_durably_leased(slot_held_p):
            ok_h, lid_h, lh_h, err_h = _ensure_durable_lease(eff_home, tid, slot_held_p, format_lease_holder(eff_home, tid), ports, project=proj)
            if not ok_h:
                raise CustodyRefusal(
                    "pooled-copy-no-discard",
                    "held-requires-durable-lease",
                    f"REFUSED: pool slot {slot_held_p} could not be durably leased ({err_h}); nothing was removed.",
                )
            plan_obj["lease_id"] = lid_h
            plan_obj["lease_holder"] = lh_h
        sf_h = slot_held_p.parent.parent / "treehouse-state.json"
        if sf_h.is_file():
            with contextlib.suppress(ValueError):
                st_h = parse_treehouse_state_strict(sf_h)
                rows_h = _match_slot_rows(st_h, slot_held_p)
                if rows_h and rows_h[0].lease_holder:
                    plan_obj["lease_holder"] = rows_h[0].lease_holder
        if held_copy_details_list:
            _held_copies_record_write(eff_data, tid, slot_held_p, held_copy_details_list)
        plan_obj["route"] = "held"
        plan_obj["finalize_started"] = False
        _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
        if not req.skip_skipped_copies:
            _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=proj)
        _reap_archive_branches(proj, tid, pr_record=pr_rec_cached, force=req.force, kind=kind)
        with contextlib.suppress(OSError):
            (eff_state / f"{tid}.teardown-return-pending").unlink()
        _clear_custody_close_marker(eff_state, tid)
        _emit_final_landed_event()
        held_notices = tuple(
            _held_copies_notices(
                proj, eff_data, slot_held_p, plan_obj.get("lease_holder"), held_copy_details_list, retained_receipts
            )
        )
        return ReleaseTaskResult(
            "finalize",
            tid,
            "held",
            plan_path,
            None,
            landed_method=plan_obj.get("landed_method"),
            held_copies=tuple(held_copies),
            held_copy_details=tuple(held_copy_details_list),
            retained_copies=tuple(retained_copies),
            retained_receipts=tuple(retained_receipts),
            reaped_pids=tuple(reaped_pids),
            recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
            head_sha=expected_head,
            prior_copies_left=prior_copies_left,
            enclosing_slot=plan_obj.get("enclosing_slot"),
            slot_custody=plan_obj.get("slot_custody"),
            lease_holder=plan_obj.get("lease_holder"),
            held_slot=str(slot_held_p),
            held_notices=held_notices,
        )

    # 3. Acquire project lock now for final reproof + manifest retire + treehouse return
    wait_lock = not req.idle_reap_admission or bool(plan_obj.get("finalize_started"))
    returned_slot_str: str | None = None
    lost_slot = False

    with _project_lock(eff_home, proj, f"teardown finalize {tid}", already_held=req.project_lock_held, wait=wait_lock):
        fresh_fin_meta_p = eff_state / f"{tid}.meta"
        if fresh_fin_meta_p.is_file():
            fresh_fin_meta = _read_meta(fresh_fin_meta_p)
            f_proj = fresh_fin_meta.get("project") or ""
            f_wt = fresh_fin_meta.get("worktree") or ""
            if (f_proj != proj_raw and not (f_proj and proj_raw and same_path(f_proj, proj_raw))) or (
                f_wt != wt_raw and not (f_wt and wt_raw and same_path(f_wt, wt_raw))
            ):
                # fm-guard: task-record-changed-under-lock
                raise CustodyRefusal(
                    "task-record-changed-under-lock",
                    "record-changed",
                    f"REFUSED: task {tid}'s Treehouse project identity changed while teardown acquired its locks; nothing was changed",
                )
        live_route, live_slot, live_lease_id, live_lease_holder, live_other, live_other_home, live_peers = _resolve_teardown_route_detail(
            eff_home, eff_state, tid, fresh_fin_meta if fresh_fin_meta_p.is_file() else meta, ports, deadline=scan_deadline()
        )
        if live_route == "shared":
            if live_slot is not None:
                _unlink_legacy_slot_owner(live_slot, tid, eff_home)
            plan_obj["route"] = "shared"
            plan_obj["finalize_started"] = False
            _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
            returned_res = ReleaseTaskResult(
                "finalize",
                tid,
                "shared",
                plan_path,
                None,
                landed_method=plan_obj.get("landed_method"),
                reaped_pids=tuple(reaped_pids),
                recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
                head_sha=expected_head,
                other_owner=live_other or plan_obj.get("other_owner"),
                other_owner_home=live_other_home or plan_obj.get("other_owner_home"),
                prior_copies_left=prior_copies_left,
            )
            if not req.skip_skipped_copies:
                _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=proj)
            with contextlib.suppress(OSError):
                (eff_state / f"{tid}.teardown-return-pending").unlink()
            _clear_custody_close_marker(eff_state, tid)
            _emit_final_landed_event()
            return returned_res

        if live_route != route and not (route == "held" and live_route in ("exclusive", "enclosed")):
            # fm-guard: teardown-slot-route-reproof
            raise CustodyRefusal(
                "teardown-slot-route-reproof",
                "route-changed",
                f"teardown route changed between prepare ({route}) and lock ({live_route}); refusing disposal",
            )

        if live_route == "peer":
            if not live_peers:
                # fm-guard: teardown-slot-route-reproof
                raise CustodyRefusal(
                    "teardown-slot-route-reproof",
                    "peer-left",
                    f"no other live task works in pool slot {live_slot} any more; re-run teardown for {tid}",
                )
            if wt is not None and wt.is_dir():
                if not req.force and kind != "scout":
                    clean, dirty, derr = _worktree_dirty_entries(wt, allow_claude_untracked=True)
                    if derr or (not clean and not req.drop_file):
                        raise CustodyRefusal("pooled-copy-no-discard", "dirty-peer-copy", f"{wt} became dirty before removal: {derr or dirty[:4]}")
                    if expected_head:
                        peer_head_now = _git(wt, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                        if not peer_head_now or peer_head_now != expected_head:
                            fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=peer_head_now, home=eff_home, state_dir=eff_state)
                            msg_ph = f"REFUSED: {wt} changed to HEAD {peer_head_now or 'unreadable'} after its landing proof; retain the lease and task record and retry for a fresh proof"
                            # fm-guard: teardown-slot-route-reproof
                            raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", msg_ph, raw_verbatim=msg_ph)
            # If the retiring peer holds the enclosing slot's durable Treehouse lease (directly or via prior handoff),
            # record an explicit durable handoff to the surviving peer(s) BEFORE removing wt or retiring tid's record.
            if live_slot is not None and live_lease_holder:
                peer_inv = enumerate_local_homes(eff_home, eff_state, tolerant=False, deadline=scan_deadline())
                if not peer_inv.complete:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal("slot-owner-claim", "incomplete-home-inventory", "; ".join(peer_inv.notes))
                own_p, _, otid_p, _ = parse_lease_holder(
                    live_lease_holder,
                    this_home=eff_home,
                    known_homes=peer_inv.homes,
                    this_state_dir=eff_state,
                    known_state_dirs=peer_inv.state_dirs,
                )
                retiring_owns_lease = (own_p == "this-home" and otid_p == tid) or (live_lease_holder == tid)
                if not retiring_owns_lease:
                    retiring_owns_lease, _, ho_err_p = _find_matching_peer_handoff(
                        peer_inv,
                        slot=live_slot,
                        lease_holder=live_lease_holder,
                        lease_id=live_lease_id,
                        target_home=eff_home,
                        target_task=tid,
                    )
                    if ho_err_p is not None:
                        # fm-guard: slot-owner-claim
                        raise CustodyRefusal("slot-owner-claim", "peer-handoff-unreadable", ho_err_p)
                if retiring_owns_lease:
                    surviving_peers: list[tuple[Path, str]] = []
                    for phdir, potid, pompath, pofields in peer_inv.records:
                        if same_path(phdir, eff_home) and potid == tid:
                            continue
                        powt = canonical_dir(pofields.get("worktree") or "")
                        if powt and is_strict_subpath(powt, live_slot):
                            ppriors = _read_meta_list(pompath, "prior_worktree")
                            if any(same_path(canonical_dir(pp) or pp, live_slot) for pp in ppriors):
                                surviving_peers.append((phdir, potid))
                    if not surviving_peers:
                        # fm-guard: teardown-slot-route-reproof
                        raise CustodyRefusal(
                            "teardown-slot-route-reproof",
                            "peer-left",
                            f"no other live task works in pool slot {live_slot} any more; re-run teardown for {tid}",
                        )
                    _record_peer_lease_handoff(
                        eff_state,
                        slot=live_slot,
                        lease_holder=live_lease_holder,
                        lease_id=live_lease_id,
                        from_home=eff_home,
                        from_task=tid,
                        to_peers=surviving_peers,
                        epoch=ports.clock(),
                    )
            if wt is not None and wt.is_dir():
                entries = preservable_ignored_entries(wt)
                if entries:
                    _preserve_ignored_safe(wt, eff_data / tid / "nested-copy-preserved", entries, hash_len=64, run_dir=req.run_dir, removal_roots=rem_roots_fin, project=proj)
                rem_p = _git(proj, "worktree", "remove", *(["--force", str(wt)] if (req.force or kind == "scout") else [str(wt)]))
                if rem_p.returncode != 0:
                    raise CustodyRefusal("nested-copy-vernant-closeout", "peer-remove-failed", f"could not remove peer copy {wt}: {rem_p.stderr.strip()}")
            if live_slot is not None:
                _unlink_legacy_slot_owner(live_slot, tid, eff_home)
            if not req.skip_skipped_copies:
                _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=proj)
            with contextlib.suppress(OSError):
                (eff_state / f"{tid}.teardown-return-pending").unlink()
            _clear_custody_close_marker(eff_state, tid)
            _emit_final_landed_event()
            return ReleaseTaskResult(
                "finalize",
                tid,
                "peer",
                plan_path,
                None,
                landed_method=plan_obj.get("landed_method"),
                reaped_pids=tuple(reaped_pids),
                head_sha=expected_head,
                prior_copies_left=prior_copies_left,
                enclosing_slot=str(live_slot) if live_slot else plan_obj.get("enclosing_slot"),
                peer_ids=live_peers,
            )

        if live_route == "worktree":
            if wt is not None and wt.is_dir():
                is_git_wt = _is_git_worktree(wt)
                def _wt_post_lock(c: Path) -> None:
                    if req.force or not is_git_wt or kind == "scout":
                        return
                    _git(c, "log", "--oneline", "HEAD", "--not", "--remotes", "--")
                    cl, di, de = _worktree_dirty_entries(c, allow_claude_untracked=True)
                    if de or (not cl and not req.drop_file):
                        fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal("pooled-copy-no-discard", "dirty-under-lock", f"{c} became dirty before return: {de or di[:4]}")
                    if expected_head:
                        ch = _git(c, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                        if ch != expected_head:
                            fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=ch, home=eff_home, state_dir=eff_state)
                            # fm-guard: teardown-slot-route-reproof
                            msg_hm = f"REFUSED: {c} changed to HEAD {ch} after its landing proof; retain the lease and task record and retry for a fresh proof"
                            raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", msg_hm, raw_verbatim=msg_hm)

                if is_git_wt:
                    _wt_post_lock(wt)
                    if not req.force:
                        _retire_manifest_for_release(proj, wt, tid, branch, meta, plan_obj, eff_home, eff_state, ports)
                    wt_proved_heads = [h for h in (expected_head,) if h]
                    if req.force or kind == "scout":
                        wh_now = _git(wt, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                        if wh_now:
                            wt_proved_heads.append(wh_now)
                    _detach_and_delete_task_branch(
                        proj,
                        wt,
                        branch,
                        proved_heads=wt_proved_heads,
                        pr_record=pr_rec_cached,
                        bundle_tips=tuple(plan_obj.get("bundle_tips") or ()),
                    )
                    if req.force or kind == "scout":
                        _git(wt, "clean", "-ffdq")
                def _wt_return_proofs(c: Path) -> None:
                    _wt_post_lock(c)
                    _prove_return_holders(c)

                res_wt = _execute_treehouse_return_with_lock_retry(
                    wt,
                    cwd=proj,
                    label="worktree",
                    task_id=tid,
                    if_lease_holder=None,
                    if_lease_id=None,
                    force=True,
                    check_custody=True,
                    lock_exit_code=1,
                    post_lock_check=_wt_return_proofs,
                    ports=ports,
                )
                if res_wt.returncode != 0:
                    # fm-guard: copy-gone-before-slot-return
                    raise CustodyRefusal(
                        "copy-gone-before-slot-return",
                        "treehouse-return-failed",
                        f"REFUSED: treehouse return failed for {wt}: {(res_wt.stderr or res_wt.stdout).strip()}",
                        raw_verbatim=f"REFUSED: treehouse return failed for {wt}: {(res_wt.stderr or res_wt.stdout).strip()}",
                        exit_code=1,
                    )
        else:
            slot_target = Path(return_slot_raw) if return_slot_raw else wt
            if return_slot_raw and (slot_target is None or not slot_target.is_dir()):
                sf_gone = Path(return_slot_raw).parent.parent / "treehouse-state.json"
                if sf_gone.is_file():
                    with contextlib.suppress(ValueError):
                        st_gone = parse_treehouse_state_strict(sf_gone)
                        still = [r for r in _match_slot_rows(st_gone, Path(return_slot_raw)) if r.leased]
                        if still:
                            res_g = ports.treehouse.return_slot(
                                Path(return_slot_raw),
                                if_lease_holder=live_lease_holder or plan_obj.get("lease_holder"),
                                if_lease_id=live_lease_id or plan_obj.get("lease_id"),
                                cwd=proj,
                            )
                            if res_g.returncode != 0:
                                # fm-guard: copy-gone-before-slot-return
                                raise CustodyRefusal(
                                    "copy-gone-before-slot-return",
                                    "slot-dir-missing",
                                    f"pool slot {return_slot_raw} is missing on disk and treehouse return failed",
                                    exit_code=1,
                                )
                            returned_slot_str = return_slot_raw
                        else:
                            # fm-guard: copy-gone-before-slot-return
                            raise CustodyRefusal(
                                "copy-gone-before-slot-return",
                                "slot-gone-unreturned",
                                f"pool slot {return_slot_raw} disappeared before slot return",
                                exit_code=1,
                            )
            elif return_slot_raw and slot_target is not None and slot_target.is_dir():
                if not held_copies and plan_obj.get("slot_custody") != "project" and not _slot_is_durably_leased(slot_target):
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "lost-durable-lease",
                        f"REFUSED: reserved pool slot {slot_target} lost its durable lease; retaining the task record and contents",
                        raw_verbatim=f"REFUSED: reserved pool slot {slot_target} lost its durable lease; retaining the task record and contents",
                    )
                target_for_clean = wt if (route == "enclosed" and wt is not None and wt.is_dir()) else slot_target
                nested_now = _find_registered_nested_copies(slot_target)
                if kind != "scout" and not req.force:
                    if wt is not None and wt.is_dir() and _is_git_worktree(wt):
                        _git(wt, "log", "--oneline", "HEAD", "--not", "--remotes", "--")
                    clean, dirty, derr = _worktree_dirty_entries(target_for_clean, exempt_abs_paths=nested_now, allow_claude_untracked=True)
                    if derr or (not clean and not req.drop_file):
                        fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal("pooled-copy-no-discard", "dirty-under-lock", f"{target_for_clean} became dirty before slot return: {derr or dirty[:4]}")
                if expected_head and wt is not None and wt.is_dir() and kind != "scout":
                    cur_head = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                    if cur_head != expected_head and not req.force:
                        fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=cur_head, home=eff_home, state_dir=eff_state)
                        # fm-guard: teardown-slot-route-reproof
                        msg_hm = f"REFUSED: {wt} changed to HEAD {cur_head} after its landing proof; retain the lease and task record and retry for a fresh proof"
                        raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", msg_hm, raw_verbatim=msg_hm)

                if held_copies:
                    ok_h, lid_h2, lh_h2, err_h = _ensure_durable_lease(eff_home, tid, slot_target, format_lease_holder(eff_home, tid), ports, project=proj)
                    if not ok_h:
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "held-requires-durable-lease",
                            f"REFUSED: pool slot {slot_target} could not be durably leased ({err_h}); nothing was removed.",
                        )
                    plan_obj["lease_id"] = lid_h2
                    plan_obj["lease_holder"] = lh_h2
                    _held_copies_record_write(eff_data, tid, slot_target, held_copy_details_list)
                    plan_obj["route"] = "held"
                    plan_obj["finalize_started"] = False
                    _atomic_write_text(plan_path, json.dumps(plan_obj, indent=2) + "\n", mode=0o600)
                    _clear_custody_close_marker(eff_state, tid)
                    held_notices_s3 = tuple(
                        _held_copies_notices(proj, eff_data, slot_target, lh_h2, held_copy_details_list, ())
                    )
                    return ReleaseTaskResult(
                        "finalize",
                        tid,
                        "held",
                        plan_path,
                        None,
                        landed_method=plan_obj.get("landed_method"),
                        held_copies=tuple(held_copies),
                        held_copy_details=tuple(held_copy_details_list),
                        reaped_pids=tuple(reaped_pids),
                        head_sha=expected_head,
                        prior_copies_left=prior_copies_left,
                        enclosing_slot=plan_obj.get("enclosing_slot"),
                        slot_custody=plan_obj.get("slot_custody"),
                        lease_holder=lh_h2,
                        held_slot=str(slot_target),
                        held_notices=held_notices_s3,
                    )

                # Verify no unexpected registered nested copy appeared while unlocked
                if nested_now:
                    # fm-guard: slot-registered-copies-proven
                    raise CustodyRefusal(
                        "slot-registered-copies-proven",
                        "nested-copy-remained",
                        f"pool slot {slot_target} still holds registered nested copy {nested_now[0]} before slot return",
                    )

                # Retire Vernant manifest if governed and not --force (no forge network call under lock!)
                if not req.force:
                    _retire_manifest_for_release(proj, slot_target, tid, branch, meta, plan_obj, eff_home, eff_state, ports)

                pre_slot_br = _git(slot_target, "rev-parse", "--abbrev-ref", "HEAD").stdout.strip()
                pre_slot_head = _git(slot_target, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                slot_p = Path(return_slot_raw)
                dropping_fin = bool(req.force and req.drop_file is not None)
                if (dropping_fin or kind == "scout") and route != "enclosed":
                    _git(slot_p, "clean", "-ffdq")

                own_heads_fin = plan_obj.get("own_copy_heads") if isinstance(plan_obj.get("own_copy_heads"), dict) else {}
                enc_expected_head = (
                    str(
                        plan_obj.get("enclosing_slot_head")
                        or own_heads_fin.get(str(canonical_dir(slot_p) or slot_p), "")
                        or ""
                    )
                    if route == "enclosed"
                    else ""
                )

                def _slot_post_lock(c: Path) -> None:
                    if route == "enclosed":
                        nn = _find_registered_nested_copies(c)
                        cl_s, di_s, de_s = _worktree_dirty_entries(c, exempt_abs_paths=nn, allow_claude_untracked=True)
                        cur_enc_h = _git(c, "rev-parse", "--verify", "--quiet", "HEAD^{commit}").stdout.strip()
                        if de_s or not cl_s or not enc_expected_head or not cur_enc_h or cur_enc_h != enc_expected_head:
                            fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree" if (de_s or not cl_s) else "landed-work", task=tid, head=cur_enc_h, home=eff_home, state_dir=eff_state)
                            detail = de_s or (di_s[:4] if not cl_s else f"HEAD moved to {cur_enc_h or 'unreadable'} (expected {enc_expected_head or 'unproved'})")
                            msg_enc = f"REFUSED: returning pool slot {c} would sweep away task {tid}'s claimed pool slot {c}, which has uncommitted or untracked-unignored changes ({detail}); retain the lease and task record."
                            # fm-guard: pooled-copy-no-discard
                            raise CustodyRefusal("pooled-copy-no-discard", "dirty-under-lock", msg_enc, raw_verbatim=msg_enc)
                    if req.force or kind == "scout":
                        return
                    nn = _find_registered_nested_copies(c)
                    tc = wt if (route == "enclosed" and wt is not None and wt.is_dir()) else c
                    _git(tc, "log", "--oneline", "HEAD", "--not", "--remotes", "--")
                    cl, di, de = _worktree_dirty_entries(tc, exempt_abs_paths=nn, allow_claude_untracked=True)
                    if de or (not cl and not req.drop_file):
                        fm_guard_event("teardown-unlanded", "deny", rule="dirty-worktree", task=tid, home=eff_home, state_dir=eff_state)
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal("pooled-copy-no-discard", "dirty-under-lock", f"{tc} became dirty before slot return: {de or di[:4]}")
                    if expected_head and wt is not None and wt.is_dir():
                        ch = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
                        if ch != expected_head:
                            fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=tid, head=ch, home=eff_home, state_dir=eff_state)
                            # fm-guard: teardown-slot-route-reproof
                            msg_hm = f"REFUSED: {wt} changed to HEAD {ch} after its landing proof; retain the lease and task record and retry for a fresh proof"
                            raise CustodyRefusal("teardown-slot-route-reproof", "head-moved", msg_hm, raw_verbatim=msg_hm)

                # Detach slot HEAD and strip untracked hook artifacts BEFORE treehouse return (while we still hold the lease)
                # so post-return branch deletion never inspects or mutates a returned slot.
                _slot_post_lock(slot_p)
                _strip_worktree_hook_artifacts(slot_target)
                detached_for_return = False
                if pre_slot_br and pre_slot_br != "HEAD":
                    det_r = _git(slot_target, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach")
                    detached_for_return = det_r.returncode == 0

                def _slot_return_proofs(c: Path) -> None:
                    _slot_post_lock(c)
                    _prove_return_holders(c)

                res = _execute_treehouse_return_with_lock_retry(
                    slot_p,
                    cwd=proj,
                    label="worktree",
                    task_id=tid,
                    if_lease_holder=live_lease_holder or plan_obj.get("lease_holder"),
                    if_lease_id=live_lease_id or plan_obj.get("lease_id"),
                    force=True,
                    check_custody=True,
                    lock_exit_code=1,
                    post_lock_check=_slot_return_proofs,
                    ports=ports,
                )
                if res.returncode != 0:
                    if detached_for_return and slot_target.is_dir():
                        _git(slot_target, "-c", "core.hooksPath=/dev/null", "symbolic-ref", "HEAD", f"refs/heads/{pre_slot_br}")
                    # fm-guard: copy-gone-before-slot-return
                    raise CustodyRefusal(
                        "copy-gone-before-slot-return",
                        "treehouse-return-failed",
                        f"REFUSED: treehouse return failed for {slot_p}: {(res.stderr or res.stdout).strip()}",
                        raw_verbatim=f"REFUSED: treehouse return failed for {slot_p}: {(res.stderr or res.stdout).strip()}",
                        exit_code=1,
                    )

                slot_proved_heads: list[str] = []
                for cand_h in (expected_head, enc_expected_head, *(str(v) for v in own_heads_fin.values() if v)):
                    if cand_h and cand_h not in slot_proved_heads:
                        slot_proved_heads.append(cand_h)
                if (req.force or kind == "scout") and route != "enclosed" and pre_slot_head and pre_slot_head not in slot_proved_heads:
                    slot_proved_heads.append(pre_slot_head)
                _detach_and_delete_task_branch(
                    proj,
                    slot_target,
                    branch,
                    extra_branches=(pre_slot_br,),
                    detach_target=False,
                    strip_hooks=False,
                    proved_heads=slot_proved_heads,
                    pr_record=pr_rec_cached,
                    bundle_tips=tuple(plan_obj.get("bundle_tips") or ()),
                )

                slot_label = slot_p.parent.name
                if not _is_git_worktree(slot_p):
                    lost_slot = True
                    print(
                        f"warning: treehouse return left pool slot {slot_label} ({slot_p}) dirty or unverified; the pool lost this slot. Remaining paths:\n"
                        f"  cannot verify: the copy is missing or not a readable git worktree after return",
                        file=sys.stderr,
                    )
                else:
                    st_post = _git(slot_p, "status", "--porcelain", "--untracked-files=all")
                    if st_post.returncode != 0 or st_post.stdout.strip():
                        lost_slot = True
                        residue = st_post.stdout.strip() if st_post.returncode == 0 else "cannot verify: the copy is missing or not a readable git worktree after return"
                        indented = "\n".join(f"  {ln}" for ln in residue.splitlines())
                        print(
                            f"warning: treehouse return left pool slot {slot_label} ({slot_p}) dirty or unverified; the pool lost this slot. Remaining paths:\n"
                            f"{indented}",
                            file=sys.stderr,
                        )
                _unlink_legacy_slot_owner(slot_p, tid, eff_home)
                _prune_peer_lease_handoff(
                    enumerate_local_homes(eff_home, eff_state, tolerant=True),
                    slot=slot_p,
                    lease_holder=live_lease_holder or plan_obj.get("lease_holder"),
                    lease_id=live_lease_id or plan_obj.get("lease_id"),
                )
                returned_slot_str = str(slot_p)

        _reap_archive_branches(proj, tid, pr_record=pr_rec_cached, force=req.force, kind=kind)

    if not req.skip_skipped_copies:
        _cleanup_skipped_copies(eff_home, eff_data, tid, ports, project=proj)

    # Remove legacy .teardown-return-pending and Firstmate custody-close marker now that slot is returned
    with contextlib.suppress(OSError):
        (eff_state / f"{tid}.teardown-return-pending").unlink()
    _clear_custody_close_marker(eff_state, tid)

    _emit_final_landed_event()

    return ReleaseTaskResult(
        stage="finalize",
        task_id=tid,
        route=route,
        plan_file=plan_path,
        returned_slot=returned_slot_str,
        lost_slot=lost_slot,
        landed_method=plan_obj.get("landed_method"),
        reaped_pids=tuple(reaped_pids),
        bundle_stored=plan_obj.get("bundle_stored"),
        bundle_source=plan_obj.get("bundle_source"),
        bundle_sha256=plan_obj.get("bundle_sha256"),
        bundle_tips=tuple(plan_obj.get("bundle_tips") or ()),
        recorded_pr_only=bool(plan_obj.get("recorded_pr_only")),
        head_sha=expected_head,
        prior_copies_left=prior_copies_left,
        enclosing_slot=plan_obj.get("enclosing_slot"),
        peer_ids=tuple(plan_obj.get("peer_ids") or ()),
    )


def _resolve_primary_worktree(
    copy: Path,
    *,
    eff_home: Path | None = None,
    eff_state: Path | None = None,
) -> Path | None:
    """Resolve the primary (main) non-bare project checkout for linked worktree `copy`, supporting --separate-git-dir."""
    cdir = _git(copy, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if cdir.returncode != 0 or not cdir.stdout.strip():
        return None
    common = canonical_dir(cdir.stdout.strip()) or Path(normalize_nonexistent_path(cdir.stdout.strip()))

    def _valid_primary(cand: Path | None) -> Path | None:
        if cand is None or not cand.is_dir() or same_path(cand, copy):
            return None
        top = _git(cand, "rev-parse", "--show-toplevel")
        if top.returncode != 0 or not top.stdout.strip():
            return None
        top_c = canonical_dir(top.stdout.strip())
        if top_c is None or not same_path(top_c, cand):
            return None
        mc = _git(top_c, "rev-parse", "--path-format=absolute", "--git-common-dir")
        if mc.returncode != 0 or not mc.stdout.strip():
            return None
        mc_canon = canonical_dir(mc.stdout.strip()) or Path(normalize_nonexistent_path(mc.stdout.strip()))
        return top_c if same_path(mc_canon, common) else None

    if common.name == ".git":
        hit = _valid_primary(canonical_dir(common.parent))
        if hit is not None:
            return hit

    cw = _git(copy, "config", "--get", "core.worktree")
    if cw.returncode == 0 and cw.stdout.strip():
        raw_cw = cw.stdout.strip()
        cw_path = Path(raw_cw) if os.path.isabs(raw_cw) else (common / raw_cw)
        hit = _valid_primary(canonical_dir(cw_path))
        if hit is not None:
            return hit

    wl = _git(copy, "worktree", "list", "--porcelain", "-z")
    if wl.returncode == 0 and wl.stdout:
        first_wt: str | None = None
        first_bare = False
        for tok in wl.stdout.split("\0"):
            if tok == "":
                if first_wt is not None:
                    break
                continue
            if tok.startswith("worktree "):
                if first_wt is None:
                    first_wt = tok[len("worktree ") :]
                else:
                    break
            elif tok == "bare" and first_wt is not None:
                first_bare = True
        if first_wt and not first_bare:
            hit = _valid_primary(canonical_dir(first_wt))
            if hit is not None:
                return hit

    # For origin-less --separate-git-dir repos without core.worktree, check registered project checkouts in this home.
    if eff_home is not None:
        search_cands: list[Path] = []
        proj_dir = eff_home / "projects"
        if proj_dir.is_dir():
            with contextlib.suppress(OSError):
                for child in sorted(proj_dir.iterdir()):
                    if child.is_dir():
                        search_cands.append(child)
        proj_reg = eff_home / "data" / "projects.md"
        if proj_reg.is_file() and not proj_reg.is_symlink():
            with contextlib.suppress(OSError):
                for ln in proj_reg.read_text(encoding="utf-8", errors="replace").splitlines():
                    for tok in re.findall(r"/[^\s|)`'\"]+", ln):
                        p_tok = Path(tok)
                        if p_tok.is_dir():
                            search_cands.append(p_tok)
        if eff_state is not None and eff_state.is_dir():
            with contextlib.suppress(OSError):
                for mp in sorted(eff_state.glob("*.meta")):
                    if mp.is_file() and not mp.is_symlink():
                        pr_m = _read_meta(mp).get("project")
                        if pr_m and Path(pr_m).is_dir():
                            search_cands.append(Path(pr_m))
        for cand in search_cands:
            hit = _valid_primary(canonical_dir(cand))
            if hit is not None:
                return hit
    return None


def _resolve_slot_lock_project(
    slot_real: Path,
    *,
    eff_home: Path | None = None,
    eff_state: Path | None = None,
) -> Path:
    """Resolve the exact project path whose `project_lock_path` matches allocation (`fm-spawn.sh`) for `slot_real`."""
    origin_res = _git(slot_real, "remote", "get-url", "origin")
    origin = origin_res.stdout.strip() if origin_res.returncode == 0 else ""
    if origin and (origin.startswith("/") or "://" in origin or ":" in origin):
        return slot_real
    primary = _resolve_primary_worktree(slot_real, eff_home=eff_home, eff_state=eff_state)
    if primary is not None:
        return primary
    # fm-guard: treehouse-slot-lock-serialization
    raise CustodyRefusal(
        "treehouse-slot-lock-serialization",
        "orphan-lock-project-unresolvable",
        f"cannot resolve primary project checkout lock identity for pool slot {slot_real}",
        remedy="Ensure the primary project checkout is present and readable before returning an orphan slot.",
    )


def _treehouse_return_base_branch(copy: Path) -> str | None:
    """Resolve the branch `treehouse return` resets to; None on unreadable config or missing target."""
    main = _resolve_primary_worktree(copy) or copy
    repo_conf = main / "treehouse.toml"
    conf = repo_conf if os.path.lexists(repo_conf) else (Path.home() / ".config" / "treehouse" / "config.toml")
    if os.path.lexists(conf):
        try:
            with open(conf, "rb") as fh:
                doc = tomllib.load(fh)
        except (OSError, tomllib.TOMLDecodeError):
            return None
        val = doc.get("base_branch", "")
        if not isinstance(val, str):
            return None
        if val:
            return val
    rem = _git(main, "remote")
    if rem.returncode == 0 and "origin" in rem.stdout.splitlines():
        sym = _git(main, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD")
        if sym.returncode == 0:
            s = sym.stdout.strip()
            if s.startswith("refs/remotes/origin/") and len(s) > len("refs/remotes/origin/"):
                return s[len("refs/remotes/origin/") :]
    cur = _git(main, "symbolic-ref", "--quiet", "HEAD")
    if cur.returncode == 0:
        s = cur.stdout.strip()
        if s.startswith("refs/heads/") and len(s) > len("refs/heads/"):
            return s[len("refs/heads/") :]
    init_b = _git(main, "config", "init.defaultBranch")
    if init_b.returncode == 0 and init_b.stdout.strip():
        return init_b.stdout.strip()
    return None


def _cleanup_skipped_copies(
    home: Path,
    data_dir: Path,
    task_id: str,
    ports: CustodyPorts,
    *,
    project: Path | None = None,
) -> None:
    tsv = data_dir / task_id / "skipped-copies.tsv"
    if not tsv.is_file() or tsv.is_symlink():
        return
    own_holder = format_lease_holder(home, task_id)
    own_sm_holder = format_lease_holder(home, task_id, kind="secondmate")
    own_skipped_new = format_lease_holder(home, task_id, skipped=True)
    own_skipped_legacy = f"firstmate-skipped:{task_id}"

    status_kind = "unavailable"
    status_rows: list[dict[str, Any]] = []
    if project is not None and project.is_dir():
        status_kind, status_rows = ports.treehouse.pool_status_rows(project)
        if status_kind == "invalid":
            print(
                f"warning: pool listing for {project} has an unreadable row; every skipped copy in {tsv} stays leased",
                file=sys.stderr,
            )
            return
        if status_kind == "ok":
            for r in status_rows:
                p_val = r.get("path")
                lh_val = r.get("lease_holder")
                pr_val = r.get("processes")
                if (
                    not isinstance(p_val, str)
                    or not p_val.startswith("/")
                    or "\x00" in p_val
                    or not isinstance(lh_val, str)
                    or not isinstance(pr_val, list)
                ):
                    print(
                        f"warning: pool listing for {project} has an unreadable row; every skipped copy in {tsv} stays leased",
                        file=sys.stderr,
                    )
                    return

    remaining: list[str] = []
    changed = False
    for ln in tsv.read_text(encoding="utf-8", errors="replace").splitlines():
        if "\t" not in ln:
            continue
        cols = ln.split("\t")
        if len(cols) >= 4:
            p_str, reason, holder = cols[0], cols[1], cols[2]
            pane = cols[4] if len(cols) >= 5 else ""
        else:
            p_str, reason, holder = cols[0], "", cols[1]
            pane = ""
        ours = holder in (own_skipped_legacy, own_skipped_new, own_holder, own_sm_holder)
        pane_note = (
            f" (acquisition pane {pane} of the spawn stood in it; teardown does not check that window, so it may still be live)"
            if pane
            else ""
        )
        if not ours:
            print(
                f"notice: the record row for {p_str} names holder '{holder}', not this task's {own_skipped_legacy}; that lease is not this task's, so nothing is returned and the row is left as it is{pane_note}",
                file=sys.stderr,
            )
            remaining.append(ln + "\n")
            continue

        proj_ref = project or Path(p_str)
        import shlex

        def _warn_keep(why_msg: str, target_arg: str) -> None:
            print(f"warning: leaving {p_str} leased to {holder}: {why_msg} (skipped for: {reason})", file=sys.stderr)
            print(
                f"  release it by hand once it is landed or unwanted: (cd {shlex.quote(str(proj_ref))} && treehouse return {shlex.quote(target_arg)} --if-lease-holder {shlex.quote(holder)} </dev/null)",
                file=sys.stderr,
            )

        sp = canonical_dir(p_str)
        if sp is None:
            if not os.path.lexists(p_str):
                if status_kind == "ok" and not any(
                    isinstance(r.get("path"), str) and same_path(r["path"], Path(normalize_nonexistent_path(p_str))) for r in status_rows
                ):
                    changed = True
                    continue
                _warn_keep("path is missing but pool status does not prove its lease gone", p_str)
                remaining.append(ln + "\n")
                continue
            _warn_keep("path cannot be canonicalized", p_str)
            remaining.append(ln + "\n")
            continue
        if status_kind != "ok":
            print(
                f"warning: treehouse status cannot be read from {project}, so {p_str} stays leased; release one with: (cd {shlex.quote(str(proj_ref))} && treehouse return {shlex.quote(str(sp))} --if-lease-holder {shlex.quote(holder)} </dev/null) once it is landed or unwanted",
                file=sys.stderr,
            )
            remaining.append(ln + "\n")
            continue

        matched = [r for r in status_rows if isinstance(r.get("path"), str) and same_path(r["path"], sp)]
        if not matched:
            changed = True
            continue  # Slot no longer leased in pool; drop row
        if len(matched) > 1:
            _warn_keep("pool lists it more than once", str(sp))
            remaining.append(ln + "\n")
            continue
        cur_lh = matched[0].get("lease_holder") or ""
        if cur_lh != holder:
            print(
                f"notice: skipped copy {p_str} is now leased to '{cur_lh or 'nobody'}', not {holder}; it is not this task's to release, and its record is dropped",
                file=sys.stderr,
            )
            changed = True
            continue  # Taken by another holder; drop row
        procs_list = matched[0].get("processes", ())
        if len(procs_list) > 0:
            _warn_keep(f"{len(procs_list)} process(es) are running inside it{pane_note}", str(sp))
            remaining.append(ln + "\n")
            continue

        clean, dirty, err = _worktree_dirty_entries(sp, allow_claude_untracked=False, check_index_flags=True)
        if err is not None or not clean:
            if dirty and any(d.startswith("index-flag:") for d in dirty):
                _warn_keep("a tracked edit is hidden by an index flag, or the flags cannot be read", str(sp))
            else:
                _warn_keep("it is not clean, or its status cannot be read", str(sp))
            remaining.append(ln + "\n")
            continue
        proj_ref = project or sp
        reset_br = _treehouse_return_base_branch(sp)
        if not reset_br:
            _warn_keep("the branch a return resets it to cannot be read, so its ignored files cannot be compared with it", str(sp))
            remaining.append(ln + "\n")
            continue
        col_ok = True
        seen_ref = False
        for ref_name in (f"refs/heads/{reset_br}", f"refs/remotes/origin/{reset_br}"):
            sha_r = _git(sp, "rev-parse", "--verify", "--quiet", f"{ref_name}^{{commit}}")
            if sha_r.returncode == 0 and sha_r.stdout.strip():
                seen_ref = True
                has_col, _, col_err = _has_ignored_tree_collision(sp, sha_r.stdout.strip())
                if has_col or col_err is not None:
                    col_ok = False
                    break
        if not seen_ref or not col_ok:
            _warn_keep("ignored files sit where the branch a return resets it to tracks a path, or they cannot be compared with it", str(sp))
            remaining.append(ln + "\n")
            continue
        lv = prove_landed(proj_ref, sp, ports=ports, fetch=True, allow_verified_bundle=False)
        if not lv.landed:
            if lv.unasked_reason:
                _warn_keep(f"{lv.unasked_reason}; retry teardown to release it", str(sp))
            else:
                _warn_keep("its HEAD is not proved landed", str(sp))
            remaining.append(ln + "\n")
            continue
        res = ports.treehouse.return_slot(sp, if_lease_holder=holder)
        if res.returncode == 0:
            print(f"teardown: released the lease on skipped copy {sp} (clean and landed)", file=sys.stderr)
            changed = True
            continue
        _warn_keep("treehouse return refused to release its lease", str(sp))
        remaining.append(ln + "\n")
    if changed:
        if remaining:
            _atomic_write_text(tsv, "".join(remaining))
        else:
            with contextlib.suppress(OSError):
                tsv.unlink()


def _reap_archive_branches(
    project: Path,
    task_id: str,
    *,
    pr_record: PrRecord | None = None,
    force: bool = False,
    kind: str = "ship",
) -> None:
    if kind != "ship":
        return
    hex8 = r"[0-9a-f]{8}"
    refs_out = _git(
        project,
        "for-each-ref",
        "--format=%(refname) %(objectname) %(symref)",
        f"refs/heads/archive/{task_id}-submitted-*",
        f"refs/heads/archive/{task_id}-pipeline-*",
    )
    if refs_out.returncode != 0:
        print(f"warning: could not enumerate task {task_id}'s archive branches; keeping them", file=sys.stderr)
        return
    cand_refs: list[tuple[str, str, str]] = []
    for ln in refs_out.stdout.splitlines():
        parts = ln.split()
        if len(parts) < 2:
            continue
        rname, sha = parts[0], parts[1]
        sym = parts[2] if len(parts) >= 3 else ""
        if re.fullmatch(rf"refs/heads/archive/{re.escape(task_id)}-(submitted|pipeline)-{hex8}", rname):
            cand_refs.append((rname, sha, sym))
    if not cand_refs:
        return

    reason: str | None = None
    target_head: str | None = None
    if force:
        reason = "forced discard is not landing proof"
    elif pr_record is not None and pr_record.merged and pr_record.head_sha and pr_record.merge_commit_sha:
        pr_h = pr_record.head_sha
        pr_m = pr_record.merge_commit_sha
        par_r = _git(project, "rev-parse", "--verify", f"{pr_m}^")
        if par_r.returncode == 0 and par_r.stdout.strip():
            par = par_r.stdout.strip()
            mb_r = _git(project, "merge-base", pr_h, par)
            if mb_r.returncode == 0 and mb_r.stdout.strip():
                mb = mb_r.stdout.strip()
                p1 = _git(project, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", mb, pr_h)
                p2 = _git(project, "diff", "--no-ext-diff", "--no-renames", "--name-only", "-z", par, pr_m)
                if p1.returncode == 0 and p2.returncode == 0:
                    paths = list(dict.fromkeys([x for x in p1.stdout.split("\0") if x] + [x for x in p2.stdout.split("\0") if x]))
                    if paths:
                        dq = _git(
                            project,
                            "--literal-pathspecs",
                            "diff",
                            "--no-ext-diff",
                            "--no-textconv",
                            "--quiet",
                            pr_h,
                            pr_m,
                            "--",
                            *paths,
                        )
                        if dq.returncode == 0:
                            target_head = pr_h
    if reason is None and target_head is None:
        reason = "merged PR head and matching merge content could not be proven"

    checked_lines: set[str] = set()
    checked_out = _git(project, "worktree", "list", "--porcelain")
    if checked_out.returncode != 0:
        reason = reason or "checked-out branch inventory could not be read"
    else:
        checked_lines = set(checked_out.stdout.splitlines())

    cdir_r = _git(project, "rev-parse", "--path-format=absolute", "--git-common-dir")
    common: Path | None = None
    if cdir_r.returncode != 0 or not cdir_r.stdout.strip():
        reason = reason or "shared Git directory could not be located"
    else:
        common = Path(cdir_r.stdout.strip())

    for rname, sha, sym in cand_refs:
        branch_short = rname[len("refs/heads/") :] if rname.startswith("refs/heads/") else rname
        if reason is not None:
            print(f"notice: keeping {branch_short} ({reason})", file=sys.stderr)
            continue
        if sym or (common is not None and (common / rname).is_symlink()):
            print(f"notice: keeping {branch_short} (archive is a link to another ref)", file=sys.stderr)
            continue
        if f"branch {rname}" in checked_lines:
            print(f"notice: keeping {branch_short} (checked out in a local copy)", file=sys.stderr)
            continue
        assert target_head is not None
        if _git(project, "merge-base", "--is-ancestor", sha, target_head).returncode != 0:
            merges = _git(project, "rev-list", "--merges", sha, "--not", target_head, "--")
            ch = _git(project, "cherry", target_head, sha)
            if merges.returncode != 0 or merges.stdout.strip() or ch.returncode != 0:
                print(
                    f"notice: keeping {branch_short} (archive history is not proven carried by the merged PR head)",
                    file=sys.stderr,
                )
                continue
            if any(line.startswith("+") for line in ch.stdout.splitlines()):
                print(
                    f"notice: keeping {branch_short} (archive patches are not all carried by the merged PR head)",
                    file=sys.stderr,
                )
                continue
        del_r = _git(project, "update-ref", "--no-deref", "-d", rname, sha)
        if del_r.returncode == 0:
            print(f"teardown: reaped {branch_short} (carried by the merged PR lineage)", file=sys.stderr)
        else:
            print(
                f"notice: keeping {branch_short} (archive deletion could not be completed at its proven head)",
                file=sys.stderr,
            )


# ---------------------------------------------------------------------------
# Entry Point 6: sweep_nested & Entry Point 7: return_orphan_slot
# ---------------------------------------------------------------------------


def sweep_nested(req: SweepNestedRequest, ports: CustodyPorts) -> SweepNestedResult:
    """Clean up unowned, clean, landed `.claude/worktrees/<name>` copies without touching pool slots."""
    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    inv = enumerate_local_homes(eff_home, eff_state, tolerant=False)
    if req.mode == "apply" and not inv.complete:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal("slot-owner-claim", "incomplete-home-inventory", "; ".join(inv.notes))
    items: list[SweepNestedItem] = []
    removed = retained = skipped = errors = 0

    clones: list[Path] = []
    proj_root = req.projects_dir or (eff_home / "projects")
    if proj_root.is_dir():
        for p in sorted(proj_root.iterdir()):
            if p.is_dir() and (p / ".git").exists():
                clones.append(p)
    for pool_dir in _discover_pool_dirs(ClassifyPoolRequest(eff_home, req.pool_roots, eff_state, eff_data, eff_config), eff_home=eff_home, eff_state=eff_state):
        sf = pool_dir / "treehouse-state.json"
        with contextlib.suppress(ValueError):
            st = parse_treehouse_state_strict(sf)
            for r in st.rows:
                if r.real_path and (r.real_path / ".claude" / "worktrees").is_dir():
                    clones.append(r.real_path)

    drivers_run = 0
    retained_data_dirs = [eff_data, *(h / "data" for h in inv.homes)]
    for clone in clones:
        wt_dir = clone / ".claude" / "worktrees"
        if not wt_dir.is_dir():
            continue
        for copy in sorted(wt_dir.iterdir()):
            if not copy.is_dir():
                continue
            rcopy = canonical_dir(copy) or copy
            # Skip any copy overlapping a recorded task in any home
            owned = False
            for hdir, tid, mpath, _ in inv.records:
                for fk in ("worktree", "home", "prior_worktree"):
                    if any(paths_overlap(val, rcopy) for val in _read_meta_list(mpath, fk)):
                        owned = True
                        items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", f"owned by {hdir}:{tid}"))
                        skipped += 1
                        break
                if owned:
                    break
            if owned:
                continue

            clean, dirty, derr = _worktree_dirty_entries(rcopy, allow_claude_untracked=True)
            if derr or not clean:
                items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", derr or f"dirty: {', '.join(dirty[:3])}"))
                skipped += 1
                continue

            if any(os.path.lexists(_retained_receipt_path(d, rcopy)) for d in retained_data_dirs):
                items.append(SweepNestedItem(str(rcopy), str(clone), "retained", "a copy-sweep retained record holds it"))
                retained += 1
                continue
            try:
                inner = _find_registered_nested_copies(rcopy)
            except CustodyUnaskedError as exc:
                items.append(SweepNestedItem(str(rcopy), str(clone), "error", f"registered copies unreadable: {exc}"))
                errors += 1
                continue
            if inner:
                items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", f"registered copy {inner[0]} remains inside it"))
                skipped += 1
                continue

            lv = prove_landed(clone, rcopy, ports=ports, fetch=(req.mode == "apply"), allow_verified_bundle=False)
            if not lv.landed:
                items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", f"unlanded: {lv.detail}"))
                skipped += 1
                continue

            entries = preservable_ignored_entries(rcopy, mode="releasable")
            lock_kind, pid, _ = _read_vernant_creation_lock(rcopy)
            if lock_kind == "vernant" and pid and _pid_alive(pid):
                items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", f"live Vernant launcher {pid}"))
                skipped += 1
                continue
            if lock_kind == "other" or lock_kind == "unreadable":
                items.append(SweepNestedItem(str(rcopy), str(clone), "error", f"non-Vernant or unreadable lock ({lock_kind})"))
                errors += 1
                continue

            if req.mode in ("report", "check"):
                items.append(SweepNestedItem(str(rcopy), str(clone), "eligible", f"landed via {lv.method}"))
                continue

            # Apply mode
            preserved_dir: str | None = None
            if entries:
                dest = _preserve_ignored_safe(rcopy, eff_data / "copy-sweep" / "preserved", entries, hash_len=16)
                preserved_dir = str(dest)

            # Record release intention BEFORE disposal (`copy-release-recorded-first`)
            receipt_dir = eff_data / "copy-sweep" / "releases"
            receipt_dir.mkdir(parents=True, exist_ok=True)
            receipt_file = receipt_dir / f"{hashlib.sha256(str(rcopy).encode('utf-8')).hexdigest()[:16]}.json"
            _atomic_write_text(
                receipt_file,
                json.dumps({"copy": str(rcopy), "clone": str(clone), "head": lv.head_sha, "preserved": preserved_dir, "ts": ports.clock()}) + "\n",
            )
            if not receipt_file.is_file():
                # fm-guard: copy-release-recorded-first
                raise CustodyRefusal("copy-release-recorded-first", "receipt-missing", f"failed to persist release receipt {receipt_file}")

            try:
                holders = [
                    pr
                    for pr in ports.runtime.process_snapshot([rcopy], include_open_files=True)
                    if pr.pid != os.getpid() and pr.comm not in SYSTEM_INDEXER_COMMS
                ]
            except CustodyUnaskedError as exc:
                items.append(SweepNestedItem(str(rcopy), str(clone), "error", f"processes unreadable: {exc}", preserved_dir))
                errors += 1
                continue
            if holders:
                items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", f"process {holders[0].pid} holds it open", preserved_dir))
                skipped += 1
                continue

            if lock_kind == "vernant":
                if drivers_run >= req.driver_limit:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "skipped", "driver limit reached", preserved_dir))
                    skipped += 1
                    continue
                drivers_run += 1
                plan_timeout = int(os.environ.get("FM_COPY_SWEEP_PLAN_TIMEOUT", "0") or "0")
                plan = ports.governance.plan_closeout(clone, rcopy, timeout_secs=plan_timeout)
                if plan.retains_tree:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "retained", plan.reason, preserved_dir))
                    retained += 1
                    continue
                if not plan.eligible:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "error", f"plan refused: {plan.reason}", preserved_dir))
                    errors += 1
                    continue
                out = ports.governance.execute_closeout(clone, rcopy)
                if out.retained:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "retained", out.reason, preserved_dir))
                    retained += 1
                    continue
                if not out.released:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "error", out.detail, preserved_dir))
                    errors += 1
                    continue
                items.append(SweepNestedItem(str(rcopy), str(clone), "removed", "vernant closeout", preserved_dir))
                removed += 1
            else:
                rm_res = _git(clone, "worktree", "remove", str(rcopy))
                if rm_res.returncode != 0:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "error", rm_res.stderr.strip(), preserved_dir))
                    errors += 1
                else:
                    items.append(SweepNestedItem(str(rcopy), str(clone), "removed", "git worktree remove", preserved_dir))
                    removed += 1

    return SweepNestedResult(
        mode=req.mode,
        items=tuple(items),
        removed_count=removed,
        retained_count=retained,
        skipped_count=skipped,
        error_count=errors,
    )


def return_orphan_slot(req: ReturnOrphanSlotRequest, ports: CustodyPorts) -> ReturnOrphanSlotResult:
    """Explicit-ID approved return of a live-classified ORPHAN + clean pool slot. Never calls prune or --force."""
    eff_home, eff_state, eff_data, eff_config = _resolve_dirs(req.home, req.state_dir, req.data_dir, req.config_dir)
    authorized, auth_reason, auth_detail = ports.runtime.rerecord_authorized(eff_state)
    if not authorized:
        # fm-guard: slot-owner-claim
        raise CustodyRefusal(
            "slot-owner-claim",
            auth_reason,
            f"return_orphan_slot requires the lock-owning main Firstmate: {auth_detail}",
            remedy="Run inside the primary lock-owning supervision session.",
        )

    slot_real = canonical_dir(req.slot)
    if slot_real is None:
        # fm-guard: pooled-copy-no-discard
        raise CustodyRefusal("pooled-copy-no-discard", "orphan-slot-missing", f"slot path {req.slot} does not exist")
    pool_dir = slot_real.parent.parent
    lock_project = _resolve_slot_lock_project(slot_real, eff_home=eff_home, eff_state=eff_state)
    with _project_lock(eff_home, lock_project, f"return-orphan-slot {req.approved_id}", already_held=req.project_lock_held):
        # Defense-in-depth under project lock: refuse if any active record's worktree, home, or prior_worktree overlaps slot_real.
        inv_chk = enumerate_local_homes(eff_home, eff_state, tolerant=False)
        if not inv_chk.complete:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "incomplete-home-inventory",
                f"refusing return_orphan_slot for {slot_real}: home visibility is incomplete ({'; '.join(inv_chk.notes)})",
            )
        for hdir, otid, ompath, _ in inv_chk.records:
            for fk in ("worktree", "home", "prior_worktree"):
                for val in _read_meta_list(ompath, fk):
                    oc = canonical_dir(val) or Path(normalize_nonexistent_path(val))
                    if paths_overlap(oc, slot_real):
                        # fm-guard: pooled-copy-no-discard
                        raise CustodyRefusal(
                            "pooled-copy-no-discard",
                            "orphan-slot-record-overlap",
                            f"refusing return_orphan_slot for {slot_real}: task {otid} in {hdir} records overlapping {fk}={val}",
                        )

        sf_pre = pool_dir / "treehouse-state.json"
        if sf_pre.is_file() and not sf_pre.is_symlink():
            try:
                pre_state = parse_treehouse_state_strict(sf_pre)
            except ValueError:
                pre_state = None
            if pre_state is not None:
                slot_rows = _match_slot_rows(pre_state, slot_real)
                id_matches = [r for r in slot_rows if r.name == req.approved_id]
                if not id_matches or len(slot_rows) != 1:
                    # fm-guard: pooled-copy-no-discard
                    raise CustodyRefusal(
                        "pooled-copy-no-discard",
                        "orphan-slot-not-found",
                        f"slot {slot_real} (approved id {req.approved_id!r}) not found in pool classification",
                    )

        report = classify_pool(
            ClassifyPoolRequest(
                home=eff_home,
                pool_roots=(pool_dir,),
                state_dir=eff_state,
                data_dir=eff_data,
                config_dir=eff_config,
            ),
            ports,
        )
        matches = [s for s in report.slots if same_path(s.slot_path, slot_real) and s.slot_name == req.approved_id]
        if not matches:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "orphan-slot-not-found",
                f"slot {slot_real} (approved id {req.approved_id!r}) not found in pool classification",
            )
        sr = matches[0]
        if not report.visibility_complete or sr.slot_class != SlotClass.ORPHAN:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "not-provably-orphan",
                f"refusing return_orphan_slot for {slot_real}: class={sr.slot_class.value} blocker={sr.blocker} visibility_complete={report.visibility_complete}",
            )
        if sr.preservation != "clean":
            # fm-guard: teardown-unlanded
            raise CustodyRefusal(
                "teardown-unlanded",
                "orphan-slot-not-clean",
                f"refusing return_orphan_slot for {slot_real}: preservation={sr.preservation}",
            )

        all_ign = preservable_ignored_entries(slot_real, mode="releasable") + [
            e
            for e in preservable_ignored_entries(slot_real, mode="retained")
            if e in (".claude", ".opencode") or e.startswith((".claude/", ".opencode/"))
        ]
        if all_ign:
            # fm-guard: teardown-unlanded
            raise CustodyRefusal(
                "teardown-unlanded",
                "orphan-slot-ignored-files",
                f"refusing return_orphan_slot for {slot_real}: it holds ignored files that are not regenerable ({', '.join(all_ign[:5])}), which a return would not preserve",
            )
        ret_base = _treehouse_return_base_branch(slot_real) or default_branch(slot_real)
        ret_sha: str | None = None
        for ref_cand in (f"refs/remotes/origin/{ret_base}", f"refs/heads/{ret_base}"):
            rr = _git(slot_real, "rev-parse", "--verify", "--quiet", f"{ref_cand}^{{commit}}")
            if rr.returncode == 0 and rr.stdout.strip():
                ret_sha = rr.stdout.strip()
                break
        if ret_sha:
            collides, col_path, col_err = _has_ignored_tree_collision(slot_real, ret_sha)
            if col_err or collides:
                # fm-guard: teardown-unlanded
                raise CustodyRefusal(
                    "teardown-unlanded",
                    "orphan-slot-ignored-files",
                    f"refusing return_orphan_slot for {slot_real}: ignored path {col_path or '<unreadable>'} collides with return target {ret_base} ({col_err or 'overwrite risk'})",
                )

        # Confirm zero live or open-file processes under slot_real right before returning
        procs = ports.runtime.process_snapshot([slot_real], include_open_files=True)
        if procs:
            # fm-guard: teardown-process-reap-custody
            raise CustodyRefusal(
                "teardown-process-reap-custody",
                "orphan-slot-process-live",
                f"refusing return_orphan_slot for {slot_real}: process {procs[0].pid} holds it open",
            )

        res = ports.treehouse.return_slot(
            slot_real,
            if_lease_holder=sr.lease_holder,
            if_lease_id=sr.lease_id,
        )
        if res.returncode != 0:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "orphan-return-failed",
                f"treehouse return failed for orphan {slot_real}: {(res.stderr or res.stdout).strip()}",
            )
    _unlink_legacy_slot_owner(slot_real)
    return ReturnOrphanSlotResult(slot=slot_real, slot_name=sr.slot_name, returned=True, detail=f"returned clean ORPHAN slot {sr.slot_name}")


# ---------------------------------------------------------------------------
# Class facade matching chosen_interface_spec
# ---------------------------------------------------------------------------


class CopyCustody:
    """Facade exposing the 6 authority-separated custody operations + owes_slot_return."""

    def __init__(self, ports: CustodyPorts | None = None) -> None:
        self.ports = ports or CustodyPorts.production()

    def acquire_copy(self, req: AcquireCopyRequest) -> AcquireCopyResult:
        return acquire_copy(req, self.ports)

    def classify_pool(self, req: ClassifyPoolRequest) -> PoolClassificationReport:
        return classify_pool(req, self.ports)

    def repoint_copy(self, req: RepointCopyRequest) -> RepointCopyResult:
        return repoint_copy(req, self.ports)

    def release_task(self, req: ReleaseTaskRequest) -> ReleaseTaskResult:
        return release_task(req, self.ports)

    def sweep_nested(self, req: SweepNestedRequest) -> SweepNestedResult:
        return sweep_nested(req, self.ports)

    def return_orphan_slot(self, req: ReturnOrphanSlotRequest) -> ReturnOrphanSlotResult:
        return return_orphan_slot(req, self.ports)

    @staticmethod
    def owes_slot_return(home: Path, state_dir: Path, task_id: str) -> OwedSlotStatus:
        return owes_slot_return(home, state_dir, task_id)


# ---------------------------------------------------------------------------
# CLI entrypoint (`python3 bin/fm_copy_custody.py <subcommand>`)
# ---------------------------------------------------------------------------


def _serialize_report_json(obj: Any) -> Any:
    if isinstance(obj, StrEnum):
        return obj.value
    if dataclasses.is_dataclass(obj):
        return {k: _serialize_report_json(v) for k, v in dataclasses.asdict(obj).items()}
    if isinstance(obj, Path):
        return str(obj)
    if isinstance(obj, (list, tuple)):
        return [_serialize_report_json(x) for x in obj]
    if isinstance(obj, dict):
        return {k: _serialize_report_json(v) for k, v in obj.items()}
    return obj


def _cmd_acquire(args: argparse.Namespace, ports: CustodyPorts) -> int:
    req = AcquireCopyRequest(
        home=Path(args.home),
        task_id=args.task,
        project=Path(args.project),
        mode=args.mode,
        base_branch=args.base_branch,
        branch=args.branch,
        worktree=Path(args.worktree) if args.worktree else None,
        owned_paths=tuple(args.owned_path or ()),
        kind=args.kind,
        delivery_mode=args.delivery_mode,
        base_sha=args.base_sha,
        source_ref=args.source_ref,
        source_kind=args.source_kind,
        source_declaration_sha256=args.source_declaration_sha256,
        source_evidence_sha256=args.source_evidence_sha256,
        prior_harness=args.prior_harness,
        adopt_route=args.adopt_route,
        project_lock_held=args.project_lock_held,
        defer_provision=args.defer_provision,
        defer_move=args.defer_move,
        check_only=args.check_only,
        acquisition_endpoint=args.acquisition_endpoint or "",
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
        config_dir=Path(args.config_dir) if args.config_dir else None,
    )

    def _write_result(obj: AcquireCopyResult) -> None:
        if args.result_file:
            _atomic_write_text(Path(args.result_file), json.dumps(_serialize_report_json(obj)) + "\n", mode=0o600)

    try:
        res = acquire_copy(req, ports)
    except _AcquirePartialRefusal as exc:
        for w in exc.result.warnings:
            print(w, file=sys.stderr)
        _write_result(exc.result)
        print(exc.refusal.formatted(), file=sys.stderr)
        return exc.refusal.exit_code
    for w in res.warnings:
        print(w, file=sys.stderr)
    if res.skipped_copies:
        for sc in res.skipped_copies:
            print(f"skipped: copy {sc.path} ({sc.reason}); leased in place as {sc.lease_holder}", file=sys.stderr)
        print(
            "leased copies left in place by this spawn: " + ", ".join(sc.path for sc in res.skipped_copies),
            file=sys.stderr,
        )
    _write_result(res)
    if args.json:
        print(json.dumps(_serialize_report_json(res)))
    else:
        print(str(res.worktree))
    return 0


def _cmd_classify_pool(args: argparse.Namespace, ports: CustodyPorts) -> int:
    req = ClassifyPoolRequest(
        home=Path(args.home),
        pool_roots=tuple(Path(p) for p in (args.pool_root or ())),
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
        config_dir=Path(args.config_dir) if args.config_dir else None,
    )
    rep = classify_pool(req, ports)
    if args.only_if_pools and not rep.pool_roots:
        return 0
    fmt = "json" if getattr(args, "json", False) else args.format
    if fmt == "heartbeat":
        for ln in rep.heartbeat.format_lines():
            print(ln)
    elif fmt == "json":
        print(json.dumps(_serialize_report_json(rep), indent=2))
    elif fmt == "reap-scan":
        for sr in rep.slots:
            tid = sr.task_id or f"slot:{sr.slot_name}"
            age = str(sr.age_secs) if sr.age_secs is not None else "-"
            cls_val = "reap" if sr.reap_ready else sr.slot_class.value.lower()
            print(f"{cls_val}\t{tid}\t{sr.ownership}\t{age}\t{sr.blocker}\t{sr.detail}")
    else:
        for sr in rep.slots:
            age = str(sr.age_secs) if sr.age_secs is not None else "-"
            print(
                f"{sr.slot_name}\t{sr.slot_class.value}\t{sr.ownership}\t{sr.preservation}\t"
                f"{sr.blocker}\treap={'yes' if sr.reap_ready else 'no'}\tage={age}\t{sr.slot_path}\t{sr.detail}"
            )
    return 0


def _cmd_repoint(args: argparse.Namespace, ports: CustodyPorts) -> int:
    note = args.note
    if not note and args.note_file:
        note = Path(args.note_file).read_text(encoding="utf-8").strip()
    also: list[tuple[str, Path]] = []
    for item in args.also or ():
        if "=" not in item:
            raise ValueError(f"--also expects ID=PATH, got {item!r}")
        tid, p = item.split("=", 1)
        also.append((tid, Path(p)))
    req = RepointCopyRequest(
        home=Path(args.home),
        task_id=args.task,
        mode=args.mode,
        worktree=Path(args.worktree) if args.worktree else None,
        also=tuple(also),
        manifest_sha=args.manifest_sha,
        note=note,
        check_only=args.check,
        project_lock_held=args.project_lock_held,
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
    )
    res = repoint_copy(req, ports)
    for ln in res.lines:
        print(ln)
    return 0


def _cmd_release_task(args: argparse.Namespace, ports: CustodyPorts) -> int:
    req = ReleaseTaskRequest(
        home=Path(args.home),
        task_id=args.task,
        stage=args.stage,
        copy=Path(args.copy) if args.copy else None,
        record_id=args.record_id,
        plan_file=Path(args.plan_file) if args.plan_file else None,
        force=args.force,
        drop_file=Path(args.drop_file) if args.drop_file else None,
        bundle_file=Path(args.bundle_file) if args.bundle_file else None,
        idle_reap_admission=args.idle_reap_admission,
        actor=args.actor,
        project_lock_held=args.project_lock_held,
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
        config_dir=Path(args.config_dir) if args.config_dir else None,
        task_tmp=Path(args.task_tmp) if args.task_tmp else None,
        run_dir=Path(args.run_dir) if args.run_dir else None,
        skip_skipped_copies=args.skip_skipped_copies,
    )
    res = release_task(req, ports)
    if getattr(args, "result_file", None):
        _atomic_write_text(Path(args.result_file), json.dumps(_serialize_report_json(res)) + "\n", mode=0o600)
    elif args.json:
        print(json.dumps(_serialize_report_json(res)))
    elif res.returned_slot:
        print(f"returned_slot={res.returned_slot}")
    return 4 if res.lost_slot else 0


def _cmd_sweep_nested(args: argparse.Namespace, ports: CustodyPorts) -> int:
    req = SweepNestedRequest(
        home=Path(args.home),
        mode=args.mode,
        driver_limit=args.driver_limit,
        pool_roots=tuple(Path(p) for p in (args.pool_root or ())),
        projects_dir=Path(args.projects_dir) if args.projects_dir else None,
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
        config_dir=Path(args.config_dir) if args.config_dir else None,
    )
    res = sweep_nested(req, ports)
    if args.json:
        print(json.dumps(_serialize_report_json(res), indent=2))
    else:
        for item in res.items:
            print(f"{item.status}\t{item.copy}\t{item.reason}")
    return 1 if res.error_count else 0


def _cmd_return_orphan(args: argparse.Namespace, ports: CustodyPorts) -> int:
    req = ReturnOrphanSlotRequest(
        home=Path(args.home),
        slot=Path(args.slot),
        approved_id=args.approved_id,
        project_lock_held=args.project_lock_held,
        state_dir=Path(args.state_dir) if args.state_dir else None,
        data_dir=Path(args.data_dir) if args.data_dir else None,
        config_dir=Path(args.config_dir) if args.config_dir else None,
    )
    res = return_orphan_slot(req, ports)
    print(res.detail)
    return 0


def _cmd_owes_slot(args: argparse.Namespace, _ports: CustodyPorts) -> int:
    home = Path(args.home)
    state_dir = Path(args.state_dir) if args.state_dir else Path(os.environ.get("FM_STATE_OVERRIDE") or (home / "state"))
    st = owes_slot_return(home, state_dir, args.task)
    if args.json:
        print(json.dumps(_serialize_report_json(st)))
    elif st.owed and st.slot_path:
        print(st.slot_path)
    return 0 if st.owed else 1


def _done_pr_for_retire(owner: str) -> str:
    show = BIN_DIR / "fm-tasks-axi.sh"
    res = subprocess.run([str(show), "show", owner], text=True, capture_output=True, check=False)
    if res.returncode != 0:
        raise ValueError("no live backlog Done entry for the owner (an entry pruned by done_keep is not readable); record kept; landing unproven")
    fields: dict[str, Any] = {}
    for line in res.stdout.splitlines():
        if line.startswith("  ") and not line.startswith("   ") and ": " in line:
            k, v = line[2:].split(": ", 1)
            fields[k] = json.loads(v) if v.startswith('"') else v
    if fields.get("state") != "done":
        raise ValueError("the owner's backlog entry is not Done; landing unproven")
    urls = [lk[3:] for lk in str(fields.get("links", "none")).split(",") if lk.startswith("pr:")]
    if len(urls) != 1:
        raise ValueError("the owner's backlog Done entry records no single PR; landing unproven")
    return urls[0]


def _cmd_prepare_slot_copy(args: argparse.Namespace, ports: CustodyPorts) -> int:
    eff_home = Path(args.home)
    eff_state = Path(args.state_dir) if args.state_dir else Path(os.environ.get("FM_STATE_OVERRIDE") or (eff_home / "state"))
    proj = Path(args.project)
    wt = Path(args.worktree)
    act = args.action
    if act == "check-required":
        return 0 if ports.governance.is_governed(proj, wt) else 1
    if act == "check-custody":
        ok, rsn, dtl = _check_slot_custody(proj, wt, args.task, eff_home, eff_state)
        if not ok:
            # fm-guard: slot-owner-claim
            raise CustodyRefusal("slot-owner-claim", rsn, f"slot custody refused for {args.task} at {wt}: {dtl}")
        return 0
    if act in ("prepare-base", "resume-prepared"):
        _governed_slot_check_copy(proj, wt)

        def _do_prepare() -> tuple[str, bool]:
            br_s = _git(wt, "branch", "--show-current").stdout.strip()
            head_s = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
            if not br_s and head_s:
                _git(proj, "update-ref", f"refs/fm/anchor/{args.task}-{head_s[:12]}", head_s, optional_locks=False)
            det = _git(wt, "-c", "core.hooksPath=/dev/null", "checkout", "--quiet", "--detach")
            if det.returncode != 0:
                raise CustodyRefusal("pooled-copy-no-discard", "prepare-detach-failed", f"cannot detach {wt}: {det.stderr.strip()}")
            return head_s, bool(br_s)

        if act == "prepare-base":
            head_s, was_br = _do_prepare()
            if args.json:
                print(json.dumps({"prepared_head": head_s, "detached": was_br}))
            else:
                print(head_s)
            return 0

        expected = args.prepared_head or ""
        branch = args.branch or ""
        if not SHA_RE.match(expected):
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal("slot-provision-attestation", "invalid-prepared-head", "refused slot has an invalid prepared commit identity")
        if _git(wt, "check-ref-format", "--branch", branch).returncode != 0:
            raise CustodyRefusal("pooled-copy-no-discard", "invalid-branch", f"invalid branch {branch!r}")
        tip = _git(wt, "rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}").stdout.strip()
        if tip != expected:
            # fm-guard: slot-provision-attestation
            raise CustodyRefusal("slot-provision-attestation", "prepared-branch-moved", f"prepared task branch {branch} changed or is missing since provisioning refusal; preserving it")
        _do_prepare()
        if _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() != expected:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "head-mismatch-attach", f"HEAD does not match {expected}; copy untouched")
        sym = _git(wt, "-c", "core.hooksPath=/dev/null", "symbolic-ref", "HEAD", f"refs/heads/{branch}")
        if sym.returncode != 0 or _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() != expected:
            raise CustodyRefusal("pooled-copy-no-discard", "attach-failed", f"cannot attach {wt} to {branch} at {expected}")
        return 0

    if act == "move-forward":
        target = args.base_sha or ""
        if not target:
            raise ValueError("move-forward requires --base-sha")
        allowed = {int(p) for p in (args.allowed_pid or ()) if str(p).isdigit()}
        fake_req = AcquireCopyRequest(home=eff_home, task_id=args.task, project=proj, mode="relaunch", base_sha=target, state_dir=eff_state)
        ok, rsn, _ = _prove_copy_idle_for_acquire(fake_req, wt, ports, allowed_pids=allowed or None)
        if not ok:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "move-forward-refused", rsn)
        pre_move_head = _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip()
        ff = _git(wt, "-c", "core.hooksPath=/dev/null", "merge", "--ff-only", target)
        if ff.returncode != 0:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "fast-forward-refused", f"fast-forward refused: {ff.stderr.strip()}")
        if _git(wt, "rev-parse", "--verify", "HEAD^{commit}").stdout.strip() != target:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal("pooled-copy-no-discard", "move-head-mismatch", f"copy {wt} did not land on {target} after the fast-forward move")
        post_dirty, post_err = _post_move_unexpected_dirt(wt, pre_move_head, target)
        if post_err is not None or post_dirty:
            # fm-guard: pooled-copy-no-discard
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "move-dirty-after-ff",
                f"copy {wt} changed during the fast-forward move to {target}: {post_err or ', '.join(post_dirty[:5])}",
            )
        return 0

    raise ValueError(f"unknown prepare-slot-copy action {act!r}")


def _cmd_cleanup_skipped_copies(args: argparse.Namespace, ports: CustodyPorts) -> int:
    home = Path(args.home)
    data_dir = Path(args.data_dir) if args.data_dir else (home / "data")
    proj = Path(args.project) if args.project else None
    _cleanup_skipped_copies(home, data_dir, args.task, ports, project=proj)
    return 0


def _load_owned_pairs_file(path_str: str | None) -> list[tuple[int, str]]:
    if not path_str:
        return []
    p = Path(path_str)
    if not p.is_file() or p.is_symlink():
        return []
    pairs: list[tuple[int, str]] = []
    with contextlib.suppress(OSError):
        for ln in p.read_text(encoding="utf-8").splitlines():
            parts = ln.split("\t", 1)
            if len(parts) == 2 and parts[0].isdigit() and parts[1]:
                pairs.append((int(parts[0]), parts[1]))
    return pairs


def _append_owned_pairs_file(path_str: str | None, items: Sequence[tuple[int, str]]) -> None:
    if not path_str or not items:
        return
    p = Path(path_str)
    existing = set(_load_owned_pairs_file(path_str))
    to_add = [(pid, ident) for pid, ident in items if pid > 0 and ident and (pid, ident) not in existing]
    if not to_add:
        return
    p.parent.mkdir(parents=True, exist_ok=True)
    with p.open("a", encoding="utf-8") as fh:
        for pid, ident in to_add:
            fh.write(f"{pid}\t{ident}\n")


def _procevent_runner_pids(runner_home: Path) -> set[int]:
    script = (
        '. "$1/fm-procevent-lib.sh" >/dev/null 2>&1 || exit 0; '
        'for f in "$2/state/procevent"/*.runner; do '
        '[ -f "$f" ] && [ ! -L "$f" ] || continue; '
        'sid=${f##*/}; sid=${sid%.runner}; '
        'fm_procevent_claim_load_locked "$sid" 2>/dev/null || continue; '
        'fm_procevent_claim_owned_by_state "$2/state" "$2" 2>/dev/null || continue; '
        'case "$FM_PROCEVENT_CLAIM_PID" in (""|*[!0-9]*) continue ;; esac; '
        '[ -s "$f" ] || continue; '
        'printf "%s\\n" "$FM_PROCEVENT_CLAIM_PID" | cmp -s -- "$f" - 2>/dev/null || continue; '
        'fm_procevent_runner_leader_proved "$FM_PROCEVENT_CLAIM_PID" "$FM_PROCEVENT_CLAIM_IDENTITY" 2>/dev/null || continue; '
        'printf "%s\\n" "$FM_PROCEVENT_CLAIM_PID"; '
        'done'
    )
    res = subprocess.run(
        ["bash", "-c", script, "_", str(BIN_DIR), str(runner_home)],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    out: set[int] = set()
    if res.returncode == 0:
        for ln in res.stdout.splitlines():
            s = ln.strip()
            if s.isdigit():
                out.add(int(s))
    return out


def _verify_holders_proven(
    *,
    dir_p: Path,
    label: str,
    task_id: str,
    home: Path | None,
    state_dir: Path | None,
    project: Path | None,
    runner_home: Path | None,
    backend: str | None,
    target: str | None,
    ancestors_csv: str | None,
    owned_file: str | None,
    exit_code: int,
    ports: CustodyPorts,
) -> None:
    if not dir_p.is_dir():
        return
    ignore_pids: set[int] = {os.getpid(), os.getppid()}
    if ancestors_csv:
        for tok in ancestors_csv.split(","):
            t = tok.strip()
            if t.isdigit():
                ignore_pids.add(int(t))
    if runner_home is not None and runner_home.is_dir():
        ignore_pids.update(_procevent_runner_pids(runner_home))
    already_owned = _load_owned_pairs_file(owned_file)
    anchor = (
        ports.runtime.endpoint_anchor(backend, target)
        if backend and target
        else EndpointAnchor("absent", None, None, "no endpoint recorded")
    )
    try:
        owned_now, foreign_hits = _prove_process_custody_ancestry(
            [dir_p],
            anchor,
            ports,
            task_id=task_id,
            project=project,
            home=home,
            state_dir=state_dir,
            already_owned=already_owned,
            ignore_pids=ignore_pids,
        )
    except CustodyRefusal as exc:
        raise CustodyRefusal(exc.guard, exc.reason, exc.message, raw_verbatim=exc.raw_verbatim or exc.message, exit_code=exit_code) from exc
    if foreign_hits:
        _fp, msg = foreign_hits[0]
        # fm-guard: teardown-process-reap-custody
        raise CustodyRefusal("teardown-process-reap-custody", "return-holder-unproved", msg, raw_verbatim=msg, exit_code=exit_code)
    _append_owned_pairs_file(
        owned_file,
        [(ent.pid, ent.birth_identity) for ent in owned_now if ent.birth_identity],
    )


def _cmd_return_holders_proven(args: argparse.Namespace, ports: CustodyPorts) -> int:
    _verify_holders_proven(
        dir_p=Path(args.dir),
        label=args.label,
        task_id=args.task,
        home=Path(args.home) if args.home else None,
        state_dir=Path(args.state_dir) if args.state_dir else None,
        project=Path(args.project) if args.project else None,
        runner_home=Path(args.runner_home) if args.runner_home else None,
        backend=args.backend,
        target=args.target,
        ancestors_csv=args.ancestors,
        owned_file=args.owned_file,
        exit_code=1,
        ports=ports,
    )
    return 0


def _cmd_treehouse_return_bridge(args: argparse.Namespace, ports: CustodyPorts) -> int:
    target_p = Path(args.dir)
    proj_p = Path(args.project) if args.project else Path(args.cd_dir)
    was_pool = is_pool_slot(proj_p, target_p) if args.note_dirty_return else False

    def _post_check(canon: Path) -> None:
        if args.scrub and _is_git_worktree(canon):
            cl_r = _git(canon, "clean", "-ffdq")
            if cl_r.returncode != 0:
                msg_cl = f"error: could not clean scratch in worktree {canon} before returning it; teardown aborted"
                raise CustodyRefusal("nested-copy-ignored-bytes-preserved", "scrub-failed", msg_cl, raw_verbatim=msg_cl, exit_code=1)
        if args.no_custody_check:
            return
        _verify_holders_proven(
            dir_p=canon,
            label=args.label,
            task_id=args.owner,
            home=Path(args.home) if args.home else None,
            state_dir=Path(args.state_dir) if args.state_dir else None,
            project=proj_p,
            runner_home=Path(args.runner_home) if args.runner_home else None,
            backend=args.backend,
            target=args.target,
            ancestors_csv=args.ancestors,
            owned_file=args.owned_file,
            exit_code=5,
            ports=ports,
        )

    res = _execute_treehouse_return_with_lock_retry(
        target_p,
        cwd=Path(args.cd_dir),
        label=args.label,
        task_id=args.owner,
        force=args.force,
        check_custody=not args.no_custody_check,
        custody_exit_code=5,
        lock_exit_code=2,
        post_lock_check=_post_check,
        ports=ports,
    )
    if res.returncode != 0:
        return 1
    if was_pool:
        canon_p = canonical_dir(target_p) or target_p
        slot_lbl = canon_p.parent.name
        if not _is_git_worktree(canon_p):
            print(
                f"warning: treehouse return left pool slot {slot_lbl} ({target_p}) dirty or unverified; the pool lost this slot. Remaining paths:\n"
                "  cannot verify: the copy is missing or not a readable git worktree after return",
                file=sys.stderr,
            )
            return 4
        st_p = _git(canon_p, "status", "--porcelain", "--untracked-files=all")
        if st_p.returncode != 0 or st_p.stdout.strip():
            residue = st_p.stdout.strip() if st_p.returncode == 0 else "cannot verify: the copy is missing or not a readable git worktree after return"
            ind = "\n".join(f"  {ln}" for ln in residue.splitlines())
            print(
                f"warning: treehouse return left pool slot {slot_lbl} ({target_p}) dirty or unverified; the pool lost this slot. Remaining paths:\n{ind}",
                file=sys.stderr,
            )
            return 4
    return 0


class _CachedTreehouse:
    """Wrap _TreehouseRunner per-invocation to read pool-dir and status at most once per project."""

    def __init__(self, inner: _TreehouseRunner) -> None:
        self._inner = inner
        self._pool_dirs: dict[str, Path | None] = {}
        self._statuses: dict[str, tuple[Literal["ok", "invalid", "unavailable"], list[dict[str, Any]]]] = {}

    def _key(self, project: Path) -> str:
        return str(canonical_dir(project) or project)

    def pool_dir(self, project: Path) -> Path | None:
        k = self._key(project)
        if k not in self._pool_dirs:
            self._pool_dirs[k] = self._inner.pool_dir(project)
        return self._pool_dirs[k]

    def pool_status_rows(self, project: Path) -> tuple[Literal["ok", "invalid", "unavailable"], list[dict[str, Any]]]:
        k = self._key(project)
        if k not in self._statuses:
            self._statuses[k] = self._inner.pool_status_rows(project)
        return self._statuses[k]

    def invalidate_status(self, project: Path) -> None:
        self._statuses.pop(self._key(project), None)

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)


def _cmd_treehouse_reserve_bridge(args: argparse.Namespace, ports: CustodyPorts) -> int:
    eff_home = Path(args.home)
    eff_state = Path(args.state_dir) if args.state_dir else Path(os.environ.get("FM_STATE_OVERRIDE") or (eff_home / "state"))
    items: list[tuple[str, str, str, str]] = [tuple(it) for it in (args.reserve or ())]  # type: ignore[misc]
    if args.project and args.slot and args.task:
        items.append((args.project, args.slot, args.task, str(eff_home)))
    if not items:
        return 0
    cached_th = _CachedTreehouse(ports.treehouse)
    cports = CustodyPorts(forge=ports.forge, runtime=ports.runtime, governance=ports.governance, treehouse=cached_th, clock=ports.clock)
    results: list[dict[str, Any]] = []
    misdirected: list[tuple[Path, str, str, Path, tuple[str, list[dict[str, Any]]] | None]] = []
    for proj_s, slot_s, tid_s, home_s in items:
        proj_p = Path(proj_s)
        task_home = Path(home_s)
        slot_p = canonical_dir(slot_s) or Path(normalize_nonexistent_path(slot_s))
        desired = format_lease_holder(task_home, tid_s)
        ok_l, lid, lhold, err_l, is_fb, sup_name, pre_st = _ensure_durable_lease_detailed(
            task_home, tid_s, slot_p, desired, cports, project=proj_p
        )
        if ok_l:
            custody = "lease"
        elif is_fb:
            print(f"warning: {err_l}; keeping project custody through its return instead of reserving it", file=sys.stderr)
            custody = "project"
        else:
            raise CustodyRefusal(
                "pooled-copy-no-discard",
                "pool-slot-unverified-lease",
                f"REFUSED: pool slot {slot_p} was not proved durably leased after reservation ({err_l}); retaining its task record and contents",
                raw_verbatim=f"REFUSED: pool slot {slot_p} was not proved durably leased after reservation ({err_l}); retaining its task record and contents",
            )
        if sup_name:
            misdirected.append((proj_p, tid_s, sup_name, task_home, pre_st))
        results.append(
            {
                "project": proj_s,
                "slot": str(slot_p),
                "task": tid_s,
                "slot_custody": custody,
                "lease_id": lid,
                "lease_holder": lhold,
                "superseded_slot_name": sup_name,
            }
        )
    for proj_p, tid_s, sup_name, task_home, pre_st in misdirected:
        _release_misdirected_leases(proj_p, tid_s, sup_name, task_home, eff_state, cports, preloaded_status=pre_st)
    if args.json:
        print(json.dumps(results))
    elif results:
        print(results[0]["slot_custody"])
    return 0


def _build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="fm_copy_custody.py", description="Unified copy, slot-lease, and landed-work custody engine")
    sub = p.add_subparsers(dest="command", required=True)

    pa = sub.add_parser("acquire")
    pa.add_argument("--home", required=True)
    pa.add_argument("--task", required=True)
    pa.add_argument("--project", required=True)
    pa.add_argument("--mode", choices=("fresh", "relaunch", "relocate", "seed-home"), required=True)
    pa.add_argument("--base-branch")
    pa.add_argument("--base-sha")
    pa.add_argument("--source-ref")
    pa.add_argument("--source-kind", default="local-default")
    pa.add_argument("--source-declaration-sha256")
    pa.add_argument("--source-evidence-sha256")
    pa.add_argument("--branch")
    pa.add_argument("--worktree")
    pa.add_argument("--owned-path", action="append")
    pa.add_argument("--kind", choices=("ship", "scout", "secondmate"), default="ship")
    pa.add_argument("--delivery-mode", default="no-mistakes")
    pa.add_argument("--prior-harness")
    pa.add_argument("--adopt-route", action="store_true")
    pa.add_argument("--project-lock-held", action="store_true")
    pa.add_argument("--defer-provision", action="store_true")
    pa.add_argument("--defer-move", action="store_true")
    pa.add_argument("--check-only", action="store_true")
    pa.add_argument("--acquisition-endpoint")
    pa.add_argument("--result-file")
    pa.add_argument("--state-dir")
    pa.add_argument("--data-dir")
    pa.add_argument("--config-dir")
    pa.add_argument("--json", action="store_true")

    pc = sub.add_parser("classify-pool")
    pc.add_argument("--home", required=True)
    pc.add_argument("--pool-root", action="append")
    pc.add_argument("--format", choices=("table", "heartbeat", "reap-scan", "json"), default="table")
    pc.add_argument("--json", action="store_true")
    pc.add_argument("--only-if-pools", action="store_true")
    pc.add_argument("--state-dir")
    pc.add_argument("--data-dir")
    pc.add_argument("--config-dir")

    prp = sub.add_parser("repoint")
    prp.add_argument("--home", required=True)
    prp.add_argument("--task", required=True)
    prp.add_argument("--mode", choices=("reassociate", "rerecord-slot"), required=True)
    prp.add_argument("--worktree")
    prp.add_argument("--also", action="append")
    prp.add_argument("--manifest-sha")
    prp.add_argument("--note")
    prp.add_argument("--note-file")
    prp.add_argument("--check", action="store_true")
    prp.add_argument("--project-lock-held", action="store_true")
    prp.add_argument("--state-dir")
    prp.add_argument("--data-dir")

    pre = sub.add_parser("release-task")
    pre.add_argument("--home", required=True)
    pre.add_argument("--task")
    pre.add_argument("--stage", choices=("prepare", "mark-closing", "reap", "finalize", "all"), default="all")
    pre.add_argument("--copy")
    pre.add_argument("--record-id")
    pre.add_argument("--plan-file")
    pre.add_argument("--force", action="store_true")
    pre.add_argument("--drop-file")
    pre.add_argument("--bundle-file")
    pre.add_argument("--idle-reap-admission", action="store_true")
    pre.add_argument("--actor", default="main")
    pre.add_argument("--project-lock-held", action="store_true")
    pre.add_argument("--state-dir")
    pre.add_argument("--data-dir")
    pre.add_argument("--config-dir")
    pre.add_argument("--task-tmp")
    pre.add_argument("--run-dir")
    pre.add_argument("--skip-skipped-copies", action="store_true")
    pre.add_argument("--result-file")
    pre.add_argument("--json", action="store_true")

    ps = sub.add_parser("sweep-nested")
    ps.add_argument("--home", required=True)
    ps.add_argument("--mode", choices=("report", "check", "apply"), default="report")
    ps.add_argument("--driver-limit", type=int, default=10)
    ps.add_argument("--pool-root", action="append")
    ps.add_argument("--projects-dir")
    ps.add_argument("--state-dir")
    ps.add_argument("--data-dir")
    ps.add_argument("--config-dir")
    ps.add_argument("--json", action="store_true")

    po = sub.add_parser("return-orphan-slot")
    po.add_argument("--home", required=True)
    po.add_argument("--slot", required=True)
    po.add_argument("--approved-id", required=True)
    po.add_argument("--project-lock-held", action="store_true")
    po.add_argument("--state-dir")
    po.add_argument("--data-dir")
    po.add_argument("--config-dir")

    powe = sub.add_parser("owes-slot")
    powe.add_argument("--home", required=True)
    powe.add_argument("--task", required=True)
    powe.add_argument("--state-dir")
    powe.add_argument("--json", action="store_true")

    # Narrow CLI bridges for thinned shell scripts
    pdb = sub.add_parser("default-branch")
    pdb.add_argument("--repo", required=True)

    pchk = sub.add_parser("check-pool-live-copies")
    pchk.add_argument("--home", required=True)
    pchk.add_argument("--project", required=True)
    pchk.add_argument("--state-dir")

    pps = sub.add_parser("pool-slot-check")
    pps.add_argument("--project", required=True)
    pps.add_argument("--worktree", required=True)
    pps.add_argument("--home")
    pps.add_argument("--task")
    pps.add_argument("--known-home", action="append")
    pps.add_argument("--json", action="store_true")

    ppc = sub.add_parser("pool-slot-currency")
    ppc.add_argument("--pair", nargs=2, action="append", metavar=("PROJECT", "SLOT"), required=True)

    pprov = sub.add_parser("provision-slot")
    pprov.add_argument("--project", required=True)
    pprov.add_argument("--worktree", required=True)
    pprov.add_argument("--task", required=True)
    pprov.add_argument("--branch", required=True)
    pprov.add_argument("--report-path")
    pprov.add_argument("--owned-path", action="append")
    pprov.add_argument("--base-branch")
    pprov.add_argument("--base-sha")
    pprov.add_argument("--source-ref")
    pprov.add_argument("--source-kind", default="local-default")
    pprov.add_argument("--source-declaration-sha256")
    pprov.add_argument("--source-evidence-sha256")
    pprov.add_argument("--relaunch-primary-allowed", action="store_true")
    pprov.add_argument("--require-governed", action="store_true")
    pprov.add_argument("--prepared-head-file")
    pprov.add_argument("--json", action="store_true")

    psr = sub.add_parser("same-repository")
    psr.add_argument("--project", required=True)
    psr.add_argument("--worktree", required=True)

    pis = sub.add_parser("isolated-check")
    pis.add_argument("--project", required=True)
    pis.add_argument("--worktree", required=True)

    ppl = sub.add_parser("prove-landed")
    ppl.add_argument("--project", required=True)
    ppl.add_argument("--worktree", required=True)
    ppl.add_argument("--pr")
    ppl.add_argument("--branch")
    ppl.add_argument("--base-branch")
    ppl.add_argument("--mode", default="no-mistakes")
    ppl.add_argument("--no-fetch", action="store_true")
    ppl.add_argument("--allow-bundle", action="store_true")
    ppl.add_argument("--bundle-file")
    ppl.add_argument("--data-dir")
    ppl.add_argument("--task")
    ppl.add_argument("--idle-reap-admission", action="store_true")
    ppl.add_argument("--actor", default="main")
    ppl.add_argument("--json", action="store_true")

    ppi = sub.add_parser("preservable-ignored")
    ppi.add_argument("--worktree", required=True)
    ppi.add_argument("--mode", choices=("default", "all", "releasable", "retained"), default="default")
    ppi.add_argument("--nul", action="store_true")

    pkw = sub.add_parser("keep-edited-wiring")
    pkw.add_argument("--harness", required=True)
    pkw.add_argument("--worktree", required=True)
    pkw.add_argument("--state-dir", required=True)
    pkw.add_argument("--task", required=True)
    pkw.add_argument("--kind", required=True)

    prw = sub.add_parser("record-wiring")
    prw.add_argument("--harness", required=True)
    prw.add_argument("--worktree", required=True)
    prw.add_argument("--state-dir", required=True)
    prw.add_argument("--task", required=True)
    prw.add_argument("--kind", required=True)
    prw.add_argument("--merged-settings", action="store_true")

    pmks = sub.add_parser("merge-kept-settings")
    pmks.add_argument("--kept", required=True)
    pmks.add_argument("--active", required=True)
    pmks.add_argument("--task", required=True)
    pmks.add_argument("--worktree", required=True)

    pac = sub.add_parser("adopt-check")
    pac.add_argument("--home", required=True)
    pac.add_argument("--state-dir")
    pac.add_argument("--project", required=True)
    pac.add_argument("--worktree", required=True)
    pac.add_argument("--task", required=True)
    pac.add_argument("--branch", required=True)
    pac.add_argument("--wired", action="store_true")

    prs = sub.add_parser("retire-slot-manifests")
    prs.add_argument("--project", required=True)
    prs.add_argument("--firstmate-state", required=True)
    prs.add_argument("--state-dir")
    prs.add_argument("--apply", action="store_true")

    pci = sub.add_parser("copy-identity")
    pci.add_argument("--copy", required=True)

    ppg = sub.add_parser("path-gone")
    ppg.add_argument("--path", required=True)

    pcd = sub.add_parser("canonical-dir")
    pcd.add_argument("--path", required=True)

    prp2 = sub.add_parser("record-paths")
    prp2.add_argument("--meta", required=True)

    pln = sub.add_parser("list-nested")
    pln.add_argument("--clone", required=True)
    pln.add_argument("--json", action="store_true")
    pln.add_argument("--report-unreadable", action="store_true")

    pcid = sub.add_parser("content-in-default")
    pcid.add_argument("--project", required=True)
    pcid.add_argument("--worktree", required=True)
    pcid.add_argument("--head", default="HEAD")
    pcid.add_argument("--no-fetch", action="store_true")

    pls = sub.add_parser("launcher-state")
    pls.add_argument("--pid", required=True)

    por = sub.add_parser("other-record")
    por.add_argument("--home")
    por.add_argument("--state-dir", required=True)
    por.add_argument("--copy", required=True)
    por.add_argument("--record-meta")
    por.add_argument("--skip", action="append")
    por.add_argument("--scan-limit", type=int, default=0)
    por.add_argument("--released-prior-retiring")

    pvl = sub.add_parser("vernant-lock")
    pvl.add_argument("--copy", required=True)
    pvl.add_argument("--json", action="store_true")

    psh = sub.add_parser("sha256")
    psh.add_argument("--file")

    pri = sub.add_parser("regenerable-ignored")
    pri.add_argument("--worktree", required=True)
    pri.add_argument("--nul", action="store_true")

    pprs = sub.add_parser("preserve-ignored")
    pprs.add_argument("--copy", required=True)
    pprs.add_argument("--dest-parent", required=True)
    pprs.add_argument("--mode", choices=("default", "all", "releasable", "retained"), default="releasable")
    pprs.add_argument("--run-dir")

    pcl = sub.add_parser("closeout")
    pcl.add_argument("--clone", required=True)
    pcl.add_argument("--copy", required=True)
    pcl.add_argument("--plan", action="store_true")
    pcl.add_argument("--execute", action="store_true")
    pcl.add_argument("--timeout", type=int, default=60)
    pcl.add_argument("--json", action="store_true")

    pdr = sub.add_parser("drift-report")
    pdr.add_argument("--worktree", required=True)
    pdr.add_argument("--task", required=True)
    pdr.add_argument("--branch", required=True)
    pdr.add_argument("--base-sha", required=True)
    pdr.add_argument("--state-dir")
    pdr.add_argument("--owned-path", action="append")
    pdr.add_argument("--silent", action="store_true")

    pcrs = sub.add_parser("check-relaunch-slot")
    pcrs.add_argument("--home", required=True)
    pcrs.add_argument("--state-dir")
    pcrs.add_argument("--project", required=True)
    pcrs.add_argument("--worktree", required=True)
    pcrs.add_argument("--task", required=True)
    pcrs.add_argument("--branch")
    pcrs.add_argument("--relocating", action="store_true")
    pcrs.add_argument("--adopt", action="store_true")
    pcrs.add_argument("--wired", action="store_true")
    pcrs.add_argument("--owned-path", action="append")
    pcrs.add_argument("--json", action="store_true")

    pps2 = sub.add_parser("prepare-slot-copy")
    pps2.add_argument("--home", required=True)
    pps2.add_argument("--state-dir")
    pps2.add_argument("--project", required=True)
    pps2.add_argument("--worktree", required=True)
    pps2.add_argument("--task", required=True)
    pps2.add_argument("--action", choices=("check-required", "check-custody", "prepare-base", "resume-prepared", "move-forward"), required=True)
    pps2.add_argument("--branch")
    pps2.add_argument("--prepared-head")
    pps2.add_argument("--base-sha")
    pps2.add_argument("--allowed-pid", action="append")
    pps2.add_argument("--json", action="store_true")

    pcsc = sub.add_parser("cleanup-skipped-copies")
    pcsc.add_argument("--home", required=True)
    pcsc.add_argument("--data-dir")
    pcsc.add_argument("--task", required=True)
    pcsc.add_argument("--project")

    pwf = sub.add_parser("wiring-free")
    pwf.add_argument("--worktree", required=True)
    pwf.add_argument("--state-dir", required=True)
    pwf.add_argument("--task", required=True)

    pvs = sub.add_parser("validate-scope")
    pvs.add_argument("--owned-path", action="append")

    pmrc = sub.add_parser("mark-retained-closed")
    pmrc.add_argument("--data-dir", required=True)
    pmrc.add_argument("--task", required=True)
    pmrc.add_argument("--retained", action="append")

    prcn = sub.add_parser("retained-closed-note")
    prcn.add_argument("--meta", required=True)
    prcn.add_argument("--state-dir", required=True)
    prcn.add_argument("--data-dir", required=True)
    prcn.add_argument("--task", required=True)

    pvps = sub.add_parser("validate-pool-state")
    pvps.add_argument("--state-file", required=True)
    pvps.add_argument("--require-created-at", action="store_true")

    pea = sub.add_parser("endpoint-anchor")
    pea.add_argument("--backend", required=True)
    pea.add_argument("--target", required=True)
    pea.add_argument("--task", default="")
    pea.add_argument("--require-closeable", action="store_true")
    pea.add_argument("--json", action="store_true")

    prh = sub.add_parser("return-holders-proven")
    prh.add_argument("--dir", required=True)
    prh.add_argument("--label", required=True)
    prh.add_argument("--task", required=True)
    prh.add_argument("--home")
    prh.add_argument("--state-dir")
    prh.add_argument("--project")
    prh.add_argument("--runner-home")
    prh.add_argument("--backend")
    prh.add_argument("--target")
    prh.add_argument("--ancestors")
    prh.add_argument("--owned-file")

    ptr = sub.add_parser("treehouse-return")
    ptr.add_argument("--dir", required=True)
    ptr.add_argument("--cd-dir", required=True)
    ptr.add_argument("--label", required=True)
    ptr.add_argument("--owner", required=True)
    ptr.add_argument("--home")
    ptr.add_argument("--state-dir")
    ptr.add_argument("--project")
    ptr.add_argument("--runner-home")
    ptr.add_argument("--backend")
    ptr.add_argument("--target")
    ptr.add_argument("--ancestors")
    ptr.add_argument("--owned-file")
    ptr.add_argument("--force", action="store_true")
    ptr.add_argument("--no-custody-check", action="store_true")
    ptr.add_argument("--scrub", action="store_true")
    ptr.add_argument("--note-dirty-return", action="store_true")

    ptrv = sub.add_parser("treehouse-reserve")
    ptrv.add_argument("--home", required=True)
    ptrv.add_argument("--state-dir")
    ptrv.add_argument("--project")
    ptrv.add_argument("--slot")
    ptrv.add_argument("--task")
    ptrv.add_argument("--reserve", nargs=4, action="append", metavar=("PROJECT", "SLOT", "TASK", "HOME"))
    ptrv.add_argument("--json", action="store_true")

    pbr = sub.add_parser("bridge")
    pbr.add_argument("--dir", required=True)

    return p


def _cmd_bridge(req_dir: Path, ports: CustodyPorts) -> int:
    """Serve repeated custody subcommands inside one Python process over FIFOs + files in req_dir."""
    saved_cwd = "/"
    with contextlib.suppress(OSError):
        os.chdir("/")
    (req_dir / "listening").write_text(f"{os.getpid()}\n", encoding="utf-8")
    in_fifo = req_dir / "in"
    out_fifo = req_dir / "out"
    with open(in_fifo, "r", encoding="utf-8") as ctrl_in, open(out_fifo, "w", encoding="utf-8", buffering=1) as ctrl_out:
        for line in ctrl_in:
            token = line.strip()
            if not token:
                continue
            if token == "quit":
                return 0
            args_raw = (req_dir / "args").read_bytes()
            raw_parts = args_raw.split(b"\0")
            if raw_parts and raw_parts[-1] == b"":
                raw_parts = raw_parts[:-1]
            req_argv = [x.decode("utf-8", errors="surrogateescape") for x in raw_parts]
            saved_env = os.environ.copy()
            env_file = req_dir / "env"
            if env_file.is_file():
                for pair in env_file.read_bytes().split(b"\0"):
                    if not pair or b"=" not in pair:
                        continue
                    k_b, v_b = pair.split(b"=", 1)
                    k_s = k_b.decode("utf-8", errors="surrogateescape")
                    v_s = v_b.decode("utf-8", errors="surrogateescape")
                    os.environ[k_s] = v_s
            cwd_file = req_dir / "cwd"
            req_cwd = cwd_file.read_text(encoding="utf-8", errors="surrogateescape").strip() if cwd_file.is_file() else ""
            if req_cwd and Path(req_cwd).is_dir():
                with contextlib.suppress(OSError):
                    os.chdir(req_cwd)
            orig_in, orig_out, orig_err = sys.stdin, sys.stdout, sys.stderr
            rc = 1
            try:
                with (
                    open(req_dir / "stdin", "rb") as bin_in,
                    open(req_dir / "res.out", "wb") as bin_out,
                    open(req_dir / "res.err", "wb") as bin_err,
                ):
                    tin = io.TextIOWrapper(bin_in, encoding="utf-8", errors="surrogateescape")
                    tout = io.TextIOWrapper(bin_out, encoding="utf-8", errors="surrogateescape", write_through=True)
                    terr = io.TextIOWrapper(bin_err, encoding="utf-8", errors="surrogateescape", write_through=True)
                    sys.stdin = tin
                    sys.stdout = tout
                    sys.stderr = terr
                    try:
                        rc = main(req_argv, ports=ports)
                    except SystemExit as exc:
                        code = exc.code
                        rc = 0 if code is None else (code if isinstance(code, int) else 1)
                    finally:
                        with contextlib.suppress(OSError, ValueError):
                            tout.flush()
                            terr.flush()
                            tout.detach()
                            terr.detach()
                            tin.detach()
            except Exception as exc:  # pragma: no cover - defensive bridge guard
                with contextlib.suppress(OSError):
                    (req_dir / "res.err").write_text(f"error: bridge dispatch failed: {exc}\n", encoding="utf-8")
                rc = 1
            finally:
                sys.stdin, sys.stdout, sys.stderr = orig_in, orig_out, orig_err
                os.environ.clear()
                os.environ.update(saved_env)
                with contextlib.suppress(OSError):
                    os.chdir(saved_cwd)
            ctrl_out.write(f"{rc}\n")
            ctrl_out.flush()
    return 0


def ps_observation_state(pid: str | int, rc: int, observed: str, diagnostic: str) -> int:
    """Tri-state ps PID observation: 0=live, 1=absent (empty stderr or exact macOS too-large), 2=unknown."""
    pid_s = str(pid)
    if not pid_s or not pid_s.isdigit() or int(pid_s) <= 0:
        return 2
    if rc == 0:
        return 0 if "".join(observed.split()) == pid_s else 2
    if rc == 1:
        if observed:
            return 2
        if diagnostic == "" or diagnostic == f"ps: process id too large: {pid_s}\n":
            return 1
        return 2
    return 2


def main(argv: Sequence[str] | None = None, ports: CustodyPorts | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    eff_ports = ports or CustodyPorts.production()
    try:
        cmd = args.command
        if cmd == "acquire":
            return _cmd_acquire(args, eff_ports)
        if cmd == "classify-pool":
            return _cmd_classify_pool(args, eff_ports)
        if cmd == "repoint":
            return _cmd_repoint(args, eff_ports)
        if cmd == "release-task":
            return _cmd_release_task(args, eff_ports)
        if cmd == "sweep-nested":
            return _cmd_sweep_nested(args, eff_ports)
        if cmd == "return-orphan-slot":
            return _cmd_return_orphan(args, eff_ports)
        if cmd == "prepare-slot-copy":
            return _cmd_prepare_slot_copy(args, eff_ports)
        if cmd == "cleanup-skipped-copies":
            return _cmd_cleanup_skipped_copies(args, eff_ports)
        if cmd == "owes-slot":
            return _cmd_owes_slot(args, eff_ports)
        if cmd == "default-branch":
            print(default_branch(Path(args.repo)))
            return 0
        if cmd == "check-pool-live-copies":
            st_dir = Path(args.state_dir) if args.state_dir else (Path(args.home) / "state")
            for w in pool_slots_hold_no_current_copy(Path(args.home), Path(args.project), st_dir, ports=eff_ports):
                print(w, file=sys.stderr)
            return 0
        if cmd == "pool-slot-currency":
            cached_th = _CachedTreehouse(eff_ports.treehouse)
            statuses: list[str] = []
            for proj_s, slot_s in args.pair:
                cur_res, _ = _pool_slot_currency(cached_th, Path(proj_s), Path(slot_s))
                statuses.append(cur_res)
            print(" ".join(statuses))
            return 0 if all(s == "current" for s in statuses) else 1
        if cmd == "pool-slot-check":
            proj = Path(args.project)
            wt = Path(args.worktree)
            is_slot = is_pool_slot(proj, wt)
            if not args.json:
                return 0 if is_slot else 1
            canon = canonical_dir(wt) or Path(normalize_nonexistent_path(wt))
            state_file = canon.parent.parent / "treehouse-state.json"
            state_val = "absent"
            lease_holder = None
            lease_id = None
            ownership = "none"
            owner_task = None
            owner_home = None
            reason = ""
            known_homes = [Path(kh) for kh in (args.known_home or ())]
            if args.home:
                known_homes.append(Path(args.home))
            if state_file.is_symlink():
                state_val = "corrupt"
                reason = f"Treehouse pool state {state_file} is a symlink"
            elif state_file.is_file():
                try:
                    st = parse_treehouse_state_strict(state_file)
                    s_state, _rows, s_name, s_lh, s_lid = _classify_slot_rows(st, canon, known_homes)
                    state_val = s_state
                    lease_holder = s_lh
                    lease_id = s_lid
                    if s_state == "conflicting":
                        reason = f"has conflicting lease records in Treehouse state {state_file}, including an unleased entry"
                    elif s_state == "recovered":
                        reason = f"is not a Firstmate home and carries Treehouse's recovered-state lease in {state_file}"
                    elif s_state == "unleased":
                        reason = f"is not leased in Treehouse state {state_file}"
                except ValueError as exc:
                    err_s = str(exc)
                    if "escaped entry path for entry" in err_s:
                        state_val = "escaped"
                    elif "relative entry path for entry" in err_s:
                        state_val = "relative"
                    else:
                        state_val = "corrupt"
                    reason = err_s
            home_p = Path(args.home) if args.home else None
            if lease_holder:
                ownership, owner_home, owner_task, _ = parse_lease_holder(lease_holder, this_home=home_p, known_homes=known_homes)
            else:
                lst, ltask, lhome = _read_legacy_slot_owner(canon)
                if lst == "present":
                    owner_task = ltask
                    owner_home = lhome
                    if home_p is not None and lhome:
                        ch = canonical_dir(home_p)
                        lh_d = canonical_dir(lhome)
                        if ch is not None and lh_d is not None and same_path(ch, lh_d):
                            ownership = "this-home"
                        else:
                            ownership = "other-home"
                    elif lhome:
                        ownership = "other-home"
                    else:
                        ownership = "unverified"
                elif lst == "unreadable":
                    ownership = "unverified"
            enc = None if is_slot else _enclosing_pool_slot(proj, wt)
            print(
                json.dumps(
                    {
                        "is_pool_slot": is_slot,
                        "enclosing_slot": str(enc) if enc else "",
                        "state": state_val,
                        "lease_holder": lease_holder,
                        "lease_id": lease_id,
                        "ownership": ownership,
                        "owner_task": owner_task,
                        "owner_home": owner_home,
                        "reason": reason,
                    }
                )
            )
            return 0 if is_slot else 1
        if cmd == "provision-slot":
            proj = Path(args.project)
            wt = Path(args.worktree)
            if not args.require_governed and not eff_ports.governance.is_governed(proj, wt):
                return 2
            owned = tuple(args.owned_path or ())
            _validate_owned_scope(owned)
            att = eff_ports.governance.provision_slot(
                ProvisionSlotSpec(
                    project=proj,
                    copy=wt,
                    task_id=args.task,
                    branch=args.branch,
                    owned_paths=owned,
                    report_path=Path(args.report_path) if args.report_path else None,
                    base_branch=args.base_branch,
                    base_sha=args.base_sha,
                    source_ref=args.source_ref,
                    source_kind=args.source_kind,
                    source_declaration_sha256=args.source_declaration_sha256,
                    source_evidence_sha256=args.source_evidence_sha256,
                    relaunch_primary_allowed=args.relaunch_primary_allowed,
                    prepared_head_file=Path(args.prepared_head_file) if args.prepared_head_file else None,
                )
            )
            if args.json:
                print(json.dumps(_serialize_report_json(att)))
            else:
                print(att.manifest_path or "")
            return 0
        if cmd == "same-repository":
            return 0 if same_repository(Path(args.worktree), Path(args.project)) else 1
        if cmd == "isolated-check":
            ok, reason = isolated_check(Path(args.worktree), Path(args.project))
            if not ok:
                print(reason, file=sys.stderr)
                return 1
            return 0
        if cmd == "prove-landed":
            lv = prove_landed(
                Path(args.project),
                Path(args.worktree),
                pr_url=args.pr,
                branch=args.branch,
                base_branch=args.base_branch,
                delivery_mode=args.mode,
                ports=eff_ports,
                fetch=not args.no_fetch,
                allow_verified_bundle=args.allow_bundle,
                bundle_file=Path(args.bundle_file) if args.bundle_file else None,
                data_dir=Path(args.data_dir) if args.data_dir else None,
                task_id=args.task,
                idle_reap_admission=args.idle_reap_admission,
                actor=args.actor,
            )
            if args.json:
                print(json.dumps(_serialize_report_json(lv)))
            elif lv.landed:
                print(lv.detail)
            else:
                print(lv.detail, file=sys.stderr)
            return 0 if lv.landed else 1
        if cmd == "preservable-ignored":
            for ent in preservable_ignored_entries(Path(args.worktree), mode=args.mode):
                sys.stdout.write(ent + ("\0" if args.nul else "\n"))
            return 0
        if cmd == "keep-edited-wiring":
            kept, notes = keep_edited_wiring(args.harness, Path(args.worktree), Path(args.state_dir), args.task, args.kind)
            for n in notes:
                print(n, file=sys.stderr)
            if kept:
                print(str(kept))
            return 0
        if cmd == "record-wiring":
            record_wiring(args.harness, Path(args.worktree), Path(args.state_dir), args.task, args.kind, merged_settings=args.merged_settings)
            return 0
        if cmd == "merge-kept-settings":
            msg = merge_kept_settings(Path(args.kept), Path(args.active), args.task, Path(args.worktree))
            print(msg, file=sys.stderr)
            return 0
        if cmd == "adopt-check":
            home = Path(args.home)
            st_dir = Path(args.state_dir) if args.state_dir else (home / "state")
            meta = _read_meta(st_dir / f"{args.task}.meta")
            want = _check_slot_adopt(Path(args.project), Path(args.worktree), args.task, args.branch, meta, home, st_dir, wired=args.wired)
            print(json.dumps(want))
            return 0
        if cmd == "retire-slot-manifests":
            # Retire only unowned landed manifests via VernantGovernanceAdapter
            proj = Path(args.project).resolve()
            fstate = Path(args.firstmate_state)
            hstate = Path(args.state_dir) if args.state_dir else None
            try:
                common, durable, legacy = VernantGovernanceAdapter._stores(proj, hstate)
                names = sorted({p.name for d in (durable, legacy) if d.is_dir() for p in d.glob("*.json")})
            except (CustodyUnaskedError, OSError, ValueError) as exc:
                print(
                    f"REFUSED: {exc}; next_step: verify Firstmate landing record and Vernant retirement output",
                    file=sys.stderr,
                )
                fm_guard_event("teardown-unlanded", "deny", rule="landed-work", state_dir=fstate, home=fstate.parent)
                return 1
            failed = False
            for nm in names:
                src = durable / nm if (durable / nm).exists() else legacy / nm
                rec: dict[str, Any] = {}
                try:
                    rec = json.loads(_read_regular_bytes(src).decode("utf-8"))
                    if src.parent != durable and Path(str(rec.get("repo_root") or "")).resolve() != common.parent:
                        continue
                    owner = str(rec.get("owner_id") or "")
                    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", owner):
                        raise ValueError("invalid owner identity")
                    branch = str(rec.get("branch") or "")
                    slot = Path(str(rec.get("worktree_path") or ""))
                    if os.path.lexists(fstate / f"{owner}.meta"):
                        print(f"{nm} owner={owner} slot={slot} landing=LIVE: {owner}.meta is a live Firstmate task record; both copies kept")
                        continue
                    pr_url = _done_pr_for_retire(owner)
                    pr_rec = eff_ports.forge.read_pr(proj, pr_url, branch)
                    if pr_rec is None or not pr_rec.merged:
                        raise ValueError("recorded PR is not MERGED; landing unproven")
                    for sha_chk in (pr_rec.head_sha, pr_rec.merge_commit_sha):
                        if not sha_chk or not SHA_RE.match(sha_chk):
                            raise ValueError("merged PR lacks valid immutable SHAs")
                        if _git(proj, "cat-file", "-e", f"{sha_chk}^{{commit}}").returncode != 0:
                            if not args.apply:
                                raise ValueError("merged PR commit is not present locally; report mode will not fetch")
                            f_r = _git(proj, "fetch", "--quiet", "--no-tags", "origin", sha_chk)
                            if f_r.returncode != 0 or _git(proj, "cat-file", "-e", f"{sha_chk}^{{commit}}").returncode != 0:
                                raise ValueError(f"cannot fetch merged PR commit {sha_chk[:12]}")
                    pr_branch = pr_rec.head_branch or ""
                    if pr_branch != branch:
                        print(
                            f"{nm} owner={owner} slot={slot} landing=MERGED stayed: branch differs "
                            f"(PR head {pr_branch}, record {branch}); both copies kept"
                        )
                        continue
                    out_r = _git(slot, "rev-list", "--count", "HEAD", "--not", "refs/remotes/origin/main")
                    if out_r.returncode != 0:
                        raise ValueError(f"cannot compare {slot} against refs/remotes/origin/main")
                    outside = out_r.stdout.strip()
                    if outside != "0":
                        print(f"{nm} owner={owner} slot={slot} landing=UNLANDED: slot HEAD has {outside} commit(s) outside origin/main; both copies kept")
                        continue
                    print(f"{nm} owner={owner} slot={slot} landing=MERGED recorded_pr={pr_rec.url}")
                    if args.apply:
                        lv = LandedVerdict(True, "merged_pr_ancestor", pr_rec.head_sha, f"merged PR {pr_rec.url}", pr_record=pr_rec)
                        try:
                            eff_ports.governance.retire_slot_manifest(proj, slot, owner, branch, lv, None, state_dir=hstate)
                        except (CustodyRefusal, OSError, ValueError) as exc:
                            msg_r = exc.message if isinstance(exc, CustodyRefusal) else str(exc)
                            print(f"{nm} owner={owner} slot={slot} landing=MERGED retire=REFUSED: {msg_r}")
                            fm_guard_event("teardown-unlanded", "deny", rule="landed-work", task=owner, state_dir=fstate, home=fstate.parent)
                            failed = True
                except (CustodyRefusal, CustodyUnaskedError, OSError, ValueError, KeyError, TypeError) as exc:
                    own_fallback = rec.get("owner_id", "unknown") if isinstance(rec, dict) else "unknown"
                    msg_e = exc.message if isinstance(exc, CustodyRefusal) else str(exc)
                    print(f"{nm} owner={own_fallback} landing=UNPROVEN: {msg_e}")
                    failed = failed or args.apply
            return 1 if failed else 0
        if cmd == "copy-identity":
            gp = Path(args.copy) / ".git"
            try:
                st = os.lstat(gp)
            except OSError:
                return 1
            btime = getattr(st, "st_birthtime", None)
            if btime is None:
                res = subprocess.run(["stat", "-c", "%i:%W", str(gp)], capture_output=True, text=True, check=False)
                if res.returncode == 0 and re.fullmatch(r"\d+:\d+", res.stdout.strip()):
                    print(res.stdout.strip())
                    return 0
                btime = int(st.st_mtime)
            print(f"{st.st_ino}:{int(btime)}")
            return 0
        if cmd == "path-gone":
            try:
                os.lstat(args.path)
                return 1
            except (FileNotFoundError, NotADirectoryError):
                return 0
            except OSError:
                return 2
        if cmd == "canonical-dir":
            c = canonical_dir(args.path)
            if c is None:
                return 1
            print(str(c))
            return 0
        if cmd == "record-paths":
            mp = Path(args.meta)
            meta_d = _read_meta(mp)
            for k in ("worktree", "home"):
                if meta_d.get(k):
                    print(f"{k} {meta_d[k]}")
            for pval in _read_meta_list(mp, "prior_worktree"):
                print(f"prior_worktree {pval}")
            return 0
        if cmd == "list-nested":
            clone_c = canonical_dir(args.clone)
            if clone_c is None:
                return 1
            try:
                copies = _find_registered_nested_copies(clone_c)
            except CustodyUnaskedError as exc:
                unreg = getattr(exc, "registration_path", "")
                if args.report_unreadable and unreg:
                    sys.stdout.write(f"UNREADABLE:{unreg}.")
                return 1
            if args.json:
                print(json.dumps([str(p) for p in copies]))
            else:
                for p in copies:
                    print(str(p))
            return 0
        if cmd == "content-in-default":
            wt = Path(args.worktree)
            proj = Path(args.project)
            def_br = default_branch(proj)
            if _git(wt, "remote", "get-url", "origin").returncode == 0:
                if not args.no_fetch:
                    f_res = _git(wt, "fetch", "--quiet", "origin", f"+refs/heads/{def_br}:refs/remotes/origin/{def_br}")
                    if f_res.returncode != 0:
                        return 1
                ref = f"refs/remotes/origin/{def_br}"
            elif _git(wt, "rev-parse", "--quiet", "--verify", f"refs/heads/{def_br}").returncode == 0:
                ref = f"refs/heads/{def_br}"
            else:
                return 1
            ok, _, _ = _prove_content_in_default(wt, ref, args.head)
            return 0 if ok else 1
        if cmd == "launcher-state":
            pid_s = args.pid
            if not pid_s.isdigit() or int(pid_s) <= 0:
                return 2
            rc_ps, out_ps, err_ps = _ps_or_proc_info(["-p", pid_s, "-o", "pid="], ["alive", pid_s])
            if err_ps == "" and out_ps.strip() in ("alive", "dead"):
                return 0 if out_ps.strip() == "alive" else 1
            return ps_observation_state(pid_s, rc_ps, out_ps, err_ps)
        if cmd == "other-record":
            st_dir = Path(args.state_dir)
            eff_home = Path(args.home) if args.home else st_dir.parent
            target = canonical_dir(args.copy)
            if target is None:
                return 1
            inv = enumerate_local_homes(eff_home, st_dir, tolerant=False)
            if not inv.complete:
                print(f"REFUSED: {'; '.join(inv.notes)}; nothing was changed", file=sys.stderr)
                return 2
            deadline = time.monotonic() + args.scan_limit if args.scan_limit > 0 else 0.0
            rec_meta = Path(args.record_meta) if args.record_meta else None
            skips = [Path(s) for s in (args.skip or ())]
            ret_prior_meta = Path(args.released_prior_retiring) if args.released_prior_retiring else None
            for _hdir, tid, mp, _fields in inv.records:
                if deadline and time.monotonic() >= deadline:
                    return 3
                if rec_meta and mp.name == rec_meta.name and same_path(mp, rec_meta):
                    continue
                if any(mp.name == sk.name and same_path(mp, sk) for sk in skips):
                    continue
                if not os.access(mp, os.R_OK):
                    print(f"REFUSED: task record {mp} cannot be read, so no other holder of {args.copy} is proved absent; nothing was changed", file=sys.stderr)
                    return 2
                md = _read_meta(mp)
                pairs: list[tuple[str, str]] = []
                for k in ("worktree", "home"):
                    if md.get(k):
                        pairs.append((k, md[k]))
                for pv in _read_meta_list(mp, "prior_worktree"):
                    pairs.append(("prior_worktree", pv))
                for fld, opath in pairs:
                    oreal = canonical_dir(opath)
                    if oreal is None or not paths_overlap(oreal, target):
                        continue
                    if _is_secondmate_ancestor_current(mp, md, st_dir, fld, oreal, target):
                        continue
                    if fld == "prior_worktree" and ret_prior_meta is not None:
                        rel_st = _is_prior_root_released(mp, md, oreal, target, ret_prior_meta, inv, deadline)
                        if rel_st == "timeout":
                            return 3
                        if rel_st == "released":
                            continue
                    print(f"{tid}\t{fld}")
                    return 0
            return 1
        if cmd == "vernant-lock":
            cp = Path(args.copy)
            lk_kind, lk_pid, lk_file = _read_vernant_creation_lock(cp)
            lk_text = ""
            lk_sha = ""
            if lk_file and lk_file.is_file() and not lk_file.is_symlink():
                with contextlib.suppress(OSError):
                    raw_b = lk_file.read_bytes()
                    lk_sha = hashlib.sha256(raw_b).hexdigest()
                    lk_text = raw_b.decode("utf-8", errors="replace").splitlines()[0] if raw_b else ""
            out_v = {
                "kind": lk_kind,
                "pid": lk_pid,
                "lock_file": str(lk_file) if lk_file else None,
                "reason": lk_text,
                "sha256": lk_sha,
            }
            if args.json:
                print(json.dumps(out_v))
            else:
                print(f"{lk_kind}\t{lk_pid or ''}\t{lk_file or ''}\t{lk_sha}")
            return 0
        if cmd == "sha256":
            if args.file:
                data_b = Path(args.file).read_bytes()
            else:
                data_b = sys.stdin.buffer.read()
            print(hashlib.sha256(data_b).hexdigest())
            return 0
        if cmd == "regenerable-ignored":
            for ent in _regenerable_ignored_entries(Path(args.worktree)):
                sys.stdout.write(ent + ("\0" if args.nul else "\n"))
            return 0
        if cmd == "preserve-ignored":
            cp = canonical_dir(args.copy) or Path(args.copy)
            entries = preservable_ignored_entries(cp, mode=args.mode)
            if not entries:
                return 0
            dest = _preserve_ignored_safe(
                cp,
                Path(args.dest_parent),
                entries,
                hash_len=64,
                run_dir=Path(args.run_dir) if args.run_dir else None,
                verify_against_source=False,
            )
            print(str(dest))
            return 0
        if cmd == "closeout":
            cl = Path(args.clone)
            cp = Path(args.copy)
            if args.execute:
                co = eff_ports.governance.execute_closeout(cl, cp)
                if args.json:
                    print(json.dumps(_serialize_report_json(co)))
                elif co.detail:
                    print(co.detail)
                if co.retained:
                    return 3
                return 0 if co.released else 1
            pl = eff_ports.governance.plan_closeout(cl, cp, timeout_secs=args.timeout)
            if args.json:
                print(json.dumps(_serialize_report_json(pl)))
            else:
                print(json.dumps(pl.raw))
            return 0 if pl.eligible or pl.retains_tree else 1
        if cmd == "drift-report":
            _slot_drift_report(
                Path(args.worktree),
                args.task,
                args.branch,
                args.base_sha,
                tuple(args.owned_path or ()),
                state_dir=Path(args.state_dir) if args.state_dir else None,
                emit_stderr=not args.silent,
            )
            return 0
        if cmd == "check-relaunch-slot":
            eff_home = Path(args.home)
            eff_state = Path(args.state_dir) if args.state_dir else Path(os.environ.get("FM_STATE_OVERRIDE") or (eff_home / "state"))
            proj = Path(args.project)
            wt = Path(args.worktree)
            mp = eff_state / f"{args.task}.meta"
            meta = _read_meta(mp) if mp.is_file() else {}
            branch = args.branch or meta.get("branch") or f"fm/{args.task}"
            scope = tuple(args.owned_path) if args.owned_path else tuple(_read_meta_list(mp, "slot_owned_path"))
            if args.adopt:
                want = _check_slot_adopt(proj, wt, args.task, branch, meta, eff_home, eff_state, relocating=args.relocating, wired=args.wired)
                if not scope and isinstance(want.get("owned_paths"), list):
                    scope = tuple(str(x) for x in want["owned_paths"])
                base_sha = meta.get("slot_base_sha") or str(want.get("base_sha") or "")
                if not args.wired:
                    _slot_drift_report(wt, args.task, branch, base_sha, scope, state_dir=eff_state, emit_stderr=True)
                if args.json:
                    print(json.dumps({"route": "adopt", "base_sha": base_sha, "owned_paths": list(scope), "want": want}))
                return 0
            _validate_owned_scope(scope)
            if not args.relocating:
                cust_ok, cust_r, cust_d = _check_slot_custody(proj, wt, args.task, eff_home, eff_state)
                if not cust_ok:
                    # fm-guard: slot-owner-claim
                    raise CustodyRefusal(
                        "slot-owner-claim",
                        cust_r,
                        f"slot provisioning refused: {cust_r}: {cust_d}; its assigned copy {wt} is held by another record or claim; preserve and reconcile it first; the running agent was not stopped",
                    )
            _foresee_refusals(proj, wt, args.task, branch, meta, scope, state_dir=eff_state)
            if args.json:
                print(json.dumps({"route": "provision"}))
            return 0
        if cmd == "wiring-free":
            _wiring_free_for_relocation(Path(args.worktree), Path(args.state_dir), args.task)
            return 0
        if cmd == "validate-scope":
            _validate_owned_scope(tuple(args.owned_path or ()))
            return 0
        if cmd == "mark-retained-closed":
            mark_retained_closed(Path(args.data_dir), args.task, tuple(args.retained or ()))
            return 0
        if cmd == "retained-closed-note":
            note = retained_closed_note(Path(args.meta), Path(args.state_dir), Path(args.data_dir), args.task)
            if note:
                print(note, file=sys.stderr)
                return 0
            return 1
        if cmd == "validate-pool-state":
            parse_treehouse_state_strict(Path(args.state_file), require_created_at=args.require_created_at)
            return 0
        if cmd == "endpoint-anchor":
            anc = eff_ports.runtime.endpoint_anchor(args.backend, args.target)
            if args.require_closeable and anc.state not in ("proven", "absent", "noreader"):
                tid_lbl = args.task or "task"
                msg_ec = (
                    f"REFUSED: cannot prove {args.backend} endpoint {args.target} belongs unambiguously to {tid_lbl} "
                    f"({anc.state}{f': {anc.note}' if anc.note else ''}); endpoint was not closed and every durable task record is retained."
                )
                # fm-guard: teardown-process-reap-custody
                raise CustodyRefusal(
                    "teardown-process-reap-custody",
                    "endpoint-anchor-unproved",
                    msg_ec,
                    raw_verbatim=msg_ec,
                )
            if args.json:
                print(json.dumps(_serialize_report_json(anc)))
            else:
                print(f"{anc.state}\t{anc.shell_pid or ''}\t{anc.birth_identity or ''}\t{anc.note}")
            return 0
        if cmd == "return-holders-proven":
            return _cmd_return_holders_proven(args, eff_ports)
        if cmd == "treehouse-return":
            return _cmd_treehouse_return_bridge(args, eff_ports)
        if cmd == "treehouse-reserve":
            return _cmd_treehouse_reserve_bridge(args, eff_ports)
        if cmd == "bridge":
            return _cmd_bridge(Path(args.dir), eff_ports)
    except CustodyRefusal as exc:
        print(exc.formatted(), file=sys.stderr)
        return exc.exit_code
    except (CustodyUnaskedError, ValueError, OSError) as exc:
        print(f"error: {fm_refuse_text(str(exc))}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
