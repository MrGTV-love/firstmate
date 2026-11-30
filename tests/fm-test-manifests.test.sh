#!/usr/bin/env bash
# Contract tests for externalized test manifests (tests/manifests/weight-hints.tsv,
# tests/manifests/families/*.tests, tests/manifests/families/*.paths) and
# bin/fm-refresh-test-hints.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
REFRESHER="$ROOT/bin/fm-refresh-test-hints.sh"

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
assert_present "$REFRESHER" "bin/fm-refresh-test-hints.sh is missing"
[ -x "$REFRESHER" ] || fail "bin/fm-refresh-test-hints.sh must be executable"

test_manifest_validation_fails_closed() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-manifests.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"

  # Duplicate test across two family manifests fails closed.
  printf '%s\n' 'fm-brief.test.sh' >>"$repo/tests/manifests/families/standalone.tests"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "duplicate test across family manifests must fail --check-coverage"
  fi
  assert_contains "$out" "duplicate test entries across family manifests" "duplicate refusal must explain why"
  cp "$ROOT/tests/manifests/families/standalone.tests" "$repo/tests/manifests/families/standalone.tests"

  # Unknown family manifest fails closed.
  printf '%s\n' 'fm-brief.test.sh' >"$repo/tests/manifests/families/bogus-family.tests"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "unknown family manifest must fail --check-coverage"
  fi
  assert_contains "$out" "unknown family manifest" "unknown family refusal must explain why"
  rm -f "$repo/tests/manifests/families/bogus-family.tests"

  # Malformed weight-hints.tsv fails closed.
  printf 'bad-lane\ttests/fm-brief.test.sh\t100\n' >>"$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "malformed weight-hints.tsv must fail --check-coverage"
  fi
  assert_contains "$out" "malformed weight hints manifest" "malformed hints refusal must explain why"

  # Missing weight-hints.tsv fails closed.
  rm -f "$repo/tests/manifests/weight-hints.tsv"
  if out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1); then
    fail "missing weight-hints.tsv must fail --check-coverage"
  fi
  assert_contains "$out" "missing weight hints manifest" "missing hints refusal must explain why"

  pass "external manifests fail closed on missing, malformed, duplicate, and unknown-family entries"
}

test_manifest_paths_and_changed_selection() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-manifest-paths.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-test-manifests.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-ci-workflow.test.sh"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/tests/"*.test.sh

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  printf 'bin/fm-custom-manifest.sh\t__script__:fm-brief.test.sh\n' \
    >"$repo/tests/manifests/families/pure-contract-unit.paths"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '# tweak\n' >>"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" commit -q -am "touch custom script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "custom .paths manifest selection failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "custom .paths rule must select mapped script"

  printf '# touch\n' >>"$repo/tests/manifests/weight-hints.tsv"
  git -C "$repo" commit -q -am "touch hints"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "weight-hints.tsv --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "weight-hints change must select manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "weight-hints change must select CI workflow suite"

  pass "per-family .paths and weight-hints.tsv drive --changed selection without touching bin/fm-test-run.sh"
}

test_refresh_test_hints_script() {
  local tmp art hints out content
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-test.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  art="$tmp/artifacts"
  mkdir -p "$art/run1" "$art/run2"
  hints="$tmp/weight-hints.tsv"
  cat >"$hints" <<'EOF'
# existing hints
portable-serial	tests/fm-brief.test.sh	1000
portable-serial	tests/fm-lint.test.sh	2000
portable-serial	tests/fm-deleted-nonexistent.test.sh	3000
EOF
  cat >"$art/run1/fm-test-timing-portable-serial-1of14.json" <<'EOF'
{
  "selection": "lane:portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 1500, "exit": 0},
    {"path": "tests/fm-lint.test.sh", "duration_ms": 99999, "exit": 1}
  ]
}
EOF
  cat >"$art/run2/fm-test-timing-portable-serial-1of14.json" <<'EOF'
{
  "selection": "lane:portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 2400, "exit": 0}
  ]
}
EOF

  out=$(bash "$REFRESHER" --input-dir "$art" --hints-file "$hints" --no-check-coverage --dry-run) \
    || fail "dry-run refresh failed"
  assert_contains "$out" "dry_run=1" "dry-run must report dry_run=1"
  assert_contains "$(cat "$hints")" "tests/fm-brief.test.sh	1000" "dry-run must not mutate hints file"

  bash "$REFRESHER" --input-dir "$art" --hints-file "$hints" --no-check-coverage >/dev/null \
    || fail "refresh-test-hints failed"
  content=$(cat "$hints")
  assert_contains "$content" "portable-serial	tests/fm-brief.test.sh	2400" "must take max successful duration"
  assert_contains "$content" "portable-serial	tests/fm-lint.test.sh	2000" "must exclude failed exit!=0 sample and keep prior hint"
  if printf '%s\n' "$content" | grep -Fq 'fm-deleted-nonexistent.test.sh'; then
    fail "must prune hints for deleted tests"
  fi

  pass "bin/fm-refresh-test-hints.sh updates max green samples, excludes failures, preserves unmeasured, and prunes deleted tests"
}

test_manifest_validation_fails_closed
test_manifest_paths_and_changed_selection
test_refresh_test_hints_script
