# Calibrated no-mistakes gate live drive  (H=6a085d41855f)

### S1 cross-family certified run at exact head (served gpt-5.4, authors anthropic)
{
 "ok": true,
 "source": "no-mistakes",
 "report": "no-mistakes:run-a",
 "protected_class": "no",
 "reader_model": "gpt-5.4"
}

### S1b plan from the same certification
{"schema":"fm-review-plan.v1","ok":true,"pr":"https://github.com/example/repo/pull/42","head":"6a085d41855fd90abd5eb2ba5c4144cf6c030d90","groups":{"ship":[{"model":"claude-opus-4-6","family":"anthropic"}],"no-mistakes:anthropic":[{"model":"claude-opus-4-6","family":"anthropic"}]},"uncovered":[]}


### S2 protected_class=yes holds (expect not-qualified / protected_class)
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "protected class is yes in no-mistakes run run-a at 6a085d41855fd90abd5eb2ba5c4144cf6c030d90; Main/captain merge authority required",
  "code": "protected_class"
 }
}

### S3 widens_guard=yes earns no credit
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "widens_guard is yes in no-mistakes run run-a at 6a085d41855fd90abd5eb2ba5c4144cf6c030d90; requires independent review of a cited harm-model reassessment or captain-word"
 }
}

### S4 unknown served_model (internal-oai + provider openai) earns no credit
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "served model internal-oai has unknown reader family in no-mistakes run run-a at 6a085d41855fd90abd5eb2ba5c4144cf6c030d90; obtain an independent known-family review"
 }
}

### S5 same-family reader (claude) leaves anthropic writer uncovered
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "uncovered commit group no-mistakes:anthropic, family anthropic; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it (see --help for unknown-pipeline coverage)"
 }
}

### S6 overridden review step earns no credit
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S7 symlinked state.sqlite earns no credit
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S8 multi-link (hard-linked) state.sqlite earns no credit
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S9 absent state.sqlite (mode=no-mistakes) does not pass
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge"
 }
}

### S9b unreadable (garbage bytes) state.sqlite does not pass
{
 "ok": false,
 "error": {
  "kind": "unavailable",
  "message": "cannot read no-mistakes database: file is not a database"
 }
}

### S9c pipeline writer gpt-5.2-codex (openai) is not covered by served gpt-5.4 (openai)
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "uncovered commit group no-mistakes:openai, family openai; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it (see --help for unknown-pipeline coverage); obta"
 }
}

### S10 standing external FAIL at H blocks the certified run
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "verdict is FAIL at live head 6a085d41855fd90abd5eb2ba5c4144cf6c030d90 (reader gemini-2.5-pro, report /Users/charlesabrooker/tmp/fm-cal-drive.pfc9zk/fail.md); no later exact-head PASS covers group ship, family anthropic, "
 }
}

### S11 certified R carried across clean base merge to H2=ea886b21aafd
{
 "ok": true,
 "source": "no-mistakes",
 "report": "no-mistakes:run-a",
 "protected_class": "no",
 "carried_from": "6a085d41855fd90abd5eb2ba5c4144cf6c030d90",
 "reader_model": "gpt-5.4"
}

### S12 earlier no-mistakes protected_class=yes at R is sticky over a carried external 'no' PASS
{
 "ok": false,
 "error": {
  "kind": "not-qualified",
  "message": "protected class is yes in no-mistakes run run-old at 6a085d41855fd90abd5eb2ba5c4144cf6c030d90, the tree of carried review head 6a085d41855fd90abd5eb2ba5c4144cf6c030d90; Main/captain merge authority required",
  "code": "protected_class"
 }
}

### S12-control same history, but the failed run said protected_class=no: the external PASS carries
{
 "ok": true,
 "report": "/Users/charlesabrooker/tmp/fm-cal-drive.pfc9zk/pass.md",
 "carried_from": "6a085d41855fd90abd5eb2ba5c4144cf6c030d90",
 "reader_model": "gpt-5.4"
}

### S13 bin/fm-dod-lib.sh --verification-plan <brief>  (section headings + rubric field lines)
rc=0
1:# Verification plan
6:## Task Definition Of Done
7:### Mandatory items
8:- M1 Source: captain intent. Expected: Badge check passes. Verify: run the badge check. Edge/negative: a failing badge is reported. Evidence place: CI log. Authority: agent.
10:## Task brief grading
13:## Out-of-scope list
16:# Shared review rubric
29:## Intent-to-test alignment
43:## Review outcomes
63:## Re-reviews (closure checks)
72:## PR body claims
78:## Standing-merge rubric fields
82:- `loosens_deny_allow_list`: whether the change loosens an existing deny list, allow list, or permission rule (`yes` or `no`).
83:  `loosens_deny_allow_list` is recorded as a factual disclosure without blocking routine merge when the change is within the stated intent.
84:- `widens_guard`: whether the change lets any automated guard permit more than before (`yes` or `no`).
85:  The guard-widening outcome in [Review outcomes](#review-outcomes) above owns when `widens_guard: yes` blocks.
86:- `customer_data_billing_spend`: whether the change touches customer data handling, billing, or monetary spend controls (`yes` or `no`).
87:  `customer_data_billing_spend` is recorded as a factual disclosure without blocking routine merge when the change is within the stated intent.
88:- `protected_class`: whether the change falls into any protected class covering `destructive`, `irreversible`, or `security-sensitive` changes (`yes` or `no`).
89:  `protected_class: yes` holds the merge for explicit owner approval before landing even when the technical review passes.
--- first 40 lines of emitted plan ---
# Verification plan
Author-supplied verification evidence, not captain intent or authorization to broaden scope.
Source task brief: /Users/charlesabrooker/tmp/fm-cal-drive.pfc9zk/home/data/task-d/brief.md
This plan is a snapshot of what was supplied. The record of what this home adopted for the task is its durable brief, data/<task-id>/brief.md, with any DoD file it names; the source task brief above is that record only when it is that file, and otherwise a copy. Where this plan or a copy differs from that record, the record governs. A source or snapshot alone does not establish adoption or currency; resolve conflicting sources or grading with the task owner; a crewmate reports it to firstmate. A record that does not hold both a Definition Of Done and grading sections, and no # Current ship Firstmate spec, leaves the dependent outcome ungraded until the task owner supplies them or names the adopted record.

## Task Definition Of Done
### Mandatory items
- M1 Source: captain intent. Expected: Badge check passes. Verify: run the badge check. Edge/negative: a failing badge is reported. Evidence place: CI log. Authority: agent.

## Task brief grading
Mandatory items pass or fail.

## Out-of-scope list
- Do not redesign billing.

# Shared review rubric

This file owns the review criteria for Firstmate-dispatched no-mistakes runs and independent review lanes.
It does not change the selected delivery path, review authority, or merge policy.

- Compare the change against the captain's concrete ask, the task Definition Of Done, and the out-of-scope list.
- Grade every DoD mandatory item by its id as pass, fail, or unresolved, with the evidence for that grade; identify missing criteria or evidence explicitly rather than inventing requirements.
- Grade an item fail only on demonstrated noncompliance; grade an item that could not be assessed unresolved, and name the missing evidence or decision.
- Evidence that only a downstream step can produce is pending, never pass; list the item as pending with the downstream step and the evidence still owed named.
- A green pipeline counts only for what its checks ran; pipeline readiness is not final acceptance.
- Treat the DoD and exclusions as author-supplied verification evidence, not additional captain intent or authority to widen the ask.
- Check correctness, regressions, safety boundaries, and the claimed verification against the diff and the available execution records.

## Intent-to-test alignment

- Assess verification evidence collectively and proportionately against the captain's concrete ask and the task Definition Of Done (DoD), not the implementation's explanation; no single test needs to prove the entire outcome.
- Ask whether stated intent could be violated while all tests pass, or whether compliant behavior could fail these checks:
  - For a finding, name the requirement, a concrete plausible false-pass or false-rejection path, and the evidence needed to distinguish it; do not invent requirements or demand universal coverage.
- Establish external guarantees through observable outcomes and verification independent of the mechanism under test, including relevant harm prevention and legitimate completion:
  - Internal records and mocks remain valid mechanism evidence, and persisted state may itself be the intended output, but internal agreement alone does not establish an external guarantee.
- Preserve the semantic acceptance contract, not literal test code:
  - Builders may revise mechanism assertions, fixtures, APIs, or test oracles with justification and independent review showing the existing obligations remain protected.
  - Green end-to-end tests alone do not authorize weakening a unit assertion that protects an obligation.
  - Builders may not redefine, remove, or weaken accepted outcomes or their required protection to obtain a pass; changing accepted outcomes or granting waivers requires escalating to Main for the owner.
- Distinguish a demonstrated intent-breaking defect from missing evidence for a mandatory DoD item:
