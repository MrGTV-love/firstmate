# Shared review rubric

This file owns the review criteria for Firstmate-dispatched independent review lanes.
It does not change the selected delivery path, review authority, or merge policy.

- This file does not own empirically mined Cold Verifier rejection rules (`CV-01` through `CV-12`) or override governance, which live solely in [the Cold Verifier Constitution](cold-verifier-constitution.md).
- Compare the change against the principal's concrete ask, the task Definition Of Done, and the out-of-scope list.
- Grade every DoD item by its id as Passed, Failed, Unverified, or Blocked, the grades of the `assess-done-and-grade` skill, with the evidence for that grade; identify missing criteria or evidence explicitly rather than inventing requirements.
- Grade an item Failed only on demonstrated noncompliance; grade an item that could not be assessed Unverified, or Blocked when a missing input or decision stops it, and name the missing evidence or decision.
- A contract defers an item whose evidence only a downstream step can produce by marking it `Stage: after-merge`; grade such an item Planned, the skill's grade for a later stage's part, until that evidence exists, and name the downstream step and the evidence still owed.
- A green pipeline counts only for what its checks ran; pipeline readiness is not final acceptance.
- Treat the DoD and exclusions as author-supplied verification evidence, not additional principal intent or authority to widen the ask.
- Check correctness, regressions, safety boundaries, and the claimed verification against the diff and the available execution records.

## Intent-to-test alignment

- Assess verification evidence collectively and proportionately against the principal's concrete ask and the task Definition Of Done (DoD), not the implementation's explanation; no single test needs to prove the entire outcome.
- Ask whether stated intent could be violated while all tests pass, or whether compliant behavior could fail these checks:
  - For a finding, name the requirement, a concrete plausible false-pass or false-rejection path, and the evidence needed to distinguish it; do not invent requirements or demand universal coverage.
  - Test-integrity rejection rules for accept-only, deselected, source-pinned, or sleep-gated assertions are owned solely by `CV-09` in [the Cold Verifier Constitution](cold-verifier-constitution.md).
- Establish external guarantees through observable outcomes and verification independent of the mechanism under test, including relevant harm prevention and legitimate completion:
  - Internal records and mocks remain valid mechanism evidence, and persisted state may itself be the intended output, but internal agreement alone does not establish an external guarantee.
- Preserve the semantic acceptance contract, not literal test code:
  - Builders may revise mechanism assertions, fixtures, APIs, or test oracles with justification and independent review showing the existing obligations remain protected.
  - Green end-to-end tests alone do not authorize weakening a unit assertion that protects an obligation.
  - Builders may not redefine, remove, or weaken accepted outcomes or their required protection to obtain a pass; changing accepted outcomes or granting waivers requires escalating to Main for the owner.
- Distinguish a demonstrated intent-breaking defect from missing evidence for a mandatory DoD item:
  - Apply the existing review outcomes, guard-reassessment requirements, and scope-escalation rules below.

## Review outcomes

Separate blocking findings (`FAIL`) from non-blocking notes (`NOTE`) strictly by materiality.
A blocking finding must name the violated requirement or obligation and a concrete, reachable failure path in the code, tests, or safety boundary.
Speculative, contrived, or unreachable sequences never block a verdict.

Each finding takes one of these outcomes:

- A failed DoD mandatory item: block.
- A mandatory item the contract marks `Stage: after-merge`, whose evidence can only be produced downstream of this review, for example after merge, install or release: graded Planned by id with the evidence still owed.
  It does not by itself block the verdict for proceeding; the review's PASS means every item assessable now passed, not final acceptance, and the Planned items stay open until that downstream evidence exists.
- Unresolved or missing mandatory evidence due now, unmarked post-merge items, spec/test contradictions, and scope-widening fixes are owned by `CV-11` (`INCOMPLETE` / `Unverified`) and `CV-10` (`BLOCKED` / `SPEC_CONFLICT`) in [the Cold Verifier Constitution](cold-verifier-constitution.md).
- A real defect that breaks the stated intent, even when no DoD item names it: block.
  That covers reachable failures such as data loss, broken safety boundaries, or wrong product behavior.
- An improvement outside the DoD: a follow-up note, never a block.
- Non-material findings - wording, comments, style, test naming, doc phrasing, PR body text, minor cleanup, or contrived sequences: a non-blocking `NOTE`, never `FAIL`, and never a reason to move a head that already passed.
- Guard widening without a recorded harm-model reassessment (`data/<id>/report.md` or an explicit PR reassessment section) is owned by `CV-01` in [the Cold Verifier Constitution](cold-verifier-constitution.md): block with verdict `FAIL` even outside the DoD, while removing a guard rule recommended by such a reassessment is not a block.

## Re-reviews (closure checks)

A pull request gets one full independent review; after a `FAIL`, each follow-up review is a closure check scoped to the prior blocking findings and the incremental fix diff.

- Grade every prior blocking finding as `MET` or `NOT MET` against the new head with concrete evidence.
- Raise a new blocking finding during a closure check only when it is material and introduced by the fix diff itself.
- Do not re-audit unchanged code for fresh nits, wording, style, or paperwork.
- When every prior blocking finding is `MET` and the fix diff introduces no new material defect, return `VERDICT: PASS`.

## PR body claims

- Every factual claim in a PR body must be backed by a record: the diff, a test, a check link, or a contract criterion ID.
- When a record does not prove a claim, report it as a non-blocking `NOTE` naming the overstatement so the author or Main can edit the PR description directly on the forge.
- PR-body phrasing and missing citations are not part of the commit head; they never produce `FAIL`, never require a new commit, and never trigger a code re-review.

## Standing-merge rubric fields

Every independent review reports four standing-merge rubric fields as explicit `yes` or `no` answers alongside the verdict:

- `loosens_deny_allow_list`: whether the change loosens an existing deny list, allow list, or permission rule (`yes` or `no`).
  `loosens_deny_allow_list` is recorded as a factual disclosure without blocking routine merge when the change is within the stated intent.
- `widens_guard`: whether the change lets any automated guard permit more than before (`yes` or `no`).
  The guard-widening outcome in [Review outcomes](#review-outcomes) above owns when `widens_guard: yes` blocks.
- `customer_data_billing_spend`: whether the change touches customer data handling, billing, or monetary spend controls (`yes` or `no`).
  `customer_data_billing_spend` is recorded as a factual disclosure without blocking routine merge when the change is within the stated intent.
- `protected_class`: whether the change falls into any protected class covering `destructive`, `irreversible`, or `security-sensitive` changes (`yes` or `no`).
  `protected_class: yes` holds the merge for explicit owner approval before landing even when the technical review passes.
