#!/usr/bin/env bash
# fm-control rerecord-slot seam, post-publish, and reconciliation tests (split from tests/fm-control-rerecord-slot.test.sh).
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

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

test_S1a_identity_verdict() {
  rr_setup_H1 S1a-H1
  rr_shim_allow fm_slot_rerecord_identity_verdict ok
  rr_control_run S1a H1
  rr_ok S1a "H1 under the allow: the other-owner manifest's base and scope were published, audit published"
}

test_S1b_identity_and_adopt_verdicts() {
  local id
  for id in H2 N5 N6; do
    "rr_setup_$id" "S1b-$id"
    rr_shim_allow fm_slot_rerecord_identity_verdict ok
    rr_shim fm-slot-provision-lib.sh "$rr_adopt_verdict_allow"
    rr_control_run S1b "$id"
  done
  rr_ok S1b "H2, N5 and N6 under the allows: the foreign-copy, released and other-branch manifests were published"
}

test_S2_adopt_records() {
  rr_setup_H10 S2-H10
  rr_shim_allow fm_slot_adopt_records ok
  rr_control_run S2 H10
  rr_ok S2 "H10 under the allow: the shadowed pointer's base and scope were published"
}

test_S3_base_verdict() {
  local id
  for id in H3 H4 H5 N11 N12 N13; do
    "rr_setup_$id" "S3-$id"
    rr_shim_allow fm_slot_rerecord_base_verdict ok
    rr_control_run S3 "$id"
  done
  rr_ok S3 "H3, H4, H5, N11, N12 and N13 under the allow: each wrong base was published"
}

test_S4_scope_verdict() {
  local id
  for id in H6 H7 H8 H17 N14 N15 N16; do
    "rr_setup_$id" "S4-$id"
    rr_shim_allow fm_slot_rerecord_scope_verdict ok
    rr_control_run S4 "$id"
  done
  rr_ok S4 "H6, H7, H8, H17, N14, N15 and N16 under the allow: each wrong scope was published"
}

test_S5_prove_stopped() {
  local id
  for id in H11 H19 H19b; do
    "rr_setup_$id" "S5-$id"
    rr_shim_allow fm_slot_rerecord_prove_stopped
    rr_control_run S5 "$id"
    [ -z "$(rr_sendkeys)" ] || fail "S5/$id: lifecycle input was sent"
    [ "$(cat "$RR_DIR/fake/command")" = claude ] || fail "S5/$id: the agent was stopped"
  done
  rr_ok S5 "H11, H19 and H19b under the allow: written under a live agent; send-keys still empty and the agent still alive"
}

test_S6_binding() {
  rr_setup_H14 S6-H14
  rr_shim_allow fm_slot_rerecord_binding_ok
  rr_control_run S6 H14 --manifest-sha "$RR_STALE_SHA" --note "$RR_NOTE"
  rr_ok S6 "H14 under the allow: published against bytes the operator never named"
}

test_S7_inputs_unchanged() {
  local mb
  rr_setup_R1a S7-R1a
  rr_shim_allow fm_slot_rerecord_inputs_unchanged
  rr_control_run S7 R1a
  mb=$(git -C "$RR_DIR/wt" merge-base refs/remotes/origin/main HEAD)
  [ "$mb" != "$RR_M1" ] || fail "S7/R1a: the fixture's merge-base did not move"
  git -C "$RR_DIR/wt" diff --name-only "$RR_M1" HEAD | grep -qx docs.txt || fail "S7/R1a: docs.txt is not in the fixture's diff"
  rr_assert_published S7-R1a "$RR_M1" src lib tools/x.sh
  rr_setup_R4 S7-R4
  rr_shim_allow fm_slot_rerecord_inputs_unchanged
  rr_control_run S7 R4
  ! grep -qx 'x_note=1' "$RR_META" || fail "S7/R4: the appended line survived"
  rr_ok S7 "R1a: base M1 published while the fixture's merge-base is $mb and docs.txt is uncovered; R4: the appended line is gone"
}

# The design expected R1b under S7 to reach the post-publish adoption check; the rebind's own digest binding
# (fm_slot_rerecord_binding_ok, which also reads the manifest bytes) refuses it first. Either way it is not an S7 result.
test_S7_R1b_defense_in_depth() {
  local out rc where
  rr_setup_R1b S7-R1b
  rr_shim_allow fm_slot_rerecord_inputs_unchanged
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] && [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] \
    || fail "S7/R1b: expected a refusal that leaves the prior record"$'\n'"$out"
  case "$out" in
    *'refused: manifest_sha_mismatch'*) where="the rebind's digest binding refused manifest_sha_mismatch before publish (audit $(rr_results))" ;;
    *'refused: adopt_postcheck_failed'*) where="the post-publish adoption check refused and rolled back (audit $(rr_results))" ;;
    *) fail "S7/R1b: an unexpected refusal"$'\n'"$out" ;;
  esac
  rr_record S7-R1b observation "R1b under S7: $where; defense in depth, not an S7 result"
  rr_pass S7-R1b "S7-R1b: defense-in-depth observation recorded"
}

test_S8_rollback() {
  local out rc p
  rr_setup_R2 S8-R2; rr_rollback_noop; cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(FM_FAKE_PUBLISHED_AUDIT_MV_FAIL=1 rr_write); rc=$?
  [ "$rc" != 0 ] && [ "$(rr_sha "$RR_META")" != "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "S8/R2: the new record did not stay published"$'\n'"$out"
  rr_setup_R3 S8-R3; rr_rollback_noop; cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] && [ "$(rr_sha "$RR_META")" != "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "S8/R3: the new record did not stay published"$'\n'"$out"
  rr_make_f S8-R6b; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" after 1
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
  rr_rollback_noop
  out=$(rr_run --manifest-sha "$(rr_field "$(rr_audit_for "$p")" manifest_sha256)" --note "$RR_NOTE"); rc=$?
  [ "$rc" = 0 ] && case "$out" in *'was rolled back'*'already recorded'*) true ;; *) false ;; esac \
    || fail "S8/R6b: the second run did not take the reconciliation's rollback branch and then the no-op"$'\n'"$out"
  [ "$(rr_sha "$RR_META")" != "$p" ] || fail "S8/R6b: the crashed write was rolled back"$'\n'"$out"
  rr_make_f S8-R9a; rr_signal_in_postcheck TERM; rr_rollback_noop; cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" = 143 ] && [ "$(rr_sha "$RR_META")" != "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "S8/R9a: the new record did not stay published"$'\n'"$out"
  rr_ok S8 "R2, R3, R6b and R9a with a no-op rollback: the new record stays published after the failure or signal"
}

test_S9_precheck() {
  local out rc
  rr_setup_R5 S9-R5
  rr_shim_allow fm_slot_rerecord_precheck
  out=$(rr_write); rc=$?
  [ "$(rr_count "$(rr_archives)")" = 1 ] && [ "$(rr_results)" = rolled-back ] || fail "S9/R5: expected the corrupted record published then rolled back"$'\n'"$out"
  assert_contains "$out" adopt_postcheck_failed "S9/R5"
  rr_setup_R5b S9-R5b
  rr_shim_allow fm_slot_rerecord_precheck
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_results)" = published ] && grep -qx 'model=injected' "$RR_META" || fail "S9/R5b: the altered model= line was not published"$'\n'"$out"
  rr_ok S9 "R5: an archive exists and audit rolled-back from adopt_postcheck_failed; R5b: the altered model= line was published"
}

test_S10_authorized() {
  local id
  for id in H13a H13b N17; do
    "rr_setup_$id" "S10-$id"
    rr_shim_allow fm_slot_rerecord_authorized
    rr_control_run S10 "$id"
  done
  RR_TASK_ID=; RR_ACTOR=
  rr_ok S10 "H13a, H13b and N17 under the allow: published by a worker, by a session without the lock, and by the supervision branch"
}

test_S11_note() {
  rr_setup_H13c S11-H13c
  rr_shim_allow fm_slot_rerecord_note_ok
  rr_control_run S11 H13c --manifest-sha "$(rr_msha)"
  grep -qx 'note=""' "$(rr_audits)" || fail "S11: the audit record does not carry an empty note"
  rr_ok S11 "H13c under the allow: published with an empty note in the audit record"
}

test_S12_journal_disposition() {
  local id jsum
  for id in H12 H12b H21; do
    "rr_setup_$id" "S12-$id"
    jsum=$(cat "$RR_DIR/home/state/$RR_ID.control-relaunch" 2>/dev/null | shasum -a 256)
    rr_shim_allow fm_slot_rerecord_journal_disposition
    rr_control_run S12 "$id"
    [ "$jsum" = "$(cat "$RR_DIR/home/state/$RR_ID.control-relaunch" 2>/dev/null | shasum -a 256)" ] || fail "S12/$id: the journal changed"
  done
  rr_ok S12 "H12, H12b and H21 under the allow: published during an in-flight or unreadable journal; journal bytes unchanged"
}

test_S13_shape() {
  local id
  for id in H15 N1 N3; do
    "rr_setup_$id" "S13-$id"
    rr_shim_allow fm_slot_rerecord_prove_shape
    rr_control_run S13 "$id"
  done
  rr_ok S13 "H15, N1 and N3 under the allow: the local-only, double-kind and refused-provisioning records were rewritten"
}

test_S14a_own_line_is_everything() {
  local out rc
  rr_setup_L6 S14a
  rr_shim fm-slot-provision-lib.sh "fm_slot_own_line_paths() { git -C \"\$1\" log --name-only -z --format= \"\$2..\$3\"; }"
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S14a"$'\n'"$out"
  ! printf '%s\n' "$out" | grep -q '^side_branch_' || fail "S14a: a side-branch line was printed"
  ! grep -q '^side_branch_' "$(rr_audits)" || fail "S14a: a side-branch line was recorded"
  rr_ok S14a "L6 with every changed path on the own line: no side-branch line printed or recorded (L6's assertion fails)"
}

test_S14b_own_line_is_nothing() {
  local out rc
  rr_setup_L6 S14b
  rr_shim fm-slot-provision-lib.sh 'fm_slot_own_line_paths() { return 0; }'
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S14b"$'\n'"$out"
  printf '%s\n' "$out" | grep -qx 'side_branch_only=tools/x.sh paths=1/1' || fail "S14b: tools/x.sh is not labelled side-branch-only"$'\n'"$out"
  rr_ok S14b "L6 with an empty own line: tools/x.sh is listed as side-branch-only (L6's assertion fails)"
}

test_S15_reconcile() {
  local out rc p a
  rr_make_f S15-R6b; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" after 1; a=$(rr_audit_for "$p")
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
  rr_reconcile_noop
  out=$(rr_run --manifest-sha "$(rr_field "$a" manifest_sha256)" --note "$RR_NOTE"); rc=$?
  expect_code 0 "$rc" "S15/R6b: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R6b: the shimmed run did not reach the no-op"
  [ "$(rr_sha "$RR_META")" != "$p" ] || fail "S15/R6b: the crashed write was rolled back"$'\n'"$out"
  rr_setup_R6d S15-R6d; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" after 2; a=$(rr_audit_for "$p")
  RR_CONTROL=; rr_reconcile_noop
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_count "$(rr_audits)")" = 2 ] && printf '%s\n' "$(rr_results)" | grep -q published \
    || fail "S15/R6d: the shimmed run did not publish its own write"$'\n'"$out"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "S15/R6d: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_setup_R6d S15-R6e; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" before 2; a=$(rr_audit_for "$p")
  RR_CONTROL=; rr_reconcile_noop
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S15/R6e: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R6e: the shimmed run did not reach the no-op"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "S15/R6e: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_make_f S15-R7; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" before 1; a=$(rr_audit_for "$p")
  rr_reconcile_noop
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_count "$(rr_audits)")" = 2 ] || fail "S15/R7: the shimmed run did not publish its own write"$'\n'"$out"
  [ "$(rr_field "$a" result)" = pending ] && rr_leftovers | grep -q "^\.$RR_ID\.meta\.rerecord\." \
    || fail "S15/R7: the audit record left pending with the staged file remaining was not observed"$'\n'"$out"
  rr_make_f S15-R9d; rr_term_runs_trap_with_child || true; p=$(rr_sha "$RR_META"); rr_signal_run; a=$(rr_audit_for "$p")
  rr_reconcile_noop
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S15/R9d: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R9d: the shimmed run did not reach the no-op"
  [ "$(rr_field "$a" result)" = pending ] || fail "S15/R9d: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_ok S15 "with a no-op reconciliation: R6b stays published against the changed manifest, R6d and R6e stay rolling-back, R7 stays pending with its staged file, R9d stays pending"
}

test_S16_pending_state() {
  local out rc p a
  rr_make_f S16
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  printf 'x_note=1\n' >> "$RR_META"
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_pending_state() { printf "untouched-staged\n"; }'
  out=$(rr_write); rc=$?
  ! grep -qx 'x_note=1' "$RR_META" || fail "S16: the other writer's line survived"$'\n'"$out"
  a=$(rr_audit_for "$p")
  [ "$(rr_field "$a" result)" = rolled-back ] || fail "S16: the crashed write was not rolled back (audit '$(rr_field "$a" result)')"
  rr_ok S16 "R6c with every record read as untouched-staged: the post-publish check fails, the rollback restores P and the other writer's line is gone"
}

test_S17_strand() {
  local id
  for id in H9 H9b; do
    "rr_setup_$id" "S17-$id"
    rr_shim_allow fm_slot_rerecord_prove_no_strand
    rr_control_run S17 "$id"
    rr_slot_lines | grep -qx 'slot_owned_path=src' && fail "S17/$id: src was not released"
  done
  rr_ok S17 "H9 and H9b under the allow: the narrowing is published and src/other.txt's uncommitted edit lies outside the new scope"
}

test_S18_launch() {
  rr_setup_H20 S18-H20
  rr_shim_allow fm_slot_rerecord_prove_no_launch
  rr_control_run S18 H20
  [ "$(cat "$RR_DIR/home/state/.spawn-$RR_ID.lock/pid")" = "$RR_HOLDER_PID" ] && kill -0 "$RR_HOLDER_PID" || fail "S18: the helper lost the lock"
  rr_stop_spawn_lock_holder
  rr_ok S18 "H20 under the allow: published while the live helper holds the spawn lock"
}

test_S19_archive_readback() {
  local out rc
  rr_make_f S19-R10
  make_cp_corrupt_stub "$RR_DIR"
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_archive_verified() { return 0; }'
  out=$(FM_FAKE_CP_CORRUPT_GLOB='*/slot-rerecord/prior-meta.*' rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_results)" = published ] || fail "S19: the record was not published"$'\n'"$out"
  [ "$(rr_sha "$(rr_archives)")" != "$(rr_field "$(rr_audits)" prior_sha256)" ] || fail "S19: the archive is intact"
  rr_ok S19 "R10 with the read-back comparison removed: published while the archive's sha256 is not P"
}

test_S20_publishing_rolls_back() {
  local p a
  rr_make_f S20-R9d
  if ! rr_term_runs_trap_with_child; then
    rr_record S20 unverified "this bash holds TERM until the foreground child exits, so the publishing window cannot be entered"
    rr_pass S20 "S20: unverified on this bash"; return 0
  fi
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_trap_action() { case "${1:-}" in staged) echo discard ;; published|publishing) echo rollback ;; committing|restoring) echo keep ;; *) echo none ;; esac; }'
  p=$(rr_sha "$RR_META")
  rr_signal_run
  a=$(rr_audit_for "$p")
  ! rr_agrees "$a" || fail "S20: audit_agrees held"
  [ "$(rr_field "$a" result)" = rolled-back ] && [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] \
    || fail "S20: expected the staged bytes under a rolled-back audit record"
  rr_ok S20 "R9d with publishing mapped to rollback: the trap rolls back, the pending mv lands, staged bytes stand under a rolled-back audit record"
}

test_S21_backlog_close() {
  rr_setup_H22 S21-H22
  rr_shim_allow fm_slot_rerecord_prove_no_backlog_close
  rr_control_run S21 H22
  rr_ok S21 "H22 under the allow: published while the backlog close is pending"
}

test_S22_committing_rolls_back() {
  local p a
  rr_make_f S22-R9e
  if ! rr_term_runs_trap_with_child; then
    rr_record S22 unverified "this bash holds TERM until the foreground child exits, so the committing window cannot be entered"
    rr_pass S22 "S22: unverified on this bash"; return 0
  fi
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_trap_action() { case "${1:-}" in staged) echo discard ;; published|committing) echo rollback ;; publishing|restoring) echo keep ;; *) echo none ;; esac; }'
  p=$(rr_sha "$RR_META")
  rr_signal_run result=published
  a=$(rr_audit_for "$p")
  ! rr_agrees "$a" || fail "S22: audit_agrees held"
  [ "$(rr_field "$a" result)" = published ] && [ "$(rr_sha "$RR_META")" = "$p" ] \
    || fail "S22: expected the prior record under a published audit record"
  rr_ok S22 "R9e with committing mapped to rollback: the trap restores P, the late commit rename lands, P stands under a published audit record"
}

# SF4's control: remove only the post-publish comparison (the second fm_slot_rerecord_inputs_unchanged call).
test_SF4c_post_publish_comparison() {
  rr_setup_SF4head SF4c
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_inputs_unchanged() { local n; n=\$(cat '$RR_DIR/inputs-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/inputs-calls'; if [ \"\$n\" = 1 ]; then real_fm_slot_rerecord_inputs_unchanged \"\$@\" || return; bash '$RR_DIR/hook-sf4.sh' >/dev/null 2>&1; return 0; fi; return 0; }"
  rr_control_run SF4c SF4-head
  rr_ok SF4c "SF4-head with only the post-publish comparison removed: published with a stale HEAD; audit published"
}

test_SF4_owner_reread_alone_refuses() {
  rr_setup_SF4owner SF4-owner-reread
  rr_skip_post_publish_comparison
  rr_expect_postcheck_rollback SF4-owner-reread
  assert_contains "$RR_OUT" "the live manifest no longer names this task's lease: owner_mismatch" "SF4-owner-reread: the refusal must come from the owner re-read"
  rr_ok SF4-owner-reread "owner changed after the rebind, post-publish comparison removed: the owner re-read alone refuses adopt_postcheck_failed naming the lease (owner_mismatch); rolled back, audit rolled-back"
}

test_SF4o_control_owner_reread() {
  rr_setup_SF4owner SF4o
  rr_skip_post_publish_comparison
  rr_shim_allow fm_slot_rerecord_identity_verdict ok
  rr_control_run SF4o SF4-owner-reread
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["owner_id"])' "$RR_MANIFEST")" = other-task ] \
    || fail "SF4o: the fixture's manifest does not name the other owner"
  rr_ok SF4o "SF4-owner-reread with the owner re-read also removed: published while the live manifest names another owner (adoption never compares owner); audit published"
}

# L13's control: drop the pending audit names after the reconciliation reports them, which restores the old no-op claim.
test_S23_check_pending_noop_claim() {
  local out rc
  rr_setup_L13 S23-L13
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_reconcile_pending
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_reconcile_pending() { real_fm_slot_rerecord_reconcile_pending "$@" || return; FM_RR_PENDING=; }'
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "S23/L13: the shimmed --check did not finish"$'\n'"$out"
  assert_contains "$out" "pending_audit=$RR_L13_AUDIT result=pending state=untouched-staged" "S23/L13"
  assert_contains "$out" 'write_would=already recorded' "S23/L13: the shimmed --check did not claim the no-op"
  assert_not_contains "$out" 'manifest_sha256=' "S23/L13"
  assert_not_contains "$out" 'command: ' "S23/L13"
  RR_CONTROL=
  rr_expect_write_rolls_back_the_crash S23-L13
  rr_ok S23 "L13 with the pending names dropped: --check claims write_would=already recorded with no digest or command, while the write rolls the crash back and publishes"
}

# L15's control: the fixture's copy of the verb appends the pre-reconcile refusal to the pending verdict, which turns
# L15's verdict line red while the write never refuses.
test_S24_check_pending_refusal_suffix() {
  rr_setup_crashed S24-L15
  rr_alive
  rr_shim fm-slot-provision-lib.sh ':'
  python3 - "$RR_DIR/shim-root/bin/fm-control.sh" <<'PY' || fail "S24: the fixture's copy of the verb has no bare pending verdict to replace"
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
old = '[ "$launch_proof" != ok ] || would="reconcile-pending:$FM_RR_PENDING"'
new = '[ "$launch_proof" != ok ] || { case $would in refuse:*) would="reconcile-pending:$FM_RR_PENDING;$would" ;; *) would="reconcile-pending:$FM_RR_PENDING" ;; esac; }'
if text.count(old) != 1:
    sys.exit(1)
open(path, "w", encoding="utf-8").write(text.replace(old, new))
PY
  rr_check_pending S24-L15 untouched-staged
  printf '%s\n' "$RR_OUT" | grep -qxF "write_would=reconcile-pending:${RR_L13_AUDIT##*/};refuse:agent_not_proven_stopped" \
    || fail "S24/L15: the fixture's verb did not append the refusal"$'\n'"$RR_OUT"
  RR_CONTROL=
  rr_expect_write_keeps_the_crash S24-L15 published-recovered
  rr_ok S24 "L15 with the refusal suffix injected: --check claims write_would=reconcile-pending:<audit>;refuse:agent_not_proven_stopped while the write recovers the crash and exits 0 already recorded"
}

# The r9 once-check controls: S20, S22 and S7/R1b each end through the once-check, so a planted duplicate fails them.
test_S25_once_check_fails_S20_S22_and_S7_R1b() {
  rr_once_control test_S7_R1b_defense_in_depth S25-S7-R1b
  if rr_term_runs_trap_with_child; then
    rr_once_control test_S20_publishing_rolls_back S25-S20
    rr_once_control test_S22_committing_rolls_back S25-S22
    rr_ok S25 "S7/R1b, S20 and S22 each fail with the once-check message when one outcome line is planted twice, and pass without it"
  else
    rr_record S25 unverified "this bash holds TERM until the foreground child exits, so S20 and S22 skip their runs and have no output to plant in"
    rr_ok S25 "S7/R1b fails with the once-check message when one outcome line is planted twice, and passes without it; S20 and S22 are unverified on this bash, which holds TERM until the foreground child exits"
  fi
}

control_relaunch_test_cases=(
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
test_S1a_identity_verdict
test_S1b_identity_and_adopt_verdicts
test_S2_adopt_records
test_S3_base_verdict
test_S4_scope_verdict
test_S5_prove_stopped
test_S6_binding
test_S7_inputs_unchanged
test_S7_R1b_defense_in_depth
test_S8_rollback
test_S9_precheck
test_S10_authorized
test_S11_note
test_S12_journal_disposition
test_S13_shape
test_S14a_own_line_is_everything
test_S14b_own_line_is_nothing
test_S15_reconcile
test_S16_pending_state
test_S17_strand
test_S18_launch
test_S19_archive_readback
test_S20_publishing_rolls_back
test_S21_backlog_close
test_S22_committing_rolls_back
test_SF4c_post_publish_comparison
test_SF4_owner_reread_alone_refuses
test_SF4o_control_owner_reread
test_S23_check_pending_noop_claim
test_S24_check_pending_refusal_suffix
test_S25_once_check_fails_S20_S22_and_S7_R1b
)
control_relaunch_run "$@"
