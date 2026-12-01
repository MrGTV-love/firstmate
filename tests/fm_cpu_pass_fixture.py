#!/usr/bin/env python3
"""Shared FixtureTelemetry subprocess helpers for fm-cpu-pass-admission.py and fm-cpu-pass-gate.py."""
from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
parent = Path(sys.argv[2]).resolve()
python = sys.argv[3] if len(sys.argv) > 3 else sys.executable

parent.mkdir(parents=True, exist_ok=True)
root = Path(tempfile.mkdtemp(prefix="admission-fixture-", dir=str(parent)))
cli = ["bash", str(repo / "bin" / "fm-cpu-pass.sh")]

GIB = 2**30
PEAKS_GIB = (0.02, 0.1, 0.69, 0.75, 0.79, 0.8, 0.82, 0.96, 1.0, 3.0, 4.0, 5.8, 8.0)
PEAKS_BYTES = [int(p * GIB) for p in PEAKS_GIB]
HANG_BACKSTOP_SECS = 120

base_env = dict(os.environ, FM_DURATION_FILE="off", FM_CPU_PASS_ALLOW_TEST_FIXTURE="1")
base_env.pop("FM_CPU_PASS_HELD", None)
base_env.pop("FM_CPU_PASS_TOKENS", None)

children: list[subprocess.Popen[bytes]] = []
records: list[dict[str, object]] = []

retry_needles = [
    "overloaded_error",
    '"type":"overloaded"',
    "rate_limit_error",
    "rate_limited",
    "service_unavailable",
    "connection refused",
    "connection reset",
    "i/o timeout",
    "no such host",
    "temporary failure in name resolution",
    "tls handshake",
    "unexpected eof",
    "ended its turn with prose",
    "declaring permissions",
    "invalid tool call",
    "invalid character '<' after top-level value",
    "split bare json objects could not be fused into one valid object",
    "freeusagelimit",
    "free usage limit",
    "free_usage_limit",
    "insufficient quota",
    "insufficient_quota",
    "exceeded your current quota",
    "quota exceeded",
    "quota_exhausted",
    "usage_limit_reached",
    "usage limit has been reached",
]


def write_json_atomic(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(payload), encoding="utf-8")
    tmp.replace(path)


def activate_pool(folder: Path, at: int | None = None) -> None:
    pool = folder / "pool"
    pool.mkdir(parents=True, exist_ok=True)
    ts = int(time.time()) - 900 if at is None else at
    write_json_atomic(pool / "gate-activation.json", {"activated_at": ts, "gate_sha256": "0" * 64})


def make_case(
    name: str,
    *,
    cores: int = 18,
    running: int = 0,
    measured: bool = False,
    available_bytes: int = 40 * GIB,
    activated: bool = True,
    pressure: int = 1,
    defer_reasons: tuple[str, ...] = (),
    unreadable_error: str | None = None,
    real_sleep: bool = True,
) -> tuple[Path, Path, dict[str, str]]:
    folder = root / name
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "fmhome" / "state").mkdir(parents=True, exist_ok=True)
    now_ts = time.time()
    now_int = int(now_ts)
    if activated:
        activate_pool(folder, at=now_int - 900)

    runs = [
        {
            "id": f"baseline-{i}",
            "repo_id": "repo",
            "branch": f"fm/b-{i}",
            "status": "running",
            "counted": True,
            "created_at": now_int - 500,
        }
        for i in range(running)
    ]
    open_steps = {
        f"baseline-{i}": {"step_name": "review", "status": "running", "agent_pid": None, "round_started_at": now_int - 500}
        for i in range(running)
    }
    fx_path = folder / "telemetry.json"
    cfg: dict[str, object] = {
        "now": now_ts,
        "real_sleep": real_sleep,
        "include_live_processes": True,
        "fm_home": str(folder / "fmhome"),
        "run_state": {
            "runs": runs,
            "open_steps": open_steps,
            "invocations": [],
            "repos": {},
            "calibration_peaks": PEAKS_BYTES if measured else [],
            "active_term_bytes": GIB if measured else None,
            "agent_timeout_secs": 1800.0,
        },
        "host": {
            "avail_bytes": available_bytes,
            "total_bytes": 128 * GIB,
            "pressure_level": pressure,
            "cpu_count": cores,
            "processes": [],
            "run_rss": {},
            "defer_reasons": list(defer_reasons),
        },
    }
    if unreadable_error is not None:
        cfg["unreadable_error"] = unreadable_error
    write_json_atomic(fx_path, cfg)

    env = dict(
        base_env,
        FM_CPU_POOL_DIR=str(folder / "pool"),
        FM_CPU_PASS_TEST_CPUS=str(cores),
        FM_PIPELINE_ADMISSION_FIXTURE=str(fx_path),
        FM_HOME=str(folder / "fmhome"),
        HOME=str(folder),
        CASE_FOLDER=str(folder),
    )
    return folder, fx_path, env


def update_fixture(fx_path: Path, mutator) -> None:
    data = json.loads(fx_path.read_text(encoding="utf-8"))
    mutator(data)
    write_json_atomic(fx_path, data)


def launch(command: list[str], env: dict[str, str], log: Path, cwd: Path | None = None) -> subprocess.Popen[bytes]:
    out = open(str(log) + ".stdout", "wb")
    err = open(str(log) + ".stderr", "wb")
    child = subprocess.Popen(
        command,
        env=env,
        stdout=out,
        stderr=err,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
        cwd=None if cwd is None else str(cwd),
    )
    out.close()
    err.close()
    children.append(child)
    records.append({"command": command, "stdout": str(log) + ".stdout", "stderr": str(log) + ".stderr"})
    return child


def wait_for(predicate, description: str, child: subprocess.Popen[bytes] | None = None) -> None:
    began = time.monotonic()
    while not predicate():
        if child is not None and child.poll() is not None and not predicate():
            raise AssertionError(f"pid {child.pid} exited with {child.returncode} before {description}")
        if time.monotonic() - began >= HANG_BACKSTOP_SECS:
            raise AssertionError(f"timed out after {HANG_BACKSTOP_SECS}s waiting for {description}")
        time.sleep(0.025)


def finish(child: subprocess.Popen[bytes], expected_code: int = 0) -> None:
    actual = child.wait(timeout=HANG_BACKSTOP_SECS)
    assert actual == expected_code, (actual, expected_code, records[-3:])


def run_to_exit(command: list[str], description: str, **kwargs):
    try:
        return subprocess.run(command, timeout=HANG_BACKSTOP_SECS, **kwargs)
    except subprocess.TimeoutExpired as exc:
        raise AssertionError(f"timed out running {description}") from exc


def live_entries(folder: Path, pattern: str = "pipeline-waiter-*.lock") -> int:
    import fcntl

    pool = folder / "pool"
    if not pool.is_dir():
        return 0
    live = 0
    for p in pool.glob(pattern):
        try:
            fd = os.open(str(p), os.O_RDONLY)
        except FileNotFoundError:
            continue
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            live += 1
        finally:
            os.close(fd)
    return live


def pending(folder: Path, count: int) -> None:
    wait_for(lambda: live_entries(folder) == count, f"{count} registered waiters")


def wakes(folder: Path) -> str:
    store = Path(__file__).resolve().parents[1] / "bin/fm_supervision_store.py"
    return subprocess.check_output(
        ["python3", str(store), "wake", "list", "--readonly", "--state", str(folder / "fmhome" / "state")],
        text=True,
    )


def no_retry_phrase(text: str) -> None:
    lowered = text.lower()
    assert not [n for n in retry_needles if n in lowered] and not re.search(r"\b(429|503|529)\b", lowered), text


def cleanup() -> None:
    for child in children:
        if child.poll() is None:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except OSError:
                pass
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
