#!/usr/bin/env python3
"""Unit and single-fault sensitivity tests for ci/pr_gate_macos_smoke.py."""

from __future__ import annotations

import concurrent.futures
import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
PR_GATE_PATH = REPO_ROOT / "ci/pr-gate.py"
SMOKE_PATH = REPO_ROOT / "ci/pr_gate_macos_smoke.py"


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


pr_gate = _load("pr_gate_smoke_ut", PR_GATE_PATH)
smoke = _load("pr_gate_macos_smoke_ut", SMOKE_PATH)


def _u(name: str, est_s: float, *, linux: bool = True, macos: bool = True, script: str | None = None):
    sc = script or f"tests/{name}.test.sh"
    return {
        "id": f"changed:{sc}",
        "script": sc,
        "cases": [],
        "est_s": est_s,
        "portable_linux": linux,
        "portable_macos": macos,
    }


def _fake_git():
    return {
        "head_commit": "f" * 40,
        "base_ref": "HEAD",
        "merge_base": "a" * 40,
        "pr_head_sha": "f" * 40,
        "tested_tree": "c" * 40,
        "is_merge_commit": "false",
    }


class TestPrGateMacosSmoke(unittest.TestCase):
    def test_c01_smoke_selection_priority_and_budget(self):
        self.assertEqual(smoke.PR_MACOS_SMOKE_BUDGET_S, 180.0)
        self.assertEqual(smoke.select_pr_macos_smoke_units([], []), [])
        self.assertEqual(smoke.pack_pr_macos_smoke_shards([], []), [])
        win_only = [_u("win", 15.0, linux=False, macos=False, script="tests/fm-pi-windows-shell-invocation.test.sh")]
        self.assertEqual(smoke.pack_pr_macos_smoke_shards(win_only, []), [])

        # Unconditional macOS-only + directly touched inclusion even >180s; untouched portable skipped past 180s
        mac_heavy = _u("mac", 240.0, linux=False, macos=True, script="tests/fm-write-confinement.test.sh")
        port_tiny, port_untouched = _u("tiny", 15.0), _u("extra", 10.0)
        sel_heavy = smoke.select_pr_macos_smoke_units([port_untouched, port_tiny, mac_heavy], [port_tiny["script"]])
        self.assertEqual([u["id"] for u in sel_heavy], [mac_heavy["id"], port_tiny["id"]])

        # Exact 180.0 pass ([60.0, 120.0]) vs 180.01 two-unit split ([60.0, 120.01] -> [60.0] only)
        u_a, u_b, u_c = _u("a", 60.0), _u("b", 120.0), _u("c", 120.01)
        u_t, u_dup = _u("touched", 120.0), _u("touched", 99.0)
        self.assertEqual([u["id"] for u in smoke.select_pr_macos_smoke_units([u_b, u_a], ["bin/x.sh"])], [u_a["id"], u_b["id"]])
        self.assertEqual(smoke.pack_pr_macos_smoke_shards([u_b, u_a], ["bin/x.sh"])[0]["est_s"], 180.0)
        self.assertEqual([u["id"] for u in smoke.select_pr_macos_smoke_units([u_a, u_c], ["bin/x.sh"])], [u_a["id"]])
        picked_touched = smoke.select_pr_macos_smoke_units([u_a, u_b, u_t, u_dup], ["./tests/touched.test.sh"])
        self.assertEqual([u["id"] for u in picked_touched], [u_t["id"], u_a["id"]])

        # Untouched heavy transitive fallback picks single lightest portable unit (no 600s monolith); touched p220 picks p220
        p220, p600 = _u("p220", 220.0), _u("p600", 600.0)
        fallback = smoke.pack_pr_macos_smoke_shards([p600, p220], ["bin/x.sh"])
        self.assertEqual((len(fallback), fallback[0]["lane_id"], fallback[0]["units"], fallback[0]["est_s"]), (1, "1of1", [p220["id"]], 220.0))
        self.assertEqual(smoke.pack_pr_macos_smoke_shards([p600, p220], [p220["script"]])[0]["units"], [p220["id"]])

    def test_c02_pr_1shard_vs_merge_group_and_cli_faults(self):
        fg = _fake_git()
        with mock.patch.object(pr_gate, "resolve_git_identity", return_value=fg):
            # Docs-only PR emits [] and empty github_output macos_shards
            with mock.patch.object(pr_gate, "list_changed_files", return_value=["README.md"]), \
                 mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}, clear=False):
                docs_plan = pr_gate.build_plan(REPO_ROOT, None, False)
            self.assertEqual(docs_plan["macos_shards"], [])
            self.assertEqual(docs_plan["macos_mode"], "smoke")
            self.assertFalse(docs_plan["flags"]["has_shell_or_py"])

            # Touching ci/pr_gate_macos_smoke.py selects canary tests/fm-ci-rerun.test.sh
            canary = pr_gate.select_changed_tests(REPO_ROOT, ["ci/pr_gate_macos_smoke.py"], {})
            self.assertEqual(canary, ["tests/fm-ci-rerun.test.sh"])

            # Real repo heavy workload (or fallback if absent): PR keeps 1of1 smoke, merge_group keeps 4..8 shards
            heavy_44 = [_u(f"h{i:02d}", 90.18) for i in range(44)]
            if (REPO_ROOT / "tests/fm-slack-watch-edge.test.sh").is_file():
                with mock.patch.object(pr_gate, "list_changed_files", return_value=["tests/fm-slack-watch-edge.test.sh"]), \
                     mock.patch.object(pr_gate, "compute_shellcheck_targets", return_value=[]):
                    with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "merge_group"}, clear=False):
                        mg = pr_gate.build_plan(REPO_ROOT, None, False)
                    self.assertGreater(len(mg["macos_shards"]), 4)
                    self.assertLessEqual(len(mg["macos_shards"]), 8)
                    self.assertEqual(mg["macos_mode"], "full")
                    mg_ids = sorted(u for s in mg["macos_shards"] for u in s["units"])
                    self.assertEqual(mg_ids, sorted(u["id"] for u in mg["changed_units"] if u.get("portable_macos", True)))
                    with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}, clear=False):
                        pr_p = pr_gate.build_plan(REPO_ROOT, None, False)
                    self.assertEqual(len(pr_p["macos_shards"]), 1)
                    self.assertEqual(pr_p["macos_shards"][0]["lane_id"], "1of1")
                    self.assertEqual(pr_p["macos_mode"], "smoke")
                    self.assertLessEqual(4 + len(pr_p["linux_shards"]) + len(pr_p["macos_shards"]), 16)
            with mock.patch.object(pr_gate, "list_changed_files", return_value=["bin/fm-dod-lib.sh"]), \
                 mock.patch.object(pr_gate, "compute_shellcheck_targets", return_value=[]), \
                 mock.patch.object(pr_gate, "load_weight_hints", return_value={}), \
                 mock.patch.object(pr_gate, "select_changed_tests", return_value=[u["script"] for u in heavy_44]), \
                 mock.patch.object(pr_gate, "build_changed_units", return_value=heavy_44):
                for full_ev in ("  merge_group  ", "workflow_dispatch"):
                    with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": full_ev}, clear=False):
                        mg_ws = pr_gate.build_plan(REPO_ROOT, None, False)
                    self.assertEqual((len(mg_ws["macos_shards"]), mg_ws["macos_mode"]), (8, "full"))
                for ev in ("pull_request_target", "MERGE_GROUP", "", None):
                    saved = os.environ.get("GITHUB_EVENT_NAME")
                    try:
                        os.environ.pop("GITHUB_EVENT_NAME", None) if ev is None else os.environ.__setitem__("GITHUB_EVENT_NAME", ev)
                        self.assertFalse(pr_gate.is_merge_group_event())
                        pr_ev = pr_gate.build_plan(REPO_ROOT, None, False)
                    finally:
                        os.environ.pop("GITHUB_EVENT_NAME", None) if saved is None else os.environ.__setitem__("GITHUB_EVENT_NAME", saved)
                    self.assertEqual((len(pr_ev["macos_shards"]), pr_ev["macos_mode"]), (1, "smoke"))
                    self.assertLessEqual(4 + len(pr_ev["linux_shards"]) + len(pr_ev["macos_shards"]), 16)

            # Synthetic 44/4/2 conservation + light PR + WINDOWS_ONLY filtering
            self.assertEqual(len(pr_gate.lpt_pack_shards(heavy_44, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)), 8)
            self.assertEqual(len(smoke.pack_pr_macos_smoke_shards(heavy_44, [])), 1)
            self.assertEqual(len(pr_gate.lpt_pack_shards([_u(f"t{i}", 15.0) for i in range(4)], pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)), 1)
            self.assertEqual(len(pr_gate.lpt_pack_shards([_u(f"m{i}", 150.0) for i in range(2)], pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)), 2)
            with mock.patch.object(pr_gate, "compute_shellcheck_targets", return_value=[]), \
                 mock.patch.object(pr_gate, "load_weight_hints", return_value={}):
                with mock.patch.object(pr_gate, "list_changed_files", return_value=["ci/pr-gate.py"]), \
                     mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
                    self.assertEqual(len(pr_gate.build_plan(REPO_ROOT, None, False)["macos_shards"]), 1)
                with mock.patch.object(pr_gate, "list_changed_files", return_value=["tests/fm-pi-windows-shell-invocation.test.sh"]), \
                     mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
                    win_p = pr_gate.build_plan(REPO_ROOT, None, False)
            self.assertNotIn("changed:tests/fm-pi-windows-shell-invocation.test.sh", [u for s in win_p["macos_shards"] for u in s["units"]])

        # CLI temp repo: --github-output 1of1 vs docs "", missing/dir weight hints, git shim
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            (repo / "tests/manifests").mkdir(parents=True)
            (repo / "docs").mkdir()
            (repo / "tests/fm-a.test.sh").write_text("#!/usr/bin/env bash\necho ok\n", encoding="utf-8")
            (repo / "docs/n.md").write_text("hi\n", encoding="utf-8")
            hints_p = repo / "tests/manifests/weight-hints.tsv"
            hints_p.write_text("parallel\ttests/fm-a.test.sh\t20000\n", encoding="utf-8")
            for args in (["init", "-q", "-b", "main"], ["config", "user.email", "t@e"], ["config", "user.name", "t"], ["add", "."], ["commit", "-qm", "b"]):
                subprocess.run(["git", "-C", str(repo), *args], check=True)
            base_sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            (repo / "docs/n.md").write_text("doc only\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "commit", "-qam", "d"], check=True)
            gh_doc = tmp / "gh_doc.txt"
            self.assertEqual(subprocess.run([sys.executable, str(PR_GATE_PATH), "plan", "--base", base_sha, "--github-output", str(gh_doc)], cwd=repo, capture_output=True).returncode, 0)
            self.assertIn("macos_shards=\n", gh_doc.read_text(encoding="utf-8"))

            subprocess.run(["git", "-C", str(repo), "checkout", "-qb", "fm/feat", base_sha], check=True)
            (repo / "tests/fm-a.test.sh").write_text("#!/usr/bin/env bash\necho ch\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "commit", "-qam", "h"], check=True)
            (repo / "docs/n.md").write_text("mid docs commit\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "commit", "-qam", "docs-mid"], check=True)
            (repo / "docs/n.md").write_text("trailing docs commit\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "commit", "-qam", "docs-tail"], check=True)
            head_sha = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
            gh_sh = tmp / "gh_sh.txt"
            self.assertEqual(subprocess.run([sys.executable, str(PR_GATE_PATH), "plan", "--base", base_sha, "--github-output", str(gh_sh)], cwd=repo, capture_output=True).returncode, 0)
            self.assertIn('"lane_id":"1of1"', gh_sh.read_text(encoding="utf-8"))
            sh_wd = tmp / "shallow_wd"
            subprocess.run(["git", "clone", "-q", "--depth", "2", "--branch", "fm/feat", f"file://{repo}", str(sh_wd)], check=True)
            wd_env = dict(os.environ, GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REF="refs/heads/fm/feat")
            self.assertEqual(subprocess.run([sys.executable, str(PR_GATE_PATH), "plan", "--base", "HEAD^1", "--out", str(tmp / "wd.json")], cwd=sh_wd, env=wd_env, capture_output=True).returncode, 0)
            wd_pl = json.loads((tmp / "wd.json").read_text(encoding="utf-8"))
            self.assertEqual((wd_pl["macos_mode"], wd_pl["git"]["merge_base"], wd_pl["macos_shards"][0]["units"]), ("full", base_sha, ["changed:tests/fm-a.test.sh"]))
            subprocess.run(["git", "-C", str(sh_wd), "merge", "-q", "-s", "ours", "origin/main", "-m", "merge-main"], check=True)
            self.assertEqual(subprocess.run([sys.executable, str(PR_GATE_PATH), "plan", "--base", "HEAD^1", "--out", str(tmp / "wd2.json")], cwd=sh_wd, env=wd_env, capture_output=True).returncode, 0)
            wd2 = json.loads((tmp / "wd2.json").read_text(encoding="utf-8"))
            self.assertEqual((wd2["macos_mode"], wd2["git"]["merge_base"], wd2["macos_shards"][0]["units"]), ("full", subprocess.check_output(["git", "-C", str(sh_wd), "rev-parse", "origin/main"], text=True).strip(), ["changed:tests/fm-a.test.sh"]))
            hints_p.unlink()
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                hints_p.write_text("parallel\ttests/fm-a.test.sh\t90000\n", encoding="utf-8")
                hints_p.chmod(0o000)
                try:
                    with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
                        self.assertEqual(pr_gate.main(["plan", "--repo", str(repo), "--base", base_sha, "--out", str(tmp / "ppr0.json")]), 0)
                    if os.geteuid() != 0:
                        self.assertEqual(json.loads((tmp / "ppr0.json").read_text())["macos_shards"][0]["est_s"], 15.0)
                finally:
                    hints_p.chmod(0o644)
                hints_p.unlink()
                with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": head_sha}):
                    self.assertEqual(pr_gate.main(["plan", "--repo", str(repo), "--base", base_sha]), 20)
                with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
                    self.assertEqual(pr_gate.main(["plan", "--repo", str(repo), "--base", base_sha, "--out", str(tmp / "ppr.json")]), 0)
                self.assertEqual(json.loads((tmp / "ppr.json").read_text())["macos_shards"][0]["est_s"], 15.0)
                hints_p.mkdir()
                with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": head_sha}):
                    self.assertEqual(pr_gate.main(["plan", "--repo", str(repo), "--base", base_sha]), 30)
            shim = tmp / "shim"
            shim.mkdir()
            gshim = shim / "git"
            gshim.write_text("#!/bin/sh\nexit 128\n", encoding="utf-8")
            gshim.chmod(0o755)
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()), \
                 mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request", "PATH": f"{shim}:/usr/bin:/bin"}):
                self.assertEqual(pr_gate.main(["plan", "--repo", str(repo), "--base", base_sha]), 30)

    def test_c03_verify_plan_completeness_smoke_vs_full(self):
        mac_u = _u("mac", 250.0, linux=False, macos=True, script="tests/fm-write-confinement.test.sh")
        p1 = _u("p1", 15.0)
        p2 = _u("p2", 20.0)
        shards = smoke.pack_pr_macos_smoke_shards([mac_u, p1, p2], [p1["script"]])
        plan = {
            "flags": {"has_shell_or_py": True},
            "changed_files": [p1["script"]],
            "changed_units": [mac_u, p1, p2],
            "linux_shards": [{"lane_id": "1of1", "units": [p1["id"], p2["id"]]}],
            "macos_shards": shards,
            "macos_mode": "smoke",
            "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos", "changed-linux-1of1", "changed-macos-1of1"],
        }
        with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
            self.assertEqual(pr_gate.verify_plan_completeness(plan, [mac_u["script"], p1["script"], p2["script"]]), (True, "ok"))
            bad_mac = json.loads(json.dumps(plan))
            bad_mac["macos_shards"][0]["units"] = [p1["id"]]
            self.assertIn("UNASSIGNED_MACOS_ONLY_UNIT", pr_gate.verify_plan_completeness(bad_mac, [])[1])
            no_shards = json.loads(json.dumps(plan))
            no_shards["changed_files"], no_shards["changed_units"], no_shards["macos_shards"] = ["bin/x.sh"], [p1, p2], []
            no_shards["required_lanes"].remove("changed-macos-1of1")
            self.assertIn("MISSING_MACOS_SMOKE_UNIT", pr_gate.verify_plan_completeness(no_shards, [])[1])
            too_many = json.loads(json.dumps(plan))
            too_many["macos_shards"] = [{"lane_id": "1of2", "units": [mac_u["id"]]}, {"lane_id": "2of2", "units": [p1["id"]]}]
            too_many["required_lanes"] = ["changed-linux-1of1", "changed-macos-1of2", "changed-macos-2of2"]
            self.assertIn("MACOS_SMOKE_SHARD_LIMIT", pr_gate.verify_plan_completeness(too_many, [])[1])

            bad_touched = json.loads(json.dumps(plan))
            bad_touched["macos_shards"][0]["units"] = [mac_u["id"]]
            self.assertIn("UNASSIGNED_TOUCHED_MACOS_UNIT", pr_gate.verify_plan_completeness(bad_touched, [])[1])
            swapped = json.loads(json.dumps(plan))
            swapped["changed_files"], swapped["changed_units"] = ["bin/x.sh"], [_u("s1", 100.0), _u("s2", 120.0)]
            swapped["linux_shards"] = [{"lane_id": "1of1", "units": ["changed:tests/s1.test.sh", "changed:tests/s2.test.sh"]}]
            swapped["macos_shards"] = [{"lane_id": "1of1", "units": ["changed:tests/s2.test.sh"]}]
            self.assertIn("MACOS_SMOKE_SELECTION_MISMATCH", pr_gate.verify_plan_completeness(swapped, [])[1])
        for full_ev in ("merge_group", "workflow_dispatch"):
            with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": full_ev}):
                self.assertIn("MERGE_GROUP_SMOKE_FORBIDDEN", pr_gate.verify_plan_completeness(plan, [])[1])

    def test_c04_fast_guards_timeout_1800_and_slow_subprocess(self):
        src = PR_GATE_PATH.read_text(encoding="utf-8")
        m = re.search(r'"policy:fast-guards".*?\n(.*?\n)?\s*timeout_s=(\d+),', src, re.S)
        self.assertEqual(int(m.group(2)), 1800)
        lines = src.splitlines()
        idx = next(i for i, ln in enumerate(lines) if "timeout_s=1800" in ln)
        prev_line = lines[idx - 1] if idx > 0 else ""
        self.assertIn("measured:", prev_line)
        if (REPO_ROOT / "bin/fm-defaults-lint.py").is_file() and (REPO_ROOT / "bin/fm-duration.py").is_file():
            dl = _load("fm_defaults_lint_ut", REPO_ROOT / "bin/fm-defaults-lint.py")
            self.assertEqual(dl.measurement_error(lines[idx], prev_line, "1800", "2026-12-12"), "")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "CLAUDE.md").write_text(pr_gate.CLAUDE_MD_EXPECTED, encoding="utf-8")
            (root / ".agents/skills").mkdir(parents=True)
            (root / ".claude").mkdir()
            (root / ".claude/skills").symlink_to("../.agents/skills")
            for sub in ("bin", "tests", "ci/tests"):
                (root / sub).mkdir(parents=True)
            for rel in ("bin/fm-lint-workflows.sh", *pr_gate.REQUIRED_FAST_GUARD_DEPS):
                p = root / rel
                p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            fg = root / "bin/fm-fast-guards.sh"
            fg.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            fg.chmod(0o755)
            (root / "ci/tests/test_pr_gate.py").write_text("import unittest\nclass T(unittest.TestCase):\n def test_ok(self): pass\n", encoding="utf-8")
            with mock.patch.object(pr_gate, "resolve_pinned_tool", return_value=("/bin/true", "1", None)):
                live_chks = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, {"git": {"merge_base": "HEAD"}, "changed_files": [], "flags": {}})}
            self.assertEqual(live_chks["policy:fast-guards"]["class"], "PASS")
            fg.write_text("#!/usr/bin/env bash\nmkfifo \"$0.fifo\" && exec 3<>\"$0.fifo\" && read -r _ <&3\n", encoding="utf-8")
            (root / "pr_gate_macos_smoke.py").write_text(SMOKE_PATH.read_text(encoding="utf-8"), encoding="utf-8")
            mut_p = root / "pg_1s.py"
            mut_p.write_text(src.replace("timeout_s=1800,", "timeout_s=1,", 1), encoding="utf-8")
            pg_1s = _load("pg_1s_ut", mut_p)
            with mock.patch.object(pg_1s, "resolve_pinned_tool", return_value=("/bin/true", "1", None)):
                to_chks = {c["id"]: c for c in pg_1s.run_plan_policy_checks(root, {"git": {"merge_base": "HEAD"}, "changed_files": [], "flags": {}})}
            self.assertEqual(to_chks["policy:fast-guards"]["class"], "CI_OUTAGE")
            self.assertIn("timed out", to_chks["policy:fast-guards"]["message"])

    def test_c08_invalid_metadata_and_concurrent_determinism(self):
        for bad in ("not-a-dict", {"id": "", "est_s": 1.0}, {"id": "a", "est_s": True}, {"id": "a", "est_s": -1.0}, {"id": "a", "est_s": float("nan")}, {"id": "a", "est_s": float("inf")}, {"id": "a", "est_s": "1.0"}):
            with self.assertRaises(ValueError):
                smoke._unit_est_s(bad)
            with self.assertRaises(ValueError):
                smoke.select_pr_macos_smoke_units([bad], [])
        for bad_cap in (0, 2, -1, True):
            with self.assertRaises(ValueError):
                smoke.pack_pr_macos_smoke_shards([_u("a", 15.0)], [], max_shards=bad_cap)
        for bad_b in (-1.0, float("nan"), float("inf"), True):
            with self.assertRaises(ValueError):
                smoke.select_pr_macos_smoke_units([_u("a", 15.0)], [], budget_s=bad_b)

        units = [_u(f"u{i}", float((i * 17) % 100)) for i in range(15)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            outs = list(pool.map(lambda _: smoke.pack_pr_macos_smoke_shards(units, ["tests/u3.test.sh"]), range(12)))
        self.assertTrue(all(o == outs[0] for o in outs))

    def test_d1_to_d9_single_fault_sensitivity_controls(self):
        pg_src = PR_GATE_PATH.read_text(encoding="utf-8")
        sm_src = SMOKE_PATH.read_text(encoding="utf-8")

        def load_pair(tmp: Path, tag: str, *, sm_sub=None, pg_sub=None):
            d = tmp / tag
            d.mkdir()
            ns = sm_src if sm_sub is None else re.sub(sm_sub[0], sm_sub[1], sm_src, count=1, flags=re.M)
            np = pg_src if pg_sub is None else re.sub(pg_sub[0], pg_sub[1], pg_src, count=1, flags=re.M)
            if sm_sub is not None:
                self.assertNotEqual(ns, sm_src, tag)
            if pg_sub is not None:
                self.assertNotEqual(np, pg_src, tag)
            (d / "pr_gate_macos_smoke.py").write_text(ns, encoding="utf-8")
            sm_mod = _load(f"sm_{tag}", d / "pr_gate_macos_smoke.py")
            if pg_sub is None:
                return sm_mod, None
            (d / "pr_gate.py").write_text(np, encoding="utf-8")
            return sm_mod, _load(f"pg_{tag}", d / "pr_gate.py")

        mac_u = _u("mac", 250.0, linux=False, macos=True)
        p1, p2, p600 = _u("p1", 15.0), _u("p2", 120.0), _u("p600", 600.0)
        fg = _fake_git()

        def check_d7(mod):
            seen = []
            (tmp / "d7repo").mkdir(exist_ok=True)
            r7 = tmp / "d7repo"
            if not (r7 / "bin").is_dir():
                (r7 / "CLAUDE.md").write_text(pr_gate.CLAUDE_MD_EXPECTED, encoding="utf-8")
                (r7 / ".agents/skills").mkdir(parents=True)
                (r7 / ".claude").mkdir()
                (r7 / ".claude/skills").symlink_to("../.agents/skills")
                (r7 / "bin").mkdir()
                (r7 / "tests").mkdir()
                (r7 / "ci/tests").mkdir(parents=True)
                for rel in ("bin/fm-lint-workflows.sh", "bin/fm-fast-guards.sh", *pr_gate.REQUIRED_FAST_GUARD_DEPS):
                    p = r7 / rel
                    p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                    p.chmod(0o755)
                (r7 / "ci/tests/test_pr_gate.py").write_text("import unittest\n", encoding="utf-8")
            with mock.patch.object(mod, "resolve_pinned_tool", return_value=("/bin/true", "1", None)), \
                 mock.patch.object(mod, "run_subprocess_check", side_effect=lambda cid, ct, cmd, cwd, dc, timeout_s, **kw: (seen.append((cid, timeout_s)), mod.make_check(cid, ct, "PASS", 1, "ok", "ok"))[1]):
                mod.run_plan_policy_checks(r7, {"git": {"merge_base": "HEAD"}, "changed_files": [], "flags": {}})
            return dict(seen).get("policy:fast-guards")

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            # D1: flipping is_macos_only_unit to False drops >180s macOS-only unit RED
            self.assertIn(mac_u["id"], [u["id"] for u in smoke.select_pr_macos_smoke_units([mac_u, p1], [])])
            sm1, _ = load_pair(tmp, "d1", sm_sub=(r"^    return \(not bool\(unit\.get\(\"portable_linux\", True\)\)\) and bool\(unit\.get\(\"portable_macos\", True\)\)$", "    return False"))
            self.assertNotIn(mac_u["id"], [u["id"] for u in sm1.select_pr_macos_smoke_units([mac_u, p1], [])])

            # D2: ignoring smoke budget or loosening PR_MACOS_SMOKE_BUDGET_S to 250.0 admits over-budget unit RED
            self.assertNotIn(p600["id"], [u["id"] for u in smoke.select_pr_macos_smoke_units([p1, p2, p600], [])])
            sm2, _ = load_pair(tmp, "d2", sm_sub=(r"^        if round\(cum_s \+ est, 6\) <= round\(budget, 6\):$", "        if True:"))
            self.assertIn(p600["id"], [u["id"] for u in sm2.select_pr_macos_smoke_units([p1, p2, p600], [])])
            sm2b, _ = load_pair(tmp, "d2b", sm_sub=(r"^PR_MACOS_SMOKE_BUDGET_S = 180\.0$", "PR_MACOS_SMOKE_BUDGET_S = 250.0"))
            self.assertEqual(len(sm2b.select_pr_macos_smoke_units([_u("x60", 60.0), _u("x120", 120.01)], ["bin/x.sh"])), 2)

            # D3: loosening max_shards != 1 fails fail-closed cap assertion RED
            with self.assertRaises(ValueError):
                smoke.pack_pr_macos_smoke_shards([p1], [], max_shards=4)
            sm3, _ = load_pair(tmp, "d3", sm_sub=(r"^    if isinstance\(max_shards, bool\) or not isinstance\(max_shards, int\) or max_shards != PR_MAX_MACOS_SHARDS:$", "    if False:"))
            self.assertEqual(len(sm3.pack_pr_macos_smoke_shards([p1], [], max_shards=4)), 1)

            # D4: stubbing verify_macos_smoke_plan admits dropped macOS-only unit RED
            self.assertFalse(smoke.verify_macos_smoke_plan({"flags": {"has_shell_or_py": True}, "macos_shards": []}, [mac_u], [])[0])
            sm4, _ = load_pair(tmp, "d4", sm_sub=(r"^def verify_macos_smoke_plan\(", "def verify_macos_smoke_plan(*a, **kw):\n    return True, 'ok'\n\n\ndef _unused_verify("))
            self.assertTrue(sm4.verify_macos_smoke_plan({"flags": {"has_shell_or_py": True}, "macos_shards": []}, [mac_u], [])[0])

            # D5: PR bypasses smoke or merge_group routes to smoke RED + event-gate + math.ceil controls
            heavy_44 = [_u(f"h{i:02d}", 90.18) for i in range(44)]
            _, pg5a = load_pair(tmp, "d5a", pg_sub=(r"else pack_pr_macos_smoke_shards\(macos_units, changed_files, max_shards=PR_MAX_MACOS_SHARDS\)", "else lpt_pack_shards(macos_units, MAX_MACOS_SHARDS, MACOS_TARGET_WORKER_S)"))
            _, pg5b = load_pair(tmp, "d5b", pg_sub=(r"lpt_pack_shards\(macos_units, MAX_MACOS_SHARDS, MACOS_TARGET_WORKER_S\)\n\s+if full_macos", "pack_pr_macos_smoke_shards(macos_units, changed_files, max_shards=PR_MAX_MACOS_SHARDS)\n            if full_macos"))
            _, pg_evt = load_pair(tmp, "ev_t", pg_sub=(r'^def is_merge_group_event\(\) -> bool:\n    return os\.environ\.get\("GITHUB_EVENT_NAME", ""\)\.strip\(\) == "merge_group"$', "def is_merge_group_event() -> bool:\n    return True"))
            _, pg_evf = load_pair(tmp, "ev_f", pg_sub=(r'^def is_merge_group_event\(\) -> bool:\n    return os\.environ\.get\("GITHUB_EVENT_NAME", ""\)\.strip\(\) == "merge_group"$', "def is_merge_group_event() -> bool:\n    return False"))
            for mod, ev, want_shards, want_jobs in ((pr_gate, "pull_request", 1, 13), (pg5a, "pull_request", 8, 20), (pg5b, "merge_group", 1, 13), (pg_evt, "pull_request_target", 8, 20), (pg_evf, "merge_group", 1, 13)):
                with mock.patch.object(mod, "resolve_git_identity", return_value=fg), \
                     mock.patch.object(mod, "list_changed_files", return_value=["bin/fm-dod-lib.sh"]), \
                     mock.patch.object(mod, "compute_shellcheck_targets", return_value=[]), \
                     mock.patch.object(mod, "load_weight_hints", return_value={}), \
                     mock.patch.object(mod, "select_changed_tests", return_value=[u["script"] for u in heavy_44]), \
                     mock.patch.object(mod, "build_changed_units", return_value=heavy_44), \
                     mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": ev}):
                    pl = mod.build_plan(REPO_ROOT, None, False)
                self.assertEqual(len(pl["macos_shards"]), want_shards)
                self.assertEqual(4 + len(pl["linux_shards"]) + len(pl["macos_shards"]), want_jobs)
            _, pg_ceil = load_pair(tmp, "ceil", pg_sub=(r"^    k = max\(1, min\(max_shards, len\(units\), math\.ceil\(total_s / target_worker_s\)\)\)$", "    k = max(1, min(max_shards, len(units)))"))
            self.assertEqual(len(pg_ceil.lpt_pack_shards([_u(f"s{i}", 15.0) for i in range(4)], pg_ceil.MAX_MACOS_SHARDS, pg_ceil.MACOS_TARGET_WORKER_S)), 4)

            # D6: dropping macos_mode completeness dispatch lets broken smoke plan pass RED
            bad_smoke_plan = {"flags": {"has_shell_or_py": True}, "macos_mode": "smoke", "changed_units": [mac_u], "linux_shards": [], "macos_shards": [], "required_lanes": []}
            self.assertFalse(pr_gate.verify_plan_completeness(bad_smoke_plan, [])[0])
            _, pg6 = load_pair(tmp, "d6", pg_sub=(r'^    if \(plan\.get\("macos_mode"\) or "full"\) == "smoke":\n        return verify_macos_smoke_plan\(.*\)$', '    if (plan.get("macos_mode") or "full") == "smoke":\n        return True, "ok"'))
            self.assertTrue(pg6.verify_plan_completeness(bad_smoke_plan, [])[0])
            full_bad = {"flags": {"has_shell_or_py": True}, "changed_units": [p1], "linux_shards": [{"lane_id": "1of1", "units": [p1["id"]]}], "macos_shards": [], "required_lanes": ["changed-linux-1of1"]}
            self.assertFalse(pg6.verify_plan_completeness(full_bad, [])[0])
            _, pg6b = load_pair(tmp, "d6b", pg_sub=(r'return False, f"UNASSIGNED_MACOS_UNIT: \{uid\}"', 'return True, "ok"'))
            self.assertTrue(pg6b.verify_plan_completeness(full_bad, [])[0])

            # D7: reverting timeout_s=1800 to 180 fails runtime policy:fast-guards timeout check RED
            self.assertEqual(check_d7(pr_gate), 1800)
            _, pg7 = load_pair(tmp, "d7", pg_sub=(r"timeout_s=1800,", "timeout_s=180,"))
            self.assertEqual(check_d7(pg7), 180)

            # D8: omitting ci/pr_gate_macos_smoke.py from FM_PROTECTED_FILES unprotects module RED
            ep_p = REPO_ROOT / "bin/fm-enforcement-plane.py"
            if ep_p.is_file():
                ep_src = ep_p.read_text(encoding="utf-8")
                ep_live = _load("ep_live", ep_p)
                self.assertIn("ci/pr_gate_macos_smoke.py", ep_live.classify_enforcement_paths(["ci/pr_gate_macos_smoke.py"])["protected"])
                mut_ep = tmp / "ep_mut.py"
                mut_ep.write_text(ep_src.replace('    "ci/pr_gate_macos_smoke.py",\n', "", 1), encoding="utf-8")
                ep_dead = _load("ep_dead", mut_ep)
                self.assertEqual(ep_dead.classify_enforcement_paths(["ci/pr_gate_macos_smoke.py"])["protected"], [])

            # D9: silently accepting bool est_s fails invalid metadata guard RED
            with self.assertRaises(ValueError):
                smoke._unit_est_s({"id": "x", "est_s": True})
            sm9, _ = load_pair(tmp, "d9", sm_sub=(r"^    if isinstance\(raw, bool\) or not isinstance\(raw, \(int, float\)\):$", "    if not isinstance(raw, (int, float)):"))
            self.assertEqual(sm9._unit_est_s({"id": "x", "est_s": True}), 1.0)


if __name__ == "__main__":
    unittest.main()
