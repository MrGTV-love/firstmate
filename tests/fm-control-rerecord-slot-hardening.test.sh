#!/usr/bin/env bash
# Rerecord-slot hardening, option-parse refusal, and spawn-lock contention tests.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

test_N12_base_invalid() { rr_h N12 base_invalid; }
test_N13_base_not_in_head() { rr_h N13 base_not_in_head; }
test_N14_scope_invalid() { rr_h N14 scope_invalid; }
test_N15_scope_not_canonical() { rr_h N15 scope_not_canonical; }
test_N16_scope_not_tracked() { rr_h N16 scope_not_tracked; }
test_N17_actor_not_main_branch() { rr_h N17 actor_not_main; RR_ACTOR=; }
test_N18_manifest_unreadable() { rr_h N18 manifest_unreadable; }

# Every option the verb does not take refuses before anything is read.
# Each refused option is named by its own parse refusal, so a dropped option check cannot pass by refusing later.
test_options_are_refused() {
  local out rc args want before
  rr_make_f options
  before=$(rec_inventory)
  while IFS='|' read -r args want; do
    # shellcheck disable=SC2086
    out=$(rr_run $args); rc=$?
    expect_code 1 "$rc" "options: '$args'"$'\n'"$out"
    assert_contains "$out" "error: $want" "options: '$args' was not refused by its own parse check"
    assert_not_contains "$out" 'slot rerecord refused' "options: '$args' reached the proofs"
  done <<'EOF'
--check --note x|rerecord-slot --check writes nothing, so it takes neither --note, --note-file, nor --manifest-sha
--check --manifest-sha abc|rerecord-slot --check writes nothing, so it takes neither --note, --note-file, nor --manifest-sha
--harness codex --note x|--harness, --model, --effort, --claude-debug, --captain-model-pin, --recover-launch, --reconcile-only, and --worktree do not apply to 'rerecord-slot'
--worktree /tmp --note x|--harness, --model, --effort, --claude-debug, --captain-model-pin, --recover-launch, --reconcile-only, and --worktree do not apply to 'rerecord-slot'
--owned-path src --note x|--owned-path applies to 'relaunch' only
--manifest-sha|--manifest-sha requires a value
EOF
  for args in '--check' '--manifest-sha abc'; do
    # shellcheck disable=SC2086
    out=$(run_control "$RR_DIR" "$RR_ID" exit $args); rc=$?
    expect_code 1 "$rc" "options: exit $args"$'\n'"$out"
    assert_contains "$out" "error: --check and --manifest-sha apply to 'rerecord-slot' only" "options: exit $args"
  done
  [ "$before" = "$(rec_inventory)" ] || fail "options: a refused option wrote something"
  rr_ok OPTIONS "each refused option prints its own parse refusal (exit 1, never a proof refusal), and --check or --manifest-sha on another verb names rerecord-slot; nothing written"
}

test_R11_an_unreadable_audit_record_refuses_until_moved_aside() {
  local out rc a before
  rr_make_f R11
  mkdir -p "$(rr_audit_dir)"
  a="$(rr_audit_dir)/20260101T000000Z.000000000000.0.record"
  printf 'v1\nresult=pending\nstaged_sha256=abc\n' > "$a"
  chmod 600 "$a"
  before=$(rec_inventory | head -n 1)
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R11: expected a refusal"$'\n'"$out"
  assert_contains "$out" "error: slot rerecord refused: rerecord_audit_unreadable: audit record $a" "R11"
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R11: the record changed"
  mv "$a" "$RR_DIR/moved-aside.record"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R11 rerun"$'\n'"$out"
  [ "$(rr_results)" = published ] || fail "R11: audit is '$(rr_results)'"
  rr_ok R11 "rerecord_audit_unreadable naming the file; record unchanged; after moving it aside the rerun publishes"
}

# SF5: a TERM to a real fm-control relaunch leaves a failed:* journal and a free control lock while fm-spawn still holds
# the task's spawn lock; rerecord-slot refuses launch_in_progress.
test_SF5_term_to_relaunch_leaves_the_launcher_holding_the_spawn_lock() {
  local out rc pid i=0 spawn_pid phase
  rr_make_f SF5 --no-renew
  rr_record_slots "$(sed -n 's/^slot_base_sha=//p' "$RR_META")" src
  rr_alive
  : > "$RR_DIR/fake/hold-relocation-cd"
  (rr_relaunch > "$RR_DIR/relaunch.out" 2>&1) &
  while [ ! -e "$RR_DIR/fake/relocation-cd-held" ] && [ "$i" -lt 3000 ]; do /bin/sleep 0.05; i=$((i + 1)); done
  [ -e "$RR_DIR/fake/relocation-cd-held" ] || { : > "$RR_DIR/fake/relocation-cd-release"; wait; fail "SF5: the launch owner never reached the held endpoint step"$'\n'"$(cat "$RR_DIR/relaunch.out")"; }
  pid=$(cat "$RR_DIR/home/state/.control-$RR_ID.lock/pid")
  spawn_pid=$(cat "$RR_DIR/home/state/.spawn-$RR_ID.lock/pid")
  kill -TERM "$pid"
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 400 ]; do /bin/sleep 0.05; i=$((i + 1)); done
  ! kill -0 "$pid" 2>/dev/null || { : > "$RR_DIR/fake/relocation-cd-release"; fail "SF5: fm-control did not exit on TERM"; }
  phase=$(journal_field "$RR_DIR" "$RR_ID" phase)
  case "$phase" in failed:?*) ;; *) : > "$RR_DIR/fake/relocation-cd-release"; fail "SF5: the journal reads '$phase', not failed:*"; ;; esac
  [ ! -e "$RR_DIR/home/state/.control-$RR_ID.lock" ] || { : > "$RR_DIR/fake/relocation-cd-release"; fail "SF5: the control lock is still held"; }
  kill -0 "$spawn_pid" 2>/dev/null || { : > "$RR_DIR/fake/relocation-cd-release"; fail "SF5: the launch owner is no longer running"; }
  out=$(rr_run --manifest-sha "$(rr_msha)" --note "$RR_NOTE"); rc=$?
  : > "$RR_DIR/fake/relocation-cd-release"
  wait
  [ "$rc" != 0 ] || fail "SF5: rerecord was admitted while the launcher ran"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: launch_in_progress' "SF5"
  assert_contains "$out" "pid $spawn_pid" "SF5: the refusal names the launcher"
  rr_ok SF5 "TERM to fm-control relaunch: journal $phase, control lock free, fm-spawn (pid $spawn_pid) still holds the spawn lock, rerecord refuses launch_in_progress naming it"
}

control_relaunch_test_cases=(
test_N12_base_invalid
test_N13_base_not_in_head
test_N14_scope_invalid
test_N15_scope_not_canonical
test_N16_scope_not_tracked
test_N17_actor_not_main_branch
test_N18_manifest_unreadable
test_options_are_refused
test_R11_an_unreadable_audit_record_refuses_until_moved_aside
test_SF5_term_to_relaunch_leaves_the_launcher_holding_the_spawn_lock
)
control_relaunch_run "$@"
