#!/usr/bin/env bash
# How a bounded checkpoint's stop reaches its watcher: wherever the stop lands,
# the watcher closes like an ordinary watcher and releases state/.watch.lock.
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
  local home state holder checkpoint_pid watcher_pid
  home=$(make_home startup-stop)
  state="$home/state"
  printf 'check\nspilled\ncheck: spilled before startup\n' > "$state/.wake-spill.1"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 1
    exec sleep 300
  ' _ "$ROOT/bin/fm-wake-lib.sh" &
  holder=$!
  fm_test_wait_until --while-alive "$holder" -- test -s "$state/.wake-queue.lock/pid" \
    || fail "the queue-lock holder did not take the lock"
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$CHECKPOINT" --seconds 30 >"$home/out.txt" 2>"$home/err.txt" &
  checkpoint_pid=$!
  if ! fm_test_wait_until --while-alive "$checkpoint_pid" -- watcher_waits_for_queue_lock_in_startup "$state"; then
    kill -KILL -- "-$checkpoint_pid" "$holder" 2>/dev/null || true
    fail "the watcher never waited for the queue lock in startup: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  [ ! -e "$state/.last-watcher-beat" ] || fail "the watcher left startup before the stop"
  watcher_pid=$(cat "$state/.watch.lock/pid")
  # A harness cancels the checkpoint's own group; its bound, in a group of its
  # own, sees the checkpoint go and stops the watcher.
  kill -TERM -- "-$checkpoint_pid" || fail "could not signal the checkpoint's process group"
  wait "$checkpoint_pid" 2>/dev/null || true
  fm_test_wait_until --while-alive "$watcher_pid" -- test ! -e "$state/.watch.lock/pid" || true
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_absent "$state/.watch.lock/pid" "a watcher stopped during startup kept its lock"
  assert_contains "$(cat "$state/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped during startup did not publish its downtime for the next arm"
  pass "a watcher stopped during startup releases its lock and publishes its downtime"
}

# Starts a real checkpoint, waits until <reached> succeeds, then cancels the
# checkpoint's own group and waits for its watcher to release or exit.
stop_checkpoint_at() {  # <home> <reached-command...>
  local home=$1 checkpoint_pid watcher_pid
  shift
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$CHECKPOINT" --seconds 30 >"$home/out.txt" 2>"$home/err.txt" &
  checkpoint_pid=$!
  if ! fm_test_wait_until --while-alive "$checkpoint_pid" -- "$@"; then
    kill -KILL -- "-$checkpoint_pid" 2>/dev/null || true
    fail "the watcher never reached the stop point: $(cat "$home/out.txt" "$home/err.txt")"
  fi
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  kill -TERM -- "-$checkpoint_pid" || fail "could not signal the checkpoint's process group"
  wait "$checkpoint_pid" 2>/dev/null || true
  fm_test_wait_until --while-alive "$watcher_pid" -- process_gone "$watcher_pid" || true
  process_gone "$watcher_pid" || fail "the stopped watcher did not exit"
}

process_gone() {  # <pid>
  ! kill -0 "$1" 2>/dev/null
}

assert_stopped_cleanly() {  # <state> <window>
  assert_absent "$1/.watch.lock" "a watcher stopped $2 kept its lock"
  assert_absent "$1/.watch.lock.steal" "a watcher stopped $2 kept the steal marker"
  assert_contains "$(cat "$1/.watcher-down" 2>/dev/null)" "pending:downtime:" \
    "a watcher stopped $2 did not publish its downtime"
}

# Holds the watcher inside fm_lock_try_acquire, after fm_lock_claim recorded its
# pid in state/.watch.lock: the next external step there is the monitor
# receipt's mktemp.
stop_inside_acquisition() {  # <home> <steal-present:0|1>
  local home=$1 fakebin="$1/fakebin" real_mktemp
  real_mktemp=$(command -v mktemp) || fail "could not locate mktemp"
  mkdir -p "$fakebin"
  cat > "$fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  */.lock-monitor.hold.*)
    lock="\$FM_HOME/state/.watch.lock"
    if [ ! -e "\$FM_HOME/reached" ] && [ -s "\$lock/pid" ] && [ "\$(cat "\$lock/pid")" != 999999999 ]; then
      steal=0
      [ ! -L "\$lock.steal" ] || steal=1
      if [ "\$steal" = $2 ]; then
        : > "\$FM_HOME/reached"
        exec sleep 300
      fi
    fi
    ;;
esac
exec "$real_mktemp" "\$@"
SH
  chmod +x "$fakebin/mktemp"
  PATH="$fakebin:$PATH" stop_checkpoint_at "$home" test -e "$home/reached"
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

# Bash startup file for the checkpoint's shells that holds the watcher right
# after it swaps in watcher_cleanup, before its next top-level step.
write_handover_hold() {  # <file>
  cat > "$1" <<'SH'
trap 'case "$0:$BASH_COMMAND" in */fm-watch.sh:watcher_stop_signals) : > "$FM_HOME/reached"; sleep 300 ;; esac' DEBUG
SH
}

test_stop_at_the_cleanup_handover_releases_the_lock() {
  local home
  home=$(make_home handover-stop)
  write_handover_hold "$home/hold.sh"
  BASH_ENV="$home/hold.sh" stop_checkpoint_at "$home" test -e "$home/reached"
  assert_stopped_cleanly "$home/state" "at the cleanup handover"
  pass "a watcher stopped at the cleanup handover releases its lock and publishes its downtime"
}

# A live holder keeps .watcher-down.lock past the cleanup bound: the stopped
# watcher still releases its lock, and the next watcher publishes the downtime.
test_stop_with_a_busy_downtime_lock_defers_the_publication() {
  local home state holder status
  home=$(make_home busy-marker)
  state="$home/state"
  write_handover_hold "$home/hold.sh"
  # The holder takes the lock only once the watcher is past its own startup use.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    until [ -e "$3" ]; do [ -d "${3%/*}" ] || exit 1; sleep 0.05; done
    fm_lock_acquire_wait "$2" || exit 1
    : > "$4"
    exec sleep 300
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down.lock" "$home/reached" "$home/held" &
  holder=$!
  BASH_ENV="$home/hold.sh" stop_checkpoint_at "$home" test -e "$home/held"
  assert_absent "$state/.watch.lock" "a watcher facing a busy downtime lock kept its lock"
  kill -0 "$holder" 2>/dev/null || fail "the downtime lock was not held for the whole cleanup"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 30 >"$home/next-out.txt" 2>"$home/next-err.txt" || status=$?
  expect_code 0 "$status" "the next checkpoint: $(cat "$home/next-out.txt" "$home/next-err.txt")"
  [ "$(grep -c 'watcher-downtime' "$state/.wake-queue")" -eq 1 ] \
    || fail "the deferred downtime was not published exactly once"
  set -- "$state"/.wake-spill.[0-9]*
  [ ! -e "$1" ] || fail "the deferred publication was not consumed"
  pass "a busy downtime lock defers a stopped watcher's publication to the next watcher, once"
}

# Bash can lose a watcher's INT trap (watcher_stop_signals in bin/fm-watch.sh).
# The checkpoint therefore follows its deadline INT with a native TERM to the
# watcher, so the watcher's EXIT cleanup runs instead of waiting for KILL. The
# fixture's INT trap stands in for a lost one: it consumes the INT and keeps going.
test_checkpoint_follows_an_unanswered_interrupt_with_terminate() {
  local home status
  home=$(make_home lost-interrupt)
  mkdir -p "$home/root/bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap ':' INT
trap 'printf "cleaned\n" > "$FM_HOME/cleanup-ran"' EXIT
printf '%s\n' "$$" > "$FM_HOME/watcher.pid"
while :; do sleep 0.1; done
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  status=0
  FM_HOME="$home" "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "checkpoint exit after an unanswered interrupt"
  [ -s "$home/watcher.pid" ] || fail "the fixture watcher did not start"
  [ -e "$home/cleanup-ran" ] \
    || fail "the watcher was killed without its EXIT cleanup after its INT went unanswered"
  ! kill -0 "$(cat "$home/watcher.pid")" 2>/dev/null || fail "the fixture watcher outlived its checkpoint"
  pass "a checkpoint follows an unanswered interrupt with TERM so the watcher's EXIT cleanup runs"
}

test_stop_during_watcher_startup_releases_the_lock
test_stop_after_the_lock_claim_releases_the_lock
test_stop_during_stale_lock_recovery_releases_both_locks
test_stop_at_the_cleanup_handover_releases_the_lock
test_stop_with_a_busy_downtime_lock_defers_the_publication
test_checkpoint_follows_an_unanswered_interrupt_with_terminate
