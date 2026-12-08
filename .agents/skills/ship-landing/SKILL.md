---
name: ship-landing
description: Load before selecting, executing, supervising, or reviewing a task's delivery path, when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
`bin/fm-pr-ready-reconcile.sh` registers the ready signal or the checks-green run's PR from `bin/fm-crew-state.sh <id> --ready-pr`.
If registration is refused, clear the named reason and let the next retry register it, or run `bin/fm-pr-check.sh <id> <PR url>` by hand, which is also the step for a lane with neither automatic reading, such as a green run whose CI monitor has ended without a ready signal, with the PR URL from the ready signal or the resolved checks-green `bin/fm-crew-state.sh` line.
With `config/pr-degraded-watch` present, the armed merge poll also wakes the supervisor once when the ready PR/MR later degrades (failing check, failed head pipeline, merge-train drop) so the worker can be steered to fix it; [`docs/configuration.md`](../../../docs/configuration.md#degraded-pr-watch-configpr-degraded-watch) owns the rule.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
Of those readers only `bin/fm-pr-check.sh` fetches the copy's remotes before it decides, and a no-mistakes pipeline pushes from its own clone, so a no-mistakes ready signal can read blocked until that registration has run: register it before steering.
A refusal that says it could not refresh a remote decided on the last-known refs, so retry it once that remote is reachable.
Otherwise that blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher; it never pushes from its copy.
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and is not gated.
Tell the captain the PR's full `https://...` URL copied from the worker's ready line, the resolved checks-green crew-state line, or the task's `pr=` metadata, a concise outcome summary, and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` (green, in-scope PRs only) and the standing merge rule in AGENTS.md section 7 are the standing routine merge authority.
`bin/fm-pr-merge.sh` enforces commit/run-derived author-group coverage or the captain's recorded live-head merge words through `bin/fm-review-record.py`, whose header owns the rule and its harm-model rationale.
For the next action on a registered PR, use `bin/fm-pr-auto-review.py`, whose header owns the decision from review evidence to guarded merge.
An accepted independent PASS is a landing input, not a request for a new review or for the captain's approval.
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
A `check: merge landed:` wake that ends in the `taskless` tag (an authority tag such as `away` may precede it) names no task: Main's landing home landed its own Firstmate repair PR without a task record, under the taskless landing in [`fm-pr-merge.sh`](../../../bin/fm-pr-merge.sh)'s header.
Report the merged URL as a routine outcome; claim no lease and run no teardown, completion record, or backlog close for it.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.

### PR ready, landing, and teardown

Load `ship-landing` when a ship reports a PR or ready branch, when deciding or monitoring landing, and before task cleanup.

## Firstmate train landing order

Main owns one landing order for this installation's Firstmate publication target, including PRs prepared in repair or secondmate homes.
Before running trains, record their PR URLs, exact heads, dependencies, and intended landing order in Main's durable task notes.
Preparation, review, and CI may run for several trains in parallel; only landing is serial.
Do not insert an unrelated ready PR ahead of an in-flight train without replanning that order and revalidating any affected train.
Other homes, including a standalone repair clone, hand Main the ready PR and its existing review evidence.
Main spawns a landing-record task, reuses qualifying evidence, obtains only missing coverage, lands with `bin/fm-pr-merge.sh <landing-task> <pr-url>`, and tears the task down normally.
When recording an external verdict, name every source-home author model in `bin/fm-review-record.py review --author-groups`.
`bin/fm-pr-merge.sh` owns the mechanical home-routing and landing-lock rules in its header; a routing refusal is a handoff to Main, not a reason to merge directly at the forge.
A single ready PR with no train uses the same Main merge path without creating a train.
The live merge checks, exact-head review (or a PASS carried across a clean base update), and merge authority remain prerequisites, not consequences of a place in the order.

## Delivery path rigor and review coverage

Match delivery mode to blast radius at intake (`AGENTS.md` section 7): `no-mistakes` runs the full pipeline (adversarial DoD, intent and rubric review, fixes, tests, documentation, push, PR, and CI) then waits for the configured merge authority; `direct-PR` pushes and opens a PR without the pipeline then waits for merge authority; `local-only` stops with a clean ready branch then waits for captain approval before guarded fast-forward merge.
Any review coverage that `bin/fm-review-record.py plan` still owes is a landing prerequisite on the settled, published head; that script's header owns the family rule, including the [mixed-family relaxation](../../../docs/configuration.md#mixed-family-prs).
Firstmate may obtain that coverage while CI runs unless a Strict guard-design contract requires green CI first; automatic review waits for green CI.
After a FAIL, re-review follows [the rubric's scoped closure rules](../../../docs/review-rubric.md).
Never hold work outside `no-mistakes` for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
If fast-path risk needs more rigor, escalate whether to use `no-mistakes` instead of inventing a manual gate.
