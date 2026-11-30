#!/usr/bin/env bash
# Core loop tests for bin/fm-landing-loop.py (serial admission, conflicts, direct-PR updates, backoff, reconcile, status fail-closed).
set -u

FM_LANDING_LOOP_TMP_PREFIX=fm-landing-loop-tests
# shellcheck source=tests/fm-landing-loop-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-landing-loop-helpers.sh"

test_serial_admission_updates_one_clean_stale_pr_at_a_time() {
  local dir="$TMP_ROOT/serial" home="$TMP_ROOT/serial/home" shim="$TMP_ROOT/serial/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info1 info2 wt1 head1 tip1 wt2 head2 tip2
  info1=$(make_git_pair "$dir/repo1" "fm/task-a" "a.txt" "main1.txt" 0)
  read -r wt1 head1 tip1 <<< "$info1"
  info2=$(make_git_pair "$dir/repo2" "fm/task-b" "b.txt" "main2.txt" 0)
  read -r wt2 head2 tip2 <<< "$info2"
  local url1="https://github.com/example/repo/pull/101"
  local url2="https://github.com/example/repo/pull/102"
  fm_write_meta "$home/state/task-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/task-a" "worktree=$wt1" "pr=$url1"
  fm_write_meta "$home/state/task-b.meta" "kind=ship" "mode=no-mistakes" "branch=fm/task-b" "worktree=$wt2" "pr=$url2"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url1": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head1", "headRefName": "fm/task-a", "baseRefName": "main", "baseRefOid": "$tip1", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}},
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head2", "headRefName": "fm/task-b", "baseRefName": "main", "baseRefOid": "$tip2", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head1": {"base_commit": {"sha": "$tip1"}, "behind_by": 2},
    "$head2": {"base_commit": {"sha": "$tip2"}, "behind_by": 3}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  local plan_out
  plan_out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '.tasks | length == 2 and .[0].task == "task-a" and .[0].action == "update" and .[1].action == "update"' <<<"$plan_out" >/dev/null \
    || fail "plan must list both clean behind PRs in PR-number order: $plan_out"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile \
    || fail "first step must succeed"
  "$JQ_BIN" -e '.tasks["task-a"].action == "inflight" and .tasks["task-b"].action == "update"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "serial admission must start only task-a while leaving task-b queued"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" wait_for_inflight_done "$home" || fail "detached update worker must finish"
  grep -q "$wt1 rerun" "$dir/nm.log" || fail "no-mistakes rerun must have run in task-a worktree"
  grep -q -- "--pipeline-priority merge-train fm-landing-update-task-a" "$dir/nm.log.duration" || fail "rerun must pass --pipeline-priority merge-train"
  pass "landing loop admits one clean stale-base PR at a time in PR-number order and reaps completion"
}

test_conflict_holds_and_emits_single_wake() {
  local dir="$TMP_ROOT/conflict" home="$TMP_ROOT/conflict/home" shim="$TMP_ROOT/conflict/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/task-c" "shared.txt" "unused.txt" 1)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/103"
  fm_write_meta "$home/state/task-c.meta" "kind=ship" "mode=no-mistakes" "branch=fm/task-c" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/task-c", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "conflict step must exit 0"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "repeat conflict step must exit 0"
  [ ! -e "$dir/nm.log" ] || fail "conflicting PR must never launch no-mistakes rerun"
  "$JQ_BIN" -e '.tasks["task-c"].action == "conflict"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "local merge-tree conflict must classify task as conflict"
  local wakes
  wakes=$(grep -c "landing-loop task-c:" "$home/state/.wake-queue" 2>/dev/null || echo 0)
  assert_equals "1" "$wakes" "conflict must emit exactly one deduplicated check wake per head"
  pass "conflicting stale-base PR is held without launching a rerun and wakes Main once"
}

test_conflict_then_failed_update_wakes_for_each_kind() {
  local dir="$TMP_ROOT/conflict-then-fail" home="$TMP_ROOT/conflict-then-fail/home" shim="$TMP_ROOT/conflict-then-fail/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/task-k" "shared.txt" "unused.txt" 1)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/110"
  fm_write_meta "$home/state/task-k.meta" "kind=ship" "mode=no-mistakes" "branch=fm/task-k" "worktree=$wt" "pr=$url"
  write_gh_data() {  # <tip>
    cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/task-k", "baseRefName": "main", "baseRefOid": "$1", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$1"}, "behind_by": 1}
  }
}
JSON
  }
  write_gh_data "$tip"
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 1
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "conflict step must exit 0"
  "$JQ_BIN" -e '.tasks["task-k"].action == "conflict"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "conflicting head must classify as conflict first"
  # The base drops the conflicting change, so the same head now merges cleanly and its update fails.
  git -C "$wt" checkout -q main
  git -C "$wt" revert --no-edit HEAD >/dev/null
  git -C "$wt" push -q origin main
  local new_tip
  new_tip=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q fm/task-k
  write_gh_data "$new_tip"
  PATH="$shim:$PATH" FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" python3 "$LOOP" step --no-reconcile \
    || fail "update step must exit 0"
  PATH="$shim:$PATH" FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" wait_for_inflight_done "$home" \
    || fail "failing update worker must finish"
  grep -q "$wt rerun" "$dir/nm.log" || fail "clean head must launch the failing rerun"
  grep -q "landing-loop task-k: .*has merge conflicts" "$home/state/.wake-queue" \
    || fail "conflict must wake Main"
  grep -q "landing-loop task-k: base update for .* failed" "$home/state/.wake-queue" \
    || fail "a failed update on a head that already raised a conflict wake must still wake Main"
  pass "conflict and failed-update wakes for the same head are deduplicated per kind, so neither hides the other"
}

test_direct_pr_updates_server_side_without_mutating_worktree() {
  local dir="$TMP_ROOT/direct" home="$TMP_ROOT/direct/home" shim="$TMP_ROOT/direct/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/direct-a" "direct.txt" "main-direct.txt" 0)
  read -r wt head tip <<< "$info"
  # Place both an ignored local file and an unpushed local commit in the task worktree:
  # server-side update-branch bound to expected_head_sha must leave both untouched and never publish the local commit.
  printf 'ignored-secret\n' > "$wt/.gitignore"
  printf 'local ignored value\n' > "$wt/ignored-secret"
  printf 'local unpushed work\n' > "$wt/unpushed.txt"
  git -C "$wt" add .gitignore unpushed.txt
  git -C "$wt" commit -q -m 'local unpushed commit'
  local local_head
  local_head=$(git -C "$wt" rev-parse HEAD)
  local url="https://github.com/example/repo/pull/104"
  fm_write_meta "$home/state/direct-a.meta" "kind=ship" "mode=direct-PR" "branch=fm/direct-a" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "update_log": "$dir/update.log",
  "update_advance_head": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/direct-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  PATH="$shim:$PATH" FM_LANDING_LOOP_UPDATE_POLL_SECS=3 FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "direct-PR step must exit 0"
  PATH="$shim:$PATH" FM_LANDING_LOOP_UPDATE_POLL_SECS=3 wait_for_inflight_done "$home" || fail "direct-PR update must finish"
  grep -Fq "api -X PUT repos/example/repo/pulls/104/update-branch -f expected_head_sha=$head" "$dir/update.log" \
    || fail "direct-PR must call GitHub server-side update-branch bound to expected_head_sha=$head"
  assert_equals "$local_head" "$(git -C "$wt" rev-parse HEAD)" "direct-PR server-side update must never mutate local worktree HEAD"
  assert_equals "local ignored value" "$(cat "$wt/ignored-secret")" "direct-PR update must never overwrite ignored local files"
  assert_equals "$head" "$(git --git-dir="$dir/repo/origin.git" rev-parse refs/heads/fm/direct-a)" "unpushed local commit must never be pushed to origin"
  # Also verify that if update-branch returns 202 but the forge head never advances, the worker fails into backoff and wakes Main once.
  local dir2="$TMP_ROOT/direct-stall" home2="$TMP_ROOT/direct-stall/home" shim2="$TMP_ROOT/direct-stall/shim"
  mkdir -p "$home2/state" "$home2/config" "$home2/data"
  local url2="https://github.com/example/repo/pull/109"
  fm_write_meta "$home2/state/direct-stall.meta" "kind=ship" "mode=direct-PR" "branch=fm/direct-a" "worktree=$wt" "pr=$url2"
  cat > "$dir2/gh.json" <<JSON
{
  "update_log": "$dir2/update.log",
  "prs": {
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/direct-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim2" "$dir2/gh.json"
  PATH="$shim2:$PATH" FM_LANDING_LOOP_UPDATE_POLL_SECS=1 FM_HOME="$home2" python3 "$LOOP" step --no-reconcile || fail "stalled direct-PR step must exit 0"
  PATH="$shim2:$PATH" FM_LANDING_LOOP_UPDATE_POLL_SECS=1 wait_for_inflight_done "$home2" || fail "stalled direct-PR update must finish"
  PATH="$shim2:$PATH" FM_LANDING_LOOP_UPDATE_POLL_SECS=1 FM_HOME="$home2" python3 "$LOOP" step --no-reconcile || fail "post-stall step must exit 0"
  "$JQ_BIN" -e '.tasks["direct-stall"].action == "backoff"' "$home2/state/.landing-loop/state.json" >/dev/null \
    || fail "direct-PR update whose head never advances must enter backoff"
  local stall_wakes
  stall_wakes=$(grep -c "landing-loop direct-stall:" "$home2/state/.wake-queue" 2>/dev/null || echo 0)
  assert_equals "1" "$stall_wakes" "stalled direct-PR update must wake Main once"
  pass "direct-PR proves merge-tree, updates server-side via expected_head_sha, waits for head advance, and fails into backoff + wake if stalled"
}

test_dirty_no_mistakes_worktree_held_without_wake() {
  local dir="$TMP_ROOT/dirty" home="$TMP_ROOT/dirty/home" shim="$TMP_ROOT/dirty/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/dirty-a" "u.txt" "main-u.txt" 0)
  read -r wt head tip <<< "$info"
  printf 'dirty uncommitted\n' > "$wt/dirty.txt"
  local url="https://github.com/example/repo/pull/106"
  fm_write_meta "$home/state/dirty-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/dirty-a" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/dirty-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "dirty step must exit 0"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "repeat dirty step must exit 0"
  "$JQ_BIN" -e '.tasks["dirty-a"].action == "held"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "dirty no-mistakes worktree must be held"
  [ ! -e "$dir/nm.log" ] || fail "dirty worktree must never launch no-mistakes rerun"
  if grep -q "landing-loop dirty-a:" "$home/state/.wake-queue" 2>/dev/null; then
    fail "a held dirty checkout is neither a conflict nor a failed update and must not wake Main"
  fi
  pass "dirty no-mistakes worktree is held without launching rerun or waking Main"
}

test_unreadable_nm_status_fails_closed() {
  local dir="$TMP_ROOT/nm-status-fail" home="$TMP_ROOT/nm-status-fail/home" shim="$TMP_ROOT/nm-status-fail/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/status-fail" "sf.txt" "main-sf.txt" 0)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/107"
  fm_write_meta "$home/state/status-fail.meta" "kind=ship" "mode=no-mistakes" "branch=fm/status-fail" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/status-fail", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  exit 127
fi
printf 'unexpected rerun\n' >> "$dir/nm.log"
exit 0
SH
  chmod +x "$shim/no-mistakes"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "status-fail step must exit 0"
  "$JQ_BIN" -e '.tasks["status-fail"].action == "busy"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "unreadable/timed-out no-mistakes axi status must fail closed as busy"
  [ ! -e "$dir/nm.log" ] || fail "must not launch rerun when no-mistakes axi status fails"
  # Zero-exit error response with no status: field must also fail closed as busy.
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'error: daemon unavailable\n'
  exit 0
fi
printf 'unexpected rerun\n' >> "$dir/nm.log"
exit 0
SH
  chmod +x "$shim/no-mistakes"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "zero-exit error step must exit 0"
  "$JQ_BIN" -e '.tasks["status-fail"].action == "busy"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "zero-exit status response without status: field must fail closed as busy"
  [ ! -e "$dir/nm.log" ] || fail "must not launch rerun on zero-exit error status response"
  # outcome: passed without status:, alongside this branch's status: running, or a run whose
  # branch is unreadable, must stay busy.
  for payload in $'outcome: passed\n' $'status: running\nbranch: fm/status-fail\noutcome: passed\n' $'status: running\n'; do
    cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf '%s' "$payload"
  exit 0
fi
printf 'unexpected rerun\n' >> "$dir/nm.log"
exit 0
SH
    chmod +x "$shim/no-mistakes"
    PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "outcome-only step must exit 0"
    "$JQ_BIN" -e '.tasks["status-fail"].action == "busy"' "$home/state/.landing-loop/state.json" >/dev/null \
      || fail "status answer without this branch's terminal status must fail closed as busy: $payload"
  done
  [ ! -e "$dir/nm.log" ] || fail "must not launch rerun when status is missing or running"
  # A sibling crew's running pipeline answered for the shared repository is not this task's run.
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: running\nbranch: fm/sibling-crew\n'
  exit 0
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
  local sibling_out
  sibling_out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '.tasks[0].action == "update"' <<<"$sibling_out" >/dev/null \
    || fail "another branch's running pipeline must not hold this task busy, got: $sibling_out"
  # Terminal status ci_monitor_interrupted must be recognized as idle (eligible for update).
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'run:\n  status: ci_monitor_interrupted\n  branch: fm/status-fail\n'
  exit 0
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
  local plan_out
  plan_out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '.tasks[0].action == "update"' <<<"$plan_out" >/dev/null \
    || fail "ci_monitor_interrupted must be treated as terminal/eligible, got: $plan_out"
  pass "no-mistakes axi status fails closed on exit error, statusless or branchless answers, and this branch's live run; ignores a sibling branch's run; treats ci_monitor_interrupted as terminal"
}

test_checked_out_branch_mismatch_refuses_rerun() {
  local dir="$TMP_ROOT/branch-mismatch" home="$TMP_ROOT/branch-mismatch/home" shim="$TMP_ROOT/branch-mismatch/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/task-saved" "saved.txt" "main-saved.txt" 0)
  read -r wt head tip <<< "$info"
  # Check out a different branch in the worktree while an active run targets that checked-out branch.
  git -C "$wt" checkout -q -b fm/other-active
  local url="https://github.com/example/repo/pull/111"
  fm_write_meta "$home/state/task-saved.meta" "kind=ship" "mode=no-mistakes" "branch=fm/task-saved" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/task-saved", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: running\nbranch: fm/other-active\n'
  exit 0
fi
printf 'unexpected rerun on %s\n' "\$(git rev-parse --abbrev-ref HEAD)" >> "$dir/nm.log"
exit 0
SH
  chmod +x "$shim/no-mistakes"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "mismatch step must exit 0"
  "$JQ_BIN" -e '.tasks["task-saved"].action == "busy"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "worktree checked out on a different branch must fail closed as busy"
  [ ! -e "$dir/nm.log" ] || fail "branch mismatch must never launch no-mistakes rerun"
  # Now switch back to fm/task-saved for admission, but simulate switching to fm/other-active
  # DURING the fm-duration/fm-cpu-pass admission wait; the post-admission guard must refuse rerun.
  git -C "$wt" checkout -q fm/task-saved
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: completed\nbranch: fm/task-saved\n'
  exit 0
fi
printf 'unexpected post-admission rerun on %s\n' "\$(git rev-parse --abbrev-ref HEAD)" >> "$dir/nm.log"
exit 0
SH
  chmod +x "$shim/no-mistakes"
  cat > "$shim/switch-during-wait.py" <<PY
#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
cmd = args[args.index("--") + 1:]
subprocess.run(["git", "checkout", "-q", "fm/other-active"], check=True)
sys.exit(subprocess.run(cmd).returncode)
PY
  chmod +x "$shim/switch-during-wait.py"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/switch-during-wait.py" \
    FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "switch-during-wait step must exit 0"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/switch-during-wait.py" \
    wait_for_inflight_done "$home" || fail "post-admission mismatch worker must finish"
  [ ! -e "$dir/nm.log" ] || fail "branch switch during admission wait must never reach real no-mistakes rerun"
  "$JQ_BIN" -e '.backoff["task-saved"] != null' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "post-admission branch mismatch must fail into backoff"
  pass "checked-out branch mismatch fails closed both before and after admission wait and never runs no-mistakes rerun against another branch"
}

test_failed_wake_write_retries_on_next_pass() {
  local dir="$TMP_ROOT/wake-retry" home="$TMP_ROOT/wake-retry/home"
  mkdir -p "$home/state" "$home/config" "$home/data" "$dir/run" "$dir/run2"
  printf '{"rc": 1, "detail": "simulated failure"}\n' > "$dir/run/result.json"
  printf '{"rc": 1, "detail": "marker write failure"}\n' > "$dir/run2/result.json"
  FM_HOME="$home" python3 - "$LOOP" "$home" "$dir/run" "$dir/run2" <<'PY' || fail "pending wake retry check failed"
import importlib.util, os, sys
from pathlib import Path

loop_path, home_dir, run_dir, run_dir2 = sys.argv[1:]
spec = importlib.util.spec_from_file_location("fm_landing_loop", loop_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

home = mod.Home()
state = {
    "inflight": {
        "task-w": {
            "task": "task-w",
            "pr": "https://github.com/example/repo/pull/114",
            "head": "a" * 40,
            "run_dir": run_dir,
        }
    }
}
calls = []
orig_emit = mod.emit_wake_once
def flaky_emit(h, sd, task, pr, head, kind, message, state_path=None):
    calls.append((task, kind))
    return len(calls) >= 2

mod.emit_wake_once = flaky_emit
mod.reap_inflight(home, state)
assert len(calls) == 1, f"expected 1 emit attempt, got {calls}"
assert state.get("pending_wakes"), f"failed wake must remain pending for retry: {state}"
mod.reap_inflight(home, state)
assert len(calls) == 2, f"expected retry emit attempt on next pass, got {calls}"
assert not state.get("pending_wakes"), f"delivered wake must be cleared from pending_wakes: {state}"

# Real queue append succeeds while marker write fails (unwritable marker path);
# restoring marker path lets retry recognize the queued alert and clear pending_wakes without duplicate append.
mod.emit_wake_once = orig_emit
marker = home.root / "emitted-wakes.log"
marker.parent.mkdir(parents=True, exist_ok=True)
marker.mkdir()  # directory at marker file path forces marker append failure after queue append succeeds
state2 = {
    "inflight": {
        "task-m": {
            "task": "task-m",
            "pr": "https://github.com/example/repo/pull/115",
            "head": "b" * 40,
            "run_dir": run_dir2,
        }
    }
}
mod.reap_inflight(home, state2)
assert state2.get("pending_wakes"), f"marker failure must keep alert pending: {state2}"
queue_path = home.state / ".wake-queue"
assert queue_path.is_file() and queue_path.read_text(encoding="utf-8").count("landing-loop task-m:") == 1
marker.rmdir()
mod.reap_inflight(home, state2)
assert not state2.get("pending_wakes"), f"already-queued alert must clear pending_wakes after marker recovery: {state2}"
assert queue_path.read_text(encoding="utf-8").count("landing-loop task-m:") == 1
PY
  pass "failed wake writes stay pending and retry until delivered, and already-queued alerts clear cleanly once the marker recovers"
}

run_update_deadline_case() (
  local mode=$1 dir="$TMP_ROOT/deadline-$1" limit=3
  local home="$dir/home" shim="$dir/shim" info wt head tip run_dir result log cpid
  mkdir -p "$home/state" "$home/config" "$home/data" "$shim"
  info=$(make_git_pair "$dir/repo" "fm/timeout-a" "t.txt" "main-t.txt" 0)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/108"
  fm_write_meta "$home/state/timeout-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/timeout-a" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/timeout-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {"$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}}
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  cat > "$shim/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "$1" = axi ] && [ "$2" = status ]; then
  printf 'status: completed\nbranch: %s\n' "$(git rev-parse --abbrev-ref HEAD)"
  exit 0
fi
printf '%s\n' "$$" > "$DEADLINE_FIXTURE/child.pid"
exec sleep 20
SH
  chmod +x "$shim/no-mistakes"
  cat > "$shim/fake-duration.py" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root = Path(os.environ["DEADLINE_FIXTURE"])
mode = os.environ["DEADLINE_CASE"]
marker = (b"fm-cpu-pass: pipeline-start admitted: counted=1 need=10 budget=20 "
          b"reservation=3 slack=4 runs_measured=5 priority=merge-train\n")


def await_file(name):
    deadline = time.monotonic() + 14
    while not (root / name).exists():
        if time.monotonic() >= deadline:
            sys.exit(f"fixture did not get {name}")
        time.sleep(0.02)


(root / "wrapper-started").touch()


def start_client():
    child = subprocess.Popen(sys.argv[sys.argv.index("--") + 1:], start_new_session=True,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def forward(_sig, _frame):
        (root / "terminated").touch()
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass

    signal.signal(signal.SIGTERM, forward)
    return child


child = start_client() if mode in ("zero", "negative") else None
if mode in ("wait", "wait-hung", "pending", "default-wait", "zero", "negative"):
    if mode == "pending":
        os.write(1, marker)  # A valid line from the wrong stream must not start a clock.
        os.write(2, b"not an admission: " + b"x" * (1024 * 1024) + marker)
        os.write(2, b'progress: "fm-landing-update-timeout-a elapsed=2.0s output_bytes=0 tree_cpu=0.00s"\n')
    os.write(2, b"fm-cpu-pass: pipeline-start waiting: priority=merge-train\n")
    (root / "waiting").touch()
    await_file("grant")
    os.write(2, b"fm-cpu-pass: pipeline-start waiting: priority=merge-train\n")
if mode == "refused":
    os.write(2, b"fm-cpu-pass: pipeline-start refused: fixture census unreadable\n")
    sys.exit(125)
if mode in ("stdout", "stderr", "wait-hung"):
    sink = sys.stdout.buffer if mode == "stdout" else sys.stderr.buffer
    sink.write(b"fixture bulk output\n" * 65536)
    sink.flush()
if mode == "claimed":
    os.write(2, b"fm-cpu-pass: pipeline-start: this start was admitted by its enclosing start (pid 42); not queued again\n")
elif mode == "stderr":
    # Deliberately write the marker in two parts after flooding stderr.
    os.write(2, marker[:26])
    time.sleep(0.08)
    os.write(2, marker[26:])
else:
    os.write(2, marker)

def progress(elapsed):
    os.write(2, f'progress: "fm-landing-update-timeout-a elapsed={elapsed:.1f}s output_bytes=0 tree_cpu=0.00s"\n'.encode())


if mode.startswith("orphan-"):
    # Outlive the wrapper and keep both descriptors busy until this fixture releases us.
    child_code = r"""
import os, sys, time
from pathlib import Path
root = Path(sys.argv[1])
(root / 'orphan-ready').touch()
limit = time.monotonic() + 10
while not (root / 'release-orphan').exists() and time.monotonic() < limit:
    try:
        os.write(1, b'progress: pipe holder\n')
        os.write(2, b'progress: pipe holder\n')
    except BrokenPipeError:
        pass
    time.sleep(0.002)
(root / 'orphan-released').touch()
"""
    subprocess.Popen([sys.executable, "-c", child_code, str(root)], start_new_session=True)
    await_file("orphan-ready")

if mode in ("hung", "wait-hung", "default-hung", "closed", "claimed", "write-fail", "orphan-term", "zero", "negative"):
    if child is None:
        child = start_client()
    if mode == "closed":
        os.close(1)
        os.close(2)
        (root / "closed").touch()
    if mode == "wait-hung":
        await_file("progress")
        progress(1)
        deadline = time.monotonic() + 6
        while child.poll() is None and time.monotonic() < deadline:
            os.write(1, b'progress: "fm-landing-update-timeout-a elapsed=5.0s output_bytes=0 tree_cpu=0.00s"\n' * 32)
            os.write(2, b'progress: "fm-landing-update-wrong-task elapsed=5.0s output_bytes=0 tree_cpu=0.00s"\n')
            os.write(2, marker)
            progress(1)  # A replay is not a new progress event.
            time.sleep(0.002)
    sys.exit(child.wait())

if mode == "slow":
    for index in range(1, 5):
        await_file(f"tick-{index}")
        progress(200 * index)
if mode in ("wait", "slow", "default-wait"):
    await_file("finish")
print("Rerun started for fm/timeout-a 01ADMISSION0001", flush=True)
PY
  cat > "$shim/sitecustomize.py" <<'PY'
# Advance only the detached worker's clock, not the wrapper, the test observer,
# or the foreground step. Short selector wakes let a silent pipe see a clock jump.
import os
import selectors
import sys
import time
from pathlib import Path

if sys.argv[1:2] == ["_update"]:
    root = Path(os.environ["DEADLINE_FIXTURE"])
    monotonic = time.monotonic

    def fixture_clock():
        value = (root / "clock").read_text().strip()
        return monotonic() if value == "real" else float(value)

    time.monotonic = fixture_clock
    mode = os.environ["DEADLINE_CASE"]
    if mode in ("open-fail", "write-fail"):
        actual_open = Path.open

        class FullLog:
            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def write(self, _):
                raise OSError(28, "fixture disk full")

        def open_log(path, *args, **kwargs):
            if path.name != "output.log":
                return actual_open(path, *args, **kwargs)
            if mode == "open-fail":
                raise PermissionError("fixture log open refused")
            return FullLog()

        Path.open = open_log

    class FixtureSelector(selectors.DefaultSelector):
        def select(self, timeout=None):
            if timeout is not None:
                # Only deadline scheduling yields less than the 1 s process-exit poll.
                if 0 < timeout < 0.75 and not (root / "near-deadline").exists():
                    (root / "near-deadline").touch()
                timeout = min(timeout, 0.04)
            return super().select(timeout)

    selectors.DefaultSelector = FixtureSelector
PY
  step_with_fixture() {
    PATH="$shim:$PATH" PYTHONPATH="$shim${PYTHONPATH:+:$PYTHONPATH}" FM_HOME="$home" FM_TEST_SEAM=1 \
      python3 "$LOOP" step --no-reconcile
  }
  export FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" DEADLINE_FIXTURE="$dir" DEADLINE_CASE="$mode"
  unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  case "$mode" in
    default-*|slow) unset FM_LANDING_LOOP_UPDATE_TIMEOUT ;;
    zero) limit=0; export FM_LANDING_LOOP_UPDATE_TIMEOUT="$limit" ;;
    negative) limit=-1; export FM_LANDING_LOOP_UPDATE_TIMEOUT="$limit" ;;
    invalid) export FM_LANDING_LOOP_UPDATE_TIMEOUT=not-an-integer ;;
    *) export FM_LANDING_LOOP_UPDATE_TIMEOUT="$limit" ;;
  esac
  advance_clock() {
    printf '%s\n' "$1" > "$dir/clock-next" && mv "$dir/clock-next" "$dir/clock"
  }
  await_event() {
    fm_test_wait_until --inactivity 8 --progress-file "$dir" --progress-file "$result" \
      -- test -f "$dir/$1" || fail "$mode never observed $1: $(cat "$result" 2>/dev/null)"
  }
  print_result() {
    printf '%s: ' "$mode"
    cat "$result" 2>/dev/null || printf 'no result\n'
  }
  await_log() {
    fm_test_wait_until --inactivity 8 --progress-file "$log" --progress-file "$result" \
      -- grep -q "$1" "$log" || fail "$mode never logged $1: $(cat "$result" 2>/dev/null)"
  }
  case "$mode" in
    wait|wait-hung|pending|hung|claimed|refused|stdout|stderr|write-fail|orphan-*) advance_clock real ;;
    default-wait) advance_clock 0 ;;
    *) advance_clock 10000 ;;
  esac || fail "setting fixture clock"
  if [ "$mode" = invalid ]; then
    if step_with_fixture > "$dir/error" 2>&1; then
      fail "non-integer override must fail configuration parsing"
    fi
    grep -q 'ValueError.*not-an-integer' "$dir/error" || fail "non-integer override failed for a different reason"
    [ ! -e "$dir/wrapper-started" ] || fail "invalid override started a wrapper"
    pass "landing rerun deadline: $mode"
    return
  fi
  step_with_fixture || fail "$mode initial step must succeed"
  run_dir=$("$JQ_BIN" -er '.inflight["timeout-a"].run_dir' "$home/state/.landing-loop/state.json") || fail "missing in-flight record"
  result="$run_dir/result.json" log="$run_dir/output.log"
  case "$mode" in
    wait|wait-hung|pending|default-wait|zero|negative)
      await_event waiting
      if [ "$mode" = default-wait ]; then
        advance_clock 10000 || fail "advancing default queue clock"
      else
        # This real interval also reproduces the launch-relative bug on the base.
        if [ "$limit" -gt 0 ]; then sleep "$((limit + 1))"; else sleep 0.2; fi
      fi
      if [ -e "$result" ] || [ -e "$dir/terminated" ]; then
        print_result
        fail "$mode wrapper terminated in the admission queue"
      fi
      if [ "$mode" = pending ]; then
        step_with_fixture || fail "second step while queued must succeed"
        # The later pass must preserve this exact lock generation, not launch a replacement.
        # shellcheck disable=SC2016 # jq expands its own parameter.
        "$JQ_BIN" -e --arg path "$run_dir" '.inflight["timeout-a"].run_dir == $path and .tasks["timeout-a"].action == "inflight" and (.backoff | length) == 0' \
          "$home/state/.landing-loop/state.json" >/dev/null || fail "queued update lost its in-flight slot"
        [ "$(find "${run_dir%/*}" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" = 1 ] || fail "duplicate update launched"
        grep -q '^fm-cpu-pass: pipeline-start waiting:' "$log" || fail "queue wait must be visible before completion"
      fi
      advance_clock 10000 || fail "freezing clock at grant"
      touch "$dir/grant" ;;
  esac
  case "$mode" in
    wait|default-wait|slow)
      await_log '^fm-cpu-pass: pipeline-start admitted: '
      case "$mode" in
        wait) advance_clock 10002.5 && await_event near-deadline ;;
        default-wait) advance_clock 10239.5 && await_event near-deadline ;;
        slow)
          local tick
          for tick in 1 2 3 4; do
            advance_clock "$((10000 + 200 * tick))" || fail "advancing productive client clock"
            touch "$dir/tick-$tick"
            await_log "^progress: .*elapsed=$((200 * tick))[.]0s "
            [ ! -e "$result" ] || fail "productive client lost its slot"
          done
          advance_clock 11000 ;;
      esac || fail "advancing clock after admission"
      touch "$dir/finish" ;;
    wait-hung)
      await_log '^fm-cpu-pass: pipeline-start admitted: '
      await_event child.pid
      advance_clock 10001 || fail "advancing admitted clock"
      touch "$dir/progress"
      await_log '^progress: .*elapsed=1[.]0s '
      advance_clock 10003.5 || fail "approaching inactivity limit after real progress"
      await_event near-deadline
      [ ! -e "$result" ] || fail "terminated before the admitted limit"
      advance_clock 10004 || fail "advancing admitted clock to the renewed limit" ;;
    default-hung)
      await_log '^fm-cpu-pass: pipeline-start admitted: '
      await_event child.pid
      advance_clock 10239.5 || fail "approaching default limit"
      await_event near-deadline
      [ ! -e "$result" ] && [ ! -e "$dir/terminated" ] || fail "default killed before 240 seconds after admission"
      advance_clock 10240 || fail "advancing admitted clock to the default limit" ;;
    closed)
      await_log '^fm-cpu-pass: pipeline-start admitted: '
      await_event closed
      await_event child.pid
      advance_clock 10003 || fail "advancing clock after output closes" ;;
  esac
  if [[ "$mode" = orphan-* ]]; then
    await_event orphan-ready
    fm_test_wait_until --inactivity 4 --progress-file "$result" -- test -f "$result" \
      || fail "result blocked behind an unrelated pipe holder"
    [ ! -e "$dir/orphan-released" ] || fail "pipe holder already exited before worker completed"
    touch "$dir/release-orphan"
    await_event orphan-released
    grep -q '^progress: pipe holder$' "$log" || fail "lost writer output before wrapper exit"
  else
    fm_test_wait_until --inactivity 8 --progress-file "$log" --progress-file "$result" -- test -f "$result" \
      || fail "$mode wrapper did not publish a result"
  fi
  print_result
  case "$mode" in
    hung|wait-hung|default-hung|closed|claimed|write-fail|orphan-term|zero|negative)
      "$JQ_BIN" -e '.rc == 124' "$result" >/dev/null || fail "$mode must record timeout rc 124"
      if [ "$mode" = wait-hung ] || [ "$mode" = default-hung ]; then
        [ "$mode" != default-hung ] || limit=240
        # shellcheck disable=SC2016 # jq expands its own parameter.
        "$JQ_BIN" -e --arg detail "no-mistakes rerun timed out after ${limit}s without progress post-admission" '.detail == $detail' \
          "$result" >/dev/null || fail "$mode must name the post-admission limit"
      fi
      [ -e "$dir/terminated" ] || fail "$mode wrapper must receive SIGTERM"
      cpid=$(cat "$dir/child.pid" 2>/dev/null || true)
      [ -n "$cpid" ] || fail "nested child must have started and written its pid"
      if kill -0 "$cpid" 2>/dev/null; then
        kill -9 "$cpid" 2>/dev/null || true
        fail "nested child pid $cpid survived the update timeout"
      fi
      if [ "$mode" = write-fail ]; then
        "$JQ_BIN" -e '.log_error | contains("fixture disk full")' "$result" >/dev/null || fail "log failure was lost"
      fi
      if [ "$mode" = wait-hung ]; then
        [ "$(grep -c '^fixture bulk output$' "$log")" = 65536 ] || fail "lost stderr before timeout"
        step_with_fixture || fail "reaping timed-out update must succeed"
        "$JQ_BIN" -e '.inflight["timeout-a"] == null and .backoff["timeout-a"] != null' "$home/state/.landing-loop/state.json" >/dev/null \
          || fail "timed-out run must release its slot and enter backoff"
      fi ;;
    refused) "$JQ_BIN" -e '.rc == 125' "$result" >/dev/null || fail "admission refusal must keep its exit status" ;;
    open-fail)
      "$JQ_BIN" -e '.rc == 1 and (.detail | contains("fixture log open refused"))' "$result" >/dev/null \
        || fail "opening a log must fail before launch"
      [ ! -e "$dir/wrapper-started" ] || fail "wrapper started despite missing log" ;;
    *) "$JQ_BIN" -e '.rc == 0 and .detail == "no-mistakes rerun launched" and .run_id == "01ADMISSION0001"' "$result" >/dev/null \
      || fail "$mode must preserve the successful rerun and its ID" ;;
  esac
  case "$mode" in
    wait|stdout|stderr)
      # The reference is the recorded admission stderr from fm-spawn-successor-marker (2026-11-28).
      # Ignore host-specific numbers, not changes to the stream or wire format.
      local format expected_format
      expected_format=$(sed -E 's/=[0-9]+/=N/g' "$ROOT/tests/assets/fm-landing-loop-admission.stderr")
      format=$(grep '^fm-cpu-pass: pipeline-start admitted: ' "$log" | sed -E 's/=[0-9]+/=N/g')
      assert_equals "$expected_format" "$format" "fixture must emit the captured admission format" ;;
  esac
  case "$mode" in
    stdout|stderr)
      [ "$(grep -c '^fixture bulk output$' "$log")" = 65536 ] || fail "lost $mode output" ;;
  esac
  pass "landing rerun deadline: $mode"
)

test_detached_update_timeout_terminates_nested_child() { run_update_deadline_case hung; }
test_wait_does_not_spend_rerun_deadline() { run_update_deadline_case wait; }
test_wait_then_hang_uses_post_admission_deadline() { run_update_deadline_case wait-hung; }
test_waiting_update_keeps_slot() { run_update_deadline_case pending; }
test_default_deadline_starts_after_grant() {
  run_update_deadline_case default-wait && run_update_deadline_case default-hung && run_update_deadline_case slow
}
test_rerun_drains_large_stdout_and_stderr() { run_update_deadline_case stdout && run_update_deadline_case stderr; }
test_rerun_deadline_handles_refusal_eof_and_enclosing_admission() {
  run_update_deadline_case refused && run_update_deadline_case closed && run_update_deadline_case claimed &&
    run_update_deadline_case orphan-natural && run_update_deadline_case orphan-term
}
test_rerun_deadline_preserves_override_edge_values() {
  run_update_deadline_case zero && run_update_deadline_case negative && run_update_deadline_case invalid
}
test_log_failures_do_not_leave_an_untracked_rerun() {
  run_update_deadline_case open-fail && run_update_deadline_case write-fail
}

test_failed_update_backs_off_and_wakes_main_once() {
  local dir="$TMP_ROOT/fail" home="$TMP_ROOT/fail/home" shim="$TMP_ROOT/fail/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/fail-a" "f.txt" "main-f.txt" 0)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/105"
  fm_write_meta "$home/state/fail-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/fail-a" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/fail-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 1
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "step launching failing rerun must exit 0"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" wait_for_inflight_done "$home" || fail "failing update worker must finish"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" python3 "$LOOP" step --no-reconcile || fail "post-failure step must exit 0"
  "$JQ_BIN" -e '.tasks["fail-a"].action == "backoff"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "failed update must enter backoff instead of retrying immediately"
  local wakes
  wakes=$(grep -c "landing-loop fail-a:" "$home/state/.wake-queue" 2>/dev/null || echo 0)
  assert_equals "1" "$wakes" "failed update must emit exactly one wake for the failed head"
  pass "failed update records backoff and wakes Main once"
}

test_step_runs_reconcile_under_stall_rule() {
  local dir="$TMP_ROOT/reconcile" home="$TMP_ROOT/reconcile/home"
  mkdir -p "$home/state" "$home/config" "$home/data" "$dir"
  cat > "$dir/reconcile.sh" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$FM_HOME" "\$FM_PR_READY_RECONCILE_TIMEOUT" > "$dir/ran"
SH
  chmod +x "$dir/reconcile.sh"
  FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step || fail "step must exit 0"
  assert_equals "$home 120" "$(cat "$dir/ran" 2>/dev/null)" "step must run the reconcile helper for this home with the watcher's stall interval"
  "$JQ_BIN" -e '.last_reconcile.rc == 0' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "step must record the reconcile exit status"
  # A silent pass is stopped by the stall rule and its whole process tree dies.
  cat > "$dir/reconcile.sh" <<SH
#!/usr/bin/env bash
sleep 60 &
printf '%s\n' "\$!" > "$dir/child.pid"
wait
SH
  FM_PR_READY_RECONCILE_TIMEOUT=1 FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step \
    || fail "step with a silent reconcile must exit 0"
  "$JQ_BIN" -e '.last_reconcile.rc == 124' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "a silent reconcile must be recorded as stopped for inactivity: $(cat "$home/state/.landing-loop/state.json")"
  local cpid
  cpid=$(cat "$dir/child.pid" 2>/dev/null || true)
  [ -n "$cpid" ] || fail "silent reconcile must have started its child"
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    fail "reconcile child $cpid survived the stall stop"
  fi
  if env -u FM_TEST_SEAM FM_HOME="$home" python3 "$LOOP" step --no-reconcile >/dev/null 2>&1; then
    fail "step --no-reconcile must be refused without FM_TEST_SEAM=1"
  fi
  pass "step runs the reconcile helper under the stall rule, records its status, stops a silent pass with its tree, and refuses --no-reconcile outside the test seam"
}

fm_test_run_cases \
  test_serial_admission_updates_one_clean_stale_pr_at_a_time \
  test_conflict_holds_and_emits_single_wake \
  test_conflict_then_failed_update_wakes_for_each_kind \
  test_direct_pr_updates_server_side_without_mutating_worktree \
  test_dirty_no_mistakes_worktree_held_without_wake \
  test_unreadable_nm_status_fails_closed \
  test_checked_out_branch_mismatch_refuses_rerun \
  test_failed_wake_write_retries_on_next_pass \
  test_detached_update_timeout_terminates_nested_child \
  test_wait_does_not_spend_rerun_deadline \
  test_wait_then_hang_uses_post_admission_deadline \
  test_waiting_update_keeps_slot \
  test_default_deadline_starts_after_grant \
  test_rerun_drains_large_stdout_and_stderr \
  test_rerun_deadline_handles_refusal_eof_and_enclosing_admission \
  test_rerun_deadline_preserves_override_edge_values \
  test_log_failures_do_not_leave_an_untracked_rerun \
  test_failed_update_backs_off_and_wakes_main_once \
  test_step_runs_reconcile_under_stall_rule -- "$@"
