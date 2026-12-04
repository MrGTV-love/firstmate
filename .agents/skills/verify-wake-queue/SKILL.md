---
name: verify-wake-queue
description: Model-check the durable wake queue with TLA+. Load before changing how bin/fm-wake-lib.sh fm_wake_append numbers or writes wake rows, or how bin/fm-wake-drain.sh claims, presents, cuts off, or consumes them, and when a wake seems to have vanished without being shown.
user-invocable: false
disable-model-invocation: false
metadata:
  internal: true
---

# Verify the wake queue

The wake queue is how a stuck worker reaches firstmate: the watcher appends a `stale:` or `signal:` row, main drains it, handles it, and acknowledges it.
This skill checks one promise about that path with the TLC model checker, over every interleaving of appends, drains, acknowledgements, and producer crashes within the bounds below.

- **Property (safety, `NoUnseenConsumption`):** a row leaves `state/.wake-queue` only after main was shown it.
- **Property (liveness, `EveryWakeConsumed`):** every row that reaches the queue is eventually consumed.
- **Harm when broken:** a wake about a stuck task disappears unseen, and firstmate never reaches out about that task.

## Known finding (open at the sync commit)

The current code breaks `NoUnseenConsumption`, and `./check.sh` fails with it.
The counterexample, in the code's words:

1. The watcher appends a wake; it gets seq 1.
2. A second `fm_wake_append` runs `printf '%s\n' "$seq" > "$seq_file"` (`bin/fm-wake-lib.sh:2897`); the redirection empties the file, and the process dies before printf writes.
3. Main drains: it is shown row 1 and its acknowledgement cutoff is 1.
4. The next append reads the empty seq file as 0 (`:2893-2895`) and appends a new wake as seq 1 again.
5. Main runs the printed `--ack-through 1`; the acknowledgement claims every unreserved row at or below the cutoff (`bin/fm-wake-drain.sh:1066-1074`) and removes every row whose seq it owns (`:1151-1154`), so both rows go.
6. The second wake was never shown to main.

The fix the model verifies is to replace the seq file atomically (write a temp file in `state/`, then `mv` it over `.wake-queue.seq`), so a crash leaves the old or the new value and never an empty file.
`./check.sh WakeQueueAtomicSeq.cfg` passes with that change modelled.
Liveness holds on the current code: no wake is stranded forever; the defect is silent consumption.
When the fix lands, mirror it in `WakeQueue.tla` (make the `AtomicSeqWrite` branch the only path), delete this section, and move the sync commit.

## What the model covers

| Model action | Code | Commit last confirmed |
| --- | --- | --- |
| `AppendBegin`, `AppendFinish`, `AppendCrash` | `bin/fm-wake-lib.sh` `fm_wake_append`, the seq read, seq write, and row append (`:2892-2900`) | `69cd9ae0b` |
| `Drain` | `bin/fm-wake-drain.sh` `main_claim_candidate_locked` (`:217`) with no cutoff, the actor view and print (`:1300-1333`), `ACK_THROUGH` (`:1326`) | `69cd9ae0b` |
| `AckFix` | `bin/fm-wake-drain.sh` first ack lock hold: `PRESENTED_MAX`, claim candidate with cutoff, `ACK_ROWS_TMP`, claim commit (`:1058-1092`) | `69cd9ae0b` |
| `AckConsume` | `bin/fm-wake-drain.sh` second ack lock hold: queue rewrite keeping rows not in `ACK_ROWS_TMP`, claim release (`:1140-1187`) | `69cd9ae0b` |

Sync commit: `69cd9ae0b`.
Move it forward only after you confirm, at the new commit, that each action above still matches its code line for line.
`git diff 69cd9ae0b -- bin/fm-wake-lib.sh bin/fm-wake-drain.sh` shows what changed since; line numbers drift, so find each step by the function and variable names above.

Each model action is one hold of `.wake-queue.lock` or one unlocked step, as in the code.
`LockFree` stands for that lock: main acts only when the producer is not mid-append, and a producer that dies mid-append loses the lock as a dead owner (`fm_lock_try_acquire`).

## Scope and bounds

- Bounds: 3 appends and 1 producer crash in the default configs; the same results hold at 5 appends with 3 crashes and at 6 appends with the fix.
- Actor: main only.
  Branch grants (`.branch-eligible-rows`) are left out; main consuming a row a stale grant reserved is documented design (`docs/watcher-continuity.md`), not modelled here.
- Left out: the recovery marker and its generation, spills, check-event dedupe, inbox-note gate refusals, status presentation, teardown pruning, torn `>>` lines, and a main session dying between drain and ack.
- Rows that `fm_wake_print_deduped` folds into a later row of the same kind and key count as shown.
- A pass covers this model at these bounds, not the shell scripts themselves.

## Run it

```sh
.agents/skills/verify-wake-queue/check.sh                         # the code as it stands
.agents/skills/verify-wake-queue/check.sh WakeQueueAtomicSeq.cfg  # the proposed fix
```

Exit 0 means every property holds; TLC exits nonzero on a violation (12 for an invariant, 13 for a temporal property) and prints the shortest path to it.
A run takes about a second.
It needs a Java runtime (`brew install openjdk`) and TLC 2.19 from the TLA+ Toolbox (`brew install --cask tla+-toolbox`); `FM_TLA_JAVA` and `FM_TLA2TOOLS_JAR` override the paths.
Read every result with the pstack `/statechart` skill: it tells a violation as its shortest path in plain words, and on a pass it draws how the queue moves between states.

## Using it on a change

1. If your diff touches a line in the coverage table, or anything that decides a row's seq, which rows main claims, the cutoff, or which rows the acknowledgement removes, this skill applies.
2. Mirror the change in the matching action of `WakeQueue.tla`, keeping one action per lock hold.
3. Run both configs.
   The default config must fail only with the known finding above until its fix lands; any other violation, or the fixed config failing, is new.
4. Tell a real bug from a modelling error: replay the counterexample against the code, step by step.
   If every step is something the code can do, it is a bug; report it with the path in the code's words and do not weaken the property.
   If a step is something the code cannot do, the model is wrong; fix the action and name the code that rules the step out.
5. When the model again matches the code, update the table's lines and move the sync commit.

This check has been seen to fail on a broken variant: changing `ACK_THROUGH`'s `print max + 0` to `print max - 1` and mirroring it in `Drain` makes TLC report `EveryWakeConsumed` violated, with the newest wake shown and acknowledged forever but never consumed.
