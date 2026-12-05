#!/usr/bin/env bash
# Behavior tests for the brief checks a fresh bin/fm-spawn.sh runs before any
# endpoint exists: the task Definition of Done placeholders, the DoD file line
# that may stand in for them, and the Reviewed task record line of a review
# brief. The delivery mode, promotion, and forge cases live in
# tests/fm-task-delivery.test.sh; shared fixtures are in
# tests/fm-task-delivery-helpers.sh.
set -u

# shellcheck source=tests/fm-task-delivery-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-task-delivery-helpers.sh"


# A ship or scout spawn refuses a leftover task Definition of Done placeholder,
# naming the section and the placeholder; a filled brief proceeds, and a
# "DoD file:" line naming a finished criteria file is the one escape.
test_spawn_requires_a_finished_task_definition_of_done() {
  local rec home proj fakebin out id brief
  rec=$(make_home dodgate)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  refusal="unfinished task Definition of Done"

  id=dod-ship-unfilled
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "$refusal" "an unfilled task Definition of Done was not refused"
  assert_contains "$out" "## Definition Of Done (task) still holds {DOD_CAPABILITY}" "the refusal did not name the section and placeholder"
  assert_absent "$home/state/$id.meta" "a refused spawn wrote task metadata"

  fill_dod_placeholder "$brief" '{DOD_CAPABILITY}' "The thing works."
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "### Mandatory items still holds {DOD_MANDATORY_ITEMS}" "a half-filled brief was not refused at the next placeholder"

  fill_whole_dod "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "$refusal" "a fully filled task Definition of Done was refused"
  assert_not_contains "$out" "has no ## Definition Of Done (task) section" "a brief with the section drew the missing-section warning"

  id=dod-scout-unfilled
  FM_HOME="$home" "$BRIEF" "$id" proj --scout >/dev/null 2>&1 || fail "scout brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Find the cause." "Report only."
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "## Definition Of Done (task) still holds {DOD_CAPABILITY}" "an unfilled scout Definition of Done was not refused"
  fill_whole_dod "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "$refusal" "a filled scout Definition of Done was refused"

  # Briefs scaffolded before the sections existed carry none: a fresh spawn
  # warns once, naming the section and the task, and still goes ahead.
  id=dod-legacy
  write_brief "$home" "$id" direct-PR
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "$refusal" "a brief with no task Definition of Done section was refused"
  assert_contains "$out" "warning: task $id:" "a brief with no task Definition of Done section drew no warning naming the task"
  assert_contains "$out" "has no ## Definition Of Done (task) section" "the warning did not name the missing section"
  [ "$(printf '%s\n' "$out" | grep -c 'has no ## Definition Of Done (task) section')" -eq 1 ] \
    || fail "the missing-section warning must print exactly once: $out"
  assert_present "$home/data/$id/launch-brief.md" "a brief with no task Definition of Done section did not get past the check"
  assert_not_contains "$out" "no-mistakes run cannot build its verification plan" \
    "a direct-PR brief was warned about a no-mistakes verification plan"

  id=dod-legacy-nm
  write_brief "$home" "$id" no-mistakes
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode no-mistakes --yolo off)
  assert_not_contains "$out" "$refusal" "a no-mistakes brief with no task Definition of Done section was refused"
  assert_contains "$out" "warning: task $id: $home/data/$id/brief.md has no ## Definition Of Done (task) section, so nothing grades this task; its no-mistakes run cannot build its verification plan until the section is added; spawning anyway" \
    "a no-mistakes brief with no task Definition of Done section was not warned that its run cannot build a verification plan"
  [ "$(printf '%s\n' "$out" | grep -c 'has no ## Definition Of Done (task) section')" -eq 1 ] \
    || fail "the no-mistakes missing-section warning must print exactly once: $out"
  pass "fm-spawn: a leftover task Definition of Done placeholder is refused, a filled one proceeds"
}

# The check reads the whole span from the section title to the grading line, so
# a heading inside the filled items hides nothing, and it matches a placeholder
# only where the scaffold puts it, so a finished section may quote one.
test_dod_placeholder_check_reads_the_whole_section_and_matches_scaffold_positions() {
  local rec home proj fakebin out id brief criteria refusal="unfinished task Definition of Done" quote
  rec=$(make_home dodmatch)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  quote="A brief that still holds {DOD_HARD_GATES} is refused, as is one ending {DOD_CAPABILITY}."

  id=dod-heading
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  fill_dod_placeholder "$brief" '{DOD_CAPABILITY}' "The thing works."
  fill_dod_placeholder "$brief" '{DOD_MANDATORY_ITEMS}' "## M1 The thing works
$(fm_test_dod_item C1)

## M2 It stays working
$(fm_test_dod_item C2)"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "### Supporting items still holds {DOD_SUPPORTING_ITEMS}" "a ## heading inside the mandatory items hid a later placeholder"
  fill_dod_placeholder "$brief" '{DOD_SUPPORTING_ITEMS}' "None."
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "### Hard gates still holds {DOD_HARD_GATES}" "a ## heading inside the mandatory items hid the hard gates placeholder"

  id=dod-quote
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  fill_dod_placeholder "$brief" '{DOD_CAPABILITY}' "The thing works."
  fill_dod_placeholder "$brief" '{DOD_SUPPORTING_ITEMS}' "None."
  fill_dod_placeholder "$brief" '{DOD_HARD_GATES}' "None."
  fill_dod_placeholder "$brief" '{DOD_HONESTY_RULE}' "Report only what ran."
  fill_dod_placeholder "$brief" '{DOD_MANDATORY_ITEMS}' "$(fm_test_dod_item C1 "Edge/negative=$quote")"
  fill_dod_placeholder "$brief" '{PR_SIZE_BUDGET}' 500
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "$refusal" "a finished section that quotes a placeholder mid-sentence was refused"
  assert_present "$home/data/$id/launch-brief.md" "a finished section that quotes a placeholder did not get past the check"

  id=dod-file-match
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  fill_dod_placeholder "$brief" '{PR_SIZE_BUDGET}' 500
  criteria="$home/data/$id/criteria.md"
  add_dod_file_line "$brief" "$criteria"
  printf '## M1 The thing works\n%s\n\n## M2 It stays working\n\n{DOD_HARD_GATES}\n' "$(fm_test_dod_item C1)" > "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "$criteria: ### Hard gates still holds {DOD_HARD_GATES}" "a ## heading in a DoD file hid a later placeholder"
  printf '## M1 The thing works\n%s\n' "$(fm_test_dod_item C1 "Edge/negative=$quote")" > "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "$refusal" "a DoD file that quotes a placeholder mid-sentence was refused"
  assert_present "$home/data/$id/launch-brief.md" "a DoD file that quotes a placeholder did not get past the check"
  pass "fm-spawn: the Definition of Done check reads the whole section and matches placeholders only where the scaffold puts them"
}

# A "DoD file:" line counts only inside the task section; the same line in the
# intent, in fenced text, or after the grading section is ignored.
test_dod_file_line_counts_only_inside_the_task_section() {
  local rec home proj fakebin out id brief criteria
  rec=$(make_home dodscope)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  id=dod-scope
  criteria="$home/data/$id/criteria.md"
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  printf 'Mandatory: the thing works.\n' > "$criteria"
  fill_task_subsections "$brief" $'Fix the thing.\nDoD file: '"$criteria" \
    $'Keep it small.\n```\n## Definition Of Done (task)\nDoD file: '"$criteria"$'\n```'
  printf '\nDoD file: %s\n' "$criteria" >> "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "## Definition Of Done (task) still holds {DOD_CAPABILITY}" "a DoD file line outside the task section acted as the escape"

  fill_whole_dod "$brief"
  rm -f "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "not a readable file" "a DoD file line outside the task section was read"
  assert_not_contains "$out" "unfinished task Definition of Done" "a finished section was refused"
  assert_present "$home/data/$id/launch-brief.md" "a finished section did not get past the check"
  pass "fm-spawn: a DoD file line outside the task Definition of Done section is ignored"
}

# The escape: a "DoD file:" line inside the task section naming an existing
# finished file replaces the section's own placeholders; a missing, empty, or
# unfinished file is still refused.
test_spawn_accepts_a_dod_file_that_passes_the_same_check() {
  local rec home proj fakebin out id brief criteria second events refusal="unfinished task Definition of Done"
  rec=$(make_home dodfile)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  id=dod-file
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  fill_dod_placeholder "$brief" '{PR_SIZE_BUDGET}' 500
  criteria="$home/data/$id/nope.md"
  add_dod_file_line "$brief" "$criteria"

  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "DoD file $criteria is not a readable file" "a missing DoD file was not refused"

  printf 'Criteria.\n\n{DOD_HARD_GATES}\n' > "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "$criteria: ### Hard gates still holds {DOD_HARD_GATES}" "a DoD file with a placeholder was not refused"

  : > "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "DoD file $criteria is empty" "an empty DoD file was not refused"

  fm_test_dod_item C1 > "$criteria"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "$refusal" "a finished DoD file was refused though the brief's own placeholders remain"
  assert_present "$home/data/$id/launch-brief.md" "a finished DoD file did not get past the check"

  # A malformed or second DoD file line is refused as its own guard, never as a placeholder refusal.
  events="$TMP_ROOT/dodfile-guard-events.jsonl"
  fm_test_dod_item C2 > "$home/data/$id/other.md"
  for second in "$home/data/$id/other.md" "data/$id/nope.md"; do
    case $second in /*) id=dod-file-twins ;; *) id=dod-file-relative ;; esac
    FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
    brief="$home/data/$id/brief.md"
    fill_task_subsections "$brief" "Fix the thing." "Keep it small."
    fill_dod_placeholder "$brief" '{PR_SIZE_BUDGET}' 500
    add_dod_file_line "$brief" "$second"
    add_dod_file_line "$brief" "$criteria"
    : > "$events"
    out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
    case $second in
      /*) assert_contains "$out" "conflicting DoD files: $criteria; $second; resolve the adopted source" "two DoD file lines naming different files were not refused" ;;
      *) assert_contains "$out" "invalid DoD file: $second; a DoD file requires an absolute path" "a relative DoD file line was not refused" ;;
    esac
    assert_absent "$home/data/$id/launch-brief.md" "a brief with a refused DoD file directive was launched"
    jq -e 'select(.guard == "dod-file-directive-conflict" and .decision == "deny")' "$events" >/dev/null \
      || fail "the DoD file directive refusal emitted no deny event"
    if jq -e 'select(.guard == "spawn-brief-dod-placeholders" and .decision == "deny")' "$events" >/dev/null; then
      fail "a DoD file directive refusal was attributed to the placeholder guard"
    fi
  done
  pass "fm-spawn: a DoD file line inside the task section naming a finished criteria file is the only Definition of Done escape"
}

# A brief that carries a Reviewed task record line is a review assignment. A
# fresh spawn refuses it while the line names a file that cannot be opened, is
# not an absolute path, or disagrees with a second such line, and dispatches it
# once the record opens or the line says none.
test_spawn_refuses_a_review_whose_record_cannot_be_opened() {
  local rec home proj fakebin out id brief record events
  rec=$(make_home reviewgate)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  record="$home/data/reviewed-work/brief.md"
  mkdir -p "${record%/*}"
  # tests/lib.sh sends every guard event to one shared log; this case reads its own.
  events="$TMP_ROOT/reviewgate-guard-events.jsonl"
  printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$record"

  scaffold_review() {  # <id> <review-of value>
    FM_HOME="$home" "$BRIEF" "$1" proj --scout --review-of "$2" >/dev/null 2>&1 || fail "review brief $1 should scaffold"
    fill_task_subsections "$home/data/$1/brief.md" "Have the work reviewed." "Report to firstmate."
    fill_whole_dod "$home/data/$1/brief.md"
  }

  id=review-gone
  scaffold_review "$id" reviewed-work
  rm -f "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "Reviewed task record $record is not a readable file" "a review of a deleted record was not refused"
  assert_contains "$out" "bin/fm-brief.sh <task> <repo> --review-of" "the refusal did not name the repair"
  assert_absent "$home/data/$id/launch-brief.md" "a review that could not open its record was launched"

  : > "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "Reviewed task record $record is empty" "an empty record was not refused"

  printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a review naming an openable record was refused"
  assert_grep "Reviewed task record: $record" "$home/data/$id/launch-brief.md" "the launch brief lost the record line"

  id=review-relative
  scaffold_review "$id" reviewed-work
  brief="$home/data/$id/brief.md"
  awk -v line="Reviewed task record: data/reviewed-work/brief.md" '/^Reviewed task record:/ { print line; next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "invalid Reviewed task record: data/reviewed-work/brief.md; it requires an absolute path or none" \
    "a relative record path was not refused"

  id=review-twins
  scaffold_review "$id" reviewed-work
  brief="$home/data/$id/brief.md"
  awk '/^Reviewed task record:/ && !done { print; print "Reviewed task record: none"; done = 1; next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "conflicting Reviewed task record lines; name one adopted record or none" \
    "two disagreeing record lines were not refused"

  id=review-none
  scaffold_review "$id" none
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a review of work with no task record was refused"
  assert_grep "Reviewed task record: none" "$home/data/$id/launch-brief.md" "the launch brief lost the none line"

  id=review-plain
  FM_HOME="$home" "$BRIEF" "$id" proj --scout >/dev/null 2>&1 || fail "plain scout brief should scaffold"
  fill_task_subsections "$home/data/$id/brief.md" "Find the cause." "Report only."
  fill_whole_dod "$home/data/$id/brief.md"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a brief with no record line was treated as a review"

  # The refusal is its own guard decision, and it is never attributed to the
  # placeholder guard: one event per decision, on its own id.
  [ -f "$events" ] || fail "the spawn brief guards wrote no events"
  jq -e 'select(.guard == "spawn-brief-review-record" and .decision == "deny")' "$events" >/dev/null \
    || fail "the review-record refusal emitted no deny event"
  jq -e 'select(.guard == "spawn-brief-review-record" and .decision == "allow")' "$events" >/dev/null \
    || fail "an accepted review emitted no allow event for the review-record guard"
  if jq -e 'select(.guard == "spawn-brief-dod-placeholders" and .decision == "deny")' "$events" >/dev/null; then
    fail "a review-record refusal was attributed to the placeholder guard"
  fi
  pass "fm-spawn: a review brief is refused while its record cannot be opened and dispatched once it can"
}

# A fresh ship spawn refuses a Definition Of Done whose PR size budget is left
# as the scaffold token, missing, or above the one-PR ceiling, and points the
# author at stacked slices; a stacked slice within the ceiling dispatches. Scout
# briefs carry no budget and still dispatch (test_spawn_requires_a_finished_task_definition_of_done).
test_ship_spawn_requires_a_pr_size_budget() {
  local rec home proj fakebin out id brief events
  rec=$(make_home budgetgate)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  events="$TMP_ROOT/budget-guard-events.jsonl"
  id=budget-ship
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  fill_task_subsections "$brief" "Fix the thing." "Keep it small."
  fill_whole_dod "$brief"
  set_budget() {  # <replacement lines for the budget line>
    awk -v repl="$1" '/^PR size budget:/ { if (repl != "") print repl; next } { print }' "$brief" > "$brief.new"
    mv "$brief.new" "$brief"
  }
  set_budget 'PR size budget: {PR_SIZE_BUDGET} changed lines'
  : > "$events"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "PR size budget still holds {PR_SIZE_BUDGET}" "a leftover budget token was not reported"
  assert_contains "$out" "error: repair: a ship's ## Definition Of Done (task) declares one unfenced line 'PR size budget: <N> changed lines' with N at most 3000" "the refusal named no budget repair"
  assert_absent "$home/state/$id.meta" "a spawn with no budget wrote task metadata"
  jq -e 'select(.guard == "spawn-brief-pr-size-budget" and .decision == "deny")' "$events" >/dev/null \
    || fail "the budget refusal emitted no deny event"
  if jq -e 'select(.guard == "spawn-brief-dod-placeholders" and .decision == "deny")' "$events" >/dev/null; then
    fail "a budget refusal was attributed to the placeholder guard"
  fi

  set_budget ''
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "PR size budget: none declared in ## Definition Of Done (task)" "a brief with no budget line was not refused"
  assert_absent "$home/state/$id.meta" "a spawn with no budget line wrote task metadata"

  awk '{ print } $0 == "## Definition Of Done (task)" { print "PR size budget: 3001 changed lines" }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "PR size budget: 3001 changed lines exceeds the 3000-line ceiling for one PR; split the work into stacked slices" "an over-ceiling budget was not refused toward stacked slices"
  assert_absent "$home/state/$id.meta" "an over-ceiling spawn wrote task metadata"

  awk '/^PR size budget: 3001/ { print "Stacked slice: 2/3"; print "PR size budget: 3000 changed lines"; next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  : > "$events"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "PR size budget" "a stacked slice at the ceiling was refused"
  assert_present "$home/data/$id/launch-brief.md" "a stacked slice at the ceiling did not launch"
  jq -e 'select(.guard == "spawn-brief-pr-size-budget" and .decision == "allow")' "$events" >/dev/null \
    || fail "an accepted budget emitted no allow event"
  pass "fm-spawn: a ship needs a PR size budget within the ceiling, or a stacked slice within it"
}

test_spawn_requires_a_finished_task_definition_of_done
test_dod_placeholder_check_reads_the_whole_section_and_matches_scaffold_positions
test_dod_file_line_counts_only_inside_the_task_section
test_spawn_accepts_a_dod_file_that_passes_the_same_check
test_spawn_refuses_a_review_whose_record_cannot_be_opened
test_ship_spawn_requires_a_pr_size_budget

echo "# all fm-task-delivery-dod tests passed"
