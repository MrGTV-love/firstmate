#!/usr/bin/env bash
# The bounded checkpoint's own signals and timing: when its stop, follow-up TERM
# and KILL go out on either timer, what it sends after reaping its watcher, the
# hard stop it publishes and the watcher's cleanup lock waits under it, and a
# supervision host that gets no follow-up TERM.
set -u

# shellcheck source=tests/fm-watch-checkpoint-stop-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-checkpoint-stop-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint-bound)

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

# A fixture watcher whose INT trap was lost: INT does nothing to it, and it keeps
# going, counting its polls in <home>/watcher-polls. A TERM starts its cleanup,
# which says so and ignores every later stop, so only KILL ends it before the
# case creates <home>/release. It ignores INT rather than trapping it: bash 5.2,
# waiting for a command, drops a TERM trap that arrives together with an INT
# whose trap runs, which would hide a TERM the bound forwarded with its INT.
lost_interrupt_cleanup_fixture() {  # <home>
  make_fixture_root "$1"
  cat > "$1/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap '' INT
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

test_checkpoint_kill_comes_kill_after_seconds_after_the_stop
test_a_late_follow_up_term_ends_cleanup_lock_waits_before_kill
test_the_cleanup_grace_runs_from_the_sent_stop
test_a_stop_signal_at_the_deadline_leaves_the_cleanup_its_grace
test_bound_sends_nothing_once_it_has_reaped_the_watcher
test_alarm_bound_gives_the_full_grace_when_a_stop_meets_the_deadline
test_alarm_bound_wakes_for_a_grace_alarm_just_before_its_wait
test_bound_without_time_hires_times_its_stop_with_alarms
test_interrupted_supervision_host_finishes_its_cleanup
