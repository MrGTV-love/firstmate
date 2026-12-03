#!/usr/bin/env bash
# Core rerecord-slot lifecycle and recovery tests.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

test_rec_inventory_oracle_rejects_both_mutants() {
  local before
  rr_make_f oracle
  before=$(rec_inventory)
  [ "$before" = "$(rec_inventory)" ] || fail 'the oracle rejected an untouched record'
  /bin/sleep 0.05
  cp "$RR_META" "$RR_DIR/meta.copy" && cat "$RR_DIR/meta.copy" > "$RR_META"
  [ "$before" != "$(rec_inventory)" ] || fail 'the oracle missed a same-byte rewrite of the record'
  before=$(rec_inventory)
  mkdir -p "$(rr_audit_dir)"
  before=$(rec_inventory)
  /bin/sleep 0.05
  : > "$(rr_audit_dir)/prior-meta.x" && rm -f "$(rr_audit_dir)/prior-meta.x"
  [ "$before" != "$(rec_inventory)" ] || fail 'the oracle missed a created-then-deleted archive'
  rr_ok ORACLE "rec_inventory catches a same-byte rewrite and a created-then-deleted archive"
}
test_journal_verdict_classes() {
  local j
  rr_make_f journal-classes
  j="$RR_DIR/home/state/$RR_ID.control-relaunch"
  assert_equals absent "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "no journal"
  rr_journal phase=complete
  assert_equals complete "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "complete"
  assert_equals unreadable "$(fm_control_relaunch_journal_verdict "$j" other)" "other task"
  for r in prior-record-kept prior-record-kept-agent-dead instructions-restored; do
    rr_journal phase=failed:launching "rollback=$r"
    assert_equals failed-closed "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "rollback $r"
  done
  for r in instructions-restored-agent-alive instructions-restored-agent-state-unknown; do
    rr_journal phase=failed:stopping "rollback=$r"
    assert_equals failed-needs-stopped "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "rollback $r"
  done
  for r in none-new-agent-confirmed none-new-record-kept 'instructions-restored-agent-state-a b' ''; do
    rr_journal phase=failed:launching ${r:+"rollback=$r"}
    assert_equals failed-open "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "rollback '$r'"
  done
  for p in phase=launching phase=failed: ''; do
    rr_journal "$p"
    assert_equals in-flight "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "phase '$p'"
  done
  rm -f "$j"; rr_journal phase=complete; mv "$j" "$j.target"; ln -s "$j.target" "$j"
  assert_equals unreadable "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "symlink"
  rm -f "$j"; mkdir "$j"
  assert_equals unreadable "$(fm_control_relaunch_journal_verdict "$j" "$RR_ID")" "directory"
  rr_ok JOURNAL-CLASSES "every class of fm_control_relaunch_journal_verdict"
}
test_L1_publishes_the_renewal() {
  local out rc minv
  rr_make_f L1
  cp "$RR_META" "$RR_DIR/prior.meta"
  minv=$(rr_manifest_inventory)
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L1"$'\n'"$out"
  rr_assert_l1 L1 "$out" "$RR_DIR/prior.meta"
  [ "$minv" = "$(rr_manifest_inventory)" ] || fail "L1: the manifest directory changed"
  assert_contains "$out" "rerecord-slot $RR_ID: base $RR_M0 -> $RR_M1; scope 3 entries (2 added, 0 released, 0 side-branch)" "L1 summary"
  rr_ok L1 "exit 0; slot_lines are M1 and the manifest scope; one archive equal to the prior record; audit published; labels as frozen"
}
test_L2_a_rolled_back_journal_is_judged_by_the_stopped_proof() {
  local out rc jsum
  rr_make_f L2
  rr_journal phase=failed:launching rollback=prior-record-kept
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L2"$'\n'"$out"
  rr_assert_l1 L2 "$out" "$RR_DIR/prior.meta"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "L2: the journal changed"
  rr_ok L2 "exit 0 as L1; journal bytes unchanged"
}
test_L3_a_second_run_is_a_no_op() {
  local out rc before
  rr_make_f L3
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L3 first"$'\n'"$out"
  before=$(rec_inventory)
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L3 second"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: already recorded" "L3"
  [ "$before" = "$(rec_inventory)" ] || fail "L3: the no-op wrote something"
  [ "$(rr_count "$(rr_archives)")" = 1 ] && [ "$(rr_count "$(rr_audits)")" = 1 ] || fail "L3: expected one archive and one audit record"
  rr_ok L3 "second exit 0 already recorded; rec_inventory unchanged; one archive and one audit record"
}
test_L4_check_reports_without_writing() {
  local out rc before jsum minv
  rr_make_f L4
  rr_alive
  before=$(rec_inventory); minv=$(rr_manifest_inventory)
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "L4"$'\n'"$out"
  assert_contains "$out" "manifest_sha256=$(rr_msha)" "L4"
  assert_contains "$out" "base=$RR_M0 -> $RR_M1" "L4"
  assert_contains "$out" 'added_scope=lib rule=c' "L4"
  assert_contains "$out" 'added_scope=tools/x.sh rule=b' "L4"
  assert_contains "$out" 'launch_proof=ok' "L4"
  assert_contains "$out" 'journal_proof=absent' "L4"
  assert_contains "$out" 'stopped_proof=agent_not_proven_stopped' "L4"
  assert_contains "$out" 'write_would=refuse:agent_not_proven_stopped' "L4"
  assert_contains "$out" "rerecord-slot --manifest-sha $(rr_msha) --note" "L4 command"
  [ "$before" = "$(rec_inventory)" ] || fail "L4: --check wrote something"
  [ "$minv" = "$(rr_manifest_inventory)" ] || fail "L4: the manifest changed"
  [ ! -e "$RR_DIR/home/state/$RR_ID.control-relaunch" ] || fail "L4: a journal appeared"
  [ -z "$(rr_sendkeys)" ] || fail "L4: lifecycle input was sent"
  rr_ok L4 "--check exit 0 with the frozen lines; rec_inventory, journal and manifest unchanged; send-keys empty"
}
test_L4b_check_with_a_live_spawn_lock_holder() {
  local out rc before
  rr_make_f L4b
  rr_start_spawn_lock_holder
  before=$(rec_inventory)
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "L4b"$'\n'"$out"
  assert_contains "$out" 'launch_proof=launch_in_progress' "L4b"
  assert_contains "$out" 'write_would=refuse:launch_in_progress' "L4b"
  [ "$before" = "$(rec_inventory)" ] || fail "L4b: --check wrote something"
  [ "$(cat "$RR_DIR/home/state/.spawn-$RR_ID.lock/pid")" = "$RR_HOLDER_PID" ] && kill -0 "$RR_HOLDER_PID" \
    || fail "L4b: the live holder lost its lock"
  rr_stop_spawn_lock_holder
  rr_ok L4b "--check with a live spawn-lock holder exits 0 advisory: launch_proof=launch_in_progress, write_would=refuse:launch_in_progress; holder keeps the lock"
}
test_L5_a_narrowing_releases_the_old_entry() {
  local out rc
  rr_setup_L5 L5
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L5"$'\n'"$out"
  assert_contains "$out" 'released_scope=src' "L5"
  grep -qx 'released_scope=src' "$(rr_audits)" || fail "L5: released_scope=src is not in the audit record"
  rr_assert_published L5 "$RR_M1" src/owned.txt lib tools/x.sh
  rr_ok L5 "exit 0; released_scope=src printed and in the audit record"
}
test_L6_side_branch_paths_are_labelled() {
  local out rc
  rr_setup_L6 L6
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "L6 check"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | grep '^side_branch_' | sort)" = "$(printf '%s\n' 'side_branch_mixed=lib paths=1/2' 'side_branch_only=tools/y.sh paths=1/1')" ] \
    || fail "L6: --check side-branch lines differ"$'\n'"$out"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L6 write"$'\n'"$out"
  [ "$(grep '^side_branch_' "$(rr_audits)" | sort)" = "$(printf '%s\n' 'side_branch_mixed=lib paths=1/2' 'side_branch_only=tools/y.sh paths=1/1')" ] \
    || fail "L6: the audit record's side-branch lines differ"
  ! grep -E '^side_branch_.*=(tools/x.sh|src) ' "$(rr_audits)" || fail "L6: a side-branch line names tools/x.sh or src"
  rr_ok L6 "side_branch_only=tools/y.sh paths=1/1 and side_branch_mixed=lib paths=1/2 in --check and in the audit record; none for tools/x.sh or src"
}
test_L7_a_nested_new_file_admits_its_deepest_tracked_directory() {
  local out rc
  rr_setup_L7 L7
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L7"$'\n'"$out"
  assert_contains "$out" 'added_scope=tools/sub rule=c' "L7"
  rr_ok L7 "exit 0; added_scope=tools/sub rule=c"
}
test_L8_a_hand_synced_record_is_a_no_op() {
  local out rc before
  rr_setup_L8 L8
  before=$(rec_inventory)
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L8"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: already recorded" "L8"
  [ "$before" = "$(rec_inventory)" ] || fail "L8: the no-op wrote something"
  rr_ok L8 "exit 0 already recorded; rec_inventory unchanged; no archive or audit record"
}
test_L9_the_live_failed_shape_on_a_synced_record() {
  local out rc before jsum mode
  rr_setup_L8 L9
  rr_journal phase=failed:launching rollback=none-new-record-kept
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  before=$(rec_inventory)
  for mode in check write; do
    if [ "$mode" = check ]; then out=$(rr_run --check); rc=$?; else out=$(rr_write); rc=$?; fi
    expect_code 0 "$rc" "L9 $mode"$'\n'"$out"
    assert_contains "$out" 'already recorded' "L9 $mode"
    assert_contains "$out" 'journal_proof=failed-open' "L9 $mode"
    assert_contains "$out" 'stopped_proof=ok' "L9 $mode"
  done
  [ "$before" = "$(rec_inventory)" ] || fail "L9: something was written"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "L9: the journal changed"
  rr_ok L9 "--check and write exit 0 already recorded with journal_proof=failed-open and stopped_proof=ok; nothing written"
}
test_L9b_the_live_complete_shape_with_the_agent_alive() {
  local out rc before jsum mode
  rr_setup_L8 L9b
  rr_alive
  rr_journal phase=complete
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  before=$(rec_inventory)
  for mode in check write; do
    if [ "$mode" = check ]; then out=$(rr_run --check); rc=$?; else out=$(rr_write); rc=$?; fi
    expect_code 0 "$rc" "L9b $mode"$'\n'"$out"
    assert_contains "$out" 'already recorded' "L9b $mode"
    assert_contains "$out" 'journal_proof=complete' "L9b $mode"
    assert_contains "$out" 'stopped_proof=agent_not_proven_stopped' "L9b $mode"
    [ "$mode" != check ] || assert_contains "$out" 'write_would=already recorded' "L9b: --check must predict the write's no-op"
  done
  [ "$before" = "$(rec_inventory)" ] || fail "L9b: something was written"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "L9b: the journal changed"
  [ -z "$(rr_sendkeys)" ] || fail "L9b: lifecycle input was sent"
  rr_ok L9b "--check and write exit 0 already recorded with journal_proof=complete and stopped_proof=agent_not_proven_stopped; --check predicts write_would=already recorded; nothing written; send-keys empty"
}
test_L10_a_failed_launch_journal_with_the_agent_stopped() {
  local out rc jsum psum
  rr_setup_L10 L10
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  psum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior")
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L10"$'\n'"$out"
  rr_assert_l1 L10 "$out" "$RR_DIR/prior.meta"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "L10: the journal changed"
  [ "$psum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior")" ] || fail "L10: .meta-prior changed"
  rr_ok L10 "exit 0 as L1; journal and .meta-prior unchanged; published lines are the renewal's"
}
test_L11_an_uncommitted_file_under_a_new_directory_is_counted() {
  local out rc
  rr_make_f L11
  printf 'scratch\n' > "$RR_DIR/wt/lib/scratch.py"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L11"$'\n'"$out"
  assert_contains "$out" 'rule_c_entry=lib added=1 tracked_newly_covered=1 untouched=1 uncommitted_newly_covered=1' "L11"
  assert_contains "$out" 'added_uncommitted_newly_covered=1' "L11"
  grep -qx 'rule_c_entry=lib added=1 tracked_newly_covered=1 untouched=1 uncommitted_newly_covered=1' "$(rr_audits)" || fail "L11: audit record"
  grep -qx 'added_uncommitted_newly_covered=1' "$(rr_audits)" || fail "L11: audit record total"
  [ "$(cat "$RR_DIR/wt/lib/scratch.py")" = scratch ] || fail "L11: the copy changed"
  rr_ok L11 "uncommitted_newly_covered=1 and added_uncommitted_newly_covered=1 in the output and audit record; copy unchanged"
}
test_L12_a_stale_spawn_lock_is_reclaimed() {
  local out rc jsum psum
  rr_setup_L10 L12
  jsum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")
  psum=$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior")
  rr_start_spawn_lock_holder
  rr_stop_spawn_lock_holder
  [ -d "$RR_DIR/home/state/.spawn-$RR_ID.lock" ] || fail "L12: the stale lock was not left behind"
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L12"$'\n'"$out"
  rr_assert_l1 L12 "$out" "$RR_DIR/prior.meta"
  [ ! -e "$RR_DIR/home/state/.spawn-$RR_ID.lock" ] || fail "L12: the spawn lock remains after the run"
  [ "$jsum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch")" ] || fail "L12: the journal changed"
  [ "$psum" = "$(rr_sha "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior")" ] || fail "L12: .meta-prior changed"
  rr_ok L12 "exit 0 as L10 over a dead holder's spawn lock; no spawn lock remains"
}
test_L13_check_names_a_pending_reconcile() {
  local out rc before
  rr_setup_L13 L13
  before=$(rec_inventory)
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "L13"$'\n'"$out"
  assert_contains "$out" "pending_audit=$RR_L13_AUDIT result=pending state=untouched-staged" "L13"
  printf '%s\n' "$out" | grep -qxF "write_would=reconcile-pending:${RR_L13_AUDIT##*/}" \
    || fail "L13: expected write_would=reconcile-pending:${RR_L13_AUDIT##*/} with no refusal"$'\n'"$out"
  assert_contains "$out" 'verdict_basis=pre-reconcile' "L13"
  assert_contains "$out" "manifest_sha256=$(rr_msha)" "L13"
  assert_contains "$out" "command: bin/fm-control.sh $RR_ID rerecord-slot --manifest-sha $(rr_msha) --note" "L13"
  assert_not_contains "$out" 'already recorded' "L13"
  [ "$before" = "$(rec_inventory)" ] || fail "L13: --check wrote something"
  rr_expect_write_rolls_back_the_crash L13
  rr_ok L13 "pending untouched-staged audit, HEAD moved inside scope: --check prints write_would=reconcile-pending naming the audit record, the verdict_basis line, the digest and the command, and writes nothing; the write then rolls the crash back and publishes"
}
test_L14_check_pending_rollback_with_a_live_agent() {
  local out rc
  rr_setup_L13 L14
  rr_alive
  rr_check_pending L14 untouched-staged
  rr_expect_bare_pending_verdict L14
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "L14: the write was expected to refuse"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: agent_not_proven_stopped' "L14 write"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = rolled-back ] || fail "L14: the write did not roll the crash back first (audit '$(rr_field "$RR_L13_AUDIT" result)')"
  rr_expect_rollback_tail L14 "$out" "$RR_L13_AUDIT"
  rr_ok L14 "pending untouched-staged audit, HEAD moved, agent alive: --check prints only write_would=reconcile-pending:<audit> with stopped_proof and verdict_basis lines, writes nothing; the write rolls the crash back, then refuses agent_not_proven_stopped and its tail names the rolled-back audit and the restored record"
}
test_L15_check_pending_recovery_with_a_live_agent() {
  rr_setup_crashed L15
  rr_alive
  rr_check_pending L15 untouched-staged
  rr_expect_bare_pending_verdict L15
  rr_expect_write_keeps_the_crash L15 published-recovered
  rr_ok L15 "pending untouched-staged audit, manifest and HEAD unchanged, agent alive: --check prints only write_would=reconcile-pending:<audit> with stopped_proof and verdict_basis lines; the write recovers the crash and exits 0 already recorded"
}
test_L16_check_pending_superseded_new_with_a_live_agent() {
  rr_setup_crashed L16
  printf 'x_note=1\n' >> "$RR_META"
  rr_alive
  rr_check_pending L16 superseded-new
  rr_expect_bare_pending_verdict L16
  rr_expect_write_keeps_the_crash L16 superseded-new
  rr_ok L16 "pending superseded-new audit, agent alive: --check prints only write_would=reconcile-pending:<audit> with stopped_proof and verdict_basis lines; the write relabels the audit superseded-new and exits 0 already recorded"
}
# An exit-0 no-op after step 3 recovered a crashed write names the closed published-recovered audit record.
test_L19_an_already_recorded_run_names_the_audit_it_reconciled() {
  local out rc
  rr_setup_crashed L19-closed
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "L19 closed"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: already recorded" "L19 closed"
  assert_contains "$out" "rerecord-slot $RR_ID: before finding it already recorded, this run reconciled earlier interrupted runs: audit $RR_L13_AUDIT published-recovered (the audit was closed with the record left as published); no manifest, copy or journal was changed" "L19 closed"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = published-recovered ] || fail "L19 closed: the audit is '$(rr_field "$RR_L13_AUDIT" result)'"
  rr_ok L19 "an already-recorded run after a recovered crash closes the audit as published-recovered and names it"
}
test_E1_relaunch_after_rerecord_adopts() {
  local out rc sum
  rr_make_f E1
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "E1 rerecord"$'\n'"$out"
  sum=$(rr_sha "$RR_MANIFEST")
  # The frozen F stops the agent as server-dead; a proven-gone tmux endpoint is replaced only on Herdr, so the relaunch
  # step is staged on a dead pane in the same endpoint. The server-dead attempt is recorded as an observation.
  out=$(rr_relaunch); rc=$?
  rr_record E1-server-dead observation "relaunch on the frozen server-dead endpoint after rerecord: exit $rc; $(printf '%s\n' "$out" | grep -E '^error:' | head -n 2 | tr '\n' ' ')"
  assert_not_contains "$out" 'slot adoption refused' "E1: adoption refused on the server-dead attempt"
  rr_dead_pane
  out=$(rr_relaunch); rc=$?
  expect_code 0 "$rc" "E1 relaunch"$'\n'"$out"
  assert_not_contains "$out" 'slot adoption refused' "E1"
  [ "$(journal_field "$RR_DIR" "$RR_ID" phase)" = complete ] || fail "E1: the journal is not complete"
  [ "$(cat "$RR_DIR/fake/command")" = claude ] || fail "E1: no new agent"
  [ "$sum" = "$(rr_sha "$RR_MANIFEST")" ] || fail "E1: the manifest changed"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "E1: the provisioner ran"
  rr_ok E1 "relaunch after rerecord exits 0, journal complete, new agent alive, no adoption refusal, manifest unchanged, sentinel empty (relaunch staged on a dead pane rather than server-dead; see report)"
}
test_E2_relaunch_without_rerecord_refuses_base_mismatch() {
  local out rc before
  rr_make_f E2
  rr_dead_pane
  before=$(rr_sha "$RR_META")
  out=$(rr_relaunch); rc=$?
  [ "$rc" != 0 ] || fail "E2: the relaunch was admitted"$'\n'"$out"
  assert_contains "$out" 'base_mismatch' "E2"
  [ "$before" = "$(rr_sha "$RR_META")" ] || fail "E2: the record changed"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "E2: the provisioner ran"
  rr_ok E2 "relaunch on F refuses base_mismatch; record unchanged; sentinel empty"
}
# The replay and the write run one content-proof sequence: on the same renewed manifest, the replay against the
# pre-write record gives the write's own verdict, its report lines when admitted and its refusal when refused.
test_RP1_the_replay_and_the_write_give_one_content_verdict() {
  local out rc line reason
  rr_make_f RP1
  rr_replay_before_write RP1
  [ "$(printf '%s\n' "$RR_REPLAY" | head -n 1)" = ok ] || fail "RP1: the replay refused the admitted renewal: $RR_REPLAY"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "RP1 write"$'\n'"$out"
  [ "$(printf '%s\n' "$RR_REPLAY" | wc -l | tr -d ' ')" -gt 1 ] || fail "RP1: the replay printed no report lines: $RR_REPLAY"
  while IFS= read -r line; do
    printf '%s\n' "$out" | grep -qxF -- "$line" || fail "RP1: the write did not print the replay's report line '$line'"$'\n'"$out"
  done < <(printf '%s\n' "$RR_REPLAY" | sed -n '2,$p')
  rr_setup_H6 RP1-refused
  rr_replay_before_write RP1-refused
  reason=${RR_REPLAY%%$'\t'*}
  [ "$reason" = scope_entry_not_own_work ] || fail "RP1: the replay did not refuse the untouched entry: $RR_REPLAY"
  [ "$(printf '%s\n' "$RR_REPLAY" | wc -l | tr -d ' ')" = 1 ] || fail "RP1: the replay refusal is not one line: $RR_REPLAY"
  rr_expect_refusal RP1-refused "$reason: ${RR_REPLAY#*$'\t'};"
  rr_ok RP1 "on one renewed manifest the replay gives the write's verdict: ok with the write's report lines, and the write's refusal reason and detail"
}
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

control_relaunch_test_cases=(
test_rec_inventory_oracle_rejects_both_mutants
test_journal_verdict_classes
test_L1_publishes_the_renewal
test_L2_a_rolled_back_journal_is_judged_by_the_stopped_proof
test_L3_a_second_run_is_a_no_op
test_L4_check_reports_without_writing
test_L4b_check_with_a_live_spawn_lock_holder
test_L5_a_narrowing_releases_the_old_entry
test_L6_side_branch_paths_are_labelled
test_L7_a_nested_new_file_admits_its_deepest_tracked_directory
test_L8_a_hand_synced_record_is_a_no_op
test_L9_the_live_failed_shape_on_a_synced_record
test_L9b_the_live_complete_shape_with_the_agent_alive
test_L10_a_failed_launch_journal_with_the_agent_stopped
test_L11_an_uncommitted_file_under_a_new_directory_is_counted
test_L12_a_stale_spawn_lock_is_reclaimed
test_L13_check_names_a_pending_reconcile
test_L14_check_pending_rollback_with_a_live_agent
test_L15_check_pending_recovery_with_a_live_agent
test_L16_check_pending_superseded_new_with_a_live_agent
test_L19_an_already_recorded_run_names_the_audit_it_reconciled
test_E1_relaunch_after_rerecord_adopts
test_E2_relaunch_without_rerecord_refuses_base_mismatch
test_RP1_the_replay_and_the_write_give_one_content_verdict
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
)
control_relaunch_run "$@"
