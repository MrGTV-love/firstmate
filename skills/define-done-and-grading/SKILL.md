---
name: define-done-and-grading
description: Use before starting substantive agent work, including delegated, durable, recovered, or multi-step requests; writes the one-standard acceptance contract, intake confirmation, session binding, and independent-grading handoff.
---

# Define Done and Grading

Turn a request into an acceptance contract an agent can execute and a grader can evaluate **cold**.

A well-defined contract is **minimal**, **cold**, and **two-sided**:
- **Minimal** (boundary-only, never a cache): state observable outcomes at the user or system boundary that `REQUEST` authorizes. Point to design docs, schemas, and test plans in the repository instead of restating their internal mechanics, file layouts, or test-row lists.
- **Cold**: a stranger with read-only repository access resolves every input, command, path, expected-value oracle, and authority without the author's session transcript.
- **Cold recovery**: the contract's registered ID, digest, stage, request, and criteria are recoverable after compaction or a handoff without trusting a summary.
- **Two-sided** (`red/green`): every mandatory item pairs one compliant observation (`green`) with one concrete fault or mutated input (`red`) evaluated through the same check against an oracle outside the implementation under test.

This skill authors and gates the contract before execution. Contract approval does not establish that the underlying work is complete.

## When this applies

Use this skill before executing any request that is not an immediate, single-context, read-only conversation with no delegation, durable deliverable, or continuing obligation.
That is the whole skip boundary: a one-turn explanation that leaves no artifact, obligation, or other agent to act is conversational; the same request delegated, persisted as a report or durable file, or resumed in another session needs a contract even when effort looks trivial.
Unknown effort never changes the standard, and no tier label or unrelated keyword changes it either.

Classify `Intake` in `## Contract Review` before work starts:
- `Intake: clear - <reason>`: the outcome is settled and reversible; record `Exit and basis: NOT RUN - <reason>` and do not commission an independent contract review.
- `Intake: review - <reason>`: an identity or danger trigger below applies; record a named independent reviewer's pass, or stop on a non-pass.
- `Intake: unresolved - <reason>`: a material acceptance choice is open; stop and resolve it with the owner. This disposition never authorizes work.

Review is required when any of these identity or danger triggers applies:
- **Identity:** the owner, adopting authority, reviewer, task, stage, or target is not settled, including another agent's work or recovered work whose actual adopter cannot be recorded.
- **Material acceptance ambiguity:** the owner had to choose between materially different outcomes.
- **Irreversible or security-sensitive action:** a destructive change, credential handling, publication, release, or merge.
- **Material external consequences:** production access, external systems, spending, or other third-party effects.
- **Open architecture:** the deliverable fixes a seam, interface, or migration that later work must follow.
- **Explicit review instruction:** the request or governing process names independent review.

An unsettled acceptance choice is `Intake: unresolved` until the owner decides; once the owner settles a material ambiguity, the settled contract takes `Intake: review` and is reviewed independently.
A clear reversible task uses the same six-field criteria and the same confirmation; it records `NOT RUN` for the contract review instead of commissioning one.
There is no tier system: every substantive request follows one standard, and only the independent-review decision varies.

Before execution, confirm the outcome and evidence with the owner or the actual adopting authority:
- Record `--approved-by` as the real adopter, never an inferred human approval.
- Register the contract and read back the confirmation: the DOD ID, task, stage, contract sha256, criterion IDs, and resolved path, compared with the adopted bytes.
- Present that confirmation with the outcome summary and how each mandatory criterion will be evidenced, then start execution.

A `pass` on this contract is not an execution result; the independent assessment in `assess-done-and-grade` establishes delivery.

## Inputs

- `REQUEST`: the task, preserved verbatim as review input.
- `CONTEXT`: supplied constraints, artifacts, permissions, budgets, adopted contract revisions, and approved amendments. Reuse applicable contracts rather than recreate them.

Produce the contract; execute the underlying task only when separately requested. Record supplied budget limits or `"no budget supplied"` in `## Contract Review`.

## Method

### 1. Establish the outcome

Identify from `REQUEST` and `CONTEXT`:
- **Problem:** the limitation, failure, or unanswered question and its material consequence, marking missing observations rather than inventing them.
- **Required change:** what must become possible, different, or known, naming the acceptance target and stage (for example design-only, build, or live install). For research, planning, or writing, state the deliverable's required usefulness.
- **Scope:** authorized deliverables and explicit exclusions. Distinguish a contract for future implementation from authorization to implement it. List target files or executables to be created on a `Deliverables:` line under `### User Outcome Achieved` so `check_contract.py` distinguishes planned outputs from required pre-existing inputs.

**Done when:** problem, required change, stage, and scope trace to `REQUEST`/`CONTEXT` without caching internal implementation design.

### 2. Define the decisive scenario and boundaries

Describe a representative use or evaluation:
- Starting conditions and available inputs.
- The user-facing action or evaluation.
- The observable `green` result establishing success.
- A concrete `red` result establishing failure (for qualitative judgments, state justified decision rules or concrete accept/reject examples and name the authority).

When a change introduces or alters a mechanism that can block, mutate, constrain, or recover shared operations, apply [OPERATIONAL-BOUNDARIES.md](OPERATIONAL-BOUNDARIES.md) and map each boundary to a criterion ID or task-specific not-applicable reason in `Contract Review`. When acceptance depends on a longitudinal metric intervention or a post-delivery future event, apply [CONDITIONAL-ACCEPTANCE.md](CONDITIONAL-ACCEPTANCE.md).

**Done when:** a cold grader can separate a useful deliverable from an all-green artifact that leaves `REQUEST` unsolved, and applicable boundaries are mapped.

### 3. Account for requirements

Extract outcome requirements, mandated process, constraints, configurable defaults, error cases, and exact literals (preserving supplied commands, flags, paths, quantities, and units).

Map each authorized requirement to a criterion:
- **Mandatory:** explicitly required by `REQUEST`/`CONTEXT`, or strictly necessary for the authorized outcome to be usable and safe (record the concrete in-scope failure without it in the authoring record). If deleting an item still rejects every bad outcome of `REQUEST`, cut or demote it.
- **Supporting:** non-blocking quality check with an explicit basis.

Where multiple implementations satisfy `REQUEST`, require only the observable outcome unless a governing constraint mandates a method. Never invent deliverables, thresholds, or process obligations.

When `REQUEST` or `CONTEXT` adopts a prior audit or defect inventory by reference, a settled `Acceptance decision` that reverses one of its items supersedes that item: the card names the decision ID as that item's passing disposition.

When the contract outgrows the 2,500-word budget because `REQUEST` has more independently verifiable outcomes, not cached internals, split it into one child contract per subsystem and a parent contract that cites the children in `Context` and holds only the cards for wiring them together. Never stop decomposing early to fit the budget.

Route unknowns under [Missing facts](#missing-facts): pull any policy choice that changes what passes into one upfront owner ask rather than smuggling it in as `[inferred: <ID>]`. Reserve keyed `[inferred: <ID>]` markers (each resolving to a unique `- **<ID>** [inferred]` row in `## Assumptions` carrying `Source:` and `Invalidated if`, with no duplicate or unreferenced assumption rows) for reversible non-policy defaults within settled scope.

**Done when:** every authorized requirement maps to a criterion, zero criteria cache internal design details, and policy unknowns are separated from keyed reversible assumptions.

### 4. Write the contract

Order groups inside `## Definition Of Done`:
- `### User Outcome Achieved` - problem, required change, scope/stage, and decisive criterion first.
- `### <Capability group>` - add groups only for independently failing user-visible behaviors not covered by the decisive scenario.
- `### Workflow Complete` - include only when `REQUEST`, `CONTEXT`, or governing instructions mandate process artifacts; keep process separate from product outcomes.

Include execution constraints in `## How You're Graded` whenever the task runs commands, writes files, or touches external systems. Do not add a separate closeout bookkeeping card; `assess-done-and-grade` audits evidence completeness, revision currency, and assumption closeout across every criterion.

**Done when:** every card explicitly carries all six schema fields, every applicable [coverage rule](#coverage-rules) has an identified check, and no card uses cross-card field shorthand.

### 5. Gate the contract (deterministic check, conditional review)

Run the deterministic check first, then the independent review only when `Intake: review` requires it. Self-check is never independent review.
Set `Exit: pending` while drafting and replace it with the intake decision before export or handoff.

**Layer A - deterministic check first.** Run `python3 scripts/check_contract.py <contract.md> --repo-root <repo> --stage pre-review` from this skill's directory and fix every error before any review; before export or handoff, re-run with `--stage export`, which rejects `pending`. It checks:
- Required sections (`Definition Of Done`, `How You're Graded`, `Contract Review`), non-empty `Revision` and `Budget`, and an exact review `Exit` token.
- Well-formed single-line or wrapped card headers with alphanumeric IDs (`[A-Za-z][A-Za-z0-9_-]*`), unique IDs, all six fields explicitly present on every card, and valid `Authority` tokens (`agent`, `gate`, `grader` with optional simple stage tags).
- Acyclic prerequisite DAG using strict leading `Prerequisites: <ID1, ID2 | none>.` syntax in `Verify:` (failing loudly on prose prerequisite mentions), no self-including review card, and no dangling criterion IDs.
- Every `[inferred: <ID>]` marker resolving to a unique sourced, falsifiable `- **<ID>** [inferred]` row in `## Assumptions` (no duplicate or unreferenced assumption rows); every `## Blockers` row matching `- **<IDs | Adoption>**: <dep> | Resolver: <who> | Clears when: <condition>`.
- Concrete existing input, script, and fixture paths in `Context`, `Basis`, and `Verify` resolving on disk by exact normalized path (distinguished solely from explicit `Deliverables:`, `Evidence:`, and `--output`/`-o`/`>` targets, or listed under `## Blockers`).

The registry's intake additionally requires non-empty `## Request` and `## Context`, an adopter, and one typed `- Intake:` disposition with a reason. Unrelated tier wording is not a review basis and never enables `NOT RUN`. Intake `clear` with `Exit: NOT RUN` is the accepted decision for settled, reversible work; it is not an unfinished review.

**Layer B - Round 1 tool-enabled cross-family semantic review (only `Intake: review`).** Dispatch a fresh isolated reviewer from a different model family **with read-only repository tools** (`Read`, `Grep`, `Glob`), supplying only verbatim `REQUEST`, binding `CONTEXT` and approved amendments, the current contract, neutral assumptions, and applicable neutral references (`OPERATIONAL-BOUNDARIES.md`, `CONDITIONAL-ACCEPTANCE.md`). Exclude the author's transcript, self-check, prior findings, and suggested attacks from both files and prompt.

Only **four defect classes** block `pass` (each requires a concrete witness citing criterion IDs or `REQUEST`):
- **Outcome escape:** a concrete deliverable satisfies every `mandatory` criterion as written while leaving `REQUEST` unsolved (check default-path behavior with fixed constants and controlled input/clock aging, healthy-input preservation, caller/path enumeration completeness, substantive alert/report values, and repeat activation).
- **Unauthorized mandatory scope or cache:** a `mandatory` item enforces an unrequested obligation, implementation choice, or cached design/test-row inventory not required by `REQUEST`/`CONTEXT`.
- **Broken `two-sided` oracle or evidence escape:** across each central outcome and materially distinct failure mechanism, `Verify` + `Edge/negative` passes a broken deliverable (evidence escape), rejects a compliant deliverable (for example demanding excluded runtime output at a record-only design stage), depends on an infeasible check such as wall-clock waiting on a production constant, or trusts a test or verifier that this contract creates without a `red` run showing that sensor rejects a fault.
- **Contradictory or uninterpretable grading rule:** `## How You're Graded` contradicts mandatory pass/fail, allows supporting credit to offset a mandatory failure, conflicts with criterion stages or prerequisites, or scores by unit while a scored surface belongs to no unit.

Triage Round-1 findings before editing:
- **Unsettled policy (`Acceptance decision`):** batch all genuine tradeoffs to the owner once as concrete accept/reject hypotheticals before Round 2.
- **Substantiated semantic defect:** apply the smallest two-sided repair. Removing or demoting protection of an authorized mandatory requirement requires identifying a retained mandatory check rejecting the same failure, or an approved owner amendment; unsupported invented obligations are removed directly.
- **Editorial or supporting note:** record as non-blocking; minor wording or optional notes never block `pass`.

**Layer C - Round 2 clean delta review and separate closure reconciliation (2-round cap).** Re-run `check_contract.py --diff-from <r1.md> <r2.md> --repo-root <repo> --stage pre-review`:
- **Reproducible 30% delta rule:** let $U = \text{IDs}(R_1) \cup \text{IDs}(R_2)$ and let $C \subseteq U$ be every criterion ID added, removed, or modified anywhere in its group, header (including stage metadata), or raw card text (preserving multiline indentation and fenced blocks) between $R_1$ and $R_2$. When $0 < |C|/|U| \le 0.30$ and `## How You're Graded`, non-card `## Definition Of Done` framing, and all other non-`Contract Review` sections and headings (`Request`, `Context`, `Amendments`, `Assumptions`, `Blockers`, preamble) are unchanged, Round 2 runs in **delta mode**; if $|C|/|U| > 0.30$, $|C| = 0$, or any of those sections or headings changed, run one full Layer B review.
- **Blind delta review with mechanical closure (zero 3rd LLM call):** dispatch a fresh cross-family reviewer with read-only repo tools and **clean inputs only** (verbatim `REQUEST`, binding `CONTEXT`, approved owner amendments/rulings, the complete `r2` contract, and the `r1 -> r2` diff - excluding prior reviewer conclusions and responses). In delta mode it checks only criteria in $C$ (including removed/demoted items against `REQUEST` so mandatory protection cannot be silently dropped) for the four blocking classes above, while `check_contract.py` mechanically enforces `- Round: <n>/2` (`ROUND_CAP_EXCEEDED`), blocks post-`pass` re-entry without an `- Amendment:` reference (`POST_PASS_REENTRY`), rejects `"resolve before DESIGN lock"` pseudo-blockers under `Exit: pass` (`PASS_PSEUDO_BLOCKER`), and enforces the hard `4,000`-word / `10`-inline-ID sprawl ceilings (`SPRAWL_WORDS_HARD`, `SPRAWL_ROW_CACHE_HARD`).

**Review exits** (recorded in `## Contract Review` before export):
- `pass`: `check_contract.py --stage export` passes, fresh review finds zero blocking defects, and retained evidence supports closure of prior blocking findings. Only `pass` approves a reviewed contract.
- `needs-revision`: fixable blocking findings remain **and** the round made material semantic progress (newly substantiated failure or verified closure). If reached at the Round-2 cap, record `needs-revision - 2-round cap reached` and route the bounded remaining items to the owner/workflow rather than starting an open-ended Round 3.
- `stalled`: unresolved blocking findings remain **without** material semantic progress (rewording or recreating an equivalent escape/rejection). Route the cause to the owner to cut scope or change approach.
- `conflicting`: resolving a finding violates another binding requirement; cite both for the owner.
- `budget-exhausted`: a supplied time, token, cost, or round limit was reached; record usage and open items.
- `NOT RUN`: the intake decision is `clear - <reason>` and the deterministic export check passes, or a required review could not run; the latter is a draft, not an adopted contract.

**Done when:** `## Contract Review` records the revision, the intake disposition and its reason, the verified reviewer identity/model when review applied, the budget disposition, the exit, and reconciled closure of every blocking finding, and `check_contract.py --stage export` exits `0`.

### 6. Output and handoff

Return `Definition Of Done`, `How You're Graded`, `Assumptions` / `Blockers` when non-empty, and `Contract Review` (keeping author reasoning and multi-round history in a separate authoring file).

At handoff, write the contract source record into the task record (or into the handoff itself when no task record exists) so `assess-done-and-grade` can pin it cold:
- **Task:** originating task ID and name.
- **Record:** absolute path or URL to the adopted contract (plus adopted section names if criteria appear more than once, or "this handoff's sections" when standalone).
- **Registry ID:** the current registered DOD ID for the task, stage, and repository, with the session key when interactive.
- **Revision:** revision ID or per-section line/hash digests of the adopted sections and referenced files, including the registry contract sha256 when registered.
- **Adoption:** review exit and whether the owner approved it or explicitly accepted an unreviewed draft (draft acceptance never flips the exit to `pass` or waives a mandatory review gate).
- **Confirmation:** the registry confirmation of DOD ID, task, stage, contract sha256, criterion IDs, and resolved path.
- **Amendments:** approved post-revision changes with approval references and storage paths, or `none`.
- **Owner:** who resolves source mismatches and may accept a draft.

**Done when:** the executor can act, the cold grader can resolve the contract source record, and adoption is explicit.

## Session binding and recovery

Interactive work binds a stable session key: pass `--session <key>` to `register`, or set one explicit stable `FM_DOD_SESSION` for the session, and record the key in the handoff. When neither is present the interactive bind is `primary`; a parallel conversation uses its own stable key.
For delegated work, bind `--task-id` and the task's stage (implementation for a ship task, design for a scout design deliverable) and pass the same identity through spawn and promotion.

On session start and after compaction, resolve the current binding from the registry, never from the summary; the session-start digest, `bin/fm-session-start.sh --reemit`, and the printed confirmation name the current registered ID and resume command, and a corrupt or missing reference stops recovery instead of falling back to chat.
- Interactive: `bin/fm-dod-registry.py resume --session "$FM_DOD_SESSION"`.
- Delegated or task-bound: `bin/fm-dod-registry.py resume --task-id <task> --stage <stage>`.
- Add `--dod-id`, `--contract-sha256`, and `--repo` when you must prove the exact expected binding; `--json` returns the record fields, and without `--json` resume prints the verified contract bytes.
- `resolve <id> --json` is the current binding by default; `--historical` is audit-only and never authorizes current work.

A missing, corrupt, superseded, conflicting, or mismatched reference stops that work; do not grade a summary or infer an amendment.
Amendments are new linked immutable revisions: register `-r<N+1>` with `--supersedes-dod-id <current>` under the same task, repository, stage, and interactive session, and record the new digest.
Discovery under an already-settled scope leaves the registered ID alone, and a stage change rebinds deliberately rather than editing history.
Settle interactive work only after the accepted independent grade (`settle --dod-id <id>`); never settle on self-review.

## Item schema

Every criterion card MUST explicitly include all six subfields (never combine fields or write `"as C1"`):

- **<ID>** <one observable outcome> *(mandatory | supporting)*
  - Basis: <`REQUEST`/`CONTEXT` clause or justified safety necessity>
  - Expected: <concrete `green` acceptance condition>
  - Verify: <optional leading `Prerequisites: ID1, ID2.`; inputs, independent expected-value source, procedure, and decision rule>
  - Edge/negative: <concrete `red` failure or boundary case and expected disposition; or task-specific not-applicable reason>
  - Evidence: <primary record, resolvable path, and delivered version/run binding>
  - Authority: `agent` | `gate` | `grader`

`Verify` and `Edge/negative` are evaluated as a pair; together they must separate `green` acceptance from `red` rejection.

### Verification, evidence, and authority

- **Real interface:** exercise runnable deliverables through user-facing entrypoints; judge non-runnable deliverables on usefulness and cited primary support.
- **Guaranteed `red` witness:** when a live run may produce no failure case, specify a controlled fault or mutated fixture fed through the same decision rule in `Verify`. For bug fixes, require a defect-sensitive baseline or fault comparison.
- **Oracle independence:** derive expected values from `REQUEST` and named authoritative sources, never scraped from the implementation under test; a recomputed number states the rounding rule or tolerance its comparison uses. A test or verifier this contract creates is part of the implementation under test, so its card's `red` witness runs that same sensor against a seeded fault in a fixture or disposable copy, leaving the delivered tree as hashed, and shows it fails.
- **Surface-tree currency:** key `Evidence` currency to the exercised surface trees (runtime, schema, UI, test paths) rather than raw commit SHA unless commit identity is the tested outcome, so documentation-only commits preserve valid runtime proofs.
- **Fixed production defaults:** test intervals, limits, and paths at production constants by driving input timestamps or injected clocks to the boundary; wall-clock-only boundaries are executability conflicts, not grounds to wait or weaken constants. Pin every environment input a result varies with (viewport, font readiness, theme).
- **Acyclic prerequisites:** declare `Prerequisites: ID1, ID2.` at the start of `Verify` only when the dependent outcome cannot be judged without them; dependency cycles are contract defects.
- **Authority:** `agent` (implementer self-check), `gate` (deterministic check whose command alone decides the card, naming in `Verify` or `Edge/negative` the command, script, or test it runs; `check_contract.py` warns `GATE_NO_EXECUTABLE` otherwise), `grader` (separate cold evaluator). A card whose `Verify` pairs a command with a judgment lists `gate, grader`: the command is the floor and the grader decides (`HYBRID_GATE_AUTHORITY` warns when `gate` stands alone and `Verify` names a grader or reviewer). High-stakes outcomes and unresolved intent judgments require `gate` or `grader`; deterministic execution alone does not prove intent alignment.

## Coverage rules

Account for each applicable lens (marking inapplicable ones with a task-specific reason in `Contract Review`; see [CLI-EXAMPLE.md](CLI-EXAMPLE.md)):
- **Negative coverage:** concrete `red` or boundary check for every group with plausible failure.
- **User-path coverage:** at least one end-to-end user-interface check per runnable group (source reading never substitutes).
- **Defaults and overrides:** test omitted configuration and explicit override for each configurable default.
- **Configuration coverage:** account for each required configuration path.
- **Universal coverage:** name the bounded population as members a grader can enumerate (reachable states, not a cross-product of dimensions), its authoritative inventory/discovery rule, and check mapping; when grading scores by unit, assign every scored surface to a unit; justify grouped or invariant checks rather than assuming samples prove exhaustiveness.
- **Distinct assertions:** shared runs are fine; duplicate observations earn no extra coverage.
- **Regression baseline:** failures also present on the base revision are not regressions from this change, though requested behavior and release gates remain binding.

## Missing facts

Classify unresolved unknowns rather than guessing:
- **Acceptance decision:** changes what passes, what is mandatory, or what is authorized. Settle with the owner before approval; assumptions never supply policy or permission.
- **Execution discovery:** resolves concrete inventory, inputs, or paths under an already-settled rule; state the discovery procedure and completeness check.
- **Execution dependency:** missing access, environment, or prerequisite for a defined feasible check; list `- **<IDs | Adoption>**: <dependency> | Resolver: <who> | Clears when: <condition>` in `## Blockers` (impossible checks are conflicts, not dependencies).

## Grading rules (authoring summary)

- **Mandatory vs supporting:** mandatory items are pass/fail and all must pass; supporting items (`met | partly met | unmet | unverified`, or pre-agreed numerical anchors when requested) never offset a mandatory failure.
- **Execution constraints:** state permitted/prohibited actions and safe-stop containment when commands, writes, or external systems are in scope.
- **Amendments:** weakening a mandatory criterion requires the request owner's explicit approval and delta verification; a failed check never justifies weakening its criterion. Closeout result states (`Passed`, `Failed`, `Unverified`, `Blocked`, `Planned` before a later stage is due), surface-tree currency, and assumption closeout (`held`, `invalidated`, `unexercised`) are governed by `assess-done-and-grade`.

## Output structure

Use Markdown; omit empty optional sections (`Workflow Complete`, `Assumptions`, `Blockers`).

```markdown
## Request
<The request, preserved verbatim.>

## Context
<Binding constraints, artifacts, permissions, budgets, and approved amendments.>

## Definition Of Done

### User Outcome Achieved
<Problem, required change, scope/stage, `Deliverables: <backticked created paths>`, and decisive card>

### <Additional capability group, only where needed>
<Cards with all 6 schema fields>

### Workflow Complete
<Mandated process outcomes only; omit when absent>

## How You're Graded
<Mandatory pass/fail rule, supporting rubric, and execution constraints when applicable>

## Assumptions
- **A1** [inferred] <claim>. Source: <derivation>. Invalidated if <observation>.

## Blockers
- **<Affected IDs | Adoption>**: <dependency> | Resolver: <owner or name> | Clears when: <condition>

## Contract Review
- Revision: <id>
- Reviewer: <model family, identity, session, read-only tools used, or none>
- Intake: <clear | review | unresolved> - <reason>
- Exit and basis: <pass | needs-revision | stalled | conflicting | budget-exhausted | NOT RUN> - <summary>
- Budget: <supplied limits or "no budget supplied">
- Escape & coverage dispositions: <author/reviewer candidates, boundary & coverage mappings>
- Findings: <blocking F-IDs, witnesses, and reconciled closure when present>
```

## Working example and limits

[CLI-EXAMPLE.md](CLI-EXAMPLE.md) is a runnable illustrative contract for a CLI task, including execution constraints and assumption handling; it is an example, not an executed test or a requirement for other tasks.
[CONDITIONAL-ACCEPTANCE.md](CONDITIONAL-ACCEPTANCE.md) covers longitudinal metrics and uncontrolled future events.

Limits:
- This skill defines acceptance, not authorization to implement; execution starts only after the confirmation above.
- An immediate read-only answer that leaves nothing behind does not use this skill.
- Do not add a design review, architecture review, or extra sign-off beyond the identity and danger triggers above.
- Do not invent approval, reviewers, thresholds, deliverables, or process obligations.
- Unknown effort, file count, or token cost never moves a task to a lighter standard.
- A contract review `pass` does not establish delivery; only the independent assessment does.
- The author never grades its own delivery; a separate-context `assess-done-and-grade` review does.
- A non-Git artifact binds immutable staged bytes and cannot authorize a PR merge.
