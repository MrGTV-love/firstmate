#!/usr/bin/env bash
# Behavior specification for bin/fm-posture.sh and bin/fm-posture-lib.sh.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-posture-lib.sh
. "$ROOT/bin/fm-posture-lib.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_POSTURE FM_SUPERVISOR FM_NON_SUPERVISOR CLAUDE_BG_SESSION_CREDENTIAL FM_TASK_ID
TMP_ROOT=$(fm_test_tmproot fm-posture)
POSTURE_CLI="$ROOT/bin/fm-posture.sh"; POSTURE_LIB="$ROOT/bin/fm-posture-lib.sh"
fm_git_identity fmtest fmtest@example.invalid

make_checkout() {  # <dir> [with_state]
  local dir=$1 with_state=${2:-1}
  mkdir -p "$dir/bin" "$dir/config" "$dir/data"
  [ "$with_state" -eq 1 ] && mkdir -p "$dir/state"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
}

setup_mock_pi_node_modules() {  # <dir>
  local dir=$1
  mkdir -p "$dir/node_modules/@earendil-works/pi-coding-agent" "$dir/node_modules/@earendil-works/pi-tui" "$dir/node_modules/typebox"
  printf '{"type":"module"}\n' > "$dir/package.json"
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}\n' > "$dir/node_modules/@earendil-works/pi-coding-agent/package.json"
  printf 'export function getMarkdownTheme() { return {}; }\nexport class UserMessageComponent { render() { return []; } invalidate() {} }\n' > "$dir/node_modules/@earendil-works/pi-coding-agent/index.js"
  printf '{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}\n' > "$dir/node_modules/@earendil-works/pi-tui/package.json"
  printf 'export class Box { addChild() {} clear() {} setBgFn() {} }\nexport class Container {}\nexport class Text {}\n' > "$dir/node_modules/@earendil-works/pi-tui/index.js"
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' > "$dir/node_modules/typebox/package.json"
  printf 'export const Type = { Object(p) { return { type: "object", properties: p, additionalProperties: false }; } };\n' > "$dir/node_modules/typebox/index.js"
}

clean_posture_env() {
  env -u FM_HOME -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_POSTURE -u FM_SUPERVISOR -u FM_NON_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL \
    -u FM_TASK_ID -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    -u PI_SESSION_ID -u PI_TERMINAL_OWNER_PID "$@"
}

test_home_level_policy_lifecycle_and_header() {
  local home="$TMP_ROOT/home-lifecycle" fresh="$TMP_ROOT/fresh-clone" dev="$TMP_ROOT/dev-co" out rc
  make_checkout "$home" 1; make_checkout "$fresh" 0; make_checkout "$dev" 1; : > "$dev/.fm-dev-checkout"
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$home")
  expect_code 0 $? "get default initialized home"
  assert_equals "supervisor" "$out" "initialized home without config/home-posture defaults to supervisor"
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$fresh")
  expect_code 0 $? "get uninitialized fresh clone"
  assert_equals "inert" "$out" "fresh clone without state/ defaults to inert"
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$dev")
  expect_code 0 $? "get .fm-dev-checkout"
  assert_equals "inert" "$out" ".fm-dev-checkout without config/home-posture stays inert"
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$home" >/dev/null
  expect_code 0 $? "set repair-slot"
  assert_equals "repair-slot" "$(cat "$home/config/home-posture")" "config/home-posture written as repair-slot"
  out=$(clean_posture_env "$POSTURE_CLI" get --root "$home" --json)
  assert_contains "$out" '"posture":"repair-slot"' "json reports repair-slot"
  assert_contains "$out" '"source":"root-config"' "json reports root-config source"
  local home_canon expected_repair_hdr expected_dev_hdr
  home_canon=$(cd -P "$home" && pwd -P)
  expected_repair_hdr=$(printf '%s\n%s\n%s' \
    "FIRSTMATE POSTURE: repair-slot (home=$home_canon, source=root-config)" \
    "Role: Direct engineering session - NO Firstmate fleet supervision. Do NOT acquire fleet locks, drain wakes, arm watchers, or address the user as captain." \
    "Writes: Main-checkout tracked files are read-only; make code edits in an isolated worktree off origin/main (data/, state/, config/ stay writable). Switch session: bin/fm-posture.sh session <direct-dev|supervisor|clear>.")
  expected_dev_hdr=$(printf '%s\n%s\n%s' \
    "FIRSTMATE POSTURE: direct-dev (home=$home_canon, source=root-config)" \
    "Role: Direct engineering session - NO Firstmate fleet supervision. Do NOT acquire fleet locks, drain wakes, arm watchers, or address the user as captain." \
    "Writes: Writing and committing directly in this checkout are permitted. Switch session: bin/fm-posture.sh session <repair-slot|supervisor|clear>.")
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  assert_equals "$expected_repair_hdr" "$out" "repair-slot header matches exact adopted 3-line oracle"
  clean_posture_env "$POSTURE_CLI" set direct-dev --root "$home" >/dev/null
  expect_code 0 $? "set direct-dev"
  assert_equals "direct-dev" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "get returns direct-dev"
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  assert_equals "$expected_dev_hdr" "$out" "direct-dev header matches exact adopted 3-line oracle"
  rc=0; clean_posture_env "$POSTURE_CLI" set bogus-mode --root "$home" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "invalid mode exits 2"
  assert_equals "direct-dev" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "invalid set preserves prior config"
  rm -f "$home/config/home-posture"; printf 'repair-slot\n' > "$TMP_ROOT/sym-target-posture"
  ln -s "$TMP_ROOT/sym-target-posture" "$home/config/home-posture"
  rc=0; clean_posture_env "$POSTURE_CLI" set direct-dev --root "$home" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "set <mode> on symlinked config/home-posture exits 2"
  [ -L "$home/config/home-posture" ] || fail "set <mode> replaced symlinked config/home-posture"
  assert_equals "repair-slot" "$(cat "$TMP_ROOT/sym-target-posture")" "symlink target untouched after set <mode>"
  rc=0; clean_posture_env "$POSTURE_CLI" set default --root "$home" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "set default on symlinked config/home-posture exits 2"
  [ -L "$home/config/home-posture" ] || fail "set default removed symlinked config/home-posture"
  rm -f "$home/config/home-posture"
  clean_posture_env "$POSTURE_CLI" set supervisor --root "$home" >/dev/null
  out=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
  [ -z "$out" ] || fail "supervisor posture must emit empty header, got: $out"
  clean_posture_env "$POSTURE_CLI" set default --root "$home" >/dev/null
  assert_absent "$home/config/home-posture" "set default removes config/home-posture"
  assert_equals "supervisor" "$(clean_posture_env "$POSTURE_CLI" get --root "$home")" "default restores supervisor"
  assert_contains "$(cat "$ROOT/AGENTS.md")" "FIRSTMATE POSTURE: repair-slot" "AGENTS.md defines repair-slot role selection"
  assert_contains "$(cat "$ROOT/AGENTS.md")" "FIRSTMATE POSTURE: direct-dev" "AGENTS.md defines direct-dev role selection"
  pass "fm-posture: home-level policy get/set/default and 3-line posture header"
}

test_leaked_foreign_fm_home_does_not_hijack_repair_checkout_or_linked_worktree() {
  local main_home="$TMP_ROOT/leaked-main" sm_git="$TMP_ROOT/leaked-sm-git" repair_home="$TMP_ROOT/fm-repair"
  local linked="$TMP_ROOT/linked-slot" decoupled="$TMP_ROOT/decoupled-non-git" decoupled_sm="$TMP_ROOT/decoupled-sm" out
  make_checkout "$main_home" 1; printf '99999\n' > "$main_home/state/.lock"
  make_checkout "$sm_git" 1; printf 'sm-1\n' > "$sm_git/.fm-secondmate-home"
  make_checkout "$repair_home" 1
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repair_home" >/dev/null
  git -C "$repair_home" worktree add -q -b fm/slot-1 "$linked"
  for foreign in "$main_home" "$sm_git"; do
    out=$(clean_posture_env FM_HOME="$foreign" FM_CONFIG_OVERRIDE="$foreign/config" FM_STATE_OVERRIDE="$foreign/state" "$POSTURE_CLI" get --root "$repair_home" --json)
    assert_contains "$out" '"posture":"repair-slot"' "repair checkout ignores leaked foreign git FM_HOME ($foreign)"
    assert_contains "$out" "\"effective_home\":\"$(cd -P "$repair_home" && pwd -P)\"" "repair checkout isolates effective_home ($foreign)"
    out=$(clean_posture_env FM_HOME="$foreign" FM_CONFIG_OVERRIDE="$foreign/config" FM_STATE_OVERRIDE="$foreign/state" "$POSTURE_CLI" get --root "$linked" --json)
    assert_contains "$out" '"posture":"inert"' "linked worktree ignores leaked foreign git FM_HOME ($foreign)"
    assert_contains "$out" "\"effective_home\":\"$(cd -P "$linked" && pwd -P)\"" "linked worktree isolates effective_home ($foreign)"
  done
  out=$(clean_posture_env FM_HOME="$sm_git" node --experimental-strip-types - "$ROOT" "$repair_home" "$linked" <<'JS'
import { pathToFileURL } from "node:url";
const [root, repair, wt] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
const r1 = mod.resolveFirstmatePosture(repair, process.env.FM_HOME);
const r2 = mod.resolveFirstmatePosture(wt, process.env.FM_HOME);
console.log(JSON.stringify({ p1: r1.posture, h1: r1.effectiveHome, p2: r2.posture, h2: r2.effectiveHome }));
JS
  )
  assert_contains "$out" '"p1":"repair-slot"' "TS repair checkout ignores foreign secondmate git FM_HOME"
  assert_contains "$out" '"p2":"inert"' "TS linked worktree ignores foreign secondmate git FM_HOME"
  mkdir -p "$decoupled/state" "$decoupled/config" "$decoupled_sm/state" "$decoupled_sm/config"
  : > "$decoupled/.fm-primary-home"; printf 'sm-2\n' > "$decoupled_sm/.fm-secondmate-home"
  make_checkout "$TMP_ROOT/code-only" 0; : > "$TMP_ROOT/code-only/.fm-dev-checkout"
  assert_equals "supervisor" "$(clean_posture_env FM_ROOT_OVERRIDE="$TMP_ROOT/code-only" FM_HOME="$decoupled" "$POSTURE_CLI" get --root "$TMP_ROOT/code-only")" "decoupled non-git primary home resolves supervisor"
  assert_equals "supervisor" "$(clean_posture_env FM_ROOT_OVERRIDE="$TMP_ROOT/code-only" FM_HOME="$decoupled_sm" "$POSTURE_CLI" get --root "$TMP_ROOT/code-only")" "decoupled non-git secondmate home resolves supervisor"
  pass "fm-posture: leaked foreign-checkout FM_HOME never hijacks configured checkouts or linked worktrees"
}
test_env_and_midsession_overrides_isolate_sibling_sessions() {
  local home="$TMP_ROOT/session-iso" fake_bin="$TMP_ROOT/fake-bin" out_a out_b pid_file
  make_checkout "$home" 1; clean_posture_env "$POSTURE_CLI" set repair-slot --root "$home" >/dev/null
  mkdir -p "$fake_bin" "$TMP_ROOT/pi"; ln -s /bin/bash "$fake_bin/claude"; ln -s /bin/bash "$fake_bin/agy"; ln -s /bin/bash "$fake_bin/omp"; ln -s /bin/bash "$fake_bin/pi"
  assert_equals "direct-dev" "$(clean_posture_env FM_POSTURE=direct-dev "$POSTURE_CLI" get --root "$home")" "FM_POSTURE=direct-dev overrides root-config repair-slot"
  assert_equals "supervisor" "$(clean_posture_env FM_POSTURE=supervisor "$POSTURE_CLI" get --root "$home")" "FM_POSTURE=supervisor overrides root-config repair-slot"
  assert_equals "inert" "$(clean_posture_env FM_TASK_ID=ship-1 FM_POSTURE=direct-dev "$POSTURE_CLI" get --root "$home")" "FM_TASK_ID worker always resolves inert"

  # shellcheck disable=SC2016
  out_a=$(clean_posture_env "$fake_bin/claude" -c 'export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-A" FM_POSTURE="repair-slot"; "$1" session direct-dev --root "$2" >/dev/null && "$1" get --root "$2"; :' _ "$POSTURE_CLI" "$home")
  assert_equals "direct-dev" "$out_a" "Claude session A mid-session override wins over launch FM_POSTURE"
  # shellcheck disable=SC2016
  out_b=$(clean_posture_env "$fake_bin/claude" -c 'export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-B"; "$1" get --root "$2"; :' _ "$POSTURE_CLI" "$home")
  assert_equals "repair-slot" "$out_b" "Sibling Claude session B unaffected by session A override"
  assert_equals "direct-dev" "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-A)" "hook payload --session-id claude-sess-A resolves direct-dev"
  assert_equals "repair-slot" "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-B)" "hook payload --session-id claude-sess-B resolves repair-slot"
  local ready_fifo="$TMP_ROOT/agy-a.ready" release_fifo="$TMP_ROOT/agy-a.release" a_log="$TMP_ROOT/agy-a.out" agy_a_pid
  mkfifo "$ready_fifo" "$release_fifo"
  # shellcheck disable=SC2016
  clean_posture_env "$fake_bin/agy" -c '"$1" session direct-dev --root "$2" >/dev/null || exit 1; mine=$("$1" get --root "$2"); printf "ready\n" > "$3"; IFS= read -r _ < "$4" || true; "$1" session clear --root "$2" >/dev/null || exit 1; after=$("$1" get --root "$2"); printf "mine=%s after=%s\n" "$mine" "$after" > "$5"; :' _ "$POSTURE_CLI" "$home" "$ready_fifo" "$release_fifo" "$a_log" &
  agy_a_pid=$!; IFS= read -r _ < "$ready_fifo"
  # shellcheck disable=SC2016
  out_b=$(clean_posture_env "$fake_bin/agy" -c '"$1" get --root "$2"; :' _ "$POSTURE_CLI" "$home")
  printf 'go\n' > "$release_fifo"; wait "$agy_a_pid"; out_a=$(cat "$a_log")
  assert_equals "repair-slot" "$out_b" "concurrent sibling agy B stays repair-slot while agy A is direct-dev"
  assert_contains "$out_a" "mine=direct-dev after=repair-slot" "agy A sees direct-dev in subshells and restores repair-slot on clear"
  # shellcheck disable=SC2016
  clean_posture_env "$fake_bin/claude" -c 'export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-sess-A"; "$1" session clear --root "$2" >/dev/null; :' _ "$POSTURE_CLI" "$home"
  assert_equals "repair-slot" "$(clean_posture_env "$POSTURE_CLI" get --root "$home" --session-id claude-sess-A)" "session clear removes conversation override"
  mkdir -p "$home/state/posture-sessions"; pid_file="$home/state/posture-sessions/pid-$$.env"
  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=Thu Jan  1 00:00:00 1970\n' "$$" > "$pid_file"
  # shellcheck source=/dev/null
  . "$POSTURE_LIB"; FM_RESOLVED_POSTURE=; fm_resolve_posture "$home" "$home" "$home/state" ""
  assert_equals "repair-slot" "$FM_RESOLVED_POSTURE" "mismatched lstart PID override must be rejected"
  assert_absent "$pid_file" "mismatched lstart PID override file must be unlinked lazily"

  # 5. Nested independent harness boundary via space-containing npm package and binary paths:
  local pi_pkg_cli="$TMP_ROOT/My Tools/node_modules/@earendil-works/pi-coding-agent/dist/cli.mjs" claude_space_bin="$TMP_ROOT/My Claude Bin/claude"
  mkdir -p "$(dirname "$pi_pkg_cli")" "$(dirname "$claude_space_bin")"; ln -s /bin/bash "$claude_space_bin"; : > "$home/state/task-nested.meta"
  rmdir "$home/bin"; ln -s "$ROOT/bin" "$home/bin"; cp -RL "$ROOT/.pi" "$home/.pi"; setup_mock_pi_node_modules "$home"
  cat > "$pi_pkg_cli" <<'JS'
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const [mode, root, home, cli, claudeBin] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${home}/.pi/extensions/lib/fm-operational-input.ts`).href);
if (mode === "child-under-claude") {
  process.env.FM_HOME = home;
  const ts1 = mod.resolveFirstmatePosture(home, home).posture, handlers = new Map(), followUps = [];
  (await import(pathToFileURL(`${home}/.pi/extensions/fm-primary-turnend-guard.ts`).href)).default({ on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); }, sendUserMessage: async (m) => { followUps.push(m); }, events: { on() {}, emit() {} } });
  for (const h of handlers.get("agent_settled") ?? []) await h({ type: "agent_settled" }, { sessionManager: { getSessionId: () => "pi-nested-space" } });
  const sh1 = spawnSync("/bin/bash", ["-c", '"$1" get --root "$2"', "_", cli, home], { encoding: "utf8" }).stdout.trim();
  const guard = spawnSync(`${root}/bin/fm-turnend-guard.sh`, ["--claude"], { input: '{"stop_hook_active":false}', encoding: "utf8", env: { ...process.env, FM_ROOT_OVERRIDE: home, FM_HOME: home } });
  spawnSync("/bin/bash", ["-c", '"$1" session repair-slot --root "$2" >/dev/null', "_", cli, home], { encoding: "utf8" });
  const shSet = spawnSync("/bin/bash", ["-c", '("$1" get --root "$2")', "_", cli, home], { encoding: "utf8" }).stdout.trim();
  const tsSet = mod.resolveFirstmatePosture(home, home).posture;
  spawnSync("/bin/bash", ["-c", '"$1" session clear --root "$2" >/dev/null', "_", cli, home], { encoding: "utf8" });
  const shClr = spawnSync("/bin/bash", ["-c", '"$1" get --root "$2"', "_", cli, home], { encoding: "utf8" }).stdout.trim();
  process.stdout.write(`ts=${ts1},${tsSet} piGuard=${followUps.length} sh=${sh1},${shSet},${shClr} guard=${guard.status}:${guard.stdout.trim().length}`);
} else {
  process.env.PI_TERMINAL_OWNER_PID = String(process.pid);
  process.env.PI_SESSION_ID = "pi-pkg-outer";
  delete process.env.FM_POSTURE;
  spawnSync("/bin/bash", ["-c", '"$1" session supervisor --root "$2" >/dev/null', "_", cli, home], { encoding: "utf8" });
  const child = spawnSync(claudeBin, ["-c", 'export FM_POSTURE=direct-dev; a=$("$1" get --root "$2"); b=$( ("$1" get --root "$2") ); g=$(FM_ROOT_OVERRIDE="$2" FM_HOME="$2" "$3/bin/fm-turnend-guard.sh" --claude <<< "{\"stop_hook_active\":false}"); "$1" session clear --root "$2" >/dev/null; c=$("$1" get --root "$2"); printf "%s,%s,%s,%s" "$a" "$b" "$c" "${#g}"; :', "_", cli, home, root], { encoding: "utf8" }).stdout.trim();
  const parentAfter = mod.resolveFirstmatePosture(home, home).posture;
  spawnSync("/bin/bash", ["-c", '"$1" session clear --root "$2" >/dev/null', "_", cli, home], { encoding: "utf8" });
  process.stdout.write(`claude=${child} parent=${parentAfter}`);
}
JS
  # shellcheck disable=SC2016
  out_a=$(clean_posture_env "$claude_space_bin" -c '
    export CLAUDE_PID="$$" CLAUDE_CODE_SESSION_ID="claude-outer"
    "$1" session supervisor --root "$2" >/dev/null || exit 1
    pkg_out=$(FM_POSTURE=direct-dev node --no-warnings "$3" child-under-claude "$4" "$2" "$1" "$5")
    parent_after=$("$1" get --root "$2")
    "$1" session clear --root "$2" >/dev/null || exit 1
    printf "%s parent=%s\n" "$pkg_out" "$parent_after"
    :
  ' _ "$POSTURE_CLI" "$home" "$pi_pkg_cli" "$ROOT" "$claude_space_bin"); rm -f "$home/state/task-nested.meta"
  assert_equals "ts=direct-dev,repair-slot piGuard=0 sh=direct-dev,repair-slot,direct-dev guard=0:0 parent=supervisor" "$out_a" "space-path npm-package Pi under Claude isolates overrides, stands down Pi and shell hooks, honors same-session descendants, and preserves parent Claude on clear"
  out_b=$(clean_posture_env node --no-warnings "$pi_pkg_cli" parent-over-claude "$ROOT" "$home" "$POSTURE_CLI" "$claude_space_bin")
  assert_equals "claude=direct-dev,direct-dev,direct-dev,0 parent=supervisor" "$out_b" "space-path nested Claude under space-path npm-package Pi neither inherits nor clears parent Pi supervisor override"
  pass "fm-posture: env overrides, conversation overrides, and PID+lstart overrides isolate sibling sessions"
}
test_claude_agy_cursor_hooks_across_modes_and_session_bypasses() {
  local main_home="$TMP_ROOT/hooks-leaked-main" home="$TMP_ROOT/hooks-home" fake_bin="$TMP_ROOT/hooks-fake-bin" out rc mode msg
  make_checkout "$main_home" 1; printf '%s\n' "$$" > "$main_home/state/.lock"; : > "$main_home/state/task-main.meta"
  make_checkout "$home" 1; : > "$home/state/task1.meta"; : > "$home/config/supervision-host-off"
  mkdir -p "$fake_bin"; ln -s /bin/bash "$fake_bin/claude"; ln -s /bin/bash "$fake_bin/agy"

  for mode in repair-slot direct-dev; do
    clean_posture_env "$POSTURE_CLI" set "$mode" --root "$home" >/dev/null
    local expected_hdr; expected_hdr=$(clean_posture_env "$POSTURE_CLI" header --root "$home")
    out=$(printf '{"source":"startup","session_id":"c-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" FM_CONFIG_OVERRIDE="$main_home/config" "$ROOT/bin/fm-sessionstart-run.sh")
    expect_code 0 $? "Claude SessionStart startup in $mode"
    assert_equals "$expected_hdr" "$out" "Claude SessionStart in $mode matches exact 3-line header"
    assert_absent "$home/state/.lock" "SessionStart in $mode must not acquire state/.lock"
    assert_absent "$home/state/.session-start-complete" "SessionStart in $mode must not mark startup complete"
    out=$(printf '{"source":"resume","session_id":"c-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-sessionstart-run.sh")
    assert_equals "$expected_hdr" "$out" "Claude SessionStart resume in $mode matches exact 3-line header"
    out=$(printf '{"source":"startup","cursor_version":"2026.08.11","session_id":"cur-dup"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" "$ROOT/bin/fm-sessionstart-run.sh")
    [ -z "$out" ] || fail "Cursor duplicate payload on Claude SessionStart must stay silent, got: $out"
    out=$(printf '{"session_id":"cur-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-sessionstart-cursor.sh" --source startup)
    msg=$(printf '%s' "$out" | jq -r '.additional_context')
    assert_equals "$expected_hdr" "$msg" "Cursor SessionStart additional_context matches exact 3-line header in $mode"
    out=$(printf '{"source":"startup"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-sessionstart-agy.sh")
    msg=$(printf '%s' "$out" | jq -r '.injectSteps[0].systemMessage.systemMessage')
    assert_equals "$expected_hdr" "$msg" "agy SessionStart injectSteps matches exact 3-line header in $mode"
    rc=0; out=$(printf '{"stop_hook_active":false,"session_id":"c-1"}' | clean_posture_env CLAUDECODE=1 FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-turnend-guard.sh" --claude 2>&1) || rc=$?
    expect_code 0 "$rc" "Claude Stop guard stands down in $mode"; [ -z "$out" ] || fail "Claude Stop guard in $mode must be silent, got: $out"
    rc=0; out=$(printf '{"stop_hook_active":false,"session_id":"c-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-claude-stop-autoarm.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "Claude Stop autoarm stands down in $mode"; [ -z "$out" ] || fail "Claude Stop autoarm in $mode must be silent, got: $out"
    rc=0; out=$(printf '{"tool_name":"Bash","tool_input":{"command":"bin/fm-watch-arm.sh"},"session_id":"c-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$ROOT/bin/fm-arm-pretool-check.sh" --claude 2>&1) || rc=$?
    expect_code 2 "$rc" "Claude PreToolUse arm check denies watcher arming in $mode"
    assert_contains "$out" "watcher-non-supervisor" "Claude PreToolUse arm check emits non-supervisor diagnostic in $mode"
    rc=0; out=$(printf '{"tool_name":"Bash","tool_input":{"command":"printf '\''%%s\\n'\'' fm-watch"},"session_id":"c-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$ROOT/bin/fm-arm-pretool-check.sh" --claude 2>&1) || rc=$?
    expect_code 0 "$rc" "Claude PreToolUse arm check allows ordinary commands mentioning fm-watch text in $mode"
    [ -z "$out" ] || fail "Claude PreToolUse arm check must stay silent on ordinary commands mentioning fm-watch in $mode, got: $out"
    rc=0; out=$(clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$ROOT/bin/fm-watch-arm.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "fm-watch-arm.sh stands down cleanly in $mode"
    assert_contains "$out" "stood down" "fm-watch-arm.sh reports posture stand-down in $mode"
    assert_absent "$home/state/.watch.lock" "fm-watch-arm.sh must not touch .watch.lock in $mode"
    rc=0; out=$(printf '{"terminationReason":"NO_TOOL_CALL","executionNum":1}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$main_home" "$ROOT/bin/fm-turnend-guard-agy.sh" 2>&1) || rc=$?
    expect_code 0 "$rc" "agy Stop hook stands down in $mode"; assert_equals "{}" "$out" "agy Stop hook returns {} in $mode"
    rc=0; out=$(printf '{"toolCall":{"args":{"command":"bin/fm-watch-arm.sh"}}}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$ROOT/bin/fm-arm-pretool-check.sh" --agy 2>&1) || rc=$?
    expect_code 0 "$rc" "agy PreToolUse arm check exits 0 with JSON deny in $mode"
    assert_contains "$out" '"decision":"deny"' "agy PreToolUse arm check denies watcher arming in $mode"
    assert_contains "$out" "watcher-non-supervisor" "agy PreToolUse arm check names watcher-non-supervisor in $mode"
    rc=0; out=$(printf '{"tool_input":{"command":"bin/fm-watch-arm.sh"},"session_id":"cur-1"}' | clean_posture_env FM_ROOT_OVERRIDE="$home" FM_HOME="$home" "$ROOT/bin/fm-arm-pretool-check.sh" --cursor 2>&1) || rc=$?
    expect_code 0 "$rc" "Cursor PreToolUse arm check exits 0 with JSON deny in $mode"
    assert_contains "$out" '"permission":"deny"' "Cursor PreToolUse arm check denies watcher arming in $mode"
    assert_contains "$out" "watcher-non-supervisor" "Cursor PreToolUse arm check names watcher-non-supervisor in $mode"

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

  # Use the UNMODIFIED real bin/fm-watch-arm.sh and bin/fm-watch.sh so live watcher
  # daemon startup (state/.watch.lock/pid) and full descendant retirement on posture
  # transitions are proven end-to-end without stubs.
  make_checkout "$repo" 1
  rmdir "$repo/bin"
  ln -s "$ROOT/bin" "$repo/bin"
  ln -s "$ROOT/docs" "$repo/docs"
  : > "$repo/state/task1.meta"
  : > "$repo/config/supervision-host-off"
  cp -RL "$ROOT/.omp" "$repo/.omp"
  cp -RL "$ROOT/.pi" "$repo/.pi"
  setup_mock_pi_node_modules "$repo"

  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repo" >/dev/null
  mkdir -p "$TMP_ROOT/omp" "$TMP_ROOT/pi"
  cat > "$TMP_ROOT/omp/run-omp.mjs" <<'JS'
import { existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

process.env.PI_TERMINAL_OWNER_PID = String(process.pid);
const repo = process.env.REPO, handlers = new Map(), tools = new Map(), retryTimers = [], origSetTimeout = globalThis.setTimeout;
globalThis.setTimeout = (fn, ms, ...rest) => {
  const stack = String(new Error().stack ?? "");
  if (stack.includes("scheduleRetry")) retryTimers.push(ms);
  return origSetTimeout(fn, ms, ...rest);
};
const pi = {
  on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); },
  registerCommand() {}, registerTool(t) { tools.set(t.name, t); },
  sendMessage() {}, sendUserMessage: async () => {}, events: { on() {}, emit() {} },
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

// PreToolUse tool_call denies unquoted and quoted watcher commands in non-supervisor mode while allowing ordinary commands:
for (const badCmd of ["bin/fm-watch-arm.sh", 'bin/fm-"watch".sh', "bin/fm-'watch'-arm.sh"]) {
  let blocked = false;
  for (const h of handlers.get("tool_call") ?? []) {
    const res = await h({ type: "tool_call", toolName: "bash", input: { command: badCmd } }, ctx);
    if (res?.block && String(res.reason).includes("watcher-non-supervisor")) blocked = true;
  }
  if (!blocked) throw new Error(`omp tool_call did not deny ${badCmd} in repair-slot mode`);
}
for (const h of handlers.get("tool_call") ?? []) {
  const res = await h({ type: "tool_call", toolName: "bash", input: { command: "printf '%s\\n' fm-watch" } }, ctx);
  if (res?.block) throw new Error(`omp tool_call blocked ordinary command mentioning fm-watch: ${JSON.stringify(res)}`);
}
for (const h of handlers.get("session_stop") ?? []) {
  const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
  if (res?.continue) throw new Error(`omp session_stop blocked in repair-slot mode: ${JSON.stringify(res)}`);
}
const expectedHdr = spawnSync(process.env.POSTURE_CLI, ["header", "--root", repo], { encoding: "utf8" }).stdout;
const expectedEncoded = spawnSync(`${repo}/bin/fm-operational-input.sh`, ["encode", "session-start"], { input: expectedHdr, encoding: "utf8" }).stdout.trim();
if (injected.trim() !== expectedEncoded) {
  throw new Error(`omp encoded posture header mismatch:\ngot: ${injected.trim()}\nwant: ${expectedEncoded}`);
}

const armTool = tools.get("fm_watch_arm_omp");
if (!armTool) throw new Error("fm_watch_arm_omp tool not registered");
const armRefused = await armTool.execute("tc-1", {}, undefined, undefined, ctx);
if (armRefused?.details?.ok !== false) {
  throw new Error(`fm_watch_arm_omp must return details.ok=false in repair-slot, got: ${JSON.stringify(armRefused)}`);
}

// 2. Mid-session toggle to supervisor from an INITIALLY UNLOCKED session: before_agent_start runs real fm-session-start.sh, acquires state/.lock, and delivers supervisor digest:
if (existsSync(`${repo}/state/.lock`)) throw new Error("omp started with pre-existing lock before supervisor switch");
const setSup = spawnSync(process.env.POSTURE_CLI, ["session", "supervisor", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
if (setSup.status !== 0) throw new Error(`session supervisor failed: ${setSup.stderr}`);
const { readdirSync, readFileSync, statSync, unlinkSync } = await import("node:fs");
let supBootstrapMsg = "";
for (const h of handlers.get("before_agent_start") ?? []) {
  const res = await h({ type: "before_agent_start" }, ctx);
  if (res?.message?.content) supBootstrapMsg = String(res.message.content);
}
if (!supBootstrapMsg.includes("FIRSTMATE_OP: v1 session-start:") || !supBootstrapMsg.includes("SESSION START")) {
  throw new Error(`omp mid-session supervisor switch did not deliver supervisor digest: ${supBootstrapMsg}`);
}
if (!existsSync(`${repo}/state/.lock`) || readFileSync(`${repo}/state/.lock`, "utf8").trim() !== String(process.pid)) {
  throw new Error(`omp mid-session supervisor switch did not acquire real state/.lock for pid ${process.pid}`);
}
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
const armLive = await armTool.execute("tc-2", {}, undefined, undefined, ctx);
if (armLive?.details?.ok !== true) throw new Error(`fm_watch_arm_omp failed to arm in supervisor mode: ${JSON.stringify(armLive)}`);
const ompLifeLog = `${repo}/state/extensions/omp-primary-watch/lifecycle.log`;
const progressSnap = () => {
  try { return `${readdirSync(`${repo}/state`).join(",")}:${existsSync(ompLifeLog) ? statSync(ompLifeLog).size : 0}`; } catch { return ""; }
};
async function waitUntilJs(pred, label) {
  let prev = progressSnap(), quiet = 0;
  while (!pred()) {
    // fixed-wait: pacing - progress-bounded poll yielding event loop while state/lifecycle advances
    await new Promise((r) => origSetTimeout(r, 20));
    const cur = progressSnap();
    quiet = cur === prev ? quiet + 1 : 0;
    prev = cur;
    if (quiet > 250) throw new Error(`stalled waiting for ${label} (log=${existsSync(typeof piLifeLog !== "undefined" ? piLifeLog : ompLifeLog) ? readFileSync(typeof piLifeLog !== "undefined" ? piLifeLog : ompLifeLog, "utf8") : "missing"})`);
  }
  return true;
}
const livePidAt = (f) => {
  try { const p = Number.parseInt(readFileSync(f, "utf8").trim(), 10); if (p > 1) { process.kill(p, 0); return p; } } catch {}
  return 0;
};
const watchPidFile = `${repo}/state/.watch.lock/pid`;
await waitUntilJs(() => livePidAt(watchPidFile) > 1 && existsSync(`${repo}/state/.last-watcher-beat`), "omp watcher ready");
const realWatcherPid = livePidAt(watchPidFile);

// 3. Switch to direct-dev mid-session (conversation-only override, removing pid-*.env to test CV-06 --session-id forwarding):
const setDev = spawnSync(process.env.POSTURE_CLI, ["session", "direct-dev", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
if (setDev.status !== 0) throw new Error(`session direct-dev failed: ${setDev.stderr}`);
for (const f of readdirSync(`${repo}/state/posture-sessions`)) {
  if (f.startsWith("pid-")) unlinkSync(`${repo}/state/posture-sessions/${f}`);
}
for (const badCmd of ["bin/fm-watch-arm.sh", 'bin/fm-"watch".sh']) {
  let denied = false;
  for (const h of handlers.get("tool_call") ?? []) {
    const res = await h({ type: "tool_call", toolName: "bash", input: { command: badCmd } }, ctx);
    if (res?.block && String(res.reason).includes("watcher-non-supervisor")) denied = true;
  }
  if (!denied) throw new Error(`omp tool_call missed conversation-only direct-dev override for ${badCmd}`);
}
const skippedBefore = existsSync(ompLifeLog) ? readFileSync(ompLifeLog, "utf8").split("event=restore-skipped").length - 1 : 0;
retryTimers.length = 0;
for (const h of handlers.get("agent_end") ?? []) await h({ type: "agent_end" }, ctx);
await waitUntilJs(() => {
  const dead = (() => { try { process.kill(realWatcherPid, 0); return false; } catch { return true; } })();
  const skipped = existsSync(ompLifeLog) ? readFileSync(ompLifeLog, "utf8").split("event=restore-skipped").length - 1 : 0;
  return dead && skipped > skippedBefore;
}, "omp watcher retirement and close settlement");
if (retryTimers.length !== 0 || existsSync(watchPidFile)) {
  throw new Error(`omp scheduled continuity retry in direct-dev: timers=${retryTimers.length} pidFile=${existsSync(watchPidFile)}`);
}
for (const h of handlers.get("session_stop") ?? []) {
  const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
  if (res?.continue) throw new Error("mid-session toggle to direct-dev still blocked omp session_stop");
}
spawnSync(process.env.POSTURE_CLI, ["session", "supervisor", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
const ompRearm = await armTool.execute("tc-3", {}, undefined, undefined, ctx);
if (ompRearm?.details?.ok !== true) throw new Error(`omp failed to re-arm after returning to supervisor: ${JSON.stringify(ompRearm)}`);
await waitUntilJs(() => livePidAt(watchPidFile) > 1, "omp watcher re-arm");
const rearmedOmpPid = livePidAt(watchPidFile);
spawnSync(process.env.POSTURE_CLI, ["session", "direct-dev", "--root", repo, "--session-id", "omp-conv-1"], { encoding: "utf8" });
await armTool.execute("tc-4", {}, undefined, undefined, ctx);
await waitUntilJs(() => { try { process.kill(rearmedOmpPid, 0); return false; } catch { return true; } }, "omp cleanup retire");
process.exit(0);
JS
  ln -sf "$(command -v node)" "$TMP_ROOT/omp/omp"; ln -sf "$(command -v node)" "$TMP_ROOT/pi/pi"
  rc=0
  out=$(clean_posture_env NODE_NO_WARNINGS=1 FM_WATCH_POLL=1 FM_HOME="$main_home" FM_CONFIG_OVERRIDE="$main_home/config" PI_SESSION_ID="omp-conv-1" REPO="$repo" POSTURE_CLI="$repo/bin/fm-posture.sh" "$TMP_ROOT/omp/omp" "$TMP_ROOT/omp/run-omp.mjs" 2>&1) || rc=$?
  expect_code 0 "$rc" "omp extensions across repair-slot, supervisor, and direct-dev mid-session toggles: $out"

  # 4. Pi extensions (fm-primary-turnend-guard.ts + fm-primary-pi-watch.ts) in isolated pi_repo direct-dev mode:
  local pi_repo="$TMP_ROOT/pi-repo"
  make_checkout "$pi_repo" 1; rmdir "$pi_repo/bin"; ln -s "$ROOT/bin" "$pi_repo/bin"; ln -s "$ROOT/docs" "$pi_repo/docs"
  : > "$pi_repo/state/task1.meta"; : > "$pi_repo/config/supervision-host-off"
  cp -RL "$ROOT/.pi" "$pi_repo/.pi"; setup_mock_pi_node_modules "$pi_repo"
  clean_posture_env "$POSTURE_CLI" set direct-dev --root "$pi_repo" >/dev/null
  cat > "$TMP_ROOT/pi/run-pi.mjs" <<'JS'
import { existsSync, readdirSync, readFileSync, statSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const repo = process.env.REPO, handlers = new Map(), tools = new Map(), followUps = [], piRetryTimers = [], origPiTimeout = globalThis.setTimeout;
globalThis.setTimeout = (fn, ms, ...rest) => {
  const stack = String(new Error().stack ?? "");
  if (stack.includes("scheduleRetry")) piRetryTimers.push(ms);
  return origPiTimeout(fn, ms, ...rest);
};
const pi = {
  on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); },
  registerCommand() {}, registerTool(t) { tools.set(t.name, t); },
  sendMessage() {}, sendUserMessage: async (m) => { followUps.push(m); },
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
const expectedPiHdr = spawnSync(`${repo}/bin/fm-posture.sh`, ["header", "--root", repo], { encoding: "utf8" }).stdout;
const expectedPiEncoded = spawnSync(`${repo}/bin/fm-operational-input.sh`, ["encode", "session-start"], { input: expectedPiHdr, encoding: "utf8" }).stdout.trim();
if (injected.trim() !== expectedPiEncoded) {
  throw new Error(`Pi encoded posture header mismatch:\ngot: ${injected.trim()}\nwant: ${expectedPiEncoded}`);
}
const piArmTool = tools.get("fm_watch_arm_pi");
if (!piArmTool) throw new Error("fm_watch_arm_pi tool not registered");
const piRefused = await piArmTool.execute("tc-pi-1", {}, undefined, undefined, ctx);
if (piRefused?.details?.ok !== false) {
  throw new Error(`fm_watch_arm_pi must return details.ok=false in direct-dev, got: ${JSON.stringify(piRefused)}`);
}
for (const h of handlers.get("agent_settled") ?? []) await h({ type: "agent_settled" }, ctx);
if (followUps.length !== 0) {
  throw new Error(`Pi agent_settled emitted blind follow-up in direct-dev mode: ${followUps.join("\n")}`);
}
if (existsSync(`${repo}/state/.pi-watch-extension-loaded`) || existsSync(`${repo}/state/.pi-turnend-extension-loaded`)) {
  throw new Error("Pi wrote supervisor extension markers in direct-dev mode");
}

for (const h of handlers.get("tool_call") ?? []) {
  const res = await h({ type: "tool_call", toolName: "bash", input: { command: "printf '%s\\n' fm-watch" } }, ctx);
  if (res?.block) throw new Error(`Pi tool_call blocked ordinary command mentioning fm-watch: ${JSON.stringify(res)}`);
}
for (const badCmd of ['bin/fm-"watch".sh', "bin/fm-'watch'-arm.sh"]) {
  let denied = false;
  for (const h of handlers.get("tool_call") ?? []) {
    const res = await h({ type: "tool_call", toolName: "bash", input: { command: badCmd } }, ctx);
    if (res?.block && String(res.reason).includes("watcher-non-supervisor")) denied = true;
  }
  if (!denied) throw new Error(`Pi tool_call allowed quoted watcher command ${badCmd} in direct-dev`);
}
if (existsSync(`${repo}/state/.lock`)) throw new Error("Pi started with pre-existing lock before supervisor switch");
const piSup = spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "supervisor", "--root", repo, "--session-id", "pi-conv-1"], { encoding: "utf8" });
if (piSup.status !== 0) throw new Error(`Pi session supervisor failed: ${piSup.stderr}`);
let piBootstrapMsg = "";
for (const h of handlers.get("before_agent_start") ?? []) {
  const res = await h({ type: "before_agent_start", prompt: "bootstrap supervisor" }, ctx);
  if (res?.message?.content) piBootstrapMsg = String(res.message.content);
}
if (!piBootstrapMsg.includes("FIRSTMATE_OP: v1 session-start:") || !piBootstrapMsg.includes("SESSION START")) {
  throw new Error(`Pi mid-session supervisor switch did not deliver supervisor digest: ${piBootstrapMsg}`);
}
if (!existsSync(`${repo}/state/.lock`) || readFileSync(`${repo}/state/.lock`, "utf8").trim() !== String(process.pid)) {
  throw new Error(`Pi mid-session supervisor switch did not acquire real state/.lock for pid ${process.pid}`);
}
const piLive = await piArmTool.execute("tc-pi-2", {}, undefined, undefined, ctx);
if (piLive?.details?.ok !== true) throw new Error(`fm_watch_arm_pi failed to arm in supervisor mode: ${JSON.stringify(piLive)}`);
const piLifeLog = `${repo}/state/extensions/pi-primary-watch/lifecycle.log`;
const piSnap = () => {
  try { return `${readdirSync(`${repo}/state`).join(",")}:${existsSync(piLifeLog) ? statSync(piLifeLog).size : 0}`; } catch { return ""; }
};
async function waitUntilPi(pred, label) {
  let prev = piSnap(), quiet = 0;
  while (!pred()) {
    // fixed-wait: pacing - progress-bounded poll yielding event loop while state/lifecycle advances
    await new Promise((r) => origPiTimeout(r, 20));
    const cur = piSnap();
    quiet = cur === prev ? quiet + 1 : 0;
    prev = cur;
    if (quiet > 250) throw new Error(`stalled waiting for ${label} (log=${existsSync(typeof piLifeLog !== "undefined" ? piLifeLog : ompLifeLog) ? readFileSync(typeof piLifeLog !== "undefined" ? piLifeLog : ompLifeLog, "utf8") : "missing"})`);
  }
  return true;
}
const livePiPidAt = (f) => {
  try { const p = Number.parseInt(readFileSync(f, "utf8").trim(), 10); if (p > 1) { process.kill(p, 0); return p; } } catch {}
  return 0;
};
const piWatchPidFile = `${repo}/state/.watch.lock/pid`;
await waitUntilPi(() => livePiPidAt(piWatchPidFile) > 1 && existsSync(`${repo}/state/.last-watcher-beat`), "Pi watcher ready");
const piWatchPid = livePiPidAt(piWatchPidFile);

const piDev = spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "direct-dev", "--root", repo, "--session-id", "pi-conv-1"], { encoding: "utf8" });
if (piDev.status !== 0) throw new Error(`Pi session direct-dev failed: ${piDev.stderr}`);
for (const f of readdirSync(`${repo}/state/posture-sessions`)) {
  if (f.startsWith("pid-")) unlinkSync(`${repo}/state/posture-sessions/${f}`);
}
for (const badCmd of ["bin/fm-watch-arm.sh", 'bin/fm-"watch".sh']) {
  let piConvDenied = false;
  for (const h of handlers.get("tool_call") ?? []) {
    const res = await h({ type: "tool_call", toolName: "bash", input: { command: badCmd } }, ctx);
    if (res?.block && String(res.reason).includes("watcher-non-supervisor")) piConvDenied = true;
  }
  if (!piConvDenied) throw new Error(`Pi tool_call missed conversation-only direct-dev override for ${badCmd}`);
}
const piSkippedBefore = existsSync(piLifeLog) ? readFileSync(piLifeLog, "utf8").split("event=restore-skipped").length - 1 : 0;
piRetryTimers.length = 0;
for (const h of handlers.get("before_agent_start") ?? []) await h({ type: "before_agent_start", prompt: "next turn" }, ctx);
await waitUntilPi(() => {
  const dead = (() => { try { process.kill(piWatchPid, 0); return false; } catch { return true; } })();
  const skipped = existsSync(piLifeLog) ? readFileSync(piLifeLog, "utf8").split("event=restore-skipped").length - 1 : 0;
  return dead && skipped > piSkippedBefore;
}, "Pi watcher retirement and close settlement");
if (piRetryTimers.length !== 0 || existsSync(piWatchPidFile) || followUps.length !== 0) {
  throw new Error(`Pi scheduled continuity retry or faulted in direct-dev: timers=${piRetryTimers.length} pid=${existsSync(piWatchPidFile)} followUps=${followUps}`);
}
spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "supervisor", "--root", repo, "--session-id", "pi-conv-1"], { encoding: "utf8" });
const piRearm = await piArmTool.execute("tc-pi-3", {}, undefined, undefined, ctx);
if (piRearm?.details?.ok !== true) throw new Error(`Pi failed to re-arm after returning to supervisor: ${JSON.stringify(piRearm)}`);
await waitUntilPi(() => livePiPidAt(piWatchPidFile) > 1, "Pi watcher re-arm");
const rearmedPiPid = livePiPidAt(piWatchPidFile);
spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "direct-dev", "--root", repo, "--session-id", "pi-conv-1"], { encoding: "utf8" });
await piArmTool.execute("tc-pi-4", {}, undefined, undefined, ctx);
await waitUntilPi(() => { try { process.kill(rearmedPiPid, 0); return false; } catch { return true; } }, "Pi cleanup retire");
process.exit(0);
JS
  rc=0
  out=$(clean_posture_env NODE_NO_WARNINGS=1 FM_WATCH_POLL=1 FM_HOME="$main_home" REPO="$pi_repo" "$TMP_ROOT/pi/pi" "$TMP_ROOT/pi/run-pi.mjs" 2>&1) || rc=$?
  expect_code 0 "$rc" "Pi extensions in direct-dev mode: $out"

  pass "omp and Pi extensions inject 3-line posture header, stand down watchers/Stop guards, and switch live on mid-session overrides"
}

test_malformed_inputs_tz_and_shell_ts_parity() {
  local repo="$TMP_ROOT/parity-home" out rc shell_json ts_json
  make_checkout "$repo" 1
  ln -sf "$ROOT/bin/fm-session-start.sh" "$repo/bin/fm-session-start.sh"

  parity_check() {
    local label=$1 sid=${2:-} extra_env=${3:-} py_rc=0
    local -a env_cmd=()
    [ -n "$extra_env" ] && env_cmd=(env "$extra_env")
    shell_json=$(clean_posture_env "${env_cmd[@]+"${env_cmd[@]}"}" "$POSTURE_CLI" get --json --root "$repo" ${sid:+--session-id "$sid"})
    ts_json=$(clean_posture_env "${env_cmd[@]+"${env_cmd[@]}"}" node --experimental-strip-types - "$ROOT" "$repo" "$sid" <<'JS'
import { pathToFileURL } from "node:url";
const [root, repo, sid] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
const r = mod.resolveFirstmatePosture(repo, process.env.FM_HOME || repo, process.env.FM_STATE_OVERRIDE, sid || undefined);
console.log(JSON.stringify({ posture: r.posture, source: r.source, effective_home: r.effectiveHome }));
JS
    )
    python3 -c 'import json,sys; l,s,t=sys.argv[1],json.loads(sys.argv[2]),json.loads(sys.argv[3]); [s[k]==t[k] or (_ for _ in ()).throw(AssertionError(f"{l}:{k}:{s[k]}!={t[k]}")) for k in ("posture","source","effective_home")]' \
      "$label" "$shell_json" "$ts_json" || py_rc=$?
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
  printf 'supervisor\nunknown-trailing-token\n' > "$repo/config/home-posture"
  parity_check "multi-token-corrupt-config"
  assert_contains "$shell_json" '"posture":"inert"' "valid token followed by unknown token resolves inert"
  assert_contains "$shell_json" '"source":"invalid-config"' "multi-token corrupt config reports invalid-config"
  printf '# leading comment\nrepair-slot # inline comment\n\n' > "$repo/config/home-posture"
  parity_check "commented-valid-config"
  assert_contains "$shell_json" '"posture":"repair-slot"' "single valid token with comments resolves repair-slot"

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

  # 6. Malformed JSON on hook stdin fails safe without blocking or crashing (Claude and Cursor).
  clean_posture_env "$POSTURE_CLI" set repair-slot --root "$repo" >/dev/null
  rc=0
  out=$(clean_posture_env FM_ROOT_OVERRIDE="$repo" FM_HOME="$repo" "$ROOT/bin/fm-turnend-guard.sh" <<< '{malformed json') || rc=$?
  expect_code 0 "$rc" "turnend-guard stands down cleanly on malformed hook JSON in repair-slot"
  assert_equals "" "$out" "turnend-guard emits empty output on malformed hook JSON in repair-slot"
  rc=0
  out=$(clean_posture_env CURSOR_AGENT=1 FM_ROOT_OVERRIDE="$repo" FM_HOME="$repo" "$ROOT/bin/fm-turnend-guard-cursor.sh" <<< '{malformed json') || rc=$?
  expect_code 0 "$rc" "fm-turnend-guard-cursor stands down cleanly on malformed hook JSON in repair-slot"
  assert_equals "" "$out" "fm-turnend-guard-cursor emits empty output on malformed hook JSON in repair-slot"

  # 7. Colliding conversation IDs 'a:b' vs 'a_b' stay isolated across shell and TS, and dead unrelated PID records are pruned on read.
  clean_posture_env "$POSTURE_CLI" session direct-dev --root "$repo" --session-id "a:b" >/dev/null
  # Remove the pid-*.env written by session direct-dev so only conv-* distinguishes 'a:b' vs 'a_b':
  rm -f "$repo/state/posture-sessions"/pid-*.env
  mkdir -p "$repo/state/posture-sessions"
  printf 'posture=direct-dev\nanchor_pid=999991\npid_identity=Thu Jan 1 00:00:00 1970\n' > "$repo/state/posture-sessions/pid-999991.env"
  parity_check "colliding-id-colon" "a:b"
  assert_contains "$shell_json" '"posture":"direct-dev"' "session a:b resolves direct-dev"
  assert_absent "$repo/state/posture-sessions/pid-999991.env" "dead non-ancestor pid-999991.env unlinked on read"
  printf 'posture=direct-dev\nanchor_pid=999992\npid_identity=Thu Jan 1 00:00:00 1970\n' > "$repo/state/posture-sessions/pid-999992.env"
  parity_check "colliding-id-underscore" "a_b"
  assert_contains "$shell_json" '"posture":"repair-slot"' "distinct session a_b stays isolated in repair-slot"
  assert_absent "$repo/state/posture-sessions/pid-999992.env" "dead non-ancestor pid-999992.env unlinked on TS/shell read"
  clean_posture_env "$POSTURE_CLI" session clear --root "$repo" --session-id "a:b" >/dev/null

  # 7b. Zero-ps fast path when state/posture-sessions/ has no override files, symlinked override-file rejection (O_NOFOLLOW),
  # PI_SESSION_ID without PI_TERMINAL_OWNER_PID parity, unmarked non-git directory parity, and live non-ancestor birth-mismatch cleanup.
  rm -rf "$repo/state/posture-sessions"
  local ps_trap_bin="$TMP_ROOT/ps-trap-bin" ps_marker="$TMP_ROOT/ps-was-called"
  mkdir -p "$ps_trap_bin"
  cat > "$ps_trap_bin/ps" <<EOF
#!/usr/bin/env bash
: > "$ps_marker"
exit 99
EOF
  chmod +x "$ps_trap_bin/ps"
  out=$(PATH="$ps_trap_bin:$PATH" clean_posture_env "$POSTURE_CLI" get --root "$repo")
  assert_equals "repair-slot" "$out" "shell resolver needs zero ps calls when posture-sessions is empty"
  assert_absent "$ps_marker" "shell resolver invoked ps with no override records"
  out=$(PATH="$ps_trap_bin:$PATH" clean_posture_env node --experimental-strip-types - "$ROOT" "$repo" <<'JS'
import { pathToFileURL } from "node:url";
const [root, repo] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
process.stdout.write(mod.resolveFirstmatePosture(repo, repo).posture);
JS
  )
  assert_equals "repair-slot" "$out" "TS resolver needs zero ps calls when posture-sessions is empty"
  assert_absent "$ps_marker" "TS resolver invoked ps with no override records"

  # Symlinked conv-*.env and symlinked pid-*.env are rejected via O_NOFOLLOW and unlinked on read across shell and TS:
  mkdir -p "$repo/state/posture-sessions"
  printf 'posture=direct-dev\nconv_id=sym1\n' > "$TMP_ROOT/forged-conv.env"
  ln -s "$TMP_ROOT/forged-conv.env" "$repo/state/posture-sessions/conv-sym1.env"
  parity_check "symlink-conv-override" "sym1"
  assert_contains "$shell_json" '"posture":"repair-slot"' "O_NOFOLLOW rejects symlinked conv override"
  assert_absent "$repo/state/posture-sessions/conv-sym1.env" "symlinked conv override unlinked on read"

  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=forged\n' "$$" > "$TMP_ROOT/forged-pid.env"
  ln -s "$TMP_ROOT/forged-pid.env" "$repo/state/posture-sessions/pid-$$.env"
  parity_check "symlink-pid-override"
  assert_contains "$shell_json" '"posture":"repair-slot"' "O_NOFOLLOW rejects symlinked pid override"
  assert_absent "$repo/state/posture-sessions/pid-$$.env" "symlinked pid override unlinked on read"

  # Live non-ancestor PID: birth mismatch unlinks; valid live birth + inherited PI_TERMINAL_OWNER_PID never hijacks another session:
  sleep 60 &
  local live_bg_pid=$! bg_birth self_birth no_py_bin="$TMP_ROOT/no-py-bin" fifo_repo="$TMP_ROOT/fifo-repo"
  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=Thu Jan 1 00:00:00 1970\n' "$live_bg_pid" > "$repo/state/posture-sessions/pid-$live_bg_pid.env"
  parity_check "live-non-ancestor-birth-mismatch"
  assert_contains "$shell_json" '"posture":"repair-slot"' "live non-ancestor birth mismatch rejected"
  assert_absent "$repo/state/posture-sessions/pid-$live_bg_pid.env" "live non-ancestor birth-mismatched pid file unlinked on read"
  bg_birth=$(fm_posture_pid_birth "$live_bg_pid")
  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=%s\n' "$live_bg_pid" "$bg_birth" > "$repo/state/posture-sessions/pid-$live_bg_pid.env"
  parity_check "non-ancestor-owner-pid" "other-conv" "PI_TERMINAL_OWNER_PID=$live_bg_pid"
  assert_contains "$shell_json" '"posture":"repair-slot"' "inherited non-ancestor PI_TERMINAL_OWNER_PID never applies foreign pid override"
  clean_posture_env PI_TERMINAL_OWNER_PID="$live_bg_pid" "$POSTURE_CLI" session clear --root "$repo" --session-id "other-conv" >/dev/null
  [ -f "$repo/state/posture-sessions/pid-$live_bg_pid.env" ] || fail "session clear deleted non-ancestor pid override"
  rm -f "$repo/state/posture-sessions/pid-$live_bg_pid.env"
  kill "$live_bg_pid" 2>/dev/null || true; wait "$live_bg_pid" 2>/dev/null || true
  self_birth=$(fm_posture_pid_birth "$$")
  printf 'posture=direct-dev\nanchor_pid=%s\npid_identity=%s\n' "$$" "$self_birth" > "$repo/state/posture-sessions/pid-$$.env"
  parity_check "verified-ancestor-owner-pid" "" "PI_TERMINAL_OWNER_PID=$$"
  assert_contains "$shell_json" '"posture":"direct-dev"' "verified ancestor PI_TERMINAL_OWNER_PID applies pid override"
  rm -f "$repo/state/posture-sessions/pid-$$.env"

  # PI_SESSION_ID without PI_TERMINAL_OWNER_PID is untrusted; missing python3 fails closed (no cat TOCTOU); FIFO config fails closed without blocking:
  printf 'posture=direct-dev\nconv_id=unowned\n' > "$repo/state/posture-sessions/conv-unowned.env"
  parity_check "unowned-pi-session-id" "" "PI_SESSION_ID=unowned"
  assert_contains "$shell_json" '"posture":"repair-slot"' "PI_SESSION_ID without PI_TERMINAL_OWNER_PID ignored"
  rm -f "$repo/state/posture-sessions/conv-unowned.env"
  mkdir -p "$no_py_bin"
  for tool in bash cat cd dirname grep kill mkdir mv ps pwd rm sed tr uname; do
    [ -x "/bin/$tool" ] && ln -sf "/bin/$tool" "$no_py_bin/$tool"
    [ -x "/usr/bin/$tool" ] && ln -sf "/usr/bin/$tool" "$no_py_bin/$tool"
  done
  out=$(clean_posture_env PATH="$no_py_bin" "$POSTURE_CLI" get --json --root "$repo")
  assert_contains "$out" '"posture":"inert"' "shell fails closed without python3 O_NOFOLLOW reader"
  assert_contains "$out" '"source":"invalid-config"' "missing python3 reports invalid-config"
  make_checkout "$fifo_repo" 1
  mkfifo "$fifo_repo/config/home-posture"
  out=$(clean_posture_env "$POSTURE_CLI" get --json --root "$fifo_repo")
  assert_contains "$out" '"posture":"inert"' "shell rejects FIFO config nonblocking"
  out=$(clean_posture_env node --experimental-strip-types - "$ROOT" "$fifo_repo" <<'JS'
import { pathToFileURL } from "node:url";
const [root, dir] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
console.log(JSON.stringify(mod.resolveFirstmatePosture(dir, dir)));
JS
  )
  assert_contains "$out" '"posture":"inert"' "TS rejects FIFO config with O_NONBLOCK without hanging"

  # Unmarked non-git directory containing AGENTS.md + bin/ + state/ resolves inert in BOTH shell and TS:
  local non_git_dir="$TMP_ROOT/unmarked-non-git"
  mkdir -p "$non_git_dir/bin" "$non_git_dir/state"
  : > "$non_git_dir/AGENTS.md"
  local ng_shell ng_ts
  ng_shell=$(clean_posture_env "$POSTURE_CLI" get --json --root "$non_git_dir")
  ng_ts=$(clean_posture_env node --experimental-strip-types - "$ROOT" "$non_git_dir" <<'JS'
import { pathToFileURL } from "node:url";
const [root, dir] = process.argv.slice(2);
const mod = await import(pathToFileURL(`${root}/.pi/extensions/lib/fm-operational-input.ts`).href);
const r = mod.resolveFirstmatePosture(dir, dir);
console.log(JSON.stringify({ posture: r.posture, source: r.source }));
JS
  )
  assert_contains "$ng_shell" '"posture":"inert"' "shell resolves unmarked non-git directory inert"
  assert_contains "$ng_ts" '"posture":"inert"' "TS resolves unmarked non-git directory inert"

  # 8. Live recovery from FM_NON_SUPERVISOR=1 launch env in both omp and Pi, plus FM_POSTURE=repair-slot + FM_NON_SUPERVISOR=1 header delivery.
  local omp_recovery_repo="$TMP_ROOT/omp-inert-recovery"
  make_checkout "$omp_recovery_repo" 1
  cp -RL "$ROOT/bin/." "$omp_recovery_repo/bin/"
  ln -s "$ROOT/docs" "$omp_recovery_repo/docs"
  : > "$omp_recovery_repo/state/task1.meta"
  : > "$omp_recovery_repo/config/supervision-host-off"
  cp -RL "$ROOT/.omp" "$omp_recovery_repo/.omp"
  cp -RL "$ROOT/.pi" "$omp_recovery_repo/.pi"
  setup_mock_pi_node_modules "$omp_recovery_repo"; mkdir -p "$TMP_ROOT/omp"
  cat > "$TMP_ROOT/omp/recover-and-pending.mjs" <<'JS'
import { existsSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const repo = process.env.REPO;
for (const kind of ["omp", "pi"]) {
  const handlers = new Map();
  const pi = {
    on(event, h) { handlers.set(event, [...(handlers.get(event) ?? []), h]); },
    registerCommand() {}, registerTool() {}, sendMessage() {}, sendUserMessage: async () => {},
    events: { on() {}, emit() {} },
  };
  const guardPath = kind === "omp" ? `${repo}/.omp/extensions/fm-primary-turnend-guard.ts` : `${repo}/.pi/extensions/fm-primary-turnend-guard.ts`;
  const mod = await import(pathToFileURL(guardPath).href + `?case=hdr_${kind}`);
  mod.default(pi);
  const ctx = { sessionManager: { getSessionId: () => `hdr-${kind}`, getSessionFile: () => `${repo}/s.jsonl` } };
  for (const h of handlers.get("session_start") ?? []) await h({ type: "session_start", reason: "startup" }, ctx);
  let injected = "";
  for (const h of handlers.get("before_agent_start") ?? []) {
    const res = await h({ type: "before_agent_start", prompt: "hi" }, ctx);
    if (res?.message?.content) injected = String(res.message.content);
  }
  if (!injected.includes("FIRSTMATE POSTURE: repair-slot")) {
    throw new Error(`${kind} suppressed FM_POSTURE=repair-slot header when FM_NON_SUPERVISOR=1 was inherited: ${injected}`);
  }
}

// Launch with FM_NON_SUPERVISOR=1 alone (no FM_POSTURE), then toggle mid-session to supervisor and verify live recovery:
delete process.env.FM_POSTURE;
for (const kind of ["omp", "pi"]) {
  const handlers = new Map();
  const tools = new Map();
  const followUps = [];
  const pi = {
    on(event, h) { handlers.set(event, [...(handlers.get(event) ?? []), h]); },
    registerCommand() {}, registerTool(t) { tools.set(t.name, t); }, sendMessage() {},
    sendUserMessage: async (msg) => { followUps.push(msg); },
    events: { on() {}, emit() {} },
  };
  const guardPath = kind === "omp" ? `${repo}/.omp/extensions/fm-primary-turnend-guard.ts` : `${repo}/.pi/extensions/fm-primary-turnend-guard.ts`;
  const watchPath = kind === "omp" ? `${repo}/.omp/extensions/fm-primary-omp-watch.ts` : `${repo}/.pi/extensions/fm-primary-pi-watch.ts`;
  const gMod = await import(pathToFileURL(guardPath).href + `?case=rec_${kind}`);
  const wMod = await import(pathToFileURL(watchPath).href + `?case=rec_${kind}`);
  gMod.default(pi);
  wMod.default(pi);
  const sid = `rec-${kind}`;
  const ctx = { sessionManager: { getSessionId: () => sid, getSessionFile: () => `${repo}/s.jsonl` } };
  const setSup = spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "supervisor", "--root", repo, "--session-id", sid], { encoding: "utf8" });
  if (setSup.status !== 0) throw new Error(`${kind} session supervisor failed: ${setSup.stderr}`);
  for (const h of handlers.get("before_agent_start") ?? []) await h({ type: "before_agent_start", prompt: "recover" }, ctx);
  const armName = kind === "omp" ? "fm_watch_arm_omp" : "fm_watch_arm_pi";
  if (!tools.has(armName)) throw new Error(`${armName} was not lazily registered on supervisor recovery after FM_NON_SUPERVISOR=1`);
  if (kind === "omp") {
    let blocked = false;
    for (const h of handlers.get("session_stop") ?? []) {
      const res = await h({ type: "session_stop", stop_hook_active: false }, ctx);
      if (res?.continue && String(res.additionalContext).includes("TURN WOULD END BLIND")) blocked = true;
    }
    if (!blocked) throw new Error("omp did not recover supervisor session_stop after FM_NON_SUPERVISOR=1 launch");
  } else {
    for (const h of handlers.get("agent_settled") ?? []) await h({ type: "agent_settled" }, ctx);
    if (!followUps.some((m) => String(m).includes("TURN WOULD END BLIND"))) {
      throw new Error(`Pi did not recover supervisor agent_settled after FM_NON_SUPERVISOR=1 launch: ${followUps}`);
    }
  }
}
// Pending-header ordering: session_start child finishes producing unclaimed non-supervisor header (observed deterministically via .runner-produced), THEN posture switches to supervisor BEFORE first before_agent_start:
delete process.env.FM_NON_SUPERVISOR;
spawnSync(`${repo}/bin/fm-posture.sh`, ["set", "repair-slot", "--root", repo], { encoding: "utf8" });
const realRunner = `${repo}/bin/fm-sessionstart-run.real.sh`;
renameSync(`${repo}/bin/fm-sessionstart-run.sh`, realRunner);
writeFileSync(`${repo}/bin/fm-sessionstart-run.sh`, `#!/usr/bin/env bash\n"${realRunner}" "$@" | tee "${repo}/state/.runner-produced.tmp"\nrc=\${PIPESTATUS[0]}\n[ "\$rc" -eq 0 ] && mv -f "${repo}/state/.runner-produced.tmp" "${repo}/state/.runner-produced"\nexit "\$rc"\n`, { mode: 0o755 });
const waitProduced = async (pred, label) => {
  let prev = "", quiet = 0;
  while (!pred()) {
    // fixed-wait: pacing - progress-bounded event-loop yield while sessionstart runner atomically renames .runner-produced
    await new Promise((r) => setTimeout(r, 20));
    const cur = readdirSync(`${repo}/state`).join(",");
    quiet = cur === prev ? quiet + 1 : 0; prev = cur;
    if (quiet > 250) throw new Error(`stalled waiting for ${label}`);
  }
};
for (const kind of ["omp", "pi"]) {
  rmSync(`${repo}/state/posture-sessions`, { recursive: true, force: true });
  rmSync(`${repo}/state/.lock`, { force: true });
  rmSync(`${repo}/state/.session-start-complete`, { force: true });
  rmSync(`${repo}/state/.runner-produced`, { force: true });
  const handlers = new Map();
  const pi = {
    on(event, h) { handlers.set(event, [...(handlers.get(event) ?? []), h]); },
    registerCommand() {}, registerTool() {}, sendMessage() {}, sendUserMessage: async () => {},
    events: { on() {}, emit() {} },
  };
  const guardPath = kind === "omp" ? `${repo}/.omp/extensions/fm-primary-turnend-guard.ts` : `${repo}/.pi/extensions/fm-primary-turnend-guard.ts`;
  const gMod = await import(pathToFileURL(guardPath).href + `?case=pend_${kind}`);
  gMod.default(pi);
  const sid = `pend-${kind}`;
  const ctx = { sessionManager: { getSessionId: () => sid, getSessionFile: () => `${repo}/s.jsonl` } };
  for (const h of handlers.get("session_start") ?? []) await h({ type: "session_start", reason: "startup" }, ctx);
  await waitProduced(() => existsSync(`${repo}/state/.runner-produced`) && readFileSync(`${repo}/state/.runner-produced`, "utf8").includes("FIRSTMATE POSTURE: repair-slot"), `${kind} unclaimed non-supervisor header production`);
  spawnSync(`${repo}/bin/fm-posture.sh`, ["session", "supervisor", "--root", repo, "--session-id", sid], { encoding: "utf8" });
  let firstMsg = "";
  for (const h of handlers.get("before_agent_start") ?? []) {
    const res = await h({ type: "before_agent_start", prompt: "first turn after switch" }, ctx);
    if (res?.message?.content) firstMsg = String(res.message.content);
  }
  if (!firstMsg.includes("FIRSTMATE_OP: v1 session-start:") || !firstMsg.includes("SESSION START") || firstMsg.includes("FIRSTMATE POSTURE: repair-slot") || !existsSync(`${repo}/state/.lock`)) {
    throw new Error(`${kind} reused stale unclaimed non-supervisor header instead of bootstrapping supervisor: lock=${existsSync(`${repo}/state/.lock`)} msg=${firstMsg}`);
  }
}
process.exit(0);
JS
  ln -sf "$(command -v node)" "$TMP_ROOT/omp/omp"
  rc=0
  out=$(clean_posture_env NODE_NO_WARNINGS=1 FM_NON_SUPERVISOR=1 FM_POSTURE=repair-slot REPO="$omp_recovery_repo" "$TMP_ROOT/omp/omp" "$TMP_ROOT/omp/recover-and-pending.mjs" 2>&1) || rc=$?
  expect_code 0 "$rc" "omp and Pi recover live from FM_NON_SUPERVISOR=1 and replace unclaimed non-supervisor headers on pre-turn supervisor switch: $out"

  pass "malformed inputs, symlinks, TZ changes, colliding IDs, inert-launch recovery, and shell-vs-TS resolver parity hold"
}
fm_test_run_cases test_home_level_policy_lifecycle_and_header test_leaked_foreign_fm_home_does_not_hijack_repair_checkout_or_linked_worktree \
  test_env_and_midsession_overrides_isolate_sibling_sessions test_claude_agy_cursor_hooks_across_modes_and_session_bypasses \
  test_omp_and_pi_extensions_across_modes_and_midsession_bypasses test_malformed_inputs_tz_and_shell_ts_parity -- "$@"
