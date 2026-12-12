#!/usr/bin/python3 -IB
"""Run one independent exact-head review for bin/fm-pr-auto-review.py in a clean scratch directory.

Usage, the lane's argv: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model>
Standalone non-PR mode: fm-review-runner.py --dod <DOD-ID> --target <commit-or-tree-sha>
  [--repo <repo-root>] [--base <ref>] [--model <model>] [--author-families <csv>]
  [--evidence-dir <dir>] [--review-dir <dir>] [--scope home|repo] [--registry <path>]
  [--override-reason <text>] [--pr-url <url>] [--v3-evidence-receipt-sha <sha>]
  [--round <n>] [--repair-lane]

This is the tracked runner a home opts in to by naming its absolute path in FM_REVIEW_RUNNER or
config/review-runner; the lane never runs it unasked. FM_HOME names the home, and FM_CONFIG_OVERRIDE its config directory, as the lane passes them.

The reader's harness and effort come from the model's entry in the one rule of config/crew-dispatch.json
whose `when` starts with "Isolated independent quality review", its `use` entries and then its `fallback`
entries. Only the harnesses in HARNESSES run a read: any other harness, a model the rule does not name, or a
missing tracked skill or rubric exits 2 before anything launches, and the lane then asks its next model.

The read runs in a fresh scratch directory outside the home directory, under TMPDIR or else /tmp, since
Claude reads a parent directory's .claude/ as project instructions. It holds contract.md, the diff, ci-evidence.md,
closure-diff.patch when the pack has one, review-rubric.md (docs/review-rubric.md), report-format.md,
the tracked skills/assess-done-and-grade staged at .claude/skills/assess-done-and-grade with its sibling
.claude/skills/define-done-and-grading/OPERATIONAL-BOUNDARIES.md, so the skill's relative link resolves,
source/ (a clean read-only tree export of exact <head> when reachable in <repo-root> or the task worktree),
and any readable task evidence (records.md or report.md from data/<task>/ under FM_HOME or the review pack).
report-format.md is the exact report shape the lane accepts, listing the Definition Of Done ids from the
pack's dod-items.txt. Every staged file is written read-only from the bytes read once from the pack and the
tracked checkout, the staged directories and source/ tree are read-only, and the runner keeps each file's sha256;
only the scratch root stays writable, for review.md. The harness starts there in a new session with an allow-listed
environment (no GIT_* variable, no proxy setting that carries user:password@, and no credential the harness
does not read from its own login), a fixed tool list with no subagent, web or other-model tool, and never
with --add-dir:
  claude: launched through fm_claude_launcher_select (config/claude-launcher) in print mode with
          --setting-sources project,local, so no user-level skill, setting, rule or CLAUDE.md loads, and a
          --session-id this runner chooses, so its session record is <claude config>/projects/*/<id>.jsonl.
  omp:    print mode with --session-dir in this runner's temporary directory, .omp/fm-no-helpers-overlay.yml,
          an overlay that empties the model's fallback chain, no extensions, rules or context files, and
          --skills assess-done-and-grade; omp finds the staged copy through its .claude/skills discovery.
When FM_REVIEW_RUNNER_TIMEOUT is set to a positive number of seconds, a run past it is killed and exits 124; unset runs unbounded.

Skill receipt, checked before anything else once the harness exits: every staged file must still hash to the
bytes the runner wrote, the reader must have loaded assess-done-and-grade through the harness's skill
mechanism (claude's Skill tool, omp's read of skill://assess-done-and-grade), and the session record must show
every such load resolved to the staged copy. A changed or removed staged file, or a load of any other copy
such as a user-level one, is no receipt. The hashes are taken once the harness exits, so a file changed and
restored mid-read is not seen; the read-only modes make that a deliberate act. Without a receipt the runner
keeps no report and exits 3, so the lane burns the model and nothing is recorded, a FAIL included.
With a receipt, the runner prints `skill-receipt-sha256: <sha256>` for the kept session record and one
`served-model: <model>` line on stdout for each model that served
any main-chain assistant entry of the session record, ignoring the harness's own `<synthetic>` entries
whatever provider they carry; an entry with no model, or a record line that is not a JSON object (a
cut-off write included), leaves the models unknown and prints no served-model line. It copies the reader's review.md to
<review-dir>/review.md and exits with the harness's status. Whenever a session record
exists it is kept as <review-dir>/session-record.jsonl, so the receipt can be checked again. The harness's own output
goes to stderr, never stdout, so it cannot print a served-model or skill-receipt-sha256 line.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))
import fm_review_policy as review_policy
import fm_review_staging as review_staging
from fm_review_staging import (
    HARNESSES, HEX_SHA, Refused, SHELL_TOOLS, SKILL, TASK_ID, TOOLS, changed,
    clean_env, launch, prompt, read_jsonl, remove, report_format, same_path,
    scratch_root, served_models, served_name, stage,
)

REPO = BIN.parent
DOD_REGISTRY = BIN / "fm-dod-registry.py"
EMPTY_TREE_SHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
# Keep protected-class list aligned with bin/fm-pr-auto-review.py (fm-correct-lint.py):
# destructive, irreversible, security-sensitive


_GUARD_READINESS_MODULE = []


def _load_guard_readiness_module(home_dir=None):
    if _GUARD_READINESS_MODULE:
        return _GUARD_READINESS_MODULE[0]
    fm_home = os.environ.get("FM_HOME", "").strip()
    cands = [Path(p) / "bin" / "fm-guard-readiness.py" for p in (home_dir, fm_home) if p] + [BIN / "fm-guard-readiness.py"]
    for cand in cands:
        if cand.is_file() and not cand.is_symlink():
            spec = importlib.util.spec_from_file_location("fm_guard_readiness_runner", str(cand))
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                _GUARD_READINESS_MODULE.append(mod)
                return mod
    return None


def _verify_runner_caller_and_handoff():
    fmgr = _load_guard_readiness_module()
    if fmgr is None:
        raise Refused("fm-guard-readiness.py missing; cannot authenticate supervisor caller")
    err = fmgr.verify_runner_caller_and_handoff(
        __file__, home_hint=os.environ.get("FM_HOME") or None, state_dir_hint=os.environ.get("FM_STATE_OVERRIDE") or None,
    )
    if err:
        raise Refused(err)


def check_runner_readiness(home, repo_root, head, base="", task="", repair_lane=False):
    fmgr = _load_guard_readiness_module(home.home if home is not None else None)
    if fmgr is None:
        raise Refused("fm-guard-readiness.py missing; cannot verify design-gate readiness")
    err = fmgr.check_runner_worktree_readiness(home, repo_root, head, base=base, task=task, repair_lane=repair_lane)
    if err:
        raise Refused(err)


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
    req_base = ""
    req_file = review_dir.parent / (review_dir.name + ".run") / "request.json"
    if req_file.is_file():
        try:
            req_base = str(json.loads(req_file.read_text(encoding="utf-8")).get("base") or "")
        except (OSError, ValueError):
            req_base = ""
    check_runner_readiness(home, worktree if (worktree and os.path.isdir(worktree)) else repo_root, head, base=req_base, task=task or "")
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
        ["/usr/bin/git", "--no-replace-objects", "-c", "core.useReplaceRefs=false", "-C", str(repo_root), *args],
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
    parser.add_argument("--target", required=True, help="Commit SHA, ref, or Git tree SHA to assess.")
    parser.add_argument("--repo", default=os.getcwd(), help="Git repository root holding --target.")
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
        repo_rl = Path(args.repo).resolve()
        if repo_rl.is_dir() and _git_out(repo_rl, "cat-file", "-t", args.target).stdout.strip() == "commit":
            c_rl = _git_out(repo_rl, "rev-parse", "--verify", f"{args.target}^{{commit}}").stdout.strip()
            check_runner_readiness(load_lane().Home(), str(repo_rl), c_rl, base=args.base, repair_lane=True)
        print(f"fm-review-runner: repair-lane exemption active for {args.dod}; isolated LLM review skipped")
        return 0

    author_fams = [f.strip().lower() for f in args.author_families.split(",") if f.strip()]
    if not author_fams:
        raise Refused("--author-families is required for standalone isolated review to enforce cross-family independence")

    repo_root = Path(args.repo).resolve()
    if not repo_root.is_dir():
        raise Refused(f"--repo does not exist: {repo_root}")

    reg_cmd = [sys.executable, str(DOD_REGISTRY), "resolve", args.dod, "--scope", args.scope, "--json"]
    for flag, val in (("--repo-root", str(repo_root) if args.scope == "repo" else ""), ("--registry", args.registry)):
        if val:
            reg_cmd.extend([flag, val])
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

    obj_type = _git_out(repo_root, "cat-file", "-t", args.target)
    if obj_type.returncode != 0:
        raise Refused(f"target '{args.target}' is not a valid Git object in {repo_root}")
    kind = obj_type.stdout.strip()
    merge_base_sha = ""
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
        commit_sha = ""
        tree_sha = _git_out(repo_root, "rev-parse", "--verify", f"{args.target}^{{tree}}").stdout.strip()
        head_token = tree_sha
        diff_proc = _git_out(repo_root, "diff", EMPTY_TREE_SHA1, tree_sha)
        diff_text = diff_proc.stdout if diff_proc.returncode == 0 and diff_proc.stdout.strip() else "# no file changes\n"
    else:
        raise Refused(f"target '{args.target}' resolved to unsupported Git type '{kind}' (expected commit or tree)")

    lane = load_lane()
    home = lane.Home()
    if kind == "commit":
        check_runner_readiness(home, str(repo_root), commit_sha, base=merge_base_sha or args.base)
    model_id, entry = _select_standalone_model(lane, home, args.model, author_fams)
    harness_name = str(entry.get("harness", ""))

    review_dir = Path(args.review_dir).resolve() if args.review_dir else (home.data / "dod" / "reviews" / f"{args.dod}-{head_token[:12]}-{os.getpid()}").resolve()
    review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

    shutil.copyfile(contract_path, review_dir / "contract.md")
    (review_dir / "pr.diff").write_text(diff_text, encoding="utf-8")
    (review_dir / "ci-evidence.md").write_text(
        "\n".join([
            f"# Standalone verification target: {args.dod}",
            f"- Repo: {repo_root}",
            f"- Commit SHA: {commit_sha or '(tree-only target)'}",
            f"- Merge Base SHA: {merge_base_sha or '(root/tree target)'}",
            f"- Surface Tree SHA: {tree_sha}",
            f"- Author Families: {', '.join(author_fams)}",
            f"- Registered Contract SHA-256: {contract_sha}",
            "",
        ]),
        encoding="utf-8",
    )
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
        criteria_manifest=criteria_manifest,
    )
    if res.get("error"):
        print(res["error"], file=sys.stderr)
        return res["rc"]
    rc = res["rc"]
    receipt_sha = res["receipt_sha"]
    served_list = res["served_models"]
    if not served_list:
        print("fm-review-runner: no served-model found in session record", file=sys.stderr)
        return 3
    if not res["report_path"]:
        print("fm-review-runner: reader produced no review.md", file=sys.stderr)
        return 3
    report_dest = Path(res["report_path"])

    verdict, c_grades, a_grades, fingerprints = _parse_standalone_report(
        report_dest, head_token, criteria_manifest, assumptions
    )
    # Re-check served model cross-family independence before recording a PASS.
    if verdict == "PASS" and author_fams and len(set(author_fams) - {"unknown"}) == 1:
        sole_author = next(iter(set(author_fams) - {"unknown"}))
        if all(lane.family(sm) == sole_author for sm in served_list):
            print(f"fm-review-runner: served model(s) {served_list} match sole author family {sole_author}", file=sys.stderr)
            return 3

    rec_cmd = [
        sys.executable, str(DOD_REGISTRY), "record-outcome",
        "--dod-id", args.dod, "--verdict", verdict,
        "--repo", (record.get("work_ref") or {}).get("repo") or repo_root.name,
        "--commit-sha", commit_sha, "--surface-tree-sha", tree_sha,
        "--reader-model", served_list[0], "--author-families", ",".join(author_fams),
        "--isolated", "--skill-receipt-sha256", receipt_sha, "--round", str(args.round),
        "--criteria-grades", json.dumps(c_grades, separators=(",", ":")),
        "--assumption-grades", json.dumps(a_grades, separators=(",", ":")),
        "--failure-fingerprints", json.dumps(fingerprints, separators=(",", ":")),
        "--report-path", str(report_dest), "--diff-path", str(review_dir / "pr.diff"),
        "--scope", args.scope, "--json",
    ]
    for flag, val in (
        ("--base-sha", merge_base_sha),
        ("--repo-root", str(repo_root) if args.scope == "repo" else ""),
        ("--registry", args.registry),
        ("--pr-url", args.pr_url),
        ("--v3-evidence-receipt-sha", args.v3_evidence_receipt_sha),
        ("--override-reason", args.override_reason),
    ):
        if val:
            rec_cmd.extend([flag, val])

    rec_proc = subprocess.run(rec_cmd, capture_output=True, text=True, check=False)
    if rec_proc.returncode != 0:
        print(f"fm-review-runner: failed to record assessed outcome: {(rec_proc.stderr or rec_proc.stdout).strip()}", file=sys.stderr)
        return 1
    rec_row = json.loads(rec_proc.stdout).get("record") or {}

    for k, v in (
        ("dod-id", args.dod), ("contract-sha256", contract_sha), ("surface-tree-sha", tree_sha),
        ("verdict", verdict), ("skill-receipt-sha256", receipt_sha),
    ):
        print(f"{k}: {v}")
    for sm in served_list:
        print(f"served-model: {sm}")
    print(f"report-path: {report_dest}")
    if rec_row.get("regression_fixture_path"):
        print(f"regression-fixture-path: {rec_row['regression_fixture_path']}")
    return rc if verdict == "PASS" else (rc if rc != 0 else 1)


def main(argv):
    try:
        _verify_runner_caller_and_handoff()
        if len(argv) >= 2 and argv[1].startswith("--"):
            return standalone_review(argv[1:])
        if len(argv) != 7:
            print("usage: fm-review-runner.py <review-dir> <pr-url> <head> <diff-file> <repo-root> <model> | --dod <DOD-ID> --target <sha> ...", file=sys.stderr)
            return 2
        return review(argv[1:])
    except Refused as exc:
        print(f"fm-review-runner: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
