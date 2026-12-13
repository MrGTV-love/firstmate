#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh::guard_start start-custody refusals,
# byte-identical backlog preservation, probe-error fail-closed behavior, and lock custody.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi-start-custody)

unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

empty_backlog() {
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

make_split() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

wrapper_from_code() {
  local dir=$1 tx_bin=${FM_TASKS_AXI_BIN:-}
  shift
  [ ! -x "$dir/fakebin/tasks-axi" ] || tx_bin="$dir/fakebin/tasks-axi"
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" FM_TASKS_AXI_BIN="$tx_bin" "$WRAPPER" "$@")
}

test_wrapper_guard_start_custody_and_faults() {
  local dir out rc lock_path lock_abs holder_pid real_tasks_axi
  command -v tasks-axi >/dev/null 2>&1 || { skip "tasks-axi is not installed"; return 0; }

  dir=$(make_split guard-start)
  wrapper_from_code "$dir" add hs-2 "queued plain" >/dev/null || fail "plain add was refused"
  wrapper_from_code "$dir" start hs-2 >/dev/null || fail "start <no-kind> was refused"

  wrapper_from_code "$dir" add hs-ship "ship without meta" --kind ship >/dev/null || fail "add ship was refused"
  cp "$dir/home/data/backlog.md" "$dir/backlog.before"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "start ship without state/<id>.meta"
  assert_contains "$out" "state/hs-ship.meta" "the ship start refusal did not name its missing dispatch record"
  assert_contains "$out" "bin/fm-spawn.sh" "the ship start refusal did not name the dispatch path"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "refused bare start hs-ship mutated backlog.md"

  out=$(wrapper_from_code "$dir" task start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "task start ship without state/<id>.meta"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "refused task start hs-ship mutated backlog.md"

  wrapper_from_code "$dir" add hs-scout "scout without meta" --kind scout >/dev/null || fail "add scout was refused"
  cp "$dir/home/data/backlog.md" "$dir/backlog.before"
  out=$(wrapper_from_code "$dir" start hs-scout 2>&1)
  rc=$?
  expect_code 2 "$rc" "start scout without state/<id>.meta"
  assert_contains "$out" "state/hs-scout.meta" "the scout start refusal did not name its missing dispatch record"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "refused start hs-scout mutated backlog.md"

  printf 'kind=ship\n' > "$dir/real-target.meta"
  ln -s "$dir/real-target.meta" "$dir/home/state/hs-ship.meta"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "start ship with symlink-to-regular-file state/<id>.meta"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "refused symlink-meta start mutated backlog.md"
  rm -f "$dir/home/state/hs-ship.meta"

  mkdir "$dir/home/state/hs-ship.meta"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "start ship with directory state/<id>.meta"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "refused directory-meta start mutated backlog.md"
  rmdir "$dir/home/state/hs-ship.meta"

  chmod 000 "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  chmod 600 "$dir/home/data/backlog.md"
  expect_code 2 "$rc" "start with unreadable backlog.md"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "unreadable backlog start mutated backlog.md"

  wrapper_from_code "$dir" add hs-cap-toml "captain under bad toml" --kind captain >/dev/null \
    || fail "add captain before malformed .tasks.toml test was refused"
  cp "$dir/home/data/backlog.md" "$dir/backlog.before"
  printf 'kind=ship\n' > "$dir/home/state/hs-ship.meta"
  printf '[malformed ===\n' > "$dir/home/.tasks.toml"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "start ship with regular meta under malformed .tasks.toml"
  assert_contains "$out" "Invalid config line" "malformed .tasks.toml ship refusal did not surface TOML parse error"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "malformed .tasks.toml ship-with-meta start mutated backlog.md"
  out=$(wrapper_from_code "$dir" start hs-cap-toml 2>&1)
  rc=$?
  rm -f "$dir/home/.tasks.toml" "$dir/home/state/hs-ship.meta"
  expect_code 2 "$rc" "start captain row under malformed .tasks.toml"
  assert_contains "$out" "Invalid config line" "malformed .tasks.toml captain refusal did not surface TOML parse error"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "malformed .tasks.toml captain start mutated backlog.md"

  mv "$dir/home/data/backlog.md" "$dir/real-start-backlog.md"
  ln -s "$dir/real-start-backlog.md" "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  rm -f "$dir/home/data/backlog.md"
  mv "$dir/real-start-backlog.md" "$dir/home/data/backlog.md"
  expect_code 2 "$rc" "start with symlinked backlog.md"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "symlinked backlog start mutated backlog.md"

  mkdir -p "$dir/probe-err-bin"
  cat > "$dir/probe-err-bin/tasks-axi" <<'AXI_ERR'
#!/usr/bin/env bash
echo 'error: "I/O failure reading backlog"' >&2
echo 'code: IO_ERROR' >&2
exit 1
AXI_ERR
  chmod +x "$dir/probe-err-bin/tasks-axi"
  out=$(PATH="$dir/probe-err-bin:$PATH" wrapper_from_code "$dir" start hs-ship 2>&1)
  rc=$?
  expect_code 2 "$rc" "start with non-NOT_FOUND probe failure"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "probe-error start mutated backlog.md"

  out=$(wrapper_from_code "$dir" start no-such-task-id 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ] || fail "expected tasks-axi unknown-id exit (not 0 or 2), got $rc: $out"
  assert_contains "$out" "not found in this backlog" "absent id did not reach tasks-axi not-found error"
  cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "absent-id start mutated backlog.md"

  for lock_path in "$dir/home/state/.control-hs-ship.lock" "$dir/home/state/.meta-hs-ship.lock"; do
    lock_abs=$(cd "$(dirname "$lock_path")" && pwd -P)/$(basename "$lock_path")
    printf 'kind=ship\n' > "$dir/home/state/hs-ship.meta"
    (
      # shellcheck source=bin/fm-wake-lib.sh
      FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" . "$ROOT/bin/fm-wake-lib.sh"
      fm_lock_acquire_wait "$lock_path" || exit 1
      touch "$dir/lock.ready"
      waited=0
      while ! grep -Fqx "$lock_abs" "$dir/home/state"/.lock-monitor.wait.* 2>/dev/null; do
        waited=$((waited + 1))
        [ "$waited" -le 500 ] || { fm_lock_release "$lock_path"; exit 1; }
        sleep 0.02
      done
      if [ "$(basename "$lock_path")" = ".meta-hs-ship.lock" ]; then
        [ -d "$dir/home/state/.control-hs-ship.lock" ] || { fm_lock_release "$lock_path"; exit 2; }
      fi
      rm -f "$dir/home/state/hs-ship.meta"
      fm_lock_release "$lock_path"
    ) &
    holder_pid=$!
    while [ ! -f "$dir/lock.ready" ]; do sleep 0.02; done
    rm -f "$dir/lock.ready"
    out=$(wrapper_from_code "$dir" start hs-ship 2>&1)
    rc=$?
    wait "$holder_pid" || fail "lock holder handshake failed for $lock_path"
    expect_code 2 "$rc" "start ship after .meta removed under contested $(basename "$lock_path")"
    cmp -s "$dir/backlog.before" "$dir/home/data/backlog.md" || fail "contended lock refusal mutated backlog.md"
  done

  # Sensitivity control for contested lock ordering: a broken implementation that checks
  # state/<id>.meta before waiting on the lock allows start to proceed once the holder
  # removes .meta and releases the lock, proving the handshake distinguishes pre-lock vs under-lock checks.
  cp "$dir/home/data/backlog.md" "$dir/sens-race-backlog.md"
  lock_path="$dir/home/state/.control-hs-ship.lock"
  lock_abs=$(cd "$(dirname "$lock_path")" && pwd -P)/$(basename "$lock_path")
  printf 'kind=ship\n' > "$dir/home/state/hs-ship.meta"
  (
    # shellcheck source=bin/fm-wake-lib.sh
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$lock_path" || exit 1
    touch "$dir/lock.ready"
    waited=0
    while ! grep -Fqx "$lock_abs" "$dir/home/state"/.lock-monitor.wait.* 2>/dev/null; do
      waited=$((waited + 1))
      [ "$waited" -le 500 ] || { fm_lock_release "$lock_path"; exit 1; }
      sleep 0.02
    done
    rm -f "$dir/home/state/hs-ship.meta"
    fm_lock_release "$lock_path"
  ) &
  holder_pid=$!
  while [ ! -f "$dir/lock.ready" ]; do sleep 0.02; done
  rm -f "$dir/lock.ready"
  rc=0
  (
    # shellcheck source=bin/fm-wake-lib.sh
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" . "$ROOT/bin/fm-wake-lib.sh"
    [ -f "$dir/home/state/hs-ship.meta" ] && [ ! -L "$dir/home/state/hs-ship.meta" ] || exit 2
    fm_lock_acquire_wait "$lock_path" || exit 1
    tasks-axi start hs-ship --file "$dir/sens-race-backlog.md" >/dev/null 2>&1
    rc_inner=$?
    fm_lock_release "$lock_path"
    exit "$rc_inner"
  ) || rc=$?
  wait "$holder_pid" || fail "sensitivity lock holder handshake failed"
  expect_code 0 "$rc" "broken pre-lock check sensitivity control under contested lock"
  ! cmp -s "$dir/backlog.before" "$dir/sens-race-backlog.md" \
    || fail "broken pre-lock contention sensitivity control failed to mutate sens-race-backlog.md"

  real_tasks_axi=$(command -v tasks-axi)
  mkdir -p "$dir/lockcheck-bin"
  cat > "$dir/lockcheck-bin/tasks-axi" <<AXI_HOLD
#!/usr/bin/env bash
if [ "\${1:-}" = show ] || [ "\${1:-}" = start ]; then
  [ -d "$dir/home/state/.control-hs-ship.lock" ] || { echo "control lock missing during \${1}" >&2; exit 9; }
  [ -d "$dir/home/state/.meta-hs-ship.lock" ] || { echo "meta lock missing during \${1}" >&2; exit 9; }
fi
exec "$real_tasks_axi" "\$@"
AXI_HOLD
  chmod +x "$dir/lockcheck-bin/tasks-axi"

  cp "$dir/home/data/backlog.md" "$dir/sens-backlog.md"
  tasks-axi start hs-ship --file "$dir/sens-backlog.md" >/dev/null 2>&1 || fail "sensitivity tasks-axi start failed"
  ! cmp -s "$dir/backlog.before" "$dir/sens-backlog.md" || fail "sensitivity control failed to detect backlog transition"

  printf 'kind=ship\n' > "$dir/home/state/hs-ship.meta"
  PATH="$dir/lockcheck-bin:$PATH" wrapper_from_code "$dir" start hs-ship >/dev/null \
    || fail "start ship with regular state/<id>.meta failed or dropped locks before transition"
  mkdir -p "$dir/code/rel-state"
  printf 'kind=scout\n' > "$dir/code/rel-state/hs-scout.meta"
  (cd "$dir/code" && FM_HOME="$dir/home" FM_STATE_OVERRIDE="rel-state" "$WRAPPER" start hs-scout >/dev/null) \
    || fail "start scout with caller-relative FM_STATE_OVERRIDE was refused"
  wrapper_from_code "$dir" add hs-cap "captain call" --kind captain >/dev/null || fail "add captain was refused"
  wrapper_from_code "$dir" start hs-cap >/dev/null || fail "start captain without meta was refused"
  wrapper_from_code "$dir" add hs-prog "program work" --kind program >/dev/null || fail "add program was refused"
  wrapper_from_code "$dir" start hs-prog >/dev/null || fail "start program without meta was refused"
  wrapper_from_code "$dir" add hs-task "plain task kind" --kind task >/dev/null || fail "add task was refused"
  wrapper_from_code "$dir" start hs-task >/dev/null || fail "start task without meta was refused"
  pass "fm-tasks-axi.sh guard_start enforces regular-meta custody, byte-identity, probe fail-closed, and lock custody"
}

fm_test_run_cases \
  test_wrapper_guard_start_custody_and_faults \
  -- "$@"
