#!/usr/bin/env bash
# fm-control.sh <id> rerecord-slot: crash, race, signal, audit/archive recovery, and post-rebind failure cases.
# Shared fixtures, shims, and assertions live in tests/fm-control-rerecord-slot-helpers.sh.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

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
test_R9f_term_inside_the_adoption_check_redirect_rolls_back() { rr_expect_signal_rollback R9f TERM 143 rr_signal_in_adopt_check; }

# A backgrounded child that closes or redirects its own stdin/stdout/stderr must not inherit duplicated copies of the
# verb's stdout/stderr pipes and hang callers capturing output (e.g. out=$(fm-control.sh ... rerecord-slot)).
test_R9g_rerecord_does_not_leak_extra_stdout_stderr_fds() {
  local bg_pid='' wd='' out rc alive=0
  rr_make_f R9g
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_archive
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_archive() { real_fm_slot_rerecord_archive \"\$@\" || return; /bin/sleep 30 </dev/null >/dev/null 2>&1 & echo \$! > '$RR_DIR/bg.pid'; }"
  (
    sleep 10
    if [ -f "$RR_DIR/bg.pid" ]; then
      printf 'hung\n' > "$RR_DIR/r9g.hung"
      kill "$(cat "$RR_DIR/bg.pid" 2>/dev/null || true)" 2>/dev/null || true
    fi
  ) </dev/null >/dev/null 2>&1 &
  wd=$!
  out=$(rr_write); rc=$?
  kill "$wd" 2>/dev/null || true
  wait "$wd" 2>/dev/null || true
  if [ -f "$RR_DIR/bg.pid" ]; then
    bg_pid=$(cat "$RR_DIR/bg.pid" 2>/dev/null || true)
    if [ -n "$bg_pid" ] && kill -0 "$bg_pid" 2>/dev/null; then
      alive=1
      kill "$bg_pid" 2>/dev/null || true
    fi
  fi
  [ ! -f "$RR_DIR/r9g.hung" ] || fail "R9g: command substitution hung waiting for backgrounded child to close inherited stdout/stderr fd"
  expect_code 0 "$rc" "R9g"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: base " "R9g"
  [ -n "$bg_pid" ] || fail "R9g: background child was never started"
  [ "$alive" = 1 ] || fail "R9g: background child exited before command substitution returned"
  rr_ok R9g "backgrounded child stayed alive while caller stdout/stderr pipe reached EOF immediately"
}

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

# TERM during a step 3 restore rename: the trap keeps the restore in flight and names its audit record for the next run.
test_L22_term_during_a_step_3_restore_rename_names_the_kept_audit() {
  rr_setup_L13 L22
  rr_term_runs_trap_with_child || true
  rr_signal_run
  if [ "$RR_TERM_IMMEDIATE" = 1 ]; then
    expect_code 143 "$RR_RC" "L22"$'\n'"$RR_OUT"
  fi
  assert_contains "$RR_OUT" "error: this run stopped while restoring task $RR_ID's record, so that rename may still land; the record now holds " "L22"
  assert_contains "$RR_OUT" "; the audit record $RR_L13_AUDIT is left rolling-back for the next write run to reconcile; no manifest, copy or journal was changed" "L22"
  assert_not_contains "$RR_OUT" "this run's published record" "L22: a step 3 restore is not this run's publish"
  [ "$(printf '%s\n' "$RR_OUT" | grep -c 'this run stopped')" = 1 ] || fail "L22: the trap line was not printed exactly once"$'\n'"$RR_OUT"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = rolling-back ] || fail "L22: the audit is '$(rr_field "$RR_L13_AUDIT" result)'"
  rr_ok L22 "TERM during a step 3 restore rename (immediate trap: $RR_TERM_IMMEDIATE): the trap keeps it and names the rolling-back audit record once"
}
test_R9e_term_while_the_commit_rename_is_pending() {
  local out rc p a
  rr_make_f R9e
  rr_term_runs_trap_with_child || true
  p=$(rr_sha "$RR_META")
  rr_signal_run result=published
  a=$(rr_audit_for "$p")
  if [ "$RR_TERM_IMMEDIATE" = 1 ]; then
    expect_code 143 "$RR_RC" "R9e first run"$'\n'"$RR_OUT"
  fi
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "R9e: the record does not hold the staged bytes"
  [ "$(rr_field "$a" result)" = published ] || fail "R9e: audit is '$(rr_field "$a" result)'"
  rr_agrees "$a" || fail "R9e: audit disagrees"
  assert_contains "$RR_OUT" "error: this run stopped while committing task $RR_ID's record, so that rename may still land; the record now holds this run's published record; the audit record $a " "R9e: the trap must say the run published and name the audit record"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R9e second"$'\n'"$out"
  assert_contains "$out" 'already recorded' "R9e"
  [ "$(rr_field "$a" result)" = published ] && [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "R9e: second run changed the audit trail"
  rr_ok R9e "first run exit $RR_RC; staged bytes, audit published by the late rename, no restore, audit_agrees; second run unchanged, one archive"
}

test_R10_an_unverified_archive_refuses() {
  local out rc before
  rr_make_f R10
  make_cp_corrupt_stub "$RR_DIR"
  before=$(rec_inventory | head -n 1)
  out=$(FM_FAKE_CP_CORRUPT_GLOB='*/slot-rerecord/prior-meta.*' rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R10: expected a refusal"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: archive_unverified' "R10"
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R10: the record changed"
  [ -z "$(rr_audits)" ] || fail "R10: an audit record was written"
  [ -z "$(rr_leftovers)" ] || fail "R10: a staged file was left"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "R10: the unverified archive was not kept"
  rr_ok R10 "archive_unverified; record unchanged; no audit record; no staged file; the unverified archive kept"
}

test_R11_an_unreadable_audit_record_refuses_until_moved_aside() {
  local out rc p a before
  rr_make_f R11
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" before 1
  a=$(rr_audit_for "$p")
  grep -v '^prior_sha256=' "$a" > "$RR_DIR/a.tmp" && cat "$RR_DIR/a.tmp" > "$a"
  before=$(rec_inventory | head -n 1)
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "R11: expected a refusal"$'\n'"$out"
  assert_contains "$out" "error: slot rerecord refused: rerecord_audit_unreadable: the audit record $a" "R11"
  [ "$before" = "$(rec_inventory | head -n 1)" ] || fail "R11: the record changed"
  mv "$a" "$RR_DIR/moved-aside.record"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "R11 rerun"$'\n'"$out"
  [ "$(rr_results)" = published ] || fail "R11: audit is '$(rr_results)'"
  rr_ok R11 "rerecord_audit_unreadable naming the file; record unchanged; after moving it aside the rerun publishes"
}

# --- review should-fix cases -------------------------------------------------------------------------

test_SF4_head_moved_after_the_rebind() {
  rr_setup_SF4head SF4-head
  rr_expect_postcheck_rollback SF4-head
  rr_expect_restored_tail SF4-head "$RR_OUT"
  assert_not_contains "$RR_OUT" 'reconciled earlier interrupted runs' "SF4-head"
  rr_ok SF4-head "HEAD moved after the rebind returned: adopt_postcheck_failed, rolled back to P, audit rolled-back; the refusal says the run published and then restored the prior record"
}
# SF4-head after an earlier write crashed before its publish: step 3 abandons that audit record, and the refusal names it.
test_SF4_head_after_a_reconciled_crash() {
  local out rc p a
  rr_make_f SF4-head-reconciled
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" before 1
  a=$(rr_audit_for "$p") || fail "SF4-head-reconciled: no audit record after the crash"
  rr_after_rebind "$(rr_hook sf4 "$RR_MERGE_M2_BODY")"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "SF4-head-reconciled: expected a refusal"$'\n'"$out"
  [ "$(rr_sha "$RR_META")" = "$p" ] || fail "SF4-head-reconciled: not rolled back"
  [ "$(rr_results)" = 'abandoned rolled-back' ] || fail "SF4-head-reconciled: audits are '$(rr_results)'"
  rr_expect_restored_tail SF4-head-reconciled "$out"
  assert_contains "$out" "; before publishing, this run reconciled earlier interrupted runs: audit $a abandoned (the audit was closed with the task record left unchanged); no manifest, copy or journal was changed" "SF4-head-reconciled"
  rr_ok SF4-head-reconciled "a crashed earlier write is abandoned in step 3, then HEAD moves after the rebind: the refusal says the run published and restored the prior record and names the abandoned audit"
}
# SF4-head whose restore itself fails: the run says it published its record, that the prior record could not be
# restored, and where the prior record is archived.
test_SF4_head_with_a_failed_restore() {
  local out rc a
  rr_setup_SF4head SF4-head-unrestored
  rr_fail_mktemp '*.meta.rerecord-restore.XXXXXX'
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "SF4-head-unrestored: expected a failure"$'\n'"$out"
  a=$(rr_audits)
  [ "$(rr_count "$a")" = 1 ] || fail "SF4-head-unrestored: expected one audit record, got '$a'"
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "SF4-head-unrestored: the record does not hold the staged bytes"
  assert_contains "$out" "error: this run published task $RR_ID's record and the prior record could not be restored; it is archived at $(rr_field "$a" archive); the audit record $a is rolling-back; no manifest, copy or journal was changed" "SF4-head-unrestored"
  assert_not_contains "$out" "no record, manifest, copy or journal was changed" "SF4-head-unrestored"
  assert_not_contains "$out" "and then restored the prior record" "SF4-head-unrestored"
  [ "$(printf '%s\n' "$out" | grep -c 'could not be restored')" = 1 ] || fail "SF4-head-unrestored: the could-not-restore line was not printed exactly once"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | grep -c 'this run stopped')" = 0 ] || fail "SF4-head-unrestored: the trap printed a kept-rename line after the run reported"$'\n'"$out"
  rr_ok SF4-head-unrestored "the restore after a failed post-publish check cannot stage: the run says it published, that the prior record could not be restored, and names the archive; the record holds the staged bytes"
}
# SF4-head whose restore publish fails: the rollback prints its own error, then the run prints its outcome line once.
test_SF4_head_with_a_failed_restore_publish() {
  local out rc a
  rr_setup_SF4head SF4-head-restore-publish
  rr_wrap fm-backlog-transition-lib.sh fm_backlog_atomic_transition
  rr_shim fm-backlog-transition-lib.sh 'fm_backlog_atomic_transition() { case "${2:-}" in *.meta.rerecord-restore.*) FM_BACKLOG_TRANSITION_ERROR="injected restore publish failure"; return 1 ;; esac; real_fm_backlog_atomic_transition "$@"; }'
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "SF4-head-restore-publish: expected a failure"$'\n'"$out"
  a=$(rr_audits)
  [ "$(rr_count "$a")" = 1 ] || fail "SF4-head-restore-publish: expected one audit record, got '$a'"
  [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] || fail "SF4-head-restore-publish: the record does not hold the staged bytes"
  assert_contains "$out" "error: task $RR_ID's prior record could not be restored (injected restore publish failure); it is archived at $(rr_field "$a" archive)" "SF4-head-restore-publish"
  assert_contains "$out" "error: this run published task $RR_ID's record and the prior record could not be restored; it is archived at $(rr_field "$a" archive); the audit record $a is rolling-back; no manifest, copy or journal was changed" "SF4-head-restore-publish"
  [ "$(printf '%s\n' "$out" | grep -c 'this run stopped')" = 0 ] || fail "SF4-head-restore-publish: the trap printed a kept-rename line after the run reported"$'\n'"$out"
  rr_ok SF4-head-restore-publish "the restore publish after a failed post-publish check fails: the rollback names its error, and the run's outcome line is printed once"
}

# Step 3 closes a first audit record, then the resumed restore of a second one fails: the stop names the first.
test_L20_a_failed_step_3_restore_names_the_audit_closed_before_it() {
  local out rc first
  rr_setup_L13 L20
  first="$(rr_audit_dir)/0-first.record"
  printf 'result=pending\nprior_sha256=%064d\nstaged_sha256=%064d\nprior_block_sha256=x\nstaged_block_sha256=y\n' 0 1 > "$first"
  chmod 600 "$first"
  [ "$(rr_audits | head -n 1)" = "$first" ] || fail "L20: the fixture is vacuous: the first audit record is not read first"
  rr_fail_mktemp '*.meta.rerecord-restore.XXXXXX'
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "L20: expected a failure"$'\n'"$out"
  assert_contains "$out" "error: could not stage the restore of task $RR_ID's record" "L20"
  rr_expect_l20_stop L20 "$out" "$first"
  [ "$(rr_field "$first" result)" = superseded-other ] || fail "L20: the first audit is '$(rr_field "$first" result)'"
  rr_ok L20 "step 3 closes a first audit as superseded-other, then the second's resumed restore fails: the stop names both audits, each once"
}
# L20 with a TERM right after the run stored its rc 2 outcome: the trap prints that stored outcome, still naming both
# audits once each, because the stored outcome carries a marker for the entries rather than a copy of them.
test_TS4_term_after_the_rc_2_outcome_is_stored_names_both_audits_once() {
  local out rc first
  rr_setup_L13 TS4
  first="$(rr_audit_dir)/0-first.record"
  printf 'result=pending\nprior_sha256=%064d\nstaged_sha256=%064d\nprior_block_sha256=x\nstaged_block_sha256=y\n' 0 1 > "$first"
  chmod 600 "$first"
  rr_fail_mktemp '*.meta.rerecord-restore.XXXXXX'
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_report
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_report() { real_fm_slot_rerecord_report "$@"; [ "${1:-}" != err ] || [ -z "$FM_RR_CLOSING" ] || kill -TERM $$; }'
  out=$(rr_write); rc=$?
  [ "$rc" = 143 ] || fail "TS4: expected the TERM exit 143, got $rc"$'\n'"$out"
  rr_expect_l20_stop TS4 "$out" "$first"
  rr_ok TS4 "a TERM right after L20's rc 2 outcome is stored, while the closing marker names the second audit: the printed stop names both audits, each once"
}
test_SF4_owner_changed_after_the_rebind() {
  rr_setup_SF4owner SF4-owner
  rr_expect_postcheck_rollback SF4-owner
  rr_ok SF4-owner "manifest owner_id changed after the rebind returned: adopt_postcheck_failed, rolled back, audit rolled-back"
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
test_R9e_term_while_the_commit_rename_is_pending
test_R9f_term_inside_the_adoption_check_redirect_rolls_back
test_R9g_rerecord_does_not_leak_extra_stdout_stderr_fds
test_L22_term_during_a_step_3_restore_rename_names_the_kept_audit
test_R10_an_unverified_archive_refuses
test_R11_an_unreadable_audit_record_refuses_until_moved_aside
test_SF4_head_moved_after_the_rebind
test_SF4_head_after_a_reconciled_crash
test_SF4_head_with_a_failed_restore
test_SF4_head_with_a_failed_restore_publish
test_L20_a_failed_step_3_restore_names_the_audit_closed_before_it
test_TS4_term_after_the_rc_2_outcome_is_stored_names_both_audits_once
test_SF4_owner_changed_after_the_rebind
test_SF5_term_to_relaunch_leaves_the_launcher_holding_the_spawn_lock
)
control_relaunch_run "$@"
