#!/usr/bin/env bash
# tests/fm-lock-core.test.sh - stock-Bash behavioral tests for bin/fm-lock-core-lib.sh
# and bin/fm-slot-lock-lib.sh through their public shell interfaces.
# shellcheck disable=SC2016 # Single-quoted child shells intentionally expand $1/$2/$3 at runtime.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOCK_CORE="$ROOT/bin/fm-lock-core-lib.sh"
SLOT_LOCK="$ROOT/bin/fm-slot-lock-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-lock-core-tests)

_wait_file() {
  local path=$1 ticks=${2:-100} i=0
  while [ "$i" -lt "$ticks" ]; do
    [ -e "$path" ] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

test_leaf_isolation_and_no_state_side_effect() {
  local absent="$TMP_ROOT/absent-home/state" rc=0 sh_bin="${BASH:-bash}"
  FM_STATE_OVERRIDE="$absent" "$sh_bin" -u -c '
    . "$1"
    ! declare -F fm_wake_append >/dev/null 2>&1 || exit 11
    ! declare -F fm_treehouse_pool_slot >/dev/null 2>&1 || exit 12
    fm_pid_alive "$$" || exit 13
    fm_meta_lock_path "/tmp/demo.meta" | grep -qx "/tmp/.meta-demo.lock" || exit 14
    fm_task_set_lock_path "/tmp/s" | grep -qx "/tmp/s/.task-set.lock" || exit 15
  ' _ "$LOCK_CORE" || rc=$?
  [ "$rc" -eq 0 ] || fail "leaf isolation check failed (rc=$rc)"
  [ ! -e "$TMP_ROOT/absent-home" ] || fail "sourcing fm-lock-core-lib.sh created missing state dir"
  pass "fm-lock-core-lib.sh loads cleanly with zero wake/slot deps and no state creation"
}

test_try_acquire_release_and_contention() {
  local dir lock pid holder_ready held_pid sh_bin="${BASH:-bash}"
  dir="$TMP_ROOT/try-acquire"
  mkdir -p "$dir/state"
  lock="$dir/state/.test.lock"
  holder_ready="$dir/ready"

  FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    sleep 15
  ' _ "$LOCK_CORE" "$lock" "$holder_ready" &
  pid=$!
  _wait_file "$holder_ready" 100 || { kill "$pid" 2>/dev/null || true; fail "holder never acquired lock"; }

  held_pid=$(FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then
      exit 9
    fi
    printf "%s:%s\n" "${FM_LOCK_BUSY:-}" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LOCK_CORE" "$lock") || { kill "$pid" 2>/dev/null || true; fail "contender acquired live lock"; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  [ "$held_pid" = "1:$pid" ] || fail "expected contention 1:$pid, got '$held_pid'"
  pass "fm_lock_try_acquire sets FM_LOCK_BUSY=1 and FM_LOCK_HELD_PID on live contention"
}

test_dead_and_zombie_steal_and_callback() {
  local dir lock dead_owner dead_pid hook_log steal_check out sh_bin="${BASH:-bash}"
  dir="$TMP_ROOT/dead-steal"
  mkdir -p "$dir/state"
  lock="$dir/state/.watch.lock"
  hook_log="$dir/callback.log"
  dead_owner=$(mktemp -d "$lock.owner.XXXXXX")

  "$sh_bin" -c 'exit 0' &
  dead_pid=$!
  wait "$dead_pid" 2>/dev/null || true
  printf '%s\n' "$dead_pid" > "$dead_owner/pid"
  ln -s "$dead_owner" "$lock"

  # 1) Callback returning non-zero aborts stale reclaim before removing the lock.
  steal_check=$(FM_STATE_OVERRIDE="$dir/state" FM_HOOK_LOG="$hook_log" "$sh_bin" -u -c '
    . "$1"
    abort_hook() { printf "abort:%s\n" "$1" >> "$FM_HOOK_LOG"; return 1; }
    FM_LOCK_BEFORE_STALE_RECLAIM=abort_hook
    if fm_lock_try_acquire "$2"; then echo "acquired"; else echo "aborted"; fi
  ' _ "$LOCK_CORE" "$lock")
  [ "$steal_check" = "aborted" ] || fail "non-zero callback did not abort reclaim: $steal_check"
  [ -L "$lock" ] || fail "aborted reclaim removed existing lock"
  grep -qx "abort:$lock" "$hook_log" || fail "callback was not invoked with lockdir"

  # 2) Callback returning 0 lets stale reclaim proceed and records FM_LOCK_RECOVERED_PID.
  out=$(FM_STATE_OVERRIDE="$dir/state" FM_HOOK_LOG="$hook_log" "$sh_bin" -u -c '
    . "$1"
    allow_hook() { printf "allow:%s\n" "$1" >> "$FM_HOOK_LOG"; return 0; }
    FM_LOCK_BEFORE_STALE_RECLAIM=allow_hook
    fm_lock_try_acquire "$2" || exit 1
    printf "recovered=%s\n" "${FM_LOCK_RECOVERED_PID:-}"
    fm_lock_release "$2"
  ' _ "$LOCK_CORE" "$lock") || fail "reclaim with allowing callback failed"
  [ "$out" = "recovered=$dead_pid" ] || fail "expected recovered=$dead_pid, got '$out'"
  [ ! -e "$lock" ] && [ ! -L "$lock" ] || fail "fm_lock_release did not clean symlink lock"

  # 3) Mocked zombie /proc/<pid>/stat rejects fm_pid_alive under set -u.
  mkdir -p "$dir/proc/999991"
  printf '999991 (weird)proc) Z 1 1 1 0\n' > "$dir/proc/999991/stat"
  FM_PROC_ROOT_OVERRIDE="$dir/proc" "$sh_bin" -u -c '
    . "$1"
    ! fm_pid_alive 999991 || exit 1
  ' _ "$LOCK_CORE" || fail "fm_pid_alive accepted zombie /proc/stat"
  pass "stale reclaim callback seam and zombie rejection work under stock Bash"
}

test_self_held_trap_reclaim() {
  local dir lock out sh_bin="${BASH:-bash}"
  dir="$TMP_ROOT/self-held"
  mkdir -p "$dir/state"
  lock="$dir/state/.self.lock"
  out=$(FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    # Simulate an interrupted EXIT trap re-acquiring the same lock in the same PID.
    fm_lock_try_acquire "$2" || exit 2
    fm_lock_release "$2" || exit 3
    echo ok
  ' _ "$LOCK_CORE" "$lock") || fail "self-held reclaim failed"
  [ "$out" = "ok" ] || fail "unexpected self-held output: $out"
  pass "fm_lock_try_acquire reclaims an abandoned self-held lock cleanly"
}

test_wait_vanished_parent_grace_and_bounded_handoff() {
  local dir sub lock rc=0 ready pid out sh_bin="${BASH:-bash}"
  dir="$TMP_ROOT/wait-bounds"
  sub="$dir/transient/state"
  mkdir -p "$sub"
  lock="$sub/.wait.lock"

  # Permanently missing parent returns non-zero after 5s vanished-parent grace.
  rmdir "$sub"
  rc=0
  FM_STATE_OVERRIDE="$dir" "$sh_bin" -u -c '
    . "$1"
    fm_lock_acquire_wait "$2"
  ' _ "$LOCK_CORE" "$lock" || rc=$?
  [ "$rc" -ne 0 ] || fail "fm_lock_acquire_wait succeeded on vanished parent"

  # Bounded timeout returns 124 while live holder holds lock; child handoff never loads fm-wake-lib.sh.
  mkdir -p "$dir/state"
  lock="$dir/state/.bounded.lock"
  ready="$dir/bounded-ready"
  FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    fm_lock_try_acquire "$2" || exit 1
    : > "$3"
    sleep 15
  ' _ "$LOCK_CORE" "$lock" "$ready" &
  pid=$!
  _wait_file "$ready" 100 || { kill "$pid" 2>/dev/null || true; fail "bounded holder failed"; }

  out=$(FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    rc=0
    fm_lock_acquire_wait_bounded "$2" 1 || rc=$?
    printf "rc=%s busy=%s held=%s\n" "$rc" "${FM_LOCK_BUSY:-}" "${FM_LOCK_HELD_PID:-}"
  ' _ "$LOCK_CORE" "$lock")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$out" = "rc=124 busy=1 held=$pid" ] || fail "unexpected bounded contention output: $out"

  # Uncontended / released handoff succeeds and leaves no stale owner files.
  FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    fm_lock_acquire_wait_max "$2" 2 || exit 1
    fm_lock_release "$2" || exit 2
    fm_lock_acquire_wait_bounded "$2" 2 || exit 3
    fm_lock_release "$2" || exit 4
  ' _ "$LOCK_CORE" "$lock" || fail "uncontended max/bounded acquire failed"
  pass "vanished-parent grace and bounded handoff work cleanly"
}

test_slot_lock_public_interface() {
  local dir wt out sh_bin="${BASH:-bash}"
  dir="$TMP_ROOT/slot-home"
  wt="$dir/pool/slot1/repo"
  mkdir -p "$dir/state" "$wt"
  printf 'spawn_gen=gen-1\nworktree=%s\n' "$wt" > "$dir/state/t1.meta"
  printf 'spawn_gen=gen-1\n' > "$dir/state/t1.teardown-return-pending"
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$sh_bin" -u -c '
    . "$1"
    fm_teardown_return_pending "$2/state" t1 || exit 11
    fm_treehouse_slot_owner_claim "$3" t1 "$2" || exit 12
    fm_treehouse_slot_owner_state "$3" t1
    [ "$FM_TREEHOUSE_SLOT_OWNER" = mine ] || exit 13
    fm_treehouse_slot_claim_home_is_this_home || exit 14
    fm_treehouse_slot_owner_release "$3" t1
    fm_treehouse_slot_owner_state "$3" t1
    [ "$FM_TREEHOUSE_SLOT_OWNER" = absent ] || exit 15
    echo ok
  ' _ "$SLOT_LOCK" "$dir" "$wt") || fail "slot-lock interface check failed"
  [ "$out" = "ok" ] || fail "unexpected slot-lock output: $out"
  pass "fm-slot-lock-lib.sh manages teardown-return-pending and slot ownership"
}

test_leaf_isolation_and_no_state_side_effect
test_try_acquire_release_and_contention
test_dead_and_zombie_steal_and_callback
test_self_held_trap_reclaim
test_wait_vanished_parent_grace_and_bounded_handoff
test_slot_lock_public_interface
