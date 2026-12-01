#!/usr/bin/env python3
"""Pipeline-start, mem-guard priority, disk-floor, and descriptor hygiene tests via FixtureTelemetry."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fm_cpu_pass_fixture import (  # noqa: E402
    GIB,
    PEAKS_BYTES,
    cli,
    cleanup,
    finish,
    launch,
    live_entries,
    make_case,
    pending,
    python,
    repo,
    root,
    run_to_exit,
    update_fixture,
    wait_for,
)


def test_mem_guard_priority_and_disk_floor() -> None:
    guard = ["bash", str(repo / "bin" / "fm-mem-guard.sh"), "run"]
    fake_df = repo / "tests" / "assets" / "fake-bin"

    # 1. Disk floor < 20 GiB refuses with 75 on both fm-mem-guard.sh run and pipeline-start
    folder, fx, env = make_case("disk-floor-refusal")
    disk_log = folder / "df.log"
    low_env = dict(
        env,
        FM_STATE_OVERRIDE=str(folder / "fmhome" / "state"),
        PATH=f"{fake_df}{os.pathsep}{env['PATH']}",
        FM_FAKE_DF_AVAIL_KB=str(19 * 1048576),
        FM_FAKE_DF_LOG=str(disk_log),
    )
    marker = folder / "disk.ran"
    res_mg = run_to_exit(
        guard + ["--pipeline-priority", "machinery", "--", "touch", str(marker)],
        "mem-guard disk refusal",
        cwd=folder,
        env=low_env,
        capture_output=True,
        text=True,
    )
    assert res_mg.returncode == 75 and not marker.exists() and disk_log.exists(), (res_mg.returncode, res_mg.stderr)

    res_ps = run_to_exit(
        cli + ["pipeline-start", "--", "touch", str(marker)],
        "pipeline-start disk refusal",
        cwd=folder,
        env=low_env,
        capture_output=True,
        text=True,
    )
    assert res_ps.returncode == 75 and not marker.exists(), (res_ps.returncode, res_ps.stderr)

    # 2. Sufficient disk (>= 20 GiB) passes non-start straight through and validates invalid priority class (exit 2)
    ok_env = dict(low_env, FM_FAKE_DF_AVAIL_KB=str(25 * 1048576))
    res_ok = run_to_exit(
        guard + ["--pipeline-priority", "machinery", "--", "touch", str(marker)],
        "mem-guard non-start ok",
        cwd=folder,
        env=ok_env,
        capture_output=True,
        text=True,
    )
    assert res_ok.returncode == 0 and marker.exists(), res_ok.stderr

    res_bad = run_to_exit(
        guard + ["--pipeline-priority", "not-a-class", "--", "true"],
        "mem-guard invalid priority",
        cwd=folder,
        env=ok_env,
        capture_output=True,
        text=True,
    )
    assert res_bad.returncode == 2 and "not-a-class" in res_bad.stderr, res_bad.stderr


def test_unreadable_source_refusal_and_pause_only_backstop() -> None:
    # Missing and garbage state database -> exit 125 without starting command (pipeline-start-unreadable-source)
    for label, err_msg in (("missing", "unable to open database file"), ("garbage", "file is not a database")):
        folder, _, env = make_case(f"unreadable-{label}", unreadable_error=err_msg)
        marker = folder / "never.ran"
        res = run_to_exit(
            cli + ["pipeline-start", "--", "touch", str(marker)],
            f"unreadable {label}",
            cwd=folder,
            env=env,
            capture_output=True,
            text=True,
        )
        assert res.returncode == 125 and not marker.exists(), (label, res.returncode, res.stderr)
        assert "pipeline-start refused:" in res.stderr, res.stderr

    # Pause-only backstop: memory pressure 2 pauses start (never refuses 125), then admits when cleared
    folder, fx, env = make_case("backstop-pause", measured=True, available_bytes=32 * GIB, pressure=2)
    marker = folder / "paused.ran"
    child = launch(cli + ["pipeline-start", "--", "touch", str(marker)], env, folder / "pause", cwd=folder)
    pending(folder, 1)
    time.sleep(0.2)
    assert not marker.exists() and child.poll() is None
    update_fixture(fx, lambda d: d["host"].__setitem__("pressure_level", 1))
    finish(child, 0)
    assert marker.exists()


def test_measured_reservations_fallback_priority_and_descriptors() -> None:
    # Count fallback: 9 cores -> limit 3 counted runs; 3 running holds, dropping to 2 admits
    folder, fx, env = make_case("fallback-9cores", cores=9, running=3, measured=False)
    marker = folder / "fb.ran"
    child = launch(cli + ["pipeline-start", "--", "touch", str(marker)], env, folder / "fb", cwd=folder)
    pending(folder, 1)
    assert not marker.exists()
    update_fixture(fx, lambda d: d["run_state"]["runs"].pop())
    finish(child, 0)
    assert marker.exists()
    assert "admitted: counted=2 limit=3 basis=fallback" in (folder / "fb.stderr").read_text(encoding="utf-8")

    # Priority ordering: later 'machinery' start passes queued 'other' start when overload clears
    p_folder, p_fx, p_env = make_case(
        "priority-order",
        measured=True,
        available_bytes=10 * GIB,
        defer_reasons=("proc: pile-up",),
    )
    order_file = p_folder / "order.txt"
    release_file = p_folder / "mach.release"
    c_other = launch(
        cli + ["pipeline-start", "--priority", "other", "--", "bash", "-c", 'echo other >> "$1"', "_", str(order_file)],
        p_env,
        p_folder / "other",
        cwd=p_folder,
    )
    pending(p_folder, 1)
    c_mach = launch(
        cli
        + [
            "pipeline-start",
            "--priority",
            "machinery",
            "--",
            "bash",
            "-c",
            'echo machinery >> "$1"; while [ ! -e "$2" ]; do sleep 0.02; done',
            "_",
            str(order_file),
            str(release_file),
        ],
        p_env,
        p_folder / "mach",
        cwd=p_folder,
    )
    pending(p_folder, 2)
    update_fixture(p_fx, lambda d: d["host"].__setitem__("defer_reasons", []))
    wait_for(
        lambda: order_file.exists() and "machinery" in order_file.read_text(encoding="utf-8"),
        "machinery admitted first",
        child=c_mach,
    )
    assert c_other.poll() is None
    release_file.touch()
    finish(c_mach, 0)
    finish(c_other, 0)
    assert order_file.read_text(encoding="utf-8").splitlines() == ["machinery", "other"]

    # Enclosing start + exec-intercept + child descriptor hygiene (no lock fds leaked to child)
    d_folder, _, d_env = make_case("desc-hygiene", measured=True, available_bytes=40 * GIB)
    fake_nm_dir = d_folder / "fake-nm"
    fake_nm_dir.mkdir()
    nm_script = fake_nm_dir / "no-mistakes"
    nm_script.write_text(
        f"#!{python}\n"
        "import json, os, sys\n"
        "open_fds = []\n"
        "for fd in range(3, 64):\n"
        "    try:\n"
        "        os.fstat(fd)\n"
        "        open_fds.append(fd)\n"
        "    except OSError:\n"
        "        pass\n"
        "open(os.environ['NM_PROBE_OUT'], 'w').write(json.dumps({'argv': sys.argv[1:], 'fds': open_fds}))\n",
        encoding="utf-8",
    )
    nm_script.chmod(0o755)
    probe_out = d_folder / "probe.json"
    run_env = dict(
        d_env,
        PATH=f"{fake_nm_dir}{os.pathsep}{d_env['PATH']}",
        NM_PROBE_OUT=str(probe_out),
    )
    res_chain = run_to_exit(
        [python, str(repo / "bin" / "fm-duration.py"), "run", "--pipeline-priority", "machinery", "no-mistakes.probe", "--",
         "no-mistakes", "axi", "run", "--intent", "verify-c06"],
        "duration -> pipeline-start -> exec-intercept chain",
        cwd=d_folder,
        env=run_env,
        capture_output=True,
        text=True,
    )
    assert res_chain.returncode == 0, res_chain.stderr
    probe_data = json.loads(probe_out.read_text(encoding="utf-8"))
    assert probe_data["argv"] == ["axi", "run", "--intent", "verify-c06"], probe_data
    assert probe_data["fds"] == [], f"child inherited unexpected descriptors: {probe_data['fds']}"
    assert res_chain.stderr.count("pipeline-start admitted:") == 1, res_chain.stderr


def test_pending_coverage_and_demand_read_one_run_census() -> None:
    import fcntl

    folder, fx, env = make_case("pending-one-census", cores=3)
    now_int = int(time.time())
    other = launch(["sleep", "300"], env, folder / "other-start")
    record = folder / "pool" / "pending-other-start.lock"
    record.write_text(
        json.dumps(
            {
                "holder": other.pid,
                "args": ["axi", "run", "--intent", "x"],
                "shell": False,
                "before": [],
                "created_ns": time.time_ns(),
                "binding": {"repo": "repo", "branch": "fm/x", "head": None},
                "priority": "other",
            }
        ),
        encoding="utf-8",
    )
    held = os.open(record, os.O_RDWR)
    fcntl.flock(held, fcntl.LOCK_EX)
    ended = {"runs": [], "open_steps": {}, "invocations": [], "repos": {}, "calibration_peaks": []}
    covering = dict(
        ended,
        runs=[{"id": "x", "repo_id": "repo", "branch": "fm/x", "status": "running", "counted": True, "created_at": now_int - 500}],
        open_steps={"x": {"step_name": "test", "status": "running"}},
    )
    reasons = folder / "wait-reasons"

    def _apply(d: dict[str, object]) -> None:
        d["run_state_sequence"] = [covering, covering, ended]
        d["sleep_reasons_file"] = str(reasons)

    update_fixture(fx, _apply)
    marker = folder / "raced.ran"
    child = launch(cli + ["pipeline-start", "--", "touch", str(marker)], env, folder / "raced", cwd=folder)
    wait_for(
        lambda: reasons.is_file() and len(reasons.read_text(encoding="utf-8").splitlines()) >= 3,
        "three waiting rounds across the run's end",
        child=child,
    )
    assert child.poll() is None and not marker.exists(), reasons.read_text(encoding="utf-8")
    os.close(held)
    finish(child, 0)
    assert marker.exists()


try:
    test_mem_guard_priority_and_disk_floor()
    test_pending_coverage_and_demand_read_one_run_census()
    test_unreadable_source_refusal_and_pause_only_backstop()
    test_measured_reservations_fallback_priority_and_descriptors()
    print(json.dumps({"result": "pass", "artifacts": str(root)}), flush=True)
finally:
    cleanup()
