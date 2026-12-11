#!/usr/bin/env python3
"""Unit tests for ci/pr-gate.py (stdlib unittest)."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
PR_GATE_PATH = REPO_ROOT / "ci/pr-gate.py"


def load_pr_gate_module():
    spec = importlib.util.spec_from_file_location("pr_gate", str(PR_GATE_PATH))
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


pr_gate = load_pr_gate_module()


class TestPrGateCore(unittest.TestCase):
    def test_verdict_precedence(self):
        self.assertEqual(pr_gate.worst_class(["PASS", "PASS"]), "PASS")
        self.assertEqual(pr_gate.worst_class(["PASS", "CI_OUTAGE"]), "CI_OUTAGE")
        self.assertEqual(pr_gate.worst_class(["CI_OUTAGE", "POLICY_REFUSAL"]), "POLICY_REFUSAL")
        self.assertEqual(
            pr_gate.worst_class(["CI_OUTAGE", "POLICY_REFUSAL", "PRODUCT_DEFECT"]),
            "PRODUCT_DEFECT",
        )
        self.assertEqual(pr_gate.CLASS_TO_EXIT["PASS"], 0)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["PRODUCT_DEFECT"], 10)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["POLICY_REFUSAL"], 20)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["CI_OUTAGE"], 30)

    def test_lpt_shard_packing_caps(self):
        units = [
            {
                "id": f"changed:tests/t{i}.test.sh",
                "script": f"tests/t{i}.test.sh",
                "cases": [],
                "est_s": 400.0,
                "portable_macos": True,
            }
            for i in range(25)
        ]
        linux = pr_gate.lpt_pack_shards(units, pr_gate.MAX_LINUX_SHARDS, pr_gate.LINUX_TARGET_WORKER_S)
        macos = pr_gate.lpt_pack_shards(units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)
        self.assertLessEqual(len(linux), 6)
        self.assertLessEqual(len(macos), 6)
        # Total PR jobs: plan + contracts-linux + contracts-macos + linux + macos + pr-gate <= 16
        self.assertLessEqual(4 + len(linux) + len(macos), 16)
        # Every unit assigned exactly once
        linux_ids = [u for s in linux for u in s["units"]]
        self.assertEqual(sorted(linux_ids), sorted(u["id"] for u in units))

    def test_macos_calibration_splits_medium_and_heavy_linux_workloads(self):
        self.assertEqual(pr_gate.MACOS_TARGET_WORKER_S, 180.0)
        # 450s Linux workload (~1035s on macOS) splits into 3 macOS shards
        med_units = [
            {
                "id": f"changed:tests/m{i}.test.sh",
                "script": f"tests/m{i}.test.sh",
                "cases": [],
                "est_s": 150.0,
                "portable_macos": True,
            }
            for i in range(3)
        ]
        self.assertEqual(
            len(pr_gate.lpt_pack_shards(med_units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)),
            3,
        )
        # 750s Linux workload (~1725s on macOS) splits into 5 macOS shards
        heavy_units = [
            {
                "id": f"changed:tests/h{i}.test.sh",
                "script": f"tests/h{i}.test.sh",
                "cases": [],
                "est_s": 150.0,
                "portable_macos": True,
            }
            for i in range(5)
        ]
        self.assertEqual(
            len(pr_gate.lpt_pack_shards(heavy_units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)),
            5,
        )

    def test_critical_companion_and_splits_selection(self):
        weights = pr_gate.load_weight_hints(REPO_ROOT)
        # All four CRITICAL_COMPANION_TESTS mappings
        for path in ("bin/fm-guard-readiness.py", "bin/fm-pr-merge.sh"):
            sel = pr_gate.select_changed_tests(REPO_ROOT, [path], weights)
            self.assertIn("tests/fm-pr-merge-checks.test.sh", sel)
            self.assertIn("tests/fm-pr-merge-forges.test.sh", sel)
            self.assertIn("tests/fm-pr-close-items.test.sh", sel)
        sel_rev = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-pr-auto-review.py"], weights)
        self.assertIn("tests/fm-pr-merge-checks.test.sh", sel_rev)
        self.assertIn("tests/fm-pr-merge-forges.test.sh", sel_rev)
        sel_sp = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-spawn.sh"], weights)
        self.assertIn("tests/fm-spawn-claude-api-key-guard.test.sh", sel_sp)
        # Any touched test script or manifest pulls in tests/fm-test-run-splits.test.sh
        sel_t = pr_gate.select_changed_tests(REPO_ROOT, ["tests/fm-enforcement-plane-owned-paths.test.sh"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_t)
        sel_m = pr_gate.select_changed_tests(REPO_ROOT, ["tests/manifests/families/pr-forge.tests"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_m)
        sel_h = pr_gate.select_changed_tests(REPO_ROOT, ["tests/fm-pr-merge-helpers.sh"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_h)
        # Negative scoping: docs-only or unrelated bin/ edits do not widen to splits or companions
        sel_doc = pr_gate.select_changed_tests(REPO_ROOT, ["README.md"], weights)
        self.assertEqual(sel_doc, [])
        sel_other = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-lint.sh"], weights)
        self.assertNotIn("tests/fm-spawn-claude-api-key-guard.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-merge-checks.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-merge-forges.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-close-items.test.sh", sel_other)
        self.assertNotIn("tests/fm-test-run-splits.test.sh", sel_other)

    def test_fail_on_skip_converts_exit_0_to_ci_outage(self):
        with tempfile.TemporaryDirectory() as tmp:
            chk = pr_gate.run_subprocess_check(
                "test:skip",
                "CC1",
                [sys.executable, "-c", 'print("  skip: missing tmux")'],
                Path(tmp),
                "PRODUCT_DEFECT",
                timeout_s=10,
                fail_on_skip=True,
            )
            self.assertEqual(chk["class"], "CI_OUTAGE")
            self.assertEqual(chk["exit_code"], 30)

    def test_scoped_shellcheck_targets_and_caller_cap(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            (root / "tests").mkdir()
            (root / "docs").mkdir()
            (root / "bin/helper-lib.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
            # Create 10 callers of different sizes using quoted and ./-prefixed source directives
            for i in range(10):
                pad = "#" * (i * 20)
                src = '"./bin/helper-lib.sh"' if i % 2 == 0 else "bin/helper-lib.sh"
                (root / f"bin/caller-{i:02d}.sh").write_text(
                    f"#!/usr/bin/env bash\n# shellcheck source={src}\n{pad}\n",
                    encoding="utf-8",
                )
            # Docs-only diff yields empty targets
            self.assertEqual(pr_gate.compute_shellcheck_targets(root, ["docs/guide.md"]), [])
            # Changed helper yields itself + 8 smallest callers
            targets = pr_gate.compute_shellcheck_targets(root, ["bin/helper-lib.sh"])
            self.assertEqual(len(targets), 9)
            self.assertIn("bin/helper-lib.sh", targets)
            self.assertIn("bin/caller-00.sh", targets)
            self.assertNotIn("bin/caller-09.sh", targets)

    def test_case_chunking_for_heavy_monolith(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            funcs = "\n".join(f"test_case_{i}() {{\n  echo ok\n}}" for i in range(8))
            (root / "tests/fm-heavy.test.sh").write_text(
                f"#!/usr/bin/env bash\n{funcs}\nfm_test_run_cases \"$@\"\n",
                encoding="utf-8",
            )
            units = pr_gate.build_changed_units(
                root, ["tests/fm-heavy.test.sh"], {"tests/fm-heavy.test.sh": 180.0}
            )
            self.assertEqual(len(units), 4)
            all_cases = [c for u in units for c in u["cases"]]
            self.assertEqual(sorted(all_cases), sorted(f"test_case_{i}" for i in range(8)))

    def test_live_only_exclusion(self):
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-foo-live.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-foo-live-e2e.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-x-herdr-y.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-no-mistakes-required.test.sh"))
        self.assertFalse(pr_gate.is_live_only_test("tests/fm-project-mode.test.sh"))

    def test_plan_schema_and_flags_on_real_repo(self):
        base_ref = next(
            (
                cand
                for cand in ("origin/main", "main", "HEAD^1")
                if pr_gate.run_git(REPO_ROOT, ["rev-parse", "--verify", f"{cand}^{{commit}}"])[0] == 0
            ),
            None,
        )
        plan = pr_gate.build_plan(REPO_ROOT, base_ref, include_worktree=False)
        self.assertEqual(plan["schema"], "fm-ci-plan.v1")
        for key in ("git", "changed_files", "shellcheck_targets", "flags", "changed_units", "linux_shards", "macos_shards", "required_lanes"):
            self.assertIn(key, plan)
        self.assertIn("plan-policy", plan["required_lanes"])
        self.assertIn("contracts-linux", plan["required_lanes"])
        self.assertIn("contracts-macos", plan["required_lanes"])

    def test_darwin_scoped_shellcheck_serializes_workers_without_skipping_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            for name in ("a.sh", "b.sh", "c.sh"):
                (root / "bin" / name).write_text("#!/usr/bin/env bash\necho ok\n", encoding="utf-8")
            plan = {"shellcheck_targets": ["bin/a.sh", "bin/b.sh", "bin/c.sh"]}
            threading_mod = __import__("threading")
            types_mod = __import__("types")
            orig_sys = pr_gate.platform.system
            orig_res = pr_gate.resolve_pinned_tool
            orig_run = pr_gate.subprocess.run
            orig_pool_cls = pr_gate.concurrent.futures.ThreadPoolExecutor

            # 1. Darwin caps ThreadPoolExecutor max_workers=1 deterministically (schedule-independent),
            #    executes every target sequentially, and propagates PRODUCT_DEFECT.
            darwin_max_workers = []
            darwin_seen = []
            in_flight = 0
            overlap_detected = False
            lock = threading_mod.Lock()

            class RecordingPool(orig_pool_cls):
                def __init__(self, *args, **kwargs):
                    mw = kwargs.get("max_workers", args[0] if args else None)
                    darwin_max_workers.append(mw)
                    super().__init__(*args, **kwargs)

            try:
                pr_gate.platform.system = lambda: "Darwin"
                pr_gate.resolve_pinned_tool = lambda r, tool, ver: ("/fake/shellcheck", ver, None)
                pr_gate.concurrent.futures.ThreadPoolExecutor = RecordingPool

                def fake_darwin_run(cmd, **kwargs):
                    nonlocal in_flight, overlap_detected
                    with lock:
                        in_flight += 1
                        if in_flight > 1:
                            overlap_detected = True
                        darwin_seen.append(cmd[-1])
                        in_flight -= 1
                    return types_mod.SimpleNamespace(
                        returncode=1 if cmd[-1] == "bin/b.sh" else 0,
                        stdout="SC2086 defect\n" if cmd[-1] == "bin/b.sh" else "",
                    )

                pr_gate.subprocess.run = fake_darwin_run
                chk_darwin = pr_gate.check_scoped_shellcheck(root, plan, jobs=3)
            finally:
                pr_gate.platform.system = orig_sys
                pr_gate.resolve_pinned_tool = orig_res
                pr_gate.subprocess.run = orig_run
                pr_gate.concurrent.futures.ThreadPoolExecutor = orig_pool_cls

            self.assertEqual(darwin_max_workers, [1])
            self.assertFalse(overlap_detected)
            self.assertEqual(darwin_seen, ["bin/a.sh", "bin/b.sh", "bin/c.sh"])
            self.assertEqual(chk_darwin["class"], "PRODUCT_DEFECT")

            # 2. Linux preserves parallel execution (max_workers=3, verified via deterministic 3-party Barrier).
            linux_max_workers = []
            barrier = threading_mod.Barrier(3, timeout=5.0)

            class LinuxRecordingPool(orig_pool_cls):
                def __init__(self, *args, **kwargs):
                    mw = kwargs.get("max_workers", args[0] if args else None)
                    linux_max_workers.append(mw)
                    super().__init__(*args, **kwargs)

            try:
                pr_gate.platform.system = lambda: "Linux"
                pr_gate.resolve_pinned_tool = lambda r, tool, ver: ("/fake/shellcheck", ver, None)
                pr_gate.concurrent.futures.ThreadPoolExecutor = LinuxRecordingPool

                def fake_linux_run(cmd, **kwargs):
                    barrier.wait()
                    return types_mod.SimpleNamespace(returncode=0, stdout="")

                pr_gate.subprocess.run = fake_linux_run
                chk_linux = pr_gate.check_scoped_shellcheck(root, plan, jobs=3)
            finally:
                pr_gate.platform.system = orig_sys
                pr_gate.resolve_pinned_tool = orig_res
                pr_gate.subprocess.run = orig_run
                pr_gate.concurrent.futures.ThreadPoolExecutor = orig_pool_cls

            self.assertEqual(linux_max_workers, [3])
            self.assertEqual(chk_linux["class"], "PASS")


class TestPrGateAggregate(unittest.TestCase):
    HEAD = "a" * 40
    STALE = "b" * 40
    TREE = "c" * 40
    DRIFT_TREE = "d" * 40
    BASE = "e" * 40

    def _plan(self, required_lanes=None):
        return {
            "schema": "fm-ci-plan.v1",
            "generated_at": "2026-12-08T00:00:00Z",
            "git": {
                "head_commit": self.HEAD,
                "pr_head_sha": self.HEAD,
                "tested_tree": self.TREE,
                "base_sha": self.BASE,
                "merge_base": self.BASE,
                "is_merge_commit": "true",
            },
            "changed_files": [],
            "shellcheck_targets": [],
            "flags": {
                "touches_bin_or_guards": False,
                "touches_tests": False,
                "touches_docs": False,
                "touches_workflows": False,
                "has_shell_or_py": False,
            },
            "changed_units": [],
            "linux_shards": [],
            "macos_shards": [],
            "required_lanes": (
                ["plan-policy", "contracts-linux", "contracts-macos"]
                if required_lanes is None
                else required_lanes
            ),
        }

    EXPECTED_PRODUCER = {
        "workflow_path": ".github/workflows/pr-gate.yml",
        "run_id": 4242,
        "integration_id": 15368,
    }

    def _write_manifest(self, tmp: Path, name: str = "auth.json", overrides=None) -> Path:
        vdir = tmp / "verdicts"
        lanes_map = {}
        for p in sorted(vdir.glob("verdict-*.json")):
            lane = p.name[len("verdict-") : -len(".json")]
            entry = {
                **self.EXPECTED_PRODUCER,
                "filename": p.name,
                "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
            }
            if overrides and lane in overrides:
                entry.update(overrides[lane])
            lanes_map[lane] = entry
        mpath = tmp / name
        mpath.write_text(json.dumps({"lanes": lanes_map}), encoding="utf-8")
        return mpath

    def _prov_args(self, manifest_path: Path):
        return [
            "--producer-manifest",
            str(manifest_path),
            "--expected-producer-json",
            json.dumps(self.EXPECTED_PRODUCER),
        ]

    def _verdict(self, lane, cls="PASS", head=None, tree=None, merge_eligible=True):
        return {
            "schema": "fm-ci-verdict.v1",
            "generated_at": "2026-12-08T00:00:00Z",
            "os": "Linux",
            "lane": lane,
            "merge_eligible": merge_eligible,
            "class": cls,
            "exit_code": pr_gate.CLASS_TO_EXIT[cls],
            "duration_ms": 10,
            "git": {
                "head_commit": head or self.HEAD,
                "pr_head_sha": head or self.HEAD,
                "tested_tree": tree or self.TREE,
                "base_sha": self.BASE,
                "merge_base": self.BASE,
                "is_merge_commit": "true",
            },
            "counts": {"PASS": 1 if cls == "PASS" else 0, "PRODUCT_DEFECT": 1 if cls == "PRODUCT_DEFECT" else 0, "POLICY_REFUSAL": 0, "CI_OUTAGE": 0},
            "checks": [
                {
                    "id": f"chk:{lane}",
                    "contract": "CC1",
                    "class": cls,
                    "exit_code": pr_gate.CLASS_TO_EXIT[cls],
                    "duration_ms": 10,
                    "command": "cmd",
                    "message": "ok" if cls == "PASS" else "failed",
                    "remediation": "",
                    "output_tail": "",
                }
            ],
        }

    def _run_agg(self, tmp: Path, extra_args=None):
        out_path = tmp / "agg-out.json"
        argv = [
            "aggregate",
            "--plan",
            str(tmp / "plan.json"),
            "--verdicts-dir",
            str(tmp / "verdicts"),
            "--expected-head",
            self.HEAD,
            "--expected-tree",
            self.TREE,
            "--expected-base",
            self.BASE,
            "--out",
            str(out_path),
        ]
        if extra_args:
            argv.extend(extra_args)
        rc = pr_gate.main(argv)
        return rc, json.loads(out_path.read_text(encoding="utf-8"))

    def test_aggregate_matrix_and_f4_constant_receipt_provenance(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )

            auth_path = self._write_manifest(tmp, "auth.json")
            unauth_path = self._write_manifest(
                tmp,
                "unauth.json",
                overrides={"contracts-linux": {"integration_id": 99999}},
            )

            before_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }

            rc_ok, v_ok = self._run_agg(tmp, self._prov_args(auth_path))
            self.assertEqual(rc_ok, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])

            # (d) identical receipt JSON bytes with unauthorized producer manifest -> refused (20)
            rc_bad, v_bad = self._run_agg(tmp, self._prov_args(unauth_path))
            after_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }
            self.assertEqual(before_hashes, after_hashes)
            self.assertEqual(rc_bad, 20)
            self.assertEqual(v_bad["class"], "POLICY_REFUSAL")
            self.assertFalse(v_bad["merge_eligible"])

            # Tampered SHA-256 binding in manifest -> refused (20)
            bad_sha_path = self._write_manifest(
                tmp,
                "bad-sha.json",
                overrides={"contracts-linux": {"sha256": "0" * 64}},
            )
            rc_sha, v_sha = self._run_agg(tmp, self._prov_args(bad_sha_path))
            self.assertEqual(rc_sha, 20)
            self.assertEqual(v_sha["class"], "POLICY_REFUSAL")
            self.assertFalse(v_sha["merge_eligible"])

            # Missing artifact binding (no sha256 or filename/artifact_path) -> refused (20)
            no_bind_path = tmp / "no-bind.json"
            no_bind_path.write_text(
                json.dumps(
                    {
                        "lanes": {
                            lane: dict(self.EXPECTED_PRODUCER)
                            for lane in ("plan-policy", "contracts-linux", "contracts-macos")
                        }
                    }
                ),
                encoding="utf-8",
            )
            rc_nb, v_nb = self._run_agg(tmp, self._prov_args(no_bind_path))
            self.assertEqual(rc_nb, 20)
            self.assertEqual(v_nb["class"], "POLICY_REFUSAL")
            self.assertFalse(v_nb["merge_eligible"])

    def test_aggregate_requires_both_provenance_flags(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            auth_path = self._write_manifest(tmp, "auth.json")

            # (a) neither provenance flag supplied -> refused (20)
            rc_none, v_none = self._run_agg(tmp)
            self.assertEqual(rc_none, 20)
            self.assertEqual(v_none["class"], "POLICY_REFUSAL")
            self.assertFalse(v_none["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_none["checks"]],
            )

            # (b) only --producer-manifest supplied -> refused (20)
            rc_m, v_m = self._run_agg(tmp, ["--producer-manifest", str(auth_path)])
            self.assertEqual(rc_m, 20)
            self.assertEqual(v_m["class"], "POLICY_REFUSAL")
            self.assertFalse(v_m["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_m["checks"]],
            )

            # (c) only --expected-producer-json supplied -> refused (20)
            rc_e, v_e = self._run_agg(
                tmp, ["--expected-producer-json", json.dumps(self.EXPECTED_PRODUCER)]
            )
            self.assertEqual(rc_e, 20)
            self.assertEqual(v_e["class"], "POLICY_REFUSAL")
            self.assertFalse(v_e["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_e["checks"]],
            )

    def test_aggregate_rejects_empty_required_lanes_and_enforces_mandatory_lanes(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            # Schema-valid plan.json with required_lanes: [] and empty verdicts dir
            (tmp / "plan.json").write_text(
                json.dumps(self._plan(required_lanes=[])), encoding="utf-8"
            )
            empty_manifest = self._write_manifest(tmp, "empty-auth.json")
            rc, v = self._run_agg(tmp, self._prov_args(empty_manifest))
            self.assertEqual(rc, 20)
            self.assertEqual(v["class"], "POLICY_REFUSAL")
            self.assertFalse(v["merge_eligible"])
            ids = [c["id"] for c in v["checks"]]
            for mlane in ("plan-policy", "contracts-linux", "contracts-macos"):
                self.assertIn(f"gate:plan-missing-mandatory-{mlane}", ids)
                self.assertIn(f"gate:missing-{mlane}", ids)

            # Even with all 3 mandatory verdicts green + authorized, omitting one in plan fails closed
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            (tmp / "plan.json").write_text(
                json.dumps(self._plan(required_lanes=["plan-policy", "contracts-linux"])),
                encoding="utf-8",
            )
            full_manifest = self._write_manifest(tmp, "full-auth.json")
            rc2, v2 = self._run_agg(tmp, self._prov_args(full_manifest))
            self.assertEqual(rc2, 20)
            self.assertEqual(v2["class"], "POLICY_REFUSAL")
            self.assertFalse(v2["merge_eligible"])
            self.assertIn(
                "gate:plan-missing-mandatory-contracts-macos",
                [c["id"] for c in v2["checks"]],
            )

    def test_aggregate_ineligible_and_mixed_defect_plus_outage(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            (vdir / "verdict-plan-policy.json").write_text(
                json.dumps(self._verdict("plan-policy")), encoding="utf-8"
            )
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", merge_eligible=False)), encoding="utf-8"
            )
            (vdir / "verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos")), encoding="utf-8"
            )
            m1 = self._write_manifest(tmp, "m1.json")
            rc, v = self._run_agg(tmp, self._prov_args(m1))
            self.assertEqual(rc, 20)
            self.assertEqual(v["class"], "POLICY_REFUSAL")

            # Now test mixed PRODUCT_DEFECT + missing contracts-macos -> 10
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            (vdir / "verdict-contracts-macos.json").unlink()
            m2 = self._write_manifest(tmp, "m2.json")
            rc_mix, v_mix = self._run_agg(tmp, self._prov_args(m2))
            self.assertEqual(rc_mix, 10)
            self.assertEqual(v_mix["class"], "PRODUCT_DEFECT")
            ids = [c["id"] for c in v_mix["checks"]]
            self.assertIn("gate:missing-contracts-macos", ids)
            self.assertIn("contracts-linux/chk:contracts-linux", ids)

    def test_aggregate_needs_json_dedup_and_mandatory_skip(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            m1 = self._write_manifest(tmp, "m1.json")
            # Mandatory job skipped -> CI_OUTAGE (30)
            needs = json.dumps({"contracts-macos": {"result": "skipped"}})
            rc, v = self._run_agg(tmp, [*self._prov_args(m1), "--needs-json", needs])
            self.assertEqual(rc, 30)
            self.assertTrue(any(c["id"] == "gate:job-contracts-macos" for c in v["checks"]))

            # Explicit PRODUCT_DEFECT verdict deduplicates failed job CI_OUTAGE
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            m2 = self._write_manifest(tmp, "m2.json")
            needs_fail = json.dumps({"contracts-linux": {"result": "failure"}})
            rc2, v2 = self._run_agg(tmp, [*self._prov_args(m2), "--needs-json", needs_fail])
            self.assertEqual(rc2, 10)
            self.assertFalse(any(c["id"] == "gate:job-contracts-linux" for c in v2["checks"]))

    def test_build_provenance_manifest_attempt_and_run_id_end_to_end(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")

            run_id = 4242
            run_json = tmp / "run.json"
            run_json.write_text(
                json.dumps(
                    {
                        "id": run_id,
                        "run_attempt": 2,
                        "path": ".github/workflows/pr-gate.yml",
                        "repository": {"full_name": "MrGTV-love/firstmate"},
                    }
                ),
                encoding="utf-8",
            )
            expected_producer = {
                "repository": "MrGTV-love/firstmate",
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": run_id,
                "run_attempt": 2,
            }

            def _setup_vdir(layout: dict) -> Path:
                vdir = tmp / "verdicts"
                if vdir.exists():
                    shutil.rmtree(vdir)
                vdir.mkdir()
                for rel_file, lane in layout.items():
                    target = vdir / rel_file
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text(json.dumps(self._verdict(lane)), encoding="utf-8")
                return vdir

            def _build_and_agg(tag: str, layout: dict, artifacts: list):
                vdir = _setup_vdir(layout)
                art_json = tmp / f"artifacts-{tag}.json"
                art_json.write_text(
                    json.dumps([{"total_count": len(artifacts), "artifacts": artifacts}]),
                    encoding="utf-8",
                )
                manifest_path = tmp / f"manifest-{tag}.json"
                rc_m = pr_gate.main(
                    [
                        "build-provenance-manifest",
                        "--artifacts-dir",
                        str(vdir),
                        "--run-json",
                        str(run_json),
                        "--artifacts-json",
                        str(art_json),
                        "--expected-run-id",
                        str(run_id),
                        "--out",
                        str(manifest_path),
                    ]
                )
                self.assertEqual(rc_m, 0)
                rc_a, v_a = self._run_agg(
                    tmp,
                    [
                        "--producer-manifest",
                        str(manifest_path),
                        "--expected-producer-json",
                        json.dumps(expected_producer),
                    ],
                )
                return rc_a, v_a, json.loads(manifest_path.read_text(encoding="utf-8"))

            layout_a2 = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-linux-a2/verdict-contracts-linux.json": "contracts-linux",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
            }

            # (a) Authorized current-attempt isolated directories (-a2 for attempt 2) -> PASS (0)
            rc_ok, v_ok, m_ok = _build_and_agg(
                "ok",
                layout_a2,
                [
                    {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertEqual(rc_ok, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])
            self.assertEqual(m_ok["lanes"]["contracts-linux"]["run_attempt"], 2)
            self.assertEqual(
                m_ok["lanes"]["contracts-linux"]["artifact_path"],
                "fm-gate-verdict-contracts-linux-a2/verdict-contracts-linux.json",
            )

            # (b) Earlier-attempt artifact directory (-a1 when current attempt is 2) -> refused (20, POLICY_REFUSAL)
            layout_old = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json": "contracts-linux",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
            }
            rc_old, v_old, m_old = _build_and_agg(
                "earlier-attempt",
                layout_old,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertEqual(m_old["lanes"]["contracts-linux"]["run_attempt"], 1)
            self.assertEqual(rc_old, 20)
            self.assertEqual(v_old["class"], "POLICY_REFUSAL")
            self.assertFalse(v_old["merge_eligible"])
            self.assertIn(
                "gate:producer-unauthorized-contracts-linux",
                [c["id"] for c in v_old["checks"]],
            )

            # (c) Mismatched workflow_run.id on artifact -> refused (20, POLICY_REFUSAL)
            rc_run, v_run, m_run = _build_and_agg(
                "wrong-run-id",
                layout_a2,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": 999999}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertNotIn("contracts-linux", m_run["lanes"])
            self.assertEqual(rc_run, 20)
            self.assertEqual(v_run["class"], "POLICY_REFUSAL")
            self.assertFalse(v_run["merge_eligible"])
            self.assertIn(
                "gate:producer-missing-contracts-linux",
                [c["id"] for c in v_run["checks"]],
            )

            # (d) Mismatched artifact directory (verdict-contracts-linux.json placed inside
            # another lane's artifact directory) -> omitted from manifest and refused (20)
            layout_mismatch = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-linux.json": "contracts-linux",
            }
            rc_mis, v_mis, m_mis = _build_and_agg(
                "mismatched-dir",
                layout_mismatch,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertNotIn("contracts-linux", m_mis["lanes"])
            self.assertEqual(rc_mis, 20)
            self.assertEqual(v_mis["class"], "POLICY_REFUSAL")
            self.assertFalse(v_mis["merge_eligible"])
            self.assertIn(
                "gate:producer-missing-contracts-linux",
                [c["id"] for c in v_mis["checks"]],
            )

    def test_platform_and_live_routing(self):
        # 1. Native Pi adapter test stays in the plan even on GITHUB_ACTIONS=true,
        # and availability is evaluated on the executing worker host (matching bash
        # `${PI_CODEX_NATIVE_PACKAGE:-$HOME/.pi/agent/packages/pi-codex-native}` for
        # unset, empty, nonempty absent, and nonempty present overrides).
        old_gha = os.environ.get("GITHUB_ACTIONS")
        old_pkg = os.environ.get("PI_CODEX_NATIVE_PACKAGE")
        old_home = os.environ.get("HOME")
        try:
            os.environ["GITHUB_ACTIONS"] = "true"
            os.environ["PI_CODEX_NATIVE_PACKAGE"] = "/nonexistent/pi-codex-native"
            self.assertFalse(pr_gate.is_live_only_test("tests/fm-pi-codex-native.test.sh"))
            selected_native = pr_gate.select_changed_tests(
                REPO_ROOT, ["tests/fm-pi-codex-native.test.sh"], {}
            )
            self.assertIn("tests/fm-pi-codex-native.test.sh", selected_native)

            with tempfile.TemporaryDirectory() as td:
                fake_repo = Path(td)
                (fake_repo / "tests").mkdir()
                fake_test = fake_repo / "tests/fm-pi-codex-native.test.sh"
                fake_test.write_text("#!/usr/bin/env bash\necho 'defect' >&2\nexit 1\n", encoding="utf-8")
                fake_test.chmod(0o755)
                unit = {"id": "changed:tests/fm-pi-codex-native.test.sh", "script": "tests/fm-pi-codex-native.test.sh", "cases": [], "est_s": 5.0}

                # (a) Nonempty absent override -> clean PASS
                res_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_absent[0]["class"], "PASS")

                # (b) Nonempty present override -> actually runs and catches defect
                pkg_dir = fake_repo / "adapter"
                pkg_dir.mkdir()
                (pkg_dir / "index.ts").write_text("export {};\n", encoding="utf-8")
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = str(pkg_dir)
                res_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_present[0]["class"], "PRODUCT_DEFECT")

                # (c) Empty string "" and unset fall back to $HOME/.pi/agent/packages/pi-codex-native
                fake_home = fake_repo / "home"
                default_pkg = fake_home / ".pi/agent/packages/pi-codex-native"
                default_pkg.mkdir(parents=True)
                (default_pkg / "index.ts").write_text("export {};\n", encoding="utf-8")
                os.environ["HOME"] = str(fake_home)

                os.environ["PI_CODEX_NATIVE_PACKAGE"] = ""
                res_empty_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_empty_present[0]["class"], "PRODUCT_DEFECT")

                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
                res_unset_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_unset_present[0]["class"], "PRODUCT_DEFECT")

                # Remove default index.ts -> unset and empty both skip cleanly on GHA
                (default_pkg / "index.ts").unlink()
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = ""
                res_empty_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_empty_absent[0]["class"], "PASS")
                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
                res_unset_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_unset_absent[0]["class"], "PASS")

                # (d) Relative PI_CODEX_NATIVE_PACKAGE resolves against repo (cwd of test)
                # and is exported as an absolute path so child fixture cwds still find index.ts
                rel_adapter = fake_repo / "vendor/pi-codex-native"
                rel_adapter.mkdir(parents=True)
                (rel_adapter / "index.ts").write_text("export {};\n", encoding="utf-8")
                marker = fake_repo / "resolved-pkg.txt"
                fake_test.write_text(
                    "#!/usr/bin/env bash\n"
                    "set -eu\n"
                    "cd /tmp\n"
                    '[ -f "$PI_CODEX_NATIVE_PACKAGE/index.ts" ] || exit 1\n'
                    f'printf "%s" "$PI_CODEX_NATIVE_PACKAGE" > "{marker}"\n',
                    encoding="utf-8",
                )
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = "vendor/pi-codex-native"
                res_rel_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_rel_present[0]["class"], "PASS")
                self.assertEqual(marker.read_text(encoding="utf-8"), str(rel_adapter.resolve()))

                (rel_adapter / "index.ts").unlink()
                res_rel_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_rel_absent[0]["class"], "PASS")
                self.assertIn("skipped on GitHub Actions runner", res_rel_absent[0]["message"])
        finally:
            if old_gha is None:
                os.environ.pop("GITHUB_ACTIONS", None)
            else:
                os.environ["GITHUB_ACTIONS"] = old_gha
            if old_pkg is None:
                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
            else:
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = old_pkg
            if old_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = old_home

        # 2. Separate canary assertions for workflow and orchestrator edits
        self.assertIn(
            "tests/fm-ci-rerun.test.sh",
            pr_gate.select_changed_tests(REPO_ROOT, [".github/workflows/pr-gate.yml"], {}),
        )
        self.assertIn(
            "tests/fm-ci-rerun.test.sh",
            pr_gate.select_changed_tests(REPO_ROOT, ["ci/pr-gate.py"], {}),
        )

        # 3. Host-target filtering across Linux, macOS, and Windows
        units = pr_gate.build_changed_units(
            REPO_ROOT,
            [
                "tests/fm-write-confinement.test.sh",
                "tests/fm-pi-windows-shell-invocation.test.sh",
                "tests/fm-project-mode.test.sh",
            ],
            {},
        )
        linux_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Linux")]
        macos_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Darwin")]
        win_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Windows")]
        self.assertEqual(linux_scripts, ["tests/fm-project-mode.test.sh"])
        self.assertEqual(
            macos_scripts,
            ["tests/fm-write-confinement.test.sh", "tests/fm-project-mode.test.sh"],
        )
        self.assertEqual(
            win_scripts,
            ["tests/fm-pi-windows-shell-invocation.test.sh", "tests/fm-project-mode.test.sh"],
        )

    def test_partial_rerun_per_job_attempt_provenance(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            raw = tmp / "raw"
            staged = tmp / "staged"
            raw.mkdir()

            run_id = 7777
            run_json = tmp / "run.json"
            run_json.write_text(
                json.dumps(
                    {
                        "id": run_id,
                        "run_attempt": 2,
                        "run_started_at": "2026-12-10T01:57:11Z",
                        "path": ".github/workflows/pr-gate.yml",
                        "repository": {"full_name": "MrGTV-love/firstmate"},
                    }
                ),
                encoding="utf-8",
            )

            # Attempt 1 succeeded for plan-policy & contracts-linux; contracts-macos
            # failed on attempt 1 (verdict-final-a1 also present) and re-ran on attempt 2.
            (raw / "fm-gate-plan-policy-a1").mkdir()
            (raw / "fm-gate-plan-policy-a1/plan.json").write_text(
                json.dumps(self._plan()), encoding="utf-8"
            )
            (raw / "fm-gate-plan-policy-a1/verdict-plan-policy.json").write_text(
                json.dumps(self._verdict("plan-policy")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-linux-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-macos-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a1/verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos", cls="CI_OUTAGE")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-macos-a2").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-final-a1").mkdir()
            (raw / "fm-gate-verdict-final-a1/verdict-final.json").write_text(
                json.dumps(self._verdict("pr-gate", cls="CI_OUTAGE")), encoding="utf-8"
            )

            art_json = tmp / "artifacts.json"
            art_json.write_text(
                json.dumps(
                    [
                        {
                            "artifacts": [
                                {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-macos-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-final-a1", "expired": False, "workflow_run": {"id": run_id}},
                            ]
                        }
                    ]
                ),
                encoding="utf-8",
            )
            jobs_json = tmp / "jobs.json"
            # Realistic GitHub Actions /jobs?filter=all payload on attempt 2:
            # plan-policy & contracts-linux share their attempt-1 started_at across
            # attempts 1 and 2 (exact execution attempt = 1); contracts-macos has a
            # newer started_at on attempt 2 (exact execution attempt = 2).
            jobs_json.write_text(
                json.dumps(
                    [
                        {
                            "jobs": [
                                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"},
                                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:51:49Z"},
                                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-10T01:52:05Z"},
                                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"},
                                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:51:49Z"},
                                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:57:45Z"},
                            ]
                        }
                    ]
                ),
                encoding="utf-8",
            )

            manifest_path = tmp / "manifest.json"
            expected_path = tmp / "expected.json"
            rc_m = pr_gate.main(
                [
                    "build-provenance-manifest",
                    "--artifacts-dir",
                    str(raw),
                    "--run-json",
                    str(run_json),
                    "--artifacts-json",
                    str(art_json),
                    "--jobs-json",
                    str(jobs_json),
                    "--expected-run-id",
                    str(run_id),
                    "--stage-dir",
                    str(staged),
                    "--expected-producer-out",
                    str(expected_path),
                    "--out",
                    str(manifest_path),
                ]
            )
            self.assertEqual(rc_m, 0)
            out_verdict = tmp / "verdict-final.json"
            rc_a = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(staged / "plan.json"),
                    "--verdicts-dir",
                    str(staged),
                    "--expected-head",
                    "a" * 40,
                    "--expected-tree",
                    "c" * 40,
                    "--expected-base",
                    "e" * 40,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    expected_path.read_text(encoding="utf-8"),
                    "--out",
                    str(out_verdict),
                ]
            )
            v_ok = json.loads(out_verdict.read_text(encoding="utf-8"))
            self.assertEqual(rc_a, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])

            # Now remove -a2 for contracts-macos while its job ran on attempt 2 -> MUST FAIL CLOSED (20)
            shutil.rmtree(raw / "fm-gate-verdict-contracts-macos-a2")
            rc_m2 = pr_gate.main(
                [
                    "build-provenance-manifest",
                    "--artifacts-dir",
                    str(raw),
                    "--run-json",
                    str(run_json),
                    "--artifacts-json",
                    str(art_json),
                    "--jobs-json",
                    str(jobs_json),
                    "--expected-run-id",
                    str(run_id),
                    "--stage-dir",
                    str(staged),
                    "--expected-producer-out",
                    str(expected_path),
                    "--out",
                    str(manifest_path),
                ]
            )
            self.assertEqual(rc_m2, 0)
            rc_stale = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(staged / "plan.json"),
                    "--verdicts-dir",
                    str(staged),
                    "--expected-head",
                    "a" * 40,
                    "--expected-tree",
                    "c" * 40,
                    "--expected-base",
                    "e" * 40,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    expected_path.read_text(encoding="utf-8"),
                    "--out",
                    str(out_verdict),
                ]
            )
            v_stale = json.loads(out_verdict.read_text(encoding="utf-8"))
            self.assertEqual(rc_stale, 20)
            self.assertEqual(v_stale["class"], "POLICY_REFUSAL")
            self.assertFalse(v_stale["merge_eligible"])
            self.assertIn(
                "gate:producer-unauthorized-contracts-macos",
                [c["id"] for c in v_stale["checks"]],
            )

            # Strict non-bool int validation on run_id in derive_lane_run_attempts
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": 7777.0, "run_attempt": 1}]},
                    expected_run_id=7777,
                    max_attempt=2,
                ),
                {},
            )
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": True, "run_attempt": 1}]},
                    expected_run_id=1,
                    max_attempt=2,
                ),
                {},
            )
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"}]},
                    expected_run_id=7777,
                    max_attempt=2,
                ),
                {"plan-policy": 1},
            )

            # Three-attempt falsifier (F1): contracts-linux passed on attempt 1,
            # re-ran on attempt 2, and was carried over into attempt 3.
            # Exact derived attempt MUST be 2 (single int, NOT [1, 2]), so an
            # attempt-1 artifact is refused when attempt-2 artifact is absent.
            three_attempt_jobs = {
                "jobs": [
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:01Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-10T01:00:02Z"},
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:05:00Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 2, "conclusion": "failure", "started_at": "2026-12-10T01:05:01Z"},
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:05:00Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:10:00Z"},
                ]
            }
            derived_3 = pr_gate.derive_lane_run_attempts(three_attempt_jobs, expected_run_id=7777, max_attempt=3)
            self.assertEqual(
                derived_3,
                {"plan-policy": 1, "contracts-linux": 2, "contracts-macos": 3},
            )

    def test_aggregate_preserves_lane_ci_outage_exit_30(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fm-pg-outage-") as td:
            tmp = Path(td)
            plan_path = tmp / "plan.json"
            vdir = tmp / "verdicts"
            vdir.mkdir()
            head = "a" * 40
            tree = "c" * 40
            lanes = ["plan-policy", "contracts-linux", "contracts-macos"]
            plan_path.write_text(
                json.dumps(
                    {
                        "schema": "fm-ci-plan.v1",
                        "git": {"pr_head_sha": head, "tested_tree": tree, "base_sha": "0" * 40},
                        "required_lanes": lanes,
                        "changed_shards": {"linux": [], "macos": []},
                    }
                ),
                encoding="utf-8",
            )
            for lane in lanes:
                is_outage = lane == "contracts-linux"
                cls = "CI_OUTAGE" if is_outage else "PASS"
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(
                        {
                            "schema": "fm-ci-verdict.v1",
                            "lane": lane,
                            "git": {"pr_head_sha": head, "tested_tree": tree, "base_sha": "0" * 40},
                            "class": cls,
                            "exit_code": 30 if is_outage else 0,
                            "merge_eligible": not is_outage,
                            "duration_ms": 10,
                            "checks": [
                                {
                                    "id": f"chk:{lane}",
                                    "contract": "CC1",
                                    "class": cls,
                                    "duration_ms": 10,
                                    "message": "outage" if is_outage else "ok",
                                }
                            ],
                        }
                    ),
                    encoding="utf-8",
                )
            expected_producer = {
                "repository": "MrGTV-love/firstmate",
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": 999001,
                "run_attempt": 1,
                "head_sha": head,
                "integration_id": 15368,
            }
            lanes_map = {}
            for lane in lanes:
                p = vdir / f"verdict-{lane}.json"
                lanes_map[lane] = {
                    **expected_producer,
                    "filename": p.name,
                    "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
                }
            manifest_path = tmp / "manifest.json"
            manifest_path.write_text(json.dumps({"lanes": lanes_map}), encoding="utf-8")
            out_v = tmp / "verdict-final.json"
            rc = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(plan_path),
                    "--verdicts-dir",
                    str(vdir),
                    "--expected-head",
                    head,
                    "--expected-tree",
                    tree,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    json.dumps(expected_producer),
                    "--out",
                    str(out_v),
                    "--summary-out",
                    str(tmp / "summary.md"),
                ]
            )
            data = json.loads(out_v.read_text(encoding="utf-8"))
            self.assertEqual(rc, 30)
            self.assertEqual(data["class"], "CI_OUTAGE")
            self.assertFalse(data["merge_eligible"])

    def test_plan_policy_wiring_and_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q", "-b", "main"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "t"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "t@example.invalid"], check=True)
            (root / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")
            (root / ".agents/skills").mkdir(parents=True)
            (root / ".claude").mkdir()
            (root / ".claude/skills").symlink_to("../.agents/skills")
            (root / "bin").mkdir()
            (root / "tests").mkdir()
            for rel in (
                "bin/fm-lint-workflows.sh",
                "bin/fm-fast-guards.sh",
                *pr_gate.REQUIRED_FAST_GUARD_DEPS,
            ):
                p = root / rel
                p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            (root / "ci/tests").mkdir(parents=True)
            (root / "ci/tests/test_pr_gate.py").write_text(
                "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)

            plan = {
                "git": {"merge_base": "HEAD"},
                "changed_files": [],
                "flags": {"touches_tests": False, "touches_bin_or_guards": False},
            }
            orig_resolve = pr_gate.resolve_pinned_tool
            pr_gate.resolve_pinned_tool = lambda r, t, v: ("/bin/true", v, None)
            try:
                # 1. Both fast-guards and test_pr_gate.py pass unconditionally without redundant subset IDs.
                checks = pr_gate.run_plan_policy_checks(root, plan)
                by_id = {c["id"]: c for c in checks}
                self.assertEqual(by_id["policy:fast-guards"]["class"], "PASS")
                self.assertEqual(by_id["policy:pr-gate-self-tests"]["class"], "PASS")
                for removed in ("policy:doc-audience", "policy:test-size-guard", "policy:guard-refcheck", "policy:guard-lint-touched"):
                    self.assertNotIn(removed, by_id)

                # 1b. Missing or non-executable required guard dependency fails closed with POLICY_REFUSAL.
                for dep in ("bin/fm-pr-guards.sh", "bin/fm-doc-audience-check.sh", "bin/fm-fast-guards.sh"):
                    dp = root / dep
                    dp.chmod(0o644)
                    nonexec = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                    self.assertEqual(nonexec["policy:fast-guards"]["class"], "POLICY_REFUSAL", dep)
                    dp.chmod(0o755)
                    if dep != "bin/fm-fast-guards.sh":
                        dp.unlink()
                        missing_dep = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                        self.assertEqual(missing_dep["policy:fast-guards"]["class"], "POLICY_REFUSAL", dep)
                        dp.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                        dp.chmod(0o755)

                # 2. Seeded fast-guards exit 1 -> POLICY_REFUSAL; unittest failure -> PRODUCT_DEFECT.
                (root / "bin/fm-fast-guards.sh").write_text("#!/usr/bin/env bash\nexit 1\n", encoding="utf-8")
                (root / "ci/tests/test_pr_gate.py").write_text(
                    "import unittest\nclass T(unittest.TestCase):\n    def test_bad(self):\n        self.fail('boom')\n",
                    encoding="utf-8",
                )
                bad = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                self.assertEqual(bad["policy:fast-guards"]["class"], "POLICY_REFUSAL")
                self.assertEqual(bad["policy:pr-gate-self-tests"]["class"], "PRODUCT_DEFECT")

                # 3. Deleted fast-guards or test_pr_gate.py -> CI_OUTAGE (never skipped).
                (root / "bin/fm-fast-guards.sh").unlink()
                (root / "ci/tests/test_pr_gate.py").unlink()
                absent = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                self.assertEqual(absent["policy:fast-guards"]["class"], "CI_OUTAGE")
                self.assertEqual(absent["policy:pr-gate-self-tests"]["class"], "CI_OUTAGE")
            finally:
                pr_gate.resolve_pinned_tool = orig_resolve


if __name__ == "__main__":
    unittest.main()
