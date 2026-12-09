#!/usr/bin/env python3
"""CC4 — Merge Evidence & Fail-Closed Gate coverage contract (stdlib-only Python 3.9+).

Verifies:
  1. Live bin/fm-pr-merge.sh refuses merge with zero `pr merge` invocation when
     required `PR Gate` (integration_id=15368) is red or missing.
  2. Conditional `.github/workflows/pr-gate.yml` YAML invariant check (enforced
     strictly when pr-gate.yml exists; cleanly noted before S2-4 adds it).
  3. Full `ci/pr-gate.py aggregate` fault matrix:
     (A) all green + authorized producer -> 0
     (B) missing contracts-macos -> 30
     (C) stale lane pr_head_sha -> 20
     (D) drifted lane tested_tree -> 30
     (E) merge_eligible: false -> 20
     (F) mixed PRODUCT_DEFECT + missing contracts-macos -> 10 naming both
     (G) F4 constant-receipt producer provenance swap: identical verdict JSON
         bytes accepted (0) with authorized producer and refused (20) with
         unauthorized producer.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List

EXIT_PASS = 0
EXIT_PRODUCT_DEFECT = 10
EXIT_CI_OUTAGE = 30

HEAD_SHA = "1" * 40
STALE_SHA = "2" * 40
TREE_SHA = "3" * 40
DRIFT_TREE_SHA = "4" * 40
BASE_SHA = "5" * 40


def fail(msg: str) -> None:
    print(f"CC4 FAIL: {msg}", file=sys.stderr)
    sys.exit(EXIT_PRODUCT_DEFECT)


def outage(msg: str) -> None:
    print(f"CI_OUTAGE: {msg}", file=sys.stderr)
    sys.exit(EXIT_CI_OUTAGE)


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_mock_gh(fakebin: Path, log_path: Path, mode: str, head_sha: str, base_sha: str) -> None:
    """Create a mock `gh` CLI serving PR Gate required check scenarios (`red` or `missing`)."""
    script = f"""#!/usr/bin/env python3
import json
import sys

log_path = {str(log_path)!r}
mode = {mode!r}
head_sha = {head_sha!r}
base_sha = {base_sha!r}

args = sys.argv[1:]
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\\n")

if args[:2] == ["pr", "merge"]:
    sys.stderr.write("ERROR: unexpected pr merge invocation\\n")
    sys.exit(99)

if args[:2] == ["pr", "view"]:
    payload = {{
        "state": "OPEN",
        "isDraft": False,
        "reviewDecision": "APPROVED",
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "BLOCKED",
        "headRefOid": head_sha,
        "baseRefName": "main",
        "baseRefOid": base_sha,
    }}
    print(json.dumps(payload))
    sys.exit(0)

if args[:2] == ["api", "graphql"]:
    if mode == "red":
        nodes = [{{
            "__typename": "CheckRun",
            "id": "CR_1",
            "name": "PR Gate",
            "status": "COMPLETED",
            "conclusion": "FAILURE",
            "startedAt": "2026-12-08T00:00:00Z",
        }}]
    else:
        nodes = []
    resp = {{
        "data": {{
            "repository": {{
                "object": {{
                    "oid": head_sha,
                    "statusCheckRollup": {{
                        "contexts": {{
                            "totalCount": len(nodes),
                            "pageInfo": {{"hasNextPage": False, "endCursor": None}},
                            "nodes": nodes,
                        }}
                    }}
                }}
            }}
        }}
    }}
    print(json.dumps(resp))
    sys.exit(0)

joined = " ".join(args)
if "/rules/branches/main" in joined:
    print(json.dumps([{{
        "type": "required_status_checks",
        "parameters": {{
            "required_status_checks": [
                {{"context": "PR Gate", "integration_id": 15368}}
            ]
        }}
    }}]))
    sys.exit(0)

if "/branches/main" in joined:
    print(json.dumps({{"protected": False}}))
    sys.exit(0)

if "/check-runs" in joined:
    if mode == "red":
        runs = [{{
            "name": "PR Gate",
            "status": "completed",
            "conclusion": "failure",
            "app": {{"id": 15368}},
        }}]
    else:
        runs = []
    print(json.dumps({{"total_count": len(runs), "check_runs": runs}}))
    sys.exit(0)

if "/status" in joined:
    print(json.dumps({{"state": "failure", "statuses": []}}))
    sys.exit(0)

if "/compare/" in joined:
    print(json.dumps({{"status": "ahead", "ahead_by": 1, "behind_by": 0}}))
    sys.exit(0)

print(json.dumps({{}}))
sys.exit(0)
"""
    _write_executable(fakebin / "gh", script)


def check_live_pr_merge(repo: Path, work_dir: Path) -> None:
    merge_script = repo / "bin/fm-pr-merge.sh"
    if not merge_script.is_file():
        outage(f"missing {merge_script}")

    # Provide a non-shallow synthetic code root via FM_ROOT_OVERRIDE so
    # fm_role_self_repo can prove the synthetic task copy has unrelated lineage
    # even when --repo itself is a shallow checkout (e.g. fetch-depth: 2 on CI).
    code_root = work_dir / "code-root"
    code_root.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "-C", str(code_root), "init", "-q", "-b", "main"], check=True)
    subprocess.run(["git", "-C", str(code_root), "config", "user.email", "cc4@example.com"], check=True)
    subprocess.run(["git", "-C", str(code_root), "config", "user.name", "CC4"], check=True)
    (code_root / "README.md").write_text("firstmate-code-root\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(code_root), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(code_root), "commit", "-q", "-m", "root"], check=True)

    for scenario in ("red", "missing"):
        sdir = work_dir / f"merge-{scenario}"
        home = sdir / "home"
        origin = sdir / "origin.git"
        wt = sdir / "wt"
        fakebin = sdir / "fakebin"
        log_path = sdir / "gh.log"
        for d in (home / "state", home / "data", home / "config", home / "projects", origin, wt, fakebin):
            d.mkdir(parents=True, exist_ok=True)

        subprocess.run(["git", "-C", str(origin), "init", "-q", "--bare"], check=True)
        subprocess.run(["git", "-C", str(wt), "init", "-q", "-b", "main"], check=True)
        subprocess.run(["git", "-C", str(wt), "config", "user.email", "cc4@example.com"], check=True)
        subprocess.run(["git", "-C", str(wt), "config", "user.name", "CC4"], check=True)
        subprocess.run(["git", "-C", str(wt), "remote", "add", "origin", str(origin)], check=True)
        (wt / "README.md").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(wt), "add", "README.md"], check=True)
        subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "base"], check=True)
        subprocess.run(["git", "-C", str(wt), "push", "-q", "-u", "origin", "main"], check=True)
        base_sha = subprocess.check_output(["git", "-C", str(wt), "rev-parse", "HEAD"], text=True).strip()

        subprocess.run(["git", "-C", str(wt), "checkout", "-q", "-b", "fm/task-cc4"], check=True)
        (wt / "feature.txt").write_text("change\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(wt), "add", "feature.txt"], check=True)
        subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "feat"], check=True)
        subprocess.run(["git", "-C", str(wt), "push", "-q", "-u", "origin", "fm/task-cc4"], check=True)
        head_sha = subprocess.check_output(["git", "-C", str(wt), "rev-parse", "HEAD"], text=True).strip()

        meta_text = "\n".join(
            [
                "id=task-cc4",
                "kind=ship",
                "mode=direct-PR",
                f"project={wt}",
                f"worktree={wt}",
                "branch=fm/task-cc4",
                "pr=https://github.com/example/other-repo/pull/42",
                f"pr_head={head_sha}",
            ]
        ) + "\n"
        (home / "state/task-cc4.meta").write_text(meta_text, encoding="utf-8")

        _make_mock_gh(fakebin, log_path, scenario, head_sha, base_sha)

        env = os.environ.copy()
        env["PATH"] = f"{fakebin}:{env.get('PATH', '')}"
        env["FM_ROOT_OVERRIDE"] = str(code_root)
        env["FM_HOME"] = str(home)
        env["FM_GATE_REFUSE_BYPASS"] = "1"
        env["FM_MERGE_PRUNE"] = "0"
        env["FM_DURATION_FILE"] = "off"
        env["FM_PR_GITHUB_MERGEABLE_RETRY_DELAY"] = "0"

        bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else (shutil.which("bash") or "bash")
        proc = subprocess.run(
            [bash_bin, str(merge_script), "task-cc4", "https://github.com/example/other-repo/pull/42"],
            cwd=str(repo),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
        out = proc.stdout or ""
        if proc.returncode == 0:
            fail(f"bin/fm-pr-merge.sh unexpectedly exited 0 when PR Gate was {scenario}:\n{out}")

        gh_log = log_path.read_text(encoding="utf-8") if log_path.is_file() else ""
        for line in gh_log.splitlines():
            if line.startswith("pr merge"):
                fail(f"bin/fm-pr-merge.sh invoked `gh pr merge` when PR Gate was {scenario}")

        if "PR Gate" not in out:
            fail(f"bin/fm-pr-merge.sh refusal for {scenario} did not name 'PR Gate':\n{out}")


def check_workflow_yaml_if_present(repo: Path) -> None:
    wf = repo / ".github/workflows/pr-gate.yml"
    if not wf.is_file():
        print("CC4 INFO: .github/workflows/pr-gate.yml not yet present (pre-S2-4); workflow YAML check deferred")
        return

    ruby = shutil.which("ruby")
    if not ruby:
        outage("ruby is required to parse .github/workflows/pr-gate.yml")

    proc = subprocess.run(
        [ruby, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true))", str(wf)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=15,
    )
    if proc.returncode != 0:
        fail(f"failed parsing {wf}: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    raw_text = wf.read_text(encoding="utf-8")

    if data.get("name") != "PR Gate":
        fail(f"pr-gate.yml name must be 'PR Gate', got {data.get('name')!r}")

    on_block = data.get("on", data.get(True, {}))
    if not isinstance(on_block, dict) or "pull_request" not in on_block:
        fail("pr-gate.yml must trigger on pull_request")
    pr_trig = on_block.get("pull_request")
    if isinstance(pr_trig, dict) and "labeled" in (pr_trig.get("types") or []):
        fail("pr-gate.yml pull_request trigger must not include 'labeled'")

    conc = data.get("concurrency") or {}
    if conc.get("cancel-in-progress") is not True:
        fail("pr-gate.yml must set concurrency.cancel-in-progress: true")

    jobs = data.get("jobs") or {}
    for os_job in ("contracts-linux", "contracts-macos"):
        if os_job not in jobs:
            fail(f"pr-gate.yml missing mandatory job {os_job}")
        needs = jobs[os_job].get("needs")
        if needs:
            fail(f"pr-gate.yml job {os_job} must launch at t=0 with zero needs, got {needs!r}")

    gate_job = jobs.get("pr-gate")
    if not isinstance(gate_job, dict):
        fail("pr-gate.yml missing final pr-gate job")
    if gate_job.get("name") != "PR Gate":
        fail(f"pr-gate job name must be 'PR Gate', got {gate_job.get('name')!r}")
    if "always()" not in str(gate_job.get("if", "")):
        fail("pr-gate job must have if: always()")
    if gate_job.get("continue-on-error") is True:
        fail("pr-gate job must not set continue-on-error: true")

    if "--contracts-only" in raw_text:
        fail("pr-gate.yml must never invoke --contracts-only")


def _write_json(path: Path, obj: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _make_verdict(
    lane: str,
    verdict_class: str = "PASS",
    head_sha: str = HEAD_SHA,
    tree_sha: str = TREE_SHA,
    merge_eligible: bool = True,
    checks: List[Dict[str, Any]] | None = None,
) -> Dict[str, Any]:
    if checks is None:
        checks = [
            {
                "id": f"check:{lane}",
                "contract": "CC1",
                "class": verdict_class,
                "exit_code": 0 if verdict_class == "PASS" else 10,
                "duration_ms": 12,
                "command": "echo ok",
                "message": "ok" if verdict_class == "PASS" else "planted defect",
                "remediation": "",
                "output_tail": "",
            }
        ]
    return {
        "schema": "fm-ci-verdict.v1",
        "generated_at": "2026-12-08T00:00:00Z",
        "os": "Linux",
        "lane": lane,
        "merge_eligible": merge_eligible,
        "class": verdict_class,
        "exit_code": 0 if verdict_class == "PASS" else 10,
        "duration_ms": 15,
        "git": {
            "head_commit": head_sha,
            "pr_head_sha": head_sha,
            "tested_tree": tree_sha,
            "base_sha": BASE_SHA,
            "merge_base": BASE_SHA,
            "is_merge_commit": "true",
        },
        "counts": {
            "PASS": sum(1 for c in checks if c["class"] == "PASS"),
            "PRODUCT_DEFECT": sum(1 for c in checks if c["class"] == "PRODUCT_DEFECT"),
            "POLICY_REFUSAL": sum(1 for c in checks if c["class"] == "POLICY_REFUSAL"),
            "CI_OUTAGE": sum(1 for c in checks if c["class"] == "CI_OUTAGE"),
        },
        "checks": checks,
    }


def _make_plan() -> Dict[str, Any]:
    return {
        "schema": "fm-ci-plan.v1",
        "generated_at": "2026-12-08T00:00:00Z",
        "git": {
            "head_commit": HEAD_SHA,
            "pr_head_sha": HEAD_SHA,
            "tested_tree": TREE_SHA,
            "base_sha": BASE_SHA,
            "merge_base": BASE_SHA,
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
        "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos"],
    }


def _run_aggregate(
    pr_gate: Path,
    plan_path: Path,
    vdir: Path,
    out_path: Path,
    extra_args: List[str] | None = None,
) -> tuple[int, Dict[str, Any], str]:
    cmd = [
        sys.executable,
        str(pr_gate),
        "aggregate",
        "--plan",
        str(plan_path),
        "--verdicts-dir",
        str(vdir),
        "--expected-head",
        HEAD_SHA,
        "--expected-tree",
        TREE_SHA,
        "--expected-base",
        BASE_SHA,
        "--out",
        str(out_path),
    ]
    if extra_args:
        cmd.extend(extra_args)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30)
    data = json.loads(out_path.read_text(encoding="utf-8"))
    return proc.returncode, data, proc.stdout or ""


def check_aggregate_fault_matrix(repo: Path, work_dir: Path) -> None:
    pr_gate = repo / "ci/pr-gate.py"
    if not pr_gate.is_file():
        outage(f"missing {pr_gate}")

    expected_producer = {
        "repository": "MrGTV-love/firstmate",
        "workflow_path": ".github/workflows/pr-gate.yml",
        "run_id": 990011,
        "run_attempt": 1,
        "head_sha": HEAD_SHA,
        "integration_id": 15368,
    }
    def _write_manifest(
        vdir: Path,
        out_path: Path,
        overrides: Dict[str, Dict[str, Any]] | None = None,
    ) -> Path:
        lanes_map: Dict[str, Dict[str, Any]] = {}
        for p in sorted(vdir.glob("verdict-*.json")):
            lane_name = p.name[len("verdict-") : -len(".json")]
            entry: Dict[str, Any] = {
                **expected_producer,
                "filename": p.name,
                "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
            }
            if overrides and lane_name in overrides:
                entry.update(overrides[lane_name])
            lanes_map[lane_name] = entry
        _write_json(out_path, {"lanes": lanes_map})
        return out_path

    def _prov_args(manifest_path: Path) -> List[str]:
        return [
            "--producer-manifest",
            str(manifest_path),
            "--expected-producer-json",
            json.dumps(expected_producer),
        ]

    # Case A + G (F4 constant-receipt producer provenance swap)
    case_a = work_dir / "agg-a"
    plan_a = case_a / "plan.json"
    vdir_a = case_a / "verdicts"
    _write_json(plan_a, _make_plan())
    for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
        _write_json(vdir_a / f"verdict-{lane}.json", _make_verdict(lane))

    auth_manifest_path = _write_manifest(vdir_a, case_a / "producer-auth.json")
    unauth_manifest_path = _write_manifest(
        vdir_a,
        case_a / "producer-unauth.json",
        overrides={"contracts-linux": {"workflow_path": ".github/workflows/untrusted-fork.yml"}},
    )

    def _receipt_digests(d: Path) -> Dict[str, str]:
        return {
            p.name: hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(d.glob("verdict-*.json"))
        }

    digests_before = _receipt_digests(vdir_a)
    rc, data, out = _run_aggregate(
        pr_gate,
        plan_a,
        vdir_a,
        case_a / "out-auth.json",
        _prov_args(auth_manifest_path),
    )
    if rc != 0 or data.get("class") != "PASS" or data.get("merge_eligible") is not True:
        fail(f"aggregate Case A (all green + authorized producer) failed: rc={rc} data={data}\n{out}")

    # Missing provenance flags must fail closed (20 / POLICY_REFUSAL, merge_eligible=false)
    for label, p_args in (
        ("neither provenance flag", []),
        ("only --producer-manifest", ["--producer-manifest", str(auth_manifest_path)]),
        ("only --expected-producer-json", ["--expected-producer-json", json.dumps(expected_producer)]),
    ):
        rc_m, data_m, out_m = _run_aggregate(
            pr_gate,
            plan_a,
            vdir_a,
            case_a / f"out-missing-{label.replace(' ', '_')}.json",
            p_args,
        )
        if rc_m != 20 or data_m.get("class") != "POLICY_REFUSAL" or data_m.get("merge_eligible") is not False:
            fail(
                f"aggregate missing provenance ({label}) expected 20/POLICY_REFUSAL/merge_eligible=false, "
                f"got rc={rc_m} class={data_m.get('class')} merge_eligible={data_m.get('merge_eligible')}\n{out_m}"
            )
        if not any(c["id"] == "gate:producer-provenance-missing" for c in data_m.get("checks", [])):
            fail(f"aggregate missing provenance ({label}) missing gate:producer-provenance-missing: {data_m}")

    rc_u, data_u, out_u = _run_aggregate(
        pr_gate,
        plan_a,
        vdir_a,
        case_a / "out-unauth.json",
        _prov_args(unauth_manifest_path),
    )
    digests_after = _receipt_digests(vdir_a)
    if digests_before != digests_after:
        fail("F4 invariant violated: receipt bytes changed between provenance runs")
    if rc_u == 0 or data_u.get("class") != "POLICY_REFUSAL" or data_u.get("merge_eligible") is not False:
        fail(f"aggregate Case G (F4 unauthorized producer) did not refuse: rc={rc_u} data={data_u}\n{out_u}")
    if not any("producer-unauthorized-contracts-linux" in c["id"] for c in data_u.get("checks", [])):
        fail(f"aggregate Case G missing producer-unauthorized check id: {data_u}")

    # Case B: missing contracts-macos -> 30 (CI_OUTAGE)
    case_b = work_dir / "agg-b"
    _write_json(case_b / "plan.json", _make_plan())
    for lane in ("plan-policy", "contracts-linux"):
        _write_json(case_b / "verdicts" / f"verdict-{lane}.json", _make_verdict(lane))
    m_b = _write_manifest(case_b / "verdicts", case_b / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_b / "plan.json", case_b / "verdicts", case_b / "out.json", _prov_args(m_b)
    )
    if rc != 30 or data.get("class") != "CI_OUTAGE":
        fail(f"aggregate Case B (missing lane) expected 30/CI_OUTAGE, got {rc}/{data.get('class')}")

    # Case C: stale lane pr_head_sha -> 20 (POLICY_REFUSAL)
    case_c = work_dir / "agg-c"
    _write_json(case_c / "plan.json", _make_plan())
    _write_json(case_c / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_c / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", head_sha=STALE_SHA))
    _write_json(case_c / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_c = _write_manifest(case_c / "verdicts", case_c / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_c / "plan.json", case_c / "verdicts", case_c / "out.json", _prov_args(m_c)
    )
    if rc != 20 or data.get("class") != "POLICY_REFUSAL":
        fail(f"aggregate Case C (stale head) expected 20/POLICY_REFUSAL, got {rc}/{data.get('class')}")

    # Case D: drifted lane tested_tree -> 30 (CI_OUTAGE)
    case_d = work_dir / "agg-d"
    _write_json(case_d / "plan.json", _make_plan())
    _write_json(case_d / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_d / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", tree_sha=DRIFT_TREE_SHA))
    _write_json(case_d / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_d = _write_manifest(case_d / "verdicts", case_d / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_d / "plan.json", case_d / "verdicts", case_d / "out.json", _prov_args(m_d)
    )
    if rc != 30 or data.get("class") != "CI_OUTAGE":
        fail(f"aggregate Case D (drifted tree) expected 30/CI_OUTAGE, got {rc}/{data.get('class')}")

    # Case E: merge_eligible: false -> 20 (POLICY_REFUSAL)
    case_e = work_dir / "agg-e"
    _write_json(case_e / "plan.json", _make_plan())
    _write_json(case_e / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_e / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", merge_eligible=False))
    _write_json(case_e / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_e = _write_manifest(case_e / "verdicts", case_e / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_e / "plan.json", case_e / "verdicts", case_e / "out.json", _prov_args(m_e)
    )
    if rc != 20 or data.get("class") != "POLICY_REFUSAL":
        fail(f"aggregate Case E (merge_eligible=false) expected 20/POLICY_REFUSAL, got {rc}/{data.get('class')}")

    # Case F: mixed PRODUCT_DEFECT + missing contracts-macos -> 10 naming both
    case_f = work_dir / "agg-f"
    _write_json(case_f / "plan.json", _make_plan())
    _write_json(case_f / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_f / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", verdict_class="PRODUCT_DEFECT"))
    m_f = _write_manifest(case_f / "verdicts", case_f / "producer.json")
    rc, data, out = _run_aggregate(
        pr_gate, case_f / "plan.json", case_f / "verdicts", case_f / "out.json", _prov_args(m_f)
    )
    if rc != 10 or data.get("class") != "PRODUCT_DEFECT":
        fail(f"aggregate Case F (mixed 10+30) expected 10/PRODUCT_DEFECT, got {rc}/{data.get('class')}")
    check_ids = [c["id"] for c in data.get("checks", [])]
    if "gate:missing-contracts-macos" not in check_ids:
        fail(f"aggregate Case F did not preserve missing-contracts-macos outage: {check_ids}")
    if "PRODUCT_DEFECT" not in out or "missing-contracts-macos" not in out:
        fail(f"aggregate Case F summary must name both PRODUCT_DEFECT and missing-contracts-macos:\n{out}")


def main() -> int:
    parser = argparse.ArgumentParser(prog="ci/contracts/cc4_merge_evidence.py")
    parser.add_argument("--repo", default=".")
    args = parser.parse_args()
    repo = Path(args.repo).resolve()

    with tempfile.TemporaryDirectory(prefix="fm-cc4-") as tmp:
        work_dir = Path(tmp)
        check_live_pr_merge(repo, work_dir)
        check_workflow_yaml_if_present(repo)
        check_aggregate_fault_matrix(repo, work_dir)

    print("CC4 PASS: live fm-pr-merge refusal, workflow check, aggregate fault matrix, and F4 provenance verified")
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main())
