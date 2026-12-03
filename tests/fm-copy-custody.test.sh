#!/usr/bin/env bash
# tests/fm-copy-custody.test.sh - interface-level contract tests for bin/fm_copy_custody.py.
# Exercises CopyCustody, CustodyPorts (FakeForgeAdapter, FakeRuntimeAdapter, FakeGovernanceAdapter),
# strict O_NOFOLLOW treehouse-state.json parsing, all 5 landed-work proofs, 9-class classify_pool
# precedence + sum-invariant heartbeat rendering, #464 parent-chain custody, repoint_copy rollback,
# return_orphan_slot authorization boundaries, and owes_slot_return derivation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-copy-custody)
trap 'fm_test_cleanup' EXIT

PYTHONDONTWRITEBYTECODE=1 python3 -I - "$ROOT" "$TMP_ROOT" <<'PY' || fail "fm_copy_custody unit suite failed"
from __future__ import annotations

import datetime
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import unittest

ROOT = Path(sys.argv[1])
TMP_ROOT = Path(sys.argv[2])
sys.path.insert(0, str(ROOT / "bin"))

import fm_copy_custody as cc  # noqa: E402


def _git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX")
    }
    res = subprocess.run(["git", "-C", str(cwd), *args], env=env, text=True, capture_output=True)
    if check and res.returncode != 0:
        raise AssertionError(f"git {' '.join(args)} failed in {cwd}: {res.stderr}")
    return res


def _init_project(base: Path, name: str = "repo") -> tuple[Path, Path]:
    bare = base / f"{name}.git"
    proj = base / name
    _git(base, "init", "--bare", "-b", "main", str(bare)) if False else None
    subprocess.run(["git", "init", "-q", "-b", "main", str(proj)], check=True)
    (proj / "README.md").write_text("base\n", encoding="utf-8")
    _git(proj, "add", "README.md")
    _git(proj, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init")
    subprocess.run(["git", "clone", "-q", "--bare", str(proj), str(bare)], check=True)
    _git(proj, "remote", "add", "origin", str(bare))
    _git(proj, "fetch", "-q", "origin")
    _git(proj, "update-ref", "refs/remotes/origin/main", _git(proj, "rev-parse", "HEAD").stdout.strip())
    return proj, bare


def _make_home(base: Path, name: str = "home") -> Path:
    h = base / name
    (h / "state").mkdir(parents=True, exist_ok=True)
    (h / "data").mkdir(parents=True, exist_ok=True)
    (h / "config").mkdir(parents=True, exist_ok=True)
    return h


def _write_state_json(pool_dir: Path, rows: list[dict[str, object]]) -> Path:
    pool_dir.mkdir(parents=True, exist_ok=True)
    sf = pool_dir / "treehouse-state.json"
    out_rows = []
    for i, r in enumerate(rows, 1):
        entry: dict[str, object] = {
            "name": r.get("name", f"s{i}"),
            "path": str(r["path"]),
            "leased": bool(r.get("leased", False)),
            "destroying": bool(r.get("destroying", False)),
            "created_at": r.get("created_at", "2026-12-01T10:00:00Z"),
        }
        for opt in ("lease_holder", "lease_id", "owner_pid"):
            if r.get(opt) is not None:
                entry[opt] = r[opt]
        out_rows.append(entry)
    sf.write_text(json.dumps({"worktrees": out_rows}, indent=2) + "\n", encoding="utf-8")
    return sf


class TestStrictPoolStateAndLeaseHolder(unittest.TestCase):
    def setUp(self) -> None:
        self.case = TMP_ROOT / f"strict_{self._testMethodName}"
        self.case.mkdir(parents=True, exist_ok=True)

    def test_rejects_symlink_duplicate_keys_and_bad_rows(self) -> None:
        real = self.case / "real.json"
        real.write_text('{"worktrees": []}\n', encoding="utf-8")
        sym = self.case / "link.json"
        sym.symlink_to(real)
        with self.assertRaises(ValueError):
            cc.parse_treehouse_state_strict(sym)

        dup_key = self.case / "dup_key.json"
        dup_key.write_text('{"worktrees": [], "worktrees": []}\n', encoding="utf-8")
        with self.assertRaises(ValueError):
            cc.parse_treehouse_state_strict(dup_key)

        dup_slot = self.case / "dup_slot.json"
        p = str(self.case / "pool" / "1" / "repo")
        dup_slot.write_text(
            json.dumps(
                {
                    "worktrees": [
                        {"name": "1", "path": p, "leased": True, "created_at": "2026-12-01T00:00:00Z"},
                        {"name": "2", "path": p, "leased": False, "created_at": "2026-12-01T00:00:00Z"},
                    ]
                }
            ),
            encoding="utf-8",
        )
        st_dup = cc.parse_treehouse_state_strict(dup_slot, require_created_at=True)
        self.assertEqual(len(st_dup.rows), 2)

        missing_ca = self.case / "missing_ca.json"
        missing_ca.write_text('{"worktrees": [{"name": "1", "path": "/tmp/a"}]}', encoding="utf-8")
        with self.assertRaises(ValueError):
            cc.parse_treehouse_state_strict(missing_ca, require_created_at=True)

        bad_ver = self.case / "bad_ver.json"
        bad_ver.write_text('{"version": 1.0, "worktrees": []}', encoding="utf-8")
        with self.assertRaises(ValueError):
            cc.parse_treehouse_state_strict(bad_ver)

        bad_bool = self.case / "bad_bool.json"
        bad_bool.write_text('{"worktrees": [{"name": "1", "path": "/tmp/a", "leased": "yes"}]}', encoding="utf-8")
        with self.assertRaises(ValueError):
            cc.parse_treehouse_state_strict(bad_bool)

    def test_parse_and_format_lease_holder_with_symlink_home_alias(self) -> None:
        home = _make_home(self.case, "primary")
        alias = self.case / "primary-alias"
        alias.symlink_to(home)
        other = _make_home(self.case, "secondary")

        holder = cc.format_lease_holder(alias, "t-1")
        self.assertEqual(holder, f"{home.resolve()}:t-1")
        own, oh, tid, skipped = cc.parse_lease_holder(holder, this_home=home, known_homes=(home, other))
        self.assertEqual((own, tid, skipped), ("this-home", "t-1", False))
        self.assertEqual(Path(oh).resolve(), home.resolve())

        sm_holder = cc.format_lease_holder(home, "sub-1", kind="secondmate")
        self.assertEqual(sm_holder, f"{home.resolve()}:secondmate:sub-1")
        own_sm, _, tid_sm, _ = cc.parse_lease_holder(sm_holder, this_home=home, known_homes=(home, other))
        self.assertEqual((own_sm, tid_sm), ("this-home", "sub-1"))

        skip_holder = cc.format_lease_holder(home, "t-2", skipped=True)
        own_sk, _, tid_sk, is_sk = cc.parse_lease_holder(skip_holder, this_home=home, known_homes=(home,))
        self.assertEqual((own_sk, tid_sk, is_sk), ("this-home", "t-2", True))

        other_holder = cc.format_lease_holder(other, "t-3")
        own_o, _, tid_o, _ = cc.parse_lease_holder(other_holder, this_home=home, known_homes=(home, other))
        self.assertEqual((own_o, tid_o), ("other-home", "t-3"))

        unknown_home = self.case / "unregistered"
        unknown_home.mkdir()
        ext_holder = cc.format_lease_holder(unknown_home, "t-4")
        own_ext, _, _, _ = cc.parse_lease_holder(ext_holder, this_home=home, known_homes=(home,))
        self.assertEqual(own_ext, "other-home")

        legacy_own, _, legacy_tid, _ = cc.parse_lease_holder("legacy-missing-task", this_home=home, known_homes=(home,))
        self.assertEqual((legacy_own, legacy_tid), ("unverified", "legacy-missing-task"))

        rec_own, _, _, _ = cc.parse_lease_holder(cc.RECOVERED_HOLDER, this_home=home, known_homes=(home,))
        self.assertEqual(rec_own, "unverified")


class TestLandedWorkFiveWays(unittest.TestCase):
    def setUp(self) -> None:
        self.case = TMP_ROOT / f"landed_{self._testMethodName}"
        self.case.mkdir(parents=True, exist_ok=True)
        self.proj, self.bare = _init_project(self.case)
        self.wt = self.case / "wt"
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/work", str(self.wt), "main")
        (self.wt / "feature.txt").write_text("v1\n", encoding="utf-8")
        _git(self.wt, "add", "feature.txt")
        _git(self.wt, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "feat 1")
        self.head1 = _git(self.wt, "rev-parse", "HEAD").stdout.strip()

    def _ports(self, pr: cc.PrRecord | Exception | None = None) -> cc.CustodyPorts:
        records = {}
        if pr is not None:
            records[("https://example.invalid/pr/9", "fm/work")] = pr
            records[(None, "fm/work")] = pr
        return cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(records),
            runtime=cc.FakeRuntimeAdapter(),
            governance=cc.FakeGovernanceAdapter(),
            clock=lambda: 1_700_000_000,
        )

    def test_1_local_default_ancestor(self) -> None:
        _git(self.proj, "merge", "-q", "--ff-only", "fm/work")
        v = cc.prove_landed(
            self.proj,
            self.wt,
            delivery_mode="local-only",
            fetch=False,
            ports=self._ports(),
        )
        self.assertTrue(v.landed)
        self.assertEqual(v.method, "local_default_ancestor")

    def test_2_merged_pr_ancestor_and_patch_id_and_rebased(self) -> None:
        # Squash/rebase commit onto main with matching patch-id under merged PR head
        pub = self.case / "pub"
        subprocess.run(["git", "clone", "-q", str(self.bare), str(pub)], check=True)
        _git(pub, "fetch", "-q", str(self.wt), "fm/work:refs/heads/work-tmp")
        (pub / "extra.txt").write_text("ctx\n", encoding="utf-8")
        _git(pub, "add", "extra.txt")
        _git(pub, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "prior main move")
        _git(pub, "cherry-pick", "--allow-empty", self.head1)
        pr_head = _git(pub, "rev-parse", "HEAD").stdout.strip()
        _git(self.wt, "fetch", "-q", str(pub), f"{pr_head}:refs/heads/pr-9-head")

        # Direct ancestor proof
        pr_anc = cc.PrRecord("github", "https://example.invalid/pr/9", 9, True, self.head1, None, "fm/work")
        v_anc = cc.prove_landed(
            self.proj,
            self.wt,
            pr_url=pr_anc.url,
            branch="fm/work",
            fetch=False,
            ports=self._ports(pr_anc),
        )
        self.assertTrue(v_anc.landed)
        self.assertEqual(v_anc.method, "merged_pr_ancestor")

        # Patch-id proof on unpushed commit matching rebased PR head (trees differ via extra.txt)
        pr_reb = cc.PrRecord("github", "https://example.invalid/pr/9", 9, True, pr_head, None, "fm/work")
        v_pid = cc.prove_landed(
            self.proj,
            self.wt,
            pr_url=pr_reb.url,
            branch="fm/work",
            fetch=False,
            ports=self._ports(pr_reb),
        )
        self.assertTrue(v_pid.landed)
        self.assertIn(v_pid.method, ("merged_pr_patch_id", "merged_pr_rebased"))

    def test_3_pipeline_submitted_input_busy_vs_landed(self) -> None:
        # Advance PR head on bare so Step 2 (merged PR head ancestry) does not preempt Step 3 (pipeline DB)
        pub = self.case / "pub_nm"
        subprocess.run(["git", "clone", "-q", str(self.bare), str(pub)], check=True)
        (pub / "other.txt").write_text("other PR commit\n", encoding="utf-8")
        _git(pub, "add", "other.txt")
        _git(pub, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "PR commit")
        pr_head = _git(pub, "rev-parse", "HEAD").stdout.strip()
        _git(self.wt, "fetch", "-q", str(pub), f"{pr_head}:refs/heads/pr-9-head")

        nm_home = self.case / "nm"
        nm_home.mkdir()
        db_path = nm_home / "state.sqlite"
        with sqlite3.connect(db_path) as db:
            db.execute(
                "CREATE TABLE runs (id TEXT, branch TEXT, status TEXT, pr_url TEXT, submitted_head_sha TEXT, last_pushed_sha TEXT, created_at TEXT)"
            )
            db.execute(
                "INSERT INTO runs VALUES ('r1', 'fm/work', 'running', 'https://example.invalid/pr/9', ?, ?, '2026-12-01T00:00:00Z')",
                (self.head1, pr_head),
            )
        old_nm = os.environ.get("NM_HOME")
        os.environ["NM_HOME"] = str(nm_home)
        try:
            pr_m = cc.PrRecord("github", "https://example.invalid/pr/9", 9, True, pr_head, None, "fm/work")
            v_busy = cc.prove_landed(
                self.proj, self.wt, pr_url=pr_m.url, branch="fm/work", fetch=False, ports=self._ports(pr_m)
            )
            self.assertFalse(v_busy.landed)
            self.assertIn("running", v_busy.detail)
        finally:
            if old_nm is None:
                os.environ.pop("NM_HOME", None)
            else:
                os.environ["NM_HOME"] = old_nm

    def test_4_content_in_default_and_fail_closed_unreadable_forge(self) -> None:
        # Without PR, unmerged commit fails
        v_fail = cc.prove_landed(self.proj, self.wt, branch="fm/work", fetch=False, ports=self._ports())
        self.assertFalse(v_fail.landed)

        # Unreadable forge fails closed and records unasked reason
        v_err = cc.prove_landed(
            self.proj,
            self.wt,
            pr_url="https://example.invalid/pr/9",
            branch="fm/work",
            fetch=False,
            ports=self._ports(cc.CustodyUnaskedError("gh network timeout")),
        )
        self.assertFalse(v_err.landed)
        self.assertIn("timeout", v_err.unasked_reason or "")

        # Squash into bare origin/main makes content_in_default succeed even fetch=False after updating ref
        pub = self.case / "pub2"
        subprocess.run(["git", "clone", "-q", str(self.bare), str(pub)], check=True)
        (pub / "feature.txt").write_text("v1\n", encoding="utf-8")
        _git(pub, "add", "feature.txt")
        _git(pub, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "squashed")
        _git(pub, "push", "-q", "origin", "HEAD:main")
        v_nofetch = cc.prove_landed(self.proj, self.wt, branch="fm/work", fetch=False, ports=self._ports())
        self.assertFalse(v_nofetch.landed)
        v_fetch = cc.prove_landed(self.proj, self.wt, branch="fm/work", fetch=True, ports=self._ports())
        self.assertTrue(v_fetch.landed)
        self.assertEqual(v_fetch.method, "content_in_default")

    def test_5_verified_bundle_attended_vs_disallowed_contexts(self) -> None:
        bundle = self.case / "work.bundle"
        _git(self.wt, "bundle", "create", str(bundle), "HEAD")
        sha = hashlib.sha256(bundle.read_bytes()).hexdigest()
        Path(f"{bundle}.sha256").write_text(f"{sha}  {bundle.name}\n", encoding="utf-8")

        v_ok = cc.prove_landed(
            self.proj,
            self.wt,
            branch="fm/work",
            fetch=False,
            allow_verified_bundle=True,
            bundle_file=bundle,
            actor="main",
            ports=self._ports(),
        )
        self.assertTrue(v_ok.landed)
        self.assertEqual(v_ok.method, "verified_bundle")

        for kwargs in (
            {"actor": "branch"},
            {"idle_reap_admission": True},
            {"away_or_quiet": True},
            {"allow_verified_bundle": False},
        ):
            v_no = cc.prove_landed(
                self.proj,
                self.wt,
                branch="fm/work",
                fetch=False,
                bundle_file=bundle,
                ports=self._ports(),
                **kwargs,
            )
            self.assertFalse(v_no.landed, msg=f"verified_bundle unexpectedly allowed for {kwargs}")


class TestClassifyPoolAndHeartbeatAndOrphan(unittest.TestCase):
    def setUp(self) -> None:
        self.case = TMP_ROOT / f"pool_{self._testMethodName}"
        self.case.mkdir(parents=True, exist_ok=True)
        self.home = _make_home(self.case, "home")
        self.other = _make_home(self.case, "other")
        self.proj, _ = _init_project(self.case)
        self.pool = self.case / "pool"
        (self.home / "data" / "secondmates.md").write_text(
            f"- sec - worker (home: {self.other}; scope: all; projects: sample; added 2026-12-01)\n",
            encoding="utf-8",
        )

    def _add_slot(self, name: str, branch: str | None = None, dirty: bool = False, unpushed: bool = False) -> Path:
        slot = self.pool / name / "repo"
        slot.parent.mkdir(parents=True, exist_ok=True)
        if branch:
            _git(self.proj, "worktree", "add", "-q", "-b", branch, str(slot), "main")
        else:
            _git(self.proj, "worktree", "add", "-q", "--detach", str(slot), "main")
        if unpushed:
            (slot / f"{name}.txt").write_text(f"unpushed {name}\n", encoding="utf-8")
            _git(slot, "add", f"{name}.txt")
            _git(slot, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", name)
        if dirty:
            (slot / "dirty.txt").write_text("wip\n", encoding="utf-8")
        return slot

    def _mk_meta(self, home: Path, tid: str, wt: Path, kind: str = "ship", status_line: str = "") -> None:
        (home / "state" / f"{tid}.meta").write_text(
            f"worktree={wt}\nproject={self.proj}\nkind={kind}\nspawn_gen=g1\n", encoding="utf-8"
        )
        if status_line:
            (home / "state" / f"{tid}.status").write_text(status_line + "\n", encoding="utf-8")

    def test_pool_liveness_validation_and_9_classes_plus_sum_invariants(self) -> None:
        # Invalid t_dead < 2*t_quiet refuses cleanly
        (self.home / "config" / "pool-liveness").write_text("t_quiet = 600\nt_dead = 1000\nt_rewake = 300\n", encoding="utf-8")
        with self.assertRaises(cc.CustodyRefusal):
            cc.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)), cc.CustodyPorts(cc.FakeForgeAdapter(), cc.FakeRuntimeAdapter(), cc.FakeGovernanceAdapter()))

        (self.home / "config" / "pool-liveness").write_text("t_quiet = 600\nt_dead = 1200\nt_rewake = 300\n", encoding="utf-8")
        now = 1_700_010_000

        s_other = self._add_slot("s1", "fm/s1")
        s_fin = self._add_slot("s2", "fm/s2")
        s_fail = self._add_slot("s3", "fm/s3", unpushed=True)
        s_held = self._add_slot("s4", "fm/s4", dirty=True)
        s_live = self._add_slot("s5", "fm/s5")
        s_quiet = self._add_slot("s6", "fm/s6")
        s_dead = self._add_slot("s7", "fm/s7")
        s_orphan = self._add_slot("s8", "fm/s8")
        s_unver = self._add_slot("s9", "fm/s9")
        s_avail = self._add_slot("s10")

        self._mk_meta(self.other, "t-other", s_other, "ship", "done: ok")
        self._mk_meta(self.home, "t-fin", s_fin, "ship", f"done [at={now - 700}]: merged")
        self._mk_meta(self.home, "t-fail", s_fail, "ship", f"failed [at={now - 100}]: nope")
        self._mk_meta(self.home, "t-held", s_held, "ship", f"blocked [at={now - 100}]: ask")
        self._mk_meta(self.home, "t-live", s_live, "ship", f"started [at={now - 30}]: run")
        self._mk_meta(self.home, "t-quiet", s_quiet, "ship", f"started [at={now - 700}]: wait")
        self._mk_meta(self.home, "t-dead", s_dead, "ship", f"started [at={now - 1300}]: stale")
        self._mk_meta(self.home, "t-unver", s_unver, "ship", f"started [at={now - 100}]: ?")

        sf = _write_state_json(
            self.pool,
            [
                {"name": "s1", "path": s_other, "leased": True, "lease_holder": cc.format_lease_holder(self.other, "t-other"), "lease_id": "l1"},
                {"name": "s2", "path": s_fin, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-fin"), "lease_id": "l2"},
                {"name": "s3", "path": s_fail, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-fail"), "lease_id": "l3"},
                {"name": "s4", "path": s_held, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-held"), "lease_id": "l4"},
                {"name": "s5", "path": s_live, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-live"), "lease_id": "l5"},
                {"name": "s6", "path": s_quiet, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-quiet"), "lease_id": "l6"},
                {"name": "s7", "path": s_dead, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-dead"), "lease_id": "l7"},
                {"name": "s8", "path": s_orphan, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "l8"},
                {"name": "s9", "path": s_unver, "leased": True, "lease_holder": cc.RECOVERED_HOLDER, "lease_id": "l9"},
                {"name": "s10", "path": s_avail, "leased": False},
            ],
        )
        sf_before = sf.read_bytes()

        liveness = {
            "t-fin": cc.TaskRuntimeFacts("done", "idle", "alive", now - 700, False, False, False, None, False),
            "t-fail": cc.TaskRuntimeFacts("failed", "idle", "alive", now - 100, False, False, False, None, False),
            "t-held": cc.TaskRuntimeFacts("working", "idle", "alive", now - 100, False, False, True, None, False),
            "t-live": cc.TaskRuntimeFacts("working", "busy", "alive", now - 30, False, False, False, None, False),
            "t-quiet": cc.TaskRuntimeFacts("working", "idle", "alive", now - 700, False, False, False, None, False),
            "t-dead": cc.TaskRuntimeFacts("working", "idle", "dead", now - 1300, False, False, False, None, False),
            "t-unver": cc.TaskRuntimeFacts("unknown", "unknown", "unknown", None, False, False, False, None, False),
        }
        ports = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(liveness=liveness),
            governance=cc.FakeGovernanceAdapter(),
            clock=lambda: now,
        )
        custody = cc.CopyCustody(ports)
        report = custody.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)))
        by_name = {s.slot_name: s for s in report.slots}

        self.assertEqual(by_name["s1"].slot_class, cc.SlotClass.OTHER_HOME)
        self.assertEqual(by_name["s2"].slot_class, cc.SlotClass.FINISHED)
        self.assertTrue(by_name["s2"].reap_ready)
        self.assertEqual(by_name["s3"].slot_class, cc.SlotClass.FAILED)
        self.assertEqual(by_name["s3"].preservation, "unlanded-unpushed")
        self.assertEqual(by_name["s4"].slot_class, cc.SlotClass.HELD)
        self.assertEqual(by_name["s4"].preservation, "unlanded-dirty")
        self.assertEqual(by_name["s5"].slot_class, cc.SlotClass.LIVE)
        self.assertEqual(by_name["s6"].slot_class, cc.SlotClass.QUIET)
        self.assertEqual(by_name["s7"].slot_class, cc.SlotClass.DEAD)
        self.assertEqual(by_name["s8"].slot_class, cc.SlotClass.ORPHAN)
        self.assertEqual(by_name["s9"].slot_class, cc.SlotClass.HELD_UNVERIFIED)
        self.assertNotIn("s10", by_name)

        # Read-only guarantee
        self.assertEqual(sf.read_bytes(), sf_before)

        # Sum-invariant heartbeat summary
        hb = report.heartbeat
        self.assertEqual(hb.total_slots, 10)
        self.assertEqual(hb.leased_slots + hb.available_slots, hb.total_slots)
        self.assertEqual(
            hb.finished + hb.failed + hb.held + hb.live + hb.quiet + hb.dead + hb.orphan + hb.other_home + hb.unverified,
            hb.in_use_slots,
        )
        self.assertEqual(
            hb.clean + hb.unlanded_dirty + hb.unlanded_unpushed + hb.unverifiable,
            hb.in_use_slots - hb.other_home,
        )
        lines = hb.format_lines()
        self.assertEqual(len(lines), 3)
        self.assertTrue(lines[0].startswith("pool (treehouse): total=10 leased=9 available=1 in_use=9"))

        # Without session lock return_orphan_slot refuses
        with self.assertRaises(cc.CustodyRefusal):
            custody.return_orphan_slot(cc.ReturnOrphanSlotRequest(home=self.home, slot=s_orphan, approved_id="s8"))

        # Incomplete home visibility downgrades ORPHAN -> HELD-UNVERIFIED and blocks return_orphan_slot
        missing_sec = self.case / "missing-sec"
        (self.home / "data" / "secondmates.md").write_text(
            f"- sec - worker (home: {missing_sec}; scope: all; projects: sample; added 2026-12-01)\n",
            encoding="utf-8",
        )
        rep_invis = custody.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)))
        by_invis = {s.slot_name: s for s in rep_invis.slots}
        self.assertEqual(by_invis["s8"].slot_class, cc.SlotClass.HELD_UNVERIFIED)


class TestReleaseCustodyAndRepointAndOwed(unittest.TestCase):
    def setUp(self) -> None:
        self.case = TMP_ROOT / f"rel_{self._testMethodName}"
        self.case.mkdir(parents=True, exist_ok=True)
        self.home = _make_home(self.case, "home")
        self.proj, _ = _init_project(self.case)
        self.wt = self.case / "wt"
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/rel", str(self.wt), "main")

    def test_release_prepare_refuses_foreign_process_and_launch_agent(self) -> None:
        (self.home / "state" / "rel1.meta").write_text(
            f"window=firstmate:fm-rel1\nendpoint_task_id=rel1\nworktree={self.wt}\nproject={self.proj}\nbranch=fm/rel\nkind=ship\nmode=local-only\nspawn_gen=g1\n",
            encoding="utf-8",
        )
        # LaunchAgent in worktree must refuse nm-launch-agent-unloaded-first
        ports_la = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(
                anchors={("tmux", "firstmate:fm-rel1"): cc.EndpointAnchor("absent", None, None, "absent")},
                launch_agents=(cc.LaunchAgentHit("com.example.nm", str(self.wt / "x.plist"), True, 999, str(self.wt)),),
            ),
            governance=cc.FakeGovernanceAdapter(),
        )
        with self.assertRaises(cc.CustodyRefusal) as ctx_la:
            cc.release_task(cc.ReleaseTaskRequest(home=self.home, task_id="rel1", stage="prepare"), ports_la)
        self.assertEqual(ctx_la.exception.guard_id, "nm-launch-agent-unloaded-first")

        # Unproven foreign process holding worktree refuses teardown-process-reap-custody
        foreign = cc.ProcessEntry(pid=8888, ppid=1, pgid=8888, cwd=str(self.wt), held_path=None, birth_identity="8888:1", comm="vim", cmdline_sha256="a" * 64)
        ports_proc = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(
                anchors={("tmux", "firstmate:fm-rel1"): cc.EndpointAnchor("proven", 5000, "5000:1", "ok")},
                processes=(foreign,),
                parents={8888: 1},
            ),
            governance=cc.FakeGovernanceAdapter(),
        )
        with self.assertRaises(cc.CustodyRefusal) as ctx_pr:
            cc.release_task(cc.ReleaseTaskRequest(home=self.home, task_id="rel1", stage="prepare"), ports_proc)
        self.assertEqual(ctx_pr.exception.guard_id, "teardown-process-reap-custody")

        # Unreadable kernel snapshot fails closed
        ports_unr = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(
                anchors={("tmux", "firstmate:fm-rel1"): cc.EndpointAnchor("absent", None, None, "absent")},
                processes=cc.CustodyUnaskedError("ps exited 126 under sandbox"),
            ),
            governance=cc.FakeGovernanceAdapter(),
        )
        with self.assertRaises(cc.CustodyRefusal) as ctx_u:
            cc.release_task(cc.ReleaseTaskRequest(home=self.home, task_id="rel1", stage="prepare"), ports_unr)
        self.assertEqual(ctx_u.exception.guard_id, "teardown-process-reap-custody")

    def test_repoint_reassociate_rollback_and_owes_slot_return(self) -> None:
        pool = self.case / "pool"
        slot = pool / "1" / "repo"
        slot.parent.mkdir(parents=True, exist_ok=True)
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/t1", str(slot), "main")
        repl = self.case / "repl"
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/t1-next", str(repl), "main")
        lh = cc.format_lease_holder(self.home, "t1")
        _write_state_json(pool, [{"name": "1", "path": slot, "leased": True, "lease_holder": lh, "lease_id": "L1"}])
        meta1 = self.home / "state" / "t1.meta"
        meta1.write_text(
            f"worktree={slot}\nproject={self.proj}\nbranch=fm/t1\nkind=ship\nspawn_gen=g1\n",
            encoding="utf-8",
        )
        # Worker-writable data/<id>/custody-plan.json is ignored by owes_slot_return
        forged = self.home / "data" / "t1" / "custody-plan.json"
        forged.parent.mkdir(parents=True, exist_ok=True)
        forged.write_text(json.dumps({"spawn_gen": "g1", "route": "exclusive", "finalize_started": True}), encoding="utf-8")
        self.assertFalse(cc.owes_slot_return(self.home, self.home / "state", "t1").owed)
        # Interrupted finalize -> owed directly from Firstmate-owned state/<id>.custody-close + treehouse-state.json
        close_marker = self.home / "state" / "t1.custody-close"
        close_marker.write_text(json.dumps({"spawn_gen": "g1", "route": "exclusive", "finalize_started": True}), encoding="utf-8")
        owed = cc.owes_slot_return(self.home, self.home / "state", "t1")
        self.assertTrue(owed.owed)
        self.assertEqual(owed.source, "custody-close")

        # Multi-task reassociate where second task names wrong project rolls back first task untouched
        other_proj, _ = _init_project(self.case, "otherproj")
        meta2 = self.home / "state" / "t2.meta"
        meta2_orig = f"worktree={repl}\nproject={other_proj}\nbranch=fm/t2\nkind=ship\nspawn_gen=g2\n"
        meta2.write_text(meta2_orig, encoding="utf-8")
        meta1_orig = meta1.read_text(encoding="utf-8")
        ports = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(),
            governance=cc.FakeGovernanceAdapter(),
        )
        with self.assertRaises(cc.CustodyRefusal):
            cc.repoint_copy(
                cc.RepointCopyRequest(
                    home=self.home,
                    task_id="t1",
                    mode="reassociate",
                    worktree=repl,
                    also=(("t2", repl),),
                    note="move",
                    project_lock_held=True,
                ),
                ports,
            )
        self.assertEqual(meta1.read_text(encoding="utf-8"), meta1_orig)
        self.assertEqual(meta2.read_text(encoding="utf-8"), meta2_orig)


class _RecordingTreehouse:
    def __init__(self) -> None:
        self.calls: list[tuple[str, str]] = []

    def pool_dir(self, project: Path) -> Path | None:
        return None

    def pool_status_rows(self, project: Path) -> tuple[str, list[dict[str, object]]]:
        return "unavailable", []

    def lease_path(self, slot: Path, **_kw: object) -> dict[str, object]:
        self.calls.append(("lease", str(slot)))
        return {"path": str(slot)}

    def return_slot(self, slot: Path, **_kw: object) -> subprocess.CompletedProcess[str]:
        self.calls.append(("return", str(slot)))
        return subprocess.CompletedProcess(["treehouse"], 0, "", "")


class TestLeaseCustodyIsNeverLostOrGuessed(unittest.TestCase):
    def setUp(self) -> None:
        self.case = TMP_ROOT / f"lease_{self._testMethodName}"
        self.case.mkdir(parents=True, exist_ok=True)
        self.home = _make_home(self.case, "home")
        self.proj, _ = _init_project(self.case)
        self.pool = self.case / "pool"
        self.slot = self.pool / "1" / "repo"
        self.slot.parent.mkdir(parents=True, exist_ok=True)
        _git(self.proj, "worktree", "add", "-q", "--detach", str(self.slot), "main")
        self.th = _RecordingTreehouse()
        self.ports = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(), runtime=cc.FakeRuntimeAdapter(), governance=cc.FakeGovernanceAdapter(), treehouse=self.th
        )

    def test_reassociate_leaves_the_old_slot_and_its_lease_alone(self) -> None:
        _git(self.slot, "checkout", "-q", "-b", "fm/t1")
        repl = self.case / "repl"
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/t1-next", str(repl), "main")
        sf = _write_state_json(
            self.pool, [{"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t1"), "lease_id": "L1"}]
        )
        sf_before = sf.read_bytes()
        meta = self.home / "state" / "t1.meta"
        meta.write_text(f"worktree={self.slot}\nproject={self.proj}\nbranch=fm/t1\nkind=ship\nspawn_gen=g1\n", encoding="utf-8")
        brief = self.home / "data" / "t1" / "brief.md"
        brief.parent.mkdir(parents=True, exist_ok=True)
        brief.write_text("Ship branch: fm/t1\n", encoding="utf-8")
        res = cc.repoint_copy(
            cc.RepointCopyRequest(home=self.home, task_id="t1", mode="reassociate", worktree=repl, note="moved", project_lock_held=True),
            self.ports,
        )
        self.assertEqual(self.th.calls, [])
        self.assertEqual(sf.read_bytes(), sf_before)
        self.assertEqual(res.released_slots, ())
        meta_lines = meta.read_text(encoding="utf-8").splitlines()
        self.assertIn(f"prior_worktree={self.slot}", meta_lines)
        self.assertFalse([ln for ln in meta_lines if ln.startswith("released_worktree=")])
        self.assertIn("preserved exactly as it was", brief.read_text(encoding="utf-8"))

    def test_relaunch_refuses_a_pool_copy_with_no_state_row(self) -> None:
        _write_state_json(self.pool, [])
        (self.home / "state" / "t1.meta").write_text(f"worktree={self.slot}\nproject={self.proj}\nkind=ship\n", encoding="utf-8")
        with self.assertRaises(cc.CustodyRefusal) as ctx:
            cc.acquire_copy(
                cc.AcquireCopyRequest(home=self.home, task_id="t1", project=self.proj, mode="relaunch", worktree=self.slot, project_lock_held=True),
                self.ports,
            )
        self.assertEqual(ctx.exception.guard_id, "slot-owner-claim")
        self.assertEqual(self.th.calls, [])

    def test_alias_rows_count_one_physical_slot(self) -> None:
        _write_state_json(
            self.pool,
            [
                {"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "L1"},
                {"name": "1b", "path": f"{self.slot}/", "leased": False},
            ],
        )
        hb = cc.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)), self.ports).heartbeat
        self.assertEqual((hb.total_slots, hb.leased_slots, hb.available_slots, hb.in_use_slots), (1, 1, 0, 1))

    def test_conflicting_alias_rows_are_never_an_actionable_orphan(self) -> None:
        rows = [{"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "L1"}]
        _write_state_json(self.pool, [*rows, {"name": "1b", "path": f"{self.slot}/", "leased": True, "lease_holder": "/elsewhere:t9", "lease_id": "L2"}])
        rep = cc.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)), self.ports)
        self.assertEqual([s.slot_class for s in rep.slots], [cc.SlotClass.HELD_UNVERIFIED])

    def test_live_lock_holder_with_unreadable_identity_is_not_reclaimed(self) -> None:
        owner = self.home / "state" / "lock-owner"
        owner.mkdir()
        (owner / "pid").write_text(f"{os.getpid()}\n", encoding="utf-8")
        (owner / "pid-identity").write_text("lstart=recorded\n", encoding="utf-8")
        lock = self.home / "state" / ".treehouse-project-x.lock"
        os.symlink(str(owner), str(lock))
        os.utime(owner, (1, 1))
        real_query = cc._query_pid_identity
        cc._query_pid_identity = lambda _pid: None
        try:
            self.assertFalse(cc._try_reclaim_stale_lock(lock))
        finally:
            cc._query_pid_identity = real_query
        self.assertTrue(os.path.islink(lock))

    def test_orphan_return_refuses_unique_ignored_files(self) -> None:
        _write_state_json(
            self.pool, [{"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "L1"}]
        )
        (self.home / "state" / ".lock").write_text(f"{os.getpid()}\n", encoding="utf-8")
        with open(self.proj / ".git" / "info" / "exclude", "a", encoding="utf-8") as fh:
            fh.write("secret.env\n")
        (self.slot / "secret.env").write_text("only copy\n", encoding="utf-8")
        with self.assertRaises(cc.CustodyRefusal) as ctx:
            cc.return_orphan_slot(cc.ReturnOrphanSlotRequest(home=self.home, slot=self.slot, approved_id="1", project_lock_held=True), self.ports)
        self.assertEqual(ctx.exception.rule, "orphan-slot-ignored-files")
        self.assertEqual(self.th.calls, [])

    def test_orphan_return_accepts_disposable_ignored_entries(self) -> None:
        _write_state_json(
            self.pool, [{"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "L1"}]
        )
        (self.home / "state" / ".lock").write_text(f"{os.getpid()}\n", encoding="utf-8")
        with open(self.proj / ".git" / "info" / "exclude", "a", encoding="utf-8") as fh:
            fh.write(".DS_Store\ngraft/\n.tac/\n.turbo/\n")
        (self.slot / ".DS_Store").write_text("finder\n", encoding="utf-8")
        for rel in ("graft/card.md", ".tac/tmp/x", ".turbo/x"):
            (self.slot / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.slot / rel).write_text("generated\n", encoding="utf-8")
        res = cc.return_orphan_slot(cc.ReturnOrphanSlotRequest(home=self.home, slot=self.slot, approved_id="1", project_lock_held=True), self.ports)
        self.assertTrue(res.returned)
        self.assertEqual(self.th.calls, [("return", str(self.slot))])

    def test_orphan_return_refuses_claude_ignored_and_prior_worktree_and_locks_separate_git_dir(self) -> None:
        _write_state_json(
            self.pool, [{"name": "1", "path": self.slot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-gone"), "lease_id": "L1"}]
        )
        (self.home / "state" / ".lock").write_text(f"{os.getpid()}\n", encoding="utf-8")
        # 1. Ignored file under .claude/ is refused by return_orphan_slot
        with open(self.proj / ".git" / "info" / "exclude", "a", encoding="utf-8") as fh:
            fh.write(".claude/\n")
        (self.slot / ".claude").mkdir(parents=True, exist_ok=True)
        (self.slot / ".claude" / "notes.md").write_text("user notes\n", encoding="utf-8")
        with self.assertRaises(cc.CustodyRefusal) as ctx_c:
            cc.return_orphan_slot(cc.ReturnOrphanSlotRequest(home=self.home, slot=self.slot, approved_id="1", project_lock_held=True), self.ports)
        self.assertEqual(ctx_c.exception.rule, "orphan-slot-ignored-files")
        (self.slot / ".claude" / "notes.md").unlink()
        (self.slot / ".claude").rmdir()
        # 2. Recorded prior_worktree is classified HELD (never ORPHAN) and refused by return_orphan_slot
        other_wt = self.case / "active-wt"
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/t-active", str(other_wt), "main")
        (self.home / "state" / "t-active.meta").write_text(
            f"worktree={other_wt}\nprior_worktree={self.slot}\nproject={self.proj}\nkind=ship\n", encoding="utf-8"
        )
        rep = cc.classify_pool(cc.ClassifyPoolRequest(home=self.home, pool_roots=(self.pool,)), self.ports)
        self.assertEqual(rep.slots[0].slot_class, cc.SlotClass.HELD)
        self.assertEqual(rep.slots[0].blocker, "prior-worktree-preserved")
        with self.assertRaises(cc.CustodyRefusal):
            cc.return_orphan_slot(cc.ReturnOrphanSlotRequest(home=self.home, slot=self.slot, approved_id="1", project_lock_held=True), self.ports)
        # 3. Origin-less --separate-git-dir repo refuses when unregistered and resolves allocation's lock when registered
        sep_dir = self.case / "sep-git.git"
        sep_proj = self.case / "sep-proj"
        subprocess.run(["git", "init", "-q", "-b", "main", f"--separate-git-dir={sep_dir}", str(sep_proj)], check=True)
        _git(sep_proj, "config", "user.email", "t@e.com")
        _git(sep_proj, "config", "user.name", "T")
        (sep_proj / "a.txt").write_text("hi\n", encoding="utf-8")
        _git(sep_proj, "add", "a.txt")
        _git(sep_proj, "commit", "-q", "-m", "init")
        sep_slot = self.case / "sep-pool" / "1" / "sep-proj"
        sep_slot.parent.mkdir(parents=True, exist_ok=True)
        _git(sep_proj, "worktree", "add", "-q", "--detach", str(sep_slot), "main")
        with self.assertRaises(cc.CustodyRefusal) as ctx_unres:
            cc._resolve_slot_lock_project(sep_slot, eff_home=self.home, eff_state=self.home / "state")
        self.assertEqual(ctx_unres.exception.rule, "orphan-lock-project-unresolvable")
        (self.home / "projects").mkdir(parents=True, exist_ok=True)
        os.symlink(str(sep_proj), str(self.home / "projects" / "sep-proj"))
        self.assertEqual(
            cc.project_lock_path(self.home, cc._resolve_slot_lock_project(sep_slot, eff_home=self.home, eff_state=self.home / "state")),
            cc.project_lock_path(self.home, sep_proj),
        )

    def test_idle_proof_allows_owned_shell_tree_but_refuses_agent_or_foreign_process(self) -> None:
        shell_root = cc.ProcessEntry(4000, 1, 4000, str(self.slot), None, "4000:1", "zsh", None)
        shell_child = cc.ProcessEntry(4001, 4000, 4000, str(self.slot), None, "4001:1", "bash", None)
        agent_child = cc.ProcessEntry(4002, 4001, 4000, str(self.slot), None, "4002:1", "claude", None)
        req = cc.AcquireCopyRequest(home=self.home, task_id="t1", project=self.proj, mode="relaunch")
        ports_shell = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(processes=(shell_root, shell_child), parents={4000: 1, 4001: 4000}),
            governance=cc.FakeGovernanceAdapter(),
        )
        ok, _, _ = cc._prove_copy_idle_for_acquire(req, self.slot, ports_shell, allowed_pids={4000})
        self.assertTrue(ok)
        ports_agent = cc.CustodyPorts(
            forge=cc.FakeForgeAdapter(),
            runtime=cc.FakeRuntimeAdapter(processes=(shell_root, shell_child, agent_child), parents={4000: 1, 4001: 4000, 4002: 4001}),
            governance=cc.FakeGovernanceAdapter(),
        )
        ok_a, _, _ = cc._prove_copy_idle_for_acquire(req, self.slot, ports_agent, allowed_pids={4000})
        self.assertFalse(ok_a)

    def test_classify_pool_discovers_nested_dot_treehouse_under_TREEHOUSE_ROOT(self) -> None:
        th_root = self.case / "custom-th-root"
        nested_pool = th_root / ".treehouse" / "proj-pool"
        nslot = nested_pool / "1" / "repo"
        nslot.parent.mkdir(parents=True, exist_ok=True)
        _git(self.proj, "worktree", "add", "-q", "--detach", str(nslot), "main")
        _write_state_json(
            nested_pool, [{"name": "1", "path": nslot, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-nested"), "lease_id": "LN1"}]
        )
        prev_th = os.environ.get("TREEHOUSE_ROOT")
        prev_sw = os.environ.get("FM_COPY_SWEEP_TREEHOUSE_ROOT")
        os.environ["TREEHOUSE_ROOT"] = str(th_root)
        os.environ.pop("FM_COPY_SWEEP_TREEHOUSE_ROOT", None)
        try:
            rep = cc.classify_pool(cc.ClassifyPoolRequest(home=self.home), self.ports)
        finally:
            if prev_th is None:
                os.environ.pop("TREEHOUSE_ROOT", None)
            else:
                os.environ["TREEHOUSE_ROOT"] = prev_th
            if prev_sw is not None:
                os.environ["FM_COPY_SWEEP_TREEHOUSE_ROOT"] = prev_sw
        self.assertEqual(len(rep.slots), 1)
        self.assertEqual(rep.slots[0].slot_name, "1")

    def test_vanished_reassociate_binds_phase1_lease_and_never_lies_on_failed_release(self) -> None:
        vanished = self.pool / "9" / "repo"
        repl = self.case / "repl-scout"
        _git(self.proj, "worktree", "add", "-q", "--detach", str(repl), "main")
        lh = cc.format_lease_holder(self.home, "sc1")
        _write_state_json(self.pool, [{"name": "9", "path": vanished, "leased": True, "lease_holder": lh, "lease_id": "L-ORIG"}])
        meta = self.home / "state" / "sc1.meta"
        meta.write_text(f"worktree={vanished}\nproject={self.proj}\nkind=scout\nspawn_gen=g1\n", encoding="utf-8")
        brief = self.home / "data" / "sc1" / "brief.md"
        brief.parent.mkdir(parents=True, exist_ok=True)
        brief.write_text("# Scout\n", encoding="utf-8")

        class _FailingReturnTH(_RecordingTreehouse):
            def return_slot(self, slot: Path, **_kw: object) -> subprocess.CompletedProcess[str]:
                self.calls.append(("return", f"{slot}|{_kw.get('if_lease_holder')}|{_kw.get('if_lease_id')}"))
                return subprocess.CompletedProcess(["treehouse"], 1, "", "boom")

        fth = _FailingReturnTH()
        ports_f = cc.CustodyPorts(forge=cc.FakeForgeAdapter(), runtime=cc.FakeRuntimeAdapter(), governance=cc.FakeGovernanceAdapter(), treehouse=fth)
        with self.assertRaises(cc.CustodyRefusal) as ctx:
            cc.repoint_copy(
                cc.RepointCopyRequest(home=self.home, task_id="sc1", mode="reassociate", worktree=repl, note="moved", project_lock_held=True),
                ports_f,
            )
        self.assertEqual(ctx.exception.rule, "vanished-slot-release-failed")
        self.assertIn(("return", f"{vanished}|{lh}|L-ORIG"), fth.calls)
        meta_lines = meta.read_text(encoding="utf-8").splitlines()
        self.assertIn(f"worktree={repl.resolve()}", meta_lines)
        self.assertIn(f"prior_worktree={vanished}", meta_lines)
        self.assertFalse([ln for ln in meta_lines if ln.startswith("released_worktree=")])

    def test_relocate_acquires_and_verifies_lease_and_refuses_foreign_holder(self) -> None:
        vanished = self.pool / "9" / "repo"
        dest = self.pool / "3" / "repo"
        dest.parent.mkdir(parents=True, exist_ok=True)
        _git(self.proj, "worktree", "add", "-q", "-b", "fm/t-rel", str(dest), "main")
        head_sha = _git(dest, "rev-parse", "HEAD").stdout.strip()
        (self.home / "state" / "t-rel.meta").write_text(
            f"worktree={vanished}\nproject={self.proj}\nkind=ship\nbranch=fm/t-rel\npr_head={head_sha}\nspawn_gen=g1\n",
            encoding="utf-8",
        )
        _write_state_json(
            self.pool,
            [
                {"name": "9", "path": vanished, "leased": True, "lease_holder": cc.format_lease_holder(self.home, "t-rel"), "lease_id": "L9"},
                {"name": "3", "path": dest, "leased": False, "lease_holder": None, "lease_id": None},
            ],
        )

        class _StateUpdatingTH(_RecordingTreehouse):
            def lease_path(self, slot: Path, *, lease_holder: str, project: Path | None = None, slot_name: str | None = None, superseded: bool = False) -> dict[str, str]:
                super().lease_path(slot, lease_holder=lease_holder, project=project, slot_name=slot_name, superseded=superseded)
                sf = slot.parent.parent / "treehouse-state.json"
                data = json.loads(sf.read_text(encoding="utf-8"))
                for row in data["worktrees"]:
                    if os.path.realpath(row["path"]) == os.path.realpath(slot):
                        row["leased"] = True
                        row["lease_holder"] = lease_holder
                        row["lease_id"] = "L-REL"
                sf.write_text(json.dumps(data) + "\n", encoding="utf-8")
                return {"lease_id": "L-REL", "lease_holder": lease_holder}

        rth = _StateUpdatingTH()
        ports_r = cc.CustodyPorts(forge=cc.FakeForgeAdapter(), runtime=cc.FakeRuntimeAdapter(), governance=cc.FakeGovernanceAdapter(), treehouse=rth)
        res = cc.acquire_copy(
            cc.AcquireCopyRequest(home=self.home, task_id="t-rel", project=self.proj, mode="relocate", worktree=dest, branch="fm/t-rel", defer_provision=True, project_lock_held=True),
            ports_r,
        )
        self.assertTrue(res.newly_leased)
        self.assertEqual(res.lease_id, "L-REL")
        self.assertEqual(res.lease_holder, cc.format_lease_holder(self.home, "t-rel"))

        foreign_lh = cc.format_lease_holder(self.home, "other-task")
        _write_state_json(self.pool, [{"name": "3", "path": dest, "leased": True, "lease_holder": foreign_lh, "lease_id": "L-FOR"}])
        with self.assertRaises(cc.CustodyRefusal) as ctx_f:
            cc.acquire_copy(
                cc.AcquireCopyRequest(home=self.home, task_id="t-rel", project=self.proj, mode="relocate", worktree=dest, branch="fm/t-rel", defer_provision=True, project_lock_held=True),
                ports_r,
            )
        self.assertIn(ctx_f.exception.rule, ("foreign-lease", "relocate-slot-leased-other"))
        with self.assertRaises(cc.CustodyRefusal) as ctx_rl:
            cc.acquire_copy(
                cc.AcquireCopyRequest(home=self.home, task_id="t-rel", project=self.proj, mode="relaunch", worktree=dest, branch="fm/t-rel", defer_provision=True, project_lock_held=True),
                ports_r,
            )
        self.assertEqual(ctx_rl.exception.rule, "foreign-lease")
        ok_d, _, _, err_d, _, _, _ = cc._ensure_durable_lease_detailed(
            self.home, "t-rel", dest, cc.format_lease_holder(self.home, "t-rel"), ports_r, project=self.proj
        )
        self.assertFalse(ok_d)
        self.assertIn("already leased", err_d)
        ok_allow, _, _, _, _, _, _ = cc._ensure_durable_lease_detailed(
            self.home, "t-rel", dest, cc.format_lease_holder(self.home, "t-rel"), ports_r, project=self.proj, allow_holders=("other-task",)
        )
        self.assertTrue(ok_allow)

    def test_acquire_preflight_refuses_corrupt_symlink_and_double_read_race_before_get(self) -> None:
        class _GetTrackingTH(_RecordingTreehouse):
            def __init__(self, pdir: Path | None, slot: Path) -> None:
                super().__init__()
                self._pdir, self._slot = pdir, slot
            def pool_dir(self, project: Path) -> Path | None: return self._pdir
            def get_lease(self, project: Path, **_kw: object) -> dict[str, str]:
                self.calls.append(("get", str(project)))
                return {"path": str(self._slot), "lease_holder": str(_kw.get("lease_holder") or ""), "lease_id": "L-G"}

        sf = _write_state_json(self.pool, [{"name": "1", "path": self.slot, "leased": False}, {"name": "2", "path": self.slot, "leased": False}])
        th = _GetTrackingTH(self.pool, self.slot)
        ports_t = cc.CustodyPorts(forge=cc.FakeForgeAdapter(), runtime=cc.FakeRuntimeAdapter(), governance=cc.FakeGovernanceAdapter(), treehouse=th)
        with self.assertRaises(cc.CustodyRefusal) as ctx_dup:
            cc.acquire_copy(cc.AcquireCopyRequest(home=self.home, task_id="t-pre", project=self.proj, mode="fresh", project_lock_held=True), ports_t)
        self.assertEqual((ctx_dup.exception.rule, th.calls), ("corrupt-treehouse-state", []))
        sf.unlink()
        with self.assertRaises(cc.CustodyRefusal) as ctx_mis:
            cc.acquire_copy(cc.AcquireCopyRequest(home=self.home, task_id="t-pre", project=self.proj, mode="fresh", project_lock_held=True), ports_t)
        self.assertEqual((ctx_mis.exception.rule, th.calls), ("missing-pool-state", []))
        sf = _write_state_json(self.pool, [{"name": "1", "path": self.slot, "leased": False}])
        orig_parse, calls = cc.parse_treehouse_state_strict, [0]
        def _race_parse(path: Path, *, require_created_at: bool = False) -> cc.StrictPoolState:
            res = orig_parse(path, require_created_at=require_created_at)
            calls[0] += 1
            if calls[0] == 1:
                sf.write_text('{"worktrees": [{"name": "1", "path": "' + str(self.slot) + '", "created_at": 123}]}', encoding="utf-8")
            return res
        cc.parse_treehouse_state_strict = _race_parse
        try:
            with self.assertRaises(ValueError):
                cc._validate_pool_state_consistent(sf, require_created_at=True)
        finally:
            cc.parse_treehouse_state_strict = orig_parse
        plain = self.case / "plain-wt"
        _git(self.proj, "worktree", "add", "-q", "--detach", str(plain), "main")
        sf.unlink()
        ports_n = cc.CustodyPorts(forge=cc.FakeForgeAdapter(), runtime=cc.FakeRuntimeAdapter(), governance=cc.FakeGovernanceAdapter(), treehouse=_GetTrackingTH(None, plain))
        with self.assertRaises(cc.CustodyRefusal) as ctx_un:
            cc.acquire_copy(cc.AcquireCopyRequest(home=self.home, task_id="t-un", project=self.proj, mode="fresh", project_lock_held=True), ports_n)
        self.assertEqual(ctx_un.exception.rule, "unnamed-pool-dir")


suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
runner = unittest.TextTestRunner(verbosity=2)
res = runner.run(suite)
sys.exit(0 if res.wasSuccessful() else 1)
PY

# Verify bin/fm-slot-provision-lib.sh and bin/fm-teardown-nested-lib.sh source cleanly and resolve fm_task_copy_* compat predicates.
COMPAT_DIR="$TMP_ROOT/compat-libs"
mkdir -p "$COMPAT_DIR/proj"
git -C "$COMPAT_DIR/proj" init -q -b main
git -C "$COMPAT_DIR/proj" config user.email t@e.com
git -C "$COMPAT_DIR/proj" config user.name T
printf 'ok\n' > "$COMPAT_DIR/proj/f.txt"
git -C "$COMPAT_DIR/proj" add f.txt
git -C "$COMPAT_DIR/proj" commit -q -m init
git -C "$COMPAT_DIR/proj" worktree add -q -b fm/compat "$COMPAT_DIR/wt" main
bash -c '
  set -euo pipefail
  . "$1/bin/fm-slot-provision-lib.sh"
  . "$1/bin/fm-teardown-nested-lib.sh"
  fm_slot_check_copy "$2" "$3"
  teardown_slot_registered_copies "$3"
' _ "$ROOT" "$COMPAT_DIR/proj" "$COMPAT_DIR/wt" \
  || fail "fm-slot-provision-lib.sh / fm-teardown-nested-lib.sh compatibility check failed"

pass "fm_copy_custody unit contracts pass via CustodyPorts and scratch git/sqlite fixtures"
