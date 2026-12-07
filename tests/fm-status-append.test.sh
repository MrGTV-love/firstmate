#!/usr/bin/env bash
# The sanctioned status writer needs no temporary heredoc and cannot write
# through a partial install. The cap and guard behavior is covered separately
# in tests/fm-status-runaway-guard.test.sh.
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

APPEND="$ROOT/bin/fm-status-append.sh"

test_status_append_needs_no_heredoc_temp_file() {
  local dir err profile
  if [ "$(uname -s)" != Darwin ]; then
    pass 'SKIP (not macOS): stock macOS Bash heredoc behavior'
    return
  fi
  command -v sandbox-exec >/dev/null 2>&1 || fail 'macOS heredoc regression requires sandbox-exec'
  dir=$(fm_test_tmproot fm-status-no-heredoc)
  profile="$dir/no-heredoc.sb"
  printf '%s\n' '(version 1)' '(allow default)' \
    '(deny file-write-create (regex #"^/private/var/tmp/sh-thd"))' > "$profile"
  err=$(sandbox-exec -f "$profile" /bin/bash -c 'cat <<< probe' 2>&1 >/dev/null) || :
  case "$err" in
    *'cannot create temp file'*) ;;
    *) fail "fixture did not deny a stock Bash heredoc: $err" ;;
  esac
  err=$(sandbox-exec -f "$profile" /bin/bash "$APPEND" "$dir/task.status" 'working: one line' 2>&1) \
    || fail "sandboxed append failed: $err"
  [ -z "$err" ] || fail "sandboxed append needed a heredoc temp file: $err"
  [ "$(cat "$dir/task.status")" = 'working: one line' ] || fail 'sandboxed append lost the event'
  pass 'stock macOS Bash appends a status event with heredoc temporary files forbidden'
}

test_partial_writer_install_refuses_without_changing_log() {
  local dir payload status kind rc out
  dir=$(fm_test_tmproot fm-status-partial-install)
  cp "$APPEND" "$ROOT/bin/fm-status-cap-lib.sh" "$dir/" || fail 'could not build partial install'
  payload="$dir/fm-status-append.pl"
  printf 'working: original\n' > "$dir/original"
  for kind in missing invalid; do
    if [ "$kind" = invalid ]; then printf '%s\n' 'sub {' > "$payload"; fi
    status="$dir/$kind.status"
    cp "$dir/original" "$status"
    rc=0
    out=$(bash "$dir/fm-status-append.sh" "$status" 'done: must not land' 2>&1) || rc=$?
    [ "$rc" -eq 1 ] || fail "$kind writer returned $rc: $out"
    assert_contains "$out" 'fm-status-append.pl' "$kind writer did not name the required file"
    cmp -s "$dir/original" "$status" || fail "$kind writer changed the existing log"
  done
  cp "$ROOT/bin/fm-status-append.pl" "$payload" || fail 'could not restore writer'
  bash "$dir/fm-status-append.sh" "$status" 'done: landed after repair' || fail 'restored writer could not append'
  printf 'working: original\ndone: landed after repair\n' > "$dir/expected"
  cmp -s "$dir/expected" "$status" || fail 'restored writer did not preserve the original and append one event'
  pass 'missing or invalid writer refuses without changing the log and recovery appends normally'
}

fm_test_run_cases test_status_append_needs_no_heredoc_temp_file \
  test_partial_writer_install_refuses_without_changing_log -- "$@"
