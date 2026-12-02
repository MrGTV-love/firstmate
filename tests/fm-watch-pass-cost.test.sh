#!/usr/bin/env bash
# tests/fm-watch-pass-cost.test.sh - cost of one quiet pass of the watcher.
# tests/fm-supervision-fork-budget.test.sh bounds individual helpers; this file
# bounds one whole quiet pass of a real bin/fm-watch.sh process tree, which is
# what grew again while every helper budget stayed green.
# Scope. This is the watcher's own pass only. A green run says nothing about the
# cost of what it leaves out:
#   - the clock-driven sweeps, pinned off below, and their helpers;
#   - the timed loops that run outside the watcher;
#   - the GitHub accounting owner's own loop. The launcher that a primary
#     watcher runs for it on each pass is counted: the fixture turns accounting
#     back on (tests/lib.sh exports FM_GITHUB_ACCOUNTING=0) and the watcher runs
#     the code of the real "bin/fm-github-accounting.py start" through a gate
#     of the fixture. The gate holds the owner lock of the case's own state
#     directory, so each start finds an owner that already runs and reports
#     it, and it replaces the launcher's process starter with a refusal, so no
#     start can launch an owner;
#   - bash work that starts no process, such as the record scan of each window
#     lookup, which still reads up to every record for each window.
# Where it is enforced. The growth case runs wherever the suite runs. The budget
# case enforces its numbers only on Darwin with bash 3, where they were measured;
# elsewhere, CI's Linux lanes included, it reports the counts and enforces none.
#
# The counter. Each measured watcher runs with:
#   - BASH_ENV naming a file every non-interactive bash in the tree sources. It
#     logs one "B" record for that bash and installs an inherited DEBUG trap that
#     logs one "S <script> <function>" record each time a shell first runs a
#     command at a deeper BASH_SUBSHELL than the shell it was forked from;
#   - a directory first on PATH holding one link per command name that already
#     resolves on PATH, except bash. The link logs "X <name>" and then runs the
#     real command. A bash start is counted by the BASH_ENV counter (its B
#     record); the comment above pass_cost_shims gives the reason.
# The watcher's terminal wait (the exported sleep below) logs "P <pass> <wait>".
# Before it logs, it waits for the detached PR-ready pass and the detached
# accounting launcher that the watcher started to end, so their work is counted
# in the pass that started it and never in the next one. The records between two P lines are then exactly
# one pass and everything it started. The cost of a pass is its S and B records
# plus its X records other than "X bash" (that bash is already a B record).
#
# The unit is counted events, not forks. Checked under /bin/bash 3.2.57 on
# 2026-12-01: $(function), $(external), $(a | b), ( ... ), a background job and
# a function or group in a pipeline each count once per process they start. It
# does not count: the process of a <( ... ) substitution; a bare builtin as one
# side of a pipeline (printf ... | md5); a command run by absolute path or by a
# child that is not bash and does not search PATH; a child started with a
# cleared environment; and bash work that starts no process at all.
# One record needs no knowledge of the clock, so a count does not move with host
# speed, except for the three duties the watcher itself paces by the clock: the
# liveness beacon (one touch each 15 s of pass time), the progress monitor of the
# detached PR-ready pass (one ps per poll of it), and the status size-cap look
# (one each FM_POLL seconds of pass time, pinned here by a long FM_POLL). The
# first two moved a pass by at most 22 events (1602 to 1624 over 10 records,
# counted with the scan that started two processes per record) in the 2026-12-01
# measurements, and a 50 ms delay added to every counted command
# left the count where it was.
#
# The fixture. Each task record is state/<id>.meta (window, kind=ship,
# harness=claude, backend=tmux) with a status log already seen and an idle pane
# already absorbed as provably working, so every pass walks every window and
# wakes nobody.
#
# The control. control/tmux stands in front of the fixture's tmux, which the
# watcher runs for each window in a pass. While <home>/control-on exists it
# first runs one counted command for each task record that sorts before the
# window's own: at least N * (N - 1) / 2 events over N records, the smallest
# rescan a lookup can add. It is a /bin/sh script, which the counter does not
# count, and it ends by becoming the fixture's tmux, so with the file absent it
# adds no event.
# The terminal wait creates that file after the measured pass, so the next pass
# of the same watcher is the control pass, and the growth case requires its own
# check to fail on it.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-pass-cost)

# The watcher's own terminal wait: record the pass and the wait it asked for,
# then wait only FMPC_WAIT, so a long requested wait costs the suite nothing.
# shellcheck disable=SC2329 # Exported to each watcher.
sleep() {
  if [ "${FUNCNAME[1]:-}" = event_wait_or_sleep ] && [ "$BASH_SUBSHELL" -eq 0 ] \
    && [ "${BASHPID:-$$}" = "${WATCHER_PID:-}" ]; then
    # /bin/sleep by its path: the counter does not see it.
    while { [ -n "${PR_READY_RECONCILE_PID:-}" ] && kill -0 "$PR_READY_RECONCILE_PID" 2>/dev/null; } \
      || { [ -n "${GITHUB_ACCOUNTING_PID:-}" ] && kill -0 "$GITHUB_ACCOUNTING_PID" 2>/dev/null; }; do
      /bin/sleep 0.05
    done
    _FMPC_PASS=$((${_FMPC_PASS:-0} + 1))
    printf 'P %s %s\n' "$_FMPC_PASS" "$1" >> "$FMPC_LOG" || exit 1
    printf '%s\n' "$_FMPC_PASS" > "$FMPC_LOG.passes" || exit 1
    [ "$_FMPC_PASS" != "${FMPC_CONTROL_AFTER:-}" ] || : > "$FM_HOME/control-on" || exit 1
    command sleep "${FMPC_WAIT:-$1}"
    return
  fi
  command sleep "$@"
}
export -f sleep

cat > "$TMP_ROOT/counter.env" <<'SH'
[ -n "${FMPC_LOG:-}" ] || return 0
printf 'B %s\n' "${0##*/}" >> "$FMPC_LOG"
set -T
_FMPC_DEPTH=0
trap '[ "$BASH_SUBSHELL" -le "$_FMPC_DEPTH" ] || printf "S %s %s\n" "${0##*/}" "${FUNCNAME[0]:-main}" >> "$FMPC_LOG"; _FMPC_DEPTH=$BASH_SUBSHELL' DEBUG
SH
cat > "$TMP_ROOT/shim-one" <<'SH'
#!/bin/sh
n=${0##*/} d=${0%/*}
printf 'X %s\n' "$n" >> "$FMPC_LOG"
set -f
IFS=:
for p in $PATH; do
  [ "$p" != "$d" ] && [ -f "$p/$n" ] && [ -x "$p/$n" ] || continue
  unset IFS
  exec "$p/$n" "$@"
done
exit 127
SH
chmod +x "$TMP_ROOT/shim-one"

# One link to the shim for every command name that already resolves on <path>, so
# no probe for an absent tool starts to succeed. bash gets no link: the shim is a
# /bin/sh script, and where /bin/sh is dash it drops the exported sleep function on
# the way to the watcher's bash, so the watcher would wait for real and log no
# pass. A bash start is counted by the BASH_ENV counter instead, and pass_costs
# leaves "X bash" records out, so no count depends on that link.
pass_cost_shims() {  # <shimdir> <path>
  mkdir -p "$1"
  python3 - "$1" "$TMP_ROOT/shim-one" "$2" <<'PY'
import os, sys
shim_dir, shim, path = sys.argv[1:4]
for d in path.split(':'):
    try:
        names = os.listdir(d)
    except OSError:
        continue
    for n in names:
        p = os.path.join(d, n)
        if n != 'bash' and os.path.isfile(p) and os.access(p, os.X_OK) and not os.path.lexists(os.path.join(shim_dir, n)):
            os.symlink(shim, os.path.join(shim_dir, n))
PY
}

pass_cost_fixture() {  # <name> <task-records>: prints the case directory
  local dir state n=$2 i=0 id key h
  dir=$(make_case "$1"); state="$dir/state"
  mkdir -p "$dir/config" "$dir/control"
  cat > "$dir/control/tmux" <<'SH'
#!/bin/sh
if [ -e "$FM_HOME/control-on" ]; then
  for a in "$@"; do
    case "$a" in
      *fm-task-*)
        for m in "$FM_STATE_OVERRIDE"/*.meta; do
          m=${m##*/}
          [ "${m%.meta}" \< "task-${a##*fm-task-}" ] || break
          cat /dev/null
        done
        break
        ;;
    esac
  done
fi
exec "$FM_HOME/fakebin/tmux" "$@"
SH
  chmod +x "$dir/control/tmux"
  # The watcher reaches the real launcher only through this gate, which runs the
  # launcher's own code in its own python3 (the one counted start, as the
  # launcher's "#!/usr/bin/env python3" would be) with two things arranged:
  #   - the gate holds the exclusive owner lock of the case's own state
  #     directory, so the launcher finds a running owner, reports it, exits 0
  #     and the pass stays quiet;
  #   - the launcher's one way to start an owner, subprocess.Popen, is replaced
  #     by a refusal. So no launch from this fixture can start an accounting
  #     owner, whatever happens to the lock, the case directory or the test.
  cat > "$dir/control/github-accounting" <<GATE
#!/usr/bin/env python3
import fcntl, os, runpy, subprocess, sys
def refuse(*args, **kwargs):
    raise RuntimeError("fixture: an accounting owner must not start")
subprocess.Popen = refuse
root = os.path.join(os.environ["FM_STATE_OVERRIDE"], "github-accounting")
os.makedirs(root, mode=0o700, exist_ok=True)
lock = os.open(os.path.join(root, "owner.lock"), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
fcntl.flock(lock, fcntl.LOCK_EX)
if os.fstat(lock).st_size == 0:
    os.write(lock, b'{"state": "running"}' + bytes([10]))
launcher = "$ROOT/bin/fm-github-accounting.py"
sys.argv = [launcher] + sys.argv[1:]
runpy.run_path(launcher, run_name="__main__")
GATE
  chmod +x "$dir/control/github-accounting"
  printf 'idle pane\n' > "$dir/pane.txt"
  h=$(hash_text 'idle pane')
  : > "$state/home-summary.json"
  printf '{}\n' > "$state/open-loops.json"
  while [ "$i" -lt "$n" ]; do
    i=$((i + 1)); id=$(printf 'task-%02d' "$i"); key="test_fm-$id"
    fm_write_meta "$state/$id.meta" "window=test:fm-$id" kind=ship harness=claude backend=tmux
    printf 'working: step %s\n' "$i" > "$state/$id.status"
    prime_status_seen "$state" "$state/$id.status"
    printf '%s' "$h" > "$state/.hash-$key"
    printf '2\n' > "$state/.count-$key"
    printf '%s' "$h" > "$state/.stale-$key"
    date +%s > "$state/.stale-since-$key"
  done
  printf '%s\n' "$dir"
}

# The knobs of watch_bg (tests/fm-watch-triage-helpers.sh) plus an isolated home.
# The five long intervals keep the detached sweeps the watcher starts by the
# clock (home summary, open-work ledger, idle reap, account health, listener
# retirement) out of a measured pass: a home-summary refresh that fell due
# during a run added 940 events to one pass over 10 records on 2026-12-01.
# Sets WATCH_PID; the pass log is <dir>/cost.log.
watch_fixture() {  # <dir> <path> [extra env assignments...]
  local dir=$1 path=$2
  shift 2
  : > "$dir/cost.log"
  env PATH="$path" FMPC_LOG="$dir/cost.log" FMPC_WAIT=0.2 \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_GITHUB_ACCOUNTING=1 FM_GITHUB_ACCOUNTING_BIN="$dir/control/github-accounting" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · running' \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 FM_STALE_ESCALATE_SECS=99999999 \
    FM_HOME_SUMMARY_INTERVAL=99999999 FM_OPEN_LOOPS_INTERVAL=99999999 FM_IDLE_REAP_INTERVAL=99999999 \
    FM_TYPESAFE_HEALTH_INTERVAL=99999999 FM_LAVISH_AUTO_RETIRE_INTERVAL=99999999 \
    "$@" "$WATCH" > "$dir/watch.out" 2> "$dir/watch.err" &
  WATCH_PID=$!
}

pass_logged() { grep -q "^P $2 " "$1/cost.log" 2>/dev/null; }  # <dir> <pass>

# Let the watcher finish <pass> passes, stop it, and require that it stayed quiet.
watch_passes() {  # <dir> <pid> <pass>
  local dir=$1 pid=$2 rc=0
  fm_test_wait_until --while-alive "$pid" --progress-file "$dir/cost.log" \
    --cycles "$(($3 + 2))" "$dir/cost.log.passes" -- pass_logged "$dir" "$3" || rc=$?
  kill "$pid" 2>/dev/null || true
  wait_for_exit "$pid" 100 >/dev/null 2>&1 || true
  [ "$rc" -eq 0 ] \
    || fail "the watcher did not complete $3 quiet passes (rc=$rc): $(cat "$dir/watch.out" "$dir/watch.err")"
  [ ! -s "$dir/watch.out" ] || fail "the pass was not quiet, the watcher woke: $(cat "$dir/watch.out")"
  [ ! -s "$dir/state/.wake-queue" ] || fail "the pass was not quiet, a wake was queued"
}

# Counted events of two passes over <task-records>, one per line: the second pass
# (steady; the fixture starts in its steady state) and the third, the control
# pass. With no task record there is no control pass and the second line is 0.
pass_costs() {  # <task-records>
  local n=$1 dir base passes=3 counted="$TMP_ROOT/counted-$1"
  if [ ! -s "$counted" ]; then
    [ "$n" -gt 0 ] || passes=2
    # A fixture that failed must not leave an empty directory name in use below.
    dir=$(pass_cost_fixture "cost-$n" "$n") || return 1
    [ -n "$dir" ] && [ -d "$dir/state" ] || { printf 'not ok - no fixture for %s task records: %s\n' "$n" "$dir" >&2; return 1; }
    base="$dir/control:$dir/fakebin:$PATH"
    pass_cost_shims "$dir/shim" "$base"
    watch_fixture "$dir" "$dir/shim:$base" BASH_ENV="$TMP_ROOT/counter.env" FM_POLL=3600 FMPC_CONTROL_AFTER=2
    watch_passes "$dir" "$WATCH_PID" "$passes"
    awk '
      $1 == "P" { pass = $2; next }
      $1 == "X" && $2 == "bash" { next }
      pass == 1 { steady++ }
      pass == 2 { control++ }
      END { print steady + 0; print control + 0 }' "$dir/cost.log" > "$counted"
  fi
  cat "$counted"
}
# Each fails when the measurement failed or did not print two counts, so a
# caller's "|| exit 1" sees it.
pass_cost() {  # <task-records>
  local out
  out=$(pass_costs "$1") || { printf '%s\n' "$out" >&2; return 1; }
  case "$out" in [0-9]*$'\n'[0-9]*) ;; *) printf 'not ok - no pass counts for %s task records: %s\n' "$1" "$out" >&2; return 1 ;; esac
  printf '%s\n' "${out%%$'\n'*}"
}
control_pass_cost() {  # <task-records>
  local out
  out=$(pass_costs "$1") || { printf '%s\n' "$out" >&2; return 1; }
  case "$out" in [0-9]*$'\n'[0-9]*) ;; *) printf 'not ok - no pass counts for %s task records: %s\n' "$1" "$out" >&2; return 1 ;; esac
  printf '%s\n' "${out##*$'\n'}"
}

# --- growth with the number of task records ----------------------------------

# Over three evenly spaced record counts a cost that grows in step with the
# records has no bend: c40 - 2 * c25 + c10 is 0. One more event for each record
# sorting before each window, N * (N - 1) / 2, bends it by 15 * 15 = 225.
# PASS_COST_BEND is the most a pass may bend. It sits between the two: the clock-
# paced events above move one pass by at most 22, so three passes move the bend
# by at most 88.
# What the limit lets through: a rescan that adds less than one event for each
# two earlier records of each window (a bend under 113), which the 25-record
# budget below bounds only where it is enforced.
# The counts start at 10 because the detached PR-ready pass admits at most 8
# records in one pass, so each record under that count costs a little more.
# Measured 2026-12-01 on the host named below, events per pass with 10, 25 and
# 40 records over 3 runs: 1272 to 1278, 2655 to 2660 and 4034 to 4039, a bend of
# -9 to 6; the control pass of the same runs bent 214 to 227. At commit 93f53b082, where the scan started two
# processes for each record it read, 10, 20 and 40 records cost 1604, 3454 and
# 8956: 185 events for each record from 10 to 20, and 275 from 20 to 40.
PASS_COST_BEND=110
pass_cost_bend() { printf '%s\n' "$(($3 - 2 * $2 + $1))"; }  # <c10> <c25> <c40>
test_pass_cost_grows_no_faster_than_the_task_count() {
  local c10 c25 c40 k10 k25 k40 bend control
  # A failure inside pass_cost ends only its own capture, so each one is checked.
  c10=$(pass_cost 10) || exit 1
  c25=$(pass_cost 25) || exit 1
  c40=$(pass_cost 40) || exit 1
  k10=$(control_pass_cost 10) || exit 1
  k25=$(control_pass_cost 25) || exit 1
  k40=$(control_pass_cost 40) || exit 1
  [ "$c10" -lt "$c25" ] && [ "$c25" -lt "$c40" ] \
    || fail "more task records did not cost more ($c10 events with 10, $c25 with 25, $c40 with 40): the fixture's windows were not walked"
  bend=$(pass_cost_bend "$c10" "$c25" "$c40")
  control=$(pass_cost_bend "$k10" "$k25" "$k40")
  # The control pass adds exactly the rescan, so the check below must reject it;
  # if it does not, the check could not see a rescan in the watcher either.
  [ "$k40" -gt "$c40" ] && [ "$control" -gt "$PASS_COST_BEND" ] \
    || fail "the growth check does not see a rescan: with one event added for each earlier record the passes cost $k10, $k25 and $k40 events (bend $control, limit $PASS_COST_BEND) against $c10, $c25 and $c40 without"
  [ "$bend" -le "$PASS_COST_BEND" ] \
    || fail "a quiet pass costs $c10 events with 10 task records, $c25 with 25 and $c40 with 40: the cost bends upward by $bend, more than $PASS_COST_BEND, so some work is repeated for each record of each window"
  pass "a quiet pass grows in step with its task records ($c10 events with 10, $c25 with 25, $c40 with 40; bend $bend, limit $PASS_COST_BEND; the control pass bends $control)"
}

# --- the absolute cost of one pass -------------------------------------------

# Measured 2026-12-01 on host Mac-Studio (Darwin 27.2.0 arm64, /bin/bash 3.2.57,
# load average 40 to 50), with the record scan that starts no process: 312 to
# 321 events per pass with no task record (24 passes over 4 runs; 20 of them
# read 312, two 313 and two 321) and 2655 to 2660 with 25 (3 runs).
# The empty-pass budget is the largest reading, 321, plus 15%: its spread is the
# clock-paced events above, which are a fixed number of events and so a larger
# share of a small pass. The 25-record budget is 2660 plus 10%, rounded down.
# The unit depends on the bash and on the platform's tools, so the budgets hold
# only where they were measured; elsewhere this case reports the counts.
# With the real accounting launcher counted (1 run): 316 with no task record,
# 2657 with 25; the budgets were left where they were.
PASS_COST_BUDGET_0=369
PASS_COST_BUDGET_25=2920
test_pass_cost_stays_within_its_budget() {
  local c0 c25
  c0=$(pass_cost 0) || exit 1
  c25=$(pass_cost 25) || exit 1
  if [ "$(uname -s)" != Darwin ] || [ "${BASH_VERSINFO[0]}" != 3 ]; then
    pass "skipped the pass budgets, recorded only for Darwin with bash 3 ($c0 events with no task record, $c25 with 25)"
    return 0
  fi
  [ "$c0" -le "$PASS_COST_BUDGET_0" ] \
    || fail "a quiet pass over no task record costs $c0 events; the budget is $PASS_COST_BUDGET_0"
  [ "$c25" -le "$PASS_COST_BUDGET_25" ] \
    || fail "a quiet pass over 25 task records costs $c25 events; the budget is $PASS_COST_BUDGET_25"
  pass "a quiet pass costs $c0 events with no task record (budget $PASS_COST_BUDGET_0) and $c25 with 25 (budget $PASS_COST_BUDGET_25)"
}

fm_test_only

test_pass_cost_grows_no_faster_than_the_task_count
test_pass_cost_stays_within_its_budget
