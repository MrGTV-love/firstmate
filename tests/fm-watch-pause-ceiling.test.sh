#!/usr/bin/env bash
# Watcher behavior of the opt-in pause ceiling (config/pause-ceiling): an
# overdue declared `paused:` wait opens one keyed `paused-overdue-<task>`
# decision instead of the plain recheck, stays out of the wedge ladder, survives
# pane churn and unrelated events, and closes when the worker writes another
# status event (bin/fm-watch.sh pause_overdue_reconcile, bin/fm-classify-lib.sh
# status_pause_is_overdue). Daemon-side coverage lives in
# tests/fm-daemon-pause-ceiling.test.sh. Shared fixtures live in
# tests/fm-watch-triage-helpers.sh.
set -u

# shellcheck source=tests/fm-watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage-helpers.sh"

# The pause ceiling is opt-in; a case that exercises it arms the home's presence flag.
arm_pause_ceiling() {  # <home-dir>
  mkdir -p "$1/config" && : > "$1/config/pause-ceiling"
}

# The shared until_watch, with this fixture's config directory passed so the
# watcher reads the case's own pause-ceiling flag.
until_watch() {  # <dir> <cadence> -> pid in UNTIL_PID
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-until FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="$2" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 &
  UNTIL_PID=$!
}

test_pause_ceiling_dated_overdue_pause_opens_one_decision() {
  local dir state class
  dir=$(paused_until_fixture until-overdue "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"
  arm_pause_ceiling "$dir"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = paused ] || fail "overdue dated pause classified as working: $class"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "a declared wait whose until time passed was not rechecked ahead of the cadence"; }
  grep -F 'stale: test:fm-until' "$dir/watch.out" >/dev/null || fail "the due recheck did not print a stale wake: $(cat "$dir/watch.out")"
  grep -F 'wait overdue - decide or release' "$dir/watch.out" >/dev/null \
    || fail "the overdue recheck did not request a decision: $(cat "$dir/watch.out")"
  grep -F 'possible wedge' "$dir/watch.out" >/dev/null && fail "a due declared wait was mislabeled a possible wedge"
  grep -F 'paused-overdue-until' < <(status_open_decisions "$state/until.status") >/dev/null \
    || fail "the overdue pause did not open a keyed decision"
  local heartbeat
  heartbeat=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; STATE="$2"; heartbeat_scan_finds_actionable; printf "%s" "$FM_HEARTBEAT_SURFACE_ENDPOINTS"' _ "$WATCH" "$state") \
    || fail "heartbeat did not classify the overdue pause as actionable"
  case "$heartbeat" in *until.status*) ;; *) fail "heartbeat omitted overdue pause status: $heartbeat" ;; esac
  # The due recheck fires once per declaration: a second watcher on the same
  # unchanged declaration absorbs it again.
  ack_stopped_cycle "$state" || fail "could not acknowledge the due recheck"
  : > "$dir/watch.out"
  until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "the due recheck repeated on every poll instead of once per declaration: $(cat "$dir/watch.out")"
  fi
  reap "$UNTIL_PID"
  printf 'working: resumed\n' >> "$state/until.status"
  # A fresh watcher observes the resumed status and closes the keyed decision.
  : > "$dir/watch.out"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "resumed worker did not clear the overdue decision"; }
  [ -z "$(status_open_decisions "$state/until.status")" ] \
    || fail "resuming the worker did not close the overdue pause decision"
  pass "with config/pause-ceiling, a dated pause past its ceiling opens one keyed decision that a worker event closes"
}

test_pause_ceiling_absent_keeps_old_pauses_on_the_recheck() {
  local dir state statusf before
  dir=$(paused_until_fixture pause-ceiling-absent "" 90000); state="$dir/state"; statusf="$state/until.status"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  before=$(cat "$statusf")
  # A marker left by an earlier opt-in must not change anything once the flag is gone.
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
    . "$1"
    wake() { :; }
    printf "%s:%s\n" "$(stat_devino "$2")" "$(_fm_status_file_size "$2")" > "$STATE/.paused-overdue-until"
    status_pause_is_overdue "paused: waiting for an external dependency" 90000 "$(date +%s)" && exit 3
    pause_overdue_reconcile until "$2" && exit 4
    handle_paused_stale test:fm-until until hash
  ' _ "$WATCH" "$statusf" || fail "without config/pause-ceiling an old pause was treated as overdue"
  [ "$(cat "$statusf")" = "$before" ] || fail "without config/pause-ceiling the watcher wrote to the status log: $(cat "$statusf")"
  [ -e "$state/.paused-overdue-until" ] || fail "without config/pause-ceiling the watcher touched a leftover overdue marker"
  grep -F 'stale: test:fm-until' "$state/.wake-queue" >/dev/null || fail "without config/pause-ceiling the old pause was not rechecked"
  grep -F 'wait overdue' "$state/.wake-queue" >/dev/null && fail "without config/pause-ceiling the recheck asked for an overdue decision"
  pass "without config/pause-ceiling an old pause keeps the plain recheck and opens no decision"
}

test_overdue_resume_race_uses_pause_snapshot() {
  local dir state statusf timing
  for timing in before after; do
    dir=$(paused_until_fixture "overdue-resume-race-$timing" "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
    arm_pause_ceiling "$dir"
    FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
      . "$1"
      original_append=$(declare -f fm_wake_status_append_self_announced)
      eval "${original_append/fm_wake_status_append_self_announced ()/original_append_impl ()}"
      fm_wake_status_append_self_announced() {
        case "$3" in blocked*)
          [ "$timing" != before ] || printf "working: resumed\n" >> "$2"
          original_append_impl "$@"
          [ "$timing" != after ] || printf "working: resumed\n" >> "$2"
          return 1 ;;
        esac
        original_append_impl "$@"
      }
      timing=$3
      handle_paused_stale test:fm-until until hash
      [ ! -s "$STATE/.wake-queue" ] || exit 1
      [ ! -e "$STATE/.paused-overdue-until" ] || exit 1
      [ -z "$(status_open_decisions "$2")" ] || exit 1
      grep -Fq "resolved [key=paused-overdue-until]" "$2"
    ' _ "$WATCH" "$statusf" "$timing" || fail "initial overdue publication missed a resume ($timing)"
  done
  pass "overdue publication reconciles resumes before or after the blocker append without a stale alert"
}

test_busy_overdue_pause_does_not_enter_wedge_ladder() {
  local dir state statusf
  dir=$(paused_until_fixture busy-overdue "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=1 bash -c '
    . "$1"
    wake() { :; }
    key=$(window_key test:fm-until)
    since="$STATE/.stale-since-$key"; escalations="$STATE/.escalated-$key"
    busy_turn_bound_check test:fm-until until first "$since" "$escalations" || exit 1
    status_open_decisions "$2" | grep -Fq paused-overdue-until || exit 1
    before=$(wc -l < "$STATE/.wake-queue")
    busy_turn_bound_check test:fm-until until second "$since" "$escalations" || exit 1
    busy_turn_bound_check test:fm-until until third "$since" "$escalations" || exit 1
    [ "$(wc -l < "$STATE/.wake-queue")" = "$before" ] || exit 1
    [ ! -e "$since" ] && [ ! -e "$escalations" ] || exit 1
    printf "working: resumed\n" >> "$2"
    STALE_ESCALATE_SECS=999999
    busy_turn_bound_check test:fm-until until resumed "$since" "$escalations"
    [ "$?" -eq 1 ] && [ -e "$since" ] || exit 1
    [ -z "$(status_open_decisions "$2")" ]
  ' _ "$WATCH" "$statusf" || fail "busy overdue pause repeated a wake or lost normal wedge tracking after resume"
  pass "busy overdue decisions suppress wedge alerts until a worker event, then restore ordinary tracking"
}

test_overdue_marker_survives_reconcile_and_closes_on_working() {
  local dir state statusf
  dir=$(paused_until_fixture overdue-marker-eof "" 90000); state="$dir/state"; statusf="$state/overdue-marker-eof.status"
  arm_pause_ceiling "$dir"
  printf 'holding: waiting for an external dependency\n' > "$statusf"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_CLASSIFY_PAUSED_VERB=holding bash -c '
    . "$1"
    fm_wake_status_append_self_announced() { printf "%s\n" "$3" >> "$2"; }
    fm_wake_append() { :; }
    wake() { :; }
    resurface_absorbed test:fm-overdue "$STATE/.paused-resurfaced-overdue-marker-eof" 90000 overdue "" 0 "$2" \
      "blocked [key=paused-overdue-overdue-marker-eof]: paused 90000s, wait overdue - decide or release" \
      "$STATE/.paused-overdue-overdue-marker-eof" "$(stat_devino "$2"):$(_fm_status_file_size "$2")"
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    printf "blocked [key=other]: unrelated decision\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "holding [at=200]: waiting for an external dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "Still waiting for the dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "working: resumed\n" >> "$2"
    FM_CLASSIFY_RESOLVE_VERB=answered pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    grep -Fq "answered [key=paused-overdue-overdue-marker-eof]" "$2" || exit 1
    ! FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions "$2" | grep -Fq paused-overdue-overdue-marker-eof || exit 1
    printf "holding: waiting for an external dependency\n" >> "$2"
    offset=$(_fm_status_file_size "$2")
    identity=$(stat_devino "$2")
    printf "%s:%s\n" "$identity" "$offset" > "$STATE/.paused-overdue-overdue-marker-eof"
    printf "blocked [key=paused-overdue-overdue-marker-eof]: overdue\n" >> "$2"
    printf "merged\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "holding: waiting for an external dependency\n" >> "$2"
    offset=$(_fm_status_file_size "$2")
    identity=$(stat_devino "$2")
    printf "%s:%s\n" "$identity" "$offset" > "$STATE/.paused-overdue-overdue-marker-eof"
    printf "blocked [key=paused-overdue-overdue-marker-eof]: overdue\n" >> "$2"
    printf "holding [at=300]: waiting for an external dependency\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 0 ] || exit 1
    [ -s "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    printf "needs-decision: captain input required\n" >> "$2"
    pause_overdue_reconcile overdue-marker-eof "$2"; [ "$?" -eq 1 ] || exit 1
    [ ! -e "$STATE/.paused-overdue-overdue-marker-eof" ] || exit 1
    grep -Fq "resolved [key=paused-overdue-overdue-marker-eof]" "$2"
  ' _ "$WATCH" "$statusf" || fail "a freshly written overdue marker did not survive reconcile and close on working"
  pass "a fresh overdue marker survives reconciliation and closes when the worker resumes"
}

test_overdue_terminal_status_ignores_pane_display_churn() {
  local dir state statusf pid
  dir=$(paused_until_fixture overdue-display-churn "$(( $(date +%s) - 90000 ))" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'window=test:fm-until\nkind=ship\n' > "$state/until.meta"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "overdue pause did not open its decision"; }
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "overdue decision was not opened"
  ack_stopped_cycle "$state" || fail "could not acknowledge overdue decision"

  printf 'idle, waiting for the reset; display changed\n' > "$dir/pane.txt"
  until_watch "$dir" 240
  pid=$UNTIL_PID
  if ! wait_poll_cycle "$state" "$pid" || ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "terminal overdue pause repeated a stale wake after pane display changed: $(cat "$dir/watch.out")"
  fi
  [ ! -s "$dir/watch.out" ] || fail "pane display churn printed another stale wake"
  [ ! -s "$state/.wake-queue" ] || fail "pane display churn queued another stale wake"
  reap "$pid"
  pass "an open overdue decision suppresses terminal stale wakes caused only by pane display churn"
}

test_reused_task_id_does_not_inherit_overdue_pause() {
  local dir state statusf
  dir=$(paused_until_fixture reused-overdue-task "" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '
    . "$1"
    fm_wake_status_append_self_announced() { printf "%s\n" "$3" >> "$2"; }
    fm_wake_append() { :; }
    wake() { :; }
    resurface_absorbed test:fm-until "$STATE/.paused-resurfaced-reused" 90000 overdue "" 0 "$2" "blocked [key=paused-overdue-until]: paused 90000s, wait overdue - decide or release" "$STATE/.paused-overdue-until" "$(stat_devino "$2"):$(_fm_status_file_size "$2")"
    mv "$2" "$2.retired"
    printf "working: fresh task\n" > "$2"
    result=$(pause_state_class test:fm-until until)
    [ "$result" != paused ] || exit 1
    [ ! -e "$STATE/.paused-overdue-until" ]
  ' _ "$WATCH" "$statusf" || fail "a reused task id inherited its prior overdue pause marker"
  pass "a reused task id with fresh working status does not inherit overdue pause state"
}

test_malformed_dated_pause_is_not_undated_overdue() {
  local dir state result class statusf
  dir=$(paused_until_fixture malformed-until "" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting until not-a-time\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 90000 ))" "$statusf"
  result=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 bash -c '. "$1"; status_pause_is_overdue "paused: waiting until not-a-time" 90000 "$(date +%s)"; printf "%s" "$?"' _ "$WATCH")
  [ "$result" = 1 ] || fail "malformed dated pause entered the undated overdue path"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: run-step' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = working ] || fail "watcher classification treated a malformed dated pause as overdue: $class"
  pass "malformed dated pauses remain on bounded recheck"
}

test_undated_pause_age_uses_the_pause_line() {
  local now=1800000000 age
  age=$(bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_age "$2" 7200 "$3"' _ "$ROOT" "paused [at=$((now - 90000))]: waiting" "$now")
  [ "$age" = 90000 ] || fail "a later file touch moved the pause age ($age)"
  age=$(bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_age "$2" 7200 "$3"' _ "$ROOT" "paused: waiting" "$now")
  [ "$age" = 7200 ] || fail "an unstamped pause did not keep the file age ($age)"
  arm_pause_ceiling "$TMP_ROOT/undated-age-home"
  result=$(FM_CONFIG_OVERRIDE="$TMP_ROOT/undated-age-home/config" FM_PAUSE_UNDATED_MAX_SECS=0 bash -c '. "$1/bin/fm-classify-lib.sh"; status_pause_is_overdue "paused: waiting" 9 1800000000; printf "%s" "$?"' _ "$ROOT")
  [ "$result" = 1 ] || fail "zero bound made a fresh pause overdue"
  pass "the undated bound uses the pause timestamp and rejects zero"
}

test_undated_pause_overdue_bound() {
  local dir state statusf class
  dir=$(paused_until_fixture undated-overdue "" 30); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  set_mtime "$(( $(date +%s) - 30 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  export FM_PAUSE_UNDATED_MAX_SECS=60 FM_PAUSE_RESURFACE_SECS=240
  until_watch "$dir" 240
  wait_poll_cycle "$state" "$UNTIL_PID" || { reap "$UNTIL_PID"; fail "fresh undated pause exited before its ceiling"; }
  wait_poll_cycle "$state" "$UNTIL_PID" || { reap "$UNTIL_PID"; fail "undated pause exited before its ceiling"; }
  [ -z "$(status_open_decisions "$statusf")" ] || fail "undated pause opened a decision before its bound"

  set_mtime "$(( $(date +%s) - 61 ))" "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" FM_PAUSE_UNDATED_MAX_SECS=60 FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_FAKE_CREW_STATE='state: working · source: active run' bash -c '. "$1"; pause_state_class test:fm-until until' _ "$WATCH")
  [ "$class" = paused ] || fail "overdue undated pause classified as working: $class"
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "overdue undated pause did not surface"; }
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "overdue undated pause did not open a decision"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; status_open_decisions() { printf called > "$3"; return 1; }; pause_state_class test:fm-until until' _ "$WATCH" "$state" "$dir/open-fold-called")
  [ "$class" = paused ] || fail "unchanged overdue pause did not stay classified as paused: $class"
  [ ! -e "$dir/open-fold-called" ] || fail "unchanged overdue poll folded the full status log"
  ack_stopped_cycle "$state" || fail "could not acknowledge the overdue undated wake"

  printf 'resolved [key=unrelated]: another decision closed\n' >> "$statusf"
  class=$(FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; pause_overdue_reconcile until "$2"; printf "%s" "$?"' _ "$WATCH" "$statusf")
  [ "$class" = 0 ] || fail "an unrelated resolved key cleared the overdue pause decision"
  grep -Fq 'paused-overdue-until' < <(status_open_decisions "$statusf") || fail "the overdue decision closed on an unrelated resolution"

  printf 'working: resumed\n' >> "$statusf"
  until_watch "$dir" 240
  wait_for_exit "$UNTIL_PID" 100 || { reap "$UNTIL_PID"; fail "undated resume did not close decision"; }
  [ -z "$(status_open_decisions "$statusf")" ] || fail "undated resume left decision open"
  unset FM_PAUSE_UNDATED_MAX_SECS FM_PAUSE_RESURFACE_SECS
  pass "undated pauses stay quiet through the bound and close their overdue decision on resume"
}

test_task_retirement_removes_the_overdue_marker() {
  local dir state statusf
  dir=$(paused_until_fixture overdue-retire "" 90000); state="$dir/state"; statusf="$state/until.status"
  arm_pause_ceiling "$dir"
  printf 'paused: waiting for an external dependency\n' > "$statusf"
  printf 'marker\n' > "$state/.paused-overdue-until"
  FM_STATE_OVERRIDE="$state" FM_HOME="$dir" bash -c '. "$1"; status_retire_presentation_task "$2" until' _ "$WATCH" "$state" \
    || fail "task retirement failed"
  [ ! -e "$state/.paused-overdue-until" ] || fail "task retirement left the overdue pause marker"
  pass "task retirement removes the overdue pause marker"
}

test_pause_ceiling_dated_overdue_pause_opens_one_decision
test_pause_ceiling_absent_keeps_old_pauses_on_the_recheck
test_overdue_resume_race_uses_pause_snapshot
test_busy_overdue_pause_does_not_enter_wedge_ladder
test_overdue_marker_survives_reconcile_and_closes_on_working
test_overdue_terminal_status_ignores_pane_display_churn
test_reused_task_id_does_not_inherit_overdue_pause
test_malformed_dated_pause_is_not_undated_overdue
test_undated_pause_age_uses_the_pause_line
test_undated_pause_overdue_bound
test_task_retirement_removes_the_overdue_marker
