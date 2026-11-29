#!/usr/bin/env bash
# fm-control rerecord-slot hold, refusal, archive, and signal-rollback tests (split from tests/fm-control-rerecord-slot.test.sh).
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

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

test_R1a_head_moved_after_archive() {
  local before
  rr_setup_R1a R1a
  before=$(rec_inventory | head -n 1)
  rr_expect_refused_after_archive R1a
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R1a: the record changed"
  rr_ok R1a "input_changed_during_rerecord; record inventory unchanged; audit refused"
}

test_R1b_manifest_changed_after_archive() {
  local before
  rr_setup_R1b R1b
  before=$(rec_inventory | head -n 1)
  rr_expect_refused_after_archive R1b
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R1b: the record changed"
  rr_ok R1b "input_changed_during_rerecord; record inventory unchanged; audit refused"
}

test_R4_record_changed_after_archive() {
  rr_setup_R4 R4
  rr_expect_refused_after_archive R4
  [ "$(cat "$RR_DIR/prior.meta"; printf 'x_note=1\n')" = "$(cat "$RR_META")" ] || fail "R4: the appended line did not survive as the only change"
  rr_ok R4 "input_changed_during_rerecord; the record is the prior bytes plus the appended line; audit refused"
}

test_R2_commit_rename_fails() {
  local out rc
  rr_setup_R2 R2
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(FM_FAKE_PUBLISHED_AUDIT_MV_FAIL=1 rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R2: expected nonzero"$'\n'"$out"
  [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "R2: the record was not restored"
  [ "$(rr_sha "$(rr_archives)")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "R2: the archive is not P"
  [ "$(rr_results)" = rolled-back ] || fail "R2: audit_result is '$(rr_results)'"
  rr_ok R2 "nonzero; record restored to P; archive kept with sha P; audit exactly rolled-back"
}

test_R3_postcheck_adoption_fails() {
  local out rc
  rr_setup_R3 R3
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R3: expected nonzero"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: adopt_postcheck_failed' "R3"
  assert_not_contains "$out" 'slot adoption refused' "R3: the adoption prefix must not be printed"
  [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "R3: the record was not restored"
  [ "$(rr_sha "$(rr_archives)")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "R3: the archive is not P"
  [ "$(rr_results)" = rolled-back ] || fail "R3: audit_result is '$(rr_results)'"
  rr_ok R3 "adopt_postcheck_failed; rolled back to P; archive kept; audit rolled-back"
}

test_R5_staged_slot_line_corrupted() { rr_setup_R5 R5; rr_expect_precheck_refusal R5; }

test_R5b_staged_other_line_corrupted() { rr_setup_R5b R5b; rr_expect_precheck_refusal R5b; }

test_R6a_sigkill_after_publish_is_recovered() {
  local out rc p a
  rr_make_f R6a
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  a=$(rr_audit_for "$p") || fail "R6a: no audit record"
  [ "$(rr_field "$a" result)" = pending ] || fail "R6a: audit is '$(rr_field "$a" result)' after the kill"
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "R6a: the record does not hold the staged bytes"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6a second run"$'\n'"$out"
  assert_contains "$out" 'already recorded' "R6a"
  [ "$(rr_field "$a" result)" = published-recovered ] || fail "R6a: audit is '$(rr_field "$a" result)'"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "R6a: expected one archive"
  rr_agrees "$a" || fail "R6a: audit disagrees"
  rr_ok R6a "after the kill: staged bytes and pending; second run exit 0 already recorded; published-recovered; one archive; audit_agrees"
}

test_R6b_recovery_rolls_back_against_a_changed_manifest() {
  local out rc p a
  rr_make_f R6b
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
  a=$(rr_audit_for "$p")
  out=$(rr_run --manifest-sha "$(rr_field "$a" manifest_sha256)" --note "$RR_NOTE"); rc=$?
  [ "$rc" != 0 ] || fail "R6b: the second run was expected to refuse"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: manifest_sha_mismatch' "R6b"
  [ "$(rr_sha "$RR_META")" = "$p" ] || fail "R6b: the crashed write was not rolled back"
  [ "$(rr_field "$a" result)" = rolled-back ] || fail "R6b: audit is '$(rr_field "$a" result)'"
  rr_expect_rollback_tail R6b "$out" "$a"
  rr_ok R6b "second run rolls the crashed write back (record P, first audit rolled-back), then refuses manifest_sha_mismatch and its tail names the rolled-back audit and the restored record"
}

test_R6c_another_writer_supersedes_the_crashed_write() {
  local out rc p a
  rr_make_f R6c
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  cp "$RR_META" "$RR_DIR/staged.meta"
  printf 'x_note=1\n' >> "$RR_META"
  a=$(rr_audit_for "$p")
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6c"$'\n'"$out"
  assert_contains "$out" 'already recorded' "R6c"
  [ "$(cat "$RR_DIR/staged.meta"; printf 'x_note=1\n')" = "$(cat "$RR_META")" ] || fail "R6c: the record is not the staged record plus the line"
  [ "$(rr_field "$a" result)" = superseded-new ] || fail "R6c: audit is '$(rr_field "$a" result)'"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "R6c: the archive count changed"
  rr_ok R6c "second exit 0 already recorded; record is staged plus the appended line; first audit superseded-new; no rollback"
}

# N7: the two other superseded classes.
test_R6f_superseded_prior() {
  local out rc p a
  rr_make_f R6f
  cp "$RR_META" "$RR_DIR/prior.meta"
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  { cat "$RR_DIR/prior.meta"; printf 'x_note=1\n'; } > "$RR_DIR/other.meta" && cat "$RR_DIR/other.meta" > "$RR_META"
  a=$(rr_audit_for "$p")
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6f"$'\n'"$out"
  [ "$(rr_field "$a" result)" = superseded-prior ] || fail "R6f: audit is '$(rr_field "$a" result)'"
  rr_assert_published R6f "$RR_M1" src lib tools/x.sh
  grep -qx 'x_note=1' "$RR_META" || fail "R6f: the other writer's line was lost"
  rr_ok R6f "a crashed write superseded by a record with the prior slot block closes superseded-prior; the run then publishes"
}

test_R6g_superseded_other() {
  local out rc p a
  rr_make_f R6g
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  rr_record_slots "$RR_M0" src docs.txt
  a=$(rr_audit_for "$p")
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6g"$'\n'"$out"
  [ "$(rr_field "$a" result)" = superseded-other ] || fail "R6g: audit is '$(rr_field "$a" result)'"
  rr_assert_published R6g "$RR_M1" src lib tools/x.sh
  rr_ok R6g "a crashed write superseded by a record with another slot block closes superseded-other; the run then publishes"
}

test_R6d_sigkill_after_the_restore_publish() {
  local out rc p a b
  rr_setup_R6d R6d
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 2
  a=$(rr_audit_for "$p")
  [ "$(rr_sha "$RR_META")" = "$p" ] || fail "R6d: the restore did not land before the kill"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "R6d: audit is '$(rr_field "$a" result)' after the kill"
  RR_CONTROL=
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6d second run"$'\n'"$out"
  [ "$(rr_field "$a" result)" = rolled-back ] || fail "R6d: first audit is '$(rr_field "$a" result)'"
  [ "$(rr_count "$(rr_audits)")" = 2 ] || fail "R6d: expected two audit records"
  for b in $(rr_audits); do [ "$b" = "$a" ] || { [ "$(rr_field "$b" result)" = published ] && rr_agrees "$b"; } || fail "R6d: second audit"; done
  [ "$(rr_count "$(rr_archives)")" = 2 ] || fail "R6d: expected two archives"
  rr_ok R6d "after the kill: record P, audit rolling-back; second run: first rolled-back, second published, two archives, audit_agrees"
}

test_R6e_sigkill_before_the_restore_publish() {
  local out rc p a b
  rr_setup_R6d R6e
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" before 2
  a=$(rr_audit_for "$p")
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "R6e: the record does not hold the staged bytes"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "R6e: audit is '$(rr_field "$a" result)'"
  rr_leftovers | grep -q 'rerecord-restore' || fail "R6e: no leftover restore file"
  RR_CONTROL=
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R6e second run"$'\n'"$out"
  [ "$(rr_field "$a" result)" = rolled-back ] || fail "R6e: first audit is '$(rr_field "$a" result)'"
  for b in $(rr_audits); do [ "$b" = "$a" ] || { [ "$(rr_field "$b" result)" = published ] && rr_agrees "$b"; } || fail "R6e: second audit"; done
  [ -z "$(rr_leftovers)" ] || fail "R6e: leftovers remain: $(rr_leftovers)"
  rr_ok R6e "after the kill: staged bytes, rolling-back, a leftover restore file; second run: first rolled-back, second published, no leftover"
}

test_R7_sigkill_before_publish_is_abandoned() {
  local out rc p a b
  rr_make_f R7
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" before 1
  a=$(rr_audit_for "$p")
  [ "$(rr_sha "$RR_META")" = "$p" ] || fail "R7: the record changed"
  rr_leftovers | grep -q "^\.$RR_ID\.meta\.rerecord\." || fail "R7: no leftover staged file"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R7 second run"$'\n'"$out"
  [ "$(rr_field "$a" result)" = abandoned ] || fail "R7: first audit is '$(rr_field "$a" result)'"
  [ -z "$(rr_leftovers)" ] || fail "R7: leftovers remain"
  for b in $(rr_audits); do [ "$b" = "$a" ] || [ "$(rr_field "$b" result)" = published ] || fail "R7: second audit"; done
  rr_ok R7 "after the kill: record P and a leftover staged file; second run: first abandoned, no leftover, second published"
}

test_R8_a_failed_publish_leaves_the_record() {
  local out rc before
  rr_make_f R8
  before=$(rec_inventory | head -n 1)
  out=$(FM_FAKE_META_PUBLISH_MV_FAIL=$RR_META rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R8: expected nonzero"$'\n'"$out"
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R8: the record changed"
  [ -z "$(rr_leftovers)" ] || fail "R8: a staged file was left"
  [ "$(rr_results)" = refused ] || fail "R8: audit is '$(rr_results)'"
  rr_ok R8 "nonzero; record inode and sha256 unchanged; no staged file; audit refused"
}

test_L21_a_signal_before_publish_names_the_step_3_entries() {
  local out rc p a
  rr_make_f L21
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" before 1
  a=$(rr_audit_for "$p") || fail "L21: no audit record after the crash"
  rr_signal_in_shape TERM
  out=$(rr_write); rc=$?
  expect_code 143 "$rc" "L21"$'\n'"$out"
  assert_contains "$out" "error: before stopping, this run reconciled earlier interrupted runs: audit $a abandoned (the audit was closed with the task record left unchanged); no manifest, copy or journal was changed" "L21"
  [ "$(printf '%s\n' "$out" | grep -c 'reconciled earlier interrupted runs')" = 1 ] || fail "L21: the step 3 entries were not named exactly once"$'\n'"$out"
  [ "$(rr_sha "$RR_META")" = "$p" ] || fail "L21: the record changed"
  rr_make_f L21-no-entries
  rr_signal_in_shape TERM
  out=$(rr_write); rc=$?
  expect_code 143 "$rc" "L21 no entries"$'\n'"$out"
  assert_not_contains "$out" 'reconciled earlier interrupted runs' "L21 no entries"
  rr_ok L21 "TERM in step 5 after step 3 abandoned a crashed write: the trap names that audit once; with no step 3 entries it names none"
}

test_R9a_term_in_published_rolls_back() { rr_expect_signal_rollback R9a TERM 143; }

test_R9b_hup_in_published_rolls_back() { rr_expect_signal_rollback R9b HUP 129; }

# A shell started with SIGINT ignored (a non-interactive parent's background job, as some runners start suites) can
# neither trap nor be stopped by SIGINT, so R9c launches the verb through a wrapper that resets SIGINT to its default
# before exec; the verb then sees SIGINT as an interactive operator's shell would deliver it.
test_R9c_int_in_published_rolls_back() { RR_SIGINT_DEFAULT=1 rr_expect_signal_rollback R9c INT 130; }

test_R9d_term_while_the_publish_is_pending() {
  local out rc p a
  rr_make_f R9d
  rr_term_runs_trap_with_child || true
  p=$(rr_sha "$RR_META")
  rr_signal_run
  a=$(rr_audit_for "$p")
  if [ "$RR_TERM_IMMEDIATE" = 1 ]; then
    expect_code 143 "$RR_RC" "R9d first run"$'\n'"$RR_OUT"
  fi
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "R9d: the record does not hold the staged bytes"
  [ "$(rr_field "$a" result)" = pending ] || fail "R9d: audit is '$(rr_field "$a" result)'"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "R9d: a restore was attempted"
  assert_contains "$RR_OUT" "error: this run stopped while publishing task $RR_ID's record, so that rename may still land; the record now holds " "R9d: the trap must name the stage"
  assert_contains "$RR_OUT" "; the audit record $a is left pending for the next write run to reconcile; no manifest, copy or journal was changed" "R9d: the trap must name the kept audit record"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R9d second"$'\n'"$out"
  assert_contains "$out" 'already recorded' "R9d"
  [ "$(rr_field "$a" result)" = published-recovered ] || fail "R9d: audit is '$(rr_field "$a" result)'"
  rr_agrees "$a" || fail "R9d: audit disagrees"
  rr_ok R9d "first run exit $RR_RC (TERM runs the trap at once: $RR_TERM_IMMEDIATE); staged bytes, pending, no restore; second run already recorded, published-recovered, one archive, audit_agrees"
}

control_relaunch_test_cases=(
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
test_R1a_head_moved_after_archive
test_R1b_manifest_changed_after_archive
test_R4_record_changed_after_archive
test_R2_commit_rename_fails
test_R3_postcheck_adoption_fails
test_R5_staged_slot_line_corrupted
test_R5b_staged_other_line_corrupted
test_R6a_sigkill_after_publish_is_recovered
test_R6b_recovery_rolls_back_against_a_changed_manifest
test_R6c_another_writer_supersedes_the_crashed_write
test_R6f_superseded_prior
test_R6g_superseded_other
test_R6d_sigkill_after_the_restore_publish
test_R6e_sigkill_before_the_restore_publish
test_R7_sigkill_before_publish_is_abandoned
test_R8_a_failed_publish_leaves_the_record
test_L21_a_signal_before_publish_names_the_step_3_entries
test_R9a_term_in_published_rolls_back
test_R9b_hup_in_published_rolls_back
test_R9c_int_in_published_rolls_back
test_R9d_term_while_the_publish_is_pending
)
control_relaunch_run "$@"
