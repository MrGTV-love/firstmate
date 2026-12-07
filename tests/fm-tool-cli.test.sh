#!/usr/bin/env bash
# bin/fm-tool.sh verify-assets and latest, and the platform names the
# registry uses. tests/fm-tool-helpers.sh owns the fixtures.
# shellcheck source=tests/fm-tool-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-tool-helpers.sh"

test_verify_assets_checks_every_platform() {
  local w out rc other
  w=$(fm_tool_test_world verify-assets)
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 5.1.0 actionlint tar.gz actionlint
  # Every platform's row names this platform's fixture archive, which the stub
  # serves by name, so all of them can be verified offline.
  for other in $(fm_tool_platforms); do
    [ "$other" != "$PLATFORM" ] || continue
    awk -F '\t' -v OFS='\t' -v p="$PLATFORM" -v o="$other" '$1 == "asset" && $3 == p { $3 = o; print }' \
      "$w/fm-tools.tsv" >> "$w/other-platforms"
  done
  cat "$w/other-platforms" >> "$w/fm-tools.tsv"
  : > "$w/marks/runs"
  # A case-local TMPDIR, with an apostrophe, holds verify-assets' downloads.
  mkdir -p "$w/it's tmp"
  local TMPDIR="$w/it's tmp"
  export TMPDIR
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || fail "verify-assets refused matching assets: $out"
  [ -z "$(ls -A "$TMPDIR")" ] || fail "verify-assets left its download directory: $(ls -A "$TMPDIR")"
  assert_contains "$out" "8 verified, 0 failed" "verify-assets did not check both tools on all four platforms"
  [ "$(grep -c . "$w/curl.log")" = 8 ] || fail "verify-assets did not download each asset once"
  # One platform's executable digest is wrong, and another platform has no row.
  awk -F '\t' -v OFS='\t' '$1 == "asset" && $2 == "actionlint" && $3 == "darwin-x86_64" { next }
    $1 == "asset" && $2 == "shellcheck" && $3 == "linux-aarch64" { $9 = sprintf("%064d", 0) } { print }' \
    "$w/fm-tools.tsv" > "$w/t" && mv "$w/t" "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "verify-assets passed a wrong digest and a missing platform (rc $rc): $out"
  assert_contains "$out" "shellcheck 5.0.0 linux-aarch64: FAILED" "the wrong executable digest was not reported"
  assert_contains "$out" "executable digest mismatch" "the wrong digest's cause was not named"
  assert_contains "$out" "actionlint 5.1.0 darwin-x86_64: FAILED" "the missing platform row was not reported"
  assert_contains "$out" "6 verified, 2 failed" "verify-assets stopped at the first failure"
  # A second row for one tool and platform, even one with matching digests,
  # would shadow or be shadowed silently.
  awk -F '\t' '$1 == "asset" && $2 == "shellcheck" && $3 == "darwin-aarch64"' "$w/fm-tools.tsv" > "$w/dup"
  cat "$w/dup" >> "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "verify-assets passed a duplicate asset row: $out"
  assert_contains "$out" "has more than one row" "the duplicate asset row was not named"
  awk -F '\t' '$1 == "tool" && $2 == "actionlint"' "$w/fm-tools.tsv" > "$w/dup"
  cat "$w/dup" >> "$w/fm-tools.tsv"
  out=$(fm_tool_in "$w" "$TOOL" version actionlint 2>&1) && fail "a duplicate tool row was accepted: $out"
  assert_contains "$out" "tool 'actionlint' has more than one row" "the duplicate tool row was not named"
  [ ! -s "$w/marks/runs" ] || fail "verify-assets ran a downloaded executable"
  [ -z "$(find "$w/cache" -mindepth 1)" ] || fail "verify-assets wrote to the tool cache"
  [ -z "$(ls -A "$TMPDIR")" ] || fail "a failing verify-assets left its download directory: $(ls -A "$TMPDIR")"
  pass "verify-assets checks both digests of every tool on every platform, reports each failure without stopping, and runs and caches nothing"
}

# verify-assets with a TMPDIR that every account can write and rename in:
# while a download is held open nothing of it is in TMPDIR, so no other
# account can swap the directory it lands in; a cache root others can write is
# refused before any download.
VERIFY_SHARED_WORLD=
fm_tool_verify_download_in_flight() {
  [ -s "$VERIFY_SHARED_WORLD/curl.log" ]
}
test_verify_assets_stays_out_of_a_shared_tmpdir() {
  local w pid rc held work mode out other
  w=$(fm_tool_test_world verify-shared)
  VERIFY_SHARED_WORLD=$w
  fm_tool_publish "$w" shellcheck 5.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  for other in $(fm_tool_platforms); do
    [ "$other" != "$PLATFORM" ] || continue
    awk -F '\t' -v OFS='\t' -v p="$PLATFORM" -v o="$other" '$1 == "asset" && $3 == p { $3 = o; print }' \
      "$w/fm-tools.tsv" >> "$w/other-platforms"
  done
  cat "$w/other-platforms" >> "$w/fm-tools.tsv"
  mkdir -p "$w/shared"
  chmod 0777 "$w/shared"
  rm -f "$w/gate"
  TMPDIR="$w/shared" FM_STUB_CURL_GATE="$w/gate" fm_tool_in "$w" "$TOOL" verify-assets > "$w/out" 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- fm_tool_verify_download_in_flight \
    || { : > "$w/gate"; fail "verify-assets never started a download: $(cat "$w/out")"; }
  held=$(find "$w/shared" -mindepth 1)
  work=$(find "$w/cache" -maxdepth 1 -name '.verify.*' -type d)
  mode=$([ -z "$work" ] || perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$work")
  : > "$w/gate"
  rc=0
  wait "$pid" || rc=$?
  chmod 0755 "$w/shared"
  [ -z "$held" ] || fail "verify-assets downloaded into the shared TMPDIR: $held"
  [ -n "$work" ] || fail "verify-assets held no work directory in the cache root"
  [ "$mode" = 700 ] || fail "the verify work directory is not private: mode $mode"
  [ "$rc" -eq 0 ] || fail "verify-assets refused a matching asset (rc $rc): $(cat "$w/out")"
  [ -z "$(find "$w/cache" -name '.verify.*')" ] || fail "verify-assets left its work directory"
  : > "$w/curl.log"
  chmod 0777 "$w/cache"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" verify-assets 2>&1) || rc=$?
  chmod 0755 "$w/cache"
  [ "$rc" -eq 1 ] || fail "verify-assets accepted a cache root others can write (rc $rc): $out"
  assert_contains "$out" "nothing verified" "the refused cache root was not named"
  [ ! -s "$w/curl.log" ] || fail "verify-assets downloaded under a cache root others can write"
  pass "verify-assets downloads only into a private directory under the checked cache root, never a shared TMPDIR"
}

test_platform_mapping() {
  local w fakebin pair out rc
  w=$(fm_tool_test_world platform)
  fakebin="$w/uname-bin"
  mkdir -p "$fakebin"
  # shellcheck disable=SC2016 # The generated stub, not this test, expands its variables.
  printf '#!/usr/bin/env bash\ncase "$1" in -s) printf "%%s\\n" "$FM_UNAME_S" ;; -m) printf "%%s\\n" "$FM_UNAME_M" ;; esac\n' \
    > "$fakebin/uname"
  chmod +x "$fakebin/uname"
  for pair in Linux:x86_64:linux-x86_64 Linux:amd64:linux-x86_64 Linux:aarch64:linux-aarch64 \
    Linux:arm64:linux-aarch64 Darwin:x86_64:darwin-x86_64 Darwin:arm64:darwin-aarch64; do
    IFS=: read -r s m want <<EOF
$pair
EOF
    out=$(PATH="$fakebin:$PATH" FM_UNAME_S=$s FM_UNAME_M=$m bash -c '. "$1"; fm_tool_platform' _ "$ROOT/bin/fm-tools-lib.sh")
    [ "$out" = "$want" ] || fail "$s $m mapped to $out, not $want"
  done
  fm_tool_publish "$w" shellcheck 9.0.0 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  for pair in FreeBSD:x86_64 Linux:riscv64; do
    IFS=: read -r s m <<EOF
$pair
EOF
    rc=0
    out=$(PATH="$fakebin:$w/fakebin:$PATH" FM_UNAME_S=$s FM_UNAME_M=$m FM_TOOLS_FILE="$w/fm-tools.tsv" \
      FM_TOOLS_DIR="$w/cache" FM_STUB_STORE="$w/store" FM_STUB_CURL_LOG="$w/curl.log" \
      "$TOOL" path shellcheck 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$s $m was accepted"
    assert_contains "$out" "unsupported platform" "$s $m refusal did not name the platform"
  done
  [ ! -s "$w/curl.log" ] || fail "an unsupported platform reached a download"
  pass "uname aliases map to the four platforms, and an unsupported one refuses before any download"
}

test_latest_reports_current_behind_unknown() {
  local w out rc
  w=$(fm_tool_test_world latest)
  fm_tool_publish "$w" shellcheck 1.2.3 shellcheck tar.xz 'shellcheck-v{version}/shellcheck'
  fm_tool_publish "$w" actionlint 4.5.6 actionlint tar.gz actionlint
  printf '{"tag_name":"v1.2.3"}\n' > "$w/store/latest-fixture-shellcheck.json"
  printf '{"tag_name":"v4.5.6"}\n' > "$w/store/latest-fixture-actionlint.json"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "current pins exited $rc: $out"
  assert_contains "$out" "shellcheck: pinned 1.2.3, latest 1.2.3 (current)" "current was not reported"
  printf '{"tag_name":"v1.3.0"}\n' > "$w/store/latest-fixture-shellcheck.json"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "a behind pin exited $rc: $out"
  assert_contains "$out" "shellcheck: pinned 1.2.3, latest 1.3.0 (BEHIND; bump its tool and asset rows in bin/fm-tools.tsv)" \
    "behind was not reported with the registry to bump"
  printf '{"tag_name":"v1.2.3"}\n' > "$w/store/latest-fixture-shellcheck.json"
  rm "$w/store/latest-fixture-actionlint.json"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an unreadable release exited $rc: $out"
  assert_contains "$out" "actionlint: pinned 4.5.6, latest UNKNOWN" "unknown was not reported"
  : > "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an empty registry exited $rc: $out"
  rm "$w/fm-tools.tsv"
  rc=0
  out=$(fm_tool_in "$w" "$TOOL" latest 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a missing registry exited $rc: $out"
  pass "fm-tool.sh latest exits 0 current, 1 behind naming the registry, 2 unknown or with no pins to read"
}

fm_tool_cli_test_cases=(
test_verify_assets_checks_every_platform
test_verify_assets_stays_out_of_a_shared_tmpdir
test_platform_mapping
test_latest_reports_current_behind_unknown
)
fm_test_run_cases "${fm_tool_cli_test_cases[@]}" -- "$@"
