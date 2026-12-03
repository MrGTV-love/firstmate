"""Behavioral unit and contract tests for bin/fm_hold_ledger.py."""
from __future__ import annotations

from dataclasses import replace
import fcntl
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / "bin"
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))

import fm_hold_ledger as hl  # noqa: E402


def _make_home(base: Path, name: str = "home", *, mate_id: str | None = None, parent: Path | None = None) -> hl.HomeContext:
    home = base / name
    data = home / "data"
    state = home / "state"
    config = home / "config"
    for d in (home, data, state, config):
        d.mkdir(parents=True, exist_ok=True)
    if mate_id is not None:
        (home / ".fm-secondmate-home").write_text(f"{mate_id}\n", encoding="utf-8")
    if parent is not None:
        (home / ".fm-secondmate-parent").write_text(f"schema=fm-secondmate-parent.v1\nroute=local\nparent_home={parent}\n", encoding="utf-8")
    return hl.HomeContext(fm_home=home, data_dir=data, state_dir=state, config_dir=config)


def _row(
    task_id: str,
    *,
    title: str = "Task title",
    state: str = "queued",
    kind: str = "captain",
    held: bool = False,
    hold_kind: str | None = None,
    hold_until: str | None = None,
    blocked_by: tuple[str, ...] = (),
) -> hl.BacklogRow:
    return hl.BacklogRow(
        id=task_id,
        title=title,
        state=state,  # type: ignore[arg-type]
        kind=kind,
        repo="firstmate",
        held=held,
        hold_kind=hold_kind,
        hold_until=hold_until,
        blocked_by=blocked_by,
        pr_url=None,
        report_path=None,
    )


class TestHoldAndFreeze(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)
        self.ctx = _make_home(self.base)
        self.adapter = hl.InMemoryBacklogAdapter()
        self.now_seq = iter([f"2026-12-01T00:0{i}:00Z" for i in range(1, 30)])
        self.ledger = hl.HoldLedger(self.ctx, backlog=self.adapter, clock=lambda: next(self.now_seq))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_authority_validation_and_mode_0600_storage(self) -> None:
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.hold(
                hl.HoldRequest(
                    task_id="bad-cat",
                    title="Needs category",
                    reason="Should fail",
                    category="bogus",  # type: ignore[arg-type]
                    category_given=True,
                    if_no="wait",
                    if_no_given=True,
                )
            )
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.hold(
                hl.HoldRequest(
                    task_id="blank-if-no",
                    title="Needs if-no",
                    reason="Should fail",
                    category="spend",
                    category_given=True,
                    if_no="   ",
                    if_no_given=True,
                )
            )

        entry = self.ledger.hold(
            hl.HoldRequest(
                task_id="valid-spend",
                title="Approve budget",
                reason="Line one (with parens)\nLine two",
                category="spend",
                category_given=True,
                if_no="Abort rollout",
                if_no_given=True,
                recommendation="approve",
                recommendation_given=True,
                owner="captain",
                owner_given=True,
            )
        )
        self.assertTrue(entry.active)
        self.assertEqual(entry.hold_set, "2026-12-01T00:01:00Z")
        self.assertEqual(entry.reason, "Line one (with parens)\nLine two")
        mode = stat.S_IMODE(os.stat(self.ledger.ledger_path).st_mode)
        self.assertEqual(mode, 0o600)
        # Projected 1-line summary in tasks-axi has no parens or fm-hold-v1 prefix
        last_kind, _, payload = self.adapter.mutations[-1]
        self.assertEqual(last_kind, "apply_hold")
        self.assertNotIn("(", payload[0])
        self.assertNotIn("fm-hold-v1:", payload[0])

    def test_secondmate_owner_enforcement_and_parent_channel(self) -> None:
        parent = _make_home(self.base, "main")
        mate = _make_home(self.base, "mate", mate_id="mate-a", parent=parent.fm_home)
        mate_adapter = hl.InMemoryBacklogAdapter()
        mate_ledger = hl.HoldLedger(mate, backlog=mate_adapter, clock=lambda: "2026-12-01T00:05:00Z")

        with self.assertRaises(hl.HoldLedgerError):
            mate_ledger.hold(
                hl.HoldRequest(
                    task_id="mate-missing-owner",
                    title="Missing owner",
                    reason="Need permission",
                    category="credential",
                    category_given=True,
                    if_no="Keep local copy",
                    if_no_given=True,
                )
            )

        entry = mate_ledger.hold(
            hl.HoldRequest(
                task_id="mate-owned",
                title="Owned call",
                reason="Approve API token",
                category="credential",
                category_given=True,
                if_no="Stay offline",
                if_no_given=True,
                owner="captain",
                owner_given=True,
            )
        )
        self.assertEqual(entry.owner, "captain")
        parent_status = parent.state_dir / "mate-a.status"
        self.assertTrue(parent_status.is_file())
        status_text = parent_status.read_text(encoding="utf-8")
        self.assertIn("needs-decision [key=captain-hold-mate-owned-1]", status_text)

    def test_rehold_preserves_active_stamp_and_resets_after_release(self) -> None:
        first = self.ledger.hold(
            hl.HoldRequest(
                task_id="rehold-task",
                title="Choice",
                reason="Initial question",
                category="irreversible",
                category_given=True,
                if_no="Hold",
                if_no_given=True,
            )
        )
        # Re-holding active hold preserves hold_set without requiring category again
        refreshed = self.ledger.hold(hl.HoldRequest(task_id="rehold-task", reason="Clarified question"))
        self.assertEqual(refreshed.hold_set, first.hold_set)
        self.assertEqual(refreshed.reason, "Clarified question")

        # Release work item then re-hold with same FM_CAPTAIN_HOLD_NOW -> refuses collision
        self.adapter.rows["rehold-task"] = _row("rehold-task", title="Choice", state="in_flight", kind="ship", held=True, hold_kind="captain")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="rehold-task", text="proceed", release=True))

        old_env = os.environ.get("FM_CAPTAIN_HOLD_NOW")
        try:
            # First resolved hold set was 2026-12-01T00:01:00Z
            os.environ["FM_CAPTAIN_HOLD_NOW"] = first.hold_set  # type: ignore[assignment]
            colliding = hl.HoldLedger(self.ctx, backlog=self.adapter)
            with self.assertRaises(hl.HoldLedgerError):
                colliding.hold(
                    hl.HoldRequest(
                        task_id="rehold-task",
                        reason="Second hold",
                        category="irreversible",
                        category_given=True,
                        if_no="Hold",
                        if_no_given=True,
                    )
                )
        finally:
            if old_env is None:
                os.environ.pop("FM_CAPTAIN_HOLD_NOW", None)
            else:
                os.environ["FM_CAPTAIN_HOLD_NOW"] = old_env

    def test_freeze_walks_local_parent_chain_and_refuses_broken_link(self) -> None:
        root = _make_home(self.base, "root-home")
        mid = _make_home(self.base, "mid-home", mate_id="mid", parent=root.fm_home)
        leaf = _make_home(self.base, "leaf-home", mate_id="leaf", parent=mid.fm_home)

        root_adapter = hl.InMemoryBacklogAdapter()
        root_ledger = hl.HoldLedger(root, backlog=root_adapter, clock=lambda: "2026-12-01T01:00:00Z")
        root_ledger.hold(
            hl.HoldRequest(
                task_id="freeze-1",
                title="Stop deploys",
                reason="Pause app-x",
                category="destructive",
                category_given=True,
                if_no="Keep frozen",
                if_no_given=True,
            )
        )
        root_ledger.hold(hl.HoldRequest(task_id="freeze-1", freeze_project="app-x"))

        # Check CLI frozen invocation from leaf home walking local chain
        (leaf.state_dir / "task-app.meta").write_text("project=/tmp/app-x\n", encoding="utf-8")
        proc = subprocess.run(
            ["python3", "-I", str(BIN / "fm_hold_ledger.py"), "frozen", "task-app"],
            env={**os.environ, "FM_HOME": str(leaf.fm_home), "FM_DATA_OVERRIDE": str(leaf.data_dir), "FM_STATE_OVERRIDE": str(leaf.state_dir), "FM_CONFIG_OVERRIDE": str(leaf.config_dir)},
            capture_output=True,
            text=True,
            check=False,
        )
        # Note: TasksAxiBacklogAdapter on root has no markdown file unless touched; seed root backlog.md too
        (root.data_dir / "backlog.md").write_text("## In flight\n\n## Queued\n- [ ] freeze-1 - Stop deploys (kind: captain) (hold: Pause app-x) (hold-kind: captain)\n\n## Done\n", encoding="utf-8")
        proc = subprocess.run(
            ["python3", "-I", str(BIN / "fm_hold_ledger.py"), "frozen", "task-app"],
            env={**os.environ, "FM_HOME": str(leaf.fm_home), "FM_DATA_OVERRIDE": str(leaf.data_dir), "FM_STATE_OVERRIDE": str(leaf.state_dir), "FM_CONFIG_OVERRIDE": str(leaf.config_dir)},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), "freeze-1")

        # Broken parent binding returns exit 2
        (mid.fm_home / ".fm-secondmate-parent").unlink()
        proc_bad = subprocess.run(
            ["python3", "-I", str(BIN / "fm_hold_ledger.py"), "frozen", "task-app"],
            env={**os.environ, "FM_HOME": str(leaf.fm_home), "FM_DATA_OVERRIDE": str(leaf.data_dir), "FM_STATE_OVERRIDE": str(leaf.state_dir), "FM_CONFIG_OVERRIDE": str(leaf.config_dir)},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_bad.returncode, 2)


class TestResolveEngine(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)
        self.ctx = _make_home(self.base)
        self.adapter = hl.InMemoryBacklogAdapter()
        self.tick = 1
        self.ledger = hl.HoldLedger(self.ctx, backlog=self.adapter, clock=self._clock)

    def _clock(self) -> str:
        t = self.tick
        self.tick += 1
        return f"2026-12-01T00:{t:02d}:00Z"

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _create_hold(self, tid: str, *, recommendation: str | None = None, kind: str = "captain") -> hl.HoldEntry:
        entry = self.ledger.hold(
            hl.HoldRequest(
                task_id=tid,
                title=f"Decision for {tid}",
                reason=f"Should we proceed with {tid}?",
                category="owner-rule-change",
                category_given=True,
                if_no="Wait",
                if_no_given=True,
                recommendation=recommendation,
                recommendation_given=(recommendation is not None),
            )
        )
        if kind != "captain":
            self.adapter.rows[tid] = hl.BacklogRow(
                id=tid,
                title=entry.title,
                state="in_flight",
                kind=kind,
                repo="firstmate",
                held=True,
                hold_kind="captain",
                hold_until=None,
                blocked_by=(),
                pr_url=None,
                report_path=None,
            )
        return entry

    def test_answer_replay_repair_and_delay_accounting(self) -> None:
        self._create_hold("ans-1", recommendation="yes")
        res = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ans-1", text="yes\n"))
        self.assertEqual(res.outcome, "answered")
        self.assertEqual(self.adapter.rows["ans-1"].state, "done")
        # Exact replay is idempotent
        replay = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ans-1", text="yes\n"))
        self.assertTrue(replay.ok)
        # Drift refuses
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ans-1", text="no"))
        # Delay row recorded in error-log.jsonl with mode 0600
        err_log = self.ctx.data_dir / "error-log.jsonl"
        self.assertTrue(err_log.is_file())
        self.assertEqual(stat.S_IMODE(os.stat(err_log).st_mode), 0o600)
        delay = json.loads(err_log.read_text(encoding="utf-8").splitlines()[-1])
        self.assertEqual(delay["kind"], "delay")
        self.assertEqual(delay["hold_id"], "ans-1")

        # External close without answer repairs on answer()
        self._create_hold("ext-1")
        self.adapter.rows["ext-1"] = hl.BacklogRow(
            id="ext-1", title="External", state="done", kind="captain", repo="firstmate",
            held=False, hold_kind="captain", hold_until=None, blocked_by=(), pr_url=None, report_path=None,
        )
        rep = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ext-1", text="confirmed"))
        self.assertEqual(rep.outcome, "repaired")

    def test_withdraw_ruling_four_guard_sites_and_outcomes(self) -> None:
        # Prepare a closed ruling task mentioning "moot-target" (not "moot-target-2")
        self._create_hold("ruling-early")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ruling-early", text="Stop moot-target immediately"))
        self._create_hold("open-ruling")

        # 1. Missing/open ruling refused
        self._create_hold("moot-target")
        with self.assertRaises(hl.HoldLedgerError) as cm1:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="moot-target", ruling_id="open-ruling", text="moot"))
        self.assertIn("refusing to withdraw", str(cm1.exception))

        # 2. Pre-hold ruling refused (non-postdating)
        with self.assertRaises(hl.HoldLedgerError) as cm2:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="moot-target", ruling_id="ruling-early", text="moot"))
        self.assertIn("refusing to withdraw", str(cm2.exception))

        # Post-hold ruling mentioning "moot-target" only (not "moot-target-2")
        self._create_hold("ruling-after")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ruling-after", text="Skip moot-target"))

        # 3. Whole-id boundary check refuses partial prefix match
        self._create_hold("moot-target-2")
        with self.assertRaises(hl.HoldLedgerError) as cm3:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="moot-target-2", ruling_id="ruling-after", text="moot"))
        self.assertIn("refusing to withdraw", str(cm3.exception))

        # 4. Missing hold_set stamp refused
        self.adapter.rows["unstamped"] = _row("unstamped", held=True, hold_kind="captain")
        with self.ledger._ledger_tx() as entries:
            entries["unstamped"] = hl.HoldEntry(
                task_id="unstamped", title="No stamp", repo="firstmate", kind="captain", active=True,
                hold_set=None, until=None, reason="legacy", owner="captain", origin=None, category=None,
                if_no=None, recommendation=None, frozen_project=None, resolutions=(), reconcile_notes=(),
                retained_deliverable=None, historical_deliverables=(),
            )
        with self.assertRaises(hl.HoldLedgerError) as cm4:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="unstamped", ruling_id="ruling-after", text="moot"))
        self.assertIn("refusing to withdraw", str(cm4.exception))

        # Valid withdrawal closes question-shaped row
        res = self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="moot-target", ruling_id="ruling-after", text="Superseded"))
        self.assertEqual(res.outcome, "withdrawn")
        self.assertEqual(self.adapter.rows["moot-target"].state, "done")

    def test_answers_batch_reconcile_refusal_and_wedged_backend(self) -> None:
        self._create_hold("card-a")
        batch = self.ledger.resolve(
            hl.ResolveRequest(
                mode="answers_batch",
                source="slack-dm",
                key_answers=(("card-a", "reconcile", "", ""),),
            )
        )
        self.assertFalse(batch.ok)
        self.assertEqual(batch.skipped, 1)
        self.assertEqual(batch.entries[0]["status"], "refused")
        self.assertIn("bound captured source", batch.entries[0]["reason"])
        self.assertTrue(self.ledger.inspect(hl.LedgerQuery(view="open", task_id="card-a")).exit_code == 0)

        # Wedged backend raises BacklogWedgedError (exit 124)
        self.adapter.wedge_ids.add("card-a")
        with self.assertRaises(hl.BacklogWedgedError):
            self.ledger.inspect(hl.LedgerQuery(view="open", task_id="card-a"))

    def test_reconcile_close_note_and_close_key(self) -> None:
        self._create_hold("rec-close")
        self.ledger.manage_source_binding("bind", "board-src")
        batch = self.ledger.intake_reconcile_requests("board-src", "board run 1", (("rec-close", "verify please"),))
        self.assertTrue(batch.ok)
        self.assertEqual(batch.created, 1)

        note_res = self.ledger.resolve(hl.ResolveRequest(mode="reconcile_note", task_id="rec-close", text="Still needed"))
        self.assertEqual(note_res.outcome, "still-open")
        self.assertEqual(self.adapter.rows["rec-close"].hold_kind, "captain")

        close_res = self.ledger.resolve(
            hl.ResolveRequest(mode="reconcile_close", task_id="rec-close", text="No longer relevant", verified_outcome="moot")
        )
        self.assertEqual(close_res.outcome, "reconciled")
        self.assertEqual(self.adapter.rows["rec-close"].state, "done")

        # reconcile close-key with reserved key refusal and evidence binding
        owner_status = self.ctx.state_dir / "worker-1.status"
        owner_status.write_text(
            "needs-decision [key=pending-reply-1]: pending-reply-missed: check\n"
            "needs-decision [key=custom-q]: pick strategy\n",
            encoding="utf-8",
        )
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(
                hl.ResolveRequest(
                    mode="reconcile_close_key",
                    owner_id="worker-1",
                    key="pending-reply-1",
                    text="done",
                    verified_outcome="answered",
                )
            )
        ck = self.ledger.resolve(
            hl.ResolveRequest(
                mode="reconcile_close_key",
                owner_id="worker-1",
                key="custom-q",
                text="Confirmed settled",
                verified_outcome="answered",
            )
        )
        self.assertEqual(ck.outcome, "reconciled-key")
        self.assertIsNotNone(ck.evidence_path)
        self.assertTrue(Path(ck.evidence_path).is_file())  # type: ignore[arg-type]
        ck_replay = self.ledger.resolve(
            hl.ResolveRequest(
                mode="reconcile_close_key",
                owner_id="worker-1",
                key="custom-q",
                text="Confirmed settled",
                verified_outcome="answered",
            )
        )
        self.assertEqual(ck_replay.outcome, "reconciled-key-replay")


class TestOriginBindingsRetentionAndLegacy(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)
        self.ctx = _make_home(self.base)
        self.adapter = hl.InMemoryBacklogAdapter()
        self.ledger = hl.HoldLedger(self.ctx, backlog=self.adapter, clock=lambda: "2026-12-01T02:00:00Z")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_attest_origin_preserves_pr_footer_and_refuses_self_inventory(self) -> None:
        meta = self.ctx.state_dir / "scout-1.meta"
        meta.write_text("kind=scout\nproject=/tmp/app\npr_url=https://github.com/org/repo/pull/99\npr_head=deadbeef\n", encoding="utf-8")
        (self.ctx.state_dir / "scout-1.status").write_text("needs-decision [key=call-1]: choose\n", encoding="utf-8")
        self.ledger.hold(
            hl.HoldRequest(
                task_id="call-1",
                title="Choice",
                reason="Pick A or B",
                category="spend",
                category_given=True,
                if_no="Hold",
                if_no_given=True,
                origin="scout-1",
            )
        )

        # Self-inventory must be refused
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.attest_origin("scout-1", ["scout-1"])

        att = self.ledger.attest_origin("scout-1", ["call-1"])
        self.assertEqual(att.keys, ("call-1",))
        meta_lines = meta.read_text(encoding="utf-8").splitlines()
        self.assertEqual(meta_lines[0], "decisions_reviewed=1")
        self.assertEqual(meta_lines[1], "decision_keys=call-1")
        self.assertEqual(meta_lines[-2:], ["pr_url=https://github.com/org/repo/pull/99", "pr_head=deadbeef"])
        self.assertTrue(self.ledger.attest_origin("scout-1", verify_only=True).ok)

    def test_binding_flock_contention_and_unreadable_dir_refusal(self) -> None:
        import fcntl

        self.ledger.manage_source_binding("bind", "slack-dm")
        self.assertEqual(self.ledger.manage_source_binding("get", "slack-dm"), "(any)")

        bdir = self.ctx.state_dir / "decision-bindings"
        fd = os.open(bdir, os.O_RDONLY)
        fcntl.flock(fd, fcntl.LOCK_SH)
        released = threading.Event()
        err_holder: list[BaseException] = []

        def _release_soon() -> None:
            time.sleep(0.25)
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            released.set()

        def _run_unbind() -> None:
            try:
                self.ledger.manage_source_binding("unbind", "slack-dm")
            except BaseException as exc:  # pragma: no cover
                err_holder.append(exc)

        t1 = threading.Thread(target=_release_soon)
        t2 = threading.Thread(target=_run_unbind)
        t1.start()
        t2.start()
        t1.join(timeout=5)
        t2.join(timeout=5)
        self.assertTrue(released.is_set())
        self.assertFalse(err_holder)
        self.assertIsNone(self.ledger.manage_source_binding("get", "slack-dm"))

        # Unreadable/unsafe binding dir (file instead of directory) refuses
        bdir.rmdir()
        bdir.write_text("not a dir\n", encoding="utf-8")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.manage_source_binding("unbind", "slack-dm")

    def test_symlink_rejection_and_deliverable_retention_lifecycle(self) -> None:
        # Symlink hold-ledger.json is rejected on read and write
        target = self.base / "outside.json"
        target.write_text("{}", encoding="utf-8")
        self.ledger.ledger_path.symlink_to(target)
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.inspect(hl.LedgerQuery(view="holds"))
        self.ledger.ledger_path.unlink()

        self.ledger.hold(
            hl.HoldRequest(
                task_id="ret-1",
                title="Retain test",
                reason="Approve merge",
                category="irreversible",
                category_given=True,
                if_no="Keep open",
                if_no_given=True,
            )
        )
        deliv = hl.RetainedDeliverable("report", "data/ret-1/report.md", "2026-12-01T02:00:00Z")
        saved = self.ledger.record_deliverable_retention("ret-1", deliv)
        self.assertIsNotNone(saved)
        self.assertEqual(saved.retained_deliverable, deliv)  # type: ignore[union-attr]

        cleared = self.ledger.record_deliverable_retention("ret-1", None, clear_for_new_work=True)
        self.assertIsNotNone(cleared)
        self.assertIsNone(cleared.retained_deliverable)  # type: ignore[union-attr]
        self.assertEqual(cleared.historical_deliverables, (deliv,))  # type: ignore[union-attr]

    def test_legacy_hydrator_markdown_archive_and_beads(self) -> None:
        import base64
        from unittest import mock

        encoded = "fm-hold-v1:" + base64.b64encode(b"Legacy (multiline)\nreason").decode("ascii")
        (self.ctx.fm_home / ".tasks.toml").write_text('backend = "markdown"\n', encoding="utf-8")
        archive = self.ctx.data_dir / "done-archive.md"
        digest = hl._sha256_text("Go ahead.")
        archive.write_text(
            "## Archived 2026-11-01\n"
            f"- [x] arch-1 - Old hold (repo: firstmate) (hold: {encoded}) (hold-kind: captain)\n"
            "  Captain hold set: 2026-10-30T00:00:00Z\n"
            "  Decision owner: captain\n\n"
            "  Resolution recorded by fm-captain-hold.\n"
            f"  Decision digest: {digest}\n"
            "  Resolution mode: answered\n"
            "  Resolves hold set: 2026-10-30T00:00:00Z\n"
            "  Resolved at: 2026-10-31T00:00:00Z\n\n"
            "  Captain decision:\n"
            "  Go ahead.\n",
            encoding="utf-8",
        )
        adapter = hl.TasksAxiBacklogAdapter(self.ctx)
        hydrated = adapter._hydrate_markdown_archive(self.ctx.fm_home, "arch-1")
        self.assertIsNotNone(hydrated)
        entry, how = hydrated  # type: ignore[misc]
        self.assertEqual(how, "archive")
        self.assertEqual(entry.reason, "Legacy (multiline)\nreason")
        self.assertEqual(entry.resolutions[-1].text, "Go ahead.")

        # Beads migration hydration: marker-noted row, marker precedence over prefix namesake,
        # prefix fallback, ambiguity refusal, and origin attestation (complete + verify).
        beads_base = self.base / "beads-home"
        beads_ctx = _make_home(beads_base)
        fakebin = beads_base / "fakebin"
        fakebin.mkdir(parents=True)
        (beads_ctx.fm_home / ".tasks.toml").write_text(
            'backend = "beads"\n\n[beads]\npath = "graph"\nbinary = "bd"\nprefix = "fm"\n',
            encoding="utf-8",
        )
        beads_rows_file = beads_base / "beads-list.json"
        beads_rows_file.write_text(
            json.dumps(
                [
                    {
                        "id": "bd-migrated-1",
                        "notes": "migrated from data/backlog.md id legacy-note on 2026-09-04",
                    },
                    {
                        "id": "bd-ambig-a",
                        "notes": "migrated from data/backlog.md id legacy-dup",
                    },
                    {
                        "id": "bd-ambig-b",
                        "notes": "migrated from data/backlog.md id legacy-dup on 2026-09-04",
                    },
                ]
            ),
            encoding="utf-8",
        )
        bd_stub = fakebin / "bd"
        bd_stub.write_text(
            "#!/usr/bin/env bash\n"
            '[ "${1:-}" = list ] || exit 1\n'
            f'cat "{beads_rows_file}"\n',
            encoding="utf-8",
        )
        axi_stub = fakebin / "tasks-axi"
        axi_stub.write_text(
            "#!/usr/bin/env bash\n"
            'case "${1:-}" in\n'
            '  --version) printf "%s\\n" "0.2.6" ;;\n'
            '  update) printf "%s\\n" "--archive-body" ;;\n'
            '  mv) printf "%s\\n" "usage: tasks-axi mv [<id>...]" ;;\n'
            '  hold) printf "%s\\n" "  --kind captain" ;;\n'
            '  show)\n'
            '    case "${2:-}" in\n'
            '      bd-migrated-1)\n'
            '        printf "task:\\n  id: bd-migrated-1\\n  title: Migrated marker call\\n  state: queued\\n  held: yes\\n  blocked: no\\n  hold_kind: captain\\n  hold_reason: Marker wins\\n  body: |\\n    Captain hold set: 2026-09-04T00:00:00Z\\n    Captain hold origin: scout-bd\\n" ;;\n'
            '      fm-legacy-note)\n'
            '        printf "task:\\n  id: fm-legacy-note\\n  title: Prefix namesake\\n  state: queued\\n  held: yes\\n  blocked: no\\n  hold_kind: captain\\n  hold_reason: Namesake\\n  body: \\"\\"\\n" ;;\n'
            '      fm-legacy-pref)\n'
            '        printf "task:\\n  id: fm-legacy-pref\\n  title: Prefix-only call\\n  state: queued\\n  held: yes\\n  blocked: no\\n  hold_kind: captain\\n  hold_reason: Prefix fallback\\n  body: |\\n    Captain hold set: 2026-09-04T00:00:00Z\\n    Captain hold origin: scout-bd\\n" ;;\n'
            '      *)\n'
            '        printf "error: no task %s\\ncode: NOT_FOUND\\n" "${2:-}" >&2; exit 1 ;;\n'
            '    esac\n'
            '    ;;\n'
            '  *) exit 1 ;;\n'
            'esac\n',
            encoding="utf-8",
        )
        os.chmod(bd_stub, 0o755)
        os.chmod(axi_stub, 0o755)

        with mock.patch.dict(os.environ, {"PATH": f"{fakebin}:{os.environ.get('PATH', '')}"}):
            beads_adapter = hl.TasksAxiBacklogAdapter(beads_ctx)
            # Marker note takes precedence over prefix namesake fm-legacy-note
            note_res = beads_adapter.hydrate_legacy("legacy-note", origin="scout-bd", allow_migrated=True)
            self.assertIsNotNone(note_res)
            note_entry, note_how = note_res  # type: ignore[misc]
            self.assertEqual(note_how, "migrated-note")
            self.assertEqual(note_entry.task_id, "bd-migrated-1")
            self.assertEqual(note_entry.reason, "Marker wins")

            # Prefix fallback when no marker line matches
            pref_res = beads_adapter.hydrate_legacy("legacy-pref", origin="scout-bd", allow_migrated=True)
            self.assertIsNotNone(pref_res)
            pref_entry, pref_how = pref_res  # type: ignore[misc]
            self.assertEqual(pref_how, "migrated-prefix")
            self.assertEqual(pref_entry.task_id, "fm-legacy-pref")
            self.assertEqual(pref_entry.reason, "Prefix fallback")

            # Ambiguous marker rows refuse with exit_code=2
            with self.assertRaises(hl.HoldLedgerError) as ambig_ctx:
                beads_adapter.hydrate_legacy("legacy-dup", origin="scout-bd", allow_migrated=True)
            self.assertEqual(ambig_ctx.exception.exit_code, 2)
            self.assertIn("ambiguous", str(ambig_ctx.exception))

            # Origin complete + verify work through migrated note and prefix lookup
            (beads_ctx.state_dir / "scout-bd.meta").write_text("kind=scout\nproject=/tmp/demo\n", encoding="utf-8")
            beads_ledger = hl.HoldLedger(beads_ctx, backlog=beads_adapter)
            comp = beads_ledger.attest_origin("scout-bd", ["legacy-note", "legacy-pref"])
            self.assertTrue(comp.ok)
            self.assertEqual(comp.attested_by_prefix, ("legacy-pref=fm-legacy-pref",))
            ver = beads_ledger.attest_origin("scout-bd", verify_only=True)
            self.assertTrue(ver.ok)



class TestReviewRegressions(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)
        self.ctx = _make_home(self.base)
        self.adapter = hl.InMemoryBacklogAdapter()
        self.now_seq = iter([f"2026-12-01T01:{i:02d}:00Z" for i in range(1, 60)])
        self.ledger = hl.HoldLedger(self.ctx, backlog=self.adapter, clock=lambda: next(self.now_seq))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _hold(self, task_id: str, **extra: object) -> hl.HoldEntry:
        return self.ledger.hold(
            hl.HoldRequest(
                task_id=task_id,
                title=f"Call {task_id}",
                reason="Approve the charge?",
                category="spend",
                category_given=True,
                if_no="Do not charge",
                if_no_given=True,
                **extra,  # type: ignore[arg-type]
            )
        )

    def test_unreadable_ledger_is_unknown_for_every_predicate(self) -> None:
        self._hold("live-call")
        self.ledger.hold(hl.HoldRequest(task_id="live-call", freeze_project="demo"))
        (self.ctx.state_dir / "worker.meta").write_text("project=/x/demo\n", encoding="utf-8")
        self.ledger.manage_source_binding("bind", "board-src")
        self.ledger.ledger_path.write_text("{not json", encoding="utf-8")

        self.assertEqual(self.ledger.inspect(hl.LedgerQuery(view="open", task_id="live-call")).exit_code, 2)
        with self.assertRaises(hl.HoldLedgerError) as frozen:
            self.ledger.inspect(hl.LedgerQuery(view="frozen", task_id="worker"))
        self.assertEqual(frozen.exception.exit_code, 2)
        bound = hl.LedgerQuery(view="open_bound", source_id="board-src", card_key="live-call")
        self.assertEqual(self.ledger.inspect(bound).exit_code, 2)
        absent = hl.LedgerQuery(view="open_bound", source_id="board-src", card_key="no-such-call")
        self.assertEqual(self.ledger.inspect(absent).exit_code, 2)

    def test_interrupted_answer_is_durable_and_only_its_exact_retry_finishes_it(self) -> None:
        self._hold("charge-call")
        self.adapter.fail_mutations.add("complete")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="charge-call", text="Approve"))
        durable = hl.HoldLedger(self.ctx, backlog=self.adapter)._read_entries_readonly()["charge-call"]
        self.assertEqual([r.text for r in durable.resolutions], ["Approve"])
        self.assertEqual(self.adapter.rows["charge-call"].hold_kind, "captain")

        self.adapter.fail_mutations.clear()
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="charge-call", text="Decline"))
        result = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="charge-call", text="Approve"))
        self.assertEqual((result.outcome, result.occurrence), ("answered", 1))
        self.assertEqual(self.adapter.rows["charge-call"].state, "done")
        final = self.ledger._read_entries_readonly()["charge-call"]
        self.assertEqual(len(final.resolutions), 1)

    def test_main_home_hold_without_owner_records_captain(self) -> None:
        self.assertEqual(self._hold("owned-call").owner, "captain")
        self.assertEqual(self.ledger.inspect(hl.LedgerQuery(view="holds")).payload["holds"][0]["owner"], "captain")

    def test_verify_reads_a_legacy_inventory_without_writing_the_ledger(self) -> None:
        legacy = hl._entry_from_legacy_fields(
            task_id="legacy-call",
            title="Legacy call",
            repo="firstmate",
            kind="captain",
            active=True,
            until=None,
            raw_reason="Old question",
            raw_body="",
        )
        self.adapter.rows["legacy-call"] = _row("legacy-call", held=True, hold_kind="captain")
        self.adapter.legacy_rows["legacy-call"] = (legacy, "legacy")
        (self.ctx.state_dir / "scout-1.meta").write_text("decisions_reviewed=1\ndecision_keys=legacy-call\n", encoding="utf-8")
        self.assertTrue(self.ledger.attest_origin("scout-1", verify_only=True).ok)
        self.assertFalse(os.path.lexists(self.ledger.ledger_path))
        self.assertFalse(os.path.lexists(self.ctx.data_dir / ".hold-ledger.lock"))

    def test_legacy_reason_filter_decodes_toon_markdown_and_json(self) -> None:
        import base64

        reason = "Pick (A or B)\nsecond line"
        enc = "fm-hold-v1:" + base64.b64encode(reason.encode()).decode()

        def run(fmt: str, text: str) -> str:
            proc = subprocess.run(
                [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "legacy-reasons", fmt],
                input=text, capture_output=True, text=True, check=True,
                env={**os.environ, "FM_HOME": str(self.ctx.fm_home), "FM_DATA_OVERRIDE": str(self.ctx.data_dir)},
            )
            return proc.stdout

        toon = run("toon", f"tasks[1]{{id,hold_reason}}:\n  t1,{enc}\ntask:\n  hold_reason: {enc}\n")
        self.assertEqual(toon, f"tasks[1]{{id,hold_reason}}:\n  t1,{json.dumps(reason)}\ntask:\n  hold_reason: {json.dumps(reason)}\n")
        md = run("markdown", f"- [ ] t1 - T (hold: {enc}) (hold-kind: captain)\n")
        self.assertEqual(md, f"- [ ] t1 - T (hold: {json.dumps(reason)}) (hold-kind: captain)\n")
        snap = json.loads(run("json", json.dumps({"records": [{"id": "t1", "hold_reason": enc}, {"id": "t2", "hold_reason": "fm-hold-v1:%%"}]})))
        self.assertEqual([r["hold_reason"] for r in snap["records"]], [reason, "fm-hold-v1:%%"])

    def test_pending_resolution_preserves_freeze_on_failure_for_all_close_paths(self) -> None:
        (self.ctx.fm_home / "projects" / "demo").mkdir(parents=True)
        for tid, fail_op, fn in (
            ("frz-ans", "complete", lambda: self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="frz-ans", text="ok"))),
            (
                "frz-wd",
                "complete",
                lambda: self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="frz-wd", ruling_id="ruling-ok", text="ev")),
            ),
            (
                "frz-rec",
                "complete",
                lambda: self.ledger.resolve(
                    hl.ResolveRequest(mode="reconcile_close", task_id="frz-rec", text="ev", verified_outcome="moot")
                ),
            ),
        ):
            proj = f"proj-{tid}"
            if tid == "frz-wd":
                self._hold(tid)
                self._hold("ruling-ok")
                self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ruling-ok", text=f"drop {tid}"))
            else:
                self._hold(tid)
            self.ledger.hold(hl.HoldRequest(task_id=tid, freeze_project=proj))
            self.adapter.fail_mutations.add(fail_op)
            with self.assertRaises(hl.HoldLedgerError):
                fn()
            frozen_view = self.ledger.inspect(hl.LedgerQuery(view="frozen", project=proj))
            self.assertEqual(frozen_view.exit_code, 0, f"{tid}: freeze dropped before backend transition")
            self.adapter.fail_mutations.clear()
            fn()
            self.assertEqual(self.ledger.inspect(hl.LedgerQuery(view="frozen", project=proj)).exit_code, 1)

    def test_failed_prepare_new_work_keeps_retained_deliverable(self) -> None:
        self._hold("ret-fail")
        deliv = hl.RetainedDeliverable("report", "data/ret-fail/report.md", "2026-12-01T02:00:00Z")
        self.ledger.record_deliverable_retention("ret-fail", deliv)
        self.adapter.fail_mutations.add("update_raw_body")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.record_deliverable_retention("ret-fail", None, clear_for_new_work=True)
        still = self.ledger._read_entries_readonly()["ret-fail"]
        self.assertEqual(still.retained_deliverable, deliv)
        self.assertEqual(still.historical_deliverables, ())
        self.adapter.fail_mutations.clear()
        cleared = self.ledger.record_deliverable_retention("ret-fail", None, clear_for_new_work=True)
        self.assertIsNone(cleared.retained_deliverable)  # type: ignore[union-attr]
        self.assertEqual(cleared.historical_deliverables, (deliv,))  # type: ignore[union-attr]

    def test_interrupted_retries_enforce_matching_inputs_for_unstamped_and_withdraw(self) -> None:
        # 1. Unstamped hold refuses changed answer after failed close
        self.adapter.rows["unstamped-ans"] = _row("unstamped-ans", held=True, hold_kind="captain")
        with self.ledger._ledger_tx() as entries:
            entries["unstamped-ans"] = hl.HoldEntry(
                task_id="unstamped-ans", title="U1", repo="firstmate", kind="captain", active=True,
                hold_set=None, until=None, reason="q", owner="captain", origin=None, category="spend",
                if_no="wait", recommendation=None, frozen_project=None, resolutions=(), reconcile_notes=(),
                retained_deliverable=None, historical_deliverables=(),
            )
        self.adapter.fail_mutations.add("complete")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="unstamped-ans", text="Approve"))
        self.adapter.fail_mutations.clear()
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="unstamped-ans", text="Deny"))
        res_a = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="unstamped-ans", text="Approve"))
        self.assertEqual((res_a.outcome, res_a.occurrence), ("answered", 1))

        # 2. Unstamped hold refuses changed reconcile evidence after failed close
        self.adapter.rows["unstamped-rec"] = _row("unstamped-rec", held=True, hold_kind="captain")
        with self.ledger._ledger_tx() as entries:
            entries["unstamped-rec"] = hl.HoldEntry(
                task_id="unstamped-rec", title="U2", repo="firstmate", kind="captain", active=True,
                hold_set=None, until=None, reason="q", owner="captain", origin=None, category="spend",
                if_no="wait", recommendation=None, frozen_project=None, resolutions=(), reconcile_notes=(),
                retained_deliverable=None, historical_deliverables=(),
            )
        self.adapter.fail_mutations.add("complete")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="reconcile_close", task_id="unstamped-rec", text="ev-1", verified_outcome="moot"))
        self.adapter.fail_mutations.clear()
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="reconcile_close", task_id="unstamped-rec", text="ev-2", verified_outcome="moot"))
        res_r = self.ledger.resolve(hl.ResolveRequest(mode="reconcile_close", task_id="unstamped-rec", text="ev-1", verified_outcome="moot"))
        self.assertEqual((res_r.outcome, res_r.occurrence), ("reconciled", 1))

        # 3. Withdraw refuses edited evidence or different ruling on interrupted retry
        self._hold("wd-target")
        self._hold("wd-ruling-1")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="wd-ruling-1", text="cancel wd-target"))
        self._hold("wd-ruling-2")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="wd-ruling-2", text="also wd-target"))
        self.adapter.fail_mutations.add("complete")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wd-target", ruling_id="wd-ruling-1", text="ev-one"))
        self.adapter.fail_mutations.clear()
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wd-target", ruling_id="wd-ruling-1", text="ev-edited"))
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wd-target", ruling_id="wd-ruling-2", text="ev-one"))
        res_w = self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wd-target", ruling_id="wd-ruling-1", text="ev-one"))
        self.assertEqual((res_w.outcome, res_w.occurrence), ("withdrawn", 1))

    def test_corrupt_null_entry_and_overcap_diverged_fail_closed(self) -> None:
        self._hold("ok-hold")
        self.ledger.hold(hl.HoldRequest(task_id="ok-hold", freeze_project="demo"))
        self.adapter.rows["ok-hold"] = replace(self.adapter.rows["ok-hold"], hold_kind="captain")  # type: ignore[misc]
        # Inject null entry into hold-ledger.json -> frozen fails closed (exit 2)
        doc = json.loads(self.ledger.ledger_path.read_text(encoding="utf-8"))
        doc["entries"]["corrupt"] = None
        self.ledger.ledger_path.write_text(json.dumps(doc), encoding="utf-8")
        with self.assertRaises(hl.HoldLedgerError) as cm:
            self.ledger.inspect(hl.LedgerQuery(view="frozen", project="demo"))
        self.assertEqual(cm.exception.exit_code, 2)
        # Restore valid ledger and verify diverged skips over-cap status log
        doc["entries"].pop("corrupt")
        self.ledger.ledger_path.write_text(json.dumps(doc), encoding="utf-8")
        self._hold("other-hold")
        (self.ctx.state_dir / "huge.status").write_text(
            "needs-decision [key=ok-hold]: q\nresolved [key=ok-hold]: done\n" + ("x" * 256) + "\n", encoding="utf-8"
        )
        (self.ctx.state_dir / "small.status").write_text(
            "needs-decision [key=other-hold]: q\nresolved [key=other-hold]: done\n", encoding="utf-8"
        )
        prev_cap = os.environ.get("FM_STATUS_CAP_BYTES")
        prev_res = os.environ.get("FM_STATUS_CAP_RESERVE_BYTES")
        os.environ["FM_STATUS_CAP_BYTES"] = "128"
        os.environ["FM_STATUS_CAP_RESERVE_BYTES"] = "32"
        stderr_buf = io.StringIO()
        old_stderr = sys.stderr
        sys.stderr = stderr_buf
        try:
            div = self.ledger.inspect(hl.LedgerQuery(view="diverged"))
        finally:
            sys.stderr = old_stderr
            if prev_cap is None:
                os.environ.pop("FM_STATUS_CAP_BYTES", None)
            else:
                os.environ["FM_STATUS_CAP_BYTES"] = prev_cap
            if prev_res is None:
                os.environ.pop("FM_STATUS_CAP_RESERVE_BYTES", None)
            else:
                os.environ["FM_STATUS_CAP_RESERVE_BYTES"] = prev_res
        self.assertEqual([it["task_id"] for it in div.payload["items"]], ["other-hold"])
        self.assertIn("refused to read huge.status", stderr_buf.getvalue())


    def test_keyed_replay_never_resolves_a_hold_opened_after_the_answer_was_read(self) -> None:
        ledger = self.ledger

        class ReholdOnProbe(hl.InMemoryBacklogAdapter):
            rehold = None

            def probe(self, task_id: str) -> hl.BacklogRow | None:
                pending, self.rehold = self.rehold, None
                if pending is not None:
                    pending()
                return super().probe(task_id)

        adapter = ReholdOnProbe()
        self.adapter = ledger.backlog = adapter
        self._hold("card")
        answer = (("card", "yes", "", "release"),)
        first = ledger.resolve(hl.ResolveRequest(mode="answers_batch", source="slack-dm", key_answers=answer))
        self.assertEqual((first.closed, first.skipped), (1, 0))
        self.assertIsNone(adapter.rows["card"].hold_kind)

        calls = {"n": 0}

        def rehold_after_the_reader() -> None:
            self._hold("card")

        original = ledger._resolve_entry_id

        def read_then_arm(*args: object, **kwargs: object):  # type: ignore[no-untyped-def]
            found = original(*args, **kwargs)  # type: ignore[arg-type]
            calls["n"] += 1
            adapter.rehold = rehold_after_the_reader
            return found

        ledger._resolve_entry_id = read_then_arm  # type: ignore[method-assign]
        replay = ledger.resolve(hl.ResolveRequest(mode="answers_batch", source="slack-dm", key_answers=answer))
        self.assertEqual(calls["n"], 1)
        self.assertEqual((replay.closed, replay.skipped), (0, 1))
        self.assertEqual(adapter.rows["card"].hold_kind, "captain")
        self.assertEqual(len(ledger._read_entries_readonly()["card"].resolutions), 1)

    def test_released_call_still_verifies_for_its_origin(self) -> None:
        self.adapter.rows["origin-task"] = _row("origin-task", kind="scout")
        self._hold("call-1", origin="origin-task")
        (self.ctx.state_dir / "origin-task.meta").write_text(
            "decisions_reviewed=1\ndecision_keys=call-1\n", encoding="utf-8"
        )
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="call-1", text="Go", release=True))
        self.assertIsNone(self.adapter.rows["call-1"].hold_kind)
        self.assertTrue(self.ledger.attest_origin("origin-task", verify_only=True).ok)

        # After the released task later completes normally (done, still without hold_kind), verify still passes.
        self.adapter.rows["call-1"] = _row("call-1", state="done", hold_kind=None)
        self.assertTrue(self.ledger.attest_origin("origin-task", verify_only=True).ok)

        # Re-holding while open and externally unholding (active=True in ledger, hold_kind=None on row) still fails verify.
        self._hold("call-2", origin="origin-task")
        (self.ctx.state_dir / "origin-task.meta").write_text(
            "decisions_reviewed=1\ndecision_keys=call-2\n", encoding="utf-8"
        )
        self.adapter.rows["call-2"] = _row("call-2", state="done", hold_kind=None)
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.attest_origin("origin-task", verify_only=True)

        self.adapter.rows["plain"] = _row("plain")
        (self.ctx.state_dir / "origin-task.meta").write_text(
            "decisions_reviewed=1\ndecision_keys=plain\n", encoding="utf-8"
        )
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.attest_origin("origin-task", verify_only=True)

    def test_holds_view_buckets_by_the_requested_observation_date(self) -> None:
        self._hold("dated-call", until="2000-01-02")
        observed = 946684800  # 2000-01-01T00:00:00Z
        view = self.ledger.inspect(hl.LedgerQuery(view="holds", now_epoch=observed))
        item = next(h for h in view.payload["holds"] if h["task_id"] == "dated-call")
        self.assertEqual(item["hold_bucket"], "dated")
        self.assertFalse(item["captain_actionable"])

    def test_legacy_hydration_keeps_deliverable_delay_and_reconcile_note(self) -> None:
        digest = hl._sha256_text("Proceed")
        note_digest = hl._sha256_text("Still waiting on legal.")
        delay = {"kind": "delay", "hold_id": "old-ship", "hours_open": 3.5, "answer": "Proceed", "at": "2026-10-02T00:00:00.000001Z"}
        body = "\n".join(
            [
                "Captain hold set: 2026-10-01T00:00:00Z",
                "",
                "Resolution recorded by fm-captain-hold.",
                f"Decision digest: {digest}",
                "Resolution mode: answered",
                "Resolved at: 2026-10-02T00:00:00Z",
                "Captain hold delay: " + json.dumps(delay),
                "",
                "Captain decision:",
                "Proceed",
                "",
                "Captain hold reconciled: 2026-10-03T00:00:00Z",
                f"Reconcile request: 2026-10-02T12:00:00Z | board | lane 2 | note digest: {note_digest}",
                "Still waiting on legal.",
                "",
                "Historical deliverable of the finished work: PR https://example.test/o/r/pull/1",
                "Deliverable of the finished work: report data/old-ship/report.md",
            ]
        )
        entry = hl._entry_from_legacy_fields(
            task_id="old-ship", title="Old", repo="firstmate", kind="ship", active=True, until=None,
            raw_reason="Ship it?", raw_body=body,
        )
        self.assertEqual(entry.resolutions[-1].delay_event, delay)
        self.assertEqual(
            [(n.requested_at, n.source, n.digest, n.text) for n in entry.reconcile_notes],
            [("2026-10-02T12:00:00Z", "board | lane 2", note_digest, "Still waiting on legal.")],
        )
        self.assertEqual(
            entry.retained_deliverable, hl.RetainedDeliverable("report", "data/old-ship/report.md", "")
        )
        self.assertEqual(entry.historical_deliverables, ())

    def test_reopened_legacy_ruling_cannot_authorize_a_withdrawal(self) -> None:
        self._hold("target")
        ruling = hl.HoldEntry(
            task_id="old-ruling", title="Old ruling", repo="firstmate", kind="captain", active=False,
            hold_set="2026-11-01T00:00:00Z", until=None, reason="Rule on target", owner="captain", origin=None,
            category=None, if_no=None, recommendation=None, frozen_project=None,
            resolutions=(
                hl.HoldResolution(
                    occurrence=1, mode="answered", digest=hl._sha256_text("Drop target"),
                    resolves_hold_set="2026-11-01T00:00:00Z", resolved_at="2026-12-02T00:00:00Z",
                    answered_by=None, text="Drop target",
                ),
            ),
            reconcile_notes=(), retained_deliverable=None, historical_deliverables=(),
        )
        self.adapter.legacy_rows["old-ruling"] = (ruling, "direct")
        self.adapter.rows["old-ruling"] = _row("old-ruling", state="queued")
        with self.assertRaises(hl.HoldLedgerError) as refused:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="target", ruling_id="old-ruling", text="moot"))
        self.assertIn("not a recorded captain ruling", str(refused.exception))
        self.assertEqual(self.adapter.rows["target"].hold_kind, "captain")

        self.adapter.rows["old-ruling"] = _row("old-ruling", state="done", hold_kind="captain")
        done = self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="target", ruling_id="old-ruling", text="moot"))
        self.assertEqual(done.outcome, "withdrawn")

    def test_bare_id_freeze_stores_the_entry_under_the_canonical_row_id(self) -> None:
        class PrefixedIds(hl.InMemoryBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return super().probe(task_id if task_id.startswith("fm-") else f"fm-{task_id}")

        adapter = PrefixedIds()
        self.ledger.backlog = adapter
        adapter.rows["fm-bare"] = _row("fm-bare", held=True, hold_kind="captain")
        legacy = hl._entry_from_legacy_fields(
            task_id="fm-bare", title="Task title", repo="firstmate", kind="captain", active=True, until=None,
            raw_reason="Legacy call", raw_body="",
        )
        adapter.legacy_rows["bare"] = (legacy, "direct")
        adapter.legacy_rows["fm-bare"] = (legacy, "direct")
        frozen = self.ledger.hold(hl.HoldRequest(task_id="bare", freeze_project="proj"))
        self.assertEqual(frozen.task_id, "fm-bare")
        self.assertEqual(list(self.ledger._read_entries_readonly()), ["fm-bare"])
        self.assertEqual(self.ledger._read_entries_readonly()["fm-bare"].frozen_project, "proj")

    def test_decision_file_words_keep_their_line_endings(self) -> None:
        self._hold("crlf-call")
        words = self.base / "decision.txt"
        words.write_bytes(b"yes\r\nplease\r\n")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="crlf-call", decision_file=words))
        recorded = self.ledger._read_entries_readonly()["crlf-call"].resolutions[-1]
        self.assertEqual(recorded.text, "yes\r\nplease\r")
        self.assertEqual(recorded.digest, hl._sha256_text("yes\r\nplease\r"))

    def test_gerrit_close_evidence_is_a_merged_change_with_its_url(self) -> None:
        change = hl.RetainedDeliverable("gerrit", "https://gerrit.example.test/c/proj/+/42", "")
        self.assertEqual(hl._deliverable_ledger_args(change), ("merged_pr", change.value))

    def _write_retain_marker(self, task_id: str, spawn_gen: str, pr_url: str, *, mode: str = "retain") -> Path:
        marker = self.ctx.state_dir / f"{task_id}.backlog-close"
        marker.write_text(
            f"id={task_id}\n"
            f"data={self.ctx.data_dir}\n"
            f"spawn_gen={spawn_gen}\n"
            f"cleanup_incomplete=0\n"
            f"mode={mode}\n"
            f"arg=--pr\n"
            f"arg={pr_url}\n",
            encoding="utf-8",
        )
        os.chmod(marker, 0o600)
        return marker

    def test_pending_retention_is_persisted_before_backend_close(self) -> None:
        ledger = self.ledger
        observed_before_done: dict[str, hl.RetainedDeliverable | None] = {}

        class CrashAfterDoneAdapter(hl.InMemoryBacklogAdapter):
            crash_ids: set[str] = set()

            def complete_task(
                self, task_id: str, summary_body: str, deliverable: hl.RetainedDeliverable | None
            ) -> tuple[str, ...]:
                observed_before_done[task_id] = ledger._read_entries_readonly()[task_id].retained_deliverable
                out = super().complete_task(task_id, summary_body, deliverable)
                if task_id in self.crash_ids:
                    self.crash_ids.remove(task_id)
                    raise RuntimeError("simulated crash after backend done")
                return out

        adapter = CrashAfterDoneAdapter()
        self.adapter = ledger.backlog = adapter

        # 1. answer path: crash right after backend done, then replay.
        self._hold("ans-ret")
        pr_ans = "https://github.com/org/repo/pull/101"
        self._write_retain_marker("ans-ret", "gen-a1", pr_ans)
        adapter.crash_ids.add("ans-ret")
        with self.assertRaisesRegex(RuntimeError, "simulated crash"):
            ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ans-ret", text="Ship it"))
        self.assertEqual(observed_before_done["ans-ret"].value, pr_ans)  # type: ignore[union-attr]
        self.assertEqual(adapter.rows["ans-ret"].state, "done")
        # Replay after simulated marker removal still preserves the durable retained deliverable.
        (self.ctx.state_dir / "ans-ret.backlog-close").unlink()
        replay = ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ans-ret", text="Ship it"))
        self.assertTrue(replay.ok)
        stored_ans = ledger._read_entries_readonly()["ans-ret"]
        self.assertFalse(stored_ans.active)
        self.assertIsNotNone(stored_ans.retained_deliverable)
        self.assertEqual(stored_ans.retained_deliverable.value, pr_ans)  # type: ignore[union-attr]

        # 2. withdraw path: pending retention is durable before backend close.
        self._hold("wdr-ret")
        self._hold("ruling-wdr")
        ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ruling-wdr", text="Supersedes wdr-ret"))
        pr_wdr = "https://github.com/org/repo/pull/102"
        self._write_retain_marker("wdr-ret", "gen-w1", pr_wdr)
        adapter.crash_ids.add("wdr-ret")
        with self.assertRaisesRegex(RuntimeError, "simulated crash"):
            ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wdr-ret", ruling_id="ruling-wdr", text="moot"))
        self.assertEqual(observed_before_done["wdr-ret"].value, pr_wdr)  # type: ignore[union-attr]
        (self.ctx.state_dir / "wdr-ret.backlog-close").unlink()
        ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="wdr-ret", ruling_id="ruling-wdr", text="moot"))
        self.assertEqual(ledger._read_entries_readonly()["wdr-ret"].retained_deliverable.value, pr_wdr)  # type: ignore[union-attr]

        # 3. reconcile close path: pending retention is durable before backend close.
        self._hold("rec-ret")
        pr_rec = "https://github.com/org/repo/pull/103"
        self._write_retain_marker("rec-ret", "gen-r1", pr_rec)
        adapter.crash_ids.add("rec-ret")
        with self.assertRaisesRegex(RuntimeError, "simulated crash"):
            ledger.resolve(
                hl.ResolveRequest(mode="reconcile_close", task_id="rec-ret", text="Verified", verified_outcome="answered")
            )
        self.assertEqual(observed_before_done["rec-ret"].value, pr_rec)  # type: ignore[union-attr]
        (self.ctx.state_dir / "rec-ret.backlog-close").unlink()
        ledger.resolve(
            hl.ResolveRequest(mode="reconcile_close", task_id="rec-ret", text="Verified", verified_outcome="answered")
        )
        self.assertEqual(ledger._read_entries_readonly()["rec-ret"].retained_deliverable.value, pr_rec)  # type: ignore[union-attr]

    def test_pending_retention_checks_spawn_gen_and_supersedes_older_deliverable(self) -> None:
        # Stale marker (older spawn_gen than current meta) must not be attached and is discarded.
        self._hold("stale-gen")
        meta = self.ctx.state_dir / "stale-gen.meta"
        meta.write_text("kind=ship\nspawn_gen=gen-new\n", encoding="utf-8")
        os.chmod(meta, 0o600)
        stale_marker = self._write_retain_marker("stale-gen", "gen-old", "https://github.com/org/repo/pull/11")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="stale-gen", text="Done"))
        self.assertIsNone(self.ledger._read_entries_readonly()["stale-gen"].retained_deliverable)
        self.assertFalse(stale_marker.exists())

        # Matching spawn_gen marker IS attached.
        self._hold("match-gen")
        meta2 = self.ctx.state_dir / "match-gen.meta"
        meta2.write_text("kind=ship\nspawn_gen=gen-cur\n", encoding="utf-8")
        os.chmod(meta2, 0o600)
        pr_cur = "https://github.com/org/repo/pull/12"
        self._write_retain_marker("match-gen", "gen-cur", pr_cur)
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="match-gen", text="Done"))
        self.assertEqual(self.ledger._read_entries_readonly()["match-gen"].retained_deliverable.value, pr_cur)  # type: ignore[union-attr]

        # Newer pending marker supersedes an already-recorded older deliverable and archives the old one.
        self._hold("newer-ret")
        old_pr = "https://github.com/org/repo/pull/20"
        new_pr = "https://github.com/org/repo/pull/21"
        self.ledger.record_deliverable_retention(
            "newer-ret", hl.RetainedDeliverable("pr", old_pr, "2026-12-01T00:00:00Z")
        )
        self._write_retain_marker("newer-ret", "gen-next", new_pr)
        self.ledger.resolve(
            hl.ResolveRequest(mode="reconcile_close", task_id="newer-ret", text="Verified", verified_outcome="answered")
        )
        final = self.ledger._read_entries_readonly()["newer-ret"]
        self.assertEqual(final.retained_deliverable.value, new_pr)  # type: ignore[union-attr]
        self.assertEqual([d.value for d in final.historical_deliverables], [old_pr])

    def test_crlf_reconcile_word_is_rejected_on_close_and_close_key(self) -> None:
        self._hold("crlf-rec")
        bad_ev = self.base / "reconcile-crlf.txt"
        bad_ev.write_bytes(b"reconcile\r\n")
        with self.assertRaisesRegex(hl.HoldLedgerError, "reconcile requests verification"):
            self.ledger.resolve(
                hl.ResolveRequest(
                    mode="reconcile_close", task_id="crlf-rec", decision_file=bad_ev, verified_outcome="answered"
                )
            )
        status_file = self.ctx.state_dir / "owner-1.status"
        status_file.write_text("2026-12-01T00:00:00Z needs-decision [key=k1]: confirm\n", encoding="utf-8")
        with self.assertRaisesRegex(hl.HoldLedgerError, "reconcile requests verification"):
            self.ledger.resolve(
                hl.ResolveRequest(
                    mode="reconcile_close_key",
                    owner_id="owner-1",
                    key="k1",
                    decision_file=bad_ev,
                    verified_outcome="answered",
                )
            )

    def test_non_executable_tasks_axi_exits_unreadable_and_slack_probe_refuses_exit_1_error(self) -> None:
        stub_dir = self.base / "nonexec-bin"
        stub_dir.mkdir()
        fake_axi = stub_dir / "tasks-axi"
        fake_axi.write_text("#!/bin/sh\necho 0.2.6\n", encoding="utf-8")
        os.chmod(fake_axi, 0o644)
        (self.ctx.data_dir / "backlog.md").write_text("# Backlog\n\n## Queued\n", encoding="utf-8")
        env = dict(os.environ, PATH=str(stub_dir), FM_HOME=str(self.ctx.fm_home))
        env.pop("FM_TASKS_AXI_COMPATIBLE", None)
        proc = subprocess.run(
            [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "open", "t1", "--identity"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertIn("cannot run tasks-axi", proc.stderr)

        import fm_slack_watch as sw  # type: ignore[import-not-found]

        watch = sw.Watch.__new__(sw.Watch)
        orig_run = sw.run
        try:
            sw.run = lambda *a, **kw: subprocess.CompletedProcess(a, 1, "", "Traceback: PermissionError\n")
            with self.assertRaisesRegex(sw.SlackError, "open_probe_failed"):
                watch.probe("t1")
            sw.run = lambda *a, **kw: subprocess.CompletedProcess(a, 1, "", "")
            self.assertEqual(watch.probe("t1"), (1, "unknown"))
        finally:
            sw.run = orig_run

    def test_holds_view_active_typed_null_until_overrides_stale_backlog_date(self) -> None:
        self._hold("mixed-gen")
        self.adapter.rows["mixed-gen"] = _row("mixed-gen", held=True, hold_kind="captain", hold_until="2099-01-01")
        view = self.ledger.inspect(hl.LedgerQuery(view="holds", now_epoch=1796083200))
        item = next(h for h in view.payload["holds"] if h["task_id"] == "mixed-gen")
        self.assertIsNone(item["until"])
        self.assertEqual(item["hold_bucket"], "live")
        self.assertTrue(item["captain_actionable"])

    def test_keyed_answer_skips_a_hold_reopened_after_its_legacy_opening_was_read(self) -> None:
        ledger = self.ledger
        legacy = hl._entry_from_legacy_fields(
            task_id="old-card", title="Task title", repo="firstmate", kind="captain", active=True, until=None,
            raw_reason="Legacy call", raw_body="Captain hold set: 2026-10-01T00:00:00Z",
        )
        self.adapter.rows["old-card"] = _row("old-card", held=True, hold_kind="captain")
        self.adapter.legacy_rows["old-card"] = (legacy, "direct")
        original = ledger._resolve_entry_id

        def read_then_reopen(*args: object, **kwargs: object):  # type: ignore[no-untyped-def]
            found = original(*args, **kwargs)  # type: ignore[arg-type]
            with ledger._ledger_tx() as live:
                live["old-card"] = replace(legacy, hold_set="2026-12-01T09:00:00Z")
            return found

        ledger._resolve_entry_id = read_then_reopen  # type: ignore[method-assign]
        res = ledger.resolve(
            hl.ResolveRequest(mode="answers_batch", source="slack-dm", key_answers=(("old-card", "yes", "", ""),))
        )
        self.assertEqual((res.closed, res.skipped), (0, 1))
        self.assertEqual(self.adapter.rows["old-card"].hold_kind, "captain")
        self.assertEqual(ledger._read_entries_readonly()["old-card"].resolutions, ())

    def test_hold_keeps_user_body_lines_that_look_like_hold_metadata(self) -> None:
        authored = "Hold set: staging only\n- [ ] step one\n- [ ] step two"
        self.adapter.rows["chk"] = _row("chk", title="Call chk", kind="ship")
        self.adapter.bodies["chk"] = authored
        plain = hl._entry_from_legacy_fields(
            task_id="chk", title="Call chk", repo="firstmate", kind="ship", active=False, until=None,
            raw_reason="", raw_body=authored,
        )
        self.adapter.legacy_rows["chk"] = (plain, "direct")
        self._hold("chk")
        self.assertIn(authored, self.adapter.bodies["chk"])
        legacy_body = "Captain hold set: 2026-10-01T00:00:00Z\nDecision owner: captain\n- [ ] keep this step\n\nNotes stay."
        self.assertEqual(hl._preserved_user_body(legacy_body, plain), "- [ ] keep this step\n\nNotes stay.")

    def test_edited_legacy_ruling_text_cannot_authorize_a_withdrawal(self) -> None:
        self._hold("target")
        body = "\n".join(
            [
                "Captain hold set: 2026-11-01T00:00:00Z",
                "",
                "Resolution recorded by fm-captain-hold.",
                f"Decision digest: {hl._sha256_text('Keep going')}",
                "Resolution mode: answered",
                "Resolved at: 2026-12-02T00:00:00Z",
                "",
                "Captain decision:",
                "Drop target",
            ]
        )
        ruling = hl._entry_from_legacy_fields(
            task_id="old-ruling", title="Old ruling", repo="firstmate", kind="captain", active=False, until=None,
            raw_reason="A call", raw_body=body,
        )
        self.adapter.legacy_rows["old-ruling"] = (ruling, "direct")
        self.adapter.rows["old-ruling"] = _row("old-ruling", state="done", hold_kind="captain")
        with self.assertRaises(hl.HoldLedgerError) as refused:
            self.ledger.resolve(hl.ResolveRequest(mode="withdraw", task_id="target", ruling_id="old-ruling", text="moot"))
        self.assertIn("not a recorded captain ruling", str(refused.exception))
        self.assertEqual(self.adapter.rows["target"].hold_kind, "captain")

    def test_evidence_only_archive_is_not_a_captain_answer(self) -> None:
        (self.ctx.fm_home / ".tasks.toml").write_text('backend = "markdown"\n', encoding="utf-8")
        (self.ctx.data_dir / "done-archive.md").write_text(
            "## Archived 2026-11-01\n"
            "- [x] arch-ev - Old hold (repo: firstmate) (hold: q) (hold-kind: captain)\n"
            "  Resolution recorded by fm-captain-hold.\n"
            f"  Decision digest: {hl._sha256_text('facts')}\n"
            "  Resolution mode: reconciled\n\n"
            "  Reconciliation evidence:\n"
            "  facts\n",
            encoding="utf-8",
        )
        with self.assertRaises(hl.HoldLedgerError) as refused:
            hl.TasksAxiBacklogAdapter(self.ctx).hydrate_legacy("arch-ev", allow_archive=True, allow_migrated=False)
        self.assertIn("reconciliation evidence", str(refused.exception))

    def test_live_legacy_call_wins_over_an_archived_bare_key(self) -> None:
        archived = hl._entry_from_legacy_fields(
            task_id="k1", title="Archived", repo="firstmate", kind="captain", active=False, until=None,
            raw_reason="Old", raw_body="",
        )
        live = replace(archived, task_id="scout-9-decision-k1", title="Live", active=True)

        class ArchiveAware(hl.InMemoryBacklogAdapter):
            def hydrate_legacy(self, task_id, origin=None, *, allow_archive=False, allow_migrated=True, migrated_only=False):  # type: ignore[no-untyped-def]
                if allow_archive and not migrated_only and task_id == "k1":
                    return archived, "archive"
                return super().hydrate_legacy(task_id, origin, migrated_only=migrated_only)

        adapter = ArchiveAware(legacy_rows={"scout-9-decision-k1": (live, "direct")})
        self.ledger.backlog = adapter
        entry, how = self.ledger._resolve_entry_id({}, "scout-9", "k1", allow_archive=True)
        self.assertEqual((entry.task_id, how), ("scout-9-decision-k1", "direct"))
        adapter.legacy_rows.clear()
        entry, how = self.ledger._resolve_entry_id({}, "scout-9", "k1", allow_archive=True)
        self.assertEqual((entry.task_id, how), ("k1", "archive"))

    def test_holds_view_hides_the_generated_block_and_ages_an_unstamped_hold_from_its_filed_date(self) -> None:
        self.ledger.hold(
            hl.HoldRequest(
                task_id="opts", title="Call opts", reason="Pick one\nOption 1: ship (ship)", category="spend",
                category_given=True, if_no="Wait", if_no_given=True,
            )
        )
        self.adapter.rows["opts"] = replace(
            self.adapter.rows["opts"], body=self.adapter.bodies["opts"] + "\n\nAuthored note"
        )
        unstamped = hl._entry_from_legacy_fields(
            task_id="old-legacy", title="Task title", repo="firstmate", kind="captain", active=True, until=None,
            raw_reason="Old call", raw_body="",
        )
        self.adapter.rows["old-legacy"] = replace(_row("old-legacy", held=True, hold_kind="captain"), created="2026-10-01")
        self.adapter.legacy_rows["old-legacy"] = (unstamped, "direct")
        holds = {
            h["task_id"]: h
            for h in self.ledger.inspect(hl.LedgerQuery(view="holds", now_epoch=1796083200)).payload["holds"]
        }
        self.assertEqual(holds["opts"]["body_lines"], ["Authored note"])
        self.assertEqual((holds["old-legacy"]["hold_bucket"], holds["old-legacy"]["hold_age_days"]), ("aged", 61))

    def test_request_filed_under_a_bare_alias_is_read_and_retired_under_the_canonical_id(self) -> None:
        class PrefixedIds(hl.InMemoryBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return super().probe(task_id if task_id.startswith("fm-") else f"fm-{task_id}")

        adapter = PrefixedIds()
        self.ledger.backlog = adapter
        adapter.rows["fm-bare"] = _row("fm-bare", held=True, hold_kind="captain")
        req_dir = self.ctx.state_dir / "reconcile-requests"
        req_dir.mkdir(mode=0o700)
        alias_file = req_dir / "bare.request"
        alias_file.write_text(
            f"schema={hl._RECONCILE_SCHEMA}\ntask=bare\nrequested=2026-11-30T00:00:00Z\nsource=board run 1\n",
            encoding="utf-8",
        )
        os.chmod(alias_file, 0o600)
        note = self.ledger.resolve(hl.ResolveRequest(mode="reconcile_note", task_id="fm-bare", text="Still needed"))
        self.assertEqual(note.outcome, "still-open")
        recorded = self.ledger._read_entries_readonly()["fm-bare"].reconcile_notes[-1]
        self.assertEqual((recorded.requested_at, recorded.source), ("2026-11-30T00:00:00Z", "board run 1"))
        self.assertFalse(os.path.lexists(alias_file))

    def test_exact_repaired_replay_retries_the_body_projection(self) -> None:
        class DictBackend(hl.TasksAxiBacklogAdapter):
            def __init__(self, context: hl.HomeContext) -> None:
                super().__init__(context)
                self.row = _row("closed-out", state="done", hold_kind="captain")
                self.body = "Authored"
                self.fail_updates = 1

            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return self.row if task_id == "closed-out" else None

            def hydrate_legacy(self, task_id, origin=None, **_kwargs):  # type: ignore[no-untyped-def]
                return None

            def show_raw_body_and_state(self, task_id: str) -> tuple[hl.BacklogRow, str] | None:
                return self.row, self.body

            def update_raw_body(self, task_id: str, raw_body: str) -> None:
                if self.fail_updates:
                    self.fail_updates -= 1
                    raise hl.HoldLedgerError("injected body update failure")
                self.body = raw_body

        backend = DictBackend(self.ctx)
        self.ledger.backlog = backend
        req = hl.ResolveRequest(mode="answer", task_id="closed-out", text="Yes, ship it")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(req)
        self.assertEqual(backend.body, "Authored")
        self.assertEqual(self.ledger.resolve(req).outcome, "answered")
        self.assertIn("Yes, ship it", backend.body)
        self.assertIn("Authored", backend.body)

    def test_reason_filter_shows_typed_reasons_and_decodes_only_untyped_rows(self) -> None:
        literal = "fm-hold-v1:SGVsbG8="
        long_reason = "Question " + "x" * 300 + "\nsecond line (b)"
        for task_id, reason in (("lit", literal), ("long", long_reason)):
            self.ledger.hold(
                hl.HoldRequest(
                    task_id=task_id, title=f"Call {task_id}", reason=reason, category="spend",
                    category_given=True, if_no="Wait", if_no_given=True,
                )
            )
        env = {**os.environ, "FM_HOME": str(self.ctx.fm_home), "FM_DATA_OVERRIDE": str(self.ctx.data_dir)}

        def run(fmt: str, text: str) -> str:
            return subprocess.run(
                [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "legacy-reasons", fmt],
                input=text, capture_output=True, text=True, check=True, env=env,
            ).stdout

        toon = run("toon", f"tasks[3]{{id,hold_reason}}:\n  lit,{literal}\n  long,Question xxx...\n  old,{literal}\n")
        self.assertEqual(
            toon, f"tasks[3]{{id,hold_reason}}:\n  lit,{literal}\n  long,{json.dumps(long_reason)}\n  old,\"Hello\"\n"
        )
        md = run("markdown", "- [ ] long - T (hold: Question xxx...) (hold-kind: captain)\n- [ ] old - T (hold: " + literal + ")\n")
        self.assertEqual(
            md,
            "- [ ] long - T (hold: Question " + "x" * 300 + "; second line [b]) (hold-kind: captain)\n"
            '- [ ] old - T (hold: "Hello")\n',
        )

    def test_absent_data_dir_reads_empty_while_unreadable_or_invalid_fails_closed(self) -> None:
        fresh = self.base / "fresh-home"
        (fresh / "state").mkdir(parents=True)
        (fresh / "config").mkdir(parents=True)
        fresh_ctx = hl.HomeContext(fresh, fresh / "data", fresh / "state", fresh / "config")
        fresh_ledger = hl.HoldLedger(fresh_ctx)
        holds_view = fresh_ledger.inspect(hl.LedgerQuery(view="holds"))
        self.assertEqual((holds_view.ok, holds_view.exit_code, holds_view.payload["holds"]), (True, 0, []))
        open_view = fresh_ledger.inspect(hl.LedgerQuery(view="open", task_id="missing", distinguish_absent=True))
        self.assertEqual((open_view.ok, open_view.exit_code), (False, 3))
        (fresh / "state" / "worker.meta").write_text("project=/x/demo\n", encoding="utf-8")
        with self.assertRaises(hl.HoldLedgerError) as frozen_err:
            fresh_ledger.inspect(hl.LedgerQuery(view="frozen", task_id="worker"))
        self.assertEqual(frozen_err.exception.exit_code, 2)

        missing_parent_ctx = hl.HomeContext(
            fresh, self.base / "no-such-home" / "data", fresh / "state", fresh / "config"
        )
        with self.assertRaises(hl.BacklogUnavailableError):
            hl.HoldLedger(missing_parent_ctx).inspect(hl.LedgerQuery(view="holds"))

        file_home = self.base / "file-data-home"
        file_home.mkdir()
        (file_home / "data").write_text("not a dir\n", encoding="utf-8")
        with self.assertRaises(hl.BacklogUnavailableError):
            hl.HoldLedger(
                hl.HomeContext(file_home, file_home / "data", file_home / "state", file_home / "config")
            ).inspect(hl.LedgerQuery(view="holds"))

        if os.geteuid() != 0:
            locked_home = self.base / "locked-data-home"
            locked_data = locked_home / "data"
            locked_data.mkdir(parents=True)
            locked_ledger = hl.HoldLedger(
                hl.HomeContext(locked_home, locked_data, locked_home / "state", locked_home / "config")
            )
            os.chmod(locked_data, 0o000)
            try:
                with self.assertRaises(hl.BacklogUnavailableError):
                    locked_ledger.inspect(hl.LedgerQuery(view="holds"))
                with self.assertRaises(hl.BacklogUnavailableError):
                    locked_ledger.inspect(hl.LedgerQuery(view="open", task_id="any"))
                with self.assertRaises(hl.HoldLedgerError) as ro_err:
                    locked_ledger._read_entries_readonly()
                self.assertEqual(ro_err.exception.exit_code, 2)
            finally:
                os.chmod(locked_data, 0o700)

    def test_legacy_heading_without_a_digest_and_words_is_not_a_recorded_answer(self) -> None:
        legacy = hl._entry_from_legacy_fields(
            task_id="bare-heading", title="Legacy call", repo="firstmate", kind="captain", active=False, until=None,
            raw_reason="Old question", raw_body="Resolution recorded by fm-captain-hold.",
        )
        self.assertEqual(legacy.resolutions, ())
        self.adapter.rows["bare-heading"] = _row("bare-heading", state="done", hold_kind="captain")
        self.adapter.legacy_rows["bare-heading"] = (legacy, "direct")
        (self.ctx.state_dir / "scout-2.meta").write_text("decisions_reviewed=1\ndecision_keys=bare-heading\n", encoding="utf-8")
        with self.assertRaises(hl.HoldLedgerError) as refused:
            self.ledger.attest_origin("scout-2", verify_only=True)
        self.assertIn("without a recorded captain answer", str(refused.exception))

    def test_ordinary_origin_prose_is_not_hold_provenance(self) -> None:
        prose = hl._entry_from_legacy_fields(
            task_id="plain", title="Plain", repo="firstmate", kind="ship", active=False, until=None,
            raw_reason="", raw_body="Origin: upstream-job\n\nChecklist",
        )
        self.assertIsNone(prose.origin)
        generated = hl._entry_from_legacy_fields(
            task_id="plain", title="Plain", repo="firstmate", kind="ship", active=True, until=None,
            raw_reason="", raw_body="Captain hold set: 2026-10-01T00:00:00Z\nCaptain hold origin: scout-9\n\nOrigin: upstream-job",
        )
        self.assertEqual(generated.origin, "scout-9")

    def test_completed_legacy_withdrawal_replays_only_with_its_own_evidence(self) -> None:
        body = "\n".join(
            [
                "Resolution recorded by fm-captain-hold.",
                f"Decision digest: {hl._sha256_text('moot now')}",
                "Resolution mode: withdrawn",
                "Resolves hold set: 2026-10-01T00:00:00Z",
                "Resolved at: 2026-10-02T00:00:00Z",
                "Withdrawn by: moot under the recorded captain ruling old-ruling",
                "Not a captain answer.",
                "",
                "Withdrawal evidence:",
                "moot now",
            ]
        )
        legacy = hl._entry_from_legacy_fields(
            task_id="old-withdrawn", title="Old", repo="firstmate", kind="ship", active=False, until=None,
            raw_reason="", raw_body=body,
        )
        self.adapter.rows["old-withdrawn"] = _row("old-withdrawn", kind="ship")
        self.adapter.legacy_rows["old-withdrawn"] = (legacy, "direct")
        replayed = self.ledger.resolve(
            hl.ResolveRequest(mode="withdraw", task_id="old-withdrawn", ruling_id="old-ruling", text="moot now")
        )
        self.assertEqual(replayed.outcome, "withdrawn")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(
                hl.ResolveRequest(mode="withdraw", task_id="old-withdrawn", ruling_id="old-ruling", text="different")
            )

    def test_legacy_decision_and_note_keep_unicode_line_separators(self) -> None:
        words = "Proceed\u2028with phase B\x0cnow"
        note = "Still waiting\u2029on legal."
        body = "\n".join(
            [
                "Captain hold set: 2026-10-01T00:00:00Z",
                "",
                "Resolution recorded by fm-captain-hold.",
                f"Decision digest: {hl._sha256_text(words)}",
                "Resolution mode: answered",
                "Resolved at: 2026-10-02T00:00:00Z",
                "",
                "Captain decision:",
                words,
                "",
                "Captain hold reconciled: 2026-10-03T00:00:00Z",
                f"Reconcile request: 2026-10-02T12:00:00Z | board | note digest: {hl._sha256_text(note)}",
                note,
            ]
        )
        entry = hl._entry_from_legacy_fields(
            task_id="sep", title="Sep", repo="firstmate", kind="captain", active=False, until=None,
            raw_reason="Q?", raw_body=body,
        )
        self.assertEqual(entry.resolutions[-1].text, words)
        self.assertEqual(entry.reconcile_notes[-1].text, note)
        shown = "task:\n  id: sep\n  state: done\n  held: no\n  hold_kind: captain\n  body: " + json.dumps(body, ensure_ascii=False) + "\n"
        self.assertEqual(hl.TasksAxiBacklogAdapter._parse_show_fields(shown)["body"], body)

    def test_unrelated_pending_reconcile_request_is_not_probed(self) -> None:
        self._hold("target")
        req_dir = self.ctx.state_dir / "reconcile-requests"
        req_dir.mkdir(mode=0o700)
        other = req_dir / "other.request"
        other.write_text(
            f"schema={hl._RECONCILE_SCHEMA}\ntask=other\nrequested=2026-11-30T00:00:00Z\nsource=board\n", encoding="utf-8"
        )
        os.chmod(other, 0o600)
        self.adapter.wedge_ids.add("other")
        done = self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="target", text="Yes"))
        self.assertEqual(done.outcome, "answered")
        self.assertTrue(other.exists())

    def test_incomplete_or_ambiguous_backend_show_is_unreadable_not_closed(self) -> None:
        (self.ctx.data_dir / "backlog.md").write_text("# Backlog\n\n## Queued\n", encoding="utf-8")
        stub_dir = self.base / "partial-bin"
        stub_dir.mkdir()
        fake_axi = stub_dir / "tasks-axi"
        for label, script in (
            ("partial", "#!/bin/sh\nprintf 'task:\\n  id: t1\\n  title: Call\\n'\n"),
            ("substring", "#!/bin/sh\necho 'error: cache said code: NOT_FOUND for shard 3' >&2\nexit 1\n"),
        ):
            fake_axi.write_text(script, encoding="utf-8")
            os.chmod(fake_axi, 0o755)
            env = dict(os.environ, PATH=f"{stub_dir}:/usr/bin:/bin", FM_HOME=str(self.ctx.fm_home), FM_TASKS_AXI_COMPATIBLE="1")
            for key in ("FM_DATA_OVERRIDE", "FM_STATE_OVERRIDE", "FM_CONFIG_OVERRIDE", "TASKS_AXI_BACKEND"):
                env.pop(key, None)
            proc = subprocess.run(
                [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "open", "t1"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 2, f"{label}: {proc.stdout}{proc.stderr}")

    def test_mismatched_show_id_and_incomplete_list_are_unreadable_not_closed(self) -> None:
        (self.ctx.data_dir / "backlog.md").write_text("# Backlog\n\n## Queued\n", encoding="utf-8")
        stub_dir = self.base / "mismatch-bin"
        stub_dir.mkdir()
        fake_axi = stub_dir / "tasks-axi"
        base_env = dict(os.environ, PATH=f"{stub_dir}:/usr/bin:/bin", FM_HOME=str(self.ctx.fm_home), FM_TASKS_AXI_COMPATIBLE="1")
        for key in ("FM_DATA_OVERRIDE", "FM_STATE_OVERRIDE", "FM_CONFIG_OVERRIDE", "TASKS_AXI_BACKEND"):
            base_env.pop(key, None)

        def write_show(returned_id: str, held: str = "no", hold_kind: str = '"-"') -> None:
            fake_axi.write_text(
                f"#!/bin/sh\nprintf 'task:\\n  id: {returned_id}\\n  title: Other\\n  state: queued\\n  held: {held}\\n  hold_kind: {hold_kind}\\n'\n",
                encoding="utf-8",
            )
            os.chmod(fake_axi, 0o755)

        def run_open(tid: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "open", tid],
                env=base_env, capture_output=True, text=True, check=False,
            )

        # Markdown backend must reject both an unrelated task id and a prefixed id.
        for returned in ("other-task", "fm-t1"):
            write_show(returned)
            proc = run_open("t1")
            self.assertEqual(proc.returncode, 2, f"markdown {returned}: {proc.stdout}{proc.stderr}")

        # Beads backend with configured prefix accepts exact/configured prefix and rejects other prefixes or tasks.
        (self.ctx.fm_home / ".tasks.toml").write_text('backend = "beads"\n[beads]\nprefix = "fm"\n', encoding="utf-8")
        write_show("fm-t1", held="yes", hold_kind="captain")
        self.assertEqual(run_open("t1").returncode, 0)
        for returned in ("other-task", "other-t1"):
            write_show(returned)
            proc = run_open("t1")
            self.assertEqual(proc.returncode, 2, f"beads-prefixed {returned}: {proc.stdout}{proc.stderr}")

        # Beads backend without explicit prefix accepts <slug>-<id> alias and rejects unrelated task id.
        (self.ctx.fm_home / ".tasks.toml").write_text('backend = "beads"\n', encoding="utf-8")
        write_show("fm-t1", held="yes", hold_kind="captain")
        self.assertEqual(run_open("t1").returncode, 0)
        write_show("other-task")
        self.assertEqual(run_open("t1").returncode, 2)

        # list_rows must reject listings that omit consumed hold fields such as hold_kind.
        (self.ctx.fm_home / ".tasks.toml").unlink()
        fake_axi.write_text(
            "#!/bin/sh\nprintf 'count: 1\\ntasks[1]{id,state,held}:\\n  t1,queued,yes\\n'\n",
            encoding="utf-8",
        )
        os.chmod(fake_axi, 0o755)
        old_path = os.environ.get("PATH", "")
        old_compat = os.environ.get("FM_TASKS_AXI_COMPATIBLE")
        os.environ["PATH"] = f"{stub_dir}:/usr/bin:/bin"
        os.environ["FM_TASKS_AXI_COMPATIBLE"] = "1"
        try:
            with self.assertRaises(hl.BacklogUnavailableError):
                hl.TasksAxiBacklogAdapter(self.ctx).list_rows()
        finally:
            os.environ["PATH"] = old_path
            if old_compat is None:
                os.environ.pop("FM_TASKS_AXI_COMPATIBLE", None)
            else:
                os.environ["FM_TASKS_AXI_COMPATIBLE"] = old_compat

    def test_retain_deliverable_failure_leaves_ledger_clean_for_valid_retry(self) -> None:
        self._hold("ret-pr")
        bad = hl.RetainedDeliverable("pr", "not-a-url", "2026-12-01T01:00:00Z")
        good = hl.RetainedDeliverable("pr", "https://github.com/example/repo/pull/77", "2026-12-01T02:00:00Z")
        self.adapter.fail_mutations.add("reopen_retained")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.record_deliverable_retention("ret-pr", bad)
        self.assertIsNone(self.ledger._read_entries_readonly()["ret-pr"].retained_deliverable)
        self.adapter.fail_mutations.clear()
        saved = self.ledger.record_deliverable_retention("ret-pr", good)
        self.assertIsNotNone(saved)
        assert saved is not None
        self.assertEqual(saved.retained_deliverable, good)

    def test_legacy_reasons_json_validates_entries_and_overlays_structured_rows(self) -> None:
        env = {**os.environ, "FM_HOME": str(self.ctx.fm_home), "FM_DATA_OVERRIDE": str(self.ctx.data_dir)}
        sample = json.dumps(
            {
                "records": [
                    {
                        "id": "t1",
                        "structured": True,
                        "state": "queued",
                        "hold_kind": "captain",
                        "hold_set": None,
                        "hold_reason": "Short...",
                        "hold_until": "2099-01-01",
                        "captain_drop": False,
                    }
                ]
            }
        )
        for label, bad_doc in (
            ("missing-task-id", {"schema": "fm-hold-ledger.v1", "entries": {"t1": {"active": False}}}),
            (
                "bad-reason-type",
                {
                    "schema": "fm-hold-ledger.v1",
                    "entries": {"t1": {"task_id": "t1", "active": True, "reason": 123}},
                },
            ),
            (
                "bad-retained",
                {
                    "schema": "fm-hold-ledger.v1",
                    "entries": {
                        "t1": {
                            "task_id": "t1",
                            "active": True,
                            "reason": "Q?",
                            "retained_deliverable": {"kind": "bogus", "value": "x"},
                        }
                    },
                },
            ),
        ):
            self.ledger.ledger_path.write_text(json.dumps(bad_doc), encoding="utf-8")
            os.chmod(self.ledger.ledger_path, 0o600)
            proc = subprocess.run(
                [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "legacy-reasons", "json"],
                input=sample, capture_output=True, text=True, check=False, env=env,
            )
            self.assertEqual(proc.returncode, 2, f"{label}: {proc.stdout}{proc.stderr}")

        self.ledger.ledger_path.unlink()
        self.ledger.hold(
            hl.HoldRequest(
                task_id="t1", title="Call t1", reason="Full typed reason (with parens)",
                category="spend", category_given=True, if_no="Wait", if_no_given=True,
            )
        )
        self.ledger.record_deliverable_retention("t1", hl.RetainedDeliverable("dropped", "dropped", "2026-12-01T00:00:00Z"))
        proc = subprocess.run(
            [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "legacy-reasons", "json"],
            input=sample, capture_output=True, text=True, check=True, env=env,
        )
        rec = json.loads(proc.stdout)["records"][0]
        self.assertEqual(rec["hold_reason"], "Full typed reason (with parens)")
        self.assertIsNone(rec["hold_until"])
        self.assertTrue(rec["captain_drop"])


    def test_bare_id_filing_takes_custody_of_the_created_row(self) -> None:
        ctx = self.ctx
        locked: list[bool] = []

        class PrefixingAdapter(hl.InMemoryBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return super().probe(task_id if task_id.startswith("fm-") else f"fm-{task_id}")

            def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> None:
                super().create_hold_task(f"fm-{task_id}", title, repo, summary_body)

            def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None:
                locked.append(os.path.lexists(ctx.state_dir / f".control-{task_id}.lock"))
                super().apply_hold(task_id, one_line_reason, until, summary_body)

        self.ledger.backlog = self.adapter = PrefixingAdapter()
        entry = self._hold("bare")
        self.assertEqual(entry.task_id, "fm-bare")
        self.assertEqual(locked, [True])

    def test_alias_runtime_record_blocks_reconcile_close_of_the_canonical_row(self) -> None:
        class AliasAdapter(hl.InMemoryBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return super().probe(task_id) or super().probe(f"fm-{task_id}")

        adapter = AliasAdapter()
        adapter.rows["fm-bare"] = _row("fm-bare", title="Call fm-bare")
        self.ledger.backlog = self.adapter = adapter
        self._hold("fm-bare")
        (self.ctx.state_dir / "bare.meta").write_text("kind=ship\n", encoding="utf-8")
        with self.assertRaisesRegex(hl.HoldLedgerError, "still owns unfinished work"):
            self.ledger.resolve(hl.ResolveRequest(mode="reconcile_close", task_id="bare", verified_outcome="moot", text="Obsolete"))
        self.assertEqual(adapter.rows["fm-bare"].hold_kind, "captain")

    def test_hold_reason_cannot_become_a_dependency_marker(self) -> None:
        projected = hl._sanitize_one_line_reason("Waiting on blocked-by: api - confirm scope; parent:x")
        self.assertNotRegex(projected, r"(blocked-by|parent|discovered-from):")

    def test_authored_indentation_survives_projection(self) -> None:
        body = f"{hl._LEDGER_BODY_BEGIN}\nHold set: x\n{hl._LEDGER_BODY_END}\n\n    indented code\nplain"
        self.assertEqual(hl._preserved_user_body(body), "    indented code\nplain")
        self.assertEqual(hl._preserved_user_body("    indented first\nsecond"), "    indented first\nsecond")

    def test_holds_query_uses_the_current_row_title(self) -> None:
        self._hold("renamed")
        self.adapter.rows["renamed"] = replace(self.adapter.rows["renamed"], title="Current title")
        holds = self.ledger.inspect(hl.LedgerQuery(view="holds")).payload["holds"]
        self.assertEqual(holds[0]["title"], "Current title")
        self.assertEqual(holds[0]["card_fields"]["title"], "Current title")

    def test_reconcile_list_surfaces_an_invalid_request(self) -> None:
        self.ledger._reconcile_dir.mkdir(parents=True, exist_ok=True)
        (self.ledger._reconcile_dir / "broken.request").write_text("garbage\n", encoding="utf-8")
        items = self.ledger.inspect(hl.LedgerQuery(view="reconcile_list")).payload["items"]
        self.assertEqual([i["task_id"] for i in items if "error" in i], ["broken"])

    def test_unstamped_release_record_is_not_replayed_by_a_keyed_answer(self) -> None:
        self._hold("card")
        answer = (("card", "yes", "", ""),)
        text = "Captain answered this call through slack-dm.\nTask: card\nAnswer: yes"
        with self.ledger._ledger_tx() as entries:
            entries["card"] = replace(
                entries["card"],
                resolutions=(
                    hl.HoldResolution(1, "released", hl._sha256_text(text), None, "2026-11-01T00:00:00Z", None, text),
                ),
            )
        batch = self.ledger.resolve(hl.ResolveRequest(mode="answers_batch", source="slack-dm", key_answers=answer))
        self.assertEqual((batch.closed, batch.skipped), (0, 1))
        self.assertEqual(self.adapter.rows["card"].hold_kind, "captain")

    def test_surplus_keyed_answer_fields_close_nothing(self) -> None:
        self._hold("card")
        batch = self.ledger.resolve(
            hl.ResolveRequest(mode="answers_batch", source="slack-dm", key_answers=(("card", "yes", "", "done", "drop"),))
        )
        self.assertEqual((batch.closed, batch.skipped), (0, 1))
        self.assertEqual(self.adapter.rows["card"].hold_kind, "captain")

    def test_release_ends_the_freeze(self) -> None:
        self._hold("frz")
        self.ledger.hold(hl.HoldRequest(task_id="frz", freeze_project="app"))
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="frz", text="Go", release=True))
        self.assertIsNone(self.ledger._read_entries_readonly()["frz"].frozen_project)

    def test_authored_markers_survive_and_reason_markers_do_not_end_the_block(self) -> None:
        authored = f"Notes\n{hl._LEDGER_BODY_BEGIN}\nquoted\n{hl._LEDGER_BODY_END}"
        self.adapter.rows["marked"] = _row("marked", title="Call marked")
        self.adapter.bodies["marked"] = authored
        for reason in (f"first\n{hl._LEDGER_BODY_END}\nleftover", "second"):
            self.ledger.hold(
                hl.HoldRequest(
                    task_id="marked", reason=reason, category="spend", category_given=True,
                    if_no="Wait", if_no_given=True,
                )
            )
        body = self.adapter.bodies["marked"]
        self.assertEqual(hl._preserved_user_body(body), authored)
        self.assertNotIn("leftover", body)

    def test_failed_rehold_restores_the_projected_body(self) -> None:
        self._hold("re", origin="origin-a")
        before = self.adapter.bodies["re"]
        self.adapter.fail_mutations.add("apply_hold")

        def partial(task_id: str, one_line: str, until: str | None, body: str) -> None:
            self.adapter.bodies[task_id] = body
            raise hl.HoldLedgerError("hold refused")

        self.adapter.apply_hold = partial  # type: ignore[method-assign]
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.hold(hl.HoldRequest(task_id="re", reason="Changed", origin="origin-b"))
        self.assertEqual(self.adapter.bodies["re"], before)

    def test_repaired_answer_stays_pending_until_the_body_records_it(self) -> None:
        self._hold("ext")
        self.adapter.rows["ext"] = _row("ext", state="done", hold_kind="captain")
        self.adapter.fail_mutations.add("update_raw_body")
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ext", text="confirmed"))
        self.assertTrue(self.ledger._read_entries_readonly()["ext"].active)
        self.adapter.fail_mutations.clear()
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="ext", text="confirmed"))
        self.assertFalse(self.ledger._read_entries_readonly()["ext"].active)
        self.assertIn("confirmed", self.adapter.bodies["ext"])

    def test_old_release_does_not_attest_a_reused_task_id(self) -> None:
        self.adapter.rows["origin-task"] = _row("origin-task", kind="scout")
        self._hold("call-1", origin="origin-task")
        (self.ctx.state_dir / "origin-task.meta").write_text(
            "decisions_reviewed=1\ndecision_keys=call-1\n", encoding="utf-8"
        )
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="call-1", text="Go", release=True))
        self.adapter.rows["call-1"] = _row("call-1", kind="ship")
        self.adapter.bodies["call-1"] = "unrelated new work"
        with self.assertRaises(hl.HoldLedgerError):
            self.ledger.attest_origin("origin-task", verify_only=True)

    def test_live_derived_call_wins_over_a_rowless_bare_ledger_entry(self) -> None:
        self._hold("pick")
        self.ledger.resolve(hl.ResolveRequest(mode="answer", task_id="pick", text="done"))
        del self.adapter.rows["pick"]
        self._hold("scout-decision-pick")
        entry, _ = self.ledger._resolve_entry_id(self.ledger._read_entries_readonly(), "scout", "pick")
        self.assertEqual(entry.task_id, "scout-decision-pick")

    def test_mutation_deadline_bounds_writes_and_not_productive_reads(self) -> None:
        stub_dir = self.base / "deadline-bin"
        stub_dir.mkdir()
        axi = stub_dir / "tasks-axi"
        axi.write_text(
            "#!/usr/bin/env bash\n"
            'if [ "$1" = show ]; then for i in 1 2 3 4; do echo "$i"; sleep 0.5; done; exit 0; fi\n'
            "exec sleep 30\n",
            encoding="utf-8",
        )
        os.chmod(axi, 0o755)
        env = {"PATH": f"{stub_dir}:/usr/bin:/bin", "FM_TASKS_AXI_TIMEOUT": "1"}
        with mock.patch.dict(os.environ, env):
            adapter = hl.TasksAxiBacklogAdapter(self.ctx)
            self.assertEqual(adapter._run_axi(["show", "t"], bounded=True).returncode, 0)
            with self.assertRaisesRegex(hl.HoldLedgerError, "did not finish within 1s"):
                adapter._run_axi(["reopen", "t"])


    def test_resolution_closes_the_parent_key_opened_under_the_bare_id(self) -> None:
        parent = _make_home(self.base, "parent-main")
        mate = _make_home(self.base, "parent-mate", mate_id="mate-a", parent=parent.fm_home)

        class PrefixedIds(hl.InMemoryBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return super().probe(task_id if task_id.startswith("fm-") else f"fm-{task_id}")

        adapter = PrefixedIds({"fm-old": _row("fm-old", held=True, hold_kind="captain")})
        ledger = hl.HoldLedger(mate, backlog=adapter, clock=lambda: "2026-12-01T00:05:00Z")
        status = parent.state_dir / "mate-a.status"
        status.write_text("needs-decision [key=captain-hold-old-1] [at=1]: choose\n", encoding="utf-8")
        ledger.resolve(hl.ResolveRequest(mode="answer", task_id="old", text="Go"))
        self.assertEqual(hl._status_open_decisions(status), [])


class TestPredicateAndReplayFailures(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.ctx = _make_home(Path(self._tmp.name))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _env(self) -> dict[str, str]:
        env = {k: v for k, v in os.environ.items() if not k.startswith("FM_")}
        env["FM_HOME"] = str(self.ctx.fm_home)
        return env

    def test_predicates_without_tomllib_report_unreadable_not_negative(self) -> None:
        script = (
            "import runpy, sys; sys.modules['tomllib'] = None; path = sys.argv[1]; sys.argv = [path, *sys.argv[2:]]; "
            "runpy.run_path(path, run_name='__main__')"
        )
        for args in (("open", "t1"), ("frozen", "t1"), ("open-bound", "src", "t1")):
            proc = subprocess.run(
                [sys.executable, "-I", "-c", script, str(BIN / "fm_hold_ledger.py"), *args],
                capture_output=True, text=True, check=False, env=self._env(),
            )
            self.assertEqual(proc.returncode, 2, f"{args}: {proc.stderr}")

    def test_refused_predicate_input_is_unreadable_not_negative(self) -> None:
        proc = subprocess.run(
            [sys.executable, "-I", str(BIN / "fm_hold_ledger.py"), "frozen", "not/a/slug"],
            capture_output=True, text=True, check=False, env=self._env(),
        )
        self.assertEqual(proc.returncode, 2, proc.stderr)

    def test_retention_of_a_vanished_row_is_refused(self) -> None:
        ledger = hl.HoldLedger(self.ctx, backlog=hl.InMemoryBacklogAdapter())
        with self.assertRaises(hl.HoldLedgerError):
            ledger.record_deliverable_retention("gone", hl.RetainedDeliverable("note", "local main", "2026-12-01T00:00:00Z"))

    def test_delay_append_preserves_malformed_history_and_frames_by_lf(self) -> None:
        ledger = hl.HoldLedger(self.ctx, backlog=hl.InMemoryBacklogAdapter())
        log = self.ctx.data_dir / "error-log.jsonl"
        history = b'\xff broken\n{"kind":"other"}\r'
        log.write_bytes(history)
        event = {"kind": "delay", "hold_id": "t1", "at": "2026-12-01T00:00:00Z"}
        ledger._append_delay_event("t1", event)
        ledger._append_delay_event("t1", event)
        written = log.read_bytes()
        self.assertTrue(written.startswith(history + b"\n"))
        self.assertEqual([json.loads(line) for line in written[len(history) + 1 :].split(b"\n") if line], [event])

    def test_filed_event_names_the_canonical_row(self) -> None:
        memory = hl.InMemoryBacklogAdapter()

        class PrefixingAxi(hl.TasksAxiBacklogAdapter):
            def probe(self, task_id: str) -> hl.BacklogRow | None:
                return memory.probe(task_id if task_id.startswith("fm-") else f"fm-{task_id}")

            def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> str:
                memory.create_hold_task(f"fm-{task_id}", title, repo, summary_body)
                return f"fm-{task_id}"

            def hydrate_legacy(self, task_id: str, *args: object, **kwargs: object) -> None:
                return None

            def show_raw_body_and_state(self, task_id: str) -> tuple[hl.BacklogRow, str] | None:
                return memory.show_raw_body_and_state(task_id)

            def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None:
                memory.apply_hold(task_id, one_line_reason, until, summary_body)

        ledger = hl.HoldLedger(self.ctx, backlog=PrefixingAxi(self.ctx))
        with mock.patch.object(hl, "_append_fleet_ledger") as events:
            entry = ledger.hold(
                hl.HoldRequest(
                    task_id="pick", title="Pick one", reason="Which?", category="spend",
                    category_given=True, if_no="Wait", if_no_given=True,
                )
            )
        self.assertEqual(entry.task_id, "fm-pick")
        self.assertEqual([c.args[1:3] for c in events.call_args_list], [("filed", "fm-pick")])

    def test_slack_treats_a_wedged_probe_as_unknown(self) -> None:
        import fm_slack_watch

        wedged = subprocess.CompletedProcess([], 124, "", "reached its no-progress bound")
        with mock.patch.object(fm_slack_watch, "run", return_value=wedged):
            watch = fm_slack_watch.Watch.__new__(fm_slack_watch.Watch)
            self.assertEqual(watch.hold({"key": "t1", "identity": "#1"}), "unknown")


class TestControlLockCustody(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)
        self.ctx = _make_home(self.base)
        self.lock = self.ctx.state_dir / ".control-kept.lock"
        self.script = (
            "import sys; sys.path.insert(0, sys.argv[1]); import fm_hold_ledger as hl; from pathlib import Path; "
            "h = Path(sys.argv[2]); ctx = hl.HomeContext(h, h / 'data', h / 'state', h / 'config'); "
            "row = hl.BacklogRow('kept', 'Kept', 'queued', 'ship', 'firstmate', False, None, None, (), None, None); "
            "hl.HoldLedger(ctx, backlog=hl.InMemoryBacklogAdapter({'kept': row})).record_deliverable_retention("
            "'kept', hl.RetainedDeliverable('note', 'kept notes', '2026-12-01T00:00:00Z')); print('retained')"
        )

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _shell(self, body: str, *, stdout: int | None = subprocess.PIPE) -> subprocess.Popen[str]:
        return subprocess.Popen(
            ["bash", "-c", f'set -u; . "$1/fm-wake-lib.sh"; fm_lock_acquire_wait "$2" || exit 9; {body}',
             "_", str(BIN), str(self.lock), sys.executable, self.script, str(self.ctx.fm_home)],
            stdout=stdout, stderr=subprocess.PIPE, stdin=subprocess.PIPE, text=True,
        )

    def test_retention_runs_inside_a_calling_process_custody(self) -> None:
        proc = self._shell('"$3" -I -c "$4" "$1" "$5"; rc=$?; fm_lock_release "$2"; exit "$rc"')
        out, err = proc.communicate(timeout=60)
        self.assertEqual(proc.returncode, 0, err)
        self.assertIn("retained", out)

    def test_retention_waits_for_an_unrelated_holder(self) -> None:
        holder = self._shell('echo held; read -r _; fm_lock_release "$2"')
        assert holder.stdout is not None and holder.stdin is not None
        self.assertEqual(holder.stdout.readline().strip(), "held")
        worker = subprocess.Popen([sys.executable, "-I", "-c", self.script, str(BIN), str(self.ctx.fm_home)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            with self.assertRaises(subprocess.TimeoutExpired):
                worker.communicate(timeout=2)
        finally:
            holder.communicate(input="go\n", timeout=30)
        out, err = worker.communicate(timeout=60)
        self.assertEqual(worker.returncode, 0, err)
        self.assertIn("retained", out)


class TestLedgerLockAroundBackend(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.ctx = _make_home(Path(self._tmp.name))
        self.now_seq = iter([f"2026-12-01T00:{i:02d}:00Z" for i in range(1, 50)])

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _clock(self) -> str:
        return next(self.now_seq)

    def _request(self, task_id: str) -> hl.HoldRequest:
        return hl.HoldRequest(
            task_id=task_id,
            title=f"Call {task_id}",
            reason=f"Decide {task_id}",
            category="spend",
            category_given=True,
            if_no="Stay at current tier",
            if_no_given=True,
        )

    def test_another_task_can_be_held_while_one_task_is_in_its_backend_transition(self) -> None:
        test = self
        free: dict[str, bool] = {}

        class DuringBackend(hl.InMemoryBacklogAdapter):
            def _home_ledger_lock_is_free(self) -> bool:
                lock_path = test.ctx.data_dir / ".hold-ledger.lock"
                if not lock_path.exists():
                    return True
                fd = os.open(lock_path, os.O_RDWR)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
                finally:
                    os.close(fd)
                return True

            def probe(self, task_id: str) -> hl.BacklogRow | None:
                if task_id in ("call-a", "call-rel", "call-legacy"):
                    free["probe"] = free.get("probe", True) and self._home_ledger_lock_is_free()
                return super().probe(task_id)

            def hydrate_legacy(self, task_id: str, origin=None, **kwargs):  # type: ignore[no-untyped-def]
                if task_id == "call-legacy":
                    free["hydrate"] = free.get("hydrate", True) and self._home_ledger_lock_is_free()
                return super().hydrate_legacy(task_id, origin=origin, **kwargs)

            def show_raw_body_and_state(self, task_id: str):  # type: ignore[no-untyped-def]
                if task_id in ("call-a", "call-rel"):
                    free["show_body"] = free.get("show_body", True) and self._home_ledger_lock_is_free()
                return super().show_raw_body_and_state(task_id)

            def create_hold_task(self, task_id: str, title: str, repo: str, summary_body: str) -> None:
                if task_id == "call-a":
                    free["create"] = self._home_ledger_lock_is_free()
                super().create_hold_task(task_id, title, repo, summary_body)

            def apply_hold(self, task_id: str, one_line_reason: str, until: str | None, summary_body: str) -> None:
                if task_id == "call-a":
                    free["hold"] = self._home_ledger_lock_is_free()
                super().apply_hold(task_id, one_line_reason, until, summary_body)

            def release_hold(self, task_id: str, summary_body: str) -> None:
                if task_id == "call-rel":
                    free["release"] = self._home_ledger_lock_is_free()
                super().release_hold(task_id, summary_body)

            def reopen_retained(self, task_id: str, summary_body: str, deliverable) -> None:  # type: ignore[no-untyped-def]
                if task_id == "call-rel":
                    free["reopen_retained"] = self._home_ledger_lock_is_free()
                super().reopen_retained(task_id, summary_body, deliverable)

            def complete_task(self, task_id, summary_body, deliverable):  # type: ignore[no-untyped-def]
                if task_id == "call-a":
                    free["complete"] = self._home_ledger_lock_is_free()
                    if free["complete"]:
                        hl.HoldLedger(test.ctx, backlog=self, clock=test._clock).hold(test._request("call-b"))
                return super().complete_task(task_id, summary_body, deliverable)

        adapter = DuringBackend()
        adapter.rows["call-legacy"] = hl.BacklogRow(
            id="call-legacy",
            title="Legacy call",
            state="queued",
            kind="captain",
            repo="firstmate",
            held=True,
            hold_kind="captain",
            hold_until=None,
            blocked_by=(),
            pr_url=None,
            report_path=None,
        )
        ledger = hl.HoldLedger(self.ctx, backlog=adapter, clock=self._clock)
        ledger.hold(self._request("call-a"))
        result = ledger.resolve(hl.ResolveRequest(mode="answer", task_id="call-a", text="Approved"))
        ledger.resolve(hl.ResolveRequest(mode="answer", task_id="call-legacy", text="Approved legacy"))
        ledger.hold(self._request("call-rel"))
        ledger.record_deliverable_retention(
            "call-rel", hl.RetainedDeliverable("note", "local main", "2026-12-01T00:10:00Z")
        )
        ledger.resolve(hl.ResolveRequest(mode="answer", task_id="call-rel", text="Continue", release=True))
        (self.ctx.state_dir / "origin-lock.meta").write_text("kind=scout\nproject=/tmp/demo\n", encoding="utf-8")
        ledger.attest_origin("origin-lock", ["call-a"])

        self.assertEqual(
            free,
            {
                "probe": True,
                "hydrate": True,
                "show_body": True,
                "create": True,
                "hold": True,
                "complete": True,
                "release": True,
                "reopen_retained": True,
            },
        )
        self.assertTrue(result.ok)
        self.assertEqual(adapter.rows["call-a"].state, "done")
        self.assertEqual(adapter.rows["call-b"].hold_kind, "captain")
        stored = json.loads(ledger.ledger_path.read_text(encoding="utf-8"))["entries"]
        self.assertFalse(stored["call-a"]["active"])
        self.assertEqual([r["text"] for r in stored["call-a"]["resolutions"]], ["Approved"])
        self.assertTrue(stored["call-b"]["active"])
        self.assertEqual(stored["call-b"]["reason"], "Decide call-b")

if __name__ == "__main__":
    unittest.main()
