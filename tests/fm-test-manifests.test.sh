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
  printf 'bin/fm-custom-manifest.sh\t__script__:fm-brief.test.sh\nbin/fm-tier1-reap.sh\t__script__:fm-brief.test.sh\n' \
    >"$repo/tests/manifests/families/pure-contract-unit.paths"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-custom-manifest.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-tier1-reap.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-tier1-reap.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '# tweak\n' >>"$repo/bin/fm-custom-manifest.sh"
  git -C "$repo" commit -q -am "touch custom script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "custom .paths manifest selection failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "custom .paths rule must select mapped script"

  printf '# tweak\n' >>"$repo/bin/fm-tier1-reap.sh"
  git -C "$repo" commit -q -am "touch curated script"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "curated mapping selection with a .paths rule failed"
  assert_contains "$out" "tests/fm-tier1-reap.test.sh" "a .paths rule must not suppress the curated mapping"

  printf '# touch\n' >>"$repo/tests/manifests/weight-hints.tsv"
  git -C "$repo" commit -q -am "touch hints"
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --changed --base HEAD~1 --list) \
    || fail "weight-hints.tsv --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "weight-hints change must select manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "weight-hints change must select CI workflow suite"

  pass "per-family .paths and weight-hints.tsv drive --changed selection without touching bin/fm-test-run.sh"
}

make_refresh_fixture() {
  local repo=$1 name
  mkdir -p "$repo/bin" "$repo/tests/manifests"
  cp "$REFRESHER" "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp -R "$ROOT/tests/manifests/families" "$repo/tests/manifests/"
  for name in fm-brief fm-lint fm-gated; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  cat >"$repo/tests/manifests/weight-hints.tsv" <<'EOF'
# existing hints
portable-serial	tests/fm-brief.test.sh	1000
portable-serial	tests/fm-lint.test.sh	2000
portable-serial	tests/fm-gated.test.sh	5000
portable-serial	tests/fm-deleted-nonexistent.test.sh	3000
EOF
}

test_refresh_test_hints_script() {
  local tmp repo art hints out content rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-test.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  hints="$repo/tests/manifests/weight-hints.tsv"
  art="$tmp/artifacts"
  mkdir -p "$art/run1" "$art/run2" "$art/run3"
  cat >"$art/run1/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 1500, "exit": 0, "gate_skip": false},
    {"path": "tests/fm-lint.test.sh", "duration_ms": 99999, "exit": 1, "gate_skip": false},
    {"path": "tests/fm-gated.test.sh", "duration_ms": 12, "exit": 0, "gate_skip": true}
  ]
}
EOF
  cat >"$art/run2/fm-test-timing-portable-serial-1.json" <<'EOF'
{
  "selection": "lane=portable-serial-1of14",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 2400, "exit": 0, "gate_skip": false}
  ]
}
EOF
  cat >"$art/run3/fm-test-timing-pr-changed.json" <<'EOF'
{
  "selection": "changed:base=HEAD^1;exclude-family=real-herdr-gated",
  "scripts": [
    {"path": "tests/fm-brief.test.sh", "duration_ms": 77777, "exit": 0, "gate_skip": false}
  ]
}
EOF

  out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" --dry-run) \
    || fail "dry-run refresh failed"
  assert_contains "$out" "dry_run=1" "dry-run must report dry_run=1"
  assert_contains "$(cat "$hints")" "tests/fm-brief.test.sh	1000" "dry-run must not mutate hints file"

  for flag in "--hints-file $hints" --no-check-coverage --no-prune; do
    # shellcheck disable=SC2086
    if out=$(bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" --dry-run $flag 2>&1); then
      fail "refresher must refuse the removed $flag bypass"
    fi
    assert_contains "$out" "unknown argument" "removed $flag bypass must be refused as unknown"
  done

  rc=0
  out=$(FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-refresh-test-hints.sh" --input-dir "$art" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "refresh must fail when the refreshed hints do not pass --check-coverage: $out"
  content=$(cat "$hints")
  assert_contains "$content" "portable-serial	tests/fm-brief.test.sh	2400" "must take max successful duration"
  assert_contains "$content" "portable-serial	tests/fm-lint.test.sh	2000" "must exclude failed exit!=0 sample and keep prior hint"
  assert_contains "$content" "portable-serial	tests/fm-gated.test.sh	5000" "must exclude gate-skipped sample and keep prior hint"
  if printf '%s\n' "$content" | grep -Fq '77777'; then
    fail "a non-lane selection excluding real-herdr-gated must not be read as a lane sample"
  fi
  if printf '%s\n' "$content" | grep -Fq 'fm-deleted-nonexistent.test.sh'; then
    fail "must prune hints for deleted tests"
  fi

  pass "bin/fm-refresh-test-hints.sh takes max green samples, excludes failures and gate skips, reads only lane selections, prunes deleted tests, and checks coverage"
}

test_refresh_test_hints_from_github() {
  local tmp repo stub out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-refresh-hints-gh.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  make_refresh_fixture "$repo"
  stub="$tmp/stub"
  mkdir -p "$stub"
  cat >"$stub/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "run list") printf '%s\n' 101 102 ;;
  "run download")
    rid=$3 dir="" gate=false
    while [ "$#" -gt 0 ]; do
      [ "$1" = --dir ] && dir=$2
      shift
    done
    if [ "$rid" = "${GH_STUB_FAIL_RUN:-}" ]; then
      echo "stub download failure" >&2
      exit 1
    fi
    [ "$rid" = "${GH_STUB_SKIP_RUN:-}" ] && gate=true
    mkdir -p "$dir/fm-test-timing-portable-serial-1"
    printf '{"selection":"lane=portable-serial-1of14","scripts":[{"path":"tests/fm-brief.test.sh","duration_ms":%s,"exit":0,"gate_skip":%s}]}\n' \
      "${rid}0" "$gate" >"$dir/fm-test-timing-portable-serial-1/fm-test-timing-portable-serial-1.json"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$stub/gh"

  out=$(PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github --dry-run 2>&1) \
    || fail "--from-github without --repo failed: $out"
  assert_contains "$out" "branch=main runs=101 102" "--from-github must report the aggregated run IDs"
  assert_contains "$out" "used=2" "--from-github must aggregate every selected run"

  rc=0
  out=$(GH_STUB_FAIL_RUN=102 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github --dry-run 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a failed run download must fail the refresh: $out"
  assert_contains "$out" "failed to download timing artifacts for run 102" "download refusal must name the run"

  rc=0
  out=$(GH_STUB_SKIP_RUN=101 PATH="$stub:$PATH" bash "$repo/bin/fm-refresh-test-hints.sh" --from-github --dry-run 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a selected run with no usable timing record must fail the refresh: $out"
  assert_contains "$out" "no usable successful timing records for run(s): 101" "unusable-run refusal must name the run"

  pass "bin/fm-refresh-test-hints.sh --from-github reports provenance and requires usable timings from every selected run"
}

test_family_index_is_injective() {
  local tmp repo out
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-family-index.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm_brief.test.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family pure-contract-unit --list) \
    || fail "--family pure-contract-unit --list failed"
  assert_contains "$out" "tests/fm-brief.test.sh" "listed member must stay in its family"
  if printf '%s\n' "$out" | grep -Fxq 'tests/fm_brief.test.sh'; then
    fail "an unlisted fm_brief.test.sh must not inherit fm-brief.test.sh's family"
  fi
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --family unclassified --list) \
    || fail "--family unclassified --list failed"
  assert_contains "$out" "tests/fm_brief.test.sh" "an unlisted script must stay unclassified"

  pass "family manifest lookup keeps distinct basenames distinct"
}

test_manifests_check_out_with_lf() {
  local attrs
  attrs=$(git -C "$ROOT" check-attr eol -- tests/manifests/weight-hints.tsv \
    tests/manifests/families/pure-contract-unit.tests tests/manifests/families/pure-contract-unit.paths)
  assert_contains "$attrs" "tests/manifests/weight-hints.tsv: eol: lf" "weight-hints.tsv must check out with LF"
  assert_contains "$attrs" "tests/manifests/families/pure-contract-unit.tests: eol: lf" ".tests manifests must check out with LF"
  assert_contains "$attrs" "tests/manifests/families/pure-contract-unit.paths: eol: lf" ".paths manifests must check out with LF"
  pass "test manifests are pinned to LF line endings"
}

test_manifest_validation_fails_closed
test_manifest_paths_and_changed_selection
test_refresh_test_hints_script
test_refresh_test_hints_from_github
test_family_index_is_injective
test_manifests_check_out_with_lf
