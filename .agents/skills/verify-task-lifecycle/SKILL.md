---
name: verify-task-lifecycle
description: Model-check the target task lifecycle and merge gate with TLA+. Load before changing how a task's phase is derived (bin/fm-crew-state.sh), how the open-loops clock pings or hails the captain (bin/fm_open_loops.py), how a captain answer resets a task (bin/fm-captain-hold.sh), how a grading verdict moves a task, or what bin/fm-pr-merge.sh or bin/fm-merge-local.sh check before a merge, and when an assigned task went silent, never reached the captain, or merged on evidence that did not cover what landed.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify the task lifecycle

This skill checks the target design of the task lifecycle and of the merge gate with the TLC model checker.
The lifecycle (`Spec`, `TaskLifecycle.cfg`) has one phase derived from records the code already keeps, one clock in the task's open-loops row that pings every missed window and hails the captain when a bounded counter runs out, and one grader loop with no firstmate step in it.
The merge gate (`GateSpec`, `MergeGate.cfg`) checks every fact a merge needs on the live head and base tip, re-reads both just before the forge call, and reports a merge only once the forge shows it.
It is the design, not the code: every action in the coverage table is target, not yet in code.
The same check fails on fourteen variants, each a real past mistake, so a pass means the design rules each of them out.

Each property holds over every interleaving within the bounds below.

- **`TerminalOrHail` (liveness):** every assigned task ends closed or in a captain hail that Main presented, and after each captain answer it must reach one of those again.
  Harm when broken: a task the captain assigned never finishes and nobody tells them.
- **`EveryOverdueIsPinged` (liveness):** a task that went a whole window of its real phase with no status line, no action on it and no ping is eventually pinged or acted on.
  Harm when broken: a task goes silent with nobody looking at it.
- **`ReviewConverges`:** no task passes the review round cap, a new reject at the cap always files a captain hold, and grading always ends.
  Harm when broken: a review loops or stalls.
- **`FirstmateOffReviewPath` (safety):** grading can always move on without a firstmate step, and no firstmate step moves a task out of grading or fixing.
  Harm when broken: review waits on firstmate.

The merge gate's properties are all safety:

- **`MergeSafe`:** every merge lands with an accept verdict pinned to the contract, from a grader of another model family, naming the head that lands, with the required checks green on that head and run on the tree that lands, and with no open captain hold.
  Harm when broken: untested or unreviewed code lands on the base branch.
- **`ReportedImpliesMerged`:** firstmate records a merge only once the forge shows it merged.
  Harm when broken: the captain hears of a merge that never happened, and the task closes on it.
- **`NoRepeatDeny`:** no refusal repeats the one before it on the same head, base tip and rule.
  Harm when broken: one refusal is asked again repeatedly, on a timer, and the deny log drowns the real ones.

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

## The merge gate it checks

- Every fact is read live and kept relative to the live head and the live base tip: a push leaves the new head with no checks and no verdict, and a base advance turns a run on the old tip into a run on an older tip.
- The gate refuses on the first failing rule, in order: an open hold, no accept verdict, a verdict pinned to another contract, a verdict from the builder's family, a verdict naming another head, no green run of the required checks, and a run on another tree than the one that lands (the live head merged into the live tip).
- A refusal is keyed on head, base tip and rule, and the caller asks again only when the head or tip moved or the refused rule no longer fails.
- On a pass the gate holds a lock from its read through the forge call, and hold records wait on it.
  Just before the call it re-reads the base tip, and the call pins the head (`--match-head-commit`), so a moved head or tip refuses the call and the gate runs again.
  The merge is synchronous, never an armed auto-merge.
- A merge makes a new base tip for every other task, and firstmate reports it only from the forge's merged state.

## What the model covers

| Model action | Target code | Status |
| --- | --- | --- |
| `PhaseOf` | the phase table in `bin/fm-crew-state.sh` | target, not yet in code |
| `Sweep`, with `Refresh`, `Deadline` and `Filed` | the clock fields of the task's `open-loops.json` row, refreshed by `bin/fm_open_loops.py`; one `check: deadline` wake per missed window; holds filed through `bin/fm-captain-hold.sh` | target, not yet in code |
| `Tick` | time passing against the row's `due` | target, not yet in code |
| `Report`, `Pause`, `Finish`, `Die` | worker status lines and endpoint death, read by the clock as evidence only | target, not yet in code |
| `Spawn`, `Relaunch`, `ObtainEvidence` | firstmate's decisions: `bin/fm-spawn.sh` after a capacity refusal, `bin/fm-control.sh <id> relaunch`, and obtaining the evidence a blocked verdict names | target, not yet in code |
| `Grade` | `bin/fm-grade.sh` writing `state/<id>.verdict.json` and sending a reject's report | target, not yet in code |
| `Merge` | the merge observation that closes a ship: `GateSpec`'s `ForgeApply` is the merge it observes | target, not yet in code |
| `Answer` | `bin/fm-captain-hold.sh` recording an answer's outcome: drop, amend, retry or resume | target, not yet in code |
| `Drain` | `bin/fm-wake-drain.sh` presenting an open captain hold | target, not yet in code |
| `MergeGate`, with `FirstFailing` and `Asks` | one merge gate for `bin/fm-pr-merge.sh` and `bin/fm-merge-local.sh`, its deny rows keyed on head, base tip and rule, and a caller that retries by key | target, not yet in code |
| `ForgeApply` | the final re-read of head and base tip, the synchronous `gh pr merge --match-head-commit`, and the read-back of the forge's merged state | target, not yet in code |
| `GradeHead` | `bin/fm-grade.sh` writing a head's verdict, again after an amend unpins it, with its contract pin and grader family | target, not yet in code |
| `CIReport` | the required checks finishing green, on the head merged into the base tip or into a train branch | target, not yet in code |
| `Push`, `BaseAdvance`, `Hold`, `Amend` | a new head, a new base tip from any merge or push, and `bin/fm-captain-hold.sh` filing or clearing a hold, or recording an amend answer that re-pins the contract, under the merge lock | target, not yet in code |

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
| `variants/no-base-tip.cfg` | The gate takes green checks at the head whichever base tip they ran on, as before `28bb500b2` (#295). | `MergeSafe` |
| `variants/no-final-reread.cfg` | The gate does not re-read the base tip just before the forge call, the final read #295 added. | `MergeSafe` |
| `variants/train-tree.cfg` | The gate takes a stacked head's checks as tested because the head contains the tip, though they ran on its train branch, as before `6d8b823a3`. | `MergeSafe` |
| `variants/auto-armed.cfg` | The forge call arms auto-merge, which `6f3f86290` refuses: the gate drops its lock and the forge lands later with no final read. | `MergeSafe` |
| `variants/verdict-other-head.cfg` | The merge reads the recorded head's verdict and pins no head, as before `31f062d43` bound merges to the live head. | `MergeSafe` |
| `variants/away-toctou.cfg` | The gate reads merge authority without the lock hold records wait on, as before `76d44055d`. | `MergeSafe` |
| `variants/unproved-outcome.cfg` | Firstmate records the merge when the forge call returns success, as before `7ee0c192e` read back the real outcome. | `ReportedImpliesMerged` |
| `variants/timer-retry.cfg` | The caller asks the gate again whether or not anything changed, so past tasks were refused for the same head, base tip and rule repeatedly, on a timer. | `NoRepeatDeny` |

The `dead-endpoint.cfg` path for `EveryOverdueIsPinged` ends in its mistake: the worker pauses, its endpoint dies, and time passes with no ping.
A variant that strands a task in a phase also breaks `ReviewConverges` when that phase is `grading`, because a stalled grader's phase ends only through the clock.
The pause-before-death order alone only delays the ping, because the MaxWait cap still fires; it costs the ping only with an uncapped until.
A worker that dies after its `done:` derives to its review phase rather than `waiting-firstmate`, so a dead worker in `fixing` is pinged on the fixing budget.
The `no-base-tip.cfg` path reads: CI is green at the head on the live tip, the base advances, the head is graded accept, and the gate passes and the forge merges a landing tree no check ran.
Read a gate path's verdict in the state before `ForgeApply`: the merged row keeps no other fact.
`no-final-reread.cfg` and `auto-armed.cfg` share their shortest path, a base advance between the gate and the forge; `auto-armed.cfg` also lets a hold land in that gap.

## Scope and bounds

The lifecycle:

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

The merge gate:

- Bounds: two tasks, with any number of pushes and base advances, which is 54,946 distinct states once `MergeGate.cfg` folds each mirror pair of tasks into one (`SYMMETRY`, sound because every gate property is safety; without it, 109,561).
  Every fact is relative to the live head and tip, so neither needs a number or a bound.
- Two specs, one module: each holds an empty placeholder for the other's variable, so neither grows the other's state space.
  The placeholder still costs the lifecycle run some time: on a 12-core Linux VM it took a few percent more wall time and CPU than without the gate.
  The gate's environment over-approximates the lifecycle: heads are pushed and base tips advance at any time, holds are filed and cleared, an amend answer clears a hold and re-pins the contract on the same head, a head's checks report once, and the grader may grade an unmerged head once and again whenever its verdict is unpinned, as after an amend.
  So the gate's safety properties hold for every order of these events that the lifecycle allows.
- Every actor is unfair; the gate's properties are safety, so none needs fairness.
- Assumed, not checked: the final re-read and the forge's merge are one step.
  The window between them is the residual `28bb500b2` records; `--match-head-commit` closes it for the head, not the base tip.
- Assumed: a head's check run never changes; its verdict changes only when an amend unpins it and the grader grades that head again; and the contract changes only through a captain's amend answer (`Amend`), which needs an open hold and waits on the merge lock.
- Left out: a red run (the same as a pending one to the gate), a reject verdict (a grader that never accepts), local-only fast-forward landing, and waivers.

A pass covers this model at these bounds, not the shell scripts.

## Run it

```sh
.agents/skills/verify-task-lifecycle/check.sh                             # the target lifecycle
.agents/skills/verify-task-lifecycle/check.sh MergeGate.cfg               # the target merge gate
.agents/skills/verify-task-lifecycle/check.sh variants/dead-endpoint.cfg  # one past mistake
.agents/skills/verify-task-lifecycle/check.sh --all                       # both targets and every variant
```

A config path is relative to this folder.
Exit 0 means every property holds.
On a violation, `check.sh` reruns TLC once per property, because TLC names a violated invariant but not a violated temporal property; it prints each violated property with TLC's path to it and exits 12 for a violated invariant or 13 for a violated temporal or action property.
TLC reports an action property with its temporal status, so a `MergeSafe` violation exits 13 though `MergeSafe` is safety.
TLC checks the `[]P` part of a `PROPERTY` as an invariant, so a property whose `[]P` part fails, as `firstmate-relay`'s does, exits 12.
`--all` exits 0 only when both targets pass and every variant violates exactly its `Violates:` properties.
On 2026-12-04, with TLC 2.19 and OpenJDK 27, the target run took about 6 seconds; on 2026-12-05, with single-worker reruns, `--all` took about two minutes.
On 2026-12-06, with TLC 2.19 and OpenJDK 21 on a 12-core Linux VM at load average 3 to 5, the merge-gate target took about 1.3 seconds of wall time and 5.5 seconds of CPU.
A safety violation's path is the shortest one; a liveness violation's path is a lasso whose prefix may wander and differ between runs, so read the cycle at its end.
It needs a Java runtime (`brew install openjdk`) and TLC 2.19 from the TLA+ Toolbox (`brew install --cask tla+-toolbox`); `FM_TLA_JAVA` and `FM_TLA2TOOLS_JAR` override the paths.

## Using it on a change

1. If your diff changes the phase derivation, the clock's refresh, ping or hail, how a captain answer resets a task, how a verdict moves a task, or what a merge checks, re-reads or reports, this skill applies.
2. Mirror the change in the matching action of `TaskLifecycle.tla`.
3. Run `check.sh --all`: the target passes and every variant fails as recorded, so any difference is new.
4. Tell a real bug from a modelling error by replaying the counterexample against the code, step by step.
   If every step is something the code can do, it is a bug; report it with the path in the code's words and do not weaken the property.
   If a step is something the code cannot do, the model is wrong; fix the action and name the code that rules the step out.
5. When an action matches its code, replace its status in the coverage table with the code lines and the commit.
