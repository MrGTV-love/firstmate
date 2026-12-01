#!/usr/bin/env bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-orphan-safety)
BIN="$ROOT/bin"
REAL_PS=$(command -v ps)

test_reaper_identity() {
  local mode=$1 dir out wanted
  dir="$TMP_ROOT/$mode"
  mkdir -p "$dir/fm-fixture"
  printf '999999\nended-owner\n' > "$dir/fm-fixture/.fm-test-fixture"
  if [ "$mode" = owner-unknown ]; then
    printf '%s\n%s\n' "$$" "$FM_TEST_OWNER_IDENTITY" > "$dir/fm-fixture/.fm-test-fixture"
  fi
  cat > "$dir/processes.sh" <<'SH'
ps() {
  if [ "$1" = -U ]; then
    printf '424241 1 Thu Oct  8 12:00:00 2026 bash %s/fm-fixture/stub.sh\n' "$FM_SAFETY_DIR"
    if [ "$FM_SAFETY_MODE" = snapshot-descendant ]; then
      printf '424242 424241 Thu Oct  8 12:00:00 2026 sleep 120\n'
    fi
    return 0
  fi
  if [ "$1" = -p ]; then
    local pid=$2 year=2026 cmd
    [ "$pid" != "$FM_SAFETY_OWNER" ] || return 1
    [ ! -e "$FM_SAFETY_DIR/ended.$pid" ] || return 1
    case "$pid" in
      424241) cmd="bash $FM_SAFETY_DIR/fm-fixture/stub.sh" ;;
      424242) cmd='sleep 120' ;;
      *) command "$FM_SAFETY_PS" "$@"; return $? ;;
    esac
    if { [ "$FM_SAFETY_MODE" = snapshot-direct ] && [ "$pid" = 424241 ]; } ||
       { [ "$FM_SAFETY_MODE" = snapshot-descendant ] && [ "$pid" = 424242 ]; } ||
       [ -e "$FM_SAFETY_DIR/replaced.$pid" ]; then
      year=2027
    fi
    printf 'Thu Oct  8 12:00:00 %s %s\n' "$year" "$cmd"
    return 0
  fi
  command "$FM_SAFETY_PS" "$@"
}
kill() {
  case "${2:-}" in
    999999) return 1 ;;
    424241|424242)
      printf '%s %s\n' "$1" "$2" >> "$FM_SAFETY_DIR/signals"
      if [ "$1" = -CONT ] && [ "$FM_SAFETY_MODE" = after-cont ]; then
        : > "$FM_SAFETY_DIR/replaced.$2"
      fi
      if [ "$1" = -KILL ] || { [ "$1" = -TERM ] && [ "$FM_SAFETY_MODE" != before-kill ] && [ "$FM_SAFETY_MODE" != survivor-kill ]; }; then
        : > "$FM_SAFETY_DIR/ended.$2"
      fi
      return 0 ;;
  esac
  builtin kill "$@"
}
sleep() {
  if [ "$FM_SAFETY_MODE" = before-kill ]; then
    local ticks
    ticks=$(cat "$FM_SAFETY_DIR/ticks" 2>/dev/null || echo 0)
    ticks=$((ticks + 1))
    printf '%s\n' "$ticks" > "$FM_SAFETY_DIR/ticks"
    [ "$ticks" -lt 20 ] || : > "$FM_SAFETY_DIR/replaced.424241"
  fi
  return 0
}
SH
  : > "$dir/signals"
  out=$(env BASH_ENV="$dir/processes.sh" FM_SAFETY_DIR="$dir" FM_SAFETY_MODE="$mode" \
    FM_SAFETY_OWNER="$$" FM_SAFETY_PS="$REAL_PS" FM_PROC_ROOT_OVERRIDE="$dir/no-proc" \
    "$BIN/fm-test-reap-orphans.sh" --tmpdir "$dir" 2>&1) || fail "$mode sweep failed: $out"
  case "$mode" in
    snapshot-direct|owner-unknown)
      [ ! -s "$dir/signals" ] || fail "$mode authorized signals without ownership: $(cat "$dir/signals")" ;;
    snapshot-descendant)
      assert_not_contains "$(cat "$dir/signals")" '424242' 'a reused descendant PID was signalled'
      assert_contains "$(cat "$dir/signals")" '-TERM 424241' 'the unchanged owned parent was not terminated' ;;
    after-cont)
      wanted='-CONT 424241'
      [ "$(cat "$dir/signals")" = "$wanted" ] || fail "identity was not rechecked after CONT: $(cat "$dir/signals")" ;;
    before-kill)
      wanted=$(printf '%s\n' '-CONT 424241' '-TERM 424241')
      [ "$(cat "$dir/signals")" = "$wanted" ] || fail "a reused PID was signalled after the grace: $(cat "$dir/signals")" ;;
    survivor-kill)
      wanted=$(printf '%s\n' '-CONT 424241' '-TERM 424241' '-KILL 424241')
      [ "$(cat "$dir/signals")" = "$wanted" ] || fail "the unchanged survivor was not killed: $(cat "$dir/signals")" ;;
  esac
  pass "$mode preserves the process ownership boundary"
}

test_lock_failure() {
  local action=$1 dir state rc out generation before_snap after_snap fail_at=1
  dir="$TMP_ROOT/lock-$action"
  state="$dir/state"
  mkdir -p "$state" "$dir/failbin"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append signal existing payload' _ \
    "$BIN/fm-wake-lib.sh" || fail 'could not seed the queue'
  FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" activate "$$" original || fail 'could not seed the owner'
  FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" publish original 1 || fail 'could not seed the grant'
  generation=$(fm_test_recovery_get "$state"); generation=${generation##*:}
  [ -n "$generation" ] || fail 'could not read recovery generation'
  [ "$action" != drain-second ] || fail_at=2
  before_snap=$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT seq,kind,wake_key,payload FROM wake_queue ORDER BY seq").fetchall(), c.execute("SELECT status,phase,generation FROM recovery_episode").fetchall(), c.execute("SELECT branch_pid,branch_generation FROM actor_state").fetchall(), c.execute("SELECT seq,actor FROM actor_claims ORDER BY seq").fetchall())' "$state/supervision.sqlite")

  cat > "$dir/failbin/python3" <<SH
#!/usr/bin/env bash
case " \$* " in
  *"/fm_supervision_store.py "*)
    cnt=0
    [ ! -f "$dir/py-calls" ] || cnt=\$(cat "$dir/py-calls")
    cnt=\$((cnt + 1))
    printf '%s\n' "\$cnt" > "$dir/py-calls"
    if [ "\$cnt" -eq "\${FM_SAFETY_FAIL_AT:-1}" ] && [ -d "$state" ]; then
      mv "$state" "$state.gone"
      ln -s "$dir/missing-target" "$state"
      rc=0
      "$FM_TEST_REAL_PYTHON3" "\$@" || rc=\$?
      rm -f "$state"
      mv "$state.gone" "$state"
      exit "\$rc"
    fi
    ;;
esac
exec "$FM_TEST_REAL_PYTHON3" "\$@"
SH
  chmod +x "$dir/failbin/python3"

  rc=0
  case "$action" in
    activate) set -- activate "$$" replacement ;;
    publish) set -- publish original 1 ;;
    release) set -- release original ;;
    deactivate) set -- deactivate "$$" original ;;
    append|keys|drain-first|drain-second) set -- ;;
  esac
  if [ "$action" = append ] || [ "$action" = keys ]; then
    # shellcheck disable=SC2016 # Expanded by the child shell.
    out=$(PATH="$dir/failbin:$PATH" FM_STATE_OVERRIDE="$state" FM_SAFETY_FAIL_AT=1 \
      bash -c '. "$1"; if [ "$2" = append ]; then fm_wake_append signal new payload; else fm_wake_queued_keys signal; fi' \
      _ "$BIN/fm-wake-lib.sh" "$action" 2>/dev/null) || rc=$?
  elif [ "$action" = drain-first ] || [ "$action" = drain-second ]; then
    fail_at=1; [ "$action" != drain-second ] || fail_at=2
    out=$(PATH="$dir/failbin:$PATH" FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch \
      FM_SAFETY_FAIL_AT="$fail_at" \
      "$BIN/fm-wake-drain.sh" --ack-through 1 --recovery-generation "$generation" 2>/dev/null) || rc=$?
  else
    out=$(PATH="$dir/failbin:$PATH" FM_STATE_OVERRIDE="$state" FM_SAFETY_FAIL_AT=1 \
      "$BIN/fm-wake-grant.sh" "$@" 2>/dev/null) || rc=$?
  fi
  [ -d "$state" ] && [ ! -e "$state.gone" ] || fail "$action did not exercise the store failure: $out"
  [ "$rc" -eq 1 ] || fail "$action did not propagate failure (rc=$rc): $out"
  [ -z "$out" ] || fail "$action emitted protected queue contents after store failure: $out"
  after_snap=$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT seq,kind,wake_key,payload FROM wake_queue ORDER BY seq").fetchall(), c.execute("SELECT status,phase,generation FROM recovery_episode").fetchall(), c.execute("SELECT branch_pid,branch_generation FROM actor_state").fetchall(), c.execute("SELECT seq,actor FROM actor_claims ORDER BY seq").fetchall())' "$state/supervision.sqlite")
  [ "$after_snap" = "$before_snap" ] || fail "$action mutated store after failure: $after_snap vs $before_snap"

  case "$action" in
    activate) FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" activate "$$" replacement || fail 'ordinary activate failed'
      [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0])' "$state/supervision.sqlite")" -eq 0 ] || fail 'ordinary activate retained the old rows' ;;
    publish) FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" publish original 1 || fail 'ordinary publish failed'
      [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT seq FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0])' "$state/supervision.sqlite")" = 1 ] || fail 'ordinary publish lost its row' ;;
    release) FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" release original || fail 'ordinary release failed'
      [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0], c.execute("SELECT branch_generation FROM actor_state").fetchone()[0])' "$state/supervision.sqlite")" = "0 original" ] || fail 'ordinary release changed owner lifetime' ;;
    deactivate) FM_STATE_OVERRIDE="$state" "$BIN/fm-wake-grant.sh" deactivate "$$" original || fail 'ordinary deactivate failed'
      [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0], c.execute("SELECT branch_generation FROM actor_state").fetchone()[0])' "$state/supervision.sqlite")" = "0 None" ] || fail 'ordinary deactivate retained its records' ;;
    append) FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append signal new payload' _ "$BIN/fm-wake-lib.sh" || fail 'ordinary append failed'
      [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT seq FROM sqlite_sequence WHERE name='\''wake_queue'\''").fetchone()[0])' "$state/supervision.sqlite")" = 2 ] || fail 'ordinary append lost sequence ordering' ;;
    keys) out=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_queued_keys signal' _ "$BIN/fm-wake-lib.sh") || fail 'ordinary keys failed'
      [ "$out" = existing ] || fail 'ordinary keys lost the queued key' ;;
    drain-first|drain-second)
      FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$BIN/fm-wake-drain.sh" \
        --ack-through 1 --recovery-generation "$generation" >/dev/null || fail 'ordinary acknowledgement failed'
      [ "$(fm_test_wake_count "$state")" -eq 0 ] \
        && [ "$("$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT COUNT(*) FROM actor_claims WHERE actor='\''branch'\''").fetchone()[0])' "$state/supervision.sqlite")" -eq 0 ] \
        || fail 'ordinary acknowledgement retained its granted row' ;;
  esac
  pass "$action propagates acquisition failure without touching protected state"
}

test_link_lock_failure() {
  local action=$1 dir state meta lock out rc
  dir="$TMP_ROOT/link-$action"
  state="$dir/state"
  meta="$state/task.meta"
  mkdir -p "$state"
  printf 'kind=worker\nx_request=original\nx_request_ts=1\nx_followups=2\n' > "$meta"
  cp "$meta" "$dir/before"
  lock=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_meta_lock_path "$2"' _ \
    "$BIN/fm-wake-lib.sh" "$meta") || fail 'could not resolve metadata lock'
  mkdir "$lock"
  printf '%s\n' "$$" > "$lock/pid"
  cat > "$dir/fail-lock.sh" <<'SH'
set -T
trap 'if [ "$BASH_COMMAND" = "return 1" ] && [ "${FUNCNAME[0]:-}" = fm_lock_acquire_wait ] && [ -d "$STATE.gone" ]; then command mv "$STATE.gone" "$STATE"; fi' DEBUG
sleep() {
  if [ -d "$STATE" ]; then command mv "$STATE" "$STATE.gone"; fi
  SECONDS=$((SECONDS + 2))
}
SH
  rc=0
  # shellcheck disable=SC2016 # Expanded by the child shell.
  out=$(env BASH_ENV="$dir/fail-lock.sh" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/fm-wake-lib.sh"
    . "$1/fm-x-lib.sh"
    case "$2" in
      link) fmx_meta_link_set "$3" replacement 10 ;;
      followups) fmx_meta_followups_set "$3" 3 ;;
      clear) fmx_meta_link_clear "$3" ;;
    esac
  ' _ "$BIN" "$action" "$meta" 2>&1) || rc=$?
  [ -d "$state" ] && [ ! -e "$state.gone" ] || fail "$action did not exercise returning state: $out"
  [ "$rc" -eq 1 ] || fail "$action did not propagate metadata lock failure: $out"
  cmp -s "$meta" "$dir/before" || fail "$action changed metadata without owning its lock"
  [ "$(cat "$lock/pid")" = "$$" ] || fail "$action changed the foreign metadata lock"
  rm -rf "$lock"
  out=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/fm-wake-lib.sh"
    . "$1/fm-x-lib.sh"
    case "$2" in
      link) fmx_meta_link_set "$3" replacement 10 || exit 1; fmx_meta_get "$3" x_request ;;
      followups) fmx_meta_followups_set "$3" 3 || exit 1; fmx_meta_get "$3" x_followups ;;
      clear) fmx_meta_link_clear "$3" || exit 1; fmx_meta_get "$3" x_request ;;
    esac
  ' _ "$BIN" "$action" "$meta") || fail "ordinary $action failed"
  case "$action" in
    link) [ "$out" = replacement ] || fail 'ordinary link lost its request' ;;
    followups) [ "$out" = 3 ] || fail 'ordinary followups lost its count' ;;
    clear) [ -z "$out" ] || fail 'ordinary clear retained its request' ;;
  esac
  pass "$action leaves metadata unchanged after acquisition failure"
}

case "${1:-all}" in
  all)
    for mode in snapshot-direct snapshot-descendant after-cont before-kill survivor-kill owner-unknown; do test_reaper_identity "$mode"; done
    for action in activate publish release deactivate append keys drain-first drain-second; do test_lock_failure "$action"; done
    for action in link followups clear; do test_link_lock_failure "$action"; done ;;
  *) exit 2 ;;
esac
