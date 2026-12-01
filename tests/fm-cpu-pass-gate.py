#!/usr/bin/env python3
"""Launch-gate mapping, hold-bound, signal, and wake-spill proofs via FixtureTelemetry."""
from __future__ import annotations

import json
import math
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fm_cpu_pass_fixture import (  # noqa: E402
    GIB,
    PEAKS_BYTES,
    cleanup,
    finish,
    launch,
    live_entries,
    make_case,
    no_retry_phrase,
    pending,
    python,
    repo,
    root,
    run_to_exit,
    update_fixture,
    wait_for,
    wakes,
)

agent_script = root / "agent.py"
agent_script.write_text(
    "import json, os, pathlib, signal, sys, time\n"
    "folder, run = pathlib.Path(os.environ['CASE_FOLDER']), sys.argv[1]\n"
    "mode = os.environ.get('CASE_AGENT', 'exit-0')\n"
    "term_default = signal.getsignal(signal.SIGTERM) == signal.SIG_DFL\n"
    "if mode == 'trap':\n"
    "    signal.signal(signal.SIGTERM, lambda *_: (folder / (run + '.got-term')).touch() or sys.exit(0))\n"
    "(folder / (run + '.agent')).write_text(json.dumps({\n"
    "    'pid': os.getpid(), 'cwd': os.getcwd(), 'argv': sys.argv[2:], 'term_default': term_default,\n"
    "    'stdin': sys.stdin.read() if mode == 'exit-0' else ''\n"
    "}))\n"
    "if mode.startswith('exit-'): sys.exit(int(mode[5:]))\n"
    "while not (folder / (run + '.release')).exists(): time.sleep(0.025)\n",
    encoding="utf-8",
)


def make_gate_case(
    name: str,
    *,
    available_bytes: int = 40 * GIB,
    runs: tuple[tuple[str, str | None, str | None], ...] = (("x", "ci", "running"),),
    timeout_secs: float = 14400.0,
    ci_ms: tuple[int, ...] = (1000,),
    real_sleep: bool = True,
) -> tuple[Path, Path, dict[str, str]]:
    folder, fx, env = make_case(name, measured=True, available_bytes=available_bytes, real_sleep=real_sleep)
    now_ts = float(json.loads(fx.read_text(encoding="utf-8"))["now"])
    now_int = int(now_ts)
    round_start_int = int(math.ceil(now_ts))
    run_rows = []
    open_steps = {}
    inv_rows = [
        {
            "rowid": idx + 1,
            "run_id": "old",
            "step_name": "ci",
            "exit_status": "ok",
            "duration_ms": ms,
            "started_at": now_int - 990,
            "completed_at": now_int - 990 + max(1, ms // 1000),
        }
        for idx, ms in enumerate(ci_ms)
    ]
    for r_id, step_name, step_status in runs:
        wt = folder / f"wt-{r_id}"
        wt.mkdir(exist_ok=True)
        run_rows.append(
            {
                "id": r_id,
                "repo_id": "repo",
                "branch": f"fm/{r_id}",
                "status": "running",
                "counted": True,
                "worktree_dir": str(wt),
                "created_at": now_int - 500,
            }
        )
        if step_name is not None and step_status is not None:
            open_steps[r_id] = {"step_name": step_name, "status": step_status, "agent_pid": None, "round_started_at": round_start_int}
        if step_name == "ci":
            key = f"proof-{r_id}"
            inv_rows.append(
                {
                    "rowid": len(inv_rows) + 1,
                    "run_id": r_id,
                    "step_name": "ci",
                    "session_key": key,
                    "agent": "claude",
                    "exit_status": "proof",
                    "started_at": 1,
                    "completed_at": 2,
                    "duration_ms": 1,
                }
            )
            (folder / "pool" / f"attempt-proof-{r_id}.json").write_text(
                json.dumps(
                    {
                        "id": f"proof-{r_id}",
                        "run": r_id,
                        "repo": "repo",
                        "step": "ci",
                        "reserves": True,
                        "t0_us": 1,
                        "root": [1, 0],
                        "gate": None,
                        "watcher": None,
                        "coalition": None,
                        "session_key": key,
                        "members": [],
                        "ended_us": 1,
                    }
                ),
                encoding="utf-8",
            )

    def _apply(d: dict[str, object]) -> None:
        rs = d["run_state"]  # type: ignore[assignment]
        rs["runs"] = run_rows  # type: ignore[index]
        rs["open_steps"] = open_steps  # type: ignore[index]
        rs["invocations"] = inv_rows  # type: ignore[index]
        rs["calibration_peaks"] = PEAKS_BYTES  # type: ignore[index]
        rs["agent_timeout_secs"] = timeout_secs  # type: ignore[index]

    update_fixture(fx, _apply)
    return folder, fx, env


def run_gate(
    folder: Path,
    env: dict[str, str],
    run_id: str,
    *,
    mode: str = "wait",
    stdin: bytes = b"",
    cwd: Path | None = None,
    log_name: str | None = None,
) -> tuple[subprocess.Popen[bytes], Path]:
    log = folder / (log_name or f"gate-{run_id}")
    out = open(str(log) + ".stdout", "wb")
    err = open(str(log) + ".stderr", "wb")
    cmd = ["bash", str(repo / "bin" / "fm-cpu-pass.sh"), "launch-gate", "--", python, str(agent_script), run_id, "-p", "--flag"]
    child = subprocess.Popen(
        cmd,
        env=dict(env, CASE_AGENT=mode),
        stdin=subprocess.PIPE,
        stdout=out,
        stderr=err,
        cwd=str(cwd or (folder / f"wt-{run_id}")),
        start_new_session=True,
    )
    out.close()
    err.close()
    assert child.stdin is not None
    child.stdin.write(stdin)
    child.stdin.close()
    return child, log


def test_mapping_step_and_wake_spill_refusals() -> None:
    folder, fx, env = make_gate_case("gate-map")
    # 1. Mapped CI run with room is admitted and passes stdin/argv/cwd cleanly
    c_ok, log_ok = run_gate(folder, env, "x", mode="exit-0", stdin=b"prompt text")
    finish(c_ok, 0)
    info = json.loads((folder / "x.agent").read_text(encoding="utf-8"))
    assert info["stdin"] == "prompt text" and info["argv"] == ["-p", "--flag"]

    # 2. Three mapping refusals: unmapped, ambiguous, unreadable DB -> exit 75, durable wake, zero retry phrases
    elsewhere = folder / "elsewhere"
    elsewhere.mkdir()
    c_unmap, log_unmap = run_gate(folder, env, "nowhere", mode="exit-0", cwd=elsewhere, log_name="unmapped")
    finish(c_unmap, 75)
    err_unmap = Path(str(log_unmap) + ".stderr").read_text(encoding="utf-8")
    assert "launch-gate refused: unmapped worktree" in err_unmap and not (folder / "nowhere.agent").exists()
    no_retry_phrase(err_unmap)

    update_fixture(
        fx,
        lambda d: d["run_state"]["runs"].append(
            {"id": "twin", "repo_id": "repo", "status": "completed", "counted": False, "worktree_dir": str(folder / "wt-x")}
        ),
    )
    c_amb, log_amb = run_gate(folder, env, "x", mode="exit-0", log_name="ambiguous")
    finish(c_amb, 75)
    err_amb = Path(str(log_amb) + ".stderr").read_text(encoding="utf-8")
    assert "launch-gate refused: ambiguous worktree" in err_amb
    no_retry_phrase(err_amb)

    update_fixture(fx, lambda d: d.__setitem__("unreadable_error", "database missing"))
    c_unr, log_unr = run_gate(folder, env, "x", mode="exit-0", log_name="unreadable")
    finish(c_unr, 75)
    err_unr = Path(str(log_unr) + ".stderr").read_text(encoding="utf-8")
    assert "launch-gate refused: run database unreadable" in err_unr
    no_retry_phrase(err_unr)

    q_text = wakes(folder)
    for cause in ("unmapped worktree", "ambiguous worktree", "run database unreadable"):
        assert cause in q_text and "next action: " in q_text, (cause, q_text)

    # 3. Held legacy wake lock does not block store append, and store write contention stays non-blocking (--no-wait)
    update_fixture(fx, lambda d: d.pop("unreadable_error", None))
    holder = launch(
        [
            "bash",
            "-c",
            '. "$1" && fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" && touch "$2" && sleep 300',
            "bash",
            str(repo / "bin" / "fm-wake-lib.sh"),
            str(folder / "q-held"),
        ],
        env,
        folder / "q-holder",
    )
    wait_for(lambda: (folder / "q-held").exists(), "wake queue lock held")
    c_held_lock, _ = run_gate(folder, env, "nowhere", mode="exit-0", cwd=elsewhere, log_name="held-lock")
    finish(c_held_lock, 75)
    assert not list((folder / "fmhome" / "state").glob(".wake-spill.[0-9]*"))
    assert "unmapped worktree" in wakes(folder)
    os.killpg(holder.pid, signal.SIGKILL)
    holder.wait()

    db_holder = launch(
        [
            python,
            "-c",
            "import pathlib, sqlite3, sys, time\n"
            "conn = sqlite3.connect(sys.argv[1], isolation_level=None)\n"
            "conn.execute('BEGIN EXCLUSIVE')\n"
            "pathlib.Path(sys.argv[2]).touch()\n"
            "time.sleep(300)\n",
            str(folder / "fmhome" / "state" / "supervision.sqlite"),
            str(folder / "db-held"),
        ],
        env,
        folder / "db-holder",
    )
    wait_for(lambda: (folder / "db-held").exists(), "supervision store lock held")
    c_db_lock, _ = run_gate(folder, env, "nowhere", mode="exit-0", cwd=elsewhere, log_name="db-locked")
    finish(c_db_lock, 75)
    os.killpg(db_holder.pid, signal.SIGKILL)
    db_holder.wait()

    # 4. Without kernel process facts a fitting mapped ci launch refuses and its agent never runs
    f_nk, fx_nk, e_nk = make_gate_case("gate-no-kernel-facts")
    update_fixture(
        fx_nk,
        lambda d: d["host"].__setitem__("proc_table_error", "no kernel process identity and coalition facts on this platform"),
    )
    c_nk, l_nk = run_gate(f_nk, e_nk, "x", mode="exit-0")
    finish(c_nk, 75)
    err_nk = Path(str(l_nk) + ".stderr").read_text(encoding="utf-8")
    assert "launch-gate refused: process facts unreadable: run x" in err_nk and not (f_nk / "x.agent").exists(), err_nk
    no_retry_phrase(err_nk)
    assert "process facts unreadable" in wakes(f_nk), wakes(f_nk)

    # 5. Unestablished open step refuses with 75
    f_step, _, e_step = make_gate_case("gate-unknown-step", runs=(("x", "frobnicate", "running"),))
    c_st, l_st = run_gate(f_step, e_step, "x", mode="exit-0")
    finish(c_st, 75)
    err_st = Path(str(l_st) + ".stderr").read_text(encoding="utf-8")
    assert "step not established: unrecognized step 'frobnicate'" in err_st
    no_retry_phrase(err_st)


def test_passthrough_signals_hold_and_bound() -> None:
    # Non-CI counted step ('review') passes through silently even on low memory
    f_scope, _, e_scope = make_gate_case("gate-scope", available_bytes=GIB, runs=(("x", "review", "fixing"),))
    c_sc, l_sc = run_gate(f_scope, e_scope, "x", mode="exit-0")
    finish(c_sc, 0)
    assert Path(str(l_sc) + ".stderr").read_text(encoding="utf-8") == ""
    assert (f_scope / "x.agent").exists()

    # SIGTERM forwarding and exit codes
    f_sig, _, e_sig = make_gate_case("gate-sig")
    c_sig, _ = run_gate(f_sig, e_sig, "x", mode="trap")
    wait_for(lambda: (f_sig / "x.agent").exists(), "agent started for SIGTERM")
    os.kill(c_sig.pid, signal.SIGTERM)
    finish(c_sig, 0)
    assert (f_sig / "x.got-term").exists()

    for missing, code in ((str(f_sig / "no-such-bin"), 127), (str(f_sig / "wt-x"), 126)):
        r_m = run_to_exit(
            ["bash", str(repo / "bin" / "fm-cpu-pass.sh"), "launch-gate", "--", missing],
            f"missing {code}",
            env=e_sig,
            cwd=f_sig / "wt-x",
            capture_output=True,
            text=True,
        )
        assert r_m.returncode == code, (r_m.returncode, code, r_m.stderr)

    # Hold for capacity, then admit when memory frees
    f_hold, fx_hold, e_hold = make_gate_case(
        "gate-hold",
        available_bytes=GIB,
        runs=(("x", "ci", "running"), ("y", "review", "running")),
    )
    c_h, _ = run_gate(f_hold, e_hold, "x", mode="exit-0")
    pending(f_hold, 1)
    wait_for(lambda: "held for capacity" in wakes(f_hold), "hold wake recorded", child=c_h)
    assert not (f_hold / "x.agent").exists()
    update_fixture(fx_hold, lambda d: d["host"].__setitem__("avail_bytes", 40 * GIB))
    finish(c_h, 0)
    assert (f_hold / "x.agent").exists()
    assert "admitted after" in wakes(f_hold)

    # Hold bound reached -> exit 75, agent never starts, zero retry phrases
    f_bnd, _, e_bnd = make_gate_case(
        "gate-bound",
        available_bytes=GIB,
        runs=(("x", "ci", "running"), ("y", "review", "running")),
        timeout_secs=3.0,
        ci_ms=(500, 1000),
        real_sleep=False,
    )
    c_b, l_b = run_gate(f_bnd, e_bnd, "x", mode="exit-0")
    finish(c_b, 75)
    err_b = Path(str(l_b) + ".stderr").read_text(encoding="utf-8")
    assert not (f_bnd / "x.agent").exists()
    assert re.search(r"launch-gate refused: hold bound reached: run x; hold_bound=2s budget=3s", err_b), err_b
    no_retry_phrase(err_b)
    assert "refused: hold bound reached" in wakes(f_bnd)
    assert live_entries(f_bnd) == 0


try:
    test_mapping_step_and_wake_spill_refusals()
    test_passthrough_signals_hold_and_bound()
    print(json.dumps({"result": "pass", "artifacts": str(root)}), flush=True)
finally:
    cleanup()
