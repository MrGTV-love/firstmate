#!/usr/bin/env bash
# Behavior tests for the session janitor's Herdr-only pane closure, foreign-lease
# isolation, stale-receipt handling, grace floor, locked idle-age recheck, and
# lease-bookkeeping preservation.
# shellcheck disable=SC2030,SC2031 # Test subshells intentionally isolate shim PATH overrides.
set -u

# shellcheck source=tests/fm-session-janitor-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-session-janitor-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-janitor-guards)
J_SHELL_PIDS=()
guards_cleanup() {
  local pid
  for pid in ${J_SHELL_PIDS[@]+"${J_SHELL_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  j_cleanup_all
}
trap guards_cleanup EXIT

# mk_exited_herdr <home> <id> <pane>: an exited Herdr worker with bound receipts.
mk_exited_herdr() {
  local home=$1 id=$2 pane=$3 pair
  pair=$(j_git_worktree "$home" "p-$id" "b-$id")
  j_mk_task "$home" "$id" ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/1" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-$id" "pr=https://github.com/acme/w/pull/1" \
    "backend=herdr" "window=fm:$pane" "endpoint_task_id=$id" "herdr_session=fm" \
    "herdr_workspace_id=ws-1" "herdr_tab_id=tab-1" "herdr_pane_id=$pane"
  sed -i.bak '/^busy_gen=/d' "$home/state/$id.meta"
  printf 'gen=g1\n' > "$home/state/$id.control-exit"
  printf 'task=%s\ngen=g1\nspawn_gen=sg-%s\nwindow=fm:%s\nstage=exited\nts=%s\n' "$id" "$id" "$pane" "$OLD" \
    > "$home/state/$id.janitor-exit"
}

test_herdr_pane_closure_and_foreign_lease_isolation() {
  local home spid out
  home=$(j_make_home herdr)
  mk_exited_herdr "$home" a-leased p-2
  mk_exited_herdr "$home" b-free p-2
  spid=$(j_idle_shell "$home/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  printf '%s\n' "$$" > "$home/state/.lock"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_SUPERVISION_ACTOR=branch \
    "$ROOT/bin/fm-lease.sh" claim a-leased --actor branch >/dev/null || fail "lease claim failed"

  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_SUPERVISION_ACTOR=main "$REAP" reap) || fail "a foreign lease must not abort the sweep: $out"
  j_expect_class "$out" a-leased janitor-lease-skipped "leased task skipped"
  j_expect_class "$out" b-free janitor-pane-closed "later task still processed"
  assert_present "$home/hstate/closed" "herdr pane closed"
  j_assert_line "stage=pane-closed" "$home/state/b-free.janitor-exit" "closure recorded"
  assert_present "$home/state/idle-sessions.report" "report published despite the lease refusal"
  pass "Stage 2 closes a shell-only Herdr pane and a foreign lease skips only its own task"
}

test_stale_receipt_and_grace_floor() {
  local home pair out
  home=$(j_make_home stale)
  pair=$(j_git_worktree "$home" p1 b1)
  j_mk_task "$home" t-stale ship idle "done [at=$OLD]: awaiting" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b1" "pr=https://github.com/acme/w/pull/1"
  printf 'gen=old\n' > "$home/state/t-stale.control-exit"
  printf 'task=t-stale\ngen=old\nspawn_gen=sg-old\nwindow=fmses:fm-t-stale\nstage=exited\nts=%s\n' "$OLD" \
    > "$home/state/t-stale.janitor-exit"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) \
    || fail "stale receipt scan failed: $out"
  j_expect_class "$out" t-stale janitor-exit "a stale .janitor-exit must not block Stage 1 for a new incarnation"

  printf 'v1 gen=g1.1.1 seq=2 state=idle source=claude-hook event=Stop ts=%s\n' "$((NOW - 120))" \
    > "$home/state/t-stale.busy-state"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_GRACE_SECS=0 "$REAP" janitor-scan) || fail "grace floor scan failed: $out"
  j_expect_class "$out" t-stale janitor-keep "a grace override below 1800s must not shorten the idle floor"
  pass "stale receipts fall through to Stage 1 and the 1800s grace floor cannot be lowered"
}

test_locked_recheck_rejects_a_fresh_idle_turn() {
  local lab home pair wt gen out rc=0
  lab="$TMP_ROOT/tmux-age"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home age)
  pair=$(j_git_worktree "$home" p1 b-age)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-age ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-age"
  gen=$(cat "$home/state/t-age.busy-gen")
  j_spawn_tmux_claude "$home" t-age "$wt" 0 0 fmses
  # A whole turn starts and finishes during exit preparation.
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = capture-pane ] && [ ! -f "$home/turn.fired" ]; then
  : > "$home/turn.fired"
  "$ROOT/bin/fm-busy-event.sh" apply "$home/state" t-age busy --gen "$gen" --source claude-hook --event UserPromptSubmit >/dev/null 2>&1
  "$ROOT/bin/fm-busy-event.sh" apply "$home/state" t-age idle --gen "$gen" --source claude-hook --event Stop >/dev/null 2>&1
fi
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-age exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a fresh idle record must refuse before submit: $out"
  assert_contains "$out" "younger than grace" "refused for idle age"
  assert_absent "$home/state/t-age.control-exit" "no deliberate-exit record written"
  pass "the locked pre-submit recheck verifies idle age as well as idle state"
}

test_loading_janitor_preserves_lease_bookkeeping() {
  (
    # shellcheck source=bin/fm-lease-lib.sh
    . "$ROOT/bin/fm-lease-lib.sh"
    FM_LEASE_GUARD_LOCK=held-by-caller
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    [ "$FM_LEASE_GUARD_LOCK" = held-by-caller ]
  ) || fail "loading the janitor library dropped the caller's held lease lock"
  pass "loading the janitor library preserves the caller's lease bookkeeping"
}

guards_cases=(
test_herdr_pane_closure_and_foreign_lease_isolation
test_stale_receipt_and_grace_floor
test_locked_recheck_rejects_a_fresh_idle_turn
test_loading_janitor_preserves_lease_bookkeeping
)

fm_test_run_cases "${guards_cases[@]}" -- "$@"
