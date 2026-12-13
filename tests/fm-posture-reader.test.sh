#!/usr/bin/env bash
# Behavior specification for the descriptor-bound posture input reader in
# bin/fm-posture-lib.sh: every reader route (perl first, python3 fallback, none)
# reaches the same posture decision for every input shape, and the hook gate
# starts no python3 when perl is available.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
TMP_ROOT=$(fm_test_tmproot fm-posture-reader)
POSTURE_CLI="$ROOT/bin/fm-posture.sh"
fm_git_identity fmtest fmtest@example.invalid

clean_posture_env() {
  env -u FM_HOME -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_POSTURE -u FM_SUPERVISOR -u FM_NON_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL \
    -u FM_TASK_ID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    -u PI_SESSION_ID -u PI_TERMINAL_OWNER_PID "$@"
}

make_checkout() {  # <dir> [config-bytes-printf-format]
  local dir=$1
  mkdir -p "$dir/bin" "$dir/config" "$dir/data" "$dir/state"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  # shellcheck disable=SC2059 # the spec is a printf format on purpose: it carries octal escapes for raw bytes
  [ $# -lt 2 ] || printf "$2" > "$dir/config/home-posture"
}

# reader_path <route>: a PATH directory holding the base tools and only that route's readers:
# perl, python3, none, or broken-perl / silent-perl (a perl that exits 1 or prints nothing, plus a
# working python3) and broken-both (perl and python3 that both exit 1).
reader_path() {
  local dir="$TMP_ROOT/path-$1" tool
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir"
    for tool in bash cat dirname grep kill mkdir mv ps rm sed tr uname; do
      [ -x "/bin/$tool" ] && ln -sf "/bin/$tool" "$dir/$tool"
      [ -x "/usr/bin/$tool" ] && ln -sf "/usr/bin/$tool" "$dir/$tool"
    done
    case "$1" in
      perl) ln -s "$(command -v perl)" "$dir/perl" ;;
      python3) ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$dir/python3" ;;
      broken-perl|silent-perl) ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$dir/python3" ;;
    esac
    case "$1" in
      broken-perl) printf '#!/bin/sh\nexit 1\n' > "$dir/perl"; chmod +x "$dir/perl" ;;
      silent-perl) printf '#!/bin/sh\nexit 0\n' > "$dir/perl"; chmod +x "$dir/perl" ;;
      broken-both) printf '#!/bin/sh\nexit 1\n' > "$dir/perl"; cp "$dir/perl" "$dir/python3"; chmod +x "$dir/perl" "$dir/python3" ;;
    esac
  fi
  printf '%s\n' "$dir"
}

# resolve <route> <root> [get args...]: sets RESOLVED to the posture JSON, waiting for
# the outcome rather than a duration so a read that blocks (a FIFO) fails instead of hanging.
# READER_LOCALE, when set, runs the resolver under that LC_ALL.
RESOLVED=''
resolve() {
  local route=$1 root=$2 out="$TMP_ROOT/resolve.$$.$RANDOM" pid path fifo
  shift 2
  path=$(reader_path "$route")
  clean_posture_env ${READER_LOCALE:+LC_ALL="$READER_LOCALE"} PATH="$path" "$POSTURE_CLI" get --json --root "$root" "$@" > "$out" 2>/dev/null &
  pid=$!
  # fixed-wait: product-timeout - FM_POSTURE_READER_STALL shortens the no-progress stall only for the blocked-FIFO fault control
  if ! fm_test_wait_until --while-alive "$pid" --progress-file "$out" ${FM_POSTURE_READER_STALL:+--inactivity "$FM_POSTURE_READER_STALL"} -- test -s "$out"; then
    for fifo in "$root/config/home-posture" "$root"/state/posture-sessions/*; do
      if [ -p "$fifo" ]; then exec 7<>"$fifo"; exec 7>&-; fi  # release a reader blocked on the FIFO
    done
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    fail "$route reader produced no posture for $root (blocked or died)"
  fi
  wait "$pid" 2>/dev/null
  RESOLVED=$(cat "$out")
  rm -f "$out"
}

test_hook_gate_starts_no_python3() {
  local repo="$TMP_ROOT/no-python3" trap_bin="$TMP_ROOT/python3-trap" marker="$TMP_ROOT/python3-was-called" rc=0
  make_checkout "$repo" 'repair-slot\n'
  mkdir -p "$trap_bin"
  printf '#!/bin/sh\n: > "%s"\nexit 99\n' "$marker" > "$trap_bin/python3"
  chmod +x "$trap_bin/python3"
  # Supervisor hooks run this gate on every tool call; a python3 shim start can cost 300 ms.
  clean_posture_env PATH="$trap_bin:$PATH" bash -c '. "$1/bin/fm-primary-scope-lib.sh"; fm_supervisor_hook_active "$2" "$2" "$2/state"' _ "$ROOT" "$repo" || rc=$?
  assert_absent "$marker" "hook gate started python3 to read config/home-posture"
  expect_code 1 "$rc" "hook gate stands down in a repair-slot checkout"
  assert_equals "repair-slot" "$(clean_posture_env PATH="$trap_bin:$PATH" "$POSTURE_CLI" get --root "$repo")" "resolver reads repair-slot without python3"
  assert_absent "$marker" "resolver started python3 to read config/home-posture"
  pass "hook gate and resolver read config/home-posture without starting python3"
}

test_reader_routes_agree_on_every_input() {
  local case_name dir perl_json py_json big uid
  big=$(printf '%65535s' '' | tr ' ' '#')
  uid=$(id -u)
  # Root reads mode 000 files, so the unreadable case cannot be exercised; that must not pass silently.
  [ "$uid" != 0 ] || fail "the mode-000 config case cannot run as root; run tests/fm-posture-reader.test.sh as a non-root user"
  # <case>|<printf format for config/home-posture, or a special kind>|<expected JSON fragment>
  while IFS='|' read -r case_name spec expect; do
    dir="$TMP_ROOT/in-$case_name"
    case "$spec" in
      ABSENT) make_checkout "$dir" ;;
      SYMLINK) make_checkout "$dir"; printf 'direct-dev\n' > "$dir/target"; ln -s "$dir/target" "$dir/config/home-posture" ;;
      DIR) make_checkout "$dir"; mkdir "$dir/config/home-posture" ;;
      FIFO) make_checkout "$dir"; mkfifo "$dir/config/home-posture" ;;
      UNREADABLE) make_checkout "$dir" 'direct-dev\n'; chmod 000 "$dir/config/home-posture" ;;
      CUT-UTF8) make_checkout "$dir"; { printf '%s' "$big"; printf '\303\251\ndirect-dev\n'; } > "$dir/config/home-posture" ;;
      PAST-64K) make_checkout "$dir"; { printf '%s#\n' "$big"; printf 'direct-dev\n'; } > "$dir/config/home-posture" ;;
      *) make_checkout "$dir" "$spec" ;;
    esac
    resolve perl "$dir"; perl_json=$RESOLVED
    resolve python3 "$dir"; py_json=$RESOLVED
    assert_equals "$py_json" "$perl_json" "perl and python3 readers agree on $case_name"
    assert_contains "$perl_json" "$expect" "$case_name resolves $expect"
  done <<'CASES'
regular|repair-slot\n|"posture":"repair-slot"
absent|ABSENT|"posture":"supervisor"
symlink|SYMLINK|"source":"invalid-config"
directory|DIR|"source":"invalid-config"
fifo|FIFO|"source":"invalid-config"
unreadable|UNREADABLE|"source":"invalid-config"
bad-utf8-token|repair-sl\377ot\n|"source":"invalid-config"
bad-utf8-comment|repair-slot # \377\376\n|"posture":"repair-slot"
nul-in-token|repair-slot\000x\n|"source":"invalid-config"
cut-utf8-at-64k|CUT-UTF8|"posture":"supervisor"
token-past-64k|PAST-64K|"posture":"supervisor"
CASES
  pass "perl and python3 readers reach the same posture for regular, absent, symlinked, directory, FIFO, unreadable, malformed UTF-8, NUL, and 64 KiB boundary configs (mode-000 case run as uid $uid)"
}

# start_bystander: a live process outside the resolver's ancestry, so only the stale-record sweep reads its pid
# record. The test's own pid would not do: the ancestry match unlinks a symlinked record that the reader let through.
BYSTANDER_PID='' BYSTANDER_BIRTH=''
start_bystander() {
  tail -f /dev/null &
  BYSTANDER_PID=$!
  # shellcheck source=bin/fm-posture-lib.sh
  BYSTANDER_BIRTH=$(. "$ROOT/bin/fm-posture-lib.sh"; fm_posture_pid_birth "$BYSTANDER_PID")
  [ -n "$BYSTANDER_BIRTH" ] || fail "no birth identity for the bystander process $BYSTANDER_PID"
}

# session_case <case> <route> <repo>: set up one session record shape, resolve on <route>, set RESOLVED.
session_case() {
  local sessions="$3/state/posture-sessions"
  rm -rf "$sessions"; mkdir -p "$sessions"
  case "$1" in
    valid) printf 'posture=direct-dev\nconv_id=s1\n' > "$sessions/conv-s1.env" ;;
    bad-byte) printf 'posture=direct-d\377ev\nconv_id=s1\n' > "$sessions/conv-s1.env" ;;
    nbsp-byte) printf 'posture=\240direct-dev\240\nconv_id=s1\n' > "$sessions/conv-s1.env" ;;
    symlink-conv)
      printf 'posture=direct-dev\nconv_id=s1\n' > "$TMP_ROOT/forged-conv.env"
      ln -s "$TMP_ROOT/forged-conv.env" "$sessions/conv-s1.env" ;;
    regular-pid|symlink-pid)
      printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=%s\n' "$BYSTANDER_PID" "$BYSTANDER_BIRTH" > "$TMP_ROOT/pid.env"
      if [ "$1" = regular-pid ]; then cp "$TMP_ROOT/pid.env" "$sessions/pid-$BYSTANDER_PID.env"
      else ln -s "$TMP_ROOT/pid.env" "$sessions/pid-$BYSTANDER_PID.env"; fi ;;
    fifo-conv) mkfifo "$sessions/conv-s1.env" ;;
  esac
  resolve "$2" "$3" --session-id s1
}

# assert_record_disposal <case> <route> <repo>: right after that route's read a symlinked record is gone, and the
# same pid record as a regular file is kept.
assert_record_disposal() {
  case "$1" in
    symlink-conv) assert_absent "$3/state/posture-sessions/conv-s1.env" "$2 route unlinks a symlinked conv override" ;;
    symlink-pid) assert_absent "$3/state/posture-sessions/pid-$BYSTANDER_PID.env" "$2 reader refuses a symlinked pid override, so the sweep unlinks it" ;;
    regular-pid) assert_present "$3/state/posture-sessions/pid-$BYSTANDER_PID.env" "$2 reader accepts the same pid override as a regular file, so the sweep keeps it" ;;
  esac
}

test_reader_routes_refuse_forged_session_records() {
  local repo="$TMP_ROOT/records" case_name expect perl_json py_json out
  make_checkout "$repo" 'repair-slot\n'
  start_bystander
  while IFS='|' read -r case_name expect; do
    session_case "$case_name" perl "$repo"; perl_json=$RESOLVED
    assert_record_disposal "$case_name" perl "$repo"
    session_case "$case_name" python3 "$repo"; py_json=$RESOLVED
    assert_record_disposal "$case_name" python3 "$repo"
    assert_equals "$py_json" "$perl_json" "perl and python3 readers agree on session record $case_name"
    assert_contains "$perl_json" "$expect" "session record $case_name resolves $expect"
  done <<'CASES'
valid|"posture":"direct-dev","source":"session-override"
bad-byte|"posture":"repair-slot","source":"root-config"
symlink-conv|"posture":"repair-slot","source":"root-config"
regular-pid|"posture":"repair-slot","source":"root-config"
symlink-pid|"posture":"repair-slot","source":"root-config"
fifo-conv|"posture":"repair-slot","source":"root-config"
CASES
  kill "$BYSTANDER_PID" 2>/dev/null; wait "$BYSTANDER_PID" 2>/dev/null
  rm -rf "$repo/state/posture-sessions"
  repo="$TMP_ROOT/records-none-absent"
  make_checkout "$repo"
  resolve none "$repo"; out=$RESOLVED
  assert_contains "$out" '"posture":"supervisor"' "an absent config needs no reader and keeps the default posture"
  repo="$TMP_ROOT/records-none"
  make_checkout "$repo" 'repair-slot\n'
  resolve none "$repo"; out=$RESOLVED
  assert_contains "$out" '"posture":"inert"' "no descriptor-bound reader fails closed to inert"
  assert_contains "$out" '"source":"invalid-config"' "no descriptor-bound reader reports invalid-config"
  pass "both readers give identical JSON for valid, malformed-byte, symlinked conv and pid, and FIFO session records, symlinked records are removed on each route while the same regular pid record is kept, and no reader fails closed"
}

test_broken_reader_falls_through_or_fails_closed() {
  local repo="$TMP_ROOT/broken-readers" sym="$TMP_ROOT/broken-readers-sym" route py_json py_sym rc
  make_checkout "$repo" 'repair-slot\n'
  make_checkout "$sym"; printf 'direct-dev\n' > "$sym/target"; ln -s "$sym/target" "$sym/config/home-posture"
  resolve python3 "$repo"; py_json=$RESOLVED
  resolve python3 "$sym"; py_sym=$RESOLVED
  for route in broken-perl silent-perl; do
    resolve "$route" "$repo"
    assert_equals "$py_json" "$RESOLVED" "a $route reader falls through to python3 for a regular config"
    resolve "$route" "$sym"
    assert_equals "$py_sym" "$RESOLVED" "a $route reader falls through to python3, which refuses a symlinked config"
    # The harm a mis-read verdict causes: a repair-slot checkout's hook gate switching on.
    rc=0
    clean_posture_env PATH="$(reader_path "$route"):/usr/bin:/bin" bash -c '. "$1/bin/fm-primary-scope-lib.sh"; fm_supervisor_hook_active "$2" "$2" "$2/state"' _ "$ROOT" "$repo" || rc=$?
    expect_code 1 "$rc" "hook gate stays down in a repair-slot checkout with a $route reader"
  done
  resolve broken-both "$repo"
  assert_contains "$RESOLVED" '"posture":"inert","source":"invalid-config"' "readers that never give a verdict fail closed"
  pass "a perl that fails to start or prints no verdict falls through to python3, the hook gate stays down, and no verdict fails closed"
}

test_inaccessible_config_fails_closed() {
  local repo="$TMP_ROOT/hidden-config" empty="$TMP_ROOT/empty-config" bare="$TMP_ROOT/no-config-dir" route rc
  # Root searches mode 000 directories, so this case cannot be exercised; that must not pass silently.
  [ "$(id -u)" != 0 ] || fail "the unsearchable-config case cannot run as root; run tests/fm-posture-reader.test.sh as a non-root user"
  make_checkout "$repo" 'repair-slot\n'
  make_checkout "$empty"
  make_checkout "$bare"; rmdir "$bare/config"
  for route in perl python3 none; do
    chmod 000 "$repo/config"
    resolve "$route" "$repo"
    chmod 755 "$repo/config"
    assert_contains "$RESOLVED" '"posture":"inert","source":"invalid-config"' "$route route: a config behind an unsearchable directory fails closed"
    resolve "$route" "$empty"
    assert_contains "$RESOLVED" '"posture":"supervisor"' "$route route: an absent config keeps the default posture"
    resolve "$route" "$bare"
    assert_contains "$RESOLVED" '"posture":"supervisor"' "$route route: a missing config directory keeps the default posture"
  done
  chmod 000 "$repo/config"
  rc=0
  clean_posture_env PATH="$(reader_path perl):/usr/bin:/bin" bash -c '. "$1/bin/fm-primary-scope-lib.sh"; fm_supervisor_hook_active "$2" "$2" "$2/state"' _ "$ROOT" "$repo" || rc=$?
  chmod 755 "$repo/config"
  expect_code 1 "$rc" "hook gate stays down when the repair-slot config is behind an unsearchable directory"
  pass "a config behind an unsearchable directory fails closed on every route and the hook gate stays down, while an absent config or config directory keeps the default"
}

# utf8_locale: print an installed UTF-8 locale, or nothing.
utf8_locale() {
  local loc
  for loc in en_US.UTF-8 C.UTF-8 C.utf8 en_US.utf8; do
    if [ "$(LC_ALL=$loc locale charmap 2>/dev/null)" = UTF-8 ]; then printf '%s\n' "$loc"; return; fi
  done
  locale -a 2>/dev/null | grep -i -m1 'utf-\{0,1\}8$'
}

test_reader_routes_agree_under_utf8_locale() {
  local dir case_name spec expect perl_json py_json repo rc
  READER_LOCALE=$(utf8_locale)
  # A UTF-8 locale is where bash treats a stray 0xA0 byte as whitespace; without one this case proves nothing.
  [ -n "$READER_LOCALE" ] || fail "no UTF-8 locale is installed, so the 0xA0 cases cannot run"
  while IFS='|' read -r case_name spec expect; do
    dir="$TMP_ROOT/utf8-$case_name"
    make_checkout "$dir" "$spec"
    resolve perl "$dir"; perl_json=$RESOLVED
    resolve python3 "$dir"; py_json=$RESOLVED
    assert_equals "$py_json" "$perl_json" "perl and python3 readers agree on $case_name under $READER_LOCALE"
    assert_contains "$perl_json" "$expect" "$case_name resolves $expect under $READER_LOCALE"
  done <<'CASES'
plain|repair-slot\n|"posture":"repair-slot"
nbsp-before-supervisor|\240supervisor\n|"source":"invalid-config"
nbsp-after-token|repair-slot\240\n|"source":"invalid-config"
CASES
  repo="$TMP_ROOT/utf8-records"
  make_checkout "$repo" 'repair-slot\n'
  session_case nbsp-byte perl "$repo"; perl_json=$RESOLVED
  session_case nbsp-byte python3 "$repo"; py_json=$RESOLVED
  assert_equals "$py_json" "$perl_json" "perl and python3 readers agree on a session record with 0xA0 bytes under $READER_LOCALE"
  assert_contains "$perl_json" '"posture":"repair-slot","source":"root-config"' "a session record with 0xA0 bytes is ignored under $READER_LOCALE"
  # The harm a stray byte would cause: a malformed config switching a checkout's hook gate on.
  rc=0
  clean_posture_env LC_ALL="$READER_LOCALE" PATH="$(reader_path perl):/usr/bin:/bin" bash -c '. "$1/bin/fm-primary-scope-lib.sh"; fm_supervisor_hook_active "$2" "$2" "$2/state"' _ "$ROOT" "$TMP_ROOT/utf8-nbsp-before-supervisor" || rc=$?
  expect_code 1 "$rc" "hook gate stays down for a 0xA0-prefixed supervisor config under $READER_LOCALE"
  READER_LOCALE=''
  pass "under $(utf8_locale) both readers refuse configs and session records whose token carries a stray 0xA0 byte, and the hook gate stays down"
}

fm_test_run_cases test_hook_gate_starts_no_python3 test_reader_routes_agree_on_every_input \
  test_reader_routes_agree_under_utf8_locale \
  test_reader_routes_refuse_forged_session_records test_broken_reader_falls_through_or_fails_closed \
  test_inaccessible_config_fails_closed -- "$@"
