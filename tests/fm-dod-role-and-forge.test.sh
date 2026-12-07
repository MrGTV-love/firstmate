#!/usr/bin/env bash
# Behavior tests for bin/fm-dod-lib.sh's launch role contract, shared rubric
# rendering, external-forge refusal, and promotion Task-placeholder refusal.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-role-and-forge)

# Promotion keeps its existing scope: it lists both leftover Task bodies in one
# refusal, keeps its scout-versus-ship spec sentence, and prints the repair.
test_promotion_refusal_lists_every_task_problem_in_one_pass() {
  local home id meta brief out status token
  home="$TMP_ROOT/promote-refusal-home"
  id="promote-refusal-wp1"
  meta="$home/state/$id.meta"
  mkdir -p "$home/state" "$home/data/$id"
  printf 'window=fm-%s\nkind=scout\nworktree=/tmp/wt\n' "$id" > "$meta"
  brief="$home/data/$id/brief.md"
  cat > "$brief" <<'EOF'
# Task
## Captain's intent
{TASK}

## Firstmate spec
{FIRSTMATE_SPEC}
EOF
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-promote.sh" \
    "$id" --mode direct-PR --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "an unfilled scout brief must not promote"
  for token in '{TASK}' '{FIRSTMATE_SPEC}'; do
    assert_contains "$out" "still holds $token" "promotion did not list $token"
  done
  assert_contains "$out" "  ## Captain's intent still holds {TASK}" "promotion indented the intent problem differently"
  assert_contains "$out" "  ## Firstmate spec still holds {FIRSTMATE_SPEC}" "promotion indented the spec problem differently"
  assert_contains "$out" "preserve the original ask in ## Captain's intent and fill the scout-time ## Firstmate spec; promotion generates a separate ship-time spec" \
    "promotion lost its scout-versus-ship spec boundary"
  assert_contains "$out" "error: repair: edit $brief and replace {TASK} in ## Captain's intent and {FIRSTMATE_SPEC} in ## Firstmate spec before promotion" \
    "promotion did not print the runnable repair"
  assert_grep 'kind=scout' "$meta" "a refused promotion changed the task record"
  pass "promotion lists every Task placeholder in one refusal with its scout-time boundary and the repair"
}

# The launch role is the generated text a worker receives. It must keep the
# skill name, so a session that registers the skill loads it by name, and must
# name the skill file as the fallback for a session where the name does not
# resolve.
test_worker_role_names_skill_and_fallback_file() {
  local role_file path
  role_file="$TMP_ROOT/worker-role.txt"
  path="$ROOT/.agents/skills/firstmate-coding-guidelines/SKILL.md"
  [ -f "$path" ] || fail "Firstmate skill file is missing at $path"
  fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$ROOT" >"$role_file"
  assert_grep "\`CONTRIBUTING.md\` and \`firstmate-coding-guidelines\` for Firstmate changes" "$role_file" \
    "worker role did not name the skill"
  assert_grep "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`$path\` instead." "$role_file" \
    "worker role did not name the skill file as the fallback"
  assert_no_grep "Skill tool cannot resolve" "$role_file" \
    "worker role claims the Skill tool never resolves the skill"
  pass "worker role names the skill and its fallback skill file"
}

# This fork never had a forge=external implementation in bin/fm-dod-lib.sh.
# Merges a5f1fa1ef and 9f16517ff imported upstream's external-forge tests
# without their implementation, and revert 992ed7d6d removed only
# docs/external-review-forge.md, so an external forge is refused before
# rendering or publishing instructions.
test_external_forge_direct_pr_is_refused() {
  local rc=0 out="$TMP_ROOT/external-forge.out" err="$TMP_ROOT/external-forge.err"
  fm_forge_valid_for_mode external direct-PR test >"$out" 2>"$err" || rc=$?
  [ "$rc" -eq 1 ] || fail "unsupported external forge returned $rc instead of refusal"
  [ ! -s "$out" ] || fail "unsupported external forge emitted a delivery contract"
  [ "$(cat "$err")" = "error: test: unknown forge 'external' (expected none, gerrit, or forgejo)" ] \
    || fail "unsupported external forge did not explain its supported alternatives: $(cat "$err")"
  pass "external-forge direct-PR is refused with the exact supported-forge diagnostic"
}

test_external_forge_brief_is_not_published() {
  local home="$TMP_ROOT/external-brief-home" rc=0
  local out="$TMP_ROOT/external-brief.out" err="$TMP_ROOT/external-brief.err"
  mkdir -p "$home"
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" external-pr fixture --mode direct-PR --forge external \
    >"$out" 2>"$err" || rc=$?
  [ "$rc" -eq 1 ] || fail "external-forge brief returned $rc instead of refusal"
  [ ! -s "$out" ] || fail "refused external-forge brief announced success"
  [ "$(cat "$err")" = "error: fm-brief.sh --forge: unknown forge 'external' (expected none, gerrit, or forgejo)" ] \
    || fail "external-forge brief did not report its exact refusal: $(cat "$err")"
  [ ! -e "$home/data/external-pr/brief.md" ] || fail "refused external forge published worker instructions"
  pass "external-forge direct-PR instructions are refused without publishing a brief"
}

# Independent review readers may not hold a read grant for the rubric owner, so
# the emitted launch role must carry its full text and refuse without it.
test_worker_role_renders_shared_rubric() {
  local role_file line missing="$TMP_ROOT/rubric-less-root"
  role_file="$TMP_ROOT/worker-role-rubric.txt"
  fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$ROOT" >"$role_file"
  [ "$(grep -cF 'use the existing Intent-to-test alignment criteria in the shared review rubric below during implementation and verification' "$role_file")" -eq 1 ] \
    || fail 'worker role did not route applicable implementation and verification to the existing criteria exactly once'
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    grep -qxF -- "$line" "$role_file" || fail "worker role did not render rubric line: $line"
  done <"$ROOT/docs/review-rubric.md"
  assert_grep "apply the shared review rubric below, rendered from \`$ROOT/docs/review-rubric.md\`" "$role_file" \
    "worker role did not introduce the rendered rubric"
  assert_grep '- A change that lets a guard permit more than before, such as an added exception, allow-list entry, trust carve-out, relaxed threshold or widened scope: block with verdict FAIL, even outside the DoD' "$role_file" \
    "worker role did not carry the guard-widening FAIL outcome"
  assert_grep 'unless the PR cites a recorded reassessment of that guard'"'"'s harm model' "$role_file" \
    "worker role did not carry the guard-widening reassessment exception"
  assert_grep '- Removing a guard rule that such a recorded reassessment recommends: not a block.' "$role_file" \
    "worker role did not carry the reassessed guard-removal outcome"
  mkdir -p "$missing"
  if fm_brief_worker_role "$TMP_ROOT/state" upstream-4751 "$missing" >/dev/null 2>&1; then
    fail "worker role rendered without the shared rubric"
  fi
  pass "worker role renders the shared rubric and refuses without it"
}

test_promotion_refusal_lists_every_task_problem_in_one_pass
test_external_forge_direct_pr_is_refused
test_external_forge_brief_is_not_published
test_worker_role_names_skill_and_fallback_file
test_worker_role_renders_shared_rubric

echo "all fm-dod-role-and-forge tests passed"
