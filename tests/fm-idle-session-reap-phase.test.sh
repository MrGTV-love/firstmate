#!/usr/bin/env bash
# tests/fm-idle-session-reap-phase.test.sh - bin/fm-idle-session-reap.sh's
# cleanup decision read from the task's phase (bin/fm-crew-state.sh --phase).
#
# Drives the real sweep script against fixture homes with the recording
# teardown stand-in from tests/fm-idle-session-reap-helpers.sh, and asserts
# which finished workers the phase lets go on toward teardown and which it
# parks or reports.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_HOME

TMP_ROOT=$(fm_test_tmproot fm-idle-session-reap-phase)
# shellcheck source=tests/fm-idle-session-reap-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-idle-session-reap-helpers.sh"

# Cleanup asks the task's phase (bin/fm-crew-state.sh --phase): a finished
# worker whose current head was rejected, or whose grade is blocked on
# firstmate, still has work owed and is never offered to teardown, while an
# accepted head whose PR merged is finished.
test_a_graded_head_decides_whether_finished_work_is_reaped() {
  local home out id head=0123456789abcdef0123456789abcdef01234567
  home=$(make_home graded)
  PR=https://github.com/acme/widget/pull/41
  for id in graded-reject graded-blocked graded-accept; do
    mk_task "$home" "$id" ship idle "done [at=$OLD]: PR $PR checks green" -- "pr=$PR" "pr_head=$head"
    merge_marker "$home" "$id" acme/widget 41
  done
  printf '{"task":"graded-reject","round":1,"head":"%s","overall":"reject","blocked_owner":null}\n' "$head" \
    > "$home/state/graded-reject.verdict.json"
  printf '{"task":"graded-blocked","round":1,"head":"%s","overall":"blocked","blocked_owner":"firstmate"}\n' "$head" \
    > "$home/state/graded-blocked.verdict.json"
  printf '{"task":"graded-accept","round":1,"head":"%s","overall":"accept","blocked_owner":null}\n' "$head" \
    > "$home/state/graded-accept.verdict.json"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" graded-reject idle-unreported "a rejected head is owed a fix, not a teardown"
  expect_class "$out" graded-blocked idle-unreported "a grade blocked on firstmate is not finished work"
  expect_class "$out" graded-accept reap "an accepted head whose PR merged is finished"
  pass "the graded phase of the current head decides whether finished work is reaped"
}

# A worker that declared an undated wait after its accepted PR merged is still
# waiting on something, so it is parked with its reason, never reaped.
test_a_declared_wait_after_a_merged_accept_is_parked() {
  local home out id verb head=0123456789abcdef0123456789abcdef01234567
  home=$(make_home merged-wait)
  PR=https://github.com/acme/widget/pull/41
  for verb in paused captain-held; do
    id="merged-$verb"
    mk_task "$home" "$id" ship idle "done [at=$OLD]: PR $PR checks green" "$verb [at=$OLD]: waiting on deploy" \
      -- "pr=$PR" "pr_head=$head"
    merge_marker "$home" "$id" acme/widget 41
    printf '{"task":"%s","round":1,"head":"%s","overall":"accept","blocked_owner":null}\n' "$id" "$head" \
      > "$home/state/$id.verdict.json"
  done
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  for verb in paused captain-held; do
    expect_class "$out" "merged-$verb" parked "an undated $verb wait outranks a merged accept"
    [ "$(row_detail "$out" "merged-$verb")" = "$verb: waiting on deploy" ] \
      || fail "the parked merged-$verb row lost its reason: $out"
  done
  : > "$STUB_LOG"
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  assert_present "$home/state/merged-paused.meta" "the paused worker stays"
  assert_present "$home/state/merged-captain-held.meta" "the captain-held worker stays"
  [ "$(calls)" = 0 ] || fail "a waiting worker was offered to teardown: $(cat "$STUB_LOG")"
  pass "a declared wait after a merged accept is parked with its reason"
}

# A worker that declared an undated wait while its accepted PR waits to land
# is still waiting on something, so it is parked with its reason, not read as
# finished work awaiting a merge.
test_a_declared_wait_before_an_accepted_pr_lands_is_parked() {
  local home out id=landing-paused head=0123456789abcdef0123456789abcdef01234567
  home=$(make_home landing-wait)
  PR=https://github.com/acme/widget/pull/41
  mk_task "$home" "$id" ship idle "done [at=$OLD]: PR $PR checks green" "paused [at=$OLD]: waiting on deploy" \
    -- "pr=$PR" "pr_head=$head"
  printf '{"task":"%s","round":1,"head":"%s","overall":"accept","blocked_owner":null}\n' "$id" "$head" \
    > "$home/state/$id.verdict.json"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" "$id" parked "an undated pause outranks an accepted, unmerged PR"
  [ "$(row_detail "$out" "$id")" = "paused: waiting on deploy" ] \
    || fail "the parked $id row lost its reason: $out"
  pass "a declared wait before an accepted PR lands is parked with its reason"
}

# A finished-looking phase is not the worker's own completion: a worker whose
# last event is not done is never offered to cleanup, whether its accepted PR
# waits to land, has merged, or its backlog row is already Done.
test_a_phase_never_stands_in_for_the_workers_done() {
  local home out id head=0123456789abcdef0123456789abcdef01234567
  home=$(make_home unfinished)
  PR=https://github.com/acme/widget/pull/41
  for id in working-landing working-merged paused-closed; do
    mk_task "$home" "$id" ship idle "working [at=$OLD]: watching the checks" -- "pr=$PR" "pr_head=$head"
    printf '{"task":"%s","round":1,"head":"%s","overall":"accept","blocked_owner":null}\n' "$id" "$head" \
      > "$home/state/$id.verdict.json"
  done
  printf 'paused [at=%s]: waiting on deploy\n' "$OLD" >> "$home/state/paused-closed.status"
  merge_marker "$home" working-merged acme/widget 41
  merge_marker "$home" paused-closed acme/widget 41
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  (cd "$home" && tasks-axi add paused-closed 'closed row' --file data/backlog.md >/dev/null \
    && tasks-axi "done" paused-closed --file data/backlog.md >/dev/null) \
    || fail "fixture: could not record a Done backlog row"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  for id in working-landing working-merged paused-closed; do
    expect_class "$out" "$id" idle-unreported "$id never declared done"
  done
  pass "a finished-looking phase never stands in for the worker's done"
}

test_a_phase_never_stands_in_for_the_workers_done
test_a_graded_head_decides_whether_finished_work_is_reaped
test_a_declared_wait_after_a_merged_accept_is_parked
test_a_declared_wait_before_an_accepted_pr_lands_is_parked

# A worker still working whose backlog row carries a dated hold or an open
# dependency derives a waiting-external phase; the worker is parked with the
# row's own reason.
test_a_worker_with_a_dated_hold_or_dependency_is_parked() {
  local home out id
  home=$(make_home paused-backlog)
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  for id in paused-dated paused-blocked; do
    mk_task "$home" "$id" ship idle "working [at=$OLD]: watching the checks"
  done
  (cd "$home" && tasks-axi add dep-open 'open dependency' --file data/backlog.md >/dev/null \
    && tasks-axi add paused-dated 'dated hold' --file data/backlog.md >/dev/null \
    && tasks-axi start paused-dated --file data/backlog.md >/dev/null \
    && tasks-axi hold paused-dated --until 2999-01-01 --reason wait --file data/backlog.md >/dev/null \
    && tasks-axi add paused-blocked 'blocked' --blocked-by dep-open --file data/backlog.md >/dev/null) \
    || fail "fixture: could not record the backlog rows"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  for id in paused-dated paused-blocked; do
    expect_class "$out" "$id" parked "a $id row is a standing wait"
  done
  [ "$(row_detail "$out" paused-dated)" = "backlog hold (-) until 2999-01-01" ] \
    || fail "the dated-hold row lost its reason: $out"
  [ "$(row_detail "$out" paused-blocked)" = "blocked-by dependency still open" ] \
    || fail "the dependency row lost its reason: $out"
  pass "a worker with a dated hold or an open dependency is parked with the row's reason"
}

# A backlog read that never answers must not hold every task for the read's own
# no-progress limit: each task's phase read is cut on its own bound and the task
# is parked as unknown, so one stuck task never suppresses another's read.
test_a_wedged_backlog_read_parks_tasks_without_waiting_per_task() {
  local home out id start elapsed fakebin
  home=$(make_home wedged)
  fakebin="$TMP_ROOT/wedged-bin"
  mkdir -p "$fakebin"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\ncase "$1" in\n  --version) echo 99.0.0; exit 0 ;;\n  show) echo "show $2" >> "$SHOW_LOG"; exec sleep 40 ;;\nesac\necho "--archive-body --body-file mv <id> [<id>...]"\n' > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  : > "$TMP_ROOT/wedged-shows.log"
  for id in wedge-a wedge-b wedge-c; do
    mk_task "$home" "$id" ship idle "done [at=$OLD]: PR https://github.com/acme/widget/pull/41 checks green"
  done
  start=$SECONDS
  out=$(SHOW_LOG="$TMP_ROOT/wedged-shows.log" PATH="$fakebin:$PATH" run_reap "$home" scan) || fail "scan failed: $out"
  elapsed=$((SECONDS - start))
  for id in wedge-a wedge-b wedge-c; do
    expect_class "$out" "$id" parked "$id was classified from a wedged read"
  done
  [ "$(wc -l < "$TMP_ROOT/wedged-shows.log" | tr -d ' ')" = 3 ] \
    || fail "each task did not get its own bounded backlog read, so one stuck task hid another: $(cat "$TMP_ROOT/wedged-shows.log")"
  # fixed-wait: product-timeout - each wedged read is cut by its own 10s bound, never the 40s hang
  [ "$elapsed" -lt 50 ] || fail "three tasks waited ${elapsed}s on wedged backlog reads"
  pass "a wedged backlog read is bounded per task and parks each task"
}

# The sweep owns endpoint liveness itself, so its phase read must not probe the
# endpoint: a recorded tmux endpoint that is gone would otherwise turn a
# declared wait into endpoint-gone.
test_the_phase_read_never_probes_the_endpoint() {
  local home out id=declared-wait fakebin
  home=$(make_home no-probe)
  fakebin="$TMP_ROOT/no-probe-bin"
  mkdir -p "$fakebin"
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\necho "$*" >> "$TMUX_LOG"\nexit 0\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  : > "$TMP_ROOT/no-probe-tmux.log"
  mk_task "$home" "$id" ship idle "paused [at=$OLD]: waiting on deploy"
  printf 'backend=tmux\n' >> "$home/state/$id.meta"
  out=$(TMUX_LOG="$TMP_ROOT/no-probe-tmux.log" PATH="$fakebin:$PATH" run_reap "$home" scan) \
    || fail "scan failed: $out"
  expect_class "$out" "$id" parked "a declared wait is parked"
  [ "$(row_detail "$out" "$id")" = "paused: waiting on deploy" ] \
    || fail "the declared wait read as something else: $out"
  [ ! -s "$TMP_ROOT/no-probe-tmux.log" ] \
    || fail "the phase read probed the endpoint: $(cat "$TMP_ROOT/no-probe-tmux.log")"
  pass "the idle-reap phase read never probes the endpoint"
}

test_a_worker_with_a_dated_hold_or_dependency_is_parked
test_the_phase_read_never_probes_the_endpoint
test_a_wedged_backlog_read_parks_tasks_without_waiting_per_task

# A scan spends a bounded phase-read budget, and the next scan starts after the
# last task served: a task whose read always stalls costs one scan's budget at
# the front, then yields to the tasks behind it.
test_a_stuck_task_does_not_starve_later_tasks_across_scans() {
  local home out fakebin
  home=$(make_home rotating)
  fakebin="$TMP_ROOT/rotating-bin"
  mkdir -p "$fakebin"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\ncase "$1" in\n  --version) echo 99.0.0; exit 0 ;;\n  show) echo "show $2" >> "$SHOW_LOG"; exec sleep 40 ;;\nesac\necho "--archive-body --body-file mv <id> [<id>...]"\n' > "$fakebin/tasks-axi"
  chmod +x "$fakebin/tasks-axi"
  : > "$TMP_ROOT/rotating-shows.log"
  for id in rot-a rot-b rot-c; do
    mk_task "$home" "$id" ship idle "done [at=$OLD]: PR https://github.com/acme/widget/pull/41 checks green"
  done
  rotating_run() {  # <scan|reap>
    FM_IDLE_REAP_PHASE_BUDGET_SECS=1 SHOW_LOG="$TMP_ROOT/rotating-shows.log" PATH="$fakebin:$PATH" run_reap "$home" "$1"
  }
  out=$(rotating_run scan) || fail "first scan failed: $out"
  [ "$(cat "$TMP_ROOT/rotating-shows.log")" = "show rot-a" ] \
    || fail "the first scan did not spend its budget on the front task alone: $(cat "$TMP_ROOT/rotating-shows.log")"
  for id in rot-b rot-c; do
    expect_class "$out" "$id" parked "$id past the spent budget was not parked"
  done
  : > "$TMP_ROOT/rotating-shows.log"
  out=$(rotating_run scan) || fail "second scan failed: $out"
  [ "$(cat "$TMP_ROOT/rotating-shows.log")" = "show rot-a" ] \
    || fail "a read-only scan consumed an automatic turn: $(cat "$TMP_ROOT/rotating-shows.log")"
  : > "$TMP_ROOT/rotating-shows.log"
  out=$(rotating_run reap) || fail "first reap failed: $out"
  out=$(rotating_run reap) || fail "second reap failed: $out"
  [ "$(cat "$TMP_ROOT/rotating-shows.log")" = "show rot-a"$'\n'"show rot-b" ] \
    || fail "a stuck front task starved the next task across reaps: $(cat "$TMP_ROOT/rotating-shows.log")"
  : > "$TMP_ROOT/rotating-shows.log"
  printf 'rot-bb\n' > "$home/state/.idle-reap/.phase-cursor"
  out=$(rotating_run reap) || fail "removed-cursor reap failed: $out"
  [ "$(cat "$TMP_ROOT/rotating-shows.log")" = "show rot-c" ] \
    || fail "a cursor naming a removed task did not resume after it: $(cat "$TMP_ROOT/rotating-shows.log")"
  pass "a stuck task does not starve later tasks across reaps"
}

test_a_stuck_task_does_not_starve_later_tasks_across_scans
