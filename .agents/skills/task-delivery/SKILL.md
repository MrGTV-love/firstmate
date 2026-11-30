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
- Low-stakes, reversible changes use `direct-PR` (push PR, green CI, then `bin/fm-pr-merge.sh`).
  Firstmate never selects or grants `yolo` on its own: the PR merges autonomously only when a current explicit captain instruction or the project registry entry already authorizes `yolo`, and otherwise waits for the standing merge rule or captain approval.

On `no-mistakes` PRs, `no-mistakes` alone owns adversarial DoD, intent, and rubric review, fixes, tests, documentation, push, PR, and CI.
Post-PR `bin/fm-pr-auto-review.py` runs an external review only when `bin/fm-review-record.py verify` is not already satisfied on the pushed PR head, such as `direct-PR` without `yolo` or a quota fallback where `no-mistakes` ran with one model family.
An earlier PASS satisfies the standing merge rule only when `bin/fm-review-record.py` accepts it on the live head (exact head or whole-tree clean merge with base content, with every author family covered).
When pipeline edits to any file or a new pipeline author family make an earlier PASS unqualified, record a qualifying exact-head review before merge; after a FAIL, re-review follows `docs/review-rubric.md`'s scoped closure rules.
Never hold work outside `no-mistakes` for a manual clean verdict, stack serial manual reviews, or infer authority for one from security, architecture, or risk alone.
A separate review or audit is allowed only when the captain explicitly requests that deliverable or the authorized task is a knowledge-only review; one named question remains scoped to that question.
If fast-path risk needs more rigor, escalate whether to use `no-mistakes` instead of inventing a manual gate.
The path's worker, automated gates, and captain approval remain authoritative:

- **no-mistakes** runs the full pipeline through a PR, then waits for the configured merge authority.
- **direct-PR** has the worker push and open a PR without the no-mistakes pipeline, then waits for the configured merge authority.
- **local-only** has the worker stop with a clean ready branch, then waits for the configured merge authority before firstmate uses the guarded fast-forward merge path.
