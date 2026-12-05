#!/usr/bin/env bash
# Shared fixtures for tests/fm-contributions.test.sh: a fake forge home, the
# home-scoped command environment, and a directly started watcher. Sourced after
# tests/lib.sh; the functions read the suite's NOW, HEAD_A, and record helper.

forge_home() {
  local home=$1
  mkdir -p "$home/forge" "$home/root/bin" "$home/wt"
  printf '#!/bin/sh\nexit 0\n' > "$home/root/bin/fm-guard.sh"
  chmod +x "$home/root/bin/fm-guard.sh"
  printf 'worktree=%s/wt\nkind=ship\n' "$home" > "$home/state/delivery.meta"
  chmod 600 "$home/state/delivery.meta"
  record "$home" delivery 8 open mergeable
  printf '%s\n' "$HEAD_A" > "$home/forge/head"
  printf '[]\n' > "$home/forge/comments.json"
  printf '[]\n' > "$home/forge/reviews.json"
  printf '[]\n' > "$home/forge/inline.json"
  printf '[]\n' > "$home/forge/labels.json"
  printf '[]\n' > "$home/forge/events.json"
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
case "$*" in
  'pr view '*headRefOid,reviewDecision*)
    jq -n --arg head "$(cat "$FORGE/head")" '{headRefOid:$head,reviewDecision:"APPROVED"}' ;;
  'pr view '*headRefOid*) cat "$FORGE/head" ;;
  'pr view '*state*) printf 'OPEN\n' ;;
  'api repos/o/r/pulls/8'|'api repos/o/r/pulls/9'|'api repos/o/r/pulls/10')
    jq -n --arg head "$(cat "$FORGE/head")" --arg state "$(cat "$FORGE/state" 2>/dev/null || printf open)" '
      {state:(if $state == "open" then "open" else "closed" end),user:{login:"author"},head:{sha:$head},draft:false,
       mergeable:(if $state == "open" then true else null end),
       merged_at:(if $state == "merged" then "2026-09-16T07:00:00Z" else null end)}' ;;
  'api repos/o/r/issues/9')
    jq -n --slurpfile labels "$FORGE/labels.json" '{state:"open",user:{login:"author"},labels:$labels[0]}' ;;
  'api repos/o/r/issues/'*'/events?'*) jq -c . "$FORGE/events.json" ;;
  'api repos/o/r/issues/'*'/comments?'*) jq -c . "$FORGE/comments.json" ;;
  'api repos/o/r/pulls/'*'/reviews?'*) jq -c . "$FORGE/reviews.json" ;;
  'api repos/o/r/pulls/'*'/comments?'*) jq -c . "$FORGE/inline.json" ;;
  'api repos/o/r/commits/'*'/check-runs?'*)
    printf '{"check_runs":[{"name":"test","id":1,"status":"completed","conclusion":"success","started_at":"2026-09-16T08:00:00Z"}]}\n' ;;
  'api repos/o/r/commits/'*'/statuses?'*) printf '[]\n' ;;
  'api repos/o/r') printf '{"permissions":{"push":false}}\n' ;;
  *) printf 'unexpected gh fixture call: %s\n' "$*" >&2; exit 1 ;;
esac
SH
  chmod +x "$home/fakebin/gh"
  fm_gh_http_shim "$home/fakebin"
}

with_home() {
  local home=$1; shift
  PATH="$home/fakebin:$PATH" FORGE="$home/forge" HEAD_A="$HEAD_A" GH_SHIM_LOG="$home/forge/shim.log" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$home/root" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_CONTRIBUTIONS_NOW="$NOW" "$@"
}

registered_checks() {
  local home=$1 check
  for check in "$home/state/"*.check.sh; do
    [ -f "$check" ] || continue
    with_home "$home" bash "$check" || fail 'registered check failed'
  done
}

# Start the watcher as the foreground checkpoint does, but directly, so each wait
# is bounded by the watcher's own completed poll cycles instead of a checkpoint
# deadline that a loaded host spends before the first sweep ends. The caller
# exports the poll counter first: fm_test_export_sleep_counter event_wait_or_sleep.
# The launcher records the watcher's birth identity before it execs, so only
# that watcher is ever signalled.
CONTRIB_WATCHER_LAUNCHER=
CONTRIB_WATCHER_PID=
CONTRIB_WATCHER_RECORD=
CONTRIB_WATCHER_POLLS=
CONTRIB_WATCHER_STATUS=
start_contribution_watcher() {  # <home> <out> [env...]
  local home=$1 out=$2
  shift 2
  CONTRIB_WATCHER_POLLS="$out.polls"
  CONTRIB_WATCHER_RECORD="$out.pid"
  fm_test_track_watcher_state "$home/state"
  # shellcheck disable=SC2016 # The launcher shell expands its own arguments.
  with_home "$home" env FM_WATCH_FOREGROUND_CHECKPOINT=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 \
    FM_HEARTBEAT=999999 FM_TEST_SLEEP_COUNT="$CONTRIB_WATCHER_POLLS" "$@" \
    bash -c 'fm_test_record_process "$1.tmp" && mv -f "$1.tmp" "$1" && exec "$2"' \
    _ "$CONTRIB_WATCHER_RECORD" "$ROOT/bin/fm-watch.sh" > "$out" 2> "$out.err" &
  CONTRIB_WATCHER_LAUNCHER=$!
  fm_test_wait_until --while-alive "$CONTRIB_WATCHER_LAUNCHER" -- test -s "$CONTRIB_WATCHER_RECORD" || return 1
  # shellcheck disable=SC2034 # The suite bounds its waits by this watcher's life.
  CONTRIB_WATCHER_PID=$(cut -f1 "$CONTRIB_WATCHER_RECORD")
}

contribution_watcher_polled_twice() {
  [ "$(cat "$CONTRIB_WATCHER_POLLS" 2>/dev/null || echo 0)" -ge 2 ]
}

# The launcher job, whose exit status is the watcher's, has exited.
contribution_launcher_gone() {
  local stat
  kill -0 "$CONTRIB_WATCHER_LAUNCHER" 2>/dev/null || return 0
  stat=$(ps -o stat= -p "$CONTRIB_WATCHER_LAUNCHER" 2>/dev/null) || return 0
  case "$stat" in *Z*) return 0 ;; esac
  return 1
}

# Wait, by outcome, for the watcher to exit and leave its exit status in
# CONTRIB_WATCHER_STATUS; a watcher that hangs instead fails the wait.
# shellcheck disable=SC2034 # The suite asserts CONTRIB_WATCHER_STATUS.
await_contribution_watcher_exit() {
  fm_test_wait_until --while-alive "$CONTRIB_WATCHER_LAUNCHER" -- contribution_launcher_gone || return 1
  CONTRIB_WATCHER_STATUS=0
  wait "$CONTRIB_WATCHER_LAUNCHER" || CONTRIB_WATCHER_STATUS=$?
}

# Stop the watcher with TERM while it is still the one this suite started, then
# wait for its exit. Returns 1 when it had already exited before the stop.
stop_contribution_watcher() {
  local live=1
  fm_test_signal_owned TERM "$CONTRIB_WATCHER_RECORD" fm-watch.sh || live=0
  await_contribution_watcher_exit || return 1
  [ "$live" -eq 1 ]
}
