#!/usr/bin/env bash
# tests/wake-helpers.sh - shared fixtures and mocks for the wake-queue,
# watcher/lock, and supervise-daemon suites. The fake tmux surfaces here encode
# watcher/daemon/composer behavior, so they live here rather than in the generic
# tests/lib.sh. Generic reporters/assertions come from lib.sh, pulled in below.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# fm-wake-drain.sh now calls fm-guard.sh to assert watcher liveness on every
# drain. fm-guard.sh's first check warns when the firstmate PRIMARY checkout
# (FM_ROOT) sits on a feature branch; with no override FM_ROOT resolves to the
# test runner's own checkout, which during validation is on a feature branch, so
# each drain would emit a spurious worktree-tangle banner. Point the tangle check
# at a fresh non-git dir to keep it inert across these suites - the same trick the
# direct fm-guard.sh tests use. A per-call FM_ROOT_OVERRIDE still wins where a
# suite sets its own (e.g. the watcher-lock guard-banner cases).
if [ -z "${FM_ROOT_OVERRIDE:-}" ]; then
  FM_ROOT_OVERRIDE="$(fm_test_tmproot fm-wake-tangle-root)"
  export FM_ROOT_OVERRIDE
fi

# Wedge-alarm notifier recorder (safety seam). The away-mode wedge alarm fires a
# real OS-level desktop notification by default. Point its FM_WEDGE_ALARM_EXEC
# seam at a recorder for every
# daemon/wake suite, so no test - present or future - can post a real macOS,
# herdr, or command: notification: it is impossible to forget, because sourcing this harness
# installs it. The recorder is an on-disk script (a real daemon a test spawns
# inherits the path and records too). It logs "<channel>\t<summary>" to
# $FM_WEDGE_ALARM_LOG, which a test sets to its own file to assert on; unset means
# /dev/null. FM_WEDGE_ALARM_FAIL=<channel> makes the recorder exit non-zero for
# that channel, to exercise graceful degradation. Suites that do not source this
# harness still cannot fire a real notification: the daemon defaults the seam to
# "discard" whenever it is sourced (its library-mode guard).
_fm_wedge_rec_dir=$(fm_test_tmproot fm-wedge-rec)
cat > "$_fm_wedge_rec_dir/rec" <<'REC'
#!/usr/bin/env bash
printf '%s\t%s\n' "${1:-}" "${2:-}" >> "${FM_WEDGE_ALARM_LOG:-/dev/null}"
case " ${FM_WEDGE_ALARM_FAIL:-} " in *" ${1:-} "*) exit 1 ;; esac
exit 0
REC
chmod +x "$_fm_wedge_rec_dir/rec"
export FM_WEDGE_ALARM_EXEC="$_fm_wedge_rec_dir/rec"

# append_wake <state> <kind> <key> <payload>: append a wake record to the durable
# queue in a subshell scoped to <state>, using the production wake library.
append_wake() {
  local state=$1 kind=$2 key=$3 payload=$4 lib="$ROOT/bin/fm-wake-lib.sh"
  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1"
    fm_wake_append "$2" "$3" "$4"
  ' _ "$lib" "$kind" "$key" "$payload"
}

make_case() {
  local name=$1 dir fakebin
  dir="$TMP_ROOT/$name"
  fakebin="$dir/fakebin"
  mkdir -p "$dir/state" "$fakebin"
  fm_test_track_watcher_state "$dir/state"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "list-windows" ]; then
  if [ -n "${FM_FAKE_TMUX_WINDOWS:-}" ]; then
    printf '%s\n' "$FM_FAKE_TMUX_WINDOWS"
  elif [ -n "${FM_FAKE_TMUX_WINDOW:-}" ]; then
    printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"
  fi
  exit 0
fi
if [ "${1:-}" = "capture-pane" ]; then
  if [ -n "${FM_FAKE_TMUX_CAPTURE_COUNT_FILE:-}" ]; then
    _capture_count=$(cat "$FM_FAKE_TMUX_CAPTURE_COUNT_FILE" 2>/dev/null || echo 0)
    printf '%s\n' "$((_capture_count + 1))" > "$FM_FAKE_TMUX_CAPTURE_COUNT_FILE"
    if [ -n "${FM_FAKE_TMUX_CAPTURE_FAIL_AFTER:-}" ] \
      && [ "$_capture_count" -ge "$FM_FAKE_TMUX_CAPTURE_FAIL_AFTER" ]; then
      exit 1
    fi
  fi
  if [ -n "${FM_FAKE_TMUX_FORBIDDEN_TARGET:-}" ]; then
    _prev=
    for _arg in "$@"; do
      if [ "$_prev" = -t ] && [ "$_arg" = "$FM_FAKE_TMUX_FORBIDDEN_TARGET" ]; then
        exit 1
      fi
      _prev=$_arg
    done
  fi
  if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ]; then
    cat "$FM_FAKE_TMUX_CAPTURE"
  fi
  exit 0
fi
if [ "${1:-}" = "display-message" ]; then
  case "$*" in
    *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_CURRENT_COMMAND:-}"; exit 0 ;;
  esac
fi
exit 1
SH
  chmod +x "$fakebin/tmux"
  make_fake_crew_state "$fakebin" >/dev/null
  printf '%s\n' "$dir"
}

# Install a hermetic fake fm-crew-state.sh into <fakebin> and echo its path. The
# watcher's absorb-only-when-provably-working triage calls this (via
# FM_CREW_STATE_BIN) to read a crew's current state on no-verb signal and stale
# paths; the fake returns a canned "state: <s> · source: <src> · <detail>"
# verdict line so a test can fix the provably-working decision without a real
# worktree or no-mistakes.
# A per-id override FM_FAKE_CREW_STATE_<sanitized-id> wins; otherwise the shared
# FM_FAKE_CREW_STATE; otherwise an unknown verdict (NOT provably working), the
# safe default so a test that forgets to set one surfaces rather than absorbs.
# Exporting FM_FAKE_CREW_STATE_LOG appends one line per call, so a test that
# asserts how many current-state reads a path spends - the reads are the costly
# half of watcher triage - can count them instead of inferring them.
make_fake_crew_state() {  # <fakebin>
  local fakebin=$1
  cat > "$fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
set -u
id=${1:-}
[ -z "${FM_FAKE_CREW_STATE_LOG:-}" ] || printf '%s\n' "$id" >> "$FM_FAKE_CREW_STATE_LOG"
key=$(printf '%s' "$id" | tr -c 'A-Za-z0-9' '_')
var="FM_FAKE_CREW_STATE_$key"
val=${!var:-${FM_FAKE_CREW_STATE:-}}
printf '%s\n' "${val:-state: unknown · source: none · fake default}"
exit 0
SH
  chmod +x "$fakebin/fm-crew-state.sh"
  printf '%s\n' "$fakebin/fm-crew-state.sh"
}

# Prime <file>'s .seen-* marker to its CURRENT signature through the production
# signature owner (bin/fm-wake-lib.sh), so a test can declare "everything in
# this file was already surfaced or deliberately absorbed" before exercising
# the next wake, self-announced append, or annotation decision.
prime_status_seen() {  # <state> <file>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    fm_wake_status_mark_current "$2" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$1" "$2"
}

# Print the generation from a recovery marker token of any status/kind.
recovery_marker_generation() {  # <marker-file>
  sed -n 's/^[^:]*:[^:]*:\(.*\)$/\1/p' "$1"
}

# Acknowledge a drain from its captured stderr (the WAKE_ACK_REQUIRED line).
ack_drain_err() {  # <state> <stderr-file>
  local state=$1 err=$2 sequence generation
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" \
    --ack-through "$sequence" --recovery-generation "$generation"
}

make_supercase() {
  local name=$1 dir fakebin
  dir="$TMP_ROOT/$name"
  fakebin="$dir/fakebin"
  mkdir -p "$dir/state" "$fakebin"
  fm_test_track_watcher_state "$dir/state"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  display-message)
    [ "${FM_FAKE_TMUX_PANE_ALIVE:-1}" = "1" ] || exit 1
    _print=0
    # Return cursor_y when the format asks for it (pane_input_pending).
    for _a in "$@"; do
      case "$_a" in *cursor_y*) printf '%s\n' "${FM_FAKE_TMUX_CURSOR_Y:-0}"; exit 0 ;; esac
      [ "$_a" = "-p" ] && _print=1
    done
    [ "$_print" = 1 ] && printf 'fakepane\n'
    exit 0 ;;
  list-windows)
    [ "${FM_FAKE_TMUX_PANE_ALIVE:-1}" = "1" ] || exit 0
    [ -n "${FM_FAKE_TMUX_WINDOW:-}" ] || exit 0
    case "$*" in
      *'#{session_name}:#{window_name}'*) printf '%s\n' "$FM_FAKE_TMUX_WINDOW" ;;
      *) printf '%s\n' "$FM_FAKE_TMUX_WINDOW" | while IFS= read -r window; do
           printf '%s\n' "${window#*:}"
         done ;;
    esac
    exit 0 ;;
  list-panes)
    [ "${FM_FAKE_TMUX_PANE_ALIVE:-1}" = "1" ] || exit 0
    printf '0\n'
    exit 0 ;;
  capture-pane)
    # Honor a single-line band capture (-S N -E M, both non-negative) for the
    # composer reader's non-bordered compatibility fallback; otherwise (e.g. its
    # structural full-pane scan or fm_pane_is_busy's "-S -40" tail) return the whole capture. -e is accepted and
    # ignored: this fake emits plain text, which the dim-stripper passes through.
    _S=""; _E=""; shift
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -S) _S="${2:-}"; shift 2; continue ;;
        -E) _E="${2:-}"; shift 2; continue ;;
        *) shift ;;
      esac
    done
    [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] || exit 0
    if [ -n "$_S" ] && [ -n "$_E" ]; then
      case "$_S$_E" in
        *[!0-9]*) cat "$FM_FAKE_TMUX_CAPTURE" 2>/dev/null ;;
        *) sed -n "$((_S + 1)),$((_E + 1))p" "$FM_FAKE_TMUX_CAPTURE" 2>/dev/null ;;
      esac
    else
      cat "$FM_FAKE_TMUX_CAPTURE" 2>/dev/null
    fi
    exit 0 ;;
  send-keys)
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -l) shift; [ "$#" -gt 0 ] && {
          printf '%s\n' "$1" >> "${FM_FAKE_TMUX_SENT:-/dev/null}"
          # Reflect sent text into capture so pane_input_pending sees it as
          # pending input (text in the composer).
          [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] && printf '%s\n' "$1" >> "$FM_FAKE_TMUX_CAPTURE"
        } ;;
        Enter)
          # Optionally swallow Enter (file-based flag) to test the retry path.
          if [ -n "${FM_FAKE_TMUX_SWALLOW_FILE:-}" ] && [ -f "$FM_FAKE_TMUX_SWALLOW_FILE" ]; then
            rm -f "$FM_FAKE_TMUX_SWALLOW_FILE"
          else
            printf '[ENTER]\n' >> "${FM_FAKE_TMUX_SENT:-/dev/null}"
            # Enter submits: clear the last line (the typed text) from the
            # capture, simulating the composer being cleared on submit.
            if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] && [ -s "$FM_FAKE_TMUX_CAPTURE" ]; then
              _tmp=$(mktemp 2>/dev/null) || _tmp="${FM_FAKE_TMUX_CAPTURE}.tmp"
              sed '$d' "$FM_FAKE_TMUX_CAPTURE" > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$FM_FAKE_TMUX_CAPTURE"
              rm -f "$_tmp" 2>/dev/null
            fi
          fi
          ;;
      esac
      shift
    done
    exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$dir"
}

make_bordered_case() {
  local name=$1 dir fakebin
  dir="$TMP_ROOT/$name"; fakebin="$dir/fakebin"
  mkdir -p "$dir/state" "$fakebin"
  fm_test_track_watcher_state "$dir/state"
  printf '╭─────╮\n│ >   │\n╰─────╯\n' > "$dir/composer"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
COMPOSER="${FM_FAKE_COMPOSER:?FM_FAKE_COMPOSER unset}"
write_composer() {
  text=$1
  width=$((${#text} + 4))
  border=
  i=0
  while [ "$i" -lt "$width" ]; do
    border="${border}─"
    i=$((i + 1))
  done
  printf '╭%s╮\n│ > %s │\n╰%s╯\n' "$border" "$text" "$border" > "$COMPOSER"
}
case "${1:-}" in
  display-message)
    print=0
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    for a in "$@"; do [ "$a" = "-p" ] && print=1; done
    [ "$print" = 1 ] && printf 'fakepane\n'
    exit 0 ;;
  capture-pane) cat "$COMPOSER" 2>/dev/null; exit 0 ;;
  list-windows) printf 'win\n'; exit 0 ;;
  list-panes) printf '0\n'; exit 0 ;;
  send-keys)
    shift
    text=""; is_enter=0; lit=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -t) shift ;;
        -l) lit=1 ;;
        Enter) is_enter=1 ;;
        *) [ "$lit" = 1 ] && text="$1" ;;
      esac
      shift
    done
    if [ "$is_enter" = 1 ]; then
      if [ -n "${FM_FAKE_SWALLOW:-}" ] && [ -f "$FM_FAKE_SWALLOW" ]; then
        [ "${FM_FAKE_PERSIST_SWALLOW:-0}" = 1 ] || rm -f "$FM_FAKE_SWALLOW"
      else
        [ -n "${FM_FAKE_SENT:-}" ] && printf '[ENTER]\n' >> "$FM_FAKE_SENT"
        write_composer ""
      fi
    elif [ "$lit" = 1 ]; then
      [ "${FM_FAKE_SEND_FAIL:-0}" = 1 ] && exit 1
      # FM_FAKE_SEND_MAX_BYTES models a transport ceiling on one literal send.
      if [ -n "${FM_FAKE_SEND_MAX_BYTES:-}" ] \
        && [ "$(printf '%s' "$text" | LC_ALL=C wc -c | tr -d ' ')" -gt "$FM_FAKE_SEND_MAX_BYTES" ]; then
        echo "command too long" >&2
        exit 1
      fi
      [ -n "${FM_FAKE_SENT:-}" ] && printf '%s\n' "$text" >> "$FM_FAKE_SENT"
      write_composer "$text"
    fi
    exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$dir"
}

# Only pass a process owned by this test. A deadline must also bound cleanup:
# TERM can be ignored or remain pending on a stopped child, so never follow it
# with an unbounded wait. Keep process evidence before the final owned-PID kill.
wait_for_exit() {
  local pid=$1 limit=${2:-50} i=0
  while [ "$i" -lt "$limit" ]; do
    if ! is_live_non_zombie "$pid"; then
      wait "$pid"
      return "$?"
    fi
    sleep 0.1
    i=$((i + 1))
  done
  printf 'wait_for_exit: owned pid %s exceeded %s polls; sending TERM\n' "$pid" "$limit" >&2
  ps -p "$pid" -o pid= -o ppid= -o stat= -o command= >&2 2>/dev/null || true
  kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ "$i" -lt 20 ] && is_live_non_zombie "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  if is_live_non_zombie "$pid"; then
    printf 'wait_for_exit: owned pid %s survived TERM; sending KILL\n' "$pid" >&2
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  return 124
}

is_live_non_zombie() {
  local pid=$1 stat
  kill -0 "$pid" 2>/dev/null || return 1
  stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
  case "$stat" in
    Z*) return 1 ;;
  esac
  return 0
}

# Publish every watcher this suite starts directly, its completed poll cycles (each
# terminal event_wait_or_sleep wait in bin/fm-watch.sh), the watcher's own unit of
# work, to watch_polls_file. A wait for something the poll loop should produce
# passes that file to fm_test_wait_until --cycles, so a watcher that keeps polling
# without the outcome fails after a few cycles instead of hanging the suite.
count_watch_polls() {
  unset _FM_TEST_POLL_OWNER _FM_TEST_POLL_COUNT
  # shellcheck disable=SC2329,SC2153 # Exported to each watcher; STATE is the watcher's own.
  sleep() {
    local completed
    if [ "${FUNCNAME[1]:-}" = event_wait_or_sleep ] \
      && [ "$BASH_SUBSHELL" -eq 0 ] \
      && [ "${BASHPID:-$$}" = "${WATCHER_PID:-}" ]; then
      if [ "${_FM_TEST_POLL_OWNER:-}" != "$WATCHER_PID" ]; then
        _FM_TEST_POLL_OWNER=$WATCHER_PID
        _FM_TEST_POLL_COUNT=0
      fi
      _FM_TEST_POLL_COUNT=$((_FM_TEST_POLL_COUNT + 1))
      completed="$STATE/.test-poll-completed-$WATCHER_PID"
      if ! printf '%s\n' "$_FM_TEST_POLL_COUNT" > "$completed.tmp" \
        || ! mv -f "$completed.tmp" "$completed"; then
        exit 1
      fi
    fi
    command sleep "$@"
  }
  export -f sleep
}

watch_polls_file() {  # <state> <watcher-pid>
  printf '%s/.test-poll-completed-%s\n' "$1" "$2"
}

# Return a watcher fixture to a clean cycle boundary. A watcher stopped mid-cycle
# leaves its resumable-cycle markers behind (.prelude-progress, .prelude-deferred)
# and may leave its downtime marker, so the next watcher launched against the
# same state resumes past the steps the test means to drive and exits on a
# recovery wake instead. Call this before every direct launch that must run the
# whole cycle, and only while no watcher owns the state.
clear_watcher_cycle() {  # <state>
  rm -rf -- "$1/.prelude-progress" "$1/.prelude-deferred" "$1/.watcher-down"
  if [ -e "$1/supervision.sqlite" ]; then
    fm_test_kv_del "$1" prelude_progress >/dev/null 2>&1 || true
    fm_test_kv_del "$1" prelude_deferred >/dev/null 2>&1 || true
    fm_test_recovery_clear "$1" >/dev/null 2>&1 || true
  fi
}

# Stop one directly launched watcher, then clear its cycle markers once it is
# gone. <signal> defaults to TERM; a fixture that must not wait on the watcher's
# own shutdown passes KILL and also clears the singleton lock the dead watcher
# left.
stop_watcher_and_clear_cycle() {  # <pid> <state> [signal] [poll-limit]
  local pid=$1 state=$2 sig=${3:-TERM} limit=${4:-600}
  if is_live_non_zombie "$pid"; then
    kill "-$sig" "$pid" 2>/dev/null || true
  fi
  wait_for_exit "$pid" "$limit" || true
  if ! is_live_non_zombie "$pid"; then
    [ "$sig" != KILL ] || rm -rf -- "$state/.watch.lock"
    clear_watcher_cycle "$state"
  fi
}

hash_text() {
  if command -v md5 >/dev/null 2>&1; then
    printf '%s' "$1" | md5 -q
  else
    printf '%s' "$1" | md5sum | cut -d' ' -f1
  fi
}

dead_pid() {
  local p=999999
  while kill -0 "$p" 2>/dev/null; do
    p=$((p + 1))
  done
  printf '%s\n' "$p"
}

fm_test_sql_exec() {  # <state> <python-snippet> [args...]
  local state=$1 code=$2
  shift 2
  "$FM_TEST_REAL_PYTHON3" -c "
import os, sqlite3, sys
sys.path.insert(0, os.path.dirname(sys.argv[1]))
from fm_supervision_store import SupervisionStore
s = sys.argv[2]
args = sys.argv[3:]
$code
" "$ROOT/bin/fm_supervision_store.py" "$state" "$@"
}

fm_test_esc_text() {  # <state>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" 'rows = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT item FROM away_escalations ORDER BY id ASC").fetchall(), default=[]); (print("\n".join(str(r[0]) for r in rows)) if rows else None)'
}

fm_test_esc_count() {  # <state>
  local out
  out=$(fm_test_esc_text "$1")
  [ -n "$out" ] || { printf '0\n'; return 0; }
  printf '%s\n' "$out" | wc -l | tr -d ' '
}

fm_test_esc_has() {  # <state> <substring>
  fm_test_esc_text "$1" | grep -F -- "$2" >/dev/null
}

fm_test_esc_grep_c() {  # <state> <substring>
  local c
  c=$(fm_test_esc_text "$1" | grep -cF -- "$2") || true
  printf '%s\n' "${c:-0}"
}

fm_test_esc_clear() {  # <state>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM away_escalations"))'
}

fm_test_esc_age() {  # <state> <seconds-ago>
  fm_test_sql_exec "$1" '
import time
ts = int(time.time()) - int(args[0])
SupervisionStore(s)._with_tx(lambda c: c.execute("UPDATE away_escalations SET created_at = ?", (ts,)))
' "$2"
}

fm_test_esc_trigger() {  # <state> on|off
  fm_test_sql_exec "$1" '
def _fn(c):
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_esc")
  if args[0] == "on":
    c.execute("CREATE TRIGGER _fm_test_block_esc BEFORE INSERT ON away_escalations BEGIN SELECT RAISE(ABORT, '\''simulated escalation failure'\''); END")
SupervisionStore(s)._with_tx(_fn)
' "$2"
}

fm_test_kv_block_insert() {  # <state> <key> on|off
  fm_test_sql_exec "$1" '
k, mode = args[0], args[1]
k_sql = k.replace("'\''", "'\'''\''")
def _fn(c):
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_kv_ins")
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_kv_upd")
  if mode == "on":
    c.execute(f"CREATE TRIGGER _fm_test_block_kv_ins BEFORE INSERT ON supervision_kv WHEN NEW.key = '\''{k_sql}'\'' BEGIN SELECT RAISE(ABORT, '\''simulated kv failure'\''); END")
    c.execute(f"CREATE TRIGGER _fm_test_block_kv_upd BEFORE UPDATE ON supervision_kv WHEN NEW.key = '\''{k_sql}'\'' BEGIN SELECT RAISE(ABORT, '\''simulated kv failure'\''); END")
SupervisionStore(s)._with_tx(_fn)
' "$2" "$3"
}

fm_test_daemon_seen_clear() {  # <state> <task>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("UPDATE status_cursors SET daemon_seen_offset=0, daemon_reported_sig='\'''\'' WHERE task_id=?", (args[0],)))' "$2"
}

fm_test_daemon_note_has() {  # <state> <note-id>
  [ -e "$1/supervision.sqlite" ] || return 1
  fm_test_sql_exec "$1" 'sys.exit(0 if SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT 1 FROM away_note_seen WHERE note_id=?", (args[0],)).fetchone() is not None, default=False) else 1)' "$2"
}

fm_test_away_timer_get() {  # <state> <task_key> <stale_since|paused_since|pause_until_due>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
col = args[1]
assert col in ("stale_since", "paused_since", "pause_until_due")
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute(f"SELECT {col} FROM away_daemon_timers WHERE task_key=?", (args[0],)).fetchone(), default=None)
if r and r[0] is not None: print(r[0])
' "$2" "$3"
}

fm_test_away_timer_set() {  # <state> <task_key> <stale_since|paused_since|pause_until_due> <epoch-or-empty>
  fm_test_sql_exec "$1" '
tk, col, raw = args[0], args[1], args[2]
val = int(raw) if raw != "" else None
def _fn(c):
  r = c.execute("SELECT stale_since, paused_since, pause_until_due FROM away_daemon_timers WHERE task_key=?", (tk,)).fetchone()
  vals = {"stale_since": r[0] if r else None, "paused_since": r[1] if r else None, "pause_until_due": r[2] if r else None}
  vals[col] = val
  c.execute("INSERT OR REPLACE INTO away_daemon_timers(task_key, stale_since, paused_since, pause_until_due) VALUES(?, ?, ?, ?)", (tk, vals["stale_since"], vals["paused_since"], vals["pause_until_due"]))
SupervisionStore(s)._with_tx(_fn)
' "$2" "$3" "$4"
}

fm_test_window_timer_get() {  # <state> <window_key> <col>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
col = args[1]
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute(f"SELECT {col} FROM window_timers WHERE window_key=?", (args[0],)).fetchone(), default=None)
if r and r[0] is not None: print(r[0])
' "$2" "$3"
}

fm_test_window_timer_set() {  # <state> <window_key> <task_id> <json>
  fm_test_store "$1" timers window-mark "$2" "$3" "$4" >/dev/null
}

fm_test_window_timer_set_paused() {  # <state> <window_key> <task_id> <flag>
  fm_test_window_timer_set "$1" "$2" "$3" "{\"paused_flag\":$4}"
}

fm_test_kv_has() {  # <state> <key>
  [ -n "$(fm_test_kv_get "$1" "$2")" ]
}

fm_test_watch_install_wake_wait_python3() {  # <fakebin>
  cat > "$1/python3" <<SH
#!/bin/sh
case " \$* " in
  *" wake append "*)
    [ -z "\${FM_STATE_OVERRIDE:-}" ] || : > "\$FM_STATE_OVERRIDE/.test-wake-append-wait-\$PPID"
    if [ -n "\${FM_STATE_OVERRIDE:-}" ] && [ -e "\$FM_STATE_OVERRIDE/.test-fail-seq-append" ]; then
      exit 1
    fi
    _w_dead=0
    while [ -n "\${FM_STATE_OVERRIDE:-}" ] && [ -e "\$FM_STATE_OVERRIDE/.test-hold-wake-append" ]; do
      [ "\$_w_dead" -lt 2400 ] || exit 1
      sleep 0.05
      _w_dead=\$((_w_dead + 1))
    done
    ;;
esac
exec "$FM_TEST_REAL_PYTHON3" "\$@"
SH
  chmod +x "$1/python3"
}

fm_test_overdue_backdate() {  # <state> <seconds>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("UPDATE away_overdue_forwarded SET seen_at = seen_at - ?", (int(args[0]),)))' "$2"
}

fm_test_sm_get() {  # <state> <task_id> <col>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
col = args[1]
assert col in ("progress_at", "progress_row_key", "rung_row_key", "stalled_row_key", "acked_receipts_json")
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute(f"SELECT {col} FROM secondmate_stall_monitors WHERE task_id=?", (args[0],)).fetchone(), default=None)
if r and r[0] is not None: print(r[0])
' "$2" "$3"
}

fm_test_sm_set() {  # <state> <task_id> <progress_at> <progress_key> <rung_key> <stalled_key> [acked_json]
  fm_test_sql_exec "$1" '
tid, pa, pk, rk, sk, ack = args[0], (int(args[1]) if args[1] != "" else None), (args[2] or None), (args[3] or None), (args[4] or None), args[5]
SupervisionStore(s)._with_tx(lambda c: c.execute("INSERT OR REPLACE INTO secondmate_stall_monitors(task_id, progress_at, progress_row_key, rung_row_key, stalled_row_key, acked_receipts_json) VALUES(?, ?, ?, ?, ?, ?)", (tid, pa, pk, rk, sk, ack)))
' "$2" "$3" "$4" "$5" "$6" "${7:-[]}"
}

fm_test_sm_has_receipt() {  # <state> <task_id> <receipt>
  [ -e "$1/supervision.sqlite" ] || return 1
  fm_test_sql_exec "$1" '
import json
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT acked_receipts_json FROM secondmate_stall_monitors WHERE task_id=?", (args[0],)).fetchone(), default=None)
vals = json.loads(r[0]) if r and r[0] else []
sys.exit(0 if args[1] in vals else 1)
' "$2" "$3"
}

fm_test_sm_trigger() {  # <state> on|off
  fm_test_sql_exec "$1" '
def _fn(c):
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_sm_ins")
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_sm_upd")
  if args[0] == "on":
    c.execute("CREATE TRIGGER _fm_test_block_sm_ins BEFORE INSERT ON secondmate_stall_monitors BEGIN SELECT RAISE(ABORT, '\''simulated secondmate monitor failure'\''); END")
    c.execute("CREATE TRIGGER _fm_test_block_sm_upd BEFORE UPDATE ON secondmate_stall_monitors BEGIN SELECT RAISE(ABORT, '\''simulated secondmate monitor failure'\''); END")
SupervisionStore(s)._with_tx(_fn)
' "$2"
}

fm_test_kv_copy() {  # <src_state> <dst_state> <key>
  fm_test_sql_exec "$1" '
dst, k = args[0], args[1]
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT value_text, updated_at FROM supervision_kv WHERE key=?", (k,)).fetchone(), default=None)
if r:
  SupervisionStore(dst)._with_tx(lambda c: c.execute("INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES(?, ?, ?)", (k, r[0], int(r[1]))))
else:
  if os.path.exists(os.path.join(dst, "supervision.sqlite")):
    SupervisionStore(dst)._with_tx(lambda c: c.execute("DELETE FROM supervision_kv WHERE key=?", (k,)))
' "$2" "$3"
}

fm_test_cursor_get() {  # <state> <task_id> <col>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
col = args[1]
assert col in ("file_ident", "presentation_offset", "backstop_offset", "fold_version", "fold_offset", "open_decisions_json", "wait_identity_json", "watcher_seen_offset", "watcher_reported_sig", "hb_surfaced_offset", "hb_reported_sig", "daemon_seen_offset", "daemon_reported_sig")
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute(f"SELECT {col} FROM status_cursors WHERE task_id=?", (args[0],)).fetchone(), default=None)
if r and r[0] is not None: print(r[0])
' "$2" "$3"
}

fm_test_cursor_clear() {  # <state> <task_id>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM status_cursors WHERE task_id=?", (args[0],)))' "$2"
}

fm_test_window_timer_clear() {  # <state> [window_key]
  [ -e "$1/supervision.sqlite" ] || return 0
  if [ -n "${2:-}" ]; then
    fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM window_timers WHERE window_key=?", (args[0],)))' "$2"
  else
    fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM window_timers"))'
  fi
}

fm_test_window_timer_trigger() {  # <state> on|off
  fm_test_sql_exec "$1" '
def _fn(c):
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_wt_ins")
  c.execute("DROP TRIGGER IF EXISTS _fm_test_block_wt_upd")
  if args[0] == "on":
    c.execute("CREATE TRIGGER _fm_test_block_wt_ins BEFORE INSERT ON window_timers BEGIN SELECT RAISE(ABORT, '\''simulated window timer failure'\''); END")
    c.execute("CREATE TRIGGER _fm_test_block_wt_upd BEFORE UPDATE ON window_timers BEGIN SELECT RAISE(ABORT, '\''simulated window timer failure'\''); END")
SupervisionStore(s)._with_tx(_fn)
' "$2"
}

fm_test_autoarm_epoch_set() {  # <state> <epoch> <pid> <outcome> <updated_at> [identity]
  fm_test_sql_exec "$1" '
import json
rec = {"epoch": int(args[0]), "owner_pid": int(args[1]), "outcome": args[2], "updated_at": int(args[3]), "identity": args[4], "session_pid": "", "recovery_generation": ""}
SupervisionStore(s)._with_tx(lambda c: c.execute("INSERT OR REPLACE INTO supervision_kv(key, value_text, updated_at) VALUES('\''claude_autoarm_epoch'\'', ?, ?)", (json.dumps(rec), int(args[3]))))
' "$2" "$3" "$4" "$5" "${6:-}"
}

fm_test_sm_clear() {  # <state> [task_id]
  [ -e "$1/supervision.sqlite" ] || return 0
  if [ -n "${2:-}" ]; then
    fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM secondmate_stall_monitors WHERE task_id=?", (args[0],)))' "$2"
  else
    fm_test_sql_exec "$1" 'SupervisionStore(s)._with_tx(lambda c: c.execute("DELETE FROM secondmate_stall_monitors"))'
  fi
}

fm_test_sm_progress_get() {  # <state> <task_id> -> "<progress_at>\t<progress_row_key>"
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT progress_at, progress_row_key FROM secondmate_stall_monitors WHERE task_id=?", (args[0],)).fetchone(), default=None)
if r and r[0] is not None and r[1]: print(f"{r[0]}\t{r[1]}")
' "$2"
}

fm_test_sm_progress_set() {  # <state> <task_id> <progress_at> <progress_row_key>
  fm_test_sm_set "$1" "$2" "$3" "$4" "" "" "[]"
}

fm_test_branch_grant_present() {  # <state>
  [ -e "$1/supervision.sqlite" ] || return 1
  fm_test_sql_exec "$1" '
n = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT COUNT(*) FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0], default=0)
sys.exit(0 if int(n) > 0 else 1)
'
}

fm_test_branch_owner_present() {  # <state>
  [ -e "$1/supervision.sqlite" ] || return 1
  fm_test_sql_exec "$1" '
r = SupervisionStore(s, readonly=True)._with_ro(lambda c: c.execute("SELECT branch_pid FROM actor_state WHERE id=1").fetchone(), default=None)
sys.exit(0 if (r is not None and r[0] is not None) else 1)
'
}

fm_test_wake_insert_raw() {  # <state> <epoch> <seq> <kind> <key> <payload>
  fm_test_sql_exec "$1" '
ep, sq, kd, ky, pl = args[0], args[1], args[2], args[3], args[4]
def _fn(c):
  c.execute("PRAGMA ignore_check_constraints = ON")
  c.execute("INSERT INTO wake_queue(epoch, seq, kind, wake_key, payload) VALUES(?, ?, ?, ?, ?)", (ep, sq, kd, ky, pl))
SupervisionStore(s)._with_tx(_fn)
' "$2" "$3" "$4" "$5" "$6"
}

fm_test_wake_seq_rows() {  # <state> <seq>
  [ -e "$1/supervision.sqlite" ] || return 0
  fm_test_sql_exec "$1" '
rows = SupervisionStore(s, readonly=True)._with_ro(lambda c: [f"{r[0]}\t{r[1]}\t{r[2]}\t{r[3]}\t{r[4]}" for r in c.execute("SELECT epoch, seq, kind, wake_key, payload FROM wake_queue WHERE seq=? ORDER BY seq ASC", (int(args[0]),))], default=[])
for r in rows: print(r)
' "$2"
}

fm_test_sqlite_hold_lock() {  # <state> <ready_file> <release_file> [timeout_secs]
  fm_test_sql_exec "$1" '
import time
SupervisionStore(s)._with_tx(lambda c: None)
conn = __import__("sqlite3").connect(os.path.join(s, "supervision.sqlite"), isolation_level=None, timeout=30.0)
conn.execute("BEGIN EXCLUSIVE")
open(args[0], "w").close()
deadline = time.monotonic() + float(args[2])
while not os.path.exists(args[1]) and time.monotonic() < deadline:
  time.sleep(0.05)
conn.execute("ROLLBACK")
conn.close()
' "$2" "$3" "${4:-30}"
}
