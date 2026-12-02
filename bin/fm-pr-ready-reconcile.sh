#!/usr/bin/env bash
# Register this home's unrecorded ready ship PRs through fm-pr-check.sh, and step
# each registered one through the automatic review and merge sequence.
# Usage: fm-pr-ready-reconcile.sh
# Every pass admits at most eight task records it can act on, rotating after the
# last admitted record; a record it cannot act on (not a ship in a PR mode) is
# passed over without using the cap, so a home's scouts and local-only ships never
# stand between a ready ship and its registration.
# Only kind=ship with mode=no-mistakes or direct-PR is eligible: one with no
# pr= is registered, and one with a recorded pr= is handed to bin/fm-pr-auto-review.py,
# whose header owns the request, record and merge sequence (the merge poll, a static
# program that prints only `merged`, cannot request a read). That step is stopped only
# when it goes silent for this pass's stall interval, like every other read here.
# Read at most the final 64 KiB / 200 lines of each eligible status log. The
# window comes from fm-status-event-lib.sh and the ready gate from fm-dod-lib.sh,
# not a second status grammar, and the PR is the one the ready note declares as
# `PR <url>`.
# The newest ready declaration in that window wins, even when subsequent
# resolution notes follow it. A no-mistakes ship with no ready declaration is
# registered when fm-crew-state.sh reads its run as `checks green: PR ready for
# review` naming the run's PR; otherwise a missing declaration is a no-op. That
# read searches the run's full ci log for its newest checks marker, so a green
# PR stays green however often main advances. That read, and the completion
# gate's run-status read inside it and inside fm-pr-check.sh, are stopped only when
# they go silent for this pass's stall interval; a silent read is printed as
# unknown and skipped for this pass so later records still run, and a registration
# whose run did not answer (fm-pr-check.sh exit 75) is unknown, never a refusal.
# A relaunch keeps pr= and marks the record pr_relaunched_gen=, so its worker holds
# a project-capacity place again (bin/fm-project-capacity-lib.sh). Such a
# no-mistakes ship is registered anew, which drops the marker, only on that run
# reading and only when the run it names was created after the relaunch (the
# second in its run id is later than the one in pr_relaunched_gen=), so the
# earlier incarnation's ready note or run never releases the place.
# An unregistered ship is bound to its incarnation too. Only status bytes past
# its recorded spawn_status_bytes= offset can declare it ready. A relaunch records
# relaunched_gen=, and then a run must have been created after the second in it;
# a first launch has no such bound. A record with spawn_gen= but no offset
# predates both fields and cannot be told from a relaunch, so its ready note
# must carry one [at=] stamp later than the spawn_gen= second, and its run must
# have been created after that second. A record with neither field is read as
# before. The spawn_gen= this pass read goes to fm-pr-check.sh, which refuses
# when the record has since changed incarnation.
# A refusal is printed with fm-pr-check.sh's error lines as its reason, queued as
# one check wake per distinct reason, and
# retained per task for ten minutes, during which the task is skipped before any
# forge call; after that it is retried, so a repaired
# draft, restored tool, transient forge failure or finished pipeline registers
# without manual action. fm-pr-check.sh keeps its own authority for the named
# head. fm-teardown.sh removes the task's marker.
# The watcher runs this single-flight pass detached under the same stall rule.
# Persist the cursor before each admission, so even a permanently hung forge
# call cannot keep later records behind it on the next pass. This script never
# merges, steers, or writes a status log itself; fm-pr-check.sh is the only pr= writer,
# and bin/fm-pr-auto-review.py alone starts a read, records it and calls bin/fm-pr-merge.sh.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

[ "$#" -eq 0 ] || { echo 'usage: fm-pr-ready-reconcile.sh' >&2; exit 2; }
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 0
CACHE="$STATE/.pr-ready-reconcile"
[ ! -L "$CACHE" ] || { echo 'pr-ready: unsafe reconciliation directory' >&2; exit 1; }
umask 077
mkdir -p "$CACHE"
LOCK="$CACHE/lock"
fm_lock_try_acquire "$LOCK" || exit 0
SCRATCH=
cleanup() {
  [ -z "$SCRATCH" ] || rm -f -- "$SCRATCH"
  fm_lock_release "$LOCK" || true
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
# Back-off between retries of one task's refused registration, so a permanently
# refused PR costs one forge call per ten minutes instead of one per pass. It is a
# cadence, not a bound on any work: nothing is cut when it elapses, and a slower
# host only stretches the gap. Ten minutes is a Firstmate policy choice, not a
# measurement.
REFUSAL_RETRY_SECS=600

CREW_STATE_BIN=${FM_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}
AUTO_REVIEW_BIN=$SCRIPT_DIR/fm-pr-auto-review.py
READY_DETAIL='checks green: PR ready for review'
# Seconds the crew-state read of one ship may go silent before it is stopped. The
# watcher hands down its own pass stall interval; a standalone run uses the
# repo-wide quiet interval. The read searches a full ci log and asks a daemon that
# can sit quiet while the host is busy, so how long it takes says nothing about
# whether it is hung; only silence does.
CREW_STATE_STALL_SECS=${FM_PR_READY_RECONCILE_TIMEOUT:-}
case "$CREW_STATE_STALL_SECS" in ''|*[!0-9]*|0*) CREW_STATE_STALL_SECS=$(fm_progress_quiet_secs) ;; esac

# The PR URL fm-crew-state.sh names in its checks-green reading, if any; 124
# when the read made no progress for its stall interval (unknown, not "no PR").
crew_state_ready_url() {  # <id>
  local line component rc=0
  line=$(fm_run_progress "$CREW_STATE_STALL_SECS" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CREW_STATE_NO_FORGE=1 FM_CREW_STATE_NM_TIMEOUT="$CREW_STATE_STALL_SECS" \
    "$CREW_STATE_BIN" "$1" 2>/dev/null) || rc=$?
  ! fm_timed_out "$rc" || return 124
  [ "$rc" -eq 0 ] || return 1
  case "$line" in "state: done · "*" · $READY_DETAIL"*': '*) ;; *) return 1 ;; esac
  component=${line#* · "$READY_DETAIL"}
  component=${component%% · *}
  printf '%s\n' "${component##*: }"
  case "$line" in *' · run: '*) line=${line##* · run: }; printf '%s' "${line%% *}" ;; esac
}

# The second a no-mistakes run was created, read from its run id: a ULID, whose
# first ten Crockford base32 characters are that time in milliseconds. Nonzero
# for anything else.
run_created_epoch() {  # <run-id>
  local id=$1 alphabet=0123456789ABCDEFGHJKMNPQRSTVWXYZ ms=0 i rest
  [ "${#id}" -eq 26 ] || return 1
  case "$id" in [!0-7]*) return 1 ;; esac
  for ((i = 0; i < 26; i++)); do
    rest=${alphabet%%"${id:i:1}"*}
    [ "$rest" != "$alphabet" ] || return 1
    [ "$i" -lt 10 ] || continue
    ms=$((ms * 32 + ${#rest}))
  done
  printf '%s' "$((ms / 1000))"
}

# At most the final 64 KiB of the status bytes this incarnation wrote: those past
# the spawn_status_bytes offset bin/fm-spawn.sh recorded, or the log's tail for a
# record that predates the offset. An offset that is not a number yields nothing.
status_since_spawn() {  # <status-file> <spawn_status_bytes>
  local file=$1 bytes=$2 size start
  [ -n "$bytes" ] || { tail -c 65536 "$file"; return; }
  case "$bytes" in *[!0-9]*|0[0-9]*|???????????????????*) return 0 ;; esac
  _fm_status_file_size "$file" size || return 1
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$size" -gt "$bytes" ] || return 0
  start=$bytes
  [ $((size - bytes)) -le 65536 ] || start=$((size - 65536))
  if [ "$start" -gt "$bytes" ]; then
    _fm_status_read_span "$file" "$start" "$((size - start))" 0 | tail -n +2
  else
    _fm_status_read_span "$file" "$start" "$((size - start))" 0
  fi
}

# The second in a spawn generation (s<epoch>.<pid>.<random>), or `unknown`.
gen_epoch() {  # <gen>
  local epoch=unknown
  case "$1" in s[0-9]*.*) epoch=${1#s}; epoch=${epoch%%.*} ;; esac
  case "$epoch" in *[!0-9]*|0[0-9]*|?????????????*) epoch=unknown ;; esac
  printf '%s' "$epoch"
}

# Whether a pass has anything to do with a record: it is a ship in a PR mode, or
# it cannot be read here (reconcile_one then reports it). The read starts no
# process and sources nothing.
record_can_act() {  # <meta>
  local line kind='' mode='' more=1
  { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; } || return 0
  # Each turn clears the line first and the loop ends on the first read that
  # fails, so no read result can keep it going; the text of that last read is a
  # final line with no newline and is still parsed.
  {
    while [ "$more" -eq 1 ]; do
      line=
      IFS= read -r line || more=0
      case "$line" in
        kind=*) kind=${line#kind=} ;;
        mode=*) mode=${line#mode=} ;;
      esac
    done
  } < "$1" 2>/dev/null || return 0
  [ "$kind" = ship ] || return 1
  case "$mode" in no-mistakes|direct-PR) return 0 ;; esac
  return 1
}

# Metadata is read once, without sourcing worker-controlled bytes.
reconcile_one() {  # <meta> <id>
  local meta=$1 id=$2 line kind='' mode='' pr='' note url='' relaunched='' run='' spawn_gen='' bytes=''
  local relaunched_gen='' legacy='' at_ep
  local ready='' refusal="$CACHE/$2.refused" refused_at output age previous='' rc=0
  if [ ! -f "$meta" ] || [ -L "$meta" ] || [ ! -r "$meta" ]; then
    printf 'pr-ready: %s: unreadable task record; skipped\n' "$id"
    return 0
  fi
  if ! output=$(cat -- "$meta" 2>/dev/null); then
    printf 'pr-ready: %s: unreadable task record; skipped\n' "$id"
    return 0
  fi
  while IFS= read -r line; do
    case "$line" in
      kind=*) kind=${line#kind=} ;;
      mode=*) mode=${line#mode=} ;;
      pr=*) pr=${line#pr=} ;;
      pr_relaunched_gen=*) relaunched=${line#pr_relaunched_gen=} ;;
      relaunched_gen=*) relaunched_gen=${line#relaunched_gen=} ;;
      spawn_gen=*) spawn_gen=${line#spawn_gen=} ;;
      spawn_status_bytes=*) bytes=${line#spawn_status_bytes=} ;;
    esac
  done <<< "$output"
  [ "$kind" = ship ] || return 0
  case "$mode" in no-mistakes|direct-PR) ;; *) return 0 ;; esac
  if [ -n "$pr" ]; then
    rc=0
    fm_run_progress "$CREW_STATE_STALL_SECS" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$AUTO_REVIEW_BIN" step "$id" || rc=$?
    ! fm_timed_out "$rc" || printf 'pr-ready: %s: the review step made no progress for %ss; stopped, read again next pass\n' "$id" "$CREW_STATE_STALL_SECS"
    [ "$mode" = no-mistakes ] && [ -n "$relaunched" ] || return 0
    relaunched=$(gen_epoch "$relaunched")
    rc=0
  else
    [ -n "$bytes" ] || [ -z "$spawn_gen" ] || legacy=$(gen_epoch "$spawn_gen")
    relaunched=$legacy
    [ -z "$relaunched_gen" ] || relaunched=$(gen_epoch "$relaunched_gen")
  fi
  if [ -e "$refusal" ] || [ -L "$refusal" ]; then
    refused_at=$(_fm_status_file_mtime "$refusal") || refused_at=0
    age=$(($(date +%s) - ${refused_at:-0}))
    [ "$age" -lt 0 ] || [ "$age" -ge "$REFUSAL_RETRY_SECS" ] || return 0
  fi
  output=
  if [ -z "$pr" ] && { [ -e "$STATE/$id.status" ] || [ -L "$STATE/$id.status" ]; }; then
    if [ ! -f "$STATE/$id.status" ] || [ -L "$STATE/$id.status" ] || [ ! -r "$STATE/$id.status" ] \
      || ! status_since_spawn "$STATE/$id.status" "$bytes" > "$SCRATCH" 2>/dev/null; then
      printf 'pr-ready: %s: unreadable status log; skipped\n' "$id"
      return 0
    fi
    # Tail the snapshot, never ask last_status_line to widen into the real log.
    # Pipe it: uutils 0.10.0 (Ubuntu 26.04) tail -n prints nothing for a seekable
    # file of exactly 64 KiB, which is every snapshot of a large log.
    output=$(cat -- "$SCRATCH" | tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES")
  fi
  while IFS= read -r line; do
    fm_dod_should_gate_ship_done ship "$mode" "$line" || continue
    if [ -n "$legacy" ]; then
      [ "$legacy" != unknown ] && _fm_status_at_epoch "$line" at_ep && [ "$at_ep" -gt "$legacy" ] || continue
    fi
    ready=$line
  done <<< "$output"
  if [ -n "$ready" ]; then
    status_line_note "$ready" note
    url=$(fm_dod_pr_url_from_done_note "$note") || return 0
  else
    [ "$mode" = no-mistakes ] || return 0
    url=$(crew_state_ready_url "$id") || rc=$?
    run=${url#*$'\n'}
    url=${url%%$'\n'*}
    [ "$rc" -ne 124 ] || printf 'pr-ready: %s: run reading made no progress for %ss, so its PR is unknown; read again next pass\n' "$id" "$CREW_STATE_STALL_SECS"
    [ "$rc" -eq 0 ] || return 0
    if [ -n "$relaunched" ]; then
      run=$(run_created_epoch "$run") && [ "$relaunched" != unknown ] || return 0
      [ "$run" -gt "$relaunched" ] || return 0
    fi
  fi
  fm_pr_url_parse "$url" || return 0
  url=$FM_PR_URL
  [ ! -f "$refusal" ] || [ -L "$refusal" ] || previous=$(cat -- "$refusal" 2>/dev/null) || previous=
  if output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DOD_NM_STALL_SECS="$CREW_STATE_STALL_SECS" \
    FM_PR_CHECK_HAS_EXPECTED_SPAWN_GEN=1 FM_PR_CHECK_EXPECTED_SPAWN_GEN="$spawn_gen" \
    "$SCRIPT_DIR/fm-pr-check.sh" "$id" "$url" 2>&1); then
    rm -f -- "$refusal"
    printf 'pr-ready: %s: registered %s\n' "$id" "$url"
  elif [ "$?" -eq 75 ]; then
    # The run did not answer, so nothing was refused: no new wake, and the last
    # refusal memo stays as it is, so a repeat of that refusal is not woken twice;
    # its age is already past the back-off, so the next pass reads it again.
    printf 'pr-ready: %s: the run did not answer, so registration of %s is unknown; read again next pass\n' "$id" "$url"
  else
    # Only the registrar's own error lines are the reason: the fm-guard.sh
    # banner it also prints changes from pass to pass.
    output=$(printf '%s\n' "$output" | grep '^error: ') || output=
    [ -n "$output" ] || output='fm-pr-check.sh failed without an error line'
    printf 'pr-ready: %s: registration refused: %s\n' "$id" "${output//$'\n'/; }"
    if [ "$output" = "$previous" ] \
      || fm_wake_append check "pr-ready-refused:$id" \
        "check: pr-ready $id: registration of $url refused: ${output//$'\n'/; }"; then
      printf '%s\n' "$output" > "$SCRATCH"
    else
      printf 'pr-ready: %s: refusal wake could not be queued\n' "$id"
      : > "$SCRATCH"
    fi
    mv -f -- "$SCRATCH" "$refusal"
    SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
  fi
}

# The record cap bounds local reads and forge attempts; the watcher's stall
# interval stops a pass that goes silent. Advance before calling the registrar, not after it:
# a timeout must preserve progress even when no refusal can be recorded.
CURSOR="$CACHE/cursor"
cursor=
if [ -f "$CURSOR" ] && [ ! -L "$CURSOR" ]; then
  IFS= read -r cursor < "$CURSOR" || cursor=
  fm_pr_task_id_valid "$cursor" || cursor=
fi
count=0
shopt -s nullglob
for half in after before; do
  for meta in "$STATE"/*.meta; do
    id=${meta##*/}; id=${id%.meta}
    fm_pr_task_id_valid "$id" || continue
    if [ "$half" = after ]; then
      [[ "$id" > "$cursor" ]] || continue
    else
      [[ "$id" > "$cursor" ]] && continue
    fi
    record_can_act "$meta" || continue
    [ "$count" -lt 8 ] || break 2
    printf '%s\n' "$id" > "$SCRATCH"
    mv -f -- "$SCRATCH" "$CURSOR"
    SCRATCH=$(mktemp "$CACHE/pass.XXXXXX")
    count=$((count + 1))
    reconcile_one "$meta" "$id"
  done
done
