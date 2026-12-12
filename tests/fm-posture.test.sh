#!/usr/bin/env bash
# Behavior specification for bin/fm-posture.sh and bin/fm-posture-lib.sh:
# selectable home-level posture (supervisor | repair-slot | direct-dev),
# launch env override (FM_POSTURE), isolated mid-session conversation and
# PID+lstart overrides, leaked foreign-checkout FM_HOME isolation, and the
# 3-line authoritative posture header.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_POSTURE FM_SUPERVISOR FM_NON_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL FM_TASK_ID

TMP_ROOT=$(fm_test_tmproot fm-posture)
POSTURE_CLI="$ROOT/bin/fm-posture.sh"
POSTURE_LIB="$ROOT/bin/fm-posture-lib.sh"
fm_git_identity fmtest fmtest@example.invalid

make_checkout() {  # <dir> [with_state]
  local dir=$1 with_state=${2:-1}
  mkdir -p "$dir/bin" "$dir/config" "$dir/data"
  [ "$with_state" -eq 1 ] && mkdir -p "$dir/state"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
}

clean_posture_env() {
  env -u FM_HOME -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_POSTURE -u FM_SUPERVISOR -u FM_NON_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL \
    -u FM_TASK_ID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    -u PI_SESSION_ID -u PI_TERMINAL_OWNER_PID "$@"
}

test_home_level_policy_lifecycle_and_header() {
  local home="$TMP_ROOT/home-lifecycle" fresh="$TMP_ROOT/fresh-clone" dev="$TMP_ROOT/dev-co"
  local out rc

  make_checkout "$home" 1
  make_checkout "$fresh" 0
  make_checkout "$dev" 1
  : > "$dev/.fm-dev-checkout"

  # Default initialized home -> supervisor; fresh clone without state/ -> inert; .fm-dev-checkout -> inert.
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$home")
  expect_code 0 $? "get default initialized home"
  assert_equals "supervisor" "$out" "initialized home without config/home-posture defaults to supervisor"

  out=$(clean_posture_env "$POSTURE_CLI" get --root "$fresh")
  expect_code 0 $? "get uninitialized fresh clone"
  assert_equals "inert" "$out" "fresh clone without state/ defaults to inert"

  out=$(clean_posture_env "$POSTURE_CLI" get --root "$dev")
  expect_code 0 $? "get .fm-dev-checkout"
  assert_equals "inert" "$out" ".fm-dev-checkout without config/home-posture stays inert"

  # Set repair-slot, direct-dev, supervisor, and back to default.
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$home" >/dev/null
  expect_code 0 $? "set repair-slot"
  assert_equals "repair-slot" "$(cat "$home/config/home-posture")" "config/home-posture written as repair-slot"
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$home" --json)
  assert_contains "$out" '"posture":"repair-slot"' "json reports repair-slot"
  assert_contains "$out" '"source":"root-config"' "json reports root-config source"

  # 3-line header in repair-slot mode.
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  assert_equals "3" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "repair-slot header must be exactly 3 lines"
  assert_contains "$out" "FIRSTMATE POSTURE: repair-slot" "header line 1 names repair-slot"
  assert_contains "$out" "Non-supervisor" "header line 2 overrides supervisor role"
  assert_contains "$out" "isolated worktree" "header line 3 states repair-slot write confinement"

  clean_posture_env "$POSTURE_CLI" set direct-dev --root "$home" >/dev/null
  expect_code 0 $? "set direct-dev"
  assert_equals "direct-dev" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "get returns direct-dev"
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  assert_equals "3" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "direct-dev header must be exactly 3 lines"
  assert_contains "$out" "FIRSTMATE POSTURE: direct-dev" "header line 1 names direct-dev"
  assert_contains "$out" "Writing permitted" "header line 3 states writing permitted"

  # Invalid mode fails cleanly without corrupting config/home-posture.
  rc=0
  clean_posture_env "$POSTURE_CLI" set bogus-mode --root "$home" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "invalid mode exits 1"
  assert_equals "direct-dev" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "invalid set preserves prior config"

  # Supervisor and default emit 0 header lines.
  clean_posture_env "$POSTURE_CLI" set supervisor --root "$home" >/dev/null
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  [ -z "$out" ] || fail "supervisor posture must emit empty header, got: $out"

  clean_posture_env "$POSTURE_CLI" set default --root "$home" >/dev/null
  assert_absent "$home/config/home-posture" "set default removes config/home-posture"
  assert_equals "supervisor" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "default restores supervisor"

  # AGENTS.md role-selection preamble honors FIRSTMATE POSTURE headers.
  assert_contains "$(cat "$ROOT/AGENTS.md")" "FIRSTMATE POSTURE: repair-slot" "AGENTS.md defines repair-slot role selection"
  assert_contains "$(cat "$ROOT/AGENTS.md")" "FIRSTMATE POSTURE: direct-dev" "AGENTS.md defines direct-dev role selection"

  pass "fm-posture: home-level policy get/set/default and 3-line posture header"
}

test_leaked_foreign_fm_home_does_not_hijack_repair_checkout_or_linked_worktree() {
  local main_home="$TMP_ROOT/leaked-main" repair_home="$TMP_ROOT/fm-repair"
  local linked="$TMP_ROOT/linked-slot" decoupled="$TMP_ROOT/decoupled-non-git"
  local out

  make_checkout "$main_home" 1
  printf '99999\n' > "$main_home/state/.lock"
  make_checkout "$repair_home" 1
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repair_home" >/dev/null

  # Simulate Herdr leaking FM_HOME, FM_CONFIG_OVERRIDE, and FM_STATE_OVERRIDE from main_home.
  out=$(clean_posture_env \
    FM_HOME="$main_home" \
    FM_CONFIG_OVERRIDE="$main_home/config" \
    FM_STATE_OVERRIDE="$main_home/state" \
    "$POSTURE_CLI" get --root "$repair_home" --json)
  assert_contains "$out" '"posture":"repair-slot"' "repair checkout ignores leaked foreign git FM_HOME"
  assert_contains "$out" '"source":"root-config"' "repair checkout reports root-config"
  assert_contains "$out" "\"effective_home\":\"$(cd -P "$repair_home" && pwd -P)\"" "repair checkout isolates effective_home from leaked foreign FM_HOME"

  # Unmarked linked worktree with leaked foreign git FM_HOME stays inert (not hijacked into main_home).
  git -C "$repair_home" worktree add -q -b fm/slot-1 "$linked"
  out=$(clean_posture_env \
    FM_HOME="$main_home" \
    FM_CONFIG_OVERRIDE="$main_home/config" \
    FM_STATE_OVERRIDE="$main_home/state" \
    "$POSTURE_CLI" get --root "$linked")
  assert_equals "inert" "$out" "unmarked linked worktree must not adopt leaked foreign git FM_HOME"

  # Decoupled non-git operational home initialized via fm-init-home.sh still resolves supervisor.
  mkdir -p "$decoupled/state" "$decoupled/config"
  : > "$decoupled/.fm-primary-home"
  make_checkout "$TMP_ROOT/code-only" 0
  : > "$TMP_ROOT/code-only/.fm-dev-checkout"
  out=$(clean_posture_env \
    FM_ROOT_OVERRIDE="$TMP_ROOT/code-only" \
    FM_HOME="$decoupled" \
    "$POSTURE_CLI" get --root "$TMP_ROOT/code-only")
  assert_equals "supervisor" "$out" "decoupled non-git FM_HOME with .fm-primary-home still resolves supervisor"

  pass "fm-posture: leaked foreign-checkout FM_HOME never hijacks configured checkouts or linked worktrees"
}

test_env_and_midsession_overrides_isolate_sibling_sessions() {
  local home="$TMP_ROOT/session-iso" fake_bin="$TMP_ROOT/fake-bin"
  local out_a out_b pid_file

  make_checkout "$home" 1
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$home" >/dev/null
  mkdir -p "$fake_bin"
  ln -s /bin/bash "$fake_bin/claude"
  ln -s /bin/bash "$fake_bin/agy"
  ln -s /bin/bash "$fake_bin/omp"

  # 1. Launch env FM_POSTURE overrides root-config; FM_TASK_ID outranks FM_POSTURE.
  assert_equals "direct-dev" \
    "$(clean_posture_env FM_POSTURE=direct-dev "$POSTURE_CLI" get --root "$home")" \
    "FM_POSTURE=direct-dev overrides root-config repair-slot"
  assert_equals "supervisor" \
    "$(clean_posture_env FM_POSTURE=supervisor "$POSTURE_CLI" get --root "$home")" \
    "FM_POSTURE=supervisor overrides root-config repair-slot"
  assert_equals "inert" \
    "$(clean_posture_env FM_TASK_ID=ship-1 FM_POSTURE=direct-dev "$POSTURE_CLI" get --root "$home")" \
    "FM_TASK_ID worker always resolves inert"

  # 2. Conversation-scoped mid-session toggle (Claude session A vs sibling session B),
  # including overriding a launch-time FM_POSTURE=repair-slot in session A only.
  # shellcheck disable=SC2016
  out_a=$(clean_posture_env "$fake_bin/claude" -c '
    export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-A" FM_POSTURE="repair-slot"
    "$1" session direct-dev --root "$2" >/dev/null || exit 1
    "$1" get --root "$2"
    :
  ' _ "$POSTURE_CLI" "$home")
  assert_equals "direct-dev" "$out_a" "Claude session A mid-session override wins over launch FM_POSTURE"

  # Sibling Claude session B still sees repair-slot!
  # shellcheck disable=SC2016
  out_b=$(clean_posture_env "$fake_bin/claude" -c '
    export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-B"
    "$1" get --root "$2"
    :
  ' _ "$POSTURE_CLI" "$home")
  assert_equals "repair-slot" "$out_b" "Sibling Claude session B unaffected by session A override"

  # Hook payload --session-id resolution matches session A and leaves session B at repair-slot.
  assert_equals "direct-dev" \
    "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-A)" \
    "hook payload --session-id claude-sess-A resolves direct-dev"
  assert_equals "repair-slot" \
    "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-B)" \
    "hook payload --session-id claude-sess-B resolves repair-slot"

  # 3. PID + lstart mid-session toggle for agy (no session_id env var): concurrent sibling agy A vs agy B.
  local ready_fifo="$TMP_ROOT/agy-a.ready" release_fifo="$TMP_ROOT/agy-a.release" a_log="$TMP_ROOT/agy-a.out" agy_a_pid
  mkfifo "$ready_fifo" "$release_fifo"
  # shellcheck disable=SC2016
  clean_posture_env "$fake_bin/agy" -c '
    "$1" session direct-dev --root "$2" >/dev/null || exit 1
    mine=$("$1" get --root "$2")
    printf "ready\n" > "$3"
    IFS= read -r _ < "$4" || true
    "$1" session clear --root "$2" >/dev/null || exit 1
    after=$("$1" get --root "$2")
    printf "mine=%s after=%s\n" "$mine" "$after" > "$5"
    :
  ' _ "$POSTURE_CLI" "$home" "$ready_fifo" "$release_fifo" "$a_log" &
  agy_a_pid=$!
  IFS= read -r _ < "$ready_fifo"
  # Sibling agy process B runs concurrently from the parent shell while agy A is alive:
  # shellcheck disable=SC2016
  out_b=$(clean_posture_env "$fake_bin/agy" -c '"$1" get --root "$2"; :' _ "$POSTURE_CLI" "$home")
  printf 'go\n' > "$release_fifo"
  wait "$agy_a_pid"
  out_a=$(cat "$a_log")
  assert_equals "repair-slot" "$out_b" "concurrent sibling agy B stays repair-slot while agy A is direct-dev"
  assert_contains "$out_a" "mine=direct-dev after=repair-slot" "agy A sees direct-dev in subshells and restores repair-slot on clear"

  # Clear Claude session A and verify cleanup.
  # shellcheck disable=SC2016
  clean_posture_env "$fake_bin/claude" -c '
    export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-A"
    "$1" session clear --root "$2" >/dev/null
    :
  ' _ "$POSTURE_CLI" "$home"
  assert_equals "repair-slot" \
    "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-A)" \
    "session clear removes conversation override"

  # 4. Stale / mismatched lstart PID file is ignored and pruned on read (PID-reuse defense).
  mkdir -p "$home/state/posture-sessions"
  pid_file="$home/state/posture-sessions/pid-$$.env"
  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=Thu Jan  1 00:00:00 1970\n' "$$" > "$pid_file"
  # Source library directly and verify mismatched lstart does not match and prunes stale file.
  # shellcheck source=/dev/null
  . "$POSTURE_LIB"
  FM_RESOLVED_POSTURE=
  fm_resolve_posture "$home" "$home" "$home/state" ""
  assert_equals "repair-slot" "$FM_RESOLVED_POSTURE" "mismatched lstart PID override must be rejected"
  assert_absent "$pid_file" "mismatched lstart PID override file must be unlinked lazily"

  pass "fm-posture: env overrides, conversation overrides, and PID+lstart overrides isolate sibling sessions"
}

test_claude_agy_cursor_hooks_across_modes_and_session_bypasses() {
  local main_home="$TMP_ROOT/hooks-leaked-main" home="$TMP_ROOT/hooks-home" fake_bin="$TMP_ROOT/hooks-fake-bin"
  local out rc mode msg

  make_checkout "$main_home" 1
  printf '%s\n' "$$" > "$main_home/state/.lock"
  : > "$main_home/state/task-main.meta"

  make_checkout "$home" 1
  : > "$home/state/task1.meta"
  : > "$home/config/supervision-host-off"
  mkdir -p "$fake_bin"
  ln -s /bin/bash "$fake_bin/claude"
  ln -s /bin/bash "$fake_bin/agy"

  # 1. Non-supervisor modes (repair-slot and direct-dev) even with leaked foreign FM_HOME:
  for mode in repair-slot direct-dev; do
    clean_posture_env "$POSTURE_CLI" set "$mode" --root "$home" >/dev/null

    # Claude SessionStart (startup and resume) emits 3-line header, never lock-refused digest or nudge.
    out=$(printf '{"source":"startup","session_id":"c-1"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" FM_CONFIG_OVERRIDE="$main_home/config" \
        "$ROOT/bin/fm-sessionstart-run.sh")
    expect_code 0 $? "Claude SessionStart startup in $mode"
    assert_equals "3" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "Claude SessionStart in $mode emits 3 lines"
    assert_contains "$out" "FIRSTMATE POSTURE: $mode" "Claude SessionStart names $mode"
    assert_absent "$home/state/.lock" "SessionStart in $mode must not acquire state/.lock"
    assert_absent "$home/state/.session-start-complete" "SessionStart in $mode must not mark startup complete"

    out=$(printf '{"source":"resume","session_id":"c-1"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-sessionstart-run.sh")
    assert_contains "$out" "FIRSTMATE POSTURE: $mode" "Claude SessionStart resume in $mode keeps posture header"

    # Cursor duplicate payload on Claude SessionStart still stands down silently.
    out=$(printf '{"source":"startup","cursor_version":"2026.08.11","session_id":"cur-dup"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" "$ROOT/bin/fm-sessionstart-run.sh")
    [ -z "$out" ] || fail "Cursor duplicate payload on Claude SessionStart must stay silent, got: $out"

    # Cursor SessionStart wraps 3-line header in additional_context JSON.
    out=$(printf '{"session_id":"cur-1"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-sessionstart-cursor.sh" --source startup)
    msg=$(printf '%s' "$out" | jq -r '.additional_context')
    assert_contains "$msg" "FIRSTMATE POSTURE: $mode" "Cursor SessionStart additional_context carries $mode header"

    # agy SessionStart wraps 3-line header in injectSteps systemMessage JSON.
    out=$(printf '{"source":"startup"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-sessionstart-agy.sh")
    msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')
    assert_contains "$msg" "FIRSTMATE POSTURE: $mode" "agy SessionStart injectSteps carries $mode header"

    # Claude Stop guard, auto-arm, PreToolUse watcher-arm check, and direct fm-watch-arm.sh stand down.
    rc=0
    out=$(printf '{"stop_hook_active":false,"session_id":"c-1"}' \
      | clean_posture_env CLAUDECODE=1 FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
    expect_code 0 "$rc" "Claude Stop guard stands down in $mode"
    [ -z "$out" ] || fail "Claude Stop guard in $mode must be silent, got: $out"

    rc=0
    out=$(printf '{"stop_hook_active":false,"session_id":"c-1"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-claude-stop-autoarm.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "Claude Stop autoarm stands down in $mode"
    [ -z "$out" ] || fail "Claude Stop autoarm in $mode must be silent, got: $out"

    rc=0
    out=$(printf '{"tool_name":"Bash","tool_input":{"command":"bin/fm-watch-arm.sh &"},"session_id":"c-1"}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
        "$ROOT/bin/fm-arm-pretool-check.sh" --claude 2>&1) || rc=$?
    expect_code 0 "$rc" "PreToolUse arm check stands down in $mode"
    [ -z "$out" ] || fail "PreToolUse arm check in $mode must be silent, got: $out"

    rc=0
    out=$(clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$ROOT/bin/fm-watch-arm.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "fm-watch-arm.sh stands down cleanly in $mode"
    assert_contains "$out" "stood down" "fm-watch-arm.sh reports posture stand-down in $mode"
    assert_absent "$home/state/.watch.lock" "fm-watch-arm.sh must not touch .watch.lock in $mode"

    # agy Stop and PreToolUse stand down cleanly.
    rc=0
    out=$(printf '{"terminationReason":"NO_TOOL_CALL","executionNum":1}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-turnend-guard-agy.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "agy Stop hook stands down in $mode"
    assert_equals "{}" "$out" "agy Stop hook returns {} in $mode"

    rc=0
    out=$(printf '{"toolCall":{"args":{"command":"bin/fm-watch-arm.sh &"}}}' \
      | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
        "$ROOT/bin/fm-arm-pretool-check.sh" --agy 2>&1) || rc=$?
    expect_code 0 "$rc" "agy PreToolUse arm check stands down in $mode"
    [ -z "$out" ] || fail "agy PreToolUse arm check in $mode must be silent, got: $out"

    # Cursor Stop hook stands down cleanly.
    rc=0
    out=$(printf '{"session_id":"cur-1","loop_count":0}' \
      | clean_posture_env CURSOR_AGENT=1 FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" \
        "$ROOT/bin/fm-turnend-guard-cursor.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "Cursor Stop hook stands down in $mode"
    [ -z "$out" ] || fail "Cursor Stop hook in $mode must be silent, got: $out"
  done

  # 2. Supervisor mode + mid-session bypass isolation in Claude and agy:
  clean_posture_env "$POSTURE_CLI" set supervisor --root "$home" >/dev/null

  # In supervisor mode, PreToolUse arm check denies broken 'fm-watch-arm.sh &' and Stop blocks blind turn-end.
  rc=0
  out=$(printf '{"tool_name":"Bash","tool_input":{"command":"bin/fm-watch-arm.sh &"},"session_id":"sup-1"}' \
    | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$ROOT/bin/fm-arm-pretool-check.sh" --claude 2>&1) || rc=$?
  expect_code 2 "$rc" "PreToolUse arm check enforces in supervisor mode"

  # Claude session A sets mid-session bypass to repair-slot; session A Stop stands down while sibling B blocks!
  # shellcheck disable=SC2016
  clean_posture_env "$fake_bin/claude" -c '
    export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-bypass-A"
    "$1" session repair-slot --root "$2" >/dev/null
    :
  ' _ "$POSTURE_CLI" "$home"

  rc=0
  out=$(printf '{"stop_hook_active":false,"session_id":"claude-bypass-A"}' \
    | clean_posture_env CLAUDECODE=1 FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=50 FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$ROOT/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
  expect_code 0 "$rc" "Claude session A with mid-session repair-slot bypass stands down on Stop"
  [ -z "$out" ] || fail "Claude session A Stop bypass must be silent, got: $out"

  rc=0
  out=$(printf '{"stop_hook_active":false,"session_id":"claude-sup-B"}' \
    | clean_posture_env CLAUDECODE=1 FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=50 FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
      "$ROOT/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
  expect_code 2 "$rc" "Sibling Claude session B on supervisor home still blocks blind Stop"
  assert_contains "$out" "TURN WOULD END BLIND" "Sibling Claude session B gets blind turn-end block"

  # agy mid-session PID+lstart bypass on supervisor home: agy A stands down on Stop while sibling agy B enforces!
  # shellcheck disable=SC2016
  out=$(clean_posture_env "$fake_bin/agy" -c '
    export FM_ROOT_OVERRIDE="$2" FM_HOME="$2"
    printf "%s\n" "$$" > "$2/state/.lock"
    "$1" session direct-dev --root "$2" >/dev/null || exit 1
    stop_out=$(printf "{\"terminationReason\":\"NO_TOOL_CALL\",\"executionNum\":1}" | "$3/bin/fm-turnend-guard-agy.sh")
    printf "agy_a_stop=%s\n" "$stop_out"
    "$1" session clear --root "$2" >/dev/null || exit 1
    :
  ' _ "$POSTURE_CLI" "$home" "$ROOT")
  assert_contains "$out" "agy_a_stop={}" "agy mid-session direct-dev override stands down Stop hook"
  rm -f "$home/state/.lock"

  pass "Claude, agy, and Cursor SessionStart/Stop/watcher-arm hooks honor all postures and isolated session bypasses"
}

test_omp_and_pi_extensions_across_modes_and_midsession_bypasses() {
  local main_home="$TMP_ROOT/omp-leaked-main" repo="$TMP_ROOT/omp-repo" out rc

  make_checkout "$main_home" 1
  printf '%s\n' "$$" > "$main_home/state/.lock"

  # Copy the real repo checkout files needed to load .omp and .pi extensions in-place.
  make_checkout "$repo" 1
  rmdir "$repo/bin"
  ln -s "$ROOT/bin" "$repo/bin"
  ln -s "$ROOT/docs" "$repo/docs"
  : > "$repo/state/task1.meta"
  : > "$repo/config/supervision-host-off"
  cp -RL "$ROOT/.omp" "$repo/.omp"
  cp -RL "$ROOT/.pi" "$repo/.pi"
  mkdir -p "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox"
  printf '{"type":"module"}\n' > "$repo/package.json"
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}\n' \
    > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent { render() { return []; } invalidate() {} }
JS
  printf '{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}\n' \
    > "$repo/node_modules/@earendil-works/pi-tui/package.json"
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box { addChild() {} clear() {} setBgFn() {} }
export class Container {}
export class Text {}
JS
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' \
    > "$repo/node_modules/typebox/package.json"
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = { Object(properties) { return { type: "object", properties, additionalProperties: false }; } };
JS

  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repo" >/dev/null

  rc=0
  out=$(clean_posture_env \
    NODE_NO_WARNINGS=1 \
    FM_HOME="$main_home" \
    FM_CONFIG_OVERRIDE="$main_home/config" \
    PI_SESSION_ID="omp-conv-1" \
    REPO="$repo" \
    POSTURE_CLI="$repo/bin/fm-posture.sh" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

process.env.PI_TERMINAL_OWNER_PID = String(process.pid);
const repo = process.env.REPO;
const handlers = new Map();
const tools = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, [...(handlers.get(event) ?? []), handler]);
  },
  registerCommand() {},
  registerTool(tool) {
    tools.set(tool.name, tool);
  },
  sendMessage() {},
  sendUserMessage: async () => {},
  events: { on() {}, emit() {} },
};

const guardMod = await import(pathToFileURL(`${repo}/.omp/extensions/fm-primary-turnend-guard.ts`).href);
const watchMod = await import(pathToFileURL(`${repo}/.omp/extensions/fm-primary-omp-watch.ts`).href);
guardMod.default(pi);
watchMod.default(pi);

const ctx = {
  model: { provider: "google", id: "gemini-4-carbon" },
  sessionManager: { getSessionId: () => "omp-conv-1", getSessionFile: () => `${repo}/sess.jsonl` },
};

// 1. In repair-slot mode (despite leaked FM_HOME pointing at main_home):
for (const h of handlers.get("session_start") ?? []) await h({ type: "session_start" }, ctx);
let injected = "";
for (const h of handlers.get("before_agent_start") ?? []) {
  const res = await h({ type: "before_agent_start" }, ctx);
  if (res?.message?.content) injected = String(res.message.content);
}
if (!injected.includes("FIRSTMATE POSTURE: repair-slot")) {
  throw new Error(`expected 3-line repair-slot posture header in omp, got: ${injected}`);
}
if (injected.includes("READ-ONLY SESSION")) {
  throw new Error(`leaked foreign FM_HOME hijacked omp into read-only banner: ${injected}`);
}
if (existsSync(`${repo}/state/.omp-watch-extension-loaded`) || existsSync(`${repo}/state/.omp-turnend-extension-loaded`)) {
  throw new Error("omp wrote supervisor extension markers in repair-slot mode");
}
if (existsSync(`${repo}/state/.lock`)) {
  throw new Error("omp acquired state/.lock in repair-slot mode");
}

// PreToolUse tool_call and session_stop stand down in repair-slot mode:
for (const h of handlers.get("tool_call") ?? []) {
  const res = await h({ type: "tool_call", toolName: "bash", input: { command: "bin/fm-watch-arm.sh &" } }, ctx);
  if (res?.block) throw new Error(`omp tool_call blocked in repair-slot mode: ${JSON.stringify(res)}`);
}
for (const h of handlers.get("session_stop") ?? []) {
  const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
  if (res?.continue) throw new Error(`omp session_stop blocked in repair-slot mode: ${JSON.stringify(res)}`);
}
const armTool = tools.get("fm_watch_arm_omp");
if (armTool) {
  const armRes = await armTool.execute("tc-1", {});
  const txt = armRes?.content?.[0]?.text ?? "";
  if (!txt.includes("stood down")) throw new Error(`fm_watch_arm_omp did not stand down in repair-slot: ${txt}`);
}

// 2. Mid-session toggle to supervisor WITHOUT reloading extensions:
const setSup = spawnSync(process.env.POSTURE_CLI, ["session", "supervisor", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
if (setSup.status !== 0) throw new Error(`session supervisor failed: ${setSup.stderr}`);

let blockedTool = false;
for (const h of handlers.get("tool_call") ?? []) {
  const res = await h({ type: "tool_call", toolName: "bash", input: { command: "bin/fm-watch-arm.sh &" } }, ctx);
  if (res?.block) blockedTool = true;
}
if (!blockedTool) throw new Error("mid-session toggle to supervisor did not re-enable omp tool_call seatbelt");

let blockedStop = false;
for (const h of handlers.get("session_stop") ?? []) {
  const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
  if (res?.continue && String(res.additionalContext).includes("TURN WOULD END BLIND")) blockedStop = true;
}
if (!blockedStop) throw new Error("mid-session toggle to supervisor did not re-enable omp session_stop turn-end guard");

// 3. Mid-session toggle to direct-dev stands everything back down immediately:
const setDev = spawnSync(process.env.POSTURE_CLI, ["session", "direct-dev", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
if (setDev.status !== 0) throw new Error(`session direct-dev failed: ${setDev.stderr}`);

for (const h of handlers.get("session_stop") ?? []) {
  const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
  if (res?.continue) throw new Error("mid-session toggle to direct-dev still blocked omp session_stop");
}
process.exit(0);
JS
  ) || rc=$?
  expect_code 0 "$rc" "omp extensions across repair-slot, supervisor, and direct-dev mid-session toggles: $out"

  # 4. Pi extensions (fm-primary-turnend-guard.ts + fm-primary-pi-watch.ts) in direct-dev mode:
  clean_posture_env "$POSTURE_CLI" set direct-dev --root "$repo" >/dev/null
  rm -rf "$repo/state/posture-sessions" "$repo/state/.omp-"* "$repo/state/.pi-"*
  rc=0
  out=$(clean_posture_env \
    NODE_NO_WARNINGS=1 \
    FM_HOME="$main_home" \
    REPO="$repo" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";

const repo = process.env.REPO;
const handlers = new Map();
const followUps = [];
const pi = {
  on(event, handler) {
    handlers.set(event, [...(handlers.get(event) ?? []), handler]);
  },
  registerCommand() {},
  registerTool() {},
  sendMessage() {},
  sendUserMessage: async (msg) => { followUps.push(msg); },
  events: { on() {}, emit() {} },
};

const guardMod = await import(pathToFileURL(`${repo}/.pi/extensions/fm-primary-turnend-guard.ts`).href);
const watchMod = await import(pathToFileURL(`${repo}/.pi/extensions/fm-primary-pi-watch.ts`).href);
guardMod.default(pi);
watchMod.default(pi);

const ctx = { sessionManager: { getSessionId: () => "pi-conv-1" } };
for (const h of handlers.get("session_start") ?? []) await h({ type: "session_start", reason: "startup" }, ctx);
let injected = "";
for (const h of handlers.get("before_agent_start") ?? []) {
  const res = await h({ type: "before_agent_start", prompt: "hi" }, ctx);
  if (res?.message?.content) injected = String(res.message.content);
}
if (!injected.includes("FIRSTMATE POSTURE: direct-dev")) {
  throw new Error(`expected direct-dev posture header in Pi, got: ${injected}`);
}
for (const h of handlers.get("agent_settled") ?? []) await h({ type: "agent_settled" }, ctx);
if (followUps.length !== 0) {
  throw new Error(`Pi agent_settled emitted blind follow-up in direct-dev mode: ${followUps.join("\n")}`);
}
if (existsSync(`${repo}/state/.pi-watch-extension-loaded`) || existsSync(`${repo}/state/.pi-turnend-extension-loaded`)) {
  throw new Error("Pi wrote supervisor extension markers in direct-dev mode");
}
process.exit(0);
JS
  ) || rc=$?
  expect_code 0 "$rc" "Pi extensions in direct-dev mode: $out"

  pass "omp and Pi extensions inject 3-line posture header, stand down watchers/Stop guards, and switch live on mid-session overrides"
}

test_malformed_inputs_tz_and_shell_ts_parity() {
  local repo="$TMP_ROOT/parity-home" out rc shell_json ts_json
  make_checkout "$repo" 1
  ln -sf "$ROOT/bin/fm-session-start.sh" "$repo/bin/fm-session-start.sh"

  parity_check() {
    local label=$1 sid=${2:-} extra_env=${3:-}
    if [ -n "$extra_env" ]; then
      shell_json=$(clean_posture_env env "$extra_env" "$POSTURE_CLI" get --json --root "$repo" ${sid:+--session-id "$sid"})
      ts_json=$(clean_posture_env env "$extra_env" node --experimental-strip-types - "$ROOT" "$repo" "$sid" <<'JS'
import { pathToFileURL } from "node:url";
const [root, repo, sid] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
const r = mod.resolveFirstmatePosture(repo, process.env.FM_HOME || repo, process.env.FM_STATE_OVERRIDE, sid || undefined);
console.log(JSON.stringify({ posture: r.posture, source: r.source, effective_home: r.effectiveHome }));
JS
      )
    else
      shell_json=$(clean_posture_env "$POSTURE_CLI" get --json --root "$repo" ${sid:+--session-id "$sid"})
      ts_json=$(clean_posture_env node --experimental-strip-types - "$ROOT" "$repo" "$sid" <<'JS'
import { pathToFileURL } from "node:url";
const [root, repo, sid] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
const r = mod.resolveFirstmatePosture(repo, process.env.FM_HOME || repo, process.env.FM_STATE_OVERRIDE, sid || undefined);
console.log(JSON.stringify({ posture: r.posture, source: r.source, effective_home: r.effectiveHome }));
JS
      )
    fi
    local py_rc=0
    python3 - "$label" "$shell_json" "$ts_json" <<'PY' || py_rc=$?
import json, sys
label, sj, tj = sys.argv[1:4]
s = json.loads(sj)
t = json.loads(tj)
for k in ("posture", "source", "effective_home"):
    assert s[k] == t[k], f"{label}: shell {k}={s[k]!r} != ts {k}={t[k]!r}"
PY
    expect_code 0 "$py_rc" "$label shell-vs-TS parity"
  }

  # 1. Default supervisor parity.
  parity_check "default-supervisor"

  # 2. Corrupt config/home-posture token fails safe to inert (invalid-config), never supervisor.
  printf 'typo-unknown-mode\n' > "$repo/config/home-posture"
  parity_check "invalid-config-token"
  assert_contains "$shell_json" '"posture":"inert"' "invalid config token resolves inert"
  assert_contains "$shell_json" '"source":"invalid-config"' "invalid config token reports invalid-config"
  out=$(clean_posture_env FM_ROOT_OVERRIDE="$repo" FM_HOME="$repo" "$ROOT/bin/fm-sessionstart-run.sh" <<< '{"source":"startup"}')
  assert_equals "" "$out" "invalid config token stands down SessionStart without hijacking into supervisor"

  # 3. Symlinked config/home-posture fails safe to inert (invalid-config).
  printf 'direct-dev\n' > "$TMP_ROOT/outside-posture"
  ln -sf "$TMP_ROOT/outside-posture" "$repo/config/home-posture"
  parity_check "symlink-config"
  assert_contains "$shell_json" '"posture":"inert"' "symlinked config resolves inert"
  assert_contains "$shell_json" '"source":"invalid-config"' "symlinked config reports invalid-config"
  rm -f "$repo/config/home-posture"

  # 4. Invalid FM_POSTURE fails safe to inert (invalid-env) across both resolvers.
  parity_check "invalid-env" "" "FM_POSTURE=not-a-posture"
  assert_contains "$shell_json" '"posture":"inert"' "invalid FM_POSTURE resolves inert"
  assert_contains "$shell_json" '"source":"invalid-env"' "invalid FM_POSTURE reports invalid-env"

  # 5. Session override beats FM_POSTURE and survives TZ changes + nested subshells (TZ=UTC lstart + 16-hop walk).
  clean_posture_env TZ=America/New_York "$POSTURE_CLI" session direct-dev --root "$repo" --pid "$$" --session-id "conv-tz-1" >/dev/null
  parity_check "session-beats-env-across-tz" "conv-tz-1" "FM_POSTURE=repair-slot"
  assert_contains "$shell_json" '"posture":"direct-dev"' "session override beats FM_POSTURE"
  out=$( ( clean_posture_env TZ=Asia/Tokyo "$POSTURE_CLI" get --root "$repo" ) )
  assert_equals "direct-dev" "$out" "PID lstart check survives TZ change and multi-hop nested subshells"
  parity_check "pid-only-across-tz-and-hops" "" "TZ=Asia/Tokyo"
  assert_contains "$shell_json" '"posture":"direct-dev"' "PID override parity holds across shell and TS resolvers"
  clean_posture_env "$POSTURE_CLI" session clear --root "$repo" --pid "$$" --session-id "conv-tz-1" >/dev/null

  # 6. Malformed JSON on hook stdin fails safe without blocking or crashing.
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repo" >/dev/null
  rc=0
  out=$(clean_posture_env FM_ROOT_OVERRIDE="$repo" FM_HOME="$repo" "$ROOT/bin/fm-turnend-guard.sh" <<< '{malformed json') || rc=$?
  expect_code 0 "$rc" "turnend-guard stands down cleanly on malformed hook JSON in repair-slot"
  assert_equals "" "$out" "turnend-guard emits empty output on malformed hook JSON in repair-slot"

  pass "malformed inputs, symlinks, TZ changes, and shell-vs-TS resolver parity hold"
}

fm_test_run_cases \
  test_home_level_policy_lifecycle_and_header \
  test_leaked_foreign_fm_home_does_not_hijack_repair_checkout_or_linked_worktree \
  test_env_and_midsession_overrides_isolate_sibling_sessions \
  test_claude_agy_cursor_hooks_across_modes_and_session_bypasses \
  test_omp_and_pi_extensions_across_modes_and_midsession_bypasses \
  test_malformed_inputs_tz_and_shell_ts_parity \
  -- "$@"
