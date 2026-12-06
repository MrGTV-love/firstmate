--------------------------- MODULE TaskLifecycle ---------------------------
(***************************************************************************)
(* The target task lifecycle: one phase derived from records that already  *)
(* exist, one clock that pings every missed window and hails the captain   *)
(* when a bounded counter runs out, and one grader loop with no firstmate  *)
(* step in it.  GateSpec, at the end, checks the merge gate.              *)
(*                                                                         *)
(* Promise: every assigned task ends closed or in a captain hail, no task  *)
(* stays silent past its window, review converges, and firstmate stays off *)
(* the review path.                                                        *)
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
EXTENDS Naturals, Sequences, TLC

CONSTANTS
    Tasks,      \* assigned tasks: each was spawned or refused for capacity
    K,          \* missed windows in one phase before the clock hails
    C,          \* phase entries before the clock hails
    RoundCap,   \* rejected grading rounds before the captain decides
    Variant     \* "target", or the past mistake a variants/*.cfg models

VARIABLES
    task,       \* task[t]: the records for t, the clock row, and one ghost
    pr          \* GateSpec: pr[t], what t's merge reads

vars == <<task, pr>>

Verdicts == {"accept", "reject", "blocked-firstmate", "blocked-captain"}
Outcomes == {"drop", "amend", "retry", "resume"}
Phases == {"closed", "waiting-captain", "waiting-firstmate", "waiting-external",
           "landing", "fixing", "grading", "running", "queued"}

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
     \* Ghost: a whole window of the phase the task is really in passed
     \* with no status line, no action on the task, and no ping.
     quiet    |-> FALSE]

\* Closing is absorbing; the clock's last refresh folds into the close.
ClosedRow ==
    [Row(FALSE) EXCEPT !.closed = TRUE, !.row = "closed", !.entries = 0]

\* Spec never reads pr, so it holds an empty placeholder.
Init == task \in [Tasks -> {Row(TRUE), Row(FALSE)}] /\ pr = <<>>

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

Set(t, r) == task' = [task EXCEPT ![t] = r] /\ UNCHANGED pr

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
(* The clock, weakly fair: one refresh of the task's open-loops row.       *)

\* fm-captain-hold.sh files the hold; the task derives to waiting-captain.
Filed(r) == [r EXCEPT !.hold = "captain", !.shown = FALSE, !.quiet = FALSE]

HailsAt(n) == IF Variant = "hail-once" THEN n = C ELSE n >= C

\* dead-endpoint: silent_report returns early on a dead endpoint, and
\* recorded_stop counts a paused worker's dead endpoint as a deliberate stop.
SweepSkips(r) == Variant = "dead-endpoint" /\ r.meta /\ ~r.alive /\ r.paused

\* The phase changed: the finished phase's {task, phase, seconds, misses}
\* goes to state/fleet-ledger.jsonl and a fresh window starts.
Refresh(r, p) ==
    LET n == Min(r.entries + 1, C + 1)
        s == [r EXCEPT !.row = p, !.elapsed = FALSE, !.misses = 0,
                       !.entries = n]
    IN IF HailsAt(n) /\ p # "waiting-captain" THEN Filed(s) ELSE s

\* now > due: one check: deadline wake, re-armed for the next window.
\* In waiting-captain it re-pings the captain and never escalates.
Deadline(r) ==
    LET s == [r EXCEPT !.elapsed = FALSE, !.quiet = FALSE]
    IN IF r.row = "waiting-captain" THEN s
       ELSE IF r.misses + 1 >= K THEN Filed([s EXCEPT !.misses = @ + 1])
       ELSE [s EXCEPT !.misses = @ + 1]

\* The clock never stops, kills or relaunches anything.
Sweep(t) ==
    LET r == task[t]
        p == ClockPhaseOf(r)
    IN /\ ~r.closed
       /\ ~SweepSkips(r)
       /\ p # r.row \/ r.elapsed
       /\ Set(t, IF p # r.row THEN Refresh(r, p) ELSE Deadline(r))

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
(* The captain: no fairness.  An answer clears the hold and resets both    *)
(* counters (fm-captain-hold.sh resolve --outcome); hail-once keeps        *)
(* entries.                                                                *)

Answer(t, o) ==
    LET r == task[t]
        keep == Variant = "hail-once"
    IN /\ ~r.closed /\ r.hold = "captain" /\ r.shown
       /\ Set(t, IF o = "drop" THEN ClosedRow
                 ELSE [r EXCEPT !.hold = "none", !.shown = FALSE,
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
(* Main, weakly fair as today's design needs: the drain presents every     *)
(* open captain hold.                                                      *)

Drain ==
    /\ \E t \in Tasks : task[t].hold = "captain" /\ ~task[t].shown
    /\ task' = [t \in Tasks |->
                  IF task[t].hold = "captain"
                  THEN [task[t] EXCEPT !.shown = TRUE] ELSE task[t]]
    /\ UNCHANGED pr

---------------------------------------------------------------------------

FirstmateStep(t) ==
    Spawn(t) \/ Relaunch(t) \/ ObtainEvidence(t) \/ Relay(t)

Next ==
    \/ Drain
    \/ \E t \in Tasks :
        \/ Tick(t) \/ Sweep(t)
        \/ Report(t) \/ Pause(t) \/ Finish(t) \/ Die(t)
        \/ FirstmateStep(t)
        \/ \E v \in Verdicts : Grade(t, v)
        \/ Merge(t)
        \/ \E o \in Outcomes : Answer(t, o)

Fairness ==
    /\ \A t \in Tasks : WF_vars(Tick(t)) /\ WF_vars(Sweep(t))
    /\ WF_vars(Drain)

Spec == Init /\ [][Next]_vars /\ Fairness

---------------------------------------------------------------------------
(* Properties.                                                             *)

\* Every model task was dispatched at Init: spawned or refused for capacity.
Assigned(t) == t \in Tasks

Hailed(t) == task[t].hold = "captain" /\ task[t].shown

\* Liveness: an assigned task ends closed or in a hail the captain was shown.
\* Leads-to re-arms after every answer, so a task that loops after an answer
\* must hail again.
TerminalOrHail ==
    \A t \in Tasks : Assigned(t) ~> (Phase(t) = "closed" \/ Hailed(t))

Overdue(t) == task[t].quiet

\* Liveness: only a ping, a status line, or an action on the task ends an
\* overdue task's silence, so no task stays silent past its window forever.
EveryOverdueIsPinged == \A t \in Tasks : Overdue(t) ~> ~Overdue(t)

\* The round cap holds, and grading always ends.
ReviewConverges ==
    /\ [](\A t \in Tasks : task[t].round <= RoundCap)
    /\ \A t \in Tasks : (Phase(t) = "grading") ~> (Phase(t) # "grading")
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

TypeOK ==
    \A t \in Tasks :
        LET r == task[t] IN
        /\ r.verdict \in {"none"} \cup Verdicts
        /\ r.round \in 0..(RoundCap + 1)
        /\ r.hold \in {"none", "captain"}
        /\ r.report \in {"none", "reject"}
        /\ r.row \in Phases
        /\ r.misses \in 0..K
        /\ r.entries \in 0..(C + 1)

---------------------------------------------------------------------------
(***************************************************************************)
(* The merge gate.  GateSpec is a second spec over pr, and Spec and       *)
(* GateSpec each keep the other's variable fixed.  The base branch serves  *)
(* every task, so GateSpec checks two tasks: one task's merge moves the    *)
(* tip the other lands on.                                                 *)
(*                                                                         *)
(* Promise: a pull request merges only on an accept verdict pinned to the  *)
(* contract, from a grader of another model family, naming the head that   *)
(* lands, with the required checks green on that head and run on the tree  *)
(* that lands, and with no open captain hold; a merge is reported only     *)
(* once the forge shows it; and a refusal is not asked again until its     *)
(* head, its base tip or its rule changes.                                 *)
(* Harm when broken: untested or unreviewed code lands on the base branch, *)
(* the captain hears of a merge that never happened, or one refusal is     *)
(* asked again repeatedly, on a timer, and drowns the deny log.            *)
(*                                                                         *)
(* Every actor here is unfair, and every property is safety.               *)
(***************************************************************************)

NoCall == [on |-> FALSE, head |-> TRUE, tip |-> TRUE]
NoDeny == [rule |-> "none", again |-> FALSE]

(* One pull request, as the merge gate and the forge see it.  Each fact is *)
(* kept relative to the live head and the live base tip, so heads and tips *)
(* need no numbers and no bound.                                           *)
PRRow ==
    [ci       |-> "none",   \* the required checks' green run on this head,
                            \* built on "tip" (the live base tip), "old" (an
                            \* older tip) or "train" (a stacked branch);
                            \* "none" while pending or red
     verdict  |-> "none",   \* the verdict file: "none", "accept", or an
                            \* accept that is "unpinned" (graded against
                            \* another contract) or "same-family" (graded by
                            \* the builder's model family); a reject is a
                            \* grader that never accepts, so it is "none"
     vhead    |-> FALSE,    \* the verdict names this head
     hold     |-> FALSE,    \* an open captain hold
     call     |-> NoCall,   \* on: the gate passed and its forge call is out;
                            \* head, tip: still the ones the gate read
     denied   |-> NoDeny,   \* the last refusal's rule while its head and
                            \* tip are live; again: a ghost, it repeated the
                            \* refusal before it
     merged   |-> FALSE,    \* the forge shows the pull request merged
     reported |-> FALSE]    \* firstmate recorded the merge

GateStart == pr = [t \in Tasks |-> PRRow]

SetPR(t, r) == pr' = [pr EXCEPT ![t] = r] /\ UNCHANGED task

\* The live tip moved: what was built on it is now built on an older tip.
Moved(r) ==
    IF r.merged THEN r
    ELSE [r EXCEPT !.ci = IF @ = "tip" THEN "old" ELSE @,
                   !.call = IF @.on THEN [@ EXCEPT !.tip = FALSE] ELSE @,
                   !.denied = NoDeny]

\* Another merge or a direct push moves the base branch.
BaseAdvance == pr' = [t \in Tasks |-> Moved(pr[t])] /\ UNCHANGED task

\* The worker pushes a new head, with no checks and no verdict yet.
Push(t) ==
    LET r == pr[t] IN
    /\ ~r.merged
    /\ SetPR(t, [r EXCEPT !.ci = "none", !.vhead = FALSE,
                          !.call = IF @.on THEN [@ EXCEPT !.head = FALSE]
                                   ELSE @,
                          !.denied = NoDeny])

\* The required checks finish green on the head merged into the live tip,
\* or, for a stacked pull request, into its train branch.  A run's result
\* never changes; a red run leaves "none".
CIReport(t, b) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ r.ci = "none"
    /\ SetPR(t, [r EXCEPT !.ci = b])

\* fm-grade.sh writes the head's verdict, again after an amend unpins it; the
\* writer may have graded against another contract or with the builder's
\* family, so the gate checks.
GradeHead(t, v) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ (~r.vhead \/ r.verdict = "unpinned")
    /\ SetPR(t, [r EXCEPT !.verdict = v, !.vhead = TRUE])

\* fm-captain-hold.sh files or clears a hold.  Hold records wait on the lock
\* the gate holds from its read through the forge call; away-toctou takes no
\* such lock, and auto-armed drops it when the forge only arms the merge.
Locked(r) == r.call.on /\ Variant \notin {"away-toctou", "auto-armed"}

Hold(t, h) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ ~Locked(r) /\ r.hold # h
    /\ SetPR(t, [r EXCEPT !.hold = h])

Accepted(r) == r.verdict \in {"accept", "unpinned", "same-family"}
Pinned(r) == r.verdict # "unpinned"
OtherFamily(r) == r.verdict # "same-family"

\* The captain answers a hold with amend: the hold clears and the contract
\* is re-pinned on the same head, so an accept graded before it no longer
\* matches the contract, and the grader may grade that head again without a
\* push.  The answer is a hold record, so it waits on the lock.
Amend(t) ==
    LET r == pr[t] IN
    /\ ~r.merged /\ ~Locked(r) /\ r.hold
    /\ SetPR(t, [r EXCEPT !.hold = FALSE,
                          !.verdict = IF Accepted(r) THEN "unpinned" ELSE @])

\* The checks ran on exactly the tree that lands: the live head merged into
\* the live tip.
TestedTree(r) == r.ci = "tip"

\* The gate's rules, in the order it reports the first that fails.
GateRules == <<"hold", "accept", "contract", "family", "head", "ci-green",
               "landing-tree">>

\* no-base-tip takes any run on the base branch, whichever tip it was;
\* train-tree takes a stacked head's train run, because the head contains
\* the tip; verdict-other-head reads the recorded head's verdict.
Fails(r, rule) ==
    CASE rule = "hold" -> r.hold
      [] rule = "accept" -> ~Accepted(r)
      [] rule = "contract" -> ~Pinned(r)
      [] rule = "family" -> ~OtherFamily(r)
      [] rule = "head" -> ~r.vhead /\ Variant # "verdict-other-head"
      [] rule = "ci-green" -> r.ci = "none"
      [] rule = "landing-tree" ->
           CASE Variant = "no-base-tip" -> r.ci = "train"
             [] Variant = "train-tree" -> r.ci = "old"
             [] OTHER -> ~TestedTree(r)
      [] OTHER -> FALSE

RECURSIVE FirstFailing(_, _)
FirstFailing(r, rules) ==
    IF rules = <<>> THEN "none"
    ELSE IF Fails(r, Head(rules)) THEN Head(rules)
    ELSE FirstFailing(r, Tail(rules))

\* The caller asks again only when the last refusal's head or tip moved or
\* its rule no longer fails.  timer-retry asks on a timer regardless.
Asks(r) == Variant = "timer-retry" \/ ~Fails(r, r.denied.rule)

\* The gate reads every fact live and, when none fails, makes the forge
\* call; unproved-outcome records the merge when the call returns success.
\* A refusal writes one deny row keyed on head, tip and rule.
MergeGate(t) ==
    LET r == pr[t]
        rule == FirstFailing(r, GateRules)
    IN /\ ~r.merged /\ ~r.call.on /\ Asks(r)
       /\ SetPR(t, IF rule = "none"
                   THEN [r EXCEPT !.call = [on |-> TRUE, head |-> TRUE,
                                            tip |-> TRUE],
                                  !.denied = NoDeny,
                                  !.reported = Variant = "unproved-outcome"]
                   ELSE [r EXCEPT !.denied =
                           [rule |-> rule, again |-> r.denied.rule = rule]])

\* The final read and the forge's merge.  The forge lands only the head the
\* gate read (--match-head-commit), and the gate re-reads the tip just
\* before the call; a moved head or tip refuses the call, and the gate runs
\* again.  verdict-other-head pins no head; no-final-reread and auto-armed
\* do not re-read the tip.  A merge makes a new tip and is reported once
\* the forge shows it; the merged row keeps no other fact.
Merged == [PRRow EXCEPT !.merged = TRUE, !.reported = TRUE]

ForgeApply(t) ==
    LET r == pr[t]
        headLive == r.call.head \/ Variant = "verdict-other-head"
        tipLive == r.call.tip \/ Variant \in {"no-final-reread", "auto-armed"}
    IN /\ ~r.merged /\ r.call.on
       /\ IF headLive /\ tipLive
          THEN /\ pr' = [u \in Tasks |-> IF u = t THEN Merged ELSE Moved(pr[u])]
               /\ UNCHANGED task
          ELSE SetPR(t, [r EXCEPT !.call = NoCall])

GateNext ==
    \/ BaseAdvance
    \/ \E t \in Tasks :
        \/ Push(t)
        \/ \E b \in {"tip", "train"} : CIReport(t, b)
        \/ \E v \in {"accept", "unpinned", "same-family"} : GradeHead(t, v)
        \/ \E h \in BOOLEAN : Hold(t, h)
        \/ Amend(t)
        \/ MergeGate(t) \/ ForgeApply(t)

\* The two tasks are interchangeable, so TLC checks one of each mirror pair.
TaskSymmetry == Permutations(Tasks)

\* The gate never reads task, so it holds an empty placeholder.
GateSpec == GateStart /\ task = <<>> /\ [][GateNext]_vars

---------------------------------------------------------------------------
(* The merge gate's properties.                                            *)

\* What must hold of the head and tree the forge lands, read in the state
\* just before it lands them.
SafeToLand(r) ==
    /\ Accepted(r) /\ Pinned(r) /\ OtherFamily(r)
    /\ r.vhead
    /\ r.ci # "none"
    /\ TestedTree(r)
    /\ ~r.hold

\* Safety: every merge lands a head and tree that are safe to land.
MergeSafe ==
    [][\A t \in Tasks :
           ~pr[t].merged /\ pr'[t].merged => SafeToLand(pr[t])]_vars

\* Safety: firstmate reports a merge only once the forge shows it.
ReportedImpliesMerged == \A t \in Tasks : pr[t].reported => pr[t].merged

\* Safety: no refusal repeats the one before it on the same head, tip and
\* rule.
NoRepeatDeny == \A t \in Tasks : ~pr[t].denied.again

GateTypeOK ==
    \A t \in Tasks :
        LET r == pr[t] IN
        /\ r.ci \in {"none", "tip", "old", "train"}
        /\ r.verdict \in {"none", "accept", "unpinned", "same-family"}
        /\ r.denied.rule \in
               {"none"} \cup {GateRules[i] : i \in 1..Len(GateRules)}
        /\ {r.vhead, r.hold, r.call.on, r.call.head, r.call.tip, r.denied.again,
            r.merged, r.reported} \subseteq BOOLEAN
=============================================================================
