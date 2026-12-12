#!/usr/bin/env python3
"""Run one independent exact-head review for bin/fm-pr-auto-review.py, or a standalone DoD assessment.

Lane argv: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model>
Standalone: fm-review-runner.py --dod <ID> (--target <commit-or-tree> | --artifact <plain-text-path>)
  [--repo <root>] [--base <ref>] [--model <m>] [--author-families <csv>] [--evidence-dir <dir>]
  [--review-dir <dir>] [--scope home|repo] [--registry <path>] [--override-reason <text>]
  [--pr-url <url>] [--v3-evidence-receipt-sha <sha>] [--round <n>] [--repair-lane]

The runner is the tracked path a home opts into through FM_REVIEW_RUNNER or config/review-runner; the lane
never runs it unasked. FM_HOME names the home and FM_CONFIG_OVERRIDE its config directory. The reader's
harness and effort come from the model's entry in config/crew-dispatch.json's "Isolated independent quality
review" rule; a missing rule, model or tracked skill exits 2 before anything launches.

The read runs in a fresh scratch directory outside the home, under TMPDIR or /tmp. It holds contract.md (the
adopted Request, Context and Definition Of Done), the diff or non-Git artifact bytes, ci-evidence.md, the
tracked rubric and skills, a clean read-only source tree at exact head for Git targets, and readable task
evidence. Every staged file is written read-only from bytes read once, hashed, and re-hashed after the read;
the artifact copy is hashed again when staged. Only the scratch root stays writable for review.md. The
harness starts there in a new session with an allow-listed environment and fixed tools, with no subagent,
web or other-model tool.

A skill receipt is checked once the harness exits: staged files must still hash to what the runner wrote,
and the session record must show assess-done-and-grade loaded from the staged copy. Without it no report is
kept and the runner exits 3. With it the runner prints `skill-receipt-sha256: <sha>` and one `served-model:`
line per main-chain model, keeps session-record.jsonl beside the report, and exits with the harness status.

Standalone assessment resolves the registered ID, re-reads the immutable contract and its criteria, and
re-hashes the Git tree or artifact bytes. Review of one candidate (registered contract plus exact tree and
merge-base, or artifact digest) takes a blocking per-candidate lock; after acquiring it the runner
revalidates the assessment ledger and the PR review records, and a peer read's claim, before launching, so
an unchanged candidate is read once and reused evidence is never recorded as a new grade. Non-Git artifacts
bind only their staged digest in a namespace that can never authorize a PR merge. A run past
FM_REVIEW_RUNNER_TIMEOUT seconds exits 124; unset runs unbounded.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))
import fm_review_artifact as review_artifact
import fm_review_policy as review_policy
import fm_review_staging as review_staging

REPO = BIN.parent
SKILL = review_staging.SKILL
DOD_REGISTRY = BIN / "fm-dod-registry.py"
EMPTY_TREE_SHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
TOOLS = review_staging.TOOLS
SHELL_TOOLS = review_staging.SHELL_TOOLS
# Keep protected-class list aligned with bin/fm-pr-auto-review.py (fm-correct-lint.py):
# destructive, irreversible, security-sensitive
HEX_SHA = review_staging.HEX_SHA
TASK_ID = review_staging.TASK_ID
HARNESSES = review_staging.HARNESSES
Refused = review_staging.Refused
read_jsonl = review_staging.read_jsonl
served_name = review_staging.served_name
served_models = review_staging.served_models
same_path = review_staging.same_path
scratch_root = review_staging.scratch_root
clean_env = review_staging.clean_env
report_format = review_staging.report_format
prompt = review_staging.prompt
stage = review_staging.stage
changed = review_staging.changed
remove = review_staging.remove
launch = review_staging.launch


def load_lane():
    spec = importlib.util.spec_from_file_location("fm_pr_auto_review", BIN / "fm-pr-auto-review.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def reader_entry(lane, home, model):
    """The reader rule's entry for model: its harness and effort."""
    try:
        rules = json.loads((home.config / "crew-dispatch.json").read_text(encoding="utf-8")).get("rules", [])
    except (OSError, ValueError, AttributeError):
        raise Refused("config/crew-dispatch.json is unreadable")
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith(lane.RULE_PREFIX)]
    if len(matching) != 1:
        raise Refused(f"config/crew-dispatch.json has {len(matching)} rules for '{lane.RULE_PREFIX}', not exactly one")
    for tier in ("use", "fallback"):
        for entry in matching[0].get(tier) or []:
            if isinstance(entry, dict) and entry.get("model") == model:
                return entry
    raise Refused(f"the review rule names no entry for {model}")


def task_from_review_dir(review_dir):
    return review_staging.task_from_review_dir(review_dir)


def review(argv):
    review_dir, url, head, diff, repo_root, model = argv
    review_dir = Path(review_dir)
    lane = load_lane()
    home = lane.Home()
    entry = reader_entry(lane, home, model)
    task = task_from_review_dir(review_dir)
    worktree = (lane.read_meta(home, task) or {}).get("worktree", "") if task else ""
    res = review_staging.stage_and_run_isolated_review(
        review_dir, url, head, diff, repo_root, model, str(entry.get("harness", "")),
        str(entry.get("effort") or ""), home, worktree=worktree,
    )
    if res.get("error"):
        print(res["error"], file=sys.stderr)
        return res["rc"]
    print(f"fm-review-runner: skill receipt: {res['record']}, kept as {res['receipt_path']} (sha256={res['receipt_sha']})", file=sys.stderr)
    print(f"skill-receipt-sha256: {res['receipt_sha']}")
    for model_name in res["served_models"]:
        print(f"served-model: {model_name}")
    return res["rc"]


def _git_out(repo_root, *args):
    return subprocess.run(
        ["git", "-C", str(repo_root), *args],
        capture_output=True, text=True, check=False,
        env={**clean_env(), "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull},
    )


def _select_standalone_model(lane, home, requested_model, author_families):
    excluded = {f.strip().lower() for f in author_families if f.strip()}
    if requested_model:
        entry = reader_entry(lane, home, requested_model)
        rfam = lane.family(requested_model)
        if rfam == "unknown":
            raise Refused(f"reader model {requested_model} has unknown family")
        if excluded and "unknown" not in excluded and len(excluded) == 1 and rfam in excluded:
            raise Refused(f"reader model {requested_model} ({rfam}) shares the sole author family ({next(iter(excluded))})")
        return requested_model, entry
    tiers, why = lane.candidate_models(home)
    if not tiers:
        raise Refused(why or "no candidate review models configured")
    for models in tiers:
        for cand in models:
            rfam = lane.family(cand)
            if rfam == "unknown" or rfam in excluded:
                continue
            try:
                entry = reader_entry(lane, home, cand)
            except Refused:
                continue
            if str(entry.get("harness", "")) in HARNESSES:
                return cand, entry
    raise Refused(f"no cross-family review model available outside {sorted(excluded)}")


def _parse_standalone_report(report_path, target_sha, criteria_manifest, assumption_ids):
    """Return (verdict, criteria_grades, assumption_grades, fingerprints)."""
    return review_policy.parse_standalone_report(report_path, target_sha, criteria_manifest, assumption_ids)


def standalone_review(argv):
    parser = argparse.ArgumentParser(prog="fm-review-runner.py --dod", description="Standalone isolated DoD assessment runner.")
    parser.add_argument("--dod", required=True, help="Registered DOD-ID to resolve and verify.")
    parser.add_argument("--target", default="", help="Commit SHA, ref, or Git tree SHA to assess.")
    parser.add_argument("--artifact", default="", help="Durable non-Git plain-text deliverable to assess instead of --target.")
    parser.add_argument("--repo", default=os.getcwd(), help="Repository root holding --target (not needed for --artifact).")
    parser.add_argument("--base", default="", help="Optional base commit/ref for diff generation.")
    parser.add_argument("--model", default="", help="Optional explicit reader model from config/crew-dispatch.json.")
    parser.add_argument("--author-families", default="", help="Comma-separated author model families for cross-family enforcement.")
    parser.add_argument("--evidence-dir", default="", help="Optional directory of extra verification artifacts to stage.")
    parser.add_argument("--review-dir", default="", help="Optional durable directory to retain review.md and session-record.jsonl.")
    parser.add_argument("--scope", choices=("home", "repo"), default="home")
    parser.add_argument("--registry", default="", help="Optional explicit dod-registry.jsonl path.")
    parser.add_argument("--override-reason", default="", help="Optional human override reason (triggers regression fixture serialization).")
    parser.add_argument("--pr-url", default="", help="Optional PR URL if associated with a PR.")
    parser.add_argument("--v3-evidence-receipt-sha", default="", help="Optional v3 evidence receipt sha256.")
    parser.add_argument("--round", type=int, default=1)
    parser.add_argument("--repair-lane", action="store_true", help="Repair-lane exemption for gate-removal work.")
    args = parser.parse_args(argv)

    if args.repair_lane:
        print(f"fm-review-runner: repair-lane exemption active for {args.dod}; isolated LLM review skipped")
        return 0
    if bool(args.target) == bool(args.artifact):
        raise Refused("supply exactly one of --target (Git) or --artifact (non-Git plain text)")
    if args.artifact and args.pr_url:
        raise Refused("--artifact is artifact-only evidence and cannot bind a PR URL")

    author_fams = [f.strip().lower() for f in args.author_families.split(",") if f.strip()]
    if not author_fams:
        raise Refused("--author-families is required for standalone isolated review to enforce cross-family independence")

    repo_root = Path(args.repo).resolve()
    if not repo_root.is_dir():
        raise Refused(f"--repo does not exist: {repo_root}")

    reg_cmd = [sys.executable, str(DOD_REGISTRY), "resolve", args.dod, "--scope", args.scope, "--json"]
    if args.scope == "repo":
        reg_cmd.extend(["--repo-root", str(repo_root)])
    if args.registry:
        reg_cmd.extend(["--registry", args.registry])
    resolved = subprocess.run(reg_cmd, capture_output=True, text=True, check=False)
    try:
        res_data = json.loads(resolved.stdout)
    except ValueError:
        res_data = {"ok": False, "code": "REGISTRY_ERROR", "message": (resolved.stderr or resolved.stdout).strip()}
    if resolved.returncode != 0 or res_data.get("ok") is not True:
        code = res_data.get("code", "REGISTRY_ERROR")
        msg = res_data.get("message", f"cannot resolve {args.dod}")
        raise Refused(f"{code}: {msg}")

    record = res_data["record"]
    contract_path = Path(record.get("resolved_contract_path") or record["contract_path"])
    contract_sha = record["contract_sha256"]
    criteria_manifest = record.get("criteria_manifest") or []
    assumptions = record.get("assumptions") or []

    kind, merge_base_sha, commit_sha, tree_sha, artifact_sha = "", "", "", "", ""
    if args.artifact:
        artifact_bytes, artifact_sha = review_artifact.read_artifact(args.artifact)
        kind, head_token = "artifact", artifact_sha
        diff_text = f"# no Git changes; non-Git artifact sha256={artifact_sha}\n"
    else:
        obj_type = _git_out(repo_root, "cat-file", "-t", args.target)
        if obj_type.returncode != 0:
            raise Refused(f"target '{args.target}' is not a valid Git object in {repo_root}")
        kind = obj_type.stdout.strip()
        if kind == "commit":
            commit_sha = _git_out(repo_root, "rev-parse", "--verify", f"{args.target}^{{commit}}").stdout.strip()
            tree_sha = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^{{tree}}").stdout.strip()
            head_token = commit_sha
            base_ref = args.base
            if not base_ref:
                for cand_ref in ("origin/main", "main", "origin/master", "master"):
                    probe = _git_out(repo_root, "rev-parse", "--verify", f"{cand_ref}^{{commit}}")
                    if probe.returncode == 0 and probe.stdout.strip() != commit_sha:
                        base_ref = cand_ref
                        break
            if base_ref:
                mb_proc = _git_out(repo_root, "merge-base", base_ref, commit_sha)
                if mb_proc.returncode != 0 or not mb_proc.stdout.strip():
                    raise Refused(f"cannot compute merge-base between --base {base_ref} and {commit_sha[:12]}")
                merge_base_sha = mb_proc.stdout.strip()
                diff_proc = _git_out(repo_root, "diff", merge_base_sha, commit_sha, "--")
            else:
                parent_proc = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^")
                if parent_proc.returncode == 0:
                    grandparent = _git_out(repo_root, "rev-parse", "--verify", f"{commit_sha}^^")
                    if grandparent.returncode == 0:
                        raise Refused("--base is required for multi-commit history so the review diff covers the full change range")
                    merge_base_sha = parent_proc.stdout.strip()
                    diff_proc = _git_out(repo_root, "diff", merge_base_sha, commit_sha, "--")
                else:
                    diff_proc = _git_out(repo_root, "show", "--format=", "--patch", commit_sha)
            diff_text = diff_proc.stdout if diff_proc.returncode == 0 and diff_proc.stdout.strip() else "# no file changes\n"
        elif kind == "tree":
            tree_sha = _git_out(repo_root, "rev-parse", "--verify", f"{args.target}^{{tree}}").stdout.strip()
            head_token = tree_sha
            diff_proc = _git_out(repo_root, "diff", EMPTY_TREE_SHA1, tree_sha)
            diff_text = diff_proc.stdout if diff_proc.returncode == 0 and diff_proc.stdout.strip() else "# no file changes\n"
        else:
            raise Refused(f"target '{args.target}' resolved to unsupported Git type '{kind}' (expected commit or tree)")

    lane = load_lane()
    home = lane.Home()
    candidate = review_artifact.candidate_key(contract_sha, tree_sha, merge_base_sha, artifact_sha)
    with review_artifact.candidate_lock(home, candidate) as (claim_path, acquired):
        if not acquired:
            raise Refused("the candidate review lock did not become available")
        reused = review_artifact.revalidate_standalone(
            home, dod_id=args.dod, contract_sha256=contract_sha, commit_sha=commit_sha, tree_sha=tree_sha,
            base_sha=merge_base_sha, artifact_sha256=artifact_sha, criteria_manifest=criteria_manifest,
            assumption_ids=assumptions, author_families=author_fams, claim_path=claim_path,
            task_id=(record.get("work_ref") or {}).get("task_id", ""),
        )
        payload = reused.get("registry")
        if payload:
            print(f"dod-id: {args.dod}")
            print(f"contract-sha256: {contract_sha}")
            print("verdict: PASS")
            print(f"artifact-sha256: {artifact_sha}" if artifact_sha else f"surface-tree-sha: {tree_sha}")
            print(f"reused: dod-registry assessment at {payload.get('assessed_at', '')}")
            print(f"skill-receipt-sha256: {payload.get('skill_receipt_sha256', '')}")
            print(f"report-path: {payload.get('report_path', '')}")
            print(f"served-model: {payload.get('reader_model', '')}")
            return 0
        evidence = reused.get("evidence")
        if args.review_dir:
            review_dir = Path(args.review_dir).resolve()
            review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        else:
            review_dir = (home.data / "dod" / "reviews" / f"{args.dod}-{head_token[:12]}-{os.getpid()}").resolve()
            review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        if evidence:
            rc, served_list, receipt_sha = 0, [evidence["reader_model"]], evidence["skill_receipt_sha256"]
            verdict, c_grades, a_grades = "PASS", evidence["criteria_grades"], evidence["assumption_grades"]
            shutil.copyfile(evidence["report_path"], review_dir / "review.md")
            shutil.copyfile(evidence["session_record_path"], review_dir / "session-record.jsonl")
            fingerprints, report_dest, diff_path = [], review_dir / "review.md", ""
            print("fm-review-runner: reused a verified isolated PASS of this exact candidate; no reviewer launched", file=sys.stderr)
        else:
            model_id, entry = _select_standalone_model(lane, home, args.model, author_fams)
            harness_name = str(entry.get("harness", ""))
            shutil.copyfile(contract_path, review_dir / "contract.md")
            (review_dir / "pr.diff").write_text(diff_text, encoding="utf-8")
            if artifact_sha:
                (review_dir / "ci-evidence.md").write_text("\n".join([
                    f"# Standalone non-Git artifact: {args.dod}", f"- Artifact SHA-256: {artifact_sha}",
                    f"- Registered Contract SHA-256: {contract_sha}", f"- Author Families: {', '.join(author_fams)}",
                    "- No Git commit, tree or PR applies; artifact evidence can never authorize a PR merge.", "",
                ]), encoding="utf-8")
                review_artifact.stage_artifact(review_dir, artifact_bytes, artifact_sha)
            else:
                (review_dir / "ci-evidence.md").write_text("\n".join([
                    f"# Standalone verification target: {args.dod}", f"- Repo: {repo_root}",
                    f"- Commit SHA: {commit_sha or '(tree-only target)'}", f"- Merge Base SHA: {merge_base_sha or '(root/tree target)'}",
                    f"- Surface Tree SHA: {tree_sha}", f"- Author Families: {', '.join(author_fams)}",
                    f"- Registered Contract SHA-256: {contract_sha}", "",
                ]), encoding="utf-8")
            if args.evidence_dir:
                ev_src = Path(args.evidence_dir).resolve()
                if not ev_src.is_dir():
                    raise Refused(f"--evidence-dir does not exist: {ev_src}")
                ev_dst = review_dir / "evidence"
                if ev_dst.exists():
                    shutil.rmtree(ev_dst)
                shutil.copytree(ev_src, ev_dst)
            res = review_staging.stage_and_run_isolated_review(
                review_dir, f"standalone:{args.dod}", head_token, "pr.diff", str(repo_root),
                model_id, harness_name, str(entry.get("effort") or ""), home,
                criteria_manifest=criteria_manifest, artifact_name="artifact.txt" if artifact_sha else "",
            )
            if res.get("error"):
                print(res["error"], file=sys.stderr)
                return res["rc"]
            rc, receipt_sha, served_list = res["rc"], res["receipt_sha"], res["served_models"]
            if artifact_sha and res["staged"].get("artifact.txt") != artifact_sha:
                print("fm-review-runner: staged artifact digest changed after staging", file=sys.stderr)
                return 3
            if not served_list:
                print("fm-review-runner: no served-model found in session record", file=sys.stderr)
                return 3
            if not res["report_path"]:
                print("fm-review-runner: reader produced no review.md", file=sys.stderr)
                return 3
            report_dest, diff_path = Path(res["report_path"]), str(review_dir / "pr.diff")
            verdict, c_grades, a_grades, fingerprints = _parse_standalone_report(
                report_dest, head_token, criteria_manifest, assumptions
            )
            if verdict == "PASS" and author_fams and len(set(author_fams) - {"unknown"}) == 1:
                sole_author = next(iter(set(author_fams) - {"unknown"}))
                if all(lane.family(sm) == sole_author for sm in served_list):
                    print(f"fm-review-runner: served model(s) {served_list} match sole author family {sole_author}", file=sys.stderr)
                    return 3
        rec_cmd = [
            sys.executable, str(DOD_REGISTRY), "record-outcome",
            "--dod-id", args.dod, "--verdict", verdict,
            "--repo", (record.get("work_ref") or {}).get("repo") or repo_root.name,
            "--reader-model", served_list[0], "--author-families", ",".join(author_fams),
            "--isolated", "--skill-receipt-sha256", receipt_sha, "--round", str(args.round),
            "--criteria-grades", json.dumps(c_grades, separators=(",", ":")),
            "--assumption-grades", json.dumps(a_grades, separators=(",", ":")),
            "--failure-fingerprints", json.dumps(fingerprints, separators=(",", ":")),
            "--report-path", str(report_dest), "--diff-path", diff_path,
            "--scope", args.scope, "--json",
        ]
        if artifact_sha:
            rec_cmd.extend(["--artifact-sha256", artifact_sha])
        else:
            rec_cmd.extend(["--commit-sha", commit_sha, "--surface-tree-sha", tree_sha])
            if merge_base_sha:
                rec_cmd.extend(["--base-sha", merge_base_sha])
        if args.scope == "repo":
            rec_cmd.extend(["--repo-root", str(repo_root)])
        if args.registry:
            rec_cmd.extend(["--registry", args.registry])
        if args.pr_url:
            rec_cmd.extend(["--pr-url", args.pr_url])
        if args.v3_evidence_receipt_sha:
            rec_cmd.extend(["--v3-evidence-receipt-sha", args.v3_evidence_receipt_sha])
        if args.override_reason:
            rec_cmd.extend(["--override-reason", args.override_reason])
        rec_proc = subprocess.run(rec_cmd, capture_output=True, text=True, check=False)
        if rec_proc.returncode != 0:
            print(f"fm-review-runner: failed to record assessed outcome: {(rec_proc.stderr or rec_proc.stdout).strip()}", file=sys.stderr)
            return 1
        rec_row = json.loads(rec_proc.stdout).get("record") or {}
        print(f"dod-id: {args.dod}")
        print(f"contract-sha256: {contract_sha}")
        print(f"artifact-sha256: {artifact_sha}" if artifact_sha else f"surface-tree-sha: {tree_sha}")
        print(f"verdict: {verdict}")
        print(f"skill-receipt-sha256: {receipt_sha}")
        for sm in served_list:
            print(f"served-model: {sm}")
        print(f"report-path: {report_dest}")
        if rec_row.get("regression_fixture_path"):
            print(f"regression-fixture-path: {rec_row['regression_fixture_path']}")
        return rc if verdict == "PASS" else (rc if rc != 0 else 1)


def main(argv):
    if len(argv) >= 2 and argv[1].startswith("--"):
        try:
            return standalone_review(argv[1:])
        except Refused as exc:
            print(f"fm-review-runner: {exc}", file=sys.stderr)
            return 2
    if len(argv) != 7:
        print("usage: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model> | --dod <DOD-ID> --target <sha> ...", file=sys.stderr)
        return 2
    try:
        return review(argv[1:])
    except Refused as exc:
        print(f"fm-review-runner: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
