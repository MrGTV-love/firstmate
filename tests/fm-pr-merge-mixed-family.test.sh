#!/usr/bin/env bash
# The merge gate's mixed-family rule end to end: the facts bin/fm-pr-merge.sh
# writes into its merge-authority record, and the order in which
# bin/fm-pr-auto-review.py asks readers for a PR two or more known model
# families built. The coverage scenarios stay in tests/fm-pr-merge.test.sh's
# test_derived_author_coverage, and docs/configuration.md "Mixed-family PRs"
# owns the harm-model reassessment. Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

test_merge_records_both_review_facts() {
  local case_dir head url rc=0
  case_dir=$(make_case both-review-facts)
  rm "$case_dir/fakebin/git"
  : > "$case_dir/explicit-review"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  url=https://github.com/example/repo/pull/9
  # An OpenAI and a Claude ship model, and a pipeline whose author family this host never recorded.
  printf 'spawn_gen=g2\n' >> "$case_dir/state/task-x1.meta"
  printf 'g2\tg1\tgpt-5.1-codex\ng1\t\tclaude-opus-5-5\n' > "$case_dir/state/task-x1.launch-models"
  rm "$case_dir/user-home/.no-mistakes/state.sqlite"
  add_gh_mocks "$case_dir" "$head"
  record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","claude-opus-5-5"]}' >/dev/null \
    || fail 'record the Claude read of the mixed ship group'
  record_review "$case_dir" "$url" "$head" --author-groups '{"no-mistakes:unknown":["unknown"]}' --reader-model gemini-3-pro >/dev/null \
    || fail 'record the outside-ship Gemini read of the pipeline group'
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "both-facts merge fixture must succeed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  [ "$(tail -2 "$case_dir/state/task-x1.merge-authority")" = "$(printf '%s\n' 'pipeline author family not recorded' 'reviewed by an authoring family (anthropic)')" ] \
    || fail "the merge record must end with both facts in order: $(cat "$case_dir/state/task-x1.merge-authority")"
  bash -c 'FM_HOME="$2/home"; FM_STATE_OVERRIDE="$2/state";
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-merge-authority-lib.sh";
    fm_merge_authority_read "$2/state" task-x1 github github.com example/repo 9 &&
    [ "$FM_MERGE_AUTHORITY" = attended ] &&
    [ "$FM_MERGE_AUTHORITY_REVIEW_FACT" = "$(printf "%s\n" "pipeline author family not recorded" "reviewed by an authoring family (anthropic)")" ] &&
    ! fm_merge_authority_facts_valid "reviewed by an authoring family (anthropic)" "pipeline author family not recorded" &&
    ! fm_merge_authority_facts_valid "pipeline author family not recorded" "pipeline author family not recorded" &&
    ! fm_merge_authority_facts_valid "reviewed by an authoring family (Anthropic)" &&
    ! fm_merge_authority_facts_valid "reviewed by an authoring family ()"' \
    test "$ROOT" "$case_dir" || fail 'the record must expose both facts, and the reader must refuse a reordered, repeated or malformed fact'
  pass 'a merge record carries the pipeline and authoring-family facts from one accepted read, in order'
}

test_auto_review_orders_readers_for_a_mixed_family_pr() {
  local case_dir
  # Mixed OpenAI and Anthropic ship group: a reader outside every author family is asked first, even from the
  # fallback tier ahead of the use tier, and its one read covers both families.
  case_dir=$(auto_case fam-mixed)
  auto_mixed_authors "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "fam-mixed: a reader outside both author families must be asked first"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-mixed: one outside read must merge"
  assert_no_grep 'authoring family' "$case_dir/state/task-x1.merge-authority" "fam-mixed: an outside read records no authoring-family fact"
  auto_dump "$case_dir" "G2 mixed OpenAI+Anthropic, one reader outside both"
  # OpenAI ship worker, Anthropic pipeline fixes: with the outside family burned, the pipeline-only family reads
  # the ship worker's code before the ship family is asked, and its one read covers the PR.
  case_dir=$(auto_case fam-pipeline-only)
  auto_pipeline_author "$case_dir" claude-sonnet-5-5 anthropic
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" crash
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK,$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "fam-pipeline-only: the pipeline-only family must be asked before the ship family"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-pipeline-only: one read by an authoring family must merge a mixed PR"
  grep -qxF 'reviewed by an authoring family (anthropic)' "$case_dir/state/task-x1.merge-authority" \
    || fail "fam-pipeline-only: the merge record must say an authoring family read the PR"
  auto_dump "$case_dir" "G2 mixed ship/pipeline, outside family burned"
  # With the pipeline-only family burned too, the ship family is the last reader left and still covers the PR.
  case_dir=$(auto_case fam-ship-last)
  auto_pipeline_author "$case_dir" claude-sonnet-5-5 anthropic
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" crash
  auto_mode "$case_dir" "$AUTO_SONNET" crash
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK,$AUTO_SONNET,$AUTO_TERRA" "$(auto_runner_models "$case_dir")" "fam-ship-last: the ship family must be asked last"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-ship-last: the ship family's read must merge a mixed PR"
  grep -qxF 'reviewed by an authoring family (openai)' "$case_dir/state/task-x1.merge-authority" \
    || fail "fam-ship-last: the merge record must name the ship family that read its own commits"
  auto_dump "$case_dir" "G2 mixed ship/pipeline, only the ship family left"
  pass "a mixed head gets one read, from outside every author family first, then outside the ship family, then an author family that also reads the other family's commits"
}

pr_merge_test_cases=(
test_merge_records_both_review_facts
test_auto_review_orders_readers_for_a_mixed_family_pr
)
pr_merge_run "$@"
