#!/usr/bin/env bash
# Ratchet lint owned by bin/fm-lint-status-verbs.sh.
#
# A task's lifecycle phase has one derivation, bin/fm-crew-state.sh --phase.
# Copies of the status-verb parsing it absorbed kept coming back in other
# scripts, so the lint fails when any bin/ script other than the owners gains a
# line that parses status verbs, compared with the merge base. Existing lines
# are grandfathered; the cases below drive the real script over a scratch git
# repository and assert its exit status and the file it names.
# The fixtures are shell source written verbatim, so their expansions stay quoted.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LINT_SV="$ROOT/bin/fm-lint-status-verbs.sh"
TMP_ROOT=$(fm_test_tmproot fm-lint-status-verbs)

# A copy of the re-derivation this lint exists to stop.
OLD_REGEX='  case "$(status_line_verb "$last")" in done|failed) return 0 ;; esac'

git_q() {  # <repo> <git args...>
  local repo=$1
  shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

new_repo() {  # <name> -> repo with one grandfathered site committed on main
  local repo="$TMP_ROOT/$1"
  mkdir -p "$repo/bin"
  git -C "$repo" init -q -b main
  printf '%s\n' '#!/usr/bin/env bash' 'reader() {' "$OLD_REGEX" '}' > "$repo/bin/fm-site.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'phase() {' "$OLD_REGEX" '}' > "$repo/bin/fm-crew-state.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo plain' > "$repo/bin/fm-plain.sh"
  git_q "$repo" add -A
  git_q "$repo" commit -qm base
  git_q "$repo" checkout -q -b work
  printf '%s\n' "$repo"
}

run_lint() {  # <repo> [args...]
  local repo=$1
  shift
  "$LINT_SV" --root "$repo" "$@" 2>&1
}

test_unchanged_tree_passes() {
  local repo out
  repo=$(new_repo unchanged)
  out=$(run_lint "$repo" --base main) || fail "an unchanged tree must pass: $out"
  pass "grandfathered status-verb parsing passes"
}

test_seeded_copy_in_an_existing_script_fails() {
  local repo out rc=0
  repo=$(new_repo seeded-existing)
  printf '%s\n' 'other() {' "$OLD_REGEX" '}' >> "$repo/bin/fm-site.sh"
  out=$(run_lint "$repo" --base main) || rc=$?
  [ "$rc" -eq 1 ] || fail "a seeded copy of the old regex must fail with exit 1 (got $rc): $out"
  assert_contains "$out" "bin/fm-site.sh" "the failure must name the script that grew"
  pass "a seeded copy of the old regex in an existing script fails"
}

test_seeded_copy_in_a_new_script_fails() {
  local repo out rc=0
  repo=$(new_repo seeded-new)
  printf '%s\n' '#!/usr/bin/env bash' "  [ \"\$(status_line_verb \"\$line\")\" = done ] && exit 0" \
    > "$repo/bin/fm-new.sh"
  out=$(run_lint "$repo" --base main) || rc=$?
  [ "$rc" -eq 1 ] || fail "status-verb parsing in a new script must fail with exit 1 (got $rc): $out"
  assert_contains "$out" "bin/fm-new.sh" "the failure must name the new script"
  printf '%s\n' '#!/usr/bin/env bash' '  case "$verb" in needs-decision|blocked) echo parked ;; esac' \
    > "$repo/bin/fm-new.sh"
  rc=0
  out=$(run_lint "$repo" --base main) || rc=$?
  [ "$rc" -eq 1 ] || fail "an inline status-verb alternation must fail with exit 1 (got $rc): $out"
  pass "status-verb parsing in a new script fails, by helper call or inline pattern"
}

test_the_owners_and_comments_are_exempt() {
  local repo out
  repo=$(new_repo owners)
  printf '%s\n' 'more() {' "$OLD_REGEX" '}' >> "$repo/bin/fm-crew-state.sh"
  printf '%s\n' '# done|failed readers belong in bin/fm-crew-state.sh' >> "$repo/bin/fm-plain.sh"
  printf '%s\n' '#!/usr/bin/env bash' "$OLD_REGEX" > "$repo/bin/fm-status-event-lib.sh"
  out=$(run_lint "$repo" --base main) || fail "the owners and comments must stay exempt: $out"
  pass "the phase owners and comment lines are exempt"
}

test_deleting_a_site_passes() {
  local repo out
  repo=$(new_repo deleted)
  printf '%s\n' '#!/usr/bin/env bash' 'reader() { bin/fm-crew-state.sh "$1" --phase; }' > "$repo/bin/fm-site.sh"
  out=$(run_lint "$repo" --base main) || fail "removing a site must pass: $out"
  pass "migrating a site to the owner passes"
}

test_an_unresolvable_base_fails_closed() {
  local repo out rc=0
  repo=$(new_repo no-base)
  out=$(run_lint "$repo" --base no-such-ref) || rc=$?
  [ "$rc" -eq 2 ] || fail "an unresolvable base must fail closed with exit 2 (got $rc): $out"
  pass "an unresolvable comparison base fails closed"
}

# bin/fm-lint.sh is the entry point CI and no-mistakes run, so the ratchet must
# fail through it too. ShellCheck is faked so only the policy checks decide.
test_fm_lint_runs_the_ratchet() {
  local repo fakebin out rc=0
  repo=$(new_repo through-fm-lint)
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-lint-cache.pl" "$LINT_SV" "$repo/bin/"
  git_q "$repo" checkout -q main
  git_q "$repo" add -A
  git_q "$repo" commit -qm 'add lint'
  git_q "$repo" checkout -q work
  git_q "$repo" merge -q --ff-only main
  fakebin=$(fm_fakebin "$repo")
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf 'ShellCheck - shell script analysis tool\nversion: 0.11.0\n'; exit 0; }
exit 0
SH
  chmod +x "$fakebin/shellcheck"
  out=$(cd "$repo" && PATH="$fakebin:$PATH" FM_LINT_CACHE_DIR=off bin/fm-lint.sh bin/fm-site.sh 2>&1) \
    || fail "fm-lint.sh must pass a tree with only grandfathered sites: $out"
  printf '%s\n' 'other() {' "$OLD_REGEX" '}' >> "$repo/bin/fm-site.sh"
  out=$(cd "$repo" && PATH="$fakebin:$PATH" FM_LINT_CACHE_DIR=off bin/fm-lint.sh bin/fm-site.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh must fail a seeded copy of the old regex: $out"
  assert_contains "$out" "bin/fm-site.sh: status-verb parsing grew" "fm-lint.sh must report the ratchet finding"
  pass "fm-lint.sh fails a seeded copy of the old regex through the ratchet"
}

# A developer's own git preferences must not change what the scans read.
test_user_git_config_does_not_change_the_verdict() {
  local repo out rc=0
  repo=$(new_repo user-config)
  git -C "$repo" config submodule.recurse true
  git -C "$repo" config grep.column true
  git -C "$repo" config color.grep always
  printf '%s\n' "# $OLD_REGEX" >> "$repo/bin/fm-plain.sh"
  out=$(run_lint "$repo" --base main) || fail "user git config made a clean tree fail: $out"
  printf '%s\n' "$OLD_REGEX" >> "$repo/bin/fm-plain.sh"
  out=$(run_lint "$repo" --base main) || rc=$?
  [ "$rc" -eq 1 ] || fail "a seeded copy must still fail under user git config (got $rc): $out"
  pass "user git config does not change the ratchet verdict"
}

test_user_git_config_does_not_change_the_verdict
test_unchanged_tree_passes
test_seeded_copy_in_an_existing_script_fails
test_fm_lint_runs_the_ratchet
test_seeded_copy_in_a_new_script_fails
test_the_owners_and_comments_are_exempt
test_deleting_a_site_passes
test_an_unresolvable_base_fails_closed
