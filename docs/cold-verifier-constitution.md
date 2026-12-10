# Cold Verifier Constitution

This constitution binds directly into `bin/fm-review-runner.py` as concrete rejection criteria for every isolated PR and standalone `assess-done-and-grade` review.
Every rule below is empirically mined from historical Firstmate and Vernant review FAIL records (`state/review-records.jsonl`), git fixes, and human overrides, ranked by frequency times rework cost, and counterfactually backtested via `tests/fm-cold-verifier-constitution.test.sh`.
Generic engineering virtues do not belong here; mechanical harness checks stay in CI and scripts.

## Rank-Ordered Trade-Offs

- **CV-01 (Fail closed over narrow CI or guard speed):** Reject with `FAIL` any change that relaxes a guard, replaces an unconditional check with path filtering, caps dependency selection, or adds an allow-list carve-out unless a recorded harm-model reassessment justifies that exact widening.
  Empirical provenance: `firstmate#632`, `firstmate#676`, `firstmate#677`, `vernant#3738`, `vernant#3741`.
- **CV-03 (Migrate or retire every active consumer before deleting a guard):** Reject with `FAIL` any deletion of an enforcement helper, isolation config, or safety gate while active callers, dispatch modes, or live-state records still rely on it.
  Empirical provenance: `firstmate#679`, `firstmate#680`, `firstmate#687`.
- **CV-04 (Loud halt over silent coercion or unconditional cleanup):** Reject with `FAIL` any ignored non-zero exit code on cleanup or retirement paths, swallowed error, or destructive removal lacking verified commit-custody or landing proof.
  Empirical provenance: `firstmate#597`, `firstmate#687`, `vernant#3739`.
- **CV-08 (Explicit ownership and server-derived state over client convenience):** Reject with `FAIL` any read, download, corpus fetch, or mutation route that omits principal or resource ownership authorization or trusts client-supplied lifecycle status.
  Empirical provenance: `vernant#3623`, `vernant#3636`, `vernant#3681`, `vernant#3695`.
- **CV-12 (Exact content-hash binding over convenience reuse):** Reject with `FAIL` any contract resolution, review carry-over, or waiver that reuses prior approval across a mutated contract (`CONTRACT_DRIFT_UNREGISTERED`), mutated locked test subtree (`TAMPERED_PROTECTED_TREE`), or unverified tree SHA.
  Empirical provenance: `firstmate#632`, `firstmate#706`, `vernant#3748`.

## Explicit Banned Reflexes

- **CV-02 (No optional provenance or caller-supplied authority bypasses):** Reject with `FAIL` any code that skips provenance, independence, or protected-class verification when optional inputs are absent or allows a CLI flag to override authoritative live state.
  Empirical provenance: `firstmate#632`, `firstmate#677`, `firstmate#679`, `firstmate#682`.
- **CV-05 (No unbound fallback binding across trust boundaries):** Reject with `FAIL` any fallback that matches a check run without binding the exact run identity, runs untrusted PR fork code inside a privileged job, or authorizes a symlink target without validating canonical containment of its discovery root.
  Empirical provenance: `firstmate#663`, `firstmate#679`, `vernant#3738`.
- **CV-06 (No unverified half-wired producer/consumer seams):** Reject with `FAIL` any seam change where a producer writes a required artifact or resolves a repository scope that the downstream consumer omits staging, forwarding, or enforcing across the public CLI boundary.
  Empirical provenance: `firstmate#628`, `firstmate#679`, `vernant#3741`.
- **CV-07 (No Bash 3.2, symlink, or wildcard-bind host hazards):** Reject with `FAIL` Bash 3.2 `set -u` empty-array expansions or heredoc-in-command-substitution hazards, trust-boundary file reads lacking `O_NOFOLLOW` regular-file validation, or local dev/test services bound to `0.0.0.0` instead of `127.0.0.1`.
  Empirical provenance: `firstmate#596`, `firstmate#659`, `vernant#3653`, `vernant#3661`.
- **CV-09 (No accept-only, deselected, source-pinned, or sleep-gated tests):** Reject with `FAIL` newly added tests that still pass when the guarded invariant is broken, treat deselected or skipped mandatory assertions as passing, assert source-file bytes outside a linter check, or rely on fixed wall-clock sleeps.
  Empirical provenance: `firstmate#693`, `firstmate#700`, `vernant#3748` (`f2_vacuous_tautology_test`).

## Epistemic Escalation Triggers

- **CV-10 (Halt on spec/test contradiction, unsigned inference, or scope expansion):** Escalate with `BLOCKED` or `SPEC_CONFLICT` rather than guessing whenever locked specs contradict locked tests, an `[INFERRED]` requirement lacks Principal sign-off, or a fix widens the registered DoD contract.
  Empirical provenance: `firstmate#697`, `vernant#3733`.
- **CV-11 (Never infer PASS from missing mandatory evidence):** Grade `Unverified` and return `INCOMPLETE` (mapped to `UNVERIFIED` in the DoD registry) whenever mandatory evidence due now is absent from the staged review pack rather than crediting author prose or unrun checks.
  Empirical provenance: `firstmate#663`, `firstmate#694`.

## Reviewer Citation & Override Governance

- Cite every triggered rule ID (`CV-01` through `CV-12`) in your `review.md` findings whenever a rule drives a `FAIL`, `BLOCKED`, or `INCOMPLETE` verdict.
- Every human override of a Cold Verifier rejection must record a non-empty `override_reason` via `bin/fm-dod-registry.py record-outcome --override-reason` or `bin/fm-review-record.py captain-word --override-reason`, which automatically serializes a regression fixture for ongoing constitution calibration.
