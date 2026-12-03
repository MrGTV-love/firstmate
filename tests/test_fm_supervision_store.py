#!/usr/bin/env python3
"""Unit and concurrency tests for bin/fm_supervision_store.py."""

from __future__ import annotations

import json
import multiprocessing
import os
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

BIN_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "bin"))
if BIN_DIR not in sys.path:
    sys.path.insert(0, BIN_DIR)

import fm_supervision_store as store_mod  # noqa: E402


class ManualClock:
    """Deterministic clock for timer and epoch tests."""

    def __init__(self, initial: int = 1700000000) -> None:
        self.epoch = initial

    def advance(self, seconds: int) -> int:
        self.epoch += seconds
        return self.epoch

    def now_int(self) -> int:
        return self.epoch

    def now_float(self) -> float:
        return float(self.epoch)


class FakePidInspector:
    """Controllable process liveness and identity oracle."""

    def __init__(self) -> None:
        self.procs: dict[int, str] = {}

    def set(self, pid: int, identity: str) -> None:
        self.procs[pid] = identity

    def kill(self, pid: int) -> None:
        self.procs.pop(pid, None)

    def alive(self, pid: str | int) -> bool:
        return int(pid) in self.procs

    def identity(self, pid: str | int) -> str | None:
        return self.procs.get(int(pid))


def _worker_append(state_dir: str, start_idx: int, count: int) -> None:
    s = store_mod.SupervisionStore(state_dir)
    for i in range(count):
        s.wake_append("signal", f"t-{start_idx}-{i}.status", f"working: item {start_idx}-{i}")


class SupervisionStoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="fm-sup-store-")
        self.state = os.path.join(self.tmp, "state")
        os.makedirs(self.state, mode=0o700)
        self.clock = ManualClock()
        self.pids = FakePidInspector()
        self.pids.set(os.getpid(), f"self:{os.getpid()}")

    def tearDown(self) -> None:
        # Ensure any read-only chmod 0555 dirs are restored before rmtree.
        for root, dirs, _ in os.walk(self.tmp):
            for d in dirs:
                try:
                    os.chmod(os.path.join(root, d), 0o700)
                except OSError:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _store(self, *, readonly: bool = False, timeout_ms: int = 10000) -> store_mod.SupervisionStore:
        return store_mod.SupervisionStore(
            self.state,
            readonly=readonly,
            clock=self.clock,
            pid_inspector=self.pids,
            timeout_ms=timeout_ms,
        )

    def test_db_invariants_mode_and_symlinks(self) -> None:
        s = self._store()
        seq = s.wake_append("signal", "a.status", "done: ok")
        self.assertEqual(seq, 1)
        st = os.lstat(s.db_path)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        conn = sqlite3.connect(s.db_path)
        self.assertEqual(conn.execute("PRAGMA application_id").fetchone()[0], 0x464D5356)
        self.assertEqual(conn.execute("PRAGMA user_version").fetchone()[0], 1)
        self.assertEqual(conn.execute("PRAGMA journal_mode").fetchone()[0].lower(), "wal")
        conn.close()

        # Store connection enforces PRAGMA foreign_keys = ON (orphan claim rejected, delete cascades)
        sc = self._store()._open_rw()
        try:
            self.assertEqual(sc.execute("PRAGMA foreign_keys").fetchone()[0], 1)
            with self.assertRaises(sqlite3.IntegrityError):
                sc.execute("INSERT INTO actor_claims(seq, actor, claimed_at) VALUES(99999, 'main', 1)")
        finally:
            sc.close()

        # Symlink refusal on state dir & db_path
        sym_state = os.path.join(self.tmp, "sym-state")
        os.symlink(self.state, sym_state)
        with self.assertRaises(store_mod.UnsafePathError):
            store_mod.SupervisionStore(sym_state).wake_append("check", "k", "p")

        sym_db_dir = os.path.join(self.tmp, "sym-db-state")
        os.makedirs(sym_db_dir)
        os.symlink(s.db_path, os.path.join(sym_db_dir, "supervision.sqlite"))
        with self.assertRaises(store_mod.UnsafePathError):
            store_mod.SupervisionStore(sym_db_dir).wake_count()

    def test_foreign_readonly_zero_mutation_and_immutable_fallback(self) -> None:
        foreign = os.path.join(self.tmp, "foreign-state")
        os.makedirs(foreign)
        # Case 1: absent DB -> readonly returns empty and creates 0 files.
        ro = store_mod.SupervisionStore(foreign, readonly=True)
        self.assertEqual(ro.wake_oldest_actionable_row(), "")
        self.assertEqual(os.listdir(foreign), [])

        # Case 2: 0-byte DB -> readonly creates 0 bytes and returns empty.
        zero_db = os.path.join(foreign, "supervision.sqlite")
        with open(zero_db, "wb"):
            pass
        self.assertEqual(ro.wake_oldest_actionable_row(), "")
        self.assertEqual(os.listdir(foreign), ["supervision.sqlite"])

        # Case 3: symlinked foreign DB -> refuses cleanly.
        real_store = self._store()
        real_store.wake_append("check", "x", "p")
        sym_foreign = os.path.join(self.tmp, "sym-foreign")
        os.makedirs(sym_foreign)
        os.symlink(real_store.db_path, os.path.join(sym_foreign, "supervision.sqlite"))
        with self.assertRaises(store_mod.UnsafePathError):
            store_mod.SupervisionStore(sym_foreign, readonly=True).wake_oldest_actionable_row()

        # Case 4: populated DB cleanly closed (no -wal/-shm) inside chmod 0555 dir -> ?immutable=1 fallback succeeds!
        foreign2 = os.path.join(self.tmp, "foreign-ro")
        s2 = store_mod.SupervisionStore(foreign2, clock=self.clock, pid_inspector=self.pids)
        s2.wake_append("check", "m:1", "check: foreign row")
        # Force checkpoint and remove WAL/SHM to test chmod 0555 directory without sidecars.
        conn = sqlite3.connect(s2.db_path)
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        conn.close()
        for suf in ("-wal", "-shm"):
            if os.path.exists(s2.db_path + suf):
                os.unlink(s2.db_path + suf)
        os.chmod(foreign2, 0o555)
        ro2 = store_mod.SupervisionStore(foreign2, readonly=True)
        row = ro2.wake_oldest_actionable_row()
        self.assertIn("\tcheck\tm:1\tcheck: foreign row", row)
        self.assertEqual(os.listdir(foreign2), ["supervision.sqlite"])

    def test_wake_coalescing_and_prune(self) -> None:
        s = self._store()
        s1 = s.wake_append("check", f"{self.state}/t1.check.sh#event:e1", "check: ev1")
        s2 = s.wake_append("check", f"{self.state}/t1.check.sh#event:e1", "check: ev1-dup")
        self.assertEqual(s1, s2)
        s3 = s.wake_append("stale", "win-1", "stale: win-1")
        s4 = s.wake_append("signal", "t1.status", "working: hi")
        self.assertEqual(len(s.wake_list()), 3)
        self.assertEqual(s.wake_rows_queued([s1, s3, s4, 999]), [s1, s3, s4])
        s.wake_prune_task("t1", "win-1")
        self.assertEqual(s.wake_list(), [])

    def test_recovery_lifecycle_and_handover(self) -> None:
        s = self._store()
        self.assertEqual(s.recovery_snapshot(), "")
        act, tok0 = s.recovery_arm_check()
        self.assertEqual((act, tok0), ("none", ""))

        s.wake_append("signal", "a.status", "done: x")
        tok = s.recovery_snapshot()
        self.assertTrue(tok.startswith("pending:downtime:"))
        gen = tok.rsplit(":", 1)[-1]

        act, atok = s.recovery_arm_check()
        self.assertEqual(act, "recover")
        self.assertTrue(atok.startswith("announced:downtime:"))

        htok = s.recovery_begin_handling(gen)
        self.assertEqual(htok, f"announced:handling:{gen}")

        # Handover snapshot + restore across clean acked takeover
        snap_tok, snap_seq = s.recovery_handover_snapshot()
        self.assertEqual(snap_seq, 1)
        s.recovery_ack(gen)
        acked_tok = s.recovery_snapshot()
        self.assertEqual(acked_tok, f"acked:handling:{gen}")

        s.recovery_publish(kind="downtime", source="watcher")
        s.recovery_handover_restore(acked_tok, snap_seq)
        self.assertEqual(s.recovery_snapshot(), acked_tok)

    def test_branch_grant_and_two_phase_drain_ack(self) -> None:
        s = self._store()
        branch_pid = 42424
        self.pids.set(branch_pid, "pi:branch")
        s1 = s.wake_append("signal", "task-a.status", "working: ok")
        s2 = s.wake_append("check", "inbox-1", "check: captain inbox note n1")

        # Main claims s1 first -> publish s1 for branch must fail with exit 3
        s.grant_activate(branch_pid, "gen-1")
        pres = s.drain_present(actor="main")
        self.assertEqual(pres["status"], "ok")
        self.assertEqual(len(pres["rows"]), 2)
        self.assertTrue(bool(pres["main_hold_token"]))
        self.assertFalse(s.drain_main_unpresented())

        # Re-test fresh branch exclusive grant after releasing
        s.wake_prune_task("task-a")
        s3 = s.wake_append("signal", "task-b.status", "working: b")
        self.assertTrue(s.drain_main_unpresented())
        s.grant_publish("gen-1", [s3])
        self.assertEqual(s.drain_pending_count("branch"), 1)

        # Two-phase ack: prepare -> abort -> prepare -> commit with held note
        prep = s.drain_ack_prepare("main", s2)
        self.assertEqual(prep["inbox_pairs"], [(s2, "n1")])
        s.drain_ack_abort(prep["batch_id"])

        prep2 = s.drain_ack_prepare("main", s2)
        commit = s.drain_ack_commit(
            prep2["batch_id"],
            s.recovery_snapshot().rsplit(":", 1)[-1],
            keep_unacked_notes=True,
            held_note_ids=["n1"],
        )
        self.assertEqual(commit["removed"], 0)
        self.assertEqual(s.wake_rows_queued([s2]), [s2])

        # Dead branch owner is automatically reclaimed on next drain
        self.pids.kill(branch_pid)
        self.assertEqual(s.drain_pending_count("main"), 2)

    def test_legacy_dotfile_import(self) -> None:
        # Seed legacy dotfiles BEFORE instantiating SupervisionStore
        status_p = os.path.join(self.state, "task-leg.status")
        with open(status_p, "w", encoding="utf-8") as fh:
            fh.write("working [at=100]: start\nneeds-decision [key=k1]: choose\n")
        ident, size, _ = store_mod.file_identity_and_size(status_p)
        sig = store_mod.compute_observed_signature(status_p)

        with open(os.path.join(self.state, ".wake-queue"), "w", encoding="utf-8") as fh:
            fh.write("1700000001\t10\tsignal\ttask-leg.status\tneeds-decision: x\n")
        with open(os.path.join(self.state, ".wake-queue.seq"), "w", encoding="utf-8") as fh:
            fh.write("10\n")
        with open(os.path.join(self.state, ".watcher-down"), "w", encoding="utf-8") as fh:
            fh.write("pending:downtime:legacy-gen\n")
        with open(os.path.join(self.state, ".status-presentation-cursor"), "w", encoding="utf-8") as fh:
            fh.write(f"task-leg\t{ident}\t{size}\t{size}\n")
        with open(os.path.join(self.state, ".seen-task-leg_status"), "w", encoding="utf-8") as fh:
            fh.write(f"v2\t{sig}\t{size}@{ident}\n")

        s = self._store()
        rows = s.wake_list()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["seq"], 10)
        self.assertEqual(s.wake_append("check", "next", "after"), 11)
        self.assertEqual(s.recovery_snapshot(), "pending:downtime:legacy-gen")
        for legacy_name in (".wake-queue", ".wake-queue.seq", ".watcher-down", ".status-presentation-cursor", ".seen-task-leg_status"):
            self.assertFalse(os.path.exists(os.path.join(self.state, legacy_name)))

    def test_status_fold_incremental_home_appends_and_read_limit(self) -> None:
        s = self._store()
        status_p = os.path.join(self.state, "lane1.status")
        with open(status_p, "w", encoding="utf-8") as fh:
            fh.write("working [at=100]: step 1\nneeds-decision [key=q1]: pick\n")
        dec = s.status_open_decisions_incremental(status_p)
        self.assertEqual([(d.key, d.verb) for d in dec], [("q1", "needs-decision")])

        # Self-announced resolve via real append helper skips re-signaling
        append_sh = os.path.join(BIN_DIR, "fm-status-append.sh")
        if os.path.exists(append_sh):
            rc = s.status_append_self_announced(status_p, ["resolved [key=q1]: answered"])
            # First append advances only when classified already caught up; record home append is always recorded
            self.assertIn(rc, (0, 1))
        self.assertEqual(s.status_open_decisions_incremental(status_p), [])

        # Enforced read limit fails before allocation (cold file and unread suffix past cap)
        cold_p = os.path.join(self.state, "lane2.status")
        with open(cold_p, "w", encoding="utf-8") as fh:
            fh.write("working [at=100]: over the thirty byte read limit\n")
        old_cap = os.environ.get("FM_STATUS_CAP_BYTES")
        old_res = os.environ.get("FM_STATUS_CAP_RESERVE_BYTES")
        try:
            os.environ["FM_STATUS_CAP_BYTES"] = "20"
            os.environ["FM_STATUS_CAP_RESERVE_BYTES"] = "10"
            with self.assertRaises(store_mod.ReadLimitError) as cm:
                s.status_fold_whole(cold_p)
            self.assertEqual(cm.exception.exit_code, 2)
            with open(status_p, "a", encoding="utf-8") as fh:
                fh.write("working [at=200]: appended bytes past limit\n")
            with self.assertRaises(store_mod.ReadLimitError) as cm2:
                s.status_fold_whole(status_p)
            self.assertEqual(cm2.exception.exit_code, 2)
        finally:
            for k, old in (("FM_STATUS_CAP_BYTES", old_cap), ("FM_STATUS_CAP_RESERVE_BYTES", old_res)):
                if old is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = old

    def test_timers_autoarm_secondmate_and_away(self) -> None:
        s = self._store()
        p1 = 1001
        p2 = 1002
        self.pids.set(p1, "claude:1")
        self.pids.set(p2, "claude:2")

        c1 = s.timers_autoarm_claim_next(p1, grace=300)
        self.assertEqual(c1["status"], "claimed")
        self.assertTrue(s.timers_autoarm_claim_open(300))
        c2 = s.timers_autoarm_claim_next(p2, grace=300)
        self.assertEqual(c2["status"], "open")

        self.assertEqual(s.timers_autoarm_write_owned(c1["epoch"], p1, "rewake", session_pid=str(p1), recovery_gen="g1"), 0)
        # Superseded writer returns 2
        self.assertEqual(s.timers_autoarm_write_owned(c1["epoch"] + 99, p1, "failed"), 2)

        # Secondmate two-phase stall monitor
        row_txt = "1700000000\t7\tsignal\tmate.status\tworking: go"
        p_plan = s.timers_secondmate_stall_eval("sm1", "plan", row_text=row_txt, threshold=300)
        self.assertEqual(p_plan["action"], "progress_reset")
        self.clock.advance(350)
        p_plan2 = s.timers_secondmate_stall_eval("sm1", "plan", row_text=row_txt, threshold=300)
        self.assertEqual(p_plan2["action"], "probe_ring_or_escalate")
        s.timers_secondmate_stall_eval("sm1", "commit", row_key=p_plan2["row_key"], outcome="escalate")
        self.assertIn("secondmate-wake-loop-sm1-1700000000-7", s.wake_queued_keys("check"))

        # Away escalations + note seen + overdue forwarded + budget + pane timers
        s.timers_away_escalate_add("escalation 1")
        items = s.timers_away_escalate_prepare_flush()
        self.assertEqual(len(items), 1)
        s.timers_away_escalate_commit_flush(items[0]["id"])
        self.assertEqual(s.timers_away_escalate_prepare_flush(), [])
        self.assertFalse(s.timers_away_overdue_forwarded("loop1", "id1", 300, "overdue open work: loop1"))
        self.assertTrue(s.timers_away_overdue_forwarded("loop1", "id1", 300, "overdue open work: loop1"))

        ev1 = s.timers_evaluate_pane("win1", "t1", "hashA", stale_warn_secs=60)
        self.assertEqual(ev1["action"], "active")
        self.assertIsNone(ev1["stale_since"])
        ev2 = s.timers_evaluate_pane("win1", "t1", "hashA", stale_warn_secs=60)
        self.assertEqual(ev2["action"], "aging")
        self.assertIsNone(ev2["stale_since"])
        s.timers_window_mark("win1", "t1", {"stale_since": self.clock.now_int()})
        self.clock.advance(65)
        ev3 = s.timers_evaluate_pane("win1", "t1", "hashA", stale_warn_secs=60)
        self.assertEqual(ev3["action"], "stale")
        s.timers_window_mark("win1", "t1", {"stale_since": None})
        ev3b = s.timers_evaluate_pane("win1", "t1", "hashA", stale_warn_secs=60)
        self.assertIsNone(ev3b["stale_since"])
        self.assertEqual(ev3b["action"], "aging")
        s.timers_window_mark("win1", "t1", {"stale_since": None})
        self.clock.advance(65)
        ev_cleared = s.timers_evaluate_pane("win1", "t1", "hashA", stale_warn_secs=60)
        self.assertEqual((ev_cleared["action"], ev_cleared["stale_since"]), ("aging", None))
        self.assertIsNone(s.timers_window_get("win1")["stale_since"])
        ev4 = s.timers_evaluate_pane("win1", "t1", "hashB", stale_warn_secs=60)
        self.assertEqual(ev4["action"], "changed")

        b1 = s.timers_budget_account("sess1", "block")
        self.assertEqual(b1["count"], 1)

    def test_branch_scope_offer_presentation_and_wait_identity(self) -> None:
        s = self._store()
        with open(os.path.join(self.state, "t1.meta"), "w", encoding="utf-8") as fh:
            fh.write("project=/tmp/p1\nwindow=win-1\nkind=ship\n")
        with open(os.path.join(self.state, "sm1.meta"), "w", encoding="utf-8") as fh:
            fh.write("project=/tmp/p2\nwindow=win-sm\nkind=secondmate\n")

        # Routed ordinary signal + main-only check + needs-decision signal
        with open(os.path.join(self.state, "t1.status"), "w", encoding="utf-8") as fh:
            fh.write("paused [at=100] [key=p1]: waiting until 2026-12-01T12:00:00Z\n")
        with open(os.path.join(self.state, "sm1.status"), "w", encoding="utf-8") as fh:
            fh.write("working [at=100]: quiet\nneeds-decision [key=q1]: pick\n")

        s1 = s.wake_append("signal", "t1.status", "working: progress")
        s2 = s.wake_append("check", "x-mention", "check: pending mention")
        _s3 = s.wake_append("signal", "sm1.status", "working: span has decision")

        scope = s.grant_branch_scope(heartbeat=False, afk=False)
        self.assertTrue(scope["eligible"])
        self.assertEqual(scope["eligibleSeqs"], [str(s1)])
        self.assertEqual(scope["eligibleTasks"], ["t1"])
        self.assertFalse(scope["corrupted"])

        offer_check = s.grant_branch_offer("check: pending mention", afk=False)
        self.assertFalse(offer_check["eligible"])
        offer_away = s.grant_branch_offer("check: pending mention", afk=True)
        self.assertTrue(offer_away["eligible"])
        self.assertTrue(offer_away["awayOnly"])
        self.assertIn(str(s2), offer_away["scope"]["eligibleSeqs"])

        # Wait identity + paused until + dated decisions
        wid = s.status_declared_wait_identity(os.path.join(self.state, "t1.status"))
        self.assertIsNotNone(wid)
        self.assertTrue(wid.startswith("p1:"))
        dated = s.status_open_decisions_dated(os.path.join(self.state, "sm1.status"), with_identity=True)
        self.assertEqual(len(dated), 1)
        self.assertIn("q1\tneeds-decision\t", dated[0])

        # Presentation prepare & commit advances fold and presentation offsets
        prep = s.status_presentation_prepare(actor="main", raw_rows=[])
        self.assertTrue(any(d["task"] == "sm1" and d["key"] == "q1" for d in prep["open_decisions"]))
        s.status_presentation_commit(prep["cursor_updates"])
        prep2 = s.status_presentation_prepare(actor="main", raw_rows=[])
        self.assertEqual(prep2["unread"], [])

    def test_concurrent_multiprocess_appends_and_nowait_busy(self) -> None:
        # Ensure DB initialized cleanly under multi-process load
        procs = [
            multiprocessing.Process(target=_worker_append, args=(self.state, w, 10))
            for w in range(4)
        ]
        for p in procs:
            p.start()
        for p in procs:
            p.join(timeout=20)
            self.assertEqual(p.exitcode, 0)
        s = self._store()
        self.assertEqual(s.wake_count(), 40)

        # --no-wait exits 75 when another connection holds IMMEDIATE transaction
        holder = sqlite3.connect(s.db_path, isolation_level=None)
        holder.execute("BEGIN IMMEDIATE")
        try:
            env = dict(os.environ, FM_STATE_OVERRIDE=self.state)
            res = subprocess.run(
                [sys.executable, os.path.join(BIN_DIR, "fm_supervision_store.py"), "wake", "append", "--no-wait", "check", "k", "p"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(res.returncode, 75)
        finally:
            holder.execute("ROLLBACK")
            holder.close()

    def test_identity_parity_dotfile_exclusion_and_corrupt_cursor(self) -> None:
        s = self._store()
        st_path = os.path.join(self.state, "parity.status")
        with open(st_path, "w", encoding="utf-8") as fh:
            fh.write("needs-decision [key=p1]: inspect identity parity\n")
        dot_path = os.path.join(self.state, ".status-cap-alerted.parity.status")
        with open(dot_path, "w", encoding="utf-8") as fh:
            fh.write("fake alert\n")
        lnk_path = os.path.join(self.state, "link.status")
        os.symlink(st_path, lnk_path)

        py_ident, py_sz, _ = store_mod.file_identity_and_size(st_path)
        py_sig = store_mod.compute_observed_signature(st_path)
        py_lnk_sig = store_mod.compute_observed_signature(lnk_path)

        bash_out = subprocess.check_output(
            [
                "/bin/bash",
                "-c",
                '. "$1/fm-classify-lib.sh"; printf "%s\\n%s\\n%s\\n" "$(_fm_open_decisions_file_ident "$2")" "$(status_observed_signature "$2")" "$(status_observed_signature "$3")"',
                "_",
                BIN_DIR,
                st_path,
                lnk_path,
            ],
            text=True,
        ).splitlines()
        self.assertEqual(py_ident, bash_out[0])
        self.assertEqual(py_sig, bash_out[1])
        self.assertEqual(py_lnk_sig, bash_out[2])

        # Dotfiles starting with '.' are ignored across signal, presentation, and snapshot scans
        os.unlink(lnk_path)
        sigs = s.status_scan_signals(consumer="watcher")
        self.assertEqual([x["task_id"] for x in sigs], ["parity"])
        snaps = s.status_snapshot_all()
        self.assertEqual([x[0] for x in snaps], ["parity"])
        prep = s.status_presentation_prepare(actor="main", raw_rows=[])
        self.assertEqual([x["task"] for x in prep["open_decisions"]], ["parity"])

        # Corrupt open_decisions_json resets fold_offset and fold_version
        s.status_presentation_commit(prep["cursor_updates"])
        conn = sqlite3.connect(s.db_path)
        conn.execute("UPDATE status_cursors SET open_decisions_json = '{bad-json' WHERE task_id = 'parity'")
        conn.commit()
        conn.close()
        re_items = s.status_open_decisions_incremental(st_path)
        self.assertEqual([(d.key, d.verb) for d in re_items], [("p1", "needs-decision")])

    def test_secondmate_stall_eval_foreign_state_and_sh(self) -> None:
        foreign = os.path.join(self.tmp, "foreign_state")
        os.makedirs(foreign, exist_ok=True)
        store_script = os.path.join(BIN_DIR, "fm_supervision_store.py")

        # Absent foreign store returns none and creates zero bytes/files in foreign state
        res_empty = subprocess.check_output(
            [
                sys.executable,
                store_script,
                "timers",
                "secondmate-stall-eval",
                "--state",
                self.state,
                "--foreign-state",
                foreign,
                "--task",
                "mate-a",
                "--phase",
                "plan",
                "--threshold",
                "1",
                "--sh",
            ],
            text=True,
        )
        self.assertIn("SM_ACTION=none", res_empty)
        self.assertEqual(os.listdir(foreign), [])

        # Present foreign row transitions progress_reset -> probe_ring_or_escalate -> escalate without mutating foreign
        f_store = store_mod.SupervisionStore(foreign)
        f_store.wake_append("check", "k1", "check: foreign queued work")
        before_files = sorted(os.listdir(foreign))

        out_sh = subprocess.check_output(
            [
                "/bin/bash",
                "-c",
                'eval "$("$1" "$2" timers secondmate-stall-eval --state "$3" --foreign-state "$4" --task mate-a --phase plan --threshold 0 --sh)"'
                ' && printf "%s|%s\\n" "$SM_ACTION" "$SM_ROW_KEY"',
                "_",
                sys.executable,
                store_script,
                self.state,
                foreign,
            ],
            text=True,
        ).strip()
        action1, rkey1 = out_sh.split("|", 1)
        self.assertEqual(action1, "progress_reset")
        self.assertTrue(rkey1)

        out_sh2 = subprocess.check_output(
            [
                "/bin/bash",
                "-c",
                'eval "$("$1" "$2" timers secondmate-stall-eval --state "$3" --foreign-state "$4" --task mate-a --phase plan --threshold 0 --sh)"'
                ' && printf "%s|%s\\n" "$SM_ACTION" "$SM_ROW_KEY"',
                "_",
                sys.executable,
                store_script,
                self.state,
                foreign,
            ],
            text=True,
        ).strip()
        self.assertEqual(out_sh2, f"probe_ring_or_escalate|{rkey1}")

        out_commit = subprocess.check_output(
            [
                "/bin/bash",
                "-c",
                'eval "$("$1" "$2" timers secondmate-stall-eval --state "$3" --task mate-a --phase commit --row-key "$4" --outcome escalate --sh)"'
                ' && printf "%s|%s\\n" "$SM_ACTION" "$SM_REASON"',
                "_",
                sys.executable,
                store_script,
                self.state,
                rkey1,
            ],
            text=True,
        ).strip()
        self.assertTrue(out_commit.startswith("escalated|check: secondmate wake-loop stalled: mate=mate-a "), out_commit)
        self.assertEqual(sorted(os.listdir(foreign)), before_files)

    def test_golden_corpus_line_boundaries_splits_and_carry(self) -> None:
        corpus = (
            "working: started\n"
            "needs-decision: keyless question one\n"
            "continuation prose: with a colon that is not a verb\n"
            "needs-decision [key=api-shape]: REST or RPC\n"
            "blocked [at=10:30] [key=access]: waiting on a login\n"
            "note: an informational line\n"
            "needs-decision: [key=note-head] key written after the colon\n"
            "resolved [key=api-shape]: REST\n"
            "needs-decision corr=0123456789abcdef [key=corr-open]: answered via corr\n"
            "needs-decision [key=pending-reply-abc]: unrelated takeover attempt\n"
            "needs-decision [key=pending-reply-def]: pending-reply-missed: parent owned\n"
            "blocked [key=bad slug!]: rejected slug\n"
            "blocked [key=colonless] no colon on this keyed line\n"
            "resolved: keyless closes default\n"
            "captain-held [key=access]: tracked by fm-access\n"
            "resolved corr=0123456789abcdef [key=corr-open]: closed via corr\n"
            "paused: waiting for CI\n"
            "needs-decision [key=late]: opened after the pause\n"
            "done: phase one finished\n"
            "needs-decision [key=after-done]: opened after a terminal line\n"
            "resolved [key=pending-reply-def]: pending-reply-resolved: parent closed\n"
            "failed [at=1791400000]: a failure line\n"
            "blocked [key=tail]: the last line has no newline"
        ).encode("utf-8")

        s = self._store()
        st_path = os.path.join(self.state, "golden.status")
        meta_path = os.path.join(self.state, "golden.meta")
        copy_dir = os.path.join(self.tmp, "copy_state")
        os.makedirs(copy_dir, exist_ok=True)
        copy_path = os.path.join(copy_dir, "golden.status")

        boundaries = [0]
        splits: list[int] = []
        pos = 0
        for raw_line in corpus.splitlines(keepends=True):
            if len(raw_line) > 5:
                splits.append(pos + 3)
            pos += len(raw_line)
            if raw_line.endswith(b"\n"):
                boundaries.append(pos)

        for kind in ("ship", "scout", "secondmate"):
            with open(meta_path, "w", encoding="utf-8") as fh:
                fh.write(f"kind={kind}\n")
            with open(os.path.join(copy_dir, "golden.meta"), "w", encoding="utf-8") as fh:
                fh.write(f"kind={kind}\n")
            with open(st_path, "wb") as fh:
                fh.write(corpus)
            s.status_retire_task("golden")
            ref = [(d.key, d.verb, d.note) for d in s.status_fold_whole(st_path)]
            self.assertTrue(ref)
            for k in boundaries + splits + [len(corpus)]:
                s.status_retire_task("golden")
                s.status_open_decisions_incremental(st_path, captured_end=k)
                seeded = [(d.key, d.verb, d.note) for d in s.status_fold_whole(st_path)]
                self.assertEqual(seeded, ref)
                done_inc = [(d.key, d.verb, d.note) for d in s.status_open_decisions_incremental(st_path)]
                self.assertEqual(done_inc, ref)
                if k in boundaries:
                    s.status_open_decisions_incremental(st_path, captured_end=k)
                    self.assertEqual(s.status_open_decisions_cursor_offset(st_path), k)
                elif 0 < k < len(corpus):
                    s.status_open_decisions_incremental(st_path, captured_end=k)
                    self.assertEqual(s.status_open_decisions_cursor_offset(st_path), 0)

            # Carry valid newline-ended checkpoint onto copy, refuse mismatched identity or truncated copy
            with open(st_path, "ab") as fh:
                fh.write(b"\n")
            s.status_open_decisions_incremental(st_path)
            ident, full_sz, _ = store_mod.file_identity_and_size(st_path)
            with open(copy_path, "wb") as fh:
                fh.write(corpus + b"\n")
            copy_store = store_mod.SupervisionStore(copy_dir)
            copy_store.status_retire_task("golden")
            s.status_checkpoint_carry(st_path, copy_path, ident)
            self.assertEqual(copy_store.status_open_decisions_cursor_offset(copy_path), full_sz)
            copy_store.status_retire_task("golden")
            s.status_checkpoint_carry(st_path, copy_path, "strong:0:0:wrong")
            self.assertEqual(copy_store.status_open_decisions_cursor_offset(copy_path), 0)

    def test_legacy_import_spills_sequence_checkpoint_ranges_and_timer(self) -> None:
        st_match = os.path.join(self.state, "task-a.status")
        with open(st_match, "w", encoding="utf-8") as fh:
            fh.write("needs-decision [key=k1]: pick one\n")
        ident_a, sz_a, _ = store_mod.file_identity_and_size(st_match)
        st_rot = os.path.join(self.state, "task-b.status")
        with open(st_rot, "w", encoding="utf-8") as fh:
            fh.write("working: new file\n")

        with open(os.path.join(self.state, ".wake-queue"), "w", encoding="utf-8") as fh:
            fh.write("100\t3\tcheck\tk-old\tcheck: old row\n")
        with open(os.path.join(self.state, ".wake-queue.seq"), "w", encoding="utf-8") as fh:
            fh.write("10\n")
        with open(os.path.join(self.state, ".wake-spill.0000000002"), "w", encoding="utf-8") as fh:
            fh.write("check\nk-sp2\ncheck: spill two\n")
        with open(os.path.join(self.state, ".wake-spill.0000000001"), "w", encoding="utf-8") as fh:
            fh.write("signal\nk-sp1\nworking: spill one\n")

        cfg = store_mod.ClassifyConfig.from_env()
        fold_sig = cfg.fold_signature_for_kind("unknown")
        with open(os.path.join(self.state, ".task-a.open-decisions-cursor"), "w", encoding="utf-8") as fh:
            fh.write(f"version={fold_sig}\noffset={sz_a}\nident={ident_a}\nk1\tneeds-decision\tpick one\n")
        with open(os.path.join(self.state, ".task-a.home-appends"), "w", encoding="utf-8") as fh:
            fh.write(f"v1\nident={ident_a}\n0\t{sz_a}\n")
        with open(os.path.join(self.state, ".task-b.home-appends"), "w", encoding="utf-8") as fh:
            fh.write("v1\nident=strong:999:999:stale\n0\t10\n")
        with open(os.path.join(self.state, ".subsuper-pause-until-due-task-a"), "w", encoding="utf-8") as fh:
            fh.write("5555\n")

        s = self._store()
        new_seq = s.wake_append("check", "k-after", "check: after import")
        self.assertGreater(new_seq, 12)
        rows = s.wake_list()
        self.assertEqual([r["wake_key"] for r in rows], ["k-old", "k-sp1", "k-sp2", "k-after"])
        self.assertFalse(os.path.exists(os.path.join(self.state, ".wake-spill.0000000001")))

        conn = sqlite3.connect(s.db_path)
        try:
            seq_rows = conn.execute("SELECT seq FROM sqlite_sequence WHERE name = 'wake_queue'").fetchall()
            self.assertEqual(len(seq_rows), 1)
            timer_row = conn.execute("SELECT pause_until_due FROM away_daemon_timers WHERE task_key = 'task-a'").fetchone()
            self.assertEqual(timer_row, (5555,))
        finally:
            conn.close()

        self.assertEqual(s.status_open_decisions_cursor_offset(st_match), sz_a)
        self.assertEqual([(d.key, d.verb) for d in s.status_open_decisions_incremental(st_match)], [("k1", "needs-decision")])
        self.assertTrue(s.status_home_appends_covers(st_match, 0, sz_a))
        self.assertFalse(s.status_home_appends_covers(st_rot, 0, 10))

    def test_legacy_sources_survive_a_failed_import_commit(self) -> None:
        q_path = os.path.join(self.state, ".wake-queue")
        with open(q_path, "w", encoding="utf-8") as fh:
            fh.write("100\t1\tcheck\tk1\tcheck: durable\n")
        note_dir = os.path.join(self.state, ".subsuper-note-wakes")
        os.makedirs(note_dir, exist_ok=True)
        note_file = os.path.join(note_dir, "n1")
        with open(note_file, "w", encoding="utf-8") as fh:
            fh.write("1\n")

        conn = sqlite3.connect(":memory:")
        conn.row_factory = sqlite3.Row
        for stmt in store_mod.SCHEMA_SQL.split(";"):
            if stmt.strip():
                conn.execute(stmt)
        imported = store_mod._import_legacy_dotfiles_once(conn, self.state, 1000, lambda _conn: None)
        conn.rollback()
        conn.close()
        self.assertTrue(os.path.exists(q_path), "import helper must not unlink before commit")
        self.assertTrue(os.path.exists(note_file), "import helper must not unlink note files before commit")
        self.assertIn(q_path, imported)
        self.assertIn(note_file, imported)
        self.assertIn(note_dir, imported)

    def test_readonly_views_read_legacy_queue_before_first_write(self) -> None:
        with open(os.path.join(self.state, ".wake-queue"), "w", encoding="utf-8") as fh:
            fh.write("100\t1\tcheck\tk1\tcheck: branch owned\n100\t2\tcheck\tk2\tcheck: main owned\n")
        with open(os.path.join(self.state, ".branch-eligible-owner"), "w", encoding="utf-8") as fh:
            fh.write("fm-branch-eligible-owner-v1\n4242\nid-4242\ngen-1\n")
        with open(os.path.join(self.state, ".branch-eligible-rows"), "w", encoding="utf-8") as fh:
            fh.write("1\n")
        self.pids.set(4242, "id-4242")
        ro = self._store(readonly=True)
        self.assertEqual(ro.wake_count(), 2)
        self.assertEqual([r["seq"] for r in ro.wake_list()], [1, 2])
        self.assertEqual(ro.wake_queued_keys("check"), ["k1", "k2"])
        self.assertEqual(ro.wake_rows_queued([1, 2, 9]), [1, 2])
        self.assertEqual([r["seq"] for r in ro.drain_queued_rows()], [2])
        self.assertEqual(ro.drain_pending_count("main"), 1)
        self.assertEqual(ro.drain_pending_count("branch"), 1)
        self.assertTrue(ro.drain_main_unpresented())
        self.assertFalse(os.path.exists(ro.db_path))

    def test_prune_matches_check_event_prefix_literally(self) -> None:
        s = self._store()
        s.wake_append("check", f"{self.state}/lane_a.check.sh#event:1", "check: lane_a")
        s.wake_append("check", f"{self.state}/laneXa.check.sh#event:1", "check: laneXa")
        s.wake_append("check", f"{self.state}/LANE_A.check.sh#event:1", "check: LANE_A")
        deleted = s.wake_prune_task("lane_a")
        self.assertEqual(deleted, 1)
        remaining = [r["wake_key"] for r in s.wake_list()]
        self.assertEqual(
            remaining,
            [f"{self.state}/laneXa.check.sh#event:1", f"{self.state}/LANE_A.check.sh#event:1"],
        )

    def test_branch_ack_cannot_consume_rows_after_its_grant_is_released(self) -> None:
        self.pids.set(7001, "branch-7001")
        s = self._store()
        s1 = s.wake_append("check", "k1", "check: item 1")
        s.grant_activate(7001, "gen-a", pid_identity="branch-7001")
        s.grant_publish("gen-a", [s1])
        prep = s.drain_ack_prepare("branch", s1, owner_pid=7001)
        self.assertEqual(prep["status"], "ok")
        s.grant_release("gen-a")
        # Main now claims and owns s1; old branch batch must not delete it.
        main_prep = s.drain_ack_prepare("main", s1, owner_pid=os.getpid())
        self.assertEqual(main_prep["status"], "ok")
        res = s.drain_ack_commit(prep["batch_id"], "")
        self.assertEqual(res["status"], "missing_branch_grant")
        self.assertEqual(s.wake_count(), 1)

    def test_status_rotation_resets_other_consumers_cursor_state(self) -> None:
        s = self._store()
        st = os.path.join(self.state, "rot.status")
        with open(st, "w", encoding="utf-8") as fh:
            fh.write("needs-decision [key=old]: before rotate\n")
        s.status_open_decisions_incremental(st)
        prep1 = s.status_presentation_prepare(actor="main", raw_rows=[])
        s.status_presentation_commit(prep1["cursor_updates"])
        self.assertGreater(s.status_open_decisions_cursor_offset(st), 0)

        # Replace status file with a new inode and new decision.
        tmp_st = st + ".new"
        with open(tmp_st, "w", encoding="utf-8") as fh:
            fh.write("needs-decision [key=new]: after rotate\n")
        os.replace(tmp_st, st)
        new_ident, new_sz, _ = store_mod.file_identity_and_size(st)
        s.status_commit_signal(st, consumer="watcher", endpoint=new_sz, file_ident=new_ident)

        # Watcher commit must have reset presentation & fold offsets so drain sees the new decision.
        self.assertEqual(s.status_open_decisions_cursor_offset(st), 0)
        prep2 = s.status_presentation_prepare(actor="main", raw_rows=[])
        self.assertEqual([(d["task"], d["key"]) for d in prep2["open_decisions"]], [("rot", "new")])


    def test_wait_identity_scan_does_not_rebind_cursor_after_rotation(self) -> None:
        s = self._store()
        st = os.path.join(self.state, "race.status")
        with open(st, "w", encoding="utf-8") as fh:
            fh.write("paused [at=100] [key=p1]: waiting until 2026-12-01T12:00:00Z\n")
        real_cksum = store_mod._posix_cksum
        rotated: list[int] = []

        def rotate_then_cksum(data: bytes) -> int:
            if not rotated:
                rotated.append(1)
                tmp_st = st + ".new"
                with open(tmp_st, "w", encoding="utf-8") as fh:
                    fh.write("needs-decision [key=new]: after rotate\n")
                os.replace(tmp_st, st)
                s.status_open_decisions_incremental(st)
            return real_cksum(data)

        with mock.patch.dict(os.environ, {"FM_STATUS_EVENT_SCAN_TAIL": "1"}), mock.patch.object(
            store_mod, "_posix_cksum", side_effect=rotate_then_cksum
        ):
            s.status_declared_wait_identity(st)
        self.assertEqual(rotated, [1])
        self.assertEqual(s.status_open_decisions_cursor_offset(st), os.path.getsize(st))

    def test_overlapping_main_ack_batches_keep_the_claim_they_share(self) -> None:
        s = self._store()
        gen = s.recovery_snapshot().rsplit(":", 1)[-1]

        # First batch aborts: the second still consumes the row both prepared against.
        seq = s.wake_append("check", "k-abort-commit", "check: abort then commit")
        first = s.drain_ack_prepare("main", seq)
        second = s.drain_ack_prepare("main", seq)
        s.drain_ack_abort(first["batch_id"])
        res = s.drain_ack_commit(second["batch_id"], gen)
        self.assertEqual((res["status"], res["removed"]), ("ok", 1))
        self.assertEqual(s.wake_rows_queued([seq]), [])

        # Both batches abort: the row stays queued and unpresented to main.
        seq = s.wake_append("check", "k-abort-abort", "check: abort then abort")
        first = s.drain_ack_prepare("main", seq)
        second = s.drain_ack_prepare("main", seq)
        s.drain_ack_abort(first["batch_id"])
        s.drain_ack_abort(second["batch_id"])
        self.assertEqual(s.wake_rows_queued([seq]), [seq])
        conn = sqlite3.connect(s.db_path)
        try:
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM actor_claims").fetchone(), (0,))
        finally:
            conn.close()

        # Both batches commit: the row the first consumed is a clean skip for the second.
        first = s.drain_ack_prepare("main", seq)
        second = s.drain_ack_prepare("main", seq)
        self.assertEqual(s.drain_ack_commit(first["batch_id"], gen)["removed"], 1)
        res = s.drain_ack_commit(second["batch_id"], gen)
        self.assertEqual((res["status"], res["removed"]), ("ok", 0))
        self.assertEqual(s.wake_count(), 0)

    def _legacy(self, name: str, content: str) -> str:
        path = os.path.join(self.state, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(content)
        return path

    def test_migration_keeps_legacy_state_until_commit_and_refuses_unreadable(self) -> None:
        queue = self._legacy(".wake-queue", "1700000001\t10\tsignal\ta.status\tdone: a\n")
        seq = self._legacy(".wake-queue.seq", "20\n")
        self._legacy(".wake-spill.0000000002", "check\nspill-b\ncheck: second\n")
        self._legacy(".wake-spill.0000000001", "stale\nspill-a\nstale: first\n")
        os.chmod(queue, 0)
        try:
            if os.access(queue, os.R_OK):
                self.skipTest("cannot make a file unreadable as this user")
            with self.assertRaises(store_mod.StoreError):
                self._store().wake_list()
            self.assertTrue(os.path.exists(seq))
            self.assertTrue(os.path.exists(os.path.join(self.state, ".wake-spill.0000000001")))
            self.assertEqual(self._store(readonly=True).drain_pending_count(), 1)
        finally:
            os.chmod(queue, 0o600)
        s = self._store()
        self.assertEqual(
            [(r["seq"], r["kind"], r["wake_key"]) for r in s.wake_list()],
            [(10, "signal", "a.status"), (21, "stale", "spill-a"), (22, "check", "spill-b")],
        )
        self.assertEqual(s.wake_append("check", "next", "after"), 23)
        self.assertTrue(s.recovery_snapshot().startswith("pending:downtime:"))
        conn = sqlite3.connect(s.db_path)
        self.assertEqual(conn.execute("SELECT COUNT(*) FROM sqlite_sequence WHERE name = 'wake_queue'").fetchone()[0], 1)
        conn.close()
        self.assertEqual([n for n in os.listdir(self.state) if n.startswith(".wake-")], [])

    def test_migration_imports_checkpoint_home_appends_and_validates_identity(self) -> None:
        status_p = self._legacy("t1.status", "needs-decision [key=k1]: choose\nworking: on it\n")
        ident, size, _ = store_mod.file_identity_and_size(status_p)
        fold_sig = store_mod.ClassifyConfig.from_env().fold_signature_for_kind(store_mod.status_kind(status_p))
        first = len("needs-decision [key=k1]: choose\n")
        self._legacy(".t1.open-decisions-cursor", f"version={fold_sig}\noffset={first}\nident={ident}\nk1\tneeds-decision\tchoose")
        self._legacy(".t1.home-appends", f"v1\nident={ident}\n{first}\t{size}\n")
        self._legacy("t2.status", "working: replacement\n")
        self._legacy(".t2.home-appends", "v1\nident=strong:1:2:3\n0\t20\n")
        self._legacy(".seen-t2_status", "v2\tr1:00\t20@strong:1:2:3\n")
        s = self._store()
        self.assertEqual(s.status_open_decisions_cursor_offset(status_p), first)
        self.assertEqual([d.key for d in s.status_open_decisions_incremental(status_p)], ["k1"])
        self.assertTrue(s.status_home_appends_covers(status_p, first, size))
        t2 = os.path.join(self.state, "t2.status")
        self.assertFalse(s.status_home_appends_covers(t2, 0, 20))
        conn = sqlite3.connect(s.db_path)
        self.assertEqual(
            conn.execute("SELECT watcher_seen_offset, watcher_reported_sig FROM status_cursors WHERE task_id = 't2'").fetchone(),
            (0, "r1:00"),
        )
        conn.close()

    def test_migration_preserves_one_shot_and_deadline_timers(self) -> None:
        self._legacy(".secondmate-wake-progress-sm1", "1699999000\t1699998000-7\n")
        self._legacy(".secondmate-wake-ring-sm1", "1699998000-7\n")
        self._legacy(".secondmate-wake-stall-sm1", "1699998000-7\n")
        self._legacy(".secondmate-wake-stall-receipts/sm1/1699990000-3", "1699990000-3\n")
        self._legacy(".stale-fm_w1", "hash-a")
        self._legacy(".stale-since-fm_w1", "1699999500\n")
        self._legacy(".wedge-escalations-fm_w1", "2\n")
        self._legacy(".subsuper-paused-t1", "1699999100\n")
        self._legacy(".subsuper-pause-until-due-t1", "1699999900\n")
        self._legacy(".subsuper-open-work-forwarded", "loop1\tident1\t1699999990\n")
        s = self._store()
        self.assertEqual(s.wake_count(), 0)
        conn = sqlite3.connect(s.db_path)
        self.assertEqual(
            conn.execute("SELECT progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json FROM secondmate_stall_monitors WHERE task_id = 'sm1'").fetchone(),
            (1699999000, "1699998000-7", "1699998000-7", "1699998000-7", '["1699990000-3"]'),
        )
        conn.close()
        win = s.timers_window_get("fm_w1")
        self.assertEqual((win["stale_marker"], win["stale_since"], win["wedge_escalations"]), ("hash-a", 1699999500, 2))
        pause = s.timers_away_pause_get("t1")
        self.assertEqual((pause["paused_since"], pause["pause_until_due"]), (1699999100, 1699999900))
        self.assertTrue(s.timers_away_overdue_forwarded("loop1", "ident1", 300, "overdue open work: loop1"))
        self.assertFalse(os.path.exists(os.path.join(self.state, ".secondmate-wake-stall-receipts")))

    def test_ownerless_branch_claims_are_reclaimed(self) -> None:
        self._legacy(".wake-queue", "1700000001\t5\tsignal\ta.status\tdone: a\n")
        self._legacy(".branch-eligible-rows", "5\n")
        self._legacy(".branch-eligible-owner", "garbage\n")
        s = self._store()
        self.assertEqual(s.drain_ack_prepare("branch", 5)["status"], "missing_branch_grant")
        conn = sqlite3.connect(s.db_path)
        conn.execute("INSERT INTO actor_claims(seq, actor, claimed_at) VALUES(5, 'branch', 0)")
        conn.commit()
        conn.close()
        self.assertEqual(s.drain_ack_prepare("main", 5)["seqs"], [5])

    def test_released_branch_batch_cannot_consume_rows(self) -> None:
        s = self._store()
        seq = s.wake_append("signal", "a.status", "working: a")
        self.pids.set(4242, "branch:4242")
        s.grant_activate(4242, "gen1", "branch:4242")
        s.grant_publish("gen1", [seq])
        batch = s.drain_ack_prepare("branch", seq, owner_pid=4242)
        s.grant_release("gen1")
        self.assertEqual(s.drain_ack_commit(batch["batch_id"], "")["status"], "missing_branch_grant")
        self.assertEqual([r["seq"] for r in s.wake_list()], [seq])

    def test_task_prune_matches_the_literal_prefix_only(self) -> None:
        s = self._store()
        s.wake_append("check", f"{self.state}/task_a.check.sh#event:1", "check: mine")
        s.wake_append("check", f"{self.state}/taskXa.check.sh#event:1", "check: other")
        s.wake_append("check", f"{self.state}/TASK_A.check.sh#event:1", "check: case")
        s.wake_prune_task("task_a")
        self.assertEqual(
            sorted(r["payload"] for r in s.wake_list()), ["check: case", "check: other"]
        )

    def test_replaced_status_file_resets_every_consumer_offset(self) -> None:
        s = self._store()
        status_p = self._legacy("t1.status", "needs-decision [key=k1]: choose\n")
        ident, size, _ = store_mod.file_identity_and_size(status_p)
        s.status_open_decisions_incremental(status_p)
        s.status_presentation_commit({"t1": {"file_ident": ident, "presentation_offset": size}}, {"t1": size})
        s.status_mark_current(status_p, consumer="daemon")
        os.unlink(status_p)
        self._legacy("t1.new", "working: an unrelated first line\nworking: second\n")
        os.rename(os.path.join(self.state, "t1.new"), status_p)
        new_ident, new_size, _ = store_mod.file_identity_and_size(status_p)
        if new_ident == ident:
            self.skipTest("filesystem reused the file identity")
        s.status_mark_current(status_p, consumer="watcher")
        conn = sqlite3.connect(s.db_path)
        row = conn.execute(
            "SELECT file_ident, presentation_offset, backstop_offset, fold_offset, open_decisions_json, daemon_seen_offset, watcher_seen_offset FROM status_cursors WHERE task_id = 't1'"
        ).fetchone()
        conn.close()
        self.assertEqual(row, (new_ident, 0, 0, 0, "[]", 0, new_size))

    def test_device_shift_requires_strong_identities(self) -> None:
        self.assertTrue(store_mod.device_shifted("strong:1:42:900", "strong:2:42:900"))
        self.assertFalse(store_mod.device_shifted("weak:1:42", "weak:2:42"))
        self.assertFalse(store_mod.device_shifted("strong:1:42:900", "strong:2:42:901"))
        self.assertFalse(store_mod.device_shifted("1:42", "2:42"))

    def test_readonly_views_use_the_legacy_queue_and_its_partition(self) -> None:
        self._legacy(
            ".wake-queue",
            "1700000001\t5\tsignal\ta.status\tdone: a\n1700000002\t6\tcheck\tmail:1\tcheck: mail\n",
        )
        self._legacy(".branch-eligible-rows", "5\n")
        self._legacy(".branch-eligible-owner", "fm-branch-eligible-owner-v1\n4242\nbranch:4242\ngen1\n")
        ro = self._store(readonly=True)
        self.assertEqual(ro.wake_count(), 2)
        self.assertEqual(ro.wake_queued_keys("check"), ["mail:1"])
        self.assertEqual([r["seq"] for r in ro.wake_list()], [5, 6])
        self.assertEqual(ro.drain_pending_count("main"), 2)
        self.pids.set(4242, "branch:4242")
        self.assertEqual(ro.drain_pending_count("main"), 1)
        self.assertEqual(ro.drain_pending_count("branch"), 1)
        self.assertEqual([r["seq"] for r in ro.drain_queued_rows()], [6])
        self.assertFalse(os.path.exists(ro.db_path))

    def test_readonly_store_rejects_mutations_without_creating_state(self) -> None:
        self._legacy(".watcher-down", "pending:downtime:legacy-gen\n")
        ro = self._store(readonly=True)
        with self.assertRaises(store_mod.StoreError):
            ro.recovery_publish()
        with self.assertRaises(store_mod.StoreError):
            ro.timers_away_clear_session_artifacts()
        self.assertEqual(sorted(os.listdir(self.state)), [".watcher-down"])
        rc = subprocess.run(
            [sys.executable, os.path.join(BIN_DIR, "fm_supervision_store.py"), "recovery", "publish", "--readonly", "--state", self.state],
            capture_output=True,
            text=True,
            check=False,
        ).returncode
        self.assertNotEqual(rc, 0)
        self.assertEqual(sorted(os.listdir(self.state)), [".watcher-down"])

    def test_turn_ended_signature_keeps_platform_mtime_precision(self) -> None:
        marker = self._legacy("t1.turn-ended", "x")
        os.utime(marker, ns=(1700000000_100000000, 1700000000_100000000))
        first = store_mod.compute_nonstatus_sig(marker)
        os.utime(marker, ns=(1700000000_900000000, 1700000000_900000000))
        second = store_mod.compute_nonstatus_sig(marker)
        if sys.platform == "darwin":
            self.assertEqual(first, "1:1700000000.100000000")
            self.assertNotEqual(first, second)
        else:
            self.assertEqual(first, "1:1700000000")

    def test_self_announced_append_stamps_lines_and_owns_the_stamped_range(self) -> None:
        s = self._store()
        status_p = self._legacy("t1.status", "")
        self.assertEqual(s.status_append_self_announced(status_p, ["resolved [key=k1]: answered", "note [at=5]: kept"]), 0)
        with open(status_p, encoding="utf-8") as fh:
            body = fh.read()
        self.assertEqual(body, f"resolved [key=k1] [at={self.clock.now_int()}]: answered\nnote [at=5]: kept\n")
        self.assertTrue(s.status_home_appends_covers(status_p, 0, len(body.encode("utf-8"))))

    def test_overdue_forwarding_buffers_escalation_with_its_receipt(self) -> None:
        s = self._store()
        self.assertFalse(s.timers_away_overdue_forwarded("loop1", "id1", 300, "overdue open work: loop1"))
        self.assertTrue(s.timers_away_overdue_forwarded("loop1", "id1", 300, "overdue open work: loop1"))
        self.assertEqual([r["item"] for r in s.timers_away_escalate_prepare_flush()], ["overdue open work: loop1"])

    def test_transactional_recheck_never_blocks_writers_on_stalled_reader(self) -> None:
        s = self._store()
        s.wake_append("check", "seed-init", "check: initialize store before scan")
        st = self._legacy(
            "stall.status",
            "needs-decision [key=k1]: choose\npaused [at=100] [key=p1]: waiting until 2026-12-01T12:00:00Z\n",
        )
        arrived = os.path.join(self.tmp, "reader-arrived")
        release = os.path.join(self.tmp, "reader-release")
        calls_file = os.path.join(self.tmp, "reader-calls")
        id_file = os.path.join(self.tmp, "reader-id")
        with open(id_file, "w", encoding="utf-8") as fh:
            fh.write("strong:11:22:1700000001\n")
        reader = os.path.join(self.tmp, "slow-identity-reader")
        with open(reader, "w", encoding="utf-8") as fh:
            fh.write(
                "#!/usr/bin/env bash\n"
                f"calls='{calls_file}'\n"
                "n=0\n"
                "[ -f \"$calls\" ] && read -r n < \"$calls\" || true\n"
                "n=$((n + 1))\n"
                "printf '%s\\n' \"$n\" > \"$calls\"\n"
                "if [ \"$n\" -eq 2 ]; then\n"
                f"  : > '{arrived}'\n"
                "  i=0\n"
                f"  while [ ! -f '{release}' ] && [ \"$i\" -lt 200 ]; do sleep 0.02; i=$((i + 1)); done\n"
                "fi\n"
                f"cat '{id_file}'\n"
            )
        os.chmod(reader, 0o700)

        nowait_store = store_mod.SupervisionStore(
            self.state, clock=self.clock, pid_inspector=self.pids, timeout_ms=0
        )
        for mode in ("incremental", "wait_identity"):
            for p in (arrived, release, calls_file):
                if os.path.exists(p):
                    os.unlink(p)
            errs: list[BaseException] = []
            env = {"FM_STATUS_IDENTITY_READER": reader}
            if mode == "wait_identity":
                env["FM_STATUS_EVENT_SCAN_TAIL"] = "1"

            def run_scan(m: str = mode) -> None:
                try:
                    if m == "incremental":
                        s.status_open_decisions_incremental(st)
                    else:
                        s.status_declared_wait_identity(st)
                except BaseException as exc:  # pragma: no cover
                    errs.append(exc)

            with mock.patch.dict(os.environ, env):
                t = threading.Thread(target=run_scan)
                t.start()
                try:
                    deadline = time.monotonic() + 5.0
                    while not os.path.exists(arrived) and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.assertTrue(os.path.exists(arrived), f"reader did not stall as expected in {mode}")
                    # Concurrent zero-timeout writer MUST succeed immediately while reader is blocked.
                    seq = nowait_store.wake_append("check", f"writer-{mode}", f"check: {mode}")
                    self.assertGreater(seq, 0)
                finally:
                    with open(release, "w", encoding="utf-8") as fh:
                        fh.write("go\n")
                    t.join(timeout=5.0)
                self.assertFalse(t.is_alive(), f"scan thread did not finish in {mode}")
                self.assertEqual(errs, [])

        # Mid-scan synthetic identity change skips stale save without holding the writer lock.
        for p in (arrived, release, calls_file):
            if os.path.exists(p):
                os.unlink(p)
        st2 = self._legacy("shift.status", "needs-decision [key=k2]: old\n")
        flip_reader = os.path.join(self.tmp, "flip-identity-reader")
        with open(flip_reader, "w", encoding="utf-8") as fh:
            fh.write(
                "#!/usr/bin/env bash\n"
                f"calls='{calls_file}'\n"
                "n=0\n"
                "[ -f \"$calls\" ] && read -r n < \"$calls\" || true\n"
                "n=$((n + 1))\n"
                "printf '%s\\n' \"$n\" > \"$calls\"\n"
                "if [ \"$n\" -eq 1 ]; then printf 'strong:11:22:1700000001\\n'; else printf 'strong:11:22:1700009999\\n'; fi\n"
            )
        os.chmod(flip_reader, 0o700)
        with mock.patch.dict(os.environ, {"FM_STATUS_IDENTITY_READER": flip_reader}):
            s.status_open_decisions_incremental(st2)
        self.assertEqual(s.status_open_decisions_cursor_offset(st2), 0)

    def test_strong_identity_recheck_preserves_birth_time(self) -> None:
        st_path = self._legacy("birth.status", "needs-decision [key=b1]: hold\n")
        ident, _, _ = store_mod.file_identity_and_size(st_path)
        self.assertTrue(store_mod._status_file_is(st_path, ident))
        if ident.startswith("strong:"):
            parts = ident.split(":", 3)
            # Same dev and inode with a different birth time (simulating inode reuse) must fail.
            stale_birth = f"strong:{parts[1]}:{parts[2]}:1"
            self.assertFalse(store_mod._status_file_is(st_path, stale_birth))
            # Device-only shift with matching inode and birth time remains accepted.
            shifted = f"strong:{int(parts[1]) + 1}:{parts[2]}:{parts[3]}"
            self.assertTrue(store_mod._status_file_is(st_path, shifted))
        # Direct transactional recheck must never invoke configured external readers.
        bad_reader = os.path.join(self.tmp, "must-not-run")
        with open(bad_reader, "w", encoding="utf-8") as fh:
            fh.write("#!/usr/bin/env bash\nexit 99\n")
        os.chmod(bad_reader, 0o700)
        st_res = os.lstat(st_path)
        with mock.patch.dict(os.environ, {"FM_STATUS_IDENTITY_READER": bad_reader}):
            self.assertTrue(store_mod._status_file_is(st_path, "weak:7:8", pinned_st=st_res))
        # GNU stat %w ISO timestamps parse accurately with nanosecond precision.
        self.assertEqual(
            store_mod._parse_strong_birth("2026-12-02 18:49:29.172319014 -0600"),
            (1796258969, 172319014),
        )

if __name__ == "__main__":
    unittest.main()
