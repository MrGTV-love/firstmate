#!/usr/bin/env bash
# The GitHub landing guard's tested-tree proof, including same-head CI refresh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

# Real git histories model squash landing a predecessor without preserving its
# identity. No head push is needed when the successor's tested tree is unchanged.
make_tested_train() {
  local case_dir=$1 repo=$1/wt base predecessor head tip tree
  base=$(git -C "$repo" rev-parse HEAD)
  printf 'first train\n' > "$repo/first"
  git -C "$repo" add first
  git -C "$repo" commit -qm predecessor
  predecessor=$(git -C "$repo" rev-parse HEAD)
  printf 'second train\n' > "$repo/second"
  git -C "$repo" add second
  git -C "$repo" commit -qm successor
  head=$(git -C "$repo" rev-parse HEAD)
  tree=$(git -C "$repo" rev-parse 'HEAD^{tree}')
  git -C "$repo" checkout -q --detach "$base"
  git -C "$repo" merge --squash "$predecessor" >/dev/null
  git -C "$repo" commit -qm 'land predecessor'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q --detach "$head"
  git -C "$repo" update-ref refs/remotes/origin/fm/fixture "$head"
  add_gh_mocks "$case_dir" "$head"
  write_github_compare "$case_dir" "$tip" "$base" 1
  printf '{"total_count":1,"check_runs":[{"id":7,"name":"ci","head_sha":"%s","details_url":"https://github.com/example/repo/actions/runs/12/job/7","app":{"id":15368,"slug":"github-actions"}}]}\n' "$head" > "$case_dir/github-runs.json"
  printf '{"id":7,"run_id":12,"run_attempt":1,"name":"ci","check_run_url":"https://api.github.com/repos/example/repo/check-runs/7"}\n' > "$case_dir/job.json"
  printf '{"id":12,"run_attempt":1,"event":"pull_request","head_sha":"%s"}\n' "$head" > "$case_dir/run.json"
  write_tested_artifact "$case_dir" "$tree" "$base"
}

write_tested_artifact() {
  printf '{"total_count":1,"artifacts":[{"name":"fm-tested-tree-%s-base-%s-attempt-1","expired":false,"workflow_run":{"id":12,"head_sha":"%s"}}]}\n' \
    "$2" "$3" "$(cat "$1/github-head")" > "$1/artifacts.json"
}

# The record reads finish before the final tip read: after the last compare
# read nothing reads Actions or check runs, and one invocation reads the
# records once. Args: case_dir label
assert_final_read_is_offline() {
  local last
  last=$(grep -n '/compare/' "$1/gh.log" | tail -1 | cut -d: -f1)
  [ -n "$last" ] || fail "$2: the final tip read never happened"
  if tail -n +"$((last + 1))" "$1/gh.log" | grep -qE 'actions/|check-runs'; then
    fail "$2: Actions evidence was read after the final tip read"
  fi
  assert_equals 1 "$(grep -c '/artifacts' "$1/gh.log")" "$2: verified records were not reused within one invocation"
}

test_stacked_train_lands_without_new_head() {
  local case_dir head method
  for method in --squash --merge; do
    case_dir=$(make_case "tested-train-${method#--}")
    make_tested_train "$case_dir"
    head=$(cat "$case_dir/github-head")
    FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" run_required_case "$case_dir" 188 "$method"
    expect_code 0 "$RC" "stacked train should land its already tested tree: $(cat "$case_dir/stderr")"
    assert_guard_rule "$case_dir/guard-events.jsonl" merge-landing-tree-tested allow tested-tree task-x1
    assert_equals 0 "$("$JQ_BIN" -s '[.[] | select(.rule == "base-tip-changed")] | length' "$case_dir/guard-events.jsonl")" \
      'a stacked train must record the tested-tree rule, not the tip rule it never ran'
    assert_logged_gh_merge "$case_dir" 188 example/repo "$method"
    assert_equals "$head" "$(git -C "$case_dir/wt" rev-parse HEAD)" 'stacked train must not rebuild its head'
    assert_final_read_is_offline "$case_dir" "stacked train $method"
    pass "stacked train $method accepts identical tested landing tree without a new head"
  done
}

test_equivalent_tree_after_last_tip_move_still_lands() {
  local case_dir repo head base tip
  case_dir=$(make_case tested-tree-equivalent-move)
  make_tested_train "$case_dir"
  repo=$case_dir/wt
  head=$(cat "$case_dir/github-head")
  base=$(git -C "$repo" rev-parse "$head~2")
  tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
  cp "$case_dir/compare-responses/final" "$case_dir/compare-responses/1"
  git -C "$repo" checkout -q --detach "$tip"
  git -C "$repo" commit -q --allow-empty -m 'move tip without changing tree'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q --detach "$head"
  write_github_compare "$case_dir" "$tip" "$base" 2
  run_required_case "$case_dir" 188
  expect_code 0 "$RC" "last-read equivalent tree should merge: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 188 example/repo --squash
  assert_final_read_is_offline "$case_dir" 'equivalent tip move'
  pass 'last tip read recomputes and accepts a still-identical tested tree'
}

# A check run that appears while verify retries must be proven too, so a
# verdict kept for the head is reused only for the same check runs.
test_tested_tree_rechecks_a_check_run_added_during_retry() {
  local case_dir head tip
  case_dir=$(make_case tested-tree-run-added-on-retry)
  make_tested_train "$case_dir"
  head=$(cat "$case_dir/github-head")
  tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
  cp "$case_dir/github-runs.json" "$case_dir/github-runs-first.json"
  jq '.total_count = 2 | .check_runs += [(.check_runs[0] | .id = 8 | .name = "other" | .details_url = "https://github.com/example/repo/actions/runs/13/job/8")]' \
    "$case_dir/github-runs-first.json" > "$case_dir/github-runs.json"
  printf '{"id":8,"run_id":13,"run_attempt":1,"name":"other","check_run_url":"https://api.github.com/repos/example/repo/check-runs/8"}\n' > "$case_dir/job-8.json"
  printf '{"id":13,"run_attempt":1,"event":"pull_request","head_sha":"%s"}\n' "$head" > "$case_dir/run-13.json"
  printf '{"total_count":0,"artifacts":[]}\n' > "$case_dir/artifacts-13.json"
  printf 'UNKNOWN\nMERGEABLE\n' > "$case_dir/mergeable-sequence"
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" run_required_case "$case_dir" 188
  expect_code 1 "$RC" "a check run added during the retry must not reuse the earlier verdict: $(cat "$case_dir/stderr")"
  assert_grep "head $head lacks the current tip $tip" "$case_dir/stderr" 'the added check run must fall back to the ancestry rule'
  assert_equals 2 "$(cat "$case_dir/rollup-calls")" 'verify did not run a second attempt'
  assert_equals 2 "$(cat "$case_dir/github-runs-calls")" 'each verify attempt must list the check runs once'
  assert_grep 'actions/runs/13/artifacts' "$case_dir/gh.log" 'the added check run was never checked for a record'
  assert_no_grep 'pr merge' "$case_dir/gh.log" 'a merge landed on a verdict that missed a check run'
  pass 'a kept tested-tree verdict is reused only for the same check runs'
}

# GitHub links a check run with the repository's canonical case, which can
# differ from the case in the task's pull request URL.
test_tested_tree_repo_case_differs_from_url() {
  local case_dir
  case_dir=$(make_case tested-tree-repo-case)
  make_tested_train "$case_dir"
  jq '.check_runs[0].details_url = "https://github.com/Example/Repo/actions/runs/12/job/7"' \
    "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
  mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
  jq '.check_run_url = "https://api.github.com/repos/Example/Repo/check-runs/7"' \
    "$case_dir/job.json" > "$case_dir/job.tmp"
  mv "$case_dir/job.tmp" "$case_dir/job.json"
  run_required_case "$case_dir" 188
  expect_code 0 "$RC" "a canonical-case check link should still prove the tested tree: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 188 example/repo --squash
  pass 'tested-tree records match the repository case-insensitively'
}

# A check run from an app other than GitHub Actions carries no tested-tree
# record. It counts only when GitHub reports it ran at the head being merged;
# a run at another head refuses outright. No Actions record at all keeps the
# ancestry rule.
test_tested_tree_non_actions_check_run_must_see_the_head() {
  local variant case_dir head tip
  for variant in same-head other-head only-non-actions; do
    case_dir=$(make_case "tested-tree-non-actions-$variant")
    make_tested_train "$case_dir"
    head=$(cat "$case_dir/github-head")
    tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
    case "$variant" in
      same-head) jq '.total_count = 2 | .check_runs += [{"id":9,"name":"Socket Security: Project Report","head_sha":.check_runs[0].head_sha,"details_url":"https://socket.dev/report/9","app":{"id":156372,"slug":"socket-security"}}]' ;;
      other-head) jq '.total_count = 2 | .check_runs += [{"id":9,"name":"Socket Security: Project Report","head_sha":"0000000000000000000000000000000000000000","details_url":"https://socket.dev/report/9","app":{"id":156372,"slug":"socket-security"}}]' ;;
      only-non-actions) jq '.check_runs[0] |= (.name = "Socket Security: Project Report" | .details_url = "https://socket.dev/report/7" | .app = {"id":156372,"slug":"socket-security"})' ;;
    esac < "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
    mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
    run_required_case "$case_dir" 188
    case "$variant" in
      same-head)
        expect_code 0 "$RC" "a non-Actions check run at the head should not block the tested tree: $(cat "$case_dir/stderr")"
        assert_logged_gh_merge "$case_dir" 188 example/repo --squash
        assert_final_read_is_offline "$case_dir" 'non-Actions run at the head'
        ;;
      other-head)
        expect_code 1 "$RC" 'a non-Actions check at another head must refuse outright'
        assert_grep 'check run 9 did not run at head' "$case_dir/stderr" 'the foreign check must be identified'
        assert_no_grep 'the ancestry rule applies' "$case_dir/stderr" 'a foreign check must not fall back to ancestry'
        assert_no_grep 'pr merge' "$case_dir/gh.log" 'a foreign check reached the forge merge'
        ;;
      *)
        expect_code 1 "$RC" "$variant must not land a tree no record proves"
        assert_grep "head $head lacks the current tip $tip" "$case_dir/stderr" "$variant must keep the ancestry refusal"
        assert_grep 'note: tested-tree records unavailable (' "$case_dir/stderr" "$variant must say why the ancestry rule applies"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "$variant reached the forge merge"
        ;;
    esac
    [ "$variant" != other-head ] \
      || assert_grep 'check run 9 did not run at head' "$case_dir/stderr" 'other-head must name the run that missed the head'
    pass "tested-tree non-Actions check run $variant"
  done
}

# A definite refusal already fails the attempt, so the record reads wait for a
# later run instead of costing forge calls now, and no tree verdict is claimed.
test_tested_tree_waits_for_a_definite_refusal() {
  local case_dir head tip
  case_dir=$(make_case tested-tree-red-check)
  make_tested_train "$case_dir"
  head=$(cat "$case_dir/github-head")
  tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
  write_github_red_json "$case_dir" "$head" lint
  run_required_case "$case_dir" 188
  expect_code 1 "$RC" 'a red check must refuse'
  assert_grep "check 'lint' is not green" "$case_dir/stderr" 'the red check was not named'
  assert_grep "head $head lacks the current tip $tip of base branch main (1 commits behind); whether its tested-tree records cover the tree this merge would land is checked once the refusals above clear" \
    "$case_dir/stderr" 'the unchecked tree was not reported'
  assert_no_grep 'Update the branch so its head contains' "$case_dir/stderr" 'an unchecked tree was given a tree remedy'
  assert_no_grep '/artifacts' "$case_dir/gh.log" 'records were read for an attempt that already failed'
  assert_no_grep 'pr merge' "$case_dir/gh.log" 'a red check reached the forge merge'
  pass 'tested-tree records are not read when a definite refusal already fails the attempt'
}

test_tested_tree_refusals_and_fallbacks() {
  local scenario case_dir repo head tip base tree method
  for scenario in disjoint forged missing unreadable expired rebase moving-tip partial-record foreign-head old-attempt unrecorded-check; do
    case_dir=$(make_case "tested-tree-$scenario")
    make_tested_train "$case_dir"
    repo=$case_dir/wt
    head=$(cat "$case_dir/github-head")
    base=$(git -C "$repo" rev-parse "$head~2")
    tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
    method=--squash
    case "$scenario" in
      disjoint|moving-tip)
        git -C "$repo" checkout -q --detach "$tip"
        printf 'unrelated main change\n' > "$repo/other"
        git -C "$repo" add other
        git -C "$repo" commit -qm 'advance main separately'
        tip=$(git -C "$repo" rev-parse HEAD)
        git -C "$repo" checkout -q --detach "$head"
        if [ "$scenario" = moving-tip ]; then
          cp "$case_dir/compare-responses/final" "$case_dir/compare-responses/1"
        fi
        write_github_compare "$case_dir" "$tip" "$base" 2
        ;;
      forged) write_tested_artifact "$case_dir" "$(git -C "$repo" rev-parse "$base^{tree}")" "$base" ;;
      missing) rm "$case_dir/artifacts.json" ;;
      unreadable) printf 'not json\n' > "$case_dir/artifacts.json" ;;
      rebase) method=--rebase ;;
      unrecorded-check)
        jq '.total_count = 2 | .check_runs += [(.check_runs[0] | .id = 8 | .name = "other" | .details_url = "https://github.com/example/repo/actions/runs/13/job/8")]' \
          "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
        mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
        printf '{"id":8,"run_id":13,"run_attempt":1,"name":"other","check_run_url":"https://api.github.com/repos/example/repo/check-runs/8"}\n' > "$case_dir/job-8.json"
        printf '{"id":13,"run_attempt":1,"event":"pull_request","head_sha":"%s"}\n' "$head" > "$case_dir/run-13.json"
        printf '{"total_count":0,"artifacts":[]}\n' > "$case_dir/artifacts-13.json"
        ;;
      *)
        case "$scenario" in
          expired) tree='.artifacts[0].expired = true' ;;
          partial-record) tree='.total_count = 2' ;;
          foreign-head) tree='.artifacts[0].workflow_run.head_sha = "0000000000000000000000000000000000000000"' ;;
          old-attempt) tree='.artifacts[0].name |= sub("attempt-1$"; "attempt-2")' ;;
        esac
        jq "$tree" "$case_dir/artifacts.json" > "$case_dir/artifacts.tmp"
        mv "$case_dir/artifacts.tmp" "$case_dir/artifacts.json"
        ;;
    esac
    FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" run_required_case "$case_dir" 188 "$method"
    expect_code 1 "$RC" "$scenario must not land an untested tree"
    case "$scenario" in
      moving-tip)
        assert_grep "base branch main is at $tip, and the tree head $head would land there is not proven to be tested tree" \
          "$case_dir/stderr" 'moving-tip must refuse by the tested tree, not by containment'
        assert_no_grep 'was verified to contain' "$case_dir/stderr" 'moving-tip must not claim the head contained the tip'
        assert_final_read_is_offline "$case_dir" moving-tip
        assert_guard_rule "$case_dir/guard-events.jsonl" merge-landing-tree-tested deny tested-tree task-x1
        ;;
      *)
        assert_grep "head $head lacks the current tip $tip" "$case_dir/stderr" "$scenario must retain ancestry refusal"
        assert_grep 'Update the branch so its head contains' "$case_dir/stderr" "$scenario must retain remedy"
        ;;
    esac
    case "$scenario" in
      disjoint|moving-tip|rebase) ;;
      *) assert_grep 'note: tested-tree records unavailable (' "$case_dir/stderr" "$scenario must say why the ancestry rule applies" ;;
    esac
    [ "$scenario" != unrecorded-check ] \
      || assert_grep 'actions/runs/13/artifacts' "$case_dir/gh.log" 'unrecorded-check must reach the run with no record'
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$scenario must not call forge merge"
    pass "tested-tree $scenario refuses without weakening ancestry fallback"
  done
}

test_reverted_ancestor_compares_trees_not_ancestry() {
  local case_dir repo old_head head recorded_base live_tip tree
  case_dir=$(make_case tested-tree-revert)
  make_tested_train "$case_dir"
  repo=$case_dir/wt
  old_head=$(cat "$case_dir/github-head")
  recorded_base=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
  live_tip=$(git -C "$repo" rev-parse "$old_head~1")
  git -C "$repo" rm -q first
  git -C "$repo" commit -qm 'revert predecessor change'
  head=$(git -C "$repo" rev-parse HEAD)
  tree=$(git -C "$repo" merge-tree --write-tree "$recorded_base" "$head")
  [ "$tree" != "$(git -C "$repo" rev-parse 'HEAD^{tree}')" ] || fail 'revert fixture must produce distinct trees'
  add_gh_mocks "$case_dir" "$head"
  git -C "$repo" update-ref refs/remotes/origin/fm/fixture "$head"
  jq --arg head "$head" '.check_runs[0].head_sha = $head' "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
  mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
  jq --arg head "$head" '.head_sha = $head' "$case_dir/run.json" > "$case_dir/run.tmp"
  mv "$case_dir/run.tmp" "$case_dir/run.json"
  write_tested_artifact "$case_dir" "$tree" "$recorded_base"
  write_github_compare "$case_dir" "$live_tip" "$live_tip" 0
  run_required_case "$case_dir" 188
  expect_code 1 "$RC" 'reverted ancestor must refuse mismatched tested tree even though ancestry holds'
  assert_grep 'landing tree differs from its verified tested-tree records' "$case_dir/stderr" 'revert refusal must explain actual tree difference'
  assert_grep 'Push a new head commit to the branch' "$case_dir/stderr" 'revert refusal must name a new push as the remedy'
  assert_no_grep 'Update the branch so its head contains' "$case_dir/stderr" 'revert refusal told a head that contains the tip to contain it'
  assert_no_grep 'pr merge' "$case_dir/gh.log" 'revert must not merge'
  pass 'reverted ancestor refuses by tree comparison even when head contains live tip'
}

# Native Git histories and a forge fixture reproduce a fresh CI run leaving
# the superseded suite visible at the unchanged PR head.
test_same_head_integration_refresh() {
  local variant case_dir repo head base tip tree filter
  for variant in refreshed attempt-order missing expired malformed wrong-tree other-workflow other-pr other-base no-order malformed-order missing-attempt wrong-attempt tied uncovered foreign-artifact foreign-artifact-head foreign-head red pending skipped-replacement neutral-replacement failed-replacement pending-replacement inactive-with-success inactive-without-success moves-again; do
    case_dir=$(make_case "same-head-refresh-$variant")
    make_tested_train "$case_dir"
    repo=$case_dir/wt
    head=$(cat "$case_dir/github-head")
    base=$(git -C "$repo" rev-parse "$head~2")
    tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
    git -C "$repo" checkout -q --detach "$tip"
    printf 'independent base change\n' > "$repo/unrelated"
    git -C "$repo" add unrelated
    git -C "$repo" commit -qm 'advance base'
    tip=$(git -C "$repo" rev-parse HEAD)
    git -C "$repo" checkout -q --detach "$head"
    tree=$(git -C "$repo" merge-tree --write-tree "$tip" "$head")
    [ "$tree" != "$(git -C "$repo" rev-parse "$head^{tree}")" ] || fail 'fixture did not change the landing tree'
    write_github_compare "$case_dir" "$tip" "$base" 2
    printf '{"id":12,"run_attempt":1,"event":"pull_request","head_sha":"%s","workflow_id":345,"run_number":1,"pull_requests":[{"number":188,"base":{"ref":"main"}}]}\n' "$head" > "$case_dir/run.json"
    if [ "$variant" = refreshed ]; then
      run_required_case "$case_dir" 188
      expect_code 1 "$RC" 'the original checks did not test the new base'
      assert_no_grep 'pr merge' "$case_dir/gh.log" 'old CI reached the forge merge'
    fi
    jq '.total_count = 2 | .check_runs[0] += {status:"completed",conclusion:"success"}
        | .check_runs += [(.check_runs[0] | .id = 8 | .details_url = "https://github.com/example/repo/actions/runs/13/job/8")]' \
      "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
    mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
    printf '{"id":8,"run_id":13,"run_attempt":1,"name":"ci","check_run_url":"https://api.github.com/repos/example/repo/check-runs/8"}\n' > "$case_dir/job-8.json"
    jq '.id = 13 | .run_number = 2' "$case_dir/run.json" > "$case_dir/run-13.json"
    printf '{"total_count":1,"artifacts":[{"name":"fm-tested-tree-%s-base-%s-attempt-1","expired":false,"workflow_run":{"id":13,"head_sha":"%s"}}]}\n' "$tree" "$tip" "$head" > "$case_dir/artifacts-13.json"
    case "$variant" in
      attempt-order)
        jq '.run_attempt = 3' "$case_dir/job.json" > "$case_dir/job.tmp"
        mv "$case_dir/job.tmp" "$case_dir/job.json"
        jq '.run_attempt = 3' "$case_dir/run.json" > "$case_dir/run.tmp"
        mv "$case_dir/run.tmp" "$case_dir/run.json"
        jq '.artifacts[0].name |= sub("attempt-1$"; "attempt-3")' "$case_dir/artifacts.json" > "$case_dir/artifact.tmp"
        mv "$case_dir/artifact.tmp" "$case_dir/artifacts.json"
        ;;
      missing|expired|malformed|wrong-tree|foreign-artifact|foreign-artifact-head)
        # An older matching receipt cannot substitute for broken fresh evidence.
        write_tested_artifact "$case_dir" "$tree" "$tip"
        case "$variant" in
          missing) filter='{total_count:0,artifacts:[]}' ;;
          expired) filter='.artifacts[0].expired = true' ;;
          wrong-tree) filter='.artifacts[0].name |= sub("fm-tested-tree-[0-9a-f]{40}"; "fm-tested-tree-0000000000000000000000000000000000000000")' ;;
          foreign-artifact) filter='.artifacts[0].workflow_run.id = 12' ;;
          foreign-artifact-head) filter='.artifacts[0].workflow_run.head_sha = "0000000000000000000000000000000000000000"' ;;
          malformed) filter='"unreadable receipt"' ;;
        esac
        jq "$filter" "$case_dir/artifacts-13.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/artifacts-13.json"
        ;;
      other-workflow|other-pr|other-base|no-order|malformed-order|tied)
        case "$variant" in
          other-workflow) filter='.workflow_id = 987' ;;
          other-pr) filter='.pull_requests[0].number = 189' ;;
          other-base) filter='.pull_requests[0].base.ref = "release"' ;;
          no-order) filter='del(.run_number)' ;;
          malformed-order) filter='.run_number = 2.5' ;;
          tied) filter='.run_number = 1' ;;
        esac
        jq "$filter" "$case_dir/run-13.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/run-13.json"
        ;;
      missing-attempt|wrong-attempt)
        case "$variant" in
          missing-attempt) filter='del(.run_attempt)' ;;
          *) filter='.run_attempt = 2' ;;
        esac
        jq "$filter" "$case_dir/run-13.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/run-13.json"
        ;;
      uncovered|foreign-head)
        case "$variant" in
          uncovered)
            filter='.check_runs[0].name = "old-only"'
            jq '.name = "old-only"' "$case_dir/job.json" > "$case_dir/job.tmp"
            mv "$case_dir/job.tmp" "$case_dir/job.json"
            ;;
          *) filter='.check_runs[1].head_sha = "0000000000000000000000000000000000000000"' ;;
        esac
        jq "$filter" "$case_dir/github-runs.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/github-runs.json"
        ;;
      red) write_github_red_json "$case_dir" "$head" ci ;;
      pending) write_github_rollup_json "$case_dir" "$head" "$(check_run ci IN_PROGRESS null 2026-01-01T00:00:09Z)" ;;
      skipped-replacement|neutral-replacement|failed-replacement|pending-replacement)
        # Keep the ordinary rollup passing to exercise the tested-tree decision.
        case "$variant" in
          skipped-replacement) filter='.check_runs[1].conclusion = "skipped"' ;;
          neutral-replacement) filter='.check_runs[1].conclusion = "neutral"' ;;
          failed-replacement) filter='.check_runs[1].conclusion = "failure"' ;;
          *) filter='.check_runs[1] |= (.status = "in_progress" | .conclusion = null)' ;;
        esac
        jq "$filter" "$case_dir/github-runs.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/github-runs.json"
        ;;
      inactive-with-success|inactive-without-success)
        filter='.check_runs[0].conclusion = "skipped" | .check_runs[1].conclusion = "neutral"'
        if [ "$variant" = inactive-with-success ]; then
          filter+=' | .total_count = 3 | .check_runs += [(.check_runs[1] | .id = 9 | .name = "tests" | .conclusion = "success" | .details_url = "https://github.com/example/repo/actions/runs/13/job/9")]'
          printf '%s\n' '{"id":9,"run_id":13,"run_attempt":1,"name":"tests","check_run_url":"https://api.github.com/repos/example/repo/check-runs/9"}' > "$case_dir/job-9.json"
        fi
        jq "$filter" "$case_dir/github-runs.json" > "$case_dir/refreshed.tmp"
        mv "$case_dir/refreshed.tmp" "$case_dir/github-runs.json"
        ;;
      moves-again)
        cp "$case_dir/compare-responses/final" "$case_dir/compare-responses/1"
        git -C "$repo" checkout -q --detach "$tip"
        printf 'another base change\n' >> "$repo/unrelated"
        git -C "$repo" commit -qam 'advance base again'
        write_github_compare "$case_dir" "$(git -C "$repo" rev-parse HEAD)" "$base" 3
        git -C "$repo" checkout -q --detach "$head"
        ;;
    esac
    run_required_case "$case_dir" 188
    if [[ "$variant" = refreshed || "$variant" = attempt-order || "$variant" = inactive-with-success ]]; then
      expect_code 0 "$RC" "fresh CI on the unchanged head should land: $(cat "$case_dir/stderr")"
      assert_logged_gh_merge "$case_dir" 188 example/repo --squash
      assert_grep "match-head-commit $head" "$case_dir/gh.log" 'forge merge did not bind the original head'
      assert_equals "$head" "$(git -C "$repo" rev-parse HEAD)" 'refresh changed the original head'
    else
      expect_code 1 "$RC" "$variant must not land an unproven tree"
      assert_no_grep 'pr merge' "$case_dir/gh.log" "$variant reached the forge merge"
    fi
    pass "same-head integration refresh: $variant"
  done
}

test_tested_tree_cache_does_not_cross_pr_or_base() {
  local case_dir head tip rc
  case_dir=$(make_case tested-tree-cache-scope)
  make_tested_train "$case_dir"
  head=$(cat "$case_dir/github-head")
  tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
  (
    export PATH="$case_dir/fakebin:$PATH" FM_TEST_GH_LOG="$case_dir/gh.log"
    export FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_RUNS="$case_dir/github-runs.json"
    export FM_TEST_GH_RUNS_FIRST="$case_dir/absent"
    local -a verify=(python3 "$ROOT/bin/fm-tested-tree.py" example/repo "$head" "$tip" "$case_dir/scratch" "$case_dir/wt")
    "${verify[@]}" 188 main >/dev/null || fail 'could not establish the original cached proof'
    "${verify[@]}" 188 main --offline >/dev/null || fail 'offline verification lost the original proof'
    for scope in '189 main' '188 release'; do
      rc=0
      # The two fields are fixed by this fixture, not obtained from the forge.
      # shellcheck disable=SC2086
      "${verify[@]}" $scope --offline > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 1 "$rc" "offline verification reused proof for another PR/base ($scope)"
      assert_equals '' "$(cat "$case_dir/stdout")" 'cross-scope read emitted a trusted tree'
    done
  ) || exit 1
  pass 'the tested-tree offline cache cannot cross PR or base branch'
}

pr_merge_test_cases=(
test_same_head_integration_refresh
test_tested_tree_cache_does_not_cross_pr_or_base
test_equivalent_tree_after_last_tip_move_still_lands
test_tested_tree_refusals_and_fallbacks
test_reverted_ancestor_compares_trees_not_ancestry
test_stacked_train_lands_without_new_head
test_tested_tree_repo_case_differs_from_url
test_tested_tree_non_actions_check_run_must_see_the_head
test_tested_tree_rechecks_a_check_run_added_during_retry
test_tested_tree_waits_for_a_definite_refusal
)
pr_merge_run "$@"
