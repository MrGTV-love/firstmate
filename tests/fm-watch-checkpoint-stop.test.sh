#!/usr/bin/env bash
# How a bounded checkpoint's stop reaches its watcher: wherever the stop lands,
# the watcher closes like an ordinary watcher and releases state/.watch.lock.
# The follow-up TERM and the timeout fallback's single TERM are covered here;
# tests/fm-watch-checkpoint-bound.test.sh covers the bound's own timing.
set -u

# shellcheck source=tests/fm-watch-checkpoint-stop-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-checkpoint-stop-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint-stop)

# Starts the real checkpoint in <home>/run (start_test_checkpoint in
# tests/wake-helpers.sh), whose deadline no case waits for.
start_checkpoint() {  # <home>
  start_test_checkpoint "$CHECKPOINT" "$1" "$1/run" FM_CHECK_INTERVAL=999999
}

# Waits until <reached> succeeds, then cancels the started checkpoint, as a
# harness does, and waits for its watcher to exit. The checkpoint's bound, in a
# group of its own, sees the checkpoint go and stops the watcher.
stop_started_checkpoint_at() {  # <home> <reached-command...>
  local home=$1 watcher_pid
  shift
  if ! fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- "$@"; then
    fm_test_signal_job TERM "$TEST_CHECKPOINT" || true
    fail "the watcher never reached the stop point: $(cat "$home/run/out" "$home/run/err")"
  fi
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  fm_test_signal_job TERM "$TEST_CHECKPOINT" || fail "the checkpoint ended before the stop"
  wait "$TEST_CHECKPOINT" 2>/dev/null || true
  fm_test_wait_until --while-alive "$watcher_pid" -- process_gone "$watcher_pid" \
    || fail "the stopped watcher did not exit"
}

stop_checkpoint_at() {  # <home> <reached-command...>
  start_checkpoint "$1"
  stop_started_checkpoint_at "$@"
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
  local home state
  home=$(make_home startup-stop)
  state="$home/state"
  printf 'check\nspilled\ncheck: spilled before startup\n' > "$state/.wake-spill.1"
  hold_lock "$state" "$state/.wake-queue.lock"
  start_checkpoint "$home"
  stop_started_checkpoint_at "$home" watcher_waits_for_queue_lock_in_startup "$state"
  [ ! -e "$state/.last-watcher-beat" ] || fail "the watcher left startup before the stop"
  release_lock_holder
  assert_stopped_cleanly "$state" "during startup"
  pass "a watcher stopped during startup releases its lock and publishes its downtime"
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
        while kill -0 "\$FM_TEST_HOLD_SHELL" 2>/dev/null; do sleep 0.2; done
        exit 1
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

# Runs the next checkpoint against <home> to the wake it passes through and
# requires that to be the owed recovery wake, exactly once.
assert_next_checkpoint_recovers_once() {  # <home> <case>
  start_checkpoint "$1"
  await_test_checkpoint "$1" \
    || fail "the next checkpoint after $2 polled without passing a wake through: $(cat "$1/run/out")"
  expect_code 0 "$TEST_CHECKPOINT_STATUS" "the next checkpoint after $2: $(cat "$1/run/out" "$1/run/err")"
  [ "$(grep -c '^check: rearm-resurface$' "$1/run/out" || true)" -eq 1 ] \
    || fail "the recovery owed after $2 did not surface exactly once: $(cat "$1/run/out")"
}

# Reclaiming a stale singleton makes this watcher owe the recovery wake from the
# moment its claim lands, before startup has recorded that debt anywhere else.
# A stop there, over an episode already announced, must return the episode to
# pending so the next checkpoint still delivers its one recovery wake.
test_stop_after_reclaiming_a_stale_lock_leaves_the_recovery_owed() {
  local home state
  home=$(make_home steal-owed)
  state="$home/state"
  mkdir "$state/.watch.lock"
  printf '999999999\n' > "$state/.watch.lock/pid"
  printf 'announced:downtime:owed.1.aaa\n' > "$state/.watcher-down"
  stop_inside_acquisition "$home" 1
  assert_no_path "$state/.watch.lock" "a watcher stopped while reclaiming a stale lock kept its lock"
  assert_no_path "$state/.watch.lock.steal" "a watcher stopped while reclaiming a stale lock kept the steal marker"
  [ "$(cat "$state/.watcher-down")" = pending:downtime:owed.1.aaa ] \
    || fail "a watcher stopped while reclaiming a stale lock left its recovery announced: $(cat "$state/.watcher-down")"
  assert_next_checkpoint_recovers_once "$home" "a stale reclaim stopped"
  pass "a watcher stopped while reclaiming a stale lock leaves that recovery owed to the next checkpoint"
}

# The watcher has left startup and beats from its poll loop.
watcher_polls() {  # <state>
  [ -e "$1/.last-watcher-beat" ] && [ -s "$1/.watch.lock/pid" ]
}

# A fleet-ledger lock held long enough to raise the lock alarm, by this live
# test shell.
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
      fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- watcher_polls "$state" \
        || fail "the watcher never reached its poll loop: $(cat "$home/run/out" "$home/run/err")"
      age_a_fleet_ledger_lock "$state"
    fi
    stop_started_checkpoint_at "$home" held_in_lock_alarm "$state"
    assert_stopped_cleanly "$state" "inside its $window lock alarm"
  done
  pass "a watcher stopped inside its startup or poll lock alarm releases its lock and publishes its downtime"
}

# A bash startup file holds the watcher right after it swaps in watcher_cleanup,
# before its next top-level step.
test_stop_at_the_cleanup_handover_releases_the_lock() {
  local home
  home=$(make_home handover-stop)
  cat > "$home/hold.sh" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:watcher_stop_signals) : > "$FM_HOME/reached"
  while kill -0 "$FM_TEST_HOLD_SHELL" 2>/dev/null; do sleep 0.2; done ;; esac' DEBUG
SH
  BASH_ENV="$home/hold.sh" stop_checkpoint_at "$home" test -e "$home/reached"
  assert_stopped_cleanly "$home/state" "at the cleanup handover"
  pass "a watcher stopped at the cleanup handover releases its lock and publishes its downtime"
}

held_after_announcing() {  # <home>
  [ -e "$1/reached" ] && [ "$(cat "$1/state/.watcher-down" 2>/dev/null)" = announced:downtime:owed.1.aaa ]
}

# The arm check marks a pending downtime episode announced before the watcher
# emits its recovery wake. A stop in between releases the lock, so no stale
# singleton is left to make the next arm recover; the episode itself must be
# left owed. A bash startup file holds the watcher at a step after that arm
# check: the next startup step, under the startup cleanup, and the cleanup
# handover, under watcher_cleanup.
test_stop_before_the_recovery_wake_leaves_it_owed() {
  local step home
  for step in fm_wake_spill_replay watcher_stop_signals; do
    home=$(make_home "owed-recovery-$step")
    printf 'pending:downtime:owed.1.aaa\n' > "$home/state/.watcher-down"
    cat > "$home/hold.sh" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:"$FM_TEST_HOLD_STEP") : > "$FM_HOME/reached"
  while kill -0 "$FM_TEST_HOLD_SHELL" 2>/dev/null; do sleep 0.2; done ;; esac' DEBUG
SH
    BASH_ENV="$home/hold.sh" FM_TEST_HOLD_STEP=$step stop_checkpoint_at "$home" held_after_announcing "$home"
    assert_no_path "$home/state/.watch.lock" "a watcher stopped at $step before its recovery wake kept its lock"
    [ "$(cat "$home/state/.watcher-down")" = pending:downtime:owed.1.aaa ] \
      || fail "a watcher stopped at $step before its recovery wake left it announced: $(cat "$home/state/.watcher-down")"
    assert_next_checkpoint_recovers_once "$home" "a stop at $step"
  done
  pass "a watcher stopped before its recovery wake leaves that recovery owed to the next checkpoint"
}

# Bash can lose a watcher's INT trap (watcher_stop_signals in bin/fm-watch.sh).
# The checkpoint therefore follows its stop INT with a native TERM to the
# watcher, so the watcher's EXIT cleanup runs instead of waiting for KILL. The
# fixture's INT trap stands in for a lost one: it records the INT and keeps
# going. Its EXIT cleanup releases its lock through the real recovery
# transition. <ready> runs once both traps are installed.
lost_interrupt_fixture() {  # <home> <ready>
  make_fixture_root "$1"
  cat > "$1/root/bin/fm-watch.sh" <<SH
#!/usr/bin/env bash
. "\$FM_TEST_WAKE_LIB"
cleanup() {
  fm_recovery_transition "\$STATE/.watcher-down" release-lock "\$STATE/.watch.lock" downtime 2
}
trap cleanup EXIT
fm_lock_try_acquire "\$STATE/.watch.lock" || exit 1
trap ': > "\$FM_HOME/int-seen"' INT
$2
while :; do sleep 0.1; done
SH
  chmod +x "$1/root/bin/fm-watch.sh"
}

assert_lost_interrupt_cleaned_up() {  # <home> <path>
  assert_no_path "$1/state/.watch.lock" \
    "the watcher was killed without its EXIT cleanup after its INT went unanswered ($2)"
  assert_contains "$(cat "$1/state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "the watcher's EXIT cleanup did not publish its downtime ($2)"
}

# The fixture records its pid once its traps are installed, and only then is the
# checkpoint stopped, so no deadline races the fixture's start.
test_checkpoint_follows_an_unanswered_interrupt_with_terminate() {
  local home watcher_pid
  home=$(make_home lost-interrupt)
  # shellcheck disable=SC2016 # the fixture expands its own variables
  lost_interrupt_fixture "$home" 'printf "%s\n" "$$" > "$FM_HOME/watcher.pid.tmp" && mv "$FM_HOME/watcher.pid.tmp" "$FM_HOME/watcher.pid"'
  FM_TEST_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh" \
    start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run"
  if ! fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -s "$home/watcher.pid"; then
    fm_test_signal_job TERM "$TEST_CHECKPOINT" || true
    fail "the fixture watcher did not start: $(cat "$home/run/out" "$home/run/err")"
  fi
  watcher_pid=$(cat "$home/watcher.pid")
  fm_test_signal_job TERM "$TEST_CHECKPOINT" || fail "the checkpoint ended before the stop"
  wait "$TEST_CHECKPOINT" 2>/dev/null || true
  fm_test_wait_until --while-alive "$watcher_pid" -- process_gone "$watcher_pid" \
    || fail "the fixture watcher outlived its checkpoint"
  [ -e "$home/int-seen" ] || fail "the stop INT never reached the fixture watcher"
  assert_lost_interrupt_cleaned_up "$home" "Perl bound"
  pass "a checkpoint follows an unanswered interrupt with TERM so the watcher's EXIT cleanup runs"
}

# Perl not loading its POSIX module selects the timeout/gtimeout fallback.
break_perl_posix() {  # <home>
  mkdir -p "$1/perl-lib"
  printf 'die "POSIX module unavailable\\n";\n' > "$1/perl-lib/POSIX.pm"
}

# The timeout/gtimeout fallback stops with TERM, so a watcher that lost its INT
# trap still runs its EXIT cleanup. Neither tool tracks the checkpoint, so the
# real tool's deadline is expired by an event: a wrapper first on the PATH runs
# the installed tool as its child and, once the fixture's traps are installed,
# sends it the SIGALRM its timer would deliver. The wrapper signals only that
# child, while it is unreaped, so the signal cannot reach a reused pid.
test_timeout_fallback_stops_a_watcher_that_lost_its_interrupt_trap() {
  local home tool
  home=$(make_home lost-interrupt-fallback)
  # shellcheck disable=SC2016 # the fixture expands its own variables
  lost_interrupt_fixture "$home" ': > "$FM_HOME/ready"'
  break_perl_posix "$home"
  tool=$(type -P timeout || type -P gtimeout) || fail "no non-Perl timeout installed"
  mkdir -p "$home/wrap-bin"
  cat > "$home/wrap-bin/timeout" <<'SH'
#!/usr/bin/env bash
exec env -u PERL5LIB perl -e '
  my $tool = shift;
  my $child = fork // die "fork: $!\n";
  if (!$child) { exec { $tool } $tool, @ARGV; die "exec: $!\n" }
  my $expired = 0;
  while (waitpid($child, 1) == 0) {
    if (!$expired && -e "$ENV{FM_HOME}/ready") {
      $expired = 1;
      kill "ALRM", $child;
    }
    select undef, undef, undef, 0.05;
  }
  exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
' "$FM_TEST_REAL_TIMEOUT" "$@"
SH
  chmod +x "$home/wrap-bin/timeout"
  PATH="$home/wrap-bin:$PATH" FM_TEST_REAL_TIMEOUT="$tool" PERL5LIB="$home/perl-lib" FM_TEST_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh" \
    start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run"
  await_test_checkpoint "$home" || fail "the fallback checkpoint did not exit: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "fallback checkpoint exit after an unanswered interrupt: $(cat "$home/run/err")"
  assert_lost_interrupt_cleaned_up "$home" "timeout fallback"
  pass "the timeout fallback stops a watcher that lost its INT trap with its EXIT cleanup"
}

# A timeout tool sends its stop signal to its command and again to its process
# group, and the two can reach the command apart; a watcher whose native TERM
# handling has begun dies of the second before its cleanup can ignore it
# (run_bounded in bin/fm-watch-checkpoint.sh), so only one may reach it. This
# stand-in tool sends the group's copy first and the copy to its command once
# the watcher's cleanup has begun, and the fixture's cleanup finishes only after
# that second copy was sent, so a watcher reached by both never finishes it. Its
# deadline expires on an event, once the fixture's traps are installed, and it
# signals its command only while that command is its unreaped child. As a real
# tool does, it starts its kill-after grace once it has sent its stop signal,
# never before, so a fixture whose cleanup never starts is KILLed after it.
test_fallback_tool_stop_signal_reaches_the_watcher_once() {
  local home bin tool
  home=$(make_home fallback-once)
  bin="$home/fallback-bin"
  make_fixture_root "$home"
  break_perl_posix "$home"
  mkdir -p "$bin"
  for tool in bash dirname mktemp rm grep cat sleep perl; do
    ln -s "$(type -P "$tool")" "$bin/$tool" || fail "could not link $tool for the fallback fixture"
  done
  cat > "$bin/timeout" <<'SH'
#!/usr/bin/env bash
unset PERL5LIB
exec perl -MPOSIX=:sys_wait_h -e '
  my ($sig) = shift =~ /^--signal=(\w+)$/; my ($grace) = shift =~ /^--kill-after=(\d+)s$/; shift;
  my $home = $ENV{FM_HOME};
  setpgrp(0, 0);
  my $child = fork // die "fork: $!\n";
  if (!$child) { exec { $ARGV[0] } @ARGV; die "exec: $!\n" }
  my $timed_out = 0;
  while (waitpid($child, WNOHANG) == 0) {
    if (!$timed_out && -e "$home/ready") {
      $timed_out = 1;
      local $SIG{$sig} = "IGNORE";
      kill $sig, 0;
      $SIG{ALRM} = sub { kill "KILL", 0 };
      alarm $grace;
      select undef, undef, undef, 0.05 until -e "$home/cleanup-started" || waitpid($child, WNOHANG) != 0;
      kill $sig, $child if waitpid($child, WNOHANG) == 0;
      open my $s, ">", "$home/direct-sent" or die; close $s;
    }
    select undef, undef, undef, 0.05;
  }
  exit($timed_out ? 124 : $? >> 8);
' -- "$@"
SH
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap ':' INT
trap ': > "$FM_HOME/cleanup-started"
  while [ ! -e "$FM_HOME/direct-sent" ]; do sleep 0.1; done
  : > "$FM_HOME/cleanup-ran"' EXIT
: > "$FM_HOME/ready"
while :; do sleep 0.1; done
SH
  chmod +x "$bin/timeout" "$home/root/bin/fm-watch.sh"
  start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run" PATH="$bin" PERL5LIB="$home/perl-lib"
  await_test_checkpoint "$home" || fail "the fallback checkpoint did not exit: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "fallback checkpoint exit: $(cat "$home/run/out" "$home/run/err")"
  [ -e "$home/direct-sent" ] || fail "the stand-in tool never sent its second copy of the stop signal"
  [ -e "$home/cleanup-ran" ] || fail "a second copy of the fallback tool's stop signal cut the watcher's EXIT cleanup short"
  pass "the fallback tool's stop signal reaches the watcher once, so its EXIT cleanup finishes"
}

test_stop_during_watcher_startup_releases_the_lock
test_stop_after_the_lock_claim_releases_the_lock
test_stop_during_stale_lock_recovery_releases_both_locks
test_stop_after_reclaiming_a_stale_lock_leaves_the_recovery_owed
test_stop_inside_a_lock_alarm_releases_the_lock
test_stop_at_the_cleanup_handover_releases_the_lock
test_stop_before_the_recovery_wake_leaves_it_owed
test_checkpoint_follows_an_unanswered_interrupt_with_terminate
test_timeout_fallback_stops_a_watcher_that_lost_its_interrupt_trap
test_fallback_tool_stop_signal_reaches_the_watcher_once
