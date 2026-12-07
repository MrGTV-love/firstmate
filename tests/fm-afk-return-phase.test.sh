#!/usr/bin/env bash
# tests/fm-afk-return-phase.test.sh - the return brief's sections read from
# the task's phase (bin/fm-crew-state.sh --phase) rather than from status
# verbs, driven through the real bin/fm-afk-return.sh in a runner copy from
# tests/fm-afk-return-helpers.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-afk-return-phase)
# shellcheck source=tests/fm-afk-return-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-afk-return-helpers.sh"

# The failed section lists tasks whose phase waits on firstmate for their own
# declared failure: a failed task whose backlog row is already Done is closed
# work, not something the away session could not fix.
test_return_brief_lists_only_open_failed_work() {
  local dir out
  dir="$TMP_ROOT/brief-failed-phase"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  (cd "$dir/home" && tasks-axi add closed-fail 'Closed failure' --file data/backlog.md >/dev/null \
    && tasks-axi "done" closed-fail --file data/backlog.md >/dev/null \
    && tasks-axi add open-fail 'Open failure' --file data/backlog.md >/dev/null \
    && tasks-axi start open-fail --file data/backlog.md >/dev/null) \
    || fail "could not seed the backlog rows"
  printf 'window=synthetic:fm-closed-fail\nbackend=tmux\nkind=ship\n' > "$dir/home/state/closed-fail.meta"
  printf 'failed: the build never linked\n' > "$dir/home/state/closed-fail.status"
  printf 'window=synthetic:fm-open-fail\nbackend=tmux\nkind=ship\n' > "$dir/home/state/open-fail.meta"
  printf 'failed: the reproduction never compiled\n' > "$dir/home/state/open-fail.status"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin 2>&1) || true
  assert_contains "$out" '  - open-fail: failed: the reproduction never compiled' "the open failed task was not listed"
  assert_not_contains "$out" 'closed-fail' "a failed task whose row is Done was listed as could-not-fix"
  pass "the return brief lists failed work by its phase, leaving closed work out"
}

test_return_brief_lists_only_open_failed_work

# A task whose phase cannot be read is listed with its unreadable phase, so
# the section never prints "(nothing)" over an incomplete scan.
test_return_brief_lists_a_task_whose_phase_is_unreadable() {
  local dir out
  dir="$TMP_ROOT/brief-unknown-phase"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  printf 'window=synthetic:fm-odd\nbackend=tmux\nkind=ship\n' > "$dir/home/state/odd.meta"
  printf 'failed: the build never linked\n' > "$dir/home/state/odd.status"
  printf 'not a backlog\n' > "$dir/home/data/backlog.md"
  chmod 000 "$dir/home/data/backlog.md"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin 2>&1) || true
  chmod 600 "$dir/home/data/backlog.md"
  assert_contains "$out" '  - odd: phase unreadable' "an unreadable phase was omitted from the brief"
  pass "the return brief lists a task whose phase is unreadable"
}

test_return_brief_lists_a_task_whose_phase_is_unreadable

# An unanswered captain hold whose date has passed is no longer listed as held
# by the backlog, yet its phase is still waiting-captain: the brief lists it.
test_return_brief_lists_an_expired_captain_hold() {
  local dir out
  dir="$TMP_ROOT/brief-expired-hold"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  printf 'window=synthetic:fm-stale-hold\nbackend=tmux\nkind=ship\n' > "$dir/home/state/stale-hold.meta"
  printf 'failed: the build never linked\n' > "$dir/home/state/stale-hold.status"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  (cd "$dir/home" && tasks-axi add stale-hold 'Stale' --file data/backlog.md >/dev/null \
    && tasks-axi start stale-hold --file data/backlog.md >/dev/null \
    && tasks-axi hold stale-hold --reason 'pick shape' --kind captain --until 2020-01-01 --file data/backlog.md >/dev/null) \
    || fail "could not seed the expired hold"
  out=$(run_return "$dir" begin 2>&1) || true
  assert_contains "$out" '  - stale-hold: captain hold awaiting your answer' "an expired captain hold vanished from the brief"
  pass "the return brief lists an expired captain hold"
}

test_return_brief_lists_an_expired_captain_hold

# An expired hold on a queued task with no worker record is listed too, and a
# sibling whose id merely contains it is not mistaken for it.
test_return_brief_lists_expired_holds_without_a_record() {
  local dir out
  dir="$TMP_ROOT/brief-expired-queued"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  (cd "$dir/home" && tasks-axi add build-api 'Queued' --file data/backlog.md >/dev/null \
    && tasks-axi hold build-api --reason 'pick shape' --kind captain --until 2020-01-01 --file data/backlog.md >/dev/null \
    && tasks-axi add build-api-followup 'Held later' --file data/backlog.md >/dev/null \
    && tasks-axi hold build-api-followup --reason 'later' --kind captain --until 2999-01-01 --file data/backlog.md >/dev/null) \
    || fail "could not seed the backlog rows"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin 2>&1) || true
  assert_contains "$out" '  - build-api: captain hold awaiting your answer' "an expired hold on a queued task vanished from the brief"
  assert_not_contains "$out" '  - build-api-followup: captain hold awaiting' "a hold that has not expired was listed as expired"
  pass "the return brief lists expired holds that have no worker record"
}

test_return_brief_lists_expired_holds_without_a_record

# A numeric task id is quoted in the backlog listing; its expired hold is still
# reported under the decoded id.
test_return_brief_lists_an_expired_hold_on_a_numeric_id() {
  local dir out
  dir="$TMP_ROOT/brief-expired-numeric"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  (cd "$dir/home" && tasks-axi add 123 'Numeric' --file data/backlog.md >/dev/null \
    && tasks-axi hold 123 --reason 'pick shape' --kind captain --until 2020-01-01 --file data/backlog.md >/dev/null) \
    || fail "could not seed the numeric-id hold"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin 2>&1) || true
  assert_contains "$out" '  - 123: captain hold awaiting your answer' "a quoted numeric id dropped its expired hold"
  pass "the return brief decodes quoted task ids for expired holds"
}

test_return_brief_lists_an_expired_hold_on_a_numeric_id

# A backlog listing that never answers is cut by the bound and gates catch-up
# instead of holding the return lock open.
test_return_brief_bounds_the_expired_hold_listing() {
  local dir out start elapsed real
  dir="$TMP_ROOT/brief-list-hang"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  real=$(command -v tasks-axi)
  mkdir -p "$dir/fakebin"
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\ncase "$1 $2 $3" in "list --state in_flight") exec sleep 60 ;; esac\nexec "%s" "$@"\n' "$real" > "$dir/fakebin/tasks-axi"
  chmod +x "$dir/fakebin/tasks-axi"
  start=$SECONDS
  out=$(PATH="$dir/fakebin:$PATH" FM_TASKS_AXI_TIMEOUT=2 run_return "$dir" begin 2>&1) || true
  elapsed=$((SECONDS - start))
  assert_contains "$out" 'expired captain holds unavailable' "a stalled listing was not reported"
  # fixed-wait: product-timeout - the listing must be cut by its 2s bound, not the 60s hang
  [ "$elapsed" -lt 40 ] || fail "the return brief waited ${elapsed}s on a stalled listing"
  pass "the return brief bounds the expired-hold listing"
}

test_return_brief_bounds_the_expired_hold_listing

# The phase scan resumes after the last task a brief served, so a stuck early
# task never keeps hiding a later task's failure declaration.
test_return_brief_phase_scan_rotates_across_briefs() {
  local dir out
  dir="$TMP_ROOT/brief-rotation"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the fix when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  for id in rot-a rot-b; do
    printf 'window=synthetic:fm-%s\nbackend=tmux\nkind=ship\n' "$id" > "$dir/home/state/$id.meta"
    printf 'failed: %s broke\n' "$id" > "$dir/home/state/$id.status"
  done
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  printf 'rot-a\n' > "$dir/home/state/.afk-return-phase-cursor"
  out=$(run_return "$dir" begin 2>&1) || true
  [ "$(cat "$dir/home/state/.afk-return-phase-cursor")" = rot-a ] \
    || fail "the scan did not start after the cursor (rot-b first, rot-a last): $(cat "$dir/home/state/.afk-return-phase-cursor")"
  assert_contains "$out" '  - rot-b: failed: rot-b broke' "the task after the cursor was not read"
  assert_contains "$out" '  - rot-a: failed: rot-a broke' "the task before the cursor was not read"
  pass "the return brief resumes its phase scan after the last task served"
}

test_return_brief_phase_scan_rotates_across_briefs
