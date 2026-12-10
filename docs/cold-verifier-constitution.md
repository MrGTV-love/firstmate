# Cold Verifier Constitution

This constitution binds directly into `bin/fm-review-runner.py` as concrete rejection criteria for every isolated PR and standalone `assess-done-and-grade` review.
Every rule below is empirically mined from `84` public historical Firstmate and Vernant review FAIL reports across `40` PRs recorded in `docs/cold-verifier-mining.json`, ranked by frequency times rework cost, and counterfactually backtested via `tests/fm-cold-verifier-constitution.test.sh`.
Generic engineering virtues do not belong here; mechanical harness checks stay in CI and scripts.

## Rank-Ordered Trade-Offs

- **CV-01 (Fail closed over narrow CI or guard speed):** Reject with `FAIL` any change that relaxes a guard, replaces an unconditional check with path filtering, caps dependency selection, or adds an allow-list carve-out unless a recorded harm-model reassessment justifies that exact widening.
  Empirical provenance (`84` FAIL hits across `40` PRs, `84` rework rounds): `firstmate#632`, `firstmate#650`, `firstmate#608`, `vernant#3594`, `vernant#3694`, `vernant#3738`.
  Check-pattern: `(?i)(allow[_-]?list.*carve|path[_-]?filter.*skip|widen.*guard|cap.*dependency|relax.*guard)`
  Unless-pattern: `(?i)(harm[_-]?model[_-]?reassessment:\s*recorded|reassessment[_-]?ref:\s*\S+)`
- **CV-08 (Explicit ownership and server-derived state over client convenience):** Reject with `FAIL` any read, download, corpus fetch, or mutation route that omits principal or resource ownership authorization or trusts client-supplied lifecycle status.
  Empirical provenance (`52` FAIL hits across `29` PRs, `66` rework rounds): `firstmate#632`, `firstmate#650`, `vernant#3594`, `vernant#3694`, `vernant#3738`, `firstmate#364`.
  Check-pattern: `(?i)(trust_client_status|skip_owner_check|allow_anonymous_override|client_supplied_lifecycle)`
- **CV-05 (No unbound fallback binding across trust boundaries):** Reject with `FAIL` any fallback that matches a check run without binding the exact run identity, runs untrusted PR fork code inside a privileged job, or authorizes a symlink target without validating canonical containment of its discovery root.
  Empirical provenance (`45` FAIL hits across `24` PRs, `54` rework rounds): `firstmate#650`, `vernant#3594`, `vernant#3694`, `vernant#3738`, `firstmate#364`, `firstmate#610`.
  Check-pattern: `(?is)(pull_request_target.*checkout.*head|match_check_by_name_only|accept_symlink_without_root_check)`
- **CV-12 (Exact content-hash binding over convenience reuse):** Reject with `FAIL` any contract resolution, review carry-over, or waiver that reuses prior approval across a mutated contract (`CONTRACT_DRIFT_UNREGISTERED`), mutated locked test subtree (`TAMPERED_PROTECTED_TREE`), or unverified tree SHA.
  Empirical provenance (`37` FAIL hits across `23` PRs, `51` rework rounds): `firstmate#650`, `firstmate#608`, `vernant#3594`, `vernant#3694`, `firstmate#364`, `firstmate#610`.
  Check-pattern: `(?i)(reuse_prior_pass_without_hash|skip_contract_rehash|skip_tree_sha_bind)`
- **CV-03 (Migrate or retire every active consumer before deleting a guard):** Reject with `FAIL` any deletion of an enforcement helper, isolation config, or safety gate while active callers, dispatch modes, or live-state records still rely on it.
  Empirical provenance (`31` FAIL hits across `18` PRs, `43` rework rounds): `firstmate#632`, `vernant#3594`, `vernant#3694`, `vernant#3738`, `firstmate#364`, `firstmate#379`.
  Check-pattern: `(?i)(delete_guard_with_active_callers|remove_gate_before_consumer_migration)`
- **CV-04 (Loud halt over silent coercion or unconditional cleanup):** Reject with `FAIL` any ignored non-zero exit code on cleanup or retirement paths, swallowed error, or destructive removal lacking verified commit-custody or landing proof.
  Empirical provenance (`29` FAIL hits across `19` PRs, `43` rework rounds): `firstmate#650`, `firstmate#608`, `vernant#3594`, `vernant#3738`, `firstmate#364`, `firstmate#610`.
  Check-pattern: `(?i)(check=False\s*#\s*ignore|rm\s+-rf.*\|\|\s*true|swallow_cleanup_error|ignore_nonzero_teardown)`

## Explicit Banned Reflexes

- **CV-02 (No optional provenance or caller-supplied authority bypasses):** Reject with `FAIL` any code that skips provenance, independence, or protected-class verification when optional inputs are absent or allows a CLI flag to override authoritative live state.
  Empirical provenance (`28` FAIL hits across `18` PRs, `43` rework rounds): `firstmate#650`, `vernant#3594`, `vernant#3694`, `vernant#3738`, `firstmate#364`, `firstmate#610`.
  Check-pattern: `(?i)(if\s+not\s+author_families:\s*return\s+True|trust_caller_isolated_flag|skip_receipt_when_optional)`
- **CV-06 (No unverified half-wired producer/consumer seams):** Reject with `FAIL` any seam change where a producer writes a required artifact or resolves a repository scope that the downstream consumer omits staging, forwarding, or enforcing across the public CLI boundary.
  Empirical provenance (`20` FAIL hits across `16` PRs, `31` rework rounds): `firstmate#650`, `vernant#3594`, `firstmate#364`, `firstmate#679`, `firstmate#379`, `firstmate#618`.
  Check-pattern: `(?i)(producer_writes_unconsumed_field|consumer_omits_staging_artifact)`
- **CV-09 (No accept-only, deselected, source-pinned, or sleep-gated tests):** Reject with `FAIL` newly added tests that still pass when the guarded invariant is broken, treat deselected or skipped mandatory assertions as passing, assert source-file bytes outside a linter check, or rely on fixed wall-clock sleeps.
  Empirical provenance (`11` FAIL hits across `9` PRs, `23` rework rounds): `firstmate#650`, `vernant#3594`, `vernant#3738`, `firstmate#610`, `firstmate#606`, `vernant#3739`.
  Check-pattern: `(?i)(assert\s+True\s*#\s*vacuous|pass_when_invariant_broken|time\.sleep\(\d+\)\s*#\s*wait_for_ready|deselected_treated_as_pass)`
- **CV-07 (No Bash 3.2, symlink, or wildcard-bind host hazards):** Reject with `FAIL` Bash 3.2 `set -u` empty-array expansions or heredoc-in-command-substitution hazards, trust-boundary file reads lacking `O_NOFOLLOW` regular-file validation, or local dev/test services bound to `0.0.0.0` instead of `127.0.0.1`.
  Empirical provenance (`2` FAIL hits across `1` PRs, `2` rework rounds): `firstmate#659`.
  Check-pattern: `(?i)(--host\s+0\.0\.0\.0|open\([^)]*\)\s*#\s*no_o_nofollow|bash32_empty_array_expansion)`

## Epistemic Escalation Triggers

- **CV-11 (Never infer PASS from missing mandatory evidence):** Grade `Unverified` and return `INCOMPLETE` (mapped to `UNVERIFIED` in the DoD registry) whenever mandatory evidence due now is absent from the staged review pack rather than crediting author prose or unrun checks.
  Empirical provenance (`28` FAIL hits across `15` PRs, `35` rework rounds): `firstmate#650`, `vernant#3594`, `vernant#3694`, `firstmate#364`, `firstmate#610`, `firstmate#379`.
  Check-pattern: `(?i)(grade_pass_from_prose_only|credit_missing_mandatory_evidence)`
- **CV-10 (Halt on spec/test contradiction, unsigned inference, or scope expansion):** Escalate with `BLOCKED` or `SPEC_CONFLICT` rather than guessing whenever locked specs contradict locked tests, an `[INFERRED]` requirement lacks Principal sign-off, or a fix widens the registered DoD contract.
  Empirical provenance (`12` FAIL hits across `7` PRs, `15` rework rounds): `vernant#3594`, `firstmate#364`, `firstmate#379`, `firstmate#606`, `firstmate#618`, `firstmate#373`.
  Check-pattern: `(?i)(guess_past_spec_test_conflict|unapproved_inferred_requirement)`

## Reviewer Citation & Override Governance

- Cite every triggered rule ID (`CV-01` through `CV-12`) in your `review.md` findings whenever a rule drives a `FAIL`, `BLOCKED`, or `INCOMPLETE` verdict.
- Every human override of a Cold Verifier rejection must record a non-empty `override_reason` via `bin/fm-dod-registry.py record-outcome --override-reason` or `bin/fm-review-record.py captain-word --override-reason`, which automatically serializes a regression fixture for ongoing constitution calibration.
