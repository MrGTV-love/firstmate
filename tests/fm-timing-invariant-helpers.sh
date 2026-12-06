#!/usr/bin/env bash
# Sourced helpers for deterministic call-count / step-count invariants that
# replace wall-clock assertions. Source after tests/lib.sh (needs fail, pass,
# fm_fakebin, fm_write_meta); not a standalone test.

# fm_stub_cmds <bindir> <log> <passthrough|deny> <cmd>...
# Writes a logging stub per command. passthrough execs the real tool after
# logging "<cmd>"; deny logs "<cmd> <args>" and exits 99.
fm_stub_cmds() {
  local bin=$1 log=$2 mode=$3 cmd real
  shift 3
  for cmd in "$@"; do
    real=$(command -v "$cmd" 2>/dev/null) || real=
    [ "$mode" = deny ] || [ -n "$real" ] || continue
    {
      printf '#!/bin/sh\nprintf '"'"'%%s %%s\n'"'"' '"'"'%s'"'"' "$*" >> '"'"'%s'"'"'\n' "$cmd" "$log"
      if [ "$mode" = deny ]; then printf 'exit 99\n'; else printf 'exec '"'"'%s'"'"' "$@"\n' "$real"; fi
    } > "$bin/$cmd"
    chmod +x "$bin/$cmd"
  done
}

# fm_assert_stubbed_hook <dir> <home> <stub-prefix> <stop_hook_active> <exit-code> <cmd>...
# Runs <dir>/bin/fm-turnend-guard.sh with every <cmd> replaced by a stub that
# logs and exits 99; fails on a wrong exit code or any stub call. Output lands
# in FM_HOOK_OUT (read by the caller).
# shellcheck disable=SC2034 # FM_HOOK_OUT is consumed by the sourcing test
fm_assert_stubbed_hook() {
  local dir=$1 home=$2 prefix=$3 active=$4 want=$5 bin status
  shift 5
  bin=$(fm_fakebin "$prefix-fakebin")
  fm_stub_cmds "$bin" "$prefix.log" deny "$@"
  FM_HOOK_OUT=$(printf '{"stop_hook_active":%s}' "$active" \
    | PATH="$bin:$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  expect_code "$want" "$status" "stop_hook_active=$active hook path must exit $want without slow probes"
  [ ! -s "$prefix.log" ] || fail "stop_hook_active=$active hook path invoked probe(s): $(cat "$prefix.log")"
}

# fm_assert_constant_classify_calls <log> <fakebin> <caps> <expected> <small_rows> <big_rows>
# Classifies a "❯ x" draft plus N glyph-led "  # heading" rows for both sizes.
# Echoes the call count; on a wrong verdict or a size-dependent count echoes
# a diagnostic instead and returns 1.
fm_assert_constant_classify_calls() {
  local log=$1 fakebin=$2 caps=$3 expected=$4 n screen i calls_small calls_big
  for n in "$5" "$6"; do
    screen='❯ x'
    for ((i = 1; i <= n; i++)); do screen="$screen"$'\n'"  # heading $i"; done
    : > "$log"
    [ "$(PATH="$fakebin:$PATH" fm_composer_classify_screen "$caps" "$screen")" = "$expected" ] \
      || { echo "$n rows did not classify $expected"; return 1; }
    if [ "$n" = "$5" ]; then calls_small=$(wc -l < "$log" | tr -d ' '); else calls_big=$(wc -l < "$log" | tr -d ' '); fi
  done
  [ "$calls_small" -eq "$calls_big" ] || { echo "$6 rows used $calls_big external calls vs $calls_small for $5 rows (draft was re-walked)"; return 1; }
  echo "$calls_big"
}

# fm_assert_pr_discovery_bounded <home> <fakebin>
fm_assert_pr_discovery_bounded() {
  local home=$1 fakebin=$2
  local countbin call_log cmd real i large_inode base_calls disc_calls base_grep_large disc_grep_large base_read_large disc_read_large base_head_large base_utime_large delta_calls out
  # Wrap external stream/text tools to prove PR discovery is completely skipped
  # when pr= is explicit and uses a constant O(1) streaming grep pass (never
  # per-line forks or repeated scans) over a 200,000-line status log.
  countbin=$(fm_fakebin "$home/countbin")
  call_log="$home/pr-discovery-calls.log"
  large_inode=$(stat -L -c %i "$home/state/large.status" 2>/dev/null || stat -L -f %i "$home/state/large.status")
  for cmd in grep tail head sed awk perl python3 cat dd; do
    real=$(command -v "$cmd" 2>/dev/null) || continue
    cat > "$countbin/$cmd" <<EOF
#!/bin/sh
printf '%s %s\n' '$cmd' "\$*" >> '$call_log'
if [ "\$(stat -L -c %i /dev/fd/0 2>/dev/null || stat -L -f %i /dev/fd/0 2>/dev/null)" = '$large_inode' ]; then
  printf '%s <stdin> large.status\n' '$cmd' >> '$call_log'
fi
exec '$real' "\$@"
EOF
    chmod +x "$countbin/$cmd"
  done
  printf 'pr=https://github.com/example/repo/pull/16\n' >> "$home/state/large.meta"
  : > "$call_log"
  out=$(PATH="$countbin:$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json)
  base_calls=$(wc -l < "$call_log" | tr -d ' ')
  base_grep_large=$(grep -c '^grep .*large\.status' "$call_log" || true)
  base_read_large=$(grep -cE '^(grep|tail|head|sed|awk|perl|python3|cat|dd) .*large\.status' "$call_log" || true)
  base_head_large=$(grep -cE '^head .*large\.status' "$call_log" || true)
  base_utime_large=$(grep -c '^perl -e utime.*large\.status' "$call_log" || true)
  printf '%s' "$out" | jq -e '.tasks[] | select(.id == "large") | .pr.url == "https://github.com/example/repo/pull/16" and .pr.source == "meta"' >/dev/null || fail "explicit pr= lost to the long status log"
  [ "$base_grep_large" -eq 0 ] || fail "explicit pr= still scanned large.status with grep ($base_grep_large times)"
  [ "$base_read_large" -eq 2 ] && [ "$base_head_large" -eq 1 ] && [ "$base_utime_large" -eq 1 ] \
    || fail "explicit pr= touched large.status beyond the one status read and its timestamp ($base_read_large reader calls: $base_head_large head, $base_utime_large utime)"
  fm_write_meta "$home/state/large.meta" "kind=ship" "remote_host=example.invalid"
  : > "$call_log"
  out=$(PATH="$countbin:$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json)
  disc_calls=$(wc -l < "$call_log" | tr -d ' ')
  disc_grep_large=$(grep -c '^grep .*large\.status' "$call_log" || true)
  disc_read_large=$(grep -cE '^(grep|tail|head|sed|awk|perl|python3|cat|dd) .*large\.status' "$call_log" || true)
  delta_calls=$((disc_calls - base_calls))
  printf '%s' "$out" | jq -e '.tasks[] | select(.id == "large") | .pr.url == "https://github.com/example/repo/pull/15" and .pr.source == "status_event"' >/dev/null || fail "long status log lost newest PR"
  [ "$disc_grep_large" -eq 1 ] && [ "$delta_calls" -le 4 ] && [ "$disc_read_large" -eq $((base_read_large + 1)) ] \
    || fail "PR discovery over 200,000-line status log did not stay constant-pass (grep on large.status=$disc_grep_large, reads of large.status=$disc_read_large vs $base_read_large with explicit pr=, added calls=$delta_calls)"
  local mode size step_log debug_env="$home/step-counter.sh" steps_explicit_small steps_explicit_mid steps_absent_small steps_absent_mid
  local small_lines=100 mid_lines=2000 count
  printf '%s\n' 'set -T' "trap 'printf x >> \"\$FM_TEST_STEP_LOG\"' DEBUG" > "$debug_env"
  for size in small mid; do
    count=$small_lines
    [ "$size" = small ] || count=$mid_lines
    {
      printf 'done: https://github.com/example/repo/pull/14\n'
      for ((i=0; i<count - 2; i++)); do printf 'working: routine progress\n'; done
      printf 'done: https://github.com/example/repo/pull/15\n'
    } > "$home/large.status.$size"
  done
  for mode in explicit absent; do
    fm_write_meta "$home/state/large.meta" "kind=ship" "remote_host=example.invalid"
    [ "$mode" = absent ] || printf 'pr=https://github.com/example/repo/pull/16\n' >> "$home/state/large.meta"
    for size in small mid; do
      cp "$home/large.status.$size" "$home/state/large.status"
      bash -c '. "$1"; status_open_decisions_incremental "$2" >/dev/null' \
        _ "$ROOT/bin/fm-classify-lib.sh" "$home/state/large.status" || fail "could not checkpoint $size fixture"
      step_log="$home/steps.$mode.$size"
      : > "$step_log"
      env BASH_ENV="$debug_env" FM_TEST_STEP_LOG="$step_log" PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --json > /dev/null 2> /dev/null
      eval "steps_${mode}_${size}=\$(wc -c < \"\$step_log\" | tr -d ' ')"
    done
  done
  local delta_lines=$((mid_lines - small_lines)) step_ceiling
  step_ceiling=$((3 * delta_lines + 500))
  [ $((steps_explicit_mid - steps_explicit_small)) -gt 0 ] && [ $((steps_explicit_mid - steps_explicit_small)) -le "$step_ceiling" ] \
    || fail "explicit pr= took $((steps_explicit_mid - steps_explicit_small)) extra shell steps over $delta_lines extra status lines; one pass allows at most $step_ceiling"
  [ $((steps_absent_mid - steps_absent_small)) -gt 0 ] && [ $((steps_absent_mid - steps_absent_small)) -le "$step_ceiling" ] \
    || fail "absent pr= took $((steps_absent_mid - steps_absent_small)) extra shell steps over $delta_lines extra status lines; one pass allows at most $step_ceiling"
  [ $((steps_absent_mid - steps_explicit_mid)) -le 200 ] \
    || fail "absent pr= added $((steps_absent_mid - steps_explicit_mid)) shell steps over explicit pr=; discovery walks the log in the shell instead of one streaming grep"
  pass "PR discovery skips explicit pr= and scans a 200,000-line log in one streaming pass (+$delta_calls calls)"
}
