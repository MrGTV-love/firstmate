--------------------------- MODULE TaskLifecycle ---------------------------
(***************************************************************************)
(* The target task lifecycle: one phase derived from records that already  *)
(* exist, one clock that pings every missed window and hails the captain   *)
(* when a bounded counter runs out, one grader loop with no firstmate step *)
(* in it, and one OS-scheduled keeper that runs the clock and delivers     *)
(* every hail out of band, so no promise waits on Main.                    *)
(*                                                                         *)
(* Promise: every assigned task ends closed or in a captain hail, no task  *)
(* stays silent past its window, review converges, firstmate stays off     *)
(* the review path, and the captain gets each hail once per window.        *)
(* Harm when broken: a task the captain assigned never finishes and nobody *)
(* tells them, or it goes silent with nobody looking at it.                *)
(*                                                                         *)
(* This models the design, not code: SKILL.md maps each action to the PR   *)
(* that will implement it.  Variant is "target" for the design; each       *)
(* variants/*.cfg sets it to one real past mistake.                        *)
(*                                                                         *)
(* Time is abstract: a window is one Tick, so the model proves ordering    *)
(* (a ping comes), not latency (when it comes).                            *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Tasks,      \* assigned tasks: each was spawned or refused for capacity
    K,          \* missed windows in one phase before the clock hails
    C,          \* phase entries before the clock hails
    RoundCap,   \* rejected grading rounds before the captain decides
    MaxChannelFails,   \* failed deliveries of one open captain hold
    Variant     \* "target", or the past mistake a variants/*.cfg models

VARIABLES
    task,       \* task[t]: the records for t, the clock row, and two ghosts
    lock,       \* the keeper's lock: "free", or "dead" when a tick died in it
    host,       \* the process a variant runs the clock in: "up", "down",
                \* "recovering" or "recovered" (up after its one restart);
                \* the target's OS scheduler needs none
    ackCur      \* ack-generation-livelock: the acknowledgement Main printed
                \* names the recovery generation still current; TRUE always
                \* elsewhere

supervisor == <<lock, host, ackCur>>
vars == <<task, lock, host, ackCur>>

Verdicts == {"accept", "reject", "blocked-firstmate", "blocked-captain"}
Outcomes == {"drop", "amend", "retry", "resume"}
Phases == {"closed", "waiting-captain", "waiting-firstmate", "waiting-external",
           "landing", "fixing", "grading", "running", "queued"}
\* A delivery attempt: confirmed, refused (nothing reached the captain), or
\* landed without a confirmation (a timeout, or a crash before the receipt).
Channel == {"ok", "refused", "landed"}

Min(a, b) == IF a < b THEN a ELSE b

(* One task's row.  The first group are records the code already keeps;    *)
(* the phase is derived from them and never stored.                        *)
Row(m) ==
    [meta     |-> m,        \* state/<id>.meta exists
     alive    |-> m,        \* the worker's endpoint is live
     paused   |-> FALSE,    \* last status is paused: with an until past
                            \* MaxWait (a nearer until is one more window)
     finished |-> FALSE,    \* a done: line names the current head
     verdict  |-> "none",   \* state/<id>.verdict.json at the current head
     round    |-> 0,        \* rejected grading rounds since the contract pin
     hold     |-> "none",   \* backlog hold_kind: "none" | "captain"
     closed   |-> FALSE,    \* backlog row done
     shown    |-> FALSE,    \* Main presented the open captain hold
     report   |-> "none",   \* firstmate-relay only: a reject awaiting relay
     \* The clock row inside the task's open-loops.json row.
     row      |-> IF m THEN "running" ELSE "queued",  \* stored phase
     elapsed  |-> FALSE,    \* now > due
     misses   |-> 0,
     entries  |-> 1,
     claimed  |-> FALSE,    \* notified: this window's hail was attempted
     failures |-> 0,        \* failed deliveries while this hold is open
     \* Ghost: a whole window of the phase the task is really in passed
     \* with no status line, no action on the task, and no ping.
     quiet    |-> FALSE,
     \* Ghost: deliveries of the open hold that reached the captain in this
     \* window.
     sent     |-> 0]

\* Closing is absorbing; the clock's last refresh folds into the close.
ClosedRow ==
    [Row(FALSE) EXCEPT !.closed = TRUE, !.row = "closed", !.entries = 0]

Init ==
    /\ task \in [Tasks -> {Row(TRUE), Row(FALSE)}]
    /\ lock = "free"
    /\ host = "up"
    /\ ackCur = TRUE

---------------------------------------------------------------------------
(* The phase: fm-crew-state.sh's table, first match wins.  A dead endpoint *)
(* outranks any declared wait.                                             *)

DeadEndpoint(r) == r.meta /\ ~r.alive /\ ~r.finished
\* A blocked:, needs-decision: or failed: status would add a third source
\* that firstmate alone clears, exactly like a dead endpoint; see SKILL.md.
NeedsFirstmate(r) == DeadEndpoint(r) \/ r.verdict = "blocked-firstmate"
DeclaredWait(r) == r.meta /\ r.paused

PhaseOf(r) ==
    IF r.closed THEN "closed"
    ELSE IF r.hold = "captain" THEN "waiting-captain"
    ELSE IF NeedsFirstmate(r) THEN "waiting-firstmate"
    ELSE IF r.alive /\ DeclaredWait(r) THEN "waiting-external"
    ELSE IF r.verdict = "accept" THEN "landing"
    ELSE IF r.verdict = "reject" THEN "fixing"
    ELSE IF r.finished /\ r.verdict = "none" THEN "grading"
    ELSE IF r.meta THEN "running"
    ELSE "queued"

Phase(t) == PhaseOf(task[t])

\* The phase the clock refreshes from.  pause-outranks-death matches a
\* declared wait before the dead-endpoint row.
ClockPhaseOf(r) ==
    IF /\ Variant = "pause-outranks-death"
       /\ ~r.closed /\ r.hold # "captain" /\ DeclaredWait(r)
    THEN "waiting-external"
    ELSE PhaseOf(r)

\* A live worker's declared pause is a wait it announced, not silence; the
\* clock still pings it after MaxWait, which TerminalOrHail relies on.
TrueWindowFinite(r) == PhaseOf(r) \notin {"closed", "waiting-external"}

\* The clock's current window.  The target caps a pause's first window at
\* MaxWait; pause-outranks-death trusts the unbounded until instead.
ClockWindowFinite(r) ==
    /\ r.row # "closed"
    /\ ~(Variant = "pause-outranks-death" /\ r.row = "waiting-external")

Set(t, r) == task' = [task EXCEPT ![t] = r] /\ UNCHANGED supervisor

---------------------------------------------------------------------------
(* Time, weakly fair: a window passes for an open task.                    *)

Tick(t) ==
    LET r == task[t]
        clock == ClockWindowFinite(r)
        truth == TrueWindowFinite(r)
    IN /\ ~r.closed
       /\ (clock /\ ~r.elapsed) \/ (truth /\ ~r.quiet)
       /\ Set(t, [r EXCEPT !.elapsed = @ \/ clock, !.quiet = @ \/ truth])

---------------------------------------------------------------------------
(* The clock: one refresh of the task's open-loops row, run by the keeper. *)

\* hail-once: a captain answer keeps entries.
AnswerKeepsEntries == Variant = "hail-once"

\* fm-captain-hold.sh files the hold; the task derives to waiting-captain,
\* and a fresh hail window opens.  Nothing reads misses or entries while
\* the hold is open: the next refresh is to waiting-captain, which never
\* hails, and the answer resets both.  So filing zeroes them, and rows that
\* differ only there are one state.
Filed(r) == [r EXCEPT !.hold = "captain", !.quiet = FALSE,
                      !.shown = r.hold = "captain" /\ @,
                      !.claimed = r.hold = "captain" /\ @,
                      !.sent = IF r.hold = "captain" THEN @ ELSE 0,
                      !.misses = 0,
                      !.entries = IF AnswerKeepsEntries THEN @ ELSE 0]

HailsAt(n) == IF Variant = "hail-once" THEN n = C ELSE n >= C

\* dead-endpoint: silent_report returns early on a dead endpoint, and
\* recorded_stop counts a paused worker's dead endpoint as a deliberate stop.
\* secondmate-busy-unbounded: a child's live pane reads busy, which exempts
\* the task for as long as it reads so.
SweepSkips(r) ==
    \/ Variant = "dead-endpoint" /\ r.meta /\ ~r.alive /\ r.paused
    \/ Variant = "secondmate-busy-unbounded" /\ r.meta /\ r.alive

\* The phase changed: the finished phase's {task, phase, seconds, misses}
\* goes to state/fleet-ledger.jsonl and a fresh window starts.
Refresh(r, p) ==
    LET n == Min(r.entries + 1, C + 1)
        s == [r EXCEPT !.row = p, !.elapsed = FALSE, !.misses = 0,
                       !.entries = n]
    IN IF HailsAt(n) /\ p # "waiting-captain" THEN Filed(s) ELSE s

\* now > due: one check: deadline wake, re-armed for the next window.
\* In waiting-captain it re-pings the captain in a fresh hail window and
\* never escalates; presented-suppresses-ping drops that re-ping, because
\* the row is unchanged since the hold was surfaced.
Deadline(r) ==
    LET s == [r EXCEPT !.elapsed = FALSE, !.quiet = FALSE]
    IN IF r.row = "waiting-captain"
       THEN IF Variant = "presented-suppresses-ping"
            THEN [r EXCEPT !.elapsed = FALSE]
            ELSE [s EXCEPT !.claimed = FALSE, !.sent = 0]
       ELSE IF r.misses + 1 >= K THEN Filed(s)
       ELSE [s EXCEPT !.misses = @ + 1]

\* The clock never stops, kills or relaunches anything.
SweepDue(r) ==
    /\ ~r.closed
    /\ ~SweepSkips(r)
    /\ ClockPhaseOf(r) # r.row \/ r.elapsed

Swept(r) ==
    IF ~SweepDue(r) THEN r
    ELSE IF ClockPhaseOf(r) # r.row THEN Refresh(r, ClockPhaseOf(r))
    ELSE Deadline(r)

\* Delivery of an open captain hold to the configured channels.  The target
\* writes the notified receipt before the channel call and releases it only
\* on a refusal, so one window never sends twice.  notify-redelivery writes
\* the receipt only on a confirmed send.  hail-needs-drain has no delivery.
NotifyDue(r) ==
    /\ Variant # "hail-needs-drain"
    /\ r.hold = "captain" /\ ~r.claimed

Notified(r, c) ==
    CASE ~NotifyDue(r) -> r
      [] c = "refused" -> [r EXCEPT !.failures = @ + 1]
      [] OTHER ->
           [r EXCEPT !.claimed = c = "ok" \/ Variant # "notify-redelivery",
                     !.sent = Min(@ + 1, 2),
                     !.failures = IF c = "landed" THEN @ + 1 ELSE @]

\* A channel fails a delivery at most MaxChannelFails times while its hold
\* is open; the count resets when the hold clears.
CanFail(r) == NotifyDue(r) /\ r.failures < MaxChannelFails

---------------------------------------------------------------------------
(* The keeper, weakly fair: one OS-scheduled tick refreshes every task's   *)
(* row and then delivers every open hold, under one lock.                  *)

\* The target reclaims a dead tick's lock; keeper-stuck-holder never does.
LockUsable == lock = "free" \/ Variant # "keeper-stuck-holder"
\* keeper-in-session-group: the keeper lives in the session's process group.
KeeperAlive == Variant = "keeper-in-session-group" => host = "up"
\* clock-in-watcher, ack-generation-livelock: the watcher cycle runs the
\* clock, and the keeper only delivers.
ClockAlive ==
    Variant \in {"clock-in-watcher", "ack-generation-livelock"} =>
        host \in {"up", "recovered"}

\* Each delivery gets its own answer from the channel.
KeeperRun ==
    /\ LockUsable /\ KeeperAlive
    /\ LET swept == [t \in Tasks |->
                       IF ClockAlive THEN Swept(task[t]) ELSE task[t]]
       IN \E c \in [Tasks -> Channel] :
            /\ \A t \in Tasks : c[t] # "ok" => CanFail(swept[t])
            /\ task' = [t \in Tasks |-> Notified(swept[t], c[t])]
    /\ lock' = "free"
    \* ack-generation-livelock: the watcher restarts itself into recovery.
    /\ host' = IF Variant = "ack-generation-livelock" /\ host = "down"
               THEN "recovering" ELSE host
    /\ ackCur' = IF host = "down" THEN TRUE ELSE ackCur

\* A tick dies in its lock before it writes anything.  The target's next
\* tick reclaims a dead owner's lock (fm_lock_try_acquire), so there the
\* crash changes nothing and is a stutter step every behavior already has;
\* only keeper-stuck-holder keeps the dead lock, after one crash.
KeeperCrash ==
    /\ Variant = "keeper-stuck-holder"
    /\ lock = "free"
    /\ lock' = "dead"
    /\ UNCHANGED <<task, host, ackCur>>

\* A variant's clock host dies: the watcher exits, or the harness tears down
\* the session's process group.  A recovered watcher never dies again, so in
\* ack-generation-livelock the clock stops only if its recovery never retires.
HostDie ==
    /\ Variant \in {"clock-in-watcher", "keeper-in-session-group",
                    "ack-generation-livelock"}
    /\ host = "up"
    /\ host' = "down"
    /\ UNCHANGED <<task, lock, ackCur>>

\* Main re-arms the watcher or starts the next session: no fairness.
HostRestart ==
    /\ Variant \in {"clock-in-watcher", "keeper-in-session-group"}
    /\ host = "down"
    /\ host' = "up"
    /\ UNCHANGED <<task, lock, ackCur>>

\* ack-generation-livelock: a restarted watcher cycle is in recovery and has
\* published a recovery generation.  A watcher cycle that opens and closes
\* while Main handles the drain republishes and mints a new generation, so
\* the acknowledgement Main printed names a stale one.  No fairness.
Republish ==
    /\ Variant = "ack-generation-livelock"
    /\ host = "recovering" /\ ackCur
    /\ ackCur' = FALSE
    /\ UNCHANGED <<task, lock, host>>

\* ack-generation-livelock: Main's acknowledgement, weakly fair here only.  It
\* retires the recovery and restarts the clock only when the generation it
\* acknowledges is still current; a stale one retires nothing, and Main
\* prints the current generation again.  Without Republish the variant holds.
MainAck ==
    /\ Variant = "ack-generation-livelock"
    /\ host = "recovering"
    /\ IF ackCur THEN host' = "recovered" /\ ackCur' = ackCur
       ELSE host' = host /\ ackCur' = TRUE
    /\ UNCHANGED <<task, lock>>

---------------------------------------------------------------------------
(* The worker: no fairness, may stall or die forever.                      *)

Up(r) == r.meta /\ r.alive /\ ~r.closed

\* A status line is evidence for the ping text; the target never lets it
\* re-arm the clock.  status-resets-due lets any status line re-arm due.
Said(r, s) ==
    [s EXCEPT !.quiet = FALSE,
              !.elapsed = IF Variant = "status-resets-due" THEN FALSE ELSE @]

Report(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.paused = FALSE]))

Pause(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.paused = TRUE]))

\* A new head with done: on it; that head has no verdict yet.
Finish(t) ==
    LET r == task[t] IN
    /\ Up(r)
    /\ Set(t, Said(r, [r EXCEPT !.finished = TRUE, !.verdict = "none",
                                !.report = "none", !.paused = FALSE]))

\* The endpoint dies.  Silence restarts only if the phase changed.
Die(t) ==
    LET r == task[t]
        s == [r EXCEPT !.alive = FALSE]
    IN /\ Up(r)
       /\ Set(t, [s EXCEPT !.quiet = @ /\ PhaseOf(s) = PhaseOf(r)])

---------------------------------------------------------------------------
(* Firstmate's decisions: no fairness.                                     *)

\* fm-spawn.sh succeeds for a task refused for capacity.
Spawn(t) ==
    LET r == task[t] IN
    /\ ~r.meta /\ ~r.closed
    /\ Set(t, [r EXCEPT !.meta = TRUE, !.alive = TRUE, !.quiet = FALSE])

Relaunch(t) ==
    LET r == task[t] IN
    /\ r.meta /\ ~r.alive /\ ~r.closed
    /\ Set(t, [r EXCEPT !.alive = TRUE, !.paused = FALSE, !.quiet = FALSE])

\* Firstmate obtains the evidence a blocked verdict named; the head is
\* graded again.
ObtainEvidence(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.verdict = "blocked-firstmate"
    /\ Set(t, [r EXCEPT !.verdict = "none", !.quiet = FALSE])

---------------------------------------------------------------------------
(* The grader loop: no fairness.  fm-grade.sh writes the verdict and, on a *)
(* reject, sends the report to the worker itself.                          *)

\* A reject counts a round; the round that reaches RoundCap hails the
\* captain with both reports.  no-round-cap drops the cap.
Rejected(r) ==
    LET capped == Variant # "no-round-cap"
        n == Min(r.round + 1, IF capped THEN RoundCap ELSE RoundCap + 1)
        s == [r EXCEPT !.verdict = "reject", !.round = n, !.report = "none",
                       !.quiet = FALSE]
    IN IF capped /\ n >= RoundCap THEN Filed(s) ELSE s

\* The grader waits while the round-cap hold is open, so no round runs past the
\* cap before the captain decides.
GradeReady(r) ==
    /\ ~r.closed /\ r.finished /\ r.verdict = "none" /\ r.report = "none"
    /\ ~(r.hold = "captain" /\ r.round >= RoundCap)

\* firstmate-relay: a reject reaches the worker only when firstmate relays it.
Grade(t, v) ==
    LET r == task[t] IN
    /\ GradeReady(r)
    /\ Set(t, CASE v = "accept" ->
                     [r EXCEPT !.verdict = "accept", !.quiet = FALSE]
                [] v = "reject" ->
                     IF Variant = "firstmate-relay"
                     THEN [r EXCEPT !.report = "reject", !.quiet = FALSE]
                     ELSE Rejected(r)
                [] v = "blocked-firstmate" ->
                     [r EXCEPT !.verdict = "blocked-firstmate", !.quiet = FALSE]
                [] v = "blocked-captain" ->
                     Filed([r EXCEPT !.verdict = "blocked-captain"]))

\* firstmate-relay only: firstmate relays the reject to the worker.
Relay(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.report = "reject"
    /\ Set(t, Rejected(r))

---------------------------------------------------------------------------
(* The forge: no fairness.  A merge observation is the ship's close.       *)

Merge(t) ==
    LET r == task[t] IN
    /\ ~r.closed /\ r.verdict = "accept"
    /\ Set(t, ClosedRow)

---------------------------------------------------------------------------
(* The captain hears of a hold out of band, or from Main.                  *)

Hailed(t) == task[t].hold = "captain" /\ (task[t].sent >= 1 \/ task[t].shown)

(* The captain: no fairness.  An answer to a hail clears the hold and      *)
(* resets both counters (fm-captain-hold.sh resolve --outcome); hail-once  *)
(* keeps entries.                                                          *)

Answer(t, o) ==
    LET r == task[t]
        keep == AnswerKeepsEntries
    IN /\ ~r.closed /\ Hailed(t)
       /\ Set(t, IF o = "drop" THEN ClosedRow
                 ELSE [r EXCEPT !.hold = "none", !.shown = FALSE,
                                !.claimed = FALSE, !.sent = 0,
                                !.failures = 0,
                                !.quiet = FALSE, !.misses = 0,
                                !.elapsed = FALSE,
                                !.entries = IF keep THEN @ ELSE 0,
                                \* amend re-pins the contract; retry allows one
                                \* more fix round; resume keeps the records.
                                !.round = CASE o = "amend" -> 0
                                            [] o = "retry" -> RoundCap - 1
                                            [] OTHER -> @,
                                !.verdict = IF o = "amend" THEN "none" ELSE @,
                                !.report = IF o = "amend" THEN "none" ELSE @])

---------------------------------------------------------------------------
(* Main: no fairness.  It may wait at a prompt or die forever; its drain   *)
(* presents every open captain hold when it does run.                      *)

Drain ==
    /\ \E t \in Tasks : task[t].hold = "captain" /\ ~task[t].shown
    /\ task' = [t \in Tasks |->
                  IF task[t].hold = "captain"
                  THEN [task[t] EXCEPT !.shown = TRUE] ELSE task[t]]
    /\ UNCHANGED supervisor

---------------------------------------------------------------------------

FirstmateStep(t) ==
    Spawn(t) \/ Relaunch(t) \/ ObtainEvidence(t) \/ Relay(t)

Next ==
    \/ Drain
    \/ KeeperRun \/ KeeperCrash \/ HostDie \/ HostRestart
    \/ Republish \/ MainAck
    \/ \E t \in Tasks :
        \/ Tick(t)
        \/ Report(t) \/ Pause(t) \/ Finish(t) \/ Die(t)
        \/ FirstmateStep(t)
        \/ \E v \in Verdicts : Grade(t, v)
        \/ Merge(t)
        \/ \E o \in Outcomes : Answer(t, o)

\* Only time and the OS scheduler are fair; Main is not, except that
\* ack-generation-livelock gives Main's acknowledgement weak fairness.
Fairness ==
    /\ \A t \in Tasks : WF_vars(Tick(t))
    /\ WF_vars(KeeperRun)
    /\ (Variant = "ack-generation-livelock" => WF_vars(MainAck))

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Properties.  Each liveness property is written []<>Q, "from every       *)
(* point Q comes", which is P ~> Q when P is TRUE or ~Q.  TLC checks       *)
(* []<>Q without building a tableau, which more than halves the run.       *)

\* Liveness: every task, dispatched at Init (spawned or refused for
\* capacity), ends closed or in a hail that reached the captain, out of band
\* in its window or through Main.  The promise re-arms after every answer,
\* so a task that loops after an answer must hail again.
TerminalOrHail ==
    \A t \in Tasks : []<>(Phase(t) = "closed" \/ Hailed(t))

Overdue(t) == task[t].quiet

\* Liveness: only a ping, a status line, or an action on the task ends an
\* overdue task's silence, so no task stays silent past its window forever
\* (Overdue(t) ~> ~Overdue(t)).
EveryOverdueIsPinged == \A t \in Tasks : []<>~Overdue(t)

\* The round cap holds, and grading always ends.
ReviewConverges ==
    /\ [](\A t \in Tasks : task[t].round <= RoundCap)
    /\ \A t \in Tasks : []<>(Phase(t) # "grading")
    \* A new reject at the cap always files a captain hold; the saturated count cannot show it.
    /\ [][\A t \in Tasks :
             (task'[t].verdict = "reject" /\ task[t].verdict # "reject"
              /\ task'[t].round >= RoundCap) => task'[t].hold = "captain"]_vars

\* Safety: grading can always move on without firstmate, and no firstmate
\* step moves a task out of grading or fixing.
FirstmateOffReviewPath ==
    /\ [](\A t \in Tasks : Phase(t) = "grading" =>
                             ENABLED (\E v \in Verdicts : Grade(t, v)))
    /\ [][\A t \in Tasks :
             FirstmateStep(t) /\ Phase(t) \in {"grading", "fixing"} =>
                 (Phase(t))' = Phase(t)]_vars

\* Safety: no hail window delivers to the captain twice.
NotifyOncePerWindow == \A t \in Tasks : task[t].sent <= 1

TypeOK ==
    /\ lock \in {"free", "dead"}
    /\ host \in {"up", "down", "recovering", "recovered"}
    /\ ackCur \in BOOLEAN
    /\ \A t \in Tasks :
        LET r == task[t] IN
        /\ r.verdict \in {"none"} \cup Verdicts
        /\ r.round \in 0..(RoundCap + 1)
        /\ r.hold \in {"none", "captain"}
        /\ r.report \in {"none", "reject"}
        /\ r.row \in Phases
        /\ r.misses \in 0..K
        /\ r.entries \in 0..(C + 1)
        /\ r.claimed \in BOOLEAN
        /\ r.failures \in 0..MaxChannelFails
        /\ r.sent \in 0..2
=============================================================================
