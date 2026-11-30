#!/usr/bin/env bash
# Async rerun, batch train, and launchd installer tests for bin/fm-landing-loop.py and bin/fm-landing-loop-install.sh.
set -u

FM_LANDING_LOOP_TMP_PREFIX=fm-landing-loop-train-tests
# shellcheck source=tests/fm-landing-loop-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-landing-loop-helpers.sh"

test_async_rerun_holds_serial_slot_and_records_pipeline_failure() {
  local dir="$TMP_ROOT/async-rerun" home="$TMP_ROOT/async-rerun/home" shim="$TMP_ROOT/async-rerun/shim"
  mkdir -p "$home/state" "$home/config" "$home/data" "$shim"
  local info1 info2 wt1 head1 tip1 wt2 head2 tip2
  info1=$(make_git_pair "$dir/repo1" "fm/async-a" "a.txt" "main1.txt" 0)
  read -r wt1 head1 tip1 <<< "$info1"
  info2=$(make_git_pair "$dir/repo2" "fm/async-b" "b.txt" "main2.txt" 0)
  read -r wt2 head2 tip2 <<< "$info2"
  local url1="https://github.com/example/repo/pull/112"
  local url2="https://github.com/example/repo/pull/113"
  fm_write_meta "$home/state/async-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/async-a" "worktree=$wt1" "pr=$url1"
  fm_write_meta "$home/state/async-b.meta" "kind=ship" "mode=no-mistakes" "branch=fm/async-b" "worktree=$wt2" "pr=$url2"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url1": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head1", "headRefName": "fm/async-a", "baseRefName": "main", "baseRefOid": "$tip1", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}},
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head2", "headRefName": "fm/async-b", "baseRefName": "main", "baseRefOid": "$tip2", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head1": {"base_commit": {"sha": "$tip1"}, "behind_by": 1},
    "$head2": {"base_commit": {"sha": "$tip2"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  write_fake_nm "$shim" "$dir/nm.log" 0
  printf 'completed\n' > "$dir/status-a-launched"
  printf 'completed\n' > "$dir/status-a-latest"
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
br=\$(git rev-parse --abbrev-ref HEAD)
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  if [ "\$3" = --run ] && [ "\$4" = "01LAUNCHED0001" ]; then
    st=\$(cat "$dir/status-a-launched")
    printf 'id: "01LAUNCHED0001"\nstatus: %s\nbranch: %s\n' "\$st" "\$br"
    exit 0
  fi
  if [ "\$br" = fm/async-a ]; then
    st=\$(cat "$dir/status-a-latest")
    id=\$(cat "$dir/id-a" 2>/dev/null || echo "01PRIORRUN0001")
    printf 'id: "%s"\nstatus: %s\nbranch: %s\n' "\$id" "\$st" "\$br"
  else
    printf 'id: "01PRIORRUN0002"\nstatus: completed\nbranch: %s\n' "\$br"
  fi
  exit 0
fi
printf '%s %s\n' "\$PWD" "\$*" >> "$dir/nm.log"
if [ "\$br" = fm/async-a ]; then
  printf '01LATERRUN0002\n' > "$dir/id-a"
  printf 'running\n' > "$dir/status-a-launched"
  # Even if a later run on the branch reports completed, polling --run 01LAUNCHED0001 must track the launched run!
  printf 'completed\n' > "$dir/status-a-latest"
  printf '  ✓ Rerun started for %s %s\n' "\$br" "01LAUNCHED0001"
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
  # Step 1: admit async-a; rerun prints run ID 01LAUNCHED0001 and returns immediately (exit 0).
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 1 failed"
  local i=0
  while [ "$i" -lt 30 ]; do
    if ls "$home/state/.landing-loop/runs"/async-a-*/result.json >/dev/null 2>&1; then break; fi
    sleep 0.1
    i=$((i + 1))
  done
  ls "$home/state/.landing-loop/runs"/async-a-*/result.json >/dev/null 2>&1 || fail "launcher result.json missing"
  # Step 2: latest branch status is completed (from a later run), but launched run 01LAUNCHED0001 is still running -> slot stays held!
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 2 failed"
  "$JQ_BIN" -e '.inflight["async-a"] != null and .tasks["async-a"].action == "inflight" and .tasks["async-b"].action == "update"' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "serial slot must remain held while launched run 01LAUNCHED0001 is still running"
  if grep -q "$wt2" "$dir/nm.log" 2>/dev/null; then
    fail "async-b must not start while launched run 01LAUNCHED0001 is still running"
  fi
  # Step 3: launched run 01LAUNCHED0001 transitions to failed (even while branch latest says completed) -> must record failure!
  printf 'failed\n' > "$dir/status-a-launched"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 3 failed"
  "$JQ_BIN" -e '.backoff["async-a"] != null and .completed_heads["async-a"] == null' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "failed launched run 01LAUNCHED0001 must enter backoff and never mark completed_heads"
  grep -q "landing-loop async-a: base update for $url1 failed" "$home/state/.wake-queue" \
    || fail "failed launched run must wake Main"
  pass "no-mistakes rerun polls the exact launched run ID, holds the serial slot, and detects failures even if a later run completes"
}

test_async_rerun_holds_live_ci_monitor_and_fails_fast_on_parked_gate() {
  local dir="$TMP_ROOT/ci-monitor-parked" home="$TMP_ROOT/ci-monitor-parked/home" shim="$TMP_ROOT/ci-monitor-parked/shim"
  mkdir -p "$home/state" "$home/config" "$home/data" "$shim"
  local info1 info2 wt1 head1 tip1 wt2 head2 tip2
  info1=$(make_git_pair "$dir/repo1" "fm/mon-a" "a.txt" "main-a.txt" 0)
  read -r wt1 head1 tip1 <<< "$info1"
  info2=$(make_git_pair "$dir/repo2" "fm/mon-b" "b.txt" "main-b.txt" 0)
  read -r wt2 head2 tip2 <<< "$info2"
  local url1="https://github.com/example/repo/pull/116"
  local url2="https://github.com/example/repo/pull/117"
  fm_write_meta "$home/state/mon-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/mon-a" "worktree=$wt1" "pr=$url1"
  fm_write_meta "$home/state/mon-b.meta" "kind=ship" "mode=no-mistakes" "branch=fm/mon-b" "worktree=$wt2" "pr=$url2"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url1": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head1", "headRefName": "fm/mon-a", "baseRefName": "main", "baseRefOid": "$tip1", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}},
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head2", "headRefName": "fm/mon-b", "baseRefName": "main", "baseRefOid": "$tip2", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head1": {"base_commit": {"sha": "$tip1"}, "behind_by": 1},
    "$head2": {"base_commit": {"sha": "$tip2"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  cat > "$dir/status-a.toon" <<'TOON'
run:
  id: "01MONITOR0001"
  branch: fm/mon-a
  status: running
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,1
    rebase,completed,0,10
    review,completed,0,10
    test,completed,0,10
    document,completed,0,10
    lint,completed,0,10
    push,completed,0,10
    pr,completed,0,10
    ci,running,0,0
  active_steps[1]{step,status,active_for,round_active_for,last_activity,agent_pid,round}:
    ci,running,5m,5m,"quiet 1m ago: log: all CI checks passed - still monitoring until merged or closed","",starting
TOON
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
br=\$(git rev-parse --abbrev-ref HEAD)
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  if [ "\$3" = --run ] && [ "\$4" = "01MONITOR0001" ]; then
    cat "$dir/status-a.toon"
    exit 0
  fi
  printf 'id: "01PRIOR0001"\nstatus: completed\nbranch: %s\n' "\$br"
  exit 0
fi
if [ "\$1" = axi ] && [ "\$2" = logs ]; then
  printf 'all CI checks passed - still monitoring until merged or closed\n'
  exit 0
fi
printf '%s %s\n' "\$PWD" "\$*" >> "$dir/nm.log"
if [ "\$br" = fm/mon-a ]; then
  printf '  ✓ Rerun started for %s %s\n' "\$br" "01MONITOR0001"
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
  cat > "$shim/fake-duration.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
cmd = args[args.index("--") + 1:]
sys.exit(subprocess.run(cmd).returncode)
PY
  chmod +x "$shim/fake-duration.py"
  # Step 1: admit mon-a -> launches 01MONITOR0001.
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 1 failed"
  local i=0
  while [ "$i" -lt 30 ]; do
    if ls "$home/state/.landing-loop/runs"/mon-a-*/result.json >/dev/null 2>&1; then break; fi
    sleep 0.1
    i=$((i + 1))
  done
  ls "$home/state/.landing-loop/runs"/mon-a-*/result.json >/dev/null 2>&1 || fail "launcher result.json missing"
  # Step 2: 01MONITOR0001 is still in live CI merge-monitoring (status: running) -> MUST stay tracked and hold serial slot so mon-b cannot overlap!
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 2 failed"
  "$JQ_BIN" -e '.inflight["mon-a"] != null and .completed_heads["mon-a"] == null and .tasks["mon-b"].action == "update"' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "live CI monitoring run must remain tracked in inflight and hold the serial slot"
  if grep -q "$wt2" "$dir/nm.log" 2>/dev/null; then
    fail "mon-b must not start while mon-a CI monitor is still active"
  fi
  # Step 3: 01MONITOR0001 later parks at fix_review with top-level status: running -> must fail fast into backoff and wake Main!
  cat > "$dir/status-a.toon" <<'TOON'
run:
  id: "01MONITOR0001"
  branch: fm/mon-a
  status: running
  awaiting_agent: parked 10s
  steps[9]{step,status,findings,duration_ms}:
    ci,fix_review,1,100
gate:
  step: ci
  status: fix_review
TOON
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 3 failed"
  "$JQ_BIN" -e '.inflight["mon-a"] == null and .backoff["mon-a"] != null and .completed_heads["mon-a"] == null' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "parked gate must fail fast into backoff and clear inflight"
  grep -q "landing-loop mon-a: base update for $url1 failed: no-mistakes rerun parked at gate" "$home/state/.wake-queue" \
    || fail "parked gate must wake Main"
  pass "no-mistakes rerun keeps holding the serial slot through live CI monitoring until terminal completion and fails fast into backoff and wake when parked at a gate"
}

test_removed_worktree_releases_held_no_mistakes_slot() {
  local dir="$TMP_ROOT/released" home="$TMP_ROOT/released/home" shim="$TMP_ROOT/released/shim"
  mkdir -p "$home/state" "$home/config" "$home/data" "$shim"
  local info1 info2 wt1 head1 tip1 wt2 head2 tip2
  info1=$(make_git_pair "$dir/repo1" "fm/rel-a" "a.txt" "main-a.txt" 0)
  read -r wt1 head1 tip1 <<< "$info1"
  info2=$(make_git_pair "$dir/repo2" "fm/rel-b" "b.txt" "main-b.txt" 0)
  read -r wt2 head2 tip2 <<< "$info2"
  local url1="https://github.com/example/repo/pull/118"
  local url2="https://github.com/example/repo/pull/119"
  fm_write_meta "$home/state/rel-a.meta" "kind=ship" "mode=no-mistakes" "branch=fm/rel-a" "worktree=$wt1" "pr=$url1"
  fm_write_meta "$home/state/rel-b.meta" "kind=ship" "mode=no-mistakes" "branch=fm/rel-b" "worktree=$wt2" "pr=$url2"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url1": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head1", "headRefName": "fm/rel-a", "baseRefName": "main", "baseRefOid": "$tip1", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}},
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head2", "headRefName": "fm/rel-b", "baseRefName": "main", "baseRefOid": "$tip2", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$head1": {"base_commit": {"sha": "$tip1"}, "behind_by": 1},
    "$head2": {"base_commit": {"sha": "$tip2"}, "behind_by": 1}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
br=\$(git rev-parse --abbrev-ref HEAD)
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  if [ "\$3" = --run ] && [ "\$4" = "01RELEASE0001" ]; then
    printf 'id: "01RELEASE0001"\nstatus: running\nbranch: fm/rel-a\n'
    exit 0
  fi
  printf 'id: "01PRIOR0001"\nstatus: completed\nbranch: %s\n' "\$br"
  exit 0
fi
printf '%s %s\n' "\$PWD" "\$*" >> "$dir/nm.log"
if [ "\$br" = fm/rel-a ]; then
  printf '  ✓ Rerun started for %s %s\n' "\$br" "01RELEASE0001"
fi
exit 0
SH
  chmod +x "$shim/no-mistakes"
  cat > "$shim/fake-duration.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
cmd = args[args.index("--") + 1:]
sys.exit(subprocess.run(cmd).returncode)
PY
  chmod +x "$shim/fake-duration.py"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 1 failed"
  local i=0
  while [ "$i" -lt 30 ]; do
    if ls "$home/state/.landing-loop/runs"/rel-a-*/result.json >/dev/null 2>&1; then break; fi
    sleep 0.1
    i=$((i + 1))
  done
  ls "$home/state/.landing-loop/runs"/rel-a-*/result.json >/dev/null 2>&1 || fail "launcher result.json missing"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 2 failed"
  "$JQ_BIN" -e '.inflight["rel-a"] != null' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "running launched rerun must hold the serial slot while its worktree exists"
  if grep -q "^$wt2 rerun" "$dir/nm.log" 2>/dev/null; then
    fail "rel-b must not start while rel-a holds the serial slot"
  fi
  # A permission error (EACCES) on the worktree parent must fail closed and keep the serial slot held.
  local wt1_parent
  wt1_parent=$(dirname "$wt1")
  chmod 000 "$wt1_parent"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || { chmod 700 "$wt1_parent"; fail "step EACCES failed"; }
  chmod 700 "$wt1_parent"
  "$JQ_BIN" -e '.inflight["rel-a"] != null' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "EACCES on worktree parent must keep serial slot held"
  if grep -q "^$wt2 rerun" "$dir/nm.log" 2>/dev/null; then
    fail "rel-b must not start when rel-a worktree hit EACCES"
  fi
  # Removing only the worktree while rel-a.meta still exists must also fail closed (no positive teardown proof yet).
  rm -rf "$wt1"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step worktree-only failed"
  "$JQ_BIN" -e '.inflight["rel-a"] != null' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "removing worktree while task meta still exists must keep serial slot held"
  # Teardown removes both the task worktree and meta while the launched run is still running.
  rm -f "$home/state/rel-a.meta"
  PATH="$shim:$PATH" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" \
    FM_HOME="$home" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" step --no-reconcile || fail "step 3 failed"
  "$JQ_BIN" -e '.inflight["rel-a"] == null and .backoff["rel-a"] == null and .completed_heads["rel-a"] == null' \
    "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "removed task worktree must release the serial slot without backoff or completion"
  "$JQ_BIN" -se 'any(.[]; .task == "rel-a" and .kind == "update-released")' "$home/state/.landing-loop/events.jsonl" >/dev/null \
    || fail "released slot must record an update-released event"
  if grep -q "landing-loop rel-a:" "$home/state/.wake-queue" 2>/dev/null; then
    fail "released slot for a torn-down task must not wake Main"
  fi
  "$JQ_BIN" -e '.inflight["rel-b"] != null and .tasks["rel-b"].action == "inflight"' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "released slot must let the next stale-base PR start its update: $("$JQ_BIN" -c '.tasks' "$home/state/.landing-loop/state.json")"
  pass "a held no-mistakes slot is released without a wake once the task worktree is removed, and the next stale-base PR is admitted"
}

test_train_plans_and_builds_conflict_free_batch_excluding_conflicts() {
  local dir="$TMP_ROOT/train" home="$TMP_ROOT/train/home" shim="$TMP_ROOT/train/shim"
  local bare="$dir/origin.git" wt="$dir/wt"
  mkdir -p "$home/state" "$home/config" "$home/data" "$dir"
  git init -q --bare "$bare"
  git clone -q "$bare" "$wt"
  git -C "$wt" config user.name 'Firstmate Tests'
  git -C "$wt" config user.email 'tests@example.invalid'
  git -C "$wt" checkout -q -b main
  printf 'base\n' > "$wt/README.md"
  git -C "$wt" add README.md
  git -C "$wt" commit -q -m 'base'
  git -C "$wt" push -q -u origin main
  local tip
  tip=$(git -C "$wt" rev-parse HEAD)
  # PR 201 touches a.txt (clean)
  git -C "$wt" checkout -q -b fm/pr201 main
  printf 'from 201\n' > "$wt/a.txt"
  git -C "$wt" add a.txt
  git -C "$wt" commit -q -m 'pr 201'
  git -C "$wt" push -q origin fm/pr201
  local h201
  h201=$(git -C "$wt" rev-parse HEAD)
  # PR 202 touches b.txt (clean with 201)
  git -C "$wt" checkout -q -b fm/pr202 main
  printf 'from 202\n' > "$wt/b.txt"
  git -C "$wt" add b.txt
  git -C "$wt" commit -q -m 'pr 202'
  git -C "$wt" push -q origin fm/pr202
  local h202
  h202=$(git -C "$wt" rev-parse HEAD)
  # PR 203 touches a.txt differently (conflicts with 201)
  git -C "$wt" checkout -q -b fm/pr203 main
  printf 'conflicting 203\n' > "$wt/a.txt"
  git -C "$wt" add a.txt
  git -C "$wt" commit -q -m 'pr 203'
  git -C "$wt" push -q origin fm/pr203
  local h203
  h203=$(git -C "$wt" rev-parse HEAD)
  # PR 204 targets a different base branch (release) and must be excluded from a main train.
  git -C "$wt" checkout -q -b fm/pr204 main
  printf 'from 204\n' > "$wt/d.txt"
  git -C "$wt" add d.txt
  git -C "$wt" commit -q -m 'pr 204'
  git -C "$wt" push -q origin fm/pr204
  local h204
  h204=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q main
  # Force merge.ff=only in worktree config to prove train build overrides it cleanly.
  git -C "$wt" config merge.ff only
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "https://github.com/example/repo/pull/201": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h201", "headRefName": "fm/pr201", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "https://github.com/example/repo/pull/202": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h202", "headRefName": "fm/pr202", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "https://github.com/example/repo/pull/203": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h203", "headRefName": "fm/pr203", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "https://github.com/example/repo/pull/204": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h204", "headRefName": "fm/pr204", "baseRefName": "release", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "https://github.com/example/repo/pull/205": {"view": {"state": "OPEN", "isDraft": true, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h202", "headRefName": "fm/pr205", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "https://github.com/example/repo/pull/207": {"view": {"state": "CLOSED", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h202", "headRefName": "fm/pr207", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}}
  },
  "compares": {
    "$h201": {"base_commit": {"sha": "$tip"}, "behind_by": 0}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  local out
  out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202,203,204,205,206,207 --worktree "$wt" --branch fm/train-batch-1 --build --json) \
    || fail "train --build failed"
  "$JQ_BIN" -e '(.selected | map(.number)) == [201, 202] and (.excluded | length) == 5' <<<"$out" >/dev/null \
    || fail "train must select 201+202 and exclude conflicting 203, wrong-base 204, draft 205, unreadable 206, closed 207: $out"
  "$JQ_BIN" -e 'any(.excluded[]; .pr == "https://github.com/example/repo/pull/205" and .reason == "PR is a draft")
    and any(.excluded[]; .pr == "https://github.com/example/repo/pull/206" and .reason == "could not read PR from forge")
    and any(.excluded[]; .pr == "https://github.com/example/repo/pull/207" and .reason == "PR state is CLOSED")' <<<"$out" >/dev/null \
    || fail "train must report every requested PR it drops, with the reason: $out"
  "$JQ_BIN" -e 'any(.excluded[]; .pr == "https://github.com/example/repo/pull/204" and (.reason | contains("targets base release")))' <<<"$out" >/dev/null \
    || fail "train must exclude PR targeting release: $out"
  "$JQ_BIN" -e 'any(.excluded[]; .pr == "https://github.com/example/repo/pull/203" and .reason == "conflicts with train batch")' <<<"$out" >/dev/null \
    || fail "train must exclude conflicting PR 203: $out"
  # Re-running --build with an existing branch name must refuse rather than overwriting it.
  if PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-1 --build --json >/dev/null 2>&1; then
    fail "train --build must refuse to overwrite an existing branch"
  fi
  [ "$(cat "$wt/a.txt")" = "from 201" ] && [ "$(cat "$wt/b.txt")" = "from 202" ] \
    || fail "built train worktree must hold both selected PRs"
  "$JQ_BIN" -r '.closes_block' <<<"$out" | grep -qx '<!-- firstmate-backlog-closes:begin -->' \
    || fail "closes block must start with canonical marker"
  "$JQ_BIN" -r '.closes_block' <<<"$out" | grep -qx 'Train-member: https://github.com/example/repo/pull/201' \
    || fail "closes block must list PR 201"
  "$JQ_BIN" -r '.closes_block' <<<"$out" | grep -qx 'Train-member: https://github.com/example/repo/pull/202' \
    || fail "closes block must list PR 202"
  # A member merge that fails mid-build must restore the original ref, drop the half-built branch,
  # and restore refs/heads/fm even when the deleted train branch was the last loose fm/* ref.
  git -C "$wt" checkout -q main
  git -C "$wt" pack-refs --all --prune
  mkdir -p "$dir/hooks"
  printf '#!/bin/sh\nexit 1\n' > "$dir/hooks/pre-merge-commit"
  chmod +x "$dir/hooks/pre-merge-commit"
  git -C "$wt" config core.hooksPath "$dir/hooks"
  if PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-2 --build --json >/dev/null 2>&1; then
    fail "train --build must fail when a member merge fails"
  fi
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = main ] || fail "failed train --build must restore the original checked-out ref"
  ! git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-batch-2 || fail "failed train --build must delete the half-built branch"
  local wt_common
  wt_common=$(CDPATH='' cd -P -- "$wt" && CDPATH='' cd -P -- "$(git -C "$wt" rev-parse --git-common-dir)" && pwd -P)
  [ -d "$wt_common/refs/heads/fm" ] || fail "failed train --build branch -D rollback must restore refs/heads/fm"
  [ -z "$(git -C "$wt" status --porcelain)" ] || fail "failed train --build must leave the worktree clean"
  git -C "$wt" config --unset core.hooksPath
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-2 --build --json >/dev/null \
    || fail "train --build must succeed with the same branch name after a failed build"
  # A failing post-checkout hook exits 1 after git checkout -b creates and switches to the new branch;
  # rollback must still restore original_ref, delete the newly created branch, and keep refs/heads/fm.
  git -C "$wt" checkout -q main
  git -C "$wt" pack-refs --all --prune
  mkdir -p "$dir/hooks-co"
  printf '#!/bin/sh\nexit 1\n' > "$dir/hooks-co/post-checkout"
  chmod +x "$dir/hooks-co/post-checkout"
  git -C "$wt" config core.hooksPath "$dir/hooks-co"
  if PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-3 --build --json >/dev/null 2>&1; then
    fail "train --build must fail when post-checkout hook fails"
  fi
  git -C "$wt" config --unset core.hooksPath
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = main ] || fail "failed post-checkout must restore the original checked-out ref"
  ! git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-batch-3 || fail "failed post-checkout must delete the newly created branch"
  [ -d "$wt_common/refs/heads/fm" ] || fail "failed post-checkout update-ref -d rollback must restore refs/heads/fm"
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-3 --build --json >/dev/null \
    || fail "train --build must succeed with the same branch name after post-checkout hook rollback"
  # If restoring original_ref itself fails (e.g. a failing post-checkout hook left an untracked
  # file colliding with original_ref), rollback must keep the checked-out branch intact instead
  # of deleting refs/heads/<branch> out from under HEAD.
  git -C "$wt" checkout -q -b fm/with-blocked-file main
  printf 'tracked on original\n' > "$wt/blocked.txt"
  git -C "$wt" add blocked.txt
  git -C "$wt" commit -q -m 'track blocked.txt on original ref'
  mkdir -p "$dir/hooks-blocked"
  printf '#!/bin/sh\nprintf "untracked collision\\n" > blocked.txt\nexit 1\n' > "$dir/hooks-blocked/post-checkout"
  chmod +x "$dir/hooks-blocked/post-checkout"
  git -C "$wt" config core.hooksPath "$dir/hooks-blocked"
  if PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 201,202 --worktree "$wt" --branch fm/train-batch-blocked --build --json >/dev/null 2>&1; then
    fail "train --build must fail when post-checkout hook fails and collides with original_ref"
  fi
  git -C "$wt" config --unset core.hooksPath
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = "fm/train-batch-blocked" ] \
    || fail "failed rollback restore must keep HEAD on fm/train-batch-blocked"
  git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-batch-blocked \
    || fail "failed rollback restore must not delete the still-checked-out branch"
  [ "$(git -C "$wt" rev-parse --verify HEAD)" = "$tip" ] \
    || fail "failed rollback restore must leave HEAD pointing at a valid commit ($tip)"
  rm -f "$wt/blocked.txt"
  git -C "$wt" checkout -q main
  git -C "$wt" branch -q -D fm/train-batch-blocked fm/with-blocked-file
  # A branch created concurrently between the preflight show-ref check and checkout -b must never be deleted on checkout failure.
  git -C "$wt" checkout -q main
  PATH="$shim:$PATH" FM_HOME="$home" python3 - "$LOOP" "$wt" "$h201" "$tip" <<'PY' || fail "concurrent branch race check failed"
import importlib.util, io, contextlib, subprocess, sys

loop_path, wt, pr_head, base_tip = sys.argv[1:]
spec = importlib.util.spec_from_file_location("fm_landing_loop", loop_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Create an independent unpublished commit to attach to the raced branch.
other = subprocess.check_output(
    ["git", "-C", wt, "commit-tree", f"{base_tip}^{{tree}}", "-p", base_tip, "-m", "independent commit"],
    text=True,
).strip()
branch = "fm/train-batch-race"
ref = f"refs/heads/{branch}"
mod.gh_pr_view = lambda url: {"state": "OPEN", "isDraft": False, "baseRefName": "main", "headRefOid": pr_head}
mod.gh_compare = lambda *args: {"base_tip": base_tip}
orig_run = mod.run
raced = []

def interleave(cmd, *args, **kwargs):
    if len(cmd) >= 6 and cmd[3:6] == ["checkout", "-b", branch]:
        subprocess.run(["git", "-C", wt, "branch", branch, other], check=True)
        raced.append(True)
    return orig_run(cmd, *args, **kwargs)

mod.run = interleave
err = io.StringIO()
with contextlib.redirect_stderr(err):
    rc = mod.cmd_train(mod.Home(), repo_filter="example/repo", prs_csv="201",
                       worktree=wt, branch=branch, build=True, as_json=True)
assert raced and rc == 1 and "already exists" in err.getvalue(), (raced, rc, err.getvalue())
kept = subprocess.check_output(["git", "-C", wt, "rev-parse", "--verify", ref], text=True).strip()
assert kept == other, f"raced branch must stay at {other}, got {kept}"
assert subprocess.check_output(["git", "-C", wt, "symbolic-ref", "--short", "HEAD"], text=True).strip() == "main"
subprocess.run(["git", "-C", wt, "branch", "-D", branch], check=True, stdout=subprocess.DEVNULL)
PY
  # A meta-driven rollback names the project by its recorded path's basename, so it restores the registered fix/ folder.
  printf -- '- proj [no-mistakes branch=fix/] - registered prefix\n' > "$home/data/projects.md"
  [ ! -e "$wt_common/refs/heads/fix" ] || fail "fixture must start without refs/heads/fix"
  git -C "$wt" config core.hooksPath "$dir/hooks"
  PATH="$shim:$PATH" FM_HOME="$home" python3 - "$LOOP" "$wt" "$h201" "$tip" "$home/projects/proj" <<'PY' || fail "meta-driven train rollback check failed"
import importlib.util, sys
loop_path, wt, head, tip, project = sys.argv[1:]
spec = importlib.util.spec_from_file_location("fm_landing_loop", loop_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.assess_candidates = lambda home, **kw: [{"action": "update", "base_name": "main", "task": "t201", "number": 201, "head": head,
                                             "pr": "https://github.com/example/repo/pull/201", "reason": "", "meta": {"project": project}}]
mod.gh_compare = lambda *args: {"base_tip": tip}
assert mod.cmd_train(mod.Home(), worktree=wt, branch="fm/train-meta", build=True, as_json=True) == 1
PY
  git -C "$wt" config --unset core.hooksPath
  [ -d "$wt_common/refs/heads/fix" ] || fail "meta-driven train rollback must restore the registered branch=fix/ folder"
  pass "train command proves cumulative conflict-free batch, reports every excluded requested PR, protects existing branches (including concurrent creation races), builds under merge.ff=only, restores the worktree and registered prefix folder after a failed build or post-checkout hook, and emits canonical Train-member closes block"
}

test_train_without_prs_stays_in_one_repository() {
  local dir="$TMP_ROOT/train-repos" home="$TMP_ROOT/train-repos/home" shim="$TMP_ROOT/train-repos/shim"
  mkdir -p "$home/state" "$home/config" "$home/data"
  local info wt head1 tip
  info=$(make_git_pair "$dir/repo" "fm/one" "one.txt" "main-one.txt" 0)
  read -r wt head1 tip <<< "$info"
  git -C "$wt" checkout -q -b fm/two main
  printf 'two\n' > "$wt/two.txt"
  git -C "$wt" add two.txt
  git -C "$wt" commit -q -m 'fork pr'
  local head2
  head2=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" checkout -q fm/one
  local url1="https://github.com/example/repo/pull/301" url2="https://github.com/forked/repo/pull/302"
  fm_write_meta "$home/state/one.meta" "kind=ship" "mode=direct-PR" "branch=fm/one" "worktree=$wt" "pr=$url1"
  fm_write_meta "$home/state/two.meta" "kind=ship" "mode=direct-PR" "branch=fm/two" "worktree=$wt" "pr=$url2"
  cat > "$dir/gh.json" <<JSON
{
  "prs": {
    "$url1": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head1", "headRefName": "fm/one", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}},
    "$url2": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$head2", "headRefName": "fm/two", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}}
  },
  "compares": {
    "$head1": {"base_commit": {"sha": "$tip"}, "behind_by": 0},
    "$head2": {"base_commit": {"sha": "$tip"}, "behind_by": 0}
  }
}
JSON
  write_fake_gh "$shim" "$dir/gh.json"
  local out
  git -C "$home" rev-parse --git-dir >/dev/null 2>&1 && fail "test home must not be inside a git repository"
  out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --json) || fail "train plan without --worktree failed"
  "$JQ_BIN" -e \
    "(.selected | map(.pr)) == [\"$url1\"] and any(.excluded[]; .pr == \"$url2\" and (.reason | contains(\"not train repository example/repo\")))" \
    <<<"$out" >/dev/null || fail "a train must prove in the first candidate's worktree and hold one repository only: $out"
  [ ! -e "$home/.git" ] || fail "train must never fetch into the home checkout"
  local rc=0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --repo example/repo --prs 301 --json >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "train --prs without --worktree must exit 2, got $rc"
  fm_write_meta "$home/state/one.meta" "kind=ship" "mode=direct-PR" "branch=fm/one" "worktree=$dir/gone" "pr=$url1"
  rc=0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --json >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "train must exit 2 when the first candidate's recorded worktree is missing, got $rc"
  mkdir -p "$dir/not-a-repo"
  fm_write_meta "$home/state/one.meta" "kind=ship" "mode=direct-PR" "branch=fm/one" "worktree=$dir/not-a-repo" "pr=$url1"
  rc=0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --json >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "train must exit 2 when the recorded worktree is a non-git directory, got $rc"
  mkdir -p "$wt/plain-subdir"
  fm_write_meta "$home/state/one.meta" "kind=ship" "mode=direct-PR" "branch=fm/one" "worktree=$wt/plain-subdir" "pr=$url1"
  rc=0
  PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --json >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "train must exit 2 when the recorded worktree is a plain subdirectory inside a checkout, got $rc"
  rmdir "$wt/plain-subdir"
  # A registered PR behind base whose worktree is missing is held during assessment and must appear in excluded (never silently dropped).
  rm -f "$home/state/two.meta"
  fm_write_meta "$home/state/one.meta" "kind=ship" "mode=direct-PR" "branch=fm/one" "worktree=$dir/gone" "pr=$url1"
  python3 - "$dir/gh.json" "$head1" <<'PY'
import json, sys
p, h = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d["compares"][h]["behind_by"] = 1
json.dump(d, open(p, "w"))
PY
  out=$(PATH="$shim:$PATH" FM_HOME="$home" python3 "$LOOP" train --json) || fail "train plan with held behind-base PR failed"
  "$JQ_BIN" -e "(.selected | length) == 0 and any(.excluded[]; .pr == \"$url1\" and (.reason | contains(\"worktree missing\")))" \
    <<<"$out" >/dev/null || fail "held behind-base PR with missing worktree must be reported in excluded: $out"
  pass "train without --worktree proves in the first candidate's recorded worktree, keeps one repository, reports held candidates in excluded, and fails closed when no git worktree is usable"
}

test_launchd_installer_renders_installs_and_uninstalls() {
  local dir="$TMP_ROOT/install" home="$TMP_ROOT/install/home" agents="$TMP_ROOT/install/agents"
  mkdir -p "$home/state" "$agents"
  local fake_lc="$dir/launchctl" loaded_flag="$dir/loaded" pending="$dir/unload-pending" stuck="$dir/bootout-stuck"
  # Like launchd, bootout returns before the service is gone (two more print calls), and
  # bootstrap refuses while the old instance is still loaded.
  cat > "$fake_lc" <<SH
#!/usr/bin/env bash
case "\$1" in
  print)
    [ -f "$loaded_flag" ] || exit 1
    if [ -f "$pending" ]; then
      n=\$(cat "$pending")
      if [ "\$n" -le 0 ]; then rm -f "$loaded_flag" "$pending"; exit 1; fi
      printf '%s\n' \$((n - 1)) > "$pending"
    fi
    exit 0 ;;
  bootstrap) [ ! -f "$loaded_flag" ] || exit 5; touch "$loaded_flag" ;;
  bootout) [ -f "$stuck" ] || printf '2\n' > "$pending" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fake_lc"
  seam_install() {
    FM_TEST_SEAM=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
      FM_LANDING_LOOP_AGENT_DIR="$agents" FM_LANDING_LOOP_LAUNCHCTL="$fake_lc" "$INSTALL" "$@"
  }
  plist_meaning() {  # <plist file or -> <interval>
    python3 -c '
import plistlib, sys
src, interval, root, home = sys.argv[1:]
data = plistlib.loads(sys.stdin.buffer.read() if src == "-" else open(src, "rb").read())
ok = (
    data.get("StartInterval") == int(interval)
    and data.get("ProgramArguments", [])[-2:] == [root + "/bin/fm-landing-loop.py", "step"]
    and data.get("EnvironmentVariables", {}).get("FM_HOME") == home
)
sys.exit(0 if ok else 1)
' "$1" "$2" "$ROOT" "$home"
  }
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$INSTALL" install --interval 90 --print | plist_meaning - 90 \
    || fail "--print must render a plist running <root>/bin/fm-landing-loop.py step every 90s for this home"
  seam_install install --interval 60 >/dev/null || fail "install failed"
  local plist
  plist=$(printf '%s\n' "$agents"/*.plist)
  plist_meaning "$plist" 60 || fail "installed plist must run step every 60s for this home"
  seam_install install --interval 75 >/dev/null || fail "reinstall must wait for the asynchronous bootout before bootstrap"
  plist_meaning "$plist" 75 || fail "reinstall must replace the agent plist"
  local st
  st=$(seam_install status)
  case "$st" in *"plist=present launchd=loaded") ;; *) fail "expected installed status, got: $st" ;; esac
  touch "$stuck"
  if seam_install install --interval 45 >/dev/null 2>&1; then
    fail "reinstall must refuse when the old agent stays loaded after bootout"
  fi
  plist_meaning "$plist" 75 || fail "a refused reinstall must leave the existing plist in place"
  local leftover
  for leftover in "$agents"/*.tmp.*; do
    [ ! -e "$leftover" ] || fail "a refused reinstall must remove its rendered temporary plist: $leftover"
  done
  rm -f "$stuck"
  seam_install uninstall >/dev/null || fail "uninstall must wait for the asynchronous bootout"
  st=$(seam_install status)
  case "$st" in *"plist=absent launchd=not-loaded") ;; *) fail "expected uninstalled status, got: $st" ;; esac
  # FM_TEST_SEAM=1 without explicit overrides must fail closed and never touch ~/Library/LaunchAgents.
  if FM_TEST_SEAM=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_LANDING_LOOP_AGENT_DIR="" FM_LANDING_LOOP_LAUNCHCTL="" \
    "$INSTALL" status >/dev/null 2>&1; then
    fail "FM_TEST_SEAM=1 without agent-dir and launchctl overrides must refuse"
  fi
  pass "launchd installer renders the agent, waits out asynchronous bootout on reinstall and uninstall, refuses a stuck reinstall without touching the plist, and enforces test-seam overrides"
}

fm_test_run_cases \
  test_async_rerun_holds_serial_slot_and_records_pipeline_failure \
  test_async_rerun_holds_live_ci_monitor_and_fails_fast_on_parked_gate \
  test_removed_worktree_releases_held_no_mistakes_slot \
  test_train_plans_and_builds_conflict_free_batch_excluding_conflicts \
  test_train_without_prs_stays_in_one_repository \
  test_launchd_installer_renders_installs_and_uninstalls -- "$@"
