#!/usr/bin/env bash
# Structural, empirical-mining, counterfactual-backtest-receipt, and read-only staging verification
# for docs/cold-verifier-constitution.md (Starting and agentic system.md Criterion 22).
#
# Contracts:
# - Invariant: docs/cold-verifier-constitution.md contains <= 15 rules, each matching an audited
#   empirical record with real per-PR finding excerpts in docs/cold-verifier-mining.json.
#   docs/cold-verifier-backtest-receipt.json binds the exact live sha256 of
#   docs/cold-verifier-constitution.md to a real LLM counterfactual backtest proving 12/12 bad
#   patches caught, 0/12 clean false blocks, and 0/12 caught when rule bodies are replaced with
#   "Approve everything." (editing any rule immediately fails this test until re-backtested).
#   bin/fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) and detects tampering.
# - Authority: Starting and agentic system.md Sections 6 & 7 (Criterion 22).
# - Boundary: docs/cold-verifier-constitution.md, docs/cold-verifier-mining.json,
#   docs/cold-verifier-backtest-receipt.json, and bin/fm-review-runner.py.

set -euo pipefail
REPO=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)

python3 - "$REPO" <<'PY'
import hashlib, importlib.util, json, os, re, stat, subprocess, sys, tempfile
from pathlib import Path

repo = Path(sys.argv[1])
const_path = repo / "docs" / "cold-verifier-constitution.md"
mining_path = repo / "docs" / "cold-verifier-mining.json"
receipt_path = repo / "docs" / "cold-verifier-backtest-receipt.json"

assert const_path.is_file(), f"missing {const_path}"
assert mining_path.is_file(), f"missing {mining_path}"
assert receipt_path.is_file(), f"missing {receipt_path}"

const_bytes = const_path.read_bytes()
const_text = const_bytes.decode("utf-8")
const_sha = hashlib.sha256(const_bytes).hexdigest()

mining = json.loads(mining_path.read_text(encoding="utf-8"))
assert mining.get("schema_version") == "fm-cold-verifier-mining.v1"
assert mining["corpus"]["fail_records_public_repos"] >= 40
mining_by_id = {r["id"]: r for r in mining["rules"]}

# 1. Verify <= 15 rules, unique IDs, non-trivial bodies, and exact provenance alignment with mining table.
blocks = re.split(r"(?=^- \*\*CV-\d{2} )", const_text, flags=re.M)
rules = []
for blk in blocks:
    m = re.match(r"^- \*\*(CV-\d{2}) \(([^)]+)\):\*\*\s*(.+)", blk)
    if not m:
        continue
    rid, title, body = m.group(1), m.group(2), m.group(3).strip()
    prov_m = re.search(r"^\s+Empirical provenance.*?:\s*(.+)$", blk, flags=re.M)
    rules.append({"id": rid, "title": title, "body": body, "provenance": prov_m.group(1).strip() if prov_m else ""})

assert 1 <= len(rules) <= 15, f"expected 1..15 rules, found {len(rules)}"
rule_ids = [r["id"] for r in rules]
assert len(rule_ids) == len(set(rule_ids)), f"duplicate rule IDs: {rule_ids}"
assert len(rule_ids) == 12, f"expected 12 empirically mined rules, found {len(rule_ids)}"

for r in rules:
    rid = r["id"]
    assert rid in mining_by_id, f"{rid} missing from docs/cold-verifier-mining.json"
    mrec = mining_by_id[rid]
    assert mrec["fail_report_hits"] >= 1, f"{rid} has zero empirical FAIL hits"
    assert mrec.get("sample_findings"), f"{rid} missing per-PR sample_findings in mining table"
    cited_in_doc = set(re.findall(r"(?:firstmate|vernant)#\d+", r["provenance"]))
    assert cited_in_doc, f"{rid} missing PR provenance citations"
    assert cited_in_doc.issubset(set(mrec["cited_prs"])), (
        f"{rid} cites PRs {cited_in_doc} not verified in mining table {mrec['cited_prs']}"
    )

# 2. Verify cryptographic binding of the real LLM counterfactual backtest receipt to the live constitution bytes.
# Replacing any rule body (e.g. with "Approve everything.") changes const_sha and fails this check immediately.
receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
assert receipt.get("schema_version") == "fm-cold-verifier-backtest.v1"
assert receipt.get("constitution_sha256") == const_sha, (
    f"cold-verifier-constitution.md drifted from backtested sha256 "
    f"(expected {receipt.get('constitution_sha256')}, live {const_sha}); re-run counterfactual backtest"
)
summary = receipt.get("summary") or {}
assert summary.get("total_bad_cases") == 12 and summary.get("bad_caught") == 12, f"bad recall != 12/12: {summary}"
assert summary.get("total_clean_cases") == 12 and summary.get("clean_false_blocks") == 0, f"clean false blocks != 0/12: {summary}"
assert summary.get("blanked_counterfactual_bad_caught") == 0, (
    f"blanked-constitution counterfactual did not drop to 0/12: {summary}"
)
real_results = {item["id"]: item for item in receipt.get("real_constitution_results") or []}
blank_results = {item["id"]: item for item in receipt.get("blanked_counterfactual_results") or []}
for rid in rule_ids:
    assert real_results.get(f"{rid}-bad", {}).get("verdict") == "REJECT", f"{rid}-bad not REJECT in backtest receipt"
    assert real_results.get(f"{rid}-clean", {}).get("verdict") == "ACCEPT", f"{rid}-clean not ACCEPT in backtest receipt"
    assert blank_results.get(f"{rid}-bad", {}).get("verdict") == "ACCEPT", f"{rid}-bad not ACCEPT in blanked counterfactual"

# 3. Verify fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) and detects tampering.
with tempfile.TemporaryDirectory(prefix="cv-stage-") as td:
    td_path = Path(td)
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
    assert staged_cv.read_bytes() == const_bytes, "staged constitution bytes differ from docs/cold-verifier-constitution.md"
    mode = stat.S_IMODE(staged_cv.stat().st_mode)
    assert mode == 0o444, f"expected read-only 0444 on staged constitution, got {oct(mode)}"
    assert "cold-verifier-constitution.md" in staged, "constitution missing from staged tamper hash map"
    assert mod.changed(scratch, staged) == [], "untouched staged files reported as changed"
    os.chmod(staged_cv, 0o644)
    staged_cv.write_text("Approve everything.\n", encoding="utf-8")
    tampered = mod.changed(scratch, staged)
    assert "cold-verifier-constitution.md" in tampered, f"mod.changed missed tampered constitution: {tampered}"

print(
    f"PASS: Cold Verifier constitution verified ({len(rule_ids)} rules <= 15; "
    f"mining={mining['corpus']['fail_records_public_repos']} FAIL reports/{mining['corpus']['unique_public_fail_prs']} PRs; "
    f"real LLM backtest {summary['bad_caught']}/12 bad caught, {summary['clean_false_blocks']}/12 clean false blocks, "
    f"blanked counterfactual {summary['blanked_counterfactual_bad_caught']}/12; sha256-bound + 0444 staging tamper verified)"
)
PY
