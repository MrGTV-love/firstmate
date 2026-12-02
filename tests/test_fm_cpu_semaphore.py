#!/usr/bin/env python3
"""Unit tests for bin/fm_cpu_semaphore.py."""
from __future__ import annotations

import concurrent.futures
import fcntl
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bin"))

import fm_cpu_semaphore as sem  # noqa: E402
from fm_cpu_semaphore import (  # noqa: E402
    acquire_passes,
    main as semaphore_main,
    pool_status,
    start_guard,
)


class TestCpuSemaphore(unittest.TestCase):
    def test_module_has_zero_sqlite_or_pipeline_dependencies(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home_dir = Path(td) / "empty-home"
            home_dir.mkdir()
            pool_dir = Path(td) / "pool"
            probe = (
                "import importlib.abc, os, pathlib, sys\n"
                "class _Block(importlib.abc.MetaPathFinder):\n"
                "    def find_spec(self, fullname, path=None, target=None):\n"
                "        if fullname in {'sqlite3', 'fm_pipeline_admission'} or fullname.startswith('sqlite3.'):\n"
                "            raise ImportError(f'blocked {fullname}')\n"
                "        return None\n"
                "sys.meta_path.insert(0, _Block())\n"
                "sys.path.insert(0, sys.argv[1])\n"
                "import fm_cpu_semaphore as sem\n"
                "pool = pathlib.Path(sys.argv[2])\n"
                "st = sem.pool_status(pool_dir=pool, cpu_count=2, env={})\n"
                "assert st.available and st.size == 2\n"
                "with sem.acquire_passes(1, label='dep-check', pool_dir=pool, cpu_count=2, env={}) as lease:\n"
                "    assert lease.held == 1\n"
                "guard = sem.start_guard(1, label='guard-dep-check', pool_dir=pool, cpu_count=2, env={})\n"
                "guard.release()\n"
                "assert sem.main(['size']) == 0\n"
                "assert 'sqlite3' not in sys.modules and 'fm_pipeline_admission' not in sys.modules\n"
            )
            proc = subprocess.run(
                [sys.executable, "-c", probe, str(ROOT / "bin"), str(pool_dir)],
                env={"HOME": str(home_dir), "PATH": ""},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_pool_status_and_acquire_passes_ascending_slots(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            st0 = pool_status(pool_dir=pool_dir, cpu_count=4, env={})
            self.assertTrue(st0.available)
            self.assertEqual(st0.size, 4)
            self.assertEqual(st0.held, 0)
            self.assertEqual(st0.free, 4)

            with acquire_passes(3, label="unit-three", pool_dir=pool_dir, cpu_count=4, env={}) as lease:
                self.assertEqual(lease.held, 3)
                self.assertEqual(lease.pool_size, 4)
                self.assertEqual(lease.source, "host")
                self.assertEqual(lease.slots, (0, 1, 2))
                self.assertIsNotNone(lease.token_dir)
                assert lease.token_dir is not None
                self.assertTrue(lease.token_dir.is_dir())

                child_env = lease.child_env({"EXISTING": "1"})
                self.assertEqual(child_env["FM_CPU_PASS_HELD"], "3")
                self.assertEqual(child_env["FM_CPU_PASS_TOKENS"], str(lease.token_dir))

                st1 = pool_status(pool_dir=pool_dir, cpu_count=4, env={})
                self.assertEqual(st1.held, 3)
                self.assertEqual(st1.free, 1)
                self.assertTrue(any("label=unit-three" in h.holder for h in st1.holders))

            st2 = pool_status(pool_dir=pool_dir, cpu_count=4, env={})
            self.assertEqual(st2.held, 0)
            self.assertEqual(st2.free, 4)

    def test_turnstile_prevents_multi_pass_deadlock_under_contention(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"

            def worker(idx: int) -> tuple[int, ...]:
                with acquire_passes(3, label=f"contender-{idx}", pool_dir=pool_dir, cpu_count=4, env={}) as lease:
                    time.sleep(0.03)
                    return lease.slots

            with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
                futs = [ex.submit(worker, i) for i in range(6)]
                results = [f.result(timeout=15) for f in futs]

            for slots in results:
                self.assertEqual(len(slots), 3)
                self.assertEqual(list(slots), sorted(slots))
            self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=4, env={}).held, 0)

    def test_nested_tokens_lease_without_host_slots_and_refuse_more_than_inherited(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            host_pool = Path(td) / "host-pool"
            other_pool = Path(td) / "other-pool"

            with acquire_passes(2, label="outer", pool_dir=host_pool, cpu_count=4, env={}) as outer:
                nested_env = outer.child_env({"FM_CPU_POOL_DIR": str(other_pool)})
                with acquire_passes(2, label="inner-fit", pool_dir=other_pool, cpu_count=4, env=nested_env) as inner:
                    self.assertEqual(inner.source, "nested")
                    self.assertEqual(inner.held, 2)
                    self.assertEqual(pool_status(pool_dir=other_pool, cpu_count=4, env={}).held, 0)
                    self.assertEqual(
                        sorted(p.name for p in Path(nested_env["FM_CPU_PASS_TOKENS"]).glob("*-[0-9]*.lock")),
                        ["slot-0.lock", "slot-1.lock"],
                    )

                with self.assertRaisesRegex(ValueError, "FM_CPU_PASS_HELD"):
                    with acquire_passes(3, label="inner-over", pool_dir=other_pool, cpu_count=4, env=nested_env):
                        pass
                with self.assertRaisesRegex(ValueError, "FM_CPU_PASS_HELD"):
                    start_guard(3, label="guard-over", pool_dir=other_pool, cpu_count=4, env=nested_env)
                self.assertEqual(pool_status(pool_dir=other_pool, cpu_count=4, env={}).held, 0)

            over = subprocess.run(
                [sys.executable, str(ROOT / "bin" / "fm_cpu_semaphore.py"), "run", "--passes", "2", "--", "true"],
                env={
                    "PATH": os.environ.get("PATH", ""),
                    "FM_CPU_POOL_DIR": str(other_pool),
                    "FM_CPU_PASS_ALLOW_TEST_FIXTURE": "1",
                    "FM_CPU_PASS_TEST_CPUS": "4",
                    "FM_CPU_PASS_HELD": "1",
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(over.returncode, 125, over.stderr)
            self.assertIn("--passes must not exceed FM_CPU_PASS_HELD (1)", over.stderr)
            dynamic = subprocess.run(
                [sys.executable, str(ROOT / "bin" / "fm_cpu_semaphore.py"), "run", "--dynamic", "--", "true"],
                env={"PATH": os.environ.get("PATH", ""), "FM_CPU_POOL_DIR": str(other_pool)},
                capture_output=True,
                text=True,
            )
            self.assertEqual(dynamic.returncode, 125, dynamic.stderr)

    def test_marker_only_guard_takes_no_host_slot(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            marker_env = {"FM_CPU_PASS_HELD": "1"}
            with acquire_passes(1, label="parent", pool_dir=pool_dir, cpu_count=1, env={}):
                handle = start_guard(1, label="guarded-child", pool_dir=pool_dir, cpu_count=1, env=marker_env)
                try:
                    self.assertEqual(handle.source, "nested")
                    self.assertEqual(handle.held, 1)
                    self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=1, env={}).held, 1)
                finally:
                    handle.release()

    def test_degraded_zero_marker_takes_no_host_slot_and_preserves_zero(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            unusable = Path(td) / "not-a-dir"
            unusable.write_text("file\n", encoding="utf-8")
            degraded_env = {"FM_CPU_PASS_HELD": "0", "FM_CPU_PASS_TOKENS": str(unusable)}
            with acquire_passes(1, label="holder", pool_dir=pool_dir, cpu_count=1, env={}):
                # Pool is full (1/1 held); degraded descendant must neither block nor touch host slots.
                with acquire_passes(1, label="degraded-child", pool_dir=pool_dir, cpu_count=1, env=degraded_env) as lease:
                    self.assertEqual(lease.source, "nested")
                    self.assertEqual(lease.held, 0)
                    self.assertEqual(lease.slots, ())
                    self.assertIsNone(lease.token_dir)
                    c_env = lease.child_env(degraded_env)
                    self.assertEqual(c_env["FM_CPU_PASS_HELD"], "0")
                    self.assertNotIn("FM_CPU_PASS_TOKENS", c_env)
                    self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=1, env={}).held, 1)

                # Even with an unusable pool directory, FM_CPU_PASS_HELD=0 must succeed without failing.
                handle = start_guard(1, label="degraded-guard", pool_dir=unusable, cpu_count=1, env=degraded_env)
                try:
                    self.assertEqual(handle.source, "nested")
                    self.assertEqual(handle.held, 0)
                    self.assertIsNone(handle.token_dir)
                finally:
                    handle.release()

    def test_token_directory_failure_returns_the_locked_passes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            script = (
                "import sys\n"
                "from pathlib import Path\n"
                f"sys.path.insert(0, {str(ROOT / 'bin')!r})\n"
                "import fm_cpu_semaphore as sem\n"
                f"pool = Path({str(pool_dir)!r})\n"
                "for attempt in ('lease', 'guard'):\n"
                "    try:\n"
                "        if attempt == 'lease':\n"
                "            with sem.acquire_passes(1, pool_dir=pool, cpu_count=2, env={}):\n"
                "                pass\n"
                "        else:\n"
                "            sem.start_guard(1, pool_dir=pool, cpu_count=2, env={})\n"
                "    except PermissionError:\n"
                "        print(attempt, sem.pool_status(pool_dir=pool, cpu_count=2, env={}).held)\n"
            )
            proc = subprocess.run(
                [sys.executable, "-c", script],
                env={
                    "PATH": os.environ.get("PATH", ""),
                    "FM_CPU_PASS_ALLOW_TEST_FIXTURE": "1",
                    "FM_CPU_PASS_TEST_FAULT": "token-fail",
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.split(), ["lease", "0", "guard", "0"])

    def test_nested_lease_contends_with_older_checkout_token_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tokens = Path(td) / "tokens"
            tokens.mkdir()
            old_fd = os.open(tokens / "slot-0.lock", os.O_RDWR | os.O_CREAT, 0o600)
            fcntl.flock(old_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            entered = threading.Event()
            errors: list[BaseException] = []
            env = {"FM_CPU_PASS_HELD": "1", "FM_CPU_PASS_TOKENS": str(tokens)}

            def lease() -> None:
                try:
                    with acquire_passes(
                        1, label="new-child", pool_dir=Path(td) / "pool", cpu_count=2, env=env,
                        notice_stream=io.StringIO(),
                    ) as inner:
                        self.assertEqual(inner.source, "nested")
                        entered.set()
                except BaseException as exc:
                    errors.append(exc)

            worker = threading.Thread(target=lease, daemon=True)
            try:
                worker.start()
                self.assertFalse(entered.wait(0.5), "leased a token an older child already holds")
            finally:
                os.close(old_fd)
            worker.join(10)
            self.assertTrue(entered.is_set(), errors)
            self.assertEqual(errors, [])

    def test_start_guard_handoff_keeps_pass_until_target_pid_exits(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            handle = start_guard(1, label="guarded-work", pool_dir=pool_dir, cpu_count=2, env={})
            self.assertGreater(handle.pid, 0)
            self.assertEqual(handle.held, 1)
            self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=2, env={}).held, 1)

            sleeper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
            try:
                handle.hand_off_to_pid(sleeper.pid)
                # Parent has released its own slot fds; guard process still holds the slot while sleeper lives
                time.sleep(0.15)
                self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=2, env={}).held, 1)
                sleeper.terminate()
                sleeper.wait(timeout=5)
                for _ in range(50):
                    if pool_status(pool_dir=pool_dir, cpu_count=2, env={}).held == 0:
                        break
                    time.sleep(0.05)
                self.assertEqual(pool_status(pool_dir=pool_dir, cpu_count=2, env={}).held, 0)
            finally:
                if sleeper.poll() is None:
                    sleeper.kill()
                    sleeper.wait()
                handle.release()

    def test_validation_errors_and_cli_entrypoints(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pool_dir = Path(td) / "pool"
            for bad in (0, -1, 5):
                with self.assertRaises(ValueError):
                    with acquire_passes(bad, pool_dir=pool_dir, cpu_count=4, env={}):
                        pass

            with self.assertRaises(ValueError):
                with acquire_passes(1, pool_dir=pool_dir, cpu_count=4, env={"FM_CPU_PASS_HELD": "invalid"}):
                    pass

            # CLI size and status --json
            buf = io.StringIO()
            old_out = sys.stdout
            try:
                sys.stdout = buf
                rc_sz = semaphore_main(["size"])
                self.assertEqual(rc_sz, 0)
                self.assertGreaterEqual(int(buf.getvalue().strip()), 1)
            finally:
                sys.stdout = old_out

            proc = subprocess.run(
                [sys.executable, str(ROOT / "bin" / "fm_cpu_semaphore.py"), "status", "--json"],
                env={"FM_CPU_POOL_DIR": str(pool_dir), "FM_CPU_PASS_ALLOW_TEST_FIXTURE": "1", "FM_CPU_PASS_TEST_CPUS": "3"},
                capture_output=True,
                text=True,
                check=True,
            )
            st_json = json.loads(proc.stdout)
            self.assertEqual(st_json["size"], 3)
            self.assertEqual(st_json["held"], 0)


if __name__ == "__main__":
    unittest.main()
