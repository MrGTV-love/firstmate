#!/usr/bin/env bash
# fm-keeper.sh - one OS-scheduled tick of this home's keeper, the out-of-session
# owner of the open-work clock. bin/fm-keeper-install.sh schedules one tick per
# home (a launchd StartInterval job or a systemd user timer); docs/watchdog.md
# owns the operator contract and this header owns the order of one tick.
#
# It exists because a clock driven by Main's watcher stops with the watcher:
# Main dead, waiting at a prompt, or held in a long turn leaves the ledger
# unrefreshed and nothing pings. The scheduler runs this tick regardless.
#
# Usage: fm-keeper.sh [--help]
#
# One tick, under this home's keeper lock (state/.keeper.lock):
#   1. Stamps state/.keeper-beat with "interval=<seconds>" from
#      FM_KEEPER_INTERVAL_SECS, which the installer bakes into the job. The
#      watcher reads it: a ledger older than three intervals is its
#      open-loop-ledger-stale wake: stopped, stalled, or failing step 2.
#   2. Refreshes the open-work ledger: bin/fm-open-loops.sh --heartbeat
#      publishes state/open-loops.json. The watcher only surfaces it.
#   3. Runs the supervision check, bin/fm-watchdog-check.sh.
#   4. Runs one landing step, bin/fm-landing-loop.py step, when the first line
#      of config/landing-loop is "on".
# A tick that finds the lock held by a live tick exits 0 and runs nothing, so
# overlapping ticks never refresh twice; a dead holder's lock is reclaimed.
# The watchdog and landing steps are bounded by FM_KEEPER_STEP_SECS (default
# 600). The ledger refresh enforces its own per-source no-progress bound, so a
# stalled source degrades and the rest publishes; a fixed outer deadline would
# cut the whole refresh first. A failing step
# never skips the next one.
#
# Exit 0: every step succeeded, another tick holds the lock, or the home has no
# state directory. Exit 1: a step failed or the lock could not be taken.
# Exit 2: usage.
# State: state/.keeper.lock, state/.keeper-beat, and state/.keeper.log
# (bounded). Step output goes to the log; nothing outside this home is touched.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  '') ;;
  --help|-h) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

# Sourcing the wake library creates its state directory, so a home that is
# gone (an unmounted volume, a removed lab) must be refused before that.
if [ ! -d "${FM_STATE_OVERRIDE:-$FM_HOME/state}" ]; then
  echo "keeper: idle - no state directory at ${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  exit 0
fi

export FM_HOME FM_ROOT
export FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
STATE=$FM_STATE_OVERRIDE
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LOG="$STATE/.keeper.log"
LOCKDIR="$STATE/.keeper.lock"
REFRESH_LOCKDIR="$STATE/.keeper-refresh.lock"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

positive_int() {  # <value> -> the value when it is a positive integer, else nothing
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$((10#$1))" -gt 0 ] || return 1
  printf '%s\n' "$((10#$1))"
}

# measured: value=600 date=2026-12-04 host=Mac-Studio margin=6x (ticks over a 50-task lab home at load average 48-58: the slowest step was a 91 s watchdog recovery attempt, its 90 s verify window included; each ledger refresh took 33-38 s)
STEP_SECS=$(positive_int "${FM_KEEPER_STEP_SECS:-}") || STEP_SECS=600

log() {
  local size
  printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" >> "$LOG" 2>/dev/null || return 0
  size=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "${size:-0}" -ge 262144 ]; then
    tail -n 500 "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv -f "$LOG.tmp.$$" "$LOG" 2>/dev/null
    rm -f "$LOG.tmp.$$" 2>/dev/null
  fi
  return 0
}

FAILED=
STOP=0
step() {  # <name> <command...>; stdout and stderr go to the log
  local name=$1 rc=0 started=$SECONDS
  shift
  [ "$STOP" -eq 0 ] || return 0
  fm_run_timed "$STEP_SECS" "$@" >> "$LOG" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    log "$name: ok ($((SECONDS - started))s)"
  else
    log "$name: failed (exit $rc, $((SECONDS - started))s)"
    FAILED="${FAILED:+$FAILED, }$name"
  fi
}

# The refresh runs as its own process, which takes the refresh lock and then
# becomes the collector by exec, so the lock lives exactly as long as the
# collector: nothing the keeper does or loses can release it early.
refresh() {
  local child rc=0 started=$SECONDS
  [ "$STOP" -eq 0 ] || return 0
  (
    fm_lock_try_acquire "$REFRESH_LOCKDIR" identity || exit 75
    # shellcheck disable=SC2016 # The inner sh expands its own positional parameter.
    exec sh -c 'exec "$1" --heartbeat > /dev/null' _ "$SCRIPT_DIR/fm-open-loops.sh"
  ) < /dev/null 2>> "$LOG" &
  child=$!
  if [ "${FM_KEEPER_DETACH_REFRESH:-}" = 1 ]; then
    log "open-loops: started detached"
    return 0
  fi
  [ "$STOP" -eq 0 ] || kill -TERM "$child" 2>/dev/null
  wait "$child" || rc=$?
  if [ "$rc" -gt 128 ] && [ "$STOP" -eq 1 ]; then
    kill -TERM "$child" 2>/dev/null
    wait "$child" || rc=$?
  fi
  case "$rc" in
    0) log "open-loops: ok ($((SECONDS - started))s)" ;;
    75) log "open-loops: skipped (a refresh is still running)" ;;
    *)
      log "open-loops: failed (exit $rc, $((SECONDS - started))s)"
      FAILED="${FAILED:+$FAILED, }open-loops"
      ;;
  esac
}

landing_enabled() {
  local line=
  [ -f "$CONFIG/landing-loop" ] || return 1
  IFS= read -r line < "$CONFIG/landing-loop" || [ -n "$line" ] || return 1
  [ "$(printf '%s' "$line" | tr -d '[:space:]')" = on ]
}

keeper_tick() {
  local interval
  if interval=$(positive_int "${FM_KEEPER_INTERVAL_SECS:-}"); then
    printf 'interval=%s\n' "$interval" > "$STATE/.keeper-beat.tmp.$$" \
      && mv -f "$STATE/.keeper-beat.tmp.$$" "$STATE/.keeper-beat"
  else
    : > "$STATE/.keeper-beat"
  fi
  rm -f "$STATE/.keeper-beat.tmp.$$" 2>/dev/null
  step watchdog "$SCRIPT_DIR/fm-watchdog-check.sh"
  if landing_enabled; then
    step landing python3 "$SCRIPT_DIR/fm-landing-loop.py" step
  fi
  release_tick_lock
  refresh
  if [ -n "$FAILED" ]; then
    echo "keeper: tick finished with failed steps: $FAILED (see $LOG)"
    return 1
  fi
  echo "keeper: tick ok"
}

HOLD_TICK=0
release_tick_lock() {
  [ "$HOLD_TICK" -eq 1 ] || return 0
  HOLD_TICK=0
  fm_lock_release "$LOCKDIR"
}
on_signal() { STOP=1; }

trap on_signal TERM INT
trap release_tick_lock EXIT
if ! fm_lock_try_acquire "$LOCKDIR" identity; then
  if [ "${FM_LOCK_BUSY:-0}" = 1 ]; then
    echo "keeper: another tick is running"
    exit 0
  fi
  echo "keeper: could not take $LOCKDIR" >&2
  exit 1
fi
HOLD_TICK=1
keeper_tick
