#!/usr/bin/env bash

FM_IDLE_REAP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-merge-prune-lib.sh
. "$FM_IDLE_REAP_LIB_DIR/fm-merge-prune-lib.sh"
if [ -z "${_FM_SESSION_JANITOR_LIB_LOADED:-}" ]; then
  # shellcheck source=bin/fm-session-janitor-lib.sh
  . "$FM_IDLE_REAP_LIB_DIR/fm-session-janitor-lib.sh"
fi

fm_idle_reap_terminal_age() {
  local line=$1 evidence=$2 now=$3 at m newest
  if ! at=$(status_line_at_epoch "$line" 2>/dev/null) || [ -z "$at" ] \
    || ! m=$(fm_path_mtime "$evidence") || [ -z "$m" ]; then
    printf '0'
    return 0
  fi
  newest=$at
  [ "$m" -le "$newest" ] || newest=$m
  if [ "$newest" -le 0 ] || [ "$newest" -gt "$now" ]; then
    printf '0'
  else
    printf '%s' $((now - newest))
  fi
}

fm_idle_reap_refusal_stands() {
  local memo=$1 line=$2 now=$3 version at fingerprint reason
  [ -f "$memo" ] && [ ! -L "$memo" ] || return 1
  { IFS= read -r version && IFS= read -r at && IFS= read -r fingerprint && IFS= read -r reason; } < "$memo" 2>/dev/null || return 1
  [ "$version" = fm-idle-reap-refused-v1 ] || return 1
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$fingerprint" = "$line" ] || return 1
  [ $((now - at)) -lt 21600 ] || return 1
  IDLE_REAP_DETAIL=$reason
}

# FM_IDLE_REAP_MERGE_PRUNE=1 is set by bin/fm-merge-prune.sh, which asks about a
# task the moment its merge is verified: the grace period is waived and an old
# refusal memo is ignored (the prune keeps its own backoff). Every other gate
# stands. A worker stopped with `fm-control.sh exit` (by the prune, or before the
# merge) has no busy record and leaves state/<id>.control-exit; in this mode that
# worker reads as stopped, not as unknown, only when its terminal pane positively
# shows no live agent (fm_mp_pane_agent_gone: only shells are left in it, and at
# most the one `treehouse get` that opened the slot's subshell). A pane that
# cannot be read proves nothing. A worker that reads busy is never accepted.
# Its last event must still be `done`, which the checks after the busy gate
# require.
fm_idle_reap_exited_by_control() {  # <state> <id>
  [ "${FM_IDLE_REAP_MERGE_PRUNE:-0}" = 1 ] || return 1
  [ "$(fm_busy_record_read "$1" "$2")" = missing ] || return 1
  [ -f "$1/$2.control-exit" ] && [ ! -L "$1/$2.control-exit" ] || return 1
  fm_mp_pane_agent_gone "$1/$2.meta"
}

fm_idle_reap_janitor_exited() {  # <state> <id>
  local state=$1 id=$2 meta="$1/$2.meta" busy_rec ce_gen sg target backend wt
  busy_rec=$(fm_busy_record_read "$state" "$id") || true
  [ "$busy_rec" = missing ] || return 1
  [ ! -e "$state/$id.busy-gen" ] && [ ! -L "$state/$id.busy-gen" ] || return 1
  [ -z "$(fm_meta_get "$meta" busy_gen)" ] || return 1
  ce_gen=$(fm_janitor_kv_get "$state/$id.control-exit" gen) || return 1
  fm_janitor_verify_control_receipt "$state" "$id" "$ce_gen" || return 1
  sg=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$sg" ] || return 1
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$backend" ] && [ -n "$target" ] && [ -n "$wt" ] || return 1
  fm_janitor_verify_janitor_receipt "$state" "$id" "$ce_gen" "$sg" "$target" || return 1
  fm_janitor_endpoint_gone_readonly "$backend" "$target" "$wt" \
    || fm_janitor_endpoint_agent_gone "$backend" "$target" "$meta"
}

# A captain hold that declares this task's project frozen, in this home or in
# any local home above a secondmate home, stops every automatic cleanup of it,
# whether or not the task has a hold of its own. The answer is
# bin/fm-captain-hold.sh frozen; an answer it cannot establish also stops
# cleanup and names its reason. Sets the parked class and its reason and
# returns 0 when the task is frozen or unsure, and returns 1 when nothing
# freezes it.
fm_idle_reap_frozen() {  # <home> <state> <data> <id>
  local out rc=0 project last
  out=$(FM_HOME="$1" FM_STATE_OVERRIDE="$2" FM_DATA_OVERRIDE="$3" \
    "$FM_IDLE_REAP_LIB_DIR/fm-captain-hold.sh" frozen "$4" 2>&1) || rc=$?
  last=${out##*$'\n'}
  case "$rc" in
    0)
      project=$(fm_meta_get "$2/$4.meta" project)
      project=${project%/}
      IDLE_REAP_DETAIL="frozen by captain hold $last: project ${project##*/} is frozen until the captain releases it"
      ;;
    1) return 1 ;;
    *) IDLE_REAP_DETAIL="captain freeze unreadable: ${last#fm-captain-hold: }; cleanup ineligible" ;;
  esac
  IDLE_REAP_CLASS=parked
  return 0
}

fm_idle_reap_phase_budget_begin() {
  local secs=${FM_IDLE_REAP_PHASE_BUDGET_SECS:-60}
  case "$secs" in ''|*[!0-9]*) secs=60 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=60
  FM_IDLE_REAP_PHASE_DEADLINE=$((SECONDS + secs))
}

# Set FM_IDLE_REAP_ROTATED to <id...> in sorted order, starting at the first id
# after the one <cursor-file> names (which need not still exist), so a scan
# resumes where the last one stopped even when that task has been removed.
fm_idle_reap_rotate() {  # <cursor-file> <id...>
  local cursor=$1 last='' id real seen=0
  local -a head=() tail=()
  shift
  if [ -f "$cursor" ] && [ ! -L "$cursor" ]; then
    { IFS= read -r last < "$cursor"; } 2>/dev/null || last=
  fi
  FM_IDLE_REAP_ROTATED=()
  [ "$#" -gt 0 ] || return 0
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    real=0
    for a in "$@"; do
      [ "$a" != "$id" ] || real=1
    done
    if [ "$seen" = 1 ]; then
      [ "$real" = 0 ] || tail+=("$id")
    else
      [ "$real" = 0 ] || head+=("$id")
      [ "$id" != "$last" ] || seen=1
    fi
  done <<EOF
$(printf '%s\n' "$@" ${last:+"$last"} | LC_ALL=C sort -u)
EOF
  FM_IDLE_REAP_ROTATED=(${tail[@]+"${tail[@]}"} ${head[@]+"${head[@]}"})
}

fm_idle_reap_cursor_write() {  # <cursor-file> <id>
  mkdir -p "${1%/*}" 2>/dev/null || return 0
  { printf '%s\n' "$2" > "$1.$$" && mv -f -- "$1.$$" "$1"; } 2>/dev/null || true
}

fm_idle_reap_classify() {
  local home=$1 state=$2 data=$3 id=$4 meta="$2/$4.meta" pr remote busy phase verb status msg evidence open age now hold_rc=0
  local grace=1800 memo_applies=1
  if [ "${FM_IDLE_REAP_MERGE_PRUNE:-0}" = 1 ]; then
    grace=0
    memo_applies=0
  fi
  IDLE_REAP_CLASS=active
  IDLE_REAP_KIND=-
  IDLE_REAP_AGE=-
  IDLE_REAP_DETAIL="missing or unreadable metadata"
  IDLE_REAP_LAST=
  [ -f "$meta" ] && [ ! -L "$meta" ] && [ -r "$meta" ] || return 0
  IDLE_REAP_KIND=$(fm_meta_get "$meta" kind)
  [ -n "$IDLE_REAP_KIND" ] || IDLE_REAP_KIND=ship
  pr=$(fm_meta_get "$meta" pr)
  remote=$(fm_meta_get "$meta" remote_host)
  if [ "$IDLE_REAP_KIND" = secondmate ]; then
    IDLE_REAP_CLASS=secondmate
    IDLE_REAP_DETAIL="persistent; never reaped here"
    return 0
  fi
  if [ -n "$remote" ]; then
    IDLE_REAP_CLASS=remote
    IDLE_REAP_DETAIL="remote task on $remote; its host owns cleanup"
    return 0
  fi
  case "$IDLE_REAP_KIND" in
    ship|scout) ;;
    *) IDLE_REAP_CLASS=parked; IDLE_REAP_DETAIL="not an ordinary ship or scout"; return 0 ;;
  esac
  status="$state/$id.status"
  IDLE_REAP_LAST=$(last_status_line "$status")
  # A teardown admitted this task, reserved its slot and was interrupted; it
  # may already have retired the busy state and status read below. Only a
  # worker that reads busy again keeps it from the next sweep.
  if fm_teardown_return_pending "$state" "$id"; then
    busy=$(fm_busy_classify_meta "$meta" "$id" "$state")
    if [ "${busy%% *}" = busy ]; then
      IDLE_REAP_DETAIL="busy state $busy"
      return 0
    fi
    fm_epoch_seconds_to now
    if [ "$memo_applies" = 1 ] \
      && fm_idle_reap_refusal_stands "$state/.idle-reap/$id.refused" "$IDLE_REAP_LAST" "$now"; then
      IDLE_REAP_CLASS=refused
      return 0
    fi
    if fm_idle_reap_frozen "$home" "$state" "$data" "$id"; then
      return 0
    fi
    IDLE_REAP_CLASS=reap
    IDLE_REAP_DETAIL="closed by teardown; its pool slot return is pending"
    return 0
  fi
  # The task's phase (bin/fm-crew-state.sh owns the table) parks a worker
  # that declared a wait, a failure or a question, alive or gone, and one held
  # for the captain; only a finished phase may go on toward cleanup below.
  # Liveness is this classifier's own busy and exit gates below, so the phase
  # read probes no endpoint: every declaration it parks is parked alive or gone.
  # A silent backlog read would hold each task for the 900s no-progress limit; a read takes about 2s, so 10s bounds it, per task, so one stuck task never hides another.
  # measured: value=10 date=2026-12-06 host=Mac-Studio margin=5x (fm-crew-state.sh <id> --phase on a lab home took 1.7-2.0 s)
  if [ -n "${FM_IDLE_REAP_PHASE_DEADLINE:-}" ] && [ "$SECONDS" -ge "$FM_IDLE_REAP_PHASE_DEADLINE" ]; then
    phase="phase: unknown · reason: phase-read-timeout · the scan phase-read budget is spent"
  elif phase=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_ENDPOINT_OVERRIDE=unknown \
    fm_run_timed 10 "$FM_IDLE_REAP_LIB_DIR/fm-crew-state.sh" "$id" --phase 2>/dev/null); then
    :
  else
    phase="phase: unknown · reason: phase-read-timeout · the phase read did not finish"
  fi
  case "$phase" in
    'phase: waiting-captain · '*)
      IDLE_REAP_CLASS=parked; IDLE_REAP_DETAIL="captain-held: waiting for captain answer"; return 0 ;;
    'phase: unknown · '*)
      IDLE_REAP_CLASS=parked; IDLE_REAP_DETAIL="phase unknown: ${phase#*reason: }; cleanup ineligible"; return 0 ;;
    'phase: running · reason: declared-wait · '*|'phase: waiting-external · reason: paused-until · '* \
    | 'phase: waiting-external · reason: hold-dated · '*|'phase: waiting-external · reason: blocked-by · '* \
    | 'phase: waiting-firstmate · reason: failed · '*|'phase: waiting-firstmate · reason: asking · '* \
    | 'phase: waiting-firstmate · reason: endpoint-gone-asking · '* \
    | 'phase: waiting-firstmate · reason: endpoint-gone-waiting · '*)
      IDLE_REAP_CLASS=parked; IDLE_REAP_DETAIL=${phase#*reason: *· }; return 0 ;;
  esac
  busy=$(fm_busy_classify_meta "$meta" "$id" "$state")
  if [ "${busy%% *}" != idle ] \
    && { [ "${busy%% *}" = busy ] || ! fm_idle_reap_exited_by_control "$state" "$id"; }; then
    if [ "${busy%% *}" = busy ] || ! fm_idle_reap_janitor_exited "$state" "$id"; then
      IDLE_REAP_DETAIL="busy state $busy"
      return 0
    fi
  fi
  for msg in "$state/$id.inbox"/*.msg; do
    if [ -e "$msg" ]; then
      IDLE_REAP_CLASS=steer-pending
      IDLE_REAP_DETAIL="unhandled instruction ${msg##*/}"
      return 0
    fi
  done
  if [ -z "$IDLE_REAP_LAST" ]; then
    IDLE_REAP_CLASS=idle-unreported
    IDLE_REAP_DETAIL="idle with no status event"
    return 0
  fi
  status_line_verb "$IDLE_REAP_LAST" verb
  case "$verb/$phase" in
    'done/phase: closed · '*|'done/phase: grading · '*|'done/phase: landing · '*|'done/phase: running · reason: merged · '*) ;;
    *) IDLE_REAP_CLASS=idle-unreported; IDLE_REAP_DETAIL="idle in ${phase#phase: }"; return 0 ;;
  esac
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" \
    "$FM_IDLE_REAP_LIB_DIR/fm-captain-hold.sh" open "$id" >/dev/null 2>&1 || hold_rc=$?
  if [ "$hold_rc" != 1 ]; then
    IDLE_REAP_CLASS=parked
    if [ "$hold_rc" = 0 ]; then
      IDLE_REAP_DETAIL="captain-held: waiting for captain answer"
    else
      IDLE_REAP_DETAIL="captain hold unreadable; cleanup ineligible"
    fi
    return 0
  fi
  if ! open=$(status_open_decisions "$status" "$IDLE_REAP_KIND"); then
    IDLE_REAP_CLASS=parked
    IDLE_REAP_DETAIL="status log unreadable past the read limits; cleanup ineligible"
    return 0
  fi
  if [ -n "$open" ]; then
    IDLE_REAP_CLASS=parked
    IDLE_REAP_DETAIL="open decision: ${open%%$'\n'*}"
    return 0
  fi
  if [ "$IDLE_REAP_KIND" = scout ]; then
    evidence="$data/$id/report.md"
    if [ ! -f "$evidence" ] || [ -L "$evidence" ] || [ ! -s "$evidence" ]; then
      IDLE_REAP_CLASS=scout-noreport
      IDLE_REAP_DETAIL="done without a nonempty data/$id/report.md"
      return 0
    fi
  else
    if [ -z "$pr" ]; then
      IDLE_REAP_CLASS=awaiting-pipeline
      IDLE_REAP_DETAIL="done; no pull request recorded yet"
      return 0
    fi
    evidence="$state/$id.pr-poll-merge-notified"
    if ! fm_pr_url_parse "$pr" || ! fm_pr_poll_merge_already_notified "$state" "$id" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
      IDLE_REAP_CLASS=awaiting-merge
      IDLE_REAP_DETAIL="done; $pr not recorded merged"
      return 0
    fi
  fi
  fm_epoch_seconds_to now
  age=$(fm_idle_reap_terminal_age "$IDLE_REAP_LAST" "$evidence" "$now")
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  IDLE_REAP_AGE=$age
  if [ "$age" -lt "$grace" ]; then
    IDLE_REAP_CLASS=wait-grace
    IDLE_REAP_DETAIL="finished ${age}s ago; grace is ${grace}s"
    return 0
  fi
  if [ "$memo_applies" = 1 ] \
    && fm_idle_reap_refusal_stands "$state/.idle-reap/$id.refused" "$IDLE_REAP_LAST" "$now"; then
    IDLE_REAP_CLASS=refused
    return 0
  fi
  if fm_idle_reap_frozen "$home" "$state" "$data" "$id"; then
    return 0
  fi
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  IDLE_REAP_CLASS=reap
  # shellcheck disable=SC2034 # Output global, read by the sourcing caller.
  IDLE_REAP_DETAIL="finished and idle"
}
