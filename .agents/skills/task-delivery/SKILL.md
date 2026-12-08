---
name: task-delivery
description: Load before selecting, executing, supervising, or reviewing a task's delivery path.
user-invocable: false
metadata:
  internal: true
---

# Task delivery

The selected delivery path owns its own rigor.
Match delivery mode to blast radius at intake rather than running the full pipeline uniformly:

- High-stakes changes (peer-review bar or meaningful failure harm) use `no-mistakes` (cross-family review inside the gate, green CI, then `bin/fm-pr-merge.sh`).
- Multi-caller, state-machine, or guard designs run the fast pre-code different-family check on `case-plan.json` and `design.md` before coding, then run `no-mistakes` once.
- Low-stakes, reversible changes use `direct-PR` (push PR, green CI, single post-PR review, then `bin/fm-pr-merge.sh`).
  Firstmate never selects or grants `yolo` on its own: the PR merges autonomously only when a current explicit captain instruction or the project registry entry already authorizes `yolo`, and otherwise waits for the standing merge rule or captain approval.

On `no-mistakes` PRs, the pipeline owns adversarial DoD, intent and rubric review, fixes, tests, documentation, push, PR, and CI.
After publication, follow [Ship landing](../ship-landing/SKILL.md), not a separate review step in the delivery plan.
Any review coverage that `bin/fm-review-record.py plan` still owes is a landing prerequisite on the settled, published head; that script's header owns the family rule, including the [mixed-family relaxation](../../../docs/configuration.md#mixed-family-prs).
Firstmate may obtain that coverage while CI runs unless a Strict guard-design contract requires green CI first; automatic review waits for green CI.
After a FAIL, re-review follows [the rubric's scoped closure rules](../../../docs/review-rubric.md).
Never hold work outside `no-mistakes` for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
If fast-path risk needs more rigor, escalate whether to use `no-mistakes` instead of inventing a manual gate.
The path's worker, automated gates, and captain approval remain authoritative:

- **no-mistakes** runs the full pipeline through a PR, then waits for the configured merge authority.
- **direct-PR** has the worker push and open a PR without the no-mistakes pipeline, then waits for the configured merge authority.
- **local-only** has the worker stop with a clean ready branch, then waits for the configured merge authority before firstmate uses the guarded fast-forward merge path.
