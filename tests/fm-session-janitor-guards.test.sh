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
    kill -KILL "$pid" 2>/dev/null || true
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

test_herdr_shell_blocked_in_a_builtin_read_stays_open() {
  local home spid out
  home=$(j_make_home herdr-read)
  mk_exited_herdr "$home" t-read p-2
  spid=$(j_fifo_read_shell "$home/read.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" reap) || fail "reap with a shell blocked in read failed: $out"
  assert_absent "$home/hstate/closed" "a shell blocked in a builtin read must stay open"
  j_assert_line "stage=exited" "$home/state/t-read.janitor-exit" "receipt stays exited"
  pass "a childless shell blocked in a builtin read vetoes Herdr pane closure"
}

test_herdr_tty_shell_blocked_on_another_fd_stays_open() {
  local home spid out
  # shellcheck disable=SC2016
  local script='ulimit -n 2048; exec 1000<>"$1"; : > "$1.ready"; read -r -u 1000 _x'
  home=$(j_make_home herdr-fd3)
  mk_exited_herdr "$home" t-fd3 p-2
  mkfifo "$home/fd3.fifo"
  spid=$(j_idle_shell "$home/shell.fifo" "$script" "$home/fd3.fifo")
  J_SHELL_PIDS+=("$spid")
  fm_test_wait_until --while-alive "$spid" -- test -e "$home/fd3.fifo.ready" || fail "shell never opened fd 1000"
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" reap) || fail "reap with a tty shell blocked on fd 1000 failed: $out"
  assert_absent "$home/hstate/closed" "a tty shell blocked reading another fd must stay open"
  j_assert_line "stage=exited" "$home/state/t-fd3.janitor-exit" "receipt stays exited"
  pass "a tty shell blocked in read on a non-terminal fd vetoes Herdr pane closure"
}

test_stage1_input_stays_on_the_bound_pane_after_a_late_split() {
  local lab home pair wt out rc=0
  lab="$TMP_ROOT/tmux-bind"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home bind)
  pair=$(j_git_worktree "$home" p1 b-bind)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-bind ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-bind"
  j_spawn_tmux_claude "$home" t-bind "$wt" 1 0 fmses
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = capture-pane ] && [ ! -f "$home/split.fired" ]; then
  : > "$home/split.fired"
  "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" split-window -t fmses:fm-t-bind -- /bin/cat
fi
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-bind exit 2>&1) || rc=$?
  assert_present "$home/split.fired" "the late split did not happen: $out"
  expect_code 0 "$rc" "exit stays bound to the worker pane: $out"
  assert_not_contains "$("$J_TMUX_SHIM/tmux" capture-pane -p -t fmses:fm-t-bind)" "/exit" \
    "exit input must not reach the new active pane"
  j_assert_line "window=fmses:fm-t-bind" "$home/state/t-bind.janitor-exit" "receipt keeps the recorded window"
  pass "Stage 1 reads and submits to the verified pane even when the window is split after binding"
}

test_stage1_refuses_a_replacement_session_with_another_launch_incarnation() {
  local lab home pair out rc=0
  lab="$TMP_ROOT/tmux-foreign"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home foreign)
  pair=$(j_git_worktree "$home" p1 b-foreign)
  j_mk_task "$home" t-foreign ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-foreign"
  j_spawn_tmux_claude "$home" t-foreign "${pair#*$'\t'}" 1 0 fmses sg-replacement
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-foreign exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a replacement session must refuse janitor exit: $out"
  assert_contains "$out" "launch incarnation" "refused for pane attribution"
  assert_not_contains "$("$J_TMUX_SHIM/tmux" capture-pane -p -t fmses:fm-t-foreign)" "/exit" "nothing typed"
  assert_absent "$home/state/t-foreign.control-exit" "no deliberate-exit record written"
  pass "Stage 1 sends nothing to a replacement session with another launch incarnation in the same worktree"
}

test_herdr_tty_shell_running_a_script_stays_open() {
  local home spid out
  home=$(j_make_home herdr-script)
  mk_exited_herdr "$home" t-script p-2
  # shellcheck disable=SC2016 # $1 expands in the child bash.
  spid=$(j_idle_shell "$home/shell.fifo" ': > "$1"; read -r _x' "$home/ready")
  J_SHELL_PIDS+=("$spid")
  fm_test_wait_until --while-alive "$spid" -- test -e "$home/ready" || fail "script shell never started"
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" reap) || fail "reap with a tty bash -c script failed: $out"
  assert_absent "$home/hstate/closed" "a tty shell running a -c script must stay open"
  j_assert_line "stage=exited" "$home/state/t-script.janitor-exit" "receipt stays exited"
  pass "a tty bash -c script blocked in read vetoes Herdr pane closure"
}

test_herdr_job_started_during_close_planning_vetoes_the_close() {
  local home spid out
  home=$(j_make_home herdr-late-job)
  mk_exited_herdr "$home" t-late p-2
  spid=$(j_idle_shell "$home/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  : > "$home/hstate/job-during-close"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 "$REAP" reap) || fail "reap with a late job failed: $out"
  assert_present "$home/hstate/busy" "close planning never started: $out"
  assert_absent "$home/hstate/closed" "a failed final proof must not fall back to a plain close"
  j_assert_line "stage=exited" "$home/state/t-late.janitor-exit" "receipt stays exited"
  pass "a foreground job starting during close planning vetoes Herdr pane closure"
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
  local home out proj wt pair db shape steps stage id spid run_status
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
  mkdir -p "$home/.no-mistakes/logs"
  cp "$home/ci.log" "$home/.no-mistakes/rel-ci.log"
  for shape in activity log step fixing ci-status relative standard; do
    run_status=running
    rm -rf "$home/.no-mistakes/logs"
    case "$shape" in
      activity) steps='[{"step":"ci","status":"completed","last_activity":"CI checks passed\nCI checks running"}]' ;;
      log) steps="[{\"step\":\"ci\",\"status\":\"completed\",\"log_path\":\"$home/ci.log\"}]" ;;
      step) steps='[{"step":"ci","status":"running","last_activity":"CI checks passed"}]' ;;
      fixing|ci-status) run_status=${shape%-status} steps='[{"step":"ci","status":"completed","last_activity":"CI checks passed"}]' ;;
      relative) steps='[{"step":"ci","status":"completed","last_activity":"CI checks passed","log_path":"rel-ci.log"}]' ;;
      standard) steps='[{"step":"ci","status":"completed","last_activity":"CI checks passed"}]' ;;
    esac
    for stage in exit close-pane; do
      id=t-run
      [ "$stage" = exit ] || id=t-ci
      proj="$home/projects/p-run" wt="$home/wt-p-run-b-run"
      [ "$id" = t-run ] || { proj="$home/projects/p-t-ci"; wt="$home/wt-p-t-ci-b-t-ci"; }
      rm -f "$db"
      if [ "$shape" = standard ]; then
        mkdir -p "$home/.no-mistakes/logs/run-$(git -C "$wt" symbolic-ref --short HEAD)-1"
        cp "$home/ci.log" "$home/.no-mistakes/logs/run-$(git -C "$wt" symbolic-ref --short HEAD)-1/ci.log"
      fi
      j_seed_nm_sqlite "$db" "$proj" "$home/gate" "$(git -C "$wt" symbolic-ref --short HEAD)" "$run_status" "2026-12-01T00:00:00Z" 0 "" NULL \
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
  fm_touch_epoch "$OLD" "$home/state/t-age.busy-state.lock"
  rc=0
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-age exit 2>&1) || rc=$?
  expect_code 76 "$rc" "a held busy-state lock is a retryable lock skip: $out"
  assert_present "$home/state/t-age.busy-state.lock" "an aged unproven lock is never stolen"
  rmdir "$home/state/t-age.busy-state.lock"
  pass "the locked pre-submit recheck verifies idle age as well as idle state"
}

test_shell_tty_proof_fails_closed_on_incomplete_lsof() {
  local home spid tty mode rc
  home=$(j_make_home lsof-partial)
  spid=$(j_idle_shell "$home/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  tty=$(ps -p "$spid" -o tty= | tr -d ' ')
  mkdir "$home/lbin"
  cat > "$home/lbin/lsof" <<'SH'
#!/bin/sh
printf 'p%s\nf0\nn/dev/%s\nf1\nn/dev/%s\n' "$STUB_PID" "$STUB_TTY" "$STUB_TTY"
case "$STUB_MODE" in
  ok) ;;
  failed) printf 'f1000\nn/dev/%s\n' "$STUB_TTY"; exit 1 ;;
  nameless) printf 'f1000\n' ;;
esac
exit 0
SH
  chmod +x "$home/lbin/lsof"
  for mode in ok failed nameless; do
    rc=0
    (
      # shellcheck source=bin/fm-session-janitor-lib.sh
      . "$ROOT/bin/fm-session-janitor-lib.sh"
      PATH="$home/lbin:$PATH" STUB_PID=$spid STUB_TTY=$tty STUB_MODE=$mode fm_janitor_shell_awaits_tty "$spid"
    ) || rc=$?
    case "$mode" in
      ok) [ "$rc" -eq 0 ] || fail "complete lsof records must prove the tty wait" ;;
      *) [ "$rc" -ne 0 ] || fail "lsof mode $mode must fail closed" ;;
    esac
  done
  pass "the tty wait proof fails closed on a failed or incomplete lsof listing"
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

test_stage2_gate_refusal_and_lease_lock_contention() {
  local home spid out rc=0
  home=$(j_make_home gate)
  mk_exited_herdr "$home" t-gate p-2
  spid=$(j_idle_shell "$home/shell.fifo")
  J_SHELL_PIDS+=("$spid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  out=$(env -u FM_GATE_REFUSE_BYPASS NO_MISTAKES_GATE=1 PATH="$home/hbin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap 2>&1) || rc=$?
  expect_code 3 "$rc" "a gate agent must not drive the janitor against a real home: $out"
  assert_absent "$home/hstate/closed" "gate refusal precedes pane closure"

  sleep 60 &
  spid=$!
  J_SHELL_PIDS+=("$spid")
  mkdir "$home/state/.fm-lease-command-t-gate.lock"
  printf '%s\n' "$spid" > "$home/state/.fm-lease-command-t-gate.lock/pid"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" reap) || fail "a held lease lock must not fail the sweep: $out"
  j_expect_class "$out" t-gate janitor-lock-skipped "held lease lock is a retryable skip"
  assert_absent "$home/hstate/closed" "no closure under a held lease lock"
  pass "Stage 2 refuses gate agents and skips a held lease lock without waiting"
}

test_stage1_refuses_split_window_and_keeps_override_context() {
  local lab home pair wt out rc=0
  home=$(j_make_home override)
  pair=$(j_git_worktree "$home" p1 b-ov)
  j_mk_task "$home" t-ov ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-ov" "pr=https://github.com/acme/w/pull/1"
  cat > "$home/ctl" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${FM_DATA_OVERRIDE-unset}" > "$home/ctl.data"
exit 75
SH
  chmod +x "$home/ctl"
  out=$(env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE FM_HOME="$home" FM_IDLE_JANITOR_CONTROL_BIN="$home/ctl" "$REAP" reap) \
    || fail "stock home reap failed: $out"
  assert_equals unset "$(cat "$home/ctl.data")" "Stage 1 must not synthesize FM_DATA_OVERRIDE"

  lab="$TMP_ROOT/tmux-split"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home split)
  pair=$(j_git_worktree "$home" p1 b-split)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-split ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-split"
  j_spawn_tmux_claude "$home" t-split "$wt" 0 0 fmses
  "$J_TMUX_SHIM/tmux" split-window -d -t fmses:fm-t-split -- /bin/sh
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-split exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a split window must refuse janitor exit: $out"
  assert_contains "$out" "single-pane tmux window" "refused for ambiguous pane"
  assert_absent "$home/state/t-split.control-exit" "no deliberate-exit record written"
  pass "Stage 1 keeps the caller's override context and refuses a split tmux window"
}

# nm_scan <home>: a janitor-scan that reads the home's own no-mistakes database.
nm_scan() {
  env -u NM_HOME HOME="$1" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" "$REAP" janitor-scan
}

test_detached_scout_is_eligible_unless_a_run_owns_its_worktree() {
  local home pair proj wt db out id kind
  home=$(j_make_home detached)
  db="$home/.no-mistakes/state.sqlite"
  mkdir -p "$home/.no-mistakes"
  for id in t-scout t-ship; do
    kind=${id#t-}
    pair=$(j_git_worktree "$home" "p-$id" "b-$id")
    git -C "${pair#*$'\t'}" checkout -q --detach
    j_mk_task "$home" "$id" "$kind" idle "done [at=$OLD]: finished" -- \
      "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}"
    [ "$id" != t-scout ] || { proj=${pair%%$'\t'*} wt=${pair#*$'\t'}; }
  done

  out=$(nm_scan "$home") || fail "detached scan failed: $out"
  j_expect_class "$out" t-scout janitor-exit "a detached scout is eligible"
  j_expect_class "$out" t-ship janitor-keep "a detached ship stays kept"

  j_seed_nm_sqlite "$db" "$proj" "$wt" b-other running NULL 0 "" NULL "" '[{"step":"test","status":"running"}]'
  out=$(nm_scan "$home") || fail "detached scan with an owning run failed: $out"
  j_expect_class "$out" t-scout janitor-keep "a live run owning the scout worktree keeps it"

  printf 'not sqlite\n' > "$db"
  out=$(nm_scan "$home") || fail "detached scan with a corrupt database failed: $out"
  j_expect_class "$out" t-scout janitor-keep "a corrupt database keeps a detached scout"
  pass "a detached scout is releasable and still fails closed on an owning run or corrupt database"
}

test_stopped_wal_database_is_read_and_unsafe_side_files_fail_closed() {
  local home pair proj wt db out
  home=$(j_make_home stopped-wal)
  db="$home/.no-mistakes/state.sqlite"
  mkdir -p "$home/.no-mistakes"
  pair=$(j_git_worktree "$home" p-wal b-wal)
  proj=${pair%%$'\t'*} wt=${pair#*$'\t'}
  j_mk_task "$home" t-wal ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b-wal"
  close_as_wal() {
    python3 -I -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("PRAGMA journal_mode=WAL"); c.execute("PRAGMA wal_checkpoint(TRUNCATE)"); c.close()' "$db"
    rm -f "$db-wal" "$db-shm"
  }

  j_seed_nm_sqlite "$db" /other/repo /other/wt b-wal running NULL 0 "" NULL "" '[{"step":"ci","status":"running"}]'
  close_as_wal
  out=$(nm_scan "$home") || fail "stopped WAL scan failed: $out"
  j_expect_class "$out" t-wal janitor-exit "an idle stopped WAL database does not block release"
  assert_absent "$db-wal" "the read must not create a -wal file"
  assert_absent "$db-shm" "the read must not create a -shm file"

  j_seed_nm_sqlite "$db" "$proj" "$wt" b-wal running NULL 0 "" NULL "" '[{"step":"ci","status":"running"}]'
  close_as_wal
  out=$(nm_scan "$home") || fail "stopped WAL scan with a live run failed: $out"
  j_expect_class "$out" t-wal janitor-keep "a live run in a stopped WAL database keeps the task"

  rm -f "$db"
  j_seed_nm_sqlite "$db" /other/repo /other/wt b-wal running NULL 0 "" NULL "" '[{"step":"ci","status":"running"}]'
  close_as_wal
  ln -s "$home/nowhere" "$db-wal"
  out=$(nm_scan "$home") || fail "symlinked -wal scan failed: $out"
  j_expect_class "$out" t-wal janitor-keep "a symlinked -wal file fails closed"
  pass "a stopped WAL database is read, and its live runs or a symlinked -wal still keep the task"
}

test_status_appended_during_exit_preparation_refuses_before_input() {
  local lab home pair wt out rc=0
  lab="$TMP_ROOT/tmux-status"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home late-status)
  pair=$(j_git_worktree "$home" p-st b-st)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-st ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-st"
  j_spawn_tmux_claude "$home" t-st "$wt" 0 0 fmst
  sed -i.bak 's/^window=.*/window=fmst:fm-t-st/' "$home/state/t-st.meta"
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = capture-pane ] && [ ! -f "$home/status.fired" ]; then
  : > "$home/status.fired"
  printf 'needs-decision [at=%s]: which base?\n' "$NOW" >> "$home/state/t-st.status"
fi
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-st exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a status appended before submit must refuse: $out"
  assert_contains "$out" "task status changed" "refused for the new status event"
  assert_absent "$home/state/t-st.control-exit" "no deliberate-exit record written"
  pass "a status event appended during exit preparation refuses before lifecycle input"
}

test_dotted_task_id_is_released_through_its_pane_id() {
  local lab home pair wt out
  lab="$TMP_ROOT/tmux-dot"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home dotted)
  pair=$(j_git_worktree "$home" p-dot b-dot)
  wt=${pair#*$'\t'}
  j_mk_task "$home" fix.1 ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-dot" "window=fmdot:fm-fix.1"
  j_spawn_tmux_claude "$home" fix.1 "$wt" 0 0 fmdot
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" fix.1 exit 2>&1) \
    || fail "a dotted task ID must be releasable: $out"
  j_assert_line "window=fmdot:fm-fix.1" "$home/state/fix.1.janitor-exit" "receipt keeps the recorded window"
  (
    export PATH="$J_TMUX_SHIM:$PATH"
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    fm_janitor_endpoint_agent_gone tmux "fmdot:fm-fix.1" "$home/state/fix.1.meta"
  ) || fail "the dotted retained window must read as agent-gone"
  (
    export PATH="$J_TMUX_SHIM:$PATH"
    # shellcheck source=bin/fm-idle-reap-lib.sh
    . "$ROOT/bin/fm-idle-reap-lib.sh"
    fm_idle_reap_janitor_exited "$home/state" fix.1
  ) || fail "the released dotted task must read as janitor-exited"
  pass "a dotted task ID is released through its verified pane ID"
}

test_replaced_tmux_pane_with_a_reused_id_refuses_delivery() {
  local lab home pair wt out rc=0
  lab="$TMP_ROOT/tmux-replaced"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home replaced)
  pair=$(j_git_worktree "$home" p-rp b-rp)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-rp ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-rp" "window=fmrp:fm-t-rp"
  j_spawn_tmux_claude "$home" t-rp "$wt" 0 0 fmrp
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
case " \$* " in *" list-panes -s "*)
  n=\$(cat "$home/panes.n" 2>/dev/null || echo 0)
  printf '%s\n' \$((n + 1)) > "$home/panes.n"
  if [ "\$((n + 1))" = 2 ]; then
    "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" kill-server
    "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" new-session -d -s fmrp -n _ctrl -c "$home" -- /bin/sh
    "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" new-window -d -n fm-t-rp -c "$wt" -- /bin/sh
  fi ;;
esac
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-rp exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a replaced pane must refuse delivery: $out"
  assert_contains "$out" "lost task attribution" "refused for the replaced pane"
  assert_absent "$home/state/t-rp.control-exit" "no deliberate-exit record written"
  pass "a pane replaced under the same ID by a restarted tmux server refuses lifecycle input"
}

test_status_writer_is_held_off_until_the_exit_is_delivered() {
  local lab home pair wt out rc=0
  lab="$TMP_ROOT/tmux-status-lock"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home status-lock)
  pair=$(j_git_worktree "$home" p-sl b-sl)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-sl ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-sl"
  j_spawn_tmux_claude "$home" t-sl "$wt" 0 0 fmsl
  sed -i.bak 's/^window=.*/window=fmsl:fm-t-sl/' "$home/state/t-sl.meta"
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = capture-pane ] && [ -f "$home/state/t-sl.control-exit" ] && [ ! -f "$home/append.rc" ]; then
  rc=0
  "$ROOT/bin/fm-status-append.sh" "$home/state/t-sl.status" "needs-decision [at=$NOW]: late" >/dev/null 2>&1 || rc=\$?
  printf '%s\n' "\$rc" > "$home/append.rc"
fi
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-sl exit 2>&1) || rc=$?
  expect_code 0 "$rc" "the exit proceeds while the status writer is held off: $out"
  [ "$(cat "$home/append.rc")" = 75 ] || fail "a status append during delivery must be refused at the lock, got $(cat "$home/append.rc")"
  assert_not_contains "$(cat "$home/state/t-sl.status")" "needs-decision" "the held-off append wrote nothing"
  assert_present "$home/state/t-sl.janitor-exit" "the exit was delivered and receipted"
  pass "a status append is held off by the status-log lock until the exit has been delivered"
}

test_sidecarless_sqlite_read_fails_closed_when_the_store_changes() {
  local home pair proj wt db out hook
  home=$(j_make_home sidecarless)
  db="$home/.no-mistakes/state.sqlite"
  mkdir -p "$home/.no-mistakes"
  hook="$home/pyhook"
  mkdir -p "$hook"
  cat > "$hook/sitecustomize.py" <<'PYHOOK'
import os, sqlite3
_connect = sqlite3.connect
def connect(database, *args, **kwargs):
    conn = _connect(database, *args, **kwargs)
    if "immutable=1" in str(database):
        if os.environ.get("FM_TEST_NO_IMMUTABLE"):
            raise sqlite3.OperationalError("immutable refused")
        if os.environ.get("FM_TEST_SIDECAR"):
            open(os.environ["FM_TEST_SIDECAR"], "w").close()
    return conn
sqlite3.connect = connect
PYHOOK
  pair=$(j_git_worktree "$home" p-sc b-sc)
  proj=${pair%%$'\t'*} wt=${pair#*$'\t'}
  j_mk_task "$home" t-sc ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b-sc"
  j_seed_nm_sqlite "$db" /other/repo /other/wt b-sc running NULL 0 "" NULL "" '[{"step":"ci","status":"running"}]'

  out=$(PYTHONPATH="$hook" nm_scan "$home") || fail "control scan failed: $out"
  j_expect_class "$out" t-sc janitor-exit "an unchanged sidecar-less store is read"

  out=$(PYTHONPATH="$hook" FM_TEST_SIDECAR="$db-wal" nm_scan "$home") || fail "sidecar scan failed: $out"
  j_expect_class "$out" t-sc janitor-keep "a write-ahead log appearing during the read keeps the task"
  rm -f "$db-wal"

  : > "$db-journal"
  out=$(PYTHONPATH="$hook" FM_TEST_NO_IMMUTABLE=1 nm_scan "$home") || fail "journal scan failed: $out"
  j_expect_class "$out" t-sc janitor-exit "a rollback journal beside the store is never read as immutable"
  pass "a sidecar-less state.sqlite read is rejected when the store changes and never immutable beside a journal"
}

test_automatic_herdr_exit_requires_the_recorded_launch_incarnation() {
  local home pair wt out rc=0 apid
  home=$(j_make_home herdr-legacy)
  pair=$(j_git_worktree "$home" p-hl b-hl)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-hl ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-hl" "backend=herdr" "window=fm:p-7" \
    "endpoint_task_id=t-hl" "herdr_session=fm" "herdr_workspace_id=ws-1" "herdr_tab_id=tab-1" "herdr_pane_id=p-7"
  env FM_SPAWN_GEN=sg-replacement sleep 60 >/dev/null 2>&1 &
  apid=$!
  J_SHELL_PIDS+=("$apid")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-7 "$apid"
  sed -i.bak 's/"name":"bash","argv0":"bash"/"name":"claude","argv0":"claude"/; s/\*agent\\ get\*) .*/*agent\\ get*) printf '"'"'{"result":{"agent":{"agent_status":"idle"}}}\\n'"'"' ;;/' "$home/hbin/herdr"
  out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-hl exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unattributed Herdr agent must refuse: $out"
  assert_contains "$out" "cannot positively attribute" "refused for missing launch attribution"
  assert_absent "$home/state/t-hl.control-exit" "no deliberate-exit record written"
  if grep -Eq 'pane (send|run)' "$home/hstate/log"; then fail "input reached an unattributed pane"; fi
  pass "automatic Herdr exit refuses a record whose live agent lacks the recorded launch incarnation"
}

test_tmux_delivery_reproves_the_bound_pane_before_text_and_enter() {
  local lab home pair lone pane pid out
  lab="$TMP_ROOT/tmux-deliver"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home deliver)
  pair=$(j_git_worktree "$home" p-dl b-dl)
  j_mk_task "$home" t-dl ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-dl" "window=fmdl:fm-t-dl"
  j_spawn_tmux_claude "$home" t-dl "${pair#*$'\t'}" 0 0 fmdl
  # shellcheck disable=SC2034 # The janitor binding is read by the sourced tmux library.
  out=$(
    export PATH="$J_TMUX_SHIM:$PATH"
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    fm_backend_source tmux
    lone=$(fm_janitor_tmux_task_pane fmdl:fm-t-dl sg-t-dl "$home/state/t-dl.meta") || exit 1
    pane=${lone%% *} pid=${lone#* }
    FM_IDLE_JANITOR_TMUX_WINDOW=fmdl:fm-t-dl
    FM_IDLE_JANITOR_TMUX_PANE_PID=$pid
    FM_IDLE_JANITOR_SPAWN_GEN='sg-t-dl'
    tmux respawn-pane -k -t "$pane" /bin/cat
    printf 'text=%s\n' "$(fm_tmux_submit_core "$pane" /replaced-text 1 0.1 0.1)"
    printf 'enter=%s\n' "$(fm_tmux_submit_enter_core "$pane" 1 0.1)"
    printf 'screen=%s\n' "$(tmux capture-pane -p -t "$pane" | tr -d '\n')"
    tmux send-keys -t "$pane" -l probe
    sleep 0.2
    printf 'after=%s\n' "$(tmux capture-pane -p -t "$pane" | tr '\n' '|')"
  ) || fail "delivery probe failed: $out"
  assert_contains "$out" "text=send-failed" "text delivery to a replaced pane process refuses"
  assert_contains "$out" "enter=send-failed" "Enter delivery to a replaced pane process refuses"
  assert_not_contains "$out" "/replaced-text" "nothing typed into the replacement"
  assert_contains "$out" "after=probe|" "no Enter reached the replacement"
  pass "tmux delivery re-proves the bound pane before literal text and before Enter"
}

test_omp_tmux_attribution_requires_the_active_task_session() {
  local lab home pair meta
  lab="$TMP_ROOT/tmux-omp"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home omp-session)
  pair=$(j_git_worktree "$home" p-omp b-omp)
  j_mk_task "$home" t-omp ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-omp" "window=fmomp:fm-t-omp"
  j_spawn_tmux_claude "$home" t-omp "${pair#*$'\t'}" 0 0 fmomp
  meta="$home/state/t-omp.meta"
  sed -i.bak 's/^harness=.*/harness=omp/' "$meta"
  grep -q '^harness=omp$' "$meta" || printf 'harness=omp\n' >> "$meta"
  printf '{}\n' > "$home/task.jsonl"
  printf '{}\n' > "$home/other.jsonl"
  (
    export PATH="$J_TMUX_SHIM:$PATH"
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    lone=$(fm_janitor_tmux_lone_pane fmomp:fm-t-omp) || exit 10
    apid=$(ps -axo pid=,ppid= | awk -v p="${lone#* }" '$2 == p { print $1 }')
    record() {  # <current-session-file>
      printf '{"version":1,"spawn_gen":"sg-t-omp","pid":%s,"task_session_file":"%s","current_session_file":"%s"}\n' \
        "$apid" "$home/task.jsonl" "$1" > "$home/state/t-omp.omp-session.json"
    }
    attributed() { fm_janitor_tmux_pane_attributed fmomp:fm-t-omp "${lone%% *}" "${lone#* }" sg-t-omp "$meta"; }
    ! attributed || exit 11
    record "$home/task.jsonl"
    attributed || exit 12
    fm_janitor_tmux_task_pane fmomp:fm-t-omp sg-t-omp "$meta" >/dev/null || exit 13
    record "$home/other.jsonl"
    ! attributed || exit 14
    ! fm_janitor_tmux_task_pane fmomp:fm-t-omp sg-t-omp "$meta" >/dev/null || exit 15
  ) || fail "OMP session attribution check failed at step $?"
  pass "tmux attribution of an OMP agent requires its active conversation to be the task session"
}

test_herdr_sigkill_escalation_requires_the_close_proof_again() {
  local home spid rc=0
  home=$(j_make_home herdr-escalate)
  # shellcheck disable=SC2016 # $1 expands in the child shell.
  spid=$(j_idle_shell "$home/shell.fifo" 'trap "" HUP; mkfifo "$1"; : > "$1.ready"; read -r _x <> "$1"' "$home/block.fifo")
  J_SHELL_PIDS+=("$spid")
  fm_test_wait_until --while-alive "$spid" -- test -e "$home/block.fifo.ready" || fail "shell did not block"
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
  sed -i.bak 's/"result":{"pane":{"pane_id":"p-2"}}/"result":{"pane":{"pane_id":"p-2","tab_id":"tab-1","workspace_id":"ws-1"}}/' "$home/hbin/herdr"
  # shellcheck disable=SC2329 # The sourced kill path invokes these overrides.
  (
    export PATH="$home/hbin:$PATH"
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    fm_backend_source herdr
    fm_backend_herdr_projection_focus_snapshot() { printf 'ws-0\ttab-0'; }
    fm_backend_herdr_projection_focus_restore() { :; }
    fm_backend_herdr_emptying_close_plan() { printf 'death %s' "$spid"; }
    proof() {
      [ ! -e "$home/proved" ] || { fm_janitor_shell_awaits_tty "$spid"; return; }
      : > "$home/proved"
    }
    FM_BACKEND_HERDR_DEATH_CLOSE_POLLS=2 FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
      fm_backend_herdr_kill_serialized fm p-2 proof
  ) >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "the serialized kill returns"
  assert_present "$home/proved" "close proof never ran"
  kill -0 "$spid" 2>/dev/null || fail "a shell that fails the close proof after SIGHUP must not be SIGKILLed"
  assert_absent "$home/hstate/closed" "the pane must not be closed"
  pass "Herdr SIGKILL escalation re-runs the close proof"
}

test_symlinked_exit_receipts_refuse_before_lifecycle_input() {
  local lab home pair wt name out rc
  lab="$TMP_ROOT/tmux-link"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home linked-receipt)
  pair=$(j_git_worktree "$home" p-ln b-ln)
  wt=${pair#*$'\t'}
  j_mk_task "$home" t-ln ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=${pair%%$'\t'*}" "worktree=$wt" "branch=b-ln" "window=fmln:fm-t-ln"
  j_spawn_tmux_claude "$home" t-ln "$wt" 0 0 fmln
  printf 'precious\n' > "$home/target"
  for name in control-exit:1 control-exit:0 janitor-exit:1; do
    ln -s "$home/target" "$home/state/t-ln.${name%:*}"
    rc=0
    out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION="${name#*:}" "$ROOT/bin/fm-control.sh" t-ln exit 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "a symlinked $name receipt must refuse: $out"
    assert_contains "$out" "is a symlink" "refused for the symlinked $name receipt"
    [ "$(cat "$home/target")" = precious ] || fail "the symlink target of $name was overwritten"
    assert_not_contains "$("$J_TMUX_SHIM/tmux" capture-pane -p -t fmln:fm-t-ln)" "/exit" "nothing typed for $name"
    rm "$home/state/t-ln.${name%:*}"
  done
  pass "a pre-existing symlinked exit receipt refuses before any lifecycle input"
}

test_fifo_ci_log_keeps_the_task_without_blocking() {
  local home pair proj wt db out
  home=$(j_make_home ci-fifo)
  db="$home/.no-mistakes/state.sqlite"
  mkdir -p "$home/.no-mistakes/logs"
  pair=$(j_git_worktree "$home" p-cf b-cf)
  proj=${pair%%$'\t'*} wt=${pair#*$'\t'}
  j_mk_task "$home" t-cf ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b-cf"
  j_seed_nm_sqlite "$db" "$proj" /other/wt b-cf running "$OLD" 0 "" NULL "https://github.com/acme/w/pull/1" \
    '[{"step":"ci","status":"completed","log_path":"logs/ci.fifo"}]'
  mkfifo "$home/.no-mistakes/logs/ci.fifo"
  out=$(nm_scan "$home") || fail "scan with a FIFO CI log failed: $out"
  j_expect_class "$out" t-cf janitor-keep "a FIFO CI log fails closed"
  assert_contains "$(j_row_detail "$out" t-cf)" "ci log_path" "kept for the unreadable CI log"
  pass "a FIFO CI log keeps the task instead of blocking the scan"
}

test_failed_window_inventory_yields_no_pane_pid() {
  local home out
  home=$(j_make_home inventory)
  mkdir "$home/tbin"
  cat > "$home/tbin/tmux" <<'SH'
#!/bin/sh
case "$1" in
  list-windows) printf '@1|fm-t-inv\n'; exit "${STUB_RC:-0}" ;;
  display-message) printf '4242\n' ;;
esac
SH
  chmod +x "$home/tbin/tmux"
  printf 'window=fm:fm-t-inv\n' > "$home/state/t-inv.meta"
  out=$(
    export PATH="$home/tbin:$PATH"
    # shellcheck source=bin/fm-session-janitor-lib.sh
    . "$ROOT/bin/fm-session-janitor-lib.sh"
    printf 'ok=%s\n' "$(fm_mp_pane_pid "$home/state/t-inv.meta")"
    printf 'failed=%s;\n' "$(STUB_RC=1 fm_mp_pane_pid "$home/state/t-inv.meta")"
  )
  assert_contains "$out" "ok=4242" "a successful inventory proves the pane pid"
  assert_contains "$out" "failed=;" "a failed inventory proves no pane pid"
  pass "a failed tmux window inventory is never parsed for a pane pid"
}

guards_cases=(
test_tmux_delivery_reproves_the_bound_pane_before_text_and_enter
test_omp_tmux_attribution_requires_the_active_task_session
test_herdr_sigkill_escalation_requires_the_close_proof_again
test_symlinked_exit_receipts_refuse_before_lifecycle_input
test_fifo_ci_log_keeps_the_task_without_blocking
test_failed_window_inventory_yields_no_pane_pid
test_status_writer_is_held_off_until_the_exit_is_delivered
test_sidecarless_sqlite_read_fails_closed_when_the_store_changes
test_replaced_tmux_pane_with_a_reused_id_refuses_delivery
test_status_appended_during_exit_preparation_refuses_before_input
test_dotted_task_id_is_released_through_its_pane_id
test_automatic_herdr_exit_requires_the_recorded_launch_incarnation
test_detached_scout_is_eligible_unless_a_run_owns_its_worktree
test_stopped_wal_database_is_read_and_unsafe_side_files_fail_closed
test_herdr_shell_blocked_in_a_builtin_read_stays_open
test_herdr_tty_shell_blocked_on_another_fd_stays_open
test_shell_tty_proof_fails_closed_on_incomplete_lsof
test_stage1_input_stays_on_the_bound_pane_after_a_late_split
test_stage1_refuses_a_replacement_session_with_another_launch_incarnation
test_herdr_tty_shell_running_a_script_stays_open
test_herdr_job_started_during_close_planning_vetoes_the_close
test_stage2_gate_refusal_and_lease_lock_contention
test_stage1_refuses_split_window_and_keeps_override_context
test_herdr_pane_closure_and_foreign_lease_isolation
test_herdr_pane_with_background_shell_job_stays_open
test_treehouse_get_pane_stays_open_while_a_plain_shell_pane_closes
test_ci_running_marker_or_step_keeps_both_stages
test_stale_receipt_and_grace_floor
test_locked_recheck_rejects_a_fresh_idle_turn
test_loading_janitor_preserves_lease_bookkeeping
)

fm_test_run_cases "${guards_cases[@]}" -- "$@"
