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
test_checkpoint_follows_an_unanswered_interrupt_with_terminate
