#!/usr/bin/env python3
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
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))
import fm_review_policy as review_policy
import fm_review_runner_omp_pool as omp_pool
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



def is_antigravity_or_gemini_model(model):
    """Return True when normalized selector routes to Antigravity or Gemini."""
    return omp_pool.is_antigravity_or_gemini_model(model)


def refuse_omp_antigravity_model(harness_name, model):
    """Refuse Antigravity/Gemini models under omp before staging or launching."""
    if harness_name == "omp" and is_antigravity_or_gemini_model(model):
        raise Refused(
            f"error: omp cannot run Antigravity/Gemini model '{model}'; "
            "select --harness agy (or invoke agy -p) instead"
        )


def _should_use_codex_pool(harness_name, model):
    """Enable pooled credential isolation strictly for omp + openai-codex/* models."""
    if harness_name != "omp":
        return False
    norm = str(model or "").strip()
    if "/" not in norm:
        return False
    return norm.split("/", 1)[0].strip().lower() == "openai-codex"


def _cleanup_stale_runner_dirs(root):
    return omp_pool._cleanup_stale_runner_dirs(root)


def validate_omp_profile_name(profile):
    return omp_pool.validate_omp_profile_name(profile)


def resolve_omp_codex_pool_store(env=None):
    return omp_pool.resolve_omp_codex_pool_store(env)


def snapshot_file_readonly(src_path, dest_path):
    return omp_pool.snapshot_file_readonly(src_path, dest_path)


def snapshot_wal_store_pair(db_path, snap_dir):
    return omp_pool.snapshot_wal_store_pair(db_path, snap_dir, snapshot_fn=snapshot_file_readonly)


def query_active_codex_rows(snap_db_path):
    return omp_pool.query_active_codex_rows(snap_db_path)


def read_codex_pool_credentials(db_path, snap_dir):
    return omp_pool.read_codex_pool_credentials(
        db_path, snap_dir, snapshot_pair_fn=snapshot_wal_store_pair, query_fn=query_active_codex_rows
    )


def stage_isolated_codex_agent_dir(attempt_dir, cred):
    return omp_pool.stage_isolated_codex_agent_dir(attempt_dir, cred)


def _extract_structured_error_meta(output, entries):
    return omp_pool._extract_structured_error_meta(output, entries)


def is_codex_model_not_found_error(rc, output, entries):
    return omp_pool.is_codex_model_not_found_error(rc, output, entries)


def _execute_review_once(review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home, worktree="", attempt_dir=None, env_override=None):
    """Run one isolated harness attempt inside attempt_dir and inspect gates before classification."""
    scratch = Path(attempt_dir) / "review"
    scratch.mkdir(mode=0o700)
    harness = HARNESSES[harness_name](home, Path(attempt_dir))
    closure, staged, extras = stage(
        review_dir, diff_name, head, scratch, repo_root=repo_root, home=home,
        worktree=worktree, skill_root=harness.skill_root,
    )
    command, env = harness.command(
        scratch, model, str(effort or ""),
        prompt(harness, url, head, staged["contract.md"], closure,
               has_source="source" in extras, has_records="records.md" in extras,
               has_report="report.md" in extras, has_evidence="evidence" in extras),
    )
    if env_override is not None:
        env.pop("OMP_PROFILE", None)
        env.pop("PI_PROFILE", None)
        env.update(env_override)
    rc, output = launch(command, env, scratch)
    sys.stderr.write(output[-3000:])
    if (altered := changed(scratch, staged)):
        return {"status": "gate_fail", "rc": 3, "error": f"fm-review-runner: no skill receipt: the read changed staged {', '.join(altered)}"}
    record = harness.record(output)
    entries, complete = read_jsonl(record) if record else (None, False)
    receipt_dest = review_dir / "session-record.jsonl"
    if entries is not None:
        shutil.copyfile(record, receipt_dest)
    if rc == 124:
        return {
            "status": "gate_fail",
            "rc": 3 if entries is None else 124,
            "error": (f"fm-review-runner: no skill receipt: no session record for the read by {model}"
                      if entries is None else f"fm-review-runner: timed out (rc=124) for {model}"),
        }
    if entries is not None and (shell_used := harness.shell_calls(entries)):
        return {
            "status": "gate_fail",
            "rc": 3,
            "error": f"fm-review-runner: no skill receipt: read-only reviewer invoked shell tool(s) ({', '.join(shell_used[:5])}); "
                     f"Stage 2 review must grade diff and CI evidence read-only without running test suites ({record})",
        }
    if rc != 0 and is_codex_model_not_found_error(rc, output, entries):
        return {"status": "model_not_found", "rc": rc, "error": ""}
    if entries is None:
        return {"status": "gate_fail", "rc": 3, "error": f"fm-review-runner: no skill receipt: no session record for the read by {model}"}
    paths = harness.loads(entries)
    skill_dir = scratch / harness.skill_root / SKILL
    wanted = skill_dir / "SKILL.md" if harness.loads_file else skill_dir
    foreign = [p for p in paths if not same_path(p, wanted, scratch)]
    if not paths or foreign:
        why = f"the record shows {SKILL} loaded from {foreign[0]}, not the staged copy" if foreign else f"the record shows no {SKILL} load through the harness skill mechanism"
        return {"status": "gate_fail", "rc": 3, "error": f"fm-review-runner: no skill receipt: {why} ({record})"}
    receipt_sha = hashlib.sha256(receipt_dest.read_bytes()).hexdigest()
    served = harness.served(entries) if complete else None
    report_dest = None
    if (scratch / "review.md").is_file():
        report_dest = review_dir / "review.md"
        shutil.copyfile(scratch / "review.md", report_dest)
    return {
        "status": "done",
        "rc": rc,
        "record": str(record),
        "receipt_sha": receipt_sha,
        "receipt_path": str(receipt_dest),
        "served_models": sorted(served) if served else [],
        "report_path": str(report_dest) if report_dest else "",
    }


def run_omp_with_codex_pool(pool_creds, review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home, worktree="", run_dir=None):
    """Bounded retry loop over distinct active openai-codex credentials inside isolated PI_CODING_AGENT_DIR attempts."""
    last_rc = 1
    total = len(pool_creds)
    for attempt_idx, cred in enumerate(pool_creds, start=1):
        for stale_name in ("review.md", "session-record.jsonl"):
            if os.path.lexists(stale_path := review_dir / stale_name):
                stale_path.unlink()
        attempt_dir = Path(run_dir) / f"attempt-{attempt_idx}"
        attempt_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(attempt_dir, 0o700)
        _, env_override = stage_isolated_codex_agent_dir(attempt_dir, cred)
        res = _execute_review_once(
            review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home,
            worktree=worktree, attempt_dir=attempt_dir, env_override=env_override,
        )
        if res.get("status") == "model_not_found":
            last_rc = res.get("rc") or 1
            print(
                f"fm-review-runner: pooled openai-codex credential {attempt_idx}/{total} "
                f"returned 400 model_not_found for {model}; trying next credential",
                file=sys.stderr,
            )
            continue
        return res
    (review_dir / "review.md").unlink(missing_ok=True)
    return {
        "rc": last_rc,
        "error": f"fm-review-runner: all {total} distinct active openai-codex pooled credential(s) "
                 f"returned 400 model_not_found for {model}; source store left untouched",
    }


def _run_staged_review(review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home, worktree="", criteria_manifest=None):
    """Shared isolated review entrypoint for PR review() and --dod standalone_review()."""
    if harness_name not in HARNESSES:
        raise Refused(
            f"harness {harness_name or '(none)'} for {model} has no skill-receipt reader here; "
            f"supported: {', '.join(sorted(HARNESSES))}"
        )
    refuse_omp_antigravity_model(harness_name, model)
    _cleanup_stale_runner_dirs(scratch_root())
    if not _should_use_codex_pool(harness_name, model):
        return review_staging.stage_and_run_isolated_review(
            review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home,
            worktree=worktree, criteria_manifest=criteria_manifest,
        )
    store_path = resolve_omp_codex_pool_store()
    if store_path is None:
        return review_staging.stage_and_run_isolated_review(
            review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home,
            worktree=worktree, criteria_manifest=criteria_manifest,
        )
    review_dir = Path(review_dir)
    for stale_name in ("review.md", "session-record.jsonl"):
        if os.path.lexists(stale_path := review_dir / stale_name):
            stale_path.unlink()
    if criteria_manifest is not None:
        (review_dir / "dod-items.txt").write_text(
            "".join(review_staging.dod_items_lines(criteria_manifest)), encoding="utf-8",
        )
    prefix = f"fm-review-dod-p{os.getpid()}-" if criteria_manifest is not None else f"fm-review-p{os.getpid()}-"
    run_dir = Path(tempfile.mkdtemp(prefix=prefix, dir=scratch_root()))
    os.chmod(run_dir, 0o700)
    try:
        pool_creds = read_codex_pool_credentials(store_path, run_dir / "source_snap")
        return run_omp_with_codex_pool(
            pool_creds, review_dir, url, head, diff_name, repo_root, model,
            harness_name, effort, home, worktree=worktree, run_dir=run_dir,
        )
    finally:
        remove(run_dir)


def review(argv):
    review_dir, url, head, diff, repo_root, model = argv
    review_dir = Path(review_dir)
    lane = load_lane()
    home = lane.Home()
    entry = reader_entry(lane, home, model)
    task = task_from_review_dir(review_dir)
    worktree = (lane.read_meta(home, task) or {}).get("worktree", "") if task else ""
    res = _run_staged_review(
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
        print(f"fm-review-runner: repair-lane exemption active for {args.dod}; isolated LLM review skipped")
        return 0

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
    model_id, entry = _select_standalone_model(lane, home, args.model, author_fams)
    harness_name = str(entry.get("harness", ""))

    if args.review_dir:
        review_dir = Path(args.review_dir).resolve()
        review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    else:
        review_dir = (home.data / "dod" / "reviews" / f"{args.dod}-{head_token[:12]}-{os.getpid()}").resolve()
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

    res = _run_staged_review(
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
    rec_out = json.loads(rec_proc.stdout)
    rec_row = rec_out.get("record") or {}

    print(f"dod-id: {args.dod}")
    print(f"contract-sha256: {contract_sha}")
    print(f"surface-tree-sha: {tree_sha}")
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
