#!/usr/bin/env bash
# Behavior tests for bin/fm-proc-chain.py and bin/fm-claude-fast-lock-lib.sh.
#
# Covers DP1-DP5, C2-C7, C15, and C18 (fast-path proc-chain contract, admission
# gate, pre-handshake fallback vs empty-response refusal, harness parity, two
# independent DSH Web ancestry walks, recycled Claude session identity, and
# fm-lock.sh cross-compatibility) strictly through runtime behavior.
# shellcheck disable=SC2016 # single-quoted scripts expand inside child shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-fast-lock)
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

LIB_FAST="$ROOT/bin/fm-claude-fast-lock-lib.sh"
LIB_BASE="$ROOT/bin/fm-session-lock-lib.sh"
PROC_CHAIN="$ROOT/bin/fm-proc-chain.py"
LOCK_BIN="$ROOT/bin/fm-lock.sh"

if [ -x /opt/homebrew/bin/python3 ]; then
  PY_REAL=/opt/homebrew/bin/python3
elif [ -x /usr/bin/python3 ]; then
  PY_REAL=/usr/bin/python3
else
  PY_REAL=$(command -v python3)
fi

write_proc_node() {  # <proc-root> <pid> <ppid> <comm> <cmdline-nul-or-plain> [has-comm:1|0] [cmdline-mode:nul|empty|unreadable]
  local root=$1 pid=$2 ppid=$3 comm=$4 cmd=${5:-} has_comm=${6:-1} cmode=${7:-nul}
  local pdir="$root/$pid"
  mkdir -p "$pdir"
  printf '%s (%s) S %s 1 1 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\n' "$pid" "$comm" "$ppid" > "$pdir/stat"
  if [ "$has_comm" -eq 1 ]; then
    printf '%s\n' "$comm" > "$pdir/comm"
  fi
  case "$cmode" in
    nul)
      "$PY_REAL" -c 'import sys; p=sys.argv[1]; s=sys.argv[2]; open(p,"wb").write(s.encode("utf-8")+b"\0")' \
        "$pdir/cmdline" "$cmd"
      ;;
    raw0)
      "$PY_REAL" -c 'import sys; open(sys.argv[1],"wb").write(b"\0".join(a.encode("utf-8") for a in sys.argv[2:])+b"\0")' \
        "$pdir/cmdline" "$cmd"
      ;;
    empty)
      : > "$pdir/cmdline"
      ;;
    unreadable)
      printf 'secret\0' > "$pdir/cmdline"
      chmod 000 "$pdir/cmdline"
      ;;
  esac
}

install_disposable_bin() {  # <dst-dir>
  local dst=$1 entry
  mkdir -p "$dst/bin"
  for entry in "$ROOT"/bin/*; do
    ln -s "$entry" "$dst/bin/${entry##*/}"
  done
}

# Write a non-pyenv python3 wrapper on PATH that redirects fm-proc-chain.py to
# use --proc-root <dir> while running /opt/homebrew or /usr/bin python3 cleanly.
make_proc_root_py_wrapper() {  # <wrapper-dir> <proc-root> [proc-chain-override]
  local wdir=$1 proot=$2 override=${3:-}
  mkdir -p "$wdir"
  cat > "$wdir/python3" <<SH
#!/usr/bin/env bash
set -u
REAL_PY=$(printf '%q' "$PY_REAL")
PROOT=$(printf '%q' "$proot")
OVR=$(printf '%q' "$override")
SH
  cat >> "$wdir/python3" <<'SH'
args=()
injected=0
for a in "$@"; do
  if [ "$injected" -eq 0 ] && [[ "$a" == *fm-proc-chain.py ]]; then
    [ -z "$OVR" ] || a=$OVR
    args+=("$a" --proc-root "$PROOT")
    injected=1
  else
    args+=("$a")
  fi
done
exec "$REAL_PY" "${args[@]}"
SH
  chmod +x "$wdir/python3"
}

test_proc_chain_cli_and_proc_root_contracts() {
  local work proot out rc bad_stat
  work="$TMP_ROOT/proc-chain-contracts"
  proot="$work/proc"
  mkdir -p "$proot"

  # Bad CLI invocations must exit 2 before emitting FM_PROC_CHAIN_V1.
  for case_args in \
    "" \
    "--bad-flag chain 1" \
    "--proc-root" \
    "--proc-root  chain 1" \
    "bogus 1" \
    "chain 0" \
    "chain -1" \
    "chain abc" \
    "one ٣" \
    "chain 1 extra"; do
    rc=0
    # shellcheck disable=SC2086
    out=$("$PY_REAL" -E -s "$PROC_CHAIN" $case_args 2>/dev/null) || rc=$?
    expect_code 2 "$rc" "bad cli ($case_args) must exit 2"
    assert_equals "" "$out" "bad cli ($case_args) must emit nothing before exit 2"
  done

  # Empty --proc-root string.
  rc=0
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "" chain 1 2>/dev/null) || rc=$?
  expect_code 2 "$rc" "empty --proc-root must exit 2"
  assert_equals "" "$out" "empty --proc-root must print nothing"

  # Absent PID exits 0 with header only (both live OS and --proc-root).
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$proot" one 99999) || fail "absent pid --proc-root failed"
  assert_equals "FM_PROC_CHAIN_V1" "$out" "absent pid under --proc-root must emit header only"
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" one 999999) || fail "absent pid live OS failed"
  assert_equals "FM_PROC_CHAIN_V1" "$out" "absent pid live OS must emit header only"

  # FM_PROC_ROOT_OVERRIDE env var must be ignored.
  write_proc_node "$proot" 4444 1 "claude" "claude" 1 nul
  out=$(FM_PROC_ROOT_OVERRIDE="$proot" "$PY_REAL" -E -s "$PROC_CHAIN" one 4444) || fail "override env probe failed"
  assert_equals "FM_PROC_CHAIN_V1" "$out" "fm-proc-chain.py must ignore FM_PROC_ROOT_OVERRIDE"

  # Linux /proc edge cases: parens/spaces in stat (comm), missing comm fallback,
  # single trailing newline strip from comm, unreadable cmdline -> args_ok=0,
  # PID 1 examination, and self-parent loop break.
  local p_weird="$proot/501"
  mkdir -p "$p_weird"
  printf '501 (claude (v2) spare) S 500 1 1 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0\n' > "$p_weird/stat"
  "$PY_REAL" -c 'import sys; open(sys.argv[1],"wb").write(b"/usr/bin/claude\0--tag\0a\tb\nc%0A\xF0\x9F\x9A\x80\0")' "$p_weird/cmdline"
  write_proc_node "$proot" 500 1 "claude" "claude" 1 unreadable
  write_proc_node "$proot" 1 0 "claude" "claude --ns" 1 nul
  # Self-parent node.
  write_proc_node "$proot" 600 600 "pi" "pi" 1 nul

  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$proot" chain 501) || fail "proc-root chain failed"
  assert_contains "$out" $'501\t500\t1\tclaude (v2) spare\t1\t/usr/bin/claude --tag a%09b%0Ac%250A🚀' \
    "proc-root must fallback to stat comm with parens/spaces and losslessly encode special chars"
  assert_contains "$out" $'\n500\t1\t1\tclaude\t0\t\n' "unreadable cmdline must set args_ok=0 without failing row"
  assert_contains "$out" $'\n1\t0\t1\tclaude\t1\tclaude --ns' "PID 1 must be examined before stopping"

  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$proot" chain 600) || fail "self-parent loop failed"
  assert_equals $'FM_PROC_CHAIN_V1\n600\t600\t1\tpi\t1\tpi' "$out" "self-parent must stop after emitting 1 row"

  # Single trailing newline strip from comm.
  mkdir -p "$proot/700"
  printf '700 (x) S 0 1 1 0 -1 0\n' > "$proot/700/stat"
  printf 'trailing \n' > "$proot/700/comm"
  printf 'trailing \0' > "$proot/700/cmdline"
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$proot" one 700) || fail "comm newline check failed"
  assert_contains "$out" $'700\t0\t1\ttrailing \t1\ttrailing ' "only a single trailing newline may be stripped from comm"

  # Malformed stat must exit 1 before printing FM_PROC_CHAIN_V1.
  bad_stat="$proot/800"
  mkdir -p "$bad_stat"
  printf '800 broken_stat_no_parens\n' > "$bad_stat/stat"
  rc=0
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$proot" one 800 2>/dev/null) || rc=$?
  expect_code 1 "$rc" "malformed stat must exit 1"
  assert_equals "" "$out" "malformed stat must exit before emitting header"

  # 16-hop boundary: hop 16 included, hop 17 excluded.
  local hproot="$work/hops" i prev=1 next
  mkdir -p "$hproot"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17; do
    if [ "$i" -eq 1 ]; then
      write_proc_node "$hproot" 901 0 "claude" "claude" 1 nul
    elif [ "$i" -eq 2 ]; then
      write_proc_node "$hproot" 902 901 "claude" "claude" 1 nul
    else
      next=$((900 + i))
      prev=$((900 + i - 1))
      write_proc_node "$hproot" "$next" "$prev" "bash" "bash" 1 nul
    fi
  done
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$hproot" chain 917) || fail "hop-17 chain failed"
  assert_contains "$out" $'\n902\t901\t1\tclaude\t1\tclaude' "hop 16 from 917 must be included"
  assert_not_contains "$out" $'\n901\t' "hop 17 from 917 must NOT be included"
  out=$("$PY_REAL" -E -s "$PROC_CHAIN" --proc-root "$hproot" chain 916) || fail "hop-16 chain failed"
  assert_contains "$out" $'\n901\t0\t1\tclaude\t1\tclaude' "hop 16 from 916 must include pid 901"

  # DP2 sensitivity control: shifting anchor to os.getpid() in disposable copy misses hop-16 target.
  install_disposable_bin "$work/sens"
  rm -f "$work/sens/bin/fm-proc-chain.py"
  "$PY_REAL" -c 'import sys; t=open(sys.argv[1]).read(); old="pid = start_pid"; assert old in t, "target missing"; open(sys.argv[2],"w").write(t.replace(old, "pid = os.getpid()"))' \
    "$PROC_CHAIN" "$work/sens/bin/fm-proc-chain.py"
  chmod +x "$work/sens/bin/fm-proc-chain.py"
  out=$("$PY_REAL" -E -s "$work/sens/bin/fm-proc-chain.py" --proc-root "$hproot" chain 916) || fail "sensitivity script errored"
  assert_not_contains "$out" $'\n901\t' "DP2 sensitivity control: os.getpid()-anchored mutant must fail hop-16 oracle"

  pass "fast-lock: fm-proc-chain.py CLI, --proc-root, encodings, PID 1, and 16-hop anchor contracts pass"
}

test_darwin_live_walk_comm_spaces_and_multibyte_decode() {
  [ "$(uname -s)" = Darwin ] || { pass "fast-lock: darwin live walk skipped on $(uname -s)"; return 0; }
  local work fakebin out expected_arg dec_comm dec_args
  work="$TMP_ROOT/darwin-live"
  fakebin=$(fm_fakebin "$work/fakebin")
  ln -s /bin/bash "$fakebin/claude bg-spare"
  expected_arg=$'line1\nline2\t🚀%0Aend'
  out=$(
    OUT_FILE="$work/chain.out" ARG_VAL="$expected_arg" "$fakebin/claude bg-spare" -c '
      "$1" -E -s "$2" chain "$$" > "$OUT_FILE"
    ' _ "$PY_REAL" "$PROC_CHAIN" "$expected_arg"
  ) || fail "darwin live claude bg-spare child failed"
  out=$(cat "$work/chain.out")
  assert_equals "FM_PROC_CHAIN_V1" "${out%%$'\n'*}" "darwin live walk must start with FM_PROC_CHAIN_V1"
  local first_row=${out#*$'\n'}
  first_row=${first_row%%$'\n'*}
  dec_comm=$(bash -c '. "$1"; _fm_claude_fast_parse_row "$2" pid ppid cok cenc aok aenc || exit 1; _fm_claude_fast_decode d "$cenc"; printf "%s" "$d"' _ "$LIB_FAST" "$first_row") \
    || fail "darwin row parse failed: $first_row"
  assert_equals "$fakebin/claude bg-spare" "$dec_comm" "darwin live walk must preserve comm with interior space"
  dec_args=$(bash -c '. "$1"; _fm_claude_fast_parse_row "$2" p pp c ce a ae; _fm_claude_fast_decode d "$ae"; printf "%s" "$d"' _ "$LIB_FAST" "$first_row") \
    || fail "darwin args decode failed"
  local raw_aenc
  raw_aenc=$(bash -c '. "$1"; _fm_claude_fast_parse_row "$2" p pp c ce a ae; printf "%s" "$ae"' _ "$LIB_FAST" "$first_row")
  assert_contains "$raw_aenc" "%250A" "raw encoded args must escape literal %0A as %250A"
  assert_contains "$dec_args" '\012line2\011M-pM^_M^ZM^@%0Aend' "decoded darwin args must preserve vis(3) escaping and literal %0A"
  pass "fast-lock: Darwin live chain walk preserves comm spaces, strvis escapes, and %0A round-trip"
}

test_use_py_gate_and_python_env_hardening() {
  local work evil_dir fakebin rc
  work="$TMP_ROOT/use-py-gate"
  mkdir -p "$work"

  # Normal admission succeeds.
  bash -c '. "$1" && _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "_fm_claude_fast_use_py failed in clean env"

  # Cursor vars reject Python path.
  ! CURSOR_AGENT=1 bash -c '. "$1" && _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "CURSOR_AGENT must reject fast path"
  ! CURSOR_INVOKED_AS=agent bash -c '. "$1" && _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "CURSOR_INVOKED_AS must reject fast path"

  # Unreadable/missing fm-proc-chain.py rejects Python path.
  install_disposable_bin "$work/no-py"
  rm -f "$work/no-py/bin/fm-proc-chain.py"
  ! bash -c '. "$1" && _fm_claude_fast_use_py' _ "$work/no-py/bin/fm-claude-fast-lock-lib.sh" \
    || fail "missing fm-proc-chain.py must reject fast path"
  cp "$PROC_CHAIN" "$work/no-py/bin/fm-proc-chain.py"
  chmod 000 "$work/no-py/bin/fm-proc-chain.py"
  ! bash -c '. "$1" && _fm_claude_fast_use_py' _ "$work/no-py/bin/fm-claude-fast-lock-lib.sh" \
    || fail "unreadable fm-proc-chain.py must reject fast path"
  chmod 644 "$work/no-py/bin/fm-proc-chain.py"

  # Non-system ps on PATH, shell function ps, shell function kill, or mutated fm_session_lock_proc reject fast path.
  fakebin=$(fm_fakebin "$work/fake-ps")
  printf '#!/bin/sh\nexit 0\n' > "$fakebin/ps"
  chmod +x "$fakebin/ps"
  ! PATH="$fakebin:$PATH" bash -c '. "$1" && _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "fake ps on PATH must reject fast path"
  ! bash -c '. "$1"; ps() { :; }; _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "function ps must reject fast path"
  ! bash -c '. "$1"; kill() { :; }; _fm_claude_fast_use_py' _ "$LIB_FAST" || fail "function kill must reject fast path"
  ! bash -c '. "$1"; fm_session_lock_proc() { :; }; _fm_claude_fast_use_py' _ "$LIB_FAST" \
    || fail "post-source fm_session_lock_proc override must reject fast path"

  # Hostile PYTHONPATH / PYTHONSTARTUP / PYTHONHOME / PYTHONUSERBASE neutralized by -E -s.
  evil_dir="$work/evil-py"
  mkdir -p "$evil_dir"
  cat > "$evil_dir/sitecustomize.py" <<SH
with open("$work/hijacked-pythonpath", "w") as f:
    f.write("hijacked\n")
SH
  cat > "$evil_dir/startup.py" <<SH
with open("$work/hijacked-startup", "w") as f:
    f.write("hijacked\n")
SH
  PYTHONPATH="$evil_dir" PYTHONSTARTUP="$evil_dir/startup.py" PYTHONHOME="$evil_dir" PYTHONUSERBASE="$evil_dir" \
    bash -c '. "$1"; fm_claude_fast_ancestry_pids >/dev/null 2>&1 || true' _ "$LIB_FAST"
  assert_absent "$work/hijacked-pythonpath" "PYTHONPATH sitecustomize executed despite -E -s"
  assert_absent "$work/hijacked-startup" "PYTHONSTARTUP executed despite -E -s"

  rm -rf "$work/sens"
  install_disposable_bin "$work/sens"
  rm -f "$work/sens/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); a="CURSOR_AGENT:-"; b="[ \"$(declare -f fm_session_lock_proc 2>/dev/null || true)\" = \"$_FM_CLAUDE_FAST_ORIG_LOCK_PROC_DEF\" ] || return 1"; assert a in s and b in s; s=s.replace(a,"NEVER_SET_VAR_A:-").replace(b,":"); open(sys.argv[2],"w").write(s)' "$LIB_FAST" "$work/sens/bin/fm-claude-fast-lock-lib.sh"
  rc=0; CURSOR_AGENT=1 bash -c '. "$1" && _fm_claude_fast_use_py' _ "$work/sens/bin/fm-claude-fast-lock-lib.sh" || rc=$?
  expect_code 0 "$rc" "DP1 sensitivity control: removing CURSOR_AGENT check must admit Python"
  rc=0; bash -c '. "$1"; fm_session_lock_proc() { :; }; _fm_claude_fast_use_py' _ "$work/sens/bin/fm-claude-fast-lock-lib.sh" || rc=$?
  expect_code 0 "$rc" "C7 sensitivity control: removing fm_session_lock_proc check must admit mutated proc reader"

  rm -f "$work/sens/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="\"$_FM_PY_BIN\" -E -s"; assert old in s; open(sys.argv[2],"w").write(s.replace(old,"\"$_FM_PY_BIN\""))' "$LIB_FAST" "$work/sens/bin/fm-claude-fast-lock-lib.sh"
  PYTHONPATH="$evil_dir" bash -c '. "$1"; fm_claude_fast_ancestry_pids >/dev/null 2>&1 || true' _ "$work/sens/bin/fm-claude-fast-lock-lib.sh"
  assert_present "$work/hijacked-pythonpath" "C7 sensitivity control: dropping -E -s must execute hostile sitecustomize"

  pass "fast-lock: _fm_claude_fast_use_py admission gates and Python -E -s hardening pass"
}

test_fast_vs_shell_harness_parity_and_lookalikes() {
  local work proot fakeps pywrap spec fast_pids base_pids fast_alive base_alive rc_f rc_b dsh_js
  work="$TMP_ROOT/harness-parity"
  mkdir -p "$work/dsh-pkg/node_modules/@deepseek-ai/dsh/lib"
  dsh_js="$work/dsh-pkg/node_modules/@deepseek-ai/dsh/lib/bin.js"
  : > "$dsh_js"
  sleep 60 &
  local live_bg=$!

  local specs=(
    "claude|claude|/usr/local/bin/claude --resume|0"
    "claude-ver|9.99.0-rc.1|/Users/u/.local/share/claude/versions/9.99.0-rc.1 --resume|0"
    "claude-space|claude bg-spare|claude bg-spare --mcp|0"
    "pi|pi|pi --mode rpc|0"
    "pi-signed|pi-signed|pi-signed --strict|0"
    "codex|codex|codex exec foo|0"
    "opencode|opencode|opencode run|0"
    "grok|grok|grok chat|0"
    "kimi|kimi|kimi cli|0"
    "cursor-agent|cursor-agent|/Users/u/.cursor/bin/cursor-agent|0"
    "cursor-ver|MainThread|/Users/u/.local/share/cursor-agent/versions/2026.08.11/cursor-agent --flag|0"
    "dsh-web|node|node $dsh_js|0"
    "dsh|dsh|dsh|0"
    "dsh-tui|dsh-tui|dsh-tui|0"
    "omp|omp|omp|0"
    "look-agent|agent|/opt/agent|1"
    "look-spider|spider|spider|1"
    "look-comp|comp|comp|1"
    "look-ompd|ompd|ompd|1"
    "look-hook|bash|bash bin/fm-claude-stop-autoarm.sh|1"
  )

  for spec in "${specs[@]}"; do
    local tag comm args expect_rc
    IFS='|' read -r tag comm args expect_rc <<<"$spec"
    proot="$work/$tag/proc"
    fakeps="$work/$tag/fakeps"
    pywrap="$work/$tag/pywrap"
    mkdir -p "$proot" "$fakeps" "$pywrap"

    # Populate proc_root with $live_bg (known live PID in OS!) AND build fake ps.
    write_proc_node "$proot" "$live_bg" 1 "$comm" "$args" 1 nul
    write_proc_node "$proot" 1 0 "init" "init" 1 nul
    cat > "$fakeps/ps" <<SH
#!/usr/bin/env bash
field= pid=
while [ "\$#" -gt 0 ]; do
  case "\$1" in -o) field=\$2; shift 2 ;; -p) pid=\$2; shift 2 ;; *) shift ;; esac
done
case "\$pid:\$field" in
  1:comm=) printf 'init\n' ;;
  1:args=) printf 'init\n' ;;
  1:ppid=) printf '0\n' ;;
  $live_bg:comm=) printf '%s\n' $(printf '%q' "$comm") ;;
  $live_bg:args=) printf '%s\n' $(printf '%q' "$args") ;;
  $live_bg:ppid=) printf '1\n' ;;
  *:comm=) printf 'bash\n' ;;
  *:args=) printf 'bash\n' ;;
  *:ppid=) printf '%s\n' '$live_bg' ;;
esac
SH
    chmod +x "$fakeps/ps"
    make_proc_root_py_wrapper "$pywrap" "$proot"

    # Compare fm_claude_fast_pid_alive vs fm_harness_pid_alive for $live_bg,
    # and run fm_claude_fast_ancestry_pids inside a bash -c node written with $$.
    rc_f=0; rc_b=0
    fast_alive=$(PATH="$pywrap:$PATH" bash -c '. "$1"; fm_claude_fast_pid_alive "$2"' _ "$LIB_FAST" "$live_bg" 2>&1) || rc_f=$?
    base_alive=$(PATH="$fakeps:$PATH" bash -c '. "$1"; fm_harness_pid_alive "$2"' _ "$LIB_BASE" "$live_bg" 2>&1) || rc_b=$?
    expect_code "$expect_rc" "$rc_f" "fast pid_alive parity ($tag)"
    expect_code "$expect_rc" "$rc_b" "base pid_alive parity ($tag)"
    assert_equals "$base_alive" "$fast_alive" "pid_alive output parity ($tag)"

    rc_f=0; rc_b=0
    fast_pids=$(PATH="$pywrap:$PATH" PROOT="$proot" COMM="$comm" ARGS="$args" LIVE_BG="$live_bg" LIB_FAST="$LIB_FAST" bash -c '
      pdir="$PROOT/$$"
      mkdir -p "$pdir"
      printf "%s (bash) S %s 1 1 0\n" "$$" "$LIVE_BG" > "$pdir/stat"
      printf "bash\n" > "$pdir/comm"
      printf "bash\0" > "$pdir/cmdline"
      . "$LIB_FAST"
      fm_claude_fast_ancestry_pids
    ') || rc_f=$?
    base_pids=$(PATH="$fakeps:$PATH" bash -c '. "$1"; fm_harness_ancestry_pids' _ "$LIB_BASE") || rc_b=$?
    expect_code "$expect_rc" "$rc_f" "fast ancestry parity ($tag)"
    expect_code "$expect_rc" "$rc_b" "base ancestry parity ($tag)"
    if [ "$expect_rc" -eq 0 ]; then
      assert_equals "$live_bg" "$fast_pids" "fast ancestry pid ($tag)"
      assert_equals "$base_pids" "$fast_pids" "ancestry parity ($tag)"
    fi
  done

  kill "$live_bg" 2>/dev/null || true
  wait "$live_bg" 2>/dev/null || true

  # C2 sensitivity control: dropping ^pi$ / ^omp$ anchor or whole-component check falsely matches spider / script.
  rm -rf "$work/sens"
  install_disposable_bin "$work/sens"
  rm -f "$work/sens/bin/fm-session-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = "^pi$|^pi-signed$|^omp$"
assert old in s, "target regex missing"
open(sys.argv[2], "w").write(s.replace(old, "pi|omp"))
' "$LIB_BASE" "$work/sens/bin/fm-session-lock-lib.sh"
  proot="$work/look-spider/proc"
  pywrap="$work/look-spider/pywrap"
  sleep 60 &
  local bg2=$!
  write_proc_node "$proot" "$bg2" 1 "spider" "spider" 1 nul
  rc_f=0
  PATH="$pywrap:$PATH" bash -c '. "$1"; fm_claude_fast_pid_alive "$2"' _ "$work/sens/bin/fm-claude-fast-lock-lib.sh" "$bg2" || rc_f=$?
  kill "$bg2" 2>/dev/null || true
  wait "$bg2" 2>/dev/null || true
  expect_code 0 "$rc_f" "C2 sensitivity control: dropping ^pi$ anchor must falsely match spider"

  pass "fast-lock: fast vs shell parity across all harnesses and lookalike sensitivity control pass"
}

test_pre_handshake_fallback_vs_zero_row_and_errexit_parity() {
  local work fake_claude fallback_log proot pywrap rc out
  work="$TMP_ROOT/fallback-errexit"
  fake_claude=$(fm_fakebin "$work/fc")
  ln -s /bin/bash "$fake_claude/claude"
  mkdir -p "$work/state" "$work/empty-proc"
  fallback_log="$work/ps-fallback-count"

  # Helper wrapper that fails fm-proc-chain.py pre-handshake per MODE, while passing
  # through fm-proc-info.py so sandbox ps(126)->fm-proc-info.py baseline works!
  cat > "$work/py-fault" <<SH
#!/usr/bin/env bash
set -u
REAL_PY=$(printf '%q' "$PY_REAL")
MODE=\${FM_TEST_PY_FAULT_MODE:-ok}
case "\$*" in
  *fm-proc-chain.py*)
    case "\$MODE" in
      init_fs_encoding)
        printf 'Fatal Python error: init_fs_encoding\n' >&2
        exit 1
        ;;
      exit2) exit 2 ;;
      exit125) exit 125 ;;
      exit126) exit 126 ;;
      exit127) exit 127 ;;
      sigterm) kill -TERM "\$\$"; sleep 1 ;;
      badheader) printf 'GARBAGE_NO_HEADER\n'; exit 0 ;;
      zerorow)
        printf 'FM_PROC_CHAIN_V1\n'
        exit 0
        ;;
    esac
    ;;
  *fm-proc-info.py*)
    printf 'info\n' >> $(printf '%q' "$fallback_log")
    ;;
esac
exec "\$REAL_PY" "\$@"
SH
  chmod +x "$work/py-fault"
  mkdir -p "$work/wbin"
  ln -s "$work/py-fault" "$work/wbin/python3"

  # 1. Pre-handshake faults must transparently fall back to untouched fm-session-lock-lib.sh
  # inside a live claude session holding state/.lock!
  local mode
  for mode in init_fs_encoding exit2 exit125 exit126 exit127 sigterm badheader; do
    "$fake_claude/claude" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      FM_TEST_PY_FAULT_MODE="$2" PATH="$1/wbin:$PATH" bash -c "
        . \"$3\"
        fm_claude_fast_owned_by_self \"$1/state\" || exit 1
        fm_claude_fast_ancestry_pids >/dev/null || exit 1
        fm_claude_fast_pid_alive $$ || exit 1
      "
    ' _ "$work" "$mode" "$LIB_FAST" || fail "pre-handshake fault ($mode) failed instead of falling back"
  done

  # 2. Valid FM_PROC_CHAIN_V1 with 0 rows MUST refuse (exit 1) WITHOUT falling back.
  : > "$fallback_log"
  rc=0
  "$fake_claude/claude" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_TEST_PY_FAULT_MODE=zerorow PATH="$1/wbin:$PATH" bash -c "
      . \"$2\"
      fm_claude_fast_owned_by_self \"$1/state\"
    "
  ' _ "$work" "$LIB_FAST" || rc=$?
  expect_code 1 "$rc" "FM_PROC_CHAIN_V1 with 0 rows must refuse without fallback"
  assert_equals "" "$(cat "$fallback_log")" "FM_PROC_CHAIN_V1 0-row refusal must make 0 shell fallback calls"

  # Also verify fm_claude_fast_pid_alive with FM_PROC_CHAIN_V1 + 0 rows makes 0 fallback calls
  # even when target PID IS a live claude process (where shell fallback would allow!).
  : > "$fallback_log"
  rc=0
  FM_TEST_PY_FAULT_MODE=zerorow PATH="$work/wbin:$PATH" "$fake_claude/claude" -c '. "$1"; fm_claude_fast_pid_alive "$$"' _ "$LIB_FAST" || rc=$?
  expect_code 1 "$rc" "pid_alive with FM_PROC_CHAIN_V1 0 rows must refuse live claude without fallback"
  assert_equals "" "$(cat "$fallback_log")" "pid_alive 0-row refusal must make 0 shell fallback calls"

  # 3. Non-executable _FM_PY_BIN falls back cleanly.
  mkdir -p "$work/nonexecbin"
  printf '#!/bin/sh\nexit 0\n' > "$work/nonexecbin/python3"
  chmod 644 "$work/nonexecbin/python3"
  # Isolate PATH from /opt/homebrew and /usr/bin? _fm_claude_fast_use_py falls back to /opt/homebrew/bin/python3;
  # verify disposable copy whose direct paths are masked fails over to untouched shell walk cleanly.
  install_disposable_bin "$work/nonexec-lib"
  rm -f "$work/nonexec-lib/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
s = s.replace("/opt/homebrew/bin/python3", "/nonexistent/py3")
s = s.replace("/usr/bin/python3", "/nonexistent/usrpy3")
open(sys.argv[2], "w").write(s)
' "$LIB_FAST" "$work/nonexec-lib/bin/fm-claude-fast-lock-lib.sh"
  "$fake_claude/claude" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    PATH="$1/nonexecbin:/bin:/usr/bin" bash -c ". \"$2\"; fm_claude_fast_owned_by_self \"$1/state\""
  ' _ "$work" "$work/nonexec-lib/bin/fm-claude-fast-lock-lib.sh" \
    || fail "non-executable _FM_PY_BIN fallback failed"

  # 4. POSIX + errexit (and set -u) parity on args_ok=0.
  proot="$work/posix-proc"
  pywrap="$work/posix-py"
  mkdir -p "$proot" "$pywrap"
  make_proc_root_py_wrapper "$pywrap" "$proot"
  mkdir -p "$work/posix-ps"
  cat > "$work/posix-ps/ps" <<'SH'
#!/usr/bin/env bash
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in -o) field=$2; shift 2 ;; -p) pid=$2; shift 2 ;; *) shift ;; esac
done
case "$field" in
  comm=) printf 'claude\n' ;;
  args=) exit 1 ;;
  ppid=) printf '1\n' ;;
esac
SH
  chmod +x "$work/posix-ps/ps"

  # Direct call vs $(...) under /bin/bash -e -o posix -u: both baseline and fast must agree.
  local base_posix_rc=0 fast_posix_rc=0
  PATH="$work/posix-ps:$PATH" /bin/bash -e -o posix -u -c '. "$1"; pids=$(fm_harness_ancestry_pids)' _ "$LIB_BASE" 2>/dev/null || base_posix_rc=$?
  PATH="$pywrap:$PATH" PROOT="$proot" LIB_FAST="$LIB_FAST" /bin/bash -e -o posix -u -c '
    pdir="$PROOT/$$"
    mkdir -p "$pdir"
    printf "%s (claude) S 1 1 1 0\n" "$$" > "$pdir/stat"
    printf "claude\n" > "$pdir/comm"
    : > "$pdir/cmdline"
    chmod 000 "$pdir/cmdline"
    . "$LIB_FAST"
    pids=$(fm_claude_fast_ancestry_pids)
  ' 2>/dev/null || fast_posix_rc=$?
  expect_code "$base_posix_rc" "$fast_posix_rc" 'POSIX+errexit ancestry $(...) parity when args_ok=0'

  printf '1\n' > "$work/posix-state-check"
  local sdir="$work/posix-state"
  mkdir -p "$sdir"
  base_posix_rc=0; fast_posix_rc=0
  PATH="$work/posix-ps:$PATH" /bin/bash -e -o posix -u -c 'printf "%s\n" "$$" > "$2/.lock"; . "$1"; fm_session_lock_owned_by_self "$2"' _ "$LIB_BASE" "$sdir" 2>/dev/null || base_posix_rc=$?
  PATH="$pywrap:$PATH" PROOT="$proot" /bin/bash -e -o posix -u -c '
    pdir="$PROOT/$$"
    mkdir -p "$pdir"
    printf "%s (claude) S 1 1 1 0\n" "$$" > "$pdir/stat"
    printf "claude\n" > "$pdir/comm"
    : > "$pdir/cmdline"
    chmod 000 "$pdir/cmdline"
    printf "%s\n" "$$" > "$2/.lock"
    . "$1"
    fm_claude_fast_owned_by_self "$2"
  ' _ "$LIB_FAST" "$sdir" 2>/dev/null || fast_posix_rc=$?
  expect_code "$base_posix_rc" "$fast_posix_rc" "POSIX+errexit owned_by_self parity when args_ok=0"

  # Sensitivity controls (C6):
  # (a) Broken exit-1 fallback in disposable copy fails when Python exits 1.
  rm -rf "$work/sens-c6"
  install_disposable_bin "$work/sens-c6"
  rm -f "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = """  if [ "$rc" -ne 0 ] || [ "${raw1%%\x27\\n\x27*}" != FM_PROC_CHAIN_V1 ]; then""".replace("\x27\\n\x27", "$\x27\\n\x27")
assert old in s, "target line missing"
open(sys.argv[2], "w").write(s.replace(old, "  if false; then", 1))
' "$LIB_FAST" "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  rc=0
  "$fake_claude/claude" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_TEST_PY_FAULT_MODE=init_fs_encoding PATH="$1/wbin:$PATH" bash -c ". \"$2\"; fm_claude_fast_owned_by_self \"$1/state\""
  ' _ "$work" "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh" || rc=$?
  expect_code 1 "$rc" "C6 sensitivity control: breaking exit-1 fallback must fail ownership"

  # (b) Allowing fallback on 0-row FM_PROC_CHAIN_V1 improperly falls through to shell walk.
  rm -f "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = "_fm_claude_fast_match_raw \"$raw1\" || return 1"
assert old in s, "target line missing"
open(sys.argv[2], "w").write(s.replace(old, "_fm_claude_fast_match_raw \"$raw1\" || { fm_session_lock_owned_by_self \"$state\"; return; }"))
' "$LIB_FAST" "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  : > "$fallback_log"
  rc=0
  "$fake_claude/claude" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_TEST_PY_FAULT_MODE=zerorow PATH="$1/wbin:$PATH" bash -c ". \"$2\"; fm_claude_fast_owned_by_self \"$1/state\""
  ' _ "$work" "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh" || rc=$?
  expect_code 0 "$rc" "C6 sensitivity control: falling back after 0-row FM_PROC_CHAIN_V1 must trip canary"

  # (c) Removing args_ok != 1 POSIX+errexit guard causes divergence (returns 0 instead of 1).
  rm -f "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = "_chk=$(false; printf ok) || return 1"
assert old in s, "target line missing"
open(sys.argv[2], "w").write(s.replace(old, "_chk=ok"))
' "$LIB_FAST" "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh"
  rc=0
  PATH="$pywrap:$PATH" PROOT="$proot" /bin/bash -e -o posix -u -c '
    pdir="$PROOT/$$"
    mkdir -p "$pdir"
    printf "%s (claude) S 1 1 1 0\n" "$$" > "$pdir/stat"
    printf "claude\n" > "$pdir/comm"
    : > "$pdir/cmdline"
    chmod 000 "$pdir/cmdline"
    printf "%s\n" "$$" > "$2/.lock"
    . "$1"
    fm_claude_fast_owned_by_self "$2"
  ' _ "$work/sens-c6/bin/fm-claude-fast-lock-lib.sh" "$sdir" 2>/dev/null || rc=$?
  [ "$rc" -ne "$base_posix_rc" ] || fail "C6 sensitivity control: removing args_ok POSIX guard failed to diverge"

  pass "fast-lock: pre-handshake fallbacks, 0-row refusal, and POSIX+errexit parity pass"
}

test_native_dsh_web_two_walks_and_session_edges() {
  local work proot pywrap node_bin rc sym_fast sym_base
  work="$TMP_ROOT/dsh-two-walks"
  mkdir -p "$work/state" "$work/node_modules/@deepseek-ai/dsh/lib"
  node_bin=$(command -v node 2>/dev/null || true)

  # Constructed node binary path at @deepseek-ai/dsh/lib/bin.js (same Node process running fast-path shell!).
  cat > "$work/node_modules/@deepseek-ai/dsh/lib/bin.js" <<'JS'
const { execFileSync } = require("child_process");
try {
  execFileSync("/bin/bash", ["-c", process.env.FM_TEST_WEB_CMD], { stdio: "inherit" });
} catch (e) {
  process.exit(e.status || 1);
}
JS
  proot="$work/proc"
  pywrap="$work/pywrap"
  mkdir -p "$proot" "$pywrap"
  make_proc_root_py_wrapper "$pywrap" "$proot"

  # 1. Native DSH Web sidecar states via proc-root backed by a real live bash ancestor.
  if [ -n "$node_bin" ]; then
    local web_cmd='
      pdir="$PROOT/$$"
      mkdir -p "$pdir" "$PROOT/$PPID"
      printf "%s (node) S 1 1 1 0\n" "$PPID" > "$PROOT/$PPID/stat"
      printf "node\n" > "$PROOT/$PPID/comm"
      printf "node\0%s\0" "$DSH_JS" > "$PROOT/$PPID/cmdline"
      printf "%s (bash) S %s 1 1 0\n" "$$" "$PPID" > "$pdir/stat"
      printf "bash\n" > "$pdir/comm"
      printf "bash\0" > "$pdir/cmdline"
      printf "%s\n" "$PPID" > "$STATE/.lock"
      . "$LIB_FAST"
      # Missing sidecar -> refuse (1).
      rm -f "$STATE/.lock-session"
      fm_claude_fast_owned_by_self "$STATE" && exit 10
      # Matching sidecar -> allow (0).
      printf "dsh-web:sess-1\n" > "$STATE/.lock-session"
      fm_claude_fast_owned_by_self "$STATE" || exit 11
      # Mismatched sidecar -> refuse (1).
      printf "dsh-web:sess-other\n" > "$STATE/.lock-session"
      fm_claude_fast_owned_by_self "$STATE" && exit 12
      # chmod 000 sidecar -> refuse (1) because DSH_PROFILE=web requires native ID.
      printf "dsh-web:sess-1\n" > "$STATE/.lock-session"
      chmod 000 "$STATE/.lock-session"
      fm_claude_fast_owned_by_self "$STATE" && exit 13
      chmod 600 "$STATE/.lock-session"
      # Symlinked sidecar -> refuse (1).
      printf "dsh-web:sess-1\n" > "$STATE/.sym-target"
      ln -sf "$STATE/.sym-target" "$STATE/.lock-session"
      fm_claude_fast_owned_by_self "$STATE" && exit 14
      rm -f "$STATE/.lock-session"
      exit 0
    '
    PATH="$pywrap:$PATH" DSH_PROFILE=web DSH_SHELL=1 DSH_SESSION_ID=sess-1 \
      PROOT="$proot" DSH_JS="$work/node_modules/@deepseek-ai/dsh/lib/bin.js" \
      STATE="$work/state" LIB_FAST="$LIB_FAST" FM_TEST_WEB_CMD="$web_cmd" \
      "$node_bin" "$work/node_modules/@deepseek-ai/dsh/lib/bin.js" \
      || fail "native DSH Web sidecar isolation failed (rc=$?)"
  fi

  # Matching Claude PID with chmod 000 .lock-session preserves baseline allow (requires_native_id treats unreadable as absent).
  local fc="$work/fc"
  fc=$(fm_fakebin "$work/fc")
  ln -s /bin/bash "$fc/claude"
  mkdir -p "$work/claude000"
  "$fc/claude" -c '
    printf "%s\n" "$$" > "$1/.lock"
    printf "dsh-web:x\n" > "$1/.lock-session"
    chmod 000 "$1/.lock-session"
    . "$2"
    rc_fast=0; fm_claude_fast_owned_by_self "$1" || rc_fast=$?
    chmod 600 "$1/.lock-session" 2>/dev/null || true
    chmod 000 "$1/.lock-session"
    rc_base=0; fm_session_lock_owned_by_self "$1" || rc_base=$?
    chmod 600 "$1/.lock-session" 2>/dev/null || true
    [ "$rc_fast" -eq 0 ] && [ "$rc_base" -eq 0 ]
  ' _ "$work/claude000" "$LIB_FAST" || fail "matching Claude PID chmod 000 .lock-session baseline parity failed"

  # Symlink state/.lock parity across fast vs base vs foreign_owner_live vs inspect.
  mkdir -p "$work/sym"
  "$fc/claude" -c '
    printf "%s\n" "$$" > "$1/.lock.real"
    ln -sf "$1/.lock.real" "$1/.lock"
    . "$2"
    fm_claude_fast_owned_by_self "$1"; echo "fast=$?"
    fm_session_lock_owned_by_self "$1"; echo "base=$?"
    fm_session_lock_foreign_owner_live "$1"; echo "foreign=$?"
    fm_session_lock_inspect "$1"; echo "inspect=$FM_LOCK_INSPECT_STATE"
  ' _ "$work/sym" "$LIB_FAST" > "$work/sym.out"
  sym_fast=$(sed -n 's/^fast=//p' "$work/sym.out")
  sym_base=$(sed -n 's/^base=//p' "$work/sym.out")
  assert_equals "$sym_base" "$sym_fast" "symlink .lock fast vs baseline owned_by_self must match"
  assert_grep 'foreign=1' "$work/sym.out" "symlink .lock must stay rejected by untouched foreign_owner_live"
  assert_grep 'inspect=unreadable' "$work/sym.out" "symlink .lock must stay unreadable in untouched inspect"

  # Closer claude with inherited DSH_PROFILE=web must NOT claim Web identity (denies mismatch).
  mkdir -p "$work/closer-claude"
  "$fc/claude" -c '
    printf "%s\n" "$$" > "$1/.lock"
    printf "dsh-web:sess-1\n" > "$1/.lock-session"
    . "$2"
    DSH_PROFILE=web DSH_SHELL=1 DSH_SESSION_ID=sess-1 fm_claude_fast_owned_by_self "$1"
  ' _ "$work/closer-claude" "$LIB_FAST" && fail "closer claude with DSH_PROFILE=web must refuse dsh-web: sidecar"

  # C3 sensitivity control: bypassing native ID comparison in disposable copy fails refusal oracle.
  install_disposable_bin "$work/sens-c3"
  rm -f "$work/sens-c3/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = "[ \"$recorded\" = \"$trusted\" ]"
assert old in s, "target line missing"
open(sys.argv[2], "w").write(s.replace(old, "[ -n \"$recorded\" ] || [ -n \"$trusted\" ]"))
' "$LIB_FAST" "$work/sens-c3/bin/fm-claude-fast-lock-lib.sh"
  if [ -n "$node_bin" ]; then
    rc=0
    PATH="$pywrap:$PATH" DSH_PROFILE=web DSH_SHELL=1 DSH_SESSION_ID=sess-1 \
      PROOT="$proot" DSH_JS="$work/node_modules/@deepseek-ai/dsh/lib/bin.js" \
      STATE="$work/state" LIB_FAST="$work/sens-c3/bin/fm-claude-fast-lock-lib.sh" \
      FM_TEST_WEB_CMD='
        pdir="$PROOT/$$"; mkdir -p "$pdir" "$PROOT/$PPID"
        printf "%s (node) S 1 1 1 0\n" "$PPID" > "$PROOT/$PPID/stat"
        printf "node\n" > "$PROOT/$PPID/comm"
        printf "node\0%s\0" "$DSH_JS" > "$PROOT/$PPID/cmdline"
        printf "%s (bash) S %s 1 1 0\n" "$$" "$PPID" > "$pdir/stat"
        printf "bash\n" > "$pdir/comm"; printf "bash\0" > "$pdir/cmdline"
        printf "%s\n" "$PPID" > "$STATE/.lock"
        printf "dsh-web:sess-wrong\n" > "$STATE/.lock-session"
        . "$LIB_FAST"; fm_claude_fast_owned_by_self "$STATE"
      ' "$node_bin" "$work/node_modules/@deepseek-ai/dsh/lib/bin.js" || rc=$?
    expect_code 0 "$rc" "C3 sensitivity control: bypassing native ID match must falsely allow wrong sidecar"
  fi

  # C4: Real reparented process tree + synchronized inter-walk witness proving TWO
  # independent fresh 16-hop OS walks on DSH_PROFILE=web!
  local wwalk="$work/two-walk"
  mkdir -p "$wwalk/state" "$wwalk/wbin" "$wwalk/proc"
  cat > "$wwalk/wbin/python3" <<SH
#!/usr/bin/env bash
set -u
REAL_PY=$(printf '%q' "$PY_REAL")
WWALK=$(printf '%q' "$wwalk")
PROOT=$(printf '%q' "$wwalk/proc")
args=()
is_chain=0
for a in "\$@"; do
  if [[ "\$a" == *fm-proc-chain.py ]]; then is_chain=1; args+=("\$a" --proc-root "\$PROOT"); else args+=("\$a"); fi
done
if [ "\$is_chain" -eq 1 ]; then
  n=\$(cat "\$WWALK/walk-count" 2>/dev/null || echo 0)
  n=\$((n + 1)); printf '%s\n' "\$n" > "\$WWALK/walk-count"
  if [ "\$n" -eq 2 ] && [ -e "\$WWALK/hold-walk2" ]; then
    : > "\$WWALK/walk2-waiting"; i=0
    while [ ! -e "\$WWALK/walk2-go" ] && [ "\$i" -lt 200 ]; do sleep 0.02; i=\$((i + 1)); done
  fi
fi
exec "\$REAL_PY" "\${args[@]}"
SH
  chmod +x "$wwalk/wbin/python3"

  : > "$wwalk/hold-walk2"
  printf '0\n' > "$wwalk/walk-count"
  PATH="$wwalk/wbin:$PATH" DSH_PROFILE=web \
    WWALK="$wwalk" LIB_FAST="$LIB_FAST" DSH_JS="$work/node_modules/@deepseek-ai/dsh/lib/bin.js" \
    bash -c '
      pdir="$WWALK/proc/$$"
      mkdir -p "$pdir" "$WWALK/proc/700"
      printf "700 (claude) S 1 1 1 0\n" > "$WWALK/proc/700/stat"
      printf "claude\n" > "$WWALK/proc/700/comm"
      printf "claude\0" > "$WWALK/proc/700/cmdline"
      printf "%s (bash) S 700 1 1 0\n" "$$" > "$pdir/stat"
      printf "bash\n" > "$pdir/comm"
      printf "bash\0" > "$pdir/cmdline"
      printf "%s\n" "$$" > "$WWALK/child-pid"
      printf "700\n" > "$WWALK/state/.lock"
      . "$LIB_FAST"
      fm_claude_fast_owned_by_self "$WWALK/state"
      printf "%s\n" "$?" > "$WWALK/rc"
    ' &
  local probe_pid=$!
  local i=0
  while [ ! -e "$wwalk/walk2-waiting" ] && [ "$i" -lt 200 ]; do sleep 0.02; i=$((i + 1)); done
  [ -e "$wwalk/walk2-waiting" ] || fail "C4: second fresh chain walk never ran under DSH_PROFILE=web"
  # Flip the subshell's parent in proc/ to native-web before releasing Walk 2!
  local cpid
  cpid=$(cat "$wwalk/child-pid")
  mkdir -p "$wwalk/proc/800"
  printf '800 (node) S 1 1 1 0\n' > "$wwalk/proc/800/stat"
  printf 'node\n' > "$wwalk/proc/800/comm"
  printf 'node\0%s\0' "$work/node_modules/@deepseek-ai/dsh/lib/bin.js" > "$wwalk/proc/800/cmdline"
  printf '%s (bash) S 800 1 1 0\n' "$cpid" > "$wwalk/proc/$cpid/stat"
  : > "$wwalk/walk2-go"
  wait "$probe_pid" || true
  expect_code 1 "$(cat "$wwalk/rc")" "C4: two independent fresh walks must deny mid-walk reparenting"
  [ "$(cat "$wwalk/walk-count")" -ge 2 ] || fail "C4: expected >=2 fresh chain walks, got $(cat "$wwalk/walk-count")"

  # C4 sensitivity control: mutant caching Walk 1 for Walk 2 skips 2nd walk and falsely allows!
  install_disposable_bin "$work/sens-c4"
  rm -f "$work/sens-c4/bin/fm-claude-fast-lock-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old = "raw2=$(\"$_FM_PY_BIN\" -E -s \"$_FM_CLAUDE_FAST_PROC_CHAIN\" chain \"$$\" 2>/dev/null) || rc2=$?"
assert old in s, "target line missing"
open(sys.argv[2], "w").write(s.replace(old, "raw2=$raw1; rc2=0"))
' "$LIB_FAST" "$work/sens-c4/bin/fm-claude-fast-lock-lib.sh"
  rm -f "$wwalk/walk2-waiting" "$wwalk/walk2-go" "$wwalk/hold-walk2" "$wwalk/rc"
  printf '0\n' > "$wwalk/walk-count"
  PATH="$wwalk/wbin:$PATH" DSH_PROFILE=web \
    WWALK="$wwalk" LIB_FAST="$work/sens-c4/bin/fm-claude-fast-lock-lib.sh" \
    bash -c '
      pdir="$WWALK/proc/$$"; mkdir -p "$pdir" "$WWALK/proc/700"
      printf "700 (claude) S 1 1 1 0\n" > "$WWALK/proc/700/stat"
      printf "claude\n" > "$WWALK/proc/700/comm"; printf "claude\0" > "$WWALK/proc/700/cmdline"
      printf "%s (bash) S 700 1 1 0\n" "$$" > "$pdir/stat"
      printf "bash\n" > "$pdir/comm"; printf "bash\0" > "$pdir/cmdline"
      printf "700\n" > "$WWALK/state/.lock"
      . "$LIB_FAST"; fm_claude_fast_owned_by_self "$WWALK/state"; printf "%s\n" "$?" > "$WWALK/rc"
    '
  assert_equals "1" "$(cat "$wwalk/walk-count")" "C4 sensitivity control: cached mutant runs only 1 walk"
  expect_code 0 "$(cat "$wwalk/rc")" "C4 sensitivity control: cached Walk-1 mutant flips to false allow"

  # C5 & C15: Real fm-lock.sh lock + publish_lock_session verified by fm_claude_fast_owned_by_self,
  # recycled helper chain trust, non-ancestor CLAUDE_PID refusal, live foreign owner, and dead owner.
  mkdir -p "$work/sess-compat/state" "$work/sess-compat/other-state"
  "$fc/claude" -c '
    FM_HOME="$1/sess-compat" FM_STATE_OVERRIDE="$1/sess-compat/state" CLAUDE_CODE_SESSION_ID="sess-real-self" CLAUDE_PID="$$" \
      "$2" >/dev/null || exit 21
    . "$3"
    fm_claude_fast_owned_by_self "$1/sess-compat/state" || exit 22
  ' _ "$work" "$LOCK_BIN" "$LIB_FAST" || fail "fm-lock.sh self verification failed (rc=$?)"

  "$fc/claude" -c '
    FM_HOME="$1/sess-compat" FM_STATE_OVERRIDE="$1/sess-compat/other-state" CLAUDE_CODE_SESSION_ID="sess-real-1" CLAUDE_PID="$$" \
      "$2" >/dev/null || exit 24
    sleep 60 &
    spid=$!
    trap '\''kill "$spid" 2>/dev/null || true; exit 0'\'' EXIT TERM INT
    : > "$1/sess-compat/other-ready"
    wait "$spid"
  ' _ "$work" "$LOCK_BIN" &
  local live_claude_anchor=$!
  i=0
  while [ ! -e "$work/sess-compat/other-ready" ] && [ "$i" -lt 500 ]; do sleep 0.05; i=$((i + 1)); done
  [ -e "$work/sess-compat/other-ready" ] || fail "other live claude anchor never became ready"

  "$fc/claude" -c '
    . "$2"
    # Live non-ancestor lock + matching CLAUDE_CODE_SESSION_ID + ancestor CLAUDE_PID=$$ allows (real OS bridge).
    CLAUDE_CODE_SESSION_ID="sess-real-1" CLAUDE_PID="$$" fm_claude_fast_owned_by_self "$1/other-state" || exit 25
    # Non-ancestor CLAUDE_PID matching another live claude with same session id must refuse!
    if CLAUDE_CODE_SESSION_ID="sess-real-1" CLAUDE_PID="$3" fm_claude_fast_owned_by_self "$1/other-state"; then
      exit 26
    fi
    # Foreign session without matching CLAUDE_CODE_SESSION_ID must refuse!
    if CLAUDE_CODE_SESSION_ID="sess-foreign" CLAUDE_PID="$$" fm_claude_fast_owned_by_self "$1/other-state"; then
      exit 27
    fi
    # Dead owner pid in .lock must refuse even with matching session!
    printf "999999\n" > "$1/other-state/.lock"
    if CLAUDE_CODE_SESSION_ID="sess-real-1" CLAUDE_PID="$$" fm_claude_fast_owned_by_self "$1/other-state"; then
      exit 28
    fi
  ' _ "$work/sess-compat" "$LIB_FAST" "$live_claude_anchor" \
    || fail "C5 real fm-lock.sh recycled / foreign / non-ancestor / dead checks failed (rc=$?)"

  kill "$live_claude_anchor" 2>/dev/null || true
  wait "$live_claude_anchor" 2>/dev/null || true
  pass "fast-lock: DSH Web two-walk isolation, recycled session trust, foreign/dead refusal, and fm-lock compat pass"
}

test_apfs_case_and_multi_python_versions() {
  local work py out tested=0 inode_lo inode_hi
  work="$TMP_ROOT/toolchains"
  mkdir -p "$work"

  for py in /usr/bin/python3 /opt/homebrew/bin/python3 "$PY_REAL"; do
    [ -x "$py" ] || continue
    tested=$((tested + 1))
    out=$("$py" -E -s "$PROC_CHAIN" one 1 2>/dev/null) || fail "fm-proc-chain.py failed under $py"
    assert_equals "FM_PROC_CHAIN_V1" "${out%%$'\n'*}" "fm-proc-chain.py header failed under $py"
  done
  [ "$tested" -ge 1 ] || fail "no python3 executable found"

  if [ -d "$ROOT/BIN" ] && [ -d "$ROOT/bin" ]; then
    inode_lo=$(stat -f %i "$ROOT/bin" 2>/dev/null || stat -c %i "$ROOT/bin")
    inode_hi=$(stat -f %i "$ROOT/BIN" 2>/dev/null || stat -c %i "$ROOT/BIN")
    if [ "$inode_lo" = "$inode_hi" ]; then
      # APFS case-insensitivity: fm_harness_process_matches must not match BIN/fm-claude-stop-autoarm.sh.
      ! bash -c '. "$1"; fm_harness_process_matches "bash" "bash BIN/fm-claude-stop-autoarm.sh"' _ "$LIB_FAST" \
        || fail "APFS uppercase BIN/fm-claude-* must not match harness"
    fi
  fi
  pass "fast-lock: local Python versions ($tested tested) and case-insensitive path safety pass"
}

test_proc_chain_cli_and_proc_root_contracts
test_darwin_live_walk_comm_spaces_and_multibyte_decode
test_use_py_gate_and_python_env_hardening
test_fast_vs_shell_harness_parity_and_lookalikes
test_pre_handshake_fallback_vs_zero_row_and_errexit_parity
test_native_dsh_web_two_walks_and_session_edges
test_apfs_case_and_multi_python_versions
