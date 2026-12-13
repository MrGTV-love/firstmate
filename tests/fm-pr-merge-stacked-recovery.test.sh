#!/usr/bin/env bash
# bin/fm-pr-merge.sh: stacked PR crash recovery, checkpoint retarget
# interleavings, bounce/out-of-band base handling, teardown exit-75
# exclusion, and force-teardown journal recovery tests.
# Shared fixtures: tests/fm-pr-merge-stacked-helpers.sh.

# shellcheck source=tests/fm-pr-merge-stacked-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-stacked-helpers.sh"

test_stacked_3_level_crash_after_b_push_converges_meta_and_survives_gc() {
  local case_dir origin seed proj wt a_tip b_tip c_tip main_sha rc b_after_crash c_final
  case_dir=$(make_case stack-3level-gc)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  # 3-level stack: main <- A (#30) <- B (#31) <- C (#32)
  git -C "$seed" checkout -q -b fm/stack-a main
  printf 'a\n' > "$seed/a.txt"; git -C "$seed" add a.txt; git -C "$seed" commit -qm "A"
  git -C "$seed" push -q -u origin fm/stack-a
  a_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/stack-b fm/stack-a
  printf 'b\n' > "$seed/b.txt"; git -C "$seed" add b.txt; git -C "$seed" commit -qm "B"
  git -C "$seed" push -q -u origin fm/stack-b
  b_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/stack-c fm/stack-b
  printf 'c\n' > "$seed/c.txt"; git -C "$seed" add c.txt; git -C "$seed" commit -qm "C"
  git -C "$seed" push -q -u origin fm/stack-c
  c_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/stack-a "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-a.meta" \
    "window=fm-task-a" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/stack-a" "mode=direct-PR"
  fm_write_meta "$case_dir/state/task-b.meta" \
    "window=fm-task-b" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/stack-b" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/31" "pr_head=$b_tip"
  fm_write_meta "$case_dir/state/task-c.meta" \
    "window=fm-task-c" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/stack-c" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/32" "pr_head=$c_tip"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$a_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 30 https://github.com/example/repo/pull/30 OPEN fm/stack-a "$a_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 31 https://github.com/example/repo/pull/31 OPEN fm/stack-b "$b_tip" fm/stack-a "$a_tip" false example repo
  stack_write_pr_json "$case_dir" 32 https://github.com/example/repo/pull/32 OPEN fm/stack-c "$c_tip" fm/stack-b "$b_tip" false example repo

  # Crash (SIGKILL) right after B's branch is pushed, at B's gh pr edit (before pr_head update & before C).
  : > "$case_dir/crash-b"
  cat > "$case_dir/crash-edit-hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = 31 ] && [ -f "$case_dir/crash-b" ]; then
  rm -f "$case_dir/crash-b"
  kill_pids=""
  pid=\$\$
  while [ "\$pid" -gt 1 ]; do
    ppid=\$(ps -o ppid= -p "\$pid" 2>/dev/null | tr -d ' ')
    [ -n "\$ppid" ] && [ "\$ppid" -gt 1 ] || break
    kill_pids="\$ppid \$kill_pids"
    args=\$(ps -o args= -p "\$ppid" 2>/dev/null || true)
    case "\$args" in
      *fm-pr-merge.sh*)
        for kp in \$kill_pids; do kill -KILL "\$kp" 2>/dev/null || true; done
        exit 137
        ;;
    esac
    pid=\$ppid
  done
  exit 137
fi
exit 0
SH
  chmod +x "$case_dir/crash-edit-hook.sh"

  rc=0
  FM_TEST_STACK_EDIT_HOOK="$case_dir/crash-edit-hook.sh" \
    stack_run_merge "$case_dir" task-a https://github.com/example/repo/pull/30 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "simulated crash at B pr edit must abort"

  b_after_crash=$(git -C "$origin" rev-parse refs/heads/fm/stack-b)
  [ "$b_after_crash" != "$b_tip" ] || fail "B branch must already be pushed before crash"
  # task-b.meta pr_head= is still stale b_tip right after crash.
  assert_equals "$b_tip" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-b.meta" | tail -n 1)" \
    "task-b.meta must still hold stale pr_head immediately after crash"

  # Run aggressive gc --prune=now in project_repo! Custody refs must preserve intended_new_sha and restack_base_sha.
  git -C "$proj" reflog expire --expire=now --all
  git -C "$proj" gc --prune=now -q
  git -C "$proj" cat-file -e "${b_after_crash}^{commit}" 2>/dev/null \
    || fail "git gc --prune=now pruned B's intended_new_sha ($b_after_crash)!"

  # Advance origin/main concurrently before recovery so C's recovery proves restack_base_sha pinning too.
  git -C "$seed" checkout -q main
  git -C "$seed" pull -q origin main
  printf 'unrelated-main\n' > "$seed/unrelated-main.txt"
  git -C "$seed" add unrelated-main.txt
  git -C "$seed" commit -qm "main advanced while crashed"
  git -C "$seed" push -q origin main

  # Re-run fm-pr-merge.sh on A: recovers B's pr edit + task-b.meta pr_head=, then restacks C onto B.new_sha + updates task-c.meta!
  rc=0
  stack_run_merge "$case_dir" task-a https://github.com/example/repo/pull/30 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "recovery after crash-after-B-push + gc failed: $(cat "$case_dir/stderr")"

  assert_equals "$b_after_crash" "$(git -C "$origin" rev-parse refs/heads/fm/stack-b)" \
    "recovery must not overwrite B's pushed tip"
  assert_equals "$b_after_crash" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-b.meta" | tail -n 1)" \
    "recovery must converge task-b.meta pr_head= to B.new_sha via finalize_restacked_child_meta"
  assert_equals "main" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/31.json")" "B must be retargeted to main"

  c_final=$(git -C "$origin" rev-parse refs/heads/fm/stack-c)
  [ "$c_final" != "$c_tip" ] || fail "C must be restacked onto B's new tip"
  git -C "$origin" merge-base --is-ancestor "$b_after_crash" "$c_final" \
    || fail "C ($c_final) must descend from B's new tip ($b_after_crash)"
  assert_equals "fm/stack-b" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/32.json")" "C must keep baseRefName fm/stack-b"
  assert_equals "$c_final" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-c.meta" | tail -n 1)" \
    "recovery must converge task-c.meta pr_head= to C.new_sha"
  assert_equals "0" "$(find "$case_dir/state" -maxdepth 1 -name '.stacked-restack-*.json' | wc -l | tr -d ' ')" \
    "completed recovery must remove journal"
  pass "3-level stack crash-after-B-push converges branch + pr_head= and survives git gc --prune=now"
}

test_stacked_finalize_child_meta_never_recreates_unlinked_meta() {
  local case_dir origin seed proj wt a_tip b_tip main_sha rc
  case_dir=$(make_case stack-no-recreate-meta)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/a-nrm main
  printf 'a\n' > "$seed/a.txt"; git -C "$seed" add a.txt; git -C "$seed" commit -qm "A"
  git -C "$seed" push -q -u origin fm/a-nrm
  a_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/b-nrm fm/a-nrm
  printf 'b\n' > "$seed/b.txt"; git -C "$seed" add b.txt; git -C "$seed" commit -qm "B"
  git -C "$seed" push -q -u origin fm/b-nrm
  b_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/a-nrm "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-a.meta" \
    "window=fm-task-a" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/a-nrm" "mode=direct-PR"
  fm_write_meta "$case_dir/state/task-b.meta" \
    "window=fm-task-b" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/b-nrm" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/41" "pr_head=$b_tip"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$a_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 40 https://github.com/example/repo/pull/40 OPEN fm/a-nrm "$a_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 41 https://github.com/example/repo/pull/41 OPEN fm/b-nrm "$b_tip" fm/a-nrm "$a_tip" false example repo

  # Simulate child task-b's own T2 teardown unlinking task-b.meta during B's pr edit (before finalize_restacked_child_meta).
  cat > "$case_dir/unlink-b-meta-hook.sh" <<SH
#!/usr/bin/env bash
rm -f "$case_dir/state/task-b.meta"
exit 0
SH
  chmod +x "$case_dir/unlink-b-meta-hook.sh"

  rc=0
  FM_TEST_STACK_EDIT_HOOK="$case_dir/unlink-b-meta-hook.sh" \
    stack_run_merge "$case_dir" task-a https://github.com/example/repo/pull/40 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "merge when child meta unlinked mid-restack failed: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-b.meta" \
    "finalize_restacked_child_meta must NEVER recreate an unlinked child .meta (pre-code-check Note 1)"

  # Now test write failure in finalize_restacked_child_meta: fails nonzero without marking child restacked or deleting journal,
  # and re-running after the write failure clears converges pr_head= and deletes the journal without double-pushing.
  local case2 origin2 seed2 proj2 wt2 a2_tip b2_tip main2_sha b2_new
  case2=$(make_case stack-finalize-write-fail)
  rm -f "$case2/fakebin/git"
  stack_init_repo "$case2"
  origin2="$case2/origin.git"; seed2="$case2/seed"; proj2="$case2/project"; wt2="$case2/wt"
  git -C "$seed2" checkout -q -b fm/a-wf main
  printf 'a2\n' > "$seed2/a2.txt"; git -C "$seed2" add a2.txt; git -C "$seed2" commit -qm "A2"
  git -C "$seed2" push -q -u origin fm/a-wf
  a2_tip=$(git -C "$seed2" rev-parse HEAD)
  git -C "$seed2" checkout -q -b fm/b-wf fm/a-wf
  printf 'b2\n' > "$seed2/b2.txt"; git -C "$seed2" add b2.txt; git -C "$seed2" commit -qm "B2"
  git -C "$seed2" push -q -u origin fm/b-wf
  b2_tip=$(git -C "$seed2" rev-parse HEAD)
  main2_sha=$(git -C "$origin2" rev-parse refs/heads/main)
  git clone -q -b fm/a-wf "$origin2" "$wt2"
  fm_write_meta "$case2/state/task-a2.meta" \
    "window=fm-task-a2" "worktree=$wt2" "project=$proj2" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/a-wf" "mode=direct-PR"
  fm_write_meta "$case2/state/task-b2.meta" \
    "window=fm-task-b2" "worktree=$wt2" "project=$proj2" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/b-wf" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/43" "pr_head=$b2_tip"
  printf '%s\n' "$main2_sha" > "$case2/github-base"
  printf '%s\n' "$a2_tip" > "$case2/github-head"
  stack_install_gh_mock "$case2"
  stack_write_pr_json "$case2" 42 https://github.com/example/repo/pull/42 OPEN fm/a-wf "$a2_tip" main "$main2_sha" false example repo
  stack_write_pr_json "$case2" 43 https://github.com/example/repo/pull/43 OPEN fm/b-wf "$b2_tip" fm/a-wf "$a2_tip" false example repo

  rc=0
  FM_TEST_STACK_META_TMP_PREFIX="$case2/no-such-dir/restack-tmp" \
    stack_run_merge "$case2" task-a2 https://github.com/example/repo/pull/42 --squash \
    > "$case2/stdout" 2> "$case2/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "finalize_restacked_child_meta write failure must exit nonzero"
  assert_present "$case2/state/.stacked-restack-example-repo-42.json" \
    "failed finalize_restacked_child_meta must retain restack journal for replay"
  assert_grep "pr_head=$b2_tip" "$case2/state/task-b2.meta" "stale pr_head remains before replay"

  rc=0
  stack_run_merge "$case2" task-a2 https://github.com/example/repo/pull/42 --squash \
    > "$case2/stdout2" 2> "$case2/stderr2" || rc=$?
  expect_code 0 "$rc" "replay after finalize_restacked_child_meta write failure cleared failed: $(cat "$case2/stderr2")"
  b2_new=$(git -C "$origin2" rev-parse refs/heads/fm/b-wf)
  assert_grep "pr_head=$b2_new" "$case2/state/task-b2.meta" \
    "replay after write failure must converge task-b2.meta pr_head= to new SHA"
  assert_absent "$case2/state/.stacked-restack-example-repo-42.json" \
    "replay after write failure must unlink restack journal once finalized"

  # 3. Failed fm-pr-close-items.sh (non-0/non-3) must NOT mark close_items_done or unlink the journal;
  #    replaying after the transient failure clears closes the backlog item and unlinks the journal.
  local case3 origin3 seed3 proj3 wt3 a3_tip b3_tip main3_sha
  case3=$(make_case stack-close-items-fail-replay)
  rm -f "$case3/fakebin/git"
  stack_init_repo "$case3"
  origin3="$case3/origin.git"; seed3="$case3/seed"; proj3="$case3/project"; wt3="$case3/wt"
  git -C "$seed3" checkout -q -b fm/a-ci main
  printf 'a3\n' > "$seed3/a3.txt"; git -C "$seed3" add a3.txt; git -C "$seed3" commit -qm "A3"
  git -C "$seed3" push -q -u origin fm/a-ci
  a3_tip=$(git -C "$seed3" rev-parse HEAD)
  git -C "$seed3" checkout -q -b fm/b-ci fm/a-ci
  printf 'b3\n' > "$seed3/b3.txt"; git -C "$seed3" add b3.txt; git -C "$seed3" commit -qm "B3"
  git -C "$seed3" push -q -u origin fm/b-ci
  b3_tip=$(git -C "$seed3" rev-parse HEAD)
  main3_sha=$(git -C "$origin3" rev-parse refs/heads/main)
  git clone -q -b fm/a-ci "$origin3" "$wt3"
  FM_HOME="$case3/home" FM_CONFIG_OVERRIDE="$case3/home/config" FM_STATE_OVERRIDE="$case3/state" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-tasks-axi.sh" add extra-item-44 "closed by PR 44 body" --kind docs >/dev/null || fail "add extra-item-44 failed"
  fm_write_meta "$case3/state/task-a3.meta" \
    "window=fm-task-a3" "worktree=$wt3" "project=$proj3" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/a-ci" "mode=direct-PR"
  printf '%s\n' "$main3_sha" > "$case3/github-base"
  printf '%s\n' "$a3_tip" > "$case3/github-head"
  stack_install_gh_mock "$case3"
  stack_write_pr_json "$case3" 44 https://github.com/example/repo/pull/44 OPEN fm/a-ci "$a3_tip" main "$main3_sha" false example repo
  stack_write_pr_json "$case3" 45 https://github.com/example/repo/pull/45 OPEN fm/b-ci "$b3_tip" fm/a-ci "$a3_tip" false example repo

  # Configure PR #44 body with a firstmate-backlog-closes block, and make gh-axi pr view fail on attempt 1 so fm-pr-close-items.sh exits nonzero.
  cat > "$case3/fakebin/gh-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr view" ]; then
  if [ -f "$case3/fail-close-read" ]; then
    echo "transient forge body read failure" >&2
    exit 1
  fi
  printf 'MERGED\n<!-- firstmate-backlog-closes:begin -->\nCloses-backlog-item: extra-item-44\n<!-- firstmate-backlog-closes:end -->\n'
  exit 0
fi
if [ "\${1:-}" = "api" ]; then
  printf 'merged=true\n'
  exit 0
fi
exit 0
SH
  chmod +x "$case3/fakebin/gh-axi"
  # Also override gh pr view --json state,body inside fakebin/gh when fail-close-read is present.
  sed -i.bak 's/"\*state,body\*")/"\*state,body\*") if [ -f "'"$case3"'\/fail-close-read" ]; then exit 1; fi;/' "$case3/fakebin/gh" 2>/dev/null || true
  : > "$case3/fail-close-read"
  # Replace home/data/backlog.md temporarily with a directory symlink? Simpler: make gh pr view --json state,body fail via wrapper!
  mv "$case3/fakebin/gh" "$case3/fakebin/gh.orig"
  cat > "$case3/fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr view" ] && [[ " \$* " == *" body,state "* ]]; then
  if [ -f "$case3/fail-close-read" ]; then
    echo "transient pr body read error" >&2
    exit 1
  fi
  printf 'MERGED\n<!-- firstmate-backlog-closes:begin -->\nCloses-backlog-item: extra-item-44\n<!-- firstmate-backlog-closes:end -->\n'
  exit 0
fi
exec "$case3/fakebin/gh.orig" "\$@"
SH
  chmod +x "$case3/fakebin/gh"

  rc=0
  stack_run_merge "$case3" task-a3 https://github.com/example/repo/pull/44 --squash \
    > "$case3/stdout" 2> "$case3/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "failed fm-pr-close-items.sh must cause fm-pr-merge.sh to exit nonzero and retain journal"
  assert_present "$case3/state/.stacked-restack-example-repo-44.json" \
    "failed fm-pr-close-items.sh must retain restack journal for retry"

  rm -f "$case3/fail-close-read"
  rc=0
  stack_run_merge "$case3" task-a3 https://github.com/example/repo/pull/44 --squash \
    > "$case3/stdout2" 2> "$case3/stderr2" || rc=$?
  expect_code 0 "$rc" "replay after transient fm-pr-close-items.sh failure failed: $(cat "$case3/stderr2")"
  assert_absent "$case3/state/.stacked-restack-example-repo-44.json" \
    "successful close replay must unlink restack journal"
  assert_contains "$(FM_HOME="$case3/home" FM_CONFIG_OVERRIDE="$case3/home/config" FM_STATE_OVERRIDE="$case3/state" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-tasks-axi.sh" show extra-item-44 --full)" \
    "state: done" "replay must close extra-item-44 to done"

  # 4. Same-run parent push interleaving: in A <- B <- C, if another actor pushes B right after B's pr edit (same run, before C is restacked),
  #    C revalidates B live and settles to manual instead of restacking onto B's stale SHA.
  local case4 origin4 seed4 proj4 wt4 a4_tip b4_tip c4_tip main4_sha
  case4=$(make_case stack-samerun-b-moved)
  rm -f "$case4/fakebin/git"
  stack_init_repo "$case4"
  origin4="$case4/origin.git"; seed4="$case4/seed"; proj4="$case4/project"; wt4="$case4/wt"
  git -C "$seed4" checkout -q -b fm/sr-a main
  printf 'a4\n' > "$seed4/a4.txt"; git -C "$seed4" add a4.txt; git -C "$seed4" commit -qm "A4"
  git -C "$seed4" push -q -u origin fm/sr-a
  a4_tip=$(git -C "$seed4" rev-parse HEAD)
  git -C "$seed4" checkout -q -b fm/sr-b fm/sr-a
  printf 'b4\n' > "$seed4/b4.txt"; git -C "$seed4" add b4.txt; git -C "$seed4" commit -qm "B4"
  git -C "$seed4" push -q -u origin fm/sr-b
  b4_tip=$(git -C "$seed4" rev-parse HEAD)
  git -C "$seed4" checkout -q -b fm/sr-c fm/sr-b
  printf 'c4\n' > "$seed4/c4.txt"; git -C "$seed4" add c4.txt; git -C "$seed4" commit -qm "C4"
  git -C "$seed4" push -q -u origin fm/sr-c
  c4_tip=$(git -C "$seed4" rev-parse HEAD)
  main4_sha=$(git -C "$origin4" rev-parse refs/heads/main)
  git clone -q -b fm/sr-a "$origin4" "$wt4"
  fm_write_meta "$case4/state/task-a4.meta" \
    "window=fm-task-a4" "worktree=$wt4" "project=$proj4" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/sr-a" "mode=direct-PR"
  printf '%s\n' "$main4_sha" > "$case4/github-base"
  printf '%s\n' "$a4_tip" > "$case4/github-head"
  stack_install_gh_mock "$case4"
  stack_write_pr_json "$case4" 46 https://github.com/example/repo/pull/46 OPEN fm/sr-a "$a4_tip" main "$main4_sha" false example repo
  stack_write_pr_json "$case4" 47 https://github.com/example/repo/pull/47 OPEN fm/sr-b "$b4_tip" fm/sr-a "$a4_tip" false example repo
  stack_write_pr_json "$case4" 48 https://github.com/example/repo/pull/48 OPEN fm/sr-c "$c4_tip" fm/sr-b "$b4_tip" false example repo

  cat > "$case4/push-b-samerun-hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "47" ]; then
  git -C "$seed4" fetch -q origin fm/sr-b
  git -C "$seed4" checkout -q -B fm/sr-b FETCH_HEAD
  printf 'b4-concurrent\n' > "$seed4/b4-extra.txt"
  git -C "$seed4" add b4-extra.txt
  git -C "$seed4" commit -qm "concurrent push to B mid-run"
  git -C "$seed4" push -q origin fm/sr-b
  new_b=\$(git -C "$seed4" rev-parse HEAD)
  "$JQ_BIN" --arg sha "\$new_b" '.headRefOid = \$sha' "$case4/prs/47.json" > "$case4/prs/47.json.tmp" && mv "$case4/prs/47.json.tmp" "$case4/prs/47.json"
fi
exit 0
SH
  chmod +x "$case4/push-b-samerun-hook.sh"

  rc=0
  FM_TEST_STACK_EDIT_HOOK="$case4/push-b-samerun-hook.sh" \
    stack_run_merge "$case4" task-a4 https://github.com/example/repo/pull/46 --squash \
    > "$case4/stdout" 2> "$case4/stderr" || rc=$?
  expect_code 0 "$rc" "same-run parent B push must settle C to manual cleanly: $(cat "$case4/stderr")"
  assert_equals "$c4_tip" "$(git -C "$origin4" rev-parse refs/heads/fm/sr-c)" \
    "same-run parent B push must NOT overwrite C onto B's superseded SHA"
  assert_grep "stacked-child-restack:" "$case4/stderr" "C must emit manual stacked-child-restack diagnostic"
  [ -n "$(git -C "$proj4" for-each-ref --contains "$c4_tip" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "C's pre-restack tip must stay held in refs/fm/custody/"
  pass "finalize_restacked_child_meta write-fail replay, close-items failure retention, same-run parent push revalidation, and unlinked .meta safety work"
}

test_stacked_3_level_crash_after_b_completion_concurrent_push_marks_c_manual() {
  local case_dir origin seed proj wt a_tip b_tip c_tip main_sha rc b_restacked b_pushed_out_of_band
  case_dir=$(make_case stack-3level-b-moved)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/m-a main
  printf 'a\n' > "$seed/a.txt"; git -C "$seed" add a.txt; git -C "$seed" commit -qm "A"
  git -C "$seed" push -q -u origin fm/m-a
  a_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/m-b fm/m-a
  printf 'b\n' > "$seed/b.txt"; git -C "$seed" add b.txt; git -C "$seed" commit -qm "B"
  git -C "$seed" push -q -u origin fm/m-b
  b_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/m-c fm/m-b
  printf 'c\n' > "$seed/c.txt"; git -C "$seed" add c.txt; git -C "$seed" commit -qm "C"
  git -C "$seed" push -q -u origin fm/m-c
  c_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/m-a "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-a.meta" \
    "window=fm-task-a" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/m-a" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$a_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 50 https://github.com/example/repo/pull/50 OPEN fm/m-a "$a_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 51 https://github.com/example/repo/pull/51 OPEN fm/m-b "$b_tip" fm/m-a "$a_tip" false example repo
  stack_write_pr_json "$case_dir" 52 https://github.com/example/repo/pull/52 OPEN fm/m-c "$c_tip" fm/m-b "$b_tip" false example repo

  # Crash on C's git push AFTER B has completely finished restack (marked restacked).
  real_git=$(command -v git)
  : > "$case_dir/crash-on-c-push"
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
if [ -f "$case_dir/crash-on-c-push" ]; then
  for arg in "\$@"; do
    case "\$arg" in
      *fm/m-c*)
        for a2 in "\$@"; do
          if [ "\$a2" = push ]; then
            rm -f "$case_dir/crash-on-c-push"
            kill_pids=""
            pid=\$\$
            while [ "\$pid" -gt 1 ]; do
              ppid=\$(ps -o ppid= -p "\$pid" 2>/dev/null | tr -d ' ')
              [ -n "\$ppid" ] && [ "\$ppid" -gt 1 ] || break
              kill_pids="\$ppid \$kill_pids"
              args=\$(ps -o args= -p "\$ppid" 2>/dev/null || true)
              case "\$args" in
                *fm-pr-merge.sh*)
                  for kp in \$kill_pids; do kill -KILL "\$kp" 2>/dev/null || true; done
                  exit 137
                  ;;
              esac
              pid=\$ppid
            done
            exit 137
          fi
        done
        ;;
    esac
  done
fi
exec "$real_git" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"

  rc=0
  stack_run_merge "$case_dir" task-a https://github.com/example/repo/pull/50 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "simulated crash at C push must abort"
  rm -f "$case_dir/fakebin/git"

  b_restacked=$(git -C "$origin" rev-parse refs/heads/fm/m-b)
  [ "$b_restacked" != "$b_tip" ] || fail "B must be restacked before crash at C"

  # Now push a new concurrent commit directly onto B before C recovers!
  git -C "$seed" fetch -q origin fm/m-b
  git -C "$seed" checkout -q -B fm/m-b origin/fm/m-b
  printf 'b-concurrent\n' > "$seed/b-concurrent.txt"
  git -C "$seed" add b-concurrent.txt
  git -C "$seed" commit -qm "concurrent push to B"
  git -C "$seed" push -q origin fm/m-b
  b_pushed_out_of_band=$(git -C "$seed" rev-parse HEAD)
  # shellcheck disable=SC2016 # jq variables are intentional single-quoted syntax.
  "$JQ_BIN" -c --arg h "$b_pushed_out_of_band" --arg b "main" \
    '.headRefOid = $h | .baseRefName = $b' "$case_dir/prs/51.json" > "$case_dir/prs/51.json.tmp"
  mv "$case_dir/prs/51.json.tmp" "$case_dir/prs/51.json"

  # Re-run recovery: B fails live ready_parents revalidation, so C is marked manual and NOT restacked onto stale B!
  rc=0
  stack_run_merge "$case_dir" task-a https://github.com/example/repo/pull/50 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "recovery after concurrent push to B failed: $(cat "$case_dir/stderr")"

  assert_equals "$c_tip" "$(git -C "$origin" rev-parse refs/heads/fm/m-c)" \
    "C must NOT be restacked onto B's stale tip after B received a concurrent push"
  assert_equals "$b_pushed_out_of_band" "$(git -C "$origin" rev-parse refs/heads/fm/m-b)" \
    "concurrent push to B must remain intact"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" \
    "C excluded by live B revalidation must emit actionable stacked-child-restack manual notice"
  [ -n "$(git -C "$proj" for-each-ref --contains "$c_tip" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "C's pre-restack tip must stay held in custody"
  pass "live ready_parents revalidation excludes concurrently pushed B and classifies C manual"
}

test_stacked_checkpoint1_and_checkpoint2_child_retarget_interleavings() {
  local case_dir origin seed proj wt p_tip c1_tip c2_tip main_sha rc
  case_dir=$(make_case stack-checkpoints)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p-cp main
  printf 'pcp\n' > "$seed/pcp.txt"; git -C "$seed" add pcp.txt; git -C "$seed" commit -qm "p-cp"
  git -C "$seed" push -q -u origin fm/p-cp
  p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-cp1 fm/p-cp
  printf 'cp1\n' > "$seed/cp1.txt"; git -C "$seed" add cp1.txt; git -C "$seed" commit -qm "c-cp1"
  git -C "$seed" push -q -u origin fm/c-cp1
  c1_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-cp2 fm/p-cp
  printf 'cp2\n' > "$seed/cp2.txt"; git -C "$seed" add cp2.txt; git -C "$seed" commit -qm "c-cp2"
  git -C "$seed" push -q -u origin fm/c-cp2
  c2_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-cp "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-cp" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 120 https://github.com/example/repo/pull/120 OPEN fm/p-cp "$p_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 121 https://github.com/example/repo/pull/121 OPEN fm/c-cp1 "$c1_tip" fm/p-cp "$p_tip" false example repo
  stack_write_pr_json "$case_dir" 122 https://github.com/example/repo/pull/122 OPEN fm/c-cp2 "$c2_tip" fm/p-cp "$p_tip" false example repo

  # Checkpoint 1: immediately after parent #120 merges, retarget #121 out-of-band to other-branch before pre-push view.
  cat > "$case_dir/cp1-merge-hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = 120 ] && [ ! -f "$case_dir/cp1-fired" ]; then
  : > "$case_dir/cp1-fired"
  # Defer retarget until after gh pr merge finishes by staging flag; view-hook triggers when #121 is probed post-merge.
  : > "$case_dir/cp1-retarget-on-view"
fi
exit 0
SH
  cat > "$case_dir/cp1-view-hook.sh" <<SH
#!/usr/bin/env bash
if [ -f "$case_dir/cp1-retarget-on-view" ] && { [ "\${1:-}" = 121 ] || [ "\${1##*/}" = 121 ]; }; then
  rm -f "$case_dir/cp1-retarget-on-view"
  "$JQ_BIN" -c '.baseRefName = "other-branch"' "$case_dir/prs/121.json" > "$case_dir/prs/121.json.tmp"
  mv "$case_dir/prs/121.json.tmp" "$case_dir/prs/121.json"
fi
exit 0
SH
  # Checkpoint 2: between git push of #122 and pre-edit Checkpoint 2 view, retarget #122 to other-branch!
  real_git=$(command -v git)
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
"$real_git" "\$@"
rc=\$?
if [ "\$rc" -eq 0 ]; then
  for arg in "\$@"; do
    case "\$arg" in
      *fm/c-cp2*)
        for a2 in "\$@"; do
          if [ "\$a2" = push ]; then
            "$JQ_BIN" -c '.baseRefName = "other-branch"' "$case_dir/prs/122.json" > "$case_dir/prs/122.json.tmp"
            mv "$case_dir/prs/122.json.tmp" "$case_dir/prs/122.json"
            break
          fi
        done
        ;;
    esac
  done
fi
exit "\$rc"
SH
  chmod +x "$case_dir/cp1-merge-hook.sh" "$case_dir/cp1-view-hook.sh" "$case_dir/fakebin/git"

  rc=0
  FM_TEST_STACK_MERGE_HOOK="$case_dir/cp1-merge-hook.sh" \
  FM_TEST_STACK_VIEW_HOOK="$case_dir/cp1-view-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/120 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "Checkpoint 1 & 2 retarget interleaving failed: $(cat "$case_dir/stderr")"

  # Checkpoint 1 child #121: neither branch tip nor baseRefName overwritten.
  assert_equals "$c1_tip" "$(git -C "$origin" rev-parse refs/heads/fm/c-cp1)" \
    "Checkpoint 1 retarget must NOT push fm/c-cp1"
  assert_equals "other-branch" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/121.json")" \
    "Checkpoint 1 retarget must preserve other-branch"
  assert_no_grep 'pr edit 121 ' "$case_dir/gh.log" "Checkpoint 1 retarget must NOT call gh pr edit 121"

  # Checkpoint 2 child #122: new baseRefName 'other-branch' NOT overwritten by gh pr edit, old_sha preserved in custody.
  assert_equals "other-branch" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/122.json")" \
    "Checkpoint 2 retarget must NOT overwrite other-branch"
  assert_no_grep 'pr edit 122 ' "$case_dir/gh.log" "Checkpoint 2 retarget must NOT call gh pr edit 122"
  [ -n "$(git -C "$proj" for-each-ref --contains "$c2_tip" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "Checkpoint 2 retarget must keep pre-restack $c2_tip in refs/fm/custody/"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" \
    "Checkpoint 1 & 2 retargets must report actionable manual status"
  pass "Checkpoint 1 and Checkpoint 2 out-of-band child retargets never overwrite base or lose custody"
}

test_stacked_parent_head_bounce_same_head_base_retarget_and_out_of_band_base() {
  local case_dir origin seed proj wt h_a h_b c_a_tip c_b_tip main_sha release_sha rc
  case_dir=$(make_case stack-bounce-and-base)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b release main
  printf 'rel\n' > "$seed/rel.txt"; git -C "$seed" add rel.txt; git -C "$seed" commit -qm "release base"
  git -C "$seed" push -q -u origin release
  release_sha=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/p-bounce main
  printf 'ha\n' > "$seed/ha.txt"; git -C "$seed" add ha.txt; git -C "$seed" commit -qm "head A"
  h_a=$(git -C "$seed" rev-parse HEAD)
  printf 'hb\n' > "$seed/hb.txt"; git -C "$seed" add hb.txt; git -C "$seed" commit -qm "head B"
  h_b=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" push -q -u origin fm/p-bounce

  # Child created off h_a.
  git -C "$seed" checkout -q -b fm/c-bounce "$h_a"
  printf 'cb\n' > "$seed/cb.txt"; git -C "$seed" add cb.txt; git -C "$seed" commit -qm "child on A"
  git -C "$seed" push -q -u origin fm/c-bounce
  c_a_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-bounce "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-bounce" "mode=direct-PR"

  stack_install_gh_mock "$case_dir"

  # Attempt 1: parent at (H_A, main) fails gh pr merge transiently (journal keeps H_A:main attempt).
  git -C "$origin" update-ref refs/heads/fm/p-bounce "$h_a"
  git -C "$wt" checkout -q -B fm/p-bounce "$h_a"
  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$h_a" > "$case_dir/github-head"
  stack_write_pr_json "$case_dir" 130 https://github.com/example/repo/pull/130 OPEN fm/p-bounce "$h_a" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 131 https://github.com/example/repo/pull/131 OPEN fm/c-bounce "$c_a_tip" fm/p-bounce "$h_a" false example repo

  cat > "$case_dir/fail-merge-once.sh" <<SH
#!/usr/bin/env bash
if [ -f "$case_dir/fail-merge-flag" ]; then
  rm -f "$case_dir/fail-merge-flag"
  echo "transient gh pr merge failure" >&2
  exit 1
fi
exit 0
SH
  chmod +x "$case_dir/fail-merge-once.sh"
  : > "$case_dir/fail-merge-flag"
  FM_TEST_STACK_MERGE_HOOK="$case_dir/fail-merge-once.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/130 --squash >/dev/null 2>&1 || true

  # Attempt 2: parent bounces to (H_B, main) with transient failure.
  git -C "$origin" update-ref refs/heads/fm/p-bounce "$h_b"
  git -C "$wt" checkout -q -B fm/p-bounce "$h_b"
  printf '%s\n' "$h_b" > "$case_dir/github-head"
  stack_write_pr_json "$case_dir" 130 https://github.com/example/repo/pull/130 OPEN fm/p-bounce "$h_b" main "$main_sha" false example repo
  : > "$case_dir/fail-merge-flag"
  FM_TEST_STACK_MERGE_HOOK="$case_dir/fail-merge-once.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/130 --squash >/dev/null 2>&1 || true

  # Attempt 3: parent bounces back to (H_A, main) AND changes base to (H_A, release) -> same-head base retarget!
  git -C "$origin" update-ref refs/heads/fm/p-bounce "$h_a"
  git -C "$wt" checkout -q -B fm/p-bounce "$h_a"
  printf '%s\n' "$release_sha" > "$case_dir/github-base"
  printf '%s\n' "$h_a" > "$case_dir/github-head"
  stack_write_pr_json "$case_dir" 130 https://github.com/example/repo/pull/130 OPEN fm/p-bounce "$h_a" release "$release_sha" false example repo
  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/130 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "A->B->A head bounce + same-head base retarget failed: $(cat "$case_dir/stderr")"
  assert_grep 'pr edit 131 --repo example/repo --base release' "$case_dir/gh.log" \
    "same-head base retarget must restack child onto release"
  git -C "$origin" merge-base --is-ancestor release refs/heads/fm/c-bounce \
    || fail "child must descend from release after same-head base retarget"

  # Out-of-band unrecorded parent base retarget: parent journal recorded attempts for (h_a:main) only,
  # but live GitHub PR reports MERGED into unrecorded 'other-release'. Must mark manual, never push!
  git -C "$seed" checkout -q -b other-release main
  printf 'orel\n' > "$seed/orel.txt"; git -C "$seed" add orel.txt; git -C "$seed" commit -qm "other-release"
  git -C "$seed" push -q -u origin other-release
  git -C "$seed" checkout -q -b fm/p-oob main
  printf 'poob\n' > "$seed/poob.txt"; git -C "$seed" add poob.txt; git -C "$seed" commit -qm "p-oob"
  git -C "$seed" push -q -u origin fm/p-oob
  local poob_tip coob_tip
  poob_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" checkout -q -b fm/c-oob fm/p-oob
  printf 'coob\n' > "$seed/coob.txt"; git -C "$seed" add coob.txt; git -C "$seed" commit -qm "c-oob"
  git -C "$seed" push -q -u origin fm/c-oob
  coob_tip=$(git -C "$seed" rev-parse HEAD)
  c_b_tip=$coob_tip

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$poob_tip" > "$case_dir/github-head"
  fm_write_meta "$case_dir/state/task-x2.meta" \
    "window=fm-task-x2" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-oob" "mode=direct-PR"
  stack_write_pr_json "$case_dir" 135 https://github.com/example/repo/pull/135 OPEN fm/p-oob "$poob_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 136 https://github.com/example/repo/pull/136 OPEN fm/c-oob "$c_b_tip" fm/p-oob "$poob_tip" false example repo
  : > "$case_dir/fail-merge-flag"
  FM_TEST_STACK_MERGE_HOOK="$case_dir/fail-merge-once.sh" \
    stack_run_merge "$case_dir" task-x2 https://github.com/example/repo/pull/135 --squash >/dev/null 2>&1 || true

  # Simulate out-of-band merge into unrecorded base 'other-release'.
  "$JQ_BIN" -c '.state = "MERGED" | .mergedAt = "2026-12-12T00:00:00Z" | .baseRefName = "other-release"' \
    "$case_dir/prs/135.json" > "$case_dir/prs/135.json.tmp"
  mv "$case_dir/prs/135.json.tmp" "$case_dir/prs/135.json"
  : > "$case_dir/gh.log"
  rc=0
  stack_run_merge "$case_dir" task-x2 https://github.com/example/repo/pull/135 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "out-of-band unrecorded parent base recovery failed: $(cat "$case_dir/stderr")"
  assert_equals "$c_b_tip" "$(git -C "$origin" rev-parse refs/heads/fm/c-oob)" \
    "out-of-band unrecorded base must NEVER push child branch"
  assert_no_grep 'pr edit 136 ' "$case_dir/gh.log" "out-of-band unrecorded base must NEVER retarget child PR"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" \
    "out-of-band unrecorded base must emit actionable manual notice"
  pass "A->B->A head bounce, same-head base retarget, and out-of-band unrecorded base behave safely"
}

test_stacked_teardown_exit_75_exclusion_sweep_and_post_unlink_prune() {
  local case_dir origin seed proj wt out rc
  case_dir=$(make_case stack-teardown-75)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/td-task main
  printf 'td\n' > "$seed/td.txt"; git -C "$seed" add td.txt; git -C "$seed" commit -qm "td work"
  git -C "$seed" push -q -u origin fm/td-task
  git -C "$seed" checkout -q main
  git -C "$seed" merge --ff-only -q fm/td-task
  git -C "$seed" push -q origin main
  git -C "$proj" pull -q origin main
  git -C "$proj" fetch -q origin refs/heads/fm/td-task:refs/heads/fm/td-task
  git -C "$proj" worktree add -q "$wt" fm/td-task

  local pr_url="https://github.com/example/repo/pull/150"
  local td_tip
  td_tip=$(git -C "$wt" rev-parse HEAD)
  fm_fake_docker "$case_dir/fakebin"
  fm_fake_exit0 "$case_dir/fakebin" lsof treehouse no-mistakes
  mkfifo "$case_dir/td-pane.fifo"
  bash -c 'read -r _ < "$1"' _ "$case_dir/td-pane.fifo" &
  local td_pane_pid=$!
  PIDS_TO_KILL+=("$td_pane_pid")
  cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  list-windows*'#{window_id}|#{window_name}'*) printf '@1|fm-task-td\n' ;;
  list-windows*) printf 'fm-task-td\n' ;;
  *'#{window_name}|#{pane_id}|#{pane_pid}'*) printf 'fm-task-td|%%1|%s\n' "$td_pane_pid" ;;
  *'#{pane_pid}'*) printf '%s\n' "$td_pane_pid" ;;
  capture-pane*) printf '> \n' ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 150 "$pr_url" MERGED fm/td-task "$td_tip" main "$td_tip" false example repo
  rm -f "$case_dir/state/task-x1.meta"
  fm_write_meta "$case_dir/state/task-td.meta" \
    "window=firstmate:fm-task-td" "backend=tmux" "worktree=$wt" "project=$proj" "kind=ship" \
    "harness=claude" "spawn_gen=s1.15.1" "branch=fm/td-task" "mode=direct-PR" \
    "pr=$pr_url" "pr_head=$td_tip"
  printf 'done [at=1]: %s\n' "$pr_url" > "$case_dir/state/task-td.status"
  : > "$case_dir/state/task-td.control-exit"
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nexample/repo\n150\n' > "$case_dir/state/task-td.pr-poll-merge-notified"
  chmod 0600 "$case_dir/state/task-td.pr-poll-merge-notified"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-tasks-axi.sh" \
    add task-td "teardown exclusion task" --kind ship --repo project >/dev/null
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-tasks-axi.sh" \
    start task-td >/dev/null

  # 1. Matching task_id journal -> fm-teardown.sh exits 75 before touching worktree/meta/.backlog-close!
  printf '{"task_id":"task-td","pr_url":"%s"}\n' "$pr_url" > "$case_dir/state/.stacked-restack-example-repo-150.json"
  rc=0
  out=$(PATH="$case_dir/fakebin:$PATH" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 \
    "$ROOT/bin/fm-teardown.sh" task-td 2>&1) || rc=$?
  expect_code 75 "$rc" "teardown with open matching restack journal must exit 75 (got: $out)"
  assert_present "$case_dir/state/task-td.meta" "exit-75 refusal must leave .meta untouched"
  assert_absent "$case_dir/state/task-td.backlog-close" "exit-75 refusal must not stage .backlog-close"

  # fm-merge-prune.sh sweep keeps .merge-prune pending on exit 75 backoff.
  cat > "$case_dir/state/task-td.merge-prune" <<PRUNE
version=fm-merge-prune-v1
pr=$pr_url
branch=fm/td-task
state=pending
attempts=0
next_at=0
wake_sent=0
armed_at=0
returned=0
PRUNE
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_ROOT_OVERRIDE="$ROOT" FM_TEST_JQ="$JQ_BIN" FM_TEST_STACK_PRS_DIR="$case_dir/prs" FM_TEST_GH_LOG="$case_dir/gh.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-merge-prune.sh" sweep >/dev/null 2>&1 || true
  assert_present "$case_dir/state/task-td.meta" "merge-prune sweep under exit-75 exclusion must not tear down task-td"
  assert_grep 'state=pending' "$case_dir/state/task-td.merge-prune" "merge-prune sweep must keep task-td.merge-prune pending"

  # 2. Malformed JSON or missing/invalid task_id -> exits 75 AND emits observable UNKNOWN: naming journal path (Note 2).
  rm -f "$case_dir/state/.stacked-restack-example-repo-150.json"
  printf '{broken-json\n' > "$case_dir/state/.stacked-restack-bad.json"
  rc=0
  out=$(PATH="$case_dir/fakebin:$PATH" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 \
    "$ROOT/bin/fm-teardown.sh" task-td 2>&1) || rc=$?
  expect_code 75 "$rc" "teardown with malformed journal must exit 75 (got: $out)"
  assert_contains "$out" "UNKNOWN:" "malformed journal exit-75 must emit UNKNOWN: diagnostic (Note 2)"
  assert_contains "$out" ".stacked-restack-bad.json" "UNKNOWN: diagnostic must name the journal path (Note 2)"
  rm -f "$case_dir/state/.stacked-restack-bad.json"

  printf '{"pr_url":"%s"}\n' "$pr_url" > "$case_dir/state/.stacked-restack-notask.json"
  rc=0
  out=$(PATH="$case_dir/fakebin:$PATH" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 \
    "$ROOT/bin/fm-teardown.sh" task-td 2>&1) || rc=$?
  expect_code 75 "$rc" "teardown with missing task_id journal must exit 75 (got: $out)"
  assert_contains "$out" "UNKNOWN:" "missing task_id exit-75 must emit UNKNOWN: diagnostic"
  assert_contains "$out" ".stacked-restack-notask.json" "UNKNOWN: diagnostic must name missing-task_id journal path"
  rm -f "$case_dir/state/.stacked-restack-notask.json"

  # 3. Valid journal belonging to ANOTHER task (task_id != task-td) allows teardown & sweep to complete!
  printf '{"task_id":"other-task","pr_url":"https://github.com/example/repo/pull/999"}\n' \
    > "$case_dir/state/.stacked-restack-example-repo-999.json"
  printf 'next_at=0\n' > "$case_dir/state/.next"
  sed 's/^next_at=.*/next_at=0/' "$case_dir/state/task-td.merge-prune" > "$case_dir/state/task-td.merge-prune.tmp"
  mv "$case_dir/state/task-td.merge-prune.tmp" "$case_dir/state/task-td.merge-prune"
  rm -f "$case_dir/state/.next"

  # Also exercises post-journal-unlink durable pre-armed .merge-prune replay via fm-merge-prune.sh sweep!
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 \
    FM_TEST_JQ="$JQ_BIN" FM_TEST_STACK_PRS_DIR="$case_dir/prs" FM_TEST_GH_LOG="$case_dir/gh.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-merge-prune.sh" sweep >/dev/null 2>&1 || fail "sweep after journal release failed"
  assert_absent "$case_dir/state/task-td.meta" "sweep with unrelated journal must complete teardown"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-tasks-axi.sh" show task-td --full \
    | grep -Eq '^[[:space:]]*state:[[:space:]]*done$' \
    || fail "sweep must close task-td to done"
  pass "fm-teardown.sh exit 75 excludes matching/corrupt journals (UNKNOWN: path) and allows unrelated journals + durable prune replay"
}

test_stacked_journal_recovery_after_force_teardown_and_auth_refusals() {
  local case_dir origin seed proj wt p_tip c_tip main_sha rc out
  case_dir=$(make_case stack-force-td-auth)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p-ftd main
  printf 'pftd\n' > "$seed/pftd.txt"; git -C "$seed" add pftd.txt; git -C "$seed" commit -qm "p-ftd"
  git -C "$seed" push -q -u origin fm/p-ftd
  p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-ftd fm/p-ftd
  printf 'cftd\n' > "$seed/cftd.txt"; git -C "$seed" add cftd.txt; git -C "$seed" commit -qm "c-ftd"
  git -C "$seed" push -q -u origin fm/c-ftd
  c_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-ftd "$origin" "$wt"
  fm_fake_docker "$case_dir/fakebin"
  fm_fake_exit0 "$case_dir/fakebin" lsof tmux treehouse no-mistakes
  rm -f "$case_dir/state/task-x1.meta"
  fm_write_meta "$case_dir/state/task-ftd.meta" \
    "worktree=$wt" "project=$proj" "kind=ship" \
    "harness=headless" "spawn_gen=s1.16.1" "model=gpt-5.1-codex" "branch=fm/p-ftd" "mode=direct-PR"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-tasks-axi.sh" \
    add task-ftd "force teardown recovery" --kind ship --repo project >/dev/null
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-tasks-axi.sh" \
    start task-ftd >/dev/null

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 160 https://github.com/example/repo/pull/160 OPEN fm/p-ftd "$p_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 161 https://github.com/example/repo/pull/161 OPEN fm/c-ftd "$c_tip" fm/p-ftd "$p_tip" false example repo

  # Process 1: writes journal, merges parent #160, crashes right at child #161 edit.
  : > "$case_dir/crash-ftd"
  cat > "$case_dir/crash-edit-ftd.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = 161 ] && [ -f "$case_dir/crash-ftd" ]; then
  rm -f "$case_dir/crash-ftd"
  kill_pids=""
  pid=\$\$
  while [ "\$pid" -gt 1 ]; do
    ppid=\$(ps -o ppid= -p "\$pid" 2>/dev/null | tr -d ' ')
    [ -n "\$ppid" ] && [ "\$ppid" -gt 1 ] || break
    kill_pids="\$ppid \$kill_pids"
    args=\$(ps -o args= -p "\$ppid" 2>/dev/null || true)
    case "\$args" in
      *fm-pr-merge.sh*)
        for kp in \$kill_pids; do kill -KILL "\$kp" 2>/dev/null || true; done
        exit 137
        ;;
    esac
    pid=\$ppid
  done
  exit 137
fi
exit 0
SH
  chmod +x "$case_dir/crash-edit-ftd.sh"
  FM_TEST_STACK_EDIT_HOOK="$case_dir/crash-edit-ftd.sh" \
    stack_run_merge "$case_dir" task-ftd https://github.com/example/repo/pull/160 --squash >/dev/null 2>&1 || true
  assert_present "$case_dir/state/.stacked-restack-example-repo-160.json" "Process 1 must persist journal"

  # Captain runs --force teardown (removing task-ftd.meta and worktree $wt).
  printf 'Captain authorized force teardown test.\n' > "$case_dir/drop.txt"
  PATH="$case_dir/fakebin:$PATH" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_CONFIG_OVERRIDE="$case_dir/home/config" FM_ROOT_OVERRIDE="$ROOT" FM_TEARDOWN_GUARD_DONE=1 \
    FM_TEST_JQ="$JQ_BIN" FM_TEST_STACK_PRS_DIR="$case_dir/prs" FM_TEST_GH_LOG="$case_dir/gh.log" \
    "$ROOT/bin/fm-teardown.sh" task-ftd --force --drop-file "$case_dir/drop.txt" >/dev/null 2>&1 || fail "captain --force teardown failed"
  rm -rf "$wt"
  assert_absent "$case_dir/state/task-ftd.meta" "force teardown removed task-ftd.meta"

  # Refusal 1: mismatched pr_url -> refuses exit 1, zero edits/cleanup.
  : > "$case_dir/gh.log"
  cp "$case_dir/state/.stacked-restack-example-repo-160.json" "$case_dir/journal.bak"
  "$JQ_BIN" -c '.pr_url = "https://github.com/other/repo/pull/160"' "$case_dir/journal.bak" \
    > "$case_dir/state/.stacked-restack-example-repo-160.json"
  rc=0
  stack_run_merge "$case_dir" task-ftd https://github.com/example/repo/pull/160 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  mv "$case_dir/journal.bak" "$case_dir/state/.stacked-restack-example-repo-160.json"
  [ "$rc" -ne 0 ] || fail "mismatched pr_url journal recovery must refuse"
  assert_no_grep 'pr edit 161 ' "$case_dir/gh.log" "mismatched pr_url must not edit PR #161"

  # Refusal 1b: mismatched task_id against exact PR URL.
  rc=0
  out=$(stack_run_merge "$case_dir" wrong-task https://github.com/example/repo/pull/160 --squash 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "mismatched task_id journal recovery must refuse"
  assert_present "$case_dir/state/.stacked-restack-example-repo-160.json" "mismatched task_id must preserve journal"
  assert_no_grep 'pr edit 161 ' "$case_dir/gh.log" "mismatched task_id must not edit PR #161"

  # Refusal 2: unauthorized FM_SUPERVISION_ACTOR=branch -> refuses before recovery.
  rc=0
  out=$(FM_SUPERVISION_ACTOR=branch stack_run_merge "$case_dir" task-ftd https://github.com/example/repo/pull/160 --squash 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "unauthorized branch actor journal recovery must refuse"
  assert_present "$case_dir/state/.stacked-restack-example-repo-160.json" "branch actor refusal must preserve journal"
  assert_no_grep 'pr edit 161 ' "$case_dir/gh.log" "branch actor refusal must not edit PR #161"

  # Refusal 3: wrong landing home (secondmate home on firstmate-lineage repo) -> refuses before recovery.
  local sm_case="$TMP_ROOT/stack-ftd-secondmate"
  mkdir -p "$sm_case/home/state" "$sm_case/home/data" "$sm_case/home/config"
  : > "$sm_case/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$case_dir/home" > "$sm_case/home/.fm-secondmate-parent"
  cp "$case_dir/state/.stacked-restack-example-repo-160.json" "$sm_case/home/state/.stacked-restack-example-repo-160.json"
  # Set FM_ROOT_OVERRIDE=$proj so fm_role_self_repo matches $proj's root-commit lineage as Firstmate's own repo.
  rc=0
  FM_HOME="$sm_case/home" FM_STATE_OVERRIDE="$sm_case/home/state" FM_ROOT_OVERRIDE="$proj" \
  FM_TEST_JQ="$JQ_BIN" FM_TEST_STACK_PRS_DIR="$case_dir/prs" FM_TEST_ORIGIN_GIT="$origin" \
  FM_TEST_GH_LOG="$case_dir/gh.log" FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" FM_TEST_GH_HEAD="$case_dir/github-head" \
  FM_TEST_GH_BRANCH="$case_dir/github-branch.json" FM_TEST_GH_REQUIRED_RULES="$case_dir/github-required-rules.json" \
  FM_TEST_GH_RULES="$case_dir/github-rules" PATH="$case_dir/fakebin:$PATH" \
    "$PR_MERGE" task-ftd https://github.com/example/repo/pull/160 --squash >"$sm_case/out" 2>"$sm_case/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "wrong landing home (secondmate) must refuse journal recovery"
  assert_no_grep 'pr edit 161 ' "$case_dir/gh.log" "wrong landing home must not edit PR #161"

  # Process 2: authorized caller recovers cleanly via project_repo ($proj) even though .meta and $wt are gone!
  rc=0
  stack_run_merge "$case_dir" task-ftd https://github.com/example/repo/pull/160 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "authorized recovery after --force teardown failed: $(cat "$case_dir/stderr")"
  assert_grep 'pr edit 161 --repo example/repo --base main' "$case_dir/gh.log" "Process 2 must finish retargeting #161"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/c-ftd || fail "recovered #161 must descend from main"
  assert_absent "$case_dir/state/.stacked-restack-example-repo-160.json" "completed recovery must remove journal"
  pass "journal-first recovery works after --force teardown while refusing mismatched task_id, branch actor, and wrong landing home"
}

pr_merge_stacked_recovery_cases=(
test_stacked_3_level_crash_after_b_push_converges_meta_and_survives_gc
test_stacked_finalize_child_meta_never_recreates_unlinked_meta
test_stacked_3_level_crash_after_b_completion_concurrent_push_marks_c_manual
test_stacked_checkpoint1_and_checkpoint2_child_retarget_interleavings
test_stacked_parent_head_bounce_same_head_base_retarget_and_out_of_band_base
test_stacked_teardown_exit_75_exclusion_sweep_and_post_unlink_prune
test_stacked_journal_recovery_after_force_teardown_and_auth_refusals
)
fm_test_run_cases "${pr_merge_stacked_recovery_cases[@]}" -- "$@"
