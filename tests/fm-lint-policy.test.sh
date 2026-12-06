#!/usr/bin/env bash
# bin/fm-lint.sh's modes and refusals: CI and fast mode, version pins, the
# installer's platform, checksum and retry behavior, a missing or wrong
# ShellCheck, and the policy refusals around direct beads and ambient options.
# Changed-file selection lives in tests/fm-lint.test.sh; host slots, scheduling
# and memory-limit retry in tests/fm-lint-slots.test.sh; memory fallback and
# evidence, required bounds, the sidecar, seeded parity and CI inputs in
# tests/fm-lint-report.test.sh.
# The groups are contiguous slices of the former registration order, so these
# themes are approximate at the slice edges.
# Shared fixtures: tests/fm-lint-helpers.sh.

# shellcheck source=tests/fm-lint-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-lint-helpers.sh"

test_ci_rejects_explicit_fast_mode() {
  local tmp fakebin log fixture out rc
  tmp=$(fm_test_tmproot fm-lint-ci-reject-fast)
  fakebin=$(fm_fakebin "$tmp")
  fixture="$tmp/fixture.sh"
  log="$tmp/shellcheck.log"
  cat > "$fixture" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-ok}"
SH
  chmod +x "$fixture"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  rc=0
  out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_LINT_JOBS=1 \
    "$LINT" --fast "$fixture" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] \
    || fail "CI accepted explicit fast lint mode (exit $rc)"$'\n'"$out"
  assert_contains "$out" "--fast is local-only" \
    "CI fast-mode rejection did not explain the policy"
  [ ! -s "$log" ] || fail "CI invoked ShellCheck after rejecting fast mode"
  pass "fm-lint.sh rejects explicit --fast mode in CI"
}

test_fast_mode_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): fast lint-defect regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-fast-bad)
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(GITHUB_ACTIONS='' CI='' "$LINT" --fast "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fast lint mode passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fast lint mode did not report the expected ShellCheck finding"
  pass "fm-lint.sh --fast catches an ordinary shell lint defect"
}

test_pins_an_explicit_version() {
  [ -n "$REQUIRED" ] || fail "fm-lint.sh --required-version printed nothing"
  # The captain-agreed pin: adopt ShellCheck 0.11.0's rule set consistently,
  # which is also what drops the upstream-retired, false-positive-prone SC2015.
  assert_contains "$REQUIRED" "0.11.0" "fm-lint.sh must pin ShellCheck 0.11.0"
  pass "fm-lint.sh pins an explicit ShellCheck version ($REQUIRED)"
}

test_installer_retries_transient_download_failure() {
  local tmp fakebin destination out
  tmp=$(fm_test_tmproot fm-shellcheck-download)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Reproduce the CI incident: the release endpoint returned 503 for all three
  # formerly configured attempts before recovering. Force linux/x86_64 so the
  # retry path stays the CI archive even when this suite runs on macOS.
  out=$(CURL_COUNT="$tmp/curl-count" CURL_FAIL_UNTIL=3 \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not recover from a transient download failure"$'\n'"$out"
  [ "$(cat "$tmp/curl-count")" -eq 4 ] || fail "installer did not recover after three failed downloads"
  assert_contains "$out" "download attempt 3 failed; retrying" "installer did not disclose its third retry"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck after retrying"
  pass "ShellCheck installer retries a transient download failure"
}

test_installer_selects_platform_archive_url_and_checksum() {
  local tmp fakebin destination out url_log uname_s uname_m archive sha
  tmp=$(fm_test_tmproot fm-shellcheck-platform)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  url_log="$tmp/curl-url.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  while IFS=$'\t' read -r uname_s uname_m archive sha; do
    [ -n "$uname_s" ] || continue
    rm -rf "$destination"
    : > "$url_log"
    out=$(CURL_URL_LOG="$url_log" SHA256_STUB_HASH="$sha" \
      FM_TEST_UNAME_S="$uname_s" FM_TEST_UNAME_M="$uname_m" \
      PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) \
      || fail "installer failed for ${uname_s}/${uname_m}"$'\n'"$out"
    assert_contains "$(cat "$url_log")" "$archive" \
      "installer did not download $archive for ${uname_s}/${uname_m}"
    assert_contains "$(cat "$url_log")" \
      "https://github.com/koalaman/shellcheck/releases/download/v${REQUIRED}/${archive}" \
      "installer used the wrong URL for ${uname_s}/${uname_m}"
    [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck for ${uname_s}/${uname_m}"
  done <<EOF
Linux	x86_64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	amd64	shellcheck-v${REQUIRED}.linux.x86_64.tar.xz	$SHELLCHECK_SHA_LINUX_X86_64
Linux	aarch64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Linux	arm64	shellcheck-v${REQUIRED}.linux.aarch64.tar.xz	$SHELLCHECK_SHA_LINUX_AARCH64
Darwin	x86_64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	amd64	shellcheck-v${REQUIRED}.darwin.x86_64.tar.xz	$SHELLCHECK_SHA_DARWIN_X86_64
Darwin	arm64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
Darwin	aarch64	shellcheck-v${REQUIRED}.darwin.aarch64.tar.xz	$SHELLCHECK_SHA_DARWIN_AARCH64
EOF
  pass "ShellCheck installer selects the official archive, URL, and checksum per OS/arch"
}

test_installer_rejects_wrong_checksum() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-badsum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  rc=0
  out=$(SHA256_STUB_HASH=0000000000000000000000000000000000000000000000000000000000000000 \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted a wrong checksum"$'\n'"$out"
  assert_contains "$out" "checksum mismatch" "installer did not report a checksum mismatch"
  assert_contains "$out" "shellcheck-v${REQUIRED}.linux.x86_64.tar.xz" \
    "mismatch did not name the selected archive"
  assert_contains "$out" "$SHELLCHECK_SHA_LINUX_X86_64" \
    "mismatch did not name the pinned linux/x86_64 checksum"
  [ ! -e "$destination/shellcheck" ] || fail "installer installed ShellCheck after a checksum mismatch"
  pass "ShellCheck installer rejects a wrong checksum"
}

test_installer_falls_back_to_shasum() {
  local tmp fakebin destination out hasher_log tool
  tmp=$(fm_test_tmproot fm-shellcheck-shasum)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  for tool in bash dirname mktemp rm awk mkdir install cat chmod; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  # Restricted PATH: shasum is present, sha256sum is not.
  : > "$hasher_log"
  out=$(CURL_URL_LOG="$tmp/curl-url.log" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    PATH="$fakebin" "$INSTALLER" "$destination" 2>&1) \
    || fail "installer did not fall back to shasum -a 256"$'\n'"$out"
  assert_grep 'shasum -a 256' "$hasher_log" "installer did not invoke shasum -a 256"
  [ -x "$destination/shellcheck" ] || fail "installer did not install ShellCheck via shasum"
  pass "ShellCheck installer falls back to shasum -a 256 when sha256sum is absent"
}

test_installer_prefers_sha256sum_over_shasum() {
  local tmp fakebin destination hasher_log
  tmp=$(fm_test_tmproot fm-shellcheck-sha256sum-pref)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"
  hasher_log="$tmp/hasher.log"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"
  fm_install_stub_hasher "$fakebin" sha256sum
  fm_install_stub_hasher "$fakebin" shasum
  fm_install_stub_tar_shellcheck "$fakebin"
  fm_install_stub_sleep "$fakebin"

  : > "$hasher_log"
  PATH="$fakebin:$PATH" HASHER_LOG="$hasher_log" \
    SHA256_STUB_HASH="$SHELLCHECK_SHA_LINUX_X86_64" \
    FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=x86_64 \
    "$INSTALLER" "$destination" >/dev/null \
    || fail "installer failed when both hashers were present"
  assert_grep 'sha256sum' "$hasher_log" "installer did not prefer sha256sum"
  if grep -q 'shasum' "$hasher_log"; then
    fail "installer invoked shasum even though sha256sum was present"$'\n'"$(cat "$hasher_log")"
  fi
  pass "ShellCheck installer prefers sha256sum when both hashers are present"
}

test_installer_rejects_unsupported_platform() {
  local tmp fakebin destination out rc
  tmp=$(fm_test_tmproot fm-shellcheck-unsupported)
  fakebin=$(fm_fakebin "$tmp")
  destination="$tmp/bin"

  fm_install_stub_uname "$fakebin"
  fm_install_stub_curl "$fakebin"

  rc=0
  out=$(FM_TEST_UNAME_S=FreeBSD FM_TEST_UNAME_M=amd64 \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported OS"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not name the unsupported platform"
  assert_contains "$out" "FreeBSD-amd64" "installer did not report the detected OS/arch"

  rc=0
  out=$(FM_TEST_UNAME_S=Linux FM_TEST_UNAME_M=ppc64le \
    PATH="$fakebin:$PATH" "$INSTALLER" "$destination" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "installer accepted an unsupported architecture"$'\n'"$out"
  assert_contains "$out" "unsupported platform" "installer did not reject linux/ppc64le"
  pass "ShellCheck installer rejects an unsupported OS or architecture"
}

test_missing_shellcheck_fails_closed() {
  local tmp fakebin out rc tool
  tmp=$(fm_test_tmproot fm-lint-noshellcheck)
  fakebin=$(fm_fakebin "$tmp")
  for tool in bash dirname; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  rc=0
  out=$(PATH="$fakebin" CI=true GITHUB_ACTIONS=true "$LINT" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "missing ShellCheck expected exit 1, got $rc"$'\n'"$out"
  assert_contains "$out" "ShellCheck not found" \
    "missing ShellCheck did not name the required linter"
  assert_contains "$out" "$REQUIRED" \
    "missing ShellCheck did not name the pinned version"
  assert_contains "$out" "fm-install-shellcheck.sh" \
    "missing ShellCheck did not name the pinned installer"
  pass "missing ShellCheck fails closed"
}

test_strict_version_refuses_wrong_shellcheck() {
  local tmp fakebin log out rc mode
  tmp=$(fm_test_tmproot fm-lint-strict-ver)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/roots"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  printf '#!/usr/bin/env bash\ntrue\n' > "$tmp/root.sh"
  for mode in strict ci; do
    rc=0
    case "$mode" in
      strict)
        out=$(PATH="$fakebin:$PATH" CI='' GITHUB_ACTIONS='' FM_TEST_SHELLCHECK_VERSION=0.9.9 \
          "$LINT" --strict-version "$tmp/root.sh" 2>&1) || rc=$?
        ;;
      ci)
        out=$(PATH="$fakebin:$PATH" CI=true GITHUB_ACTIONS=true FM_TEST_SHELLCHECK_VERSION=0.9.9 \
          "$LINT" "$tmp/root.sh" 2>&1) || rc=$?
        ;;
    esac
    expect_code 1 "$rc" "$mode must refuse a non-pinned ShellCheck: $out"
    assert_contains "$out" "$REQUIRED" "$mode refusal did not name the pin"
    assert_contains "$out" "0.9.9" "$mode refusal did not name the resolved version"
    assert_contains "$out" "fm-install-shellcheck.sh" "$mode refusal did not name the installer"
  done
  [ ! -s "$log" ] || fail "a refused version still invoked ShellCheck: $(cat "$log")"
  pass "fm-lint.sh refuses a non-pinned ShellCheck in strict and CI modes"
}

test_local_wrong_shellcheck_warns_and_proceeds() {
  local tmp fakebin log out rc
  tmp=$(fm_test_tmproot fm-lint-local-ver)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/roots"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  printf '#!/usr/bin/env bash\ntrue\n' > "$tmp/root.sh"
  rc=0
  out=$(PATH="$fakebin:$PATH" CI='' GITHUB_ACTIONS='' FM_TEST_SHELLCHECK_VERSION=0.12.0 \
    "$LINT" "$tmp/root.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "a newer local ShellCheck must not be a wall: $out"
  assert_contains "$out" "WARNING" "local mismatch did not warn"
  assert_contains "$out" "0.12.0" "local warning did not name the resolved version"
  assert_contains "$out" "$REQUIRED" "local warning did not name the CI pin"
  assert_contains "$out" "fm-install-shellcheck.sh" "local warning did not name the installer"
  assert_contains "$(cat "$log")" "root.sh" "local mismatch did not proceed to lint"
  pass "fm-lint.sh warns and proceeds under a newer local ShellCheck"
}

test_check_version_reports_current_behind_and_unknown() {
  local tmp fakebin sc al out rc actionlint_pin
  actionlint_pin=$("$ROOT/bin/fm-lint-workflows.sh" --required-version)
  [ -n "$actionlint_pin" ] || fail "fm-lint-workflows.sh --required-version printed nothing"
  tmp=$(fm_test_tmproot fm-lint-currency)
  fakebin=$(fm_fakebin "$tmp")
  sc="$tmp/shellcheck.json"
  al="$tmp/actionlint.json"
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
url=${!#}
[ -z "${CURL_FAIL:-}" ] || exit 22
case "$url" in
  */koalaman/shellcheck/*) cat "${SC_JSON:?}" ;;
  */rhysd/actionlint/*) cat "${AL_JSON:?}" ;;
  *) exit 22 ;;
esac
SH
  chmod +x "$fakebin/curl"
  # The check must not need, or call, a local linter.
  cat > "$fakebin/shellcheck" <<'SH'
#!/usr/bin/env bash
exit 99
SH
  chmod +x "$fakebin/shellcheck"
  printf '{"tag_name":"v%s"}\n' "$REQUIRED" > "$sc"
  printf '{"tag_name":"v%s"}\n' "$actionlint_pin" > "$al"
  rc=0
  out=$(PATH="$fakebin:$PATH" SC_JSON="$sc" AL_JSON="$al" "$LINT" --check-version 2>&1) || rc=$?
  expect_code 0 "$rc" "current pins must pass the currency check: $out"
  assert_contains "$out" "shellcheck: pinned $REQUIRED, latest $REQUIRED (current)" \
    "current ShellCheck pin was not reported"
  assert_contains "$out" "actionlint: pinned $actionlint_pin, latest $actionlint_pin (current)" \
    "current actionlint pin was not reported"

  printf '%s\n' '{"tag_name":"v99.0.0"}' > "$sc"
  rc=0
  out=$(PATH="$fakebin:$PATH" SC_JSON="$sc" AL_JSON="$al" "$LINT" --check-version 2>&1) || rc=$?
  expect_code 1 "$rc" "a behind ShellCheck pin must fail the currency check: $out"
  assert_contains "$out" "BEHIND" "behind ShellCheck was not marked BEHIND"
  assert_contains "$out" "REQUIRED_SHELLCHECK" "behind ShellCheck did not name the pin to bump"
  assert_contains "$out" "fm-install-shellcheck.sh" "behind ShellCheck did not name the installer"

  printf '{"tag_name":"v%s"}\n' "$REQUIRED" > "$sc"
  printf '%s\n' '{"tag_name":"v99.0.0"}' > "$al"
  rc=0
  out=$(PATH="$fakebin:$PATH" SC_JSON="$sc" AL_JSON="$al" "$LINT" --check-version 2>&1) || rc=$?
  expect_code 1 "$rc" "a behind actionlint pin must fail the currency check: $out"
  assert_contains "$out" "REQUIRED_ACTIONLINT" "behind actionlint did not name the pin to bump"
  assert_contains "$out" "fm-install-actionlint.sh" "behind actionlint did not name the installer"

  rc=0
  out=$(PATH="$fakebin:$PATH" CURL_FAIL=1 SC_JSON="$sc" AL_JSON="$al" "$LINT" --check-version 2>&1) || rc=$?
  expect_code 2 "$rc" "an unreachable release API must be unknown, not behind: $out"
  assert_contains "$out" "UNKNOWN" "a failed fetch was not marked UNKNOWN"
  assert_not_contains "$out" "BEHIND" "a failed fetch claimed a behind pin"
  pass "fm-lint.sh --check-version distinguishes current, behind and unknown without a local linter"
}

test_catches_a_real_lint_defect() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): lint-defect regression check"
    return
  fi
  # A script with a genuine ShellCheck finding must make the one owner exit
  # non-zero, proving local now runs real shellcheck instead of the old no-op
  # lint step. We deliberately do NOT assert SC2015 (PR 475's actual failure):
  # ShellCheck removed SC2015 in the pinned 0.11.0, so asserting it would make
  # this test itself version-fragile - the very trap being fixed. SC1007 is a
  # warning present at default severity (and is itself one of the recurring
  # classes that slipped through, PR 474).
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-bad)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$("$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh passed a known-bad fixture"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not report the expected ShellCheck finding"
  pass "fm-lint.sh catches a real lint defect the old no-op gate passed"
}

test_rejects_direct_beads_cli_invocations() {
  local tmp fakebin log lint_copy invocation out rc
  tmp=$(fm_test_tmproot fm-lint-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  # fm-lint.sh feature-detects its optional siblings (fm-timeout-lib.sh,
  # fm-duration-lib.sh), so the lint trees in this file name exactly the ones
  # each case needs instead of using fm_test_copy_bin_closure.
  cp "$LINT" "$lint_copy"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  cat > "$tmp/repo/bin/fm-lint-workflows.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/bin/backends/noop.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$tmp/repo/tests/noop.test.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for invocation in \
    'bd update fm-example --status in_progress' \
    'BD_ACTOR=firstmate bd update fm-example --status closed' \
    'env bd close fm-example' \
    'env -i BD_ACTOR=firstmate bd close fm-example' \
    'env -u BD_ACTOR bd close fm-example' \
    'env -- bd close fm-example' \
    '/usr/local/bin/bd close fm-example' \
    '"/usr/local/bin/bd" close fm-example' \
    "'/usr/local/bin/bd' close fm-example" \
    "b'd' close fm-example" \
    "/usr/local/bin/b'd' close fm-example" \
    "\$'bd' close fm-example" \
    '$"bd" close fm-example' \
    "\$'\\x62\\x64' close fm-example" \
    "\$'\\142\\144' close fm-example" \
    "b\$'\\x64' close fm-example"
  do
    printf '#!/usr/bin/env bash\n%s\n' "$invocation" > "$tmp/repo/bin/direct-beads.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a direct Beads CLI invocation: $invocation"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "lint did not identify the backend-boundary violation: $invocation"
  done
  pass "fm-lint.sh rejects direct Beads CLI invocations in firstmate core"
}

test_rejects_direct_beads_cli_in_explicit_core_path() {
  local tmp fakebin log lint_copy target spelling out rc
  tmp=$(fm_test_tmproot fm-lint-explicit-backend-purity)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  target="$tmp/repo/bin/direct-beads.sh"
  cp "$LINT" "$lint_copy"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  printf '#!/usr/bin/env bash\nbd close fm-example\n' > "$target"
  chmod +x "$lint_copy"
  fm_lint_stub_shellcheck "$fakebin" "$log"

  for spelling in bin/direct-beads.sh bin/../bin/direct-beads.sh; do
    rc=0
    out=$(cd "$tmp/repo" && PATH="$fakebin:$PATH" "$lint_copy" "$spelling" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "explicit core path bypassed backend-purity lint: $spelling"
    assert_contains "$out" "direct Beads CLI invocation bypasses tasks-axi" \
      "explicit core path did not report the backend-boundary violation: $spelling"
  done
  pass "fm-lint.sh enforces backend purity for explicit core paths"
}

# The supervision grace and the watcher beacon age have one owner,
# bin/fm-wake-lib.sh (fm_poll_derived_grace, fm_watcher_beacon_fresh and
# fm_watcher_beacon_age). A copy anywhere else in core bin/ fails lint, while
# writes of the beacon and other domains' graces stay legal.
test_rejects_supervision_grace_copies() {
  local tmp fakebin log lint_copy copy expected out rc
  tmp=$(fm_test_tmproot fm-lint-supervision-grace)
  fakebin=$(fm_fakebin "$tmp")
  log="$tmp/shellcheck.log"
  mkdir -p "$tmp/repo/bin/backends" "$tmp/repo/tests"
  lint_copy="$tmp/repo/bin/fm-lint.sh"
  cp "$LINT" "$lint_copy"
  cp "$ROOT/bin/fm-lint-cache.pl" "$tmp/repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/bin/fm-lint-workflows.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/repo/tests/noop.test.sh"
  chmod +x "$lint_copy" "$tmp/repo/bin/fm-lint-workflows.sh"
  fm_lint_stub_shellcheck "$fakebin" "$log"
  # The owner may spell both, and the legitimate forms stay legal anywhere.
  cat > "$tmp/repo/bin/fm-wake-lib.sh" <<'SH'
#!/usr/bin/env bash
derived=300
age=$(fm_path_age "$state/.last-watcher-beat")
SH
  cat > "$tmp/repo/bin/legit.sh" <<'SH'
#!/usr/bin/env bash
GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
fm_watcher_beacon_fresh "$STATE" "$GRACE" || echo stale
age=$(fm_watcher_beacon_age "$STATE")
touch "$STATE/.last-watcher-beat"
ORPHAN_GRACE=3600
local_grace=1800
  local grace=1800 memo_applies=1
grace=${FM_SUPERVISION_ENGINE_GRACE:-30}
case "$grace" in ''|0*|*[!0-9]*) grace=30 ;; esac
SH
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "lint rejected the owner or a legitimate grace form"$'\n'"$out"

  while IFS= read -r copy; do
    expected=${copy##* => }
    copy=${copy% => *}
    printf '#!/usr/bin/env bash\n%s\n' "$copy" > "$tmp/repo/bin/copy.sh"
    rc=0
    out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "lint accepted a supervision grace copy: $copy"
    assert_contains "$out" "bin/copy.sh:2: $expected" "lint did not name the copy: $copy"
  done <<'CASES'
GRACE=${FM_GUARD_GRACE:-300} => supervision grace literal
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-240}} => supervision grace literal
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-90} => supervision grace literal
  case "$grace" in ''|0) grace=300 ;; esac => supervision grace literal
beat_age=$(fm_path_age "$STATE/.last-watcher-beat") => watcher beacon age read
  [ "$(fm_path_age "$BEAT")" -ge "$GRACE" ] || return 1 => watcher beacon age read
m=$(fm_path_mtime "$beat") => watcher beacon age read
  local grace=${2:-300} => supervision grace literal
GRACE="${1:-300}" => supervision grace literal
age=$(fm_path_age "$beacon") => watcher beacon age read
m=$(fm_path_mtime "${beacon}") => watcher beacon age read
[ "$BEACON" -nt "$marker" ] || return 1 => watcher beacon age read
age=$(fm_path_age "${BEAT_FILE}") => watcher beacon age read
CASES

  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nbeacon_path="$STATE/.last-watcher-beat"\nage=$(fm_path_age "$beacon_path")\n' \
    > "$tmp/repo/bin/copy.sh"
  rc=0
  out=$(cd "$tmp/repo" && CI=true PATH="$fakebin:$PATH" "$lint_copy" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "lint accepted a beacon-age read through a path alias"
  assert_contains "$out" "bin/copy.sh:3: watcher beacon age read" "lint did not name the aliased beacon-age read"
  pass "fm-lint.sh rejects supervision grace literals and beacon-age reads outside their owner"
}

test_ignores_ambient_shellcheck_opts() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): ambient options regression check"
    return
  fi
  local tmp bad out rc
  tmp=$(fm_test_tmproot fm-lint-opts)
  mkdir -p "$tmp"
  bad="$tmp/bad.sh"
  cat > "$bad" <<'SH'
#!/usr/bin/env bash
foo() {
  local a= b=
  echo "$a$b"
}
foo
SH
  rc=0
  out=$(SHELLCHECK_OPTS='--exclude=SC1007' "$LINT" "$bad" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-lint.sh allowed ambient SHELLCHECK_OPTS to hide a finding"$'\n'"$out"
  assert_contains "$out" "SC1007" "fm-lint.sh did not neutralize ambient SHELLCHECK_OPTS"
  pass "fm-lint.sh ignores ambient ShellCheck options"
}

test_clean_fixture_passes() {
  if ! pinned_ready; then
    pass "SKIP (ShellCheck $REQUIRED not resolved): clean fixture check"
    return
  fi
  local tmp good rc
  tmp=$(fm_test_tmproot fm-lint-good)
  mkdir -p "$tmp"
  good="$tmp/good.sh"
  cat > "$good" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${1:-}" ] && [ -d "$1" ]; then
  printf 'ok\n'
fi
SH
  rc=0
  "$LINT" "$good" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "fm-lint.sh flagged a clean fixture (exit $rc)"
  pass "fm-lint.sh passes a clean fixture"
}

fm_lint_test_cases=(
test_ci_rejects_explicit_fast_mode
test_fast_mode_catches_a_real_lint_defect
test_pins_an_explicit_version
test_installer_retries_transient_download_failure
test_installer_selects_platform_archive_url_and_checksum
test_installer_rejects_wrong_checksum
test_installer_falls_back_to_shasum
test_installer_prefers_sha256sum_over_shasum
test_installer_rejects_unsupported_platform
test_missing_shellcheck_fails_closed
test_strict_version_refuses_wrong_shellcheck
test_local_wrong_shellcheck_warns_and_proceeds
test_check_version_reports_current_behind_and_unknown
test_catches_a_real_lint_defect
test_rejects_direct_beads_cli_invocations
test_rejects_direct_beads_cli_in_explicit_core_path
test_rejects_supervision_grace_copies
test_ignores_ambient_shellcheck_opts
test_clean_fixture_passes
)
fm_lint_run "$@"
