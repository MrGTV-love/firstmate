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

test_herdr_pane_with_background_shell_job_stays_open() {
  local home spid out
  home=$(j_make_home herdr-job)
  mk_exited_herdr "$home" t-job p-2
  spid=$(j_shell_with_job "$home/job.fifo")
  J_SHELL_PIDS+=("$spid")
  # shellcheck disable=SC2016 # $1 expands in the child sh.
  fm_test_wait_until --while-alive "$spid" -- sh -c 'ps -axo ppid= | tr -d " " | grep -qx "$1"' _ "$spid" \
    || fail "background shell job did not start"
  J_SHELL_PIDS+=("$(ps -axo pid=,ppid= | awk -v p="$spid" '$2 == p { print $1 }')")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" reap) || fail "reap with a background shell job failed: $out"
  assert_absent "$home/hstate/closed" "a pane holding a background shell job must stay open"
  j_assert_line "stage=exited" "$home/state/t-job.janitor-exit" "receipt stays exited"
  pass "a background shell job vetoes Herdr pane closure"
}

test_treehouse_get_pane_stays_open_while_a_plain_shell_pane_closes() {
  local plain backed spid launcher sub out
  plain=$(j_make_home herdr-plain)
  backed=$(j_make_home herdr-treehouse)
  mk_exited_herdr "$plain" t-plain p-2
  mk_exited_herdr "$backed" t-pool p-2
  spid=$(j_idle_shell "$plain/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$plain/hbin" "$plain/hstate" p-2 "$spid"
  spid=$(j_treehouse_get_shell "$backed/th")
  J_SHELL_PIDS+=("$spid")
  fm_test_wait_until --while-alive "$spid" -- test -s "$backed/th/subshell" \
    || fail "treehouse get subshell did not start"
  read -r launcher < "$backed/th/launcher"
  read -r sub < "$backed/th/subshell"
  J_SHELL_PIDS+=("$launcher" "$sub")
  j_setup_herdr_pane_stub "$backed/hbin" "$backed/hstate" p-2 "$spid"

  out=$(PATH="$plain/hbin:$PATH" FM_HOME="$plain" FM_STATE_OVERRIDE="$plain/state" FM_DATA_OVERRIDE="$plain/data" \
    FM_SUPERVISION_ACTOR=branch "$REAP" reap 2>&1) || fail "branch reap of a plain shell pane failed: $out"
  assert_absent "$plain/hstate/closed" "the supervision branch must not close a pane"
  out=$(PATH="$backed/hbin:$PATH" FM_HOME="$backed" FM_STATE_OVERRIDE="$backed/state" FM_DATA_OVERRIDE="$backed/data" \
    "$REAP" scan) || fail "scan of a treehouse get pane failed: $out"
  j_expect_class "$out" t-pool awaiting-merge "a stopped treehouse get worker stays eligible for landed cleanup"
  out=$(PATH="$plain/hbin:$PATH" FM_HOME="$plain" FM_STATE_OVERRIDE="$plain/state" FM_DATA_OVERRIDE="$plain/data" \
    "$REAP" reap) || fail "reap of a plain shell pane failed: $out"
  j_expect_class "$out" t-plain janitor-pane-closed "plain shell pane closed"
  out=$(PATH="$backed/hbin:$PATH" FM_HOME="$backed" FM_STATE_OVERRIDE="$backed/state" FM_DATA_OVERRIDE="$backed/data" \
    "$REAP" reap) || fail "reap of a treehouse get pane failed: $out"
  assert_absent "$backed/hstate/closed" "a treehouse get-backed pane must stay open"
  j_assert_line "stage=exited" "$backed/state/t-pool.janitor-exit" "receipt stays exited"
  kill -0 "$sub" 2>/dev/null || fail "the treehouse get subshell must survive the sweep"
  pass "Stage 2 keeps a treehouse get-backed Herdr pane open and closes a plain shell pane"
}

test_ci_running_marker_or_step_keeps_both_stages() {
  local home out proj wt pair db shape steps stage id spid
  home=$(j_make_home ci-marker)
  # t-run is a live idle worker (Stage 1); t-ci has exited with a bound receipt (Stage 2).
  mk_exited_herdr "$home" t-ci p-2
  pair=$(j_git_worktree "$home" p-run b-run)
  j_mk_task "$home" t-run ship idle "done [at=$OLD]: awaiting" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-run" "pr=https://github.com/acme/w/pull/1"
  spid=$(j_idle_shell "$home/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  db="$home/.no-mistakes/state.sqlite"
  mkdir -p "$home/.no-mistakes"
  printf 'CI checks passed\nCI checks running\n' > "$home/ci.log"
  for shape in activity log step; do
    case "$shape" in
      activity) steps='[{"step":"ci","status":"completed","last_activity":"CI checks passed\nCI checks running"}]' ;;
      log) steps="[{\"step\":\"ci\",\"status\":\"completed\",\"log_path\":\"$home/ci.log\"}]" ;;
      step) steps='[{"step":"ci","status":"running","last_activity":"CI checks passed"}]' ;;
    esac
    for stage in exit close-pane; do
      id=t-run
      [ "$stage" = exit ] || id=t-ci
      proj="$home/projects/p-run" wt="$home/wt-p-run-b-run"
      [ "$id" = t-run ] || { proj="$home/projects/p-t-ci"; wt="$home/wt-p-t-ci-b-t-ci"; }
      rm -f "$db"
      j_seed_nm_sqlite "$db" "$proj" "$home/gate" "$(git -C "$wt" symbolic-ref --short HEAD)" running "2026-12-01T00:00:00Z" 0 "" NULL \
        "https://github.com/acme/w/pull/1" "$steps"
      out=$(
        export HOME="$home" FM_HOME="$home" PATH="$home/hbin:$PATH"
        # shellcheck source=bin/fm-idle-reap-lib.sh
        . "$ROOT/bin/fm-idle-reap-lib.sh"
        fm_janitor_classify "$home" "$home/state" "$home/data" "$id" "$stage"
        printf '%s|%s' "$JANITOR_CLASS" "$JANITOR_REASON"
      )
      case "$out" in
        'janitor-keep|nm-active:'*) ;;
        *) fail "$shape marker must keep stage $stage, got $out" ;;
      esac
    done
  done
  assert_absent "$home/hstate/closed" "no pane closed while CI is running"
  pass "a running CI step or a latest running CI marker keeps both janitor stages"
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

  local phase want
  for phase in complete:janitor-exit running:janitor-keep; do
    want=${phase#*:}
    printf 'task=t-stale\nphase=%s\n' "${phase%:*}" > "$home/state/t-stale.control-relaunch"
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) \
      || fail "relaunch journal scan failed: $out"
    j_expect_class "$out" t-stale "$want" "relaunch journal phase ${phase%:*}"
  done
  rm -f "$home/state/t-stale.control-relaunch"

  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$home/locked/nm"
    : > "$home/locked/nm/state.sqlite"
    chmod 000 "$home/locked"
    out=$(NM_HOME="$home/locked/nm" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      "$REAP" janitor-scan)
    chmod 700 "$home/locked"
    j_expect_class "$out" t-stale janitor-keep "an inaccessible state.sqlite must not read as absent"
  fi

  out=$(NM_HOME="$home/$(printf 'x%.0s' {1..300})" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" janitor-scan)
  j_expect_class "$out" t-stale janitor-keep "a failed state.sqlite lookup must not read as absent"

  mv "$home/state/t-stale.busy-state" "$home/busy-state.saved"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) \
    || fail "recordless scan failed: $out"
  j_expect_class "$out" t-stale janitor-keep "a worker without a .busy-state record is never released"
  mv "$home/busy-state.saved" "$home/state/t-stale.busy-state"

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

  printf 'v1 gen=%s seq=9 state=idle source=claude-hook event=Stop ts=%s\n' "$gen" "$OLD" > "$home/state/t-age.busy-state"
  mkdir "$home/state/t-age.busy-state.lock"
  rc=0
  out=$(FM_BUSY_LOCK_STALE_SECS=9999 PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-age exit 2>&1) || rc=$?
  expect_code 76 "$rc" "a held busy-state lock is a retryable lock skip: $out"
  rmdir "$home/state/t-age.busy-state.lock"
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
test_herdr_pane_with_background_shell_job_stays_open
test_treehouse_get_pane_stays_open_while_a_plain_shell_pane_closes
test_ci_running_marker_or_step_keeps_both_stages
test_stale_receipt_and_grace_floor
test_locked_recheck_rejects_a_fresh_idle_turn
test_loading_janitor_preserves_lease_bookkeeping
)

fm_test_run_cases "${guards_cases[@]}" -- "$@"
