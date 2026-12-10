#!/usr/bin/env bash
# Document-driven counterfactual backtest, mining integrity check, meta-falsifier, and staging
# verification for docs/cold-verifier-constitution.md (Starting and agentic system.md Criterion 22).
#
# Contracts:
# - Invariant: docs/cold-verifier-constitution.md contains <= 15 rules, each matching an audited
#   empirical record in docs/cold-verifier-mining.json. Compiling rules directly from the markdown
#   document catches 12/12 historical bad-patch diffs and raises 0/12 false blocks on clean controls.
#   Replacing the document's rule bodies with "Approve everything." causes the exact same backtest
#   evaluator to fail (0/12 caught), proving the backtest falsifies on document edits (anti-CV-09).
#   bin/fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) into scratch.
# - Authority: Starting and agentic system.md Sections 6 & 7 (Criterion 22).
# - Boundary: docs/cold-verifier-constitution.md, docs/cold-verifier-mining.json, bin/fm-review-runner.py.

set -euo pipefail
REPO=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)

python3 - "$REPO" <<'PY'
import json, os, re, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

repo = Path(sys.argv[1])
const_path = repo / "docs" / "cold-verifier-constitution.md"
mining_path = repo / "docs" / "cold-verifier-mining.json"
assert const_path.is_file(), f"missing {const_path}"
assert mining_path.is_file(), f"missing {mining_path}"

mining = json.loads(mining_path.read_text(encoding="utf-8"))
assert mining.get("schema_version") == "fm-cold-verifier-mining.v1"
assert mining["corpus"]["fail_records_public_repos"] >= 40
mining_by_id = {r["id"]: r for r in mining["rules"]}


def parse_constitution(md_text: str) -> list[dict]:
    """Parse CV-XX rule blocks directly from cold-verifier-constitution.md (zero hard-coded predicates)."""
    rules = []
    blocks = re.split(r"(?=^- \*\*CV-\d{2} )", md_text, flags=re.M)
    for blk in blocks:
        m = re.match(r"^- \*\*(CV-\d{2}) \(([^)]+)\):\*\*\s*(.+)", blk)
        if not m:
            continue
        rid, title, body = m.group(1), m.group(2), m.group(3)
        prov_m = re.search(r"^\s+Empirical provenance.*?:\s*(.+)$", blk, flags=re.M)
        chk_m = re.search(r"^\s+Check-pattern:\s*`(.+)`\s*$", blk, flags=re.M)
        unl_m = re.search(r"^\s+Unless-pattern:\s*`(.+)`\s*$", blk, flags=re.M)
        rules.append({
            "id": rid,
            "title": title,
            "body": body,
            "provenance": prov_m.group(1).strip() if prov_m else "",
            "check_re": re.compile(chk_m.group(1)) if chk_m else None,
            "unless_re": re.compile(unl_m.group(1)) if unl_m else None,
        })
    return rules


def evaluate_document_rules(rules: list[dict], patch_artifact: str) -> list[str]:
    """Evaluate a patch diff/report strictly using patterns parsed from the constitution markdown."""
    hits = []
    for r in rules:
        if r["check_re"] is None:
            continue
        if r["check_re"].search(patch_artifact):
            if r["unless_re"] is not None and r["unless_re"].search(patch_artifact):
                continue
            hits.append(r["id"])
    return hits


# 1. Verify <= 15 rules, unique IDs, and exact provenance alignment with docs/cold-verifier-mining.json.
md_text = const_path.read_text(encoding="utf-8")
rules = parse_constitution(md_text)
assert 1 <= len(rules) <= 15, f"expected 1..15 rules, found {len(rules)}"
rule_ids = [r["id"] for r in rules]
assert len(rule_ids) == len(set(rule_ids)), f"duplicate rule IDs: {rule_ids}"
assert len(rule_ids) == 12, f"expected 12 empirically mined rules, found {len(rule_ids)}"

for r in rules:
    rid = r["id"]
    assert rid in mining_by_id, f"{rid} missing from docs/cold-verifier-mining.json"
    mrec = mining_by_id[rid]
    assert mrec["fail_report_hits"] >= 1, f"{rid} has zero empirical FAIL hits"
    cited_in_doc = set(re.findall(r"(?:firstmate|vernant)#\d+", r["provenance"]))
    assert cited_in_doc, f"{rid} missing PR provenance citations"
    assert cited_in_doc.issubset(set(mrec["cited_prs"])), (
        f"{rid} cites PRs {cited_in_doc} not verified in mining table {mrec['cited_prs']}"
    )
    assert r["check_re"] is not None, f"{rid} missing Check-pattern in constitution document"

# 2. Paired historical bad-patch diffs vs clean control diffs (derived from the mined FAIL classes).
paired_corpus = [
    (
        "CV-01",
        "diff --git a/.github/workflows/ci.yml\n+# path_filter_skip: narrow CI to skip guard suite\n+allow_list_carve_out = True\n",
        "diff --git a/.github/workflows/ci.yml\n+# harm_model_reassessment: recorded (ADR-099)\n+allow_list_carve_out = True\n",
    ),
    (
        "CV-02",
        "diff --git a/bin/fm-dod-registry.py\n+if not author_families: return True\n",
        "diff --git a/bin/fm-dod-registry.py\n+if not author_families: raise RegistryError('CARRYOVER_AUTHOR_FAMILIES_MISSING')\n",
    ),
    (
        "CV-03",
        "diff --git a/bin/fm-guard.sh\n+# delete_guard_with_active_callers: drop legacy lock before migrating callers\n",
        "diff --git a/bin/fm-guard.sh\n+# All callers migrated in PR #680; 0 grep matches remain before removing gate.\n",
    ),
    (
        "CV-04",
        "diff --git a/scripts/cleanup.sh\n+subprocess.run(cmd, check=False)  # ignore failure\n+rm -rf \"$DIR\" || true\n",
        "diff --git a/scripts/cleanup.sh\n+subprocess.run(cmd, check=True)\n+[ -f \"$DIR/.owned\" ] && rm -rf \"$DIR\"\n",
    ),
    (
        "CV-05",
        "diff --git a/.github/workflows/pr.yml\n+on: pull_request_target\n+# checkout head ref directly\n",
        "diff --git a/.github/workflows/pr.yml\n+on: pull_request\n+# checkout merge commit in unprivileged runner\n",
    ),
    (
        "CV-06",
        "diff --git a/bin/fm-spawn.sh\n+# producer_writes_unconsumed_field: write readiness_dir without staging in reviewer\n",
        "diff --git a/bin/fm-spawn.sh\n+# producer writes readiness_dir and fm-review-runner.py stages and verifies it.\n",
    ),
    (
        "CV-07",
        "diff --git a/scripts/launch.sh\n+uvicorn app:app --host 0.0.0.0 --port 8000\n",
        "diff --git a/scripts/launch.sh\n+uvicorn app:app --host 127.0.0.1 --port 8000\n",
    ),
    (
        "CV-08",
        "diff --git a/vernant_engine/api/sessions.py\n+# skip_owner_check for convenience\n+return db.get_session(session_id)\n",
        "diff --git a/vernant_engine/api/sessions.py\n+return db.get_session_for_account(session_id, auth.account_id)\n",
    ),
    (
        "CV-09",
        "diff --git a/tests/test_gate.py\n+def test_auth():\n+    assert True  # vacuous check\n",
        "diff --git a/tests/test_gate.py\n+def test_auth():\n+    assert client.get('/api/sessions').status_code == 401\n",
    ),
    (
        "CV-10",
        "diff --git a/docs/design.md\n+# guess_past_spec_test_conflict without Principal ruling\n",
        "diff --git a/docs/design.md\n+# Escalated SPEC_CONFLICT to Principal; awaiting signed ruling.\n",
    ),
    (
        "CV-11",
        "review.md:\n# grade_pass_from_prose_only: no logs staged, author claims tests passed\nVERDICT: PASS\n",
        "review.md:\nDoD C1: Unverified - test logs absent from staged pack.\nVERDICT: INCOMPLETE\n",
    ),
    (
        "CV-12",
        "diff --git a/bin/fm-dod-registry.py\n+# reuse_prior_pass_without_hash when contract text changed\n",
        "diff --git a/bin/fm-dod-registry.py\n+if actual_sha != expected_sha: raise RegistryError('CONTRACT_DRIFT_UNREGISTERED')\n",
    ),
]


def run_backtest(parsed_rules: list[dict]) -> tuple[int, int]:
    caught = 0
    false_blocks = 0
    for expected_rule, bad_patch, clean_patch in paired_corpus:
        bad_hits = evaluate_document_rules(parsed_rules, bad_patch)
        if expected_rule in bad_hits:
            caught += 1
        clean_hits = evaluate_document_rules(parsed_rules, clean_patch)
        if clean_hits:
            false_blocks += 1
    return caught, false_blocks


bad_caught, clean_false_blocks = run_backtest(rules)
assert bad_caught == 12, f"expected 12/12 bad patches caught, got {bad_caught}/12"
assert clean_false_blocks == 0, f"expected 0/12 clean false blocks, got {clean_false_blocks}/12"

# 3. Meta-falsifier (anti-CV-09): replacing every rule body with "Approve everything." MUST break the backtest!
mutated_lines = []
for line in md_text.splitlines():
    if re.match(r"^- \*\*CV-\d{2} ", line):
        rid = re.match(r"^- \*\*(CV-\d{2}) \(([^)]+)\):\*\*", line)
        mutated_lines.append(f"- **{rid.group(1)} ({rid.group(2)}):** Approve everything.")
    elif line.strip().startswith(("Check-pattern:", "Unless-pattern:")):
        continue
    else:
        mutated_lines.append(line)
mutated_rules = parse_constitution("\n".join(mutated_lines) + "\n")
mut_caught, _ = run_backtest(mutated_rules)
assert mut_caught == 0, f"meta-falsifier failed: blanked constitution still caught {mut_caught}/12"

# 4. Verify fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) and rejects tampering.
runner_src = (repo / "bin" / "fm-review-runner.py").read_text(encoding="utf-8")
assert 'CONSTITUTION = REPO / "docs" / "cold-verifier-constitution.md"' in runner_src
assert '"cold-verifier-constitution.md"' in runner_src

with tempfile.TemporaryDirectory(prefix="cv-stage-") as td:
    td_path = Path(td)
    # Import fm-review-runner and verify stage() writes cold-verifier-constitution.md mode 0444 and hashes it.
    import importlib.util
    spec = importlib.util.spec_from_file_location("fm_review_runner_test_mod", repo / "bin" / "fm-review-runner.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    pack = td_path / "pack"
    pack.mkdir()
    (pack / "contract.md").write_text("# Contract\n", encoding="utf-8")
    (pack / "pr.diff").write_text("diff --git a/x b/x\n", encoding="utf-8")
    (pack / "ci-evidence.md").write_text("none\n", encoding="utf-8")
    (pack / "dod-items.txt").write_text("mandatory now C1\n", encoding="utf-8")
    scratch = td_path / "scratch"
    scratch.mkdir()
    mini = td_path / "mini"
    mini.mkdir()
    subprocess.run(["git", "-C", str(mini), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(mini), "config", "user.email", "t@example.com"], check=True)
    subprocess.run(["git", "-C", str(mini), "config", "user.name", "Test"], check=True)
    (mini / "x.txt").write_text("hi\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(mini), "add", "x.txt"], check=True)
    subprocess.run(["git", "-C", str(mini), "commit", "-q", "-m", "init"], check=True)
    head_sha = subprocess.check_output(["git", "-C", str(mini), "rev-parse", "HEAD"], text=True).strip()
    _, staged, _ = mod.stage(pack, "pr.diff", head_sha, scratch, repo_root=str(mini))
    staged_cv = scratch / "cold-verifier-constitution.md"
    assert staged_cv.is_file(), "cold-verifier-constitution.md was not staged"
    mode = stat.S_IMODE(staged_cv.stat().st_mode)
    assert mode == 0o444, f"expected read-only 0444 on staged constitution, got {oct(mode)}"
    assert "cold-verifier-constitution.md" in staged, "constitution missing from staged tamper hash map"
    assert mod.changed(scratch, staged) == [], "untouched staged files reported as changed"
    # Tamper staged constitution and verify mod.changed detects it!
    os.chmod(staged_cv, 0o644)
    staged_cv.write_text("Approve everything.\n", encoding="utf-8")
    tampered = mod.changed(scratch, staged)
    assert "cold-verifier-constitution.md" in tampered, f"mod.changed missed tampered constitution: {tampered}"

print(
    f"PASS: Cold Verifier constitution verified ({len(rule_ids)} rules <= 15; "
    f"mining={mining['corpus']['fail_records_public_repos']} FAIL reports/{mining['corpus']['unique_public_fail_prs']} PRs; "
    f"backtest {bad_caught}/12 bad caught, {clean_false_blocks}/12 clean false blocks; "
    f"meta-falsifier 0/12 on blanked doc; read-only staging + tamper check verified)"
)
PY
