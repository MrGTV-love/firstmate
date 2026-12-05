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

# A deadline no case waits for: each case stops its checkpoint, expires it from
# inside, or lets it pass a wake through, and the checkpoint's holder, not this
# deadline, ends it if the test itself dies (fm_test_hold in tests/lib.sh).
CHECKPOINT_SECONDS=86400

# The checkpoint's Perl bound, observed from inside. Every signal it sends is
# logged with a monotonic stamp, taken before a KILL is sent and after any other
# signal, and the moment it reaps its command a SIGALRM is raised at it, as a
# deadline alarm falling due just then would be. Once it has reaped its command
# that id may already name another process, so the bound must send nothing more.
# With FM_BOUND_PROBE_PEEK set, the alarm instead falls due as the bound's main
# loop first polls, and the alarm handler's own check finds the command already
# exited, so the handler, not the loop, reaps it; a loop that then waits again
# has lost the command's status, and the probe ends the bound with 99.
write_bound_probe() {  # <home>
  cat > "$1/FmBoundProbe.pm" <<'PM'
package FmBoundProbe;
use POSIX ();
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
my $bound = $0 eq "-e" && @ARGV >= 5 && $ARGV[2] =~ /^(?:INT|TERM)$/ && $ARGV[4] =~ m{/fm-watch\.sh$};
my ($reaped, $peek) = (0, $ENV{FM_BOUND_PROBE_PEEK} ? 1 : 0);
our $depth = 0;
sub note {
  open my $log, ">>", "$ENV{FM_HOME}/bound-signals" or die "bound-signals: $!\n";
  print $log "@_\n";
  close $log;
}
note("bound $$") if $bound;
BEGIN {
  *CORE::GLOBAL::kill = sub {
    my ($signal, @targets) = @_;
    return CORE::kill($signal, @targets) unless $bound;
    my $before = clock_gettime(CLOCK_MONOTONIC);
    my $sent = CORE::kill($signal, @targets);
    my $at = $signal eq "KILL" ? $before : clock_gettime(CLOCK_MONOTONIC);
    note(sprintf "%s %.6f%s", $signal, $at, $reaped ? " after-reap" : "");
    return $sent;
  };
  *CORE::GLOBAL::waitpid = sub {
    my ($pid, $flags) = @_;
    if ($bound && $peek) {
      if (!$depth && $reaped) {
        note("waited after reap");
        POSIX::_exit(99);
      }
      if (!$depth && $peek == 1) {
        $peek = 2;
        local $depth = 1;
        CORE::kill("ALRM", $$);
        note("alarm handled");
      } elsif ($depth && $peek == 2) {
        $peek = 3;
        $flags = 0;
        note("handler waits");
      }
    }
    my $waited = CORE::waitpid($pid, $flags);
    if ($bound && $waited > 0 && !$reaped) {
      $reaped = 1;
      note("reaped");
      CORE::kill("ALRM", $$);
    }
    return $waited;
  };
}
1;
PM
}

# The bound outlives a cancelled checkpoint, so this waits for it to exit first.
assert_bound_quiet_after_reap() {  # <home> <case>
  local bound
  bound=$(sed -n 's/^bound //p' "$1/bound-signals" 2>/dev/null)
  [ -n "$bound" ] || fail "$2: the bound probe never attached"
  await_gone "$bound" || fail "$2: the bound did not exit: $(cat "$1/bound-signals")"
  grep -qx reaped "$1/bound-signals" || fail "$2: the bound exited without reaping its command: $(cat "$1/bound-signals")"
  ! grep -q ' after-reap$' "$1/bound-signals" \
    || fail "$2: the bound signalled its reaped command's id: $(cat "$1/bound-signals")"
}

# Starts a real checkpoint, held in a process group of its own as a harness runs
# it, with the bound probe attached.
start_checkpoint() {  # <home>; sets CHECKPOINT_PID to its holder
  local home=$1
  write_bound_probe "$home"
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 PERL5LIB="$home" PERL5OPT=-MFmBoundProbe \
    fm_test_hold "$home/checkpoint" "$CHECKPOINT" --seconds "$CHECKPOINT_SECONDS" >"$home/out.txt" 2>"$home/err.txt" \
    || fail "the checkpoint did not start: $(cat "$home/out.txt" "$home/err.txt")"
  CHECKPOINT_PID=$FM_TEST_HOLD_PID
}

# A harness cancels the checkpoint's own group; its bound, in a group of its
# own, sees the checkpoint go and stops the watcher.
cancel_checkpoint() {  # <home>
  fm_test_hold_signal "$1/checkpoint" TERM group || fail "the checkpoint exited before its cancel"
  fm_test_hold_wait "$1/checkpoint" || fail "the cancelled checkpoint did not exit"
}

# A fixture that holds <lock> through the real lock library while it lives,
# held by this test so only its holder ever signals it.
# shellcheck disable=SC2016 # the fixture's script expands in its own shell
hold_lock() {  # <dir> <state> <lock>
  FM_STATE_OVERRIDE="$2" fm_test_hold "$1" bash -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    while :; do sleep 1; done
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$3" "$1/held" || fail "the holder of $3 did not start"
  fm_test_wait_until --while-alive "$FM_TEST_HOLD_PID" -- test -e "$1/held" || fail "the holder never took $3"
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
  local home state watcher_pid
  home=$(make_home startup-stop)
  state="$home/state"
  printf 'check\nspilled\ncheck: spilled before startup\n' > "$state/.wake-spill.1"
  hold_lock "$home/queue-holder" "$state" "$state/.wake-queue.lock"
  start_checkpoint "$home"
  if ! fm_test_wait_until --while-alive "$CHECKPOINT_PID" -- watcher_waits_for_queue_lock_in_startup "$state"; then
    fm_test_hold_stop "$home/checkpoint" || true
    fm_test_hold_stop "$home/queue-holder" || true
    fail "the watcher never waited for the queue lock in startup: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  [ ! -e "$state/.last-watcher-beat" ] || fail "the watcher left startup before the stop"
  watcher_pid=$(cat "$state/.watch.lock/pid")
  cancel_checkpoint "$home"
  await_gone "$watcher_pid" || fail "the watcher stopped during startup did not exit"
  fm_test_hold_stop "$home/queue-holder" || fail "the queue-lock holder was not left running"
  assert_path_gone "$state/.watch.lock" "a watcher stopped during startup kept its lock"
  assert_contains "$(cat "$state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped during startup did not publish its downtime for the next arm"
  assert_bound_quiet_after_reap "$home" "a stop during startup"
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
    fm_test_hold_stop "$home/checkpoint" || true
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
  assert_bound_quiet_after_reap "${1%/state}" "a stop $2"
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
        while :; do sleep 1; done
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
  local home state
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
  run_next_checkpoint "$home"
  expect_code 0 "$NEXT_STATUS" "the next checkpoint after a stale reclaim stopped: $(cat "$home/next-out.txt" "$home/next-err.txt")"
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
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:watcher_stop_signals) : > "$FM_HOME/reached"; while :; do sleep 1; done ;; esac' DEBUG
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
  local step home
  for step in fm_wake_spill_replay watcher_stop_signals; do
    home=$(make_home "owed-recovery-$step")
    printf 'pending:downtime:owed.1.aaa\n' > "$home/state/.watcher-down"
    cat > "$home/hold.sh" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:"$FM_TEST_HOLD_STEP") : > "$FM_HOME/reached"; while :; do sleep 1; done ;; esac' DEBUG
SH
    BASH_ENV="$home/hold.sh" FM_TEST_HOLD_STEP=$step stop_checkpoint_at "$home" held_after_announcing "$home"
    assert_path_gone "$home/state/.watch.lock" "a watcher stopped at $step before its recovery wake kept its lock"
    [ "$(cat "$home/state/.watcher-down")" = pending:downtime:owed.1.aaa ] \
      || fail "a watcher stopped at $step before its recovery wake left it announced: $(cat "$home/state/.watcher-down")"
    run_next_checkpoint "$home"
    expect_code 0 "$NEXT_STATUS" "the next checkpoint after a recovery owed at $step: $(cat "$home/next-out.txt" "$home/next-err.txt")"
    [ "$(grep -c '^check: rearm-resurface$' "$home/next-out.txt" || true)" -eq 1 ] \
      || fail "the recovery owed at $step did not surface exactly once: $(cat "$home/next-out.txt")"
  done
  pass "a watcher stopped before its recovery wake leaves that recovery owed to the next checkpoint"
}

# Runs the next checkpoint until it passes a wake through, and fails it once its
# watcher completes three polls without one. Sets NEXT_STATUS.
run_next_checkpoint() {  # <home>
  local home=$1 watcher
  count_watch_polls
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    fm_test_hold "$home/next" "$CHECKPOINT" --seconds "$CHECKPOINT_SECONDS" >"$home/next-out.txt" 2>"$home/next-err.txt" \
    || fail "the next checkpoint did not start: $(cat "$home/next-err.txt")"
  unset -f sleep
  fm_test_wait_until --while-alive "$FM_TEST_HOLD_PID" -- next_watcher_known "$home" \
    || fail "the next checkpoint never started its watcher: $(cat "$home/next-out.txt" "$home/next-err.txt")"
  watcher=$(cat "$home/state/.watch.lock/pid" 2>/dev/null || true)
  if [ -e "$home/next/status" ] || [ -z "$watcher" ]; then
    fm_test_hold_wait "$home/next" || fail "the next checkpoint did not finish"
  elif ! fm_test_hold_wait "$home/next" --cycles 3 "$(watch_polls_file "$home/state" "$watcher")"; then
    fm_test_hold_stop "$home/next" || true
    fail "the next checkpoint's watcher polled without passing a wake through: $(cat "$home/next-out.txt")"
  fi
  NEXT_STATUS=$FM_TEST_HOLD_STATUS
}

next_watcher_known() {  # <home>
  [ -e "$1/next/status" ] || [ -s "$1/state/.watch.lock/pid" ]
}

held_after_announcing() {  # <home>
  [ -e "$1/reached" ] && [ "$(cat "$1/state/.watcher-down" 2>/dev/null)" = announced:downtime:owed.1.aaa ]
}

# A copy of the checkpoint whose watcher is the fixture <home>/root/bin/fm-watch.sh.
make_fixture_root() {  # <home>
  mkdir -p "$1/root/bin"
  cp "$CHECKPOINT" "$1/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$1/root/bin/fm-supervision-engine-lib.sh"
}

# The bound checks that its watcher is unreaped before each signal, and when the
# watcher has just exited that check is what reaps it. A deadline falling due
# then must still end the bound with the status kept, not leave it polling for a
# watcher it has already reaped. The probe makes the deadline handler's check
# the reaping call; the fixture exits on its own, since no signal reaches it.
test_bound_keeps_a_status_its_signal_check_reaped() {
  local home
  home=$(make_home handler-reap)
  make_fixture_root "$home"
  write_bound_probe "$home"
  printf '#!/usr/bin/env bash\nexit 3\n' > "$home/root/bin/fm-watch.sh"
  chmod +x "$home/root/bin/fm-watch.sh"
  FM_HOME="$home" FM_BOUND_PROBE_PEEK=1 PERL5LIB="$home" PERL5OPT=-MFmBoundProbe \
    fm_test_hold "$home/checkpoint" "$home/root/bin/fm-watch-checkpoint.sh" --seconds "$CHECKPOINT_SECONDS" \
    >"$home/out.txt" 2>"$home/err.txt" || fail "the checkpoint did not start: $(cat "$home/err.txt")"
  fm_test_hold_wait "$home/checkpoint" || fail "the checkpoint did not exit: $(cat "$home/bound-signals")"
  [ "$(grep -x -e 'handler waits' -e reaped -e 'alarm handled' "$home/bound-signals" | tr '\n' ,)" \
    = "handler waits,reaped,alarm handled," ] \
    || fail "the deadline handler's check did not reap the watcher: $(cat "$home/bound-signals")"
  expect_code 124 "$FM_TEST_HOLD_STATUS" "checkpoint exit when its deadline handler reaped the watcher: $(cat "$home/bound-signals")"
  assert_bound_quiet_after_reap "$home" "a watcher the deadline handler reaped"
  pass "the bound keeps a status its signal check reaped and finishes"
}

# Bash can lose a watcher's INT trap (watcher_stop_signals in bin/fm-watch.sh).
# The checkpoint therefore follows its deadline INT with a native TERM to the
# watcher, so the watcher's EXIT cleanup runs instead of waiting for KILL, and
# KILL leaves that cleanup its grace. The fixture's INT trap stands in for a
# lost one: it consumes the INT and keeps going, and its EXIT cleanup, which
# only that TERM can start, releases its lock through the real recovery
# transition. Each fixture expires its own bound's deadline with the SIGALRM the
# deadline would deliver, so neither the test nor a clock decides when the stop
# lands. A second watcher never finishes, so only KILL ends it, and its bound's
# KILL must come no sooner than the configured grace after its follow-up TERM;
# the probe stamps each as the bound sends it, and load can only lengthen that.
test_checkpoint_follows_an_unanswered_interrupt_with_terminate() {
  local home grace=6
  home=$(make_home lost-interrupt)
  make_fixture_root "$home"
  write_bound_probe "$home"
  # The bound reaps its watcher before it exits, so while a fixture runs, its
  # parent id is its bound.
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
. "$FM_TEST_WAKE_LIB"
fm_lock_try_acquire "$STATE/.watch.lock" || exit 1
cleanup() {
  trap '' HUP INT TERM
  : > "$FM_HOME/cleanup-started"
  fm_recovery_transition "$STATE/.watcher-down" release-lock "$STATE/.watch.lock" downtime 2
}
trap ':' INT
trap cleanup EXIT
kill -ALRM "$PPID" || exit 1
while :; do sleep 0.1; done
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  FM_HOME="$home" FM_TEST_WAKE_LIB="$ROOT/bin/fm-wake-lib.sh" FM_WATCHER_CLEANUP_LOCK_BOUND=60 \
    PERL5LIB="$home" PERL5OPT=-MFmBoundProbe \
    fm_test_hold "$home/checkpoint" "$home/root/bin/fm-watch-checkpoint.sh" --seconds "$CHECKPOINT_SECONDS" \
    >"$home/out.txt" 2>"$home/err.txt" || fail "the checkpoint did not start: $(cat "$home/err.txt")"
  fm_test_hold_wait "$home/checkpoint" || fail "the checkpoint did not exit after its watcher's cleanup"
  expect_code 124 "$FM_TEST_HOLD_STATUS" "checkpoint exit after an unanswered interrupt: $(cat "$home/out.txt" "$home/err.txt")"
  [ -e "$home/cleanup-started" ] || fail "the watcher was killed without its EXIT cleanup after its INT went unanswered"
  assert_path_gone "$home/state/.watch.lock" "KILL cut short the cleanup the follow-up TERM started"
  assert_contains "$(cat "$home/state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "KILL cut short the cleanup the follow-up TERM started before it published downtime"
  assert_bound_quiet_after_reap "$home" "a cleanup the follow-up TERM started"

  rm -f "$home/bound-signals"
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap '' INT TERM
kill -ALRM "$PPID" || exit 1
while :; do sleep 0.1; done
SH
  FM_HOME="$home" FM_WATCHER_CLEANUP_LOCK_BOUND=$grace PERL5LIB="$home" PERL5OPT=-MFmBoundProbe \
    fm_test_hold "$home/checkpoint" "$home/root/bin/fm-watch-checkpoint.sh" --seconds "$CHECKPOINT_SECONDS" \
    >"$home/out.txt" 2>"$home/err.txt" || fail "the held checkpoint did not start: $(cat "$home/err.txt")"
  fm_test_hold_wait "$home/checkpoint" || fail "KILL never ended a watcher whose cleanup never finished"
  expect_code 124 "$FM_TEST_HOLD_STATUS" "checkpoint exit after KILL ended a held cleanup: $(cat "$home/out.txt" "$home/err.txt")"
  awk -v grace="$grace" '$1 == "TERM" { term = $2 } $1 == "KILL" { kill_at = $2 }
    END { exit !(term && kill_at && kill_at - term >= grace) }' "$home/bound-signals" \
    || fail "KILL did not wait the ${grace}s cleanup grace after the follow-up TERM: $(cat "$home/bound-signals")"
  assert_bound_quiet_after_reap "$home" "a cleanup only KILL ended"
  pass "a checkpoint follows an unanswered interrupt with TERM and leaves the cleanup it starts its whole grace"
}

# A stop that reaches the real host runs its cleanup, which ignores any later
# stop signal and bounds every lock wait it makes, so it always finishes: its
# wake grant, branch leases, and host record are not stranded behind a later
# TERM or a live lock holder. The fixture arm, once told to, interrupts the host,
# its parent; the host's cleanup then retires the arm with TERM, and from inside
# that cleanup the arm sends the host the later TERM, recording only a
# delivered one. The host waits for its arm before it exits, so while the arm
# runs, its parent id is the host. A branch lease whose command lock a live
# holder keeps makes the cleanup's lease release wait; that release gives up at
# its bound and leaves the lease, as a crashed host would, for the next
# activation to release.
# shellcheck disable=SC2016 # the fake harness's and arm's scripts expand in their own shells
test_real_host_cleanup_outlasts_a_later_stop_signal() {
  local home root fakebin f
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
  kill -TERM "$PPID" && : > "$FM_HOME/later-term-delivered"
  exit 0' TERM
printf 'watcher: started (fixture arm)\n'
: > "$FM_HOME/arm-ready"
while [ ! -e "$FM_HOME/go" ]; do sleep 0.1; done
kill -INT "$PPID" || exit 1
while :; do sleep 0.1; done
SH
  chmod +x "$root/bin/fm-watch-arm.sh"
  ln -s /bin/bash "$fakebin/codex"
  : > "$home/config/supervision-host"
  FM_HOME="$home" fm_test_hold "$home/harness" "$fakebin/codex" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    status=0
    "$0" --seconds "$1" || status=$?
    printf "%s\n" "$status" > "$FM_HOME/checkpoint.rc"
  ' "$root/bin/fm-watch-checkpoint.sh" "$CHECKPOINT_SECONDS" >"$home/out.txt" 2>"$home/err.txt" \
    || fail "the fake harness did not start: $(cat "$home/err.txt")"
  fm_test_wait_until --while-alive "$FM_TEST_HOLD_PID" -- test -e "$home/arm-ready" \
    || fail "the host never started its arm: $(cat "$home/out.txt" "$home/err.txt")"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-lease.sh" claim demo --actor branch \
    || fail "could not claim the branch lease"
  hold_lock "$home/lease-holder" "$home/state" "$home/state/.fm-lease-command-demo.lock"
  : > "$home/go"
  if ! fm_test_hold_wait "$home/harness"; then
    fm_test_hold_stop "$home/harness" || true
    fm_test_hold_stop "$home/lease-holder" || true
    fail "the interrupted host's checkpoint did not finish: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  [ -e "$home/later-term-delivered" ] || fail "the arm could not deliver the later TERM inside the host's cleanup"
  expect_code 130 "$(cat "$home/checkpoint.rc")" "the interrupted host's checkpoint exit: $(cat "$home/err.txt")"
  assert_absent "$home/state/.supervision-host" "the host's cleanup did not finish and left its record"
  [ -e "$home/state/.lease-demo" ] || fail "the host released a lease whose command lock it never took"
  fm_test_hold_stop "$home/lease-holder" || fail "the lease-lock holder did not outlive the host's cleanup"
  pass "a later stop signal or a held lock cannot keep the real supervision host's cleanup from finishing"
}

test_stop_during_watcher_startup_releases_the_lock
test_stop_after_the_lock_claim_releases_the_lock
test_stop_during_stale_lock_recovery_releases_both_locks
test_stop_after_reclaiming_a_stale_lock_leaves_the_recovery_owed
test_stop_inside_a_lock_alarm_releases_the_lock
test_stop_at_the_cleanup_handover_releases_the_lock
test_stop_before_the_recovery_wake_leaves_it_owed
test_bound_keeps_a_status_its_signal_check_reaped
test_checkpoint_follows_an_unanswered_interrupt_with_terminate
test_real_host_cleanup_outlasts_a_later_stop_signal
