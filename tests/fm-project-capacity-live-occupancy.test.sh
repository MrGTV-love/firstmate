#!/usr/bin/env bash
# Behavior tests for live-only project capacity occupancy and relaunch capacity
# re-verification (bin/fm-project-capacity-lib.sh and bin/fm-spawn.sh).
#
# Contract validation record:
# 1. Invariant: A record holds a project-capacity place unless the latest status
#    event of its current incarnation is terminal (`done:`, `failed:`), a
#    pre-admission slot refusal, or a `paused:` whose endpoint is dead or
#    missing; its durable .meta record always stays. Relaunching a record that
#    holds no place re-checks capacity under the shared project lock, and the
#    relaunched incarnation, a relaunched pr= record included, holds a place.
# 2. Authority: Validated solution.md Seam 4 + docs/configuration.md "Project capacity".
# 3. Boundary: bin/fm-spawn.sh fresh spawns and --relaunch invocations.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-capacity-live)
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

# shellcheck source=tests/fm-project-capacity-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-project-capacity-helpers.sh"

# A fake tmux whose session inventory is $case_dir/tmux-windows (absent: no
# window) and whose panes all run $case_dir/tmux-command (absent: an idle zsh).
install_endpoint_tmux() {  # <case-dir>
  cat > "$1/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
case_dir=${FM_FAKE_CALL_LOG%/*}
case "$*" in
  *"#{pane_current_path}"*)
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
  *"list-windows"*"#{window_name}"*)
    cat "$case_dir/tmux-windows" 2>/dev/null
    exit 0
    ;;
  *"#{pane_current_command}"*)
    cat "$case_dir/tmux-command" 2>/dev/null || printf 'zsh\n'
    exit 0
    ;;
  *"#{pane_id}"*)
    printf '%%1\n'
    exit 0
    ;;
esac
case "${1:-}" in display-message) printf 'firstmate\n' ;; esac
exit 0
SH
  chmod +x "$1/fakebin/tmux"
}

test_inactive_status_records_free_capacity_without_removing_meta() {
  local case_dir home out rc=0
  case_dir=$(make_case inactive-free task-fresh)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"

  write_live "$home" active-a "$case_dir/project" "spawn_gen=s1700000100.1.1"
  printf 'working [at=1700000110]: running suite\n' > "$home/state/active-a.status"

  write_live "$home" done-b "$case_dir/project" "spawn_gen=s1700000100.2.2"
  printf 'done [at=1700000200]: local report finished\nThe report is in data/done-b/report.md.\n\n' \
    > "$home/state/done-b.status"

  write_live "$home" paused-c "$case_dir/project" "spawn_gen=s1700000100.3.3"
  printf 'paused [at=1700000200]: parked by supervisor\n' > "$home/state/paused-c.status"

  write_live "$home" refused-d "$case_dir/project" "spawn_gen=s1700000100.4.4"
  printf 'blocked [at=1700000200]: slot provisioning refused before admission; assigned copy and endpoint retained: /tmp/x\n' \
    > "$home/state/refused-d.status"

  write_live "$home" adopt-refused-e "$case_dir/project" "spawn_gen=s1700000100.5.5"
  printf 'blocked [at=1700000200]: slot adoption refused before admission; assigned copy and endpoint retained: /tmp/y\n' \
    > "$home/state/adopt-refused-e.status"

  write_live "$home" corr-f "$case_dir/project" "spawn_gen=s1700000100.6.6"
  printf 'done corr=0123456789abcdef [at=1700000200]: answered the correlated request\n' \
    > "$home/state/corr-f.status"

  # Another project's record with a status log that cannot be trusted.
  git init -q "$case_dir/other-project"
  write_live "$home" other-g "$case_dir/other-project" "spawn_gen=s1700000100.7.7"
  ln -s /etc/passwd "$home/state/other-g.status"

  out=$(spawn_ship "$case_dir" task-fresh) || rc=$?
  expect_code 0 "$rc" "inactive done/paused/slot-refused records and another project's status must not block a free place: $out"
  assert_contains "$out" "spawned task-fresh" "fresh worker did not launch into freed slot"
  assert_present "$home/state/done-b.meta" "done record .meta must remain preserved"
  assert_present "$home/state/refused-d.meta" "slot-refused recovery .meta must remain preserved"

  # Now active-a + task-fresh hold all 2 places; another fresh spawn must defer.
  add_item "$home" task-over
  write_brief "$home" task-over
  rc=0
  out=$(spawn_ship "$case_dir" task-over "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "spawn beyond 2 active holders must still defer: $out"
  assert_contains "$out" "active-a, task-fresh" "deferral must name only the 2 live holders"
  pass "done (with continuation prose or a corr token), exited paused, and slot-refused records free places while keeping .meta intact"
}

test_unprovable_incarnation_boundary_keeps_the_place() {
  local case_dir home out rc=0
  case_dir=$(make_case unprovable-boundary task-fresh)
  home="$case_dir/home"
  declare_capacity "$home" "project 6"

  # No [at=] stamp, an event in the same second as the spawn, a spawn_gen with
  # no epoch, and a stamp written twice: none proves the event belongs to this
  # incarnation.
  write_live "$home" nostamp-a "$case_dir/project" "spawn_gen=s1700000100.1.1"
  printf 'paused: waiting\n' > "$home/state/nostamp-a.status"
  write_live "$home" samesec-b "$case_dir/project" "spawn_gen=s1700000100.2.2"
  printf 'done [at=1700000100]: finished\n' > "$home/state/samesec-b.status"
  write_live "$home" nogen-c "$case_dir/project"
  printf 'done [at=1700000200]: finished\n' > "$home/state/nogen-c.status"
  write_live "$home" dupstamp-d "$case_dir/project" "spawn_gen=s1700000100.4.4"
  printf 'done [at=1700000200] [at=1700000000]: finished\n' > "$home/state/dupstamp-d.status"

  # A status offset that could not be read at spawn is recorded as unknown.
  write_live "$home" unknown-e "$case_dir/project" "spawn_gen=s1700000100.5.5" "spawn_status_bytes=unknown"
  printf 'done [at=1700000200]: finished\n' > "$home/state/unknown-e.status"

  # A terminal event buried under more than one tail window of later bytes is
  # not searched for.
  write_live "$home" flood-f "$case_dir/project" "spawn_gen=s1700000100.6.6" "spawn_status_bytes=0"
  {
    printf 'done [at=1700000200]: finished\n'
    yes 'the suite is still printing' | head -c 4300000
  } > "$home/state/flood-f.status"

  out=$(spawn_ship "$case_dir" task-fresh "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "records whose incarnation boundary or latest event cannot be established must keep their places: $out"
  assert_contains "$out" "dupstamp-d, flood-f, nogen-c, nostamp-a, samesec-b, unknown-e" "deferral must name every unprovable record as a holder"
  pass "a missing, repeated, or same-second stamp, an unreadable spawn_gen, an unknown offset, and an event past the read window all fail closed to active"
}

test_paused_worker_with_live_endpoint_keeps_its_place() {
  local case_dir home out rc=0
  case_dir=$(make_case paused-live task-fresh)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  install_endpoint_tmux "$case_dir"

  write_live "$home" paused-live "$case_dir/project" "spawn_gen=s1700000100.1.1"
  printf 'paused [at=1700000200]: waiting on my own background suite\n' > "$home/state/paused-live.status"
  printf 'fm-paused-live\n' > "$case_dir/tmux-windows"
  printf 'codex\n' > "$case_dir/tmux-command"

  out=$(spawn_ship "$case_dir" task-fresh "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a paused worker whose agent still runs must keep its place: $out"
  assert_contains "$out" "paused-live" "deferral must name the live paused worker"

  # The agent exits and leaves an idle shell: the place frees.
  printf 'zsh\n' > "$case_dir/tmux-command"
  rc=0
  out=$(spawn_ship "$case_dir" task-fresh) || rc=$?
  expect_code 0 "$rc" "an exited paused worker must free its place: $out"
  assert_present "$home/state/paused-live.meta" "the exited paused record must remain preserved"
  pass "paused: frees a place only once the recorded endpoint has no live agent"
}

test_relaunch_of_paused_worker_checks_capacity_while_active_relaunch_passes() {
  local case_dir home wt_a wt_b wt_p out rc=0
  case_dir=$(make_case relaunch-gate task-a task-b task-paused task-after)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"

  wt_a=$(new_worktree "$case_dir" a)
  wt_b=$(new_worktree "$case_dir" b)
  wt_p=$(new_worktree "$case_dir" p)

  # Launch task-paused first, then pause it so its slot frees.
  out=$(spawn_ship "$case_dir" task-paused "$wt_p") || fail "initial spawn task-paused failed: $out"
  printf 'paused [at=1999999999]: parked waiting on dependency\n' >> "$home/state/task-paused.status"

  # Fill both capacity slots with active workers task-a and task-b.
  out=$(spawn_ship "$case_dir" task-a "$wt_a") || fail "spawn task-a failed: $out"
  out=$(spawn_ship "$case_dir" task-b "$wt_b") || fail "spawn task-b failed: $out"

  # From here every recorded window sits at an idle shell prompt.
  install_endpoint_tmux "$case_dir"
  printf 'fm-task-paused\nfm-task-a\nfm-task-b\n' > "$case_dir/tmux-windows"

  # 1. Relaunching paused task-paused while 2 active workers hold capacity must defer (exit 75)!
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_p" task-paused --relaunch --harness codex) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "relaunching a paused task into a full project must defer with exit 75: $out"
  assert_contains "$out" "task task-paused was not relaunched" "relaunch deferral diagnostic must state task was not relaunched"

  # 2. Relaunching already-active task-a at full capacity succeeds because it replaces its own place.
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_a" task-a --relaunch --harness codex) || rc=$?
  expect_code 0 "$rc" "relaunching an active occupant must succeed at cap: $out"

  # 3. Once task-b pauses and exits, relaunching task-paused succeeds. Its pause
  #    carries a stamp far later than the relaunch, so only the recorded status
  #    offset can tell the new incarnation from the paused one.
  printf 'paused [at=1999999999]: yielding slot\n' >> "$home/state/task-b.status"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_p" task-paused --relaunch --harness codex) || rc=$?
  expect_code 0 "$rc" "relaunching paused worker after a slot frees must succeed: $out"

  # 4. Now task-a + relaunched task-paused hold all 2 places even though task-paused.status still ends with the paused line!
  rc=0
  out=$(spawn_ship "$case_dir" task-after "$case_dir/unused2") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a relaunched worker must count as active whatever its earlier pause was stamped: $out"
  assert_contains "$out" "task-a, task-paused" "relaunched task-paused must appear in active occupant list"
  pass "relaunching a paused task enforces capacity and reclaims occupancy from the moment it is published"
}

test_relaunched_pr_record_holds_a_place_and_keeps_its_pr() {
  local case_dir home wt out rc=0 url=https://github.com/example/repo/pull/5
  case_dir=$(make_case relaunch-pr task-pr task-next task-last)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  wt=$(new_worktree "$case_dir" pr)

  out=$(spawn_ship "$case_dir" task-pr "$wt") || fail "initial spawn task-pr failed: $out"
  printf 'pr=%s\n' "$url" >> "$home/state/task-pr.meta"

  # The recorded PR handoff frees the place.
  out=$(spawn_ship "$case_dir" task-next) || fail "a PR handoff must free the place: $out"
  printf 'done [at=1999999999]: finished\n' >> "$home/state/task-next.status"

  install_endpoint_tmux "$case_dir"
  printf 'fm-task-pr\nfm-task-next\n' > "$case_dir/tmux-windows"
  out=$(run_spawn "$case_dir" "$home" "$wt" task-pr --relaunch --harness codex) \
    || fail "relaunching the PR-bearing task into a free place failed: $out"
  # Task metadata is the persisted record teardown reads for the PR identity.
  assert_grep "pr=$url" "$home/state/task-pr.meta" "a relaunch must keep the recorded PR"

  out=$(spawn_ship "$case_dir" task-last "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a relaunched PR-bearing worker must hold its place while it runs: $out"
  assert_contains "$out" "task-pr" "deferral must name the relaunched PR-bearing worker"
  pass "a relaunched pr= record keeps its PR and counts against capacity"
}

test_relaunch_without_a_completed_handoff_never_takes_a_held_project_lock() {
  local case_dir home wt lock holder holder_pid i=0 out rc=0
  case_dir=$(make_case handoff-lost task-a)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  wt=$(new_worktree "$case_dir" a)
  out=$(spawn_ship "$case_dir" task-a "$wt") || fail "initial spawn task-a failed: $out"
  install_endpoint_tmux "$case_dir"
  printf 'fm-task-a\n' > "$case_dir/tmux-windows"
  lock=$(FM_HOME="$home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$case_dir/project") \
    || fail "fixture could not resolve the project lock"

  # A competing admission holds the project lock.
  FM_HOME="$home" bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-project-lock-lib.sh"
    fm_project_lock_try "$2" "competing spawn" || exit 1; : > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done; fm_project_lock_release "$2"' \
    _ "$ROOT" "$lock" "$case_dir/lock-held" "$case_dir/lock-release" >/dev/null 2>&1 &
  holder=$!
  while [ ! -e "$case_dir/lock-held" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "fixture could not hold the project lock"
    sleep 0.05
  done
  holder_pid=$(cat "$lock/pid")

  # The relaunch runs under a control transaction that promised a handoff and
  # went away before completing it: the launch inherits the open read end of the
  # handoff pipe, and the only write end is already closed.
  export -f run_spawn
  out=$(SPAWN="$SPAWN" FM_SPAWN_PROJECT_LOCK_HANDOFF_FD=9 FM_HOME="$home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$3/state/.control-task-a.lock" || exit 90
    mkfifo "$2/handoff" || exit 91
    exec 7<>"$2/handoff" 8>"$2/handoff" 9<"$2/handoff" 7>&-
    exec 8>&-
    rm -f "$2/handoff"
    rc=0
    run_spawn "$2" "$3" "$4" task-a --relaunch --harness codex || rc=$?
    fm_lock_release "$3/state/.control-task-a.lock"
    exit "$rc"' _ "$ROOT" "$case_dir" "$home" "$wt") || rc=$?
  # The lock owner record is the lock library's persisted statement of who holds it.
  [ "$(cat "$lock/pid" 2>/dev/null)" = "$holder_pid" ] \
    || fail "a relaunch with no completed handoff replaced the competing holder of the project lock: $out"
  : > "$case_dir/lock-release"
  wait "$holder" || true
  expect_code 1 "$rc" "a relaunch with no completed handoff must refuse while another process holds the project lock: $out"
  assert_contains "$out" "refusing to race its capacity admission" "the refusal must name the held project lock"
  pass "a relaunch whose handoff never completed leaves a competing holder's project lock alone and refuses"
}

test_paused_worker_without_recorded_endpoint_keeps_its_place() {
  local case_dir home out rc=0
  case_dir=$(make_case paused-no-window task-fresh)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  install_endpoint_tmux "$case_dir"

  cat > "$home/state/paused-nowin.meta" <<EOF
kind=ship
project=$case_dir/project
worktree=$case_dir/wt-paused-nowin
branch=fm/paused-nowin
mode=no-mistakes
yolo=off
spawn_gen=s1700000100.1.1
EOF
  printf 'paused [at=1700000200]: endpoint line missing from record\n' > "$home/state/paused-nowin.status"

  out=$(spawn_ship "$case_dir" task-fresh "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a paused record with no recorded window must fail closed and keep its place: $out"
  assert_contains "$out" "paused-nowin" "deferral must name the paused record with missing window"
  pass "paused: without a recorded endpoint fails closed to active"
}

test_unreadable_status_file_fails_closed() {
  local case_dir home out rc=0
  case_dir=$(make_case unreadable-status task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" task-a "$case_dir/project"
  ln -s /etc/passwd "$home/state/task-a.status"

  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "symlinked status log must fail closed during capacity check: $out"
  assert_contains "$out" "task status log" "refusal must name unreadable status log"
  pass "symlinked or unreadable status log fails closed during capacity evaluation"
}

test_inactive_status_records_free_capacity_without_removing_meta
test_unprovable_incarnation_boundary_keeps_the_place
test_paused_worker_with_live_endpoint_keeps_its_place
test_paused_worker_without_recorded_endpoint_keeps_its_place
test_relaunch_of_paused_worker_checks_capacity_while_active_relaunch_passes
test_relaunched_pr_record_holds_a_place_and_keeps_its_pr
test_relaunch_without_a_completed_handoff_never_takes_a_held_project_lock
test_unreadable_status_file_fails_closed
