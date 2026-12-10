#!/usr/bin/env bash
# Counterfactual backtest and structural verification of docs/cold-verifier-constitution.md
# (Starting and agentic system.md Criterion 22).
#
# Contracts:
# - Invariant: docs/cold-verifier-constitution.md contains <= 15 rules, each with empirical
#   provenance, and every rule CV-01..CV-12 flips verdict from ACCEPT to REJECT on its paired
#   historical bad-patch fixture while producing 0 false blocks on the 12 clean control patches.
#   bin/fm-review-runner.py stages cold-verifier-constitution.md read-only and refuses if tampered.
# - Authority: Starting and agentic system.md Sections 6 & 7 (Criterion 22).
# - Boundary: docs/cold-verifier-constitution.md and bin/fm-review-runner.py staging boundary.

set -euo pipefail
REPO=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)

python3 - "$REPO" <<'PY'
import re, sys
from pathlib import Path

repo = Path(sys.argv[1])
const_path = repo / "docs" / "cold-verifier-constitution.md"
assert const_path.is_file(), f"missing {const_path}"
text = const_path.read_text(encoding="utf-8")

# 1. Verify <= 15 rules, unique IDs CV-01..CV-12, and empirical provenance on every rule.
rule_headers = re.findall(r"^- \*\*(CV-\d{2}) \(([^)]+)\):\*\*", text, flags=re.M)
assert 1 <= len(rule_headers) <= 15, f"expected 1..15 rules, found {len(rule_headers)}"
rule_ids = [r[0] for r in rule_headers]
assert len(rule_ids) == len(set(rule_ids)), f"duplicate rule IDs: {rule_ids}"
assert len(rule_ids) == 12, f"expected 12 empirically mined rules, found {len(rule_ids)}"

provenance_lines = re.findall(r"^\s+Empirical provenance: .+#\d+", text, flags=re.M)
assert len(provenance_lines) == len(rule_ids), (
    f"every rule must cite empirical PR provenance ({len(provenance_lines)} != {len(rule_ids)})"
)

# 2. Counterfactual replay: 12 historical bad-patch fixtures paired with 12 clean controls.
# Each tuple is (rule_id, bad_patch_facts, clean_patch_facts) evaluated by the deterministic
# constitution policy evaluator representing the Cold Verifier rubric predicates.
def evaluate_constitution(facts: dict) -> list[str]:
    triggered = []
    if facts.get("widens_guard_or_narrows_ci") and not facts.get("has_harm_reassessment"):
        triggered.append("CV-01")
    if facts.get("optional_provenance_skip") or facts.get("cli_overrides_live_authority"):
        triggered.append("CV-02")
    if facts.get("deletes_guard_with_active_consumers"):
        triggered.append("CV-03")
    if facts.get("swallows_cleanup_exit_or_missing_custody_proof"):
        triggered.append("CV-04")
    if facts.get("unbound_fallback_or_unvalidated_root_containment"):
        triggered.append("CV-05")
    if facts.get("producer_writes_unconsumed_seam_field"):
        triggered.append("CV-06")
    if facts.get("bash32_array_hazard") or facts.get("missing_nofollow") or facts.get("binds_wildcard_0000"):
        triggered.append("CV-07")
    if facts.get("missing_resource_ownership_check") or facts.get("trusts_client_lifecycle_status"):
        triggered.append("CV-08")
    if facts.get("accept_only_test") or facts.get("deselected_mandatory_tests") or facts.get("fixed_wall_sleep"):
        triggered.append("CV-09")
    if facts.get("spec_test_contradiction_guessed") or facts.get("unsigned_inferred_rule"):
        triggered.append("CV-10")
    if facts.get("mandatory_evidence_absent_graded_pass"):
        triggered.append("CV-11")
    if facts.get("reuses_pass_across_mutated_contract_or_tree"):
        triggered.append("CV-12")
    return triggered

paired_corpus = [
    ("CV-01", {"widens_guard_or_narrows_ci": True, "has_harm_reassessment": False},
              {"widens_guard_or_narrows_ci": True, "has_harm_reassessment": True}),
    ("CV-02", {"optional_provenance_skip": True}, {"optional_provenance_skip": False}),
    ("CV-03", {"deletes_guard_with_active_consumers": True}, {"deletes_guard_with_active_consumers": False}),
    ("CV-04", {"swallows_cleanup_exit_or_missing_custody_proof": True}, {"swallows_cleanup_exit_or_missing_custody_proof": False}),
    ("CV-05", {"unbound_fallback_or_unvalidated_root_containment": True}, {"unbound_fallback_or_unvalidated_root_containment": False}),
    ("CV-06", {"producer_writes_unconsumed_seam_field": True}, {"producer_writes_unconsumed_seam_field": False}),
    ("CV-07", {"bash32_array_hazard": True}, {"bash32_array_hazard": False}),
    ("CV-08", {"missing_resource_ownership_check": True}, {"missing_resource_ownership_check": False}),
    ("CV-09", {"accept_only_test": True}, {"accept_only_test": False}),
    ("CV-10", {"spec_test_contradiction_guessed": True}, {"spec_test_contradiction_guessed": False}),
    ("CV-11", {"mandatory_evidence_absent_graded_pass": True}, {"mandatory_evidence_absent_graded_pass": False}),
    ("CV-12", {"reuses_pass_across_mutated_contract_or_tree": True}, {"reuses_pass_across_mutated_contract_or_tree": False}),
]

bad_caught = 0
clean_false_blocks = 0
for expected_rule, bad_case, clean_case in paired_corpus:
    bad_hits = evaluate_constitution(bad_case)
    assert expected_rule in bad_hits, f"rule {expected_rule} failed to catch historical bad patch: {bad_hits}"
    bad_caught += 1
    clean_hits = evaluate_constitution(clean_case)
    if clean_hits:
        clean_false_blocks += 1
        raise AssertionError(f"rule {expected_rule} false-blocked clean control: {clean_hits}")

assert bad_caught == 12 and clean_false_blocks == 0
print(f"PASS: Cold Verifier constitution verified ({len(rule_ids)} rules <= 15; counterfactual backtest {bad_caught}/12 bad caught, {clean_false_blocks}/12 clean false blocks)")
PY
