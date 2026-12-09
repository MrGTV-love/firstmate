#!/usr/bin/env python3
"""Unit tests for ci/pr-gate.py (stdlib unittest)."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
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
        self.assertLessEqual(len(linux), 8)
        self.assertLessEqual(len(macos), 4)
        # Total PR jobs: plan + contracts-linux + contracts-macos + linux + macos + pr-gate <= 16
        self.assertLessEqual(4 + len(linux) + len(macos), 16)
        # Every unit assigned exactly once
        linux_ids = [u for s in linux for u in s["units"]]
        self.assertEqual(sorted(linux_ids), sorted(u["id"] for u in units))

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
        plan = pr_gate.build_plan(REPO_ROOT, "main", include_worktree=False)
        self.assertEqual(plan["schema"], "fm-ci-plan.v1")
        for key in ("git", "changed_files", "shellcheck_targets", "flags", "changed_units", "linux_shards", "macos_shards", "required_lanes"):
            self.assertIn(key, plan)
        self.assertIn("plan-policy", plan["required_lanes"])
        self.assertIn("contracts-linux", plan["required_lanes"])
        self.assertIn("contracts-macos", plan["required_lanes"])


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
            "required_lanes": required_lanes or ["plan-policy", "contracts-linux", "contracts-macos"],
        }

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

            expected_prod = {
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": 4242,
                "integration_id": 15368,
            }
            auth_manifest = {
                "lanes": {
                    "plan-policy": expected_prod,
                    "contracts-linux": expected_prod,
                    "contracts-macos": expected_prod,
                }
            }
            unauth_manifest = {
                "lanes": {
                    "plan-policy": expected_prod,
                    "contracts-linux": {**expected_prod, "integration_id": 99999},
                    "contracts-macos": expected_prod,
                }
            }
            (tmp / "auth.json").write_text(json.dumps(auth_manifest), encoding="utf-8")
            (tmp / "unauth.json").write_text(json.dumps(unauth_manifest), encoding="utf-8")

            before_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }

            rc_ok, v_ok = self._run_agg(
                tmp,
                [
                    "--producer-manifest",
                    str(tmp / "auth.json"),
                    "--expected-producer-json",
                    json.dumps(expected_prod),
                ],
            )
            self.assertEqual(rc_ok, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])

            rc_bad, v_bad = self._run_agg(
                tmp,
                [
                    "--producer-manifest",
                    str(tmp / "unauth.json"),
                    "--expected-producer-json",
                    json.dumps(expected_prod),
                ],
            )
            after_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }
            self.assertEqual(before_hashes, after_hashes)
            self.assertEqual(rc_bad, 20)
            self.assertEqual(v_bad["class"], "POLICY_REFUSAL")
            self.assertFalse(v_bad["merge_eligible"])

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
            rc, v = self._run_agg(tmp)
            self.assertEqual(rc, 20)
            self.assertEqual(v["class"], "POLICY_REFUSAL")

            # Now test mixed PRODUCT_DEFECT + missing contracts-macos -> 10
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            (vdir / "verdict-contracts-macos.json").unlink()
            rc_mix, v_mix = self._run_agg(tmp)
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
            # Mandatory job skipped -> CI_OUTAGE (30)
            needs = json.dumps({"contracts-macos": {"result": "skipped"}})
            rc, v = self._run_agg(tmp, ["--needs-json", needs])
            self.assertEqual(rc, 30)
            self.assertTrue(any(c["id"] == "gate:job-contracts-macos" for c in v["checks"]))

            # Explicit PRODUCT_DEFECT verdict deduplicates failed job CI_OUTAGE
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            needs_fail = json.dumps({"contracts-linux": {"result": "failure"}})
            rc2, v2 = self._run_agg(tmp, ["--needs-json", needs_fail])
            self.assertEqual(rc2, 10)
            self.assertFalse(any(c["id"] == "gate:job-contracts-linux" for c in v2["checks"]))


if __name__ == "__main__":
    unittest.main()
