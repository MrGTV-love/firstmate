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

# The home-scoped command environment, as env(1) arguments in HOME_ENV.
home_env() {  # <home>
  HOME_ENV=(PATH="$1/fakebin:$PATH" FORGE="$1/forge" HEAD_A="$HEAD_A" GH_SHIM_LOG="$1/forge/shim.log"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1/root" FM_STATE_OVERRIDE="$1/state"
    FM_DATA_OVERRIDE="$1/data" FM_CONFIG_OVERRIDE="$1/config" FM_CONTRIBUTIONS_NOW="$NOW")
}

with_home() {
  local home=$1; shift
  home_env "$home"
  env "${HOME_ENV[@]}" "$@"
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
# Every step of the launch execs the next, so the background job this shell
# tracks is the watcher itself and fm_test_signal_job can reach it.
CONTRIB_WATCHER_LAUNCHER=
CONTRIB_WATCHER_PID=
CONTRIB_WATCHER_POLLS=
start_contribution_watcher() {  # <home> <out> [env...]
  local home=$1 out=$2
  shift 2
  CONTRIB_WATCHER_POLLS="$out.polls"
  fm_test_track_watcher_state "$home/state"
  home_env "$home"
  # shellcheck disable=SC2016 # The launcher shell expands its own arguments.
  (
    exec env "${HOME_ENV[@]}" FM_WATCH_FOREGROUND_CHECKPOINT=1 FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 \
      FM_HEARTBEAT=999999 FM_TEST_SLEEP_COUNT="$CONTRIB_WATCHER_POLLS" "$@" \
      bash -c 'printf "%s\n" "$$" > "$1.tmp" && mv -f "$1.tmp" "$1" && exec "$2"' \
      _ "$out.pid" "$ROOT/bin/fm-watch.sh"
  ) > "$out" 2> "$out.err" &
  CONTRIB_WATCHER_LAUNCHER=$!
  fm_test_wait_until --while-alive "$CONTRIB_WATCHER_LAUNCHER" -- test -s "$out.pid" || return 1
  CONTRIB_WATCHER_PID=$(cat "$out.pid")
  [ "$CONTRIB_WATCHER_PID" = "$CONTRIB_WATCHER_LAUNCHER" ]
}

contribution_watcher_polled_twice() {
  [ "$(cat "$CONTRIB_WATCHER_POLLS" 2>/dev/null || echo 0)" -ge 2 ]
}

# Exited, whether or not this shell has reaped it yet.
contribution_watcher_gone() {
  ! is_live_non_zombie "$CONTRIB_WATCHER_PID"
}

# Wait for the watcher to exit and return its exit status. The wait is bounded
# by fm_test_wait_until's no-progress policy, so a watcher hung in its cleanup
# fails the suite instead of holding it: it is then killed and reported as 124.
finish_contribution_watcher() {
  if ! fm_test_wait_until --while-alive "$CONTRIB_WATCHER_LAUNCHER" -- contribution_watcher_gone; then
    fm_test_signal_job KILL "$CONTRIB_WATCHER_LAUNCHER" || true
    wait "$CONTRIB_WATCHER_LAUNCHER" 2>/dev/null
    return 124
  fi
  wait "$CONTRIB_WATCHER_LAUNCHER"
}

# Stop a watcher that must still be running, and return its exit status: 143 is
# a watcher TERM ended. One that already exited is 125, never signalled by a pid
# the system may have reused since.
stop_contribution_watcher() {
  fm_test_signal_job TERM "$CONTRIB_WATCHER_LAUNCHER" || {
    wait "$CONTRIB_WATCHER_LAUNCHER" 2>/dev/null
    return 125
  }
  finish_contribution_watcher
}
