#!/usr/bin/env bash
# tests/fm-watch-pass-cost.test.sh - whole-pass cost and pacing of the watcher.
# tests/fm-supervision-fork-budget.test.sh bounds individual helpers; this file
# bounds one whole quiet pass of a real bin/fm-watch.sh process tree, which is
# what grew again while every helper budget stayed green.
#
# The counter. Each measured watcher runs with:
#   - BASH_ENV naming a file every non-interactive bash in the tree sources. It
#     logs one "B" record for that bash and installs an inherited DEBUG trap that
#     logs one "S <script> <function>" record each time a shell first runs a
#     command at a deeper BASH_SUBSHELL than the shell it was forked from;
#   - a directory first on PATH holding one link per command name that already
#     resolves on PATH. The link logs "X <name>" and then runs the real command.
# The watcher's terminal wait (the exported sleep below) logs "P <pass> <wait>",
# so the records between two P lines are exactly one pass. The cost of a pass is
# its S and B records plus its X records other than "X bash" (that bash is
# already a B record).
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
# first two moved a pass by at most 22 events (1602 to 1624 over 10 records) in
# the 2026-12-01 measurements, and a 50 ms delay added to every counted command
# left the count where it was.
#
# The fixture. Each task record is state/<id>.meta (window, kind=ship,
# harness=claude, backend=tmux) with a status log already seen and an idle pane
# already absorbed as provably working, so every pass walks every window and
# wakes nobody.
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
    _FMPC_PASS=$((${_FMPC_PASS:-0} + 1))
    printf 'P %s %s\n' "$_FMPC_PASS" "$1" >> "$FMPC_LOG" || exit 1
    printf '%s\n' "$_FMPC_PASS" > "$FMPC_LOG.passes" || exit 1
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
# no probe for an absent tool starts to succeed.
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
        if os.path.isfile(p) and os.access(p, os.X_OK) and not os.path.lexists(os.path.join(shim_dir, n)):
            os.symlink(shim, os.path.join(shim_dir, n))
PY
}

pass_cost_fixture() {  # <name> <task-records>: prints the case directory
  local dir state n=$2 i=0 id key h
  dir=$(make_case "$1"); state="$dir/state"
  mkdir -p "$dir/config"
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

# Counted events of one steady pass over <task-records>: the second pass, between
# the first and the second terminal wait. The fixture starts in its steady state.
pass_cost() {  # <task-records>
  local n=$1 dir base counted="$TMP_ROOT/counted-$1"
  if [ ! -s "$counted" ]; then
    dir=$(pass_cost_fixture "cost-$n" "$n")
    base="$dir/fakebin:$PATH"
    pass_cost_shims "$dir/shim" "$base"
    watch_fixture "$dir" "$dir/shim:$base" BASH_ENV="$TMP_ROOT/counter.env" FM_POLL=3600
    watch_passes "$dir" "$WATCH_PID" 2
    awk '
      $1 == "P" { on = ($2 == 1); next }
      on && !($1 == "X" && $2 == "bash") { n++ }
      END { print n + 0 }' "$dir/cost.log" > "$counted"
  fi
  cat "$counted"
}

# The wait the watcher asked for at the end of <pass>.
requested_wait() {  # <dir> <pass>
  awk -v p="$2" '$1 == "P" && $2 == p { print $3; exit }' "$1/cost.log"
}

# --- growth with the number of task records ----------------------------------

# Four times the records may cost four times the per-record work, plus 15% for
# the clock-paced events above. A lookup that rescans every record for every
# window costs 16 times once the rescans dominate.
# The pair is 5 and 20 records, not 10 and 40, because one pass over 40 took more
# than 200 s on the measuring host. It still tells the two shapes apart. Measured
# 2026-12-01 on the host named below, events per pass with 0, 5 and 20 records:
#   commit 93f53b082, each window lookup rescanning every record: 312, 887 to
#     889, 3454 to 3459, so 20 records cost (3454 - 312) / (887 - 312) = 5.46
#     times what 5 cost, above 4.6;
#   with the per-pass window index: 312, 797 to 798, 2192, so
#     (2192 - 312) / (798 - 312) = 3.87 times, below 4.6.
# With the index the same host read 1272 to 1276 events with 10 records and 4033
# with 40.
test_pass_cost_grows_no_faster_than_the_task_count() {
  local c0 c5 c20
  # A failure inside pass_cost ends only its own capture, so each one is checked.
  c0=$(pass_cost 0) || exit 1
  c5=$(pass_cost 5) || exit 1
  c20=$(pass_cost 20) || exit 1
  [ "$c5" -gt "$c0" ] || fail "5 task records cost no more than none ($c5 against $c0): the fixture's windows were not walked"
  [ "$(((c20 - c0) * 10))" -le "$(((c5 - c0) * 46))" ] \
    || fail "a quiet pass costs $c0 events with no task record, $c5 with 5 and $c20 with 20: 20 records cost $((c20 - c0)) over the empty pass, more than 4.6 times the $((c5 - c0)) that 5 cost"
  pass "a quiet pass grows no faster than its task records ($c0 events with none, $c5 with 5, $c20 with 20)"
}

# --- the absolute cost of one pass -------------------------------------------

# Measured 2026-12-01 on host Mac-Studio (Darwin 27.2.0 arm64, /bin/bash 3.2.57,
# load average 40 to 50), with the per-pass window index: 312 to 321 events per
# pass with no task record (24 passes over 4 runs; 20 of them read 312, two 313
# and two 321) and 2192 with 20 (3 passes of one run). Before the index the same
# host read 3453 to 3459 with 20, of which 1260 were fm_backend_meta_for_window
# rescanning the records for each window.
# The empty-pass budget is the largest reading, 321, plus 15%: its spread is the
# clock-paced events above, which are a fixed number of events and so a larger
# share of a small pass. The 20-record budget is 2192 plus 10%.
# The unit depends on the bash and on the platform's tools, so the budgets hold
# only where they were measured; elsewhere this case reports the counts.
PASS_COST_BUDGET_0=369
PASS_COST_BUDGET_20=2411
test_pass_cost_stays_within_its_budget() {
  local c0 c20
  c0=$(pass_cost 0) || exit 1
  c20=$(pass_cost 20) || exit 1
  if [ "$(uname -s)" != Darwin ] || [ "${BASH_VERSINFO[0]}" != 3 ]; then
    pass "skipped the pass budgets, recorded only for Darwin with bash 3 ($c0 events with no task record, $c20 with 20)"
    return 0
  fi
  [ "$c0" -le "$PASS_COST_BUDGET_0" ] \
    || fail "a quiet pass over no task record costs $c0 events; the budget is $PASS_COST_BUDGET_0"
  [ "$c20" -le "$PASS_COST_BUDGET_20" ] \
    || fail "a quiet pass over 20 task records costs $c20 events; the budget is $PASS_COST_BUDGET_20"
  pass "a quiet pass costs $c0 events with no task record (budget $PASS_COST_BUDGET_0) and $c20 with 20 (budget $PASS_COST_BUDGET_20)"
}

# --- pacing ------------------------------------------------------------------

# After a pass that took T seconds the watcher asks for a wait of at least 3 T,
# and after a fast pass it asks for FM_POLL. A slow pass is made here by a pane
# read that really takes 2 s, so T is at least 2 on any host and the wait must be
# at least 6. The fast half uses a poll of 600 s, which no pass of an empty home
# reaches a third of.
test_wait_after_a_slow_pass_is_three_times_the_pass() {
  local dir fast slow pass
  dir=$(pass_cost_fixture pace-fast 0)
  watch_fixture "$dir" "$dir/fakebin:$PATH" FM_POLL=600
  watch_passes "$dir" "$WATCH_PID" 3
  for pass in 2 3; do
    fast=$(requested_wait "$dir" "$pass")
    [ "$fast" = 600 ] || fail "after a fast pass the watcher asked for a wait of ${fast}s; FM_POLL is 600"
  done

  dir=$(pass_cost_fixture pace-slow 1)
  mkdir -p "$dir/slowbin"
  cat > "$dir/slowbin/tmux" <<SH
#!/bin/sh
if [ "\${1:-}" = capture-pane ]; then
  /bin/sleep 2
  echo slept >> "$dir/slow-reads"
fi
exec "$dir/fakebin/tmux" "\$@"
SH
  chmod +x "$dir/slowbin/tmux"
  watch_fixture "$dir" "$dir/slowbin:$dir/fakebin:$PATH" FM_POLL=1
  watch_passes "$dir" "$WATCH_PID" 3
  # Each of the three passes must really have paid the 2 s read, or the waits
  # below say nothing about a slow pass.
  slow=$(wc -l < "$dir/slow-reads" 2>/dev/null | tr -d ' ')
  [ "${slow:-0}" -ge 3 ] \
    || fail "the fixture's 2s pane read ran ${slow:-0} times in three passes; the passes were not slow"
  for pass in 2 3; do
    slow=$(requested_wait "$dir" "$pass")
    awk -v w="$slow" 'BEGIN { exit !(w + 0 >= 6) }' \
      || fail "after a pass that took at least 2s the watcher asked for a wait of ${slow}s; three times the pass is at least 6s"
  done
  pass "the watcher waits FM_POLL after a fast pass and at least three times a slow pass (${slow}s after 2s)"
}

fm_test_only

test_pass_cost_grows_no_faster_than_the_task_count
test_pass_cost_stays_within_its_budget
test_wait_after_a_slow_pass_is_three_times_the_pass
