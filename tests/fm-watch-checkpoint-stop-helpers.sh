#!/usr/bin/env bash
# Shared prologue and fixtures for the checkpoint stop suites:
# tests/fm-watch-checkpoint-stop.test.sh, where the stop lands in the watcher,
# and tests/fm-watch-checkpoint-bound.test.sh, the checkpoint bound's own
# signals and timing. Each suite sets TMP_ROOT before it makes a home.
# shellcheck disable=SC2034 # Shared names are read by the sourcing suites.
set -u
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"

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

# A hold keeps the watcher where it stands until the stop's INT, sent to the
# watcher's process group, ends it, or until this test shell is gone; it never
# ends on a timer, so a stop that comes late still lands inside the held window.
# A hold runs in the watcher's group, either as a command the watcher waits for
# or inside a trap of the watcher's own shell.
export FM_TEST_HOLD_SHELL=$$

# A copy of the checkpoint whose watcher is the fixture <home>/root/bin/fm-watch.sh.
make_fixture_root() {  # <home>
  mkdir -p "$1/root/bin"
  cp "$CHECKPOINT" "$1/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$1/root/bin/fm-supervision-engine-lib.sh"
}
