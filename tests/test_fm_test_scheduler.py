#!/usr/bin/env python3
"""Unit and contract tests for bin/fm_test_scheduler.py and tests/manifest.json."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bin"))

import fm_test_scheduler as sched  # noqa: E402
from fm_test_scheduler import (  # noqa: E402
    PlanRequest,
    SchedulerError,
    build_plan,
    main as scheduler_main,
    partition_lint,
    validate_coverage,
)


def _write_exec(path: Path, content: str = "#!/usr/bin/env bash\nexit 0\n") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def _base_synthetic_manifest(tests_map: dict[str, dict[str, object]]) -> dict[str, object]:
    return {
        "schema_version": 1,
        "lanes": {
            "portable_parallel": {
                "shards": 2,
                "jobs": 3,
                "effective_jobs": 3,
                "max_makespan_ms": 1_200_000,
            },
            "portable_serial": {
                "shards": 2,
                "default_weight_ms": 45_000,
                "max_weight_ms": 1_200_000,
                "max_unhinted_percent": 15,
            },
            "portable_family_parallel": {
                "shards": 1,
                "jobs": 3,
                "default_weight_ms": 15_000,
            },
            "real_herdr": {
                "shards": 1,
                "default_weight_ms": 30_000,
            },
            "lint": {
                "default_weight_ms": 1_000,
            },
        },
        "families": {
            "pure-contract-unit": {
                "concurrent_safe": True,
                "jobs_max": 4,
                "phase": 10,
                "expected_gate_skip": "none",
                "default_lane": "portable_family_parallel",
            },
            "serial-stateful": {
                "concurrent_safe": False,
                "jobs_max": 1,
                "phase": 100,
                "expected_gate_skip": "none",
                "default_lane": "portable_serial",
            },
            "moved-treehouse": {
                "concurrent_safe": False,
                "jobs_max": 1,
                "phase": 100,
                "expected_gate_skip": "optional-binary",
                "default_lane": "portable_serial",
            },
            "real-herdr-gated": {
                "concurrent_safe": False,
                "jobs_max": 1,
                "phase": 100,
                "expected_gate_skip": "herdr",
                "default_lane": "real_herdr",
            },
        },
        "moved_treehouse_cases": ["send", "stale-sweep", "teardown"],
        "moved_treehouse_scripts": {
            "fm-alpha.test.sh": "fm-alpha-real-treehouse.test.sh",
        },
        "tests": tests_map,
        "lint_weights": {"bin/fm-lint.sh": 500},
        "path_rules": [
            {"glob": "README.md", "action": "ignore", "targets": []},
            {"glob": "docs/guide.md", "action": "tests", "targets": ["fm-alpha.test.sh"]},
            {"glob": ".github/workflows/**", "action": "families", "targets": ["pure-contract-unit"]},
        ],
    }


class TestLiveRepositoryManifest(unittest.TestCase):
    def test_live_validate_coverage_passes(self) -> None:
        report = validate_coverage(repo_root=ROOT)
        self.assertTrue(report.ok)
        self.assertGreaterEqual(report.total_tests, 450)
        self.assertEqual(report.parallel_unhinted, 0)
        self.assertLessEqual(report.parallel_makespan_ms, report.parallel_budget_ms)
        self.assertLessEqual(report.serial_max_ms, report.serial_budget_ms)

    def test_live_lanes_partition_corpus_disjointly(self) -> None:
        manifest = json.loads((ROOT / "tests" / "manifest.json").read_text(encoding="utf-8"))
        fp_shards = manifest["lanes"]["portable_family_parallel"]["shards"]
        serial_shards = manifest["lanes"]["portable_serial"]["shards"]
        herdr_shards = manifest["lanes"]["real_herdr"]["shards"]

        lane_names = (
            ["portable-parallel-1", "portable-parallel-2"]
            + [f"portable-family-parallel-{k}of{fp_shards}" for k in range(1, fp_shards + 1)]
            + [f"portable-serial-{k}of{serial_shards}" for k in range(1, serial_shards + 1)]
            + [f"real-herdr-gated-{k}of{herdr_shards}" for k in range(1, herdr_shards + 1)]
        )

        seen: set[str] = set()
        for lane in lane_names:
            plan = build_plan(PlanRequest(lane=lane, query_mode="list"), repo_root=ROOT)
            self.assertEqual(plan.status, "ok")
            items = list(plan.listing_lines)
            self.assertTrue(items, f"lane {lane} must not be empty")
            overlap = seen.intersection(items)
            self.assertFalse(overlap, f"lane {lane} overlaps earlier shards: {overlap}")
            seen.update(items)
            if lane.startswith("portable-family-parallel-"):
                fams = {
                    manifest["tests"][p]["family"]
                    for p in items
                }
                self.assertEqual(len(fams), 1, f"{lane} mixed families: {fams}")

        disk = {f"tests/{p.name}" for p in (ROOT / "tests").glob("*.test.sh")}
        self.assertEqual(seen, disk)

    def test_live_lint_partitions_cover_all_roots_and_balance(self) -> None:
        roots = sorted(
            [f"bin/{p.name}" for p in (ROOT / "bin").glob("*.sh")]
            + [f"tests/{p.name}" for p in (ROOT / "tests").glob("*.test.sh")]
        )
        union: list[str] = []
        loads: tuple[int, ...] = ()
        for k in (1, 2, 3):
            part = partition_lint(roots, shard=(k, 3), repo_root=ROOT)
            self.assertTrue(part.paths)
            union.extend(part.paths)
            loads = part.shard_loads_ms
        self.assertEqual(sorted(union), roots)
        self.assertEqual(len(loads), 3)
        spread = max(loads) - min(loads)
        self.assertLess(spread, max(loads) * 0.05)

    def test_live_historical_changed_paths_select_expected_suites(self) -> None:
        cases = [
            ("bin/fm-spawn.sh", "tests/fm-spawn-real-treehouse.test.sh"),
            ("bin/fm-pr-merge.sh", "tests/fm-pr-merge.test.sh"),
            ("docs/guards/retired.json", "tests/fm-retired-jev-posttool-advisory.test.sh"),
            (".github/workflows/ci.yml", "tests/fm-ci-workflow.test.sh"),
            (".pi/extensions/fm-primary-pi-watch.ts", "tests/fm-pi-watch-extension.test.sh"),
            (".pi/extensions/lib/fm-operational-input.ts", "tests/fm-omp-harness-watch.test.sh"),
            ("bin/fm-omp-live-model.ts", "tests/fm-omp-primary-live-e2e.test.sh"),
        ]
        for changed_path, expected_script in cases:
            plan = build_plan(
                PlanRequest(changed=True, changed_paths=(changed_path,), query_mode="list"),
                repo_root=ROOT,
            )
            self.assertIn(expected_script, plan.listing_lines, f"{changed_path} must select {expected_script}")

        ignored = build_plan(
            PlanRequest(changed=True, changed_paths=("README.md",), query_mode="list"),
            repo_root=ROOT,
        )
        self.assertEqual(ignored.listing_lines, ())


class TestSyntheticCoverageValidation(unittest.TestCase):
    def _create_valid_repo(self, root: Path) -> dict[str, object]:
        tests_map: dict[str, dict[str, object]] = {
            "tests/fm-p1.test.sh": {
                "family": "pure-contract-unit",
                "weight_ms": 100_000,
                "parallel_weight_ms": 120_000,
                "lint_weight_ms": 2_000,
                "proven_isolated": True,
                "portable_parallel_sublane": 1,
                "extra_triggers": [],
            },
            "tests/fm-p2.test.sh": {
                "family": "pure-contract-unit",
                "weight_ms": 100_000,
                "parallel_weight_ms": 120_000,
                "lint_weight_ms": 2_000,
                "proven_isolated": True,
                "portable_parallel_sublane": 2,
                "extra_triggers": [],
            },
            "tests/fm-alpha.test.sh": {
                "family": "pure-contract-unit",
                "weight_ms": 50_000,
                "lint_weight_ms": 1_000,
                "proven_isolated": False,
                "portable_parallel_sublane": None,
                "extra_triggers": [],
            },
            "tests/fm-s1.test.sh": {
                "family": "serial-stateful",
                "weight_ms": 200_000,
                "lint_weight_ms": 1_000,
                "proven_isolated": False,
                "portable_parallel_sublane": None,
                "extra_triggers": [],
            },
            "tests/fm-s2.test.sh": {
                "family": "serial-stateful",
                "weight_ms": 250_000,
                "lint_weight_ms": 1_000,
                "proven_isolated": False,
                "portable_parallel_sublane": None,
                "extra_triggers": [],
            },
            "tests/fm-retired-demo.test.sh": {
                "family": "serial-stateful",
                "weight_ms": 10_000,
                "lint_weight_ms": 500,
                "proven_isolated": False,
                "portable_parallel_sublane": None,
                "extra_triggers": [],
            },
            "tests/fm-herdr.test.sh": {
                "family": "real-herdr-gated",
                "weight_ms": 60_000,
                "lint_weight_ms": 1_000,
                "proven_isolated": False,
                "portable_parallel_sublane": None,
                "extra_triggers": [],
            },
        }
        for rel in tests_map:
            _write_exec(root / rel)
        retired = root / "docs" / "guards" / "retired.json"
        retired.parent.mkdir(parents=True, exist_ok=True)
        retired.write_text(
            json.dumps({"retired": [{"id": "demo", "why": "obsolete", "retirement_test": "tests/fm-retired-demo.test.sh"}]}),
            encoding="utf-8",
        )
        manifest = _base_synthetic_manifest(tests_map)
        manifest["moved_treehouse_scripts"] = {}
        (root / "tests" / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
        return manifest

    def test_bijection_and_invariant_checks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            manifest = self._create_valid_repo(root)
            self.assertTrue(validate_coverage(repo_root=root).ok)

            # Extra disk script not in manifest fails
            _write_exec(root / "tests" / "fm-extra.test.sh")
            rep_extra = validate_coverage(repo_root=root)
            self.assertFalse(rep_extra.ok)
            self.assertRegex("\n".join(rep_extra.errors), "missing from manifest")
            (root / "tests" / "fm-extra.test.sh").unlink()

            # Sublane without proven_isolated fails
            manifest["tests"]["tests/fm-p1.test.sh"]["proven_isolated"] = False  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_sub = validate_coverage(repo_root=root)
            self.assertFalse(rep_sub.ok)
            self.assertRegex("\n".join(rep_sub.errors), "proven_isolated|partition")
            manifest["tests"]["tests/fm-p1.test.sh"]["proven_isolated"] = True  # type: ignore[index]

            # Reserved moved-treehouse family fails on another script
            manifest["tests"]["tests/fm-s1.test.sh"]["family"] = "moved-treehouse"  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_mt = validate_coverage(repo_root=root)
            self.assertFalse(rep_mt.ok)
            self.assertRegex("\n".join(rep_mt.errors), "moved-treehouse")
            manifest["tests"]["tests/fm-s1.test.sh"]["family"] = "serial-stateful"  # type: ignore[index]

            # Unhinted portable-parallel member must fail coverage
            manifest["tests"]["tests/fm-p1.test.sh"]["weight_ms"] = None  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_unhinted_p = validate_coverage(repo_root=root)
            self.assertFalse(rep_unhinted_p.ok)
            self.assertRegex("\n".join(rep_unhinted_p.errors), "have no portable-parallel hint")
            manifest["tests"]["tests/fm-p1.test.sh"]["weight_ms"] = 100_000  # type: ignore[index]

            # >5% imbalance between portable-parallel lanes must fail even under budget
            manifest["tests"]["tests/fm-p1.test.sh"]["weight_ms"] = 200_000  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_imbal = validate_coverage(repo_root=root)
            self.assertFalse(rep_imbal.ok)
            self.assertRegex("\n".join(rep_imbal.errors), "more than 5%")
            manifest["tests"]["tests/fm-p1.test.sh"]["weight_ms"] = 100_000  # type: ignore[index]

            # Non-Boolean proven_isolated ("false") and concurrent_safe ("false") fail closed everywhere
            manifest["tests"]["tests/fm-s1.test.sh"]["proven_isolated"] = "false"  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(SchedulerError, "proven_isolated must be a boolean"):
                validate_coverage(repo_root=root)
            with self.assertRaisesRegex(SchedulerError, "proven_isolated must be a boolean"):
                build_plan(PlanRequest(explicit_paths=("tests/fm-s1.test.sh",), requested_jobs=2), repo_root=root)
            with self.assertRaisesRegex(SchedulerError, "proven_isolated must be a boolean"):
                build_plan(PlanRequest(query_mode="list-proven-isolated"), repo_root=root)
            manifest["tests"]["tests/fm-s1.test.sh"]["proven_isolated"] = False  # type: ignore[index]

            manifest["families"]["serial-stateful"]["concurrent_safe"] = "false"  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(SchedulerError, "concurrent_safe must be a boolean"):
                validate_coverage(repo_root=root)
            with self.assertRaisesRegex(SchedulerError, "concurrent_safe must be a boolean"):
                build_plan(PlanRequest(query_mode="list-concurrent-safe-families"), repo_root=root)
            with self.assertRaisesRegex(SchedulerError, "concurrent_safe must be a boolean"):
                build_plan(PlanRequest(explicit_paths=("tests/fm-s1.test.sh",), requested_jobs=2), repo_root=root)
            manifest["families"]["serial-stateful"]["concurrent_safe"] = False  # type: ignore[index]

            for bad_jm in (None, "2", True, 0):
                manifest["families"]["serial-stateful"]["jobs_max"] = bad_jm  # type: ignore[index]
                (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
                with self.assertRaisesRegex(SchedulerError, "jobs_max must be a positive integer"):
                    validate_coverage(repo_root=root)
            manifest["families"]["serial-stateful"]["jobs_max"] = 1  # type: ignore[index]

            manifest["families"]["serial-stateful"]["phase"] = None  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(SchedulerError, "phase must be an integer"):
                validate_coverage(repo_root=root)

    def test_serial_budget_lone_indivisible_vs_packed_and_unhinted_limit(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            manifest = self._create_valid_repo(root)
            # Lone indivisible script > 1,200,000 ms is allowed when total slack >= 1,200,000 ms (3 shards = 3,600,000)
            manifest["lanes"]["portable_serial"]["shards"] = 3  # type: ignore[index]
            manifest["tests"]["tests/fm-s1.test.sh"]["weight_ms"] = 1_300_000  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep = validate_coverage(repo_root=root)
            self.assertTrue(rep.ok)
            self.assertEqual(rep.serial_indivisible_ms, 1_300_000)

            # Multi-script shard packed > 1,200,000 ms fails
            manifest["lanes"]["portable_serial"]["shards"] = 4  # type: ignore[index]
            manifest["tests"]["tests/fm-s1.test.sh"]["weight_ms"] = 700_000  # type: ignore[index]
            manifest["tests"]["tests/fm-s2.test.sh"]["weight_ms"] = 700_000  # type: ignore[index]
            for idx in (3, 4, 5):
                rel = f"tests/fm-s{idx}.test.sh"
                _write_exec(root / rel)
                manifest["tests"][rel] = {  # type: ignore[index]
                    "family": "serial-stateful",
                    "weight_ms": 700_000,
                    "lint_weight_ms": 500,
                    "proven_isolated": False,
                    "portable_parallel_sublane": None,
                    "extra_triggers": [],
                }
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_pack = validate_coverage(repo_root=root)
            self.assertFalse(rep_pack.ok)
            self.assertRegex("\n".join(rep_pack.errors), "packs .* above the 1200000ms target")

            # >15% unhinted serial scripts fails
            manifest["lanes"]["portable_serial"]["shards"] = 6  # type: ignore[index]
            manifest["tests"]["tests/fm-s3.test.sh"]["weight_ms"] = None  # type: ignore[index]
            manifest["tests"]["tests/fm-s4.test.sh"]["weight_ms"] = None  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            rep_unh = validate_coverage(repo_root=root)
            self.assertFalse(rep_unh.ok)
            self.assertRegex("\n".join(rep_unh.errors), "no measured duration hint")

    def test_retired_guard_missing_test_fails(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._create_valid_repo(root)
            (root / "docs" / "guards" / "retired.json").write_text(
                json.dumps([{"id": "ghost", "why": "gone", "retirement_test": "tests/fm-missing.test.sh"}]),
                encoding="utf-8",
            )
            rep_ret = validate_coverage(repo_root=root)
            self.assertFalse(rep_ret.ok)
            self.assertRegex("\n".join(rep_ret.errors), "retired guard test")


class TestDependencyScannerAndChangedDiff(unittest.TestCase):
    def test_multi_language_reverse_dependencies_and_manifest_key_diff(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write_exec(root / "tests" / "lib.sh", '# base lib\nBASE="$ROOT/bin/fm-base-only.sh"\n')
            _write_exec(root / "bin" / "fm-base-only.sh")
            _write_exec(
                root / "tests" / "fm-alpha-helpers.sh",
                '. "$ROOT/bin/fm-alpha-lib.sh"\n',
            )
            _write_exec(root / "bin" / "fm-alpha-lib.sh")
            _write_exec(
                root / "tests" / "fm-alpha.test.sh",
                '#!/usr/bin/env bash\n. "$ROOT/tests/lib.sh"\n. "$ROOT/tests/fm-alpha-helpers.sh"\n',
            )
            _write_exec(
                root / "tests" / "fm-beta.test.sh",
                '#!/usr/bin/env bash\n. "$ROOT/tests/lib.sh"\npython3 "$ROOT/bin/fm_gamma_cli.py"\n',
            )
            (root / "bin" / "fm_gamma_lib.py").write_text("VALUE = 1\n", encoding="utf-8")
            (root / "bin" / "fm_gamma_cli.py").write_text("import fm_gamma_lib\nprint(fm_gamma_lib.VALUE)\n", encoding="utf-8")

            (root / ".pi" / "extensions" / "lib").mkdir(parents=True, exist_ok=True)
            (root / ".omp" / "extensions").mkdir(parents=True, exist_ok=True)
            (root / ".pi" / "extensions" / "lib" / "util.ts").write_text("export const X = 1;\n", encoding="utf-8")
            (root / ".pi" / "extensions" / "watch.ts").write_text('import { X } from "./lib/util.js";\n', encoding="utf-8")
            (root / ".omp" / "extensions" / "omp-entry.ts").write_text(
                'export { X } from "../../.pi/extensions/watch.js";\n', encoding="utf-8"
            )
            _write_exec(
                root / "tests" / "fm-pi-ext.test.sh",
                '#!/usr/bin/env bash\n# .omp/extensions/omp-entry.ts\n',
            )
            # 4-hop bin chain exceeding depth 2
            _write_exec(root / "bin" / "fm-hop0.sh", '#!/usr/bin/env bash\n')
            _write_exec(root / "bin" / "fm-hop1.sh", '#!/usr/bin/env bash\n. "$ROOT/bin/fm-hop0.sh"\n')
            _write_exec(root / "bin" / "fm-hop2.sh", '#!/usr/bin/env bash\n. "$ROOT/bin/fm-hop1.sh"\n')
            _write_exec(root / "bin" / "fm-hop3.sh", '#!/usr/bin/env bash\n. "$ROOT/bin/fm-hop2.sh"\n')
            _write_exec(root / "tests" / "fm-hop.test.sh", '#!/usr/bin/env bash\n"$ROOT/bin/fm-hop3.sh"\n')

            (root / "tests" / "fixtures" / "demo").mkdir(parents=True, exist_ok=True)
            (root / "tests" / "fixtures" / "demo" / "sample.txt").write_text("ok\n", encoding="utf-8")
            _write_exec(
                root / "tests" / "fm-fixture-user.test.sh",
                '#!/usr/bin/env bash\n# tests/fixtures/demo\n',
            )
            _write_exec(root / "tests" / "fm-lint.test.sh")
            (root / "src").mkdir(exist_ok=True)
            (root / "src" / "orphan.ts").write_text("export {};\n", encoding="utf-8")

            tests_map = {
                f"tests/{name}": {
                    "family": "pure-contract-unit" if name == "fm-alpha.test.sh" else "serial-stateful",
                    "weight_ms": 10_000,
                    "lint_weight_ms": 500,
                    "proven_isolated": False,
                    "portable_parallel_sublane": None,
                    "extra_triggers": [],
                }
                for name in (
                    "fm-alpha.test.sh",
                    "fm-beta.test.sh",
                    "fm-pi-ext.test.sh",
                    "fm-hop.test.sh",
                    "fm-fixture-user.test.sh",
                    "fm-lint.test.sh",
                )
            }
            manifest = _base_synthetic_manifest(tests_map)
            manifest["moved_treehouse_scripts"] = {"fm-beta.test.sh": "fm-alpha.test.sh"}
            manifest["path_rules"] = [
                {"glob": ".pi/extensions/lib/util.ts", "action": "families", "targets": ["pure-contract-unit"]},
            ]
            manifest_path = root / "tests" / "manifest.json"
            manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")

            # Shell helper transitive edge without base-lib blowup
            p_shell = build_plan(
                PlanRequest(changed=True, changed_paths=("bin/fm-alpha-lib.sh",), query_mode="list"),
                repo_root=root,
            )
            self.assertEqual(p_shell.listing_lines, ("tests/fm-alpha.test.sh",))

            # Python AST import chain: bin/fm_gamma_lib.py -> bin/fm_gamma_cli.py -> tests/fm-beta.test.sh
            p_py = build_plan(
                PlanRequest(changed=True, changed_paths=("bin/fm_gamma_lib.py",), query_mode="list"),
                repo_root=root,
            )
            self.assertIn("tests/fm-beta.test.sh", p_py.listing_lines)

            # Multi-hop TS/JS import chain across .pi -> .omp even when a path_rule matches the library
            p_ts = build_plan(
                PlanRequest(changed=True, changed_paths=(".pi/extensions/lib/util.ts",), query_mode="list"),
                repo_root=root,
            )
            self.assertIn("tests/fm-pi-ext.test.sh", p_ts.listing_lines)

            # Deep (>2 hop) bin consumer chain traverses to completion
            p_hop = build_plan(
                PlanRequest(changed=True, changed_paths=("bin/fm-hop0.sh",), query_mode="list"),
                repo_root=root,
            )
            self.assertEqual(p_hop.listing_lines, ("tests/fm-hop.test.sh",))

            #Fixture directory reference
            p_fix = build_plan(
                PlanRequest(changed=True, changed_paths=("tests/fixtures/demo/sample.txt",), query_mode="list"),
                repo_root=root,
            )
            self.assertIn("tests/fm-fixture-user.test.sh", p_fix.listing_lines)

            # Unmapped source path fails closed
            with self.assertRaisesRegex(SchedulerError, "no changed-test mapping"):
                build_plan(
                    PlanRequest(changed=True, changed_paths=("src/orphan.ts",), query_mode="list"),
                    repo_root=root,
                )

            # Key-level diff of tests/manifest.json on --changed
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@x", "commit", "-qm", "init"],
                check=True,
            )
            manifest["tests"]["tests/fm-beta.test.sh"]["weight_ms"] = 25_000  # type: ignore[index]
            manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
            p_diff = build_plan(
                PlanRequest(changed=True, changed_base="HEAD", query_mode="list"),
                repo_root=root,
            )
            self.assertEqual(p_diff.listing_lines, ("tests/fm-beta.test.sh",))

            # Editing lint_weights selects only fm-lint.test.sh
            manifest["tests"]["tests/fm-beta.test.sh"]["weight_ms"] = 10_000  # type: ignore[index]
            manifest["lint_weights"] = {"bin/fm-lint.sh": 999}
            manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
            p_lint_diff = build_plan(
                PlanRequest(changed=True, changed_base="HEAD", query_mode="list"),
                repo_root=root,
            )
            self.assertEqual(p_lint_diff.listing_lines, ("tests/fm-lint.test.sh",))


def _plain_entry(family: str = "serial-stateful", **over: object) -> dict[str, object]:
    entry: dict[str, object] = {
        "family": family,
        "weight_ms": 10_000,
        "lint_weight_ms": 500,
        "proven_isolated": False,
        "portable_parallel_sublane": None,
        "extra_triggers": [],
    }
    entry.update(over)
    return entry


def _git(root: Path, *words: str) -> None:
    subprocess.run(
        ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@x", *words],
        check=True,
        capture_output=True,
    )


class TestChangedSelectionAndProofCandidates(unittest.TestCase):
    def test_hidden_path_keeps_its_leading_dot(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write_exec(root / "tests" / "fm-alpha.test.sh")
            (root / ".pi" / "extensions").mkdir(parents=True)
            (root / ".pi" / "extensions" / "new.ts").write_text("export {};\n", encoding="utf-8")
            manifest = _base_synthetic_manifest({"tests/fm-alpha.test.sh": _plain_entry()})
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            with self.assertRaisesRegex(SchedulerError, "no changed-test mapping"):
                build_plan(
                    PlanRequest(changed=True, changed_paths=(".pi/extensions/new.ts",), query_mode="list"),
                    repo_root=root,
                )

            manifest["tests"]["tests/fm-alpha.test.sh"]["extra_triggers"] = [".pi/extensions/**"]  # type: ignore[index]
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            for spelled in (".pi/extensions/new.ts", "./.pi/extensions/new.ts"):
                plan = build_plan(
                    PlanRequest(changed=True, changed_paths=(spelled,), query_mode="list"),
                    repo_root=root,
                )
                self.assertEqual(plan.listing_lines, ("tests/fm-alpha.test.sh",))

    def test_manifest_diff_uses_the_merge_base_of_the_changed_paths(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for name in ("fm-alpha.test.sh", "fm-beta.test.sh"):
                _write_exec(root / "tests" / name)
            manifest = _base_synthetic_manifest(
                {"tests/fm-alpha.test.sh": _plain_entry(), "tests/fm-beta.test.sh": _plain_entry()}
            )
            manifest_path = root / "tests" / "manifest.json"

            def commit_weight(weight: int, message: str) -> None:
                manifest["tests"]["tests/fm-beta.test.sh"]["weight_ms"] = weight  # type: ignore[index]
                manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
                _git(root, "add", ".")
                _git(root, "commit", "-qm", message)

            _git(root, "init", "-q", "-b", "main")
            commit_weight(10_000, "init")
            _git(root, "checkout", "-q", "-b", "topic")
            commit_weight(25_000, "topic change")
            _git(root, "checkout", "-q", "main")
            commit_weight(25_000, "same change on main")
            _git(root, "checkout", "-q", "topic")

            plan = build_plan(
                PlanRequest(changed=True, changed_base="main", query_mode="list"),
                repo_root=root,
            )
            self.assertEqual(plan.listing_lines, ("tests/fm-beta.test.sh",))

    def test_missing_proven_isolated_candidate_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _write_exec(root / "tests" / "fm-p1.test.sh")
            iso = {"family": "pure-contract-unit", "proven_isolated": True}
            manifest = _base_synthetic_manifest(
                {
                    "tests/fm-p1.test.sh": _plain_entry(portable_parallel_sublane=1, **iso),
                    "tests/fm-p2.test.sh": _plain_entry(portable_parallel_sublane=2, **iso),
                }
            )
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            for request in (
                PlanRequest(query_mode="list-proven-isolated"),
                PlanRequest(proven_isolated_only=True, query_mode="list-scheduled"),
            ):
                with self.assertRaisesRegex(SchedulerError, "missing on disk: tests/fm-p2.test.sh"):
                    build_plan(request, repo_root=root)

            _write_exec(root / "tests" / "fm-p2.test.sh")
            listed = build_plan(PlanRequest(query_mode="list-proven-isolated"), repo_root=root)
            self.assertEqual(listed.listing_lines, ("tests/fm-p1.test.sh", "tests/fm-p2.test.sh"))


class TestConcurrencyAdmissionAndReporting(unittest.TestCase):
    def test_concurrency_statuses_and_inherited_serial_tail(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for s in ("fm-alpha.test.sh", "fm-alpha-real-treehouse.test.sh", "fm-serial.test.sh"):
                _write_exec(root / "tests" / s)
            tests_map = {
                "tests/fm-alpha.test.sh": {
                    "family": "pure-contract-unit",
                    "weight_ms": 10_000,
                    "lint_weight_ms": 500,
                    "proven_isolated": False,
                    "portable_parallel_sublane": None,
                    "extra_triggers": [],
                },
                "tests/fm-alpha-real-treehouse.test.sh": {
                    "family": "serial-stateful",
                    "weight_ms": 10_000,
                    "lint_weight_ms": 500,
                    "proven_isolated": False,
                    "portable_parallel_sublane": None,
                    "extra_triggers": [],
                },
                "tests/fm-serial.test.sh": {
                    "family": "serial-stateful",
                    "weight_ms": 10_000,
                    "lint_weight_ms": 500,
                    "proven_isolated": False,
                    "portable_parallel_sublane": None,
                    "extra_triggers": [],
                },
            }
            manifest = _base_synthetic_manifest(tests_map)
            (root / "tests" / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            p_ser = build_plan(PlanRequest(lane="portable-serial", requested_jobs=2), repo_root=root)
            self.assertEqual(p_ser.status, "unproven_serial_jobs")

            p_scr = build_plan(
                PlanRequest(explicit_paths=("tests/fm-serial.test.sh",), requested_jobs=2),
                repo_root=root,
            )
            self.assertEqual(p_scr.status, "unproven_script_jobs")

            p_cap = build_plan(
                PlanRequest(families=("pure-contract-unit",), requested_jobs=6),
                repo_root=root,
            )
            self.assertEqual(p_cap.status, "exceeds_family_jobs_max")
            self.assertEqual(p_cap.refusal_detail, "pure-contract-unit:4")

            # Family run with --jobs 2 schedules concurrent-safe member in Phase 1 and inherited moved script in Phase 100
            p_ok = build_plan(
                PlanRequest(families=("pure-contract-unit",), requested_jobs=2),
                repo_root=root,
            )
            self.assertEqual(p_ok.status, "ok")
            self.assertEqual(len(p_ok.batches), 2)
            self.assertEqual(p_ok.batches[0].phase, 1)
            self.assertEqual(p_ok.batches[0].items[0].path, "tests/fm-alpha.test.sh")
            self.assertEqual(p_ok.batches[1].phase, 100)
            self.assertEqual(p_ok.batches[1].items[0].path, "tests/fm-alpha-real-treehouse.test.sh")

            # --shard without --lane and --shard with already-sharded lane must both fail closed
            with self.assertRaisesRegex(SchedulerError, "--shard requires --lane"):
                build_plan(PlanRequest(all_tests=True, shard=(1, 2)), repo_root=root)
            with self.assertRaisesRegex(SchedulerError, "already-sharded lane"):
                build_plan(PlanRequest(lane="portable-serial-1of2", shard=(1, 2)), repo_root=root)

    def test_format_report_json_junit_and_aggregate(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            records = tmp / "records.tsv"
            families = tmp / "families.tsv"
            records.write_text(
                "tests/fm-a.test.sh\tpure-contract-unit\tnone\t0\t120\tfalse\t\t80\n"
                "tests/fm-b.test.sh\tserial-stateful\therdr\t0\t45\ttrue\therdr missing\t\n",
                encoding="utf-8",
            )
            families.write_text(
                "pure-contract-unit\t1\t120\t0\nserial-stateful\t1\t45\t0\n",
                encoding="utf-8",
            )
            json1 = tmp / "shard1.json"
            junit = tmp / "shard1.xml"
            rc = scheduler_main(
                [
                    "format-report",
                    "--started-at",
                    "2026-11-30T00:00:00Z",
                    "--finished-at",
                    "2026-11-30T00:00:01Z",
                    "--run-id",
                    "run-1",
                    "--total",
                    "2",
                    "--failed",
                    "0",
                    "--skipped-gate",
                    "1",
                    "--duration-ms",
                    "165",
                    "--selection",
                    "lane=portable-serial-1of2",
                    "--records-tsv",
                    str(records),
                    "--families-tsv",
                    str(families),
                    "--json-out",
                    str(json1),
                    "--junit-xml",
                    str(junit),
                ]
            )
            self.assertEqual(rc, 0)
            payload = json.loads(json1.read_text(encoding="utf-8"))
            self.assertEqual(payload["summary"]["total"], 2)
            self.assertEqual(payload["summary"]["skipped_gate"], 1)
            self.assertEqual(payload["scripts"][0]["cpu_ms"], 80)
            tree = ET.parse(junit)
            self.assertEqual(tree.getroot().attrib["tests"], "2")

            agg = tmp / "combined.json"
            rc_agg = scheduler_main(["format-report", "--aggregate-json", str(agg), "--", str(json1)])
            self.assertEqual(rc_agg, 0)
            agg_data = json.loads(agg.read_text(encoding="utf-8"))
            self.assertEqual(agg_data["summary"]["total"], 2)
            self.assertEqual(agg_data["scripts"][0]["cpu_ms"], 80)


if __name__ == "__main__":
    unittest.main()
