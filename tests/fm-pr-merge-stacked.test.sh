#!/usr/bin/env bash
# bin/fm-pr-merge.sh: stacked PR restack, GraphQL pagination, fork isolation,
# pushurl/insteadOf safety, merge-queue scope, and topology fallback tests.
# Shared fixtures: tests/fm-pr-merge-stacked-helpers.sh.

# shellcheck source=tests/fm-pr-merge-stacked-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-stacked-helpers.sh"

test_stacked_squash_single_and_multi_commit_restack_and_custody() {
  local case_dir origin seed proj wt parent_tip child_single_old child_multi_old child_conflict_old main_post
  local rc new_single new_multi new_conflict c_count
  case_dir=$(make_case stack-squash-multi)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  # Parent branch fm/parent-1 touching only-parent.txt and shared.txt.
  git -C "$seed" checkout -q -b fm/parent-1 main
  printf 'parent-only\n' > "$seed/only-parent.txt"
  git -C "$seed" add only-parent.txt
  git -C "$seed" commit -qm "parent commit 1"
  printf 'line1-from-parent\nline2\nline3\nline4\n' > "$seed/shared.txt"
  git -C "$seed" add shared.txt
  git -C "$seed" commit -qm "parent commit 2"
  git -C "$seed" push -q -u origin fm/parent-1
  parent_tip=$(git -C "$seed" rev-parse HEAD)

  # Single-commit clean child PR #2 modifying same hunk of shared.txt (requires --merge-base=<c^1>).
  git -C "$seed" checkout -q -b fm/child-single fm/parent-1
  printf 'line1-from-child-single\nline2\nline3\nline4\n' > "$seed/shared.txt"
  printf 'child-single\n' > "$seed/single.txt"
  git -C "$seed" add shared.txt single.txt
  git -C "$seed" commit -qm "child single edit"
  git -C "$seed" push -q -u origin fm/child-single
  child_single_old=$(git -C "$seed" rev-parse HEAD)

  # Multi-commit (2 commits) clean child PR #3 on top of parent_tip.
  git -C "$seed" checkout -q -b fm/child-multi fm/parent-1
  printf 'multi-step-1\n' > "$seed/multi1.txt"
  git -C "$seed" add multi1.txt
  git -C "$seed" commit -qm "multi child commit 1"
  printf 'multi-step-2\n' > "$seed/multi2.txt"
  git -C "$seed" add multi2.txt
  git -C "$seed" commit -qm "multi child commit 2"
  git -C "$seed" push -q -u origin fm/child-multi
  child_multi_old=$(git -C "$seed" rev-parse HEAD)

  # Conflicted child PR #4 colliding with post-parent main.
  git -C "$seed" checkout -q -b fm/child-conflict fm/parent-1
  printf 'child-conflict-edit\n' > "$seed/conflict.txt"
  git -C "$seed" add conflict.txt
  git -C "$seed" commit -qm "child conflict"
  git -C "$seed" push -q -u origin fm/child-conflict
  child_conflict_old=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q main
  printf 'main-conflict-edit\n' > "$seed/conflict.txt"
  git -C "$seed" add conflict.txt
  git -C "$seed" commit -qm "main conflict"
  git -C "$seed" push -q origin main
  main_post=$(git -C "$seed" rev-parse HEAD)

  git clone -q -b fm/parent-1 "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/parent-1" "mode=direct-PR"
  fm_write_meta "$case_dir/state/task-2.meta" \
    "window=fm-task-2" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/child-single" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/2" "pr_head=$child_single_old"
  fm_write_meta "$case_dir/state/task-3.meta" \
    "window=fm-task-3" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/child-multi" "mode=direct-PR" \
    "pr=https://github.com/example/repo/pull/3" "pr_head=$child_multi_old"

  printf '%s\n' "$main_post" > "$case_dir/github-base"
  printf '%s\n' "$parent_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 1 https://github.com/example/repo/pull/1 OPEN fm/parent-1 "$parent_tip" main "$main_post" false example repo
  stack_write_pr_json "$case_dir" 2 https://github.com/example/repo/pull/2 OPEN fm/child-single "$child_single_old" fm/parent-1 "$parent_tip" false example repo
  stack_write_pr_json "$case_dir" 3 https://github.com/example/repo/pull/3 OPEN fm/child-multi "$child_multi_old" fm/parent-1 "$parent_tip" false example repo
  stack_write_pr_json "$case_dir" 4 https://github.com/example/repo/pull/4 OPEN fm/child-conflict "$child_conflict_old" fm/parent-1 "$parent_tip" false example repo

  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/1 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "squash merge with single and multi-commit children failed: $(cat "$case_dir/stderr")"

  # Custody refs hold pre-squash parent and all pre-restack children in project_repo.
  [ -n "$(git -C "$proj" for-each-ref --contains "$parent_tip" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for pre-squash parent $parent_tip"
  [ -n "$(git -C "$proj" for-each-ref --contains "$child_single_old" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for single child $child_single_old"
  [ -n "$(git -C "$proj" for-each-ref --contains "$child_multi_old" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for multi-commit child $child_multi_old"
  [ -n "$(git -C "$proj" for-each-ref --contains "$child_conflict_old" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for conflicted child $child_conflict_old"

  # Single-commit child retargeted and replayed with --merge-base=<c^1>.
  assert_grep 'pr edit 2 --repo example/repo --base main' "$case_dir/gh.log" "PR #2 must retarget to main"
  new_single=$(git -C "$origin" rev-parse refs/heads/fm/child-single)
  [ "$new_single" != "$child_single_old" ] || fail "fm/child-single was not restacked"
  git -C "$origin" merge-base --is-ancestor main "$new_single" || fail "fm/child-single does not descend from main"
  assert_equals "line1-from-child-single" "$(git -C "$origin" show fm/child-single:shared.txt | head -n 1)" \
    "single-commit child must keep its edit over squashed parent"
  assert_equals "$new_single" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-2.meta" | tail -n 1)" \
    "task-2.meta pr_head= must converge"

  # Multi-commit child keeps both commits replayed onto squashed main.
  assert_grep 'pr edit 3 --repo example/repo --base main' "$case_dir/gh.log" "PR #3 must retarget to main"
  new_multi=$(git -C "$origin" rev-parse refs/heads/fm/child-multi)
  git -C "$origin" merge-base --is-ancestor main "$new_multi" || fail "fm/child-multi does not descend from main"
  c_count=$(git -C "$origin" rev-list --count "main..$new_multi")
  assert_equals "2" "$c_count" "multi-commit child must replay both commits cleanly"
  git -C "$origin" cat-file -e fm/child-multi:multi1.txt 2>/dev/null || fail "multi1.txt missing"
  git -C "$origin" cat-file -e fm/child-multi:multi2.txt 2>/dev/null || fail "multi2.txt missing"
  assert_equals "$new_multi" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-3.meta" | tail -n 1)" \
    "task-3.meta pr_head= must converge"

  # Conflicted child untouched + actionable notice naming parent SHA.
  new_conflict=$(git -C "$origin" rev-parse refs/heads/fm/child-conflict)
  assert_equals "$child_conflict_old" "$new_conflict" "conflicted child must remain untouched"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" \
    "conflicted child must emit actionable notice"
  assert_grep "$parent_tip" "$case_dir/stderr" \
    "conflicted child actionable notice must name pre-squash parent SHA"
  pass "squash merge restacks single and multi-commit children with --merge-base=<c^1> and holds custody"
}

test_stacked_rebase_and_off_queue_auto_restack() {
  local case_dir origin seed proj wt p1 c1 p2 c2 main_sha rc
  case_dir=$(make_case stack-rebase-auto)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  # Parent 1 + child 1 for --rebase; Parent 2 + child 2 for immediate off-queue --auto --squash.
  git -C "$seed" checkout -q -b fm/p-rebase main
  printf 'prb\n' > "$seed/prb.txt"; git -C "$seed" add prb.txt; git -C "$seed" commit -qm "p-rebase"
  git -C "$seed" push -q -u origin fm/p-rebase
  p1=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-rebase fm/p-rebase
  printf 'crb\n' > "$seed/crb.txt"; git -C "$seed" add crb.txt; git -C "$seed" commit -qm "c-rebase"
  git -C "$seed" push -q -u origin fm/c-rebase
  c1=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/p-auto main
  printf 'pau\n' > "$seed/pau.txt"; git -C "$seed" add pau.txt; git -C "$seed" commit -qm "p-auto"
  git -C "$seed" push -q -u origin fm/p-auto
  p2=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-auto fm/p-auto
  printf 'cau\n' > "$seed/cau.txt"; git -C "$seed" add cau.txt; git -C "$seed" commit -qm "c-auto"
  git -C "$seed" push -q -u origin fm/c-auto
  c2=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-rebase "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-rebase" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p1" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 10 https://github.com/example/repo/pull/10 OPEN fm/p-rebase "$p1" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 11 https://github.com/example/repo/pull/11 OPEN fm/c-rebase "$c1" fm/p-rebase "$p1" false example repo

  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/10 --rebase \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "--rebase stacked merge failed: $(cat "$case_dir/stderr")"
  assert_grep 'pr edit 11 --repo example/repo --base main' "$case_dir/gh.log" "PR #11 must retarget on --rebase"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/c-rebase || fail "fm/c-rebase must descend from main"
  [ -n "$(git -C "$proj" for-each-ref --contains "$c1" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for --rebase child $c1"

  # Off-queue --auto --squash: CLEAN mergeStateStatus, no merge queue rule.
  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p2" > "$case_dir/github-head"
  : > "$case_dir/github-rules"
  fm_write_meta "$case_dir/state/task-x2.meta" \
    "window=fm-task-x2" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-auto" "mode=direct-PR"
  stack_write_pr_json "$case_dir" 20 https://github.com/example/repo/pull/20 OPEN fm/p-auto "$p2" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 21 https://github.com/example/repo/pull/21 OPEN fm/c-auto "$c2" fm/p-auto "$p2" false example repo

  # Unset local committer config and enable global useConfigOnly=true to prove commit-tree committer resilience.
  git -C "$proj" config --local --unset-all user.name 2>/dev/null || true
  git -C "$proj" config --local --unset-all user.email 2>/dev/null || true
  mkdir -p "$case_dir/uco-home"
  printf '[user]\n\tuseConfigOnly = true\n' > "$case_dir/uco-home/.gitconfig"
  rc=0
  (
    unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
    export GIT_CONFIG_GLOBAL="$case_dir/uco-home/.gitconfig"
    stack_run_pty_merge "$case_dir" task-x2 https://github.com/example/repo/pull/20 --attended-override -- --auto --squash \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
  ) || rc=$?
  expect_code 0 "$rc" "off-queue --auto --squash under user.useConfigOnly=true failed: $(cat "$case_dir/stderr")"
  assert_grep 'pr edit 21 --repo example/repo --base main' "$case_dir/gh.log" "PR #21 must retarget on off-queue --auto"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/c-auto || fail "fm/c-auto must descend from main"
  [ -n "$(git -C "$proj" for-each-ref --contains "$c2" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "missing custody ref for off-queue --auto child $c2"
  pass "stacked restack and custody hold operate across --rebase and immediate off-queue --auto"
}

test_stacked_graphql_pagination_105_children_and_page1_close() {
  local case_dir origin seed proj wt p_tip c101_tip c105_tip fork_tip main_sha rc i
  case_dir=$(make_case stack-gql-105)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p105 main
  printf 'p105\n' > "$seed/p105.txt"; git -C "$seed" add p105.txt; git -C "$seed" commit -qm "parent 105"
  git -C "$seed" push -q -u origin fm/p105
  p_tip=$(git -C "$seed" rev-parse HEAD)

  # Fork tip for fillers 1..100 + 102..104.
  git -C "$seed" checkout -q -b fm/fork-fill fm/p105
  printf 'fill\n' > "$seed/fill.txt"; git -C "$seed" add fill.txt; git -C "$seed" commit -qm "fill"
  fork_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" push -q origin HEAD:refs/pull/9001/head

  git -C "$seed" checkout -q -b fm/child-101 fm/p105
  printf 'c101\n' > "$seed/c101.txt"; git -C "$seed" add c101.txt; git -C "$seed" commit -qm "child 101"
  git -C "$seed" push -q -u origin fm/child-101
  c101_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/child-105 fm/p105
  printf 'c105\n' > "$seed/c105.txt"; git -C "$seed" add c105.txt; git -C "$seed" commit -qm "child 105"
  git -C "$seed" push -q -u origin fm/child-105
  c105_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p105 "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p105" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 60 https://github.com/example/repo/pull/60 OPEN fm/p105 "$p_tip" main "$main_sha" false example repo example/repo 1

  # Register 105 children: seq 1..100 on page 1 (forked so they only need refs/pull/<n>/head) and 101..105 on page 2.
  for i in $(seq 1 100); do
    num=$((1000 + i))
    git -C "$origin" update-ref "refs/pull/$num/head" "$fork_tip"
    stack_write_pr_json "$case_dir" "$num" "https://github.com/example/repo/pull/$num" OPEN fork-branch "$fork_tip" fm/p105 "$p_tip" true "forker$i" repo example/repo "$i"
  done
  stack_write_pr_json "$case_dir" 101 "https://github.com/example/repo/pull/101" OPEN fm/child-101 "$c101_tip" fm/p105 "$p_tip" false example repo example/repo 101
  for i in 102 103 104; do
    num=$((1000 + i))
    git -C "$origin" update-ref "refs/pull/$num/head" "$fork_tip"
    stack_write_pr_json "$case_dir" "$num" "https://github.com/example/repo/pull/$num" OPEN fork-branch "$fork_tip" fm/p105 "$p_tip" true "forker$i" repo example/repo "$i"
  done
  stack_write_pr_json "$case_dir" 105 "https://github.com/example/repo/pull/105" OPEN fm/child-105 "$c105_tip" fm/p105 "$p_tip" false example repo example/repo 105

  # Close page-1 child #1001 between pass_1 and pass_2 (stabilizing pass_2 == pass_3 at 104 children):
  # keyset CREATED_AT ASC pagination MUST NOT omit #101 or #105!
  cat > "$case_dir/close-p1-hook.sh" <<SH
#!/usr/bin/env bash
c=\$(( \$(cat "$case_dir/gql-calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$c" > "$case_dir/gql-calls"
if [ "\$c" -eq 2 ] && [ -f "$case_dir/prs/1001.json" ]; then
  "$JQ_BIN" -c '.state = "CLOSED"' "$case_dir/prs/1001.json" > "$case_dir/prs/1001.json.tmp"
  mv "$case_dir/prs/1001.json.tmp" "$case_dir/prs/1001.json"
fi
exit 0
SH
  chmod +x "$case_dir/close-p1-hook.sh"

  rc=0
  FM_TEST_STACK_GQL_HOOK="$case_dir/close-p1-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/60 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "105-child GraphQL keyset pagination with page-1 close failed: $(cat "$case_dir/stderr")"

  assert_grep 'pr edit 101 --repo example/repo --base main' "$case_dir/gh.log" "child #101 must NOT be omitted when page-1 child closes"
  assert_grep 'pr edit 105 --repo example/repo --base main' "$case_dir/gh.log" "page-2 child #105 must be restacked"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/child-101 || fail "fm/child-101 must descend from main"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/child-105 || fail "fm/child-105 must descend from main"
  pass "GraphQL CREATED_AT ASC keyset pagination covers 105 children and preserves #101 across page-1 close"
}

test_stacked_graphql_pagination_errors_and_quiescence_churn_refuse() {
  local case_dir origin seed proj wt p_tip c_tip fork_tip main_sha rc i
  case_dir=$(make_case stack-gql-errors)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p-err main
  printf 'p\n' > "$seed/p.txt"; git -C "$seed" add p.txt; git -C "$seed" commit -qm "p-err"
  git -C "$seed" push -q -u origin fm/p-err
  p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-late fm/p-err
  printf 'clate\n' > "$seed/clate.txt"; git -C "$seed" add clate.txt; git -C "$seed" commit -qm "c-late"
  git -C "$seed" push -q -u origin fm/c-late
  c_tip=$(git -C "$seed" rev-parse HEAD)
  fork_tip=$c_tip

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-err "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-err" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 70 https://github.com/example/repo/pull/70 OPEN fm/p-err "$p_tip" main "$main_sha" false example repo example/repo 1

  # 1. Unconditional two-pass quiescence on 0-child path:
  #    pass_1 returns 0 children, child #71 opens before pass_2 -> pass_3 matches pass_2 -> continuous churn refuses;
  #    first test continuous churn (pass_1 != pass_2 != pass_3) refuses exit 1 before gh pr merge!
  cat > "$case_dir/churn-hook.sh" <<SH
#!/usr/bin/env bash
c=\$(( \$(cat "$case_dir/churn-calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$c" > "$case_dir/churn-calls"
if [ "\$c" -eq 2 ]; then
  printf '{"id":"PR_71","number":71,"url":"https://github.com/example/repo/pull/71","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"fm/c-late","headRefOid":"%s","baseRefName":"fm/p-err","baseRefOid":"%s","isCrossRepository":false,"headRepositoryOwner":{"login":"example"},"headRepository":{"name":"repo"},"baseRepository":"example/repo","createdSeq":2,"mergedAt":null,"mergeCommit":null,"isInMergeQueue":false,"body":"","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}\n' "$c_tip" "$p_tip" > "$case_dir/prs/71.json"
elif [ "\$c" -eq 3 ]; then
  printf '{"id":"PR_72","number":72,"url":"https://github.com/example/repo/pull/72","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"fm/c-late","headRefOid":"%s","baseRefName":"fm/p-err","baseRefOid":"%s","isCrossRepository":false,"headRepositoryOwner":{"login":"example"},"headRepository":{"name":"repo"},"baseRepository":"example/repo","createdSeq":3,"mergedAt":null,"mergeCommit":null,"isInMergeQueue":false,"body":"","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}\n' "$c_tip" "$p_tip" > "$case_dir/prs/72.json"
fi
exit 0
SH
  chmod +x "$case_dir/churn-hook.sh"
  rc=0
  FM_TEST_STACK_GQL_HOOK="$case_dir/churn-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "continuous child churn between pass_1..pass_3 must fail closed (exit 1) before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "continuous churn must not invoke gh pr merge"

  # 2. Mid-pagination totalCount shift & page-2 error both refuse exit 1 before gh pr merge.
  rm -f "$case_dir/prs/71.json" "$case_dir/prs/72.json" "$case_dir/churn-calls"
  for i in $(seq 1 105); do
    num=$((2000 + i))
    git -C "$origin" update-ref "refs/pull/$num/head" "$fork_tip"
    stack_write_pr_json "$case_dir" "$num" "https://github.com/example/repo/pull/$num" OPEN fork-branch "$fork_tip" fm/p-err "$p_tip" true "f$i" repo example/repo "$i"
  done
  : > "$case_dir/shift-flag"
  rc=0
  FM_TEST_STACK_GQL_TOTAL_SHIFT="$case_dir/shift-flag" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "mid-pagination totalCount shift must refuse (exit 1) before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "totalCount shift must not invoke gh pr merge"
  rm -f "$case_dir/shift-flag"

  : > "$case_dir/p2-err-flag"
  rc=0
  FM_TEST_STACK_GQL_PAGE2_ERROR="$case_dir/p2-err-flag" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "GraphQL page-2 error must refuse (exit 1) before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "page-2 error must not invoke gh pr merge"
  rm -f "$case_dir/p2-err-flag"

  # 3. Child appearing between pass_1 (0 children) and pass_2 (1 child, confirmed on pass_3) is caught & restacked!
  rm -f "$case_dir"/prs/2*.json
  git -C "$origin" update-ref "refs/pull/71/head" "$c_tip"
  cat > "$case_dir/appear-pass2-hook.sh" <<SH
#!/usr/bin/env bash
c=\$(( \$(cat "$case_dir/appear-calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$c" > "$case_dir/appear-calls"
if [ "\$c" -eq 2 ]; then
  printf '{"id":"PR_71","number":71,"url":"https://github.com/example/repo/pull/71","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefName":"fm/c-late","headRefOid":"%s","baseRefName":"fm/p-err","baseRefOid":"%s","isCrossRepository":false,"headRepositoryOwner":{"login":"example"},"headRepository":{"name":"repo"},"baseRepository":"example/repo","createdSeq":2,"mergedAt":null,"mergeCommit":null,"isInMergeQueue":false,"body":"","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}\n' "$c_tip" "$p_tip" > "$case_dir/prs/71.json"
fi
exit 0
SH
  chmod +x "$case_dir/appear-pass2-hook.sh"
  rc=0
  FM_TEST_STACK_GQL_HOOK="$case_dir/appear-pass2-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "child appearing between pass_1 (0) and pass_2 (1) must stabilize on pass_3 and restack: $(cat "$case_dir/stderr")"
  assert_grep 'pr edit 71 --repo example/repo --base main' "$case_dir/gh.log" "late-appearing child #71 must be caught and retargeted"
  git -C "$origin" merge-base --is-ancestor main refs/heads/fm/c-late || fail "late-appearing child #71 must be restacked"
  pass "GraphQL pagination errors, totalCount shift, and two-pass quiescence churn behave safely"
}

test_stacked_fork_parent_isolation_and_fork_child_protection() {
  local case_dir origin seed proj wt fp_tip fc_tip unrel_tip same_p_tip fork_child_tip main_sha rc
  case_dir=$(make_case stack-fork-isolation)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/fork-parent main
  printf 'fp\n' > "$seed/fp.txt"; git -C "$seed" add fp.txt; git -C "$seed" commit -qm "fork parent"
  git -C "$seed" push -q -u origin fm/fork-parent
  fp_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/fork-child fm/fork-parent
  printf 'fc\n' > "$seed/fc.txt"; git -C "$seed" add fc.txt; git -C "$seed" commit -qm "fork child"
  fc_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/unrelated-base fm/fork-parent
  printf 'ub\n' > "$seed/ub.txt"; git -C "$seed" add ub.txt; git -C "$seed" commit -qm "unrelated base PR"
  git -C "$seed" push -q -u origin fm/unrelated-base
  unrel_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/fork-parent "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/fork-parent" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$fp_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"

  # 1. Fork parent (forker/firstmate) with >0 open fork child (#81) refuses exit 1 before gh pr merge.
  stack_write_pr_json "$case_dir" 80 https://github.com/example/repo/pull/80 OPEN fm/fork-parent "$fp_tip" main "$main_sha" true forker firstmate example/repo
  stack_write_pr_json "$case_dir" 81 https://github.com/forker/firstmate/pull/81 OPEN fm/fork-child "$fc_tip" fm/fork-parent "$fp_tip" false forker firstmate forker/firstmate
  stack_write_pr_json "$case_dir" 82 https://github.com/example/repo/pull/82 OPEN fm/unrelated-base "$unrel_tip" fm/fork-parent "$fp_tip" false example repo example/repo

  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/80 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "fork-parent PR with >0 open fork children must refuse exit 1"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "fork-parent with open fork child must not call gh pr merge"

  # 2a. Fork parent where open fork child #81 churns across all 3 reads (1 -> 0 -> 1) refuses before gh pr merge.
  cat > "$case_dir/fork-churn-hook.sh" <<SH
#!/usr/bin/env bash
c=\$(( \$(cat "$case_dir/fork-churn-calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$c" > "$case_dir/fork-churn-calls"
if [ "\$c" -eq 2 ]; then
  rm -f "$case_dir/prs/81.json"
elif [ "\$c" -eq 3 ]; then
  cp "$case_dir/prs-81-backup.json" "$case_dir/prs/81.json"
fi
exit 0
SH
  chmod +x "$case_dir/fork-churn-hook.sh"
  cp "$case_dir/prs/81.json" "$case_dir/prs-81-backup.json"
  rc=0
  FM_TEST_STACK_GQL_HOOK="$case_dir/fork-churn-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/80 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "fork-parent continuous churn across 3 reads must refuse exit 1"
  assert_grep 'did not stabilize across quiescence reads' "$case_dir/stderr" "fork-parent churn must report quiescence refusal"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "fork-parent continuous churn must not call gh pr merge"

  # 2b. Fork parent where fork child #81 closes between pass 1 (1 child) and pass 2 (0 children) stabilizes on pass 3 (0 children) and merges cleanly without touching unrelated base-repo PR #82.
  cp "$case_dir/prs-81-backup.json" "$case_dir/prs/81.json"
  cat > "$case_dir/fork-settle-hook.sh" <<SH
#!/usr/bin/env bash
c=\$(( \$(cat "$case_dir/fork-settle-calls" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$c" > "$case_dir/fork-settle-calls"
if [ "\$c" -ge 2 ]; then
  rm -f "$case_dir/prs/81.json"
fi
exit 0
SH
  chmod +x "$case_dir/fork-settle-hook.sh"
  rc=0
  FM_TEST_STACK_GQL_HOOK="$case_dir/fork-settle-hook.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/80 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "fork-parent stabilizing to 0 fork children on pass 3 failed: $(cat "$case_dir/stderr")"
  assert_equals "3" "$(cat "$case_dir/fork-settle-calls")" "fork-parent stabilizing churn must run confirmation pass 3"
  assert_no_grep 'pr edit 82 ' "$case_dir/gh.log" "unrelated base-repo PR #82 must NOT be retargeted"
  assert_equals "$unrel_tip" "$(git -C "$origin" rev-parse refs/heads/fm/unrelated-base)" \
    "unrelated base-repo PR #82 branch must NOT be pushed"

  # 3. Same-repo parent with a cross-repo fork child PR sharing same branch name & SHA as a base-repo branch:
  #    must hold fork child via refs/pull/<n>/head, retarget #91, mark manual, and NEVER push to base-repo branch!
  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git -C "$seed" checkout -q -b fm/same-p main
  printf 'sp\n' > "$seed/sp.txt"; git -C "$seed" add sp.txt; git -C "$seed" commit -qm "same-p"
  git -C "$seed" push -q -u origin fm/same-p
  same_p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b shared-fork-name fm/same-p
  printf 'fc91\n' > "$seed/fc91.txt"; git -C "$seed" add fc91.txt; git -C "$seed" commit -qm "fork child 91"
  fork_child_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" push -q -u origin shared-fork-name
  git -C "$origin" update-ref refs/pull/91/head "$fork_child_tip"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$same_p_tip" > "$case_dir/github-head"
  fm_write_meta "$case_dir/state/task-x2.meta" \
    "window=fm-task-x2" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/same-p" "mode=direct-PR"
  stack_write_pr_json "$case_dir" 90 https://github.com/example/repo/pull/90 OPEN fm/same-p "$same_p_tip" main "$main_sha" false example repo example/repo
  stack_write_pr_json "$case_dir" 91 https://github.com/example/repo/pull/91 OPEN shared-fork-name "$fork_child_tip" fm/same-p "$same_p_tip" true forker repo example/repo

  # 3a. Transient gh pr edit failure on cross-repo fork child #91 preserves journal and pending status; retry completes base retarget!
  : > "$case_dir/fail-fork-edit-once"
  cat > "$case_dir/fork-edit-fail-hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "91" ] && [ -f "$case_dir/fail-fork-edit-once" ]; then
  rm -f "$case_dir/fail-fork-edit-once"
  echo "transient fork child retarget RPC error" >&2
  exit 1
fi
exit 0
SH
  chmod +x "$case_dir/fork-edit-fail-hook.sh"

  rc=0
  FM_TEST_STACK_EDIT_HOOK="$case_dir/fork-edit-fail-hook.sh" \
    stack_run_merge "$case_dir" task-x2 https://github.com/example/repo/pull/90 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "transient gh pr edit failure on cross-repo fork child must exit 1 for retry"
  assert_present "$case_dir/state/.stacked-restack-example-repo-90.json" \
    "failed fork-child retarget must retain restack journal for retry"
  assert_no_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" \
    "transient fork-child retarget failure must not settle child manual prematurely"
  assert_equals "fm/same-p" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/91.json")" \
    "fork child #91 base is still fm/same-p before retry"

  rc=0
  stack_run_merge "$case_dir" task-x2 https://github.com/example/repo/pull/90 --squash \
    > "$case_dir/stdout2" 2> "$case_dir/stderr2" || rc=$?
  expect_code 0 "$rc" "retry after transient fork-child retarget failure failed: $(cat "$case_dir/stderr2")"
  assert_equals "$fork_child_tip" "$(git -C "$origin" rev-parse refs/heads/shared-fork-name)" \
    "cross-repo fork child must NEVER overwrite same-named base-repo branch"
  assert_equals "main" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/91.json")" \
    "retry must retarget cross-repo fork child #91 to main"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr2" \
    "cross-repo fork child must be marked manual with actionable notice after retarget"
  assert_absent "$case_dir/state/.stacked-restack-example-repo-90.json" \
    "completed fork-child retarget retry must unlink restack journal"
  [ -n "$(git -C "$proj" for-each-ref --contains "$fork_child_tip" --format='%(refname)' refs/fm/custody/)" ] \
    || fail "cross-repo fork child tip must be held in custody"

  # 3b. Cross-repo fork child #96 whose baseRefName concurrently changed to 'unrelated-branch' settles manual without pr edit.
  git -C "$seed" checkout -q -b fm/same-p2 main; printf 'sp2\n' > "$seed/sp2.txt"; git -C "$seed" add sp2.txt; git -C "$seed" commit -qm "sp2"; git -C "$seed" push -q -u origin fm/same-p2; local sp2_tip; sp2_tip=$(git -C "$seed" rev-parse HEAD)
  printf '%s\n' "$(git -C "$origin" rev-parse refs/heads/main)" > "$case_dir/github-base"; printf '%s\n' "$sp2_tip" > "$case_dir/github-head"
  fm_write_meta "$case_dir/state/task-x2b.meta" "window=fm-x2b" "worktree=$wt" "project=$proj" "kind=ship" "model=gpt-5.1-codex" "branch=fm/same-p2" "mode=direct-PR"
  stack_write_pr_json "$case_dir" 95 https://github.com/example/repo/pull/95 OPEN fm/same-p2 "$sp2_tip" main "$(cat "$case_dir/github-base")" false example repo example/repo
  stack_write_pr_json "$case_dir" 96 https://github.com/example/repo/pull/96 OPEN shared-fork-name "$fork_child_tip" fm/same-p2 "$sp2_tip" true forker repo example/repo
  cat > "$case_dir/fork-retarget-merge-hook.sh" <<SH
#!/usr/bin/env bash
"$JQ_BIN" '.baseRefName = "unrelated-branch"' "$case_dir/prs/96.json" > "$case_dir/prs/96.json.tmp" && mv "$case_dir/prs/96.json.tmp" "$case_dir/prs/96.json"
exit 0
SH
  chmod +x "$case_dir/fork-retarget-merge-hook.sh"
  rc=0; FM_TEST_STACK_MERGE_HOOK="$case_dir/fork-retarget-merge-hook.sh" stack_run_merge "$case_dir" task-x2b https://github.com/example/repo/pull/95 --squash > "$case_dir/out95" 2> "$case_dir/err95" || rc=$?
  expect_code 0 "$rc" "fork child with concurrently changed base must settle manual cleanly: $(cat "$case_dir/err95")"
  assert_equals "unrelated-branch" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/96.json")" "concurrently retargeted fork child base must stay untouched"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/err95" "concurrently retargeted fork child must report manual notice"
  assert_absent "$case_dir/state/.stacked-restack-example-repo-95.json" "settled manual fork child must unlink journal"

  # 4. Transient post-merge child gh pr view AND git ls-remote failures preserve journal; retry restacks both children and converges .meta!
  local p92_tip c93_tip c94_tip real_git c93_new c94_new
  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git -C "$seed" checkout -q -b fm/tr-p main
  printf 'p92\n' > "$seed/p92.txt"; git -C "$seed" add p92.txt; git -C "$seed" commit -qm "p92"
  git -C "$seed" push -q -u origin fm/tr-p; p92_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" checkout -q -b fm/tr-c1 fm/tr-p
  printf 'c93\n' > "$seed/c93.txt"; git -C "$seed" add c93.txt; git -C "$seed" commit -qm "c93"
  git -C "$seed" push -q -u origin fm/tr-c1; c93_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" checkout -q -b fm/tr-c2 fm/tr-p
  printf 'c94\n' > "$seed/c94.txt"; git -C "$seed" add c94.txt; git -C "$seed" commit -qm "c94"
  git -C "$seed" push -q -u origin fm/tr-c2; c94_tip=$(git -C "$seed" rev-parse HEAD)

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p92_tip" > "$case_dir/github-head"
  fm_write_meta "$case_dir/state/task-p92.meta" "window=fm-p92" "worktree=$wt" "project=$proj" "kind=ship" "model=gpt-5.1-codex" "branch=fm/tr-p" "mode=direct-PR"
  fm_write_meta "$case_dir/state/task-c93.meta" "window=fm-c93" "worktree=$wt" "project=$proj" "kind=ship" "model=gpt-5.1-codex" "branch=fm/tr-c1" "mode=direct-PR" "pr=https://github.com/example/repo/pull/93" "pr_head=$c93_tip"
  fm_write_meta "$case_dir/state/task-c94.meta" "window=fm-c94" "worktree=$wt" "project=$proj" "kind=ship" "model=gpt-5.1-codex" "branch=fm/tr-c2" "mode=direct-PR" "pr=https://github.com/example/repo/pull/94" "pr_head=$c94_tip"
  stack_write_pr_json "$case_dir" 92 https://github.com/example/repo/pull/92 OPEN fm/tr-p "$p92_tip" main "$main_sha" false example repo example/repo
  stack_write_pr_json "$case_dir" 93 https://github.com/example/repo/pull/93 OPEN fm/tr-c1 "$c93_tip" fm/tr-p "$p92_tip" false example repo example/repo
  stack_write_pr_json "$case_dir" 94 https://github.com/example/repo/pull/94 OPEN fm/tr-c2 "$c94_tip" fm/tr-p "$p92_tip" false example repo example/repo

  : > "$case_dir/fail-c93-view-once"
  : > "$case_dir/fail-c94-lsremote-once"
  cat > "$case_dir/tr-view-hook.sh" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  */pull/93|93)
    if [ -f "$case_dir/fail-c93-view-once" ] && [ "\$("$JQ_BIN" -r '.state' "$case_dir/prs/92.json")" = "MERGED" ]; then
      rm -f "$case_dir/fail-c93-view-once"
      echo "transient child pr view timeout" >&2
      exit 1
    fi ;;
esac
exit 0
SH
  chmod +x "$case_dir/tr-view-hook.sh"
  real_git=$(command -v git)
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
if [ -f "$case_dir/fail-c94-lsremote-once" ] && [[ " \$* " == *" ls-remote "* ]] && [[ " \$* " == *" refs/heads/fm/tr-c2"* ]]; then
  rm -f "$case_dir/fail-c94-lsremote-once"
  echo "transient ls-remote error" >&2
  exit 128
fi
exec "$real_git" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"

  rc=0
  FM_TEST_STACK_VIEW_HOOK="$case_dir/tr-view-hook.sh" \
    stack_run_merge "$case_dir" task-p92 https://github.com/example/repo/pull/92 --squash \
    > "$case_dir/tr-out1" 2> "$case_dir/tr-err1" || rc=$?
  expect_code 1 "$rc" "transient child pr view / ls-remote failure after parent squash must exit 1"
  assert_present "$case_dir/state/.stacked-restack-example-repo-92.json" \
    "transient child lookup failure must retain restack journal"
  assert_no_grep 'actionable: stacked-child-restack:' "$case_dir/tr-err1" \
    "transient child lookup failure must never mark children manual"

  rm -f "$case_dir/fakebin/git"
  rc=0
  stack_run_merge "$case_dir" task-p92 https://github.com/example/repo/pull/92 --squash \
    > "$case_dir/tr-out2" 2> "$case_dir/tr-err2" || rc=$?
  expect_code 0 "$rc" "retry after transient child view/ls-remote failures failed: $(cat "$case_dir/tr-err2")"
  c93_new=$(git -C "$origin" rev-parse refs/heads/fm/tr-c1)
  c94_new=$(git -C "$origin" rev-parse refs/heads/fm/tr-c2)
  [ "$c93_new" != "$c93_tip" ] && [ "$c94_new" != "$c94_tip" ] || fail "retry must restack both children"
  assert_equals "$c93_new" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-c93.meta" | tail -n 1)" "retry must converge task-c93.meta"
  assert_equals "$c94_new" "$(sed -n 's/^pr_head=//p' "$case_dir/state/task-c94.meta" | tail -n 1)" "retry must converge task-c94.meta"
  assert_absent "$case_dir/state/.stacked-restack-example-repo-92.json" "retry must unlink journal after converging both children"
  pass "fork-parent isolation, fork-child retarget retry, and transient child read/ls-remote recovery work cleanly"
}

test_stacked_pushurl_and_global_insteadof_rewrite_refused() {
  local case_dir origin second_origin seed proj wt p_tip c_tip main_sha rc second_before
  case_dir=$(make_case stack-pushurl-insteadof)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p-url main
  printf 'pu\n' > "$seed/pu.txt"; git -C "$seed" add pu.txt; git -C "$seed" commit -qm "p-url"
  git -C "$seed" push -q -u origin fm/p-url
  p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-url fm/p-url
  printf 'cu\n' > "$seed/cu.txt"; git -C "$seed" add cu.txt; git -C "$seed" commit -qm "c-url"
  git -C "$seed" push -q -u origin fm/c-url
  c_tip=$(git -C "$seed" rev-parse HEAD)

  # Create a second bare repo holding the EXACT same branch name & SHA for chained insteadOf/pushInsteadOf proof (Note 4).
  second_origin="$case_dir/second-origin.git"
  git clone -q --bare "$origin" "$second_origin"
  second_before=$(git -C "$second_origin" rev-parse refs/heads/fm/c-url)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-url "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-url" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 95 https://github.com/example/repo/pull/95 OPEN fm/p-url "$p_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 96 https://github.com/example/repo/pull/96 OPEN fm/c-url "$c_tip" fm/p-url "$p_tip" false example repo

  # 1. Wrong remote.origin.pushurl -> refused exit 1 before gh pr merge.
  git -C "$proj" remote set-url --push origin https://github.com/wrong/push-target.git
  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "wrong pushurl must refuse exit 1 before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "wrong pushurl must not call gh pr merge"

  # 2. Multiple remote.origin.pushurl entries -> refused exit 1 before gh pr merge.
  git -C "$proj" remote set-url --add --push origin "$origin"
  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "multiple pushurls must refuse exit 1 before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "multiple pushurls must not call gh pr merge"
  git -C "$proj" config --local --unset-all remote.origin.pushurl

  # 3. Global-scope url.<second_origin>.pushInsteadOf rewriting $origin (with matching branch+SHA in second_origin) -> refused exit 1!
  mkdir -p "$case_dir/user-home"
  cat > "$case_dir/user-home/.gitconfig" <<CFG
[url "$second_origin"]
	pushInsteadOf = $origin
CFG
  rc=0
  HOME="$case_dir/user-home" GIT_CONFIG_GLOBAL="$case_dir/user-home/.gitconfig" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "global-scope pushInsteadOf rewrite must refuse exit 1 before gh pr merge (Note 4)"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "global-scope pushInsteadOf must not call gh pr merge"
  assert_equals "$second_before" "$(git -C "$second_origin" rev-parse refs/heads/fm/c-url)" \
    "second repo must remain untouched after pushInsteadOf refusal"

  # 4. Global-scope url.<second_origin>.insteadOf rewriting $origin -> refused exit 1 before gh pr merge!
  cat > "$case_dir/user-home/.gitconfig" <<CFG
[url "$second_origin"]
	insteadOf = $origin
CFG
  rc=0
  HOME="$case_dir/user-home" GIT_CONFIG_GLOBAL="$case_dir/user-home/.gitconfig" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "global-scope insteadOf rewrite must refuse exit 1 before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "global-scope insteadOf must not call gh pr merge"
  assert_equals "$second_before" "$(git -C "$second_origin" rev-parse refs/heads/fm/c-url)" \
    "second repo must remain untouched after insteadOf refusal"
  pass "wrong/multi pushurl and global-scope insteadOf/pushInsteadOf rewrites refuse before gh pr merge"
}

test_stacked_merge_queue_scope_and_missing_merge_tree_refused() {
  local case_dir origin seed proj wt p_tip c_tip main_sha real_git rc
  case_dir=$(make_case stack-mq-and-mergetree)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  git -C "$seed" checkout -q -b fm/p-mq main
  printf 'pmq\n' > "$seed/pmq.txt"; git -C "$seed" add pmq.txt; git -C "$seed" commit -qm "p-mq"
  git -C "$seed" push -q -u origin fm/p-mq
  p_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/c-mq fm/p-mq
  printf 'cmq\n' > "$seed/cmq.txt"; git -C "$seed" add cmq.txt; git -C "$seed" commit -qm "c-mq"
  git -C "$seed" push -q -u origin fm/c-mq
  c_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/p-mq "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/p-mq" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$p_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 110 https://github.com/example/repo/pull/110 OPEN fm/p-mq "$p_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 111 https://github.com/example/repo/pull/111 OPEN fm/c-mq "$c_tip" fm/p-mq "$p_tip" false example repo

  # 1. merge_enters_queue == true with >0 open children refuses before gh pr merge (both SQUASH and MERGE queues).
  printf 'merge_method=SQUASH\n' > "$case_dir/github-rules"
  rc=0
  stack_run_pty_merge "$case_dir" task-x1 https://github.com/example/repo/pull/110 --attended-override -- --auto --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "merge_enters_queue=true with >0 open children must refuse exit 1"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "queued merge with children must not call gh pr merge"

  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  rc=0
  stack_run_pty_merge "$case_dir" task-x1 https://github.com/example/repo/pull/110 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "merge_enters_queue=true (--auto --merge) with >0 open children must refuse exit 1"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "queued --auto --merge with children must not call gh pr merge"
  printf 'merge_method=SQUASH\n' > "$case_dir/github-rules"

  # 2. merge_enters_queue == true with 0 children BUT prior restack journal on disk refuses exit 1.
  rm -f "$case_dir/prs/111.json"
  printf '{"task_id":"task-x1","taskless":false,"pr_url":"https://github.com/example/repo/pull/110","attempts":{}}\n' \
    > "$case_dir/state/.stacked-restack-example-repo-110.json"
  rc=0
  stack_run_pty_merge "$case_dir" task-x1 https://github.com/example/repo/pull/110 --attended-override -- --auto --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "merge_enters_queue=true with prior journal must refuse exit 1"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "queued merge with prior journal must not call gh pr merge"
  rm -f "$case_dir/state/.stacked-restack-example-repo-110.json"

  # 3. merge_enters_queue == true with 0 children and NO prior journal is permitted (queued).
  rc=0
  stack_run_pty_merge "$case_dir" task-x1 https://github.com/example/repo/pull/110 --attended-override -- --auto --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "quiescent 0-child merge-queue enqueue must succeed: $(cat "$case_dir/stderr")"
  assert_contains "$(cat "$case_dir/stdout")" "is queued" "0-child enqueue must confirm queued"
  : > "$case_dir/github-rules"

  # Restore #110 OPEN and #111 child for merge-tree capability test.
  stack_write_pr_json "$case_dir" 110 https://github.com/example/repo/pull/110 OPEN fm/p-mq "$p_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 111 https://github.com/example/repo/pull/111 OPEN fm/c-mq "$c_tip" fm/p-mq "$p_tip" false example repo
  : > "$case_dir/gh.log"

  # 4. Pre-merge git merge-tree --write-tree --merge-base capability unavailable refuses exit 1 before gh pr merge.
  real_git=$(command -v git)
  cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" merge-tree "*--write-tree*--merge-base*|*" merge-tree "*--merge-base*--write-tree*)
    echo "fatal: unknown option \`merge-base'" >&2
    exit 129
    ;;
esac
exec "$real_git" "\$@"
SH
  chmod +x "$case_dir/fakebin/git"

  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/110 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "unavailable merge-tree --write-tree --merge-base must refuse exit 1 before gh pr merge"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" "missing merge-tree capability must not call gh pr merge"
  rm -f "$case_dir/fakebin/git"
  pass "merge_enters_queue scope and pre-merge git merge-tree capability probe fail closed safely"
}

test_stacked_delayed_merge_reversed_topology_and_cycle_manual() {
  local case_dir origin seed proj wt a_tip b1_tip c1_tip b2_tip c2_tip main_sha rc c_final b_final
  case_dir=$(make_case stack-reversed-topo)
  rm -f "$case_dir/fakebin/git"
  stack_init_repo "$case_dir"
  origin="$case_dir/origin.git"; seed="$case_dir/seed"; proj="$case_dir/project"; wt="$case_dir/wt"

  # Topology 1: A (#140) <- B (#141) <- C (#142)
  git -C "$seed" checkout -q -b fm/rev-a main
  printf 'ra\n' > "$seed/ra.txt"; git -C "$seed" add ra.txt; git -C "$seed" commit -qm "rev A"
  git -C "$seed" push -q -u origin fm/rev-a
  a_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/rev-b fm/rev-a
  printf 'rb1\n' > "$seed/rb.txt"; git -C "$seed" add rb.txt; git -C "$seed" commit -qm "rev B1"
  git -C "$seed" push -q -u origin fm/rev-b
  b1_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -b fm/rev-c fm/rev-b
  printf 'rc1\n' > "$seed/rc.txt"; git -C "$seed" add rc.txt; git -C "$seed" commit -qm "rev C1"
  git -C "$seed" push -q -u origin fm/rev-c
  c1_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  git clone -q -b fm/rev-a "$origin" "$wt"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/rev-a" "mode=direct-PR"

  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$a_tip" > "$case_dir/github-head"
  stack_install_gh_mock "$case_dir"
  stack_write_pr_json "$case_dir" 140 https://github.com/example/repo/pull/140 OPEN fm/rev-a "$a_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 141 https://github.com/example/repo/pull/141 OPEN fm/rev-b "$b1_tip" fm/rev-a "$a_tip" false example repo
  stack_write_pr_json "$case_dir" 142 https://github.com/example/repo/pull/142 OPEN fm/rev-c "$c1_tip" fm/rev-b "$b1_tip" false example repo

  # Attempt 1 fails gh pr merge transiently (journal records A <- B <- C).
  cat > "$case_dir/fail-merge-once.sh" <<SH
#!/usr/bin/env bash
if [ -f "$case_dir/fail-merge-flag" ]; then
  rm -f "$case_dir/fail-merge-flag"
  echo "timed out waiting for merge" >&2
  exit 1
fi
exit 0
SH
  chmod +x "$case_dir/fail-merge-once.sh"
  : > "$case_dir/fail-merge-flag"
  FM_TEST_STACK_MERGE_HOOK="$case_dir/fail-merge-once.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/140 --squash >/dev/null 2>&1 || true

  # Now reverse stack topology to A (#140) <- C (#142) <- B (#141) before retry 2!
  git -C "$seed" checkout -q -B fm/rev-c "$a_tip"
  printf 'rc2\n' > "$seed/rc2.txt"; git -C "$seed" add rc2.txt; git -C "$seed" commit -qm "rev C2 off A"
  git -C "$seed" push -q -f origin fm/rev-c
  c2_tip=$(git -C "$seed" rev-parse HEAD)

  git -C "$seed" checkout -q -B fm/rev-b "$c2_tip"
  printf 'rb2\n' > "$seed/rb2.txt"; git -C "$seed" add rb2.txt; git -C "$seed" commit -qm "rev B2 off C2"
  git -C "$seed" push -q -f origin fm/rev-b
  b2_tip=$(git -C "$seed" rev-parse HEAD)

  stack_write_pr_json "$case_dir" 142 https://github.com/example/repo/pull/142 OPEN fm/rev-c "$c2_tip" fm/rev-a "$a_tip" false example repo
  stack_write_pr_json "$case_dir" 141 https://github.com/example/repo/pull/141 OPEN fm/rev-b "$b2_tip" fm/rev-c "$c2_tip" false example repo

  # Mid-wave crash right after C (#142) is pushed, before B (#141) is restacked!
  : > "$case_dir/crash-c"
  cat > "$case_dir/crash-edit-c.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = 142 ] && [ -f "$case_dir/crash-c" ]; then
  rm -f "$case_dir/crash-c"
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
  chmod +x "$case_dir/crash-edit-c.sh"
  FM_TEST_STACK_EDIT_HOOK="$case_dir/crash-edit-c.sh" \
    stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/140 --squash >/dev/null 2>&1 || true

  # Replay recovery: Kahn's wave resolution finishes C -> main and then B -> C.new_sha!
  rc=0
  stack_run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/140 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "reversed-topology replay failed: $(cat "$case_dir/stderr")"

  c_final=$(git -C "$origin" rev-parse refs/heads/fm/rev-c)
  b_final=$(git -C "$origin" rev-parse refs/heads/fm/rev-b)
  git -C "$origin" merge-base --is-ancestor main "$c_final" || fail "reversed C must descend from main"
  git -C "$origin" merge-base --is-ancestor "$c_final" "$b_final" || fail "reversed B must descend from C.new_sha"
  assert_equals "main" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/142.json")" "reversed C must target main"
  assert_equals "fm/rev-c" "$("$JQ_BIN" -r '.baseRefName' "$case_dir/prs/141.json")" "reversed B must target fm/rev-c"

  # Cyclic / ambiguous snapshot combination across retries -> safely classified manual with zero infinite loops.
  git -C "$seed" checkout -q -b fm/cyc-a main
  printf 'ca\n' > "$seed/ca.txt"; git -C "$seed" add ca.txt; git -C "$seed" commit -qm "cyc A"
  git -C "$seed" push -q -u origin fm/cyc-a
  local ca_tip cb_tip cc_tip
  ca_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" checkout -q -b fm/cyc-b "$ca_tip"
  printf 'cb\n' > "$seed/cb.txt"; git -C "$seed" add cb.txt; git -C "$seed" commit -qm "cyc B"
  git -C "$seed" push -q -u origin fm/cyc-b
  cb_tip=$(git -C "$seed" rev-parse HEAD)
  git -C "$seed" checkout -q -b fm/cyc-c "$ca_tip"
  printf 'cc\n' > "$seed/cc.txt"; git -C "$seed" add cc.txt; git -C "$seed" commit -qm "cyc C"
  git -C "$seed" push -q -u origin fm/cyc-c
  cc_tip=$(git -C "$seed" rev-parse HEAD)

  main_sha=$(git -C "$origin" rev-parse refs/heads/main)
  printf '%s\n' "$main_sha" > "$case_dir/github-base"
  printf '%s\n' "$ca_tip" > "$case_dir/github-head"
  fm_write_meta "$case_dir/state/task-cyc.meta" \
    "window=fm-task-cyc" "worktree=$wt" "project=$proj" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/cyc-a" "mode=direct-PR"
  stack_write_pr_json "$case_dir" 145 https://github.com/example/repo/pull/145 MERGED fm/cyc-a "$ca_tip" main "$main_sha" false example repo
  stack_write_pr_json "$case_dir" 146 https://github.com/example/repo/pull/146 OPEN fm/cyc-b "$cb_tip" fm/cyc-c "$cc_tip" false example repo
  stack_write_pr_json "$case_dir" 147 https://github.com/example/repo/pull/147 OPEN fm/cyc-c "$cc_tip" fm/cyc-b "$cb_tip" false example repo
  git -C "$proj" fetch -q origin refs/heads/fm/cyc-a refs/heads/fm/cyc-b refs/heads/fm/cyc-c
  git -C "$proj" update-ref refs/fm/custody/task-cyc/1 "$cb_tip"
  git -C "$proj" update-ref refs/fm/custody/task-cyc/2 "$cc_tip"
  # shellcheck disable=SC2016 # jq variables are intentional single-quoted syntax.
  "$JQ_BIN" -n \
    --arg url "https://github.com/example/repo/pull/145" \
    --arg proj "$proj" \
    --arg orig "$origin" \
    --arg key "${ca_tip}:main" \
    --arg cb "$cb_tip" --arg cc "$cc_tip" \
    '{
      task_id: "task-cyc",
      taskless: false,
      pr_url: $url,
      merge_authority: "attended",
      project_repo: $proj,
      verified_remote: "origin",
      verified_push_url: $orig,
      attempts: {
        ($key): {
          parent_head: ($key | split(":")[0]),
          target_base: "main",
          descendants: {
            "146": {
              number: 146,
              url: "https://github.com/example/repo/pull/146",
              branch: "fm/cyc-b",
              status: "pending",
              known_snapshots: [
                {old_sha: $cb, parent_pr: 147, parent_old_sha: $cc, expected_old_base: "fm/cyc-c", intended_base: "fm/cyc-c", cross_repo: false}
              ]
            },
            "147": {
              number: 147,
              url: "https://github.com/example/repo/pull/147",
              branch: "fm/cyc-c",
              status: "pending",
              known_snapshots: [
                {old_sha: $cc, parent_pr: 146, parent_old_sha: $cb, expected_old_base: "fm/cyc-b", intended_base: "fm/cyc-b", cross_repo: false}
              ]
            }
          }
        }
      },
      post_merge: {outcome_reported: true, close_items_done: true, prune_armed: false}
    }' > "$case_dir/state/.stacked-restack-example-repo-145.json"

  rc=0
  stack_run_merge "$case_dir" task-cyc https://github.com/example/repo/pull/145 --squash \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "cyclic snapshot fallback must terminate cleanly: $(cat "$case_dir/stderr")"
  assert_equals "$cb_tip" "$(git -C "$origin" rev-parse refs/heads/fm/cyc-b)" "cyclic B must not be pushed"
  assert_equals "$cc_tip" "$(git -C "$origin" rev-parse refs/heads/fm/cyc-c)" "cyclic C must not be pushed"
  assert_grep 'actionable: stacked-child-restack:' "$case_dir/stderr" "cyclic snapshot must emit manual notice"
  pass "delayed merge reversed topology (A<-B<-C to A<-C<-B) and cyclic manual fallback work cleanly"
}

pr_merge_stacked_cases=(
test_stacked_squash_single_and_multi_commit_restack_and_custody
test_stacked_rebase_and_off_queue_auto_restack
test_stacked_graphql_pagination_105_children_and_page1_close
test_stacked_graphql_pagination_errors_and_quiescence_churn_refuse
test_stacked_fork_parent_isolation_and_fork_child_protection
test_stacked_pushurl_and_global_insteadof_rewrite_refused
test_stacked_merge_queue_scope_and_missing_merge_tree_refused
test_stacked_delayed_merge_reversed_topology_and_cycle_manual
)
fm_test_run_cases "${pr_merge_stacked_cases[@]}" -- "$@"
