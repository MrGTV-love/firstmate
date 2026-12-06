#!/usr/bin/env bash
# Behavior tests for the task Definition Of Done contract and its record
# handoff: the mandatory-item and tiered criteria shapes bin/fm-dod-lib.sh
# accepts, the DoD file directives it refuses rather than guesses, the record
# the verification plan names, and the Reviewed task record line that
# bin/fm-brief.sh --review-of writes and a reviewer is sent to.
# The ship-done gate and dispatch verdict cases live in tests/fm-dod-lib.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-contract)

# The mandatory-items contract is mechanical: at least one uniquely identified
# item with every field of the --shape item nonempty and a known Authority.
# Arbitrary text is not criteria, and semantic adequacy is still the grader's job.
test_mandatory_items_require_the_objective_contract() {
  local brief="$TMP_ROOT/criteria-contract.md" criteria_file="$TMP_ROOT/criteria-contract.txt" out rc valid case_text
  local authority_field no_item fenced_verify shape_rule alternate_order
  valid=$(fm_test_dod_item C1) || fail 'the item shape could not be read'
  alternate_order='C2 Source: The request.
Expected: A current report.
Edge/negative: Missing reports fail.
Evidence place: The report.
Authority: grader
Verify: Inspect the recorded result.'
  shape_rule=$(fm_dod_item_shape rule) || fail 'the scaffold rule could not be read'
  authority_field=$(bash "$ROOT/bin/fm-dod-lib.sh" --shape | sed -n 's/^authority_field=//p')
  no_item="no mandatory item in the shape $(bash "$ROOT/bin/fm-dod-lib.sh" --shape | sed -n 's/^item=//p')"
  mkdir -p "$TMP_ROOT"

  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
banana
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'arbitrary inline text was accepted as criteria'
  assert_contains "$out" "$no_item" \
    'arbitrary inline text did not name the missing item shape'
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'arbitrary inline text passed the dispatch verdict'

  cat > "$brief" <<'EOF'
## Definition Of Done (task)
### Mandatory items
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'an empty inline mandatory-items section was accepted'
  assert_contains "$out" "$no_item" \
    'an empty inline section did not name the missing item shape'

  for case_text in \
    'banana' \
    "$(fm_test_dod_item C1 "-$authority_field")" \
    "$(fm_test_dod_item C1 "$authority_field=captain")" \
    "$valid
$(fm_test_dod_item C1)"; do
    printf '%s\n' "$case_text" > "$criteria_file"
    cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $criteria_file
## How You're Graded
EOF
    out=$(fm_brief_task_dod_problem "$brief"); rc=$?
    [ "$rc" -eq 0 ] || fail "an invalid external criteria set was accepted: $case_text"
    out=$(fm_brief_dispatch_problems "$brief"); rc=$?
    [ "$rc" -eq 0 ] || fail "an invalid external criteria set passed the dispatch verdict: $case_text"
  done

  printf '%s\n' "$valid" > "$criteria_file"
  cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $criteria_file
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a structured external criteria set was refused: $out"

  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$shape_rule
$valid
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a structured inline criteria set was refused: $out"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a structured inline criteria set failed the dispatch verdict: $out"

  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$alternate_order
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "valid legacy field order was rejected: $out"

  cat > "$brief" <<'EOF'
## Definition Of Done (task)
### Mandatory items
C1 Source: The request.
Expected: A current report.
Verify: Inspect the recorded result.
  - Example: the release note prints *(mandatory)*.
  ```text
  - Example Source: a cited sample, not another criterion.
  bad id Source: scope. Expected: preserve data. Verify: check. Edge/negative: fail. Evidence place: output. Authority: grader
  ```
The report contains Source: pipeline, Expected: green, Verify: final head.
Edge/negative: Missing reports fail.
Evidence place: The report.
Authority: grader
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "multiline verification prose with fenced item-shaped examples was mistaken for an item: $out"
  out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'ordinary multiline verification prose prevented plan construction'

  # Indentation never hides a sibling item, so the item above it stays incomplete.
  cat > "$brief" <<'EOF'
## Definition Of Done (task)
### Mandatory items
C1 Source: a Expected: b
 C2 Source: q Expected: r
 Verify: c Edge/negative: d Evidence place: e Authority: grader
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'an indented item header was folded into the item above it'
  assert_contains "$out" 'mandatory item C1 is missing Verify' \
    'an indented item header did not start its own item'
  bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" >/dev/null 2>&1 \
    && fail 'a plan was built when an indented item header hid an incomplete item'

  # Prose naming the lead field with a malformed id never fills an empty field.
  cat > "$brief" <<'EOF'
## Definition Of Done (task)
### Mandatory items
C1 Source: a Expected: b Verify:
see the Source: docs for this
Edge/negative: d Evidence place: e Authority: grader
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'lead-field prose filled an empty Verify'
  assert_contains "$out" 'mandatory item C1 has an empty Verify' \
    'lead-field prose was read into the empty field'
  bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" >/dev/null 2>&1 \
    && fail 'a plan was built when lead-field prose filled an empty Verify'

  # A supporting bullet that names the lead field without a valid id is ignored.
  cat > "$brief" <<'EOF'
## Definition Of Done (task)
### Mandatory items
- C1 Source: the ask. Expected: x. Verify: y. Edge/negative: z. Evidence place: out. Authority: grader
- Context: see the Source: README for background
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a supporting bullet naming the lead field refused a valid contract: $out"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a supporting bullet naming the lead field failed the dispatch verdict: $out"

  # Fenced examples are not criteria, and a fenced field label inside a real
  # Verify value is not a new criterion.
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
\`\`\`text
$valid
\`\`\`
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'a fenced-only example satisfied mandatory items'
  assert_contains "$out" "$no_item" \
    'fenced-only criteria did not name the missing item shape'

  fenced_verify=$(fm_test_dod_item C1 'Verify=run the command') || fail 'the item shape could not be read'
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
${fenced_verify%%' Verify: run the command.'*} Verify: run the command
\`\`\`text
Expected: this fenced line is not a field
\`\`\`
${fenced_verify#*' Verify: run the command. '}
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a fenced line inside Verify was treated as criteria: $out"

  # Prose after the last item is not part of its Authority value.
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$valid
These items are graded by an independent reader.
## How You're Graded
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "trailing prose was read into the last item's Authority: $out"

  # Present-but-empty inline DoD is not the intentional legacy absence.
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
Fix the thing.
## Firstmate spec
Keep it small.
## Definition Of Done (task)
## How You're Graded
EOF
  if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail 'an empty inline Definition Of Done emitted a verification plan'
  fi
  assert_contains "$out" 'verification plan refuses the task Definition Of Done' \
    'empty inline DoD refusal was not actionable'
  pass 'mandatory items require unique ids, every --shape field nonempty, and a known Authority; fences and empty sections are refused'
}

# Exercise the actual defining skill's tiered, multi-group output rather than a
# fixture derived from Firstmate's own legacy --shape producer.
write_canonical_contract() {  # <path>
  cat > "$1" <<'EOF'
## Definition Of Done

### User Outcome Achieved

- **U1** The command reports a successful result.
  *(mandatory)*
  - Basis: The request requires the result.
  - Expected: The command prints READY.
  - Verify: Run the command and inspect the output.
    - **Setup:** Create the input.
    - **Run:** Execute the command.
    ```text
    - **FAKE** A fenced example is not a criterion. *(mandatory)*
    ```
  - Edge/negative: ERROR does not pass.
  - Evidence: first result record.
  - Authority: grader

### Further outcome

- **S1** Supporting output is readable. *(supporting)*
  - Basis: The request values readability.
  - Expected: Output is legible.
  - Verify: Inspect the output.
  - Edge/negative: Unreadable output is not complete.
  - Evidence: supporting record.
  - Authority: agent

### Verification Complete

- **V1** Required results are current. *(mandatory)*
  - Basis: Current evidence is necessary.
  - Expected: U1 has a current disposition.
  - Verify: Inspect the result record for the reviewed revision.
  - Edge/negative: Missing results are unverified.
  - Evidence: later result record.
  - Authority: gate

## How You're Graded
All mandatory items must pass, and S1 cannot offset a failure.

## Contract Review
- Revision: fixture-r1
- Exit and basis: hypothetical fixture only, not a real review.
EOF
}

test_canonical_contract_reaches_plan_with_grading() {
  local criteria="$TMP_ROOT/canonical-contract.md" brief="$TMP_ROOT/canonical-brief.md" plan out rc id variant
  write_canonical_contract "$criteria"
  cat > "$brief" <<EOF
# Task
## Firstmate spec
Deliver the result.
### Out of scope
None.
## Definition Of Done (task)
DoD file: $criteria
## How You're Graded
The task brief says U1 may fail and the task can still pass.
EOF
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a canonical contract failed dispatch validation: $out"
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a canonical contract failed the completion check: $out"
  plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'the real plan interface refused a canonical contract'
  assert_contains "$plan" "$brief" 'plan lost the task brief identity'
  assert_contains "$plan" "$criteria" 'plan lost the external contract identity'
  assert_contains "$plan" '**U1**' 'plan lost the first mandatory item'
  assert_contains "$plan" '**S1**' 'plan lost the supporting item'
  assert_contains "$plan" '**V1**' 'plan lost the later mandatory group'
  assert_contains "$plan" 'S1 cannot offset a failure.' 'plan lost the contract grading'
  assert_contains "$plan" 'The task brief says U1 may fail and the task can still pass.' 'plan lost the conflicting brief grading'
  assert_contains "$plan" 'resolve conflicting sources or grading with the task owner' 'plan did not route conflicting grading'
  assert_contains "$plan" '## Task brief grading' 'plan did not distinguish grading sources'

  # Canonical IDs are unique labels, not the legacy parser's restricted token.
  for id in '1.1' 'release/readiness' 'Release readiness'; do
    variant="$TMP_ROOT/canonical-other-id.md"
    awk -v replacement="**$id**" '{ sub(/\*\*V1\*\*/, replacement); print }' "$criteria" > "$variant"
    printf '## Definition Of Done (task)\nDoD file: %s\n## How You\047re Graded\nAll mandatory items pass.\n' "$variant" > "$brief"
    plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
      || fail "a unique canonical id was rejected: $id"
    assert_contains "$plan" "**$id**" "plan lost canonical id $id"
  done

  {
    printf '# Task\n## Firstmate spec\nDeliver the result.\n### Out of scope\nNone.\n## Definition Of Done (task)\n'
    awk '/^## Definition Of Done$/ { next } /^## How You\047re Graded$/ { exit } { print }' "$criteria"
    printf '## How You\047re Graded\nInline task grading must survive.\n'
  } > "$brief"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "an inline canonical contract failed dispatch validation: $out"
  plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'the real plan interface refused an inline canonical contract'
  assert_contains "$plan" '**V1**' 'inline plan lost the later mandatory group'
  assert_contains "$plan" 'Inline task grading must survive.' 'inline plan lost task grading'
  pass 'canonical external and inline contracts retain tiers, groups, source and grading'
}

test_canonical_contract_refuses_incomplete_or_ambiguous_items() {
  local good="$TMP_ROOT/canonical-good.md" criteria="$TMP_ROOT/canonical-variant.md"
  local brief="$TMP_ROOT/canonical-invalid-brief.md" out variant field mode rc
  write_canonical_contract "$good"
  cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $criteria
## How You're Graded
All mandatory items must pass.
EOF
  for variant in missing-later missing-support duplicate-id invalid-id missing-id-criterion wrapped-missing-id missing-tier ambiguous-tier invalid-authority supporting-only; do
    case "$variant" in
      missing-later) sed '/  - Evidence: later result record\./d' "$good" > "$criteria" ;;
      missing-support) sed '/  - Evidence: supporting record\./d' "$good" > "$criteria" ;;
      duplicate-id) sed 's/\*\*S1\*\*/**U1**/' "$good" > "$criteria" ;;
      invalid-id) sed 's/\*\*V1\*\*/****/' "$good" > "$criteria" ;;
      missing-id-criterion) awk '/^### Verification Complete$/ { print; print "- M2 Required checks run. *(mandatory)*"; next } { print }' "$good" > "$criteria" ;;
      wrapped-missing-id) awk '/^### Verification Complete$/ { print; print "- M2 Required checks run."; print "  *(mandatory)*"; next } { print }' "$good" > "$criteria" ;;
      missing-tier) sed 's/(mandatory)/(unknown)/g' "$good" > "$criteria" ;;
      ambiguous-tier) sed 's/(mandatory)/(mandatory) *(supporting)*/g' "$good" > "$criteria" ;;
      invalid-authority) sed 's/Authority: gate/Authority: unknown/' "$good" > "$criteria" ;;
      supporting-only) sed 's/(mandatory)/(supporting)/g' "$good" > "$criteria" ;;
    esac
    if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
      fail "canonical $variant unexpectedly produced a plan"
    fi
    assert_contains "$out" 'verification plan refuses' "canonical $variant did not identify the refusal"
  done
  for field in Basis Expected Verify Edge/negative Evidence Authority; do
    for mode in missing empty; do
      awk -v wanted="$field" -v mode="$mode" '
        /^- \*\*V1\*\*/ { item = 1 }
        item && index($0, "  - " wanted ":") == 1 {
          if (mode == "missing") next
          sub(/:.*/, ":")
        }
        { print }
      ' "$good" > "$criteria"
      if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
        fail "canonical later item with $mode $field unexpectedly produced a plan"
      fi
      assert_contains "$out" "$field" "canonical $mode field refusal did not identify $field"
      out=$(fm_brief_dispatch_problems "$brief"); rc=$?
      [ "$rc" -eq 0 ] || fail "canonical $mode $field passed dispatch validation"
      out=$(fm_brief_task_dod_problem "$brief"); rc=$?
      [ "$rc" -eq 0 ] || fail "canonical $mode $field passed the completion check"
    done
  done
  pass 'canonical malformed items, duplicate ids and ambiguous tiers are refused'
}

test_conflicting_contract_directives_are_not_guessed() {
  local brief="$TMP_ROOT/conflicting-contracts.md" first="$TMP_ROOT/first-criteria.md"
  local second="$TMP_ROOT/second-criteria.md" third="$TMP_ROOT/third-criteria.md" item out rc
  item=$(fm_test_dod_item M1) || fail 'the item shape could not be read'
  printf '%s\n' "$item" > "$first"
  printf '%s\n' "$item" > "$second"
  printf '%s\n' "$item" > "$third"
  cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $first
DoD file: $second
DoD file: $third
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'conflicting contract directives passed dispatch validation'
  assert_contains "$out" "$first" 'dispatch did not identify the first contract'
  assert_contains "$out" "$second" 'dispatch did not identify the second contract'
  assert_contains "$out" "$third" 'dispatch did not identify the third contract'
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'conflicting contract directives passed the completion check'
  if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail 'conflicting contract directives silently produced a plan'
  fi
  assert_contains "$out" "$first" 'plan refusal did not identify the first contract'
  assert_contains "$out" "$second" 'plan refusal did not identify the second contract'
  assert_contains "$out" "$third" 'plan refusal did not identify the third contract'

  cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $first
DoD file: relative-contract.md
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'a malformed second contract reference passed dispatch validation'
  assert_contains "$out" 'relative-contract.md' 'dispatch did not identify the malformed reference'
  if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail 'a malformed second contract reference silently produced a plan'
  fi
  assert_contains "$out" 'relative-contract.md' 'plan did not identify the malformed reference'

  mkdir -p "$TMP_ROOT/failing-awk"
  printf '#!/bin/sh\nexit 37\n' > "$TMP_ROOT/failing-awk/awk"
  chmod +x "$TMP_ROOT/failing-awk/awk"
  out=$(PATH="$TMP_ROOT/failing-awk:$PATH" bash -c '. "$1"; fm_brief_task_dod_file_problem "$2"' \
    bash "$ROOT/bin/fm-dod-lib.sh" "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail 'a failed reference reader was treated as an unambiguous contract'
  assert_contains "$out" 'unable to inspect DoD file references' 'reference reader failure was not reported'
  pass 'conflicting, malformed or unreadable contract references require resolution'
}

test_legacy_supporting_prose_remains_valid() {
  local brief="$TMP_ROOT/legacy-supporting-prose.md" criteria="$TMP_ROOT/legacy-supporting-file.md" item out rc
  item=$(fm_test_dod_item M1) || fail 'the item shape could not be read'
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Supporting items
- **Documentation quality** helps a maintainer understand the result. *(supporting)*
  - Verify: A reviewer can navigate the result.
### Mandatory items
$item
### Hard gates
- **Credentials:** Do not disclose secrets.
  - Verify: Inspect output for sensitive material.
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(fm_brief_task_dod_problem "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "legacy supporting prose was mistaken for a canonical item: $out"
  out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'legacy supporting prose prevented plan construction'
  assert_contains "$out" '**Documentation quality**' 'legacy supporting prose was lost'

  cat > "$criteria" <<EOF
$item
### Supporting items
- **Documentation quality** remains useful. *(supporting)*
  - Verify: A reviewer can navigate the result.
### Hard gates
- **Credentials:** Do not disclose secrets.
  - Verify: Inspect output for sensitive material.
EOF
  cat > "$brief" <<EOF
## Definition Of Done (task)
DoD file: $criteria
## How You're Graded
Mandatory items pass or fail.
EOF
  out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'criteria-only legacy file with supporting prose was refused'
  assert_contains "$out" '**Documentation quality**' 'legacy external supporting prose was lost'

  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$item
- **M2** The other required result is present. *(mandatory)*
## How You're Graded
Mandatory items pass or fail.
EOF
  if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail 'mixed legacy and canonical mandatory items unexpectedly produced a plan'
  fi
  assert_contains "$out" 'cannot be mixed' 'mixed mandatory items did not identify the incompatible formats'

  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$item
### Verification Complete
- M2 Required checks run.
  *(mandatory)*
## How You're Graded
Mandatory items pass or fail.
EOF
  if out=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail 'a wrapped malformed mandatory item outside the legacy group was ignored'
  fi
  pass 'legacy supporting prose remains valid while mixed mandatory formats are refused'
}

test_relative_brief_source_is_resolvable_from_a_different_directory() {
  local dir="$TMP_ROOT/source directory" brief item plan locator
  mkdir -p "$dir"
  brief="$dir/brief file.md"
  item=$(fm_test_dod_item M1) || fail 'the item shape could not be read'
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$item
## How You're Graded
Mandatory items pass or fail.
EOF
  plan=$(cd "$TMP_ROOT" && bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan 'source directory/brief file.md') \
    || fail 'plan construction failed for a relative brief path'
  locator=$(printf '%s\n' "$plan" | awk '/^Source task brief: / { sub(/^Source task brief: /, ""); print; exit }')
  case "$locator" in /*) ;; *) fail "plan recorded a non-absolute source: $locator" ;; esac
  (cd / && [ -r "$locator" ] && [ "$locator" -ef "$brief" ]) \
    || fail "plan source is not the original brief from another directory: $locator"
  pass 'relative brief inputs yield an absolute, independently resolvable source'
}

test_canonical_contract_reaches_plan_with_grading
test_canonical_contract_refuses_incomplete_or_ambiguous_items
test_conflicting_contract_directives_are_not_guessed
test_legacy_supporting_prose_remains_valid
test_relative_brief_source_is_resolvable_from_a_different_directory
test_mandatory_items_require_the_objective_contract

# A brief that assigns an independent review records the reviewed work's record
# on one line under ## Firstmate spec: the absolute path of the named task's
# brief, or none. The task's brief must exist when the scaffold runs, a charter
# is not a review, and a brief scaffolded without the flag carries no line.
test_review_of_records_the_record_path() {
  local home out rc brief reviewed record count id
  home="$TMP_ROOT/review-of-home"
  mkdir -p "$home/data"
  reviewed="$home/data/reviewed-work"
  mkdir -p "$reviewed"
  printf 'Reviewed work.\n' > "$reviewed/brief.md"
  record="$reviewed/brief.md"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-scout some-proj --scout --review-of reviewed-work >/dev/null 2>&1 \
    || fail "scout --review-of should scaffold"
  brief="$home/data/review-scout/brief.md"
  assert_grep "Reviewed task record: $record" "$brief" \
    "the review brief did not record the reviewed task's brief by absolute path"
  count=$(fm_brief_heading_parse "$brief" "## Firstmate spec" unfenced-body "### Out of scope" | grep -c '^Reviewed task record:') || count=0
  [ "$count" -eq 1 ] || fail "the spec of the review brief holds $count Reviewed task record lines, not one"
  assert_grep "{FIRSTMATE_SPEC}" "$brief" "the record line replaced the Firstmate spec placeholder"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-none some-proj --scout --review-of=none >/dev/null 2>&1 \
    || fail "scout --review-of=none should scaffold"
  assert_grep "Reviewed task record: none" "$home/data/review-none/brief.md" \
    "a review of work with no task record did not say so"

  # A review delivers a report, not a PR, so it is not a ship task.
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-ship some-proj --mode direct-PR --review-of reviewed-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a ship brief should refuse --review-of"
  assert_contains "$out" "applies only to scout briefs" "the ship --review-of refusal did not say which kind of brief carries one"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-plain some-proj --scout >/dev/null 2>&1
  assert_no_grep "Reviewed task record:" "$home/data/review-plain/brief.md" \
    "a brief scaffolded without --review-of carries a record line"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-missing some-proj --scout --review-of no-such-task 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a task without a brief should be refused"
  assert_contains "$out" "brief for task no-such-task" "the missing-brief refusal did not name the task"
  mkdir -p "$home/data/empty-work"
  : > "$home/data/empty-work/brief.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-empty some-proj --scout --review-of empty-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a task with an empty brief should be refused"
  assert_contains "$out" "brief for task empty-work is empty" "the empty-brief refusal did not name the task"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-slash some-proj --scout --review-of '../elsewhere' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a value that is not a task id should be refused"
  out=$(FM_HOME="$home" FM_SECONDMATE_CHARTER=charter "$ROOT/bin/fm-brief.sh" review-charter --secondmate --no-projects --review-of reviewed-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate charter should refuse --review-of"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-blank some-proj --scout --review-of '' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an empty --review-of value should be refused"
  for id in review-missing review-empty review-slash review-charter review-blank review-ship; do
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused --review-of scaffold wrote $id"
  done
  pass "fm-brief.sh: --review-of records the reviewed record's absolute path or none, and is refused where it cannot"
}

test_review_of_records_the_record_path

# An independent review reader is told where the official contract record lives,
# to grade against it rather than a snapshot, how the assignment hands it over,
# and to leave the outcome ungraded when the assignment hands over nothing.
test_worker_role_sends_a_reviewer_to_the_official_record() {
  local role_file
  role_file="$TMP_ROOT/worker-role-record.txt"
  fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$ROOT" >"$role_file" \
    || fail "worker role render failed"
  assert_grep "official record of a task's adopted Definition Of Done and grading" "$role_file" \
    "worker role did not name the official contract record"
  assert_grep "\`data/<task-id>/brief.md\`" "$role_file" \
    "worker role did not say where the official record is stored"
  assert_grep 'where it differs from that record, the record governs and the difference is reported' "$role_file" \
    "worker role let a snapshot outrank the record"
  assert_grep 'An independent review begins by opening the record of the adopted Definition Of Done and grading' "$role_file" \
    "worker role did not put opening the record first"
  assert_grep "it names the path of that record (for a task, its durable brief, including any \`DoD file:\` it names; any other path is a copy)" "$role_file" \
    "worker role did not say how a reviewer obtains the record, or trusted a copy as the record"
  assert_grep 'or it states that the work has no task record' "$role_file" \
    "worker role stopped a review of work that has no task record, or let silence pass for it"
  assert_grep "and carries the criteria in its own \`## Definition Of Done (task)\` and \`## How You're Graded\` sections" "$role_file" \
    "worker role let a review brief's own sections stand in for a task's record, or did not say which sections"
  assert_grep 'Open that record and no other candidate record' "$role_file" \
    "worker role let a reviewer read records the assignment does not name"
  assert_grep 'An inline copy of criteria, including the sections of your own brief, is not the record unless the brief states that the work has no task record' "$role_file" \
    "worker role let a review brief's own sections pass for the record without the no-record statement"
  assert_grep 'If you cannot, the review stops there: your report names the gap and what firstmate must supply, and it is your whole report' "$role_file" \
    "worker role let a reviewer go on after failing to open the record"
  assert_grep 'You do not read, run, or judge the work' "$role_file" \
    "worker role let a reviewer inspect the work it has no criteria for"
  assert_grep 'a comment, a note, or the look of the work is not a requirement' "$role_file" \
    "worker role let a reviewer take requirements from the work instead of the record"
  assert_grep "The gap is an assignment that does neither of the two things, a record or \`DoD file:\` that does not open" "$role_file" \
    "worker role did not make an assignment that names no record, or a file it names that does not open, a reportable gap"
  assert_grep "that does not open, a record that has neither both sections nor a \`# Current ship Firstmate spec\` or whose Definition Of Done holds no items, or more than one candidate record" "$role_file" \
    "worker role let a reviewer grade against a record with no criteria, stop a promoted task for lacking scout-time sections, or pick between records"
  assert_grep 'a copy that differs from the record is not a gap: the record governs and the difference is reported' "$role_file" \
    "worker role let a reviewer stop on a differing copy instead of grading against the record"
  assert_grep "those sections are scout-time context, and its \`# Current ship Firstmate spec\` governs where they conflict" "$role_file" \
    "worker role let scout-time criteria outrank a promoted task's ship spec"
  assert_grep "With the record open, apply the rubric below to that record's items, stated intent, and exclusions" "$role_file" \
    "worker role let the rubric be applied to anything but the record"
  # Regression lock on the wording this change replaced; the behavior is pinned above.
  assert_no_grep 'from its authorized task record or firstmate' "$role_file" \
    "worker role still sends the reviewer to an unnamed source"
  pass "worker role sends a reviewer to the official record and leaves an unrecorded outcome ungraded"
}

# The plan a reviewer receives is a snapshot; it must name the record that
# governs when the two differ.
test_verification_plan_names_the_record_that_governs() {
  local brief plan
  brief="$TMP_ROOT/plan-record-brief.md"
  cat > "$brief" <<EOF
## Definition Of Done (task)
### Mandatory items
$(fm_test_dod_item M1)
## How You're Graded
Mandatory items pass or fail.
EOF
  plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail "plan construction failed for the record notice"
  assert_contains "$plan" 'This plan is a snapshot of what was supplied.' \
    "plan did not label itself a snapshot"
  assert_contains "$plan" 'The record of what this home adopted for the task is its durable brief, data/<task-id>/brief.md' \
    "plan did not name the record a reviewer grades against"
  assert_contains "$plan" 'the source task brief above is that record only when it is that file, and otherwise a copy' \
    "plan named whatever brief it was built from as the adopted record"
  assert_contains "$plan" 'Where this plan or a copy differs from that record, the record governs' \
    "plan did not say the record outranks the snapshot"
  assert_contains "$plan" 'resolve conflicting sources or grading with the task owner; a crewmate reports it to firstmate' \
    "plan did not route a conflict to a reachable owner"
  assert_contains "$plan" "$(fm_test_dod_item M1)" \
    "plan dropped the criteria it was built from"
  assert_not_contains "$plan" 'Task Definition Of Done: absent' \
    "plan reported the criteria absent for a brief that has them"

  # promoted from a scout: a plan built from it would grade nothing.
  cat > "$brief" <<'EOF'
# Task

## Captain's intent
An older brief that carries no task Definition Of Done.

## Firstmate spec
Do the work.
EOF
  if plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail "a plan was built for a brief without a Definition Of Done"
  fi
  assert_contains "$plan" "verification plan refuses $brief: it has no ## Definition Of Done (task) section, so nothing grades this task; add the section with at least one mandatory item and its grading" \
    "the refusal did not name the brief, the missing section, and the repair"

  # A grading section alone is the same refusal.
  cat > "$brief" <<'EOF'
# Task

## Captain's intent
An older brief that carries grading but no task Definition Of Done.

## Firstmate spec
Do the work.

## How You're Graded
Mandatory items pass or fail.
EOF
  if plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief" 2>&1); then
    fail "a plan was built for a brief with grading but no Definition Of Done"
  fi
  assert_contains "$plan" 'it has no ## Definition Of Done (task) section, so nothing grades this task' \
    "the refusal for a grading-only brief did not name the missing section"

  # A promoted task's criteria are its ship spec, so the plain line stays.
  cat > "$brief" <<'EOF'
# Task

## Captain's intent
Plan the work, then build it.

## Firstmate spec
Report, then build.

# Current ship Firstmate spec
Build the tool.
EOF
  plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail "plan construction failed for a promoted brief without a Definition Of Done"
  assert_contains "$plan" 'scout-time context' \
    "promoted plan did not label its sections as scout-time context"
  assert_contains "$plan" 'the promoted ship intent governs' \
    "promoted plan did not name the ship intent as governing"
  assert_contains "$plan" 'Task Definition Of Done: absent from this brief.' \
    "promoted plan hid its absent scout-time section"
  assert_contains "$plan" 'Task brief grading: absent from this brief.' \
    "promoted plan hid its absent grading section"
  assert_contains "$plan" 'A record that does not hold both a Definition Of Done and grading sections, and no # Current ship Firstmate spec, leaves the dependent outcome ungraded until the task owner supplies them or names the adopted record.' \
    "plan did not state the rule for a record with no criteria or with rival records"
  pass "verification plan names the record that governs over the snapshot"
}

# A finished review brief whose ## Firstmate spec starts with <spec-lines>.
fm_test_review_brief() {  # <file> <spec-lines>
  printf '# Task\n\n## Captain'"'"'s intent\nHave the work reviewed.\n\n## Firstmate spec\n%sReport to firstmate.\n\n### Out of scope\nNone.\n\n## Definition Of Done (task)\n### Mandatory items\n%s\n## How You'"'"'re Graded\nMandatory items pass or fail.\n' \
    "$2" "$(fm_test_dod_item M1)" > "$1"
}

# A Reviewed task record line makes a brief a review assignment. The dispatch
# verdict refuses one that names a file which cannot be opened, is not an
# absolute path, or disagrees with a second such line; it accepts an openable
# record or none, and does not check a brief that carries no such line.
test_review_record_line_is_refused_unless_it_opens() {
  local brief record out rc
  brief="$TMP_ROOT/review-record-brief.md"
  record="$TMP_ROOT/review-record.md"
  rm -f "$record"
  fm_test_review_brief "$brief" "Reviewed task record: $record
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a review naming a missing record was not refused"
  assert_contains "$out" "Reviewed task record $record is not a readable file" \
    "the refusal did not name the missing record"
  : > "$record"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a review naming an empty record was not refused"
  assert_contains "$out" "Reviewed task record $record is empty" \
    "the refusal did not name the empty record"
  printf 'Reviewed work.\n' > "$record"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a review naming an openable record was refused: $out"

  fm_test_review_brief "$brief" "Reviewed task record: none
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a review of work with no task record was refused: $out"

  fm_test_review_brief "$brief" "Reviewed task record: data/x/brief.md
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a relative record path was not refused"
  assert_contains "$out" "invalid Reviewed task record: data/x/brief.md; it requires an absolute path or none" \
    "the refusal did not name the relative path and what it needs"

  fm_test_review_brief "$brief" "Reviewed task record: $record
Reviewed task record: none
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "two disagreeing record lines were not refused"
  assert_contains "$out" "conflicting Reviewed task record lines; name one adopted record or none" \
    "the refusal did not name the conflict"

  fm_test_review_brief "$brief" '```
Reviewed task record: data/x/brief.md
```
'
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a fenced example of a record line was read as a directive: $out"

  fm_test_review_brief "$brief" ''
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a brief with no record line was treated as a review: $out"
  pass "a Reviewed task record line is refused unless it opens or says none"
}

test_calibrated_verification_plan_and_author_model_forwarding() {
  local c6="$TMP_ROOT/c6-calibrated" home="$TMP_ROOT/c6-calibrated/home" wt="$TMP_ROOT/c6-calibrated/wt"
  local alt_state="$TMP_ROOT/c6-calibrated/alt-state" fixture="$TMP_ROOT/c6-calibrated/mem-fixture"
  local brief="$home/data/c6-task/brief.md" plan out got
  mkdir -p "$home/data/c6-task" "$home/state" "$home/config" "$alt_state" "$fixture"
  fm_git_init_commit "$wt"
  cat > "$brief" <<EOF
# Task
## Captain's intent
Keep the badge green without weakening guards.
## Firstmate spec
### Out of scope
- Do not redesign billing.
### Implementation
Update badge check.
# Definition of done
## Definition Of Done (task)
### Mandatory items
$(fm_test_dod_item M1 'Expected=Badge check passes.')
## How You're Graded
Mandatory items pass or fail.
EOF
  plan=$(bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$brief") \
    || fail 'C6: verification plan construction failed'
  assert_contains "$plan" '## Standing-merge rubric fields' 'C6: verification plan missing standing-merge rubric heading'
  assert_contains "$plan" "\`loosens_deny_allow_list\`" 'C6: plan missing loosens_deny_allow_list'
  assert_contains "$plan" "\`widens_guard\`" 'C6: plan missing widens_guard'
  assert_contains "$plan" "\`customer_data_billing_spend\`" 'C6: plan missing customer_data_billing_spend'
  assert_contains "$plan" "\`protected_class\`" 'C6: plan missing protected_class'
  assert_contains "$plan" 'destructive' 'C6: plan missing destructive protected class'
  assert_contains "$plan" 'irreversible' 'C6: plan missing irreversible protected class'
  assert_contains "$plan" 'security-sensitive' 'C6: plan missing security-sensitive protected class'
  assert_contains "$plan" 'widens_guard: yes' 'C6: plan missing widens_guard FAIL rule'
  assert_contains "$plan" 'guard-widening outcome' 'C6: plan missing guard-widening outcome pointer'
  assert_contains "$plan" 'protected_class: yes' 'C6: plan missing protected_class owner hold rule'

  out=$(FM_HOME="$home" fm_dod_block no-mistakes c6-task fm/c6-task none '' '' "$brief") \
    || fail 'C6: fm_dod_block no-mistakes failed'
  assert_contains "$out" 'no-mistakes axi run --intent "<captain-intent>" --verification-plan ' \
    'C6: worker launch instructions must pass both --intent and --verification-plan on no-mistakes axi run'
  assert_contains "$out" 'no-mistakes axi run --intent "<captain-intent>" --verification-plan <output>' \
    'C6: fm_nm_driving_block must pass both --intent and --verification-plan <output>'

  # C6 wrapper forwarding: meta + reachable launch-models + control-relaunch.meta-prior.
  printf 'kind=ship\nworktree=%s\nmodel=claude-opus-4-6\nspawn_gen=gen-cur\n' "$wt" \
    > "$home/state/c6-task.meta"
  printf 'gen-old\t\tmistral-old\ngen-prev\t\tgpt-5.2-codex\ngen-cur\tgen-prev\tclaude-opus-4-6\n' \
    > "$home/state/c6-task.launch-models"
  printf 'model=gemini-2.5-pro\n' > "$home/state/c6-task.control-relaunch.meta-prior"

  # 1. fm-duration.py run resolves owning home from FM_DURATION_HOME (without FM_HOME) + FM_TASK_ID.
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS \
    FM_DURATION_HOME="$home" FM_TASK_ID=c6-task FM_DURATION_FILE=off \
    python3 "$ROOT/bin/fm-duration.py" run c6.env -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-duration.py run under FM_DURATION_HOME failed'
  python3 - "$got" <<'PY' || fail "C6: unexpected NM_AUTHOR_MODELS from fm-duration.py: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["claude-opus-4-6", "gpt-5.2-codex", "gemini-2.5-pro"], models
PY

  # 2. fm-duration.py merges with inherited NM_AUTHOR_MODELS and respects FM_STATE_OVERRIDE.
  printf 'kind=ship\nworktree=%s\nmodel=kimi-k2.5\nspawn_gen=gen-alt\n' "$wt" > "$alt_state/c6-alt.meta"
  printf 'gen-alt\t\tdeepseek-v3\n' > "$alt_state/c6-alt.launch-models"
  got=$(env -u FM_DURATION_HOME FM_TASK_ID=c6-alt \
    FM_HOME="$home" FM_STATE_OVERRIDE="$alt_state" FM_DURATION_FILE=off \
    NM_AUTHOR_MODELS='["grok-4","deepseek-v3"]' \
    python3 "$ROOT/bin/fm-duration.py" run c6.merge -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-duration.py FM_STATE_OVERRIDE merge failed'
  python3 - "$got" <<'PY' || fail "C6: unexpected merged NM_AUTHOR_MODELS: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["grok-4", "deepseek-v3", "kimi-k2.5"], models
PY
  printf 'kind=ship\nworktree=%s\nmodel=kimi-k2.5\n' "$wt" > "$alt_state/_c6-inbox.meta"
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS FM_DURATION_HOME="$home" FM_TASK_ID=_c6-inbox \
    FM_TASK_INBOX="$alt_state/_c6-inbox.inbox" FM_DURATION_FILE=off python3 "$ROOT/bin/fm-duration.py" run c6.inbox -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') || fail 'C6: FM_TASK_INBOX resolution run failed'
  [ "$got" = '["kimi-k2.5"]' ] || fail "C6: worker state from FM_TASK_INBOX and a _-leading task id not resolved: $got"

  # 3. fm-mem-guard.sh run exports NM_AUTHOR_MODELS under FM_DURATION_HOME + FM_TASK_ID (without FM_HOME).
  local gib=$((1024 * 1024 * 1024))
  printf '%s\n1\ntotal = 3072.00M used = 1565.88M free = 1506.12M\n' "$((32 * gib))" > "$fixture/sysctl"
  printf 'Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 1000.\nPages speculative: 100.\nAnonymous pages: 1048576.\nFile-backed pages: %s.\nPages purgeable: 100.\nPages occupied by compressor: 32768.\n' \
    "$((8 * gib / 16384 - 1100))" > "$fixture/vm_stat"
  printf '[{"pid":101,"ppid":1,"comm":"init","started":"start-101","rss_bytes":1000000,"fleet":false,"run":null}]\n' > "$fixture/processes.json"
  mkdir -p "$c6/guard-root/bin" "$c6/guard-root/state"
  ln -s "$ROOT"/bin/* "$c6/guard-root/bin/"
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS \
    FM_DURATION_HOME="$home" FM_TASK_ID=c6-task FM_MEMORY_FIXTURE_DIR="$fixture" \
    bash "$c6/guard-root/bin/fm-mem-guard.sh" run -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-mem-guard.sh run under FM_DURATION_HOME failed'
  [ -s "$c6/guard-root/state/memory-readings.jsonl" ] || fail 'C6: memory reading must land in the fixture root, not the checkout'
  python3 - "$got" <<'PY' || fail "C6: unexpected NM_AUTHOR_MODELS from fm-mem-guard.sh: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["claude-opus-4-6", "gpt-5.2-codex", "gemini-2.5-pro"], models
PY

  # 4. fm-landing-loop.py forwards merged NM_AUTHOR_MODELS into no-mistakes rerun.
  local repo_bare="$c6/origin.git" wt_loop="$c6/wt-loop" shim="$c6/shim"
  mkdir -p "$shim"
  git init -q --bare "$repo_bare"
  git clone -q "$repo_bare" "$wt_loop"
  git -C "$wt_loop" config user.name 'Firstmate Tests'
  git -C "$wt_loop" config user.email 'tests@example.invalid'
  git -C "$wt_loop" checkout -q -b main
  printf 'base\n' > "$wt_loop/README.md"
  git -C "$wt_loop" add README.md
  git -C "$wt_loop" commit -q -m 'base initial'
  git -C "$wt_loop" push -q -u origin main
  git -C "$wt_loop" checkout -q -b fm/c6-loop
  printf 'pr\n' > "$wt_loop/pr.txt"
  git -C "$wt_loop" add pr.txt
  git -C "$wt_loop" commit -q -m 'pr work'
  git -C "$wt_loop" push -q -u origin fm/c6-loop
  local pr_head base_tip
  pr_head=$(git -C "$wt_loop" rev-parse HEAD)
  git -C "$wt_loop" checkout -q main
  printf 'advance\n' > "$wt_loop/adv.txt"
  git -C "$wt_loop" add adv.txt
  git -C "$wt_loop" commit -q -m 'base advance'
  git -C "$wt_loop" push -q origin main
  base_tip=$(git -C "$wt_loop" rev-parse HEAD)
  git -C "$wt_loop" checkout -q fm/c6-loop
  local url="https://github.com/example/repo/pull/66"
  printf 'kind=ship\nmode=no-mistakes\nbranch=fm/c6-loop\nworktree=%s\npr=%s\nmodel=claude-opus-4-6\nspawn_gen=gen-cur\n' \
    "$wt_loop" "$url" > "$home/state/c6-loop.meta"
  printf 'gen-cur\t\tgpt-5.2-codex\n' > "$home/state/c6-loop.launch-models"
  printf 'model=gemini-2.5-pro\n' > "$home/state/c6-loop.control-relaunch.meta-prior"
  cat > "$c6/gh.json" <<JSON
{
  "prs": {
    "$url": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$pr_head", "headRefName": "fm/c6-loop", "baseRefName": "main", "baseRefOid": "$base_tip", "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
  },
  "compares": {
    "$pr_head": {"base_commit": {"sha": "$base_tip"}, "behind_by": 1}
  }
}
JSON
  cat > "$shim/gh" <<PY
#!/usr/bin/env python3
import json, sys
data = json.load(open("$c6/gh.json"))
args = sys.argv[1:]
if len(args) >= 3 and args[0] == "pr" and args[1] == "view":
    print(json.dumps(data["prs"][args[2]]["view"]))
    sys.exit(0)
if len(args) >= 2 and args[0] == "api" and "/compare/" in args[1]:
    print(json.dumps(data["compares"]["$pr_head"]))
    sys.exit(0)
if args[:2] == ["api", "graphql"]:
    view = data["prs"]["$url"]["view"]
    print(json.dumps({"data": {"repository": {"pullRequest": dict(
        {k: view[k] for k in ("state", "isDraft", "baseRefName", "headRefOid")}, baseRef={"target": {"oid": "$base_tip"}},
        commits={"nodes": [{"commit": {"oid": view["headRefOid"], "statusCheckRollup": {"contexts": {"nodes": view["statusCheckRollup"]}}}}]})}}}))
    sys.exit(0)
reply ={"repos/example/repo": {"default_branch": "main"}}.get("".join(args[1:2])) or ({"protected": False} if "/branches/" in "".join(args[1:2]) else [] if "/rules/branches/" in args[-1] else None)
if args[:1] == ["api"] and reply is not None:
    print(json.dumps(reply)); sys.exit(0)
sys.exit(1)
PY
  cat > "$shim/fake-duration.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
sys.exit(subprocess.run(args[args.index("--") + 1:]).returncode)
PY
  cat > "$shim/no-mistakes" <<SH
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then
  printf 'status: completed\nbranch: %s\n' "\$(git rev-parse --abbrev-ref HEAD)"
  exit 0
fi
printf '%s\n' "\${NM_AUTHOR_MODELS:-}" > "$c6/rerun-models"
SH
  printf 'kind=ship\nworktree=%s\nmodel=mistral-other\n' "$wt_loop" > "$home/state/c6-unrelated.meta"; printf '%s\n' '#!/usr/bin/env python3' 'import json, sys' 'a = sys.argv[1:]' 'print(json.dumps({"schema": "fm-review-verification.v1", "ok": True, "basis": "independent-review", "pr": a[a.index("--pr") + 1], "head": a[a.index("--head") + 1], "source": "no-mistakes", "protected_class": "no"}))' > "$shim/fake-review-record.py"
  chmod +x "$shim/gh" "$shim/fake-duration.py" "$shim/no-mistakes" "$shim/fake-review-record.py"; env -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS FM_TASK_ID=c6-unrelated PATH="$shim:$PATH" \
    FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$shim/fake-duration.py" FM_LANDING_LOOP_REVIEW_RECORD_BIN="$shim/fake-review-record.py" \
    FM_HOME="$home" python3 "$ROOT/bin/fm-landing-loop.py" step --no-reconcile >&2 || fail 'C6: fm-landing-loop step failed'
  local i=0
  while [ "$i" -lt 40 ] && [ ! -s "$c6/rerun-models" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -s "$c6/rerun-models" ] || fail 'C6: rerun worker did not invoke no-mistakes rerun'
  got=$(cat "$c6/rerun-models")
  python3 - "$got" <<'PY' || fail "C6: unexpected NM_AUTHOR_MODELS on rerun: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["claude-opus-4-6", "gpt-5.2-codex", "gemini-2.5-pro"], models
PY
  pass "calibrated verification plan renders rubric fields and wrappers forward NM_AUTHOR_MODELS"
}

test_worker_role_sends_a_reviewer_to_the_official_record
test_verification_plan_names_the_record_that_governs
test_review_record_line_is_refused_unless_it_opens
test_calibrated_verification_plan_and_author_model_forwarding

echo "all fm-dod-contract tests passed"
