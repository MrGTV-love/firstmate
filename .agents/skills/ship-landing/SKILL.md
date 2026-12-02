---
name: ship-landing
description: Load when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
The watcher's bounded housekeeping pass automatically registers that ready signal, or a no-mistakes run that `fm-crew-state.sh` reads as `checks green: PR ready for review` naming its PR, through `bin/fm-pr-check.sh`, recording `pr=` and the forge's `pr_head=` when available in the task's meta and arming the merge poll; a refusal raises one `pr-ready-refused:<id>` check wake per distinct reason, so fix the cause it names, then let the ten-minute retry register it or run `bin/fm-pr-check.sh <id> <PR url>` by hand, which is also the step for a lane with neither reading, with the URL copied from the ready signal or resolved checks-green `fm-crew-state.sh` line.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
That blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher; it never pushes from its copy.
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and is not gated.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line, the resolved checks-green crew-state line, or the task's `pr=` metadata, a concise outcome summary, and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` (green, in-scope PRs only) and the standing merge rule in AGENTS.md section 7 are the standing routine merge authority.
`bin/fm-pr-merge.sh` enforces commit/run-derived author-group coverage or the captain's recorded live-head merge words through `bin/fm-review-record.py`, whose header owns the rule and its harm-model rationale.
On a green registered PR, `bin/fm-pr-auto-review.py` checks `bin/fm-review-record.py verify` first: when a passed cross-family `no-mistakes` run (or a carried PASS) already satisfies `verify` with `protected_class=no`, it calls `bin/fm-pr-merge.sh` directly with zero post-PR review reads.
It requests external exact-head reads and records verdicts only when author families remain uncovered or on non-`no-mistakes` PRs, then calls `bin/fm-pr-merge.sh` once covered, so a PR the standing merge rule covers is never reported as awaiting the captain's merge word.
`bin/fm-pr-auto-review.py state <id>` reads the current state and `events <id>` the history (nothing is written to the task's status log), and [Automatic review and merge](../../../docs/configuration.md#automatic-review-and-merge-configreview-runner) owns the review runner setting and every state.
A `fail` or `held:` reading carries a report path or reason for the task's owner, and a merge the pass refuses is retried after ten minutes.
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, never sit silent and CPU-idle for `FM_CHECK_TIMEOUT` (the watcher stops such a check and treats that pass as unknown), then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

For the tested-tree landing rule and its conservative ancestry fallback, see `github_landing_tree_safe` in [`fm-pr-merge.sh`](../../../bin/fm-pr-merge.sh).
Build train N+1 on train N's head so its CI already tests the predecessor's files; after train N lands, the guard can prove the successor's landing tree is unchanged without another head push.
Rebuild successors above any failed or changed train rather than landing their stale combination.
A non-Actions check run (for example Socket Security) can show only its head commit, not a tested landing tree.
The rule proves a landing tree only from complete, verified records, so any missing, unreadable, or unverifiable record stays on the ancestry fallback, and so does the rebase method.
Those cases include a rollup with a legacy commit status; a project whose CI uploads no record; an expired artifact; a recorded base that no longer merges with the head or whose merge does not match its recorded tree; a partial re-run ("Re-run failed jobs") that does not re-run `Plan PR gate`, because CI writes the record only in that job of the attempt that ran it; and bot-authored PRs, because they skip the compliance job, so that check run has no record.

Tear down a ship task only after landing is confirmed, except for the attended recorded-bundle preservation route owned by [`fm-teardown.sh`](../../../bin/fm-teardown.sh)'s header.
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority; follow [`fm-teardown.sh`](../../../bin/fm-teardown.sh)'s captain-words discard contract.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.

### PR ready, landing, and teardown

Load `ship-landing` when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.

## Firstmate train landing order

Main owns one landing order for this installation's Firstmate publication target, including PRs prepared in repair or secondmate homes.
Before running trains, record their PR URLs, exact heads, dependencies, and intended landing order in Main's durable task notes (and optionally in Main's `data/landing-train.txt`, one canonical PR URL per line, which `bin/fm-pr-merge.sh` enforces by deferring a later entry with exit 75 while an earlier entry is still open).
Preparation, review, and CI may run for several trains in parallel; only landing is serial.
Do not insert an unrelated ready PR ahead of an in-flight train without replanning that order and revalidating any affected train.
By default Main is the installation's single landing owner, and other homes hand Main the ready PR; when Main's optional `config/firstmate-merge-owner` designates one local registered maintainer secondmate instead, that designated secondmate merges its own Firstmate PRs directly under Main's root `state/.firstmate-landing.lock` without spawning cross-home landing tasks, and every other home hands ready PRs to that single designated owner.
`bin/fm-pr-merge.sh` owns the mechanical home-routing, designated-owner, train-deferral, and landing-lock rules in its header; a routing refusal is a handoff to the designated owner, not a reason to merge directly at the forge.
A single ready PR with no train uses the same landing owner's merge path without creating a train.
The live merge checks, exact-head review (or a PASS carried across a clean base update), and merge authority remain prerequisites, not consequences of a place in the order.
