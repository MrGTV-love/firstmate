#!/usr/bin/env bash
# bin/fm-pr-merge.sh's tested-tree records across CI reruns: a rerun attempt
# lands on its own run's earlier-attempt record, and disagreeing records of
# one run refuse in any check-run order.
# The other tested-tree cases live in tests/fm-pr-merge-checks.test.sh.
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

# Every attempt of a run tests the same event commit, and a rerun of failed
# jobs copies the planner without running it, so the only record is from an
# earlier attempt. Records from attempts 1..N must name one tree and base; a
# record from a later attempt than the check run is ignored. Disagreeing
# records refuse even when the head contains the tip.
test_rerun_attempt_reuses_its_runs_earlier_record() {
  local variant case_dir repo head base tip attempt record forged
  for variant in copied-planner rerun-all later-attempt-ignored conflicting-earlier rerun-all-disagrees contains-disagrees; do
    case_dir=$(make_case "tested-tree-rerun-$variant")
    make_tested_train "$case_dir"
    repo=$case_dir/wt
    head=$(cat "$case_dir/github-head")
    base=$(git -C "$repo" rev-parse "$head~2")
    tip=$(jq -r .base_commit.sha "$case_dir/compare-responses/final")
    record=$(jq -c '.artifacts[0]' "$case_dir/artifacts.json")
    forged=$(jq -c --arg name "fm-tested-tree-$(git -C "$repo" rev-parse "$base^{tree}")-base-$base-attempt-1" \
      '.name = $name' <<< "$record")
    case "$variant" in
      copied-planner) attempt=2; set -- "$record" ;;
      rerun-all) attempt=2; set -- "$record" "$(jq -c '.name |= sub("attempt-1$"; "attempt-2")' <<< "$record")" ;;
      later-attempt-ignored) attempt=2; set -- "$record" "$(jq -c '.name |= sub("attempt-1$"; "attempt-3")' <<< "$forged")" ;;
      conflicting-earlier) attempt=3; set -- "$record" "$(jq -c '.name |= sub("attempt-1$"; "attempt-2")' <<< "$forged")" ;;
      rerun-all-disagrees) attempt=2; set -- "$record" "$(jq -c '.name |= sub("attempt-1$"; "attempt-2")' <<< "$forged")" ;;
      contains-disagrees)
        # The head contains the live tip, so ancestry alone would allow; the
        # disagreeing records must still refuse.
        attempt=2; set -- "$record" "$(jq -c '.name |= sub("attempt-1$"; "attempt-2")' <<< "$forged")"
        write_github_compare "$case_dir" "$base" "$base" 0
        tip=$base
        ;;
    esac
    printf '%s\n' "$@" | jq -s '{total_count: length, artifacts: .}' > "$case_dir/artifacts.json"
    jq --argjson attempt "$attempt" '.run_attempt = $attempt' "$case_dir/job.json" > "$case_dir/job.tmp"
    mv "$case_dir/job.tmp" "$case_dir/job.json"
    jq --argjson attempt "$attempt" '.run_attempt = $attempt' "$case_dir/run.json" > "$case_dir/run.tmp"
    mv "$case_dir/run.tmp" "$case_dir/run.json"
    FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" run_required_case "$case_dir" 188
    case "$variant" in
      copied-planner|rerun-all|later-attempt-ignored)
        expect_code 0 "$RC" "$variant: attempt $attempt should land the tree its run recorded: $(cat "$case_dir/stderr")"
        assert_guard_rule "$case_dir/guard-events.jsonl" merge-landing-tree-tested allow tested-tree task-x1
        assert_logged_gh_merge "$case_dir" 188 example/repo --squash
        assert_equals "$head" "$(git -C "$repo" rev-parse HEAD)" "$variant must not rebuild its head"
        assert_final_read_is_offline "$case_dir" "rerun $variant"
        ;;
      *)
        expect_code 1 "$RC" "$variant must not land a tree its records disagree on"
        assert_grep "error: run 12 attempt $attempt has tested-tree records that name different trees" \
          "$case_dir/stderr" "$variant must name the disagreeing records"
        assert_no_grep 'the ancestry rule applies' "$case_dir/stderr" "$variant must not fall back to ancestry"
        assert_no_grep 'pr merge' "$case_dir/gh.log" "$variant must not call forge merge"
        ;;
    esac
    pass "tested-tree rerun $variant"
  done
}

# A check run whose run has no usable record must not hide another check
# run's disagreeing records, in either check-run order.
test_a_missing_record_does_not_hide_a_disagreeing_run() {
  local order case_dir repo head base record forged
  for order in missing-first disagreeing-first; do
    case_dir=$(make_case "tested-tree-hidden-$order")
    make_tested_train "$case_dir"
    repo=$case_dir/wt
    head=$(cat "$case_dir/github-head")
    base=$(git -C "$repo" rev-parse "$head~2")
    record=$(jq -c '.artifacts[0] | .workflow_run.id = 13' "$case_dir/artifacts.json")
    forged=$(jq -c --arg name "fm-tested-tree-$(git -C "$repo" rev-parse "$base^{tree}")-base-$base-attempt-1" \
      '.name = $name' <<< "$record")
    jq '.total_count = 2 | .check_runs += [(.check_runs[0] | .id = 8 | .name = "other" | .details_url = "https://github.com/example/repo/actions/runs/13/job/8")]' \
      "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
    mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
    if [ "$order" = disagreeing-first ]; then
      jq '.check_runs |= reverse' "$case_dir/github-runs.json" > "$case_dir/runs.tmp"
      mv "$case_dir/runs.tmp" "$case_dir/github-runs.json"
    fi
    printf '{"id":8,"run_id":13,"run_attempt":1,"name":"other","check_run_url":"https://api.github.com/repos/example/repo/check-runs/8"}\n' > "$case_dir/job-8.json"
    printf '{"id":13,"run_attempt":1,"event":"pull_request","head_sha":"%s"}\n' "$head" > "$case_dir/run-13.json"
    printf '%s\n' "$record" "$forged" | jq -s '{total_count: length, artifacts: .}' > "$case_dir/artifacts-13.json"
    printf '{"total_count":0,"artifacts":[]}\n' > "$case_dir/artifacts.json"
    write_github_compare "$case_dir" "$base" "$base" 0
    run_required_case "$case_dir" 188
    expect_code 1 "$RC" "$order must refuse the disagreeing run: $(cat "$case_dir/stderr")"
    assert_grep 'error: run 13 attempt 1 has tested-tree records that name different trees' \
      "$case_dir/stderr" "$order must name the disagreeing records"
    assert_no_grep 'the ancestry rule applies' "$case_dir/stderr" "$order must not fall back to ancestry"
    assert_no_grep 'pr merge' "$case_dir/gh.log" "$order must not call forge merge"
    pass "tested-tree $order refuses a disagreeing run beside a run with no record"
  done
}

pr_merge_test_cases=(
test_rerun_attempt_reuses_its_runs_earlier_record
test_a_missing_record_does_not_hide_a_disagreeing_run
)
pr_merge_run "$@"
