#!/usr/bin/env bash
# How a bounded checkpoint's stop reaches its watcher: wherever the stop lands,
# the watcher closes like an ordinary watcher and releases state/.watch.lock.
# A supervision host the checkpoint runs instead finishes its own cleanup.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint-stop)

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

# An exited process that its parent has not reaped yet is gone too; kill -0
# still accepts that zombie.
process_gone() {  # <pid>
  ! is_live_non_zombie "$1"
}

# Wait for <pid> to exit, however long a loaded host takes; a process that
# stalls instead fails the wait.
await_gone() {  # <pid>
  fm_test_wait_until --while-alive "$1" -- process_gone "$1"
}

# A lock path is gone only when neither it nor a dangling link is left: lock
# acquisition reads a link as an owner (-L) even when its target is gone.
assert_path_gone() {  # <path> <message>
  [ ! -e "$1" ] && [ ! -L "$1" ] || fail "$2"
}

# Starts a real checkpoint in a process group of its own, as a harness runs it,
# and records its identity so only that checkpoint is ever signalled.
start_checkpoint() {  # <home>; sets CHECKPOINT_PID
  local home=$1
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$CHECKPOINT" --seconds 30 >"$home/out.txt" 2>"$home/err.txt" &
  CHECKPOINT_PID=$!
  fm_test_record_process "$home/checkpoint.pid" "$CHECKPOINT_PID" \
    || fail "the checkpoint exited before it could be recorded: $(cat "$home/out.txt" "$home/err.txt")"
}

# A harness cancels the checkpoint's own group; its bound, in a group of its
# own, sees the checkpoint go and stops the watcher.
cancel_checkpoint() {  # <home>
  fm_test_signal_owned TERM "$1/checkpoint.pid" fm-watch-checkpoint.sh group \
    || fail "could not signal the checkpoint's process group"
  await_gone "$CHECKPOINT_PID" || fail "the cancelled checkpoint did not exit"
  wait "$CHECKPOINT_PID" 2>/dev/null || true
}

# The watcher waits for the wake-queue lock in its startup window and has
# recorded that wait under its own pid.
watcher_waits_for_queue_lock_in_startup() {  # <state>
  local watcher record
  watcher=$(cat "$1/.watch.lock/pid" 2>/dev/null) || return 1
  [ -n "$watcher" ] || return 1
  for record in "$1"/.lock-monitor.wait.*; do
    [ -f "$record" ] || continue
    [ "$(sed -n 1p "$record")" = "$watcher" ] || continue
    case "$(sed -n 2p "$record")" in */.wake-queue.lock) return 0 ;; esac
  done
  return 1
}

# A checkpoint's deadline can land before its watcher has finished starting, and
# under load it often does. A stop there is not a startup failure: the watcher
# must release its lock rather than leave it behind as a crashed watcher's.
# A spilled wake makes startup replay the queue, and a live holder keeps the
# queue lock, so the stop deterministically lands inside the startup window.
test_stop_during_watcher_startup_releases_the_lock() {
  local home state holder watcher_pid
  home=$(make_home startup-stop)
  state="$home/state"
  printf 'check\nspilled\ncheck: spilled before startup\n' > "$state/.wake-spill.1"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 1
    exec sleep 300
  ' _ "$ROOT/bin/fm-wake-lib.sh" &
  holder=$!
  fm_test_record_process "$home/holder.pid" "$holder" || fail "the queue-lock holder exited before it could be recorded"
  fm_test_wait_until --while-alive "$holder" -- test -s "$state/.wake-queue.lock/pid" \
    || fail "the queue-lock holder did not take the lock"
  start_checkpoint "$home"
  if ! fm_test_wait_until --while-alive "$CHECKPOINT_PID" -- watcher_waits_for_queue_lock_in_startup "$state"; then
    fm_test_signal_owned KILL "$home/checkpoint.pid" fm-watch-checkpoint.sh group || true
    fm_test_signal_owned KILL "$home/holder.pid" 'sleep 300' || true
    fail "the watcher never waited for the queue lock in startup: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  [ ! -e "$state/.last-watcher-beat" ] || fail "the watcher left startup before the stop"
  watcher_pid=$(cat "$state/.watch.lock/pid")
  cancel_checkpoint "$home"
  await_gone "$watcher_pid" || fail "the watcher stopped during startup did not exit"
  fm_test_signal_owned TERM "$home/holder.pid" 'sleep 300' || fail "the queue-lock holder was not left running"
  await_gone "$holder" || fail "the queue-lock holder did not exit"
  wait "$holder" 2>/dev/null || true
  assert_path_gone "$state/.watch.lock" "a watcher stopped during startup kept its lock"
  assert_contains "$(cat "$state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped during startup did not publish its downtime for the next arm"
  pass "a watcher stopped during startup releases its lock and publishes its downtime"
}

# Starts a real checkpoint, then stops it as stop_started_checkpoint_at does.
stop_checkpoint_at() {  # <home> <reached-command...>
  start_checkpoint "$1"
  stop_started_checkpoint_at "$@"
}

# Waits until <reached> succeeds, then cancels the started checkpoint's own
# group and waits for its watcher to exit.
stop_started_checkpoint_at() {  # <home> <reached-command...>
  local home=$1 watcher_pid
  shift
  if ! fm_test_wait_until --while-alive "$CHECKPOINT_PID" -- "$@"; then
    fm_test_signal_owned KILL "$home/checkpoint.pid" fm-watch-checkpoint.sh group || true
    fail "the watcher never reached the stop point: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  cancel_checkpoint "$home"
  await_gone "$watcher_pid" || fail "the stopped watcher did not exit"
}

assert_stopped_cleanly() {  # <state> <window>
  assert_path_gone "$1/.watch.lock" "a watcher stopped $2 kept its lock"
  assert_path_gone "$1/.watch.lock.steal" "a watcher stopped $2 kept the steal marker"
  assert_contains "$(cat "$1/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped $2 did not publish its downtime"
}

# Holds the watcher in the first mktemp of <pattern> that runs while the
# watcher's pid is recorded in state/.watch.lock and the steal marker is
# present (1) or absent (0).
hold_watcher_at_mktemp() {  # <home> <mktemp-pattern> <steal-present:0|1>
  local home=$1 fakebin="$1/fakebin" real_mktemp
  real_mktemp=$(command -v mktemp) || fail "could not locate mktemp"
  mkdir -p "$fakebin"
  cat > "$fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  $2)
    lock="\$FM_HOME/state/.watch.lock"
    if [ ! -e "\$FM_HOME/reached" ] && [ -s "\$lock/pid" ] && [ "\$(cat "\$lock/pid")" != 999999999 ]; then
      steal=0
      [ ! -L "\$lock.steal" ] || steal=1
      if [ "\$steal" = $3 ]; then
        : > "\$FM_HOME/reached"
        exec sleep 300
      fi
    fi
    ;;
esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$fakebin/mktemp"
}

# Holds the watcher inside fm_lock_try_acquire, after fm_lock_claim recorded its
# pid in state/.watch.lock: the next external step there is the monitor
# receipt's mktemp.
stop_inside_acquisition() {  # <home> <steal-present:0|1>
  hold_watcher_at_mktemp "$1" '*/.lock-monitor.hold.*' "$2"
  PATH="$1/fakebin:$PATH" stop_checkpoint_at "$1" test -e "$1/reached"
}

test_stop_after_the_lock_claim_releases_the_lock() {
  local home
  home=$(make_home claim-stop)
  stop_inside_acquisition "$home" 0
  assert_stopped_cleanly "$home/state" "right after claiming its lock"
  pass "a watcher stopped inside lock acquisition releases its lock and publishes its downtime"
}

test_stop_during_stale_lock_recovery_releases_both_locks() {
  local home
  home=$(make_home steal-stop)
  mkdir "$home/state/.watch.lock"
  printf '999999999\n' > "$home/state/.watch.lock/pid"
  stop_inside_acquisition "$home" 1
  assert_stopped_cleanly "$home/state" "during stale-lock recovery"
  pass "a watcher stopped during stale-lock recovery releases its lock and steal marker"
}

# Reclaiming a stale singleton makes this watcher owe the recovery wake from the
# moment its claim lands, before startup has recorded that debt anywhere else.
# A stop there, over an episode already announced, must return the episode to
# pending so the next checkpoint still delivers its one recovery wake.
test_stop_after_reclaiming_a_stale_lock_leaves_the_recovery_owed() {
  local home state status
  home=$(make_home steal-owed)
  state="$home/state"
  mkdir "$state/.watch.lock"
  printf '999999999\n' > "$state/.watch.lock/pid"
  printf 'announced:downtime:owed.1.aaa\n' > "$state/.watcher-down"
  stop_inside_acquisition "$home" 1
  assert_path_gone "$state/.watch.lock" "a watcher stopped while reclaiming a stale lock kept its lock"
  assert_path_gone "$state/.watch.lock.steal" "a watcher stopped while reclaiming a stale lock kept the steal marker"
  [ "$(cat "$state/.watcher-down")" = pending:downtime:owed.1.aaa ] \
    || fail "a watcher stopped while reclaiming a stale lock left its recovery announced: $(cat "$state/.watcher-down")"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 30 >"$home/next-out.txt" 2>"$home/next-err.txt" || status=$?
  expect_code 0 "$status" "the next checkpoint after a stale reclaim stopped: $(cat "$home/next-out.txt" "$home/next-err.txt")"
  [ "$(grep -c '^check: rearm-resurface$' "$home/next-out.txt" || true)" -eq 1 ] \
    || fail "the recovery owed after a stale reclaim did not surface exactly once: $(cat "$home/next-out.txt")"
  pass "a watcher stopped while reclaiming a stale lock leaves that recovery owed to the next checkpoint"
}

# The lock alarm queues its wake with observation-only locking, under which a
# lock is taken only when free. A stop while that append holds the
# downtime-marker lock must not leave either cleanup in that mode: cleanup
# reclaims the marker lock the append abandoned and releases the watcher lock.
# A long-held fleet-ledger lock raises the alarm in startup when it predates
# the watcher, and in a poll when it appears once the watcher runs; the watcher
# is held in the append's marker write.
test_stop_inside_a_lock_alarm_releases_the_lock() {
  local window home state
  for window in startup poll; do
    home=$(make_home "alarm-stop-$window")
    state="$home/state"
    hold_watcher_at_mktemp "$home" '*/.watcher-down.tmp.*' 0
    [ "$window" = poll ] || age_a_fleet_ledger_lock "$state"
    PATH="$home/fakebin:$PATH" start_checkpoint "$home"
    if [ "$window" = poll ]; then
      fm_test_wait_until --while-alive "$CHECKPOINT_PID" -- watcher_polls "$state" \
        || fail "the watcher never reached its poll loop: $(cat "$home/out.txt" "$home/err.txt")"
      age_a_fleet_ledger_lock "$state"
    fi
    stop_started_checkpoint_at "$home" held_in_lock_alarm "$state"
    assert_stopped_cleanly "$state" "inside its $window lock alarm"
  done
  pass "a watcher stopped inside its startup or poll lock alarm releases its lock and publishes its downtime"
}

# The watcher has left startup and beats from its poll loop.
watcher_polls() {  # <state>
  [ -e "$1/.last-watcher-beat" ] && [ -s "$1/.watch.lock/pid" ]
}

age_a_fleet_ledger_lock() {  # <state>
  mkdir "$1/.fleet-ledger.lock" || return 1
  printf '%s\n' "$$" > "$1/.fleet-ledger.lock/pid" || return 1
  touch -t 202601010000 "$1/.fleet-ledger.lock/pid"
}

# The watcher holds both the wake-queue lock the alarm's append takes and the
# downtime-marker lock that append publishes under.
held_in_lock_alarm() {  # <state>
  local watcher
  [ -e "${1%/state}/reached" ] || return 1
  watcher=$(cat "$1/.watch.lock/pid" 2>/dev/null) || return 1
  [ "$(cat "$1/.wake-queue.lock/pid" 2>/dev/null)" = "$watcher" ] \
    && [ "$(cat "$1/.watcher-down.lock/pid" 2>/dev/null)" = "$watcher" ]
}

# A bash startup file holds the watcher right after it swaps in watcher_cleanup,
# before its next top-level step.
test_stop_at_the_cleanup_handover_releases_the_lock() {
  local home
  home=$(make_home handover-stop)
  cat > "$home/hold.sh" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:watcher_stop_signals) : > "$FM_HOME/reached"; sleep 300 ;; esac' DEBUG
SH
  BASH_ENV="$home/hold.sh" stop_checkpoint_at "$home" test -e "$home/reached"
  assert_stopped_cleanly "$home/state" "at the cleanup handover"
  pass "a watcher stopped at the cleanup handover releases its lock and publishes its downtime"
}

# The arm check marks a pending downtime episode announced before the watcher
# emits its recovery wake. A stop in between releases the lock, so no stale
# singleton is left to make the next arm recover; the episode itself must be
# left owed. A bash startup file holds the watcher at a step after that arm
# check: the next startup step, under the startup cleanup, and the cleanup
# handover, under watcher_cleanup.
test_stop_before_the_recovery_wake_leaves_it_owed() {
  local step home status
  for step in fm_wake_spill_replay watcher_stop_signals; do
    home=$(make_home "owed-recovery-$step")
    printf 'pending:downtime:owed.1.aaa\n' > "$home/state/.watcher-down"
    cat > "$home/hold.sh" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:"$FM_TEST_HOLD_STEP") : > "$FM_HOME/reached"; sleep 300 ;; esac' DEBUG
SH
    BASH_ENV="$home/hold.sh" FM_TEST_HOLD_STEP=$step stop_checkpoint_at "$home" held_after_announcing "$home"
    assert_path_gone "$home/state/.watch.lock" "a watcher stopped at $step before its recovery wake kept its lock"
    [ "$(cat "$home/state/.watcher-down")" = pending:downtime:owed.1.aaa ] \
      || fail "a watcher stopped at $step before its recovery wake left it announced: $(cat "$home/state/.watcher-down")"
    status=0
    FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
      "$CHECKPOINT" --seconds 30 >"$home/next-out.txt" 2>"$home/next-err.txt" || status=$?
    expect_code 0 "$status" "the next checkpoint after a recovery owed at $step: $(cat "$home/next-out.txt" "$home/next-err.txt")"
    [ "$(grep -c '^check: rearm-resurface$' "$home/next-out.txt" || true)" -eq 1 ] \
      || fail "the recovery owed at $step did not surface exactly once: $(cat "$home/next-out.txt")"
  done
  pass "a watcher stopped before its recovery wake leaves that recovery owed to the next checkpoint"
}

held_after_announcing() {  # <home>
  [ -e "$1/reached" ] && [ "$(cat "$1/state/.watcher-down" 2>/dev/null)" = announced:downtime:owed.1.aaa ]
}

# Bash can lose a watcher's INT trap (watcher_stop_signals in bin/fm-watch.sh).
# The checkpoint therefore follows its deadline INT with a native TERM to the
# watcher, so the watcher's EXIT cleanup runs instead of waiting for KILL, and
# KILL leaves that cleanup its grace. The fixture's INT trap stands in for a
# lost one: it consumes the INT and keeps going. Its EXIT cleanup, which only
# that TERM can start, holds until the test releases it and then releases its
# lock through the real recovery transition. No clock races the fixture: once
# it is ready the test expires the bound's deadline itself with the SIGALRM the
# deadline would deliver, and the grace before KILL is far longer than the
# release takes. A second watcher never finishes, so only KILL ends it. The real
# bound stamps each signal as it sends it, and its KILL must come no sooner than
# the configured grace after its follow-up TERM. Neither stamp waits on the
# watcher or this test being scheduled, and load can only lengthen the interval.
test_checkpoint_follows_an_unanswered_interrupt_with_terminate() {
  local home checkpoint_pid watcher bound status grace=6
  home=$(make_home lost-interrupt)
  mkdir -p "$home/root/bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
. "$FM_TEST_WAKE_LIB"
fm_lock_try_acquire "$STATE/.watch.lock" || exit 1
cleanup() {
  trap '' HUP INT TERM
  : > "$FM_HOME/cleanup-started"
  i=0
  while [ ! -e "$FM_HOME/cleanup-release" ] && [ "$i" -lt "$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 10))" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  fm_recovery_transition "$STATE/.watcher-down" release-lock "$STATE/.watch.lock" downtime 2
}
trap ':' INT
trap cleanup EXIT
fm_test_record_process "$FM_HOME/watcher.pid" || exit 1
while :; do sleep 0.1; done
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  FM_HOME="$home" FM_TEST_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh" FM_WATCHER_CLEANUP_LOCK_BOUND=60 \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 3600 >"$home/out.txt" 2>"$home/err.txt" &
  checkpoint_pid=$!
  fm_test_wait_until --while-alive "$checkpoint_pid" -- test -s "$home/watcher.pid" \
    || fail "the fixture watcher did not start: $(cat "$home/out.txt" "$home/err.txt")"
  fm_test_process_alive "$home/watcher.pid" fm-watch.sh || fail "the fixture watcher is not running"
  watcher=$FM_TEST_PROCESS_PID
  bound=$(fm_test_process_read ppid "$watcher") || fail "could not read the fixture watcher's bound"
  bound=${bound//[[:space:]]/}
  assert_contains "$(fm_test_process_read args "$bound")" perl "the fixture watcher's parent is not the Perl bound"
  kill -ALRM "$bound" || fail "could not expire the bound's deadline"
  fm_test_wait_until --while-alive "$watcher" -- test -e "$home/cleanup-started" \
    || fail "the watcher was killed without its EXIT cleanup after its INT went unanswered"
  : > "$home/cleanup-release"
  await_gone "$checkpoint_pid" || fail "the checkpoint did not exit after its watcher's cleanup"
  status=0
  wait "$checkpoint_pid" || status=$?
  expect_code 124 "$status" "checkpoint exit after an unanswered interrupt: $(cat "$home/out.txt" "$home/err.txt")"
  process_gone "$watcher" || fail "the fixture watcher outlived its checkpoint"
  assert_path_gone "$home/state/.watch.lock" "KILL cut short the cleanup the follow-up TERM started"
  assert_contains "$(cat "$home/state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "KILL cut short the cleanup the follow-up TERM started before it published downtime"

  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap '' INT TERM
fm_test_record_process "$FM_HOME/held.pid" || exit 1
while :; do sleep 0.1; done
SH
  cat > "$home/FmSignalTimes.pm" <<'PM'
package FmSignalTimes;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
BEGIN {
  *CORE::GLOBAL::kill = sub {
    my ($signal, @targets) = @_;
    my $before = clock_gettime(CLOCK_MONOTONIC);
    my $sent = CORE::kill($signal, @targets);
    my $at = $signal eq "KILL" ? $before : clock_gettime(CLOCK_MONOTONIC);
    open my $log, ">>", "$ENV{FM_HOME}/signal-times" or die "signal-times: $!\n";
    printf $log "%s %.6f\n", $signal, $at;
    close $log;
    return $sent;
  };
}
1;
PM
  FM_HOME="$home" FM_WATCHER_CLEANUP_LOCK_BOUND=$grace PERL5LIB="$home" PERL5OPT=-MFmSignalTimes \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 3600 >"$home/out.txt" 2>"$home/err.txt" &
  checkpoint_pid=$!
  fm_test_wait_until --while-alive "$checkpoint_pid" -- test -s "$home/held.pid" \
    || fail "the held fixture watcher did not start: $(cat "$home/out.txt" "$home/err.txt")"
  fm_test_process_alive "$home/held.pid" fm-watch.sh || fail "the held fixture watcher is not running"
  watcher=$FM_TEST_PROCESS_PID
  bound=$(fm_test_process_read ppid "$watcher") || fail "could not read the held watcher's bound"
  bound=${bound//[[:space:]]/}
  assert_contains "$(fm_test_process_read args "$bound")" perl "the held watcher's parent is not the Perl bound"
  kill -ALRM "$bound" || fail "could not expire the held watcher's deadline"
  await_gone "$checkpoint_pid" || fail "KILL never ended a watcher whose cleanup never finished"
  status=0
  wait "$checkpoint_pid" || status=$?
  expect_code 124 "$status" "checkpoint exit after KILL ended a held cleanup: $(cat "$home/out.txt" "$home/err.txt")"
  process_gone "$watcher" || fail "the held fixture watcher outlived its checkpoint"
  awk -v grace="$grace" '$1 == "TERM" { term = $2 } $1 == "KILL" { kill_at = $2 }
    END { exit !(term && kill_at && kill_at - term >= grace) }' "$home/signal-times" \
    || fail "KILL did not wait the ${grace}s cleanup grace after the follow-up TERM: $(cat "$home/signal-times")"
  pass "a checkpoint follows an unanswered interrupt with TERM and leaves the cleanup it starts its whole grace"
}

# An INT that reaches the checkpoint's bound is forwarded to the real host, and
# the bound follows it with a native TERM. A later stop signal must not cut the
# host's cleanup short, or its wake grant, branch leases, and host record are
# stranded. The fixture arm holds that cleanup, which retires it first, until
# the test has sent the host the later TERM itself and releases the arm.
# shellcheck disable=SC2016 # the fake harness's and arm's scripts expand in their own shells
test_real_host_cleanup_outlasts_a_later_stop_signal() {
  local home root fakebin f host bound status
  home=$(make_home host-later-stop)
  root="$home/root"
  fakebin="$home/fakebin"
  mkdir -p "$root/bin" "$fakebin"
  for f in "$ROOT"/bin/*; do
    case "${f##*/}" in fm-watch-arm.sh) ;; *) ln -s "$f" "$root/bin/${f##*/}" ;; esac
  done
  cat > "$root/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
trap '' INT
trap ': > "$FM_HOME/arm-stopping"
  i=0
  while [ ! -e "$FM_HOME/arm-release" ] && [ "$i" -lt "$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 10))" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  exit 0' TERM
fm_test_record_process "$FM_HOME/host.pid" "$PPID" || exit 1
printf 'watcher: started (fixture arm)\n'
while :; do sleep 0.1; done
SH
  chmod +x "$root/bin/fm-watch-arm.sh"
  ln -s /bin/bash "$fakebin/codex"
  : > "$home/config/supervision-host"
  # A foreground harness leaves INT deliverable; a background job would ignore it.
  FM_HOME="$home" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$fakebin/codex" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    status=0
    "$0" --seconds 3600 || status=$?
    printf "%s\n" "$status" > "$FM_HOME/checkpoint.rc"
  ' "$root/bin/fm-watch-checkpoint.sh" >"$home/out.txt" 2>"$home/err.txt" &
  fm_test_record_process "$home/harness.pid" "$!" || fail "the fake harness exited before it could be recorded"
  fm_test_wait_until --while-alive "$!" -- test -s "$home/host.pid" \
    || fail "the host never started its arm: $(cat "$home/out.txt" "$home/err.txt")"
  fm_test_process_alive "$home/host.pid" fm-supervision-host.sh || fail "the arm's parent is not the host"
  host=$FM_TEST_PROCESS_PID
  bound=$(fm_test_process_read ppid "$host") || fail "could not read the host's bound"
  bound=${bound//[[:space:]]/}
  kill -INT "$bound" || fail "could not interrupt the checkpoint's bound"
  fm_test_wait_until --while-alive "$host" -- test -e "$home/arm-stopping" \
    || fail "the interrupted host never began retiring its arm"
  fm_test_signal_owned TERM "$home/host.pid" fm-supervision-host.sh || true
  : > "$home/arm-release"
  fm_test_wait_until --while-alive "$(cut -f1 "$home/harness.pid")" -- test -s "$home/checkpoint.rc" \
    || fail "the checkpoint did not finish: $(cat "$home/out.txt" "$home/err.txt")"
  status=$(cat "$home/checkpoint.rc")
  expect_code 130 "$status" "the interrupted host's checkpoint exit: $(cat "$home/err.txt")"
  assert_absent "$home/state/.supervision-host" "a later stop signal cut the host's cleanup short and left its record"
  pass "a later stop signal cannot cut the real supervision host's cleanup short"
}

test_stop_during_watcher_startup_releases_the_lock
test_stop_after_the_lock_claim_releases_the_lock
test_stop_during_stale_lock_recovery_releases_both_locks
test_stop_after_reclaiming_a_stale_lock_leaves_the_recovery_owed
test_stop_inside_a_lock_alarm_releases_the_lock
test_stop_at_the_cleanup_handover_releases_the_lock
test_stop_before_the_recovery_wake_leaves_it_owed
test_checkpoint_follows_an_unanswered_interrupt_with_terminate
test_real_host_cleanup_outlasts_a_later_stop_signal
