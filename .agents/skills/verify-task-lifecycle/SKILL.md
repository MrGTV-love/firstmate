---
name: verify-task-lifecycle
description: Model-check the target task lifecycle with TLA+. Load before changing how a task's phase is derived (bin/fm-crew-state.sh), how the open-loops clock pings or hails the captain (bin/fm_open_loops.py), how a captain answer resets a task (bin/fm-captain-hold.sh), or how a grading verdict moves a task, and when an assigned task went silent or never reached the captain.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify the task lifecycle

This skill checks the target design of the task lifecycle with the TLC model checker.
The design has one phase derived from records the code already keeps, one clock in the task's open-loops row that pings every missed window and hails the captain when a bounded counter runs out, and one grader loop with no firstmate step in it.
It is the design, not the code: every action in the coverage table is target, not yet in code.
The same check fails on six variants, each a real past mistake, so a pass means the design rules each of them out.

Each property holds over every interleaving within the bounds below.

- **`TerminalOrHail` (liveness):** every assigned task ends closed or in a captain hail that Main presented, and after each captain answer it must reach one of those again.
  Harm when broken: a task the captain assigned never finishes and nobody tells them.
- **`EveryOverdueIsPinged` (liveness):** a task that went a whole window of its real phase with no status line, no action on it and no ping is eventually pinged or acted on.
  Harm when broken: a task goes silent with nobody looking at it.
- **`ReviewConverges`:** no task passes the review round cap, a new reject at the cap always files a captain hold, and grading always ends.
  Harm when broken: a review loops or stalls.
- **`FirstmateOffReviewPath` (safety):** grading can always move on without a firstmate step, and no firstmate step moves a task out of grading or fixing.
  Harm when broken: review waits on firstmate.

## The design it checks

- The phase is derived on each read, first match wins: `closed`, `waiting-captain`, `waiting-firstmate`, `waiting-external`, `landing`, `fixing`, `grading`, `running`, `queued`.
  A dead endpoint outranks a declared pause.
- The clock refreshes the task's row from the derived phase.
  A phase change starts a fresh window, resets `misses` and counts one entry.
  A missed window pings once and counts one miss.
  `K` misses or `C` entries file a captain hold, and in `waiting-captain` a missed window re-pings without escalating.
  A pause's first window is capped at MaxWait.
  Worker status lines are evidence in the ping, never a reset.
  The clock never stops, kills or relaunches anything.
- A captain answer clears the hold and resets both counters.
  `drop` closes the task, `amend` re-pins the contract and restarts the rounds, `retry` allows one more fix round, and `resume` changes no record.
  An answer starts a fresh window.
- `fm-grade.sh` writes the verdict and sends a reject's report to the worker itself.
  The reject that reaches `RoundCap` hails the captain instead.
  The grader does not grade while the round-cap hold is open.

## What the model covers

| Model action | Target code | Status |
| --- | --- | --- |
| `PhaseOf` | the phase table in `bin/fm-crew-state.sh` | target, not yet in code |
| `Sweep`, with `Refresh`, `Deadline` and `Filed` | the clock fields of the task's `open-loops.json` row, refreshed by `bin/fm_open_loops.py`; one `check: deadline` wake per missed window; holds filed through `bin/fm-captain-hold.sh` | target, not yet in code |
| `Tick` | time passing against the row's `due` | target, not yet in code |
| `Report`, `Pause`, `Finish`, `Die` | worker status lines and endpoint death, read by the clock as evidence only | target, not yet in code |
| `Spawn`, `Relaunch`, `ObtainEvidence` | firstmate's decisions: `bin/fm-spawn.sh` after a capacity refusal, `bin/fm-control.sh <id> relaunch`, and obtaining the evidence a blocked verdict names | target, not yet in code |
| `Grade` | `bin/fm-grade.sh` writing `state/<id>.verdict.json` and sending a reject's report | target, not yet in code |
| `Merge` | the merge observation that closes a ship | target, not yet in code |
| `Answer` | `bin/fm-captain-hold.sh` recording an answer's outcome: drop, amend, retry or resume | target, not yet in code |
| `Drain` | `bin/fm-wake-drain.sh` presenting an open captain hold | target, not yet in code |

There is no sync commit yet.
When a change implements an action, replace that row's status with the code lines and the commit they were last confirmed at.

## Past mistakes it fails on

Each variant sets `Variant` to one mistake, and `check.sh --all` confirms that each violates exactly the properties on its `Violates:` line.

| Config | Mistake | Violates |
| --- | --- | --- |
| `variants/dead-endpoint.cfg` | The clock skips a dead endpoint whose worker paused, as `silent_report` and `recorded_stop` in `bin/fm_open_loops.py` do today. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/pause-outranks-death.cfg` | A declared wait matches before the dead-endpoint row, and the clock trusts the pause's unbounded until. | `EveryOverdueIsPinged`, `TerminalOrHail`, `ReviewConverges` |
| `variants/no-round-cap.cfg` | No review round cap, as `FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS=0` or an unreadable review history allows today. | `ReviewConverges` |
| `variants/hail-once.cfg` | The clock hails only when entries equals `C`, and an answer keeps entries. | `TerminalOrHail` |
| `variants/status-resets-due.cfg` | Any worker status line re-arms due, so chatter keeps a looping worker looking alive. | `TerminalOrHail`, `ReviewConverges` |
| `variants/firstmate-relay.cfg` | A reject reaches the worker only through a firstmate relay, as a post-PR review FAIL does today. | `FirstmateOffReviewPath` |

The `dead-endpoint.cfg` path for `EveryOverdueIsPinged` ends in its mistake: the worker pauses, its endpoint dies, and time passes with no ping.
A variant that strands a task in a phase also breaks `ReviewConverges` when that phase is `grading`, because a stalled grader's phase ends only through the clock.
The pause-before-death order alone only delays the ping, because the MaxWait cap still fires; it costs the ping only with an uncapped until.
A worker that dies after its `done:` derives to its review phase rather than `waiting-firstmate`, so a dead worker in `fixing` is pinged on the fixing budget.

## Scope and bounds

- Bounds: one task, `K=2`, `C=6` and `RoundCap=2`, which is 48,021 distinct states.
- One task, not two: no action reads or writes another task's row except `Drain`, which presents every open hold at once, so each property holds for any number of tasks exactly when it holds for one.
  Two tasks are the product of two independent copies, about 2.3 billion states: a two-task run checking only `TypeOK` had found 11.8 million after 90 seconds and was still growing.
  Add a second task when an actor shared between tasks arrives, such as one keeper serving every task or one notification channel.
- Time is abstract: every window is one `Tick`, so the model proves that a ping comes, not when.
  The ping-time bound belongs to behaviour tests at production constants.
- Fairness: only `Tick`, `Sweep` and `Drain` are weakly fair.
  Workers, graders, firstmate, the captain and the forge may stall forever, and a worker may die at any step.
- `Hailed` means a filed captain hold that Main's drain presented, so `TerminalOrHail` rests on Main's drain being weakly fair, as today's design does.
- A live worker's declared pause is announced, not silent, so `EveryOverdueIsPinged` never counts it overdue; the MaxWait ping that ends such a pause is checked through `TerminalOrHail`.
- Left out, because the model would treat each exactly like something it has: a `blocked:`, `needs-decision:` or `failed:` status (a `waiting-firstmate` source that only firstmate clears, like a dead endpoint), a pause whose until falls inside MaxWait (one more finite window), dated and `blocked-by` holds (the same `waiting-external` row), the fleet-ledger rows, and the budget numbers.
- A pass covers this model at these bounds, not the shell scripts.

## Run it

```sh
.agents/skills/verify-task-lifecycle/check.sh                             # the target design
.agents/skills/verify-task-lifecycle/check.sh variants/dead-endpoint.cfg  # one past mistake
.agents/skills/verify-task-lifecycle/check.sh --all                       # the target and every variant
```

A config path is relative to this folder.
Exit 0 means every property holds.
On a violation, `check.sh` reruns TLC once per property, because TLC names a violated invariant but not a violated temporal property; it prints each violated property with TLC's path to it and exits 12 for safety or 13 for liveness.
`--all` exits 0 only when the target passes and every variant violates exactly its `Violates:` properties.
On 2026-12-04, with TLC 2.19 and OpenJDK 27, the target run took about 6 seconds; on 2026-12-05, with single-worker reruns, `--all` took about two minutes.
A safety violation's path is the shortest one; a liveness violation's path is a lasso whose prefix may wander and differ between runs, so read the cycle at its end.
It needs a Java runtime (`brew install openjdk`) and TLC 2.19 from the TLA+ Toolbox (`brew install --cask tla+-toolbox`); `FM_TLA_JAVA` and `FM_TLA2TOOLS_JAR` override the paths.

## Using it on a change

1. If your diff changes the phase derivation, the clock's refresh, ping or hail, how a captain answer resets a task, or how a verdict moves a task, this skill applies.
2. Mirror the change in the matching action of `TaskLifecycle.tla`.
3. Run `check.sh --all`: the target passes and every variant fails as recorded, so any difference is new.
4. Tell a real bug from a modelling error by replaying the counterexample against the code, step by step.
   If every step is something the code can do, it is a bug; report it with the path in the code's words and do not weaken the property.
   If a step is something the code cannot do, the model is wrong; fix the action and name the code that rules the step out.
5. When an action matches its code, replace its status in the coverage table with the code lines and the commit.
