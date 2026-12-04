# shellcheck shell=bash
# BASH_ENV file for the spawn cases that need a controlled clock (tests/fm-spawn-pool-base-freshen.test.sh).
# It is a static file so a helper-level case can load the same seam and prove it fires (tests/fm-spawn-slot-move.test.sh).
# Variables: FM_TEST_TICK_SECONDS, FM_TEST_MKDIR_JUMP(_PATH), FM_TEST_JUMP_AT_ACCEPT, FM_TEST_JUMP_AT_SCAN, and
# FM_TEST_JUMP_MARK (a file created whenever a jump fires, so a case can assert the seam ran).
__fm_clock_simulated=0
sleep() {
  if [ "${1:-}" = 1 ] && [ -n "${FM_TEST_TICK_SECONDS:-}" ]; then
    SECONDS=$((SECONDS + FM_TEST_TICK_SECONDS))
  fi
  # A simulated clock moves only by the whole seconds the spawn sleeps, so every bounded wait still ends.
  case "$__fm_clock_simulated:${1:-}" in 1:[0-9]|1:[0-9][0-9]) SECONDS=$((SECONDS + $1)) ;; esac
  command sleep "$@"
}
# The spawn creates its task data folder while it records a skipped copy, between two gets. A jump there spends the
# bound after one copy was accepted and before the next get is typed.
mkdir() {
  if [ -n "${FM_TEST_MKDIR_JUMP_PATH:-}" ] && [ "${2:-}" = "$FM_TEST_MKDIR_JUMP_PATH" ]; then
    SECONDS=$((SECONDS + ${FM_TEST_MKDIR_JUMP:-0}))
  fi
  command mkdir "$@"
}
# A jump to <spawn start> + <offset> replaces the wall clock with a simulated one.
# Assigning the special SECONDS only sets its origin, so a wall-clock second that turns before the bound is read would
# add one: a scan that ends at 1799 would then read as 1800 whenever the host is slow.
# Unsetting SECONDS removes its special meaning, so from the jump on it holds exactly the simulated time.
__fm_clock_jump_to() { # <offset from SPAWN_ACQUIRE_T0>
  local now=$((SPAWN_ACQUIRE_T0 + $1))
  unset SECONDS
  SECONDS=$now
  __fm_clock_simulated=1
  : > "${FM_TEST_JUMP_MARK:-/dev/null}"
}
# A clock jump at the moment a copy is about to be accepted: the spawn's own DEBUG hook sets SECONDS to
# <spawn start> + FM_TEST_JUMP_AT_ACCEPT on the second pass over the line that reads the accepted copy's real path
# (the pass that would accept it). Nothing in the spawn is changed to make this possible.
__fm_accept_seen=0
__fm_clock_jump() {
  # shellcheck disable=SC2016 # BASH_COMMAND is matched against the literal text of the spawn's command.
  case "$BASH_COMMAND" in
    'p_real=$(real_path_or_raw "$p")')
      __fm_accept_seen=$((__fm_accept_seen + 1))
      if [ -n "${FM_TEST_JUMP_AT_ACCEPT:-}" ] && [ "$__fm_accept_seen" = 2 ] && [ -n "${SPAWN_ACQUIRE_T0:-}" ]; then
        __fm_clock_jump_to "$FM_TEST_JUMP_AT_ACCEPT"
      fi ;;
    # The custody scan that runs before every get: a jump here is time spent in the scan, between the two bound reads.
    # BASH_COMMAND holds the simple command being run, never the "cmd || exit 1" list around it, so the pattern is the
    # command alone. The DEBUG trap runs before the command: this is the custody scan between the two bound reads.
    'fm_task_copy_pool_slots_hold_no_current_copy "$PROJ_ABS" "$STATE"')
      if [ -n "${FM_TEST_JUMP_AT_SCAN:-}" ] && [ -n "${SPAWN_ACQUIRE_T0:-}" ]; then
        __fm_clock_jump_to "$FM_TEST_JUMP_AT_SCAN"
      fi ;;
  esac
  return 0
}
if [ -n "${FM_TEST_JUMP_AT_ACCEPT:-}" ] || [ -n "${FM_TEST_JUMP_AT_SCAN:-}" ]; then
  set -T
  trap '__fm_clock_jump' DEBUG
fi
