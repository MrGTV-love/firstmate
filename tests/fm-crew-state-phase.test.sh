#!/usr/bin/env bash
# Behavior tests for `bin/fm-crew-state.sh <id> --phase`, the single
# derivation of a task's lifecycle phase.
#
# The phase table in bin/fm-crew-state.sh's header is the authority: nine
# phases, first match wins, derived only from records that already exist (the
# backlog row, the task record, the endpoint, the status log, the verdict file
# and the fleet ledger). Each case below builds those records in a throwaway
# home and reads the phase back through the public command, so a reordered or
# dropped row fails here while internal refactors do not.
#
# Endpoint liveness comes from a fake `tmux`: the window inventory lists every
# recorded window unless FM_FAKE_TMUX_MISSING=1, and the pane's current command
# is FM_FAKE_TMUX_COMMAND (default claude, an agent; zsh reads as a shell).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CREW_STATE="$ROOT/bin/fm-crew-state.sh"
TMP_ROOT=$(fm_test_tmproot fm-crew-state-phase)
unset TASKS_AXI_BACKEND TASKS_AXI_FILE FM_CREW_STATE_ROW_OVERRIDE || :

new_home() {  # <name> -> home dir with state/, data/, config/ and a fake tmux
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/state" "$home/data" "$home/config"
  fakebin=$(fm_fakebin "$home")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
[ -z "${FM_FAKE_TMUX_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_TMUX_LOG"
case "${1:-}" in
  list-windows)
    if [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ]; then
      printf 'main\n'
    else
      for meta in "$FM_HOME"/state/*.meta; do
        [ -f "$meta" ] || continue
        window=$(sed -n 's/^window=//p' "$meta" | head -1)
        printf '%s\n' "${window#*:}"
      done
    fi
    ;;
  display-message)
    case "$*" in
      *pane_current_command*) printf '%s\n' "${FM_FAKE_TMUX_COMMAND:-claude}" ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$home"
}

# A task record with a real git copy, so the verdict rows can compare heads.
make_worker() {  # <home> <id> [extra meta line...]
  local home=$1 id=$2
  shift 2
  fm_git_init_commit "$home/wt-$id"
  fm_write_meta "$home/state/$id.meta" \
    "window=fm:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/wt-$id" \
    "harness=claude" \
    "kind=ship" \
    "mode=direct-PR" \
    "$@"
}

head_of() {  # <home> <id>
  git -C "$1/wt-$2" rev-parse HEAD
}

status_line() {  # <home> <id> <line>
  printf '%s\n' "$3" >> "$1/state/$2.status"
}

verdict() {  # <home> <id> <overall> <head> [blocked_owner-json]
  printf '{"task":"%s","round":1,"head":"%s","overall":"%s","blocked_owner":%s}\n' \
    "$2" "$4" "$3" "${5:-null}" > "$1/state/$2.verdict.json"
}

# Print the phase line. <row> is the backlog row as the caller already read it
# ("<state> <held> <blocked> <hold-kind> [<hold-until>]"), or `none` for a task
# with no row.
phase() {  # <home> <id> <row> [env...]
  local home=$1 id=$2 row=$3
  shift 3
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_CREW_STATE_ROW_OVERRIDE="$row" "$@" \
    "$CREW_STATE" "$id" --phase 2>&1
}

expect_phase() {  # <expected> <message> <home> <id> <row> [env...]
  local expected=$1 message=$2 out
  shift 2
  out=$(phase "$@")
  case "$out" in
    "phase: $expected"|"phase: $expected · "*) ;;
    *) fail "$message (expected phase $expected)"$'\n'"--- output ---"$'\n'"$out" ;;
  esac
}

# The phase and its reason token, the machine-readable cause a caller branches on.
expect_reason() {  # <phase> <reason> <message> <home> <id> <row> [env...]
  local expected=$1 reason=$2 message=$3 out
  shift 3
  out=$(phase "$@")
  case "$out" in
    "phase: $expected · reason: $reason"|"phase: $expected · reason: $reason · "*) ;;
    *) fail "$message (expected phase $expected, reason $reason)"$'\n'"--- output ---"$'\n'"$out" ;;
  esac
}

future_date() {  # <days>
  perl -MPOSIX -e 'print strftime("%Y-%m-%d", gmtime(time + $ARGV[0] * 86400))' "$1"
}

future_iso() {  # <days>
  perl -MPOSIX -e 'print strftime("%Y-%m-%dT%H:%MZ", gmtime(time + $ARGV[0] * 86400))' "$1"
}

# --- one fixture per table row ----------------------------------------------

test_closed_row_done_outranks_every_record() {
  local home id=phase-closed
  home=$(new_home closed)
  make_worker "$home" "$id"
  status_line "$home" "$id" "blocked: stale question"
  expect_phase closed "a Done backlog row must read closed whatever the other records say" \
    "$home" "$id" "done no no -" FM_FAKE_TMUX_MISSING=1
  pass "closed: a Done backlog row outranks the record, the endpoint and the log"
}

test_waiting_captain_from_the_backlog_hold() {
  local home id=phase-captain
  home=$(new_home captain)
  make_worker "$home" "$id"
  status_line "$home" "$id" "failed: tests red"
  expect_phase waiting-captain "a captain hold on the row must read waiting-captain" \
    "$home" "$id" "in_flight yes no captain" FM_FAKE_TMUX_MISSING=1
  pass "waiting-captain: the backlog captain hold outranks a dead endpoint and a failed line"
}

test_an_expired_captain_hold_still_reads_waiting_captain() {
  local home id=phase-captain-expired
  home=$(new_home captain-expired)
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: started"
  expect_phase waiting-captain "an expired, unanswered captain hold must read waiting-captain" \
    "$home" "$id" "in_flight no no captain 2020-01-01"
  pass "waiting-captain: an expired captain hold is still open"
}

test_waiting_firstmate_on_a_dead_endpoint_without_done() {
  local home id=phase-dead
  home=$(new_home dead)
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: halfway"
  expect_phase waiting-firstmate "a missing endpoint with no done must wait on firstmate" \
    "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_phase waiting-firstmate "a shell-only pane is a dead endpoint" \
    "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_COMMAND=zsh
  pass "waiting-firstmate: an endpoint that is gone or holds only a shell, with no done"
}

test_waiting_firstmate_on_a_firstmate_owed_status() {
  local home id
  home=$(new_home owed)
  for id in phase-blocked phase-decision phase-failed; do
    make_worker "$home" "$id"
  done
  status_line "$home" phase-blocked "blocked: needs a credential"
  status_line "$home" phase-decision "needs-decision [key=api]: which shape?"
  status_line "$home" phase-failed "failed: could not reproduce"
  expect_phase waiting-firstmate "a live worker that reported blocked waits on firstmate" \
    "$home" phase-blocked "in_flight no no -"
  expect_phase waiting-firstmate "an open needs-decision waits on firstmate" \
    "$home" phase-decision "in_flight no no -"
  expect_phase waiting-firstmate "a failed worker waits on firstmate" \
    "$home" phase-failed "in_flight no no -"
  pass "waiting-firstmate: last status blocked, needs-decision or failed"
}

test_waiting_firstmate_on_a_firstmate_owned_blocked_verdict() {
  local home id=phase-verdict-blocked
  home=$(new_home verdict-blocked)
  make_worker "$home" "$id"
  status_line "$home" "$id" "done: PR https://github.com/o/r/pull/1 checks green"
  verdict "$home" "$id" blocked "$(head_of "$home" "$id")" '"firstmate"'
  expect_phase waiting-firstmate "a blocked verdict owned by firstmate waits on firstmate" \
    "$home" "$id" "in_flight no no -"
  pass "waiting-firstmate: a blocked verdict with blocked_owner=firstmate at the current head"
}

test_waiting_external_on_a_declared_pause_or_a_row_wait() {
  local home
  home=$(new_home external)
  make_worker "$home" phase-paused
  make_worker "$home" phase-held
  make_worker "$home" phase-dep
  status_line "$home" phase-paused "paused: vendor review until $(future_iso 2)"
  status_line "$home" phase-held "working: started"
  status_line "$home" phase-dep "working: started"
  expect_phase waiting-external "a live worker paused until a time waits on the outside" \
    "$home" phase-paused "in_flight no no -"
  expect_reason waiting-external hold-dated "a dated hold waits on the outside" \
    "$home" phase-held "in_flight yes no external $(future_date 5)"
  expect_phase waiting-external "a blocked-by dependency waits on the outside" \
    "$home" phase-dep "in_flight no yes -"
  # Only a dead endpoint outranks a declared wait: a pane whose foreground
  # program is no verified harness reads liveness unknown, and the pause holds.
  expect_phase waiting-external "a pause on an endpoint of unknown liveness still waits on the outside" \
    "$home" phase-paused "in_flight no no -" FM_FAKE_TMUX_COMMAND=sleep
  expect_phase running "unknown liveness alone is no wait" \
    "$home" phase-held "in_flight no no -" FM_FAKE_TMUX_COMMAND=sleep
  pass "waiting-external: live endpoint paused until a time, a dated hold, or a blocked-by edge"
}

test_landing_on_an_accept_verdict_at_the_current_head() {
  local home id=phase-landing
  home=$(new_home landing)
  make_worker "$home" "$id"
  status_line "$home" "$id" "done: PR https://github.com/o/r/pull/7 checks green"
  verdict "$home" "$id" accept "$(head_of "$home" "$id")"
  expect_phase landing "an accept verdict at the current head lands" \
    "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  pass "landing: an accept verdict at the current head, not merged"
}

test_fixing_on_a_reject_verdict_at_the_current_head() {
  local home id=phase-fixing
  home=$(new_home fixing)
  make_worker "$home" "$id"
  status_line "$home" "$id" "done: PR https://github.com/o/r/pull/8 checks green"
  verdict "$home" "$id" reject "$(head_of "$home" "$id")"
  expect_phase fixing "a reject verdict at the current head is fixing" \
    "$home" "$id" "in_flight no no -"
  pass "fixing: a reject verdict at the current head"
}

test_grading_on_done_with_no_verdict_for_the_head() {
  local home id=phase-grading
  home=$(new_home grading)
  make_worker "$home" "$id"
  status_line "$home" "$id" "done: PR https://github.com/o/r/pull/9 checks green"
  expect_phase grading "done with no verdict file is grading" \
    "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  pass "grading: done at a head with no verdict, even after the worker exited"
}

test_running_when_only_the_record_exists() {
  local home id=phase-running
  home=$(new_home running)
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: halfway"
  expect_phase running "a live worker with a record is running" \
    "$home" "$id" "in_flight no no -"
  expect_phase running "a task with no backlog row and a live record is running" \
    "$home" "$id" none
  pass "running: the task record exists and nothing earlier matched"
}

test_queued_on_a_capacity_refusal_and_unassigned_otherwise() {
  local home id=phase-queued
  home=$(new_home queued)
  expect_phase unassigned "a plain queued row with no dispatch attempt is not a task" \
    "$home" "$id" "queued no no -"
  printf '%s\n' \
    "{\"v\":1,\"ts\":100,\"event\":\"task.dispatched\",\"task\":\"$id\",\"kind\":\"ship\"}" \
    "{\"v\":1,\"ts\":200,\"event\":\"task.capacity_refused\",\"task\":\"$id\"}" \
    "{\"v\":1,\"ts\":300,\"event\":\"task.capacity_refused\",\"task\":\"other-$id\"}" \
    > "$home/state/fleet-ledger.jsonl"
  expect_phase queued "a capacity refusal after the last dispatch is queued" \
    "$home" "$id" "queued no no -"
  printf '%s\n' "{\"v\":1,\"ts\":400,\"event\":\"task.dispatched\",\"task\":\"$id\",\"kind\":\"ship\"}" \
    >> "$home/state/fleet-ledger.jsonl"
  expect_phase unassigned "a dispatch after the refusal leaves no refused attempt" \
    "$home" "$id" "queued no no -"
  pass "queued: a capacity-refused attempt in the ledger; without one a plain row is unassigned"
}

# --- disagreement and ordering fixtures -------------------------------------

test_meta_and_backlog_disagree() {
  local home
  home=$(new_home disagree)
  expect_phase queued "an In-flight row with no task record is an assigned task waiting to dispatch" \
    "$home" phase-orphan-row "in_flight no no -"
  make_worker "$home" phase-unrecorded-row
  status_line "$home" phase-unrecorded-row "working: started"
  expect_phase running "a live record whose row still reads Queued follows the record" \
    "$home" phase-unrecorded-row "queued no no -"
  expect_phase closed "a record left behind a Done row reads closed" \
    "$home" phase-unrecorded-row "done no no -"
  pass "meta and backlog disagree: the row decides closed, the record decides running"
}

test_a_far_pause_then_death_derives_waiting_firstmate() {
  local home id=phase-pause-death
  home=$(new_home pause-death)
  make_worker "$home" "$id"
  status_line "$home" "$id" "paused: upstream release until $(future_iso 30)"
  expect_phase waiting-external "a live worker paused for 30 days waits on the outside" \
    "$home" "$id" "in_flight no no -"
  expect_phase waiting-firstmate "a dead endpoint outranks any declared wait" \
    "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  pass "paused until +30d and then dead derives waiting-firstmate"
}

# A caller that owns liveness itself supplies it instead of a second probe.
test_a_supplied_endpoint_liveness_replaces_the_probe() {
  local home id=phase-supplied
  home=$(new_home supplied)
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: halfway"
  expect_reason waiting-firstmate endpoint-gone "a supplied dead endpoint is gone" \
    "$home" "$id" "in_flight no no -" FM_CREW_STATE_ENDPOINT_OVERRIDE=dead
  expect_reason running record "a supplied unknown liveness is no death, whatever tmux says" \
    "$home" "$id" "in_flight no no -" FM_CREW_STATE_ENDPOINT_OVERRIDE=unknown FM_FAKE_TMUX_MISSING=1
  : > "$home/tmux.log"
  expect_reason running record "a supplied alive liveness is read, not probed" \
    "$home" "$id" "in_flight no no -" FM_CREW_STATE_ENDPOINT_OVERRIDE=alive FM_FAKE_TMUX_LOG="$home/tmux.log"
  expect_reason running record "a supplied unknown liveness is read, not probed" \
    "$home" "$id" "in_flight no no -" FM_CREW_STATE_ENDPOINT_OVERRIDE=unknown FM_FAKE_TMUX_LOG="$home/tmux.log"
  [ ! -s "$home/tmux.log" ] || fail "a supplied liveness still probed the endpoint: $(cat "$home/tmux.log")"
  phase "$home" "$id" "in_flight no no -" FM_FAKE_TMUX_LOG="$home/tmux.log" >/dev/null
  [ -s "$home/tmux.log" ] || fail "the probe is not observable: an unsupplied liveness never reached tmux"
  pass "a supplied endpoint liveness replaces the endpoint probe"
}

# The table admits a declared wait only with a known end: `paused: ... until
# <t>`, a dated hold or a blocked-by edge. A wait with no end runs on running's
# budget, so it cannot stay quiet for as long as it likes.
test_an_undated_pause_or_undated_hold_falls_through_to_running() {
  local home
  home=$(new_home undated)
  make_worker "$home" phase-undated-pause
  make_worker "$home" phase-undated-hold
  status_line "$home" phase-undated-pause "paused: waiting on the vendor review"
  status_line "$home" phase-undated-hold "working: started"
  expect_reason running declared-wait "a live worker paused with no until runs" \
    "$home" phase-undated-pause "in_flight no no -"
  expect_reason running record "an undated non-captain hold on a recorded task runs" \
    "$home" phase-undated-hold "in_flight yes no external -"
  expect_reason running record "a hold read with no until field is undated" \
    "$home" phase-undated-hold "in_flight yes no parked"
  expect_reason unassigned no-record "an undated hold on a plain row is still the captain's queue" \
    "$home" phase-undated-nothing "queued yes no external -"
  expect_reason waiting-external hold-dated "the same hold with a date waits on the outside" \
    "$home" phase-undated-hold "in_flight yes no external $(future_date 3)"
  expect_reason waiting-firstmate endpoint-gone-waiting "a dead endpoint still outranks an undated pause" \
    "$home" phase-undated-pause "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  pass "an undated pause and an undated non-captain hold fall through to running"
}

# One phase can stand for causes a caller must tell apart: a worker that
# declared failure and one whose endpoint vanished both wait on firstmate. The
# reason token after the phase names which row matched and why.
test_reason_tokens_separate_causes_the_phase_merges() {
  local home id
  home=$(new_home reasons)
  for id in r-working r-failed r-blocked r-decision r-paused r-done r-verdict; do
    make_worker "$home" "$id"
  done
  status_line "$home" r-working "working: halfway"
  status_line "$home" r-failed "failed: could not reproduce"
  status_line "$home" r-blocked "blocked: needs a credential"
  status_line "$home" r-decision "needs-decision [key=api]: which shape?"
  status_line "$home" r-paused "paused: upstream release until $(future_iso 4)"
  status_line "$home" r-done "done: PR https://github.com/o/r/pull/2 checks green"
  status_line "$home" r-verdict "done: PR https://github.com/o/r/pull/4 checks green"
  verdict "$home" r-verdict blocked "$(head_of "$home" r-verdict)" '"firstmate"'

  expect_reason waiting-firstmate endpoint-gone "a vanished endpoint mid-work" \
    "$home" r-working "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_reason waiting-firstmate failed "a declared failure whose endpoint then exited is the failure" \
    "$home" r-failed "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_reason waiting-firstmate failed "a declared failure on a live endpoint" \
    "$home" r-failed "in_flight no no -"
  expect_reason waiting-firstmate endpoint-gone-asking "a vanished endpoint after a blocker" \
    "$home" r-blocked "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_reason waiting-firstmate asking "a live worker that reported blocked" \
    "$home" r-blocked "in_flight no no -"
  expect_reason waiting-firstmate asking "a live worker with an open decision" \
    "$home" r-decision "in_flight no no -"
  expect_reason waiting-firstmate endpoint-gone-waiting "a vanished endpoint during a dated pause" \
    "$home" r-paused "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_reason waiting-external paused-until "a live dated pause" \
    "$home" r-paused "in_flight no no -"
  expect_reason waiting-firstmate verdict-blocked "a firstmate-owned blocked verdict" \
    "$home" r-verdict "in_flight no no -"
  expect_reason grading done-unverdicted "done with no verdict, endpoint gone" \
    "$home" r-done "in_flight no no -" FM_FAKE_TMUX_MISSING=1
  expect_reason closed row-done "a Done row" "$home" r-failed "done no no -"
  expect_reason waiting-captain captain-hold "a captain hold" "$home" r-failed "in_flight yes no captain -"
  expect_reason waiting-external blocked-by "an open dependency" "$home" r-working "in_flight no yes -"
  expect_reason running record "a working live worker" "$home" r-working "in_flight no no -"
  expect_reason queued in-flight-row "an In-flight row with no record" "$home" r-none "in_flight no no -"
  make_worker "$home" r-linked
  printf 'failed: private detail\n' > "$home/linked-source"
  ln -s "$home/linked-source" "$home/state/r-linked.status"
  expect_reason unknown status-unreadable "a status log that is a link is refused, not followed" \
    "$home" r-linked "in_flight no no -"
  make_worker "$home" r-merged "pr=https://github.com/o/r/pull/5"
  status_line "$home" r-merged "done: PR https://github.com/o/r/pull/5 checks green"
  verdict "$home" r-merged accept "$(head_of "$home" r-merged)"
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\no/r\n5\n' > "$home/state/r-merged.pr-poll-merge-notified"
  chmod 0600 "$home/state/r-merged.pr-poll-merge-notified"
  expect_reason running merged "an accepted head whose PR merged, row still open" \
    "$home" r-merged "in_flight no no -"
  pass "reason tokens separate failed, endpoint loss, asking, waiting and the other rows"
}

# A worker that declared an undated wait after its accepted PR merged is still
# waiting, not finished: cleanup reads `running merged` as done work, so the
# declared wait must outrank it.
test_a_declared_wait_outranks_a_merged_accept() {
  local home id
  home=$(new_home merged-wait)
  for id in m-paused m-held; do
    make_worker "$home" "$id" "pr=https://github.com/o/r/pull/6"
    status_line "$home" "$id" "done: PR https://github.com/o/r/pull/6 checks green"
    verdict "$home" "$id" accept "$(head_of "$home" "$id")"
    printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\no/r\n6\n' > "$home/state/$id.pr-poll-merge-notified"
    chmod 0600 "$home/state/$id.pr-poll-merge-notified"
  done
  status_line "$home" m-paused "paused: waiting on deploy"
  status_line "$home" m-held "captain-held: waiting on deploy"
  expect_reason running declared-wait "an undated pause after the accepted PR merged" \
    "$home" m-paused "in_flight no no -"
  expect_reason running declared-wait "a captain-held wait after the accepted PR merged" \
    "$home" m-held "in_flight no no -"
  pass "a declared wait outranks an accepted head whose PR merged"
}

# An accepted head whose PR has not merged reads by what the worker declared:
# still at work lands as verdict-accept-working, finished lands as
# verdict-accept, and an undated wait outranks landing.
test_an_accepted_unmerged_head_reads_by_the_declaration() {
  local home id
  home=$(new_home landing-declared)
  for id in l-working l-done l-paused; do
    make_worker "$home" "$id" "pr=https://github.com/o/r/pull/8"
    verdict "$home" "$id" accept "$(head_of "$home" "$id")"
  done
  status_line "$home" l-working "working: watching the checks"
  status_line "$home" l-done "done: PR https://github.com/o/r/pull/8 checks green"
  status_line "$home" l-paused "paused: waiting on deploy"
  expect_reason landing verdict-accept-working "a worker still at work on an accepted, unmerged PR" \
    "$home" l-working "in_flight no no -"
  expect_reason landing verdict-accept "a finished worker on an accepted, unmerged PR" \
    "$home" l-done "in_flight no no -"
  expect_reason running declared-wait "an undated pause on an accepted, unmerged PR" \
    "$home" l-paused "in_flight no no -"
  pass "an accepted, unmerged head reads by the worker's declaration"
}

# --- verdict file: absent today, read once it appears ------------------------

test_verdict_rows_ignore_a_missing_malformed_or_stale_verdict() {
  local home id=phase-verdict-shape head
  home=$(new_home verdict-shape)
  make_worker "$home" "$id"
  status_line "$home" "$id" "done: PR https://github.com/o/r/pull/3 checks green"
  head=$(head_of "$home" "$id")
  expect_phase grading "no verdict file is grading" "$home" "$id" "in_flight no no -"
  printf '{"task":"%s","overall":"accept"' "$id" > "$home/state/$id.verdict.json"
  expect_phase grading "an unparseable verdict is no verdict" "$home" "$id" "in_flight no no -"
  verdict "$home" "$id" maybe "$head"
  expect_phase grading "an unknown overall is no verdict" "$home" "$id" "in_flight no no -"
  verdict "$home" "$id" accept "$head" '"firstmate"'
  expect_phase grading "an accept with a blocked owner is malformed" "$home" "$id" "in_flight no no -"
  verdict "$home" "other-$id" accept "$head"
  mv "$home/state/other-$id.verdict.json" "$home/state/$id.verdict.json"
  expect_phase grading "a verdict naming another task is no verdict" "$home" "$id" "in_flight no no -"
  verdict "$home" "$id" accept 0123456789abcdef0123456789abcdef01234567
  expect_phase grading "a verdict for an older head leaves the current head ungraded" \
    "$home" "$id" "in_flight no no -"
  verdict "$home" "$id" accept "$head"
  expect_phase landing "a well-formed verdict at the head is read" "$home" "$id" "in_flight no no -"
  pass "verdict rows read absent today and work once a well-formed file for the head appears"
}

# --- the real backlog read ---------------------------------------------------

test_the_backlog_row_is_read_when_not_supplied() {
  local home id=phase-real-row backlog
  command -v tasks-axi >/dev/null 2>&1 || {
    pass "skipped: tasks-axi is not installed"
    return 0
  }
  home=$(new_home real-row)
  backlog="$home/data/backlog.md"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$backlog"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$home/.tasks.toml"
  (cd "$home" && tasks-axi add "$id" "phase fixture" --kind ship --file "$backlog" >/dev/null) \
    || fail "fixture: tasks-axi add failed"
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: started"
  (cd "$home" && tasks-axi start "$id" --file "$backlog" >/dev/null) || fail "fixture: start failed"
  local out
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: running" "an In-flight row with a live record reads running"
  (cd "$home" && tasks-axi hold "$id" --reason "pick the api shape" --kind captain --file "$backlog" >/dev/null) \
    || fail "fixture: hold failed"
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: waiting-captain" "a real captain hold reads waiting-captain"
  (cd "$home" && tasks-axi unhold "$id" --file "$backlog" >/dev/null \
    && tasks-axi hold "$id" --reason "vendor window" --kind external --until "$(future_date 6)" \
      --file "$backlog" >/dev/null) || fail "fixture: dated hold failed"
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: waiting-external · reason: hold-dated" "a real dated hold reads waiting-external"
  (cd "$home" && tasks-axi unhold "$id" --file "$backlog" >/dev/null \
    && tasks-axi hold "$id" --reason "vendor window" --kind external --file "$backlog" >/dev/null) \
    || fail "fixture: undated hold failed"
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: running · reason: record" "a real undated hold reads running"
  printf 'manual\n' > "$home/config/backlog-backend"
  (cd "$home" && tasks-axi unhold "$id" --file "$backlog" >/dev/null \
    && tasks-axi "done" "$id" --file "$backlog" >/dev/null) || fail "fixture: done failed"
  status_line "$home" "$id" "failed: stale failure"
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: closed · reason: row-done" "a manual-backend home's Done row reads closed"
  pass "the backlog row is read through tasks-axi when the caller does not supply it"
}

test_a_backlog_read_that_stops_progressing_reads_as_a_phase_timeout() {
  local home id=phase-wedged out
  home=$(new_home wedged-row)
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$home/data/backlog.md"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$home/.tasks.toml"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --version) echo 'tasks-axi 9.9.9' ;;
  update) echo '--archive-body' ;;
  mv) echo '[<id>...]' ;;
  *) exec sleep 30 ;;
esac
SH
  chmod +x "$home/fakebin/tasks-axi"
  make_worker "$home" "$id"
  status_line "$home" "$id" "working: started"
  out=$(cd "$home" && env -u FM_CREW_STATE_ROW_OVERRIDE PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_BACKLOG_ROW_TIMEOUT_SECS=1 "$CREW_STATE" "$id" --phase 2>&1)
  assert_contains "$out" "phase: unknown · reason: phase-read-timeout · " "a no-progress backlog read is the transient timeout reason, not row-unreadable"
  pass "a backlog read that stops progressing reads as a phase timeout"
}

test_closed_row_done_outranks_every_record
test_waiting_captain_from_the_backlog_hold
test_an_expired_captain_hold_still_reads_waiting_captain
test_waiting_firstmate_on_a_dead_endpoint_without_done
test_waiting_firstmate_on_a_firstmate_owed_status
test_waiting_firstmate_on_a_firstmate_owned_blocked_verdict
test_waiting_external_on_a_declared_pause_or_a_row_wait
test_landing_on_an_accept_verdict_at_the_current_head
test_fixing_on_a_reject_verdict_at_the_current_head
test_grading_on_done_with_no_verdict_for_the_head
test_running_when_only_the_record_exists
test_queued_on_a_capacity_refusal_and_unassigned_otherwise
test_meta_and_backlog_disagree
test_a_far_pause_then_death_derives_waiting_firstmate
test_a_supplied_endpoint_liveness_replaces_the_probe
test_an_undated_pause_or_undated_hold_falls_through_to_running
test_reason_tokens_separate_causes_the_phase_merges
test_a_declared_wait_outranks_a_merged_accept
test_an_accepted_unmerged_head_reads_by_the_declaration
test_verdict_rows_ignore_a_missing_malformed_or_stale_verdict
test_the_backlog_row_is_read_when_not_supplied
test_a_backlog_read_that_stops_progressing_reads_as_a_phase_timeout
