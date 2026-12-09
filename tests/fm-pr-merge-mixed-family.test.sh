#!/usr/bin/env bash
# The merge gate's mixed-family rule end to end: which author-family reads
# verify accepts, including after an exact-head FAIL, the facts
# bin/fm-pr-merge.sh writes into its merge-authority record, and the order in
# which bin/fm-pr-auto-review.py asks readers for a PR two or more known model
# families built. The other coverage scenarios, including the single-family
# control, stay in tests/fm-pr-merge.test.sh's test_derived_author_coverage,
# and docs/configuration.md "Mixed-family PRs" owns the harm-model
# reassessment. Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

pipeline_authors() {  # <case_dir> <pr-url> <agent:model:provider>...: one no-mistakes run on the PR with these writers; empty fields are NULL, agents have no colon
  python3 -c 'import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("run", "repo", "fm/fixture", sys.argv[2]))
for spec in sys.argv[3:]:
    db.execute("INSERT INTO agent_invocations VALUES (?, ?, ?, ?)", ("run", *(field or None for field in spec.split(":"))))
db.commit()' "$1/user-home/.no-mistakes/state.sqlite" "$2" "${@:3}"
}

test_review_record_counts_an_author_family_only_for_a_whole_pr_read() {
  local case_dir head url out rc=0
  local groups='{"ship":["gpt-5.1-codex"],"no-mistakes:anthropic":["claude-sonnet-5-5"],"no-mistakes:google":["gemini-3-pro"]}'
  url=https://github.com/example/repo/pull/9
  # Three known families: an OpenAI ship worker, and Claude and Gemini pipeline agents.
  case_dir=$(make_case three-family-reads)
  rm "$case_dir/fakebin/git"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pipeline_authors "$case_dir" "$url" claude:claude-sonnet-5-5:anthropic agy:gemini-3-pro:google
  # Harmful: OpenAI read its own group and the Claude group but not the Gemini group, which DeepSeek read.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["ship","no-mistakes:anthropic"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the partial OpenAI read'
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["no-mistakes:google"]' \
    --reader-model deepseek-v4 >/dev/null || fail 'record the DeepSeek read of the Gemini group'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a same-family read of part of a three-family PR must not cover its own family: $out"
  "$JQ_BIN" -e '.error.message | contains("uncovered commit group ship, family openai")' <<<"$out" >/dev/null \
    || fail "the refusal must name the OpenAI family that only its own partial read covered: $out"
  # Legitimate: the same family then reads the whole PR, which covers its own commits and says so.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the whole-PR OpenAI read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "a whole-PR read by an author family must cover a mixed PR: $out"
  "$JQ_BIN" -e '.ok == true and .facts == ["reviewed by an authoring family (openai)"]' <<<"$out" >/dev/null \
    || fail "the whole-PR author-family read must print the authoring-family fact: $out"
  pass "an author family covers its own commits on a mixed PR only through a whole-PR read, which prints the fact"
}

test_review_record_typed_family_never_makes_a_pr_mixed() {
  local case_dir head url out rc=0
  local groups='{"ship":["claude-opus-5-5","gpt-5.1-codex"]}'
  url=https://github.com/example/repo/pull/9
  # One derived family (an Anthropic ship worker, no pipeline run) and a typed extra OpenAI author.
  case_dir=$(make_case typed-extra-family)
  rm "$case_dir/fakebin/git"
  sed -i.bak 's/^model=.*/model=claude-opus-5-5/' "$case_dir/state/task-x1.meta"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  # Harmful: an Anthropic read of the whole PR declaring the typed OpenAI author; the typed family must not make the PR mixed.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model claude-opus-5-5 >/dev/null || fail 'record the whole-PR Anthropic read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a typed extra family must not let the only derived family cover itself: $out"
  "$JQ_BIN" -e '.error.message | contains("uncovered commit group ship, family anthropic")' <<<"$out" >/dev/null \
    || fail "the refusal must name the Anthropic family its own read left owed: $out"
  # Legitimate: an OpenAI whole-PR read covers the Anthropic family, and the Anthropic read covers the typed OpenAI one.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the whole-PR OpenAI read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "reads of each family by the other must cover the PR: $out"
  "$JQ_BIN" -e '.ok == true and ((.facts // []) | map(select(startswith("reviewed by an authoring family"))) == [])' <<<"$out" >/dev/null \
    || fail "outside reads of each family need no authoring-family fact: $out"
  pass "a typed extra author family never makes a PR mixed, so the only derived family cannot cover itself"
}

test_review_record_fail_clears_by_a_later_whole_pr_author_family_read() {
  local case_dir head url out rc=0
  local groups='{"ship":["gpt-5.1-codex"],"no-mistakes:anthropic":["claude-sonnet-5-5"]}'
  url=https://github.com/example/repo/pull/9
  # Two known families: an OpenAI ship worker and a Claude pipeline agent.
  case_dir=$(make_case fail-then-author-read)
  rm "$case_dir/fakebin/git"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pipeline_authors "$case_dir" "$url" claude:claude-sonnet-5-5:anthropic
  # Control: a whole-PR Claude PASS appended before an exact-head FAIL of the whole PR does not clear it.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' >/dev/null \
    || fail 'record the whole-PR Claude read before the FAIL'
  record_review "$case_dir" "$url" "$head" --verdict FAIL --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gemini-3-pro >/dev/null || fail 'record the whole-PR FAIL'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a PASS appended before the FAIL must not clear it: $out"
  "$JQ_BIN" -e '.error.message | contains("verdict is FAIL at live head") and contains("no later exact-head PASS covers group")' <<<"$out" >/dev/null \
    || fail "the refusal must name the standing FAIL: $out"
  # Control: after the FAIL, Gemini rereads the OpenAI group and Claude rereads only its own group, part of the PR.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["ship"]' \
    --reader-model gemini-3-pro >/dev/null || fail 'record the later Gemini read of the OpenAI group'
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["no-mistakes:anthropic"]' >/dev/null \
    || fail 'record the later Claude read of its own group'
  rc=0
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a later author-family read of part of the PR must not clear the FAIL: $out"
  "$JQ_BIN" -e '.error.message | contains("no later exact-head PASS covers group no-mistakes:anthropic, family anthropic, that this FAIL read")' <<<"$out" >/dev/null \
    || fail "the refusal must name the Claude family its own partial read left owed: $out"
  "$JQ_BIN" -e '.error.message | contains("a reader of that family whose PASS read the whole PR")' <<<"$out" >/dev/null \
    || fail "the refusal must offer the whole-PR author-family read: $out"
  # Legitimate: a later whole-PR Claude PASS clears the FAIL and says an authoring family covered itself.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' >/dev/null \
    || fail 'record the later whole-PR Claude read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "a later whole-PR author-family PASS must clear the FAIL on a mixed PR: $out"
  "$JQ_BIN" -e '.ok == true and .facts == ["reviewed by an authoring family (anthropic)"]' <<<"$out" >/dev/null \
    || fail "the cleared FAIL must print the authoring-family fact: $out"
  pass "on a mixed PR a later whole-PR author-family PASS clears an exact-head FAIL; an earlier or partial one does not"
}

test_merge_records_both_review_facts() {
  local case_dir head url rc=0
  case_dir=$(make_case both-review-facts)
  rm "$case_dir/fakebin/git"
  : > "$case_dir/explicit-review"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  url=https://github.com/example/repo/pull/9
  # An OpenAI ship worker and one pipeline run: its Claude agent wrote fixes, and its other agent recorded no model.
  pipeline_authors "$case_dir" "$url" claude:claude-sonnet-5-5:anthropic omp::
  add_gh_mocks "$case_dir" "$head"
  # One whole-PR Claude read covers its own pipeline family and is the sole outside-ship read of the unrecorded one.
  record_review "$case_dir" "$url" "$head" \
    --author-groups '{"ship":["gpt-5.1-codex"],"no-mistakes:anthropic":["claude-sonnet-5-5"],"no-mistakes:unknown":["unknown"]}' >/dev/null \
    || fail 'record the whole-PR Claude read'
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
  # A served-model switch from an outside-family request to an author-family model must not bypass an untried preferred reader.
  case_dir=$(auto_case fam-switched-bypass)
  auto_pipeline_author "$case_dir" claude-sonnet-5-5 anthropic
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" switched
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK,$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "fam-switched-bypass: switched ship-family PASS must burn the request and ask the untried pipeline-only reader"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-switched-bypass: the pipeline-only reader's PASS must merge the mixed PR"
  grep -qxF 'reviewed by an authoring family (anthropic)' "$case_dir/state/task-x1.merge-authority" \
    || fail "fam-switched-bypass: the recorded merge must come from anthropic, not the switched openai reader"
  pass "a mixed head gets one read, from outside every author family first, then outside the ship family, then an author family that also reads the other family's commits"
}

test_auto_review_recovers_a_partly_covered_mixed_family_pr() {
  local case_dir head base out
  # OpenAI ship worker, Anthropic pipeline fixes, and an earlier Anthropic PASS that read only the ship group:
  # only the Anthropic pipeline group is owed, and a whole-PR Anthropic read would now cover it.
  case_dir=$(auto_case fam-partial)
  auto_pipeline_author "$case_dir" claude-sonnet-5-5 anthropic
  head=$(auto_sha "$case_dir" h1)
  base=$("$JQ_BIN" -r .baseRefOid "$case_dir/github-view.json")
  printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - routine\nVERDICT: PASS\n' \
    "$head" > "$case_dir/external.md"
  review_record_command "$case_dir" review --pr "$AUTO_URL" --head "$head" --verdict PASS --reader-model claude-opus-5-5 \
    --author-groups '{"ship":["gpt-5.1-codex"]}' --covered-groups '["ship"]' --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --dod-grades-verified --skill-receipt-sha256 "1111111111111111111111111111111111111111111111111111111111111111" --report "$case_dir/external.md" >/dev/null || fail "fam-partial: the ship-only Anthropic PASS was not recorded"
  out=$(review_record_command "$case_dir" plan --pr "$AUTO_URL" --head "$head" --task task-x1 --base "$base") || fail "fam-partial: plan failed: $out"
  "$JQ_BIN" -e '[.uncovered[] | {group, families, known_reader_outside}]
    == [{"group":"no-mistakes:anthropic","families":["anthropic"],"known_reader_outside":{"anthropic":[]}}]' <<<"$out" >/dev/null \
    || fail "fam-partial: the record owner must say any known family's whole-PR read covers the owed Anthropic group: $out"
  # The outside family is burned first; the Anthropic model is then asked before the OpenAI ship family, never skipped.
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" crash
  auto_mode "$case_dir" "$AUTO_TERRA" crash
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK,$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "fam-partial: the Anthropic model must be asked once the outside family is burned"
  expect_code 0 "$(auto_notes "$case_dir" 'held: no eligible reader')" "fam-partial: an untried model that would cover the owed group is eligible"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-partial: the Anthropic whole-PR read must merge the partly covered mixed PR"
  grep -qxF 'reviewed by an authoring family (anthropic)' "$case_dir/state/task-x1.merge-authority" \
    || fail "fam-partial: the merge record must say an authoring family read its own commits"
  auto_dump "$case_dir" "G2 mixed ship/pipeline, ship already read by Anthropic"
  pass "a partly covered mixed head asks the author-family model the record owner says would cover the owed group"
}

pr_merge_test_cases=(
test_review_record_counts_an_author_family_only_for_a_whole_pr_read
test_review_record_typed_family_never_makes_a_pr_mixed
test_review_record_fail_clears_by_a_later_whole_pr_author_family_read
test_merge_records_both_review_facts
test_auto_review_orders_readers_for_a_mixed_family_pr
test_auto_review_recovers_a_partly_covered_mixed_family_pr
)
pr_merge_run "$@"
