#!/usr/bin/env bash
# Behaviour tests for bin/fm-pr-guards.sh, the one guard entrypoint the
# no-mistakes lint step and CI's test-coverage job both run.
#
# Invariant: the entrypoint passes a tree its guards accept and fails on each
# guard violation a past branch first met in CI, running every guard so one
# pass reports all of them.
# Authority: the guard contracts in bin/fm-test-size-guard.sh and
# bin/fm-guard-lint.sh, and the CI failures they produced (a grandfathered test
# file grown past its ceiling; refusal sites in a new runtime file mapped to no
# guard).
# Boundary: the entrypoint run from a committed copy of this checkout on a topic
# branch, as the lint step runs it in a run worktree.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-pr-guards)
COPY="$TMP/repo"
GUARDS="$COPY/bin/fm-pr-guards.sh"

gitc() { git -C "$COPY" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }

# Copy this checkout's present files (tracked and untracked, not ignored) into a
# fresh repository whose main branch is the merge base.
mkdir -p "$COPY"
(cd "$ROOT" && git ls-files -z --cached --others --exclude-standard \
  | while IFS= read -r -d '' path; do [ -e "$path" ] && printf '%s\0' "$path"; done \
  | tar --null -T - -cf -) | tar -C "$COPY" -xf -
gitc init -q -b main
gitc add -A
gitc commit -q -m base
gitc checkout -q -b topic

reset_topic() { gitc reset -q --hard main; gitc clean -q -fd; }

run_guards() {  # [args...] -> sets OUT and RC
  RC=0
  OUT=$("$GUARDS" "$@" 2>&1) || RC=$?
}

expect_in_out() {  # <label> <needle>
  case "$OUT" in
    *"$2"*) ;;
    *) fail "$1: output lacks '$2': $OUT" ;;
  esac
}

# The size-ceiling violation: a grandfathered test file grows past its recorded
# ceiling. The past failure grew tests/fm-brief.test.sh by 18 lines; when that
# file leaves the budget, the first budgeted file stands in.
grow_past_ceiling() {
  local budget="$COPY/docs/guards/test-file-line-budget.tsv" row file ceiling lines
  row=$(awk -F'\t' '/^#/ || NF < 2 { next }
    $1 == "tests/fm-brief.test.sh" { print; found = 1; exit }
    !first { first = $0 }
    END { if (!found) print first }' "$budget")
  file=${row%%$'\t'*}
  ceiling=${row##*$'\t'}
  [ -n "$file" ] && [ -f "$COPY/$file" ] || fail "no grandfathered test file in $budget"
  lines=$(wc -l <"$COPY/$file")
  awk -v n=$((ceiling - lines + 18)) 'BEGIN { for (i = 0; i < n; i++) print "# grown" }' >>"$COPY/$file"
  GROWN="$file: $((ceiling + 18)) lines exceeds grandfathered ceiling $ceiling"
}

# The unmapped-site violation: a new runtime file emits refusal text that no
# guard's sites marker maps.
add_unmapped_site() {
  cat >"$COPY/bin/fm-fixture-skill-picker.mjs" <<'JS'
export function refusedNotice(lines, names) {
  lines.push('', '## Refused skills (not loaded; do not act as if you had read them)');
  return lines.concat(names);
}
JS
}

commit_topic() { gitc add -A; gitc commit -q -m "$1"; }

test_clean_branch_passes_every_guard() {
  reset_topic
  run_guards
  [ "$RC" -eq 0 ] || fail "a clean branch must pass (rc=$RC): $OUT"
  local check
  for check in size refcheck sweep defaults enforce touched; do
    expect_in_out "clean branch" "PR_GUARD $check rc=0"
  done
  expect_in_out "clean branch" "PR_GUARDS_SUMMARY checks=6 failed=0 base=$(gitc rev-parse main)"
  pass "a clean branch passes every guard against the default base"
}

test_size_ceiling_violation_fails() {
  reset_topic
  grow_past_ceiling
  commit_topic "grow a grandfathered test file"
  run_guards --base main
  [ "$RC" -eq 1 ] || fail "a test file past its ceiling must fail with 1 (rc=$RC): $OUT"
  expect_in_out "size ceiling" "$GROWN"
  expect_in_out "size ceiling" "PR_GUARD size rc=1"
  # The later guards still run, so one pass reports every violation.
  expect_in_out "size ceiling" "PR_GUARDS_SUMMARY checks=6 failed=1"
  pass "a grandfathered test file grown past its ceiling fails, and every later guard still runs"
}

test_unmapped_refusal_site_fails() {
  reset_topic
  add_unmapped_site
  commit_topic "add an unmapped refusal site"
  run_guards --base main
  [ "$RC" -eq 1 ] || fail "an unmapped refusal site must fail with 1 (rc=$RC): $OUT"
  expect_in_out "unmapped site" "VIOLATION S1 site:bin/fm-fixture-skill-picker.mjs:"
  expect_in_out "unmapped site" "PR_GUARD enforce rc=1"
  expect_in_out "unmapped site" "PR_GUARD touched rc=1"
  expect_in_out "unmapped site" "PR_GUARDS_SUMMARY checks=6 failed=2"
  pass "a refusal site in a new runtime file that maps to no guard fails"
}

test_unresolvable_base_is_a_usage_error() {
  reset_topic
  run_guards --base no-such-ref
  [ "$RC" -eq 2 ] || fail "an unresolvable base must exit 2 (rc=$RC): $OUT"
  expect_in_out "bad base" "no-such-ref"
  case "$OUT" in *"PR_GUARD "*) fail "no guard may run without a merge-base: $OUT" ;; esac
  pass "an unresolvable base exits 2 before any guard runs"
}

fm_test_run_cases \
  test_clean_branch_passes_every_guard \
  test_size_ceiling_violation_fails \
  test_unmapped_refusal_site_fails \
  test_unresolvable_base_is_a_usage_error \
  -- "$@"
