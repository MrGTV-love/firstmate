---
name: task-delivery
description: Load before selecting, executing, supervising, or reviewing a task's delivery path.
user-invocable: false
metadata:
  internal: true
---

# Task delivery

All remote-backed ship tasks use the 4-stage `direct-PR` delivery pipeline, while local repositories with no remote use `local-only`.
Guard designs still run the fast pre-code different-family check on `case-plan.json` and `design.md` before coding, then deliver through the same 4-stage `direct-PR` path.
Firstmate never selects or grants `yolo` on its own: a `direct-PR` PR merges autonomously only when a current explicit captain instruction or the project registry entry already authorizes `yolo`, and otherwise waits for the standing merge rule or captain approval.

The four stages are:

1. **Stage 1 - Build and pre-push fast gate (single worktree).**
   Before pushing, grep all callers and tests for any changed contract, signature, key, or message string so fail-fast CI is never used as a one-test-at-a-time finder.
   Run `bin/fm-prepush-check.sh` and only the touched test scripts via `bin/fm-test-run.sh` (never broad local sweeps), then push and open a non-draft PR (`<= 40` lines in the body) immediately.
2. **Stage 2 - Parallel PR CI and read-only cross-family review.**
   Launch read-only cross-family review immediately on PR open in parallel with PR CI, never waiting for CI to turn green first (`bin/fm-review-record.py`'s header owns the family rule, including the [mixed-family relaxation](../../../docs/configuration.md#mixed-family-prs)).
   After a `FAIL`, re-review follows [the rubric's scoped delta-closure rules](../../../docs/review-rubric.md) (check only prior open finding IDs plus the incremental fix diff).
   On a Stage-2 CI failure, route any attempt-1 `CI_OUTAGE` (exit `30`) rerun through `bin/fm-ci-rerun.py --run-id <run-id>` once on the same SHA without pushing a new commit or triggering a re-review; never auto-rerun `PRODUCT_DEFECT` (exit `10`), `POLICY_REFUSAL` (exit `20`), or `run_attempt >= 2`.
3. **Stage 3 - Atomic merge on green.**
   Follow [Ship landing](../ship-landing/SKILL.md) to merge via `bin/fm-pr-merge.sh` once required CI checks are green and an exact-head qualifying `PASS` is recorded.
4. **Stage 4 - Teardown and parallel throughput.**
   Tear down landed copies promptly and fan out independent work across parallel worktrees instead of sitting idle on one PR's CI timer.

Never hold work for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
The path's worker, automated gates, and captain approval remain authoritative:

- **direct-PR** has the worker verify locally with `bin/fm-prepush-check.sh` and touched tests, push, and open a non-draft PR immediately, then runs parallel CI and cross-family review before landing via `bin/fm-pr-merge.sh`.
- **local-only** has the worker stop with a clean ready branch, then waits for the configured merge authority before firstmate uses the guarded fast-forward merge path.
