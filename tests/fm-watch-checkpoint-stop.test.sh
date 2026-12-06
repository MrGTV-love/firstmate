#!/usr/bin/env bash
# How a bounded checkpoint's stop reaches its watcher: wherever the stop lands,
# the watcher closes like an ordinary watcher and releases state/.watch.lock.
# The bound's own signals, the follow-up TERM and KILL, are covered here too.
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

# A lock or steal marker can be a symlink, and a dangling one still counts.
assert_no_path() {  # <path> <message>
  [ ! -e "$1" ] && [ ! -L "$1" ] || fail "$2"
}

assert_stopped_cleanly() {  # <state> <window>
  assert_no_path "$1/.watch.lock" "a watcher stopped $2 kept its lock"
  assert_no_path "$1/.watch.lock.steal" "a watcher stopped $2 kept the steal marker"
  assert_contains "$(cat "$1/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped $2 did not publish its downtime"
}

# Holds <lock> from a background job, LOCK_HOLDER, until the test stops it or
# this test shell is gone, so a test killed outright leaves no holder behind.
# The holder waits for a lock another process holds for now, and the hold
# begins only once the lock records the holder itself.
hold_lock() {  # <state> <lock>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 1
    while kill -0 "$3" 2>/dev/null; do sleep 0.2; done
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$2" "$$" &
  LOCK_HOLDER=$!
  fm_test_wait_until --while-alive "$LOCK_HOLDER" -- lock_records "$2" "$LOCK_HOLDER" \
    || fail "the holder of $2 did not take it"
}

lock_records() {  # <lock> <pid>
  [ "$(cat "$1/pid" 2>/dev/null)" = "$2" ]
}

release_lock_holder() {
  fm_test_signal_job TERM "$LOCK_HOLDER" || fail "the lock holder did not outlive the stop"
  wait "$LOCK_HOLDER" 2>/dev/null || true
}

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

# A hold keeps the watcher where it stands until the stop's INT, sent to the
# watcher's process group, ends it, or until this test shell is gone; it never
# ends on a timer, so a stop that comes late still lands inside the held window.
# A hold runs in the watcher's group, either as a command the watcher waits for
# or inside a trap of the watcher's own shell.
export FM_TEST_HOLD_SHELL=$$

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

# A copy of the checkpoint whose watcher is the fixture <home>/root/bin/fm-watch.sh.
make_fixture_root() {  # <home>
  mkdir -p "$1/root/bin"
  cp "$CHECKPOINT" "$1/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$1/root/bin/fm-supervision-engine-lib.sh"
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

# FmBoundTrace.pm, a Perl module the bound loads through PERL5OPT (a setting
# start_test_checkpoint passes to the checkpoint alone), observes and steers it.
# It logs to FM_BOUND_TRACE each signal the bound sends, KILL before it is sent
# and any other after, with the bound's clock time. With FM_BOUND_POLLS set it
# counts there the bound's polls, each waitpid that reaps nothing, the bound's
# own unit of work, so a case waits for a step with fm_test_wait_until --cycles.
# With FM_BOUND_CLOCK set, the bound's monotonic clock and any alarm timer it
# sets run on a fake time that only the case advances, through
# set_bound_clock: a step is due exactly when the case says, and no load can
# make one late or early. A line "<seconds> [signal...]" in that file sets the
# time and sends the bound each named signal at once, so they arrive together
# just then; that is also how a case signals the bound, by its own process id,
# which cannot be stale. Once this test shell is gone the fake time runs out,
# so the bound stops and KILLs its watcher instead of waiting for a case that
# will never advance it. The module needs no Time::HiRes: where that cannot
# load it fakes only the alarm timer and logs real times in whole seconds. With
# FM_BOUND_LAG set to "<signal> <seconds>", the fake time moves on that many seconds just before the bound first sends that signal,
# as though the bound were descheduled right then. With
# FM_BOUND_HOLD_SELECT_AFTER_ALARM=<n>, the bound's wait right after the nth
# fake alarm is delivered lasts until something it waits on is ready, or this
# test shell is gone, rather than its timeout. With
# FM_BOUND_TRACE_STOP_AFTER_REAP set to signal names it logs the waitpid that
# reaps the watcher and sends the bound those signals right after it, as a stop
# or an alarm that lands just then would.
write_bound_trace() {  # <dir>
  cat > "$1/FmBoundTrace.pm" <<'PM'
package FmBoundTrace;
my $hires = eval { require Time::HiRes; 1 };
my $real_clock = $hires ? \&Time::HiRes::clock_gettime : undef;
my $control = $ENV{FM_BOUND_CLOCK};
my ($fake_now, $seen, $alarm_due, $alarms, $hold_select) = (0, "", undef, 0, 0);
# The signals of one step, a due alarm among them, are held blocked while they
# are sent, so they are all pending when the bound next takes signals.
sub sync {
  return unless $control;
  my @send;
  if ($ENV{FM_BOUND_CLOCK_OWNER} && !CORE::kill(0, $ENV{FM_BOUND_CLOCK_OWNER})) {
    $fake_now = 1e18;
  } elsif (open my $in, "<", $control) {
    my $line = <$in> // "";
    close $in;
    chomp $line;
    if ($line =~ /^\d/ && $line ne $seen) {
      $seen = $line;
      ($fake_now, @send) = split " ", $line;
    }
  }
  if (defined $alarm_due && $fake_now >= $alarm_due) {
    undef $alarm_due;
    push @send, "ALRM";
    $alarms++;
    $hold_select = 1 if ($ENV{FM_BOUND_HOLD_SELECT_AFTER_ALARM} // 0) == $alarms;
  }
  return unless @send;
  require POSIX;
  my ($held, $mask) = (POSIX::SigSet->new(map { POSIX->can("SIG$_")->() } @send), POSIX::SigSet->new);
  POSIX::sigprocmask(POSIX::SIG_BLOCK(), $held, $mask);
  CORE::kill($_, $$) for @send;
  POSIX::sigprocmask(POSIX::SIG_SETMASK(), $mask);
}
sub now {
  return $fake_now if $control;
  return $hires ? $real_clock->(Time::HiRes::CLOCK_MONOTONIC()) : time;
}
sub note {
  open my $log, ">>", $ENV{FM_BOUND_TRACE} or die "bound trace: $!\n";
  printf $log "%s %.6f\n", join(" ", @_), now();
  close $log;
}
sub count_poll {
  my $file = $ENV{FM_BOUND_POLLS} or return;
  my $polls = 0;
  if (open my $in, "<", $file) { $polls = <$in> // 0; close $in }
  open my $out, ">", "$file.tmp" or die "bound polls: $!\n";
  print $out $polls + 1, "\n";
  close $out;
  rename "$file.tmp", $file or die "bound polls: $!\n";
}
no warnings qw(redefine once);
if ($control) {
  *Time::HiRes::clock_gettime = sub { sync(); return $fake_now } if $hires;
  *CORE::GLOBAL::alarm = sub (_) {
    my $left = defined $alarm_due ? int($alarm_due - $fake_now) : 0;
    $alarm_due = $_[0] ? $fake_now + $_[0] : undef;
    return $left;
  };
  *CORE::GLOBAL::select = sub {
    return CORE::select($_[0]) if @_ == 1;
    return CORE::select($_[0], $_[1], $_[2], $_[3]) unless $hold_select;
    $hold_select = 0;
    note("hold-wait");
    while (1) {
      my ($read, $write, $error) = @_[0 .. 2];
      my $found = CORE::select($read, $write, $error, 0.2);
      if ($found > 0) {
        $_[0] = $read if defined $_[0];
        return $found;
      }
      return 0 if $ENV{FM_BOUND_CLOCK_OWNER} && !CORE::kill(0, $ENV{FM_BOUND_CLOCK_OWNER});
    }
  };
}
my ($lag_signal, $lag) = split " ", $ENV{FM_BOUND_LAG} // "";
*CORE::GLOBAL::kill = sub {
  if ($control && defined $lag_signal && $_[0] eq $lag_signal) {
    $fake_now += $lag;
    undef $lag_signal;
  }
  note("kill", @_) if $_[0] eq "KILL";
  my $sent = CORE::kill($_[0], @_[1 .. $#_]);
  note("kill", @_) unless $_[0] eq "KILL";
  return $sent;
};
*CORE::GLOBAL::waitpid = sub ($$) {
  my $waited = CORE::waitpid($_[0], $_[1]);
  if ($waited == 0) {
    local $?;
    count_poll();
    sync();
  } elsif ($waited > 0 && $ENV{FM_BOUND_TRACE_STOP_AFTER_REAP}) {
    local $?;
    note("reaped", $waited);
    CORE::kill($_, $$) for split " ", $ENV{FM_BOUND_TRACE_STOP_AFTER_REAP};
  }
  return $waited;
};
1;
PM
}

# Starts <checkpoint> for <home> under FmBoundTrace, on a fake clock set to
# <home>/clock, with any further NAME=value settings.
start_bound_checkpoint() {  # <home> <checkpoint> [NAME=value...]
  local home=$1 checkpoint=$2
  shift 2
  write_bound_trace "$home"
  set_bound_clock "$home" 0
  start_test_checkpoint "$checkpoint" "$home" "$home/run" \
    PERL5LIB="$home" PERL5OPT=-MFmBoundTrace FM_BOUND_TRACE="$home/trace" FM_BOUND_POLLS="$home/polls" \
    FM_BOUND_CLOCK="$home/clock" FM_BOUND_CLOCK_OWNER=$$ "$@"
}

set_bound_clock() {  # <home> <seconds> [signal...]
  local home=$1
  shift
  printf '%s\n' "$*" > "$home/clock.tmp" && mv -f "$home/clock.tmp" "$home/clock"
}

bound_sent() {  # <home> <signal>
  grep -q "^kill $2 " "$1/trace" 2>/dev/null
}

# Waits until the bound has sent <signal>, failing once it has polled three
# times without.
await_bound_sent() {  # <home> <signal>
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" --cycles 3 "$1/polls" -- bound_sent "$1" "$2"
}

# True when the bound polls three times without sending <signal>.
bound_withholds() {  # <home> <signal>
  ! fm_test_wait_until --while-alive "$TEST_CHECKPOINT" --cycles 3 "$1/polls" -- bound_sent "$1" "$2" 2>/dev/null \
    && ! bound_sent "$1" "$2"
}

# Fails the case after running out the fake clock, so the bound KILLs the
# fixture it would otherwise hold.
fail_bound() {  # <home> <message>
  set_bound_clock "$1" 1e18
  : > "$1/release"
  fail "$2: $(cat "$1/trace" 2>/dev/null)"
}

await_bound_fixture() {  # <home> <ready-file>
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -e "$2" \
    || fail_bound "$1" "the fixture under the bound did not start: $(cat "$1/run/out" "$1/run/err")"
}

# A fixture watcher whose INT trap was lost: it records the INT and keeps
# going, counting its polls in <home>/watcher-polls. A TERM starts its cleanup,
# which says so and ignores every later stop, so only KILL ends it before the
# case creates <home>/release.
lost_interrupt_cleanup_fixture() {  # <home>
  make_fixture_root "$1"
  cat > "$1/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap ': > "$FM_HOME/int-seen"' INT
trap 'trap "" INT TERM
  : > "$FM_HOME/cleanup-started"
  while [ ! -e "$FM_HOME/release" ]; do sleep 0.1; done
  exit 0' TERM
: > "$FM_HOME/ready"
polls=0
while :; do
  polls=$((polls + 1))
  printf '%s\n' "$polls" > "$FM_HOME/watcher-polls.tmp" && mv -f "$FM_HOME/watcher-polls.tmp" "$FM_HOME/watcher-polls"
  sleep 0.1
done
SH
  chmod +x "$1/root/bin/fm-watch.sh"
}

# Each step of a stop is due a fixed time after the stop began: the follow-up
# TERM one second after it and KILL kill-after seconds after it, however late the
# bound polls. Here the bound polls only four seconds after its deadline's INT;
# it sends the follow-up TERM then, which must leave KILL where it was, and no
# sooner.
test_checkpoint_kill_comes_kill_after_seconds_after_the_stop() {
  local home kill_after=6
  home=$(make_home kill-time)
  lost_interrupt_cleanup_fixture "$home"
  start_bound_checkpoint "$home" "$home/root/bin/fm-watch-checkpoint.sh" FM_WATCHER_CLEANUP_LOCK_BOUND=$kill_after
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 86400
  await_bound_sent "$home" INT || fail_bound "$home" "the bound did not stop its watcher at its deadline"
  set_bound_clock "$home" 86404
  await_bound_sent "$home" TERM || fail_bound "$home" "a late poll did not send the follow-up TERM"
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -e "$home/cleanup-started" \
    || fail_bound "$home" "the follow-up TERM did not start the watcher's cleanup"
  set_bound_clock "$home" 86405.9
  bound_withholds "$home" KILL || fail_bound "$home" "KILL came before kill-after seconds after the stop"
  set_bound_clock "$home" 86406
  await_bound_sent "$home" KILL \
    || fail_bound "$home" "KILL did not come ${kill_after}s after the stop: the late follow-up TERM moved it later"
  await_test_checkpoint "$home" || fail "the checkpoint did not exit after KILL: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after KILL: $(cat "$home/run/err")"
  [ -e "$home/int-seen" ] || fail "the stop INT never reached the fixture watcher"
  pass "a checkpoint's KILL comes kill-after seconds after its stop, however late its follow-up TERM"
}

# Makes the real watcher lose its INT trap, as bash can (watcher_stop_signals in
# bin/fm-watch.sh): a bash startup file has the watcher ignore INT wherever it
# would set an INT trap, so only the follow-up TERM starts its EXIT cleanup. It
# also holds the watcher at the top of its poll loop, outside every lock and
# helper, until the stop's TERM ends the hold or this test shell is gone; a
# helper the watcher waits for could otherwise turn the INT into an exit. Both
# act only in the watcher, which the startup file knows by $0 once it runs.
lose_watcher_interrupt_trap() {  # <home>
  cat > "$1/lose-int.sh" <<'SH'
trap() {
  local action=$1 signal kept=()
  case "$0" in */fm-watch.sh) ;; *) builtin trap "$@"; return ;; esac
  if [ "$#" -lt 2 ] || [ -z "$action" ]; then
    builtin trap "$@"
    return
  fi
  shift
  for signal in "$@"; do
    if [ "$signal" = INT ]; then builtin trap '' INT; else kept+=("$signal"); fi
  done
  [ "${#kept[@]}" -eq 0 ] || builtin trap "$action" "${kept[@]}"
}
builtin trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:prelude_defer_load) : > "$FM_HOME/reached"
  while kill -0 "$FM_TEST_HOLD_SHELL" 2>/dev/null; do sleep 0.2; done ;; esac' DEBUG
SH
}

# The watcher has recorded a wait for the downtime-marker lock.
watcher_waits_for_marker_lock() {  # <state> <watcher-pid>
  local record
  for record in "$1"/.lock-monitor.wait.*; do
    [ -f "$record" ] || continue
    [ "$(sed -n 1p "$record")" = "$2" ] || continue
    case "$(sed -n 2p "$record")" in */.watcher-down.lock) return 0 ;; esac
  done
  return 1
}

watcher_gone_or_waits_for_marker_lock() {  # <state> <watcher-pid>
  process_gone "$2" || watcher_waits_for_marker_lock "$@"
}

# A follow-up TERM can come late, leaving its cleanup much less than the grace
# before KILL. Each cleanup lock wait must still end before KILL by itself: here
# the cleanup lock bound and the grace are both ten minutes and the TERM comes
# two seconds before KILL, so no wait fits, and a wait that wrongly started would
# last long enough to be seen. While another process holds the
# downtime-marker lock, the cleanup leaves the stale-owner evidence that
# contention past the bound leaves; with the marker lock free, it still releases
# the watcher lock and publishes the downtime. The watcher is held where it
# waits for no lock, so a marker-lock wait it records is its cleanup's. The
# wall clock steps back a minute after the stop, through the epoch reader a
# watcher on bash 3.2 forks (date +%s, fm_epoch_seconds_to in bin/fm-wake-lib.sh),
# and must not lengthen any wait: KILL runs on the monotonic clock. On a newer
# bash that reader is a builtin the step does not reach.
test_a_late_follow_up_term_ends_cleanup_lock_waits_before_kill() {
  local held home state watcher real_date
  real_date=$(type -P date) || fail "could not locate date"
  for held in 1 0; do
    home=$(make_home "late-term-held-$held")
    state="$home/state"
    lose_watcher_interrupt_trap "$home"
    mkdir -p "$home/fakebin"
    cat > "$home/fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\$*" = +%s ] && [ -e "\$FM_HOME/epoch-stepped-back" ]; then
  echo \$(( \$("$real_date" +%s) - 60 ))
  exit
fi
exec "$real_date" "\$@"
SH
    chmod +x "$home/fakebin/date"
    start_bound_checkpoint "$home" "$CHECKPOINT" FM_CHECK_INTERVAL=999999 FM_WATCHER_CLEANUP_LOCK_BOUND=600 \
      BASH_ENV="$home/lose-int.sh" PATH="$home/fakebin:$PATH"
    fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -e "$home/reached" \
      || fail_bound "$home" "the watcher never reached its poll loop: $(cat "$home/run/out" "$home/run/err")"
    watcher=$(cat "$state/.watch.lock/pid")
    [ "$held" = 0 ] || hold_lock "$state" "$state/.watcher-down.lock"
    set_bound_clock "$home" 86400
    await_bound_sent "$home" INT || fail_bound "$home" "the bound did not stop its watcher at its deadline"
    : > "$home/epoch-stepped-back"
    set_bound_clock "$home" 86998
    await_bound_sent "$home" TERM || fail_bound "$home" "the bound did not send its late follow-up TERM"
    fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- watcher_gone_or_waits_for_marker_lock "$state" "$watcher" \
      || fail_bound "$home" "the watcher neither ended nor waited after its late follow-up TERM"
    process_gone "$watcher" \
      || fail_bound "$home" "the cleanup a late follow-up TERM started waited for the downtime-marker lock with no time left before KILL"
    await_test_checkpoint "$home" || fail "the checkpoint did not exit once its watcher had: $(cat "$home/run/err")"
    expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after a late follow-up TERM: $(cat "$home/run/err")"
    ! bound_sent "$home" KILL || fail "the bound KILLed a watcher whose cleanup ended by itself: $(cat "$home/trace")"
    if [ "$held" = 1 ]; then
      [ "$(cat "$state/.watch.lock/pid" 2>/dev/null)" = "$watcher" ] \
        || fail "a cleanup that could not take the held downtime-marker lock did not leave its lock as stale evidence"
      release_lock_holder
    else
      assert_stopped_cleanly "$state" "by a late follow-up TERM"
    fi
  done
  pass "a cleanup a late follow-up TERM starts ends its lock waits before KILL, releasing its lock when it can"
}

# The grace runs from the moment the stop signal has gone out, as an alarm set
# after sending it would. Here the bound is descheduled for longer than the
# whole grace between deciding to stop its watcher and sending the INT; the
# watcher must still get the full grace from that INT, not a KILL at once.
test_the_cleanup_grace_runs_from_the_sent_stop() {
  local home
  home=$(make_home grace-from-send)
  lost_interrupt_cleanup_fixture "$home"
  start_bound_checkpoint "$home" "$home/root/bin/fm-watch-checkpoint.sh" FM_WATCHER_CLEANUP_LOCK_BOUND=6 FM_BOUND_LAG="INT 10"
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 86400
  await_bound_sent "$home" INT || fail_bound "$home" "the bound did not stop its watcher at its deadline"
  bound_withholds "$home" KILL \
    || fail_bound "$home" "a bound descheduled before its stop INT KILLed the watcher as soon as it sent the INT"
  set_bound_clock "$home" 86415.9
  bound_withholds "$home" KILL || fail_bound "$home" "KILL came before the grace after the sent INT was over"
  set_bound_clock "$home" 86416
  await_bound_sent "$home" KILL || fail_bound "$home" "KILL did not come when the grace after the sent INT was over"
  await_test_checkpoint "$home" || fail "the checkpoint did not exit after KILL: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after KILL: $(cat "$home/run/err")"
  pass "a checkpoint's cleanup grace runs from the stop signal it sent, however late it sent it"
}

# A stop signal can reach the bound in the same poll its deadline passes. The
# deadline then stops the watcher and starts the grace; the signal, forwarded,
# starts the cleanup of a watcher whose INT trap was lost, and nothing may count
# as that grace already spent.
test_a_stop_signal_at_the_deadline_leaves_the_cleanup_its_grace() {
  local home
  home=$(make_home deadline-and-stop)
  lost_interrupt_cleanup_fixture "$home"
  start_bound_checkpoint "$home" "$home/root/bin/fm-watch-checkpoint.sh"
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 86400 TERM
  bound_withholds "$home" KILL \
    || fail_bound "$home" "a stop signal that arrived with the deadline let KILL cut the watcher's cleanup grace short"
  bound_sent "$home" INT || fail_bound "$home" "the deadline did not stop the watcher with INT"
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -e "$home/cleanup-started" \
    || fail_bound "$home" "the forwarded TERM did not start the watcher's cleanup"
  : > "$home/release"
  await_test_checkpoint "$home" || fail "the checkpoint did not exit once its watcher's cleanup finished: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after its deadline: $(cat "$home/run/err")"
  ! bound_sent "$home" KILL || fail "the bound KILLed a watcher that finished its cleanup in its grace: $(cat "$home/trace")"
  pass "a stop signal that arrives with the deadline leaves the watcher's cleanup its full grace"
}

# Once the bound has reaped its watcher, that pid, and the group it led, can
# name another process, so the bound must send nothing more. A stop signal and
# an alarm that land right after the reap are the case: the trace module sends
# the bound a TERM and an ALRM there. The fixture watcher exits on its own. Both
# bounds are covered: the monotonic one, and the alarm one a Perl without
# Time::HiRes runs, which is hidden here by a module path that fails to load it.
test_bound_sends_nothing_once_it_has_reaped_the_watcher() {
  local home bound lib
  for bound in monotonic alarm; do
    home=$(make_home "reap-quiet-$bound")
    make_fixture_root "$home"
    write_bound_trace "$home"
    lib=$home
    if [ "$bound" = alarm ]; then
      hide_time_hires "$home"
      lib="$home/perl-lib:$home"
    fi
    printf '#!/usr/bin/env bash\nexit 3\n' > "$home/root/bin/fm-watch.sh"
    chmod +x "$home/root/bin/fm-watch.sh"
    start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run" \
      PERL5LIB="$lib" PERL5OPT=-MFmBoundTrace FM_BOUND_TRACE="$home/trace" FM_BOUND_TRACE_STOP_AFTER_REAP="TERM ALRM"
    await_test_checkpoint "$home" || fail "the $bound checkpoint did not exit: $(cat "$home/run/err")"
    grep -q '^reaped ' "$home/trace" || fail "the $bound bound never reaped its watcher: $(cat "$home/trace")"
    ! awk '$1 == "reaped" { reaped = 1 } reaped && $1 == "kill" { found = 1 } END { exit !found }' "$home/trace" \
      || fail "the $bound bound signalled its watcher's id after reaping it: $(cat "$home/trace")"
  done
  pass "neither bound sends anything once it has reaped its watcher"
}

# On the alarm timer the grace runs out with an ALRM, which can arrive just after
# the loop last looked at what arrived and just before it waits out its poll;
# KILL must still follow at once rather than after that wait. The trace module
# delivers the grace alarm at exactly that point, in the bound's waitpid just
# before its wait, and holds that wait open unless something it waits on is
# ready, so a loop that the alarm does not wake sends no KILL while the watcher
# keeps polling. Time::HiRes is hidden.
test_alarm_bound_wakes_for_a_grace_alarm_just_before_its_wait() {
  local home
  home=$(make_home alarm-wakeup)
  lost_interrupt_cleanup_fixture "$home"
  hide_time_hires "$home"
  write_bound_trace "$home"
  set_bound_clock "$home" 0
  start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run" \
    PERL5LIB="$home/perl-lib:$home" PERL5OPT=-MFmBoundTrace FM_BOUND_TRACE="$home/trace" \
    FM_BOUND_POLLS="$home/polls" FM_BOUND_CLOCK="$home/clock" FM_BOUND_CLOCK_OWNER=$$ \
    FM_BOUND_HOLD_SELECT_AFTER_ALARM=2
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 86400
  await_bound_sent "$home" INT || fail_bound "$home" "the deadline did not stop the watcher with INT"
  set_bound_clock "$home" 86405
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" --cycles 10 "$home/watcher-polls" -- bound_sent "$home" KILL \
    || fail_bound "$home" "a grace alarm that came just before the bound's wait did not wake it to KILL"
  await_test_checkpoint "$home" || fail "the checkpoint did not exit after KILL: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after KILL: $(cat "$home/run/err")"
  pass "without Time::HiRes a grace alarm that comes just before the bound's wait still brings KILL at once"
}

# Hides Time::HiRes behind a module path, <home>/perl-lib, that fails to load
# it, so the checkpoint's bound times its steps with alarms, as for a Perl
# without it.
hide_time_hires() {  # <home>
  mkdir -p "$1/perl-lib/Time"
  printf 'die "Time::HiRes unavailable\\n";\n' > "$1/perl-lib/Time/HiRes.pm"
}

# Without Time::HiRes the bound times its deadline and its grace with alarms. A
# stop signal can reach it just as its deadline alarm comes due; the deadline
# then stops the watcher, and the grace must run in full from that stop, never
# be taken as already spent by the deadline alarm. The fake clock delivers the
# alarm and an INT together, and the watcher ignores both stops.
test_alarm_bound_gives_the_full_grace_when_a_stop_meets_the_deadline() {
  local home
  home=$(make_home alarm-deadline-and-stop)
  lost_interrupt_cleanup_fixture "$home"
  hide_time_hires "$home"
  write_bound_trace "$home"
  set_bound_clock "$home" 0
  start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run" \
    PERL5LIB="$home/perl-lib:$home" PERL5OPT=-MFmBoundTrace FM_BOUND_TRACE="$home/trace" \
    FM_BOUND_POLLS="$home/polls" FM_BOUND_CLOCK="$home/clock" FM_BOUND_CLOCK_OWNER=$$
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 86400 INT
  bound_withholds "$home" KILL \
    || fail_bound "$home" "a stop that met the deadline alarm let KILL cut the grace short"
  bound_sent "$home" INT || fail_bound "$home" "the deadline did not stop the watcher with INT"
  set_bound_clock "$home" 86404.9
  bound_withholds "$home" KILL || fail_bound "$home" "KILL came before the grace after the stop was over"
  set_bound_clock "$home" 86405
  await_bound_sent "$home" KILL || fail_bound "$home" "KILL did not come when the grace after the stop was over"
  await_test_checkpoint "$home" || fail "the checkpoint did not exit after KILL: $(cat "$home/run/err")"
  expect_code 124 "$TEST_CHECKPOINT_STATUS" "checkpoint exit after its deadline: $(cat "$home/run/err")"
  ! bound_sent "$home" TERM || fail "the alarm bound sent a follow-up TERM: $(cat "$home/trace")"
  pass "without Time::HiRes a stop that meets the deadline alarm still leaves the watcher its full grace"
}

# Where Perl loads POSIX but not Time::HiRes, the bound times its steps with
# alarms: it still stops a watcher whose checkpoint has gone, which neither
# timeout tool can, and, as on main, it sends no follow-up TERM and names no
# hard-stop file.
# Time::HiRes is hidden here by a module path that fails to load it. The fixture
# watcher's INT trap is lost and it records any TERM; it counts its own polls,
# so a watcher left running fails the case after a stated number of them.
test_bound_without_time_hires_times_its_stop_with_alarms() {
  local home watcher
  home=$(make_home no-time-hires)
  make_fixture_root "$home"
  hide_time_hires "$home"
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap ': > "$FM_HOME/int-seen"' INT
trap ': > "$FM_HOME/term-seen"' TERM
printf '%s\n' "${FM_WATCHER_HARD_STOP_FILE:-}" > "$FM_HOME/hard-stop-file"
printf '%s\n' "$$" > "$FM_HOME/watcher.pid.tmp" && mv "$FM_HOME/watcher.pid.tmp" "$FM_HOME/watcher.pid"
polls=0
while kill -0 "$FM_TEST_HOLD_SHELL" 2>/dev/null; do
  polls=$((polls + 1))
  printf '%s\n' "$polls" > "$FM_HOME/polls.tmp" && mv -f "$FM_HOME/polls.tmp" "$FM_HOME/polls"
  sleep 1
done
SH
  chmod +x "$home/root/bin/fm-watch.sh"
  start_test_checkpoint "$home/root/bin/fm-watch-checkpoint.sh" "$home" "$home/run" PERL5LIB="$home/perl-lib"
  if ! fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -s "$home/watcher.pid"; then
    fm_test_signal_job TERM "$TEST_CHECKPOINT" || true
    fail "the fixture watcher did not start: $(cat "$home/run/out" "$home/run/err")"
  fi
  watcher=$(cat "$home/watcher.pid")
  fm_test_signal_job TERM "$TEST_CHECKPOINT" || fail "the checkpoint ended before it was stopped"
  wait "$TEST_CHECKPOINT" 2>/dev/null || true
  fm_test_wait_until --cycles 10 "$home/polls" -- test -e "$home/int-seen" \
    || fail "with Time::HiRes unavailable, the bound did not stop the watcher after its checkpoint went"
  # KILL is due five seconds after the INT, five of the watcher's polls.
  fm_test_wait_until --cycles 20 "$home/polls" -- process_gone "$watcher" \
    || fail "with Time::HiRes unavailable, the bound never KILLed a watcher that ignored its INT"
  [ ! -e "$home/term-seen" ] || fail "with Time::HiRes unavailable, the bound sent a follow-up TERM"
  [ -z "$(cat "$home/hard-stop-file")" ] \
    || fail "with Time::HiRes unavailable, the checkpoint named a hard-stop file: $(cat "$home/hard-stop-file")"
  pass "without Time::HiRes the alarm-timed bound stops an orphaned watcher, with no follow-up TERM or hard stop"
}

# The follow-up TERM is the watcher's alone. The supervision host's cleanup
# restores TERM's fatal disposition before it releases the wake grant and branch
# leases, so an INT that reaches the host's bound must not bring a TERM after it.
# The fixture host's cleanup stays open until the bound's clock has passed every
# time a follow-up could be due, short of KILL, and the bound has polled there,
# so a follow-up TERM sent at any of them lands inside that cleanup.
test_interrupted_supervision_host_finishes_its_cleanup() {
  local home
  home=$(make_home host-interrupt)
  make_fixture_root "$home"
  cat > "$home/root/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
cleanup() {
  trap - EXIT HUP TERM INT
  : > "$FM_HOME/cleanup-started"
  while [ ! -e "$FM_HOME/release" ]; do sleep 0.1; done
  : > "$FM_HOME/cleanup-finished"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 143' TERM
trap 'exit 130' INT
: > "$FM_HOME/ready"
while :; do sleep 0.1; done
SH
  chmod +x "$home/root/bin/fm-supervision-host.sh"
  : > "$home/config/supervision-host"
  # The host's grace is FM_SUPERVISION_ENGINE_GRACE plus thirty seconds.
  start_bound_checkpoint "$home" "$home/root/bin/fm-watch-checkpoint.sh" FM_SUPERVISION_ENGINE_GRACE=1
  await_bound_fixture "$home" "$home/ready"
  set_bound_clock "$home" 0 INT
  await_bound_sent "$home" INT || fail_bound "$home" "the host's bound did not pass its INT on"
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test -e "$home/cleanup-started" \
    || fail_bound "$home" "the interrupted host never started its cleanup"
  set_bound_clock "$home" 30.5
  bound_withholds "$home" TERM || fail_bound "$home" "the host's bound followed its INT with a TERM"
  : > "$home/release"
  fm_test_wait_until --while-alive "$TEST_CHECKPOINT" -- test_checkpoint_gone \
    || fail_bound "$home" "the host checkpoint did not exit once the host's cleanup finished"
  wait "$TEST_CHECKPOINT" 2>/dev/null || true
  [ -e "$home/cleanup-finished" ] || fail "the interrupted host was stopped before its cleanup finished: $(cat "$home/trace")"
  ! bound_sent "$home" TERM || fail "the host's bound followed its INT with a TERM: $(cat "$home/trace")"
  pass "an interrupted supervision host finishes its cleanup before its bound stops it"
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
test_checkpoint_kill_comes_kill_after_seconds_after_the_stop
test_a_late_follow_up_term_ends_cleanup_lock_waits_before_kill
test_the_cleanup_grace_runs_from_the_sent_stop
test_a_stop_signal_at_the_deadline_leaves_the_cleanup_its_grace
test_bound_sends_nothing_once_it_has_reaped_the_watcher
test_alarm_bound_gives_the_full_grace_when_a_stop_meets_the_deadline
test_alarm_bound_wakes_for_a_grace_alarm_just_before_its_wait
test_bound_without_time_hires_times_its_stop_with_alarms
test_interrupted_supervision_host_finishes_its_cleanup
