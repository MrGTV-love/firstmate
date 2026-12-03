# The guard spec

This is the normative contract for every guard that can block, refuse, warn, or
silently fail an agent in Firstmate.
`data/guard-audit-2026-10-22.md` is the audit that produced it; this file is the
owner of the fields, the rules, the tiers, the event schema, and the retirement
threshold.

A guard that cannot fill these fields does not ship.
This file is also the single owner of the bad-guard policy below.

## Policy statement

A guard exists to stop one named harm, and it must test that harm, not a stand-in for it.
When a guard blocks work the owner wants, the guard is the defect.
Nobody routes around it, nobody adds a bypass flag, and nobody offers "loosen it" as a choice.
First, find and fix the process that keeps producing the blocked situation.
Then change the guard so it tests the real safety property, or remove it when the harm is gone or it costs more than it saves.
Widening a guard is not a fix, because it keeps the wrong test.
Every refusal names the proof it accepts and the step that finishes the work.
Every refusal and every escape is logged, so a bad guard shows in the numbers before anyone has to notice it.

## Bad-guard handling

Here, Main means the supervising firstmate and the owner means the captain, not the implementation file named by the registry's `owner` field.

### When a guard is flagged bad

Any one of these flags a guard for review:

- A bypass, waiver, force or environment escape is used.
- A refusal is cleared by an action that changes nothing real, such as a merge commit whose tree equals its first parent's, or a re-run.
- A widening PR is opened.
- The same task and rule are denied again after a clear.
- A refusal names no completing step.
- A deny-only guard cannot be measured.
- Metrics nominate a cut.
- Someone reports a misfire.

### Who decides

Main triages in the same session: a one-line misfire report to the owner, and a backlog item naming the guard id and rule.
Main decides **Keep**, **Redesign** or **Remove** on the owner's criteria:

- Harm: severity and likelihood.
- Reversibility.
- Who acts on the refusal: a prompt to a headless worker acts as a deny.
- Cost: false blocks, delay and invited workarounds.
- Real catches.
- Overlap, including whether one better check can replace several.

Record the decision in `data/<id>/report.md` and the registry's `retirement_decision`.
The owner decides when a change alters an `AGENTS.md` hard rule or accepts more irreversible risk, such as redefining "landed" for teardown.
Delivery follows the normal PR path; the [shared review rubric](review-rubric.md#review-outcomes) owns the review's widening-without-reassessment failure rule.
A reassessment is not permission to keep the wrong test by widening it; the policy statement governs the redesign.

### Required response

Follow the [policy statement's process-first order](#policy-statement), then redesign the guard to test the real property or remove it through the [cut procedure](#cut-procedure).
Meanwhile the blocked work takes the guard's named remedy or waits.
Never present a loosening as an option before the process fix, and never stack a second guard over a script that already makes the same check.
The [required detection](#required-detection) below makes misfires visible; a flag opens review, not an automatic guard disablement.

## Registry

The machine-readable registry is `docs/guards/registry.json`.
It is checked in, reviewed like code, and validated in-process by `bin/fm_guard_audit.py`.
The retirement changelog is `docs/guards/retired.json`, owned by the same validator.
The ratchet allowlist is `docs/guards/lint-allowlist.json`, and it may only shrink.
Guards registered after the initial audit are named in the registry's `beyond_audit_active` list, so `bin/fm_guard_audit.py --counts` keeps the audited population arithmetic exact.
An inventory family already represented by a registry id binds semantic emissions to that id rather than creating a duplicate registration.
A separately named subpredicate can retain its own registry invariant even when its refusal already enforces a broader registered guard.
Registration describes existing enforcement; it grants no runtime permission, adds no retry loop, and does not imply new telemetry.
Entries for uninstrumented families explicitly distinguish their existing caller diagnostics and per-invocation refusal from an implemented event emitter or cross-invocation counter.

`bin/fm_guard_audit.py` also owns the wiring and retirement proofs: every hook registration resolves to a file that exists, every retired guard has zero live references, and no removed guard is silently resurrected.

## Fields

```
id:            short-slug, unique, stable across renames of the owner
owner:         one host file, or one library the host sources, never "whoever wrote it"
invariant:     one sentence, one behavior, no "and"
layer:         impossible-by-construction | machine-check | runtime-block | runtime-warn | prose
source:        the exact authoritative path or command the decision reads
trigger:       the precise condition, with the values that make it true
decision:      allow | deny | warn, plus the fail direction when the source is unreadable
remedy:        the exact runnable command that clears it, expanded for this home
budget:        max consecutive blocks per turn, and what happens after
telemetry:     one event per rule decision, guard, rule, task, session, decision, source_ok, elapsed_ms, cleared_by
test:          the fixture that proves both the block and the pass; a comma-separated list when the proof spans files, naming at least one file; each item loses only its outer spaces and tabs and must exist exactly as written
```

Registry-only fields carry what the audit scores: `tier`, `harm`, `exemptions`, `proxy`, `proxy_reason`, `precheck_gap`, `instrumented`, and `emitters`.
`emitters` lists host files that take the guard's decision and emit its event when the invariant is defined in a library the host calls; the writer call is then proven in the emitter rather than in the owner.
Optional `sites` entries provide phased fallback selectors (`{file, match, within?}`) while runtime modules migrate to semantic `<guard_id>` emission; see [Refusal sites](#refusal-sites).
An active guard added after the audit is named in the registry's `beyond_audit_active`, and a retirement beyond the audit is listed in its `beyond_audit_retired`; both stay outside the audited inventory that `bin/fm_guard_audit.py --counts` balances against `audited`.

`retirement_decision` records the outcome, date and reason for the [bad-guard decision](#who-decides), in the form `<keep|redesign|cut> YYYY-MM-DD: <reason>` (`cut` is Remove).
It is not limited to metrics nominations; any flag in that policy can require a decision.
A decision judges the evidence through its date and stands until that evidence changes, never on the date alone.
`bin/fm-guard-metrics.sh --undecided` compares only the events after that date with the window the decision judged, the last 30 opportunities through that date.
It nominates the guard again when those newer events hold a deny, warn, override, bypass or other non-allow decision, or when they meet the [retirement rule](#retirement-rule) on their own as a quiet window while the judged window held a fire (a deny or warn), a fire rate that changed to zero.
A decision carries a date and no time, so every event on its date belongs to the window it judged: a deny on that same date does not re-nominate the guard, and a deny on any later date does.
Quiet events after a decision that judged a quiet window never re-nominate the guard, and a fire older than the judged window never does either; a `keep` or `redesign` never hides a nomination backed by new evidence.
A nominated guard with no decision, or with one that does not start with an outcome and a date, is still waiting for judgment.

`remedy` is rendered text, not a pointer. Every remedy contains at least one
executable token: a repository path that exists, a `bin/` invocation, or a shell
command. Placeholders are `<angle-bracketed>` and name what the caller supplies.
A repository path in a remedy must exist when the lint runs. Home-private paths
under `config/`, `state/`, and `projects/` are named but not required to exist,
because the captain or the runtime creates them per home.

## The nine rules the lint enforces

1. **One invariant, one owner.** Two guards may not declare the same invariant.
   The lint compares normalized invariant strings and owner paths.
2. **No block without a remedy.** The remedy must contain an executable token,
   not only prose, and every repository path it names must exist.
3. **Name the source.** A proxy source is legal only with `proxy: true` and a
   `proxy_reason` that explains why the authoritative source is unavailable.
4. **Declare the fail direction.** Unreadable source is either `closed` or
   `open`, stated per guard, never defaulted silently.
5. **Declare a block budget.** One block per turn and at most three per episode
   is the default. After the budget, the guard warns and escalates to a human
   decision rather than looping.
6. **No post-hoc guard where a pre-check exists.** A guard that runs after the
   write carries `precheck_gap` naming why the condition was not knowable
   earlier, or it does not carry `layer: runtime-warn-after-write`.
7. **Wiring is tested.**
   The registry's spec path and every owner path, test path, and hook registration resolve to an existing file; `bin/fm_guard_audit.py` fails the build when one does not.
8. **Every Firstmate guard decision point emits one event per decision.**
   An instrumented guard that emits no event, or that never fires across 30 real opportunities, enters the cut list at the next threshold.
   A guard is not exempt because it was hard to write.
9. **Every exemption is a demotion candidate.**
   A path or case exemption requires a derivation comment and an open demotion id.
   The validator reports the count per guard, because a guard with many exemptions is admitting its source is a proxy.

Rules 1 through 9 are mechanically checked by `bin/fm_guard_audit.py`.
A rule that cannot be checked mechanically belongs in the reviewer's checklist, not here.

## Refusal sites

Runtime modules bind guard refusals to `docs/guards/registry.json` by stable semantic `<guard_id>` tokens rather than exact prose substrings or per-file occurrence counts.
`bin/fm_guard_audit.py` scans the runtime files git tracks or would track (`bin/`, `scripts/`, `.claude/`, `.codex/`, `.cursor/`, `.dsh/`, `.grok/`, `.omp/`, `.opencode/`, `.pi/`, `.kimi/`, plus registry `owner`, `emitters`, and `sites` files) in a single pass and recognizes three canonical refusal token forms:

- Helper calls: `fm_refuse <guard_id> <message> [remedy]` and `fm_refuse_format` in `bin/fm-refuse-lib.sh` (alongside the 7/8-argument friction-ledger overload), `fm_refuse(guard_id, message, *, remedy=None, file=sys.stderr)` in `bin/fm_refuse.py`, and `fmRefuse(guardId, message, options?)` in `bin/fm_refuse.mjs`.
- Literal refusal markers: `REFUSED [<guard_id>]:` and `REFUSED: guard=<guard_id>` outside comments and docstrings.
- Source-level semantic tags: `# fm-guard: <guard_id>[, <guard_id>...]` or `// fm-guard: <guard_id>[, <guard_id>...]` for exact-stderr-pinned legacy lines and declarative YAML configurations.

Guard telemetry (`bin/fm-guard-event.sh <guard_id> <decision>`, `fm_guard_event`, module-level `GUARDS` telemetry maps in Python, and a JavaScript or TypeScript process call whose arguments name the `fm-guard-event.sh` writer directly before a literal `<guard_id>`) is not a refusal site and never satisfies E1 through semantic discovery; its `<guard_id>` is still checked by E2.
Inside a shell file, a heredoc fed to `python`, `node`, `bun`, or `deno` is scanned as that language, a heredoc fed to `bash`, `sh`, or `zsh` is scanned as shell, and any other heredoc body is data in which only the literal `REFUSED` markers count.
String data is not a refusal site either: a helper call, telemetry call, or writer array that starts inside JavaScript or TypeScript string or template-literal text (outside a `${...}` expression) is ignored, and so is a `# fm-guard:` tag or a helper or telemetry command on a shell-file line that begins inside a multi-line quoted string, `${...}` expansion, or `((...))` arithmetic; the literal `REFUSED` markers still count in both places.
Help text is not a refusal site either: a token of any form above, telemetry included, inside the file's own `usage`- or help-named function (including a JavaScript or TypeScript function expression or arrow function, block- or expression-bodied, bound to such a name), shell help-flag `case` arm, or Python help-flag `if` branch is neither E1 evidence nor an E2 finding; shell and JavaScript or TypeScript help boundaries are lexed with quotes, escapes, parameter expansions, command substitutions, comments, and heredocs respected so braces or terminators inside strings neither end a help range early nor mask executable code on the same or later lines, while embedded heredoc code has no help ranges of its own.

Uppercase pilot friction-ledger family identifiers (`FM-[A-Z0-9-]+`) remain excluded from lowercase-kebab registry ID checks (`^[a-z0-9][a-z0-9-]*$`).
During phased migration, a guard may still carry `sites` selectors (`{file, match, within?}`) in `docs/guards/registry.json`, with no per-file `count` or hash `key` pins; `bin/fm_guard_audit.py` checks `file` first and falls back only to the guard's own `owner` and `emitters` files that no selector of the guard names as its `file` when a monolith is split, while a selector that matches nothing there (or matches only comment, docstring, `--help`, or `usage` text) fails E1 as stale.
A selector `file` must resolve inside the repository: an absolute or `..` path that leaves the root fails E1, and neither the audit nor `--auto-tag-sites` reads or rewrites a selector, `owner`, or `emitters` path outside it.
The same boundary covers every scanned file: one whose resolved path leaves the repository, such as a symlink under `bin/` to an outside file, is not read, so its tags, helper calls, and markers are neither E1 evidence nor E2 findings, while a symlink to a file inside the repository is still read.
Each selector is a separately required location, so one stale selector fails E1 even when another selector or a semantic token of the same guard still resolves.
A selector that matches a telemetry line (a shell, Python, or JavaScript or TypeScript guard-event writer call, `fm_guard_event`, `guardEvent(`, `GUARD_EVENT_WRITER`, or a Python `GUARDS` telemetry map entry) still requires that telemetry site to remain present, while never counting toward E1's required live refusal site; an unrecognized custom wrapper helper that does not directly invoke the writer on the matched line still counts as a legacy site.
`bin/fm_guard_audit.py --auto-tag-sites` deterministically inserts inline semantic tags at legacy sites and removes migrated `sites` blocks; a guard keeps its `sites` when it carries more than one selector, already has a semantic site, or has any selector matching a telemetry line, because a guard-wide tag would stop proving each required location, when the tag would land above a `#!` shebang on line 1, or when any target line sits inside a heredoc body, a multi-line string or command substitution, or a block comment, where a comment line would change or break the host code, or in a Perl, jq, YAML, TOML, JSON, or unrecognized file, where the codemod cannot prove a comment line safe (hand-written tags there are still recognized).

Rules E1, E2, W1, X1, and S5 are mechanically checked alongside R1 through R9:

- **E1** Every active non-prose guard in `docs/guards/registry.json` resolves to at least one live non-telemetry refusal site via semantic `<guard_id>` discovery or phased legacy `sites` fallback, and every declared `sites` selector remains matched (including preserved telemetry selectors, which must stay present without satisfying the live refusal-site requirement on their own).
- **E2** Every explicit lowercase-kebab semantic `<guard_id>` emitted in runtime code, by a refusal or by telemetry, belongs to `docs/guards/registry.json`.
- **W1** Every script path referenced by a harness hook registration resolves to an existing file under the repository root; only tracked registration files and those named by `--registrations` are read, so an untracked draft is ignored.
- **X1** Every retired guard ID in `docs/guards/retired.json` has zero live references outside `retired.json` and its own `retirement_test` after masking literal occurrences of `retirement_test`.
- **S5** A malformed `docs/guards/lint-allowlist.json`, including one whose `allowed` is missing or not an array, fails `enforce` and `new-or-touched`, and no allowlist entry can waive that finding; in `new-or-touched` mode, the allowlist at `schema_version` 2 may also only shrink against `--base`.

## Tiers

Cost, 0 to 9:

- source quality: authoritative 0, proxy 1, unverifiable 2
- trigger precision: narrow 0, medium 1, broad 2
- remedy: exact actionable command 0, pointer only 1, none 2
- can block more than once in a row: +1
- shares its invariant with another guard: +1
- documented false-positive evidence: +1

Value is expected value, not nominal harm: irreversible 2, reversible 1, style
only 0, negative when the guard silently cannot fire and the gap is undocumented.

- **A, cut or repair**: style-only value; or reversible value at cost 5 or more;
  or unverifiable source at cost 3 or more.
- **B, fix the interface**: value 2 at cost 3 or more; or value 1 at cost 3 to 4.
- **C, keep**: value 2 at cost 2 or less; or value 1 at cost 2 or less.

A reversible action can still be expensive to reverse, such as a wasted worker
launch, so the cut threshold for reversible guards is cost 5, not cost 1.

## Instrumentation

One JSON line per rule decision, appended to `state/guard-events.jsonl`:

```json
{"ts":"2026-10-31T12:00:00Z","guard":"spawn-worktree-isolation","rule":"isolated-worktree","task":"task-a","version":"1","system":"firstmate","session":"task-a","decision":"deny","source_ok":true,"elapsed_ms":14,"cleared_by":"","repeat":1,"override":false,"head":"","base":"","actor":"main","opportunity":true}
```

`bin/fm-guard-event.sh` is the single best-effort writer; its header owns the CLI.
An affected task supplied by the emitter takes precedence over the invoking worker's task.
The session is that task id, otherwise the physical home plus the harness session; an unavailable harness session is explicitly `unattributed`, never a new process id.
Claude's `CLAUDE_CODE_SESSION_ID` is accepted only through the ancestry validation owned by `bin/fm-session-lock-lib.sh`, so an inherited id from another harness is not borrowed.
`rule` defaults to the guard id for legacy emitters, and legacy rows without a task cannot prove task-level recurrence.
The merge refusals the read-only detector reads (`MERGE_REFUSAL_GUARDS` in `bin/fm-guard-workarounds.py`) record `head` and `base`; empty fields are missing evidence, not an inferred commit or branch.

A guard records allows as well as denies so opportunities are observable.
A waiver records `override: true` only when it changed the outcome, so an unused `--allow-red`, `--allow-missing`, `--allow-api-key` or `--attended-override` writes no escape; teardown `--force` skips the landed-work check without reading it, so each forced teardown that reaches that check records one escape; a skipped check records decision `bypass` and its activation rule, except that Firstmate's own supervised re-execs set `FM_SPAWN_NO_GUARD`, `FM_SKIP_SECONDMATE_INHERIT` or `FM_SKIP_SECONDMATE_SYNC` to `internal`, which skips the same check and records nothing.
`actor` is the class of the caller: `gate`, `worker` (it has `FM_TASK_ID`) or `main`.
An operation that writes one row per rule counts as one opportunity at guard level; its extra rule rows carry `opportunity: false`.
A bypass is an escape record, not an additional inspected opportunity, and an override is a reassessment signal rather than proof of a false positive.
The manual-backlog skip is selected by `config/backlog-backend`; `FM_BACKLOG_TRANSITION_SKIP` is its output reason, not an environment switch.
The registry also names existing optional surfaces whose bypasses are visible but whose ordinary decisions remain uninstrumented.
Telemetry failures, unavailable writers and nonregular log targets must never prevent the guarded action or change its verdict.
The writer never creates a home: without an explicit log, a home with no state directory gets no row, so a later home check still refuses.

`bin/fm-guard-metrics.sh` owns guard/rule metrics and the retirement rule; its header owns the CLI and output fields.
It groups repeated denies by task and rule across harness sessions, and an allow for another task, rule or actor class cannot clear a refusal.
The refusal-to-bypass ratio is escape records plus distinct workaround signatures divided by denies, with a record carrying both `bypass` and `override` counted once.
No durable workaround feed exists yet, so the ratio counts escape records only unless detector JSON is supplied with `--workarounds`; without it `workarounds` is null (not measured), never zero evidence.
The ratio is undefined (`null`) when there are no denies, rather than zero evidence of escapes.
Deny-only rows and guards with no recorded events in the fixed 30-day window remain visible without inventing opportunities.

`bin/fm-guard-workarounds.py` owns read-only detection of tree-equal merges and base-merge-only head changes after a task/head-bound refusal.
Its header owns the bounded first-parent scan, local metadata scope, base resolution and required evidence; JSON output can be supplied to the metrics reader without changing the event log.
A tree-equal merge is a signature, not proof that a guard caused it, and a base-merge-only signature requires every intervening commit to be a merge from the recorded base lineage.
The watcher runs the detector detached and single-flight at each heartbeat, so a slow worktree read cannot hold its poll.
Each run first removes the previous report, then publishes its own finished report to `state/.guard-workarounds-next` by rename, so the file is absent while a run is in flight or after a failed run.
That report is file output only: no wake presents it to Main, so a new signature is seen only by reading that file or running the detector.
Neither detection nor metrics changes refs, waives a refusal or disables a guard.
The behavior entry point is `tests/fm-guard-telemetry.test.sh`.
Turns-to-clear and tool-calls-to-clear remain the real cost unit because an agent clears the block.

## Required detection

These are required detection targets, not a claim that all telemetry, detectors, lint or surfacing described here are already implemented.
The instrumentation example above describes the existing event shape; detection changes follow the normal PR path without changing guard permissions as part of this policy documentation.

### Events

[Instrumentation](#instrumentation) owns the implemented event schema, session key, override, bypass and allow contract.
These records expose existing escapes; they do not authorize their use or new bypass flags.

### Metrics

[Instrumentation](#instrumentation) owns the implemented per-rule, refusal-to-bypass, repeated-deny, deny-only and zero-event metrics.

### Workaround detection

[Instrumentation](#instrumentation) owns the implemented tree-equal merge and base-merge-only detectors.
Heartbeat detection must stay read-only and must also flag:

- A tree-equal merge on a train branch, because the heartbeat scan reads only ship and scout task records.
- A widening PR, identified by the review record's `--widens-guard yes`.

### Lint

The site-level remedy check must require the printed refusal to carry an executable next step.
Migrate remaining legacy `sites` selectors to semantic `fm_refuse` calls or `# fm-guard:` tags as runtime modules are refactored; the emission contract is described under [Refusal sites](#refusal-sites).

### Surfacing

The session-start digest must surface the bypass ratio and repeat-deny counts above threshold, one line per guard.
Weekly adjudication of `state/friction.jsonl`, including unknown rows, must close the loop.

### Review thresholds

These thresholds are design choices, not measured findings:

- Any override or workaround signature opens a review item at once.
- Two adjudicated false blocks in seven days also open a review item.
- Never auto-disable a guard.

These review triggers do not wait for the opportunity minimum in the existing retirement nomination rule below.

## Retirement rule

A guard enters the cut list when any of these holds across at least 30 real
opportunities of the operation it inspects:

- zero denies and zero warns (it never fired)
- override rate above 20%
- median turns-to-clear greater than 3
- the same incident recurs after a clear

The only exception is irreversible harm, which exempts a guard from the first two
conditions and never from the third.

## Cut procedure

Every deletion ships a retirement test named for the guard id that asserts the previously blocked action now passes, one changelog line in `docs/guards/retired.json`, and one commit per guard inside a batched change.
`bin/fm_guard_audit.py` then proves the id has zero live references.

## Ratchet

`bin/fm_guard_audit.py` runs in three modes:

- `report` prints violations and always exits 0.
- `new-or-touched --base <ref>` fails for guards added or changed since the base that carry an unallowlisted finding under their literal id, for deleted emission sites on changed runtime files, for unregistered semantic guard IDs (`E2`), for broken wiring or resurrected retired IDs (`W1`, `X1`), and for an allowlist that grew or is malformed (`S5`), so new work cannot add debt.
- `enforce` fails on every violation not listed in the allowlist, on any missing wired path or resurrected retired guard, and on an allowlisted entry whose violation no longer occurs, because that entry is stale.

The `guard-lint-touched-registry` registry entry owns the fail-closed contract for an unavailable base or unreadable current registry.

Once the base allowlist is at `schema_version` 2, `bin/fm_guard_audit.py` fails any entry the base does not hold, so `docs/guards/lint-allowlist.json` can only shrink and stays empty at steady state.
CI runs `enforce --counts` on every change and `new-or-touched` against the pull request base.
