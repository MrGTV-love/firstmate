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
  cp "$RUNNER" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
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

  reset_manifests; rm -f "$rules"; expect_both_refuse "a missing path-rules.tsv" "path-rules.tsv"
  reset_manifests; : >"$rules"; expect_both_refuse "an empty path-rules.tsv" "path-rules.tsv"
  reset_manifests; chmod 000 "$rules"; expect_both_refuse "an unreadable path-rules.tsv" "path-rules.tsv"
  reset_manifests; printf 'bin/fm-x.sh\tpure-contract-unit\r\n' >"$rules"; expect_both_refuse "a CRLF path-rules.tsv" "path-rules"
  reset_manifests; printf 'bin/fm-x.sh\n' >"$rules"; expect_both_refuse "a bad-column path rule" "path-rules"
  reset_manifests; printf 'bin/fm x.sh\tpure-contract-unit\n' >"$rules"; expect_both_refuse "a whitespace path glob" "path-rules"
  reset_manifests; printf '%s\n%s\n' "bin/fm-x.sh	pure-contract-unit" "bin/fm-x.sh	pure-contract-unit" >"$rules"; expect_both_refuse "a duplicate path rule" "path-rules"
  reset_manifests; printf 'bin/fm-x.sh\t@bogus\n' >"$rules"; expect_both_refuse "an invalid @ token" "path-rules"
  reset_manifests; printf 'bin/fm-x.sh\tpure-contract-unt\n' >"$rules"; expect_both_refuse "an unknown family target" "path-rules"
  reset_manifests
  printf 'bin/fm-x.sh\t__script__:fm-absent.test.sh\n' >"$rules"
  if out=$(run_coverage); then
    fail "a missing __script__ target must fail --check-coverage: $out"
  fi
  assert_contains "$out" "invalid curated path rule" "a missing __script__ target must name the invalid rule"
  reset_manifests

  expect_cov_hint_fault() {
    if out=$(run_coverage); then fail "$1 must fail --check-coverage: $out"; fi
    assert_contains "$out" "lint-weight-hints.tsv" "$1 refusal must name the manifest"
    reset_manifests
  }
  rm -f "$hints"; expect_cov_hint_fault "a missing lint-weight-hints.tsv"
  : >"$hints"; expect_cov_hint_fault "an empty lint-weight-hints.tsv"
  chmod 000 "$hints"; expect_cov_hint_fault "an unreadable lint-weight-hints.tsv"
  printf 'bin/fm-lint.sh\t600\r\n' >"$hints"; expect_cov_hint_fault "a CRLF lint-weight-hints.tsv"
  printf 'bin/fm-lint.sh\n' >"$hints"; expect_cov_hint_fault "a bad-column lint hint"
  printf 'bin/fm lint.sh\t600\n' >"$hints"; expect_cov_hint_fault "a whitespace lint hint path"
  printf 'bin/fm-lint.sh\t0600\n' >"$hints"; expect_cov_hint_fault "a leading-zero lint hint"
  printf 'bin/fm-lint.sh\t0\n' >"$hints"; expect_cov_hint_fault "a zero lint hint"
  printf 'bin/fm-lint.sh\t-5\n' >"$hints"; expect_cov_hint_fault "a negative lint hint"
  printf 'bin/fm-lint.sh\tabc\n' >"$hints"; expect_cov_hint_fault "a non-integer lint hint"
  printf '%s\n%s\n' "bin/fm-lint.sh	600" "bin/fm-lint.sh	700" >"$hints"; expect_cov_hint_fault "a duplicate lint hint path"

  # Editing the manifests selects their owning suites, and nothing unrelated.
  printf '# touch\n' >>"$rules"; git -C "$repo" commit -q -am "touch path rules"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD~1 --list) || fail "path-rules.tsv --changed failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "path-rules edit must select the manifest suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "path-rules edit must select the CI workflow suite"
  assert_not_contains "$out" "tests/fm-brief.test.sh" "path-rules edit must not widen to unrelated suites"
  printf '# touch\n' >>"$hints"; git -C "$repo" commit -q -am "touch lint hints"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD~1 --list) || fail "lint-weight-hints.tsv --changed failed"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "lint hints edit must select the manifest suite"
  assert_contains "$out" "tests/fm-lint.test.sh" "lint hints edit must select the lint suite"
  assert_contains "$out" "tests/fm-ci-workflow.test.sh" "lint hints edit must select the CI workflow suite"
  assert_not_contains "$out" "tests/fm-brief.test.sh" "lint hints edit must not widen to unrelated suites"

  pass "--check-coverage and --changed fail closed on every path-rules, lint-hint, and matched .paths fault"
}

test_python_import_forms_and_deleted_module_selection() {
  local tmp repo out i j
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

  # The package re-exports nothing, so each CLI can only reach its own module
  # through the import form it exercises.
  : >"$repo/bin/fm_pkg/__init__.py"
  for i in 1 2 3 4 5 6; do
    printf 'VALUE = %s\n' "$i" >"$repo/bin/fm_pkg/m$i.py"
  done
  printf 'import fm_pkg.m1\nprint(fm_pkg.m1.VALUE)\n' >"$repo/bin/fm-import-cli.py"
  printf 'from fm_pkg import m2\nprint(m2.VALUE)\n' >"$repo/bin/fm-frompkg-cli.py"
  printf 'from fm_pkg.m3 import VALUE\nprint(VALUE)\n' >"$repo/bin/fm-frommod-cli.py"
  printf 'from . import m4\nprint(m4.VALUE)\n' >"$repo/bin/fm_pkg/relative_cli.py"
  printf 'from .m5 import VALUE\nprint(VALUE)\n' >"$repo/bin/fm_pkg/relative_name.py"
  printf 'import importlib\nm = importlib.import_module("fm_pkg.m6")\nprint(m.VALUE)\n' >"$repo/bin/fm-importlib-cli.py"
  local -a form_clis=(
    bin/fm-import-cli.py
    bin/fm-frompkg-cli.py
    bin/fm-frommod-cli.py
    bin/fm_pkg/relative_cli.py
    bin/fm_pkg/relative_name.py
    bin/fm-importlib-cli.py
  )
  local -a form_tests=(
    fm-fresh-import
    fm-from-pkg
    fm-from-mod
    fm-relative-pkg
    fm-relative-name
    fm-importlib
  )
  for i in 0 1 2 3 4 5; do
    printf '#!/usr/bin/env bash\necho %s\nexit 0\n' "${form_clis[$i]}" >"$repo/tests/${form_tests[$i]}.test.sh"
    chmod +x "$repo/tests/${form_tests[$i]}.test.sh"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/tests/fm-unrelated.test.sh"

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  # Each form is proven independently: a change to m<i> selects only the CLI
  # that reaches it through that one form.
  for i in 0 1 2 3 4 5; do
    printf '\nVALUE = 20\n' >>"$repo/bin/fm_pkg/m$((i + 1)).py"
    out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
      || fail "a changed m$((i + 1)) module must select its importer: $out"
    assert_contains "$out" "tests/${form_tests[$i]}.test.sh" "m$((i + 1)) must select the ${form_clis[$i]} importer's suite"
    for j in 0 1 2 3 4 5; do
      [ "$j" -eq "$i" ] && continue
      assert_not_contains "$out" "tests/${form_tests[$j]}.test.sh" \
        "m$((i + 1)) must not select the unrelated ${form_clis[$j]} importer's suite"
    done
    assert_not_contains "$out" "tests/fm-unrelated.test.sh" "an import form must not widen to unrelated suites"
    git -C "$repo" checkout -q -- "bin/fm_pkg/m$((i + 1)).py"
  done

  printf '\n# marker\n' >>"$repo/bin/fm_pkg/__init__.py"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a changed package __init__.py must select its importers: $out"
  for i in 0 1 2 3 4 5; do
    assert_contains "$out" "tests/${form_tests[$i]}.test.sh" "an __init__.py edit must select every package importer's suite"
  done
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "__init__.py discovery must not widen to unrelated suites"
  git -C "$repo" checkout -q -- bin/fm_pkg/__init__.py

  git -C "$repo" rm -q bin/fm_pkg/m3.py
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a deleted package module must select its surviving importer: $out"
  assert_contains "$out" "tests/fm-from-mod.test.sh" "a deleted m3 must select its importer's suite"
  assert_not_contains "$out" "tests/fm-fresh-import.test.sh" "a deleted m3 must stay exact"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "deleted-module discovery must not widen to unrelated suites"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "a deleted package module must stay mapped under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-from-mod.test.sh" "mapped-only deletion must select its importer's suite"
  assert_not_contains "$out" "tests/fm-fresh-import.test.sh" "mapped-only deletion must stay exact"
  git -C "$repo" commit -q -m delete-m3

  # Nested subpackage initializer with both a competing direct consumer and a
  # relative-import CLI inside bin/fm_pkg/sub/ (whose text never names fm_pkg.sub).
  mkdir -p "$repo/bin/fm_pkg/sub"
  : >"$repo/bin/fm_pkg/sub/__init__.py"
  printf 'LEAF = 9\n' >"$repo/bin/fm_pkg/sub/leaf.py"
  printf 'from .leaf import LEAF\nprint(LEAF)\n' >"$repo/bin/fm_pkg/sub/cli.py"
  printf '#!/usr/bin/env bash\necho bin/fm_pkg/sub/__init__.py\nexit 0\n' >"$repo/tests/fm-sub-init-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm_pkg/sub/cli.py\nexit 0\n' >"$repo/tests/fm-sub-cli.test.sh"
  chmod +x "$repo/tests/fm-sub-init-direct.test.sh" "$repo/tests/fm-sub-cli.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m nested-subpkg
  printf '\n# nested init change\n' >>"$repo/bin/fm_pkg/sub/__init__.py"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a nested subpackage __init__.py edit must select cleanly: $out"
  assert_contains "$out" "tests/fm-sub-init-direct.test.sh" "nested __init__.py must keep its direct competing consumer"
  assert_contains "$out" "tests/fm-sub-cli.test.sh" "nested __init__.py must select its relative-import subpackage CLI"
  assert_not_contains "$out" "tests/fm-fresh-import.test.sh" "nested __init__.py must not widen to sibling top-level package importers"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "nested __init__.py must not fall back to the complete suite"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "nested __init__.py edit must succeed under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-sub-init-direct.test.sh" "mapped-only must keep direct nested __init__.py consumer"
  assert_contains "$out" "tests/fm-sub-cli.test.sh" "mapped-only must select relative-import subpackage CLI"
  git -C "$repo" checkout -q -- bin/fm_pkg/sub/__init__.py

  # Python subprocess path literal (Path(__file__).parent / "backends/fm-helper.sh"
  # and segmented / "backends" / "fm-seg.sh") with a competing direct consumer AND
  # an unrelated same-basename bin/other/fm-helper.sh control.
  mkdir -p "$repo/bin/backends" "$repo/bin/other"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/backends/fm-helper.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/other/fm-helper.sh"
  printf 'from pathlib import Path\np = Path(__file__).parent / "backends/fm-helper.sh"\n' >"$repo/bin/fm-launcher.py"
  printf 'from pathlib import Path\np = Path(__file__).parent / "other" / "fm-helper.sh"\n' >"$repo/bin/fm-other-launcher.py"
  printf '#!/usr/bin/env bash\necho bin/backends/fm-helper.sh\nexit 0\n' >"$repo/tests/fm-helper-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-launcher.py\nexit 0\n' >"$repo/tests/fm-launcher.test.sh"
  printf '#!/usr/bin/env bash\necho bin/other/fm-helper.sh\nexit 0\n' >"$repo/tests/fm-other-helper.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-other-launcher.py\nexit 0\n' >"$repo/tests/fm-other-launcher.test.sh"
  chmod +x "$repo/bin/backends/fm-helper.sh" "$repo/bin/other/fm-helper.sh" \
    "$repo/tests/fm-helper-direct.test.sh" "$repo/tests/fm-launcher.test.sh" \
    "$repo/tests/fm-other-helper.test.sh" "$repo/tests/fm-other-launcher.test.sh"
  git -C "$repo" add -A && git -C "$repo" commit -q -m py-nested-script-literals
  printf '# edit\n' >>"$repo/bin/backends/fm-helper.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) || fail "py nested script literal --changed failed"
  assert_contains "$out" "tests/fm-helper-direct.test.sh" "py nested literal must keep direct competing consumer"
  assert_contains "$out" "tests/fm-launcher.test.sh" "py nested literal must select Path(__file__).parent launcher"
  assert_not_contains "$out" "tests/fm-other-helper.test.sh" "py nested literal must not conflate bin/other/fm-helper.sh"
  assert_not_contains "$out" "tests/fm-other-launcher.test.sh" "py nested literal must not conflate bin/other/ launcher"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "py nested literal must not widen to full suite"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) || fail "py nested script literal mapped-only failed"
  assert_contains "$out" "tests/fm-helper-direct.test.sh" "mapped-only must keep direct consumer"
  assert_contains "$out" "tests/fm-launcher.test.sh" "mapped-only must select Path(__file__).parent launcher"
  assert_not_contains "$out" "tests/fm-other-launcher.test.sh" "mapped-only must not conflate same-basename other dir"
  git -C "$repo" checkout -q -- bin/backends/fm-helper.sh

  # Deep nested Python launcher (bin/a/b/launcher.py) traversing 3+ parents
  # via Path(__file__).parent.parent.parent / "fm-top-helper.sh" and .parents[2]
  mkdir -p "$repo/bin/a/b"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-top-helper.sh"
  printf 'from pathlib import Path\np = Path(__file__).parent.parent.parent / "fm-top-helper.sh"\n' >"$repo/bin/a/b/launcher.py"
  printf 'from pathlib import Path\np = Path(__file__).parents[2] / "fm-top-helper.sh"\n' >"$repo/bin/a/b/parents_launcher.py"
  printf '#!/usr/bin/env bash\necho bin/fm-top-helper.sh\nexit 0\n' >"$repo/tests/fm-top-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/a/b/launcher.py\nexit 0\n' >"$repo/tests/fm-deep-parent-launcher.test.sh"
  printf '#!/usr/bin/env bash\necho bin/a/b/parents_launcher.py\nexit 0\n' >"$repo/tests/fm-deep-parents-idx.test.sh"
  chmod +x "$repo/bin/fm-top-helper.sh" "$repo/tests/fm-top-direct.test.sh" \
    "$repo/tests/fm-deep-parent-launcher.test.sh" "$repo/tests/fm-deep-parents-idx.test.sh"
  git -C "$repo" add -A && git -C "$repo" commit -q -m deep-parent-traversals
  printf '# edit\n' >>"$repo/bin/fm-top-helper.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) || fail "deep parent traversal --changed failed"
  assert_contains "$out" "tests/fm-top-direct.test.sh" "deep traversal must keep direct consumer"
  assert_contains "$out" "tests/fm-deep-parent-launcher.test.sh" "deep .parent.parent.parent must reach top-level bin/fm-top-helper.sh"
  assert_contains "$out" "tests/fm-deep-parents-idx.test.sh" "deep .parents[2] must reach top-level bin/fm-top-helper.sh"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "deep traversal must stay exact"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) || fail "deep parent traversal mapped-only failed"
  assert_contains "$out" "tests/fm-top-direct.test.sh" "mapped-only must keep direct consumer"
  assert_contains "$out" "tests/fm-deep-parent-launcher.test.sh" "mapped-only must select .parent.parent.parent launcher"
  assert_contains "$out" "tests/fm-deep-parents-idx.test.sh" "mapped-only must select .parents[2] launcher"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "mapped-only deep traversal must stay exact"
  git -C "$repo" checkout -q -- bin/fm-top-helper.sh

  pass "every isolated Python import form, __init__ edit, and module deletion selects exactly its importing CLI's suite"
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

  # A curated bin/ path that also has a families/*.paths row keeps both
  # mappings, and a healthy scanner adds no degraded signal.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-tier1-reap.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-tier1-reap.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-brief.test.sh"
  chmod +x "$repo/bin/fm-tier1-reap.sh" "$repo/tests/fm-tier1-reap.test.sh" "$repo/tests/fm-brief.test.sh"
  printf 'bin/fm-tier1-reap.sh\t__script__:fm-brief.test.sh\n' >"$repo/tests/manifests/families/pure-contract-unit.paths"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m curated-paths-fixture
  printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
  out=$(select_changed) || fail "a curated bin path with a .paths row must select cleanly"
  assert_contains "$out" "tests/fm-tier1-reap.test.sh" "the curated mapping must survive a .paths row"
  assert_contains "$out" "tests/fm-brief.test.sh" "the .paths mapping must add to the curated mapping"
  if grep -Fq 'incomplete dependency scan' "$tmp/err"; then
    fail "a healthy scanner must not report an incomplete scan for a curated .paths path"
  fi
  out=$(select_changed_mapped) || fail "a curated .paths bin path must stay mapped under --changed-mapped-only"
  assert_contains "$out" "tests/fm-tier1-reap.test.sh" "mapped-only must keep the curated mapping"
  assert_contains "$out" "tests/fm-brief.test.sh" "mapped-only must keep the additive .paths mapping"
  git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh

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

  # A fifth edge overflows the supported depth and fails safe, even when the
  # changed module also has a valid families/*.paths row.
  make_chain chain5 5
  printf 'bin/chain5-b0.sh\t__script__:fm-chain5.test.sh\n' >>"$repo/tests/manifests/families/pure-contract-unit.paths"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m chain5
  printf '\nexit 0\n' >>"$repo/bin/chain5-b0.sh"
  expect_full_suite_fallback "a five-edge chain" "tests/fm-chain5.test.sh"
  git -C "$repo" checkout -q -- bin/chain5-b0.sh

  # An uncurated five-edge chain with no .paths row also fails safe.
  make_chain chain6 5
  git -C "$repo" add -A
  git -C "$repo" commit -q -m chain6
  printf '\nexit 0\n' >>"$repo/bin/chain6-b0.sh"
  expect_full_suite_fallback "an uncurated five-edge chain" "tests/fm-chain6.test.sh"
  git -C "$repo" checkout -q -- bin/chain6-b0.sh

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
  # A curated bin path whose .paths row also matches must still surface the
  # degraded scan, or mapped-only would succeed with a partial selection.
  git -C "$repo" checkout -q -- bin/degraded-b0.sh
  printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
  expect_full_suite_fallback "a curated .paths bin path under a broken scanner" "tests/fm-tier1-reap.test.sh"
  git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh
  # Keep one live bin/ change for the remaining fault cases.
  printf '\nexit 0\n' >>"$repo/bin/degraded-b0.sh"
  cp "$tmp/inventory.py" "$repo/bin/fm_repo_inventory.py"
  git -C "$repo" add bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m restore-inventory

  printf 'def broken(:\n' >"$repo/bin/fm_bad_syntax.py"
  git -C "$repo" add bin/fm_bad_syntax.py && git -C "$repo" commit -q -m syntax-error
  expect_full_suite_fallback "a SyntaxError in bin/" "tests/fm-degraded.test.sh"
  git -C "$repo" rm -q bin/fm_bad_syntax.py && git -C "$repo" commit -q -m remove-syntax-error
  printf 'x = "\xff"\n' >"$repo/bin/fm_bad_unicode.py"
  git -C "$repo" add bin/fm_bad_unicode.py && git -C "$repo" commit -q -m unicode-error
  expect_full_suite_fallback "a UnicodeError in bin/" "tests/fm-degraded.test.sh"
  git -C "$repo" rm -q bin/fm_bad_unicode.py && git -C "$repo" commit -q -m remove-unicode-error
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-bad-unreadable.sh"
  git -C "$repo" add bin/fm-bad-unreadable.sh && git -C "$repo" commit -q -m unreadable-source
  chmod 000 "$repo/bin/fm-bad-unreadable.sh"; expect_full_suite_fallback "an unreadable bin/ source" "tests/fm-degraded.test.sh"
  chmod 644 "$repo/bin/fm-bad-unreadable.sh"; git -C "$repo" rm -q bin/fm-bad-unreadable.sh && git -C "$repo" commit -q -m remove-unreadable-source

  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$repo/bin/fm_hidden_dir"
    printf '#!/usr/bin/env bash\nsource bin/degraded-b0.sh\nexit 0\n' >"$repo/bin/fm_hidden_dir/nested-consumer.sh"
    printf '#!/usr/bin/env bash\necho bin/fm_hidden_dir/nested-consumer.sh\nexit 0\n' >"$repo/tests/fm-hidden-dir.test.sh"
    chmod +x "$repo/bin/fm_hidden_dir/nested-consumer.sh" "$repo/tests/fm-hidden-dir.test.sh"
    git -C "$repo" add bin/fm_hidden_dir/nested-consumer.sh tests/fm-hidden-dir.test.sh
    git -C "$repo" commit -q -m nested-dir-consumer
    printf '\nexit 0\n' >>"$repo/bin/degraded-b0.sh"
    out=$(select_changed) || fail "healthy nested bin/ directory control must select cleanly"
    assert_contains "$out" "tests/fm-degraded.test.sh" "healthy control must keep direct consumer"
    assert_contains "$out" "tests/fm-hidden-dir.test.sh" "healthy control must discover nested directory consumer"
    assert_not_contains "$out" "tests/fm-unrelated.test.sh" "healthy control must not fall back to the full suite"
    out=$(select_changed_mapped) || fail "healthy nested bin/ directory control must succeed in mapped-only"
    assert_contains "$out" "tests/fm-hidden-dir.test.sh" "mapped-only healthy control must discover nested directory consumer"
    chmod 000 "$repo/bin/fm_hidden_dir"
    expect_full_suite_fallback "an unreadable bin/ subdirectory" "tests/fm-degraded.test.sh"
    chmod 755 "$repo/bin/fm_hidden_dir"
    git -C "$repo" checkout -q -- bin/degraded-b0.sh
    git -C "$repo" rm -rf -q bin/fm_hidden_dir tests/fm-hidden-dir.test.sh
    git -C "$repo" commit -q -m remove-nested-dir-consumer
    printf '\nexit 0\n' >>"$repo/bin/degraded-b0.sh"
  fi

  # A PATH without python3 must degrade the scan exactly like a scanner error.
  local nopy="$tmp/no-python3" tool tool_path
  mkdir -p "$nopy"
  for tool in bash sh git awk sed grep cut tr sort uniq wc mktemp rm mkdir cp mv cat ls \
    find head tail chmod date basename dirname readlink xargs env tee uname xcrun perl; do
    tool_path=$(command -v "$tool") || continue
    ln -sf "$tool_path" "$nopy/$tool"
  done
  printf '\nexit 0\n' >>"$repo/bin/degraded-b0.sh"
  rc=0
  out=$(cd "$repo" && PATH="$nopy" /bin/bash bin/fm-test-run.sh --changed --base HEAD --list 2>"$tmp/err") || rc=$?
  [ "$rc" -eq 0 ] || fail "a missing python3 must still select the complete suite under --changed, got exit $rc"
  assert_contains "$out" "tests/fm-unrelated.test.sh" "a missing python3 must fall back to the complete suite"
  assert_contains "$out" "tests/fm-degraded.test.sh" "a missing python3 must keep the direct consumer"
  assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "a missing python3 must report the degraded scan"
  rc=0
  out=$(cd "$repo" && PATH="$nopy" /bin/bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list 2>"$tmp/err") || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing python3 must fail closed under --changed-mapped-only"
  assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "mapped-only must name the missing-python3 degraded scan"
  git -C "$repo" checkout -q -- bin/degraded-b0.sh

  # A zero-match path under --changed-mapped-only is skipped cleanly.
  mkdir -p "$repo/src"
  printf '# note\n' >"$repo/src/zero-match.ts"
  git -C "$repo" add src/zero-match.ts
  git -C "$repo" commit -q -m zero-match-source
  printf '# changed\n' >>"$repo/src/zero-match.ts"
  rc=0
  out=$(select_changed_mapped) || rc=$?
  [ "$rc" -eq 0 ] || fail "a zero-match path must be skipped under --changed-mapped-only, got exit $rc"
  [ -z "$out" ] || fail "a zero-match path must select nothing under --changed-mapped-only: $out"
  assert_contains "$(cat "$tmp/err")" "no changed-test mapping for source path: src/zero-match.ts" \
    "mapped-only must name the zero-match path"
  git -C "$repo" checkout -q -- src/zero-match.ts

  pass "four-edge chains stay complete, five-edge chains and degraded scans fail safe, cycles terminate, and zero-match paths skip"
}

test_esm_typescript_chain_selects_dispatch_resolve() {
  local tmp repo out
  tmp=$(mktemp -d "${TMP_BASE}/fm-esm-chain.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"

  # The real shape: the journal is imported by a TypeScript level-5 module and
  # by an independently curated .mjs consumer. Only the scanned .ts edge reaches
  # the shell caller that dispatch-resolve owns.
  cat >"$repo/bin/fm-jev-attempt-journal.mjs" <<'MJS'
export function openAttemptJournal() {
  return {};
}
MJS
  cat >"$repo/bin/fm-dispatch-level5.ts" <<'TS'
import { openAttemptJournal } from "./fm-jev-attempt-journal.mjs";
export const journal = openAttemptJournal();
TS
  cat >"$repo/bin/fm-skill-pick.mjs" <<'MJS'
import { openAttemptJournal } from "./fm-jev-attempt-journal.mjs";
export const journal = openAttemptJournal();
MJS
  cat >"$repo/bin/fm-dispatch-resolve.sh" <<'SH'
#!/usr/bin/env bash
exec node "$ROOT/bin/fm-dispatch-level5.ts"
SH
  chmod +x "$repo/bin/fm-dispatch-resolve.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-dispatch-resolve.sh\nexit 0\n' >"$repo/tests/fm-dispatch-resolve.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-skill-pick.mjs\nexit 0\n' >"$repo/tests/fm-skill-pick.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/tests/fm-dispatch-resolve.test.sh" "$repo/tests/fm-skill-pick.test.sh" "$repo/tests/fm-unrelated.test.sh"

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  printf '\nexport const version = 2;\n' >>"$repo/bin/fm-jev-attempt-journal.mjs"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "the journal ESM chain must select cleanly: $out"
  assert_contains "$out" "tests/fm-dispatch-resolve.test.sh" \
    "a .mjs change must be discovered through its .ts consumer and shell caller"
  assert_contains "$out" "tests/fm-skill-pick.test.sh" \
    "the independently mapped .mjs consumer must stay selected"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "the ESM chain must stay exact"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "the journal ESM chain must stay mapped under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-dispatch-resolve.test.sh" \
    "mapped-only must keep the .ts to shell consumer chain"
  assert_contains "$out" "tests/fm-skill-pick.test.sh" "mapped-only must keep the independent .mjs consumer"
  git -C "$repo" checkout -q -- bin/fm-jev-attempt-journal.mjs

  # Extensionless TypeScript relative import (./fm-ts-extless) and TypeScript
  # .js-specifier resolution (./fm-ts-via-js.js -> bin/fm-ts-via-js.ts), each
  # paired with a competing direct consumer alongside the explicit-extension control.
  printf 'export const extlessVal = 1;\n' >"$repo/bin/fm-ts-extless.ts"
  printf 'export const viaJsVal = 2;\n' >"$repo/bin/fm-ts-via-js.ts"
  printf 'import { extlessVal } from "./fm-ts-extless";\nconsole.log(extlessVal);\n' >"$repo/bin/fm-extless-consumer.ts"
  printf 'import { viaJsVal } from "./fm-ts-via-js.js";\nconsole.log(viaJsVal);\n' >"$repo/bin/fm-via-js-consumer.ts"
  printf '#!/usr/bin/env bash\necho bin/fm-ts-extless.ts\nexit 0\n' >"$repo/tests/fm-extless-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-extless-consumer.ts\nexit 0\n' >"$repo/tests/fm-extless-consumer.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-ts-via-js.ts\nexit 0\n' >"$repo/tests/fm-via-js-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-via-js-consumer.ts\nexit 0\n' >"$repo/tests/fm-via-js-consumer.test.sh"
  chmod +x "$repo/tests/fm-extless-direct.test.sh" "$repo/tests/fm-extless-consumer.test.sh" \
    "$repo/tests/fm-via-js-direct.test.sh" "$repo/tests/fm-via-js-consumer.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m ts-specifier-fixtures

  printf 'export const extlessVal2 = 3;\n' >>"$repo/bin/fm-ts-extless.ts"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "extensionless TS specifier must select cleanly: $out"
  assert_contains "$out" "tests/fm-extless-direct.test.sh" "extensionless TS target must keep its direct consumer"
  assert_contains "$out" "tests/fm-extless-consumer.test.sh" "extensionless TS target must select its ./fm-ts-extless importer"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "extensionless TS target must stay exact"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "extensionless TS specifier must succeed under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-extless-direct.test.sh" "mapped-only must keep direct consumer for extensionless TS target"
  assert_contains "$out" "tests/fm-extless-consumer.test.sh" "mapped-only must select ./fm-ts-extless importer"
  git -C "$repo" checkout -q -- bin/fm-ts-extless.ts

  printf 'export const viaJsVal2 = 4;\n' >>"$repo/bin/fm-ts-via-js.ts"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "TypeScript .js-specifier import must resolve to .ts source: $out"
  assert_contains "$out" "tests/fm-via-js-direct.test.sh" ".js-specifier TS target must keep its direct consumer"
  assert_contains "$out" "tests/fm-via-js-consumer.test.sh" ".js-specifier TS target must select its ./fm-ts-via-js.js importer"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" ".js-specifier TS target must stay exact"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail ".js-specifier TS target must succeed under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-via-js-direct.test.sh" "mapped-only must keep direct consumer for .js-specifier TS target"
  assert_contains "$out" "tests/fm-via-js-consumer.test.sh" "mapped-only must select ./fm-ts-via-js.js importer"
  git -C "$repo" checkout -q -- bin/fm-ts-via-js.ts

  # Relative nested shell source (source "$(dirname "$0")/shared.sh") inside
  # bin/backends/ with a competing direct consumer AND a separate bin/other/shared.sh
  # directory that must never be conflated.
  mkdir -p "$repo/bin/backends" "$repo/bin/other"
  printf '#!/usr/bin/env bash\nSHARED_B=1\n' >"$repo/bin/backends/shared.sh"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/shared.sh"\necho "$SHARED_B"\n' >"$repo/bin/backends/tool.sh"
  printf '#!/usr/bin/env bash\nSHARED_O=2\n' >"$repo/bin/other/shared.sh"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/shared.sh"\necho "$SHARED_O"\n' >"$repo/bin/other/runner.sh"
  printf '#!/usr/bin/env bash\necho bin/backends/shared.sh\nexit 0\n' >"$repo/tests/fm-backends-shared-direct.test.sh"
  printf '#!/usr/bin/env bash\necho bin/backends/tool.sh\nexit 0\n' >"$repo/tests/fm-backends-tool.test.sh"
  printf '#!/usr/bin/env bash\necho bin/other/shared.sh\nexit 0\n' >"$repo/tests/fm-other-shared.test.sh"
  printf '#!/usr/bin/env bash\necho bin/other/runner.sh\nexit 0\n' >"$repo/tests/fm-other-runner.test.sh"
  chmod +x "$repo/bin/backends/shared.sh" "$repo/bin/backends/tool.sh" \
    "$repo/bin/other/shared.sh" "$repo/bin/other/runner.sh" \
    "$repo/tests/fm-backends-shared-direct.test.sh" "$repo/tests/fm-backends-tool.test.sh" \
    "$repo/tests/fm-other-shared.test.sh" "$repo/tests/fm-other-runner.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m nested-relative-shell-sources

  printf 'SHARED_B=10\n' >>"$repo/bin/backends/shared.sh"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "nested relative shell source must select cleanly: $out"
  assert_contains "$out" "tests/fm-backends-shared-direct.test.sh" "nested shell source must keep its direct competing consumer"
  assert_contains "$out" "tests/fm-backends-tool.test.sh" "nested shell source must select its dirname-relative consumer"
  assert_not_contains "$out" "tests/fm-other-shared.test.sh" "nested shell source must not conflate bin/other/shared.sh"
  assert_not_contains "$out" "tests/fm-other-runner.test.sh" "nested shell source must not conflate bin/other/runner.sh"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "nested shell source must not widen to the complete suite"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "nested relative shell source must succeed under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-backends-shared-direct.test.sh" "mapped-only must keep direct consumer"
  assert_contains "$out" "tests/fm-backends-tool.test.sh" "mapped-only must select dirname-relative consumer"
  assert_not_contains "$out" "tests/fm-other-runner.test.sh" "mapped-only must not conflate bin/other/"
  git -C "$repo" checkout -q -- bin/backends/shared.sh

  pass "a .mjs to .ts to .sh chain and directory-scoped relative nested shell sources select exact consumers without conflation"
}

test_curated_bin_scan_health_without_paths() {
  local tmp repo out rc nopy tool tool_path
  tmp=$(mktemp -d "${TMP_BASE}/fm-curated-scan.XXXXXX")
  # shellcheck disable=SC2064
  trap "chmod -R u+rwX '$tmp' 2>/dev/null; rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-tier1-reap.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-refresh-test-hints.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-tier1-reap.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-test-manifests.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/bin/fm-tier1-reap.sh" "$repo/bin/fm-refresh-test-hints.sh" \
    "$repo/tests/fm-tier1-reap.test.sh" "$repo/tests/fm-test-manifests.test.sh" "$repo/tests/fm-unrelated.test.sh"
  # No families/*.paths file exists: only the curated rule maps this path.
  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  select_changed() { (cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list 2>"$tmp/err"); }
  select_changed_mapped() { (cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list 2>"$tmp/err"); }

  healthy_only_curated() {
    printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
    rc=0
    out=$(select_changed) || rc=$?
    [ "$rc" -eq 0 ] || fail "a healthy curated bin scan must select cleanly, got exit $rc"
    [ "$out" = "tests/fm-tier1-reap.test.sh" ] \
      || fail "a healthy curated bin scan must select only its curated suite: $out"
    if grep -Fq 'incomplete dependency scan' "$tmp/err"; then
      fail "a healthy curated bin scan must not report an incomplete scan"
    fi
    rc=0
    out=$(select_changed_mapped) || rc=$?
    [ "$rc" -eq 0 ] || fail "a healthy curated bin scan must stay mapped, got exit $rc"
    [ "$out" = "tests/fm-tier1-reap.test.sh" ] \
      || fail "mapped-only must keep only the curated suite for a healthy scan: $out"
    git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh
  }

  degraded_scan_fails_closed() {  # <label>
    local label=$1
    printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
    rc=0
    out=$(select_changed) || rc=$?
    [ "$rc" -eq 0 ] || fail "$label must select the complete suite under --changed, got exit $rc"
    assert_contains "$out" "tests/fm-unrelated.test.sh" "$label must fall back to the complete suite"
    assert_contains "$out" "tests/fm-tier1-reap.test.sh" "$label must keep the curated suite"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must report the incomplete scan"
    rc=0
    out=$(select_changed_mapped) || rc=$?
    [ "$rc" -ne 0 ] || fail "$label must fail closed under --changed-mapped-only"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must name the degraded scan"
    git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh
  }

  healthy_only_curated

  # bin/fm-refresh-test-hints.sh routes through curated_path_rules + bin_scan_incomplete too.
  printf '\nexit 0\n' >>"$repo/bin/fm-refresh-test-hints.sh"
  out=$(select_changed) || fail "healthy fm-refresh-test-hints.sh must select cleanly"
  [ "$out" = "tests/fm-test-manifests.test.sh" ] \
    || fail "healthy fm-refresh-test-hints.sh must select only tests/fm-test-manifests.test.sh: $out"
  out=$(select_changed_mapped) || fail "healthy fm-refresh-test-hints.sh must succeed in mapped-only"
  [ "$out" = "tests/fm-test-manifests.test.sh" ] \
    || fail "mapped-only healthy fm-refresh-test-hints.sh must select only tests/fm-test-manifests.test.sh: $out"
  git -C "$repo" checkout -q -- bin/fm-refresh-test-hints.sh

  cp "$ROOT/bin/fm_repo_inventory.py" "$tmp/inventory.py"
  rm -f "$repo/bin/fm_repo_inventory.py"
  printf '\nexit 0\n' >>"$repo/bin/fm-refresh-test-hints.sh"
  rc=0; out=$(select_changed) || rc=$?
  [ "$rc" -eq 0 ] || fail "missing inventory on fm-refresh-test-hints.sh must fall back under --changed"
  assert_contains "$out" "tests/fm-unrelated.test.sh" "missing inventory on fm-refresh-test-hints.sh must select full suite"
  assert_contains "$out" "tests/fm-test-manifests.test.sh" "missing inventory on fm-refresh-test-hints.sh must keep mapped suite"
  rc=0; out=$(select_changed_mapped) || rc=$?
  [ "$rc" -ne 0 ] || fail "missing inventory on fm-refresh-test-hints.sh must fail closed under --changed-mapped-only"
  git -C "$repo" checkout -q -- bin/fm-refresh-test-hints.sh
  cp "$tmp/inventory.py" "$repo/bin/fm_repo_inventory.py"
  printf '#!/usr/bin/env python3\nraise SystemExit(3)\n' >"$repo/bin/fm_repo_inventory.py"
  git -C "$repo" add bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m inventory-failure
  degraded_scan_fails_closed "a nonzero inventory exit on a curated bin path"
  cp "$tmp/inventory.py" "$repo/bin/fm_repo_inventory.py"
  git -C "$repo" add bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m restore-inventory

  printf 'def broken(:\n' >"$repo/bin/fm_bad_syntax.py"
  git -C "$repo" add bin/fm_bad_syntax.py
  git -C "$repo" commit -q -m syntax-error
  degraded_scan_fails_closed "a SyntaxError on a curated bin path"
  printf '\nexit 0\n' >>"$repo/bin/fm-refresh-test-hints.sh"
  rc=0; out=$(select_changed) || rc=$?
  [ "$rc" -eq 0 ] && assert_contains "$out" "tests/fm-unrelated.test.sh" "SyntaxError with fm-refresh-test-hints.sh must fall back to full suite"
  rc=0; out=$(select_changed_mapped) || rc=$?
  [ "$rc" -ne 0 ] || fail "SyntaxError with fm-refresh-test-hints.sh must fail closed under --changed-mapped-only"
  git -C "$repo" checkout -q -- bin/fm-refresh-test-hints.sh
  git -C "$repo" rm -q bin/fm_bad_syntax.py
  git -C "$repo" commit -q -m remove-syntax-error

  # A PATH without python3 must degrade the curated scan too.
  nopy="$tmp/no-python3"
  mkdir -p "$nopy"
  for tool in bash sh git awk sed grep cut tr sort uniq wc mktemp rm mkdir cp mv cat ls \
    find head tail chmod date basename dirname readlink xargs env tee uname xcrun perl; do
    tool_path=$(command -v "$tool") || continue
    ln -sf "$tool_path" "$nopy/$tool"
  done
  printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
  rc=0
  out=$(cd "$repo" && PATH="$nopy" /bin/bash bin/fm-test-run.sh --changed --base HEAD --list 2>"$tmp/err") || rc=$?
  [ "$rc" -eq 0 ] || fail "a missing python3 on a curated bin path must select the complete suite, got exit $rc"
  assert_contains "$out" "tests/fm-unrelated.test.sh" "a missing python3 must fall back for a curated bin path"
  assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "a missing python3 must report the curated-path scan failure"
  rc=0
  out=$(cd "$repo" && PATH="$nopy" /bin/bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list 2>"$tmp/err") || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing python3 on a curated bin path must fail closed under --changed-mapped-only"
  git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh

  # An unreadable bin/ source is an OSError the health probe must catch.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-bad-unreadable.sh"
  git -C "$repo" add bin/fm-bad-unreadable.sh
  git -C "$repo" commit -q -m unreadable-source
  chmod 000 "$repo/bin/fm-bad-unreadable.sh"
  degraded_scan_fails_closed "an unreadable bin/ source on a curated bin path"
  chmod 644 "$repo/bin/fm-bad-unreadable.sh"
  git -C "$repo" rm -q bin/fm-bad-unreadable.sh
  git -C "$repo" commit -q -m remove-unreadable-source

  # A healthy tree still selects only the curated suite even when the
  # uncurated fanout of that path would overflow four edges: curated Stage 1
  # ownership is authoritative, and only a hard fault may widen it.
  printf '#!/usr/bin/env bash\nsource bin/fm-tier1-reap.sh\nexit 0\n' >"$repo/bin/fm-tier1-hop1.sh"
  printf '#!/usr/bin/env bash\nsource bin/fm-tier1-hop1.sh\nexit 0\n' >"$repo/bin/fm-tier1-hop2.sh"
  printf '#!/usr/bin/env bash\nsource bin/fm-tier1-hop2.sh\nexit 0\n' >"$repo/bin/fm-tier1-hop3.sh"
  printf '#!/usr/bin/env bash\nsource bin/fm-tier1-hop3.sh\nexit 0\n' >"$repo/bin/fm-tier1-hop4.sh"
  printf '#!/usr/bin/env bash\nsource bin/fm-tier1-hop4.sh\nexit 0\n' >"$repo/bin/fm-tier1-hop5.sh"
  printf '#!/usr/bin/env bash\necho bin/fm-tier1-hop5.sh\nexit 0\n' >"$repo/tests/fm-tier1-chain.test.sh"
  chmod +x "$repo/bin/fm-tier1-hop"*.sh "$repo/tests/fm-tier1-chain.test.sh"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m curated-hub-fanout
  printf '\nexit 0\n' >>"$repo/bin/fm-tier1-reap.sh"
  rc=0
  out=$(select_changed) || rc=$?
  [ "$rc" -eq 0 ] || fail "a healthy curated hub scan must select cleanly, got exit $rc"
  [ "$out" = "tests/fm-tier1-reap.test.sh" ] \
    || fail "a healthy curated hub change must keep only its curated suite: $out"
  if grep -Fq 'incomplete dependency scan' "$tmp/err"; then
    fail "a >4-edge fanout must not widen an authoritative curated Stage 1 rule"
  fi
  git -C "$repo" checkout -q -- bin/fm-tier1-reap.sh

  pass "a curated bin path checks hard scanner health without a .paths row: healthy keeps its exact suite even at >4-edge fanout, and each hard fault falls back"
}

test_deleted_unmapped_bin_rule_selects_independent_consumer() {
  local tmp repo out
  tmp=$(mktemp -d "${TMP_BASE}/fm-deleted-unmapped.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"

  # The Slack rule owns a curated suite set plus @unmapped-bin. A separate CLI
  # imports this module without any curated rule of its own.
  printf 'TOKEN = "x"\n' >"$repo/bin/fm_slack_extra.py"
  printf 'import fm_slack_extra\nprint(fm_slack_extra.TOKEN)\n' >"$repo/bin/fm-slack-independent-cli.py"
  printf '#!/usr/bin/env bash\necho bin/fm-slack-independent-cli.py\nexit 0\n' >"$repo/tests/fm-slack-independent.test.sh"
  local name
  for name in fm-slack-watch fm-slack-watch-edge fm-slack-watch-intake fm-slack-intake-unchanged \
    fm-slack-secret-scan fm-slack-deadline fm-slack-reply fm-wake-queue fm-unrelated; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/$name.test.sh"
  done
  chmod +x "$repo/tests/"*.test.sh

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init

  git -C "$repo" rm -q bin/fm_slack_extra.py
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list) \
    || fail "a deleted @unmapped-bin module must select cleanly: $out"
  assert_contains "$out" "tests/fm-slack-watch.test.sh" "the curated Slack suite must survive module deletion"
  assert_contains "$out" "tests/fm-slack-independent.test.sh" \
    "a deleted @unmapped-bin module must still discover its independent importer's suite"
  assert_not_contains "$out" "tests/fm-unrelated.test.sh" "deleted-module discovery must stay exact"
  out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list) \
    || fail "a deleted @unmapped-bin module must stay mapped under --changed-mapped-only: $out"
  assert_contains "$out" "tests/fm-slack-watch.test.sh" "mapped-only must keep the curated Slack suite"
  assert_contains "$out" "tests/fm-slack-independent.test.sh" "mapped-only must keep the independent importer's suite"

  pass "deleting an @unmapped-bin module keeps curated suites and discovers an independent importer in both modes"
}

test_missing_inventory_fails_closed_on_bin_changes() {
  local tmp repo out rc
  tmp=$(mktemp -d "${TMP_BASE}/fm-missing-inventory.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm_repo_inventory.py" "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/bin/fm_repo_inventory.py"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/bin/fm-tier1-reap.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-tier1-reap.test.sh"
  printf 'TOKEN = 1\n' >"$repo/bin/missing_inv_mod.py"
  printf 'from missing_inv_mod import TOKEN\nprint(TOKEN)\n' >"$repo/bin/missing-inv-cli.py"
  printf '#!/usr/bin/env bash\necho bin/missing-inv-cli.py\nexit 0\n' >"$repo/tests/fm-missing-inv.test.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/tests/fm-unrelated.test.sh"
  chmod +x "$repo/bin/fm-tier1-reap.sh" "$repo/tests/"*.test.sh

  git -C "$repo" init -q
  git -C "$repo" config user.name test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" add -A
  git -C "$repo" commit -q -m init
  git -C "$repo" rm -q bin/fm_repo_inventory.py
  git -C "$repo" commit -q -m remove-inventory

  expect_missing_inventory_fallback() {  # <label> <changed-file>
    local label=$1 changed=$2
    printf '\nexit 0\n' >>"$repo/$changed"
    rc=0
    out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --base HEAD --list 2>"$tmp/err") || rc=$?
    [ "$rc" -eq 0 ] || fail "$label must select the complete suite under --changed, got exit $rc"
    assert_contains "$out" "tests/fm-unrelated.test.sh" "$label must fall back to the complete suite"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must report the missing scanner"
    rc=0
    out=$(cd "$repo" && FM_CPU_PASS_HELD=0 bash bin/fm-test-run.sh --changed --changed-mapped-only --base HEAD --list 2>"$tmp/err") || rc=$?
    [ "$rc" -ne 0 ] || fail "$label must fail closed under --changed-mapped-only"
    assert_contains "$(cat "$tmp/err")" "incomplete dependency scan" "$label must name the missing scanner in mapped-only"
    git -C "$repo" checkout -q -- "$changed"
  }

  expect_missing_inventory_fallback "a curated bin path with no inventory helper" bin/fm-tier1-reap.sh
  expect_missing_inventory_fallback "an uncurated package module with no inventory helper" bin/missing_inv_mod.py

  pass "a missing inventory helper fails closed for curated and uncurated bin changes in both modes"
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

  write_hints '' 600; check_union "a complete hint table"
  write_hints $'\r\n' 600; check_union "a CRLF hint table"
  write_hints '' 0600; check_union "a leading-zero hint weight"
  : >"$hints"; check_union "an empty hint table"
  write_hints '' -5; check_union "a negative hint weight"
  write_hints '' 600; printf 'tests/a.test.sh\t600\n' >>"$hints"; check_union "a duplicate hint row"
  chmod 000 "$hints"; check_union "an unreadable hint table"; chmod 644 "$hints"
  rm -f "$hints"; check_union "a missing hint table"

  # Discriminating packing oracle. A valid small hint on the large script and
  # large hints on two tiny scripts must move roots between shards; every
  # invalid hint form must reproduce the exact byte-size assignment, so a
  # packer that ignored the validity filter cannot pass this.
  printf '#!/usr/bin/env bash\n' >"$repo/bin/large-hint.sh"
  for name in $(seq 1 400); do printf '# 0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123\n' >>"$repo/bin/large-hint.sh"; done
  for name in tiny-a tiny-b tiny-c; do printf '#!/usr/bin/env bash\n# %-70s\nexit 0\n' "$name" >"$repo/bin/$name.sh"; done

  pack_roots=$(cd "$repo" && bin/fm-lint.sh --list-files)
  write_pack_hints() {  # <mode: valid|crlf|leadzero|negative>
    local mode=$1 path weight
    : >"$hints"
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      case "$path" in
        bin/large-hint.sh) weight=1 ;;
        bin/tiny-a.sh | bin/tiny-b.sh) weight=50000 ;;
        bin/tiny-c.sh) weight=100 ;;
        *) weight=1 ;;
      esac
      case "$mode" in
        crlf) printf '%s\t%s\r\n' "$path" "$weight" ;;
        leadzero) printf '%s\t01\n' "$path" ;;
        negative) printf '%s\t-5\n' "$path" ;;
        *) printf '%s\t%s\n' "$path" "$weight" ;;
      esac
    done <<<"$pack_roots" >"$hints"
  }
  snapshot_assignment() {  # <file>
    local out_file=$1 part
    : >"$out_file"
    for part in 1of3 2of3 3of3; do
      printf '[%s]\n' "$part" >>"$out_file"
      (cd "$repo" && bin/fm-lint.sh --partition "$part" --list-files | LC_ALL=C sort) >>"$out_file"
    done
  }

  write_pack_hints valid; snapshot_assignment "$tmp/pack-valid"
  chmod 000 "$hints"; snapshot_assignment "$tmp/pack-unreadable"; chmod 644 "$hints"
  rm -f "$hints"; snapshot_assignment "$tmp/pack-missing"
  for name in crlf leadzero negative; do write_pack_hints "$name"; snapshot_assignment "$tmp/pack-$name"; done

  cmp -s "$tmp/pack-valid" "$tmp/pack-missing" \
    && fail "valid duration hints must pack differently from byte sizes"
  for name in crlf leadzero negative unreadable; do
    cmp -s "$tmp/pack-$name" "$tmp/pack-missing" \
      || fail "invalid hints ($name) must reproduce the exact byte-size shard assignment"
  done

  pass "lint partitions fall back to byte cost for CRLF, leading-zero, unreadable, empty, negative, duplicate, and missing hints without losing roots or mispacking"
}

fm_test_only
test_manifest_faults_fail_closed_in_both_modes; test_python_import_forms_and_deleted_module_selection
test_inventory_edge_boundaries_and_degraded_scans; test_esm_typescript_chain_selects_dispatch_resolve
test_curated_bin_scan_health_without_paths; test_deleted_unmapped_bin_rule_selects_independent_consumer
test_missing_inventory_fails_closed_on_bin_changes; test_lint_partition_hints_fall_back_without_losing_roots
