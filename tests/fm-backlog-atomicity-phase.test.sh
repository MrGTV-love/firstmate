#!/usr/bin/env bash
# tests/fm-backlog-atomicity-phase.test.sh - fresh dispatch admitted by the
# task's derived phase (bin/fm-crew-state.sh --phase).
#
# Drives the real bin/fm-spawn.sh against a real backlog file and the real
# tasks-axi CLI with the fixtures in tests/fm-backlog-atomicity-helpers.sh, and
# asserts the resulting record state: an existing task record is never
# replaced by a plain spawn, on the attended path or the away-posture branch.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# An exported TASKS_AXI_BACKEND would outrank each case's .tasks.toml fixture.
unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-backlog-atomicity-phase)
# The fixture helpers call tasks-axi directly, and tasks-axi reads a
# .tasks.toml from its working directory.
cd "$TMP_ROOT" || exit 1

command -v tasks-axi >/dev/null 2>&1 || {
  printf 'ok - skipped (tasks-axi is not installed; the fused transitions are inert without it)\n'
  exit 0
}

# shellcheck source=tests/fm-backlog-atomicity-helpers.sh
. "$ROOT/tests/fm-backlog-atomicity-helpers.sh"

# A fresh dispatch asks the task's derived phase (bin/fm-crew-state.sh --phase)
# instead of accepting any unheld In-flight row: a row whose task record still
# exists names work already assigned, so a plain spawn must not replace that
# record even when its endpoint is gone; recovery is --relaunch. An In-flight
# row with no record left is still an assigned task waiting to dispatch.
test_dispatch_refuses_a_fresh_spawn_over_an_existing_task_record() {
  local case_dir id out rc=0 meta
  id=atomic-dispatch-recorded-b17
  case_dir=$(make_home dispatch-recorded "$id")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  meta="$(home_of "$case_dir")/state/$id.meta"
  write_task_meta "$case_dir" "$id" ship no-mistakes \
    "spawn_gen=earlier-gen" "pr=https://github.com/o/r/pull/41"
  printf '%s\n' "done: PR https://github.com/o/r/pull/41 checks green" \
    > "$(home_of "$case_dir")/state/$id.status"

  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "spawn replaced a live task record over an In-flight row"$'\n'"$out"
  assert_contains "$out" "phase: grading" \
    "the refusal did not name the task's derived phase"
  assert_contains "$out" "already has a task record" \
    "the refusal did not say the task already has a record"
  assert_contains "$out" "bin/fm-spawn.sh $id --relaunch" \
    "the refusal did not name the --relaunch remedy"
  assert_grep "pr=https://github.com/o/r/pull/41" "$meta" \
    "the refused spawn rewrote the existing task record"
  assert_grep "spawn_gen=earlier-gen" "$meta" \
    "the refused spawn replaced the existing incarnation"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "the refused spawn changed the backlog state"
  pass "dispatch refuses a fresh spawn over an existing task record"
}

# The away-posture supervision branch dispatches only Queued work, and it is
# admitted by the same phase check as the attended path: a Queued row whose
# task record still exists names assigned work, so the branch must not replace
# it either, both at the early relocation check and after the task-set lock.
test_away_dispatch_refuses_a_fresh_spawn_over_an_existing_task_record() {
  local case_dir id home out rc=0 meta
  id=atomic-away-recorded-b17
  case_dir=$(make_home away-recorded "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  meta="$home/state/$id.meta"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  printf '%s\n' "done: PR https://github.com/o/r/pull/41 checks green" > "$home/state/$id.status"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-afk-contract.sh" \
    enter --words 'dispatch the queued work' >/dev/null 2>&1 \
    || fail "could not record the away posture"

  out=$(FM_SUPERVISION_ACTOR=branch run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "the away-posture branch replaced a task record over a Queued row"$'\n'"$out"
  assert_contains "$out" "already has a task record" \
    "the away refusal did not say the task already has a record"
  assert_contains "$out" "bin/fm-spawn.sh $id --relaunch" \
    "the away refusal did not name the --relaunch remedy"
  assert_grep "spawn_gen=earlier-gen" "$meta" \
    "the refused away spawn replaced the existing incarnation"
  [ "$(row_state "$case_dir" "$id")" = queued ] \
    || fail "the refused away spawn changed the backlog state"
  pass "the away-posture branch refuses a fresh spawn over an existing task record"
}

# A record that appears after the early relocation check (the third backlog
# read of the spawn is the one made under the task-set lock), is still refused by the check made under that lock.
test_away_dispatch_refuses_a_record_published_after_the_early_check() {
  local case_dir id home out rc=0 real shows
  id=atomic-away-raced-b17
  case_dir=$(make_home away-raced "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-afk-contract.sh" \
    enter --words 'dispatch the queued work' >/dev/null 2>&1 \
    || fail "could not record the away posture"
  real=$(command -v tasks-axi)
  shows="$case_dir/show-count"
  : > "$shows"
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/bin/sh
if [ "\$1" = show ]; then
  echo x >> "$shows"
  if [ "\$(wc -l < "$shows" | tr -d ' ')" -ge 3 ] && [ ! -e "$home/state/$id.meta" ]; then
    printf 'window=firstmate:fm-$id\nendpoint_task_id=$id\nkind=ship\nmode=no-mistakes\nspawn_gen=earlier-gen\n' > "$home/state/$id.meta"
  fi
fi
exec "$real" "\$@"
SH
  chmod +x "$case_dir/fakebin/tasks-axi"

  out=$(FM_SUPERVISION_ACTOR=branch run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "the away-posture branch replaced a record published after its early check"$'\n'"$out"
  [ "$(wc -l < "$shows" | tr -d ' ')" -ge 3 ] || fail "the spawn never re-read the row under the lock: $out"
  assert_contains "$out" "already has a task record" \
    "the post-lock refusal did not say the task already has a record"
  assert_grep "spawn_gen=earlier-gen" "$home/state/$id.meta" \
    "the refused away spawn replaced the record published during the wait"
  pass "the away-posture branch refuses a record published after its early check"
}

test_dispatch_admits_an_in_flight_row_with_no_task_record() {
  local case_dir id out
  id=atomic-dispatch-orphan-row-b17
  case_dir=$(make_home dispatch-orphan-row "$id")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  out=$(run_ship_spawn "$case_dir" "$id") || fail "spawn refused an In-flight row with no record: $out"
  assert_present "$(home_of "$case_dir")/state/$id.meta" "spawn published no record"
  [ "$(row_state "$case_dir" "$id")" = in_flight ] \
    || fail "spawn left its backlog item $(row_state "$case_dir" "$id")"
  pass "dispatch admits an In-flight row whose task record is gone"
}

# The record refusal does not depend on the automatic backlog transitions: a
# manual-backend home and a home with no backlog file keep their records too.
test_ungated_homes_refuse_a_fresh_spawn_over_an_existing_task_record() {
  local case_dir id home name out rc meta
  for name in manual no-file; do
    id="atomic-ungated-$name-b17"
    case_dir=$(make_home "ungated-$name" "$id")
    home=$(home_of "$case_dir")
    case "$name" in
      manual) printf 'manual\n' > "$home/config/backlog-backend" ;;
      no-file) rm "$home/data/backlog.md" ;;
    esac
    # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
    printf '#!/bin/sh\ncase "$1" in show) : > "%s" ;; esac\nexec "%s" "$@"\n' \
      "$case_dir/backlog-read" "$(command -v tasks-axi)" > "$case_dir/fakebin/tasks-axi"
    chmod +x "$case_dir/fakebin/tasks-axi"
    meta="$home/state/$id.meta"
    write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
    rc=0
    out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
    [ "$rc" -ne 0 ] || fail "spawn replaced a task record in a $name home"$'\n'"$out"
    assert_contains "$out" "already has a task record" "the $name refusal did not name the existing record"
    assert_contains "$out" "bin/fm-spawn.sh $id --relaunch" "the $name refusal did not name the --relaunch remedy"
    assert_grep "spawn_gen=earlier-gen" "$meta" "the refused $name spawn replaced the existing incarnation"
    assert_contains "$out" "state/$id.meta" "the $name refusal did not name the record file"
    assert_contains "$out" "phase: " "the $name refusal did not carry the derived phase line"
    [ "$name" != no-file ] || assert_absent "$case_dir/backlog-read" "the no-file refusal read a backlog row that does not exist"
  done
  pass "manual and backlog-less homes refuse a fresh spawn over an existing task record"
}

test_dispatch_refuses_a_fresh_spawn_over_an_existing_task_record

test_ungated_homes_refuse_a_fresh_spawn_over_an_existing_task_record

test_dispatch_admits_an_in_flight_row_with_no_task_record

test_away_dispatch_refuses_a_fresh_spawn_over_an_existing_task_record

test_away_dispatch_refuses_a_record_published_after_the_early_check

# A projected Herdr task may be reclaimed over its own record only while its
# backlog row would still be admitted; a held row stays refused.
test_a_journal_bearing_task_with_a_held_row_is_refused() {
  local case_dir id home out rc=0
  id=atomic-journal-held-c42
  case_dir=$(make_home journal-held "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  tasks-axi hold "$id" --reason "waiting on the captain" --kind captain --file "$(backlog_of "$case_dir")" >/dev/null \
    || fail "fixture: could not hold the row"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  mkdir -p "$home/config"
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  printf 'token\n' > "$home/state/$id.herdr-presentation"
  out=$(FM_BACKEND=herdr run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a held row was admitted through the Herdr journal exception"$'\n'"$out"
  assert_contains "$out" "already has a task record" "the held row was not refused as an existing record"
  assert_grep "spawn_gen=earlier-gen" "$home/state/$id.meta" "the refused spawn replaced the existing incarnation"
  pass "a journal-bearing task with a held row is refused"
}

test_a_journal_bearing_task_with_a_held_row_is_refused

# The journal exception belongs to the spawn that will run the Herdr recovery:
# the same retained journal does not admit a fresh spawn on another backend.
test_a_journal_bearing_task_is_refused_on_another_backend() {
  local case_dir id home out rc=0
  id=atomic-journal-tmux-c42
  case_dir=$(make_home journal-tmux "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  printf 'token\n' > "$home/state/$id.herdr-presentation"
  out=$(FM_BACKEND=tmux run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a tmux spawn was admitted over a Herdr journal-bearing record"$'\n'"$out"
  assert_contains "$out" "already has a task record" "the tmux spawn was not refused as an existing record"
  assert_grep "spawn_gen=earlier-gen" "$home/state/$id.meta" "the refused spawn replaced the existing incarnation"
  pass "a journal-bearing task is refused on another backend"
}

test_a_journal_bearing_task_is_refused_on_another_backend

# The refusal's phase diagnostic is read with a deadline: an endpoint probe that
# never answers must not hold the spawn (and the task-set lock) indefinitely,
# and the spawn still refuses the existing record.
test_a_wedged_endpoint_probe_does_not_hold_the_refusal() {
  local case_dir id home out rc=0 start elapsed
  id=atomic-wedged-probe-c42
  case_dir=$(make_home wedged-probe "$id")
  home=$(home_of "$case_dir")
  rm "$home/data/backlog.md"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\ncase "$1" in list-windows|has-session|list-panes) exec sleep 60 ;; esac\nexit 0\n' > "$case_dir/fakebin/tmux"
  chmod +x "$case_dir/fakebin/tmux"
  start=$SECONDS
  out=$(run_ship_spawn "$case_dir" "$id") || rc=$?
  elapsed=$((SECONDS - start))
  [ "$rc" -ne 0 ] || fail "spawn replaced a record while its endpoint probe hung"$'\n'"$out"
  assert_contains "$out" "already has a task record" "the wedged-probe refusal did not name the existing record"
  assert_contains "$out" "phase-read-timeout" "the refusal did not report the timed-out phase read"
  # fixed-wait: product-timeout - the refusal must come from the bounded phase read, not the 60s hung probe
  [ "$elapsed" -lt 40 ] || fail "the refusal waited ${elapsed}s on a hung endpoint probe"
  assert_grep "spawn_gen=earlier-gen" "$home/state/$id.meta" "the refused spawn replaced the existing incarnation"
  pass "a wedged endpoint probe does not hold the refusal"
}

test_a_wedged_endpoint_probe_does_not_hold_the_refusal

# A herdr client that logs each call and fails every one: the recovery path
# stops at its first session check, a controlled boundary that never starts a
# real server or touches the workstation's own session.
install_failing_herdr() {  # <case-dir>
  unset FM_BACKEND_HERDR_CLIENT_SESSION FM_BACKEND_HERDR_BIN
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\necho "$*" >> "%s"\nexit 1\n' "$1/herdr-calls" > "$1/fakebin/herdr"
  chmod +x "$1/fakebin/herdr"
}

# A phase read that times out refuses before the Herdr recovery exception is
# consulted: an existing Herdr record with its journal is not admitted on an
# answer nobody gave.
test_a_timed_out_phase_read_refuses_a_journal_bearing_herdr_record() {
  local case_dir id home out rc=0 real_git
  id=atomic-journal-timeout-c42
  case_dir=$(make_home journal-timeout "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  printf 'token\n' > "$home/state/$id.herdr-presentation"
  printf '%s\n' "done: PR https://github.com/o/r/pull/41 checks green" > "$home/state/$id.status"
  printf '{"task":"%s","round":1,"head":"0123456789abcdef0123456789abcdef01234567","overall":"accept","blocked_owner":null}\n' "$id" \
    > "$home/state/$id.verdict.json"
  real_git=$(command -v git)
  # shellcheck disable=SC2016 # stub body: expands when the stub runs, not here
  printf '#!/bin/sh\nif [ "$1" = -C ] && [ "$2" = "%s" ] && [ "$3" = rev-parse ]; then\n  echo "$$" >> "%s"\n  exec sleep 60\nfi\nexec "%s" "$@"\n' \
    "$case_dir/wt" "$case_dir/git-wedged" "$real_git" > "$case_dir/fakebin/git"
  chmod +x "$case_dir/fakebin/git"
  install_failing_herdr "$case_dir"
  out=$(FM_BACKEND=herdr run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a timed-out phase read admitted a Herdr journal-bearing record"$'\n'"$out"
  assert_present "$case_dir/git-wedged" "the phase read never reached the wedged worktree read: $out"
  assert_contains "$out" "phase-read-timeout" "the refusal did not report the timed-out phase read"
  assert_contains "$out" "already has a task record" "the refusal did not name the existing record"
  assert_absent "$case_dir/herdr-calls" "the refused spawn reached the Herdr recovery path"
  assert_grep "spawn_gen=earlier-gen" "$home/state/$id.meta" "the refused spawn replaced the existing incarnation"
  pass "a timed-out phase read refuses a journal-bearing Herdr record"
}

test_a_timed_out_phase_read_refuses_a_journal_bearing_herdr_record

# Worker-written status evidence that mentions the timeout reason is not a
# timed-out phase read: the authorized Herdr recovery is still admitted.
test_status_evidence_naming_a_timeout_does_not_refuse_the_herdr_recovery() {
  local case_dir id home out rc=0
  id=atomic-journal-evidence-c42
  case_dir=$(make_home journal-evidence "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  printf 'token\n' > "$home/state/$id.herdr-presentation"
  printf '%s\n' "failed: phase-read-timeout while dispatching" > "$home/state/$id.status"
  install_failing_herdr "$case_dir"
  out=$(FM_BACKEND=herdr run_ship_spawn "$case_dir" "$id") || rc=$?
  case "$out" in
    *"already has a task record"*) fail "status evidence naming a timeout refused the Herdr recovery"$'\n'"$out" ;;
  esac
  assert_contains "$out" "herdr presentation recovery could not ensure its exact named session" "the recovery path was not reached"
  assert_present "$case_dir/herdr-calls" "the recovery path never asked the isolated Herdr client"
  pass "status evidence naming a timeout does not refuse the Herdr recovery"
}

test_status_evidence_naming_a_timeout_does_not_refuse_the_herdr_recovery

# An expired captain hold reads waiting-captain; its raw row looks unheld, but
# the Herdr recovery exception must not admit a held-for-captain record.
test_an_expired_captain_hold_refuses_the_herdr_recovery() {
  local case_dir id home out rc=0
  id=atomic-journal-captain-c42
  case_dir=$(make_home journal-captain "$id")
  home=$(home_of "$case_dir")
  add_item "$case_dir" "$id"
  start_item "$case_dir" "$id"
  write_task_meta "$case_dir" "$id" ship no-mistakes "spawn_gen=earlier-gen"
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  printf 'token\n' > "$home/state/$id.herdr-presentation"
  printf '%s\n' "working: started" > "$home/state/$id.status"
  install_failing_herdr "$case_dir"
  tasks-axi hold "$id" --reason "pick the api" --kind captain --until 2020-01-01 --file "$(backlog_of "$case_dir")" >/dev/null \
    || fail "fixture: could not record the expired captain hold"
  out=$(FM_BACKEND=herdr run_ship_spawn "$case_dir" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "an expired captain hold admitted the Herdr recovery"$'\n'"$out"
  assert_contains "$out" "already has a task record" "the refusal did not name the existing record"
  assert_contains "$out" "phase: waiting-captain" "the refusal did not carry the captain-hold phase"
  assert_absent "$case_dir/herdr-calls" "the refused spawn reached the Herdr recovery path"
  pass "an expired captain hold refuses the Herdr recovery"
}

test_an_expired_captain_hold_refuses_the_herdr_recovery
