#!/usr/bin/env bash
# Behavior tests for pre-merge stacked-child snapshotting and post-merge restack wakes
# in bin/fm-pr-merge.sh (bin/fm-pr-merge-stacked-lib.sh).
set -u

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

test_github_snapshots_stacked_children_before_merge_and_wakes_on_retarget() {
  local case_dir url c1 c2 head=7777777777777777777777777777777777777777 rc fault_kind skip_kind wake_arm t0 elapsed
  url=https://github.com/example/repo/pull/729
  c1=https://github.com/example/repo/pull/735
  c2=https://github.com/example/repo/pull/736

  # 1. Multi-child on non-default base (release/v2) with auto-retarget to [] on merge + strict argv checks.
  case_dir=$(make_home_case github-stacked-retarget)
  add_gh_mocks "$case_dir" "$head"
  jq -c '. + {headRefName:"fm/parent-729", baseRefName:"release/v2"}' "$case_dir/github-view.json" \
    > "$case_dir/github-view.json.tmp" && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
  sed 's/base=main/base=release\/v2/' "$case_dir/github-outcome" > "$case_dir/github-outcome.tmp" \
    && mv "$case_dir/github-outcome.tmp" "$case_dir/github-outcome"
  printf '[{"url":"%s","headRefName":"fm/c735"},{"url":"%s","headRefName":"fm/c736"}]\n' "$c1" "$c2" \
    > "$case_dir/stacked-list.json"

  FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-list.json" \
    run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-stacked-retarget: merge failed: $(cat "$case_dir/stderr")"

  assert_logged_gh_merge "$case_dir" 729 example/repo --squash
  grep -qxF "pr list --repo example/repo --state open --base fm/parent-729 --limit 100 --json url,headRefName" \
    "$case_dir/gh.log" || fail "github-stacked-retarget: wrong gh pr list query arguments"
  assert_equals "[]" "$(cat "$case_dir/stacked-list.json")" "github-stacked-retarget: mock did not retarget children on merge"
  assert_grep "actionable: stacked PR $c1 (head=fm/c735) was based on merged branch fm/parent-729 ($head); restack onto release/v2 with: git rebase --onto origin/release/v2 $head" \
    "$case_dir/stdout" "github-stacked-retarget: missing exact release/v2 rebase command for child 1"
  assert_grep "actionable: stacked PR $c2 (head=fm/c736) was based on merged branch fm/parent-729 ($head); restack onto release/v2 with: git rebase --onto origin/release/v2 $head" \
    "$case_dir/stdout" "github-stacked-retarget: missing exact release/v2 rebase command for child 2"
  assert_grep "stacked-pr-needs-restack $c1 parent=#729 parent_branch=fm/parent-729 parent_tip=$head base=release/v2" \
    "$case_dir/state/.wake-queue" "github-stacked-retarget: missing durable wake for child 1"
  assert_grep "stacked-pr-needs-restack $c2 parent=#729 parent_branch=fm/parent-729 parent_tip=$head base=release/v2" \
    "$case_dir/state/.wake-queue" "github-stacked-retarget: missing durable wake for child 2"

  # 2. GraphQL outcome failure falling back to gh-axi with headRefName=main onto baseRefName=release/v2 preserves release/v2.
  case_dir=$(make_home_case github-stacked-gh-axi-base)
  add_gh_mocks "$case_dir" "$head"
  jq -c '. + {headRefName:"main", baseRefName:"release/v2"}' "$case_dir/github-view.json" \
    > "$case_dir/github-view.json.tmp" && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
  printf '[{"url":"%s","headRefName":"fm/c735"}]\n' "$c1" > "$case_dir/stacked-list.json"
  : > "$case_dir/github-graphql-fail"
  FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-list.json" \
    run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-stacked-gh-axi-base: fallback merge failed: $(cat "$case_dir/stderr")"
  assert_grep "git rebase --onto origin/release/v2 $head" "$case_dir/stdout" \
    "github-stacked-gh-axi-base: gh-axi fallback lost verified base release/v2"
  assert_grep "stacked-pr-needs-restack $c1 parent=#729 parent_branch=main parent_tip=$head base=release/v2" \
    "$case_dir/state/.wake-queue" "github-stacked-gh-axi-base: gh-axi fallback wake lost release/v2"

  # 3. Nonzero-exit gh pr merge where readback confirms merged=true still notifies & wakes both children.
  case_dir=$(make_home_case github-stacked-nonzero-merged)
  add_gh_mocks "$case_dir" "$head"
  jq -c '. + {headRefName:"fm/parent-729", baseRefName:"release/v2"}' "$case_dir/github-view.json" \
    > "$case_dir/github-view.json.tmp" && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
  sed 's/base=main/base=release\/v2/' "$case_dir/github-outcome" > "$case_dir/github-outcome.tmp" \
    && mv "$case_dir/github-outcome.tmp" "$case_dir/github-outcome"
  printf '[{"url":"%s","headRefName":"fm/c735"},{"url":"%s","headRefName":"fm/c736"}]\n' "$c1" "$c2" \
    > "$case_dir/stacked-list.json"
  printf '1\n' > "$case_dir/github-merge-rc"
  rc=0
  FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-list.json" \
    run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -eq 1 ] || fail "github-stacked-nonzero-merged: expected nonzero merge exit 1, got $rc"
  assert_grep "git rebase --onto origin/release/v2 $head" "$case_dir/stdout" \
    "github-stacked-nonzero-merged: missing restack line on confirmed-merged fallback"
  assert_grep "stacked-pr-needs-restack $c1 parent=#729 parent_branch=fm/parent-729 parent_tip=$head base=release/v2" \
    "$case_dir/state/.wake-queue" "github-stacked-nonzero-merged: missing child 1 wake"
  assert_grep "stacked-pr-needs-restack $c2 parent=#729 parent_branch=fm/parent-729 parent_tip=$head base=release/v2" \
    "$case_dir/state/.wake-queue" "github-stacked-nonzero-merged: missing child 2 wake"

  # 4. All 3 post-commit wake failure arms (unwritable state, contended wake lock, append failure) on children and lookup-failed.
  for wake_arm in unwritable_state contended_lock append_fail lookup_append_fail; do
    case_dir=$(make_home_case "github-stacked-wake-$wake_arm")
    add_gh_mocks "$case_dir" "$head"
    jq -c '. + {headRefName:"fm/parent-729", baseRefName:"release/v2"}' "$case_dir/github-view.json" \
      > "$case_dir/github-view.json.tmp" && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
    sed 's/base=main/base=release\/v2/' "$case_dir/github-outcome" > "$case_dir/github-outcome.tmp" \
      && mv "$case_dir/github-outcome.tmp" "$case_dir/github-outcome"
    printf '[{"url":"%s","headRefName":"fm/c735"},{"url":"%s","headRefName":"fm/c736"}]\n' "$c1" "$c2" \
      > "$case_dir/stacked-list.json"
    cat > "$case_dir/outcome-hook.sh" <<HOOK
#!/usr/bin/env bash
case "$wake_arm" in
  unwritable_state)
    chmod 0500 "$case_dir/state"
    (
      while ! grep -q "could not append stacked-pr-needs-restack wake for $c2" "$case_dir/stderr" 2>/dev/null; do
        sleep 0.02
      done
      chmod 0700 "$case_dir/state"
    ) >/dev/null 2>&1 </dev/null &
    ;;
  contended_lock)
    (
      # shellcheck source=bin/fm-wake-lib.sh
      FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" . "$ROOT/bin/fm-wake-lib.sh"
      fm_lock_acquire_wait "\$FM_WAKE_QUEUE_LOCK" || exit 1
      date +%s > "$case_dir/wlock.ready"
      while ! grep -q "could not append stacked-pr-needs-restack wake for $c2" "$case_dir/stderr" 2>/dev/null; do
        sleep 0.05
      done
      date +%s > "$case_dir/wlock.released"
      fm_lock_release "\$FM_WAKE_QUEUE_LOCK"
    ) >/dev/null 2>&1 </dev/null &
    while [ ! -f "$case_dir/wlock.ready" ]; do sleep 0.02; done
    ;;
  append_fail|lookup_append_fail) mkdir -p "$case_dir/state/.wake-queue.seq" ;;
esac
HOOK
    chmod +x "$case_dir/outcome-hook.sh"
    [ "$wake_arm" != lookup_append_fail ] || : > "$case_dir/fail"
    rc=0
    FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-list.json" \
      FM_TEST_GH_STACKED_FAIL="$case_dir/fail" \
      FM_TEST_OUTCOME_HOOK="$case_dir/outcome-hook.sh" \
      run_pr_merge "$case_dir" task-x1 "$url" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    chmod 0700 "$case_dir/state" 2>/dev/null || true
    rmdir "$case_dir/state/.wake-queue.seq" 2>/dev/null || true
    if [ "$wake_arm" = contended_lock ]; then
      t0=$(cat "$case_dir/wlock.ready")
      elapsed=$(( $(cat "$case_dir/wlock.released") - t0 ))
      # fixed-wait: product-timeout - verify 2s wake lock bound per child returns promptly instead of hanging
      [ "$elapsed" -le 15 ] || fail "github-stacked-wake-contended_lock: unbounded wait ($elapsed s)"
    fi
    [ "$rc" -eq 0 ] || fail "github-stacked-wake-$wake_arm: confirmed merge failed ($rc): $(cat "$case_dir/stderr")"
    if [ "$wake_arm" = lookup_append_fail ]; then
      assert_grep "could not append stacked-pr-lookup-failed wake for $url" "$case_dir/stderr" \
        "github-stacked-wake-lookup_append_fail: missing parent stderr fallback"
    else
      assert_grep "could not append stacked-pr-needs-restack wake for $c1" "$case_dir/stderr" \
        "github-stacked-wake-$wake_arm: missing stderr fallback for child 1"
      assert_grep "could not append stacked-pr-needs-restack wake for $c2" "$case_dir/stderr" \
        "github-stacked-wake-$wake_arm: missing stderr fallback for child 2"
    fi
  done

  # 5. 99-child boundary succeeds (99 wakes), while all malformed/syntax/type/truncation/nonzero-exit snapshot faults fail closed.
  case_dir=$(make_home_case github-stacked-99)
  add_gh_mocks "$case_dir" "$head"
  jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/github-view.json.tmp" \
    && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
  jq -cn '[range(1;100) | {url:("https://github.com/example/repo/pull/" + tostring), headRefName:("fm/c" + tostring)}]' \
    > "$case_dir/stacked-99.json"
  FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-99.json" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "github-stacked-99: 99-child merge failed"
  assert_equals "99" "$(grep -c 'stacked-pr-needs-restack' "$case_dir/state/.wake-queue" | tr -d ' ')" \
    "github-stacked-99: expected 99 stacked-pr-needs-restack wakes"

  for fault_kind in trunc100 multidoc syntax_err non_array empty elem_obj elem_null bad_url_type bad_head_type empty_url empty_head nonzero_with_json; do
    case_dir=$(make_home_case "github-stacked-$fault_kind")
    add_gh_mocks "$case_dir" "$head"
    jq -c '. + {headRefName:"fm/parent-729", baseRefName:"release/v2"}' "$case_dir/github-view.json" \
      > "$case_dir/github-view.json.tmp" && mv "$case_dir/github-view.json.tmp" "$case_dir/github-view.json"
    sed 's/base=main/base=release\/v2/' "$case_dir/github-outcome" > "$case_dir/github-outcome.tmp" \
      && mv "$case_dir/github-outcome.tmp" "$case_dir/github-outcome"
    case "$fault_kind" in
      trunc100) jq -cn '[range(1;101) | {url:("https://github.com/example/repo/pull/" + tostring), headRefName:("fm/c" + tostring)}]' > "$case_dir/bad.json" ;;
      multidoc) printf '[] []\n' > "$case_dir/bad.json" ;;
      syntax_err) printf '{not-json\n' > "$case_dir/bad.json" ;;
      non_array) printf '{"a":1}\n' > "$case_dir/bad.json" ;;
      empty) : > "$case_dir/bad.json" ;;
      elem_obj) printf '[{}]\n' > "$case_dir/bad.json" ;;
      elem_null) printf '[null]\n' > "$case_dir/bad.json" ;;
      bad_url_type) printf '[{"url":123,"headRefName":"fm/c"}]\n' > "$case_dir/bad.json" ;;
      bad_head_type) printf '[{"url":"https://github.com/example/repo/pull/1","headRefName":true}]\n' > "$case_dir/bad.json" ;;
      empty_url) printf '[{"url":"","headRefName":"fm/c"}]\n' > "$case_dir/bad.json" ;;
      empty_head) printf '[{"url":"https://github.com/example/repo/pull/1","headRefName":""}]\n' > "$case_dir/bad.json" ;;
      nonzero_with_json) printf '[]\n' > "$case_dir/bad.json"; : > "$case_dir/fail" ;;
    esac
    FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/bad.json" \
      FM_TEST_GH_STACKED_FAIL="${case_dir}/fail" \
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" \
      || fail "github-stacked-$fault_kind: lookup fault broke confirmed merge"
    assert_grep "after pre-merge stacked-child lookup failed" "$case_dir/stderr" \
      "github-stacked-$fault_kind: missing lookup-failed stderr warning"
    assert_grep "stacked-pr-lookup-failed $url parent_branch=fm/parent-729 parent_tip=$head base=release/v2" \
      "$case_dir/state/.wake-queue" "github-stacked-$fault_kind: missing lookup-failed wake"
  done

  # 6. Zero-wake gates: [], headRefName==baseRefName, empty headRefName, unmerged (valid & failed snap), unconfirmable (valid & failed snap), and queued.
  for skip_kind in empty_arr equal_ref empty_ref unmerged unmerged_failed_snap unconfirmable unconfirmable_failed_snap queued; do
    case_dir=$(make_home_case "github-stacked-skip-$skip_kind")
    add_gh_mocks "$case_dir" "$head"
    printf '[{"url":"%s","headRefName":"fm/c735"}]\n' "$c1" > "$case_dir/stacked-list.json"
    case "$skip_kind" in
      empty_arr)
        jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        printf '[]\n' > "$case_dir/stacked-list.json"
        ;;
      equal_ref)
        jq -c '. + {headRefName:"main", baseRefName:"main"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        ;;
      empty_ref)
        jq -c 'del(.headRefName)' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        ;;
      unmerged)
        jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        printf 'state=OPEN\nmerged=false\nqueued=false\nbase=main\n' > "$case_dir/github-outcome"
        printf '1\n' > "$case_dir/github-merge-rc"
        ;;
      unmerged_failed_snap)
        jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        printf 'state=OPEN\nmerged=false\nqueued=false\nbase=main\n' > "$case_dir/github-outcome"
        printf '1\n' > "$case_dir/github-merge-rc"
        : > "$case_dir/fail"
        ;;
      unconfirmable|unconfirmable_failed_snap)
        jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        : > "$case_dir/github-graphql-fail"
        printf '#!/usr/bin/env bash\nexit 1\n' > "$case_dir/fakebin/gh-axi"
        chmod +x "$case_dir/fakebin/gh-axi"
        [ "$skip_kind" != unconfirmable_failed_snap ] || : > "$case_dir/fail"
        ;;
      queued)
        jq -c '. + {headRefName:"fm/parent-729"}' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
        printf 'state=OPEN\nmerged=false\nqueued=true\nbase=main\n' > "$case_dir/github-outcome"
        ;;
    esac
    FM_TEST_HOME="$case_dir/home" FM_TEST_GH_STACKED_LIST="$case_dir/stacked-list.json" \
      FM_TEST_GH_STACKED_FAIL="$case_dir/fail" \
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || true
    if [ "$skip_kind" = equal_ref ] || [ "$skip_kind" = empty_ref ]; then
      ! grep -q '^pr list ' "$case_dir/gh.log" 2>/dev/null \
        || fail "github-stacked-skip-$skip_kind: unexpectedly called gh pr list"
    fi
    if grep -qE 'stacked-pr-needs-restack|stacked-pr-lookup-failed' "$case_dir/state/.wake-queue" 2>/dev/null \
      || grep -qE 'actionable: stacked PR|after pre-merge stacked-child lookup failed' "$case_dir/stdout" "$case_dir/stderr" 2>/dev/null; then
      fail "github-stacked-skip-$skip_kind: unexpectedly emitted stacked restack notice or wake"
    fi
  done
  pass "fm-pr-merge snapshots stacked children before merge, preserves verified base across gh-axi fallback, and handles wake/lookup faults"
}

fm_test_run_cases \
  test_github_snapshots_stacked_children_before_merge_and_wakes_on_retarget \
  -- "$@"
