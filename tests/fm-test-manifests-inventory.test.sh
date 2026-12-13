#!/usr/bin/env bash
# Contract tests for the fault modes of the externalized test manifests and for
# bin/fm_repo_inventory.py's changed-source resolution. The base manifest
# fixtures live in tests/fm-test-manifests.test.sh; this companion keeps the
# fault matrix, import-form, edge-boundary, degraded-scan, and lint-hint fallback
# cases beside it without exceeding the test-file size ceiling.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
TMP_BASE=${TMPDIR:-/tmp}
TMP_BASE=${TMP_BASE%/}

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"

test_manifest_faults_fail_closed_in_both_modes() {
  local tmp repo out
  tmp=$(mktemp -d "${TMP_BASE}/fm-manifest-faults.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  local name
  for name in fm-brief fm-test-manifests fm-lint fm-ci-workflow; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
    chmod +x "$repo/tests/$name.test.sh"
  done
  chmod +x "$repo/bin/fm-test-run.sh"
  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  reset_manifests() {
    rm -rf "$repo/tests/manifests"
    cp -R "$ROOT/tests/manifests" "$repo/tests/"
  }

  run_coverage() { FM_CPU_PASS_HELD=0 bash "$repo/bin/fm-test-run.sh" --check-coverage 2>&1; }
  run_changed() { (cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list 2>&1); }

  expect_both_refuse() {  # <label> <needle>
    local label=$1 needle=$2
    if out=$(run_coverage); then
      fail "$label must fail --check-coverage: $out"
    fi
    assert_contains "$out" "$needle" "$label refusal under --check-coverage must name the manifest"
    if out=$(run_changed); then
      fail "$label must fail --changed: $out"
    fi
    assert_contains "$out" "$needle" "$label refusal under --changed must name the manifest"
  }

  local rules="$repo/tests/manifests/path-rules.tsv" hints="$repo/tests/manifests/lint-weight-hints.tsv"

  reset_manifests
  rm -f "$rules"
  expect_both_refuse "a missing path-rules.tsv" "path-rules.tsv"
  reset_manifests
  : >"$rules"
  expect_both_refuse "an empty path-rules.tsv" "path-rules.tsv"
  reset_manifests
  chmod 000 "$rules"
  expect_both_refuse "an unreadable path-rules.tsv" "path-rules.tsv"
  reset_manifests
  printf 'bin/fm-x.sh\tpure-contract-unit\r\n' >"$rules"
  expect_both_refuse "a CRLF path-rules.tsv" "path-rules"
  reset_manifests
  printf 'bin/fm-x.sh\n' >"$rules"
  expect_both_refuse "a bad-column path rule" "path-rules"
  reset_manifests
  printf 'bin/fm x.sh\tpure-contract-unit\n' >"$rules"
  expect_both_refuse "a whitespace path glob" "path-rules"
  reset_manifests
  printf '%s\n%s\n' "bin/fm-x.sh	pure-contract-unit" "bin/fm-x.sh	pure-contract-unit" >"$rules"
  expect_both_refuse "a duplicate path rule" "path-rules"
  reset_manifests
  printf 'bin/fm-x.sh\t@bogus\n' >"$rules"
  expect_both_refuse "an invalid @ token" "path-rules"
  reset_manifests
  printf 'bin/fm-x.sh\tpure-contract-unt\n' >"$rules"
  expect_both_refuse "an unknown family target" "path-rules"
  reset_manifests
  printf 'bin/fm-x.sh\t__script__:fm-absent.test.sh\n' >"$rules"
  if out=$(run_coverage); then
    fail "a missing __script__ target must fail --check-coverage: $out"
  fi
  assert_contains "$out" "invalid curated path rule" "a missing __script__ target must name the invalid rule"
  reset_manifests

  rm -f "$hints"
  if out=$(run_coverage); then fail "a missing lint-weight-hints.tsv must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "missing lint hints refusal must name the manifest"
  reset_manifests
  : >"$hints"
  if out=$(run_coverage); then fail "an empty lint-weight-hints.tsv must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "empty lint hints refusal must name the manifest"
  reset_manifests
  chmod 000 "$hints"
  if out=$(run_coverage); then fail "an unreadable lint-weight-hints.tsv must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "unreadable lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm-lint.sh\t600\r\n' >"$hints"
  if out=$(run_coverage); then fail "a CRLF lint-weight-hints.tsv must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "CRLF lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm-lint.sh\n' >"$hints"
  if out=$(run_coverage); then fail "a bad-column lint hint must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "bad-column lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm lint.sh\t600\n' >"$hints"
  if out=$(run_coverage); then fail "a whitespace lint hint path must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "whitespace lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm-lint.sh\t0600\n' >"$hints"
  if out=$(run_coverage); then fail "a leading-zero lint hint must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "leading-zero lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm-lint.sh\t0\n' >"$hints"
  if out=$(run_coverage); then fail "a zero lint hint must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "zero lint hints refusal must name the manifest"
  reset_manifests
  printf 'bin/fm-lint.sh\tabc\n' >"$hints"
  if out=$(run_coverage); then fail "a non-integer lint hint must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "non-integer lint hints refusal must name the manifest"
  reset_manifests
  printf '%s\n%s\n' "bin/fm-lint.sh	600" "bin/fm-lint.sh	700" >"$hints"
  if out=$(run_coverage); then fail "a duplicate lint hint path must fail --check-coverage: $out"; fi
  assert_contains "$out" "lint-weight-hints.tsv" "duplicate lint hints refusal must name the manifest"
  reset_manifests

  # Editing the manifests selects their owning suites, and nothing unrelated.
  printf '# touch\n' >>"$rules"
  git -C "$repo" commit -q -am "touch path rules"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD~1 --list) \
    || fail "path-rules.tsv --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "path-rules edit must select the manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "path-rules edit must select the CI workflow suite"
  assert_not_contains "$out" "tests/fm-brief.test.sh" "path-rules edit must not widen to unrelated suites"

  printf '# touch\n' >>"$hints"
  git -C "$repo" commit -q -am "touch lint hints"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD~1 --list) \
    || fail "lint-weight-hints.tsv --changed selection failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "lint hints edit must select the manifest suite"
  assert_contains "$out" "tests/fm-lint.test.sh" "lint hints edit must select the lint suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "lint hints edit must select the CI workflow suite"
  assert_not_contains "$out" "tests/fm-brief.test.sh" "lint hints edit must not widen to unrelated suites"

  pass "--check-coverage and --changed fail closed on every path-rules, lint-hint, and matched .paths fault"
}

test_python_import_forms_and_deleted_module_selection() {
  local tmp repo out rel
  tmp=$(mktemp -d "${TMP_BASE}/fm-import-forms.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin/fm_pkg" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"

  printf 'VALUE = 1\n' >"$repo/bin/fm_pkg/forms_mod.py"
  printf 'from fm_pkg.forms_mod import VALUE\n__all__ = ["VALUE"]\n' >"$repo/bin/fm_pkg/__init__.py"
  # Each supported import form lives in its own CLI, and each CLI has exactly
  # one suite that names it.
  printf 'import fm_pkg.forms_mod\nprint(fm_pkg.forms_mod.VALUE)\n' >"$repo/bin/fm-import-cli.py"
  printf 'from fm_pkg import forms_mod\nprint(forms_mod.VALUE)\n' >"$repo/bin/fm-frompkg-cli.py"
  printf 'from fm_pkg.forms_mod import VALUE\nprint(VALUE)\n' >"$repo/bin/fm-frommod-cli.py"
  printf 'from . import forms_mod\nprint(forms_mod.VALUE)\n' >"$repo/bin/fm_pkg/relative_cli.py"
  printf 'from .forms_mod import VALUE\nprint(VALUE)\n' >"$repo/bin/fm_pkg/relative_name.py"
  printf 'import importlib\nm = importlib.import_module("fm_pkg.forms_mod")\nprint(m.VALUE)\n' >"$repo/bin/fm-importlib-cli.py"
  local -a cli_tests=(
    "bin/fm-import-cli.py:fresh-import"
    "bin/fm-frompkg-cli.py:from-pkg"
    "bin/fm-frommod-cli.py:from-mod"
    "bin/fm_pkg/relative_cli.py:relative-pkg"
    "bin/fm_pkg/relative_name.py:relative-name"
    "bin/fm-importlib-cli.py:importlib"
  )
  for rel in ${cli_tests[@]+"${cli_tests[@]}"}; do
    printf '#!/usr/bin/env bash\necho %s\nexit 0\n' "${rel%%:*}" >"$repo/tests/fm-${rel##*:}.test.sh"
    chmod +x "$repo/tests/fm-${rel##*:}.test.sh"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/tests/fm-unrelated.test.sh"

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '\nVALUE = 2\n' >>"$repo/bin/fm_pkg/forms_mod.py"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a changed package module must select its importers: $out"
  for rel in ${cli_tests[@]+"${cli_tests[@]}"}; do
    assert_contains "$out" "tests/fm-${rel##*:}.test.sh" "a changed module must select the ${rel%%:*} importer's suite"
  done
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "package import discovery must not widen to unrelated suites"
  git -C "$repo" checkout -q -- bin/fm_pkg/forms_mod.py

  printf '\n__all__ = ["VALUE"]\n' >>"$repo/bin/fm_pkg/__init__.py"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a changed package __init__.py must select its importers: $out"
  assert_contains "$out" "tests/fm-fresh-import.test.sh" "an __init__.py edit must select a package importer's suite"
  assert_contains "$out" "tests/fm-relative-pkg.test.sh" "an __init__.py edit must select a relative importer's suite"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "__init__.py discovery must not widen to unrelated suites"
  git -C "$repo" checkout -q -- bin/fm_pkg/__init__.py

  git -C "$repo" rm -q bin/fm_pkg/forms_mod.py
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a deleted package module must select its surviving importers: $out"
  for rel in ${cli_tests[@]+"${cli_tests[@]}"}; do
    assert_contains "$out" "tests/fm-${rel##*:}.test.sh" "a deleted module must select the ${rel%%:*} importer's suite"
  done
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "deleted-module discovery must not widen to unrelated suites"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "a deleted package module must stay mapped under --changed-mapped-only: $out"
  for rel in ${cli_tests[@]+"${cli_tests[@]}"}; do
    assert_contains "$out" "tests/fm-${rel##*:}.test.sh" "mapped-only deletion must select the ${rel%%:*} importer's suite"
  done
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "mapped-only deletion must stay exact"

  pass "every Python import form, __init__ edit, and module deletion selects exactly its importing CLI's suite"
}

test_inventory_edge_boundaries_and_degraded_scans() {
  local tmp repo out rc
  tmp=$(mktemp -d "${TMP_BASE}/fm-inventory-edges.XXXXXX")
  # shellcheck disable=SC2064
  trap "chmod -R u+rwX '$tmp' 2>/dev/null; rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/tests/fm-unrelated.test.sh"
  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid

  make_chain() {  # <prefix> <edges>
    local prefix=$1 edges=$2 i
    for ((i = 0; i <= edges; i++)); do
      if [ "$i" -eq 0 ]; then
        printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/$prefix-b0.sh"
      else
        printf '#!/usr/bin/env bash\nsource bin/%s-b%d.sh\nexit 0\n' "$prefix" "$((i - 1))" >"$repo/bin/$prefix-b$i.sh"
      fi
      chmod +x "$repo/bin/$prefix-b$i.sh"
    done
    printf '#!/usr/bin/env bash\necho bin/%s-b%d.sh\nexit 0\n' "$prefix" "$edges" >"$repo/tests/fm-$prefix.test.sh"
    chmod +x "$repo/tests/fm-$prefix.test.sh"
  }

  select_changed() { (cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list 2>"$tmp/err"); }
  select_changed_mapped() { (cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list 2>"$tmp/err"); }
  expect_full_suite_fallback() {  # <label> <direct-consumer-test>
    local label=$1 consumer=$2
    rc=0
    out=$(select_changed) || rc=$?
    [ "$rc" -eq 0 ] || fail "$label must select the complete suite under --changed, got exit $rc"
    assert_contains "$out" "tests/fm-unrelated.test.sh" "$label must fall back to the complete suite under --changed"
    assert_contains "$out" "$consumer" "$label must keep the direct consumer under --changed"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must report the incomplete scan"
    rc=0
    out=$(select_changed_mapped) || rc=$?
    [ "$rc" -ne 0 ] || fail "$label must fail closed under --changed-mapped-only"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must name the degraded scan in mapped-only"
  }

  # Exactly four reverse bin/ edges is supported completely, including direct
  # test discovery of the fourth module.
  make_chain chain4 4
  git -C "$repo" add -A
  git -C "$repo" commit -q -m chain4
  printf '\nexit 0\n' >>"$repo/bin/chain4-b0.sh"
  out=$(select_changed) || fail "a four-edge chain must map without a degraded scan"
  assert_contains "$out" "tests/fm-chain4.test.sh" "a four-edge chain must select its exact consumer suite"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "a four-edge chain must not widen to the complete suite"
  out=$(select_changed_mapped) || fail "a four-edge chain must stay mapped under --changed-mapped-only"
  assert_contains "$out" "tests/fm-chain4.test.sh" "mapped-only four-edge selection must keep its consumer suite"
  git -C "$repo" checkout -q -- bin/chain4-b0.sh

  # A fifth edge overflows the supported depth and fails safe.
  make_chain chain5 5
  git -C "$repo" add -A
  git -C "$repo" commit -q -m chain5
  printf '\nexit 0\n' >>"$repo/bin/chain5-b0.sh"
  expect_full_suite_fallback "a five-edge chain" "tests/fm-chain5.test.sh"
  git -C "$repo" checkout -q -- bin/chain5-b0.sh

  # A cycle terminates and stays complete.
  printf '#!/usr/bin/env bash\nsource bin/cycle-b.sh\nexit 0\n' >"$repo/bin/cycle-a.sh"
  printf '#!/usr/bin/env bash\nsource bin/cycle-a.sh\nexit 0\n' >"$repo/bin/cycle-b.sh"
  printf '#!/usr/bin/env bash\necho bin/cycle-b.sh\nexit 0\n' >"$repo/tests/fm-cycle.test.sh"
  chmod +x "$repo/bin/cycle-a.sh" "$repo/bin/cycle-b.sh" "$repo/tests/fm-cycle.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m cycle
  printf '\nexit 0\n' >>"$repo/bin/cycle-a.sh"
  out=$(select_changed) || fail "a cyclic chain must terminate cleanly"
  assert_contains "$out" "tests/fm-cycle.test.sh" "a cycle must still select its consumer suite"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "a cycle must not be reported as a degraded scan"
  git -C "$repo" checkout -q -- bin/cycle-a.sh

  # Degraded scans force the full suite in --changed and refuse mapped-only.
  make_chain degraded 1
  git -C "$repo" add -A
  git -C "$repo" commit -q -m degraded
  printf '\nexit 0\n' >>"$repo/bin/degraded-b0.sh"

  cp "$ROOT/bin/fm_repo_inventory.py" "$tmp/inventory.py"
  printf '#!/usr/bin/env python3\nraise SystemExit(3)\n' >"$repo/bin/fm_repo_inventory.py"
  git -C "$repo" add bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m inventory-failure
  expect_full_suite_fallback "a nonzero inventory exit" "tests/fm-degraded.test.sh"
  cp "$tmp/inventory.py" "$repo/bin/fm_repo_inventory.py"
  git -C "$repo" add bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m restore-inventory

  printf 'def broken(:\n' >"$repo/bin/fm_bad_syntax.py"
  git -C "$repo" add bin/fm_bad_syntax.py
  git -C "$repo" commit -q -m syntax-error
  expect_full_suite_fallback "a SyntaxError in bin/" "tests/fm-degraded.test.sh"
  git -C "$repo" rm -q bin/fm_bad_syntax.py
  git -C "$repo" commit -q -m remove-syntax-error

  printf 'x = "\xff"\n' >"$repo/bin/fm_bad_unicode.py"
  git -C "$repo" add bin/fm_bad_unicode.py
  git -C "$repo" commit -q -m unicode-error
  expect_full_suite_fallback "a UnicodeError in bin/" "tests/fm-degraded.test.sh"
  git -C "$repo" rm -q bin/fm_bad_unicode.py
  git -C "$repo" commit -q -m remove-unicode-error

  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-bad-unreadable.sh"
  git -C "$repo" add bin/fm-bad-unreadable.sh
  git -C "$repo" commit -q -m unreadable-source
  chmod 000 "$repo/bin/fm-bad-unreadable.sh"
  expect_full_suite_fallback "an unreadable bin/ source" "tests/fm-degraded.test.sh"
  chmod 644 "$repo/bin/fm-bad-unreadable.sh"
  git -C "$repo" rm -q bin/fm-bad-unreadable.sh
  git -C "$repo" commit -q -m remove-unreadable-source

  pass "four-edge chains stay complete, five-edge chains and degraded scans fail safe, and cycles terminate"
}

test_lint_partition_hints_fall_back_without_losing_roots() {
  local tmp repo part selected all hints union
  tmp=$(mktemp -d "${TMP_BASE}/fm-lint-hint-faults.XXXXXX")
  # shellcheck disable=SC2064
  trap "chmod -R u+rwX '$tmp' 2>/dev/null; rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin/backends" "$repo/tests/manifests"
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-lint-cache.pl" "$ROOT/bin/fm-tools-lib.sh" \
    "$ROOT/bin/fm-tool.sh" "$ROOT/bin/fm-tools.tsv" "$repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/backends/noop.sh"
  local name
  for name in a b c d e f; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  hints="$repo/tests/manifests/lint-weight-hints.tsv"
  write_hints() {  # <eol> <weight-for-a>
    printf 'tests/a.test.sh\t%s%s' "$2" "$1" >"$hints"
    for name in b c d e f; do
      printf 'tests/%s.test.sh\t100%s' "$name" "$1" >>"$hints"
    done
    printf 'bin/fm-lint.sh\t1%sbin/fm-tools-lib.sh\t1%sbin/fm-tool.sh\t1%sbin/backends/noop.sh\t1%s' \
      "$1" "$1" "$1" "$1" >>"$hints"
  }

  all=$(cd "$repo" && CI=true bin/fm-lint.sh --list-files | LC_ALL=C sort)
  [ -n "$all" ] || fail "the lint fixture has no canonical roots"

  check_union() {  # <label>
    local label=$1 dup
    : >"$tmp/union"
    for part in 1of3 2of3 3of3; do
      selected=$(cd "$repo" && bin/fm-lint.sh --partition "$part" --list-files) \
        || fail "$label: partition $part refused the fixture"
      [ -n "$selected" ] || fail "$label: partition $part selected no roots"
      printf '%s\n' "$selected" >>"$tmp/union"
    done
    union=$(LC_ALL=C sort -u "$tmp/union")
    [ "$union" = "$all" ] || fail "$label: partitions lost or added canonical roots"
    dup=$(LC_ALL=C sort "$tmp/union" | uniq -d | wc -l | tr -d ' ')
    [ "$dup" = 0 ] || fail "$label: partitions duplicated $dup roots"
    assert_contains "$union" "tests/a.test.sh" "$label: the fallback root was dropped"
  }

  write_hints '' 600
  check_union "a complete hint table"

  write_hints $'\r\n' 600
  check_union "a CRLF hint table"

  write_hints '' 0600
  check_union "a leading-zero hint weight"

  chmod 000 "$hints"
  check_union "an unreadable hint table"
  chmod 644 "$hints"

  rm -f "$hints"
  check_union "a missing hint table"

  pass "lint partitions fall back to byte cost for CRLF, leading-zero, unreadable, and missing hints without losing roots"
}

fm_test_only

test_manifest_faults_fail_closed_in_both_modes
test_python_import_forms_and_deleted_module_selection
test_inventory_edge_boundaries_and_degraded_scans
test_lint_partition_hints_fall_back_without_losing_roots
