#!/usr/bin/env bash
# Behavior tests for live-only project capacity occupancy and relaunch capacity
# re-verification (bin/fm-project-capacity-lib.sh and bin/fm-spawn.sh).
#
# Contract validation record:
# 1. Invariant: Terminal (`done:`, `failed:`), `paused:`, and pre-admission
#    slot-refused records free their project-capacity place while preserving
#    their durable .meta record, and relaunching such a record re-checks
#    capacity under the shared project lock so concurrent resumes never exceed
#    declared capacity, while relaunching an active worker replaces its own place.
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

test_inactive_status_records_free_capacity_without_removing_meta() {
  local case_dir home out rc=0
  case_dir=$(make_case inactive-free task-fresh)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"

  write_live "$home" active-a "$case_dir/project" "spawn_gen=s1700000100.1.1"
  printf 'working [at=1700000110]: running suite\n' > "$home/state/active-a.status"

  write_live "$home" done-b "$case_dir/project" "spawn_gen=s1700000100.2.2"
  printf 'done [at=1700000200]: local report finished\n' > "$home/state/done-b.status"

  write_live "$home" paused-c "$case_dir/project" "spawn_gen=s1700000100.3.3"
  printf 'paused [at=1700000200]: parked by supervisor\n' > "$home/state/paused-c.status"

  write_live "$home" refused-d "$case_dir/project" "spawn_gen=s1700000100.4.4"
  printf 'blocked [at=1700000200]: slot provisioning refused before admission; assigned copy and endpoint retained: /tmp/x\n' \
    > "$home/state/refused-d.status"

  write_live "$home" adopt-refused-e "$case_dir/project" "spawn_gen=s1700000100.5.5"
  printf 'blocked [at=1700000200]: slot adoption refused before admission; assigned copy and endpoint retained: /tmp/y\n' \
    > "$home/state/adopt-refused-e.status"

  out=$(spawn_ship "$case_dir" task-fresh) || rc=$?
  expect_code 0 "$rc" "inactive done/paused/slot-refused records should not block a free capacity slot: $out"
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
  pass "done, paused, and pre-admission slot-refused records free capacity places while keeping .meta intact"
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
  printf 'paused [at=1999999999]: parked waiting on dependency\n' > "$home/state/task-paused.status"

  # Fill both capacity slots with active workers task-a and task-b.
  out=$(spawn_ship "$case_dir" task-a "$wt_a") || fail "spawn task-a failed: $out"
  out=$(spawn_ship "$case_dir" task-b "$wt_b") || fail "spawn task-b failed: $out"

  # Extend fake tmux AFTER initial spawns so --relaunch sees the 3 recorded windows at an idle shell prompt.
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
case "$*" in
  *"#{pane_current_path}"*)
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
  *"list-windows"*"#{window_name}"*)
    if [ -f "${FM_FAKE_CALL_LOG%/*}/relaunch-mode" ]; then
      printf 'fm-task-paused\nfm-task-a\nfm-task-b\n'
    fi
    exit 0
    ;;
  *"#{pane_current_command}"*)
    printf 'zsh\n'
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
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/relaunch-mode"

  # 1. Relaunching paused task-paused while 2 active workers hold capacity must defer (exit 75)!
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_p" task-paused --relaunch --harness codex) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "relaunching a paused task into a full project must defer with exit 75: $out"
  assert_contains "$out" "task task-paused was not relaunched" "relaunch deferral diagnostic must state task was not relaunched"

  # 2. Relaunching already-active task-a at full capacity succeeds because it replaces its own place.
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_a" task-a --relaunch --harness codex) || rc=$?
  expect_code 0 "$rc" "relaunching an active occupant must succeed at cap: $out"

  # 3. Once task-b pauses, relaunching task-paused succeeds and immediately claims the slot via newer spawn_gen.
  printf 'paused [at=1999999999]: yielding slot\n' > "$home/state/task-b.status"
  # Set task-paused's paused timestamp to past epoch so new spawn_gen > paused [at=...]
  printf 'paused [at=1700000100]: parked earlier\n' > "$home/state/task-paused.status"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt_p" task-paused --relaunch --harness codex) || rc=$?
  expect_code 0 "$rc" "relaunching paused worker after a slot frees must succeed: $out"

  # 4. Now task-a + relaunched task-paused hold all 2 places even though task-paused.status still ends with the older paused line!
  rm -f "$case_dir/relaunch-mode"
  rc=0
  out=$(spawn_ship "$case_dir" task-after "$case_dir/unused2") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "relaunched worker with newer spawn_gen must immediately count as active: $out"
  assert_contains "$out" "task-a, task-paused" "relaunched task-paused must appear in active occupant list"
  pass "relaunching a paused task enforces capacity and immediately reclaims occupancy via spawn_gen"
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
test_relaunch_of_paused_worker_checks_capacity_while_active_relaunch_passes
test_unreadable_status_file_fails_closed
