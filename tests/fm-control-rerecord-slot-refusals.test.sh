#!/usr/bin/env bash
# fm-control.sh <id> rerecord-slot: harmful, named-refusal, and option-refusal cases.
# Shared fixtures, shims, and assertions live in tests/fm-control-rerecord-slot-helpers.sh.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

test_H1_owner_mismatch() { rr_h H1 owner_mismatch; }
test_H2_worktree_path_mismatch() { rr_h H2 worktree_path_mismatch; }
test_H3_base_not_forward() { rr_h H3 base_not_forward; }
test_H4_base_not_on_default() { rr_h H4 base_not_on_default; }
test_H5_base_not_merge_base() { rr_h H5 base_not_merge_base; }
test_H6_scope_entry_not_own_work_docs() { rr_h H6 'scope_entry_not_own_work: docs.txt'; }
test_H7_scope_entry_not_own_work_tools() { rr_h H7 'scope_entry_not_own_work: tools'; }
test_H8_scope_uncovered_change() { rr_h H8 'scope_uncovered_change: tools/x.sh'; }
test_H9_scope_release_strands_work() {
  local sum
  rr_setup_H9 H9
  sum=$(rr_sha "$RR_DIR/wt/src/other.txt")
  rr_expect_refusal H9 'scope_release_strands_work: src/other.txt'
  [ "$sum" = "$(rr_sha "$RR_DIR/wt/src/other.txt")" ] || fail "H9: the copy changed"
}
test_H9b_scope_release_strands_hidden_work() {
  local sum flags
  rr_setup_H9b H9b
  sum=$(rr_sha "$RR_DIR/wt/src/other.txt")
  flags=$(git -C "$RR_DIR/wt" ls-files -v src/other.txt)
  rr_expect_refusal H9b 'scope_release_strands_work: src/other.txt'
  [ "$sum" = "$(rr_sha "$RR_DIR/wt/src/other.txt")" ] || fail "H9b: the copy changed"
  [ "$flags" = "$(git -C "$RR_DIR/wt" ls-files -v src/other.txt)" ] || fail "H9b: the index flags changed"
}
test_H9c_a_trailing_slash_prior_entry_is_normalized() {
  rr_setup_H9c H9c
  rr_expect_refusal H9c 'scope_release_strands_work: src/other.txt'
}
test_H9d_a_flagged_path_missing_from_the_index_read_strands() {
  rr_setup_H9d H9d
  rr_expect_refusal H9d 'scope_release_strands_work: src/other.txt'
}
test_H9e_a_hidden_edit_under_a_spaced_name_strands() {
  rr_setup_H9e H9e
  rr_expect_refusal H9e 'scope_release_strands_work: src/sp ace.txt'
}
test_H10_manifest_shadowed() { rr_h H10 manifest_shadowed; }
test_H11_agent_not_proven_stopped() {
  rr_h H11 agent_not_proven_stopped
  [ "$(cat "$RR_DIR/fake/command")" = claude ] || fail "H11: the agent is no longer alive"
}
test_H12_relaunch_unfinished_in_flight() {
  local jsum
  rr_setup_H12 H12
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  rr_expect_refusal H12 relaunch_unfinished
  assert_contains "$RR_OUT" fm-relaunch-inflight-journal-recovery "H12: the refusal must name the follow-up item"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "H12: the journal changed"
}
test_H12b_relaunch_unfinished_no_phase() {
  local jsum
  rr_setup_H12b H12b
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  rr_expect_refusal H12b relaunch_unfinished
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "H12b: the journal changed"
}
test_H13a_actor_not_main_worker() { rr_h H13a actor_not_main; RR_TASK_ID=; }
test_H13b_session_lock_not_owned() { rr_h H13b session_lock_not_owned; }
test_H13c_note_required() { rr_setup_H13c H13c; rr_expect_refusal H13c note_required --manifest-sha "$(rr_msha)"; }
test_H14_manifest_sha_mismatch() {
  rr_setup_H14 H14
  rr_expect_refusal H14 manifest_sha_mismatch --manifest-sha "$RR_STALE_SHA" --note "$RR_NOTE"
  assert_contains "$RR_OUT" "; no record, manifest, copy or journal was changed" "H14: a refusal with no pending audit must say nothing was changed"
  assert_not_contains "$RR_OUT" "reconciled" "H14: a refusal with no pending audit must not name a reconciliation"
}
test_H15_local_only_source_unsupported() { rr_h H15 local_only_source_unsupported; }
test_H17_scope_entry_not_own_work_nested() { rr_h H17 'scope_entry_not_own_work: tools'; }
test_H18_the_no_op_does_not_mask_a_stale_base() { rr_h H18 base_not_merge_base; }
test_H19_agent_alive_after_a_failed_launch() {
  local jsum
  rr_setup_H19 H19
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  rr_expect_refusal H19 agent_not_proven_stopped
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "H19: the journal changed"
  [ "$(cat "$RR_DIR/fake/command")" = claude ] || fail "H19: the agent is no longer alive"
}
test_H19b_agent_alive_after_a_confirmed_launch() {
  local jsum
  rr_setup_H19b H19b
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  rr_expect_refusal H19b agent_not_proven_stopped
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "H19b: the journal changed"
  [ "$(cat "$RR_DIR/fake/command")" = claude ] || fail "H19b: the agent is no longer alive"
}
test_H20_launch_in_progress() {
  rr_setup_H20 H20
  rr_expect_refusal H20 launch_in_progress
  assert_contains "$RR_OUT" "pid $RR_HOLDER_PID" "H20: the refusal must name the holder's pid"
  assert_contains "$RR_OUT" "holder of the task's spawn lock" "H20: the refusal names the lock's holder"
  [ "$(cat "$RR_DIR/home/state/.spawn-$RR_ID.lock/pid")" = "$RR_HOLDER_PID" ] && kill -0 "$RR_HOLDER_PID" \
    || fail "H20: the live helper no longer holds the spawn lock"
  rr_stop_spawn_lock_holder
}
test_H21_relaunch_unfinished_symlink() {
  local tsum
  rr_setup_H21 H21
  tsum=$(rr_sha "$RR_DIR/closed-journal")
  rr_expect_refusal H21 relaunch_unfinished
  [ -L "$RR_DIR/home/state/$RR_ID.control-relaunch" ] && [ "$tsum" = "$(rr_sha "$RR_DIR/closed-journal")" ] \
    || fail "H21: the symlink or its target changed"
}
test_H22_backlog_close_pending() { rr_h H22 backlog_close_pending; }

# --- named refusals (N) -----------------------------------------------------------------------------

test_N1_not_ship_or_scout() { rr_h N1 not_ship_or_scout; }
test_N2_not_recorded() { rr_h N2 not_recorded; }
test_N3_not_adoption_route() { rr_h N3 not_adoption_route; }
test_N4_manifest_missing() { rr_h N4 manifest_missing; }
test_N5_lifecycle_state_mismatch() { rr_h N5 lifecycle_state_mismatch; }
test_N6_branch_mismatch() { rr_h N6 branch_mismatch; }
test_N7_repository_mismatch() { rr_h N7 repository_mismatch; }
test_N8_not_isolated() { rr_h N8 not_isolated; }
test_N9_operation_in_progress() { rr_h N9 operation_in_progress; }
test_N10_default_branch_unreadable() { rr_h N10 default_branch_unreadable; }
test_N11_base_ref_mismatch() { rr_h N11 base_ref_mismatch; }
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

# --- faults, crashes and signals (R) ----------------------------------------------------------------


control_relaunch_test_cases=(
test_H1_owner_mismatch
test_H2_worktree_path_mismatch
test_H3_base_not_forward
test_H4_base_not_on_default
test_H5_base_not_merge_base
test_H6_scope_entry_not_own_work_docs
test_H7_scope_entry_not_own_work_tools
test_H8_scope_uncovered_change
test_H9_scope_release_strands_work
test_H9b_scope_release_strands_hidden_work
test_H9c_a_trailing_slash_prior_entry_is_normalized
test_H9d_a_flagged_path_missing_from_the_index_read_strands
test_H9e_a_hidden_edit_under_a_spaced_name_strands
test_H10_manifest_shadowed
test_H11_agent_not_proven_stopped
test_H12_relaunch_unfinished_in_flight
test_H12b_relaunch_unfinished_no_phase
test_H13a_actor_not_main_worker
test_H13b_session_lock_not_owned
test_H13c_note_required
test_H14_manifest_sha_mismatch
test_H15_local_only_source_unsupported
test_H17_scope_entry_not_own_work_nested
test_H18_the_no_op_does_not_mask_a_stale_base
test_H19_agent_alive_after_a_failed_launch
test_H19b_agent_alive_after_a_confirmed_launch
test_H20_launch_in_progress
test_H21_relaunch_unfinished_symlink
test_H22_backlog_close_pending
test_N1_not_ship_or_scout
test_N2_not_recorded
test_N3_not_adoption_route
test_N4_manifest_missing
test_N5_lifecycle_state_mismatch
test_N6_branch_mismatch
test_N7_repository_mismatch
test_N8_not_isolated
test_N9_operation_in_progress
test_N10_default_branch_unreadable
test_N11_base_ref_mismatch
test_N12_base_invalid
test_N13_base_not_in_head
test_N14_scope_invalid
test_N15_scope_not_canonical
test_N16_scope_not_tracked
test_N17_actor_not_main_branch
test_N18_manifest_unreadable
test_options_are_refused
)
control_relaunch_run "$@"
