#!/usr/bin/env bash
# Firstmate watcher.
# Classifies supervision wakes in bash. In normal mode it absorbs benign wakes
# and keeps blocking; it queues and exits only for actionable wakes.
# The no-verb signal and stale path is absorb-only-on-positive-evidence: a wake
# is absorbed only when the crew shows it is still working through an actively
# running no-mistakes step or a backend busy signal. A home that opts in with
# config/turnend-churn-absorb lets a bare turn-end also use bounded pane churn
# since the previous poll. Every other no-verb wake surfaces, so a crew
# that finishes (or stops and waits) is never silently swallowed. A declared wait,
# either a paused: external wait or a verified captain-held transfer, is the
# separate idle absorb case and re-surfaces only on its long bounded cadence,
# although its initial no-verb status signal still surfaces in normal mode.
# See docs/architecture.md "Event-driven supervision" for declared-wait cadence,
# deadline phases, and posture-sensitive captain-held suppression.
# While state/.afk exists, the daemon owns triage and this watcher queues and exits
# on every wake. Printed reason lines:
#   signal: <file>...      status/turn-end signals, surfaced when a listed status
#                          span has a captain-relevant event OR a no-verb signal lacks
#                          positive execution evidence, unless afk is active
#   stale: <window>        a provably-working stale is ALWAYS absorbed (with a wedge
#                          timer) regardless of what the status log says - an active
#                          run-step or busy pane outranks even a captain-relevant log
#                          line, since the crew's own log gets no new entry once
#                          firstmate hands it to a no-mistakes validation. A declared
#                          external-wait pause or verified captain-held transfer is
#                          absorbed instead with its own long re-surface cadence,
#                          never as a wedge, and that recheck reason names which
#                          human the wait is on. Only when neither absorb class
#                          applies does the log's latest recognized status event decide:
#                          terminal (captain-relevant) or non-terminal (no verb),
#                          both surfaced at once. A provably-working stale past the
#                          wedge threshold also surfaces, with an "escalation N"
#                          count in the reason; at FM_WEDGE_DEMAND_INSPECT_COUNT
#                          consecutive escalations on the SAME pane, the reason
#                          also carries a "demand-deep-inspection" marker so the
#                          wake payload itself, not just repetition, forces a
#                          closer look instead of another routine supervision
#                          resume. Unless afk is active. A pane about to escalate
#                          that can account for its quiet - a `paused:` external
#                          wait or a verified `captain-held` transfer its worker
#                          declared, or, where config/wedge-defer-parked-gate
#                          arms it, a validation gate of its own awaiting a
#                          supervisor decision nobody has answered yet - is
#                          deferred to that same long recheck cadence instead
#                          (wedge_wait_evidence), and a pane whose own task
#                          worktree was written during the quiet window is
#                          deferred rather than escalated (wedge_defer_writing),
#                          because files appearing there are liveness the pane and
#                          the run step cannot show; that deferral still
#                          re-surfaces once per PAUSE_RESURFACE_SECS, and a pane
#                          that writes nothing keeps the unchanged schedule.
#                          A pane whose recorded endpoint holds no agent at all is
#                          not a wedge and is reported ONCE instead of escalating
#                          on that cadence forever (wedge_dead_record); only the
#                          two recovery-grade verdicts license it, and every other
#                          verdict escalates unchanged.
#                          A genuinely busy pane
#                          (window_is_busy true) is exempt from the above, but
#                          only up to BUSY_TURN_MAX_SECS with no completed turn
#                          (state/<id>.turn-ended, or the spawn record before any
#                          turn completes). Past that bound, a declared external
#                          wait or verified captain-held transfer uses the long
#                          pause recheck cadence; under daemon-backed afk an
#                          external wait is instead handed to the daemon as this
#                          plain reason once per declaration, while captain-held
#                          work stays silent until return
#                          (busy_turn_bound_check owns that split);
#                          every other pane goes through the same wedge timer,
#                          the dead-record probe above included, and surfaces
#                          with the identical "stale: ..." reason, escalation
#                          count, and demand-deep-inspection marker for a live
#                          agent, for human inspection only - never an automatic
#                          interrupt, signal, or restart of the worker or its
#                          tool process.
#   stale: <window> (unread firstmate instruction: ...)
#   stale: <window> (steering-inbox ladder bookkeeping unwritable: ...)
#   stale: <window> (steering-inbox busy bookkeeping unwritable: ...)
#                          steering-inbox recovery; bin/fm-task-inbox-lib.sh owns
#                          delivery-attempt, busy-deferral, and unavailable-endpoint policy
#   check: long-held lock: lock=<path> owner=<pid> state=<stat> parent=<pid>
#                          parent_command=<command> age=<seconds>s waiters=<n>
#                          [trigger=dead-owner]
#                          a fleet-ledger, watcher-down or wake-queue hold
#                          exceeded 300s; or, with
#                          trigger=dead-owner, any other lock's owner is a
#                          zombie (state Z) or gone (state=dead) while a live
#                          waiter stays blocked on it across two consecutive
#                          checks, at any age
#                          (fm_lock_monitor_check);
#                          once per ownership episode, observation only
#                          (bin/fm-wake-lib.sh owns the diagnostic receipts)
#   check: <script>: <out> authenticated check output, always actionable
#   check: process-event result captured: <keys>
#                          a durably captured process-to-event result is queued
#                          and has not been surfaced yet; reported once per
#                          captured generation, never again while that record
#                          stays queued and never once it is acknowledged
#   check: process-event source stranded: <keys>
#                          a registered process-to-event source has a claim
#                          reconcile will not displace and nothing collecting
#                          for it (bin/fm-procevent.sh reconcile queues it
#                          once per stranded claim generation); the queued
#                          payload names what clears it
#   check: process-event source failed to start: <keys>
#                          a registered process-to-event source's launch was
#                          not confirmed; docs/configuration.md "Report launch
#                          failures" owns confirmation and failure episodes.
#                          The queued payload names what to check. These three
#                          kinds are joined with `;` when more than one surfaces
#                          in a cycle
#   check: github-accounting owner failed to start: exit=<n>; ...
#                          a primary home's start of the standing GitHub accounting
#                          owner exited nonzero other than 75 (github_accounting_tick);
#                          reported once per failure episode and retried on a long
#                          cadence.
#                          docs/configuration.md "Standing GitHub caller accounting"
#                          owns the contract
#   check: rejected unauthenticated state checks: <paths>
#                          unsafe state checks were refused without execution
#   check: rejected unauthenticated PR poll retirement receipts: <paths>
#                          invalid pending retirements were preserved without
#                          running a check or removing poll artifacts
#   check: status-log-over-cap: file=<name> size=<bytes> (cap <bytes>) growth=<bytes/s> writer=<pid cmd|none>; <action>
#                          a status log or per-task sidecar passed the size cap
#                          (docs/configuration.md "Status log size bounds"); one
#                          wake per growth step of one cap, raised within one poll
#                          of the growth being seen, naming the writer lsof found.
#                          Each writer holding it open for writing is stopped
#                          with SIGSTOP; nothing is deleted or rewritten.
#                          bin/fm-status-cap-guard.sh owns the investigation
#   heartbeat              fleet-scan backstop found an unsurfaced captain-relevant
#                          status, unless afk is active
#   check: inactive-outcome bounded poll-loop reconciliation found a suspicious
#                          inactive terminal outcome that still lacks its durable
#                          upstream receipt
#   check: secondmate wake-loop stalled: mate=<id> row=<seq> idle=<seconds>s
#                          an actionable row in an endpoint-recorded local
#                          secondmate home's durable wake queue did not advance
#                          between observations for FM_SECONDMATE_WAKE_STALL_SECS
#                          while the mate was not in an active turn (a busy mate
#                          is exempt only until the queue has been frozen for
#                          BUSY_TURN_MAX_SECS); declared external-wait pause
#                          rows do not feed this escalation; docs/architecture.md
#                          "Event-driven supervision" owns idle-ring eligibility
#                          and the one-alarm no-progress episode contract;
#                          the foreign queue itself stays read-only
#   check: secondmate <id> auto-relaunched after <cause> (<where>)
#                          the liveness tick probed a registered secondmate's
#                          recorded endpoint, got the recovery-grade `dead` or
#                          `missing` verdict, and relaunched it through the
#                          same guarded fm-spawn.sh --secondmate path the
#                          session-start sweep uses; one wake per relaunch, and
#                          state/.secondmate-relaunch-<id> keeps the durable
#                          per-mate count (bin/fm-secondmate-liveness-lib.sh)
#   check: secondmate <id> auto-relaunch failed after <cause>: <detail>
#                          the same verdict authorized recovery but the
#                          relaunch itself failed; the attempt is ledgered and
#                          counts toward the bound below
#   check: secondmate <id> auto-relaunch paused after <n> attempts in <s>s; ...
#                          a mate that kept dying exceeded its bounded relaunch
#                          budget and is parked until a probe reads it live
#                          again (FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS and
#                          FM_SECONDMATE_LIVENESS_WINDOW_SECS)
#   check: <id> auto-relaunched after session-end
#                          an in-flight ship or scout recorded event=session-end
#                          and its endpoint was recovery-grade dead;
#                          relaunched through bin/fm-control.sh relaunch, which
#                          keeps the recorded worktree
#                          (bin/fm-session-end-relaunch-lib.sh)
#   check: <id> auto-relaunch failed after session-end: <detail>
#                          the same evidence authorized recovery but the
#                          relaunch failed; the attempt is ledgered and counts
#                          toward the caps below
#   check: <id> auto-relaunch paused after <n> attempt(s) in <s>s; ...
#                          the task exceeded one automatic relaunch per 30
#                          minutes or 3 per day; one wake
#                          per session-end generation, then silence until that
#                          generation changes or the window allows another try
# For normal supervision, resume the session-start primary-harness protocol
# after each printed reason. Direct duplicate invocations of this script still
# no-op through the watcher singleton lock. A live holder whose beacon is stale
# past the grace (FM_WATCHER_STALE_GRACE, default max(300, FM_POLL+60)) is not
# evicted for its age: one that still proves the lock's recorded identity is a
# slow cycle and keeps running ("watcher: already running pid <N>"), unless
# fm_progress_check (bin/fm-timeout-lib.sh) proves its process tree and beacon
# made no progress for the hard bound FM_WATCHER_STALL_BOUND (default 3x that
# grace). Only that proven stall is evicted with TERM, after its identity is
# re-verified, and this arm starts in its place, printing "watcher: replaced
# stalled pid <N> (...)". A holder that is not identity-matched is refused with
# "lock held by live pid ... but heartbeat is stale", and so is a proven-stalled
# holder that survives TERM: both keep the refusal and the nonzero exit.
# Once per poll the watcher also checks that its home (when it existed at
# start), its state directory, and its own bin directory still exist; when one
# is gone it logs "watcher: exiting - <what> no longer exists: <path>" to stderr
# and exits 1, so a watcher whose temporary home or disposable checkout was
# deleted stops itself instead of running on as an orphan. That check is scoped
# to this process alone and never signals another watcher.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
mkdir -p "$STATE"
# A home that never existed (a state-only test fixture) is not a home that
# disappeared, so the per-poll home-gone exit below applies only when it did.
WATCH_HOME_EXISTED=0
[ ! -d "$FM_HOME" ] || WATCH_HOME_EXISTED=1

# The native event fast-path and only its true dependencies have one narrow
# production owner. The Herdr event-wait smoke test consumes this same owner
# without sourcing the entire watcher graph.
# The shared transition owner is a canonical lint root itself. Stop duplicate
# source-graph expansion here: following its backend graph from this large
# runtime needlessly spends per-root CI lint memory while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-push-transition-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# Only for the arm-time check on FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS below;
# the per-cycle reconcile itself runs as a separate process.
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# Single owner of durable merge-outcome publication, shared with
# bin/fm-pr-merge.sh so self and poll origins use the same role-routed outcome.
# The watcher still owns immediate delivery of its actionable poll result and
# poll retirement.
# This library is a canonical lint root in its own right, and it reaches the
# wake queue, PR identity, and secondmate parent libraries. Keep it an analysis
# boundary here for the same reason as the transition and inbox owners above and
# below: following its graph from this large runtime needlessly spends per-root
# CI lint memory while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# The durable merge-authority owner is shared with bin/fm-pr-merge.sh. The
# watcher consumes only its identity-bound record after a poll observes landing.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-x-lib.sh
. "$SCRIPT_DIR/fm-x-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
command -v fm_progress_check >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
# Parent-owned secondmate missed-report guards: durable pending-reply
# expectations created by fm-send on marked secondmate requests. The tick is
# cheap when no records exist and never scrapes secondmate conversation.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# Steering-inbox loss detection: bin/fm-task-inbox-lib.sh owns the record,
# doorbell, re-ring ladder, and unavailable-endpoint contracts; this watcher
# supplies their live endpoint and busy checks plus wake emission
# (inbox_steer_check below).
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# The away-posture record (state/.afk-contract) is the posture in both the
# attended and the afk session; bin/fm-afk-contract.sh owns its schema and its
# away-or-quiet reading, which is all this watcher reads (away_record_present
# below).
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# Persistent-secondmate endpoint liveness: the shared probe/relaunch library is
# the same one bin/fm-bootstrap.sh's session-start sweep drives, so ordinary
# supervision recovers a positively dead or missing mate through the identical
# guarded path. The watcher contributes only the cadence, the relaunch bound,
# and wake emission (secondmate_liveness_tick below).
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"
# In-flight ship/scout session-end relaunch. The library owns eligibility,
# the deliberate-exit skip, and the attempt caps. This watcher only scans
# and wakes (session_end_relaunch_tick below).
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-session-end-relaunch-lib.sh"
# shellcheck source=bin/fm-status-cap-lib.sh
. "$SCRIPT_DIR/fm-status-cap-lib.sh"

# Store-backed KV and window timer helpers (bin/fm_supervision_store.py),
# with per-poll read-only snapshot cache populated by _poll_snapshot_refresh.
_POLL_KV_VALID=0
POLL_HAS_MEMORY_HEALTH_WAKE=0
POLL_HAS_PROCEVENT_WAKE=0
POLL_HAS_RECOVERY=0

_kv_slot_to() {  # <out-var> <key>
  case "$2" in
    prelude_deferred) printf -v "$1" PRELUDE_DEFERRED ;;
    prelude_progress) printf -v "$1" PRELUDE_PROGRESS ;;
    idle_reap_next) printf -v "$1" IDLE_REAP_NEXT ;;
    typesafe_health_next) printf -v "$1" TYPESAFE_HEALTH_NEXT ;;
    memory_health_next) printf -v "$1" MEMORY_HEALTH_NEXT ;;
    lavish_auto_retire_next) printf -v "$1" LAVISH_AUTO_RETIRE_NEXT ;;
    open_loops_started) printf -v "$1" OPEN_LOOPS_STARTED ;;
    open_loops_surfaced) printf -v "$1" OPEN_LOOPS_SURFACED ;;
    open_loops_resurfaced) printf -v "$1" OPEN_LOOPS_RESURFACED ;;
    open_loops_stale_surfaced) printf -v "$1" OPEN_LOOPS_STALE_SURFACED ;;
    secondmate_liveness_tick) printf -v "$1" SECONDMATE_LIVENESS_TICK ;;
    github_accounting_start_failed) printf -v "$1" GITHUB_ACCOUNTING_START_FAILED ;;
    seen_memory_health) printf -v "$1" SEEN_MEMORY_HEALTH ;;
    watch_late_signals) printf -v "$1" WATCH_LATE_SIGNALS ;;
    check_sweep_resume) printf -v "$1" CHECK_SWEEP_RESUME ;;
    last_check) printf -v "$1" LAST_CHECK ;;
    heartbeat_streak) printf -v "$1" HEARTBEAT_STREAK ;;
    last_heartbeat) printf -v "$1" LAST_HEARTBEAT ;;
    reboot_recovery_tick) printf -v "$1" REBOOT_RECOVERY_TICK ;;
    *) return 1 ;;
  esac
}

_kv_cache_put() {  # <slot> <is_set> <val> <age> [ts]
  printf -v "_POLL_SET_${1}" '%s' "$2"
  printf -v "_POLL_VAL_${1}" '%s' "$3"
  printf -v "_POLL_AGE_${1}" '%s' "$4"
  printf -v "_POLL_TS_${1}" '%s' "${5:--1}"
}

_poll_snapshot_refresh() {
  local snap
  _POLL_KV_VALID=0
  snap=$(_fm_wake_store timers poll-snapshot --readonly --sh --state "$STATE" 2>/dev/null) || return 0
  eval "$snap"
}

kv_get() {  # <key>
  local slot='' is_set='' val=''
  if [ "$_POLL_KV_VALID" -eq 1 ] && _kv_slot_to slot "$1"; then
    eval "is_set=\${_POLL_SET_${slot}:-0}; val=\${_POLL_VAL_${slot}:-}"
    [ "$is_set" = 1 ] || return 1
    printf '%s' "$val"
    return 0
  fi
  _fm_wake_store timers kv-get --readonly --state "$STATE" "$1" 2>/dev/null
}

kv_set() {  # <key> <value>
  local slot='' now_ts=-1
  _fm_wake_store timers kv-set --state "$STATE" "$1" "$2" >/dev/null || return 1
  if [ "$_POLL_KV_VALID" -eq 1 ] && _kv_slot_to slot "$1"; then
    fm_epoch_seconds_to now_ts || now_ts=-1
    _kv_cache_put "$slot" 1 "$2" 0 "$now_ts"
  fi
}

kv_del() {  # <key>
  local slot='' is_set=''
  if [ "$_POLL_KV_VALID" -eq 1 ] && _kv_slot_to slot "$1"; then
    eval "is_set=\${_POLL_SET_${slot}:-0}"
    [ "$is_set" = 1 ] || return 0
  fi
  _fm_wake_store timers kv-del --state "$STATE" "$1" >/dev/null 2>&1 || true
  if [ "$_POLL_KV_VALID" -eq 1 ] && [ -n "$slot" ]; then
    _kv_cache_put "$slot" 0 '' 999999 -1
  fi
}

kv_age() {  # <key>
  local slot='' age='' ts='-1' now_ts=''
  if [ "$_POLL_KV_VALID" -eq 1 ] && _kv_slot_to slot "$1"; then
    eval "age=\${_POLL_AGE_${slot}:-999999}; ts=\${_POLL_TS_${slot}:--1}"
    case "$ts" in
      ''|*[!0-9]*)
        printf '%s\n' "$age"
        return 0
        ;;
      *)
        if fm_epoch_seconds_to now_ts && [ "$now_ts" -ge "$ts" ]; then
          printf '%s\n' "$(( now_ts - ts ))"
          return 0
        fi
        printf '%s\n' 999999
        return 0
        ;;
    esac
  fi
  _fm_wake_store timers kv-age --readonly --state "$STATE" "$1" 2>/dev/null || echo 999999
}

kv_touch() {  # <key> [<value>]
  local slot='' ts='' val='' base_ts=''
  if [ "$#" -ge 2 ]; then
    ts=$(_fm_wake_store timers kv-touch --state "$STATE" "$1" "$2" 2>/dev/null) || return 1
    val=$2
  else
    ts=$(_fm_wake_store timers kv-touch --state "$STATE" "$1" 2>/dev/null) || return 1
    val=$ts
  fi
  if [ "$_POLL_KV_VALID" -eq 1 ] && _kv_slot_to slot "$1"; then
    case "$val" in
      ''|*[!0-9]*) base_ts=$ts ;;
      *) base_ts=$val ;;
    esac
    _kv_cache_put "$slot" 1 "$val" 0 "${base_ts:--1}"
  fi
}

wt_mark() {  # <window-key> <task-id> <json-updates>
  _fm_wake_store timers window-mark --state "$STATE" "$1" "$2" "$3" >/dev/null
}

# Cached fields for the currently evaluated window_timers row (populated by
# _wt_eval_load or _wt_load_key so helpers read DB state with zero extra forks).
WT_LOADED_KEY=
WT_NOW=0
WT_PANE_HASH=
WT_SAME_HASH_COUNT=0
WT_CHANGED=0
WT_STALE_MARKER=
WT_STALE_SINCE=
WT_WEDGE_ESCALATIONS=0
WT_CHURN_SINCE=
WT_WRITING_SINCE=
WT_WRITING_RESURFACED_AT=
WT_WAITING_RESURFACED_SCOPE=
WT_WAITING_RESURFACED_AT=
WT_DEAD_REPORTED=
WT_PAUSED_FLAG=0
WT_PAUSED_RECHECKED_AT=
WT_PAUSED_RESURFACED_SCOPE=
WT_PAUSED_RESURFACED_AT=

_wt_parse_json() {  # <key> <json>
  local json=$2 parsed
  WT_LOADED_KEY=$1
  parsed=$(python3 - "$json" <<'PY'
import json, shlex, sys, time
d = json.loads(sys.argv[1] or "{}")
def s(k, default=""):
    v = d.get(k)
    return default if v is None else str(v)
def b(k):
    return "1" if d.get(k) else "0"
print("WT_NOW=" + str(int(d.get("now") or time.time())))
print("WT_PANE_HASH=" + shlex.quote(s("pane_hash")))
print("WT_SAME_HASH_COUNT=" + s("same_hash_count", "0"))
print("WT_CHANGED=" + b("changed"))
print("WT_STALE_MARKER=" + shlex.quote(s("stale_marker")))
print("WT_STALE_SINCE=" + shlex.quote(s("stale_since")))
print("WT_WEDGE_ESCALATIONS=" + s("wedge_escalations", "0"))
print("WT_CHURN_SINCE=" + shlex.quote(s("churn_since")))
print("WT_WRITING_SINCE=" + shlex.quote(s("writing_since")))
print("WT_WRITING_RESURFACED_AT=" + shlex.quote(s("writing_resurfaced_at")))
print("WT_WAITING_RESURFACED_SCOPE=" + shlex.quote(s("waiting_resurfaced_scope")))
print("WT_WAITING_RESURFACED_AT=" + shlex.quote(s("waiting_resurfaced_at")))
print("WT_DEAD_REPORTED=" + shlex.quote(s("dead_reported")))
print("WT_PAUSED_FLAG=" + s("paused_flag", "0"))
print("WT_PAUSED_RECHECKED_AT=" + shlex.quote(s("paused_rechecked_at")))
print("WT_PAUSED_RESURFACED_SCOPE=" + shlex.quote(s("paused_resurfaced_scope")))
print("WT_PAUSED_RESURFACED_AT=" + shlex.quote(s("paused_resurfaced_at")))
PY
) || return 1
  eval "$parsed"
}

_wt_load_key() {  # <window-key> [force]
  local json
  if [ "${2:-}" != force ] && [ "$WT_LOADED_KEY" = "$1" ]; then
    return 0
  fi
  json=$(_fm_wake_store timers window-get --readonly --state "$STATE" "$1" 2>/dev/null || printf '{}')
  _wt_parse_json "$1" "$json"
}

_wt_eval_load() {  # <window-key> <task-id> <pane-hash>
  local json
  json=$(_fm_wake_store timers evaluate-pane --state "$STATE" "$1" "$2" "$3" \
    --stale-warn-secs "$STALE_ESCALATE_SECS" 2>/dev/null) || return 1
  _wt_parse_json "$1" "$json"
}

_wt_set_stale() {  # <window-key> <task-id> <pane-hash> <keep|now|clear>
  local key=$1 task=$2 h=$3 mode=$4 now_ts='' payload
  if [ "$mode" = now ]; then
    fm_epoch_seconds_to now_ts
    payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1], "stale_since": int(sys.argv[2]), "writing_since": None, "writing_resurfaced_at": None}))' "$h" "$now_ts")
    wt_mark "$key" "$task" "$payload"
    WT_STALE_MARKER=$h; WT_STALE_SINCE=$now_ts; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  elif [ "$mode" = clear ]; then
    payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1], "stale_since": None, "writing_since": None, "writing_resurfaced_at": None}))' "$h")
    wt_mark "$key" "$task" "$payload"
    WT_STALE_MARKER=$h; WT_STALE_SINCE=''; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  else
    payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1]}))' "$h")
    wt_mark "$key" "$task" "$payload"
    WT_STALE_MARKER=$h
  fi
}

_wt_clear_wedge_timer() {  # <window-key> <task-id>
  local key=$1 task=$2
  if [ -n "$WT_STALE_SINCE" ] || [ "${WT_WEDGE_ESCALATIONS:-0}" -ne 0 ] \
    || [ -n "$WT_WRITING_SINCE" ] || [ -n "$WT_WRITING_RESURFACED_AT" ]; then
    wt_mark "$key" "$task" '{"stale_since": null, "wedge_escalations": 0, "writing_since": null, "writing_resurfaced_at": null}'
    WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  fi
}

session_end_relaunch_tick() {
  fm_session_end_relaunch_scan "$STATE" "$WATCHER_STALE_GRACE" || return 1
  [ -z "${FM_SESSION_END_WAKE:-}" ] || wake "$FM_SESSION_END_WAKE"
}

# Herdr may restore a recorded agent after startup's first scan (native restore
# waits for a viewer). Keep recovery in the ordinary bounded supervision cycle.
reboot_recovery_tick() {
  local out rc=0 reason meta found=0
  [ "$(kv_age reboot_recovery_tick)" -ge 60 ] || return 0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    [ "$(fm_meta_get "$meta" backend)" = herdr ] || continue
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    found=1
    break
  done
  [ "$found" = 1 ] || return 0
  kv_touch reboot_recovery_tick || return 1
  fm_session_end_bounds "$WATCHER_STALE_GRACE" || return 0
  touch "$STATE/.last-watcher-beat" 2>/dev/null || true
  FM_EXEC_TIMED_OWNER_PID="${WATCHER_PID:-$$}" run_owned_capture "$FM_SESSION_END_TIMEOUT" 1 merged \
    fm_exec_timed "$FM_SESSION_END_TIMEOUT" 1 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CONTROL_LAUNCH_WAIT="$FM_SESSION_END_LAUNCH_WAIT" \
    "$SCRIPT_DIR/fm-reboot-recover.sh" recover --one || return 1
  out=$FM_CHECK_RESULT
  rc=$FM_CHECK_STATUS
  kv_touch reboot_recovery_tick || return 1
  [ -n "$out" ] || [ "$rc" -ne 0 ] || return 0
  reason="check: Herdr reboot launch recovery: $(printf '%s' "$out" | fm_wake_clean_field)"
  [ "$rc" -eq 0 ] || reason="$reason (failed)"
  fm_wake_append check "reboot-launch-recovery-$(date +%s)-${WATCHER_PID:-$$}-$RANDOM$RANDOM" "$reason" || return 1
  wake "$reason"
}


WATCH_LOCK="$STATE/.watch.lock"
WATCH_PATH="$SCRIPT_DIR/fm-watch.sh"
WATCHER_DOWNTIME_MARKER="$STATE/.watcher-down"
# The singleton-lock acquisition, EXIT trap, and the blocking supervision loop
# all live below the source guard at the very bottom of this file (see "Main
# entry"). Sourcing this file for unit tests therefore loads the functions -
# including the event-wait splice below - and returns before acquiring the lock
# or starting the loop. Running it as a script executes the runtime exactly as
# before, byte-for-byte.

# Portable stat. macOS (BSD) stat uses `-f <fmt>`; Linux (GNU) stat uses `-c <fmt>`.
# Do NOT use the `stat -f <fmt> ... || stat -c <fmt> ...` fallback form: on Linux
# `stat -f` is *filesystem* stat and writes a partial filesystem dump ("File: ...",
# "Blocks: ...") to stdout before failing, so the fallback's correct output gets
# appended to that garbage. Arithmetic under `set -u` then aborts on the stray
# token (e.g. the word "File" read as an unset variable), which silently kills the
# watcher mid-cycle. Detect the platform once and pick the right form.
# On Darwin, call /usr/bin/stat rather than PATH-resolved stat so GNU coreutils
# cannot shadow the BSD `-f` syntax.
if [ "$_FM_UNAME" = Darwin ]; then
  stat_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }        # epoch seconds of mtime
else
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi
# bin/fm-classify-lib.sh and bin/fm_supervision_store.py own status reported-state
# signatures and cursors, while bin/fm-wake-lib.sh owns their wake-facing routing,
# the legacy turn-ended signature, and guarded bookkeeping writes.

# Seconds between cycles. FM_POLL wins; otherwise fm_watch_poll_seconds
# (bin/fm-wake-lib.sh) picks the home's config/watch-poll override, else 30 for a
# secondmate home and 15 for every other home. Only how often the loop looks
# changes, never which events it can detect.
POLL=${FM_POLL:-$(fm_watch_poll_seconds "$FM_HOME" "$CONFIG")}
# Only the main poll shell publishes progress: between stages and fleet items,
# and while it actively waits on a deadline-bounded check. No independent timer
# can keep a blocked or stopped poll loop looking healthy. The terminal wait
# can still age the beacon by POLL; fm_poll_derived_grace owns its allowance.
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$POLL")}}
# The no-progress interval that must be proven before a live, identity-matched
# holder with an old beacon is evicted (evict_stalled_holder below): an old
# beacon alone is a slow cycle, not a stall. fm_watcher_stall_bound
# (bin/fm-wake-lib.sh) owns the derivation, shared with the arm that follows
# this watcher.
WATCHER_STALL_BOUND=$(fm_watcher_stall_bound "$POLL")
BEAT_INTERVAL=$((WATCHER_STALE_GRACE / 3))
[ "$BEAT_INTERVAL" -le 15 ] || BEAT_INTERVAL=15
[ "$BEAT_INTERVAL" -gt 0 ] || BEAT_INTERVAL=1
LAST_BEAT_SECONDS=-$BEAT_INTERVAL
watcher_beat() {
  # Functions also run in capture/scan subprocesses and sourced unit tests.
  # Those must never publish liveness on behalf of a stopped main shell.
  [ "$BASH_SUBSHELL" -eq 0 ] || return 0
  [ "${BASHPID:-$$}" = "${WATCHER_PID:-}" ] || return 0
  [ "${1:-}" = force ] || [ "$((SECONDS - LAST_BEAT_SECONDS))" -ge "$BEAT_INTERVAL" ] || return 0
  # Best effort: a torn-down state directory is reported by the loop-top exit.
  touch "$STATE/.last-watcher-beat" || return 0
  LAST_BEAT_SECONDS=$SECONDS
}
HEARTBEAT=${FM_HEARTBEAT:-600}        # base seconds between heartbeat scans
HEARTBEAT_MAX=${FM_HEARTBEAT_MAX:-7200}  # heartbeat backoff cap
CHECK_INTERVAL=${FM_CHECK_INTERVAL:-300}  # seconds between *.check.sh sweeps
# Harm: a silent, CPU-idle check blocks the sweep. Only a consecutive
# no-progress proof permits stopping it; slow work has no wall-clock cap.
# FM_CHECK_TIMEOUT is that no-progress minimum, not a run-time allowance.
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-}
case "$CHECK_TIMEOUT" in
  ''|*[!0-9]*) unset FM_CHECK_TIMEOUT ;;
  *) CHECK_TIMEOUT=$((10#$CHECK_TIMEOUT))
     if [ "$CHECK_TIMEOUT" -gt 0 ]; then FM_CHECK_TIMEOUT=$CHECK_TIMEOUT; else unset FM_CHECK_TIMEOUT; fi ;;
esac
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}     # seconds allowed per *.check.sh
# Harm: checks run inline in this loop, so one that keeps progressing forever
# (a CPU spin, or a retry loop writing stderr) starves every later watcher duty.
# A progressing check stops only at fm-duration.py's absolute extreme (6 hours
# wall clock, FM_DURATION_ABSOLUTE_SECS), read from its one definition. Expiry
# means unknown, retry next pass, never a result.
CAPTURE_ABSOLUTE=
CHECK_LAUNCHER_CLEANUP_HUNDREDTHS=0
# Pace of silent retries after a failed start; it stops no running work.
GITHUB_ACCOUNTING_RETRY_FALLBACK=3600
_WATCH_CONST=$(python3 -c 'import math, runpy, sys
cap = ""
hun = "0"
gh_retry = sys.argv[4]
try:
    d = runpy.run_path(sys.argv[1])
    try:
        cap = str(int(d["positive_override"]("FM_DURATION_ABSOLUTE_SECS", d["ABSOLUTE_LIMIT"])))
    except Exception:
        pass
    try:
        gh_retry = str(int(d["limit"]("github-accounting.start-retry", 95, 3, int(sys.argv[4]), verbose=False)))
    except Exception:
        pass
except Exception:
    pass
try:
    proc = runpy.run_path(sys.argv[2])
    tree = runpy.run_path(sys.argv[3])
    hun = str(math.ceil((proc["TERM_SECONDS"] + tree["LEFTOVER_GRACE"]) * 100))
except Exception:
    pass
print(f"{cap}:{hun}:{gh_retry}")' "$SCRIPT_DIR/fm-duration.py" "$SCRIPT_DIR/fm-proc-info.py" "$SCRIPT_DIR/fm-proc-budget-tree.py" "$GITHUB_ACCOUNTING_RETRY_FALLBACK" 2>/dev/null) || _WATCH_CONST=":0:$GITHUB_ACCOUNTING_RETRY_FALLBACK"
IFS=: read -r CAPTURE_ABSOLUTE CHECK_LAUNCHER_CLEANUP_HUNDREDTHS GITHUB_ACCOUNTING_RETRY_SECS <<EOF
$_WATCH_CONST
EOF
: "${CHECK_LAUNCHER_CLEANUP_HUNDREDTHS:=0}" "${GITHUB_ACCOUNTING_RETRY_SECS:=$GITHUB_ACCOUNTING_RETRY_FALLBACK}"
# Harm: a check that keeps writing stderr grows its private progress file
# without bound. Past the cap only the newest tail is kept.
CHECK_STDERR_CAP_BYTES=1048576
CHECK_STDERR_TAIL_BYTES=65536
HOME_SUMMARY_INTERVAL=${FM_HOME_SUMMARY_INTERVAL:-300}
case "$HOME_SUMMARY_INTERVAL" in
  ''|*[!0-9]*|0) HOME_SUMMARY_INTERVAL=300 ;;
esac
# The open-work ledger (docs/configuration.md "Open-work ledger") is refreshed by a detached
# helper at this cadence and re-surfaced to firstmate when it still lists the same overdue rows.
OPEN_LOOPS_INTERVAL=${FM_OPEN_LOOPS_INTERVAL:-600}
case "$OPEN_LOOPS_INTERVAL" in
  ''|*[!0-9]*) OPEN_LOOPS_INTERVAL=600 ;;
  *) OPEN_LOOPS_INTERVAL=$((10#$OPEN_LOOPS_INTERVAL)) ;;
esac
[ "$OPEN_LOOPS_INTERVAL" -gt 0 ] || OPEN_LOOPS_INTERVAL=600
OPEN_LOOPS_RESURFACE=${FM_OPEN_LOOPS_RESURFACE:-21600}
case "$OPEN_LOOPS_RESURFACE" in
  ''|*[!0-9]*) OPEN_LOOPS_RESURFACE=21600 ;;
  *) OPEN_LOOPS_RESURFACE=$((10#$OPEN_LOOPS_RESURFACE)) ;;
esac
[ "$OPEN_LOOPS_RESURFACE" -gt 0 ] || OPEN_LOOPS_RESURFACE=21600
OPEN_LOOPS_BIN=${FM_OPEN_LOOPS_BIN:-$SCRIPT_DIR/fm-open-loops.sh}
REVIEW_SELECT_BIN=${FM_REVIEW_AGENT_SELECT_BIN:-$SCRIPT_DIR/fm-review-agent-select.sh}
IDLE_REAP_INTERVAL=${FM_IDLE_REAP_INTERVAL:-900}
case "$IDLE_REAP_INTERVAL" in
  ''|*[!0-9]*) IDLE_REAP_INTERVAL=900 ;;
  *) IDLE_REAP_INTERVAL=$((10#$IDLE_REAP_INTERVAL)) ;;
esac
IDLE_REAP_BIN=${FM_IDLE_REAP_BIN:-$SCRIPT_DIR/fm-idle-session-reap.sh}
IDLE_REAP_NEXT=
# Pruning a merged task's pool copy (bin/fm-merge-prune.sh); 0 stops the sweep.
MERGE_PRUNE_BIN=${FM_MERGE_PRUNE_BIN:-$SCRIPT_DIR/fm-merge-prune.sh}
MERGE_PRUNE_INTERVAL=${FM_MERGE_PRUNE_INTERVAL:-60}
case "$MERGE_PRUNE_INTERVAL" in
  ''|*[!0-9]*) MERGE_PRUNE_INTERVAL=60 ;;
  *) MERGE_PRUNE_INTERVAL=$((10#$MERGE_PRUNE_INTERVAL)) ;;
esac
MERGE_PRUNE_LAUNCHED=0
# The TypeSafe account-health probe is one tiny request at this cadence;
# docs/configuration.md "TypeSafe account health" owns the contract.
TYPESAFE_HEALTH_INTERVAL=${FM_TYPESAFE_HEALTH_INTERVAL:-600}
case "$TYPESAFE_HEALTH_INTERVAL" in
  ''|*[!0-9]*) TYPESAFE_HEALTH_INTERVAL=600 ;;
  *) TYPESAFE_HEALTH_INTERVAL=$((10#$TYPESAFE_HEALTH_INTERVAL)) ;;
esac
TYPESAFE_HEALTH_BIN=${FM_TYPESAFE_HEALTH_BIN:-$SCRIPT_DIR/fm-typesafe-health.sh}
TYPESAFE_HEALTH_NEXT=
# Native memory observation shares the existing check cadence; the helper owns
# recorded readings and durable, deduplicated alarms, never interventions.
MEMORY_HEALTH_BIN=${FM_MEMORY_GUARD_BIN:-$SCRIPT_DIR/fm-mem-guard.sh}
MEMORY_HEALTH_PID=
# Automatic retirement of finished Lavish listeners (the --auto mode of
# bin/fm-procevent-lavish.sh sweep, which owns the rules and the record of why);
# docs/configuration.md "Process-to-event sources" owns the cadence.
LAVISH_AUTO_RETIRE_INTERVAL=${FM_LAVISH_AUTO_RETIRE_INTERVAL:-900}
case "$LAVISH_AUTO_RETIRE_INTERVAL" in
  ''|*[!0-9]*) LAVISH_AUTO_RETIRE_INTERVAL=900 ;;
  *) LAVISH_AUTO_RETIRE_INTERVAL=$((10#$LAVISH_AUTO_RETIRE_INTERVAL)) ;;
esac
LAVISH_AUTO_RETIRE_BIN=${FM_LAVISH_AUTO_RETIRE_BIN:-$SCRIPT_DIR/fm-procevent-lavish.sh}
LAVISH_AUTO_RETIRE_NEXT=
GITHUB_ACCOUNTING_BIN=${FM_GITHUB_ACCOUNTING_BIN:-$SCRIPT_DIR/fm-github-accounting.py}
SIGNAL_GRACE=${FM_SIGNAL_GRACE:-30}   # seconds to linger after a signal so trailing
                                      # signals (a status write, then the same turn's
                                      # turn-end hook) coalesce into one wake
CLEANUP_LOCK_BOUND=${FM_WATCHER_CLEANUP_LOCK_BOUND:-2}  # seconds EXIT cleanup may
                                      # wait on the downtime-marker lock; a live
                                      # foreign holder must not strand a TERM'd
                                      # watcher inside its own trap
case "$CLEANUP_LOCK_BOUND" in
  ''|*[!0-9]*) CLEANUP_LOCK_BOUND=2 ;;
  *) CLEANUP_LOCK_BOUND=$((10#$CLEANUP_LOCK_BOUND)) ;;
esac
[ "$CLEANUP_LOCK_BOUND" -gt 0 ] || CLEANUP_LOCK_BOUND=2
TURNEND_CHURN_ABSORB_SECS=${FM_TURNEND_CHURN_ABSORB_SECS:-900}  # longest a task's
                                      # bare turn-ends may be deferred on pane-churn
                                      # evidence alone (signal_turnend_panes_churned)
# Busy state is decided by the semantic contract in bin/fm-busy-lib.sh, which
# is the single owner of per-harness sources, source attribution, and the one
# remaining rendered-text fallback (Grok only).
# Always-on wake triage: most wakes during a long crew validation are benign (a
# working: note or turn-end while a pipeline runs, a no-change heartbeat). Rather
# than wake firstmate's LLM for each, this watcher classifies every wake in bash
# and ABSORBS the benign majority - it advances the suppression marker, logs to a
# debug log, and keeps blocking WITHOUT enqueuing or exiting. The no-verb signal
# / stale path is absorb-only-on-positive-evidence. The shared proof is an actively
# running no-mistakes step or a busy pane via crew_is_provably_working over
# fm-crew-state.sh; where config/turnend-churn-absorb opts in, a bare turn-end alone
# may also use bounded pane churn since the previous poll.
# Every other crew that stopped its turn is SURFACED, so a finish reported
# only through interactive pane menus (no done: status) is never swallowed. An
# ACTIONABLE wake (a captain-relevant signal, a no-verb signal without either
# eligible proof, any check, a stale pane whose crew is not provably working, a
# provably-working stale past the threshold, or anything unknown) is written to
# the durable queue and exits. That wakes the LLM through the background-task
# completion. The same classifier
# (fm-classify-lib.sh) backs the away-mode daemon; while state/.afk exists the
# daemon owns triage, so this watcher reverts to one-shot (enqueue + exit on every
# wake) and never double-triages - and never runs the costly provably-working read.
STALE_ESCALATE_SECS=${FM_STALE_ESCALATE_SECS:-240}  # idle secs before a provably-working stale escalates as a possible wedge
# A busy pane is unconditional proof of liveness with no built-in duration bound,
# so a hung foreground call can remain hidden even while its rendered busy
# footer changes every poll. BUSY_TURN_MAX_SECS bounds how long any busy pane
# may go without a completed turn or explicit native-harness progress (the
# marker-selection contract is in busy_turn_over_age below). Once this bound
# is crossed, busy_turn_over_age routes the pane through
# busy_turn_bound_check, which hands a crossed bound to the same
# STALE_ESCALATE_SECS-paced wedge_timer_check used for a provably-working
# non-busy stale - so it escalates via the existing stale reason, escalation
# counter, and demand-deep-inspection marker for human inspection only, never an
# automatic interrupt, signal, or restart - unless the crew declared the wait
# itself, which takes the long pause cadence instead. Set generously above
# any legitimate interval without observable progress, including silent long
# tool calls, builds, or test runs.
BUSY_TURN_MAX_SECS=${FM_BUSY_TURN_MAX_SECS:-3600}
# A local secondmate's foreign queue is checked on every poll, but only after this
# bounded interval with no drain progress can it produce a parent notification.
# A healthy mate drains its queue between turns, not inside one, so this default
# sits above a real turn; it is only the backstop behind the active-turn gate in
# secondmate_wake_stall_tick, never a substitute for it.
SECONDMATE_WAKE_STALL_SECS=${FM_SECONDMATE_WAKE_STALL_SECS:-}
case "$SECONDMATE_WAKE_STALL_SECS" in ''|*[!0-9]*|0) SECONDMATE_WAKE_STALL_SECS=180 ;; esac
# Secondmate ENDPOINT liveness (distinct from the wake-loop stall observation
# above): on this cadence the watcher probes each registered mate's recorded
# endpoint through fm-secondmate-liveness-lib.sh and relaunches only on the
# same recovery-grade `dead` or `missing` verdicts the session-start sweep
# uses. The cadence survives watcher restarts via a state marker's mtime, so a
# relaunch wake cannot restart the probe into a tight loop.
SECONDMATE_LIVENESS_SECS=${FM_SECONDMATE_LIVENESS_SECS:-}
case "$SECONDMATE_LIVENESS_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_SECS=60 ;; esac
# Per-relaunch wall-clock bound, so a wedged spawn cannot stall the poll.
SECONDMATE_LIVENESS_TIMEOUT=${FM_SECONDMATE_LIVENESS_TIMEOUT:-}
case "$SECONDMATE_LIVENESS_TIMEOUT" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_TIMEOUT=120 ;; esac
# Relaunch bound: at most this many automatic attempts per window per mate,
# counted from the durable attempt ledger the shared library appends to. A mate
# that keeps dying past the bound wakes once and is parked until a probe reads
# it alive again, so a flapping endpoint cannot relaunch forever unseen.
SECONDMATE_LIVENESS_MAX_ATTEMPTS=${FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS:-}
case "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_MAX_ATTEMPTS=3 ;; esac
SECONDMATE_LIVENESS_WINDOW_SECS=${FM_SECONDMATE_LIVENESS_WINDOW_SECS:-}
case "$SECONDMATE_LIVENESS_WINDOW_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_WINDOW_SECS=3600 ;; esac
# docs/architecture.md "Event-driven supervision" owns declared-wait rechecks,
# initial liveness handling, deadlines, and posture; pause_state_class gates entry.
PAUSE_RESURFACE_SECS=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
# Consecutive event-path failures (fm_backend_wait_transition returning 2 -
# connect/subscribe failure) before the push fast-path is disabled for the rest
# of this watcher process and the loop reverts to pure polling (report section
# 5c trigger 3: proven-unreliable-at-runtime). A watcher restart re-probes
# capability, so a transient herdr hiccup self-heals on the next cycle chain.
EVENT_CAP_FAIL_MAX=${FM_EVENT_CAP_FAIL_MAX:-3}
# Per-process memo for the push-capability probe (fm_backend_events_capable runs
# a ~220KB `herdr api schema` read, too heavy to repeat every poll). Keyed by
# "<backend>:<session>"; re-probed only when that key changes.
_event_cap_key=""
_event_cap_ok=0
_event_cap_fails=0

# afk_present: 0 while the away-mode flag exists. When set, the daemon wraps this
# watcher and owns triage, so the watcher must behave one-shot (enqueue + exit on
# every wake) and let the daemon classify - never absorb here, or the daemon's
# digest/injection layer would never see the wake.
afk_present() { [ -e "$STATE/.afk" ]; }

# away_record_present: 0 while an away record exists (the captain is away, in
# either supervision shape); quiet mode's record is a present captain, so it
# reads 1 (fm_afk_contract_away_present). "The away-posture record exists"
# below means this. While it exists an item held for the captain is never
# rechecked: there is nobody to answer it, the return brief lists it, and a
# recheck would only churn (the 2026-09-07 away-window audit counted hourly
# rechecks of captain-held items as pure noise). Declared external waits keep
# their condition-aware cadence in both postures.
away_record_present() { fm_afk_contract_away_present "$STATE"; }

# captain_held_silenced <status-line>: 0 when the line declares a captain-held
# transfer and an away record exists, so every stale path absorbs the pane
# silently instead of rechecking it.
captain_held_silenced() {  # <status-line>
  status_is_captain_held "$1" && away_record_present
}

hash_pane() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi
}

# window_is_busy: 0 (busy) iff the task's harness is PROVABLY working, through
# the semantic busy-state contract (bin/fm-busy-lib.sh). Only an exact busy
# verdict returns 0: idle, unknown, and dead all return 1, so a converted
# adapter whose semantic state is missing, malformed, stale, or unverified is
# treated as not-provably-working and surfaces rather than being absorbed.
# <tail40> is the same bounded capture already read for hashing and is passed
# into the contract's harness-scoped rendered-text checks: the Grok/Rovo/AGY
# busy fallbacks and the launch-prompt backstop that keeps a launch pinned at
# its fm-spawn seed from reading as provably working.
window_is_busy() {  # <window> <tail40>
  local w=$1 tail40=$2 task meta verdict
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    verdict=$(fm_busy_classify "$(window_backend "$w")" "$w" "$(window_harness "$w")" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  [ "${verdict%% *}" = busy ]
}

window_kind() {
  local w=$1 meta kind
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    kind=$(grep '^kind=' "$meta" | cut -d= -f2- || true)
    [ -n "$kind" ] || kind=ship
    echo "$kind"
    return 0
  fi
  echo unknown
}

# window_backend: the backend recorded in the meta whose window= matches <w>,
# defaulting to tmux (absent backend= means tmux; the P1 compatibility
# contract) when no matching meta carries the field, or none matches at all.
window_backend() {
  local w=$1 meta backend
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    backend=$(grep '^backend=' "$meta" | cut -d= -f2- || true)
    [ -n "$backend" ] || backend=tmux
    echo "$backend"
    return 0
  fi
  echo tmux
}

window_harness() {
  local w=$1 meta
  meta=$(fm_backend_meta_for_window "$w" "$STATE" 2>/dev/null || true)
  [ -n "$meta" ] || return 0
  grep '^harness=' "$meta" | cut -d= -f2- || true
}

window_label() {
  local w=$1 task
  task=$(window_to_task "$w" "$STATE")
  [ -n "$task" ] && printf 'fm-%s' "$task"
}

# The ONE derivation of a window's per-window marker key: `:`, `/` and `.` become
# `_` so a window name is usable as a filename suffix. Every per-window file the
# watcher keeps is named by it (.hash-, .count-, .stale-, .stale-since-,
# .wedge-escalations-, .paused-*, .writing-*, .waiting-*), and live homes hold those markers on
# disk under the current format, so the format lives here alone: a second copy is
# how a future change to it silently orphans a window's markers instead of clearing
# them. The helpers below take the derived key rather than re-deriving it, so one
# poll of one window derives it once.
window_key() {  # <window>
  local key=${1//:/_}
  key=${key//\//_}
  printf '%s' "${key//./_}"
}

inbox_steer_escalate_unavailable() {  # <window> <task> <record>
  local w=$1 task=$2 rec=$3 reason
  reason="stale: $w (unread firstmate instruction: $rec is unhandled and the worker's agent has exited or its endpoint is missing, so the doorbell was not typed; recover the worker)"
  if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
    fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
    return 0
  fi
  fm_wake_append stale "$w" "$reason" || exit 1
  if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
    echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
    exit 1
  fi
  wake "$reason"
}

# Steering-inbox loss detection, one cheap check per recorded window per poll.
# bin/fm-task-inbox-lib.sh owns delivery, busy-deferral, retry, and escalation policy.
# Endpoint and busy checks precede delivery so recovery never types into a busy,
# dead, or missing worker; the ring helper protects pending composer text.
# Normal retries keep the watcher blocking rather than waking firstmate.
# Runs for secondmates too: their pane-staleness exemption is about quiet panes
# being healthy, while an unacknowledged instruction can still be a stuck steer.
inbox_steer_check() {  # <window> <task>
  local w=$1 task=$2 action verb rec count tail40 reason='' ring_rc backend agent_state own_open
  action=$(fm_task_inbox_due_action "$STATE" "$task") || return 0
  verb=${action%% *}
  [ "$verb" != quiet ] || return 0
  if [ "$verb" = retry ]; then
    own_open=''
    status_own_open_decisions "$STATE/$task.status" own_open status_cap_span_tick || return 0
    [ -z "$own_open" ] || return 0
  fi
  rec=${action#* }
  count=
  case "$verb" in
    escalate)
      count=${rec##* }
      rec=${rec% *}
      ;;
  esac
  backend=$(window_backend "$w")
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  case "$agent_state" in
    dead|missing)
      if [ "$verb" = retry ]; then
        fm_task_inbox_clear_retry "$STATE" "$task" "$rec" || true
      else
        inbox_steer_escalate_unavailable "$w" "$task" "$rec"
      fi
      return 0
      ;;
  esac
  watcher_capture "$backend" "$w" 40 "$(window_label "$w")" || WATCHER_CAPTURE=
  tail40=$WATCHER_CAPTURE
  if window_is_busy "$w" "$tail40"; then
    [ "$verb" != retry ] || return 0
    if ! count=$(fm_task_inbox_record_busy "$STATE" "$task" "$rec"); then
      [ -f "$rec" ] || return 0
      reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be written while $rec stays unhandled; inspect the inbox directory)"
    elif [ "$count" -ge "$(fm_task_inbox_busy_max)" ]; then
      reason="stale: $w (unread firstmate instruction: stuck-busy after $count consecutive busy-deferred due doorbells; $rec stays unhandled and no doorbell was typed; inspect the worker)"
    else
      return 0
    fi
    verb=escalate
  elif [ "$verb" != retry ] && ! fm_task_inbox_clear_busy "$STATE" "$task"; then
    reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be reset after a non-busy check; inspect the inbox directory)"
    verb=escalate
  fi
  case "$verb" in
    ring)
      ring_rc=0
      fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if [ "$ring_rc" -eq 3 ]; then
        inbox_steer_escalate_unavailable "$w" "$task" "$rec"
        return 0
      fi
      if ! fm_task_inbox_record_ring "$STATE" "$task" "$rec"; then
        if [ ! -f "$rec" ]; then
          fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
          return 0
        fi
        if [ -d "${rec%/*}" ]; then
          reason="stale: $w (steering-inbox ladder bookkeeping unwritable: ${rec%/*}/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory)"
          fm_wake_append stale "$w" "$reason" || exit 1
          wake "$reason"
        fi
      fi
      triage_log "steer-inbox delivery attempt: $task ${rec##*/} result=$ring_rc"
      ;;
    retry)
      ring_rc=0
      fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if ! fm_task_inbox_clear_retry "$STATE" "$task" "$rec" && [ -f "$rec" ]; then
        reason="stale: $w (steering-inbox retry mark unremovable: ${rec%/*}/.retry-ring cannot be removed, so $rec would ring on every poll - inspect the inbox directory)"
        fm_wake_append stale "$w" "$reason" || exit 1
        wake "$reason"
      fi
      triage_log "steer-inbox retry ring: $task ${rec##*/} result=$ring_rc"
      ;;
    escalate)
      reason=${reason:-"stale: $w (unread firstmate instruction: $rec still unhandled after $count doorbell delivery attempts with an idle pane; inspect the worker)"}
      if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
        fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
        return 0
      fi
      fm_wake_append stale "$w" "$reason" || exit 1
      if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
        echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
        exit 1
      fi
      wake "$reason"
      ;;
  esac
}

# 0 (benign/absorb) if EVERY task in a no-verb "signal:" wake has positive work
# evidence; 1 otherwise. Each task may satisfy the authoritative working proof,
# or an eligible bare turn-end may use the opt-in pane-churn proof below.
#
# OFF unless the home creates config/turnend-churn-absorb. The first two proofs
# read a verdict the harness itself vouches for; this one infers execution from
# rendered bytes, which is weaker, so widening the absorb is a home's choice to
# make rather than a default every fleet inherits. With the flag absent this
# delegates to the unchanged all-tasks authoritative proof.
#
# It exists because the first two are unreachable for a harness whose semantic
# busy state has no verified source: bin/fm-crew-state.sh can only answer unknown
# for such an adapter, crew_is_provably_working is therefore never satisfiable,
# and every worker turn boundary surfaced a wake with nothing to act on - the cost
# scaling with the number of workers in flight. Pane churn needs no harness
# cooperation, so it restores the absorb branch for those adapters without
# fabricating a busy verdict any adapter has not earned.
#
# The evidence is the one the pane-staleness backbone below already trusts for
# liveness: this compares a fresh capture against the .hash- marker that backbone
# recorded on the previous poll, which is why the derivation lives here with the
# marker format rather than in the shared classifier. Absorbing here DEFERS a wake
# rather than swallowing it, and the deferral is BOUNDED: a task's turn-ends may
# ride churn evidence for at most FM_TURNEND_CHURN_ABSORB_SECS, tracked per window
# in .churn-since-, after which the wake surfaces and the window restarts. The
# bound is what keeps churn from muting supervision outright. A pane that renders
# continuously - a clock, a spinner, a shell heartbeat, a harness that leaves a
# background renderer alive after its agent yields - never presents the two
# identical consecutive hashes the staleness backbone needs either, so without the
# bound a worker that had genuinely stopped behind such a renderer would be
# deferred here forever with no fallback path left to surface it. Churn and
# staleness read the same pane, so neither can be the other's only backstop.
# Within the bound, an ordinary crew that stops renders nothing more, its pane
# hash stops moving, and the staleness backbone surfaces it within a couple of
# polls; any captain-relevant status verb still surfaces immediately through
# signal_files_actionable. That is why this widens the proof instead of
# bounding the wake rate, which would have suppressed genuinely stopped workers.
#
# Every negative outcome returns 1, so absence of evidence surfaces exactly as
# before: any batch that references a secondmate, an unresolvable task, a task
# with no uniquely attributable recorded endpoint, no previous hash to compare
# against (nothing has been polled yet), a capture that fails or comes back empty,
# an exhausted deferral bound, and of course an unchanged pane. Any .status file
# also returns 1: an authored append is content the
# supervisor may need to read, so only the mechanical turn-end marker gets the
# fallback.
#
# NOT a pure read: one bounded pane capture per referenced task that lacks
# authoritative proof. Once EVERY task passes, each churn-proven pane's prior
# .stale- classification and wedge-escalation count are cleared because churn
# begins a new quiet interval; retaining either would make the new interval
# inherit the prior one. Reached only for a non-afk, no-captain-verb signal, so
# it never runs on the ordinary per-wake path.
signal_turnend_panes_churned() {  # <file> ...
  [ -e "$CONFIG/turnend-churn-absorb" ] || return 1
  local f base task meta kind w key backend label terminal prev now since now_s absorb_secs age
  local rec_task task_index i j count created
  local max_absorb_secs=9223372036854775807
  local -a signal_tasks=() signal_statuses=() snapshot_tasks=() snapshot_kinds=()
  local -a snapshot_windows=() snapshot_keys=() snapshot_backends=() snapshot_labels=()
  local -a signal_indexes=() churn_indexes=() churned_keys=() churned_tasks=() missing_keys=() missing_tasks=() created_keys=() created_tasks=()
  [ "$#" -gt 0 ] || return 1
  for f in "$@"; do
    base=${f##*/}
    case "$base" in
      *.status)     return 1 ;;
      *.turn-ended) task=${base%.turn-ended}; kind=turn-ended ;;
      *)            return 1 ;;
    esac
    [ -n "$task" ] || return 1
    task_index=-1
    for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
      [ "${signal_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    if [ "$task_index" -lt 0 ]; then
      signal_tasks+=("$task")
      [ "$kind" = status ] && signal_statuses+=(1) || signal_statuses+=(0)
    elif [ "$kind" = status ]; then
      signal_statuses[task_index]=1
    fi
  done
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    rec_task=${meta##*/}
    rec_task=${rec_task%.meta}
    kind=$(fm_meta_get "$meta" kind)
    backend=$(fm_backend_of_meta "$meta")
    if [ "$backend" = orca ]; then
      terminal=$(fm_meta_get "$meta" terminal)
      w=${terminal:-$(fm_meta_get "$meta" window)}
    else
      w=$(fm_meta_get "$meta" window)
    fi
    key=
    [ -n "$w" ] && key=$(window_key "$w")
    label="fm-$rec_task"
    snapshot_tasks+=("$rec_task")
    snapshot_kinds+=("$kind")
    snapshot_windows+=("$w")
    snapshot_keys+=("$key")
    snapshot_backends+=("$backend")
    snapshot_labels+=("$label")
  done
  for task in "${signal_tasks[@]}"; do
    task_index=-1
    for ((i = 0; i < ${#snapshot_tasks[@]}; i++)); do
      [ "${snapshot_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    [ "$task_index" -ge 0 ] || return 1
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    [ -n "$w" ] && [ -n "$key" ] || return 1
    count=0
    for ((j = 0; j < ${#snapshot_keys[@]}; j++)); do
      [ "${snapshot_keys[$j]}" = "$key" ] && count=$((count + 1))
    done
    [ "$count" -eq 1 ] || return 1
    signal_indexes+=("$task_index")
  done
  for task_index in "${signal_indexes[@]}"; do
    [ "${snapshot_kinds[$task_index]}" != secondmate ] || return 1
  done
  for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
    task=${signal_tasks[$i]}
    crew_is_provably_working "$task" && continue
    task_index=${signal_indexes[$i]}
    churn_indexes+=("$task_index")
  done
  [ "${#churn_indexes[@]}" -gt 0 ] || return 0
  [[ $TURNEND_CHURN_ABSORB_SECS =~ ^[1-9][0-9]*$ ]] || return 1
  if [ "${#TURNEND_CHURN_ABSORB_SECS}" -gt "${#max_absorb_secs}" ] \
    || { [ "${#TURNEND_CHURN_ABSORB_SECS}" -eq "${#max_absorb_secs}" ] \
      && [[ $TURNEND_CHURN_ABSORB_SECS -gt $max_absorb_secs ]]; }; then
    return 1
  fi
  absorb_secs=$((10#$TURNEND_CHURN_ABSORB_SECS))
  for task_index in "${churn_indexes[@]}"; do
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    task=${snapshot_tasks[$task_index]}
    backend=${snapshot_backends[$task_index]}
    label=${snapshot_labels[$task_index]}
    _wt_load_key "$key" force || return 1
    prev=$WT_PANE_HASH
    [[ $prev =~ ^[0-9a-f]{32}$ ]] || return 1
    watcher_capture "$backend" "$w" 40 "$label" || return 1
    now=$WATCHER_CAPTURE
    [ -n "$now" ] || return 1
    [ "$(printf '%s' "$now" | hash_pane)" != "$prev" ] || return 1
    churned_keys+=("$key")
    churned_tasks+=("$task")
  done
  fm_epoch_seconds_to now_s
  for ((i = 0; i < ${#churned_keys[@]}; i++)); do
    key=${churned_keys[$i]}
    task=${churned_tasks[$i]}
    _wt_load_key "$key" force || return 1
    since=$WT_CHURN_SINCE
    if [ -z "$since" ]; then
      missing_keys+=("$key")
      missing_tasks+=("$task")
      continue
    fi
    [[ $since =~ ^(0|[1-9][0-9]*)$ ]] || return 1
    if [ "${#since}" -gt "${#now_s}" ] \
      || { [ "${#since}" -eq "${#now_s}" ] && [[ $since > $now_s ]]; }; then
      return 1
    fi
    age=$((10#$now_s - 10#$since))
    if [ "$age" -ge "$absorb_secs" ]; then
      wt_mark "$key" "$task" '{"churn_since": null}' || true
      return 1
    fi
  done
  for ((i = 0; i < ${#missing_keys[@]}; i++)); do
    key=${missing_keys[$i]}
    task=${missing_tasks[$i]}
    if wt_mark "$key" "$task" "{\"churn_since\": $now_s}"; then
      created_keys+=("$key")
      created_tasks+=("$task")
      continue
    fi
    for ((j = 0; j < ${#created_keys[@]}; j++)); do
      wt_mark "${created_keys[$j]}" "${created_tasks[$j]}" '{"churn_since": null}' || true
    done
    return 1
  done
  for ((i = 0; i < ${#churned_keys[@]}; i++)); do
    key=${churned_keys[$i]}
    task=${churned_tasks[$i]}
    if ! wt_mark "$key" "$task" '{"stale_marker": "", "wedge_escalations": 0}'; then
      for ((j = 0; j < ${#created_keys[@]}; j++)); do
        wt_mark "${created_keys[$j]}" "${created_tasks[$j]}" '{"churn_since": null}' || true
      done
      return 1
    fi
  done
  WT_LOADED_KEY=
  return 0
}

recorded_windows() {
  local meta w seen=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    fm_backend_target_of_meta_to w "$meta" || continue
    case "$seen" in
      *"|$w|"*) continue ;;
    esac
    seen="$seen|$w|"
    printf '%s\n' "$w"
  done
}

# Print the oldest structurally valid ACTIONABLE row in a local secondmate's
# foreign queue. A stale recheck that explicitly identifies itself as a declared
# external-wait pause is not evidence that the mate's wake loop is stuck: the
# pause cadence already owns that bounded visibility, and blocked waits remain
# actionable because they do not carry this declaration. This is a read-only
# observation: the receiving home owns acknowledgement and this parent never
# changes the row or the foreign queue.
secondmate_oldest_queue_row() {  # <queue-or-state-path>
  local sdir=${1%/.wake-queue}
  _fm_wake_store wake oldest-actionable-row --readonly --state "$sdir" 2>/dev/null || true
}

# 0 iff <task> is demonstrably inside an active turn, through the watcher's own
# busy-state knowledge: an exact busy verdict from the semantic contract, bounded
# by the same BUSY_TURN_MAX_SECS that stops a busy pane from proving liveness
# forever. A mate mid-turn has not stopped draining its queue - it simply drains
# between turns - so this gate, not the elapsed interval, is what separates a
# healthy mate from a frozen wake loop. The bound is measured on <idle>, how long
# the queue's drain position has not moved, because a mate's turns end in its own
# home and this home holds no completed-turn evidence to age them by
# (busy_turn_over_age, whose spawn-record fallback would age every mate from its
# launch). Any absence of proof (no window, a failed capture, an idle or unknown
# verdict, a queue frozen past the bound) is NOT an active turn, so a frozen
# queue still escalates.
secondmate_in_active_turn() {  # <window> <idle>
  local w=$1 idle=$2 tail40
  [ -n "$w" ] || return 1
  [ "$idle" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  watcher_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" || return 1
  tail40=$WATCHER_CAPTURE
  window_is_busy "$w" "$tail40"
}

# Set SECONDMATE_BUSY_CLASS to the first token of the semantic busy
# classification for <window>: busy, idle, unknown, or dead. Capture failure and
# a missing window are unknown, never idle. Empty inbox and a fresh watcher
# beacon are not consulted. Call it directly, never in $(...), so its pane
# capture runs in the watcher's own shell.
SECONDMATE_BUSY_CLASS=
secondmate_busy_class() {  # <window>
  local w=$1 task meta tail40 verdict
  SECONDMATE_BUSY_CLASS=unknown
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -z "$w" ] || [ -z "$task" ] || [ ! -f "$meta" ]; then
    return 0
  fi
  watcher_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" || return 0
  tail40=$WATCHER_CAPTURE
  verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  SECONDMATE_BUSY_CLASS=${verdict%% *}
}

secondmate_idle_ring_safe() {  # <window>
  local w=$1 backend agent_state cstate
  [ -n "$w" ] || return 1
  [ "$(window_harness "$w")" != omp ] || return 1
  secondmate_busy_class "$w"
  [ "$SECONDMATE_BUSY_CLASS" = idle ] || return 1
  backend=$(window_backend "$w")
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  [ "$agent_state" = alive ] || return 1
  cstate=$(fm_backend_composer_state "$backend" "$w" "$(window_label "$w")" 2>/dev/null) || cstate=unknown
  [ "$cstate" = empty ]
}

# Write one fire-and-forget drain steer and ring the child's doorbell. The
# steer carries the same from-firstmate fire-and-forget carrier fm-send uses
# for a secondmate (marker, then delivery=<16-hex-id>, then the text), so the
# mate reads it as a parent request that expects no reply, never as captain
# intervention. The worker's ordinary wake-handling turn drains its own home's
# wake queue; this parent never rewrites that foreign queue. 0 iff the ring
# call returned 0.
secondmate_ring_to_drain() {  # <task> <window>
  local task=$1 w=$2 rec backend delivery_id
  backend=$(window_backend "$w")
  delivery_id=$(LC_ALL=C od -An -v -tx1 -N 8 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
  case "$delivery_id" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#delivery_id}" -eq 16 ] || return 1
  rec=$(fm_task_inbox_write "$STATE" "$task" \
    "${FM_FROMFIRST_MARK}delivery=${delivery_id} Drain pending rows in this home's wake queue, then resume idle supervision." \
    fire-and-forget) || return 1
  fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")"
}

# Surface one durable parent check when the foreign queue's drain position has
# not moved for the bounded interval. The progress marker records that position
# as the same epoch-sequence row identity the stall receipts use, so the timer
# restarts whenever a different row becomes the oldest actionable one - as the
# mate drains, and as a queue reprovisioned under the same task id starts its
# own generation of rows at whatever sequence it restarts, and neither is a
# continued no-progress episode; row creation time belongs to that identity but
# never to the interval. A moved position ends an alerted episode and starts a
# new observation interval, so a newly-oldest row cannot alert immediately while
# a later genuine freeze remains visible. A mate demonstrably inside an active
# turn defers its escalation, but only while this same interval is under
# BUSY_TURN_MAX_SECS, so a turn that never ends cannot hide a frozen queue.
# Idle-ring eligibility and parent alarm policy are owned by
# docs/architecture.md "Event-driven supervision"; secondmate_idle_ring_safe enforces the
# no-draft boundary before any drain steer.
# Receipts close the append-before-marker crash window without changing the
# foreign queue.
secondmate_wake_stall_tick() {
  local threshold=$SECONDMATE_WAKE_STALL_SECS
  local meta task kind remote_host home plan commit_res w
  local SM_ACTION='' SM_ROW_KEY='' SM_IDLE='' SM_REASON=''
  local first_reason=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    watcher_beat
    fm_meta_get_to kind "$meta" kind
    [ "$kind" = secondmate ] || continue
    fm_meta_get_to remote_host "$meta" remote_host
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    fm_meta_get_to home "$meta" home
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    SM_ACTION='' SM_ROW_KEY='' SM_IDLE=0 SM_REASON=''
    plan=$(_fm_wake_store timers secondmate-stall-eval --state "$STATE" \
      --foreign-state "$home/state" --task "$task" --phase plan --threshold "$threshold" --sh 2>/dev/null) || return 1
    eval "$plan"
    case "$SM_ACTION" in
      probe_ring_or_escalate|probe_escalate) ;;
      *) continue ;;
    esac
    w=$(fm_backend_target_of_meta "$meta")
    ! secondmate_in_active_turn "$w" "${SM_IDLE:-0}" || continue
    if [ "$SM_ACTION" = probe_ring_or_escalate ] && secondmate_idle_ring_safe "$w"; then
      if secondmate_ring_to_drain "$task" "$w"; then
        _fm_wake_store timers secondmate-stall-eval --state "$STATE" \
          --task "$task" --phase commit --row-key "$SM_ROW_KEY" --outcome ringed >/dev/null || return 1
        continue
      fi
    fi
    commit_res=$(_fm_wake_store timers secondmate-stall-eval --state "$STATE" \
      --task "$task" --phase commit --row-key "$SM_ROW_KEY" --outcome escalate --sh 2>/dev/null) || return 1
    SM_REASON=''
    eval "$commit_res"
    [ -z "$SM_REASON" ] || [ -n "$first_reason" ] || first_reason=$SM_REASON
  done
  [ -z "$first_reason" ] || wake "$first_reason"
  return 0
}

secondmate_liveness_tick() {
  [ "$(kv_age secondmate_liveness_tick)" -ge "$SECONDMATE_LIVENESS_SECS" ] || return 0
  kv_touch secondmate_liveness_tick || return 1
  local now meta id kind bound_key bound_val
  local attempts notify_key reason queued err first_reason='' failed=0
  fm_epoch_seconds_to now
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    watcher_beat
    kind=$(fm_meta_get "$meta" kind 2>/dev/null || true)
    [ "$kind" = secondmate ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    fm_secondmate_liveness_lock "$id" || continue
    fm_secondmate_liveness_probe "$meta" "$id" poll
    bound_key="secondmate_relaunch_bound:$id"
    bound_val=$(kv_get "$bound_key" || true)
    reason='' notify_key='' err=''
    case "$FM_SM_LIVE_STATUS" in
      relaunchable)
        if [ -n "$bound_val" ]; then
          :
        elif ! attempts=$(fm_secondmate_liveness_recent_attempts "$id" "$SECONDMATE_LIVENESS_WINDOW_SECS"); then
          err="relaunch ledger is unreadable; endpoint left $FM_SM_LIVE_STATE"
        elif [ "$attempts" -ge "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" ]; then
          if kv_set "$bound_key" "$now"$'\t'"$FM_SM_LIVE_STATE"; then
            reason="check: secondmate $id auto-relaunch paused after $SECONDMATE_LIVENESS_MAX_ATTEMPTS attempts in ${SECONDMATE_LIVENESS_WINDOW_SECS}s; endpoint still $FM_SM_LIVE_STATE - relaunch it manually or retire the route"
            notify_key="secondmate-relaunch-bound-$id"
          else
            err="relaunch park marker could not be written; endpoint left $FM_SM_LIVE_STATE"
          fi
        elif fm_secondmate_liveness_relaunch "$meta" "$id" "$SECONDMATE_LIVENESS_TIMEOUT"; then
          reason="check: secondmate $id auto-relaunched after $FM_SM_LIVE_CAUSE ($FM_SM_LIVE_WHERE)"
          notify_key="secondmate-relaunch-$id-$now"
        elif [ "$FM_SM_LIVE_POLICY_REFUSED" = 1 ]; then
          [ -z "$FM_SM_LIVE_WAKE" ] || [ -n "$first_reason" ] || first_reason=$FM_SM_LIVE_WAKE
        elif [ "$FM_SM_LIVE_STATUS" = skipped ]; then
          err=$FM_SM_LIVE_REASON
        else
          reason="check: secondmate $id auto-relaunch failed after $FM_SM_LIVE_CAUSE: $(fm_sm_live_first_line "$FM_SM_LIVE_OUT")"
          notify_key="secondmate-relaunch-failed-$id-$now"
        fi
        ;;
      alive)
        if [ -n "$bound_val" ]; then
          if ! fm_secondmate_liveness_ledger_add "$id" rearmed; then
            err="relaunch ledger is unwritable; auto-relaunch stays paused"
          else
            kv_del "$bound_key"
            triage_log "secondmate $id live again; auto-relaunch pause cleared"
          fi
        fi
        ;;
      skipped)
        triage_log "secondmate $id liveness: $FM_SM_LIVE_REASON"
        ;;
    esac
    if [ -n "$reason" ]; then
      queued=$(fm_wake_queued_keys check)
      if printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1 \
        || fm_wake_append check "$notify_key" "$reason"; then
        [ -n "$first_reason" ] || first_reason=$reason
      else
        err="check wake row could not be queued: $reason"
      fi
    fi
    fm_secondmate_liveness_unlock "$id"
    if [ -n "$err" ]; then
      echo "watcher: secondmate $id liveness: $err" >&2
      triage_log "secondmate $id liveness error: $err" || true
      failed=1
    fi
  done
  [ -z "$first_reason" ] || wake "$first_reason"
  [ "$failed" -eq 0 ]
}

# Consecutive wedge-escalation count for a window past FM_WEDGE_DEMAND_INSPECT_COUNT
# (default 3): a pane that keeps re-wedging on the SAME stale hash - each
# escalation gets absorbed again as "still validating" one poll later, since the
# hash never changes - can otherwise repeat forever with no signal that this is
# no longer a one-off. At the threshold, wedge_timer_check appends a
# "demand-deep-inspection" marker to the wake payload so the wake reason itself
# (not just repetition the supervisor has to notice on its own) forces a closer
# look instead of another routine supervision resume. Reset wherever a window's
# pane/hash state resets to genuinely active (see the two rm-on-reset call sites
# below).
FM_WEDGE_DEMAND_INSPECT_COUNT=${FM_WEDGE_DEMAND_INSPECT_COUNT:-3}

# Preserve a fired deadline phase within its episode: an undated restatement or
# periodic recheck must not re-arm the expedited deadline wake.
resurface_scope() {  # <stored-scope> <scope>
  local stored=$1 scope=$2
  case "$scope" in
    declared:*)
      if [ "$stored" = "$scope:due" ]; then
        scope="$scope:due"
      fi
      ;;
  esac
  printf '%s' "$scope"
}

resurface_absorbed_db() {  # <win> <writing|waiting|paused> <key> <task> <age> <reason> [scope] [min-age]
  local win=$1 kind=$2 key=$3 task=$4 age=$5 reason=$6 scope=${7-} min_age=${8:-$PAUSE_RESURFACE_SECS}
  local stored_scope='' at='' now_ts payload=''
  _wt_load_key "$key" || return 1
  case "$kind" in
    writing) stored_scope=''; at=$WT_WRITING_RESURFACED_AT ;;
    waiting) stored_scope=$WT_WAITING_RESURFACED_SCOPE; at=$WT_WAITING_RESURFACED_AT ;;
    paused)  stored_scope=$WT_PAUSED_RESURFACED_SCOPE; at=$WT_PAUSED_RESURFACED_AT ;;
    *) return 1 ;;
  esac
  scope=$(resurface_scope "$stored_scope" "$scope")
  fm_epoch_seconds_to now_ts
  if [ -z "$at" ]; then
    [ "$age" -ge "$min_age" ] || return 0
  elif [ -z "$scope" ] || [ "$stored_scope" = "$scope" ]; then
    [ "$((now_ts - at))" -ge "$PAUSE_RESURFACE_SECS" ] || return 0
  fi
  fm_wake_append stale "$win" "$reason" || exit 1
  case "$kind" in
    writing)
      payload="{\"writing_resurfaced_at\": $now_ts}"
      WT_WRITING_RESURFACED_AT=$now_ts
      ;;
    waiting)
      payload=$(python3 -c 'import json,sys; print(json.dumps({"waiting_resurfaced_scope": sys.argv[1], "waiting_resurfaced_at": int(sys.argv[2])}))' "$scope" "$now_ts")
      WT_WAITING_RESURFACED_SCOPE=$scope
      WT_WAITING_RESURFACED_AT=$now_ts
      ;;
    paused)
      payload=$(python3 -c 'import json,sys; print(json.dumps({"paused_resurfaced_scope": sys.argv[1], "paused_resurfaced_at": int(sys.argv[2])}))' "$scope" "$now_ts")
      WT_PAUSED_RESURFACED_SCOPE=$scope
      WT_PAUSED_RESURFACED_AT=$now_ts
      ;;
  esac
  wt_mark "$key" "$task" "$payload"
  wake "$reason"
}

wedge_defer_writing() {  # <window> <unused-since> <triage-label> <idle-age> [writing|unknown]
  local win=$1 label=$3 age=$4 evidence=${5:-writing} key task wsf wage reason note now_ts
  key=$(window_key "$win")
  task=$(window_to_task "$win" "$STATE")
  _wt_load_key "$key" || true
  fm_epoch_seconds_to now_ts
  wsf=$WT_WRITING_SINCE
  if [ -z "$wsf" ]; then
    wsf=$now_ts
    WT_WRITING_SINCE=$now_ts
    wt_mark "$key" "$task" "{\"writing_since\": $now_ts, \"stale_since\": $now_ts}"
  else
    wt_mark "$key" "$task" "{\"stale_since\": $now_ts}"
  fi
  WT_STALE_SINCE=$now_ts
  wage=$((now_ts - wsf))
  [ "$wage" -ge 0 ] || wage=0
  if [ "$evidence" = unknown ]; then
    reason="stale: $win (idle ${age}s, worktree write probe could not finish for ${wage}s, unknown not a wedge verdict, rechecked on a long cadence; confirm the worktree is readable)"
    note="the worktree write probe did not finish"
  else
    reason="stale: $win (idle ${age}s, writing its worktree for ${wage}s, rechecked on a long cadence not a wedge; confirm the writes are real progress)"
    note="worktree written since the idle window opened"
  fi
  resurface_absorbed_db "$win" writing "$key" "$task" "$wage" "$reason"
  triage_log "absorbed $label ($note, idle ${age}s): $win"
}

wait_record() {  # <kind> <subject> <whom> <action> <age-record>
  printf '%s\037%s\037%s\037%s\037%s' "$1" "$2" "$3" "$4" "$5"
}

wedge_wait_evidence() {  # <task> -> one wait_record on stdout
  local task=$1 last until statusf run
  [ -n "$task" ] || return 1
  statusf="$STATE/$task.status"
  last=$(status_declared_wait_line "$statusf")
  if status_is_captain_held "$last"; then
    wait_record 'captain-held' 'awaiting the captain - verified hold transfer' \
      captain 'answer the held decision or release the hold' "$statusf"
    return 0
  fi
  if status_is_paused "$last"; then
    if until=$(status_paused_until "$last"); then
      [ "$(date +%s)" -lt "$until" ] || return 1
    fi
    wait_record 'declared wait' 'awaiting external' \
      external 'confirm the wait still holds' "$statusf"
    return 0
  fi
  [ -e "$CONFIG/wedge-defer-parked-gate" ] || return 1
  if status_has_open_needs_decision "$statusf" \
    && run=$(crew_gate_awaits_human_decision "$task") \
    && status_has_open_needs_decision "$statusf" "$run"; then
    wait_record 'verified wait at a parked gate' "awaiting firstmate's ask-user decision" \
      supervisor "decide the gate's ask-user finding and relay the decision to the crewmate" ''
    return 0
  fi
  return 1
}

wedge_defer_wait() {  # <window> <unused-since> <triage-label> <idle-age> <wait-record>
  local win=$1 label=$3 age=$4 record=$5
  local kind subject whom action anchor key task mtime wage min_age waited us ok now_ts
  us=$(printf '\037')
  IFS=$us read -r kind subject whom action anchor <<EOF
$record
EOF
  ok=1
  case "$whom" in
    captain|supervisor|external) ;;
    *) ok=0 ;;
  esac
  case "$anchor" in
    *"$us"*) ok=0 ;;
  esac
  if [ -z "$kind" ] || [ -z "$subject" ] || [ -z "$action" ]; then ok=0; fi
  if [ "$ok" -eq 0 ]; then
    triage_log "refused a malformed wait record for $label: $win"
    return 1
  fi
  key=$(window_key "$win")
  if [ "$whom" = captain ] && away_record_present; then
    triage_log "absorbed $label ($kind, never rechecked while the away-posture record exists): $win"
    return 0
  fi
  task=$(window_to_task "$win" "$STATE")
  fm_epoch_seconds_to now_ts
  mtime=''
  [ -n "$anchor" ] && mtime=$(stat_mtime "$anchor")
  case "$mtime" in
    ''|*[!0-9]*)
      wage=$age; min_age=0; waited=''
      ;;
    *)
      wage=$(( now_ts - mtime ))
      [ "$wage" -ge 0 ] || wage=0
      min_age=$PAUSE_RESURFACE_SECS; waited=", waiting ${wage}s"
      ;;
  esac
  wt_mark "$key" "$task" "{\"writing_since\": null, \"writing_resurfaced_at\": null, \"stale_since\": $now_ts}"
  WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''; WT_STALE_SINCE=$now_ts
  resurface_absorbed_db "$win" waiting "$key" "$task" "$wage" \
    "stale: $win (idle ${age}s${waited} - $kind, $subject, rechecked on a long cadence not a wedge; $action)" \
    '' "$min_age"
  triage_log "absorbed $label ($kind explains the quiet, idle ${age}s): $win"
  return 0
}

clear_write_tracking() {  # <window-key> [task]
  local key=$1 task=${2:-}
  _wt_load_key "$key" || true
  [ -n "$WT_WRITING_SINCE" ] || [ -n "$WT_WRITING_RESURFACED_AT" ] || return 0
  wt_mark "$key" "$task" '{"writing_since": null, "writing_resurfaced_at": null}'
  WT_WRITING_SINCE=''
  WT_WRITING_RESURFACED_AT=''
}

wedge_dead_record() {  # <window> <unused-since> <triage-label> <idle-age> <pane-hash> <task>
  local win=$1 label=$3 age=$4 hash=$5 task=$6 key agent_state detail reason gen id now_ts payload
  key=$(window_key "$win")
  _wt_load_key "$key" || true
  agent_state=$(fm_backend_agent_state "$(window_backend "$win")" "$win" 2>/dev/null) || agent_state=unreadable
  case "$agent_state" in
    dead) detail='the endpoint is still there with no agent running in it' ;;
    missing) detail='the recorded endpoint is gone' ;;
    *)
      if [ -n "$WT_DEAD_REPORTED" ]; then
        wt_mark "$key" "$task" '{"dead_reported": null}'
        WT_DEAD_REPORTED=''
      fi
      return 1
      ;;
  esac
  fm_epoch_seconds_to now_ts
  id=$hash
  if gen=$(fm_busy_current_gen "$STATE" "$task"); then
    id=$gen
  fi
  if [ "$WT_DEAD_REPORTED" = "$agent_state $id" ]; then
    wt_mark "$key" "$task" "{\"stale_since\": $now_ts}"
    WT_STALE_SINCE=$now_ts
    triage_log "absorbed $label (agent $agent_state, already reported once, idle ${age}s): $win"
    return 0
  fi
  reason="stale: $win (idle ${age}s, agent $agent_state - $detail, so this is not a wedge; reported once and not re-escalated while it stays that way - reconcile this record, and check for unlanded work before any cleanup)"
  fm_wake_append stale "$win" "$reason" || exit 1
  payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_since": int(sys.argv[1]), "dead_reported": sys.argv[2], "writing_since": None, "writing_resurfaced_at": None}))' "$now_ts" "$agent_state $id")
  wt_mark "$key" "$task" "$payload"
  WT_STALE_SINCE=$now_ts; WT_DEAD_REPORTED="$agent_state $id"
  WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  wake "$reason"
}

wedge_timer_check() {  # <window> <unused-since> <triage-label> <unused-esc> <task> <pane-hash>
  local win=$1 label=$3 task=$5 hash=$6 key since age n reason evidence probe now_ts
  key=$(window_key "$win")
  _wt_load_key "$key" || true
  since=$WT_STALE_SINCE
  case "$since" in
    ''|*[!0-9]*)
      fm_epoch_seconds_to now_ts
      wt_mark "$key" "$task" "{\"stale_since\": $now_ts, \"writing_since\": null, \"writing_resurfaced_at\": null}"
      WT_STALE_SINCE=$now_ts; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
      triage_log "absorbed $label timer reset: $win"
      ;;
    *)
      fm_epoch_seconds_to now_ts
      age=$(( now_ts - since ))
      if [ "$age" -ge "$STALE_ESCALATE_SECS" ]; then
        if evidence=$(wedge_wait_evidence "$task") &&
           wedge_defer_wait "$win" "" "$label" "$age" "$evidence"; then
          return 0
        fi
        probe=0
        crew_worktree_written_since "$task" "$STATE" "$since" || probe=$?
        if [ "$probe" -eq 0 ]; then
          wedge_defer_writing "$win" "" "$label" "$age"
          return 0
        fi
        if wedge_dead_record "$win" "" "$label" "$age" "$hash" "$task"; then
          return 0
        fi
        if [ "$probe" -eq 2 ]; then
          wedge_defer_writing "$win" "" "$label" "$age" unknown
          return 0
        fi
        n=$(( ${WT_WEDGE_ESCALATIONS:-0} + 1 ))
        reason="stale: $win (idle ${age}s, possible wedge, escalation $n)"
        if [ "$n" -ge "$FM_WEDGE_DEMAND_INSPECT_COUNT" ]; then
          reason="stale: $win (idle ${age}s, possible wedge, escalation $n, demand-deep-inspection: same pane has wedge-escalated $n times in a row - do not re-absorb on the run-step/pane state alone)"
        fi
        fm_wake_append stale "$win" "$reason" || exit 1
        wt_mark "$key" "$task" "{\"wedge_escalations\": $n, \"stale_since\": null, \"writing_since\": null, \"writing_resurfaced_at\": null}"
        WT_WEDGE_ESCALATIONS=$n; WT_STALE_SINCE=''; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
        wake "$reason"
      fi
      ;;
  esac
}

busy_turn_over_age() {  # <task>
  local task=$1 f progress
  f="$STATE/$task.turn-ended"
  [ -e "$f" ] || f="$STATE/$task.meta"
  progress="$STATE/$task.progress"
  if [ -f "$progress" ] && [ "$progress" -nt "$f" ]; then f="$progress"; fi
  [ "$(age_of "$f")" -ge "$BUSY_TURN_MAX_SECS" ]
}

handle_paused_stale() {  # <window> <task> <hash>
  local win=$1 task=$2 h=$3 key statusf mtime age detail reason declaration last until now min_age payload eff_scope
  key=$(window_key "$win")
  _wt_load_key "$key" || true
  payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1], "paused_flag": 1, "stale_since": None, "wedge_escalations": 0, "writing_since": None, "writing_resurfaced_at": None}))' "$h")
  wt_mark "$key" "$task" "$payload"
  WT_STALE_MARKER=$h; WT_PAUSED_FLAG=1; WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0
  WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  statusf="$STATE/$task.status"
  mtime=$(stat_mtime "$statusf")
  fm_epoch_seconds_to now
  case "$mtime" in ''|*[!0-9]*) mtime=$now ;; esac
  age=$(( now - mtime ))
  last=$(status_declared_wait_line "$statusf")
  min_age=$PAUSE_RESURFACE_SECS
  declaration=$(declared_wait_scope "$statusf")
  eff_scope=$(resurface_scope "$WT_PAUSED_RESURFACED_SCOPE" "$declaration")
  if [ -n "$WT_PAUSED_RESURFACED_AT" ] && { [ "$eff_scope" = "$declaration" ] || [ "$eff_scope" = "$declaration:due" ]; }; then
    if [ "$WT_PAUSED_RESURFACED_SCOPE" = "$declaration" ] || [ "$WT_PAUSED_RESURFACED_SCOPE" = "$declaration:due" ]; then
      age=$(( now - WT_PAUSED_RESURFACED_AT ))
      [ "$age" -ge 0 ] || age=0
    fi
  fi
  if status_is_captain_held "$last"; then
    if away_record_present; then
      triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $win"
      return 0
    fi
    detail="captain-held, awaiting the captain"
    reason="captain-held ${age}s, awaiting the captain - verified hold transfer, rechecked on a long cadence not a wedge; answer the held decision or release the hold"
  elif until=$(status_paused_until "$last"); then
    if [ "$now" -lt "$until" ] && [ "$age" -lt "$PAUSE_RESURFACE_SECS" ]; then
      triage_log "absorbed stale (paused until $(( until - now ))s from now, declared time not reached): $win"
      return 0
    elif [ "$now" -lt "$until" ]; then
      detail="paused, declared time beyond recheck cadence"
      reason="paused ${age}s, awaiting external - the declared time is beyond the recheck cadence; confirm the wait still holds"
    else
      detail="paused, declared time reached"
      reason="paused ${age}s, awaiting external - the declared clearing time has passed, rechecked on a long cadence not a wedge; confirm the wait cleared"
      declaration="$declaration:due"
      min_age=0
    fi
  else
    detail="paused, awaiting external"
    reason="paused ${age}s, awaiting external - declared pause, rechecked on a long cadence not a wedge; confirm the wait still holds"
  fi
  resurface_absorbed_db "$win" paused "$key" "$task" "$age" "stale: $win ($reason)" "$declaration" "$min_age"
  triage_log "absorbed stale ($detail, age ${age}s): $win"
}

busy_turn_bound_check() {  # <window> <task> <hash> <unused-since> <unused-esc>
  local win=$1 task=$2 h=$3 key statusf declared payload
  statusf="$STATE/$task.status"
  if status_is_paused_or_captain_held "$(status_declared_wait_line "$statusf")"; then
    if afk_present; then
      key=$(window_key "$win")
      _wt_load_key "$key" || true
      declared=$(declared_wait_scope "$statusf")
      if captain_held_silenced "$(status_declared_wait_line "$statusf")"; then
        payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1], "stale_since": None, "wedge_escalations": 0, "writing_since": None, "writing_resurfaced_at": None}))' "$declared")
        wt_mark "$key" "$task" "$payload"
        WT_STALE_MARKER=$declared; WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0
        WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
        triage_log "absorbed busy over-age pane (captain-held, never rechecked while the away-posture record exists): $win"
        return 0
      fi
      if [ "$WT_STALE_MARKER" != "$declared" ]; then
        fm_wake_append stale "$win" "stale: $win" || exit 1
        payload=$(python3 -c 'import json,sys; print(json.dumps({"stale_marker": sys.argv[1], "stale_since": None, "wedge_escalations": 0, "writing_since": None, "writing_resurfaced_at": None}))' "$declared")
        wt_mark "$key" "$task" "$payload"
        WT_STALE_MARKER=$declared; WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0
        WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
        wake "stale: $win"
      else
        wt_mark "$key" "$task" '{"stale_since": null, "wedge_escalations": 0, "writing_since": null, "writing_resurfaced_at": null}'
        WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
      fi
      return 0
    fi
    handle_paused_stale "$win" "$task" "$h"
    return 0
  fi
  wedge_timer_check "$win" "" "busy (no completed turn)" "" "$task" "$h"
  return 1
}

clear_pause_state() {  # <window-key> [task]
  local key=$1 task=${2:-}
  _wt_load_key "$key" || true
  if [ "$WT_PAUSED_FLAG" -ne 0 ] || [ -n "$WT_PAUSED_RECHECKED_AT" ] \
    || [ -n "$WT_PAUSED_RESURFACED_SCOPE" ] || [ -n "$WT_PAUSED_RESURFACED_AT" ]; then
    wt_mark "$key" "$task" '{"paused_flag": 0, "paused_rechecked_at": null, "paused_resurfaced_scope": null, "paused_resurfaced_at": null}'
    WT_PAUSED_FLAG=0; WT_PAUSED_RECHECKED_AT=''; WT_PAUSED_RESURFACED_SCOPE=''; WT_PAUSED_RESURFACED_AT=''
  fi
}

clear_stale_hash_tracking() {  # <window-key> [task]
  local key=$1 task=${2:-}
  _wt_load_key "$key" || true
  if [ -n "$WT_STALE_MARKER" ] || [ -n "$WT_STALE_SINCE" ] || [ "${WT_WEDGE_ESCALATIONS:-0}" -ne 0 ] \
    || [ -n "$WT_WRITING_SINCE" ] || [ -n "$WT_WRITING_RESURFACED_AT" ] \
    || [ -n "$WT_WAITING_RESURFACED_SCOPE" ] || [ -n "$WT_WAITING_RESURFACED_AT" ]; then
    wt_mark "$key" "$task" '{"stale_marker": "", "stale_since": null, "wedge_escalations": 0, "writing_since": null, "writing_resurfaced_at": null, "waiting_resurfaced_scope": null, "waiting_resurfaced_at": null}'
    WT_STALE_MARKER=''; WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0
    WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
    WT_WAITING_RESURFACED_SCOPE=''; WT_WAITING_RESURFACED_AT=''
  fi
}

clear_pause_tracking() {  # <window-key> [task]
  local key=$1 task=${2:-}
  _wt_load_key "$key" || true
  if [ -n "$WT_STALE_MARKER" ] || [ -n "$WT_STALE_SINCE" ] || [ "${WT_WEDGE_ESCALATIONS:-0}" -ne 0 ] \
    || [ -n "$WT_WRITING_SINCE" ] || [ -n "$WT_WRITING_RESURFACED_AT" ] \
    || [ -n "$WT_WAITING_RESURFACED_SCOPE" ] || [ -n "$WT_WAITING_RESURFACED_AT" ] \
    || [ "$WT_PAUSED_FLAG" -ne 0 ] || [ -n "$WT_PAUSED_RECHECKED_AT" ] \
    || [ -n "$WT_PAUSED_RESURFACED_SCOPE" ] || [ -n "$WT_PAUSED_RESURFACED_AT" ]; then
    wt_mark "$key" "$task" '{"stale_marker": "", "stale_since": null, "wedge_escalations": 0, "writing_since": null, "writing_resurfaced_at": null, "waiting_resurfaced_scope": null, "waiting_resurfaced_at": null, "paused_flag": 0, "paused_rechecked_at": null, "paused_resurfaced_scope": null, "paused_resurfaced_at": null}'
    WT_STALE_MARKER=''; WT_STALE_SINCE=''; WT_WEDGE_ESCALATIONS=0
    WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
    WT_WAITING_RESURFACED_SCOPE=''; WT_WAITING_RESURFACED_AT=''
    WT_PAUSED_FLAG=0; WT_PAUSED_RECHECKED_AT=''
    WT_PAUSED_RESURFACED_SCOPE=''; WT_PAUSED_RESURFACED_AT=''
  fi
}

pause_state_class() {  # <window> <task>
  local win=$1 task=$2 key last class agent_alive kind now_ts
  key=$(window_key "$win")
  last=$(status_declared_wait_line "$STATE/$task.status")
  _wt_load_key "$key" force || true
  if ! status_is_paused_or_captain_held "$last"; then
    [ -z "$WT_PAUSED_RECHECKED_AT" ] || wt_mark "$key" "$task" '{"paused_rechecked_at": null}'
    crew_absorb_class "$task"
    return
  fi
  kind=$(window_kind "$win")
  fm_epoch_seconds_to now_ts
  if [ "$WT_PAUSED_FLAG" -eq 1 ] && [ -n "$WT_PAUSED_RECHECKED_AT" ] \
    && [ "$((now_ts - WT_PAUSED_RECHECKED_AT))" -lt "$STALE_ESCALATE_SECS" ]; then
    if [ "$kind" != secondmate ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
      if [ "$agent_alive" != dead ]; then
        [ -z "$WT_PAUSED_RECHECKED_AT" ] || wt_mark "$key" "$task" '{"paused_rechecked_at": null}'
        printf 'none'
        return
      fi
    fi
    printf 'paused'
    return
  fi
  class=$(crew_absorb_class "$task")
  if [ "$class" = working ]; then
    [ -z "$WT_PAUSED_RECHECKED_AT" ] || wt_mark "$key" "$task" '{"paused_rechecked_at": null}'
    printf 'working'
    return
  fi
  if [ "$kind" != secondmate ]; then
    agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    if [ "$agent_alive" != dead ]; then
      [ -z "$WT_PAUSED_RECHECKED_AT" ] || wt_mark "$key" "$task" '{"paused_rechecked_at": null}'
      printf 'none'
      return
    fi
  fi
  [ "$class" = none ] && class=paused
  case "$class" in
    paused) wt_mark "$key" "$task" "{\"paused_rechecked_at\": $now_ts}" ;;
    *) [ -z "$WT_PAUSED_RECHECKED_AT" ] || wt_mark "$key" "$task" '{"paused_rechecked_at": null}' ;;
  esac
  printf '%s' "$class"
}

# The two records of one ordinary crew wait, and why its stale alarm reads both.
#
# status_is_paused_or_captain_held reads the status LINE a worker wrote, which is
# the only record when the worker itself is waiting. It is not the only record
# there is: once firstmate hands work to the captain, the wait is written into the
# BACKLOG by bin/fm-captain-hold.sh, and the worker's last line stays whatever it
# was - routinely `done` after a PR delivery, which no line predicate can
# read as a wait. An alarm bounded only by the line therefore re-fires for the
# captain's whole thinking time, on exactly the work they already have in hand.
#
# `open` is that record's own read-only predicate and owns its semantics: exit 0
# still an open captain call, 1 not, 2 could not be established. Only a 0 bounds
# an alarm here, so an unreadable backlog, an incompatible or absent tasks-axi,
# and a row this home does not carry all keep alarming exactly as they do today -
# a wait this watcher cannot prove is not a wait.
#
# The read costs one subprocess and runs only where the watcher is about to
# alarm, so at most once per distinct stale hash per window, beside the crew-state
# read the same paths already pay. The secondmate stale gate deliberately runs
# before this bound and admits only status-declared waits: a backlog-only hold
# whose mate still says `working:` or `done:` does not reach this read. Reaching
# it would put backlog reads into windows deliberately skipped on ordinary polls.
STALE_WAIT_DECLARATION=

CAPTAIN_CALL_IDENTITY=

task_captain_call_open() {  # <task>
  local task=$1
  CAPTAIN_CALL_IDENTITY=
  [ -n "$task" ] || return 1
  CAPTAIN_CALL_IDENTITY=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" \
    open "$task" --identity 2>/dev/null) || return 1
  return 0
}

# Shared scope for declared-wait throttling and daemon handoff. Episode semantics
# are owned by status_declared_wait_identity in bin/fm-classify-lib.sh.
# Fall back to the whole-log signature if identity cannot be read: changed bytes
# can re-alarm more, but cannot inherit an unreadable episode's silence.
declared_wait_scope() {  # <status-file>
  local identity
  identity=$(status_declared_wait_identity "$1") || identity=
  [ -n "$identity" ] || identity=$(fm_wake_signal_sig "$1" || true)
  printf 'declared:%s' "$identity"
}

# The scope the stale re-surface throttle of a declared wait is bound to.
stale_wait_declaration() {  # <task>
  declared_wait_scope "$STATE/$1.status"
}

# The same scope for a captain call, carrying the CALL's own lifecycle identity
# beside the status signature. The status log is not enough on its own: a task
# can be answered with `--release` and held again as a genuinely different call
# without any status append, and binding the throttle to the signature alone let
# the second call inherit the first one's silence and absorbed its first sight.
# That first sight is the one alarm this bound must never swallow - a decision
# waiting on the captain that is never surfaced is invisible, where a delivery
# announced twice is merely noise.
captain_call_declaration() {  # <task> <call-identity>
  printf 'captain-hold:%s:%s' "$2" "$(fm_wake_signal_sig "$STATE/$1.status" || true)"
}

# 0 when <declaration> has already been alarmed for this window inside the
# current PAUSE_RESURFACE_SECS. A pure read: recording an alarm is the caller's,
# so the throttle is never advanced by a sighting it just absorbed.
stale_wait_throttled() {  # <window-key> <declaration>
  local scope now_ts
  _wt_load_key "$1" || return 1
  scope=$(resurface_scope "$WT_PAUSED_RESURFACED_SCOPE" "$2")
  [ -n "$WT_PAUSED_RESURFACED_AT" ] && [ "$WT_PAUSED_RESURFACED_SCOPE" = "$scope" ] || return 1
  fm_epoch_seconds_to now_ts
  [ "$((now_ts - WT_PAUSED_RESURFACED_AT))" -lt "$PAUSE_RESURFACE_SECS" ]
}

stale_wait_record() {  # <window-key> [task]
  local key=$1 task=${2:-} now_ts payload
  [ -n "$STALE_WAIT_DECLARATION" ] || return 0
  _wt_load_key "$key" || true
  STALE_WAIT_DECLARATION=$(resurface_scope "$WT_PAUSED_RESURFACED_SCOPE" "$STALE_WAIT_DECLARATION")
  fm_epoch_seconds_to now_ts
  payload=$(python3 -c 'import json,sys; print(json.dumps({"paused_resurfaced_scope": sys.argv[1], "paused_resurfaced_at": int(sys.argv[2])}))' "$STALE_WAIT_DECLARATION" "$now_ts")
  wt_mark "$key" "$task" "$payload"
  WT_PAUSED_RESURFACED_SCOPE=$STALE_WAIT_DECLARATION
  WT_PAUSED_RESURFACED_AT=$now_ts
}

captain_call_stale_bound() {  # <window-key> <task>
  local key=$1 task=$2
  STALE_WAIT_DECLARATION=
  task_captain_call_open "$task" || return 1
  STALE_WAIT_DECLARATION=$(captain_call_declaration "$task" "$CAPTAIN_CALL_IDENTITY")
  away_record_present && return 0
  stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION"
}

surface_nonterminal_stale() {  # <window> <hash>
  local win=$1 h=$2 key task last declared=1 bounded=1 throttled=1 until now now_ts payload
  key=$(window_key "$win")
  task=$(window_to_task "$win" "$STATE")
  _wt_load_key "$key" || true
  last=$(status_declared_wait_line "$STATE/$task.status")
  STALE_WAIT_DECLARATION=
  if status_is_paused "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if until=$(status_paused_until "$last"); then
      fm_epoch_seconds_to now
      if [ "$now" -lt "$until" ]; then
        handle_paused_stale "$win" "$task" "$h"
        return 0
      else
        STALE_WAIT_DECLARATION="$STALE_WAIT_DECLARATION:due"
        stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
      fi
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif status_is_captain_held "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if captain_held_silenced "$last"; then
      throttled=0
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif captain_call_stale_bound "$key" "$task"; then
    bounded=0
    throttled=0
  elif [ -n "$STALE_WAIT_DECLARATION" ]; then
    bounded=0
  fi
  if [ "$throttled" -ne 0 ]; then
    fm_wake_append stale "$win" "stale: $win" || exit 1
    stale_wait_record "$key" "$task"
  fi
  fm_epoch_seconds_to now_ts
  payload=$(python3 -c 'import json,sys; d={"stale_marker":sys.argv[1],"stale_since":None,"writing_since":None,"writing_resurfaced_at":None}; dec=int(sys.argv[2]); bnd=int(sys.argv[3]); now=int(sys.argv[4]);
if dec == 0:
    d.update({"paused_flag": 1, "paused_rechecked_at": now})
elif bnd == 0:
    d.update({"paused_flag": 0, "paused_rechecked_at": None})
else:
    d.update({"paused_flag": 0, "paused_rechecked_at": None, "paused_resurfaced_scope": None, "paused_resurfaced_at": None})
print(json.dumps(d))' "$h" "$declared" "$bounded" "$now_ts")
  wt_mark "$key" "$task" "$payload"
  WT_STALE_MARKER=$h; WT_STALE_SINCE=''; WT_WRITING_SINCE=''; WT_WRITING_RESURFACED_AT=''
  if [ "$declared" -eq 0 ]; then
    WT_PAUSED_FLAG=1; WT_PAUSED_RECHECKED_AT=$now_ts
  elif [ "$bounded" -eq 0 ]; then
    WT_PAUSED_FLAG=0; WT_PAUSED_RECHECKED_AT=''
  else
    WT_PAUSED_FLAG=0; WT_PAUSED_RECHECKED_AT=''; WT_PAUSED_RESURFACED_SCOPE=''; WT_PAUSED_RESURFACED_AT=''
  fi
  if [ "$throttled" -eq 0 ]; then
    triage_log "absorbed non-terminal stale (declared wait or open captain call already re-surfaced this window): $win"
    return 0
  fi
  wake "stale: $win"
}

# Check and heartbeat cadence must survive actionable exits and restarts: the
# watcher may be relaunched before in-memory counters reach their threshold on a
# busy fleet. Persist the schedule as file mtimes instead.
age_of() {  # seconds since file mtime; "due immediately" if missing
  local f=$1 m now
  m=$(stat_mtime "$f") || { echo 999999; return; }
  fm_epoch_seconds_to now
  [ "$m" -le "$now" ] || { echo 999999; return; }
  echo $(( now - m ))
}

# Layer 2 + 3 signal scan: status files and turn-end markers.
# Each file is compared against its persisted reported signature in .seen-* rather
# than mtime-vs-a-startup-touch, so signals that land while no watcher is running
# are caught by the next one and same-second writes cannot slip through a strict
# -nt comparison.
# Status signatures include observable file and readability state, while turn-end
# markers retain their size-and-mtime signature.
# A status file is asked the wider wake question instead, so it also stays quiet
# when the only bytes it grew past the classified offset are this home's own
# bookkeeping appends; fm_wake_signal_seen_current (bin/fm-wake-lib.sh) owns that
# rule and every other signature change still reads as unreported.
# Prints one "<seen-file>\t<sig>\t<file>" line per changed file. Each status log's
# cursors first apply the device-only remount adoption rule inside
# bin/fm_supervision_store.py.
# The caller records new reported state only after surfacing or intentional absorption,
# and commits a status classification position only after a successful span read.
scan_signals() {
  local exclude task sig f _seen_off _rep_m _s_found=0 _s_p
  for _s_p in "$STATE"/*.status "$STATE"/*.turn-ended; do
    { [ -e "$_s_p" ] || [ -L "$_s_p" ]; } && { _s_found=1; break; }
  done
  [ "$_s_found" -eq 1 ] || return 0
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  while IFS=$'\t' read -r task sig f _seen_off _rep_m; do
    [ -n "$f" ] || continue
    printf '%s\t%s\t%s\n' "$task" "$sig" "$f"
  done < <(_fm_wake_store status scan-signals --state "$STATE" --consumer watcher --exclude "$exclude" --tsv 2>/dev/null)
  return 0
}

procevent_surfaced_key() {  # <queue-key>
  printf 'seen_procevent:%s' "$(printf '%s' "$1" | LC_ALL=C od -An -tx1 | tr -d ' \n')"
}

procevent_surface_after_output() {
  local output_status=$1 key mkey payload
  if [ "$output_status" -eq 0 ] && [ -n "${PROCEVENT_SURFACED:-}" ]; then
    payload=$(FM_PE_KEYS="$PROCEVENT_SURFACED" python3 -c '
import json, os
d = {}
for k in os.environ.get("FM_PE_KEYS", "").split():
    hx = k.encode("utf-8", "surrogateescape").hex()
    d["seen_procevent:" + hx] = "1"
print(json.dumps(d))
' 2>/dev/null) || return 1
    _fm_wake_store timers kv-set-batch --state "$STATE" "$payload" >/dev/null || return 1
  fi
  return 0
}

procevent_surface_queued() {
  local queued_keys key mkey reason captured="" stranded="" unstarted="" seen_json
  local -a pe_keys=() kv_keys=()
  PROCEVENT_SURFACED=
  signal_phase_flush
  queued_keys=$(fm_wake_queued_keys check 2>/dev/null || true)
  [ -n "$queued_keys" ] || return 0
  while IFS= read -r key; do
    case "$key" in procevent:*) ;; *) continue ;; esac
    mkey=$(procevent_surfaced_key "$key")
    pe_keys+=("$key")
    kv_keys+=("$mkey")
  done <<EOF
$queued_keys
EOF
  [ "${#pe_keys[@]}" -gt 0 ] || return 0
  seen_json=$(_fm_wake_store timers kv-get-batch --readonly --state "$STATE" "${kv_keys[@]}" 2>/dev/null || echo '{}')
  PROCEVENT_SURFACED=$(printf '%s' "$seen_json" | python3 -c '
import json, sys
seen = json.loads(sys.stdin.read() or "{}")
out = []
for kv in sys.argv[1:]:
    if seen.get(kv) is None:
        hx = kv[len("seen_procevent:"):]
        out.append(bytes.fromhex(hx).decode("utf-8", "surrogateescape"))
print(" ".join(out))
' "${kv_keys[@]}")
  [ -n "$PROCEVENT_SURFACED" ] || return 0
  for key in $PROCEVENT_SURFACED; do
    case "$key" in
      procevent:*:stranded:*) stranded="$stranded $key" ;;
      procevent:*:launch-failed:*) unstarted="$unstarted $key" ;;
      *) captured="$captured $key" ;;
    esac
  done
  reason="check:"
  [ -z "$captured" ] || reason="$reason process-event result captured:$captured"
  if [ -n "$stranded" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source stranded:$stranded"
  fi
  if [ -n "$unstarted" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source failed to start:$unstarted"
  fi
  # shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
  FM_WAKE_POST_OUTPUT_ACTION=procevent_surface_after_output
  wake "$reason"
}

# Without a POSIX python3 there is no owner bridge: the check runs directly, as
# fm_progress_check degrades, rather than not at all.
run_check_process() {
  local c=$1
  shift
  if ! fm_posix_python; then
    eval "exec $FM_CHECK_OWNER_FD<&-"
    exec bash "$c" "$@"
  fi
  exec python3 "$SCRIPT_DIR/fm-check-run.py" "$FM_CHECK_OWNER_FD" -- bash "$c" "$@"
}

run_check() {
  run_check_capture "$(basename "$1" .check.sh)" "$@" || return $?
  printf '%s' "$FM_CHECK_RESULT"
}

FM_ACTIVE_CHECK_PID=
FM_ACTIVE_CHECK_PGID=
FM_ACTIVE_CHECK_GRACE=0
FM_ACTIVE_CHECK_OWNED=
FM_CHECK_OUTPUT=
FM_CHECK_RESULT=
FM_CHECK_STATUS=0
FM_CHECK_STOPPED=
FM_CHECK_STOP_NOTICE=
FM_CHECK_SIGNAL_PENDING=
FM_CHECK_WAIT_FD=
FM_CHECK_WAIT_WRITER=
FM_CHECK_WAIT_FIFO=
FM_CHECK_OWNER_FD=
FM_CHECK_OWNER_WRITER=

fm_check_output_cleanup() {
  if [ -n "$FM_CHECK_OWNER_WRITER" ]; then
    eval "exec $FM_CHECK_OWNER_WRITER>&-"
    FM_CHECK_OWNER_WRITER=
  fi
  if [ -n "$FM_CHECK_OWNER_FD" ]; then
    eval "exec $FM_CHECK_OWNER_FD<&-"
    FM_CHECK_OWNER_FD=
  fi
  if [ -n "$FM_CHECK_WAIT_FD" ]; then
    eval "exec $FM_CHECK_WAIT_FD<&-"
    FM_CHECK_WAIT_FD=
  fi
  if [ -n "$FM_CHECK_WAIT_WRITER" ]; then
    eval "exec $FM_CHECK_WAIT_WRITER>&-"
    FM_CHECK_WAIT_WRITER=
  fi
  [ -z "$FM_CHECK_WAIT_FIFO" ] || rm -f -- "$FM_CHECK_WAIT_FIFO"
  FM_CHECK_WAIT_FIFO=
  [ -z "$FM_CHECK_OUTPUT" ] || rm -f -- "$FM_CHECK_OUTPUT" "$FM_CHECK_OUTPUT.progress" \
    "$FM_CHECK_OUTPUT.stderr" "$FM_CHECK_OUTPUT.stderr.tail"
  FM_CHECK_OUTPUT=
}

# Bash 3.2 has neither wait -n nor fractional read timeouts. EOF on a private
# pipe wakes the main shell as soon as the check closes its inherited writer.
# Open read/write first so neither side can block at open, then keep a separate
# reader for the parent. Unlink immediately so interrupted waits leave no FIFO.
fm_check_wait_open() {
  _fm_wake_require_timeout
  FM_CHECK_WAIT_WRITER=$(fm_timeout_free_fd 20) || return 1
  FM_CHECK_WAIT_FD=$(fm_timeout_free_fd $((FM_CHECK_WAIT_WRITER + 1))) || return 1
  FM_CHECK_WAIT_FIFO="$FM_CHECK_OUTPUT.wait"
  mkfifo -m 600 "$FM_CHECK_WAIT_FIFO" || return 1
  eval "exec $FM_CHECK_WAIT_WRITER<>\"\$FM_CHECK_WAIT_FIFO\" $FM_CHECK_WAIT_FD<\"\$FM_CHECK_WAIT_FIFO\"" || return 1
  rm -f -- "$FM_CHECK_WAIT_FIFO" || return 1
  FM_CHECK_WAIT_FIFO=
  if [ "${FM_CAPTURE_OWNER:-}" = 1 ]; then
    FM_CHECK_OWNER_WRITER=$(fm_timeout_free_fd $((FM_CHECK_WAIT_FD + 1))) || return 1
    FM_CHECK_OWNER_FD=$(fm_timeout_free_fd $((FM_CHECK_OWNER_WRITER + 1))) || return 1
    FM_CHECK_WAIT_FIFO="$FM_CHECK_OUTPUT.owner"
    mkfifo -m 600 "$FM_CHECK_WAIT_FIFO" || return 1
    eval "exec $FM_CHECK_OWNER_WRITER<>\"\$FM_CHECK_WAIT_FIFO\" $FM_CHECK_OWNER_FD<\"\$FM_CHECK_WAIT_FIFO\"" || return 1
    rm -f -- "$FM_CHECK_WAIT_FIFO" || return 1
    FM_CHECK_WAIT_FIFO=
  fi
}

# Keep the existing hundredth-second stop bounds, but spend one process for the
# entire wait rather than launching sleep on every poll. Perl is optional when
# timeout or gtimeout bounds the check, so a host without it waits out the same
# bound with a single sleep.
fm_check_group_wait() {  # <pgid> <polls>
  local hundredths=$(($2 % 100))
  kill -0 -- "-$1" 2>/dev/null || return 0
  if command -v perl >/dev/null 2>&1; then
    perl -e 'my ($group, $polls) = @ARGV; for (my $i = 0; $i < $polls && kill(0, -$group); ++$i) { select undef, undef, undef, 0.01 }' "$1" "$2"
  else
    [ "$hundredths" -ge 10 ] || hundredths=0$hundredths
    sleep "$(($2 / 100)).$hundredths"
  fi
}

# A stop-requested launcher may itself be stopped or unable to service TERM.
# Wait longer than its own worst-case cleanup, so a responsive launcher always
# exits only after its guardian has cleaned the check; only an unresponsive one
# reaches the caller's KILL, after which its guardian still sees owner EOF.
# The bound counts 0.01 s polls, never fewer than its nominal hundredths: a
# loaded host stretches each poll's sleep, so load only lengthens the wait.
fm_check_pid_wait() {  # <pid> <hundredths>
  local hundredths=$(($2 % 100))
  kill -0 "$1" 2>/dev/null || return 0
  if command -v perl >/dev/null 2>&1; then
    perl -e 'my ($pid, $polls) = @ARGV; for (my $i = 0; $i < $polls && kill(0, $pid); ++$i) { select undef, undef, undef, 0.01 }' "$1" "$2"
  else
    [ "$hundredths" -ge 10 ] || hundredths=0$hundredths
    sleep "$(($2 / 100)).$hundredths"
  fi
}

fm_active_check_stop() {
  local pid=${FM_ACTIVE_CHECK_PID:-} pgid=${FM_ACTIVE_CHECK_PGID:-}
  local stop_polls=$((FM_ACTIVE_CHECK_GRACE * 100 + 20))
  [ -n "$pid" ] || [ -n "$pgid" ] || return 0
  [ -z "$pgid" ] || kill -TERM -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  if [ -n "$FM_ACTIVE_CHECK_OWNED" ] && [ -n "$pid" ]; then
    # Harm: a stopped or wedged launcher would hold every stop, including
    # watcher shutdown, forever. Bound: the grace, the launcher's own cleanup
    # allowance, and a 1 s margin for its interpreter, process-table reads and
    # signal delivery outside those timed waits. Expiry KILLs the launcher.
    # Residual: off Darwin only the launcher's own sweep reaches a descendant
    # in a new session, so a TERM-ignoring one can outlive an unresponsive
    # launcher; the guardian's KILL still cleans the check group.
    fm_check_pid_wait "$pid" "$((FM_ACTIVE_CHECK_GRACE * 100 + CHECK_LAUNCHER_CLEANUP_HUNDREDTHS + 100))" || true
  else
    [ -z "$pgid" ] || fm_check_group_wait "$pgid" "$stop_polls" || true
  fi
  [ -z "$pgid" ] || kill -KILL -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  [ -z "$pgid" ] || fm_check_group_wait "$pgid" 100 || return 1
  if [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null; then
    return 1
  fi
  FM_ACTIVE_CHECK_PID=
  FM_ACTIVE_CHECK_PGID=
  FM_ACTIVE_CHECK_GRACE=0
  FM_ACTIVE_CHECK_OWNED=
}

# Stop-signal dispositions, installed with the EXIT trap below. HUP and TERM
# keep bash's native fatal-signal handling, which runs watcher_cleanup through
# the EXIT trap and then exits on every supported bash. A trap body such as
# 'exit 1' is not reliable for them: bash 5.2 runs a pending trap inside the
# parse of the next command substitution, the body then fails to parse ("trap:
# line 2: unexpected EOF while looking for matching `)'", or nothing at all),
# and the signal is consumed, so a stop request could leave this watcher
# polling forever while its stopper waits (fixed upstream in bash 5.3). Bash
# 3.2 holds HUP and TERM until a running command substitution's child exits, so
# fm_backend_capture pane reads go through watcher_capture instead. INT keeps
# its trap because bash ignores a direct SIGINT while a child runs.
watcher_stop_signals() {
  trap - HUP TERM
  trap 'exit 1' INT
}

# Capture a check without blocking bash inside a command substitution, so the
# poll shell keeps publishing its beacon while observing check progress.
# fm-check-run.py connects a watcher-only pipe to the process-budget guardian:
# owner EOF or launcher death cleans the tree even when SIGKILL bypasses EXIT.
# A stopped check has no result for this pass: one triage line names it. The
# first stop of an episode also sets FM_CHECK_STOP_NOTICE, which the sweep
# raises as that check's wake, so a check that keeps being stopped still reaches
# firstmate once. state/<id>.check-stopped marks the episode; the check's next
# completed run ends it, every disarm or retirement removes it
# (fm_check_stop_episode_clear), and a routine re-arm keeps it.
run_check_capture() {  # <check-id> <check> [args...]
  local name=$1 started episode notice
  shift
  FM_CHECK_STOP_NOTICE=
  episode="$STATE/$name.check-stopped"
  started=$SECONDS
  FM_CAPTURE_OWNER=1 FM_CAPTURE_PROGRESS=1 run_owned_capture "$CHECK_TIMEOUT" 0 discard run_check_process "$@" || return $?
  if [ -n "$FM_CHECK_STOPPED" ]; then
    notice="check $name stopped after $((SECONDS - started))s ($FM_CHECK_STOPPED); result unknown, retry next pass"
    triage_log "$notice"
    FM_CHECK_RESULT=
    if [ ! -e "$episode" ]; then
      : 2>/dev/null > "$episode" || true
      FM_CHECK_STOP_NOTICE=$notice
    fi
  else
    rm -f -- "$episode"
  fi
}

fm_check_stderr_cap() {  # <file>
  local size
  [ -s "$1" ] || return 0
  size=$(wc -c < "$1" 2>/dev/null) || return 0
  size=${size//[!0-9]/}
  [ -n "$size" ] && [ "$size" -gt "$CHECK_STDERR_CAP_BYTES" ] || return 0
  (umask 077; tail -c "$CHECK_STDERR_TAIL_BYTES" "$1" > "$1.tail") && cat "$1.tail" > "$1"
  rm -f -- "$1.tail"
}

# With FM_CAPTURE_PROGRESS=1 the timeout is an inactivity bound, not a
# wall-clock one: from the second liveness tick, fm_progress_check samples the
# capture's process tree, and only a tree with no CPU progress for the timeout
# is stopped as stalled (124). Without a POSIX python3 nothing is proven stalled.
# FM_CAPTURE_OWNER=1 marks a watcher check: it gets the owner pipe, keeps its
# stderr in a capped private file that also counts as progress, and still stops
# at CAPTURE_ABSOLUTE while progressing. FM_CHECK_STOPPED names why a capture
# was stopped.
run_owned_capture() {
  local capture_timeout=$1 capture_grace=$2 capture_stderr=$3 pgid check_started completion
  local progress_rc stop_reason progress_sampled='' owned=${FM_CAPTURE_OWNER:-} bridged=''
  local -a progress_paths=()
  shift 3
  [ -z "$owned" ] || ! fm_posix_python || bridged=1
  fm_check_output_cleanup
  FM_CHECK_RESULT=
  FM_CHECK_STATUS=0
  FM_CHECK_STOPPED=
  FM_CHECK_OUTPUT=$(mktemp "$STATE/.fm-check-output.XXXXXX") || return 1
  chmod 0600 "$FM_CHECK_OUTPUT" || { fm_check_output_cleanup; return 1; }
  if [ -n "$owned" ] && [ "$capture_stderr" = discard ]; then
    (umask 077; : > "$FM_CHECK_OUTPUT.stderr") || { fm_check_output_cleanup; return 1; }
    progress_paths=("$FM_CHECK_OUTPUT" "$FM_CHECK_OUTPUT.stderr")
  fi
  fm_check_wait_open || { fm_check_output_cleanup; return 1; }
  FM_CHECK_SIGNAL_PENDING=
  # Defer stop signals only until the check's process group is recorded for
  # watcher_cleanup. Keep command substitutions out of this window: bash 5.2
  # can drop a trap that is pending when one is parsed (watcher_stop_signals).
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  set -m
  check_started=$SECONDS
  # Every branch below sends the check's own stderr elsewhere, so the group's
  # stderr is discarded before the fork for the same bash 3.2 setpgid race as
  # watcher_capture.
  { (
    eval "exec $FM_CHECK_WAIT_FD<&-"
    # Only the watcher retains this writer. SIGKILL therefore gives the shared
    # guardian an independent owner-loss signal even when EXIT cannot run.
    [ -z "$FM_CHECK_OWNER_WRITER" ] || eval "exec $FM_CHECK_OWNER_WRITER>&-"
    if [ "${#progress_paths[@]}" -gt 0 ]; then
      "$@" 2>> "$FM_CHECK_OUTPUT.stderr"
    elif [ "$capture_stderr" = discard ]; then
      "$@" 2>/dev/null
    else
      "$@" 2>&1
    fi
  ) > "$FM_CHECK_OUTPUT" & } 2>/dev/null
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  FM_ACTIVE_CHECK_GRACE=$capture_grace
  FM_ACTIVE_CHECK_OWNED=$bridged
  set +m
  eval "exec $FM_CHECK_WAIT_WRITER>&-"
  FM_CHECK_WAIT_WRITER=
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  pgid=$(ps -o pgid= -p "$FM_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_check_output_cleanup
    return 1
  fi
  # Sample progress (or enforce the explicit deadline for non-progress callers).
  # EOF wakes read immediately. A descendant may retain its writer after the
  # leader exits, so also recheck that leader once per second using a timed
  # read, without spawning a timer on each tick.
  while kill -0 "$FM_ACTIVE_CHECK_PID" 2>/dev/null; do
    watcher_beat
    [ -z "${FM_CAPTURE_TICK:-}" ] || "$FM_CAPTURE_TICK"
    [ "${#progress_paths[@]}" -eq 0 ] || fm_check_stderr_cap "$FM_CHECK_OUTPUT.stderr"
    stop_reason='no progress'
    if [ "${FM_CAPTURE_PROGRESS:-}" = 1 ]; then
      progress_rc=0
      [ -z "$progress_sampled" ] \
        || fm_progress_check "$FM_CHECK_OUTPUT.progress" "$FM_ACTIVE_CHECK_PID" "$capture_timeout" \
          ${progress_paths[@]+"${progress_paths[@]}"} \
        || progress_rc=$?
      progress_sampled=1
      if [ "$progress_rc" != 124 ] && [ -n "$owned" ] && [ -n "$CAPTURE_ABSOLUTE" ] \
        && [ "$((SECONDS - check_started))" -gt "$CAPTURE_ABSOLUTE" ]; then
        progress_rc=124
        stop_reason='absolute limit'
      fi
    elif [ "$((SECONDS - check_started))" -ge "$((capture_timeout + capture_grace + 1))" ]; then
      progress_rc=124
      stop_reason=deadline
    else
      progress_rc=0
    fi
    if [ "$progress_rc" = 124 ]; then
      FM_CHECK_STATUS=124
      FM_CHECK_STOPPED=$stop_reason
      fm_active_check_stop || return 1
      break
    fi
    # shellcheck disable=SC2034 # Only EOF or the timeout matters, not pipe contents.
    # measured: value=1 date=2026-10-21 host=Mac-Studio.local margin=1 - the Bash 3.2 FIFO probe times out at 1s without starting a timer process. This is a liveness poll, not a check deadline.
    IFS= read -r -t 1 -u "$FM_CHECK_WAIT_FD" completion || true
  done
  if [ -n "$FM_ACTIVE_CHECK_PID" ]; then
    wait "$FM_ACTIVE_CHECK_PID" 2>/dev/null || FM_CHECK_STATUS=$?
  fi
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || return 1
  FM_CHECK_RESULT=$(cat "$FM_CHECK_OUTPUT" 2>/dev/null || true)
  fm_check_output_cleanup
}

FM_CAPTURE_OUTPUT=
WATCHER_CAPTURE=

fm_capture_output_cleanup() {
  [ -z "$FM_CAPTURE_OUTPUT" ] || rm -f -- "$FM_CAPTURE_OUTPUT"
  FM_CAPTURE_OUTPUT=
}

# watcher_capture: fm_backend_capture into WATCHER_CAPTURE with its exit status.
# The read runs as a waited background process group rather than inside $(...),
# so a stop is not held for a blocked read (watcher_stop_signals). The group is
# recorded like a check's, so watcher_cleanup stops a read still in flight.
watcher_capture() {  # <backend> <target> <lines> [expected-label]
  local rc pgid
  fm_capture_output_cleanup
  WATCHER_CAPTURE=
  FM_CAPTURE_OUTPUT=$(mktemp "$STATE/.fm-capture-output.XXXXXX") || return 1
  FM_CHECK_SIGNAL_PENDING=
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  # The group's stderr is redirected before the fork: bash 3.2 on macOS can
  # print a harmless "child setpgid ... Operation not permitted" race from the
  # child before the command's own redirections apply.
  set -m
  { fm_backend_capture "$@" < /dev/null > "$FM_CAPTURE_OUTPUT" & } 2>/dev/null
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  pgid=$(ps -o pgid= -p "$FM_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_capture_output_cleanup
    return 1
  fi
  wait "$FM_ACTIVE_CHECK_PID"
  rc=$?
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || { fm_capture_output_cleanup; return 1; }
  WATCHER_CAPTURE=$(cat "$FM_CAPTURE_OUTPUT" 2>/dev/null || true)
  fm_capture_output_cleanup
  return "$rc"
}

# Status reclassification uses the same owned capture as checks, bounded by
# inactivity rather than total time: a read that keeps making CPU progress runs
# to completion however long it takes, and only one with no progress for
# WATCHER_STALL_BOUND is stalled. Meanwhile the main poll shell refreshes its
# beacon through run_owned_capture, including a slow span reader or decision
# fold, and runs the optional <tick-command> (status_cap_span_tick) in its own
# shell, so a writer that passes the cap during a long read is stopped and woken
# for within a poll. A failed/stalled read remains unclassified and surfaces
# conservatively instead of committing a partial endpoint.
watcher_status_span_output() {
  local span_record='' span_needs=0 span_rc
  status_span_first_actionable_record "$1" "$2" span_record span_needs
  span_rc=$?
  printf '%s\n%s\n.' "$span_needs" "$span_record"
  return "$span_rc"
}

FM_STATUS_CAPTURE_SCRATCH=
watcher_status_span_cleanup() {
  [ -z "$FM_STATUS_CAPTURE_SCRATCH" ] || rm -f -- "$FM_STATUS_CAPTURE_SCRATCH"
  FM_STATUS_CAPTURE_SCRATCH=
}

# True when <offset> is at or past the end of <file> (or the file is absent):
# the span read has nothing to read, so it needs no owned capture.
watcher_status_span_idle() {  # <file> <offset>
  local idle_size
  [ -e "$1" ] || [ -L "$1" ] || return 0
  _fm_status_file_size "$1" idle_size || return 1
  case "$idle_size:$2" in *[!0-9:]*|:*|*:) return 1 ;; esac
  [ "$2" -ge "$idle_size" ]
}

watcher_status_span() {  # <file> <offset> <record-out> [needs-decision-out] [tick-command]
  local span_capture span_rc
  printf -v "$3" '%s' ''
  [ -z "${4-}" ] || printf -v "$4" '%s' 0
  if watcher_status_span_idle "$1" "$2"; then
    status_span_first_actionable_record "$1" "$2" "$3" "${4-}"
    return
  fi
  FM_STATUS_CAPTURE_SCRATCH="$(_fm_status_span_scratch "$1").span"
  FM_CAPTURE_TICK=${5-} FM_CAPTURE_PROGRESS=1 run_owned_capture "$WATCHER_STALL_BOUND" 0 discard watcher_status_span_output "$1" "$2" \
    || { watcher_status_span_cleanup; return 2; }
  span_rc=$FM_CHECK_STATUS
  watcher_status_span_cleanup
  case "$span_rc" in 0|1) ;; *) return 2 ;; esac
  span_capture=$FM_CHECK_RESULT
  case "$span_capture" in *$'\n.') ;; *) return 2 ;; esac
  span_capture=${span_capture%$'\n.'}
  case "$span_capture" in *$'\n'*) ;; *) return 2 ;; esac
  printf -v "$3" '%s' "${span_capture#*$'\n'}"
  [ -z "${4-}" ] || printf -v "$4" '%s' "${span_capture%%$'\n'*}"
  return "$span_rc"
}

# 0 when any signaled status file carries a captain-relevant event in the bytes
# appended since this watcher last classified it. The start offset is the
# classified-position field in that file's status_cursors row, and
# bin/fm_supervision_store.py / bin/fm-classify-lib.sh own both that span scan and
# what counts as actionable in the span. Reading the SPAN rather than the last line is what stops a later
# routine append - a `working:` note landing inside SIGNAL_GRACE below - from
# hiding the `needs-decision`, `blocked`, `failed`, or `done` event that arrived
# just before it: the .seen-* marker advances either way, so an event absorbed
# here is never re-read. Non-.status arguments (.turn-ended markers, which carry
# no verb) are skipped. A 1 here is NOT "benign" on its own: a no-verb signal,
# including a newly declared captain hold, still needs the authoritative working
# proof or the eligible opt-in bare turn-end pane-churn proof before it is benign.
# Also populates FM_SIGNAL_NEEDS_DECISION_FILES (space-separated status-file
# paths) with exactly the files whose newly classified span carries one of the
# decision-owned classes defined by the status-span contract, so the caller can
# route those - and only those - signal rows as main-only
# (docs/pi-supervision-branch.md). Stale and heartbeat rows retain their existing
# eligibility rules.
signal_files_actionable() {  # <status-file> ...
  local f task record rest endpoint ident needs_decision rc found=1
  FM_SIGNAL_SURFACE_ENDPOINTS=''
  FM_SIGNAL_NEEDS_DECISION_FILES=''
  for f in "$@"; do
    case "$f" in *.status) ;; *) continue ;; esac
    [ -e "$f" ] || [ -L "$f" ] || continue
    watcher_beat
    task=$(basename "$f"); task="${task%.status}"
    record=''; needs_decision=0
    watcher_status_span "$f" \
      "$(fm_wake_signal_seen_size "$STATE" "$f")" record needs_decision status_cap_span_tick
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      # Could not classify this log. Surface it rather than absorbing it, and
      # record NO classified endpoint for it below, so its content is classified
      # again once it is readable. The wake signature still advances, which is
      # what bounds this to one report per distinct file state.
      found=0
      continue
    fi
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_SIGNAL_SURFACE_ENDPOINTS="${FM_SIGNAL_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    if [ "$needs_decision" -eq 1 ]; then
      FM_SIGNAL_NEEDS_DECISION_FILES="${FM_SIGNAL_NEEDS_DECISION_FILES} ${f}"
    fi
    if [ "$rc" -eq 0 ] || [ "$needs_decision" -eq 1 ]; then
      found=0
    fi
  done
  return "$found"
}

# Surfaced-marker bookkeeping for the heartbeat backstop is owned by
# fm-push-transition-lib.sh because push and poll paths must write one format.
# Mark each actionable status log through the endpoint captured by the heartbeat
# scan. Called after the backstop enqueues its wake, so the same events are not
# re-surfaced by the next heartbeat.
mark_all_captain_relevant_surfaced() {
  local f endpoint ident rc=0
  while IFS=$(printf '\t') read -r f endpoint ident; do
    [ -n "$f" ] || continue
    if [ "$endpoint" = ERROR ]; then
      mark_surface_reported "$f" "$ident" || rc=1
    else
      mark_surfaced "$f" "$endpoint" "$ident" || rc=1
    fi
  done <<EOF
$FM_HEARTBEAT_SURFACE_ENDPOINTS
EOF
  return "$rc"
}

# Cheap heartbeat fleet-scan (the always-on twin of the daemon's catch-all). 0 if
# any status log carries a captain-relevant event past the position already
# surfaced to firstmate (heartbeat cursor in state/supervision.sqlite). It walks
# every log rather than only those whose LAST line looks captain-relevant, because
# the event this backstop most needs to catch is precisely one a later routine
# append has already moved past. Apart from device-only cursor adoption in
# bin/fm_supervision_store.py, detection leaves progress unchanged: the caller
# enqueues first, then marks surfaced.
# Because every captain-relevant signal/stale already marks itself surfaced when
# it wakes firstmate, this normally finds nothing and the heartbeat
# is absorbed; it surfaces only an event the per-wake path absorbed by mistake -
# the fail-safe backstop.
heartbeat_scan_finds_actionable() {
  local task sig f seen_off rep_m record rest endpoint ident rc found=1 exclude
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  FM_HEARTBEAT_SURFACE_ENDPOINTS=''
  while IFS=$'\t' read -r task sig f seen_off rep_m; do
    [ -n "$f" ] || continue
    watcher_beat
    record=''
    watcher_status_span "$f" "$seen_off" record '' status_cap_span_tick
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      [ "$rep_m" = 1 ] && continue
      FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"ERROR"$'\t'"${sig}"$'\n'
      found=0
      continue
    fi
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    [ "$rc" -eq 0 ] && found=0
  done < <(_fm_wake_store status scan-signals --state "$STATE" --consumer heartbeat --exclude "$exclude" --tsv 2>/dev/null)
  return "$found"
}

# event_wait_or_sleep: the terminal wait of each supervision cycle. For a home
# with push-capable windows (herdr), it replaces the blind `sleep POLL` with a
# bounded wait on the backend's native transition stream, so a crew going
# `blocked` wakes the supervisor sub-second instead of after the stale-pane
# wedge timer. For every other home - no push-capable window, backend not
# capable, or the event path proven unreliable this process - it sleeps POLL,
# byte-for-byte today's behavior. The poll loop above still runs every cycle, so
# this only ever SHORTENS latency; it can never drop an escalation (the poll
# loop is the permanent fail-closed backstop). This preserves the single live
# supervision cycle: the reader is a short-lived subprocess of THIS watcher, not
# a second watcher, so every guard/beacon/arm/turn-end mechanism is unchanged.
event_wait_or_sleep() {
  local w b session first_backend="" first_session="" rec rc
  local windows=()
  while IFS= read -r w; do
    watcher_beat
    b=$(window_backend "$w")
    fm_backend_has_push "$b" || continue
    # Secondmate endpoints are supervised via status writes, not pane/agent
    # state (an idle or blocked secondmate agent pane is healthy by design), so
    # they are excluded from the fast escalation exactly as the stale loop skips
    # them.
    [ "$(window_kind "$w")" = secondmate ] && continue
    session=${w%%:*}
    if [ -z "$first_backend" ]; then first_backend=$b; first_session=$session; fi
    # One socket connection covers one backend+session; a home normally has a
    # single herdr session. A window in a different backend/session stays on the
    # poll path this cycle.
    if [ "$b" != "$first_backend" ] || [ "$session" != "$first_session" ]; then
      continue
    fi
    windows+=("$w")
  done < <(recorded_windows)

  if [ "${#windows[@]}" -eq 0 ]; then
    sleep "$POLL"
    return
  fi

  # Memoized capability probe (fm_backend_events_capable runs a heavy schema
  # read); re-probed only when the backend/session key changes.
  if [ "$_event_cap_key" != "$first_backend:$first_session" ]; then
    _event_cap_key="$first_backend:$first_session"
    if fm_backend_events_capable "$first_backend" "$first_session"; then
      _event_cap_ok=1
    else
      _event_cap_ok=0
    fi
    _event_cap_fails=0
  fi
  if [ "$_event_cap_ok" != 1 ]; then
    sleep "$POLL"
    return
  fi

  rec=$(FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 fm_backend_wait_transition "$first_backend" "$first_session" "$POLL" "$STATE" "${windows[@]}")
  rc=$?
  case "$rc" in
    0)
      _event_cap_fails=0
      handle_push_transition "$first_backend" "$first_session" "$rec"
      ;;
    2)
      # Event path unusable this cycle (connect/subscribe failure). Sleep the
      # budget and count toward the runtime-disable threshold; past it, drop to
      # pure polling for the rest of this watcher process.
      _event_cap_fails=$((_event_cap_fails + 1))
      [ "$_event_cap_fails" -ge "$EVENT_CAP_FAIL_MAX" ] && _event_cap_ok=0
      sleep "$POLL"
      ;;
    *)
      # 1: a clean full-budget wait with no actionable edge - the reader already
      # blocked ~POLL, so just continue; the next cycle re-scans.
      _event_cap_fails=0
      ;;
  esac
}

lock_alarm_tick() {  # [settle-command]: given inside a queue wait, failures keep waiting
  if ! fm_lock_monitor_check "$@"; then
    echo "watcher: long-held lock observation failed" >&2
    [ "$#" -eq 0 ] || return 0
    FM_WATCH_STARTUP_FAILURE=1
    exit 1
  fi
  [ -n "$FM_LOCK_MONITOR_REASON" ] || return 0
  if [ "$FM_LOCK_MONITOR_UNQUEUED" = 1 ]; then
    # A jammed queue must not prevent reporting the jam. Preserve the
    # independent receipt until output succeeds, without signal-phase work
    # that itself needs the queue lock.
    FM_WAKE_BEFORE_OUTPUT_ACTION='' FM_WAKE_AFTER_OUTPUT_ACTION='' \
      FM_WAKE_POST_OUTPUT_ACTION=fm_lock_monitor_delivered wake "$FM_LOCK_MONITOR_REASON"
  else
    wake "$FM_LOCK_MONITOR_REASON"
  fi
}

# FM_LOCK_WAIT_TICK hook: while this watcher process waits on any lock (the
# wake queue, the recovery marker, or any other), run the long-held lock alarm
# once per poll interval and keep waiting; it never re-enters itself. Before any
# alarm row is published, a pending append is made durable (appended now, or
# spilled for the next locked append to replay first, never reclaiming a queue
# lock this watcher already holds); if neither succeeds, or observation fails,
# the wait goes on. Both EXIT cleanups clear the hook first, so their bounded
# waits never deliver a second wake.
WATCH_LOCK_WAIT_TICKED=0
WATCH_LOCK_WAIT_TICKING=0
watch_lock_wait_tick() {  # <lock> <wait-start-SECONDS> <waiter-pid>
  [ "$3" = "$$" ] && [ "$WATCH_LOCK_WAIT_TICKING" = 0 ] || return 0
  [ $((SECONDS - $2)) -ge "$POLL" ] && [ $((SECONDS - WATCH_LOCK_WAIT_TICKED)) -ge "$POLL" ] || return 0
  WATCH_LOCK_WAIT_TICKED=$SECONDS
  WATCH_LOCK_WAIT_TICKING=1
  lock_alarm_tick fm_wake_pending_settle
  WATCH_LOCK_WAIT_TICKING=0
  return 0
}

# Ready-PR registration belongs with housekeeping repairs, not the backed-off
# heartbeat: a missed supervisor command must not keep capacity occupied. The
# helper owns the scan and refusal memory; detach forge reads like the existing
# repair sweeps so a slow forge cannot stall supervision. The pass is stopped only
# when it goes silent (no output and no process-tree CPU progress) for the stall
# interval below (fm_run_progress), never for taking long: a pass over many ships
# on a loaded host is healthy work that a wall-clock cap would cut mid-registration.
# Like the other detached sweeps it outlives a watcher that exits on a wake; a hung
# forge call dies with its pass and the persisted admission cursor lets the next
# tick start after that record.
PR_READY_RECONCILE_PID=
# Seconds of silence that stop one pass; the helper reads the same setting for each of its own reads.
PR_READY_RECONCILE_TIMEOUT=$(fm_pr_ready_reconcile_secs)
pr_ready_reconcile_tick() {
  if [ -n "$PR_READY_RECONCILE_PID" ]; then
    kill -0 "$PR_READY_RECONCILE_PID" 2>/dev/null && return 0
    wait "$PR_READY_RECONCILE_PID" 2>/dev/null || true
  fi
  ( fm_run_progress "$PR_READY_RECONCILE_TIMEOUT" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_PR_READY_RECONCILE_TIMEOUT="$PR_READY_RECONCILE_TIMEOUT" \
    "$SCRIPT_DIR/fm-pr-ready-reconcile.sh" ) </dev/null >&2 &
  PR_READY_RECONCILE_PID=$!
}

# A status log or sidecar over the size cap (bin/fm-status-cap-lib.sh) means a
# writer outside the sanctioned append is running away. Detection costs one stat
# per poll (fm_status_cap_unalerted); only a file due an alert reaches the guard
# (bin/fm-status-cap-guard.sh), which names the writer and contains it. A file is
# due when it first passes the cap and again each time it has grown by more than
# one cap since its marker, so a resumed writer is caught again and an unchanged
# file never wakes twice. The wake is queued before the marker is written, so a
# failed append is retried on the next poll instead of being lost. It runs at the top
# of each loop, after each poll-sized slice of the signal linger (signal_grace_linger),
# after each poll-sized slice of a walk over a log's lines (status_cap_span_tick: the
# signal, heartbeat, stale and push walks and the inbox-steer open-decisions fold), and
# just before any wake exits (watch_before_wake), except one that holds the wake-queue lock.
# Inside the wake it raised (STATUS_CAP_WAKING) it still stops and queues a file that is newly due,
# but raises no second wake and leaves the files that wake already reported (STATUS_CAP_ALERTED).
STATUS_CAP_TICK_AT=0
STATUS_CAP_WAKING=0
STATUS_CAP_ALERTED=
STATUS_CAP_SLICE=1
case "$POLL" in
  ''|*[!0-9]*) ;;
  *) [ "$((10#$POLL))" -lt 1 ] || STATUS_CAP_SLICE=$((10#$POLL)) ;;
esac
# The growth rate a contained-only tick hands to the watcher's own next tick: one small
# file per watcher process, holding at most one `<identity>\t<path>\t<rate>\t<time>` line
# per file over the cap, replaced (never appended to), removed when that tick reads it
# and when the watcher exits.
status_cap_handoff_path() {
  printf '%s/.status-cap-handoff.%s' "$STATE" "${WATCHER_PID:-$$}"
}

# Merge the due rows (R), the held rates (H) and a scan's records (N), each on stdin with
# its tag. <mode> hold prints the handoff lines; splice prints the scan's records with the
# held rate in place of the scan's own. Only due files are kept. Of a held rate and a
# newer one for the same file, the higher measured rate wins: a later scan of a writer
# that was already stopped measures about zero, so the higher is the pre-stop rate.
status_cap_handoff_merge() {  # <hold|splice> <time>
  awk -F'\t' -v OFS='\t' -v mode="$1" -v now="$2" '
    function grown(text) { return match(text, /growth=[^ ]* bytes\/s/) ? substr(text, RSTART + 7, RLENGTH - 15) : "" }
    function higher(a, b) { return a ~ /^[0-9]+$/ && (b !~ /^[0-9]+$/ || a + 0 > b + 0) }
    $1 == "R" { due[$3 SUBSEP $4] = 1; next }
    $1 == "H" && ($2 SUBSEP $3) in due { rate[$2 SUBSEP $3] = $4; at[$2 SUBSEP $3] = $5; next }
    $1 == "N" && $3 != "" {
      k = $2 SUBSEP $3; r = grown($5)
      if (mode == "hold") {
        if (!(k in rate) || higher(r, rate[k])) { rate[k] = r; at[k] = now }
        next
      }
      text = $5
      if ((k in rate) && higher(rate[k], r)) sub(/growth=[^ ]* bytes\/s/, "growth=" rate[k] " bytes/s (measured at " at[k] ")", text)
      print $2, $3, $4, text
    }
    END {
      if (mode != "hold") exit
      for (k in rate) { split(k, p, SUBSEP); print p[1], p[2], rate[k], at[k] }
    }'
}

status_cap_tick() {
  local rows records reason='' ident path size text keys='' key handoff held=''
  STATUS_CAP_TICK_AT=$SECONDS
  rows=$(fm_status_cap_unalerted "$STATE") || return 0
  handoff=$(status_cap_handoff_path)
  # The watcher's own tick reads and clears the handoff first, so a held rate never
  # outlives its file's place in the due list.
  if [ "$BASH_SUBSHELL" -eq 0 ] && [ -f "$handoff" ]; then
    held=$(cat "$handoff")
    rm -f "$handoff"
  fi
  [ -n "$rows" ] || return 0
  records=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_STATUS_CAP_SKIP="$STATUS_CAP_ALERTED" "$SCRIPT_DIR/fm-status-cap-guard.sh" scan 2>/dev/null) || return 0
  [ -n "$records" ] || return 0
  # In a subshell (a status read the watcher captures with $(...)) a wake would print
  # into the capture and end only that subshell. There the tick only contains: the
  # scan stops a writer over the cap, nothing is queued or marked, and the growth
  # rate it measured before the stop goes to the handoff file. The watcher's own next
  # tick scans the file again, keeps its own writer and action, puts the held rate in
  # place of the near-zero one a stopped writer now shows, queues it and wakes.
  if [ "$BASH_SUBSHELL" -ne 0 ]; then
    if ! {
      printf '%s\n' "$rows" | awk '{ print "R\t" $0 }'
      [ ! -f "$handoff" ] || awk '{ print "H\t" $0 }' "$handoff"
      printf '%s\n' "$records" | awk '{ print "N\t" $0 }'
    } | status_cap_handoff_merge hold "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$handoff.tmp" \
      || ! mv -f "$handoff.tmp" "$handoff"; then
      rm -f "$handoff.tmp"
    fi
    return 0
  fi
  if [ -n "$held" ]; then
    records=$({
      printf '%s\n' "$rows" | awk '{ print "R\t" $0 }'
      printf '%s\n' "$held" | awk '{ print "H\t" $0 }'
      printf '%s\n' "$records" | awk '{ print "N\t" $0 }'
    } | status_cap_handoff_merge splice '')
  fi
  while IFS=$'\t' read -r ident path size text; do
    [ -n "$path" ] || continue
    reason="${reason:+$reason ; }${text#check: }"
    keys="$keys$ident:$path:$size "
  done <<EOF
$records
EOF
  [ -n "$reason" ] || return 0
  reason="check: $reason"
  key="status-log-over-cap-$(printf '%s' "$keys" | cksum | awk '{print $1}')"
  fm_wake_append check "$key" "$reason" || exit 1
  while IFS=$'\t' read -r ident path size text; do
    [ -n "$path" ] || continue
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-status-cap-guard.sh" mark "$path" "$ident" "$size" || :
    STATUS_CAP_ALERTED="$STATUS_CAP_ALERTED$path"$'\n'
  done <<EOF
$records
EOF
  [ "$STATUS_CAP_WAKING" -eq 0 ] || return 0
  # wake() flushes the pending signals before it prints, and the status signal of a
  # runaway log is pending: without this the flush would linger one more full grace and
  # the supervisor would hear of a stop that has already happened a grace late.
  SIGNAL_PHASE_NO_LINGER=1
  STATUS_CAP_WAKING=1
  wake "$reason"
  STATUS_CAP_WAKING=0
  STATUS_CAP_ALERTED=
}

# The classifiers loop over a log's unread lines in the shell, 2.7 to 5 ms a line, and call
# this once per line: a span of 32,768 lines holds the watcher for 88 s or more, and a
# runaway writer that starts during it would otherwise run unchecked until the loop ends.
# It looks at the size cap when a poll has passed since the last look. In the watcher's own
# shell a stop here exits the watcher with the over-cap wake; in a command substitution
# (the status-event library's scans) it only stops the writer and hands its growth rate on, and
# the wake follows at the watcher's next tick (status_cap_tick). The stale loop ticks in
# its own shell at each window, so a captured read ticks only when it alone outlasts a poll.
# The signal and heartbeat walks run in an owned capture, and the watcher's shell ticks
# while it waits on them (watcher_status_span).
# It does nothing while this watcher holds the wake-queue lock (procevent_surface_queued),
# because the stop appends a row under that same lock.
status_cap_span_tick() {
  [ -z "$FM_WAKE_POST_OUTPUT_ACTION" ] || return 0
  [ $((SECONDS - STATUS_CAP_TICK_AT)) -lt "$STATUS_CAP_SLICE" ] || status_cap_tick
  return 0
}
# shellcheck disable=SC2034 # Consumed by handle_push_transition in the separately linted transition owner.
FM_STATUS_SPAN_TICK=status_cap_span_tick
# The stale loop and the declared-wait checks read a lane's latest event and declared
# wait for every window on every poll. When the tail of a log holds no event, those
# reads widen to the log's history; here that is never more than the last tail window
# (status scan tail, bin/fm-classify-lib.sh). One read goes further: the
# declared-wait identity walk of an episode still open at the window's start reads back
# to its first line, up to the read limit (cap plus reserve) from the log's end, so a log
# at the cap holding one such wait is read whole once. Its cursor cache in
# state/supervision.sqlite then lets each later poll classify only the bytes appended since.
# shellcheck disable=SC2034 # Read by the status-event library sourced above.
FM_STATUS_EVENT_SCAN_TAIL=1

# --- Main entry: the runtime below runs only when this file is executed as a
# script. When sourced (unit tests loading the functions above), return here
# before acquiring the singleton lock or entering the blocking loop.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

# FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS is validated here, at arm time, and an
# unusable value refuses to arm. This is deliberately NOT symmetry with the
# tunables above, which this watcher only defaults and never validates. The
# reason is specific: eligible background `fm-procevent.sh reconcile` passes
# discard their output and exit status, and reconcile refuses an unusable
# window by name before it launches anything. That invisible refusal would
# leave every pass unable to start a source while the home presents as
# supervised. A watcher
# that refuses to arm is loud through an existing, independent, proven path:
# the liveness guard's WATCHER DOWN banner in firstmate's own session. The
# message shape is reconcile's own, so the operator reads one refusal in both
# places. The refusal goes to stdout because bin/fm-watch-arm.sh relays the
# child's stdout and recognises `watcher: FAILED` as the typed failure line.
if ! fm_procevent_launch_confirm_seconds >/dev/null; then
  echo "watcher: FAILED - FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS must be whole seconds from $FM_PROCEVENT_LAUNCH_CONFIRM_MIN_SECONDS to $FM_PROCEVENT_LAUNCH_CONFIRM_MAX_SECONDS"
  exit 1
fi

# evict_stalled_holder <pid>: retire a live lock holder proven to make no CPU or
# beacon progress for WATCHER_STALL_BOUND (fm_progress_check; a first, failed or
# uncertain sample proves nothing). The pid is signalled only while it still
# proves the lock's own recorded identity (fm_watcher_lock_matches_pid: this
# home, this script, and the starttime+cmdline proof the lock carries), checked
# again right before the signal, so a recycled pid is never touched; TERM only,
# never KILL, and never a name or pattern match. Returns 0 once the holder has
# exited within the bounded wait, 1 when it was not signalled (unmatched or not
# proven stalled), and 2 when it was proven stalled and signalled but survived.
evict_stalled_holder() {
  local pid=$1 i=0 progress_rc=0
  fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$pid" "$FM_HOME" || return 1
  fm_progress_check "$STATE/.watchdog-progress" "$pid" "$WATCHER_STALL_BOUND" "$BEAT" || progress_rc=$?
  [ "$progress_rc" -eq 124 ] || return 1
  fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$pid" "$FM_HOME" || return 1
  kill -TERM "$pid" 2>/dev/null || return 1
  while [ "$i" -lt 50 ] && fm_pid_alive "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  fm_pid_alive "$pid" && return 2
  return 0
}

EVICTED_PID=
EVICTED_BEAT_AGE=
BEAT="$STATE/.last-watcher-beat"
while ! fm_lock_try_acquire "$WATCH_LOCK"; do
  if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
    if [ -e "$BEAT" ]; then
      beat_age=$(fm_path_age "$BEAT")
      if [ "$beat_age" -ge "$WATCHER_STALE_GRACE" ]; then
        # One eviction per arm: the retry re-reads the lock and beacon, so a
        # holder that exited leaves a dead-pid lock the normal reclaim takes,
        # and a rival arm that won first reads as a fresh running watcher.
        evict_rc=1
        if [ -z "$EVICTED_PID" ]; then
          evict_stalled_holder "$FM_LOCK_HELD_PID"
          evict_rc=$?
        fi
        if [ "$evict_rc" -eq 0 ]; then
          EVICTED_PID=$FM_LOCK_HELD_PID
          EVICTED_BEAT_AGE=$beat_age
          continue
        fi
        # An identity-matched holder not proven stalled is a slow cycle.
        if [ -z "$EVICTED_PID" ] && [ "$evict_rc" -eq 1 ] \
          && fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$FM_LOCK_HELD_PID" "$FM_HOME"; then
          echo "watcher: already running pid $FM_LOCK_HELD_PID"
          exit 0
        fi
        echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but heartbeat is stale for ${beat_age}s (>${WATCHER_STALE_GRACE}s); inspect or stop that watcher before re-arming." >&2
        exit 1
      fi
    elif [ "$(fm_path_age "$WATCH_LOCK")" -ge "$WATCHER_STALE_GRACE" ]; then
      echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but no heartbeat exists; inspect or stop that watcher before re-arming." >&2
      exit 1
    fi
    echo "watcher: already running pid $FM_LOCK_HELD_PID"
  else
    echo "watcher: already running"
  fi
  exit 0
done
# This watcher's own pid, as recorded in the lock by fm_lock_claim (which writes
# ${BASHPID:-$$} from this same main shell). Set immediately after lock acquisition
# so an external stop signal during startup initialization still recognizes
# ownership and releases the lock cleanly.
WATCHER_PID=${BASHPID:-$$}
# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WATCH_DELIVERY_PID=$WATCHER_PID
FM_WATCH_STOP_SIGNALED=0
FM_WATCH_STARTUP_FAILURE=0
# Startup alarms precede recovery's own queue locks, so an already aged queue
# owner can be reported without first waiting behind that same owner. Until
# watcher_cleanup is installed, stop signals and delivered wakes release the
# lock cleanly, while genuine startup failures retain it as stale evidence.
trap 'FM_LOCK_WAIT_TICK=; if [ -n "$FM_WATCH_DELIVERED_REASON" ] || [ "$FM_WATCH_STOP_SIGNALED" -eq 1 ] || [ "$FM_WATCH_STARTUP_FAILURE" -eq 0 ]; then fm_recovery_transition "$WATCHER_DOWNTIME_MARKER" release-lock "$WATCH_LOCK" downtime "$CLEANUP_LOCK_BOUND"; fi' EXIT
trap - HUP TERM
trap 'FM_WATCH_STOP_SIGNALED=1; exit 1' INT
printf '%s\n' "$FM_HOME" > "$WATCH_LOCK/fm-home" || true
printf '%s\n' "$WATCH_PATH" > "$WATCH_LOCK/watcher-path" || true
FM_WATCH_DELIVERY_IDENTITY=$(fm_pid_identity "$WATCHER_PID" 2>/dev/null || true)
printf '%s\n' "$FM_WATCH_DELIVERY_IDENTITY" > "$WATCH_LOCK/pid-identity" 2>/dev/null || true
lock_alarm_tick
FM_LOCK_WAIT_TICK=watch_lock_wait_tick
if [ -n "$EVICTED_PID" ]; then
  echo "watcher: replaced stalled pid $EVICTED_PID (no CPU or beacon progress for ${WATCHER_STALL_BOUND}s; beacon ${EVICTED_BEAT_AGE}s)"
fi
WATCHER_RECOVERY_PENDING=0
if [ -n "${FM_LOCK_RECOVERED_PID:-}" ]; then
  WATCHER_RECOVERY_PENDING=1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" != 1 ] \
  && [ "${FM_WATCH_FOREGROUND_CHECKPOINT:-0}" != 1 ]; then
  if ! fm_recovery_marker_reopen_announced "$WATCHER_DOWNTIME_MARKER"; then
    echo "watcher: recovery state could not be reopened safely; retaining stale lock evidence" >&2
    FM_WATCH_STARTUP_FAILURE=1
    exit 1
  fi
fi
if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
  echo "watcher: recovery state could not be consumed safely; retaining stale lock evidence" >&2
  FM_WATCH_STARTUP_FAILURE=1
  exit 1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
  WATCHER_RECOVERY_PENDING=0
elif [ "$FM_RECOVERY_MARKER_ACTION" = recover ]; then
  WATCHER_RECOVERY_PENDING=1
fi
# Side-band ledger publication, detached from the poll loop.
#
# The poll loop owns the liveness beacon below, and fm-guard.sh reads that
# beacon's freshness as proof that supervision is alive. Publication is a
# side-band nicety bounded by FM_HOME_SUMMARY_TIMEOUT, but that bound is far
# larger than one poll and, in a home whose publication keeps failing, it is
# paid on every poll - so running it inline puts up to a full publication
# deadline between two beacon touches and can starve the guard's grace. Nothing
# in the poll depends on the ledger, so start it and move on: the beacon keeps
# advancing no matter how slow the publication is.
#
# The trade the detachment makes: a reader can briefly see a ledger that
# predates the event this poll just surfaced, where the inline call published
# first. Publication is eventually consistent by design and every reader
# re-derives current state from the owning home anyway, while beacon freshness
# is what the whole supervision chain rests on.
HOME_SUMMARY_PID=
home_summary_refresh_detached() {
  if [ -n "$HOME_SUMMARY_PID" ]; then
    if kill -0 "$HOME_SUMMARY_PID" 2>/dev/null; then
      return 0
    fi
    wait "$HOME_SUMMARY_PID" 2>/dev/null || true
    HOME_SUMMARY_PID=
  fi
  FM_HOME_SUMMARY_IF_IDLE=1 \
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort </dev/null >/dev/null 2>&1 &
  HOME_SUMMARY_PID=$!
}

# Open-work ledger refresh, detached for the same reason as the home summary: the
# reconciler can outlast the beacon grace, and the poll must keep advancing the
# beacon while it runs. The helper publishes state/open-loops.json atomically; the
# surfacing below reads that file, so a slow or failing helper never blocks a poll.
OPEN_LOOPS_PID=
open_loops_refresh_detached() {
  if [ -n "$OPEN_LOOPS_PID" ]; then
    if kill -0 "$OPEN_LOOPS_PID" 2>/dev/null; then
      return 0
    fi
    wait "$OPEN_LOOPS_PID" 2>/dev/null || true
    OPEN_LOOPS_PID=
  fi
  "$OPEN_LOOPS_BIN" --heartbeat </dev/null >/dev/null 2>&1 &
  OPEN_LOOPS_PID=$!
  [ -n "$(kv_get open_loops_started || true)" ] || kv_touch open_loops_started || true
}

# Review-agent selector evidence, detached for the same reason. It is dry-run only:
# it reads live quota and appends one record to state/review-agent-select.jsonl, and
# it has no way to write the no-mistakes config. A home with no dispatch rules has
# nothing to select from, so it is skipped rather than logging an error every beat.
REVIEW_SELECT_PID=
review_agent_select_detached() {
  [ -r "$CONFIG/crew-dispatch.json" ] || return 0
  [ -x "$REVIEW_SELECT_BIN" ] || return 0
  if [ -n "$REVIEW_SELECT_PID" ]; then
    if kill -0 "$REVIEW_SELECT_PID" 2>/dev/null; then
      return 0
    fi
    wait "$REVIEW_SELECT_PID" 2>/dev/null || true
    REVIEW_SELECT_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$REVIEW_SELECT_BIN" --dry-run --log </dev/null >/dev/null 2>&1 &
  REVIEW_SELECT_PID=$!
}

# Read-only guard workaround detection runs detached and single-flight for the
# same reason: a slow worktree read must never hold the poll or its beacon.
# Each heartbeat starts the next run, which publishes its report by rename to
# state/.guard-workarounds-next, so a reader sees only a complete report. The
# report is file output only: the watcher queues no wake for it.
GUARD_WORKAROUND_PID=
guard_workarounds_detached() {
  local out="$STATE/.guard-workarounds-next"
  if [ -n "$GUARD_WORKAROUND_PID" ]; then
    kill -0 "$GUARD_WORKAROUND_PID" 2>/dev/null && return 0
    wait "$GUARD_WORKAROUND_PID" 2>/dev/null || true
    GUARD_WORKAROUND_PID=
  fi
  rm -f "$out"
  { python3 "$SCRIPT_DIR/fm-guard-workarounds.py" --state "$STATE" >"$out.$$" \
      && mv -f "$out.$$" "$out"; } </dev/null >/dev/null 2>&1 &
  GUARD_WORKAROUND_PID=$!
}

# Finished-session cleanup, detached for the same reason as the ledgers above: a
# sweep that runs teardown can take minutes, and the poll must keep advancing the
# beacon. The sweep is single-flight on its own lock, and it only ever asks
# bin/fm-teardown.sh, which proves landing itself, so a missed or skipped tick
# loses nothing.
IDLE_REAP_PID=
idle_reap_tick() {
  local now
  [ "$IDLE_REAP_INTERVAL" -gt 0 ] || return 0
  fm_epoch_seconds_to now
  if [ -z "$IDLE_REAP_NEXT" ]; then
    IDLE_REAP_NEXT=$(kv_get idle_reap_next || true)
    case "$IDLE_REAP_NEXT" in
      ''|*[!0-9]*) IDLE_REAP_NEXT= ;;
      *) IDLE_REAP_NEXT=$((10#$IDLE_REAP_NEXT)) ;;
    esac
  fi
  if [ -z "$IDLE_REAP_NEXT" ]; then
    IDLE_REAP_NEXT=$((now + IDLE_REAP_INTERVAL))
    kv_set idle_reap_next "$IDLE_REAP_NEXT" || true
    return 0
  fi
  [ "$now" -ge "$IDLE_REAP_NEXT" ] || return 0
  IDLE_REAP_NEXT=$((now + IDLE_REAP_INTERVAL))
  kv_set idle_reap_next "$IDLE_REAP_NEXT" || true
  if [ -n "$IDLE_REAP_PID" ]; then
    if kill -0 "$IDLE_REAP_PID" 2>/dev/null; then
      return 0
    fi
    wait "$IDLE_REAP_PID" 2>/dev/null || true
    IDLE_REAP_PID=
  fi
  FM_HOME="$FM_HOME" "$IDLE_REAP_BIN" reap </dev/null >/dev/null 2>&1 &
  IDLE_REAP_PID=$!
}

# Merged-task copy pruning, detached and single-flight like the sweep above. A
# record in state/*.merge-prune is armed by the merge paths; while one exists the
# sweep is started at most once per FM_MERGE_PRUNE_INTERVAL and decides for
# itself which records are due. The sweep only ever asks bin/fm-teardown.sh (and
# its proofs in bin/fm-merge-prune-lib.sh), so a skipped or missed tick loses
# nothing.
MERGE_PRUNE_PID=
merge_prune_tick() {
  local now
  [ "$MERGE_PRUNE_INTERVAL" -gt 0 ] || return 0
  compgen -G "$STATE/*.merge-prune" >/dev/null || return 0
  fm_epoch_seconds_to now
  [ $((now - MERGE_PRUNE_LAUNCHED)) -ge "$MERGE_PRUNE_INTERVAL" ] || return 0
  if [ -n "$MERGE_PRUNE_PID" ]; then
    if kill -0 "$MERGE_PRUNE_PID" 2>/dev/null; then
      return 0
    fi
    wait "$MERGE_PRUNE_PID" 2>/dev/null || true
    MERGE_PRUNE_PID=
  fi
  MERGE_PRUNE_LAUNCHED=$now
  FM_HOME="$FM_HOME" "$MERGE_PRUNE_BIN" sweep </dev/null >/dev/null 2>&1 &
  MERGE_PRUNE_PID=$!
}

# The account-health probe is detached and single-flight like the sweeps above: it
# can wait on the network for its five-second deadline, and a missed tick loses
# nothing because the helper's state file, not this timer, dedupes the captain's
# alert. The helper owns every wake; a failed or hung probe never stops the poll.
TYPESAFE_HEALTH_PID=
typesafe_health_tick() {
  local now
  [ "$TYPESAFE_HEALTH_INTERVAL" -gt 0 ] || return 0
  fm_epoch_seconds_to now
  if [ -z "$TYPESAFE_HEALTH_NEXT" ]; then
    TYPESAFE_HEALTH_NEXT=$(kv_get typesafe_health_next || true)
    case "$TYPESAFE_HEALTH_NEXT" in
      ''|*[!0-9]*) TYPESAFE_HEALTH_NEXT= ;;
      *) TYPESAFE_HEALTH_NEXT=$((10#$TYPESAFE_HEALTH_NEXT)) ;;
    esac
  fi
  if [ -z "$TYPESAFE_HEALTH_NEXT" ]; then
    TYPESAFE_HEALTH_NEXT=$((now + TYPESAFE_HEALTH_INTERVAL))
    kv_set typesafe_health_next "$TYPESAFE_HEALTH_NEXT" || true
    return 0
  fi
  [ "$now" -ge "$TYPESAFE_HEALTH_NEXT" ] || return 0
  TYPESAFE_HEALTH_NEXT=$((now + TYPESAFE_HEALTH_INTERVAL))
  kv_set typesafe_health_next "$TYPESAFE_HEALTH_NEXT" || true
  if [ -n "$TYPESAFE_HEALTH_PID" ]; then
    if kill -0 "$TYPESAFE_HEALTH_PID" 2>/dev/null; then
      return 0
    fi
    wait "$TYPESAFE_HEALTH_PID" 2>/dev/null || true
    TYPESAFE_HEALTH_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$TYPESAFE_HEALTH_BIN" probe </dev/null >/dev/null 2>&1 &
  TYPESAFE_HEALTH_PID=$!
}

# Native census is single-flight and detached just like account health. Keep
# the due marker across watcher restarts and reuse the ordinary check cadence.
memory_health_tick() {
  local now next
  fm_epoch_seconds_to now
  next=$(kv_get memory_health_next || true)
  case "$next" in ''|*[!0-9]*) next=0 ;; esac
  [ "$now" -ge "$next" ] || return 0
  if [ -n "$MEMORY_HEALTH_PID" ]; then
    kill -0 "$MEMORY_HEALTH_PID" 2>/dev/null && return 0
    wait "$MEMORY_HEALTH_PID" 2>/dev/null || true
  fi
  kv_set memory_health_next "$((now + CHECK_INTERVAL))" || true
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$MEMORY_HEALTH_BIN" probe </dev/null >/dev/null 2>&1 &
  MEMORY_HEALTH_PID=$!
}

# The detached observer already appended its durable row. Present each queued
# memory row once, without appending it a second time: like
# procevent_surface_queued, a row whose wake was output is recorded as surfaced,
# so a handling successor or a re-arm before acknowledgement supervises instead
# of waking again. The marker keeps only still-queued sequence numbers.
MEMORY_HEALTH_SURFACED=
memory_health_surface() {
  local queue_json seen_vals res seq_line reason
  if [ "$_POLL_KV_VALID" -eq 1 ] && [ "${POLL_HAS_MEMORY_HEALTH_WAKE:-0}" -eq 0 ] && [ -z "$MEMORY_HEALTH_PID" ]; then
    return 0
  fi
  queue_json=$(_fm_wake_store wake list --readonly --state "$STATE" --json 2>/dev/null || echo '[]')
  [ "$queue_json" != "[]" ] || return 0
  seen_vals=$(kv_get seen_memory_health || true)
  res=$(printf '%s' "$queue_json" | python3 -c '
import json, os, sys
rows = json.loads(sys.stdin.buffer.read().decode("utf-8", "surrogateescape") or "[]")
mh = [r for r in rows if r.get("kind") == "check" and str(r.get("wake_key", "")).startswith("memory-health")]
if not mh:
    raise SystemExit(0)
with os.fdopen(3, "r", encoding="utf-8", errors="surrogateescape") as fh:
    seen = set(x.strip() for x in fh.read().splitlines() if x.strip())
reasons = [str(r.get("payload", "")) for r in mh if str(r.get("seq", "")) not in seen]
if not reasons:
    raise SystemExit(0)
print(" ".join(str(r.get("seq", "")) for r in mh))
print("; ".join(reasons))
' 3<<EOF 2>/dev/null || true
$seen_vals
EOF
)
  [ -n "$res" ] || return 0
  seq_line=${res%%$'\n'*}
  MEMORY_HEALTH_SURFACED=$(printf '%s\n' "$seq_line" | tr ' ' '\n')
  reason=${res#*$'\n'}
  [ -n "$reason" ] || return 0
  # shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
  FM_WAKE_POST_OUTPUT_ACTION=memory_health_after_output
  wake "$reason"
}

memory_health_after_output() {
  [ "$1" -eq 0 ] || return 0
  kv_set seen_memory_health "$MEMORY_HEALTH_SURFACED" || true
}

# The Lavish sweep is detached and single-flight like the sweeps above: it reads
# the session store and may stop listeners, and a missed tick loses nothing
# because the next one re-reads the same facts. Only the home's own sources are
# considered, and a refused or failed sweep never stops the poll.
LAVISH_AUTO_RETIRE_PID=
lavish_auto_retire_tick() {
  local now
  [ "$LAVISH_AUTO_RETIRE_INTERVAL" -gt 0 ] || return 0
  fm_epoch_seconds_to now
  if [ -z "$LAVISH_AUTO_RETIRE_NEXT" ]; then
    LAVISH_AUTO_RETIRE_NEXT=$(kv_get lavish_auto_retire_next || true)
    case "$LAVISH_AUTO_RETIRE_NEXT" in
      ''|*[!0-9]*) LAVISH_AUTO_RETIRE_NEXT= ;;
      *) LAVISH_AUTO_RETIRE_NEXT=$((10#$LAVISH_AUTO_RETIRE_NEXT)) ;;
    esac
  fi
  if [ -z "$LAVISH_AUTO_RETIRE_NEXT" ]; then
    LAVISH_AUTO_RETIRE_NEXT=$((now + LAVISH_AUTO_RETIRE_INTERVAL))
    kv_set lavish_auto_retire_next "$LAVISH_AUTO_RETIRE_NEXT" || true
    return 0
  fi
  [ "$now" -ge "$LAVISH_AUTO_RETIRE_NEXT" ] || return 0
  LAVISH_AUTO_RETIRE_NEXT=$((now + LAVISH_AUTO_RETIRE_INTERVAL))
  kv_set lavish_auto_retire_next "$LAVISH_AUTO_RETIRE_NEXT" || true
  if [ -n "$LAVISH_AUTO_RETIRE_PID" ]; then
    if kill -0 "$LAVISH_AUTO_RETIRE_PID" 2>/dev/null; then
      return 0
    fi
    wait "$LAVISH_AUTO_RETIRE_PID" 2>/dev/null || true
    LAVISH_AUTO_RETIRE_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$LAVISH_AUTO_RETIRE_BIN" sweep --auto </dev/null >/dev/null 2>&1 &
  LAVISH_AUTO_RETIRE_PID=$!
}

# The standing GitHub accounting owner is host-wide evidence, so only a primary
# home keeps it running, never a secondmate or a disposable lab. Each cycle asks
# the owner's own idempotent start, detached and single-flight, so a reboot or a
# crash recovers at the next cycle and a running owner is left alone. A busy start
# (exit 75, a held lock) changes nothing and the next cycle asks again. A failed
# start wakes once; the marker holds later attempts to one per retry interval and
# keeps them silent, across watcher restarts, until a start succeeds.
GITHUB_ACCOUNTING_PID=
github_accounting_tick() {
  local status=0 reason
  [ "${FM_GITHUB_ACCOUNTING:-1}" != 0 ] || return 0
  [ ! -e "$FM_HOME/.fm-secondmate-home" ] && [ ! -e "$FM_HOME/.fm-lab-home" ] || return 0
  if [ -n "$GITHUB_ACCOUNTING_PID" ]; then
    kill -0 "$GITHUB_ACCOUNTING_PID" 2>/dev/null && return 0
    wait "$GITHUB_ACCOUNTING_PID" 2>/dev/null || status=$?
    GITHUB_ACCOUNTING_PID=
    if [ "$status" -eq 0 ]; then
      kv_del github_accounting_start_failed
    elif [ "$status" -eq 75 ]; then
      :
    elif kv_get github_accounting_start_failed >/dev/null 2>&1; then
      kv_touch github_accounting_start_failed || true
    else
      reason="check: github-accounting owner failed to start: exit=$status; owner stderr: $STATE/github-accounting/owner.log; retries every ${GITHUB_ACCOUNTING_RETRY_SECS}s without another wake"
      fm_wake_append check github-accounting-start-failed "$reason" || exit 1
      kv_touch github_accounting_start_failed || true
      wake "$reason"
    fi
  fi
  [ "$(kv_age github_accounting_start_failed)" -ge "$GITHUB_ACCOUNTING_RETRY_SECS" ] || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$GITHUB_ACCOUNTING_BIN" start </dev/null >/dev/null 2>&1 &
  GITHUB_ACCOUNTING_PID=$!
}

# Surface the ledger so overdue work cannot be dropped silently. A new or changed
# overdue row wakes firstmate at once as open-loop-ledger; the periodic waiting list
# is its own open-loop-ledger-resurface wake every OPEN_LOOPS_RESURFACE seconds,
# whose marker only that wake restamps; a ledger the helper stopped publishing is
# its own wake.
# The durable row is appended before wake() exits, and firstmate's acknowledgement clears it.
open_loops_stale_wake() {  # <ledger-path>
  local reason
  ! kv_get open_loops_stale_surfaced >/dev/null 2>&1 \
    || [ "$(kv_age open_loops_stale_surfaced)" -ge "$OPEN_LOOPS_RESURFACE" ] || return 0
  reason="check: open-loop-ledger-stale (reconciler stopped publishing; run bin/fm-open-loops.sh)"
  fm_wake_append check open-loop-ledger-stale "$reason" || exit 1
  kv_touch open_loops_stale_surfaced || true
  wake "$reason"
}
open_loops_surface() {
  local ledger="$STATE/open-loops.json" ids digest previous overdue reason
  if [ -f "$ledger" ] && [ ! -L "$ledger" ]; then
    [ "$(age_of "$ledger")" -lt $((OPEN_LOOPS_INTERVAL * 3)) ] || open_loops_stale_wake "$ledger"
  else
    # No ledger yet: only a helper that was started and never published is stale.
    ! kv_get open_loops_started >/dev/null 2>&1 \
      || [ "$(kv_age open_loops_started)" -lt $((OPEN_LOOPS_INTERVAL * 3)) ] \
      || open_loops_stale_wake "$ledger"
    return 0
  fi
  # Keep the legacy display-field identity and append the producer's opaque
  # current-row token; never infer an opening from mutable source or handling history.
  if ! declare -F fm_open_loops_extract_overdue_ids >/dev/null 2>&1; then
    # shellcheck source=bin/fm-open-loops-validate-lib.sh
    . "$SCRIPT_DIR/fm-open-loops-validate-lib.sh"
  fi
  ids=$(fm_open_loops_extract_overdue_ids "$ledger") || return 0
  if [ -f "$ledger" ] && [ ! -L "$ledger" ] \
    && [ "$(age_of "$ledger")" -lt $((OPEN_LOOPS_INTERVAL * 3)) ]; then
    kv_del open_loops_stale_surfaced
  fi
  [ -n "$ids" ] || { kv_del open_loops_surfaced; kv_del open_loops_resurfaced; return 0; }
  digest=$(printf '%s\n' "$ids" | cksum | awk '{print $1 "-" $2}')
  previous=$(kv_get open_loops_surfaced || true)
  overdue=$(printf '%s\n' "$ids" | wc -l | tr -d '[:space:]')
  reason=
  if [ "$previous" != "$digest" ]; then
    reason="check: open-loop-ledger ($overdue overdue assigned obligations; read state/open-loops.json)"
    fm_wake_append check open-loop-ledger "$reason" || exit 1
    kv_set open_loops_surfaced "$digest" || true
    kv_get open_loops_resurfaced >/dev/null 2>&1 || kv_touch open_loops_resurfaced || true
  fi
  # A changed row must not postpone a due periodic list. Publish both durable
  # records before wake() exits; only the periodic record restamps its timer.
  if ! kv_get open_loops_resurfaced >/dev/null 2>&1 || [ "$(kv_age open_loops_resurfaced)" -ge "$OPEN_LOOPS_RESURFACE" ]; then
    reason="check: open-loop-ledger-resurface ($overdue overdue assigned obligations; periodic waiting list)"
    fm_wake_append check open-loop-ledger-resurface "$reason" || exit 1
    kv_touch open_loops_resurfaced || true
  fi
  [ -z "$reason" ] || wake "$reason"
}

# One reconcile pass can wait on a single shared launch-confirmation window of up
# to FM_PROCEVENT_LAUNCH_CONFIRM_MAX_SECONDS (600 s), longer than the beacon
# grace. Results are durable and observed below on every poll, so restarting
# sources need not hold the beacon path hostage to that window.
PROCEVENT_RECONCILE_PID=
procevent_reconcile_detached() {
  if [ -n "$PROCEVENT_RECONCILE_PID" ]; then
    kill -0 "$PROCEVENT_RECONCILE_PID" 2>/dev/null && return 0
    wait "$PROCEVENT_RECONCILE_PID" 2>/dev/null || true
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-procevent.sh" reconcile </dev/null >/dev/null 2>&1 &
  PROCEVENT_RECONCILE_PID=$!
}

RECONCILE_REQUEST_PID=
reconcile_requests_pending() {
  local request
  [ -d "$STATE/reconcile-notify" ] && [ ! -L "$STATE/reconcile-notify" ] || return 1
  for request in \
    "$STATE/reconcile-notify"/.processing-request-*.json \
    "$STATE/reconcile-notify"/request-*.json; do
    [ -f "$request" ] && [ ! -L "$request" ] && return 0
  done
  return 1
}

reconcile_requests_detached() {
  if [ -n "$RECONCILE_REQUEST_PID" ]; then
    if kill -0 "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      return 0
    fi
    if ! wait "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      triage_log "secondmate reconcile notify request deferred"
    fi
    RECONCILE_REQUEST_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-secondmate-reconcile.sh" process-requests </dev/null >/dev/null 2>&1 &
  RECONCILE_REQUEST_PID=$!
}

PR_POLL_CONTROL_LOCK=
PR_POLL_PUBLISH_LOCK=

pr_poll_control_release() {
  [ -z "$PR_POLL_CONTROL_LOCK" ] || fm_lock_release "$PR_POLL_CONTROL_LOCK" || return 1
  PR_POLL_CONTROL_LOCK=
}

pr_poll_publish_release() {
  [ -z "$PR_POLL_PUBLISH_LOCK" ] || fm_lock_release "$PR_POLL_PUBLISH_LOCK" || return 1
  PR_POLL_PUBLISH_LOCK=
}

watcher_cleanup() {
  local cleanup_status=0 owns_lock=0 transition=release-lock
  # A stop that lands inside `read -t` runs this cleanup inside that read, whose
  # timeout must not end it while it waits for a check launcher to finish. Bash
  # 5 checks the read's deadline at every signal check and jumps back into the
  # read, abandoning this cleanup and the stop; any new read builtin disarms
  # that deadline. Bash 3.2 delivers it as SIGALRM instead.
  read -r _ < /dev/null || true
  trap '' ALRM
  FM_LOCK_WAIT_TICK=
  pr_poll_publish_release || cleanup_status=1
  pr_poll_control_release || cleanup_status=1
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "${WATCHER_PID:-}" ]; then
    owns_lock=1
    if [ "${WATCHER_RECOVERY_PENDING:-0}" -eq 1 ] \
      && [ "${FM_WATCH_DELIVERED_REASON:-}" = "check: rearm-resurface" ]; then
      transition=release-lock-existing
    fi
  fi
  fm_active_check_stop || cleanup_status=1
  fm_check_output_cleanup
  fm_capture_output_cleanup
  watcher_status_span_cleanup
  fm_custom_check_snapshot_cleanup
  rm -f "$(status_cap_handoff_path)" "$(status_cap_handoff_path).tmp"
  if [ "$owns_lock" -eq 1 ] \
    && ! fm_recovery_transition "$WATCHER_DOWNTIME_MARKER" "$transition" "$WATCH_LOCK" \
      downtime "$CLEANUP_LOCK_BOUND"; then
    echo "watcher: recovery state could not be persisted; retaining stale lock evidence" >&2
    cleanup_status=1
  fi
  return "$cleanup_status"
}
trap watcher_cleanup EXIT
watcher_stop_signals

watcher_beat force
_poll_snapshot_refresh
_POLL_SNAPSHOT_FRESH=1
if [ "$_POLL_KV_VALID" -ne 1 ] || [ "${_POLL_SET_LAST_HEARTBEAT:-0}" != 1 ]; then
  kv_touch last_heartbeat || true
fi


# Shared by both the first-notification and already-notified paths below so
# the retirement sequence (bin/fm-pr-lib.sh) is stated once.
retire_merged_pr_poll() {  # <id>
  local id=$1
  if fm_pr_poll_retirement_publish "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" merged; then
    fm_pr_poll_retirement_recover_one "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
      || triage_log "merged PR poll retirement remains recoverable for $id"
  else
    triage_log "merged PR poll retirement deferred because its canonical snapshot changed for $id"
  fi
}

# A poll armed before a state volume remount can fail capture only because its
# registration names the old device number; bin/fm-pr-lib.sh
# fm_pr_poll_registration_rerecord_device owns the proof and the rewrite.
# Returns 0 when a re-record was attempted under the control lock, so the caller
# captures again whatever the outcome: a concurrent re-arm may have published a
# valid poll instead, and the strict capture decides either way.
rerecord_device_shifted_pr_poll() {  # <id>
  local id=$1
  fm_pr_poll_registration_device_shifted "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
  PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_PUBLISH_LOCK" || exit 1
  if fm_pr_poll_registration_rerecord_device "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
    triage_log "re-recorded PR poll identity for $id after its state volume device number changed"
  else
    triage_log "PR poll identity for $id was not re-recorded; the locked proof or rewrite did not hold"
  fi
  pr_poll_publish_release || exit 1
  pr_poll_control_release || exit 1
  return 0
}

resurface_after_downtime() {
  # Handling successors already have a predecessor-delivered wake on the way.
  # Re-announcing from this cycle is what turned a lost handshake into an
  # unbounded recovery loop; stay in the poll loop and supervise instead.
  if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
    return 0
  fi
  if [ "$WATCHER_RECOVERY_PENDING" -ne 1 ]; then
    if [ "$_POLL_KV_VALID" -eq 1 ] && [ "${POLL_HAS_RECOVERY:-0}" -eq 0 ] \
      && [ ! -e "$WATCHER_DOWNTIME_MARKER" ]; then
      return 0
    fi
    if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
      echo "watcher: recovery state could not be consumed safely" >&2
      exit 1
    fi
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || return 0
  fi
  WATCHER_RECOVERY_PENDING=1
  wake "check: rearm-resurface"
}

PRELUDE_MAX_DEFER=3
SIGNAL_PHASE_FIRST=0
PRELUDE_NEXT_STEP=
PRELUDE_IN_PROGRESS=0
PRELUDE_DIRTY=0
SIGNAL_PHASE_DELIVERY_ONLY=0
SIGNAL_PHASE_NO_LINGER=0
SIGNAL_PHASE_QUEUED_REASON=

# Loads the persisted count into PRELUDE_DEFER_COUNT without a subshell: absent
# reads 0, anything unreadable or non-numeric reads as the bound (work owed).
prelude_defer_load() {
  local n=
  PRELUDE_DEFER_COUNT=0
  if n=$(kv_get prelude_deferred); then
    case "$n" in
      0|1|2) PRELUDE_DEFER_COUNT=$n ;;
      *) PRELUDE_DEFER_COUNT=$PRELUDE_MAX_DEFER ;;
    esac
  fi
  if kv_get prelude_progress >/dev/null 2>&1; then
    PRELUDE_DEFER_COUNT=$PRELUDE_MAX_DEFER
  fi
}

# Called just before a signal wake exits the cycle: when that wake skipped the
# cycle's other work, count it toward the bound above.
signal_phase_note_deferred_prelude() {
  [ "$SIGNAL_PHASE_FIRST" -eq 1 ] || return 0
  prelude_defer_load
  kv_set prelude_deferred "$((PRELUDE_DEFER_COUNT + 1))" 2>/dev/null || true
  return 0
}

prelude_step_begin() {
  [ "$PRELUDE_STEP" -le "$1" ] || return 1
  PRELUDE_NEXT_STEP=$(($1 + 1))
}

prelude_step_commit() {
  [ -n "$PRELUDE_NEXT_STEP" ] || return 0
  if [ "${PRELUDE_DIRTY:-0}" -eq 1 ]; then
    kv_set prelude_progress "$PRELUDE_NEXT_STEP" || return 1
  fi
  PRELUDE_STEP=$PRELUDE_NEXT_STEP
}

# The sweep a released wake left unfinished (Main 3345 (1)): its token, the check it resumes at, the running Firstmate session (its session-lock pid and
# that process's identity, fm_pid_identity) and that check's registration (its trusted hash and the trust record's inode and mtime). It is kept until that sweep completes,
# however long Firstmate's turn on the released wake took, so a busy sweep never starts over and starves the check it stopped before. A record of another
# or ended session (a restart, a reboot, an outage), or of a check that changed, was removed, re-armed or is no longer trusted, is dropped, and a new
# sweep starts from its first check with a new token.
sweep_session_identity() {
  local pid identity
  pid=$(cat "$STATE/.lock" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  identity=$(fm_pid_identity "$pid") || return 1
  [ -n "$identity" ] || return 1
  printf '%s %s\n' "$pid" "${identity//$'\n'/ }"
}
sweep_check_identity() {  # <check path>
  local id trust inode mtime
  id=$(basename "$1" .check.sh)
  fm_custom_check_registered "$STATE" "$id" || return 1
  trust="$STATE/$id.check-trust"
  inode=$(fm_pr_file_inode "$trust") && mtime=$(stat_mtime "$trust") || return 1
  [ -n "$inode" ] && [ -n "$mtime" ] || return 1
  printf '%s %s %s\n' "$FM_CUSTOM_CHECK_HASH" "$inode" "$mtime"
}
sweep_resume_save() {  # <check path>
  local session check val
  if ! session=$(sweep_session_identity) || ! check=$(sweep_check_identity "$1"); then
    kv_del check_sweep_resume
    return 0
  fi
  val=$(printf '%s\n%s\n%s\n%s' "$FM_CHECK_SWEEP" "$1" "$session" "$check")
  kv_set check_sweep_resume "$val" || return 1
}
sweep_resume_load() {
  local raw token='' check='' session='' identity='' current
  SWEEP_RESUME_TOKEN='' SWEEP_RESUME_CHECK=''
  raw=$(kv_get check_sweep_resume) || return 1
  { IFS= read -r token && IFS= read -r check && IFS= read -r session && IFS= read -r identity; } <<EOF \
    || { kv_del check_sweep_resume; return 1; }
$raw
EOF
  case "$token" in ''|*[!A-Za-z0-9.]*) kv_del check_sweep_resume; return 1 ;; esac
  case "$check" in "$STATE"/*.check.sh) ;; *) kv_del check_sweep_resume; return 1 ;; esac
  if ! current=$(sweep_session_identity) || [ -z "$session" ] || [ "$current" != "$session" ] \
    || ! current=$(sweep_check_identity "$check") || [ -z "$identity" ] || [ "$current" != "$identity" ]; then
    kv_del check_sweep_resume
    return 1
  fi
  SWEEP_RESUME_TOKEN=$token SWEEP_RESUME_CHECK=$check
}
# What a sweep reports once its checks have run, or when it releases a wake early: the rejected unauthenticated checks it met, then contribution output.
sweep_release_pending() {
  local reason
  if [ -n "$rejected_checks" ]; then
    reason="check: rejected unauthenticated state checks:$rejected_checks"
    fm_wake_append check unauthenticated-state-checks "$reason" || exit 1
    [ -n "$check_wake_reason" ] || check_wake_reason=$reason
    rejected_checks=
  fi
  if [ -n "$contribution_check_output" ]; then
    [ -n "$check_wake_reason" ] || check_wake_reason=$contribution_check_output
  fi
}

signal_phase_flush() {
  SIGNAL_PHASE_DELIVERY_ONLY=1
  signal_phase
  SIGNAL_PHASE_DELIVERY_ONLY=0
}
signal_phase_note_queued() {
  local f
  local -a queued_files
  [ -n "$SIGNAL_PHASE_QUEUED_REASON" ] || SIGNAL_PHASE_QUEUED_REASON=signal:
  read -r -a queued_files <<< "$1"
  for f in "${queued_files[@]}"; do
    case " ${SIGNAL_PHASE_QUEUED_REASON#signal:} " in
      *" $f "*) ;;
      *) SIGNAL_PHASE_QUEUED_REASON="$SIGNAL_PHASE_QUEUED_REASON $f" ;;
    esac
  done
  if [ "$SIGNAL_PHASE_DELIVERY_ONLY" -eq 1 ]; then
    if ! kv_set watch_late_signals "${SIGNAL_PHASE_QUEUED_REASON#signal:}" 2>/dev/null; then
      FM_WAKE_AFTER_OUTPUT_ACTION=
      if [ -n "$FM_WAKE_POST_OUTPUT_ACTION" ]; then
        "$FM_WAKE_POST_OUTPUT_ACTION" 1 || true
        FM_WAKE_POST_OUTPUT_ACTION=
      fi
      wake "$SIGNAL_PHASE_QUEUED_REASON"
    fi
  fi
  return 0
}

watch_before_wake() {
  # A wake from a tick inside an owned capture's wait ends that capture first, so the
  # flush below and the exit never nest a capture in it or leave its group running.
  fm_active_check_stop || exit 1
  if [ "${PRELUDE_IN_PROGRESS:-0}" -eq 1 ] && [ "${PRELUDE_DIRTY:-0}" -eq 0 ]; then
    kv_set prelude_progress "${PRELUDE_STEP:-1}" >/dev/null 2>&1 || true
    PRELUDE_DIRTY=1
  fi
  fm_check_output_cleanup
  watcher_status_span_cleanup
  [ -n "$FM_WAKE_POST_OUTPUT_ACTION" ] || status_cap_tick
  case "$1" in
    signal:*) ;;
    *) signal_phase_flush ;;
  esac
}

signal_phase_follow_up() {
  local files queued f reason=signal:
  local -a late_files
  files=$(kv_get watch_late_signals 2>/dev/null) || return 0
  queued=$(fm_wake_queued_keys signal) || exit 1
  read -r -a late_files <<< "$files"
  for f in "${late_files[@]}"; do
    case $'\n'"$queued"$'\n' in
      *$'\n'"${f##*/}"$'\n'*) reason="$reason $f" ;;
    esac
  done
  [ "$reason" = signal: ] || wake "$reason"
  _fm_wake_store timers kv-del --state "$STATE" watch_late_signals >/dev/null || exit 1
}

watch_after_wake() {
  [ "$1" -eq 0 ] || return 0
  case "$FM_WATCH_DELIVERED_REASON" in
    signal:*) kv_del watch_late_signals ;;
  esac
  [ "$2" -eq 0 ] || return 0
  PRELUDE_DIRTY=1
  prelude_step_commit
}

prelude_seed_initial_cadences() {
  local now next payload='' comma=''
  [ "$_POLL_KV_VALID" -eq 1 ] || return 0
  fm_epoch_seconds_to now
  if [ "$IDLE_REAP_INTERVAL" -gt 0 ] && [ -z "$IDLE_REAP_NEXT" ] && [ "${_POLL_SET_IDLE_REAP_NEXT:-0}" = 0 ]; then
    next=$((now + IDLE_REAP_INTERVAL))
    IDLE_REAP_NEXT=$next
    _kv_cache_put IDLE_REAP_NEXT 1 "$next" 0 "$now"
    payload="${payload}${comma}\"idle_reap_next\":\"$next\""
    comma=','
  fi
  if [ "$TYPESAFE_HEALTH_INTERVAL" -gt 0 ] && [ -z "$TYPESAFE_HEALTH_NEXT" ] && [ "${_POLL_SET_TYPESAFE_HEALTH_NEXT:-0}" = 0 ]; then
    next=$((now + TYPESAFE_HEALTH_INTERVAL))
    TYPESAFE_HEALTH_NEXT=$next
    _kv_cache_put TYPESAFE_HEALTH_NEXT 1 "$next" 0 "$now"
    payload="${payload}${comma}\"typesafe_health_next\":\"$next\""
    comma=','
  fi
  if [ "$LAVISH_AUTO_RETIRE_INTERVAL" -gt 0 ] && [ -z "$LAVISH_AUTO_RETIRE_NEXT" ] && [ "${_POLL_SET_LAVISH_AUTO_RETIRE_NEXT:-0}" = 0 ]; then
    next=$((now + LAVISH_AUTO_RETIRE_INTERVAL))
    LAVISH_AUTO_RETIRE_NEXT=$next
    _kv_cache_put LAVISH_AUTO_RETIRE_NEXT 1 "$next" 0 "$now"
    payload="${payload}${comma}\"lavish_auto_retire_next\":\"$next\""
    comma=','
  fi
  [ -z "$payload" ] || _fm_wake_store timers kv-set-batch --state "$STATE" "{$payload}" >/dev/null || true
}

prelude_phase() {
  local PRELUDE_STEP=1 check_wake_reason='' saved_step='' step10_has_work=0
  PRELUDE_IN_PROGRESS=1
  PRELUDE_DIRTY=0
  if saved_step=$(kv_get prelude_progress 2>/dev/null); then
    PRELUDE_STEP=$saved_step
    case "$PRELUDE_STEP" in 1|2|3|4|5|6|7|8|9|10|11) ;; *) PRELUDE_STEP=1 ;; esac
    PRELUDE_DIRTY=1
  fi
  if prelude_step_begin 1; then
    open_loops_surface
    prelude_step_commit || exit 1
  fi
  watcher_beat
  prelude_seed_initial_cadences
  idle_reap_tick
  merge_prune_tick
  typesafe_health_tick
  memory_health_tick
  memory_health_surface
  lavish_auto_retire_tick
  github_accounting_tick

  # Bearings publishes reconcile asks as local one-shot request files and
  # returns before any mate delivery. Supervision owns their later delivery;
  # a skipped or failed request remains durable for another poll.
  if prelude_step_begin 2; then
    if reconcile_requests_pending; then
      reconcile_requests_detached
    fi
    prelude_step_commit || exit 1
  fi
  watcher_beat

  # Parent-owned secondmate pending-reply reconciliation: resolve correlated
  # parent reports, observe backend busy/idle turn completion, send one recovery
  # repost after grace, and escalate once if the recovery turn is also missed.
  # No conversation scraping; unresolved records are never silently expired.
  if prelude_step_begin 3; then
    if [ "$PRELUDE_DIRTY" -eq 0 ] && compgen -G "$STATE/pending-replies/*" >/dev/null 2>&1; then
      kv_set prelude_progress 3 || exit 1
      PRELUDE_DIRTY=1
    fi
    fm_pending_reply_tick "$STATE" || true
    prelude_step_commit || exit 1
  fi
  watcher_beat

  if prelude_step_begin 4; then
    secondmate_liveness_tick || {
      echo "watcher: secondmate liveness check failed" >&2
      exit 1
    }
    prelude_step_commit || exit 1
  fi
  watcher_beat
  if prelude_step_begin 5; then
    session_end_relaunch_tick || {
      echo "watcher: session-end relaunch check failed" >&2
      exit 1
    }
    prelude_step_commit || exit 1
  fi
  watcher_beat


  # A live secondmate endpoint does not prove that its own wake loop is alive.
  # Observe the foreign queue before the rest of this cycle so an aged row wakes
  # the parent without consuming or rewriting the receiving home's record.
  if prelude_step_begin 6; then
    secondmate_wake_stall_tick || {
      echo "watcher: secondmate wake-loop observation failed" >&2
      exit 1
    }
    prelude_step_commit || exit 1
  fi
  watcher_beat

  # Process-to-event liveness repair. This never discovers a result by polling:
  # each registered source has its own child blocking on that source, and this
  # only republishes results already captured durably and restarts a source
  # whose owner is gone. It is a no-op with nothing registered.
  if prelude_step_begin 7; then
    if [ -d "$STATE/procevent" ]; then
      procevent_reconcile_detached
    fi
    if [ "$_POLL_KV_VALID" -ne 1 ] || [ "${POLL_HAS_PROCEVENT_WAKE:-0}" -eq 1 ] || [ -d "$STATE/procevent" ]; then
      procevent_surface_queued
    fi
    prelude_step_commit || exit 1
  fi

  # A process-event result carries richer adapter-owned wake context than the
  # generic recovery reason, so give that owner first refusal.
  if prelude_step_begin 8; then
    resurface_after_downtime
    prelude_step_commit || exit 1
  fi

  # The existing poll loop also owns the bounded inactive-outcome cadence.
  # This is mechanical and silent unless a durable terminal-outcome obligation
  # was created, so quiet cycles never wake firstmate or consume model tokens.
  if prelude_step_begin 9; then
    inactive_out=
    if inactive_out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-inactive-reconcile.sh" scan 2>/dev/null); then
      if [ -n "$inactive_out" ]; then
        wake "check: inactive-outcome"
      fi
    else
      triage_log "inactive-outcome reconciliation unavailable"
    fi
    if [ "$(kv_age last_check)" -ge "$CHECK_INTERVAL" ] \
      && { compgen -G "$STATE/*.check.sh" >/dev/null 2>&1 || kv_get check_sweep_resume >/dev/null 2>&1; }; then
      signal_phase_flush
    fi
    prelude_step_commit || exit 1
  fi
  watcher_beat

  # Slow per-task checks (firstmate writes these, e.g. a merged-PR poll).
  # Time-based via last_check KV timestamp so the cadence survives watcher restarts.
  if prelude_step_begin 10 && [ "$(kv_age last_check)" -ge "$CHECK_INTERVAL" ]; then
    if compgen -G "$STATE/*.check.sh" >/dev/null 2>&1 \
      || compgen -G "$STATE/*.check-stopped" >/dev/null 2>&1 \
      || kv_get check_sweep_resume >/dev/null 2>&1; then
      step10_has_work=1
      if [ "$PRELUDE_DIRTY" -eq 0 ]; then
        kv_set prelude_progress 10 || exit 1
        PRELUDE_DIRTY=1
      fi
    else
      step10_has_work=0
    fi
    if [ "$step10_has_work" -eq 1 ]; then
    rejected_checks=
    contribution_check_output=
    # One token for this sweep, the same for every check in it and new for the next sweep: a check that leaves work to a later check of the same sweep
    # (the Slack plane's owner check to the second person's) binds it to this token, so work left by an earlier, interrupted sweep is never taken for this one.
    # A sweep that released a queued wake before the second person's check (below) is resumed here, at that check, with its own token.
    resume_from=
    if sweep_resume_load; then
      FM_CHECK_SWEEP=$SWEEP_RESUME_TOKEN
      resume_from=$SWEEP_RESUME_CHECK
    else
      FM_CHECK_SWEEP="${WATCHER_PID:-$$}.$(date +%s).$RANDOM"
    fi
    export FM_CHECK_SWEEP
    for stopped in "$STATE"/*.check-stopped; do
      [ -e "$stopped" ] || continue
      [ -e "${stopped%-stopped}.sh" ] || rm -f -- "$stopped"
    done
    for c in "$STATE"/*.check.sh; do
      signal_phase_flush
      [ -e "$c" ] || continue
      if [ -n "$resume_from" ]; then
        # A resumed sweep: every check before the one it stopped at already ran, with this token, and its output is queued.
        if [[ "$c" < "$resume_from" ]]; then continue; fi
        resume_from=
      elif [ "$(basename "$c")" = slacksecond.check.sh ] && [ -n "$check_wake_reason" ]; then
        # Main 3345 (1): the second person's Slack check never holds a wake an earlier check of this sweep queued (the owner's Slack wake above all):
        # that wake is released now, and the next watcher run resumes this sweep here, with this sweep's token, so their check still takes the owner
        # check's hand-over of the same sweep and no earlier check runs twice. The sweep is not complete, so .last-check is not touched.
        sweep_resume_save "$c" || exit 1
        sweep_release_pending
        wake "$check_wake_reason"
      fi
      watcher_beat
      is_pr_poll=0
      check_events=0
      if [ "$(basename "$c")" = x-watch.check.sh ]; then
        if fmx_poll_shim_valid "$c" "$FM_HOME" "$FM_ROOT" \
          && [ -f "$FM_ROOT/bin/fm-x-poll.sh" ] && [ ! -L "$FM_ROOT/bin/fm-x-poll.sh" ]; then
          FM_HOME="$FM_HOME" run_check_capture x-watch "$FM_ROOT/bin/fm-x-poll.sh" || exit 1
          out=$FM_CHECK_RESULT
        else
          rejected_checks="$rejected_checks $c"
          continue
        fi
      else
        id=$(basename "$c" .check.sh)
        if fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
          || { rerecord_device_shifted_pr_poll "$id" \
            && fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; }; then
          is_pr_poll=1
          provider=$FM_PR_POLL_SNAPSHOT_PROVIDER
          url=$FM_PR_POLL_SNAPSHOT_URL
          host=$FM_PR_POLL_SNAPSHOT_HOST
          path=$FM_PR_POLL_SNAPSHOT_PATH
          number=$FM_PR_POLL_SNAPSHOT_NUMBER
          PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
          fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
          if ! fm_pr_poll_snapshot_matches "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
            pr_poll_control_release || exit 1
            triage_log "PR poll for $id changed before its validated check; skipping the stale snapshot"
            continue
          fi
          run_check_capture "$id" "$SCRIPT_DIR/fm-pr-poll.sh" --validated \
            "$provider" "$url" "$host" "$path" "$number" || exit 1
          out=$FM_CHECK_RESULT
        elif fm_custom_check_snapshot_prepare "$STATE" "$id"; then
          custom_snapshot=$FM_CUSTOM_CHECK_SNAPSHOT
          [ "$id" = contributions ] || check_events=1
          FM_CHECK_EVENT_OUTPUT=$check_events run_check_capture "$id" "$custom_snapshot" || exit 1
          out=$FM_CHECK_RESULT
          fm_custom_check_snapshot_cleanup
        else
          fm_custom_check_snapshot_cleanup
          rejected_checks="$rejected_checks $c"
          continue
        fi
      fi
      [ -z "$FM_CHECK_STOP_NOTICE" ] || { out=$FM_CHECK_STOP_NOTICE; check_events=0; }
      if [ -n "$out" ]; then
        if [ "$(basename "$c")" = contributions.check.sh ]; then
          contribution_check_output=
          contribution_check_diagnostics=
          while IFS= read -r contribution_check_line; do
            case "$contribution_check_line" in
              'contribution-wake: check: contributions '*)
                contribution_check_output="${contribution_check_output}${contribution_check_line#contribution-wake: }"$'\n'
                ;;
              *) contribution_check_diagnostics="${contribution_check_diagnostics}${contribution_check_line}"$'\n' ;;
            esac
          done <<EOF
$out
EOF
          if [ -n "$contribution_check_diagnostics" ]; then
            out=${contribution_check_diagnostics%$'\n'}
          elif [ -n "$contribution_check_output" ]; then
            continue
          fi
        fi
        reason="check: $c: $out"
        if [ "$is_pr_poll" -eq 1 ] && [ "$out" = merged ]; then
          if [ "$(fm_meta_get "$STATE/$id.meta" kind)" = secondmate ]; then
            # A merge poll armed on a secondmate is residue: the mate is a
            # persistent worker, never landed work, and the merge it detected
            # belongs to a task in the mate's own home. Retire the poll with no
            # outcome and no wake; bin/fm-pr-check.sh refuses to arm another.
            retire_merged_pr_poll "$id"
            pr_poll_control_release || exit 1
            triage_log "retired a merge poll armed on secondmate $id without reporting an outcome"
            continue
          fi
          if ! fm_merge_authority_read "$STATE" "$id" \
              "$provider" "$host" "$path" "$number"; then
            triage_log "no matching persisted merge authority for $id; recording an external merge outcome"
          fi
          merge_authority=$FM_MERGE_AUTHORITY
          merge_authority_record_identity=$FM_MERGE_AUTHORITY_RECORD_IDENTITY
          merge_outcome_rc=0
          fm_merge_outcome_report "$FM_HOME" "$STATE" "$id" "$url" poll \
            "$merge_authority" || merge_outcome_rc=$?
          if [ "$merge_outcome_rc" -ne 0 ]; then
            triage_log "merge outcome for $id could not be recorded (rc=$merge_outcome_rc)"
            exit 1
          fi
          if [ -n "$merge_authority_record_identity" ] \
            && ! fm_merge_authority_remove_if_matches "$STATE" "$id" \
              "$provider" "$host" "$path" "$number" "$merge_authority" \
              "$merge_authority_record_identity"; then
            triage_log "published merge outcome for $id but could not retire its authority record"
            exit 1
          fi
          retire_merged_pr_poll "$id"
          pr_poll_control_release || exit 1
          # Arm only: this loop just held the task control lock that teardown
          # takes, so the detached sweep makes the attempt on a later tick.
          FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
            "$MERGE_PRUNE_BIN" arm "$id" </dev/null >/dev/null 2>&1 || true
          if [ "$FM_MERGE_OUTCOME_ALREADY_RECORDED" = true ]; then
            triage_log "absorbed duplicate merged PR poll result for $id"
            continue
          fi
          [ -n "$check_wake_reason" ] || check_wake_reason=$reason
          continue
        fi
        pr_poll_control_release || exit 1
        if [ "$check_events" -eq 1 ]; then
          fm_check_queue_output "$c" "$out" || exit 1
          [ -n "$check_wake_reason" ] || check_wake_reason=$FM_CHECK_WAKE_REASON
        else
          fm_wake_append check "$c" "$reason" || exit 1
          [ -n "$check_wake_reason" ] || check_wake_reason=$reason
        fi
      fi
      pr_poll_control_release || exit 1
    done
    sweep_release_pending
    signal_phase_flush
    kv_del check_sweep_resume
    fi
    kv_touch last_check || true
  fi
  prelude_step_commit || exit 1
  PRELUDE_NEXT_STEP=
  PRELUDE_IN_PROGRESS=0
  if [ "$_POLL_KV_VALID" -ne 1 ] || [ "${_POLL_SET_PRELUDE_DEFERRED:-0}" = 1 ]; then
    kv_del prelude_deferred
  fi
  if [ "$PRELUDE_DIRTY" -eq 1 ] || [ "$_POLL_KV_VALID" -ne 1 ] || [ "${_POLL_SET_PRELUDE_PROGRESS:-0}" = 1 ]; then
    kv_del prelude_progress
  fi
  PRELUDE_DIRTY=0
  [ -z "$check_wake_reason" ] || wake "$check_wake_reason"
  [ -z "$SIGNAL_PHASE_QUEUED_REASON" ] || wake "$SIGNAL_PHASE_QUEUED_REASON"
  watcher_beat
}

# Sleep the signal grace in slices of one poll and look at the status size cap after
# each. A runaway writer is the likeliest reason this linger starts: its first append
# is the signal, the log is still under the cap when the loop-top check runs, and the
# wake the linger ends in exits this watcher before another loop top. One sleep of the
# whole grace (30 s) would leave the writer unchecked for twice the one-poll bound the
# docs state, about 21 GB at the 0.7 GB/s of 2026-10-18. A fractional or zero poll or
# grace sleeps once and looks once, which is the same check after the whole grace.
signal_grace_linger() {
  local left=$SIGNAL_GRACE slice=$POLL
  case "$left" in
    ''|*[!0-9]*) sleep "$SIGNAL_GRACE"; status_cap_tick; return 0 ;;
    *) left=$((10#$left)) ;;
  esac
  case "$slice" in
    ''|*[!0-9]*) slice=$left ;;
    *) slice=$((10#$slice)) ;;
  esac
  [ "$slice" -gt 0 ] || slice=$left
  while :; do
    [ "$slice" -le "$left" ] || slice=$left
    sleep "$slice"
    left=$((left - slice))
    status_cap_tick
    [ "$left" -gt 0 ] || return 0
  done
}

signal_phase() {
  local reason pending files sf sig f file_reason surface_end surface_ident signal_actionable signal_commit_error
  local signal_append=fm_wake_append
  if [ "$FM_WAKE_POST_OUTPUT_ACTION" = procevent_surface_after_output ]; then
    signal_append=fm_wake_append_locked
  fi
  # On the first changed signal, linger one grace period and re-scan before
  # classifying: a crewmate's final status write and the same turn's turn-end
  # hook land seconds apart, and reporting them as separate actionable wakes
  # costs a full firstmate turn each. The re-scan also picks up a newer
  # signature for an already-pending file. The merge below keeps one row per
  # file and the second scan's newer signature wins
  # (test_signal_rescan_deduplicates_pending).
  # The linger never runs while this watcher holds the wake-queue lock: every
  # queue writer and drain would wait out the grace, so that flush only
  # re-scans the race window (procevent_surface_queued flushes before locking;
  # test_procevent_wake_never_lingers_under_the_queue_lock).
  pending=$(scan_signals)
  if [ -n "$pending" ]; then
    [ "$signal_append" = fm_wake_append_locked ] || [ "$SIGNAL_PHASE_NO_LINGER" -eq 1 ] || signal_grace_linger
    pending=$(printf '%s\n%s\n' "$pending" "$(scan_signals)" | LC_ALL=C awk -F '\t' '
      NF == 3 { if (!($3 in row)) order[++n] = $3; row[$3] = $0 }
      END { for (i = 1; i <= n; i++) print row[order[i]] }
    ')
    # The final coalesced signal set is the watcher-carried status-change
    # trigger for this home's published summary. Start it before either
    # surfacing or absorbing the signal, but never wait on it: see
    # home_summary_refresh_detached for why publication stays off the beacon's
    # path. Publication failure stays side-band.
    home_summary_refresh_detached
    watcher_beat
    files=""
    while IFS=$(printf '\t') read -r sf sig f; do
      [ -n "$sf" ] || continue
      case " $files " in *" $f "*) ;; *) files="$files $f" ;; esac
    done <<EOF
$pending
EOF
    reason="signal:$files"
    # Triage: a signal is ACTIONABLE when any of these holds (cheapest first):
    #   - the away-mode daemon owns triage (afk) and wants every wake;
    #   - any status file gained a captain-relevant event since it was last
    #     classified (its whole new span, not merely its last line);
    #   - or it is a no-verb wake (a bare turn-end, a working: note) with no
    #     positive evidence the crew is still executing - the crew stopped its turn
    #     with no actively-running pipeline and no busy pane, so it may be done
    #     (even via an interactive menu that wrote no done: status), waiting on a
    #     decision, or wedged. Absorbing such a turn-end is exactly the
    #     swallowed-finish this change guards against.
    # Positive evidence is either an authoritative provably-working verdict or, in a
    # home that opts in with config/turnend-churn-absorb and for a BARE turn-end
    # alone, a pane that rendered something since the previous poll
    # (signal_turnend_panes_churned) - the only proof available to a harness whose
    # busy state has no verified semantic source, bounded so it cannot defer that
    # task's turn-ends forever. Absorb stays evidence-driven: with neither proof the
    # wake surfaces exactly as before.
    # Actionable -> enqueue and advance .seen-* markers before delivery. A scan
    # before a non-signal close must not exit here and replace that close's routing.
    # Benign no-verb wakes in always-on mode advance markers without enqueuing.
    # Both evidence checks are costly (a bounded no-mistakes call, then a pane
    # capture), so the || ordering evaluates them ONLY for a non-afk signal with
    # no captain-relevant status span, and captures only after the verdict comes up short.
    FM_SIGNAL_SURFACE_ENDPOINTS=''
    FM_SIGNAL_NEEDS_DECISION_FILES=''
    # shellcheck disable=SC2086  # $files is a space-separated status-path list (ids carry no spaces)
    signal_files_actionable $files
    signal_actionable=$?
    # A decision-owned file's queued row payload is marked "needs-decision:"
    # instead of the ordinary "signal:" below (other files in the same batch
    # keep the ordinary payload). The wake reason line itself, and every
    # harness-arm consumer that pattern-matches it, stays byte-identical -
    # only the per-row payload changes. Two readers branch on that payload:
    # docs/pi-supervision-branch.md's Pi-only branch dispatcher, to keep a
    # decision-owned row off the supervision branch (fm-branch-dispatch.ts,
    # fm-primary-pi-watch.ts), and the away daemon, whose handle_durable_wakes
    # passes it to handle_wake (see the comment above handle_wake in
    # bin/fm-supervise-daemon.sh).
    # shellcheck disable=SC2086  # same space-separated status-path list
    if afk_present || [ "$signal_actionable" -eq 0 ] \
      || { ! signal_crew_provably_working $files && ! signal_turnend_panes_churned $files; }; then
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        file_reason="$reason"
        case " $FM_SIGNAL_NEEDS_DECISION_FILES " in *" $f "*) file_reason="needs-decision:$files" ;; esac
        "$signal_append" signal "$(basename "$f")" "$file_reason" || exit 1
      done <<EOF
$pending
EOF
      # The wake signature advances for every file in this batch, including one
      # whose span could not be classified: it has now been reported, and this is
      # what bounds an unreadable log to one report per distinct file state. Only
      # a SUCCESSFULLY classified log commits a classification position below, so
      # an unreadable log's content is still classified once it becomes readable.
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        case "$f" in
          *.status)
            _fm_wake_store status commit-signal --consumer watcher,heartbeat --state "$STATE" "$f" "$sig" >/dev/null 2>&1 || true
            ;;
          *) fm_wake_status_reported_commit "$STATE" "$f" "$sig" || true ;;
        esac
      done <<EOF
$pending
EOF
      while IFS=$(printf '\t') read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        case "$f" in
          *.status)
            _fm_wake_store status commit-signal --consumer watcher,heartbeat --state "$STATE" \
              --endpoint "$surface_end" --ident "$surface_ident" "$f" "" >/dev/null 2>&1 || true
            ;;
          *)
            fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" || true
            mark_surfaced "$f" "$surface_end" "$surface_ident"
            ;;
        esac
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      signal_phase_note_deferred_prelude
      signal_phase_note_queued "$files"
      [ "$SIGNAL_PHASE_DELIVERY_ONLY" -eq 0 ] || return 0
      wake "$reason"
    else
      signal_commit_error=0
      while IFS=$(printf '\t') read -r sf sig f; do
        [ -n "$sf" ] || continue
        case "$f" in
          *.status) ;;
          *) fm_wake_status_reported_commit "$STATE" "$f" "$sig" || signal_commit_error=1 ;;
        esac
      done <<EOF
$pending
EOF
      while IFS=$(printf '\t') read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" \
          || signal_commit_error=1
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      if [ "$signal_commit_error" -ne 0 ]; then
        while IFS=$(printf '\t') read -r sf sig f; do
          [ -n "$sf" ] || continue
          file_reason="$reason"
          case " $FM_SIGNAL_NEEDS_DECISION_FILES " in *" $f "*) file_reason="needs-decision:$files" ;; esac
          "$signal_append" signal "$(basename "$f")" "$file_reason" || exit 1
        done <<EOF
$pending
EOF
        signal_phase_note_deferred_prelude
        signal_phase_note_queued "$files"
        [ "$SIGNAL_PHASE_DELIVERY_ONLY" -eq 0 ] || return 0
        wake "$reason"
      fi
      triage_log "absorbed benign $reason"
    fi
  fi
}

# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WAKE_BEFORE_OUTPUT_ACTION=watch_before_wake
# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WAKE_AFTER_OUTPUT_ACTION=watch_after_wake
signal_phase_follow_up

# A merged poll may have queued its terminal wake and then lost the process
# between receipt publication and fixed-path removal.
# Finish only identity-bound retirement receipts before any check can run.
if ! fm_pr_poll_retirement_recover_all "$STATE" "$SCRIPT_DIR/fm-pr-poll.sh"; then
  reason="check: rejected unauthenticated PR poll retirement receipts:$FM_PR_POLL_RETIREMENT_REJECTED"
  fm_wake_append check pr-poll-retirement "$reason" || exit 1
  kv_touch last_check || true
  wake "$reason"
fi

while :; do
  # Home-gone exit: a deleted home, state directory, or code root means this
  # watcher's world is gone (a torn-down temporary home or a discarded
  # disposable checkout). Exit with a logged reason rather than writing state
  # into nothing, or into a live home from a checkout that no longer exists.
  # A detached helper this watcher started (home-summary refresh, reconcile)
  # can recreate a deleted state directory before the next poll, so a lock
  # with no holder at all is read as the same teardown: only a fresh watcher
  # ever recreates the lock, and that case is the self-eviction below.
  # Scoped to this process alone: no other watcher is signalled.
  if [ "$WATCH_HOME_EXISTED" -eq 1 ] && [ ! -d "$FM_HOME" ]; then
    echo "watcher: exiting - home no longer exists: $FM_HOME" >&2
    exit 1
  elif [ ! -d "$STATE" ]; then
    echo "watcher: exiting - state directory no longer exists: $STATE" >&2
    exit 1
  elif [ ! -e "$WATCH_LOCK/pid" ]; then
    echo "watcher: exiting - state directory was torn down (singleton lock removed): $STATE" >&2
    exit 1
  elif [ ! -d "$SCRIPT_DIR" ]; then
    echo "watcher: exiting - code root no longer exists: $SCRIPT_DIR" >&2
    exit 1
  fi

  # Self-eviction: if the singleton lock no longer names this process, a second
  # watcher has taken over (e.g. a transient duplicate from a racy arm). Stand
  # down so the rightful singleton continues alone. The EXIT trap's release
  # no-ops because the lock pid is not ours, so the survivor's lock is untouched.
  # This makes any duplicate self-resolve within one poll instead of persisting
  # and doubling every wake.
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" != "$WATCHER_PID" ]; then
    exit 0
  fi

  watcher_beat force
  # Start the bounded repair before a ready-status notification can exit this
  # cycle; it must not require the supervisor to re-arm us before registering.
  pr_ready_reconcile_tick
  lock_alarm_tick

  # A runaway writer makes every status signal fire first, and the fleet-ledger
  # capture below reads status logs, so the over-cap check runs ahead of both: it is
  # one stat when nothing is over the cap, and the stop it makes must not wait behind
  # a slow reader or the deferral further down.
  status_cap_tick
  if [ "${_POLL_SNAPSHOT_FRESH:-0}" = 1 ]; then
    _POLL_SNAPSHOT_FRESH=0
  else
    _poll_snapshot_refresh
  fi

  [ ! -e "$CONFIG/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" capture --try-lock || true
  watcher_beat
  if [ "$(age_of "$STATE/home-summary.json")" -ge "$HOME_SUMMARY_INTERVAL" ]; then
    home_summary_refresh_detached
  fi

  # Ledger refresh is detached and starts ahead of any signal or check exit, so a
  # slow scan can never stall the beacon. Its surfacing wake is part of
  # prelude_phase, where the bounded deferral below keeps a chatty fleet from
  # starving it (wake() exits the cycle).
  if [ ! -e "$STATE/open-loops.json" ] \
    || [ "$(age_of "$STATE/open-loops.json")" -ge "$OPEN_LOOPS_INTERVAL" ]; then
    open_loops_refresh_detached
  fi

  prelude_defer_load
  if [ "$PRELUDE_DEFER_COUNT" -ge "$PRELUDE_MAX_DEFER" ]; then
    SIGNAL_PHASE_FIRST=0
    prelude_phase
    signal_phase
  else
    SIGNAL_PHASE_FIRST=1
    signal_phase
    SIGNAL_PHASE_FIRST=0
    prelude_phase
    signal_phase
  fi

  # Layer 1 backbone: pane staleness. Two consecutive identical hashes with no busy
  # signature means the crewmate finished, is waiting, or is wedged. Each distinct
  # stale hash is surfaced, absorbed, or timed toward escalation once (window_timers
  # remembers the hash already classified, or the declaration a busy pane's
  # crossed turn bound already handed to the away-mode daemon).
  while IFS= read -r w; do
    watcher_beat
    status_cap_span_tick
    kind=$(window_kind "$w")
    task=$(window_to_task "$w" "$STATE")
    # Steering-inbox loss detection runs before the secondmate stale
    # exemption below, because a mate's steers land in an inbox too.
    [ -z "$task" ] || inbox_steer_check "$w" "$task"
    key=$(window_key "$w")
    last=$(status_declared_wait_line "$STATE/$task.status")
    _wt_load_key "$key" force || true
    if ! status_is_paused_or_captain_held "$last" && [ "$WT_PAUSED_FLAG" -eq 1 ]; then
      clear_pause_tracking "$key" "$task"
    fi
    # An idle secondmate endpoint is healthy by design, so a mate is admitted to
    # the pane-stale path ONLY to serve a status-declared wait's bounded
    # re-surface. This gate reads the shared predicate rather than the pause verb
    # alone so it includes a declared `captain-held` status. A hold recorded only
    # in the backlog while the mate still says `working:` or `done:` is outside
    # this guard: reaching it would require backlog reads for windows this gate
    # deliberately skips, putting that read on the ordinary poll hot path.
    if [ "$kind" = secondmate ] && ! status_is_paused_or_captain_held "$last"; then
      continue
    fi
    watcher_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" || continue
    tail40=$WATCHER_CAPTURE
    h=$(printf '%s' "$tail40" | hash_pane)
    _wt_eval_load "$key" "$task" "$h" || continue
    # Busy match: a backend's native semantic state when available (herdr), else
    # the last 6 non-blank lines only (the TUI footer area, where every verified
    # harness renders its busy indicator) so busy-looking strings in displayed
    # content cannot suppress stale detection. Read once per window per poll and
    # reused below so a busy verdict is consistent within one cycle.
    if window_is_busy "$w" "$tail40"; then busy_now=0; else busy_now=1; fi
    if [ "$WT_CHANGED" -eq 0 ]; then
      n=$WT_SAME_HASH_COUNT
      if [ "$n" -ge 2 ] && [ "$busy_now" -ne 0 ]; then
        # The pane is idle/stale at hash $h. Triage decides whether this wakes
        # firstmate. Detection itself is unchanged from above.
        if [ "$kind" = secondmate ]; then
          pause_class=$(pause_state_class "$w" "$task")
          WT_LOADED_KEY=
          case "$pause_class" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            *)      clear_pause_tracking "$key" "$task" ;;
          esac
        elif afk_present; then
          # Daemon owns triage: one-shot per distinct stale hash, as before,
          # except that a captain-held pane is never handed over while the
          # away-posture record exists (captain_held_silenced).
          if captain_held_silenced "$last"; then
            _wt_set_stale "$key" "$task" "$h" keep
            triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $w"
          elif [ "$WT_STALE_MARKER" != "$h" ]; then
            fm_wake_append stale "$w" "stale: $w" || exit 1
            _wt_set_stale "$key" "$task" "$h" keep
            wake "stale: $w"
          fi
        elif stale_is_terminal "$w" "$STATE"; then
          # The log's latest status event is captain-relevant - but that alone is not
          # proof the crew is actually done: a crew's own status log gets no
          # new entry once firstmate hands it to a no-mistakes validation
          # (AGENTS.md's sparse status-reporting contract), so the log can
          # keep showing a "done:"/needs-decision/blocked leftover from
          # BEFORE that validation started for the run's entire (possibly
          # many-minutes) duration, while stale_is_terminal - which has no
          # run-step awareness - keeps reporting it as still-current on every
          # poll. Root cause of the 2026-07 herdr false-surface incidents: a
          # validating crew was surfaced as stale every few minutes despite an
          # actively-running pipeline, purely because of this stale leftover
          # line. On a NEW hash, give an active run/busy pane (the same
          # authoritative source fm-crew-state.sh itself already prioritizes
          # over the log) a chance to override before trusting the log.
          if [ "$WT_STALE_MARKER" != "$h" ]; then
            if crew_is_provably_working "$(window_to_task "$w" "$STATE")"; then
              _wt_set_stale "$key" "$task" "$h" now
              triage_log "absorbed stale (provably working, overriding a stale captain-relevant status): $w"
            elif captain_call_stale_bound "$key" "$task"; then
              # The line is captain-relevant and stays so, but the backlog says
              # the captain already holds this work: further NEW pane hashes with
              # the same status-log state have nothing to add while they are
              # deciding. Only that new-hash repetition is bounded - the first
              # sight already alarmed, a new hash inside the window is absorbed,
              # and a new hash after it alarms again. A stable hash stays as inert
              # here as it already was after a first terminal alarm.
              _wt_set_stale "$key" "$task" "$h" clear
              triage_log "absorbed stale (open captain call already surfaced for this status): $w"
            else
              fm_wake_append stale "$w" "stale: $w" || exit 1
              stale_wait_record "$key" "$task"
              _wt_set_stale "$key" "$task" "$h" clear
              stale_status="$STATE/$(window_to_task "$w" "$STATE").status"
              stale_record=''
              status_span_first_actionable_record "$stale_status" 0 stale_record '' status_cap_span_tick
              case $? in
                0|1) stale_end=${stale_record%%$'\t'*}; stale_rest=${stale_record#*$'\t'}; stale_ident=${stale_rest%%$'\t'*} ;;
                *) stale_end=''; stale_ident='' ;;
              esac
              mark_surfaced "$stale_status" "$stale_end" "$stale_ident"
              wake "stale: $w"
            fi
          elif [ -n "$WT_STALE_SINCE" ]; then
            # This exact hash was already overridden as provably-working (a
            # wedge timer is running for it) - keep treating it that way
            # without re-reading the crew state every poll, and without
            # letting the still-captain-relevant log line re-surface it.
            wedge_timer_check "$w" "" "stale (overridden terminal status)" "" "$task" "$h"
          fi
          # else: already surfaced as genuinely terminal on a prior poll of
          # this same hash - nothing left to do (matches the original,
          # unmodified terminal-status behavior).
        else
          # Non-terminal stale: a crew gone quiet without a captain-relevant status.
          # Decided once per distinct stale hash (the costly state reads run only
          # on first sight, never every poll) via pause_state_class, which returns:
          #   - working: an actively-running pipeline legitimately sits on a static
          #     pane (e.g. waiting on CI), so absorb and start the wedge timer so a
          #     genuinely frozen run still escalates past STALE_ESCALATE_SECS;
          #   - paused: a declared wait pause_state_class admits (its header owns which
          #     liveness evidence each kind of crew must supply), so absorb on the long
          #     PAUSE_RESURFACE_SECS cadence instead of wedge-escalating;
          #   - none: no running pipeline, no exact busy verdict, no admitted declared wait.
          #     Surface immediately so firstmate inspects the inconclusive state
          #     (it may be done via an interactive menu that wrote no done: status,
          #     waiting on a decision, or wedged) instead of leaving the finish to
          #     wait out the timer.
          if [ "$WT_STALE_MARKER" != "$h" ]; then
            task=$(window_to_task "$w" "$STATE")
            pause_class=$(pause_state_class "$w" "$task")
            WT_LOADED_KEY=
            case "$pause_class" in
              working)
                clear_pause_tracking "$key" "$task"
                _wt_set_stale "$key" "$task" "$h" now
                triage_log "absorbed non-terminal stale (provably working): $w"
                ;;
              paused)
                handle_paused_stale "$w" "$task" "$h"
                ;;
              *)
                surface_nonterminal_stale "$w" "$h"
                ;;
            esac
          else
            task=$(window_to_task "$w" "$STATE")
            _wt_load_key "$key" || true
            if [ "$WT_PAUSED_FLAG" -eq 1 ] || status_is_paused_or_captain_held "$(status_declared_wait_line "$STATE/$task.status")"; then
              pause_class=$(pause_state_class "$w" "$task")
              WT_LOADED_KEY=
              case "$pause_class" in
                paused)  handle_paused_stale "$w" "$task" "$h" ;;
                working) clear_pause_state "$key" "$task"
                         _wt_set_stale "$key" "$task" "$h" keep
                         wedge_timer_check "$w" "" "non-terminal stale (provably working after a declared pause)" "" "$task" "$h"
                         triage_log "absorbed non-terminal stale (provably working): $w" ;;
                *)       handle_paused_stale "$w" "$task" "$h" ;;
              esac
            else
              wedge_timer_check "$w" "" "non-terminal stale" "" "$task" "$h"
            fi
          fi
        fi
      else
        # Pane busy or not yet stably stale: reset pending escalation bookkeeping,
        # unless a genuinely busy pane has gone too long with no completed turn -
        # then route it through busy_turn_bound_check, which hands the crossed
        # bound to the same wedge timer unless the crew declared the wait itself.
        paused_bound=1
        if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
          busy_turn_bound_check "$w" "$task" "$h" "" "" && paused_bound=0
        else
          _wt_clear_wedge_timer "$key" "$task"
        fi
        # A busy pane normally means real work resumed, so stale pause bookkeeping
        # is cleared - but not in the same poll the declared-pause cadence just
        # recorded it, or the re-surface throttle it depends on would be erased and
        # the pause would re-surface every poll instead of once per long cadence.
        if [ "$paused_bound" -ne 0 ] && [ "$WT_PAUSED_FLAG" -eq 1 ] && { [ "$n" -ge 2 ] || ! status_is_paused_or_captain_held "$(status_declared_wait_line "$STATE/$(window_to_task "$w" "$STATE").status")"; }; then
          clear_pause_tracking "$key" "$task"
        fi
      fi
    else
      paused_bound=1
      if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
        busy_turn_bound_check "$w" "$task" "$h" "" "" && paused_bound=0
      else
        _wt_clear_wedge_timer "$key" "$task"
      fi
      task=$(window_to_task "$w" "$STATE")
      if ! afk_present && status_is_paused_or_captain_held "$(status_declared_wait_line "$STATE/$task.status")" && [ "$busy_now" -ne 0 ]; then
        pause_class=$(pause_state_class "$w" "$task")
        WT_LOADED_KEY=
        case "$pause_class" in
          paused) handle_paused_stale "$w" "$task" "$h" ;;
          # Inconclusive, but the declared wait itself still stands, so only the
          # per-hash bookkeeping resets. The re-surface throttle bounds the
          # DECLARATION, not the pane hash: an idle parked pane whose display
          # ticks (a clock, a token counter) changes hash without changing what
          # is being waited on, and clearing the throttle here would hand that
          # same wait a fresh window on every tick - the first sight of each new
          # hash reaches surface_nonterminal_stale below, so the whole declared
          # wait would re-alarm far inside PAUSE_RESURFACE_SECS.
          none)   clear_stale_hash_tracking "$key" "$task" ;;
          *)      clear_pause_tracking "$key" "$task" ;;
        esac
      elif [ "$paused_bound" -ne 0 ] && [ "$WT_PAUSED_FLAG" -eq 1 ]; then
        # Same rule as the stable-hash branch: never clear pause bookkeeping the
        # declared-pause cadence recorded on this very poll.
        clear_pause_tracking "$key" "$task"
      fi
    fi
  done < <(recorded_windows)
  watcher_beat

  # Heartbeat: the watcher runs a cheap fleet-scan at a regular cadence no matter
  # what. Time-based via last_heartbeat KV timestamp; interval doubles per consecutive
  # no-change heartbeat (idle fleet) up to HEARTBEAT_MAX, and resets on any
  # surfaced non-heartbeat wake.
  streak=$(kv_get heartbeat_streak 2>/dev/null || echo 0)
  case "$streak" in ''|*[!0-9]*) streak=0 ;; *) streak=$((10#$streak)) ;; esac
  [ "$streak" -gt 12 ] && streak=12
  hb=$(( HEARTBEAT * (1 << streak) ))
  [ "$hb" -gt "$HEARTBEAT_MAX" ] && hb=$HEARTBEAT_MAX
  if [ "$(kv_age last_heartbeat)" -ge "$hb" ]; then
    review_agent_select_detached
    guard_workarounds_detached
    # Triage: in always-on mode a heartbeat is benign unless the cheap fleet-scan
    # turns up a captain-relevant status the per-wake path missed. Absorb the
    # no-change case (advance the schedule and back off exactly as wake() would,
    # without exiting); the away-mode daemon, when present, owns triage and wants
    # every heartbeat.
    if afk_present; then
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      kv_touch last_heartbeat || true
      wake "heartbeat"
    elif heartbeat_scan_finds_actionable; then
      # Backstop: a captain-relevant event the per-wake path absorbed by mistake.
      # Enqueue first, then record every status log surfaced through its end so the
      # next heartbeat does not re-fire it (enqueue-before-suppress preserved);
      # this wake sends firstmate to the whole fleet, so every log is read.
      fm_wake_append heartbeat heartbeat heartbeat || exit 1
      kv_touch last_heartbeat || true
      mark_all_captain_relevant_surfaced || true
      wake "heartbeat"
    else
      if ! mark_all_captain_relevant_surfaced; then
        fm_wake_append heartbeat heartbeat heartbeat || exit 1
        kv_touch last_heartbeat || true
        wake "heartbeat"
      fi
      kv_touch last_heartbeat || true
      kv_set heartbeat_streak "$((streak + 1))" || true
      triage_log "absorbed heartbeat (no captain-relevant change)"
    fi
  fi
  reboot_recovery_tick || {
    echo "watcher: Herdr reboot launch recovery failed" >&2
    exit 1
  }
  watcher_beat

  # Terminal wait: a bounded native-event wait for push-capable homes (herdr),
  # else the blind poll sleep. See event_wait_or_sleep.
  watcher_beat force
  event_wait_or_sleep
done
