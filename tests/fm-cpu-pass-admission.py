#!/usr/bin/env python3
"""Pipeline-start, mem-guard priority, disk-floor, and descriptor hygiene tests via FixtureTelemetry."""
from __future__ import annotations

import json
import os
import signal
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


def _reserve_case(name: str, content: str | None, **kwargs) -> tuple[Path, Path, dict[str, str]]:
    """A case whose fixture home holds config/pipeline-class-reserve with content (None leaves it absent)."""
    folder, fx, env = make_case(name, **kwargs)
    if content is not None:
        cfg = folder / "fmhome" / "config" / "pipeline-class-reserve"
        cfg.parent.mkdir(parents=True, exist_ok=True)
        cfg.write_text(content, encoding="utf-8")
    return folder, fx, env


def _add_active_runs(data: dict, available: int, rss: int = GIB, runs: tuple[str, ...] = ("active-1",), step: bool = True) -> None:
    now_int = int(time.time())
    for run in runs:
        data["run_state"]["runs"].append(
            {"id": run, "repo_id": "repo", "branch": f"fm/{run}", "status": "running", "counted": True,
             "created_at": now_int - 500}
        )
        if step:
            data["run_state"]["open_steps"][run] = {
                "step_name": "review", "status": "fixing", "agent_pid": None, "round_started_at": now_int - 500,
            }
        data["host"]["run_rss"][f"no-mistakes:repo/{run}"] = {"rss_bytes": rss, "processes": 1}
    data["host"]["avail_bytes"] = available


def _start(folder: Path, env: dict[str, str], priority: str, label: str) -> tuple[subprocess.Popen[bytes], Path, Path]:
    marker = folder / f"{label}.marker"
    child = launch(cli + ["pipeline-start", "--priority", priority, "--", "touch", str(marker)], env, folder / label, cwd=folder)
    return child, marker, folder / f"{label}.stderr"


def _stop(child: subprocess.Popen[bytes]) -> None:
    os.killpg(child.pid, signal.SIGTERM)
    finish(child, -signal.SIGTERM)


def test_class_headroom_reserve() -> None:
    # Class headroom reserve (config/pipeline-class-reserve):
    # 1) 'slack' reserves 1 x S for higher-priority classes: with one counted active run (A=1 GiB, S=8 GiB,
    #    R=3 GiB), projected = 1 + 8 = 9 GiB. At 16 GiB available + 1 GiB held (budget=17 GiB), projected+S=17 GiB
    #    fits; one page lower (16 GiB - 16384), fresh 'other' waits with class_reserve=8 GiB while 'machinery',
    #    'merge-train', and 'vernant-build' admit in the exact same memory state.
    folder, fx, env = _reserve_case("class-reserve-slack", "slack\n", measured=True)
    update_fixture(fx, lambda d: _add_active_runs(d, 16 * GIB - 16384))
    blocked, blocked_marker, blocked_err = _start(folder, env, "other", "other-blocked")
    pending(folder, 1)
    wait_for(
        lambda: "waiting: " in blocked_err.read_text(encoding="utf-8")
        and f"class_reserve={8 * GIB}" in blocked_err.read_text(encoding="utf-8"),
        "fresh other waits on slack reserve",
        child=blocked,
    )
    assert not blocked_marker.exists(), blocked_err.read_text(encoding="utf-8")
    # While 'other' sits held on the reserve, higher-priority classes jump ahead and admit immediately.
    for hi in ("merge-train", "machinery", "vernant-build"):
        child, marker, err = _start(folder, env, hi, f"hi-{hi}")
        finish(child, 0)
        assert marker.exists() and "class_reserve=" not in err.read_text(encoding="utf-8"), hi
    assert not blocked_marker.exists() and blocked.poll() is None
    # Exact threshold edge: raising available by 1 page makes projected + S == budget -> blocked 'other' admits.
    update_fixture(fx, lambda d: d["host"].__setitem__("avail_bytes", 16 * GIB))
    finish(blocked, 0)
    assert blocked_marker.exists(), "other admits at exact projected + reserve == budget"

    # 2) Sensitivity control: removing config/pipeline-class-reserve (or setting '0') in the exact same tight
    #    memory state admits fresh 'other' immediately (proves the guard, not coincidence, held it).
    for label, content in (("absent", None), ("zero", "0\n")):
        folder, fx, env = _reserve_case(f"class-reserve-ctrl-{label}", content, measured=True)
        update_fixture(fx, lambda d: _add_active_runs(d, 16 * GIB - 16384))
        child, marker, err = _start(folder, env, "other", "ctrl")
        finish(child, 0)
        assert marker.exists() and "class_reserve=" not in err.read_text(encoding="utf-8"), label

    # 3) An in-flight launch-gate resumption (self_run set, priority='other') is exempt from class_reserve AND
    #    sorts ahead of a reserve-held fresh 'other' waiter so it never head-of-line deadlocks.
    sys.path.insert(0, str(repo / "bin"))
    import fm_pipeline_admission as admission  # noqa: E402

    order_dir = root / "class-reserve-order"
    order_dir.mkdir()
    fd_other, _ = admission._publish_locked(
        str(order_dir), "pipeline-waiter-", {"priority": "other", "queued_ns": 100, "run": None, "pid": os.getpid()}
    )
    fd_lg, path_lg = admission._publish_locked(
        str(order_dir), "pipeline-waiter-", {"priority": "other", "queued_ns": 200, "run": "ci-resume", "pid": os.getpid()}
    )
    try:
        first, waiting, _ = admission._first_pipeline_waiter(str(order_dir))
        assert first == path_lg and "ci-resume" in waiting, (first, path_lg, waiting)
    finally:
        os.close(fd_other)
        os.close(fd_lg)
    now_int = int(time.time())
    telemetry = admission.FixtureTelemetry(
        {
            "now": float(now_int),
            "run_state": {
                "runs": [
                    {"id": run, "repo_id": "repo", "status": "running", "counted": True, "created_at": now_int - 500}
                    for run in ("active-1", "ci-resume")
                ],
                "open_steps": {
                    "active-1": {"step_name": "review", "status": "fixing"},
                    "ci-resume": {"step_name": "ci", "status": "running"},
                },
                "calibration_peaks": PEAKS_BYTES,
                "active_term_bytes": GIB,
                "class_reserve": ["slack", 0],
            },
            "host": {
                "avail_bytes": 16 * GIB - 16384,
                "total_bytes": 128 * GIB,
                "cpu_count": 18,
                "run_rss": {"no-mistakes:repo/active-1": {"rss_bytes": GIB, "processes": 1}},
            },
        }
    )
    census = admission.PendingCensus(attempt_states={}, activation_epoch=now_int - 900)
    fresh = admission.evaluate_admission(telemetry=telemetry, priority="other", pending=census)
    resumed = admission.evaluate_admission(telemetry=telemetry, priority="other", self_run="ci-resume", pending=census)
    assert fresh.action == "wait" and f"class_reserve={8 * GIB}" in fresh.reason, (fresh.action, fresh.reason)
    assert resumed.action == "admit" and "class_reserve=" not in resumed.reason, (resumed.action, resumed.reason)

    # 4) Fixed GiB value + idle-host one-start minimum exemption.
    folder, fx, env = _reserve_case("class-reserve-gib", "4\n", measured=True, available_bytes=11 * GIB)
    child, marker, _ = _start(folder, env, "other", "idle")
    finish(child, 0)
    assert marker.exists(), "one-start minimum still admits other on idle host"
    update_fixture(fx, lambda d: _add_active_runs(d, 11 * GIB))
    gib_wait, gib_marker, gib_err = _start(folder, env, "other", "gib-wait")
    pending(folder, 1)
    wait_for(lambda: f"class_reserve={4 * GIB}" in gib_err.read_text(encoding="utf-8"), "4 GiB reserve holds other", child=gib_wait)
    assert not gib_marker.exists()
    update_fixture(fx, lambda d: d["host"].__setitem__("avail_bytes", 12 * GIB))
    finish(gib_wait, 0)
    assert gib_marker.exists()

    # 4b) Before activation the base rule also admits, but never past the reserve: two runs with no open step row at
    #     4 GiB (R=3, S=8, A=1 GiB) project 7 + 7 + 8 = 22 GiB against 20 + 8 = 28 GiB; the base rule needs
    #     3 x 3 + 8 = 17 GiB against 20 + 3 + 3 = 26 GiB. 17 + 8 fits the base budget, but 22 + 8 = 30 GiB does not
    #     fit the budget, so fresh 'other' waits while 'machinery' admits on the same state.
    folder, fx, env = _reserve_case("class-reserve-interim-base", "slack\n", measured=True, activated=False)
    update_fixture(fx, lambda d: _add_active_runs(d, 20 * GIB, rss=4 * GIB, runs=("a", "b"), step=False))
    interim, interim_marker, interim_err = _start(folder, env, "other", "interim-other")
    pending(folder, 1)
    wait_for(
        lambda: f"class_reserve={8 * GIB}" in interim_err.read_text(encoding="utf-8"),
        "interim base rule does not admit past the reserve",
        child=interim,
    )
    line = [ln for ln in interim_err.read_text(encoding="utf-8").splitlines() if "class_reserve=" in ln][0]
    assert (
        "waiting: " in line
        and f"projected={22 * GIB} " in line
        and f"base_need={17 * GIB} base_budget={26 * GIB} " in line
        and not interim_marker.exists()
    ), line
    child, marker, _ = _start(folder, env, "machinery", "interim-hi")
    finish(child, 0)
    assert marker.exists() and not interim_marker.exists()
    _stop(interim)

    # 5) Count fallback mode (cores=6 -> limit=2): fresh 'other' is capped at limit-1=1 while 'machinery'
    #    can still use the reserved slot.
    folder, fx, env = _reserve_case("class-reserve-fallback", "slack\n", cores=6, running=1)
    fb_wait, fb_marker, fb_err = _start(folder, env, "other", "fb-other")
    pending(folder, 1)
    wait_for(
        lambda: "waiting: counted=1 limit=1 basis=fallback" in fb_err.read_text(encoding="utf-8")
        and "class_reserve=1" in fb_err.read_text(encoding="utf-8"),
        "fallback reserves 1 slot from other",
        child=fb_wait,
    )
    child, marker, _ = _start(folder, env, "machinery", "fb-hi")
    finish(child, 0)
    assert marker.exists() and not fb_marker.exists()
    _stop(fb_wait)

    # 6) Malformed and unreadable config/pipeline-class-reserve fail closed (wait naming the file).
    for bad_name, bad_val in (
        ("malformed-text", "bogus\n"), ("leading-zero", "04\n"), ("negative", "-2\n"), ("two-lines", "2\n3\n"),
        ("comment-only", "# comment only\n"), ("comment", "# reserve one S\nslack\n"), ("empty", ""),
        ("dangling-file", None), ("dangling-dir", None), ("fifo", None), ("fifo-link", None), ("directory", None),
        ("oversize", "slack" + " " * 4096 + "\n"),
    ):
        folder, fx, env = make_case(f"class-reserve-bad-{bad_name}", measured=True)
        cfg = folder / "fmhome" / "config" / "pipeline-class-reserve"
        if bad_name == "dangling-dir":
            cfg.parent.symlink_to(folder / "missing-config")
        else:
            cfg.parent.mkdir(parents=True, exist_ok=True)
        if bad_name == "dangling-file":
            cfg.symlink_to(folder / "missing-reserve")
        elif bad_name == "fifo":
            os.mkfifo(cfg)
        elif bad_name == "fifo-link":
            os.mkfifo(folder / "reserve-fifo")
            cfg.symlink_to(folder / "reserve-fifo")
        elif bad_name == "directory":
            cfg.mkdir()
        elif bad_val is not None:
            cfg.write_text(bad_val, encoding="utf-8")
        bad, bad_marker, bad_err = _start(folder, env, "machinery", "bad")
        pending(folder, 1)
        wait_for(
            lambda: "unknown: class reserve config" in bad_err.read_text(encoding="utf-8")
            and "pipeline-class-reserve" in bad_err.read_text(encoding="utf-8"),
            f"{bad_name} fails closed",
            child=bad,
        )
        assert not bad_marker.exists(), (bad_name, bad_err.read_text(encoding="utf-8"))
        _stop(bad)

    if os.geteuid() != 0:
        folder, fx, env = _reserve_case("class-reserve-unreadable", "slack\n", measured=True)
        cfg = folder / "fmhome" / "config" / "pipeline-class-reserve"
        cfg.chmod(0o000)
        try:
            unr, unr_marker, unr_err = _start(folder, env, "machinery", "unr")
            pending(folder, 1)
            wait_for(
                lambda: "class reserve config" in unr_err.read_text(encoding="utf-8")
                and "unreadable" in unr_err.read_text(encoding="utf-8"),
                "unreadable config fails closed",
                child=unr,
            )
            assert not unr_marker.exists(), unr_err.read_text(encoding="utf-8")
            _stop(unr)
        finally:
            cfg.chmod(0o600)

    # A root home walk that fails cannot tell an absent class reserve from a present one: the start waits naming it.
    folder, fx, env = make_case("class-reserve-walk-fails", measured=True)
    (folder / "fmhome" / ".fm-secondmate-parent").write_text("garbage\n", encoding="utf-8")
    walk, walk_marker, walk_err = _start(folder, env, "other", "walk")
    pending(folder, 1)
    wait_for(
        lambda: "unknown: " in walk_err.read_text(encoding="utf-8")
        and "class reserve config <root home>/config/pipeline-class-reserve unreadable: root home unresolved"
        in walk_err.read_text(encoding="utf-8"),
        "walk-fails waits on the class reserve",
        child=walk,
    )
    assert walk.poll() is None and not walk_marker.exists(), walk_err.read_text(encoding="utf-8")
    _stop(walk)


try:
    test_mem_guard_priority_and_disk_floor()
    test_unreadable_source_refusal_and_pause_only_backstop()
    test_measured_reservations_fallback_priority_and_descriptors()
    test_class_headroom_reserve()
    print(json.dumps({"result": "pass", "artifacts": str(root)}), flush=True)
finally:
    cleanup()
