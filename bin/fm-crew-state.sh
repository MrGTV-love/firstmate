#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed under bin/fm-nm-run-lib.sh's contract, else
# the pane busy-signature) and reconciles the possibly-stale log against it.
# A ship `done:` is current-state done only when bin/fm-dod-lib.sh accepts the
# named head as reachable outside the worker's disposable copy; otherwise blocked.
#
# The determinism lives entirely here - run-step / pane / log reads, fixed
# mapping logic, and terminal passed-run PR detail from bounded evidence only,
# with no heuristics and no LLM.
# For a terminal passed no-mistakes run, a matching merge-poll retirement
# receipt is local merged evidence; otherwise one forge read is tried. Its bound
# comes from this host's measured forge-read durations (fm_duration_timed, key
# crew-state.forge-read, with a cold-start fallback of 5s), so a loaded host
# stretches it instead of cutting a healthy read. fm_duration_timed reads its clock
# with perl, so a host without perl runs the read under the same measured bound
# (fm_duration_limit) through fm_run_timed and records no sample.
# FM_CREW_STATE_NO_FORGE=1 keeps the receipt read but skips the forge fallback.
# An absent or unreadable PR identity yields an honest unknown, never an
# optimistic merged claim, and so does a forge read that hit its bound: the PR
# state is then reported unknown (forge read timed out; try again).
# Output is one stable, parseable, token-tight line firstmate can read every
# heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|unknown> · source: <run-step|pane|status-log|remote-endpoint|none> · <detail>
#
# fm-crew-state.sh <id> --ready-pr prints only the attributed checks-green
# run's PR URL, or nothing if that evidence is absent or superseded.
# This is a registration candidate, not a review or merge decision.
#
# fm-crew-state.sh <id> --phase prints the task's lifecycle phase. This table
# is the single derivation of "what phase is task X in"; every reader asks it,
# and bin/fm-lint-status-verbs.sh fails a new copy of its status-verb parsing
# elsewhere. It reads only existing records, never a no-mistakes run or the
# forge, so it is cheap enough for every refresh:
#
#   phase: <phase> · reason: <reason> · <evidence>
#
# First match wins; the reason is a stable token naming the row that matched
# and its cause, for a caller that must tell apart causes one phase merges:
#   closed             the backlog row is Done                      row-done
#   waiting-captain    the backlog row carries an active captain hold
#                                                                   captain-hold
#   waiting-firstmate  the task record's endpoint is dead or missing and the
#                      current status declaration is not done: after a
#                      declared failure                             failed
#                      after a blocker or open decision    endpoint-gone-asking
#                      during a declared pause or captain-held wait
#                                                         endpoint-gone-waiting
#                      otherwise                                    endpoint-gone
#                      or a live declaration of failure             failed
#                      or of a blocker or open decision             asking
#                      or a verdict for the current head is blocked with
#                      blocked_owner firstmate                      verdict-blocked
#   waiting-external   an endpoint not proven dead whose current declaration
#                      is `paused: ... until <t>` (unknown liveness is named
#                      in the evidence)                             paused-until
#                      an active backlog hold with a date           hold-dated
#                      an open blocked-by edge                      blocked-by
#   running            the task record exists with an accept verdict for the
#                      current head and an undated pause or a captain-held
#                      declaration current                          declared-wait
#   landing            a verdict for the current head is accept and the
#                      recorded PR has no merge record: after a done
#                                                                   verdict-accept
#                      while the worker is still at work
#                                                        verdict-accept-working
#   fixing             a verdict for the current head is reject     verdict-reject
#   grading            the current declaration is done and no verdict names
#                      the current head                             done-unverdicted
#   running            the task record exists: with an undated pause or a
#                      captain-held declaration current             declared-wait
#                      with an accept verdict for the current head
#                      whose PR is merged                           merged
#                      otherwise                                    record
#   queued             no task record, and the task is assigned: its backlog
#                      row is In flight (a dispatch that left no record)
#                                                                   in-flight-row
#                      or its latest dispatch record in
#                      state/fleet-ledger.jsonl is task.capacity_refused
#                      rather than task.dispatched                  capacity-refused
# A dead endpoint outranks any declared wait, so a worker that pauses until
# next month and then dies reads waiting-firstmate on the next read. A wait
# with no declared end (an undated pause, an undated hold of any kind but
# captain) is not waiting-external: it reads by the rows below it.
# Nothing matching prints `unassigned · reason: no-record`: a plain backlog
# row is the captain's queue, not a task. A backlog row or status log that
# cannot be read (a status log that is a symbolic link is never followed)
# prints `unknown` with reason row-unreadable or status-unreadable, never a
# guessed phase.
# Records read, each only when an earlier row has not already matched:
#   - the backlog row, from FM_CREW_STATE_ROW_OVERRIDE when the caller already
#     read it ("<state> <held> <blocked> <hold-kind> [<hold-until>]", `-` for
#     an absent field, or `none` for a task with no row), otherwise through
#     bin/fm-backlog-transition-lib.sh;
#   - state/<id>.meta and its endpoint through fm_backend_agent_alive (only
#     positive death evidence reads dead; a remote secondmate's endpoint is not
#     read here, and a record naming no endpoint has none), unless the caller
#     owns liveness itself and supplies FM_CREW_STATE_ENDPOINT_OVERRIDE
#     (alive, dead or unknown), so no second probe races its own;
#   - the status declaration through status_current_line, so an open decision
#     outlives unrelated later lines;
#   - state/<id>.verdict.json: one JSON object whose task is <id>, overall is
#     accept, reject or blocked, head is a lowercase hex commit id, and
#     blocked_owner is firstmate or captain for blocked and null otherwise.
#     Anything else is no verdict, and a verdict speaks only for its own head:
#     the worktree's HEAD, else the recorded pr_head=;
#   - the merge record for the recorded pr= (fm_dod_pr_merged_on_forge reads
#     state/<id>.pr-poll-merge-notified and makes no forge read);
#   - state/fleet-ledger.jsonl, whose readers ignore unrecognized events.
#
# An omp session that publishes a live-model record (bin/fm-omp-live-model.ts)
# adds trailing components, after any detail, to the default state line:
#   model-drift: <provider/id> live (recorded <provider/id>)
#       the model serving the session differs from the model recorded at launch,
#       for example after omp moved it down a fallback chain. A record is
#       compared only when the launch recorded an explicit provider/id.
#   run-error: <message>
#       the session's last run ended in an error that no retry or fallback
#       recovered, so a session that stopped on an error says so.
#   model-stale: <model> on <harness> is older than <newer> in the <harness> catalog
#       any harness: the launch was told, at spawn, that a newer model of the
#       same family was in its catalog (bin/fm-model-freshness.sh owns the rule).
#       A trailing "(admitted by captain pin)" or "(admitted at launch)" marks a
#       stale model the spawn gate let through (docs/configuration.md#model-freshness).
# Absence of either component is not evidence of health: a session that has not
# published a record (not omp, not yet started, or remote) adds nothing.
# Each run-attribution lookup uses FM_CREW_STATE_NM_TIMEOUT as a no-output/no-CPU
# interval (default 900 seconds), not a wall-clock deadline. Slow productive reads
# finish and are used. A proven stalled lookup is never retried and ends the line
# with `run-store: skipped (no output or CPU progress)`. A cut first status read leaves the pane and
# status-log fallback below to answer. A cut overview, inventory, id-addressed
# status or identity runs-list read reports an unknown run-step verdict. A cut
# runs-list read after a bound run is skipped and the bare status answer stands;
# a cut fallback runs-list leaves the pane and status-log fallback to answer.
# After the first cut, no later no-mistakes read runs in that crew read: each
# counts as cut without running (FM_NM_READ_STALLED in bin/fm-nm-run-lib.sh), so
# a wedged daemon costs one interval and the fallbacks above still answer.
#
# A run-step reading whose run came from inventory selection ends its detail
# with a `run: <id>` field naming that run, and a terminal one appends
# `pr=<url>` after it. The field is always the last clause of the detail so the
# separator never splits a sentence. The supersession verdict labels the same id
# `earlier run: <id>`, and a verdict taken from the ledger's own row carries no
# run id at all, because there the id belongs to a run the verdict did not come
# from (rule 2b).
#
# Logic, numbered for reference; rules 2b and 3 each record that rule 3's
# status-log reconciliation is applied before rule 2b:
#   1. Resolve worktree + backend target + kind from state/<id>.meta. A meta
#      recording remote_host= is a remote secondmate: its worktree and endpoint
#      live on that host, so the local worktree and pane reads are skipped and
#      the remote host is asked for the endpoint's recovery-grade state
#      (fm-on.sh + fm-remote-secondmate-control.sh state). alive falls through
#      to the routed status log; dead/missing report the remote verdict; an
#      unreachable or unreadable remote reports unknown-remote, never a false
#      gone/dead.
#   2. Matching no-mistakes run for this crew's branch AND current code identity,
#      active or terminal (from `axi status`, or the coarse `no-mistakes runs`
#      fallback)? Branch name alone is not enough: a historical run on a reused
#      branch whose head was rewritten or diverged must not be attributed.
#      A run EXECUTING on this crew's branch (pending, running, fixing or ci -
#      the detail-object vocabulary, which carries all four; the selected route
#      re-reads it by id and the legacy route passes the same detail SHAPE, and
#      neither is the overview table's narrower status column)
#      is authoritative REGARDLESS of head (fm_nm_run_is_executing in
#      bin/fm-nm-run-lib.sh) as long as an explicit probe has not ANSWERED that
#      the daemon is down (nm_daemon_answered_down): the rebase step
#      integrates newer main into the branch, by merge where
#      `rebase: strategy: merge` is set and otherwise by rewriting the submitted
#      commits, CI merge-conflict repair can still rewrite its history, and fix
#      rounds commit in the pipeline's own checkout, so a
#      live run's head routinely differs from the local head, and reading an
#      older run that still matches the local head would report a working crew
#      as failed - but
#      a record still saying `running` because the daemon died under it is
#      evidence from a dead instrument, exactly as for a terminal record, and
#      must not answer once the worktree has moved off the run head. Every
#      other run -
#      terminal, or parked at a gate - matches only when its head equals the
#      worktree HEAD, or the worktree HEAD is an ancestor of the run head
#      (pipeline fix commits advanced the run on the same line of history);
#      local work that advanced past the run head, or diverged from it,
#      invalidates attribution. While the pipeline owns the branch
#      (branch_sync.state=pipeline_owned), its own custody attribution also
#      binds ANY ACTIVE run - executing or parked - without head equality
#      (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh), and that
#      route is deliberately OUTSIDE the daemon rule below: while the pipeline
#      holds custody its own attribution is the attribution, and second-guessing
#      it here is a change to a route this fix does not otherwise touch.
#      A parked run head whose commit object the task copy never fetched cannot
#      be verified locally; that row is recognized only as a provable
#      pipeline-owned continuation - the branch's ACTIVE newest ledger row,
#      anchored by the row immediately before it having ended at exactly this
#      worktree's head (rule owned by fm_nm_runs_status_for_worktree in
#      bin/fm-nm-run-lib.sh). The coarse runs-ledger fallback has NO
#      branch-name-only acceptance: an executing `axi status` record is the one
#      live bind, so a ledger row that cannot be tied to this worktree's head
#      never answers on branch name alone. A record whose daemon has ANSWERED
#      down reads unknown and names the dead instrument on exactly ONE route:
#      the id-addressed selected run whose head this copy cannot resolve and
#      whose continuation the ledger anchor proves. The coarse ledger fallback
#      carries NO such verdict - it reports the same status word for a
#      head-matching row and an anchored one, so any rule there would also catch
#      head-tied rows, and a record whose head still equals or precedes the
#      worktree HEAD keeps its original working reading, as it always has.
#      A record whose
#      identity is proven by NEITHER head nor ledger anchor is not this
#      worktree's run to report on: it leaves HAVE_RUN=0 so the pane and status
#      log answer, because a stale record naming this branch must never override
#      a crew that is visibly working.
#      A run PARKED at a gate is exempt from the dead-instrument verdict: an
#      open decision stays open when the instrument dies, so it keeps its gate
#      and findings.
#      fm_nm_select_run in bin/fm-nm-run-lib.sh owns complete run selection
#      and ambiguity reporting. The selected run's id-addressed status must
#      agree on id, branch, and live/terminal class before attribution;
#      disagreement reports unknown with available candidate ids.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working
#      (the id-addressed detail read carries step words the overview does not),
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed/passed-with-override/passed-with-skips -> done,
#      failed -> failed, cancelled -> unknown (no verdict unless the green
#      delivery safeguard below applies). A cancelled outcome takes precedence
#      over an interrupted step's failed status or outstanding gate findings;
#      it does not rewrite historical events or backlog records.
#      passed-with-override is a passing outcome
#      carrying an explicitly approved Test or CI exception (no-mistakes' own
#      vocabulary), read identically to a clean passed. passed-with-skips is
#      also a passing outcome (publication or CI verification was
#      automatically skipped, no-mistakes' own vocabulary), read as done but
#      with that skip kept visible in the detail, unlike a clean passed.
#      A passing run on a mode=no-mistakes task also needs the supported
#      revision-bound evidence `no-mistakes axi status` exposes: the immutable
#      verification-plan snapshot, its bytes still hashing to the recorded
#      sha256, and the run head being the task's recorded pr_head or
#      attributing to this copy's HEAD (fm_nm_evidence_problem in
#      bin/fm-nm-run-lib.sh). Missing or
#      mismatched evidence reads unknown with the exact reason; a coarse
#      inventory word cannot supply it. That proves the plan and revision were
#      accounted for, never that the reviewer graded every item correctly.
#      EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a check of the full ci-step log overrides working -> done once checks read
#      green, so a green PR is never silently read as still-validating. And a
#      terminal failed or cancelled run whose only unfinished step is the ci
#      monitor, after every substantive step completed (an explicitly skipped
#      rebase is allowed) and the ci log's last marker reads checks green,
#      also reads done only when the bounded forge read confirms the PR is
#      open (held-for-merge) or merged. Closed, missing, unreadable, or skipped
#      forge evidence leaves the original failed or unknown classification.
#      A monitor whose only remaining job is to observe a merge decision must not
#      convert the absence of that decision into a failure verdict
#      (nm_reclassify_failed_run_as_held_green). A run whose daemon marked it
#      ci_monitor_interrupted (outcome ci-monitor-interrupted; the shared daemon
#      restarted under the merge poll) reads done only when its steps[] table
#      has every step completed (only the interrupted ci monitor may be
#      recorded skipped), the pr step completed, the run records a PR, and the
#      bounded forge read confirms that PR is open or merged; the detail names
#      the observed disposition and the PR (nm_interrupted_run_is_finished). It
#      takes precedence over the worker's own declarations like every
#      attributed run. Any other step state, no recorded PR, or a closed,
#      missing, unreadable, or skipped forge read reads unknown on every route:
#      the id-addressed route (unrecognized run status), the outcome arm
#      (outcome: ci-monitor-interrupted), and the status-only arm (status:
#      ci_monitor_interrupted). The first two keep the reading they had before
#      the status was mapped; the status-only arm read working then and now
#      agrees with them, because the run is terminal and a terminal run is
#      never working. In the
#      coarse runs-ledger fallback (no steps table, no ci log), a terminal
#      FAILED record whose daemon an explicit probe proves down reads unknown,
#      never failed: an instrument failure must not read as work failure
#      (nm_daemon_probe_down).
#   2b. A TERMINAL reading - failed OR done - is authoritative only
#      while nothing newer contradicts it, because head identity binds whatever
#      run last sat on this head, not necessarily this branch's current one -
#      and a stale terminal reading here is promoted into a captain-facing
#      terminal outcome by bin/fm-inactive-reconcile.sh. A false SUCCESS is the
#      worse of the two mistakes, because nobody goes looking, so the currency
#      test is the same in both directions: a later run on this branch that
#      cannot be bound here is reported as unknown - history, but no proof of
#      the present. A FAILED reading is additionally answered from a newer
#      record where one states a terminal outcome for this worktree: a later
#      COMPLETED run the ledger proves is current, or the ledger's own FAILED
#      verdict; a later CANCELLED row carries no verdict, so it leaves the
#      failure unprovable (unknown) like any other unbindable row. A DONE
#      reading claims no such verdict, because unknown is already the whole
#      answer a contradicted success may publish.
#      Because the ledger has no run ID,
#      an equal head does not identify a rerun; a terminal row supplies newer
#      truth when its observable status, head, or PR differs. Nothing else does,
#      so a real failure is never hidden. The whole rule needs two records to
#      compare, so it applies only to a run attributed from `axi status`: a
#      coarse reading IS the ledger's own answer for this worktree, and a record
#      cannot supersede itself.
#      A self-declared pause or done in the status log is NOT one of those
#      records. The reader once ordered such a declaration against the ledger's
#      date column, let a later one supersede the failure, and published the
#      ordering it believed it had proven as a detail field. Those rules were
#      removed after repeated defects: the date column stamps a run's START, so
#      it can never prove a declaration newer than the moment the run finished,
#      and every narrowing of the rule left another shape in which a real
#      failure was hidden or a crew's mid-run word was minted as a terminal
#      verdict. The reader now claims no ordering between the log and the run:
#      where a later ledger row leaves the current state unprovable it answers
#      unknown, and otherwise the failed reading stands.
#      Independently of outcome, a terminal reading publishes a PR only when the
#      current-run evidence still attributes that reading, or when the ledger
#      offers no row for this branch at all: an absent row is absence of
#      contradicting evidence, not disproof, and one record cannot be
#      authoritative for the verdict while being untrusted for the link that
#      makes it actionable (the long-inactive crews bin/fm-inactive-reconcile.sh
#      scans routinely have runs outside the listing window). A row that EXISTS
#      and cannot be bound still publishes no PR.
#      Every answer here is reached only AFTER rule 3 below has reconciled the
#      status log, so rule 3's daemon-socket-down override outranks all of them,
#      not merely a plainly attributed run record: an instrument failure must not
#      read as work failure. A verdict taken from the ledger row also names that
#      row's status and PR together and names the attributed run only as the
#      reading that row could not be bound to, so a single line never labels one
#      run's outcome with another run's identity, and never asserts a second,
#      earlier run the unbindable row does not prove.
#      With the read cache on (bin/fm-nm-read-cache-lib.sh), its database check
#      proving the attributed run is still the branch's newest terminal run
#      stands in for the ledger read, because that is the newest row's whole
#      answer; a disabled cache or an unreadable database reads the ledger.
#   3. Reconcile the status log through fm-classify-lib.sh's status_current_line:
#      open decisions survive unrelated events and continuation prose cannot
#      hide a declaration. Ship/scout terminal declarations supersede stale log
#      decisions. If it says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked. A `blocked:` line that reports a
#      refused or missing daemon socket remains blocked even if an attributed
#      run record is stale or terminal, for as long as that blocker is still the
#      log's latest event; this reconciliation runs BEFORE rule 2b, so that
#      blocker also outranks rule 2b's supersession and unknown answers. The
#      same holds for any open decision when the run
#      record itself is UNVERIFIED (its daemon answered down): the crew saw its
#      gate or blocker first hand, so needs-decision stays parked and blocked
#      stays blocked, with the unverified record named as the reason.
#      Other daemon, timeout, or unreachability
#      claims are superseded BECAUSE THE RUN IS ALIVE when the run is
#      running/fixing with recent reported activity: a killed or timed-out drive
#      call is not daemon death, so that claim is answered by steering the crew
#      to reattach, not by escalating.
#   4. No current run for this crew (pre-validation, uninitialized repository,
#      proven historical head, or kind=scout): fall back to the recorded
#      backend's pane busy state, then the resolved status declaration
#      when its verb maps to a recognized run-state. Decision-only events such as
#      `resolved` never become current state or detail.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux and herdr, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Read-only for the task, its worktree and the pipeline. Its one write is the
# disposable per-task read cache under state/, which keeps the no-mistakes reads
# of a finished run from being made again; every other read is made fresh (the
# contract is owned by bin/fm-nm-read-cache-lib.sh; FM_CREW_STATE_NM_CACHE=off
# reads everything fresh). Always exits 0 on a successful read regardless
# of state; exit 2 only on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-nm-read-cache-lib.sh
. "$SCRIPT_DIR/fm-nm-read-cache-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-duration-lib.sh
. "$SCRIPT_DIR/fm-duration-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"

ID=${1:-}
OUTPUT=${2:-}
if [ -z "$ID" ] || [ "$#" -gt 2 ] \
  || { [ "$#" -eq 2 ] && [ "$OUTPUT" != --ready-pr ] && [ "$OUTPUT" != --phase ]; }; then
  echo "usage: fm-crew-state.sh <id> [--ready-pr|--phase]" >&2
  exit 2
fi
# The phase read asks the backlog itself only when its caller did not.
if [ "$OUTPUT" = --phase ] && [ -z "${FM_CREW_STATE_ROW_OVERRIDE+set}" ]; then
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
fi

# Fleet snapshot composition supplies its captured metadata path here so every
# state read resolves the same task generation selected by that snapshot.
META=${FM_CREW_STATE_META_OVERRIDE:-"$STATE/$ID.meta"}
LOG=${FM_CREW_STATE_STATUS_OVERRIDE:-"$STATE/$ID.status"}
# The daemon may be working outside this process tree. Allow its quiet reads
# the same 15-minute inactivity policy as fm-duration.py, never a 10s wall kill.
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-$((15 * 60))}
case "$NM_TIMEOUT" in ''|*[!0-9]*|0) NM_TIMEOUT=$((15 * 60)) ;; esac
: "${FM_DOD_NM_STALL_SECS:=$NM_TIMEOUT}"
# Shell-local: only this read-only consumer opts into the shared runner mode.
FM_NM_READ_PROGRESS=1
FM_NM_READ_STALLED=0
# Answer the Python capability probe once here: every read runs in a subshell.
fm_posix_python || true
# How many of the most recent `no-mistakes runs` rows each ledger read
# (fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh) scans for the legacy
# fallback or an unfetched-head continuation (docs/configuration.md owns the
# setting). Generous enough to
# still find a branch's own run on a busy multi-crew fleet without listing the
# entire history every call.
FM_CREW_STATE_RUNS_LIMIT=${FM_CREW_STATE_RUNS_LIMIT:-200}
case "$FM_CREW_STATE_RUNS_LIMIT" in ''|*[!0-9]*) FM_CREW_STATE_RUNS_LIMIT=200 ;; esac
SEP=' · '

# Trailing components from the session's live-model record (header owns them);
# set once the task's metadata is resolved below.
LIVE_NOTE=''

# Disclose a lookup the bounded runner cut (exit 124), once per read.
nm_note_cut() {  # <exit-status>
  [ "$1" = 124 ] || return 0
  FM_NM_READ_STALLED=1
  case "$LIVE_NOTE" in *"${SEP}run-store: skipped"*) return 0 ;; esac
  LIVE_NOTE="${LIVE_NOTE}${SEP}run-store: skipped (no output or CPU progress)"
}

# Render the requested view of the resolved state. Detail and ready PR are optional.
emit() {  # <state> <source> [detail] [ready-pr]
  if [ "$OUTPUT" = --ready-pr ]; then
    if [ "$1" = "done" ] && [ -n "${4:-}" ]; then
      printf '%s\n' "$4"
    fi
    exit 0
  fi
  local line="state: $1${SEP}source: $2"
  [ -n "${3:-}" ] && line="$line${SEP}$3"
  [ -z "$LIVE_NOTE" ] || line="$line$LIVE_NOTE"
  printf '%s\n' "$line"
  exit 0
}

# A terminal run-step reading appends the PR its own run opened as `pr=<url>`;
# <ready-pr> is the checks-green PR the --ready-pr view prints, unchanged.
emit_run() {  # <state> <detail> [pr] [ready-pr]
  local detail=$2
  case "$1" in
    done|failed) [ -z "${3:-}" ] || detail="$detail${SEP}pr=$3" ;;
  esac
  emit "$1" run-step "$detail" "${4:-}"
}

# --- meta resolution --------------------------------------------------------

# The LAST value recorded for a key in a key=value file, read with no process
# started. Absent or unreadable files yield an empty value.
record_value_to() {  # <output-variable> <file> <key>
  local _line _value=''
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      "$3="*) _value=${_line#*=} ;;
    esac
  done < "$2" 2>/dev/null || :
  printf -v "$1" '%s' "$_value"
}

meta_value_to() {  # <output-variable> <key>
  record_value_to "$1" "$META" "$2"
}

# --- lifecycle phase (the header owns the table) ------------------------------

phase_emit() {  # <phase> <reason> <evidence>
  printf 'phase: %s%sreason: %s%s%s\n' "$1" "$SEP" "$2" "$SEP" "$3"
  exit 0
}

# PHASE_ROW is "<state> <held> <blocked> <hold-kind> <hold-until>", `none` when
# this home keeps no row for the task, or empty with PHASE_ROW_ERROR when it
# cannot be read.
phase_row_read() {  # <kind>
  local data gate=0
  PHASE_ROW=
  PHASE_ROW_ERROR=
  if [ -n "${FM_CREW_STATE_ROW_OVERRIDE+set}" ]; then
    PHASE_ROW=$FM_CREW_STATE_ROW_OVERRIDE
    return 0
  fi
  data="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
  fm_backlog_row_readable "$data" "$1" || gate=$?
  case "$gate" in
    0) ;;
    1) PHASE_ROW=none; return 0 ;;
    *) PHASE_ROW_ERROR="backlog unreadable: ${FM_BACKLOG_TRANSITION_ERROR:-no reason given}"; return 0 ;;
  esac
  if fm_backlog_row_probe "$data" "$ID"; then
    PHASE_ROW="$FM_BACKLOG_ROW_STATE ${FM_BACKLOG_ROW_HOLD_KIND:--} ${FM_BACKLOG_ROW_HOLD_UNTIL:--}"
  elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    PHASE_ROW=none
  else
    PHASE_ROW_ERROR="backlog row unreadable: ${FM_BACKLOG_ROW_ERROR:-no reason given}"
    [ "$FM_BACKLOG_ROW_SHOW_WEDGED" != 1 ] || PHASE_ROW_ERROR="phase-read-timeout:$PHASE_ROW_ERROR"
  fi
}

# The commit a verdict must name: the worktree's HEAD, else the recorded pr_head=.
phase_head_to() {  # <out-var>
  local _wt _head=''
  meta_value_to _wt worktree
  if [ -n "$_wt" ] && [ -d "$_wt" ]; then
    _head=$(git -C "$_wt" rev-parse --verify -q HEAD 2>/dev/null) || _head=''
  fi
  [ -n "$_head" ] || meta_value_to _head pr_head
  case "$_head" in *[!0-9a-f]*) _head='' ;; esac
  printf -v "$1" '%s' "$_head"
}

# PHASE_VERDICT and PHASE_VERDICT_OWNER from a well-formed verdict for the
# current head; both stay empty for a missing, malformed or other-head verdict.
phase_verdict_read() {
  local file="$STATE/$ID.verdict.json" fields head overall verdict_head owner
  PHASE_VERDICT=
  PHASE_VERDICT_OWNER=
  [ -f "$file" ] || return 0
  fields=$(jq -er -s --arg id "$ID" '
    if length == 1 then .[0] else empty end
    | select(type == "object" and .task == $id
        and (.overall == "accept" or .overall == "reject" or .overall == "blocked")
        and (.head | type == "string" and test("^[0-9a-f]{7,64}$"))
        and (if .overall == "blocked"
             then (.blocked_owner == "firstmate" or .blocked_owner == "captain")
             else .blocked_owner == null end))
    | "\(.overall) \(.head) \(.blocked_owner // "-")"' "$file" 2>/dev/null) || return 0
  read -r overall verdict_head owner <<EOF
$fields
EOF
  phase_head_to head
  [ -n "$head" ] && [ "$verdict_head" = "$head" ] || return 0
  PHASE_VERDICT=$overall
  PHASE_VERDICT_OWNER=$owner
}

# 0 when the task's latest dispatch record in the fleet ledger is a capacity
# refusal. An absent ledger, or one with no such record, is no refusal.
phase_capacity_refused() {
  local ledger="$STATE/fleet-ledger.jsonl" last
  [ -f "$ledger" ] || return 1
  last=$(grep -F -- "\"$ID\"" "$ledger" 2>/dev/null | jq -Rr --arg id "$ID" '
    fromjson? | select(type == "object" and .task == $id
      and (.event == "task.dispatched" or .event == "task.capacity_refused")) | .event' 2>/dev/null \
    | tail -1)
  [ "$last" = task.capacity_refused ]
}

task_phase() {
  local kind=ship row_state row_held row_blocked row_hold row_until line='' verb='' declared=working
  local liveness='' rc=0 remote='' backend='' target='' endpoint=unknown pr='' gone note=
  local landing="verdict-accept" has_meta=0
  [ ! -f "$META" ] || has_meta=1
  if [ "$has_meta" = 1 ]; then
    meta_value_to kind kind
    [ -n "$kind" ] || kind=ship
  fi
  phase_row_read "$kind"
  if [ -z "$PHASE_ROW" ]; then
    case "$PHASE_ROW_ERROR" in
      phase-read-timeout:*) phase_emit unknown phase-read-timeout "the backlog read did not finish: ${PHASE_ROW_ERROR#phase-read-timeout:}" ;;
    esac
    phase_emit unknown row-unreadable "$PHASE_ROW_ERROR"
  fi
  read -r row_state row_held row_blocked row_hold row_until <<EOF
$PHASE_ROW
EOF
  [ "$row_state" != "done" ] || phase_emit closed row-done "backlog row done"
  if [ "$row_held" = yes ] && [ "$row_hold" = captain ]; then
    phase_emit waiting-captain captain-hold "captain hold on the backlog row"
  fi
  if [ "$has_meta" = 1 ]; then
    # A status log that is a link or no readable file is refused, never followed.
    if [ -L "$LOG" ] || { [ -e "$LOG" ] && { [ ! -f "$LOG" ] || [ ! -r "$LOG" ]; }; }; then
      phase_emit unknown status-unreadable "status log ${LOG##*/} is not a readable regular file"
    fi
    line=$(status_current_line "$LOG" "$kind") || rc=$?
    [ "$rc" -ne 2 ] \
      || phase_emit unknown status-unreadable "status log ${LOG##*/} is past the status read limits and cannot be read"
    verb=$(status_line_verb "$line")
    case "$verb" in
      "done") declared="done" ;;
      failed) declared=failed ;;
      blocked|needs-decision) declared=asking ;;
      *) ! status_is_paused_or_captain_held "$line" || declared=waiting ;;
    esac
    meta_value_to remote remote_host
    fm_backend_target_of_meta_to target "$META"
    if [ -n "${FM_CREW_STATE_ENDPOINT_OVERRIDE:-}" ]; then
      endpoint=$FM_CREW_STATE_ENDPOINT_OVERRIDE
    elif [ -z "$remote" ]; then
      fm_backend_of_meta_to backend "$META"
      if [ -n "$target" ]; then
        endpoint=$(fm_backend_agent_alive "$backend" "$target")
      else
        endpoint=dead
      fi
    fi
    [ -z "$verb" ] || note="$verb: $(status_line_note "$line")"
    if [ "$endpoint" = dead ] && [ "$declared" != "done" ]; then
      gone="endpoint ${target:-unrecorded} is gone without a done"
      case "$declared" in
        failed) phase_emit waiting-firstmate failed "$note ($gone)" ;;
        asking) phase_emit waiting-firstmate endpoint-gone-asking "$gone; last status $note" ;;
        waiting) phase_emit waiting-firstmate endpoint-gone-waiting "$gone; last status $note" ;;
        *) phase_emit waiting-firstmate endpoint-gone "$gone${note:+; last status $note}" ;;
      esac
    fi
    case "$declared" in
      failed|asking) phase_emit waiting-firstmate "$declared" "$note" ;;
    esac
    phase_verdict_read
    if [ "$PHASE_VERDICT" = blocked ] && [ "$PHASE_VERDICT_OWNER" = firstmate ]; then
      phase_emit waiting-firstmate verdict-blocked "verdict blocked on firstmate for the current head"
    fi
    # A dead endpoint already returned above, so a dated pause holds unless
    # death is proven; unknown liveness is named in the evidence.
    if status_paused_until "$line" >/dev/null; then
      [ "$endpoint" = alive ] || liveness=" (endpoint liveness $endpoint)"
      phase_emit waiting-external paused-until "$verb$liveness: $(status_line_note "$line")"
    fi
  fi
  if [ "$row_held" = yes ] && [ "${row_until:--}" != - ]; then
    phase_emit waiting-external hold-dated "backlog hold${row_hold:+ ($row_hold)} until $row_until"
  fi
  [ "$row_blocked" != yes ] || phase_emit waiting-external blocked-by "blocked-by dependency still open"
  if [ "$has_meta" = 1 ]; then
    if [ "$PHASE_VERDICT" = accept ]; then
      [ "$declared" != waiting ] || phase_emit running declared-wait "$note"
      meta_value_to pr pr
      if ! fm_dod_pr_merged_on_forge "$STATE" "$ID" "$pr"; then
        [ "$declared" = "done" ] || landing="verdict-accept-working"
        phase_emit landing "$landing" "verdict accept for the current head${pr:+, $pr} not merged"
      fi
      phase_emit running merged "verdict accept for the current head, ${pr:-its PR} merged and the row not yet closed"
    fi
    [ "$PHASE_VERDICT" != reject ] || phase_emit fixing verdict-reject "verdict reject for the current head"
    if [ "$declared" = "done" ] && [ -z "$PHASE_VERDICT" ]; then
      phase_emit grading done-unverdicted "done with no verdict for the current head"
    fi
    [ "$declared" != waiting ] || phase_emit running declared-wait "$note"
    phase_emit running record "task record present${verb:+ (last status $verb)}"
  fi
  [ "$row_state" != in_flight ] || phase_emit queued in-flight-row "backlog row In flight with no task record"
  phase_capacity_refused && phase_emit queued capacity-refused "capacity-refused dispatch with no task record"
  phase_emit unassigned no-record "no task record and no dispatch attempt"
}

[ "$OUTPUT" != --phase ] || task_phase

[ -f "$META" ] || emit unknown none "no metadata for $ID"

WT='' KIND='' HARNESS='' REMOTE_HOST='' META_MODE='' META_PROJECT='' RUN_MODE=''
meta_value_to WT worktree
meta_value_to KIND kind
meta_value_to HARNESS harness
meta_value_to REMOTE_HOST remote_host
meta_value_to RUN_MODE mode
[ -n "$KIND" ] || KIND=ship

# Live-model components for a local omp task. A secondmate publishes into its
# own home's state; every other kind publishes into this home's state.
if [ "$HARNESS" = omp ] && [ -z "$REMOTE_HOST" ]; then
  _live_file="$STATE/$ID.live-model"
  if [ "$KIND" = secondmate ]; then
    meta_value_to _live_home home
    _live_file=${_live_home:+$_live_home/state/.omp-live-model}
  fi
  if [ -n "$_live_file" ] && [ -r "$_live_file" ]; then
    record_value_to _live_model "$_live_file" model
    record_value_to _live_error "$_live_file" error
    # Record text never carries the component separator into the line.
    _live_model=${_live_model//·/}
    _live_error=${_live_error//·/}
    meta_value_to _recorded_model model
    # The launch records a model with an optional thinking suffix; the record
    # holds the bare provider/id. A bare fuzzy pattern cannot be compared.
    case "$_recorded_model" in
      *:off|*:minimal|*:low|*:medium|*:high|*:xhigh|*:max|*:auto) _recorded_model=${_recorded_model%:*} ;;
    esac
    case "$_recorded_model" in
      */*) [ -z "$_live_model" ] || [ "$_live_model" = "$_recorded_model" ] \
        || LIVE_NOTE="${SEP}model-drift: $_live_model live (recorded $_recorded_model)" ;;
    esac
    [ -z "$_live_error" ] || LIVE_NOTE="$LIVE_NOTE${SEP}run-error: $_live_error"
  fi
fi

# The spawn-time freshness warning (bin/fm-model-freshness.sh) stays on the task
# record, so a worker launched on a model a newer catalog model has passed keeps
# saying so on every line.
meta_value_to _model_stale model_stale
_model_stale=${_model_stale//·/}
[ -z "$_model_stale" ] || LIVE_NOTE="$LIVE_NOTE${SEP}model-stale: $_model_stale"

# A torn-down (or never-created) worktree has no current state to read. A
# remote secondmate's recorded worktree is a path on ITS host, so the local
# probe proves nothing for it - the remote arm below reads the true source.
if [ -z "$REMOTE_HOST" ] && { [ -z "$WT" ] || [ ! -d "$WT" ]; }; then
  emit unknown none "worktree gone (torn down?)"
fi

# --- status log ------------------------------------------------------------

# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
# A ship `done:` is not current-state done while bin/fm-dod-lib.sh refuses the
# named-head reachability gate: that claim is blocked so a disposable copy is
# not treated as finished-and-safe.
# This read never refreshes remote-tracking refs: a fetch bounded at 30 seconds
# per remote does not fit a caller's per-task bound (bin/fm-fleet-snapshot.sh
# defaults to 10 seconds) and would repeat on every read. bin/fm-pr-check.sh,
# which runs whenever a ready report is registered (including the retries of
# bin/fm-pr-ready-reconcile.sh), refreshes the same copy before it refuses, so
# a read after it sees the fetched head.
emit_ship_status_done() {  # [extra-detail]
  local extra=${1:-} reason rc=0
  meta_value_to META_MODE mode
  meta_value_to META_PROJECT project
  reason=$(fm_dod_accept_ship_done "$KIND" "$META_MODE" "$WT" "$META_PROJECT" "$LOG_LINE" "$STATE" "$ID" "$META") || rc=$?
  if [ "$rc" -eq 0 ]; then
    emit "done" status-log "$(status_line_note "$LOG_LINE")${extra:+${SEP}$extra}"
  fi
  # A run that did not answer is unknown, not a refusal: a finished ship must not
  # read as blocked because its daemon was slow to reply.
  if [ "$rc" -eq 2 ]; then
    emit unknown status-log "$reason"
  fi
  emit blocked status-log "$reason"
}

map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

LOG_RC=0
LOG_LINE=$(status_current_line "$LOG" "$KIND") || LOG_RC=$?
# A log the status read limits refuse (bin/fm-status-cap-lib.sh) is unreadable, which is
# not the same as empty: say so, naming the log, instead of answering from the pane alone.
[ "$LOG_RC" -ne 2 ] || emit unknown status-log "status log ${LOG##*/} is past the status read limits and cannot be read"
LOG_VERB=$(status_line_verb "$LOG_LINE")

# --- remote secondmate: the true source is the remote endpoint ---------------
# A remote mate's recorded worktree and backend target live on its own host, so
# the local worktree probe above and the local pane reads below would misreport
# a healthy remote mate as gone or dead. Ask the remote host for the endpoint's
# recovery-grade state over the same fm-on.sh transport fm-send uses, then read
# current activity from the routed status log exactly as for a local
# secondmate (an idle endpoint is healthy for a secondmate either way). An
# unreachable host or unreadable endpoint is reported as unknown-remote -
# explicitly NOT proof of death - so a transport blip never reads as a torn
# down or dead mate; only the remote host's own dead/missing verdict may say
# the endpoint is actually gone.
if [ -n "$REMOTE_HOST" ]; then
  if ! REMOTE_STATE=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-on.sh" "$ID" \
    fm-remote-secondmate-control.sh state "$ID" < /dev/null 2>/dev/null); then
    REMOTE_STATE=
  fi
  REMOTE_STATE=$(printf '%s\n' "$REMOTE_STATE" | tail -1)
  case "$REMOTE_STATE" in
    alive)
      if [ -n "$LOG_VERB" ]; then
        LOG_STATE=$(map_log_state "$LOG_LINE")
        if [ "$LOG_STATE" != unknown ]; then
          emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}remote endpoint alive on $REMOTE_HOST"
        fi
      fi
      emit unknown remote-endpoint "alive on $REMOTE_HOST (an idle secondmate is healthy)"
      ;;
    dead|missing)
      emit unknown remote-endpoint "remote endpoint $REMOTE_STATE on $REMOTE_HOST"
      ;;
    '')
      emit unknown remote-endpoint "unknown-remote: $REMOTE_HOST unreachable or endpoint unreadable (not proof of death)"
      ;;
    *)
      emit unknown remote-endpoint "unknown-remote: endpoint state '$REMOTE_STATE' on $REMOTE_HOST (not proof of death)"
      ;;
  esac
fi

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture instead of a bare tmux probe.
TASK_BACKEND=$(fm_backend_of_meta "$META")
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"
pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) fm_backend_target_exists tmux "$1" "$EXPECTED_LABEL" ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; a herdr crew's native `busy` is accepted
# when no record exists, but its native `idle` is NOT, because agent.get
# reports generation state (idle while a crew blocks on its own long-running
# foreground tool call) rather than turn state. The tail is captured
# unconditionally (not just for Grok) so this authoritative read also sees
# fm_busy_lib's launch-prompt backstop: without it, a launch parked on a
# recognized interactive prompt would report `working` here while the
# watcher's own poll (which always captures a tail) already classifies it
# unknown - the exact split issue #1792 describes for a different cause.
crew_busy_verdict() {  # <target>
  local tail40
  tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40=''
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, nm_field's TOON parse, and the
# attribution helpers below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.
# The status, overview, id-addressed run and ci log reads go through
# bin/fm-nm-read-cache-lib.sh, whose header owns the cache of finished runs.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}

# One forge read of a PR's state and merged flag, run as <inner-script> in its own
# bash with fm-pr-lib.sh sourced as $1. The read is the one thing here that cannot
# be watched for progress (a network call is quiet until it answers), so its bound
# is the measured one for this host. Failing to answer in time is not a verdict on
# the PR: FORGE_READ_TIMED_OUT lets the caller report unknown, try again.
FORGE_READ_TIMED_OUT=0
forge_read_record_bounded() {  # <inner-script> <args...>
  local script=$1 record state merged rc=0
  shift
  FORGE_READ_TIMED_OUT=0
  if command -v perl >/dev/null 2>&1; then
    record=$(fm_duration_timed crew-state.forge-read 5 bash -c "$script" _ "$SCRIPT_DIR/fm-pr-lib.sh" "$@" 2>/dev/null) || rc=$?
  else
    record=$(fm_run_timed "$(fm_duration_limit crew-state.forge-read 5 2>/dev/null)" bash -c "$script" _ "$SCRIPT_DIR/fm-pr-lib.sh" "$@" 2>/dev/null) || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    ! fm_timed_out "$rc" || FORGE_READ_TIMED_OUT=1
    return 1
  fi
  state=$(printf '%s\n' "$record" | sed -n 's/^state=//p' | head -1)
  merged=$(printf '%s\n' "$record" | sed -n 's/^merged=//p' | head -1)
  [ -n "$state" ] || return 1
  [ "$merged" = true ] || [ "$merged" = false ] || return 1
  FM_PR_RECORD_STATE=$state
  FM_PR_RECORD_MERGED=$merged
}

# The unknown reading for a forge read that gave no answer: a read that hit its
# bound says nothing about the PR, and says so.
forge_read_unknown() {
  if [ "$FORGE_READ_TIMED_OUT" = 1 ]; then
    printf 'run passed: PR state unknown (forge read timed out; try again)'
  else
    printf 'run passed: PR state unknown (unreadable)'
  fi
}

pr_read_record_bounded() {  # <owner> <repo> <number>
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  forge_read_record_bounded '
    . "$1"
    fm_pr_github_read_record "$2" "$3" "$4" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' "$1" "$2" "$3"
}

host_pull_read_record_bounded() {  # <provider: gitlab|forgejo> <host> <path> <number>
  case "$1" in gitlab|forgejo) ;; *) return 1 ;; esac
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  forge_read_record_bounded '
    . "$1"
    "fm_pr_${2}_read_record" "$3" "$4" "$5" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' "$1" "$2" "$3" "$4"
}

change_read_record_bounded() {  # <host> <number>
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  forge_read_record_bounded '
    . "$1"
    fm_pr_gerrit_read_record "$2" "$3" || exit 1
    printf "state=%s\nmerged=%s\n" "$FM_PR_RECORD_STATE" "$FM_PR_RECORD_MERGED"
  ' "$1" "$2"
}

passed_pr_detail() {
  local provider url host path number owner repo raw_pr state_lc
  raw_pr=$(strip_quotes "$(nm_field pr)")
  if fm_pr_url_parse "$raw_pr"; then
    provider=$FM_PR_PROVIDER
    url=$FM_PR_URL
    host=$FM_PR_HOST
    path=$FM_PR_PATH
    number=$FM_PR_NUMBER
  elif fm_pr_metadata_identity_parse "$META"; then
    provider=$FM_PR_META_PROVIDER
    url=$FM_PR_META_URL
    host=$FM_PR_META_HOST
    path=$FM_PR_META_PATH
    number=$FM_PR_META_NUMBER
  else
    printf 'run passed: PR state unknown (no PR identity)'
    return
  fi
  if fm_pr_poll_retirement_receipt_valid "$STATE" "$ID" \
    && [ "$FM_PR_RETIRE_PROVIDER" = "$provider" ] \
    && [ "$FM_PR_RETIRE_URL" = "$url" ] \
    && [ "$FM_PR_RETIRE_HOST" = "$host" ] \
    && [ "$FM_PR_RETIRE_PATH" = "$path" ] \
    && [ "$FM_PR_RETIRE_NUMBER" = "$number" ]; then
    printf 'run passed: PR merged'
    return
  fi
  if [ "${FM_CREW_STATE_NO_FORGE:-0}" = 1 ]; then
    printf 'run passed: PR state unknown (forge read skipped)'
    return
  fi

  case "$provider" in
    github)
      owner=${path%%/*}
      repo=${path#*/}
      if ! pr_read_record_bounded "$owner" "$repo" "$number"; then
        forge_read_unknown
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gitlab)
      if ! host_pull_read_record_bounded gitlab "$host" "$path" "$number"; then
        forge_read_unknown
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open|opened) printf 'run passed: PR open' ;;
        closed)      printf 'run passed: PR closed' ;;
        *)           printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    forgejo)
      if ! host_pull_read_record_bounded forgejo "$host" "$path" "$number"; then
        forge_read_unknown
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Forgejo reports a merged pull request as closed with merged true, so
      # an unmerged one is its own open or closed state.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        open)   printf 'run passed: PR open' ;;
        closed) printf 'run passed: PR closed' ;;
        *)      printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    gerrit)
      if ! change_read_record_bounded "$host" "$number"; then
        forge_read_unknown
        return
      fi
      if [ "$FM_PR_RECORD_MERGED" = true ]; then
        printf 'run passed: PR merged'
        return
      fi
      # Gerrit spells an open change NEW and a closed one ABANDONED.
      state_lc=$(printf '%s' "$FM_PR_RECORD_STATE" | tr '[:upper:]' '[:lower:]')
      case "$state_lc" in
        new)       printf 'run passed: PR open' ;;
        abandoned) printf 'run passed: PR closed' ;;
        *)         printf 'run passed: PR state %s' "$state_lc" ;;
      esac
      ;;
    *)
      printf 'run passed: PR state unknown (unreadable: %s)' "$url"
      ;;
  esac
}
# Finding count from a findings[N]{...} table header; empty when none.
nm_findings_count() {
  printf '%s\n' "$RUN_OUT" | grep -oE 'findings\[[0-9]+\]' | head -1 | grep -oE '[0-9]+'
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_ROW_RE" | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_GATE_SCALAR_RE" | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq "$FM_NM_GATE_LINE_RE"
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
nm_gate_findings_count() {
  local f row rest
  f=$(nm_findings_count)
  [ -n "$f" ] && { printf '%s' "$f"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] || return 0
  rest=${row#*|}
  rest=${rest#*|}
  rest=${rest%%|*}
  case "$rest" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$rest"
}
# 0 when the gate's own findings table holds at least one row whose `action`
# column is exactly `ask-user` - the pipeline's own record that this gate's
# answer is owed by a HUMAN, not by the crewmate (the gate's shape -
# awaiting_approval, fix_review, awaiting_agent - is reported parked in every
# case and does not by itself say who owes the answer; only a findings row whose
# `action` column is exactly `ask-user` does).
#
# Read POSITIONALLY, the way nm_gate_step_row above reads its row: locate the
# `findings[N]{...}` header, take the index of the `action` column from it, walk
# each of the N rows that follow to that index, and compare for EQUALITY. A
# substring search over the run payload cannot make this distinction - the
# trailing `description` column is free text that routinely quotes finding
# actions, and the payload also carries the branch name and step names, so a
# gate owed the crewmate's own answer would match just as readily as one owed a
# human. Column order is read from the header rather than assumed, so a table
# that grows a column keeps answering correctly. Both the header match and the
# row scan require the BRACE, so the count, the index and the rows all come from
# the same block: an earlier unbraced `findings[N]:` line from a resolved round
# must not supply the rows while the braced gate table supplies the index, which
# would read the wrong block's rows at the right block's offset
# (tests/fm-crew-state.test.sh's unbraced-precursor case pins it).
#
# Reading the index out of the header and then walking RAW COMMAS to it is only
# positional in name: the walk is sound only while every column before `action`
# is comma-free, and the producer does not quote commas inside `description`
# (tests/fm-crew-state.test.sh's own fixture proves it). A header ordering that
# puts free text before `action` would therefore let a row's description mint
# the marker - silently, with no error - which is the same class of hole the
# positional derivation exists to close, arriving by a different route. So the
# columns preceding `action` are checked against a WHITELIST of names this table
# is known to carry as short comma-free scalars, and anything else refuses:
# a whitelist rather than a blacklist of free-text names, because an unknown
# column must read as unsafe rather than as safe. When the table's shape is not
# provably safe the correct answer is the noisy one - a crewmate that went quiet
# before answering its own gate is the failure that must never be silenced.
# Residual bound, which no unquoted positional parse of this table escapes: a
# comma inside a whitelisted field's own value (a path with a comma in it, say)
# still shifts the walk.
nm_gate_awaits_human_decision() {
  local header count cols idx i name field rows row rest
  header=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*findings\[[0-9]+\]\{[^}]*\}:' | head -1)
  [ -n "$header" ] || return 1
  count=$(printf '%s' "$header" | sed -n 's/^[[:space:]]*findings\[\([0-9][0-9]*\)\].*/\1/p')
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -gt 0 ] || return 1
  cols=$(printf '%s' "$header" | sed -n 's/^[^{]*{\([^}]*\)}.*/\1/p')
  [ -n "$cols" ] || return 1
  idx=0
  i=0
  while [ -n "$cols" ]; do
    i=$((i + 1))
    name=$(strip_quotes "$(trim "${cols%%,*}")")
    if [ "$name" = action ]; then idx=$i; break; fi
    case "$name" in
      id|severity|file|line) ;;
      *) return 1 ;;
    esac
    case "$cols" in *,*) cols=${cols#*,} ;; *) cols='' ;; esac
  done
  [ "$idx" -gt 0 ] || return 1
  rows=$(printf '%s\n' "$RUN_OUT" \
    | awk -v n="$count" 'f { print; if (++c >= n) exit; next } /^[[:space:]]*findings\[[0-9]+\]\{/ { f = 1 }')
  while IFS= read -r row; do
    case "$row" in *,*) ;; *) continue ;; esac
    rest=$row
    i=1
    while [ "$i" -lt "$idx" ]; do
      case "$rest" in *,*) rest=${rest#*,} ;; *) rest=''; break ;; esac
      i=$((i + 1))
    done
    [ -n "$rest" ] || continue
    field=$(strip_quotes "$(trim "${rest%%,*}")")
    [ "$field" = ask-user ] && return 0
  done <<EOF
$rows
EOF
  return 1
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  fm_dod_note_reports_ci_ready "$(status_line_note "$LOG_LINE")"
}

# 0 when a status-log line reports positive daemon socket failure rather than a
# client-side timeout or generic unreachability.
log_reports_daemon_socket_down() {  # <line>
  local line
  line=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$line" in
    *daemon*|*no-mistakes*) ;;
    *) return 1 ;;
  esac
  case "$line" in
    *"connection refused"*|*"connections refused"*|*"socket refused connection"*|*"socket refuses connection"*|*"socket refusing connection"*|*"socket missing"*|*"socket is missing"*|*"missing socket"*) return 0 ;;
  esac
  return 1
}

# 0 when a status-log line blames the pipeline's transport rather than the work.
# None of these claims alone is evidence the daemon died: a drive call is only
# waiting for a read while the fix round runs in the background.
log_claims_pipeline_unreachable() {  # <line>
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    *daemon*|*timeout*|*"timed out"*|*unreachab*) return 0 ;;
  esac
  return 1
}

# Rows of the `active_steps[N]{...}:` table in the captured run output
# ($RUN_OUT), which the pipeline emits only while a step is actually running or
# fixing. Column order is deliberately not assumed: the header's own indentation
# bounds the block, and callers below read the table as text.
nm_active_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*active_steps\[[0-9]+\]\{/ { hdr = index($0, "active_steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# Rows of the `steps[N]{step,status,findings,duration_ms}:` table in the
# captured run output ($RUN_OUT) - the full per-step ledger, present on
# terminal runs too, unlike active_steps[] which the pipeline emits only while
# a step is actually running or fixing. Column order is deliberately not
# assumed: the header's own indentation bounds the block, and callers below
# read the table as text.
nm_steps_rows() {
  printf '%s\n' "$RUN_OUT" | awk '
    /^[[:space:]]*steps\[[0-9]+\]\{/ { hdr = index($0, "steps"); inblock = 1; next }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) { inblock = 0; next }
      match($0, /[^ \t]/)
      if (RSTART <= hdr) { inblock = 0; next }
      print
    }
  '
}

# 0 when the pipeline itself reports RECENT activity on an actively running or
# fixing step. The client prefixes a step's `last_activity` with `quiet` once no
# step log or native-agent lifecycle event has arrived for longer than its
# configured quiet warning, so its own recency verdict is the signal here rather
# than a second threshold invented in firstmate. Positive evidence is required:
# an absent table is not recency, so a run record that merely still says
# `running` while nothing executes it never reads as alive.
nm_run_activity_is_recent() {
  local rows
  rows=$(nm_active_steps_rows)
  [ -n "$rows" ] || return 1
  ! printf '%s\n' "$rows" | grep -q 'quiet'
}

# 0 when a terminal failed or cancelled run ended at the ci monitor and the
# ci log's last recognized marker reads checks green. Requires the exact
# shape, all on positive evidence: a steps[] table where every step completed
# except `ci` failed/cancelled and an optional skipped rebase (any other
# non-completed step disqualifies), plus nm_ci_checks_state=green (a genuinely red
# check, or an unreadable ci log, cannot prove delivery). This is the
# orphaned-CI-monitor gap (2026-09-05 jr-voice): a run held for a captain
# merge decision polls until the shared daemon restarts under it and marks
# the run failed, although GitHub's own check state - the actual shippability
# authority - is green and every substantive step completed.
nm_failed_run_is_green_held_ci() {
  local rows row rest step status saw_ci_failed ci_state
  rows=$(nm_steps_rows)
  [ -n "$rows" ] || return 1
  saw_ci_failed=0
  while IFS= read -r row; do
    row=$(trim "$row")
    step=$(trim "${row%%,*}")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    case "$status" in
      completed) continue ;;
      skipped)
        [ "$step" = rebase ] || return 1
        continue
        ;;
      failed|cancelled)
        [ "$step" = ci ] || return 1
        saw_ci_failed=1
        continue
        ;;
      *) return 1 ;;
    esac
  done <<EOF
$rows
EOF
  [ "$saw_ci_failed" = 1 ] || return 1
  ci_state=$(nm_ci_checks_state) || nm_note_cut $?
  [ "$ci_state" = green ]
}

# Apply the header's terminal-delivery safeguard. The earlier green log cannot
# prove current PR disposition: a subsequent close can itself end the monitor.
nm_reclassify_failed_run_as_held_green() {
  nm_failed_run_is_green_held_ci || return 1
  local disposition pr_url
  disposition=$(passed_pr_detail)
  case "$disposition" in
    "run passed: PR open") RUN_DETAIL="checks green: PR held for merge (ci monitor ended)" ;;
    "run passed: PR merged") RUN_DETAIL="checks green: PR merged (ci monitor ended)" ;;
    *) return 1 ;;
  esac
  RUN_STATE="done"
  pr_url=$(strip_quotes "$(nm_field pr)")
  [ -n "$pr_url" ] && RUN_DETAIL="$RUN_DETAIL: $pr_url"
  return 0
}

# 0 when a run the daemon marked ci_monitor_interrupted finished every step and
# its pull request is still live: the steps[] table has every step completed
# except the ci monitor itself, which the daemon records as skipped when it
# interrupts it (stored runs 01M55RW68N1QX2Q95N3FCWBBZJ, 01M55W15802GQYR8GJEXYEV49M
# and 01M56X7RST95SNK8VGQF5KH73D: all fourteen steps, only ci skipped), the pr
# step completed, the run names a PR, and the bounded forge read (passed_pr_detail,
# as in nm_reclassify_failed_run_as_held_green) shows that PR open or merged. Any
# other step state, a missing steps table, no recorded PR, or a closed, missing,
# unreadable, or skipped forge read leaves the original classification. This is
# the daemon-restart shape (2026-10-18 vernant-d3-analytics-b8-pr2-writer): the
# work was ready or already landed when the monitor stopped, so the run is
# finished, not an unknown live state. The forge read is kept in
# NM_INTERRUPTED_PR so the id-addressed gate and the outcome or status arm that
# follows it share one read.
NM_INTERRUPTED_PR=""
nm_interrupted_run_is_finished() {
  local rows row rest step status saw_pr_completed=0
  rows=$(nm_steps_rows)
  [ -n "$rows" ] || return 1
  [ -n "$(strip_quotes "$(nm_field pr)")" ] || return 1
  while IFS= read -r row; do
    row=$(trim "$row")
    step=$(trim "${row%%,*}")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    case "$status" in
      completed) [ "$step" != pr ] || saw_pr_completed=1 ;;
      skipped) [ "$step" = ci ] || return 1 ;;
      *) return 1 ;;
    esac
  done <<EOF
$rows
EOF
  [ "$saw_pr_completed" = 1 ] || return 1
  [ -n "$NM_INTERRUPTED_PR" ] || NM_INTERRUPTED_PR=$(passed_pr_detail)
  case "$NM_INTERRUPTED_PR" in
    "run passed: PR open"|"run passed: PR merged") ;;
    *) return 1 ;;
  esac
}

# Apply the finished reading for a ci_monitor_interrupted run. The state line
# says so in plain words and carries the observed PR disposition and URL.
nm_reclassify_interrupted_run_as_finished() {
  nm_interrupted_run_is_finished || return 1
  RUN_STATE="done"
  RUN_DETAIL="ci monitor interrupted after all steps completed: PR ${NM_INTERRUPTED_PR#run passed: PR }: $(strip_quotes "$(nm_field pr)")"
  return 0
}

# 0 when an explicit probe proves the shared daemon down: `no-mistakes daemon
# status` is the canonical down-probe (the same one fm-brief.sh hands crews
# before a blocked append) and exits non-zero when the daemon is not running.
# Bounded like every other CLI call; a probe that fails for any reason -
# refused socket, timeout, non-zero answer - means the daemon is not provably
# up, which is the only fact the coarse fallback needs.
nm_daemon_probe_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" != up ]
}

# 0 only when the probe ANSWERED and that answer was "down". Suppressing a LIVE
# record needs this stricter question: `not provably up` above is fail-closed,
# which is safe when it degrades a terminal record to unknown, but on a live
# record it would drop a working crew back to a possibly-stale status log every
# time the probe merely ran slow - the crew would flap between working and
# failed on probe latency alone. 124 is the bounded call's own did-not-answer
# code for a proven no-progress read, and proves nothing about daemon death.
# A slow productive probe finishes before this classification is made.
nm_daemon_answered_down() {
  nm_daemon_probe
  [ "$NM_DAEMON_ANSWER" = down ]
}

# ONE bounded `daemon status` call per crew read, cached with the three answers
# its two readers need to stay distinguishable: `up`, `unanswered` (the bounded
# call's own 124), and `down`. Collapsing `up` and `unanswered` into a single
# not-down bucket is what would force a second subprocess, and on a wedged
# daemon each probe burns the full timeout inside the supervisor's per-crew
# polling loop.
nm_daemon_probe() {
  local rc=0
  [ -n "$NM_DAEMON_ANSWER" ] && return 0
  fm_nm_run_checked "$WT" "$NM_TIMEOUT" daemon status >/dev/null || rc=$?
  nm_note_cut "$rc"
  case "$rc" in
    0)   NM_DAEMON_ANSWER=up ;;
    124) NM_DAEMON_ANSWER=unanswered ;;
    *)   NM_DAEMON_ANSWER=down ;;
  esac
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the captain, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" or "no CI checks reported - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run). Reads the ci step's log via `axi logs --full` and scans
# it for the MOST RECENT recognized marker (the log is append-only/chronological,
# so the last match is current): green with nothing red after it means CI is
# green right now, still only waiting on merge/close.
# "base branch advanced (..), re-arming CI monitor timeout" is deliberately NOT
# a marker: the monitor logs a checks state only when that state changes, and a
# base advance re-arms only its idle timeout without clearing readiness, so the
# green marker before it is still current (no-mistakes' own ci-log parser
# ignores the line the same way, v1.32.2 through v1.79.0). Reading it as
# not-ready held a green PR at working for as long as main kept advancing.
nm_ci_checks_state() {
  local run_id ci_log marker finished_run rc=0
  run_id=$(strip_quotes "$(nm_field id)")
  [ -n "$run_id" ] || { printf 'unknown'; return; }
  # A finished run's ci log cannot change, so only that read is kept for good.
  fm_nm_run_is_active "$RUN_OUT" && finished_run='' || finished_run=$run_id
  ci_log=$(fm_nmc_read "ci-$run_id" logs "$finished_run" axi logs --step ci --run "$run_id" --full) || rc=$?
  # This runs in its caller's command substitution, so the caller notes the cut.
  [ "$rc" != 124 ] || { printf 'unknown'; return 124; }
  [ -n "$ci_log" ] || { printf 'unknown'; return; }
  marker=$(printf '%s\n' "$ci_log" \
    | grep -E 'CI checks passed|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running' \
    | tail -1)
  case "$marker" in
    *"checks passed"*|*"no CI checks reported - still monitoring"*) printf 'green' ;;
    *"no CI checks reported yet"*|*"checks failed"*|*"issues detected"*|*"CI checks running"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}
# Coarse fallback when the bare `axi status` answer is not this branch's own
# matching run: either it names another branch (routine once several crews
# validate the same underlying repo concurrently - a worktree with its own
# active run reliably gets that run answered, even under concurrent load), or
# it names this branch's run but the strict head rule rejected it - a run that
# is parked, terminal, or executing with the daemon answered down, since an
# executing run whose daemon still answers binds before this fallback is
# reached. The ledger resolves every answer STRICTLY: it never accepts a row on
# branch name alone, so a head-tied row can re-bind such a record as working. The real
# run-listing command is the top-level `no-mistakes runs` (the `axi` surface
# has no runs-listing subcommand; tests/fm-crew-state.test.sh owns the
# 2026-07-02 dead-code incident history this fallback replaced).
# fm_nm_runs_status_for_worktree in bin/fm-nm-run-lib.sh is the ONE owner of
# the ledger format, the newest-row-decides rule, and the anchored
# pipeline-continuation recognition
# (model-routing-benchmark-hardening: an active fix round whose head object the
# task copy never fetched used to be rejected here, letting the older failed row
# answer as current), so both attribution routes share one rule.
# The same reader checks for conflicting run records when the AXI overview
# cannot identify this branch's run.
nm_runs_list_to() {  # <out-var>
  local _nm_out _nm_rc=0
  _nm_out=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" runs --limit "$FM_CREW_STATE_RUNS_LIMIT") || _nm_rc=$?
  printf -v "$1" '%s' "$_nm_out"
  nm_note_cut "$_nm_rc"
}

# The overview and the verdict fm_nm_select_run draws from it, read together so
# a finished run's verdict is served from the cache. Sets run_overview_present
# (the overview printed something), overview_ok (the call succeeded) and
# run_choice, exactly the values the two separate calls produced. Only a
# finished run's verdict is stored, so a cached one always has both flags set.
nm_read_choice() {
  if fm_nmc_lookup choice; then
    run_choice=$FM_NMC_BODY
    overview_ok=1
    run_overview_present=1
    return 0
  fi
  overview_ok=1
  run_overview=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi) || { nm_note_cut $?; overview_ok=0; }
  run_overview_present=1
  run_choice=''
  if [ -n "$run_overview" ]; then
    run_choice=$(fm_nm_select_run "$CREW_BRANCH" "$run_overview" "$WT" "$NM_TIMEOUT") || nm_note_cut $?
  else
    run_overview_present=0
  fi
  if fm_nmc_classify_choice "$run_choice" "$overview_ok" "$run_overview_present"; then
    fm_nmc_put choice "$FM_NMC_FIN" "$run_choice"
  fi
}
# The ledger is fetched at most once per read into RUNS_LIST: the coarse
# attribution fallback and the terminal-failed supersession cross-check below
# both need it, and neither is worth a second bounded CLI call. Assigns rather
# than prints, so the cache survives (a command substitution would fetch into a
# subshell every time).
RUNS_LIST=""
RUNS_LIST_FETCHED=0
runs_list_once() {
  [ "$RUNS_LIST_FETCHED" = 1 ] && return 0
  nm_runs_list_to RUNS_LIST
  RUNS_LIST_FETCHED=1
}

# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

# 0 if the active axi-status run's head field matches this worktree's code
# identity. Branch match is a precondition (caller). Rule owned by
# fm_nm_head_matches_worktree in bin/fm-nm-run-lib.sh.
nm_run_head_matches_worktree() {
  local run_head
  run_head=$(strip_quotes "$(nm_field head)")
  fm_nm_head_matches_worktree "$WT" "$run_head"
}

HAVE_RUN=0
# RUN_SOURCE distinguishes the two ways HAVE_RUN=1 can happen: "full" means
# $RUN_OUT is real `axi status` TOON with step/gate detail (including a
# same-branch run the strict head rule rejected but the ledger proved is this
# worktree's pipeline-owned continuation); "coarse" means only a bare status
# word came back from the runs-list fallback, so the run-step block below skips
# the TOON field parsing entirely for this crew.
RUN_SOURCE=full
NM_DAEMON_ANSWER=""
RUN_DEAD_DAEMON=""
COARSE_STATUS=""
SELECTED_RUN_ID=""
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
if [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  fm_nmc_init "$STATE" "$ID" "$WT" "$CREW_BRANCH" "$NM_TIMEOUT"
  fm_nmc_read_to RUN_OUT status status '' axi status || nm_note_cut $?
  if [ "$(strip_quotes "$(printf '%s\n' "$RUN_OUT" | sed -n 's/^error: //p')")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    RUN_OUT=""
  fi
  if [ -n "$RUN_OUT" ]; then
    # The overview includes run ids and creation order, which the plain runs
    # listing omits. Keep the primary empty-call bound above: a nonresponding
    # CLI is not retried. Older CLI surfaces without the table retain the
    # coarse fallback below, but cannot turn a replacement into a vague live
    # verdict when its identity and gate cannot be read.
    bare_run_id=''
    if [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ]; then
      bare_run_id=$(strip_quotes "$(nm_field id)")
    fi
    nm_read_choice
    [ "$run_overview_present" = 1 ] || emit unknown run-step "run inventory unavailable; run id: $(strip_quotes "$(nm_field id)")"
    [ "$overview_ok" = 1 ] || emit unknown run-step "run inventory unreadable; run ids: $(strip_quotes "$(nm_field id)"), ${run_choice##*|}"
    case "$run_choice" in
      unknown\|*)
        emit unknown run-step "${run_choice#*|}${bare_run_id:+; last reported run id: $bare_run_id}"
        ;;
      selected\|*)
        IFS='|' read -r _ selected_id selected_status candidate_ids <<< "$run_choice"
        fm_nmc_read_to RUN_OUT "run-$selected_id" status-run "$selected_id" axi status --run "$selected_id" \
          || { nm_note_cut $?; emit unknown run-step "selected run unreadable; run ids: $candidate_ids"; }
        if [ "$(strip_quotes "$(nm_field id)")" != "$selected_id" ] \
          || [ "$(strip_quotes "$(nm_field branch)")" != "$CREW_BRANCH" ]; then
          emit unknown run-step "selected run unavailable or mismatched; run ids: $candidate_ids"
        fi
        case "$(strip_quotes "$(nm_field status)")" in
          pending|running|fixing|ci|awaiting_approval|fix_review|completed|failed|cancelled) ;;
          ci_monitor_interrupted)
            # Recognized only as the finished shape; any other interrupted run
            # keeps the reading it had before the status was mapped.
            nm_interrupted_run_is_finished \
              || emit unknown run-step "unrecognized run status; run ids: $candidate_ids${bare_run_id:+; last reported run id: $bare_run_id}"
            ;;
          *) emit unknown run-step "selected run status unverified; run ids: $candidate_ids" ;;
        esac
        if fm_nm_run_is_active "$RUN_OUT"; then current_class=live; else current_class=terminal; fi
        if [ "$(fm_nm_run_status_class "$selected_status")" != "$current_class" ]; then
          emit unknown run-step "selected run status disagrees with inventory; run ids: $candidate_ids"
        fi
        if nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; then
          HAVE_RUN=1
        elif [ -z "$(fm_nm_resolve_commit "$WT" "$(strip_quotes "$(nm_field head)")")" ]; then
          if fm_nm_run_is_active "$RUN_OUT" && nm_runs_list_to RUNS_LIST \
            && [ "$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST" "$(strip_quotes "$(nm_field head)")")" = running ]; then
            # The anchor PROVED code identity; only liveness can still fail, so
            # a dead daemon is reported as such rather than as an identity
            # failure, and a parked run keeps its gate and findings.
            HAVE_RUN=1
            if ! fm_nm_run_is_parked "$RUN_OUT" && nm_daemon_answered_down; then
              RUN_DEAD_DAEMON="no-mistakes daemon unreachable; last run record $(strip_quotes "$(nm_field status)") - unverified"
            fi
          else
            emit unknown run-step "selected run code identity unverified; run ids: $candidate_ids"
          fi
        fi
        SELECTED_RUN_ID=$selected_id
        ;;
    esac
    if [ "$HAVE_RUN" = 0 ] && [ -z "$SELECTED_RUN_ID" ]; then
      run_branch=$(strip_quotes "$(nm_field branch)")
      # Head equality, the pipeline-owned parked-run exemption, or executing
      # regardless of head: a live run on this branch is current even after a
      # rebase, and while the pipeline owns this branch a parked run binds
      # without the lane head being a git object here (fm_nm_run_is_executing
      # and fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh). The
      # head-free route additionally needs the daemon not provably down, so a
      # record left saying `running` by a dead daemon stops answering once the
      # worktree moves off the run head.
      if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
        && { nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT" \
          || { fm_nm_run_is_executing "$RUN_OUT" && ! nm_daemon_answered_down; }; }; then
        HAVE_RUN=1
        # Without run ids, contradictory liveness cannot prove precedence.
        # A live replacement also needs an id-addressed status read: a bare
        # "running" row cannot tell working from waiting at a gate.
        runs_list_once
        ledger_status=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
        if fm_nm_run_is_active "$RUN_OUT"; then
          if [ "$(fm_nm_run_status_class "$ledger_status")" = terminal ]; then
            emit unknown run-step "run records disagree; run ids: $(strip_quotes "$(nm_field id)"), competing identity unavailable"
          fi
        else
          if [ "$(fm_nm_run_status_class "$ledger_status")" = live ]; then
            emit unknown run-step "replacement run identity unavailable; run ids: $(strip_quotes "$(nm_field id)"), replacement unavailable"
          elif [ -n "$ledger_status" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field status)")" ] \
            && [ "$ledger_status" != "$(strip_quotes "$(nm_field outcome)")" ]; then
            COARSE_STATUS=$ledger_status
            RUN_SOURCE=coarse
          fi
        fi
      else
        # The active-or-most-recent run is for another branch, or it names this
        # branch with a head this copy cannot verify (a pipeline-advanced fix
        # round, or a rewritten tip). Deliberately nested inside
        # `[ -n "$RUN_OUT" ]`: an empty/timed-out primary call means the CLI
        # itself did not respond, so retrying it immediately with a second
        # bounded call would just double the wait for no better answer.
        runs_list_once
        COARSE_STATUS=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
        if [ -n "$COARSE_STATUS" ]; then
          HAVE_RUN=1
          # A branch-matching answer the strict rule rejected is this branch's
          # own current run once the ledger proves the pipeline-owned
          # continuation, so its axi TOON is the authoritative run detail
          # (RUN_SOURCE stays full); only a foreign-branch answer leaves
          # coarse status-word detail.
          [ "$run_branch" = "$CREW_BRANCH" ] || RUN_SOURCE=coarse
        fi
      fi
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  RUN_READY_PR=''
  RUN_PR=""
  RUN_ID=""
  RUN_HEAD=""
  ATTRIBUTED_LEDGER_STATUS=""
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  if [ -n "$RUN_DEAD_DAEMON" ]; then
    # ONE dead-instrument verdict for every route that reaches one. It is set,
    # not emitted, so the status-log reconciliation below still runs: an
    # unverified record must not silence the crew's own open decision.
    RUN_STATE=unknown
    RUN_DETAIL=$RUN_DEAD_DAEMON
  elif [ "$RUN_SOURCE" = coarse ]; then
    # No step/gate detail is available from the plain runs list - only ever
    # working, done, failed, or unknown. Gate detail requires the identity-aware
    # read above. The status event span remains independently available to the
    # supervisor through fm-classify-lib.sh's status_span_first_actionable.
    case "$COARSE_STATUS" in
      running) RUN_STATE=working; RUN_DETAIL="validating (background run)" ;;
      completed)
        if [ "$RUN_MODE" = no-mistakes ]; then
          # The coarse ledger has no verification-plan snapshot. A passing
          # no-mistakes run cannot be accounted for from an inventory word
          # alone, so it stays explicitly unverified rather than done.
          RUN_STATE=unknown
          RUN_DETAIL="run completed without readable verification-plan evidence; review coverage unverified"
        else
          RUN_STATE="done";  RUN_DETAIL="run completed"
        fi ;;
      failed)
        # The ledger row is terminal but the coarse path has no steps table
        # and no ci log, so the orphaned-monitor shape cannot be recognized
        # here. With the daemon provably down, the row is unverified evidence
        # from a dead instrument and must not read as work failure.
        if nm_daemon_probe_down; then
          RUN_STATE=unknown
          RUN_DETAIL="no-mistakes daemon unreachable; last ledger record failed - unverified"
        else
          RUN_STATE=failed; RUN_DETAIL="run failed"
        fi ;;
      cancelled) RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict" ;;
      *)         RUN_STATE=unknown; RUN_DETAIL="runs list status: $COARSE_STATUS" ;;
    esac
  else
    status=$(strip_quotes "$(nm_field status)")
    RUN_STATUS=$status
    RUN_ID=$(strip_quotes "$(nm_field id)")
    RUN_HEAD=$(strip_quotes "$(nm_field head)")
    # The pull request THIS run opened, if it reached its pr step at all. A run
    # that never opened one reports no pr field, and that absence is meaningful:
    # it is what keeps a terminal outcome from being lent an older task's PR.
    RUN_PR=$(strip_quotes "$(nm_field pr)")
    outcome=$(strip_quotes "$(nm_field outcome)")
    case "$status" in
      ci|running|fixing|awaiting_approval|fix_review) ATTRIBUTED_LEDGER_STATUS=running ;;
      *) ATTRIBUTED_LEDGER_STATUS=$status ;;
    esac
    awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E "$FM_NM_AWAITING_AGENT_RE" | head -1 || true)
    gate_status=$(nm_gate_status)
    has_gate=0
    nm_has_gate && has_gate=1
    ci_green=0

    if [ -n "$outcome" ]; then
      case "$outcome" in
        passed|passed-with-override) RUN_STATE="done"; RUN_DETAIL=$(passed_pr_detail) ;;
        passed-with-skips) RUN_STATE="done"; RUN_DETAIL="$(passed_pr_detail) (publication/CI verification skipped)" ;;
        checks-passed) RUN_STATE="done"; ci_green=1 ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        ci-monitor-interrupted)
          if nm_reclassify_interrupted_run_as_finished; then :; else
            RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome"
          fi ;;
        *)             RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome" ;;
      esac
    elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
      if [ "$has_gate" = 1 ]; then
        gate=$(nm_gate_line_name)
      else
        gate=$(nm_gate_name)
      fi
      [ -n "$gate" ] || gate=$status
      [ -n "$gate" ] || gate=gate
      RUN_STATE=parked
      RUN_DETAIL="parked at $gate"
      fcount=$(nm_gate_findings_count)
      [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
      # Its own ${SEP} component, not free text inside the detail: consumers
      # compare a whole component for equality, so nothing a gate name or a
      # later note happens to contain can mint it.
      if nm_gate_awaits_human_decision; then
        RUN_DETAIL="$RUN_DETAIL${SEP}$FM_GATE_HUMAN_DECISION"
      fi
    else
      case "$status" in
        ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
        running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
        completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
        failed)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=failed; RUN_DETAIL="run failed"
          fi ;;
        cancelled)
          if nm_reclassify_failed_run_as_held_green; then :; else
            RUN_STATE=unknown; RUN_DETAIL="run cancelled: no verdict"
          fi ;;
        ci_monitor_interrupted)
          if nm_reclassify_interrupted_run_as_finished; then :; else
            RUN_STATE=unknown; RUN_DETAIL="status: $status"
          fi ;;
        "")           RUN_STATE=working; RUN_DETAIL="run active" ;;
        *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
      esac
      if [ "$RUN_STATE" = working ]; then
        CI_STEP_STATUS=$(nm_effective_ci_step_status)
        case "$CI_STEP_STATUS" in
          running)
            CI_LOG_STATE=$(nm_ci_checks_state) || nm_note_cut $?
            if [ "$CI_LOG_STATE" = green ]; then
              RUN_STATE="done"
              ci_green=1
            fi
            ;;
          fixing)
            CI_LOG_STATE=not-ready
            ;;
        esac
      fi
    fi
    if [ "$ci_green" -eq 1 ]; then
      RUN_READY_PR=$(strip_quotes "$(nm_field pr)")
      RUN_DETAIL="checks green: PR awaiting landing"
      [ -n "$outcome" ] || RUN_DETAIL="$RUN_DETAIL (still monitoring for merge/close)"
      [ -z "$RUN_READY_PR" ] || RUN_DETAIL="$RUN_DETAIL: $RUN_READY_PR"
    fi
    # A passing no-mistakes run is completion evidence, not a bare claim: the
    # run must expose the immutable verification-plan snapshot that axi status
    # renders for it, the snapshot bytes must still hash to the recorded sha256,
    # and the run head must be the recorded pr_head or attribute to this copy's
    # HEAD (fm_nm_evidence_problem). This proves the plan and revision were the
    # ones accounted for; it never claims the reviewer graded the items
    # correctly.
    if [ "$RUN_STATE" = "done" ] && [ "$RUN_MODE" = no-mistakes ]; then
      evidence_plan=$(fm_dod_nm_expected_plan "$STATE" "$ID")
      evidence_head=''
      meta_value_to evidence_head pr_head
      if reason=$(fm_nm_evidence_problem "$WT" "$RUN_OUT" "$evidence_plan" "$evidence_head"); then
        RUN_STATE=unknown
        RUN_DETAIL="run evidence unverified: $reason"
      fi
    fi
  fi

  if [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    if [ "$RUN_SOURCE" = coarse ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state) || nm_note_cut $?
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    if [ "$CI_LOG_STATE" != not-ready ]; then
      emit_ship_status_done "run still monitoring PR"
    fi
  fi

  TERMINAL_PR=""
  # With the read cache on, its database check (fm_nmc_fin_valid in
  # bin/fm-nm-read-cache-lib.sh) can prove this run is still the newest run for
  # the branch and still terminal. That is the whole answer the newest ledger
  # row would give, so the listing is not read: a finished run stays a cached
  # read. Any doubt, a disabled cache, or an unreadable database reads the
  # ledger below.
  TERMINAL_RUN_IS_NEWEST=0
  case "$RUN_STATE:$ATTRIBUTED_LEDGER_STATUS" in
    done:completed|done:failed|done:cancelled|failed:completed|failed:failed|failed:cancelled)
      if [ "$RUN_SOURCE" = full ] && [ -n "$RUN_ID" ] && [ "$FM_NMC_ENABLED" = 1 ] \
        && [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ] \
        && fm_nmc_fin_valid "$RUN_ID"; then
        TERMINAL_RUN_IS_NEWEST=1
      fi
      ;;
  esac
  case "$RUN_STATE" in
    done|failed)
      if [ "$TERMINAL_RUN_IS_NEWEST" = 1 ]; then
        NEWEST_STATUS=$ATTRIBUTED_LEDGER_STATUS
        NEWEST_SHA=$RUN_HEAD
        NEWEST_PR=$RUN_PR
        NEWEST_ROW_AGREES=1
        LEDGER_STATUS=$ATTRIBUTED_LEDGER_STATUS
        TERMINAL_PR=$RUN_PR
      else
        runs_list_once
        NEWEST_ROW=$(fm_nm_runs_newest_for_branch "$CREW_BRANCH" "$RUNS_LIST")
        NEWEST_STATUS=${NEWEST_ROW%%|*}
        NEWEST_REST=${NEWEST_ROW#*|}
        NEWEST_SHA=${NEWEST_REST%%|*}
        NEWEST_PR=${NEWEST_REST#*|}
        NEWEST_ROW_AGREES=0
        LEDGER_STATUS=$(fm_nm_runs_status_for_worktree "$WT" "$CREW_BRANCH" "$RUNS_LIST")
        if [ "$RUN_SOURCE" = full ] && [ -n "$RUN_ID" ] \
          && [ "$(strip_quotes "$(nm_field branch)")" = "$CREW_BRANCH" ] \
          && [ "$NEWEST_STATUS" = "$ATTRIBUTED_LEDGER_STATUS" ] \
          && [ "$NEWEST_PR" = "$RUN_PR" ]; then
          if [ -n "$NEWEST_SHA" ] && [ -n "$RUN_HEAD" ]; then
            case "$RUN_HEAD" in
              "$NEWEST_SHA"*) NEWEST_ROW_AGREES=1 ;;
              *) case "$NEWEST_SHA" in "$RUN_HEAD"*) NEWEST_ROW_AGREES=1 ;; esac ;;
            esac
          fi
        fi
        if [ "$RUN_SOURCE" = coarse ]; then
          case "$LEDGER_STATUS" in
            completed|failed|cancelled) TERMINAL_PR=$NEWEST_PR ;;
          esac
        elif [ "$NEWEST_ROW_AGREES" = 1 ] || [ -z "$NEWEST_STATUS" ]; then
          TERMINAL_PR=$RUN_PR
        fi
      fi
      ;;
  esac

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  #
  # A refused or missing daemon socket is positive daemon-down evidence and
  # outranks any attributed run record, including a terminal one left behind
  # after the daemon stopped, but only while that blocker is itself the log's
  # LATEST recognized event: a later event of any kind means the crew has moved
  # on, and the attributed run is the better witness again. The evidence is
  # therefore read off that latest event, not off the reconciled declaration -
  # the two are the same line while the blocker is current, and when they differ
  # the open blocker is by definition no longer the log's tip. Other blocked
  # claims caused by a timed-out drive call are contradicted only when the run
  # reports recent activity; the answer is then to steer the crew to reattach
  # without touching the shared daemon.
  case "$LOG_VERB" in
    needs-decision|blocked)
      LOG_LATEST=$(last_status_line "$LOG")
      if [ "$LOG_VERB" = blocked ] \
        && [ "$(status_line_verb "$LOG_LATEST")" = blocked ] \
        && log_reports_daemon_socket_down "$LOG_LATEST"; then
        emit blocked status-log "$(status_line_note "$LOG_LATEST")${SEP}daemon socket down despite attributed run record"
      fi
      # An UNVERIFIED record cannot close an open decision. The crew observed
      # its gate or its blocker first hand; a record the dead instrument left
      # behind is the weaker witness, so the log answers and the unverified
      # record is reported as the reason rather than replacing it.
      LOG_TIP_STATE=$(map_log_state "$LOG_LINE")
      if [ -n "$RUN_DEAD_DAEMON" ]; then
        emit "$LOG_TIP_STATE" status-log "$(status_line_note "$LOG_LINE")${SEP}${RUN_DEAD_DAEMON}${SELECTED_RUN_ID:+${SEP}run: $SELECTED_RUN_ID}"
      fi
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          if [ "$LOG_VERB" = blocked ] \
            && log_claims_pipeline_unreachable "$LOG_LINE" \
            && { [ "$RUN_STATUS" = running ] || [ "$RUN_STATUS" = fixing ]; } \
            && nm_run_activity_is_recent; then
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded: run alive, not a daemon failure (steer reattach)"
          else
            RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
          fi
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  READING_DETAIL=$RUN_DETAIL
  RUN_ID_FIELD=""
  [ -z "$SELECTED_RUN_ID" ] || RUN_ID_FIELD="${SEP}run: $SELECTED_RUN_ID"
  RUN_DETAIL="$RUN_DETAIL$RUN_ID_FIELD"

  # Apply the terminal-reading precedence contract owned by header rule 2b.
  if { [ "$RUN_STATE" = "failed" ] || [ "$RUN_STATE" = "done" ]; } \
    && [ "$RUN_SOURCE" != coarse ]; then
    if [ "$RUN_STATE" = "failed" ]; then
      case "$LEDGER_STATUS" in
        completed)
          SUPERSEDED_DETAIL="run superseded by a newer completed run on this branch (earlier $READING_DETAIL)"
          [ -z "$SELECTED_RUN_ID" ] \
            || SUPERSEDED_DETAIL="$SUPERSEDED_DETAIL${SEP}earlier run: $SELECTED_RUN_ID"
          TERMINAL_PR=$NEWEST_PR
          emit_run "done" "$SUPERSEDED_DETAIL" "$TERMINAL_PR"
          ;;
        failed)
          if [ "$NEWEST_ROW_AGREES" != 1 ]; then
            LEDGER_DETAIL="run $LEDGER_STATUS from the ledger's row for this worktree; the $READING_DETAIL reading could not be bound to it"
            TERMINAL_PR=$NEWEST_PR
            emit_run failed "$LEDGER_DETAIL" "$TERMINAL_PR"
          fi
          ;;
      esac
    fi
    case "$NEWEST_STATUS" in
      '') ;;
      *)
        [ "$NEWEST_ROW_AGREES" = 1 ] || emit unknown run-step \
          "the newest $NEWEST_STATUS ledger row on this branch cannot be bound to the $READING_DETAIL; current state not provable here$RUN_ID_FIELD"
        ;;
    esac
  fi

  emit_run "$RUN_STATE" "$RUN_DETAIL" "$TERMINAL_PR" "$RUN_READY_PR"
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# both classifier-backed backends (tmux and herdr) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
if ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. Both backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found; tmux's successful window inventory
  #             omitted the exact recorded window, or tmux gave one of its
  #             definitive no-session/no-server/no-socket responses (which
  #             fm_backend_tmux_agent_state owns as death, since fm-bootstrap
  #             and fm-session-start depend on it to license a respawn after a
  #             genuine server death - a socket-connection failure is NOT
  #             covered by the unknown-never-death rule above).
  #   dead    - the endpoint exists but confidently has no agent (herdr proved
  #             a shell-only pane whether its registration is absent or lingers
  #             - issue #4115;
  #             tmux's readable foreground process group is nothing but
  #             shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # Backends with no classifier (orca, zellij, and cmux all report unverified)
  # keep their historical capture-failure-means-gone reading.
  case "$TASK_BACKEND" in
    tmux|herdr) AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET") ;;
    *) AGENT_STATE=none ;;
  esac
  case "$TASK_BACKEND:$AGENT_STATE" in
    tmux:alive|herdr:alive)
      ;;
    tmux:missing|herdr:missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    tmux:dead|herdr:dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    tmux:*|herdr:*)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
    *)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
  esac
fi

# Secondmates idle on their own watcher (idle pane = healthy), so the busy
# state is not meaningful for them; read their state from the status log only.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ]; then
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
    idle) ;;
    *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
  esac
fi

# Fall back to the resolved status declaration, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  if [ "$LOG_VERB" = "done" ]; then
    emit_ship_status_done
  fi
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
