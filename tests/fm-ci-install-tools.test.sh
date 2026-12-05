#!/usr/bin/env bash
# Pinned CI npm tool installs owned by bin/fm-ci-install-tools.sh.
#
# Invariant: every npm install CI runs for tasks-axi, Pi, or TypeScript names an
# exact release and a resolution cutoff, so a transitive dependency published
# seconds before the job cannot be requested before the registry mirror serves
# it (ETARGET); a table entry that is not an exact release is refused before npm
# runs.
# Authority: npm's own spec grammar (an exact version is x.y.z; tags, ranges, and
# partial versions float) and npm's --before resolution cutoff.
# Boundary: the npm command line the script hands to npm, observed through a
# recording npm on PATH.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

INSTALLER="$ROOT/bin/fm-ci-install-tools.sh"
CUTOFF=2001-02-03T04:05:06Z

# setup: a fresh fixture with a recording npm; sets TMP, FAKEBIN, NPM_LOG.
setup() {
  TMP=$(fm_test_tmproot fm-ci-install-tools) || fail "could not create a fixture root"
  FAKEBIN=$(fm_fakebin "$TMP")
  NPM_LOG="$TMP/npm.log"
  cat > "$FAKEBIN/npm" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_NPM_LOG"
exit "${FAKE_NPM_RC:-0}"
SH
  chmod +x "$FAKEBIN/npm"
}

# write_pins <line>...: an injected pin table.
write_pins() {
  printf '%s\n' "$@" > "$TMP/pins"
}

# run_installer <tool>...: runs the installer against the injected table; sets RC and OUT.
run_installer() {
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FM_CI_TOOL_PINS_FILE="$TMP/pins" \
    bash "$INSTALLER" "$@" 2>&1) || RC=$?
}

npm_calls() {
  [ -f "$NPM_LOG" ] && cat "$NPM_LOG"
}

# assert_refused <case>: the installer refused (exit 2) without running npm.
assert_refused() {
  [ "$RC" -eq 2 ] || fail "$1: expected a refusal (exit 2), got exit $RC: $OUT"
  [ ! -s "$NPM_LOG" ] || fail "$1: npm ran anyway: $(npm_calls)"
}

good_pins() {
  write_pins \
    "before $CUTOFF" \
    "tasks-axi tasks-axi 1.2.3" \
    "pi @scope/pi-agent 4.5.6" \
    "typescript typescript 7.8.9"
}

test_installs_exact_specs_with_resolution_cutoff() {
  setup
  good_pins
  run_installer tasks-axi pi typescript
  [ "$RC" -eq 0 ] || fail "pinned install exited $RC: $OUT"
  install_line=$(npm_calls | sed -n 1p)
  [ "$install_line" = "install -g --before=$CUTOFF tasks-axi@1.2.3 @scope/pi-agent@4.5.6 typescript@7.8.9" ] ||
    fail "npm install line was not the exact pinned specs with the cutoff: $install_line"
  verify_line=$(npm_calls | sed -n 2p)
  [ "$verify_line" = "ls -g --depth 0 tasks-axi @scope/pi-agent typescript" ] ||
    fail "the installer did not list what it installed: $verify_line"
  pass "installs exact pinned specs in one npm resolution with the cutoff"
}

test_installs_only_requested_tools() {
  setup
  good_pins
  run_installer tasks-axi
  [ "$RC" -eq 0 ] || fail "single-tool install exited $RC: $OUT"
  install_line=$(npm_calls | sed -n 1p)
  [ "$install_line" = "install -g --before=$CUTOFF tasks-axi@1.2.3" ] ||
    fail "a tasks-axi-only install pulled other tools: $install_line"
  pass "installs only the requested tools"
}

test_refuses_unpinned_spec() {
  local version
  for version in latest next '^1.2.3' '~1.2.3' 1.x 1.2 '>=1.0.0' '*' 1.2.3-rc.1 v1.2.3; do
    setup
    write_pins \
      "before $CUTOFF" \
      "tasks-axi tasks-axi 1.2.3" \
      "pi @scope/pi-agent $version" \
      "typescript typescript 7.8.9"
    run_installer pi
    assert_contains "$OUT" "@scope/pi-agent" "the refusal of '$version' did not name the package"
    assert_refused "unpinned spec '$version'"
  done
  setup
  write_pins "before $CUTOFF" "tasks-axi tasks-axi 1.2.3" "pi @scope/pi-agent"
  run_installer pi
  assert_refused "versionless entry"
  pass "refuses a spec that is not an exact release, before npm runs"
}

test_refuses_unpinned_spec_for_an_unrequested_tool() {
  setup
  write_pins "before $CUTOFF" "tasks-axi tasks-axi 1.2.3" "typescript typescript latest"
  run_installer tasks-axi
  assert_refused "unrequested unpinned entry"
  pass "refuses an unpinned table entry even when that tool is not requested"
}

test_refuses_missing_or_malformed_cutoff() {
  local cutoff
  setup
  write_pins "tasks-axi tasks-axi 1.2.3"
  run_installer tasks-axi
  assert_refused "missing cutoff"
  for cutoff in 2001-02-03 yesterday 2001-02-03T04:05:06 2026-99-99T99:99:99Z ''; do
    setup
    write_pins "before $cutoff" "tasks-axi tasks-axi 1.2.3"
    run_installer tasks-axi
    assert_refused "malformed cutoff '$cutoff'"
  done
  pass "refuses a missing or malformed resolution cutoff"
}

test_refuses_unknown_tool_and_empty_request() {
  setup
  good_pins
  run_installer tasks-axi left-pad
  assert_contains "$OUT" "left-pad" "the unknown-tool refusal did not name it"
  assert_refused "unknown tool"
  run_installer
  assert_refused "empty request"
  pass "refuses an unknown tool or an empty request"
}

test_npm_failure_fails_the_install() {
  setup
  good_pins
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" FAKE_NPM_RC=7 FM_CI_TOOL_PINS_FILE="$TMP/pins" \
    bash "$INSTALLER" tasks-axi 2>&1) || RC=$?
  [ "$RC" -eq 7 ] || fail "an npm install failure did not exit with npm's status 7, got $RC: $OUT"
  pass "an npm failure fails the install with npm's status"
}

# The built-in table is the one CI uses: each tool CI needs resolves to an exact
# release of its package under an instant cutoff.
test_builtin_table_installs_exact_releases() {
  local spec package
  local -a words
  setup
  RC=0
  OUT=$(PATH="$FAKEBIN:$PATH" FAKE_NPM_LOG="$NPM_LOG" bash "$INSTALLER" tasks-axi pi typescript 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "the built-in table was refused ($RC): $OUT"
  read -r -a words <<< "$(npm_calls | sed -n 1p)"
  set -- "${words[@]}"
  [ "$1 $2" = "install -g" ] || fail "unexpected npm command: $*"
  case "$3" in
    --before=[0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z) ;;
    *) fail "the built-in table has no instant cutoff: $3" ;;
  esac
  shift 3
  [ "$#" -eq 3 ] || fail "expected three specs from the built-in table, got: $*"
  for package in tasks-axi @earendil-works/pi-coding-agent typescript; do
    for spec in "$@"; do
      [ "${spec%@*}" != "$package" ] || break
    done
    [ "${spec%@*}" = "$package" ] || fail "the built-in table does not install $package: $*"
    [[ ${spec##*@} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
      fail "the built-in table pins $spec, which is not an exact release"
  done
  pass "the built-in table installs exact releases under an instant cutoff"
}

fm_test_run_cases \
  test_installs_exact_specs_with_resolution_cutoff \
  test_installs_only_requested_tools \
  test_refuses_unpinned_spec \
  test_refuses_unpinned_spec_for_an_unrequested_tool \
  test_refuses_missing_or_malformed_cutoff \
  test_refuses_unknown_tool_and_empty_request \
  test_npm_failure_fails_the_install \
  test_builtin_table_installs_exact_releases \
  -- "$@"
