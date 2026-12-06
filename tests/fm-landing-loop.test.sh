#!/usr/bin/env bash
# Core loop tests for bin/fm-landing-loop.py (selection predicate, circuit breaker, serial admission, conflicts, direct-PR updates, backoff, reconcile, status fail-closed).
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

test_detached_update_timeout_terminates_nested_child() {
  local dir="$TMP_ROOT/timeout-child" home="$TMP_ROOT/timeout-child/home" shim="$TMP_ROOT/timeout-child/shim"
  mkdir -p "$home/state" "$home/config" "$home/data" "$shim"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/timeout-a" "t.txt" "main-t.txt" 0)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/108"
  fm_write_meta "$home/state/timeout-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/timeout-a" "worktree=$wt" "pr=$url"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head", "headRefName": "fm/timeout-a", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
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
  printf 'status: completed\nbranch: %s\n' "\$(git rev-parse --abbrev-ref HEAD)"
  exit 0
fi
printf '%s\n' "\$\$" > "$dir/child.pid"
exec sleep 60
SH
  chmod +x "$shim/no-mistakes"
  cat > "$shim/fake-duration.py" <<PY
#!/usr/bin/env python3
import os, signal, subprocess, sys
args = sys.argv[1:]
cmd = args[args.index("--") + 1:]
child = subprocess.Popen(cmd, start_new_session=True)
def forward(sig, _f):
    try:
        os.killpg(child.pid, signal.SIGTERM)
    except OSError:
        pass
signal.signal(signal.SIGTERM, forward)
sys.exit(child.wait())
PY
  chmod +x "$shim/fake-duration.py"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_LANDING_LOOP_UPDATE_TIMEOUT=1 FM_HOME="$home" python3 "$LOOP" step --no-reconcile \
    || fail "timeout step must exit 0"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_LANDING_LOOP_UPDATE_TIMEOUT=1 wait_for_inflight_done "$home" \
    || fail "timed-out update worker must exit and be reaped"
  local cpid
  cpid=$(cat "$dir/child.pid" 2>/dev/null || true)
  [ -n "$cpid" ] || fail "nested child must have started and written its pid"
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    fail "nested child pid $cpid survived the update timeout"
  fi
  pass "detached update timeout forwards SIGTERM through wrapper and terminates nested child process group"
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

test_selection_takes_only_prs_blocked_by_staleness_alone() {
  local dir="$TMP_ROOT/select" home="$TMP_ROOT/select/home" shim="$TMP_ROOT/select/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip stale
  info=$(make_git_pair "$dir/repo" "fm/sel-ok" "ok.txt" "main-ok.txt" 0)
  read -r wt head tip <<< "$info"
  # The forge's recorded PR base lags the live tip, so verify must be handed the live tip.
  stale=$(git -C "$wt" rev-parse "$tip^")
  local pr=https://github.com/example/repo/pull
  local green='[{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]'
  local red='[{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-27T00:00:00Z"}]'
  local docs_only='[{"__typename": "CheckRun", "name": "Docs", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]'
  # One stale PR per excluded class, numbered below the one qualifying PR (309), so a wrongly
  # admitted PR would take the single serial slot first. Excluded PRs never reach the worktree checks.
  local n task h base rollup views="" compares=""
  for n in 301 302 303 304 305 306 307 308 309; do
    task="sel-$n" h=$(printf '%040d' "$n") base=main rollup=$green
    case $n in
      301) base=fm/other-pr ;;
      306) rollup=$red ;;
      308) rollup=$docs_only ;;
      309) h=$head ;;
    esac
    fm_write_meta "$home/state/$task.meta" "kind=ship" "mode=no-mistakes" "branch=fm/sel-ok" "worktree=$wt" "pr=$pr/$n"
    [ "$n" != 307 ] || printf 'protected=destructive\n' >> "$home/state/$task.meta"
    views+="\"$pr/$n\": {\"view\": {\"state\": \"OPEN\", \"isDraft\": false, \"mergeable\": \"MERGEABLE\", \"mergeStateStatus\": \"BEHIND\", \"headRefOid\": \"$h\", \"headRefName\": \"fm/sel-ok\", \"baseRefName\": \"$base\", \"baseRefOid\": \"$stale\", \"statusCheckRollup\": $rollup}},"
    compares+="\"$h\": {\"base_commit\": {\"sha\": \"$tip\"}, \"behind_by\": 1},"
  done
  write_gh_data() {  # <default_branch JSON value>
    printf '{"default_branch": %s, "required_checks": ["CI"], "prs": {%s}, "compares": {%s}}\n' "$1" "${views%,}" "${compares%,}" > "$dir/gh.json"
  }
  write_gh_data '"main"'
  cat > "$home/fake-verify.json" <<JSON
{
  "$pr/302": {"schema": "fm-review-verification.v1", "ok": false, "error": {"kind": "not-qualified", "message": "uncovered commit group ship, family anthropic; each author family needs an exact-head PASS"}},
  "$pr/303": {"schema": "fm-review-verification.v1", "ok": false, "error": {"kind": "not-qualified", "message": "verdict is FAIL at live head $(printf '%040d' 303) (reader gpt-5.1-codex, report r.md); no later exact-head PASS covers group ship"}},
  "$pr/304": {"schema": "fm-review-verification.v1", "ok": true, "basis": "captain-word", "pr": "$pr/304", "words": "merge 304"}
}
JSON
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" TASKS_AXI_BACKEND=markdown \
    "$ROOT/bin/fm-captain-hold.sh" hold sel-305 --title 'Landing call' --boundary owner-rule-change \
      --if-no 'Keep it unlanded' --reason 'the captain has not chosen' >/dev/null \
    || fail 'could not hold sel-305 for the captain'
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  local plan_out
  plan_out=$(PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '[.tasks[] | {(.task): .action}] | add == {
      "sel-301": "stacked", "sel-302": "unauthorized", "sel-303": "unauthorized", "sel-304": "unauthorized",
      "sel-305": "captain-held", "sel-306": "red-checks", "sel-307": "protected", "sel-308": "waiting-ci", "sel-309": "update"}' \
    <<<"$plan_out" >/dev/null || fail "each excluded class must be skipped and only the qualifying PR updated: $plan_out"
  "$JQ_BIN" -e '.tasks[] | select(.task == "sel-303") | .reason | test("verdict is FAIL")' <<<"$plan_out" >/dev/null \
    || fail "a standing FAIL must be named in the skip reason: $plan_out"
  "$JQ_BIN" -e '.tasks[] | select(.task == "sel-308") | .reason | test("required checks not reported: CI")' <<<"$plan_out" >/dev/null \
    || fail "a required check that never reported must keep the head from counting as green: $plan_out"
  grep -Fq -- "--pr $pr/309 --head $head --task sel-309 --base $tip --json" "$home/fake-verify.log" \
    || fail "verify must be asked about the current head against the live base tip: $(cat "$home/fake-verify.log")"
  # A hold that cannot be read counts as held, even for the PR that otherwise qualifies.
  mv "$home/data/backlog.md" "$home/data/backlog.md.aside"
  mkdir "$home/data/backlog.md"
  plan_out=$(PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '.tasks[] | select(.task == "sel-309") | .action == "captain-held" and (.reason | test("unreadable"))' <<<"$plan_out" >/dev/null \
    || fail "an unreadable captain hold must fail closed: $plan_out"
  rmdir "$home/data/backlog.md"
  mv "$home/data/backlog.md.aside" "$home/data/backlog.md"
  # A default branch the forge will not name fails closed too.
  write_gh_data null
  plan_out=$(PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" python3 "$LOOP" plan --json)
  "$JQ_BIN" -e '.tasks[] | select(.task == "sel-309") | .action == "unreadable"' <<<"$plan_out" >/dev/null \
    || fail "an unreadable default branch must fail closed: $plan_out"
  write_gh_data '"main"'
  PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" \
    python3 "$LOOP" step --no-reconcile || fail "selection step must exit 0"
  "$JQ_BIN" -e '[.tasks[] | select(.action == "inflight")] | length == 1 and .[0].pr == "'"$pr/309"'"' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "the serial slot must go to the qualifying PR: $(cat "$home/state/.landing-loop/state.json")"
  PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    wait_for_inflight_done "$home" || fail "the qualifying update must finish"
  assert_equals 1 "$(grep -c "$wt rerun" "$dir/nm.log")" "only the qualifying PR may be updated"
  if grep -q "landing-loop sel-" "$home/state/.wake-queue" 2>/dev/null; then
    fail "a skipped PR must not wake Main: $(cat "$home/state/.wake-queue")"
  fi
  pass "the loop skips stacked, unauthorized, FAIL, captain-word, held, red, protected and unreported-check PRs and updates the one blocked only by staleness"
}

# Waits until <n> update attempts under <home> have written their results, without running a step.
wait_for_attempt_results() {  # <home> <n>
  local home=$1 n=$2 i=0
  while [ "$i" -lt 100 ]; do
    [ "$(find "$home/state/.landing-loop/runs" -name result.json 2>/dev/null | wc -l | tr -d ' ')" -ge "$n" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_breaker_parks_a_repeated_refusal_and_a_new_head_resets_it() {
  local dir="$TMP_ROOT/breaker" home="$TMP_ROOT/breaker/home" shim="$TMP_ROOT/breaker/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head tip
  info=$(make_git_pair "$dir/repo" "fm/brk" "brk.txt" "main-brk.txt" 0)
  read -r wt head tip <<< "$info"
  local url="https://github.com/example/repo/pull/369"
  fm_write_meta "$home/state/brk.meta" "kind=ship" "mode=no-mistakes" "branch=fm/brk" "worktree=$wt" "pr=$url"
  write_gh_data() {  # <head>
    cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "BEHIND", "headRefOid": "$1", "headRefName": "fm/brk", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$1": {"base_commit": {"sha": "$tip"}, "behind_by": 1}
  }
}
JSON
  }
  write_gh_data "$head"
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 1
  # The same deterministic refusal every time (369), naming a run id that differs per attempt.
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: completed\nbranch: %s\n' "\$(git rev-parse --abbrev-ref HEAD)"
  exit 0
fi
printf '%s %s\n' "\$PWD" "\$*" >> "$dir/nm.log"
n=\$(wc -l < "$dir/nm.log" | tr -d ' ')
printf 'error: rerun picked run 01JRUN%04d head 7f4aed7, not worktree head f5c2c55\n' "\$n" >&2
exit 1
SH
  chmod +x "$shim/no-mistakes"
  brk_step() {
    PATH="$shim:$PATH" FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_HOME="$home" "$@" \
      python3 "$LOOP" step --no-reconcile || fail "breaker step must exit 0"
  }
  local state="$home/state/.landing-loop/state.json"
  brk_step env FM_LANDING_LOOP_RETRY_SECS=0
  wait_for_attempt_results "$home" 1 || fail "first attempt must finish"
  # Retry backoff is zero, so the pass that reaps the first failure admits the second attempt.
  brk_step env FM_LANDING_LOOP_RETRY_SECS=0
  "$JQ_BIN" -e '.tasks.brk.action == "inflight" and (.breaker.brk.failures | length == 1) and (.breaker.brk.parked == null)' "$state" >/dev/null \
    || fail "one failure must be counted without parking: $(cat "$state")"
  wait_for_attempt_results "$home" 2 || fail "second attempt must finish"
  brk_step env FM_LANDING_LOOP_RETRY_SECS=0
  brk_step env FM_LANDING_LOOP_RETRY_SECS=0
  "$JQ_BIN" -e ".tasks.brk.action == \"parked\" and .breaker.brk.head == \"$head\" and (.breaker.brk.failures | length == 2)" "$state" >/dev/null \
    || fail "the second failure of one class on one head must park the PR across restarts: $(cat "$state")"
  assert_equals 2 "$(wc -l < "$dir/nm.log" | tr -d ' ')" "a parked head must not be retried"
  assert_equals 2 "$(find "$home/state/.landing-loop/runs" -name request.json | wc -l | tr -d ' ')" "each attempt must get its own run directory"
  assert_equals 1 "$(grep -c "landing-loop brk: .*parked at ${head:0:12}" "$home/state/.wake-queue")" "parking must wake Main once"
  assert_equals 2 "$(grep -c "landing-loop brk:" "$home/state/.wake-queue")" "Main gets the first failure and the park, nothing more"
  # A new head starts from zero: it is updated again, and one failure on it does not park.
  printf 'fix\n' > "$wt/fix.txt"
  git -C "$wt" add fix.txt
  git -C "$wt" commit -q -m 'new head'
  git -C "$wt" push -q origin fm/brk
  local new_head
  new_head=$(git -C "$wt" rev-parse HEAD)
  write_gh_data "$new_head"
  brk_step env
  "$JQ_BIN" -e '.tasks.brk.action == "inflight" and .breaker.brk == null' "$state" >/dev/null \
    || fail "a new head must clear the breaker and be updated: $(cat "$state")"
  wait_for_attempt_results "$home" 3 || fail "new-head attempt must finish"
  brk_step env
  "$JQ_BIN" -e ".tasks.brk.action == \"backoff\" and .breaker.brk.head == \"$new_head\" and (.breaker.brk.failures | length == 1) and .breaker.brk.parked == null" "$state" >/dev/null \
    || fail "one failure on the new head must back off without parking: $(cat "$state")"
  pass "two failures of one class on one head park the PR across restarts and wake Main once, and a new head starts the count again"
}

test_breaker_counts_each_attempt_once_and_per_class() {
  local dir="$TMP_ROOT/breaker-idem" home="$TMP_ROOT/breaker-idem/home"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local r
  for r in 1 2 3; do mkdir -p "$dir/runs/brk-$r"; done
  printf '{"rc": 1, "detail": "error: rerun picked run 01JRUN0001 head 7f4aed7, not worktree head f5c2c55"}\n' > "$dir/runs/brk-1/result.json"
  printf '{"rc": 1, "detail": "update-branch failed (exit 1): HTTP 502"}\n' > "$dir/runs/brk-2/result.json"
  printf '{"rc": 1, "detail": "error: rerun picked run 01JRUN0003 head 7f4aed7, not worktree head f5c2c55"}\n' > "$dir/runs/brk-3/result.json"
  mkdir -p "$dir/runs/brk-4"
  printf '{"rc": 0, "detail": "updated"}\n' > "$dir/runs/brk-4/result.json"
  FM_HOME="$home" python3 - "$LOOP" "$dir/runs" <<'PY' || fail "breaker idempotency check failed"
import copy, importlib.util, sys
from pathlib import Path

loop_path, runs = sys.argv[1:]
spec = importlib.util.spec_from_file_location("fm_landing_loop", loop_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
home = mod.Home()
head = "c" * 40
url = "https://github.com/example/repo/pull/369"
queue = home.state / ".wake-queue"

def attempt(n):
    return {"brk": {"task": "brk", "pr": url, "head": head, "run_dir": str(Path(runs) / f"brk-{n}")}}

def parked_wakes():
    return queue.read_text(encoding="utf-8").count("parked at") if queue.exists() else 0

state = {"inflight": attempt(1)}
mod.reap_inflight(home, state)
assert len(state["breaker"]["brk"]["failures"]) == 1 and not state["breaker"]["brk"].get("parked"), state
# Restart with the first attempt already counted and still recorded in flight: it counts once.
replay = {"inflight": attempt(1), "breaker": copy.deepcopy(state["breaker"])}
mod.reap_inflight(home, replay)
assert len(replay["breaker"]["brk"]["failures"]) == 1 and not replay["breaker"]["brk"].get("parked"), replay
assert replay["inflight"] == {} and replay["backoff"]["brk"]["head"] == head, replay
# A different failure on the same head is its own class and does not park.
replay["inflight"] = attempt(2)
mod.reap_inflight(home, replay)
assert len(replay["breaker"]["brk"]["failures"]) == 2 and not replay["breaker"]["brk"].get("parked"), replay
# The first refusal again, under another run id, is the second of its class: the head parks.
replay["inflight"] = attempt(3)
mod.reap_inflight(home, replay)
assert replay["breaker"]["brk"].get("parked"), replay
assert parked_wakes() == 1, queue.read_text(encoding="utf-8")
# Reaping the parking attempt again neither recounts it nor wakes Main a second time.
replay["inflight"] = attempt(3)
mod.reap_inflight(home, replay)
assert len(replay["breaker"]["brk"]["failures"]) == 3 and parked_wakes() == 1, replay
# A completed update clears the record.
replay["inflight"] = attempt(4)
mod.reap_inflight(home, replay)
assert "brk" not in replay["breaker"], replay
PY
  pass "the breaker counts each attempt once across a restart, keeps failure classes apart, wakes once when it parks, and clears on a completed update"
}

# The fake forge view of one open, mergeable, stale-base PR with a green CI run.
bnd_view() {  # <head> <branch>
  printf '{"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "BEHIND", "headRefOid": "%s", "headRefName": "%s", "baseRefName": "main", "baseRefOid": "%s", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}' "$1" "$2" "$1"
}

# A newer failed CI run on the same head as bnd_view's green one.
BND_RED_ROLLUP='[{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"},
  {"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-27T00:05:00Z"}]'

test_direct_update_rechecks_hold_and_checks_before_sending() {
  local dir="$TMP_ROOT/boundary" home="$TMP_ROOT/boundary/home" shim="$TMP_ROOT/boundary/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local pr=https://github.com/example/repo/pull n wt head tip head403="" views="" compares=""
  # Three eligible direct-PR candidates; the scan reads 401 and 402 before it reaches 403.
  for n in 401 402 403; do
    read -r wt head tip <<< "$(make_git_pair "$dir/repo-$n" "fm/bnd-$n" "bnd-$n.txt" "main-$n.txt" 0)"
    [ "$n" != 403 ] || head403=$head
    fm_write_meta "$home/state/bnd-$n.meta" "kind=ship" "mode=direct-PR" "branch=fm/bnd-$n" "worktree=$wt" "pr=$pr/$n"
    views+="\"$pr/$n\": {\"view\": $(bnd_view "$head" "fm/bnd-$n")},"
    compares+="\"$head\": {\"base_commit\": {\"sha\": \"$tip\"}, \"behind_by\": 1},"
  done
  # While the scan reads 403, after 401 and 402 qualified: the captain holds 401, and a newer CI run on
  # 402's same head fails.
  cat > "$dir/gh.json" <<JSON
{
  "update_log": "$dir/update.log",
  "update_advance_head": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "hooks": [{"on": "pr view $pr/403",
    "run": ["$ROOT/bin/fm-captain-hold.sh", "hold", "bnd-401", "--title", "Landing call", "--boundary", "owner-rule-change",
            "--if-no", "Keep it unlanded", "--reason", "the captain has not chosen"],
    "patch": {"prs": {"$pr/402": {"view": {"statusCheckRollup": $BND_RED_ROLLUP}}}}
  }],
  "prs": {${views%,}},
  "compares": {${compares%,}}
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  local run_env=(env PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=3 FM_LANDING_LOOP_UPDATE_POLL_SECS=5)
  "${run_env[@]}" python3 "$LOOP" step --no-reconcile || fail "boundary step must exit 0"
  "$JQ_BIN" -e '[.tasks[] | .action] == ["inflight", "inflight", "inflight"]' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "all three PRs qualified during the scan and must be admitted: $(cat "$home/state/.landing-loop/state.json")"
  "${run_env[@]}" bash -c '. "$1"; wait_for_inflight_done "$2"' _ "$ROOT/tests/fm-landing-loop-helpers.sh" "$home" \
    || fail "the admitted attempts must finish"
  grep -Fq "pulls/403/update-branch -f expected_head_sha=$head403" "$dir/update.log" \
    || fail "the PR still eligible at the update must be updated: $(cat "$dir/update.log" 2>/dev/null)"
  assert_equals 1 "$(wc -l < "$dir/update.log" | tr -d ' ')" "no update may be sent for a PR held or red at the update"
  local events="$home/state/.landing-loop/events.jsonl"
  "$JQ_BIN" -se '[.[] | select(.kind == "update-completed") | .task] == ["bnd-403"]' "$events" >/dev/null \
    || fail "the eligible PR's update must complete: $(cat "$events")"
  "$JQ_BIN" -se '[.[] | select(.kind == "update-withdrawn")] | map({(.task): .detail}) | add
      | (.["bnd-401"] | test("held for the captain")) and (.["bnd-402"] | test("red checks: CI"))' "$events" >/dev/null \
    || fail "the held and the newly red PR must be withdrawn, each with its reason: $(cat "$events")"
  "$JQ_BIN" -e '(.backoff | has("bnd-401") or has("bnd-402") | not) and (.breaker | has("bnd-401") or has("bnd-402") | not)
      and .tasks["bnd-401"].action == "captain-held" and .tasks["bnd-402"].action == "red-checks"' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "a withdrawn attempt is not an update failure, and the next scan must skip the PR for its new blocker: $(cat "$home/state/.landing-loop/state.json")"
  if grep -q "landing-loop bnd-40[12]" "$home/state/.wake-queue" 2>/dev/null; then
    fail "a withdrawn attempt must not wake Main: $(cat "$home/state/.wake-queue")"
  fi
  pass "a direct-PR update re-reads the hold and the head's checks just before update-branch and sends nothing once either changed, while an eligible PR completes"
}

# Runs one direct-PR attempt on a fresh stale, eligible PR whose fake forge fires <hooks> (the
# write_fake_gh hooks list, with @URL@ and @HEAD@ replaced), then the step that reaps it.
# Leaves its home in FV_HOME.
bnd_final_view_case() {  # <name> <hooks JSON>
  local dir="$TMP_ROOT/final-view-$1" wt head tip url="https://github.com/example/repo/pull/431"
  local home="$dir/home" shim="$dir/shim" hooks=$2
  mkdir -p "$home/state" "$home/config" "$home/data"
  read -r wt head tip <<< "$(make_git_pair "$dir/repo" "fm/fv-$1" "fv.txt" "main-fv.txt" 0)"
  fm_write_meta "$home/state/fv.meta" "kind=ship" "mode=direct-PR" "branch=fm/fv-$1" "worktree=$wt" "pr=$url"
  hooks=${hooks//@URL@/$url}
  hooks=${hooks//@HEAD@/$head}
  printf '{"update_log": "%s", "update_advance_head": "%s", "required_checks": ["CI"], "hooks": %s, "prs": {"%s": {"view": %s}}, "compares": {"%s": {"base_commit": {"sha": "%s"}, "behind_by": 1}}}\n' \
    "$dir/update.log" cccccccccccccccccccccccccccccccccccccccc "$hooks" "$url" "$(bnd_view "$head" "fm/fv-$1")" "$head" "$tip" > "$dir/gh.json"
  write_fake_gh "$shim" "$dir/gh.json"
  local run_env=(env PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" FM_LANDING_LOOP_UPDATE_POLL_SECS=5)
  "${run_env[@]}" python3 "$LOOP" step --no-reconcile >/dev/null || fail "$1: step must exit 0"
  wait_for_attempt_results "$home" 1 || fail "$1: the attempt must finish"
  "${run_env[@]}" python3 "$LOOP" step --no-reconcile >/dev/null || fail "$1: reaping step must exit 0"
  FV_HOME=$home
}

# Asserts the case under <home> sent no update and was withdrawn, without backoff, breaker or wake,
# with a detail matching <regex>.
assert_final_view_withdrawn() {  # <name> <home> <regex>
  local home=$2 dir
  dir=$(dirname "$home")
  [ ! -s "$dir/update.log" ] || fail "$1: no update may be sent: $(cat "$dir/update.log")"
  # shellcheck disable=SC2016 # $re is jq's, bound by --arg.
  "$JQ_BIN" -se --arg re "$3" '[.[] | select(.kind == "update-withdrawn") | .detail | test($re)] == [true]' \
    "$home/state/.landing-loop/events.jsonl" >/dev/null \
    || fail "$1: the attempt must be withdrawn for /$3/: $(cat "$home/state/.landing-loop/events.jsonl")"
  "$JQ_BIN" -e '(.backoff | has("fv") | not) and (.breaker | has("fv") | not)' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "$1: a withdrawn attempt is not an update failure: $(cat "$home/state/.landing-loop/state.json")"
  if grep -q "landing-loop fv" "$home/state/.wake-queue" 2>/dev/null; then
    fail "$1: a withdrawn attempt must not wake Main: $(cat "$home/state/.wake-queue")"
  fi
}

test_direct_update_judges_one_final_view_before_sending() {
  local home
  # Control: nothing changes, so the update is sent once, bound to the proved head, and completes.
  bnd_final_view_case eligible '[]'
  home=$FV_HOME
  grep -Fq "pulls/431/update-branch -f expected_head_sha=" "$TMP_ROOT/final-view-eligible/update.log" \
    || fail "eligible: the update must be sent"
  assert_equals 1 "$(wc -l < "$TMP_ROOT/final-view-eligible/update.log" | tr -d ' ')" "eligible: exactly one update"
  "$JQ_BIN" -se '[.[] | select(.kind == "update-completed") | .task] == ["fv"]' "$home/state/.landing-loop/events.jsonl" >/dev/null \
    || fail "eligible: the update must complete: $(cat "$home/state/.landing-loop/events.jsonl")"
  # The head turns red while the boundary reads the base's required checks. The scan reads the branch
  # once, so the second branch read is the boundary's.
  bnd_final_view_case red-during-lookup \
    "[{\"on\": \"example/repo/branches/main\", \"skip\": 1, \"patch\": {\"prs\": {\"@URL@\": {\"view\": {\"statusCheckRollup\": $BND_RED_ROLLUP}}}}}]"
  home=$FV_HOME
  assert_final_view_withdrawn red-during-lookup "$home" '^red checks: CI$'
  "$JQ_BIN" -e '.tasks.fv.action == "red-checks"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "red-during-lookup: the next scan must skip the PR as red: $(cat "$home/state/.landing-loop/state.json")"
  # The final view shows the PR retargeted off the default branch.
  bnd_final_view_case retarget '[{"on": "api graphql", "patch": {"prs": {"@URL@": {"view": {"baseRefName": "release"}}}}}]'
  home=$FV_HOME
  assert_final_view_withdrawn retarget "$home" '^retargeted to release from the proved main$'
  "$JQ_BIN" -e '.tasks.fv.action == "stacked"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "retarget: the next scan must skip the PR as stacked: $(cat "$home/state/.landing-loop/state.json")"
  # The final view shows the base branch advanced past the tip the merge-tree proof used.
  bnd_final_view_case base-advance \
    '[{"on": "api graphql", "patch": {"compares": {"@HEAD@": {"base_commit": {"sha": "dddddddddddddddddddddddddddddddddddddddd"}, "behind_by": 2}}}}]'
  home=$FV_HOME
  assert_final_view_withdrawn base-advance "$home" '^main advanced to dddddddddd from the proved '
  pass "a direct-PR update is judged from one final forge view sent straight before update-branch: red during the lookups, a retarget or a base advance withdraws it, and an unchanged PR completes"
}

test_no_mistakes_rerun_rechecks_hold_after_admission_wait() {
  local dir="$TMP_ROOT/boundary-nm" home="$TMP_ROOT/boundary-nm/home" shim="$TMP_ROOT/boundary-nm/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local wt head tip url="https://github.com/example/repo/pull/411"
  read -r wt head tip <<< "$(make_git_pair "$dir/repo" "fm/bnd-nm" "bnd-nm.txt" "main-nm.txt" 0)"
  fm_write_meta "$home/state/bnd-nm.meta" "kind=ship" "mode=no-mistakes" "branch=fm/bnd-nm" "worktree=$wt" "pr=$url"
  printf '{"prs": {"%s": {"view": %s}}, "compares": {"%s": {"base_commit": {"sha": "%s"}, "behind_by": 1}}}\n' \
    "$url" "$(bnd_view "$head" fm/bnd-nm)" "$head" "$tip" > "$dir/gh.json"
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  # The captain holds the task while the rerun waits for pipeline admission.
  cat > "$shim/hold-during-wait.py" <<EOF
#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
subprocess.run(["$ROOT/bin/fm-captain-hold.sh", "hold", "bnd-nm", "--title", "Landing call", "--boundary", "owner-rule-change",
                "--if-no", "Keep it unlanded", "--reason", "the captain has not chosen"], check=True, stdout=subprocess.DEVNULL)
sys.exit(subprocess.run(args[args.index("--") + 1:]).returncode)
EOF
  chmod +x "$shim/hold-during-wait.py"
  local run_env=(env PATH="$shim:$PATH" TASKS_AXI_BACKEND=markdown FM_HOME="$home" FM_LANDING_LOOP_DURATION_BIN="$shim/hold-during-wait.py")
  "${run_env[@]}" python3 "$LOOP" step --no-reconcile || fail "no-mistakes boundary step must exit 0"
  "${run_env[@]}" bash -c '. "$1"; wait_for_inflight_done "$2"' _ "$ROOT/tests/fm-landing-loop-helpers.sh" "$home" \
    || fail "the admitted attempt must finish"
  if grep -q rerun "$dir/nm.log" 2>/dev/null; then
    fail "a hold raised during the admission wait must keep no-mistakes rerun from running: $(cat "$dir/nm.log")"
  fi
  "$JQ_BIN" -se '[.[] | select(.kind == "update-withdrawn" and .task == "bnd-nm") | .detail | test("held for the captain")] == [true]' \
    "$home/state/.landing-loop/events.jsonl" >/dev/null \
    || fail "the attempt must be withdrawn for the hold: $(cat "$home/state/.landing-loop/events.jsonl")"
  "$JQ_BIN" -e '.tasks["bnd-nm"].action == "captain-held" and (.backoff | has("bnd-nm") | not) and (.breaker | has("bnd-nm") | not)' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "the withdrawn PR must be skipped as held without backoff or a breaker count: $(cat "$home/state/.landing-loop/state.json")"
  pass "a no-mistakes rerun re-reads the hold after its admission wait and never starts once the captain holds the task"
}

test_breaker_classes_keep_status_codes_and_reset_per_head() {
  local dir="$TMP_ROOT/breaker-direct" home="$TMP_ROOT/breaker-direct/home" shim="$TMP_ROOT/breaker-direct/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local wt head tip url="https://github.com/example/repo/pull/421"
  read -r wt head tip <<< "$(make_git_pair "$dir/repo" "fm/brk-d" "brk-d.txt" "main-brk-d.txt" 0)"
  fm_write_meta "$home/state/brk-d.meta" "kind=ship" "mode=direct-PR" "branch=fm/brk-d" "worktree=$wt" "pr=$url"
  write_gh_data() {  # <head> <update_failures JSON list>
    printf '{"update_log": "%s", "update_advance_head": "%s", "update_failures": %s, "prs": {"%s": {"view": %s}}, "compares": {"%s": {"base_commit": {"sha": "%s"}, "behind_by": 1}}}\n' \
      "$dir/update.log" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb "$2" "$url" "$(bnd_view "$1" fm/brk-d)" "$1" "$tip" > "$dir/gh.json"
  }
  # An authorization refusal, then a service failure, then one refusal twice under changing run ids.
  write_gh_data "$head" '["gh: Resource not accessible by integration (HTTP 403)", "gh: Service Unavailable (HTTP 503)",
    "gh: update rejected by required workflow run 9811234501 at 2026-12-06T10:00:01Z (HTTP 422)",
    "gh: update rejected by required workflow run 9811239977 at 2026-12-06T10:31:45Z (HTTP 422)"]'
  write_fake_gh "$shim" "$dir/gh.json"
  local state="$home/state/.landing-loop/state.json" n=0
  brk_step() {
    PATH="$shim:$PATH" FM_HOME="$home" FM_LANDING_LOOP_RETRY_SECS=0 FM_LANDING_LOOP_UPDATE_POLL_SECS=5 \
      python3 "$LOOP" step --no-reconcile || fail "breaker step must exit 0"
  }
  next_attempt() {  # waits for the newest attempt's result, then runs the step that reaps it and admits the next
    n=$((n + 1))
    wait_for_attempt_results "$home" "$n" || fail "attempt $n must finish"
    brk_step
  }
  brk_step
  next_attempt
  next_attempt
  # 403 then 503 on one head: two classes, so the head is retried rather than parked.
  "$JQ_BIN" -e '.tasks["brk-d"].action == "inflight" and (.breaker["brk-d"].failures | length == 2) and .breaker["brk-d"].parked == null
      and ([.breaker["brk-d"].failures[]] | (any(test("HTTP 403")) and any(test("HTTP 503"))))' "$state" >/dev/null \
    || fail "HTTP 403 then HTTP 503 must stay two classes and not park: $(cat "$state")"
  next_attempt
  next_attempt
  # The same refusal twice, under different run ids and timestamps: parked.
  "$JQ_BIN" -e ".tasks[\"brk-d\"].action == \"parked\" and .breaker[\"brk-d\"].head == \"$head\" and (.breaker[\"brk-d\"].parked.class | test(\"HTTP 422\"))" \
    "$state" >/dev/null || fail "the same refusal twice with changing run ids must park the head: $(cat "$state")"
  brk_step
  assert_equals 4 "$(wc -l < "$dir/update.log" | tr -d ' ')" "a parked head must not be updated again"
  assert_equals 1 "$(grep -c "landing-loop brk-d: .*parked at ${head:0:12}" "$home/state/.wake-queue")" "parking must wake Main once"
  # A new head starts its own count: the same refusal once there does not park, and the next try completes.
  printf 'fix\n' > "$wt/fix.txt"
  git -C "$wt" add fix.txt
  git -C "$wt" commit -q -m 'new head'
  git -C "$wt" push -q origin fm/brk-d
  local new_head
  new_head=$(git -C "$wt" rev-parse HEAD)
  write_gh_data "$new_head" '["gh: update rejected by required workflow run 9811240012 at 2026-12-06T11:02:13Z (HTTP 422)"]'
  brk_step
  next_attempt
  "$JQ_BIN" -e ".tasks[\"brk-d\"].action == \"inflight\" and .breaker[\"brk-d\"].head == \"$new_head\" and (.breaker[\"brk-d\"].failures | length == 1) and .breaker[\"brk-d\"].parked == null" \
    "$state" >/dev/null || fail "the old head's refusals must not count on the new head: $(cat "$state")"
  next_attempt
  "$JQ_BIN" -e "(.breaker | has(\"brk-d\") | not) and .completed_heads[\"brk-d\"].head == \"$new_head\"" "$state" >/dev/null \
    || fail "the new head's update must complete and clear the breaker: $(cat "$state")"
  assert_equals 6 "$(wc -l < "$dir/update.log" | tr -d ' ')" "the new head must be updated twice: one refusal, then the completed update"
  pass "the breaker keeps HTTP 403 and 503 apart, parks one refusal repeated under changing run ids, and starts a new head from zero"
}

fm_test_run_cases \
  test_selection_takes_only_prs_blocked_by_staleness_alone \
  test_breaker_parks_a_repeated_refusal_and_a_new_head_resets_it \
  test_breaker_counts_each_attempt_once_and_per_class \
  test_direct_update_rechecks_hold_and_checks_before_sending \
  test_direct_update_judges_one_final_view_before_sending \
  test_no_mistakes_rerun_rechecks_hold_after_admission_wait \
  test_breaker_classes_keep_status_codes_and_reset_per_head \
  test_serial_admission_updates_one_clean_stale_pr_at_a_time \
  test_conflict_holds_and_emits_single_wake \
  test_conflict_then_failed_update_wakes_for_each_kind \
  test_direct_pr_updates_server_side_without_mutating_worktree \
  test_dirty_no_mistakes_worktree_held_without_wake \
  test_unreadable_nm_status_fails_closed \
  test_checked_out_branch_mismatch_refuses_rerun \
  test_failed_wake_write_retries_on_next_pass \
  test_detached_update_timeout_terminates_nested_child \
  test_failed_update_backs_off_and_wakes_main_once \
  test_step_runs_reconcile_under_stall_rule -- "$@"
