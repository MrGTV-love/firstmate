#!/usr/bin/env python3
"""Unit and contract tests for bin/fm_pipeline_admission.py."""
from __future__ import annotations

import contextlib
import fcntl
import hashlib
import io
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bin"))

import fm_pipeline_admission as adm  # noqa: E402
from fm_pipeline_admission import (  # noqa: E402
    FixtureTelemetry,
    LiveHostTelemetry,
    SourceUnreadableError,
    evaluate_admission,
    inspect_route,
    main as admission_main,
)

GIB = 2**30
PEAKS_13 = [int(p * GIB) for p in (0.02, 0.1, 0.69, 0.75, 0.79, 0.8, 0.82, 0.96, 1.0, 3.0, 4.0, 5.8, 8.0)]


def _activated_pool(tmp: Path, activated_at: int = 500) -> Path:
    pool = tmp / "pool"
    pool.mkdir(parents=True, exist_ok=True)
    (pool / "gate-activation.json").write_text(
        json.dumps({"activated_at": activated_at, "gate_sha256": "0" * 64}),
        encoding="utf-8",
    )
    return pool


class TestInspectRoute(unittest.TestCase):
    def test_fresh_starts_wrappers_shells_and_reattaches(self) -> None:
        r_fresh = inspect_route(["no-mistakes", "axi", "run", "--intent", "ship feature"])
        self.assertTrue(r_fresh.is_fresh_start)
        self.assertEqual(r_fresh.client_args, ("axi", "run", "--intent", "ship feature"))

        r_file = inspect_route(["/usr/local/bin/no-mistakes", "axi", "run", "--intent-file=/tmp/i.txt"])
        self.assertTrue(r_file.is_fresh_start)

        r_rerun = inspect_route(["env", "FOO=1", "nice", "-n", "5", "no-mistakes", "rerun"])
        self.assertTrue(r_rerun.is_fresh_start)

        r_envs = inspect_route(["env", "-S", 'no-mistakes axi run --intent "hello"'])
        self.assertTrue(r_envs.is_fresh_start)
        self.assertEqual(r_envs.source_kind, "env-S")

        r_chdir = inspect_route(["env", "-C", "sub/wt", "no-mistakes", "axi", "run", "--intent", "x"], cwd=Path("/repo"))
        self.assertTrue(r_chdir.is_fresh_start)
        self.assertEqual(r_chdir.effective_cwd, Path("/repo/sub/wt"))

        r_shell = inspect_route(["bash", "-l", "-c", "cd app && no-mistakes axi run --intent go"])
        self.assertTrue(r_shell.is_fresh_start)
        self.assertEqual(r_shell.source_kind, "shell-c")

        # Non-starts and reattachments
        self.assertFalse(inspect_route(["no-mistakes", "axi", "run", "--yes"]).is_fresh_start)
        self.assertFalse(inspect_route(["no-mistakes", "axi", "status"]).is_fresh_start)
        self.assertFalse(inspect_route(["command", "-v", "no-mistakes"]).is_fresh_start)
        self.assertFalse(inspect_route(["printf", "%s", "no-mistakes axi run --intent x"]).is_fresh_start)


class TestEvaluateAdmissionWithFixtureTelemetry(unittest.TestCase):
    def test_measured_reservations_ci_waiting_active_and_unseen(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool = _activated_pool(Path(td), activated_at=100)
            # R = 3 GiB, S = 8 GiB, A = 1 GiB
            # Run 'ci1' is waiting on CI with proven history -> 0 + 0
            # Run 'act1' is visible at review holding 0.5 GiB with proven history -> max(0.5, A=1) = 1 GiB
            # Run 'unseen1' is at test step, unseen, proven history -> R = 3 GiB
            # Total projected = 0 + 1 + 3 + S(8) = 12 GiB; held = 0.5 GiB
            for rid in ("ci1", "act1", "unseen1"):
                (pool / f"attempt-proof-{rid}.json").write_text(
                    json.dumps(
                        {
                            "id": f"proof-{rid}",
                            "run": rid,
                            "repo": "r",
                            "step": "ci",
                            "reserves": True,
                            "t0_us": 1,
                            "root": [1, 0],
                            "gate": None,
                            "watcher": None,
                            "coalition": None,
                            "session_key": f"k-{rid}",
                            "members": [],
                            "ended_us": 1,
                        }
                    ),
                    encoding="utf-8",
                )

            def make_tel(avail_gib: float) -> FixtureTelemetry:
                return FixtureTelemetry(
                    {
                        "now": 1000.0,
                        "run_state": {
                            "runs": [
                                {"id": "ci1", "repo_id": "r", "status": "running", "counted": True, "created_at": 500},
                                {"id": "act1", "repo_id": "r", "status": "running", "counted": True, "created_at": 500},
                                {"id": "unseen1", "repo_id": "r", "status": "running", "counted": True, "created_at": 500},
                            ],
                            "open_steps": {
                                "ci1": {"step_name": "ci", "status": "running", "agent_pid": None},
                                "act1": {"step_name": "review", "status": "running", "agent_pid": 201},
                                "unseen1": {"step_name": "test", "status": "running", "agent_pid": None},
                            },
                            "invocations": [
                                {"rowid": 1, "run_id": "ci1", "step_name": "ci", "session_key": "k-ci1", "agent": "claude", "exit_status": "proof"},
                                {"rowid": 2, "run_id": "act1", "step_name": "ci", "session_key": "k-act1", "agent": "claude", "exit_status": "proof"},
                                {"rowid": 3, "run_id": "unseen1", "step_name": "ci", "session_key": "k-unseen1", "agent": "claude", "exit_status": "proof"},
                            ],
                            "calibration_peaks": PEAKS_13,
                            "active_term_bytes": GIB,
                        },
                        "host": {
                            "avail_bytes": int(avail_gib * GIB),
                            "total_bytes": 128 * GIB,
                            "cpu_count": 12,
                            "processes": [{"pid": 201, "ppid": 1, "start_ticks": 100, "rss_bytes": GIB // 2, "coalition": 5}],
                            "run_rss": {"no-mistakes:r/act1": {"rss_bytes": GIB // 2, "processes": 1}},
                        },
                    }
                )

            # With 11 GiB available: budget = 11.5 GiB < 12 GiB -> wait
            d_wait = evaluate_admission(telemetry=make_tel(11.0), priority="other", pool_dir=pool)
            self.assertEqual(d_wait.outcome, "wait")
            self.assertEqual(d_wait.projected_bytes, 12 * GIB)

            # With 12 GiB available: budget = 12.5 GiB >= 12 GiB -> admit
            d_ok = evaluate_admission(telemetry=make_tel(12.0), priority="other", pool_dir=pool)
            self.assertEqual(d_ok.outcome, "admit")
            self.assertEqual(d_ok.projected_bytes, 12 * GIB)

    def test_fallback_backstop_census_error_and_unreadable_refusal(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool = _activated_pool(Path(td))
            # Count fallback: 9 CPUs -> limit 3 counted runs
            tel_fb = FixtureTelemetry(
                {
                    "run_state": {
                        "runs": [
                            {"id": f"r{i}", "repo_id": "r", "status": "running", "counted": True, "created_at": 600}
                            for i in range(3)
                        ],
                        "open_steps": {f"r{i}": {"step_name": "test", "status": "running"} for i in range(3)},
                        "calibration_peaks": [3 * GIB],  # < 2 peaks triggers count fallback
                    },
                    "host": {"avail_bytes": 64 * GIB, "total_bytes": 128 * GIB, "cpu_count": 9},
                }
            )
            dec_fb = evaluate_admission(telemetry=tel_fb, pool_dir=pool)
            self.assertEqual(dec_fb.outcome, "wait")
            self.assertIn("basis=fallback", dec_fb.reason)

            # Pause-only backstop: pressure level 2 -> wait (overload) even on empty host
            tel_overload = FixtureTelemetry(
                {
                    "run_state": {"runs": [], "calibration_peaks": PEAKS_13, "active_term_bytes": GIB},
                    "host": {"avail_bytes": 32 * GIB, "total_bytes": 128 * GIB, "pressure_level": 2, "cpu_count": 8},
                }
            )
            dec_ov = evaluate_admission(telemetry=tel_overload, pool_dir=pool)
            self.assertEqual(dec_ov.outcome, "wait")
            self.assertIn("overload:", dec_ov.reason)

            # Census error on openable DB -> wait (unknown), NOT 125 refusal
            tel_cerr = FixtureTelemetry(
                {
                    "run_state": {"runs": [], "census_error": "database is locked"},
                    "host": {"avail_bytes": 32 * GIB, "total_bytes": 128 * GIB, "cpu_count": 8},
                }
            )
            dec_ce = evaluate_admission(telemetry=tel_cerr, pool_dir=pool)
            self.assertEqual(dec_ce.outcome, "wait")
            self.assertIn("database is locked", dec_ce.reason)

            # Unreadable source -> refuse (125)
            tel_bad = FixtureTelemetry({"unreadable_error": "state.sqlite missing"})
            dec_bad = evaluate_admission(telemetry=tel_bad, pool_dir=pool)
            self.assertEqual(dec_bad.outcome, "refuse")
            self.assertEqual(dec_bad.exit_code, 125)

    def test_activate_and_launch_gate_refusals_via_fixture_telemetry(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            pool = tmp / "pool"
            pool.mkdir()
            gate_sh = tmp / "gate.sh"
            gate_sh.write_bytes(b"#!/bin/sh\nexit 0\n")
            expected_sha = hashlib.sha256(gate_sh.read_bytes()).hexdigest()

            saved_pool = os.environ.get("FM_CPU_POOL_DIR")
            os.environ["FM_CPU_POOL_DIR"] = str(pool)
            try:
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc1 = admission_main(["activate", "--gate", str(gate_sh)])
                self.assertEqual(rc1, 0)
                rec_bytes = (pool / "gate-activation.json").read_bytes()
                self.assertEqual(json.loads(rec_bytes)["gate_sha256"], expected_sha)

                # Second activation refuses with 1 and leaves record byte-identical
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc2 = admission_main(["activate", "--gate", str(gate_sh)])
                self.assertEqual(rc2, 1)
                self.assertEqual((pool / "gate-activation.json").read_bytes(), rec_bytes)

                # Launch-gate unmapped worktree and hold-bound refusal
                wt_x = tmp / "wt-x"
                wt_x.mkdir()
                elsewhere = tmp / "elsewhere"
                elsewhere.mkdir()
                tel_gate = FixtureTelemetry(
                    {
                        "now": 1000.0,
                        "run_state": {
                            "runs": [
                                {
                                    "id": "x",
                                    "repo_id": "r",
                                    "branch": "fm/x",
                                    "status": "running",
                                    "counted": True,
                                    "worktree_dir": str(wt_x),
                                    "created_at": 900,
                                },
                                {
                                    "id": "y",
                                    "repo_id": "r",
                                    "branch": "fm/y",
                                    "status": "running",
                                    "counted": True,
                                    "worktree_dir": str(tmp / "wt-y"),
                                    "created_at": 900,
                                },
                            ],
                            "open_steps": {
                                "x": {"step_name": "ci", "status": "running", "round_started_at": 1000},
                                "y": {"step_name": "review", "status": "running", "round_started_at": 1000},
                            },
                            "invocations": [
                                {"rowid": 1, "run_id": "old", "step_name": "ci", "exit_status": "ok", "duration_ms": 1000, "started_at": 10, "completed_at": 11}
                            ],
                            "calibration_peaks": PEAKS_13,
                            "active_term_bytes": GIB,
                            "agent_timeout_secs": 3.0,  # hold_bound = 3s - 1s = 2s
                        },
                        "host": {"avail_bytes": GIB, "total_bytes": 128 * GIB, "cpu_count": 8},
                    }
                )
                old_cwd = os.getcwd()
                devnull_fd = os.open(os.devnull, os.O_WRONLY)
                saved_fd2 = os.dup(2)
                try:
                    os.dup2(devnull_fd, 2)
                    os.chdir(elsewhere)
                    rc_unmapped = admission_main(["launch-gate", "--", "true"], telemetry=tel_gate)
                    self.assertEqual(rc_unmapped, 75)
                    self.assertTrue(any("unmapped worktree" in str(ev.get("message", "")) for ev in tel_gate.events))

                    os.chdir(wt_x)
                    rc_bound = admission_main(["launch-gate", "--", "true"], telemetry=tel_gate)
                    self.assertEqual(rc_bound, 75)
                    self.assertTrue(any("hold bound reached: run x" in str(ev.get("message", "")) for ev in tel_gate.events))
                finally:
                    os.dup2(saved_fd2, 2)
                    os.close(saved_fd2)
                    os.close(devnull_fd)
                    os.chdir(old_cwd)
            finally:
                if saved_pool is None:
                    os.environ.pop("FM_CPU_POOL_DIR", None)
                else:
                    os.environ["FM_CPU_POOL_DIR"] = saved_pool


class TestSharedCensusAndUnavailableIntercept(unittest.TestCase):
    def test_locked_pending_start_counts_whenever_a_pool_is_supplied(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool = _activated_pool(Path(td))
            sleeper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
            record = pool / "pending-other-start.lock"
            record.write_text(
                json.dumps(
                    {
                        "holder": sleeper.pid,
                        "args": ["axi", "run", "--intent", "x"],
                        "shell": False,
                        "before": [],
                        "created_ns": 1,
                        "binding": None,
                        "priority": "other",
                    }
                ),
                encoding="utf-8",
            )
            held = os.open(record, os.O_RDWR)
            try:
                fcntl.flock(held, fcntl.LOCK_EX)
                cfg = {"run_state": {"runs": []}, "host": {"avail_bytes": 64 * GIB, "total_bytes": 128 * GIB, "cpu_count": 3}}
                waiting = evaluate_admission(telemetry=FixtureTelemetry(cfg), pool_dir=pool)
                self.assertEqual(waiting.outcome, "wait", waiting.reason)
                self.assertIn("pending=1", waiting.reason)
                os.close(held)
                held = -1
                admitted = evaluate_admission(telemetry=FixtureTelemetry(cfg), pool_dir=pool)
                self.assertEqual(admitted.outcome, "admit", admitted.reason)
            finally:
                if held >= 0:
                    os.close(held)
                sleeper.terminate()
                sleeper.wait()

    def test_unreadable_invocation_history_waits(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool = _activated_pool(Path(td), activated_at=100)

            def decide(invocations: object):
                return evaluate_admission(
                    telemetry=FixtureTelemetry(
                        {
                            "run_state": {
                                "runs": [{"id": "r1", "repo_id": "r", "status": "running", "counted": True, "created_at": 500}],
                                "open_steps": {"r1": {"step_name": "ci", "status": "running", "agent_pid": None}},
                                "invocations": invocations,
                                "calibration_peaks": PEAKS_13,
                                "active_term_bytes": GIB,
                            },
                            "host": {"avail_bytes": 9 * GIB, "total_bytes": 128 * GIB, "cpu_count": 12},
                        }
                    ),
                    pool_dir=pool,
                )

            self.assertEqual(decide([]).outcome, "admit")
            unread = decide(None)
            self.assertEqual(unread.outcome, "wait", unread.reason)
            self.assertIn("invocation rows unreadable", unread.reason)

    def test_unavailable_intercept_passes_only_a_direct_client_that_starts_no_run(self) -> None:
        self.assertTrue(adm.intercept_unavailable_passes(["make", "test"]))
        self.assertTrue(adm.intercept_unavailable_passes(["no-mistakes", "axi", "status"]))
        self.assertTrue(adm.intercept_unavailable_passes(["/opt/bin/no-mistakes", "axi", "run", "--yes"]))
        self.assertFalse(adm.intercept_unavailable_passes(["no-mistakes", "axi", "run", "--intent", "x"]))
        self.assertFalse(adm.intercept_unavailable_passes(["env", "-S", "no-mistakes ${ARGS}"]))
        self.assertFalse(adm.intercept_unavailable_passes(["xargs", "no-mistakes"]))


class TestLiveHostTelemetrySQLiteContract(unittest.TestCase):
    def _create_state_db(self, db_path: Path, *, wal: bool = False, write_config: bool = True) -> None:
        conn = sqlite3.connect(db_path)
        try:
            if wal:
                conn.execute("PRAGMA journal_mode=WAL")
            conn.execute(
                "CREATE TABLE runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, ci_ready_at INTEGER,"
                " awaiting_agent_since INTEGER, repo_id TEXT, worktree_dir TEXT, branch TEXT,"
                " created_at INTEGER, head_sha TEXT, submitted_head_sha TEXT)"
            )
            conn.execute(
                "CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,"
                " step_order INTEGER NOT NULL, status TEXT NOT NULL, agent_pid INTEGER, round_started_at INTEGER)"
            )
            conn.execute("CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL)")
            conn.execute(
                "CREATE TABLE agent_invocations (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT,"
                " session_key TEXT, agent TEXT, exit_status TEXT, started_at INTEGER, completed_at INTEGER, duration_ms INTEGER)"
            )
            conn.execute(
                "INSERT INTO runs (id, status, repo_id, branch, created_at) VALUES ('run-1', 'running', 'repo-a', 'main', 1234)"
            )
            conn.execute(
                "INSERT INTO step_results (id, run_id, step_name, step_order, status) VALUES ('s-1', 'run-1', 'test', 1, 'running')"
            )
            conn.commit()
        finally:
            conn.close()
        if write_config:
            cfg_path = db_path.parent / "config.yaml"
            if not cfg_path.exists():
                cfg_path.write_text("agent: [claude]\n", encoding="utf-8")

    def test_readonly_wal_visibility_and_config_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            db_path = tmp / "state.sqlite"
            self._create_state_db(db_path, wal=True)
            cfg = tmp / "config.yaml"
            cfg.write_text('agent: [claude]\nagent_timeout: "240m"\n', encoding="utf-8")

            # Keep a live WAL writer holding an uncommitted WAL-appended committed row before checkpoint
            writer = sqlite3.connect(db_path)
            try:
                writer.execute(
                    "INSERT INTO runs (id, status, repo_id, branch, created_at) VALUES ('run-wal', 'running', 'repo-a', 'feat', 1235)"
                )
                writer.commit()
                tel = LiveHostTelemetry(db_path=db_path, config_path=cfg, fm_home=tmp / "fmhome")
                snap = tel.read_run_state()
                ids = {r.id for r in snap.runs}
                self.assertEqual(ids, {"run-1", "run-wal"})
                self.assertEqual(snap.agent_timeout_secs, 14400.0)
            finally:
                writer.close()

    def test_exclusive_writer_reads_as_unknown_census_not_unopenable(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            db_path = tmp / "state.sqlite"
            self._create_state_db(db_path)
            writer = sqlite3.connect(db_path, isolation_level=None)
            try:
                writer.execute("BEGIN EXCLUSIVE")
                snap = LiveHostTelemetry(db_path=db_path, config_path=tmp / "config.yaml", fm_home=tmp / "fmhome").read_run_state()
            finally:
                writer.close()
            self.assertIsNotNone(snap.census_error)
            self.assertIn("locked", snap.census_error or "")

    def test_unreadable_history_and_bindings_are_not_empty(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            nm_dir = tmp / "nm"
            nm_dir.mkdir()
            self._create_state_db(nm_dir / "state.sqlite")
            fixture = FixtureTelemetry({"nm_dir": str(nm_dir), "fm_home": str(tmp / "fmhome"), "host": {"cpu_count": 4}})
            whole = fixture.read_run_state()
            self.assertEqual((whole.invocations, whole.repos), ((), {}))
            conn = sqlite3.connect(nm_dir / "state.sqlite")
            conn.execute("DROP TABLE agent_invocations")
            conn.execute("DROP TABLE repos")
            conn.commit()
            conn.close()
            partial = fixture.read_run_state()
            self.assertEqual([r.id for r in partial.runs], ["run-1"])
            self.assertIsNone(partial.invocations)
            self.assertIsNone(partial.repos)

    def test_calibration_record_of_this_host_reaches_the_run_state(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            nm_dir = tmp / "nm"
            nm_dir.mkdir()
            self._create_state_db(nm_dir / "state.sqlite")
            state = tmp / "fmhome" / "state"
            state.mkdir(parents=True)
            (state / ".memory-calibration.json").write_text(
                json.dumps(
                    {
                        "schema": "fm-memory-calibration.v1",
                        "host": "fixture-host",
                        "total_bytes": 128 * GIB,
                        "runs": {
                            "no-mistakes:r/a": {"peak_bytes": 3 * GIB, "samples": 4},
                            "no-mistakes:r/b": {"peak_bytes": 8 * GIB, "samples": 2},
                            "other:thing": {"peak_bytes": GIB, "samples": 9},
                        },
                    }
                ),
                encoding="utf-8",
            )
            fixture = FixtureTelemetry(
                {"nm_dir": str(nm_dir), "fm_home": str(tmp / "fmhome"), "host": {"total_bytes": 128 * GIB, "cpu_count": 4}}
            )
            self.assertEqual(
                dict(fixture.read_run_state().calibration_peaks),
                {"no-mistakes:r/a": (3 * GIB, 4), "no-mistakes:r/b": (8 * GIB, 2)},
            )

    def test_immutable_fallback_in_readonly_parent_directory(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            ro_dir = Path(td) / "ro"
            ro_dir.mkdir()
            db_path = ro_dir / "state.sqlite"
            self._create_state_db(db_path, wal=False)
            for side in ("-wal", "-shm"):
                Path(str(db_path) + side).unlink(missing_ok=True)
            cfg_default = Path(td) / "default.yaml"
            cfg_default.write_text("agent: [claude]\n", encoding="utf-8")
            ro_dir.chmod(0o500)
            try:
                tel = LiveHostTelemetry(db_path=db_path, config_path=cfg_default, fm_home=Path(td) / "fm")
                snap = tel.read_run_state()
                self.assertEqual([r.id for r in snap.runs], ["run-1"])
                self.assertEqual(snap.agent_timeout_secs, 1800.0)
            finally:
                ro_dir.chmod(0o700)

    def test_missing_and_corrupt_databases_raise_source_unreadable(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            missing = tmp / "missing.sqlite"
            tel_missing = LiveHostTelemetry(db_path=missing)
            with self.assertRaises(SourceUnreadableError):
                tel_missing.read_run_state()
            self.assertFalse(missing.exists(), "read-only open must never create missing.sqlite")

            corrupt = tmp / "corrupt.sqlite"
            corrupt.write_text("not an sqlite database", encoding="utf-8")
            tel_corrupt = LiveHostTelemetry(db_path=corrupt)
            with self.assertRaises(SourceUnreadableError):
                tel_corrupt.read_run_state()

    def test_missing_or_unreadable_config_raises_source_unreadable(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            nm_dir = tmp / "nm"
            nm_dir.mkdir()
            self._create_state_db(nm_dir / "state.sqlite", write_config=False)
            tel_missing_cfg = LiveHostTelemetry(nm_dir=nm_dir, fm_home=tmp / "fmhome")
            with self.assertRaisesRegex(SourceUnreadableError, "config.yaml"):
                tel_missing_cfg.read_run_state()

            cfg_dir = nm_dir / "config.yaml"
            cfg_dir.mkdir()  # directory instead of regular readable file
            with self.assertRaisesRegex(SourceUnreadableError, "config.yaml"):
                tel_missing_cfg.read_run_state()

    def test_unreadable_native_cpu_count_refuses_exit_125_without_starting_command(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            home_dir = tmp / "home"
            nm_dir = home_dir / ".no-mistakes"
            pool_dir = tmp / "pool"
            nm_dir.mkdir(parents=True)
            pool_dir.mkdir()
            self._create_state_db(nm_dir / "state.sqlite", write_config=True)
            marker = tmp / "should-not-start"

            probe_code = (
                "import os, sys; "
                "sys.path.insert(0, sys.argv[1]); "
                "os.cpu_count = lambda: None; "
                "import fm_pipeline_admission as pa; "
                "sys.exit(pa.main(['pipeline-start', '--', 'touch', sys.argv[2]]))"
            )
            env = dict(os.environ)
            env["HOME"] = str(home_dir)
            env["FM_CPU_POOL_DIR"] = str(pool_dir)
            env["FM_HOME"] = str(tmp / "fmhome")
            env.pop("FM_PIPELINE_ADMISSION_FIXTURE", None)
            env.pop("FM_CPU_PASS_ALLOW_TEST_FIXTURE", None)
            res = subprocess.run(
                [sys.executable, "-c", probe_code, str(ROOT / "bin"), str(marker)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 125, res.stderr)
            self.assertIn("pipeline-start refused:", res.stderr)
            self.assertIn("CPU count", res.stderr)
            self.assertFalse(marker.exists(), "command must never start when native CPU count is unreadable")

    def test_bounded_invocation_census_and_separate_step_history(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            nm_dir = tmp / "nm"
            nm_dir.mkdir()
            db_path = nm_dir / "state.sqlite"
            self._create_state_db(db_path, write_config=True)
            conn = sqlite3.connect(db_path)
            try:
                conn.execute(
                    "INSERT INTO runs (id, status, repo_id, branch, created_at) VALUES ('run-old', 'completed', 'repo-a', 'old', 1000)"
                )
                conn.execute(
                    "INSERT INTO agent_invocations VALUES ('inv-live', 'run-1', 'test', 'sess-1', 'claude', 'ok', 100, 120, 20000)"
                )
                conn.execute(
                    "INSERT INTO agent_invocations VALUES ('inv-old', 'run-old', 'ci', 'sess-old', 'claude', 'ok', 50, 90, 40000)"
                )
                conn.commit()
            finally:
                conn.close()
            tel = LiveHostTelemetry(nm_dir=nm_dir, fm_home=tmp / "fmhome")
            snap = tel.read_run_state()
            self.assertEqual([inv.run_id for inv in (snap.invocations or ())], ["run-1"])
            self.assertEqual(snap.invocation_run_ids, frozenset({"run-1"}))
            ci_hist = tel.read_step_invocations("ci")
            self.assertIsNotNone(ci_hist)
            self.assertEqual([inv.run_id for inv in (ci_hist or ())], ["run-old"])

            # A run whose invocation rows were not loaded must fail closed (charged 1).
            units, _ = adm._history_units(snap, {}, {"run-old"}, activated=500, unknown_out=[], has_pool_dir=True)
            self.assertEqual(units["run-old"], 1)

    def test_linux_proc_stat_zombie_parsing_and_skip(self) -> None:
        ppid_z, zomb_z = LiveHostTelemetry._parse_linux_proc_stat(b"4321 (helper (child)) Z 1234 1234 1234 0 -1\n")
        self.assertEqual((ppid_z, zomb_z), (1234, True))
        ppid_s, zomb_s = LiveHostTelemetry._parse_linux_proc_stat(b"4322 (no-mistakes) S 1234 1234 1234 0 -1\n")
        self.assertEqual((ppid_s, zomb_s), (1234, False))

        zombie_host = adm.HostSnapshot(
            avail_gib=32.0,
            total_gib=64.0,
            cpu_count=8,
            processes=(
                adm.ProcessSnapshot(pid=4321, ppid=1234, start_ticks=1, argv=(), is_zombie=True),
            ),
        )
        self.assertFalse(adm._admitted_client_running(1234, ["axi", "run"], zombie_host))
        live_unreadable_host = adm.HostSnapshot(
            avail_gib=32.0,
            total_gib=64.0,
            cpu_count=8,
            processes=(
                adm.ProcessSnapshot(pid=4322, ppid=1234, start_ticks=2, argv=(), is_zombie=False),
            ),
        )
        self.assertTrue(adm._admitted_client_running(1234, ["axi", "run"], live_unreadable_host))

    def test_live_host_measured_memory_admission_on_memory_capable_host(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            nm_dir = tmp / "nm"
            nm_dir.mkdir()
            fm_home = tmp / "fmhome"
            (fm_home / "state").mkdir(parents=True)
            self._create_state_db(nm_dir / "state.sqlite", write_config=True)
            conn = sqlite3.connect(nm_dir / "state.sqlite")
            try:
                conn.execute("DELETE FROM runs")
                conn.execute("DELETE FROM step_results")
                conn.commit()
            finally:
                conn.close()
            tel = LiveHostTelemetry(nm_dir=nm_dir, fm_home=fm_home)
            host = tel.probe_host(fresh=True)
            if not host.memory_observed:
                return
            (fm_home / "state" / ".memory-calibration.json").write_text(
                json.dumps(
                    {
                        "schema": "fm-memory-calibration.v1",
                        "host": host.host_name,
                        "total_bytes": host.total_bytes_exact,
                        "runs": {
                            "no-mistakes:probe/1": {"peak_bytes": 2 * GIB, "samples": 3},
                            "no-mistakes:probe/2": {"peak_bytes": 3 * GIB, "samples": 3},
                        },
                    }
                ),
                encoding="utf-8",
            )
            verdict = adm.evaluate_admission(adm.AdmissionRequest(fresh=True), tel)
            self.assertIn(verdict.action, ("admit", "wait"), verdict.reason)
            self.assertIn("runs_measured=2", verdict.reason)
            self.assertNotIn("fallback", verdict.reason)


if __name__ == "__main__":
    unittest.main()
