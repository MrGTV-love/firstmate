#!/usr/bin/env bash
# tests/fm-omp-non-supervisor.test.sh - non-supervisor isolation for .omp primary extensions.
set -u

# shellcheck source=tests/fm-omp-harness-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-omp-harness-helpers.sh"

test_turnend_guard_extension_publishes_nothing_for_a_non_supervisor() {
  local repo home out status
  repo="$TMP_ROOT/guard-nonsup/repo"
  home="$TMP_ROOT/guard-nonsup/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  out=$(env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL \
    FM_NON_SUPERVISOR=1 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    EXT="$repo/.omp/extensions/fm-primary-turnend-guard.ts" \
    node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { readdirSync } from "node:fs";
const handlers = new Map();
const pi = { on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); }, sendMessage() {} };
(await import(pathToFileURL(process.env.EXT).href)).default(pi);
const ctx = { model: { provider: "deepseek", id: "deepseek-v4-pro" }, sessionManager: { getSessionId: () => "s1" } };
for (const name of ["session_start", "before_agent_start", "agent_start", "agent_end"]) {
  for (const handler of handlers.get(name) ?? []) {
    const result = await handler({ type: name }, ctx);
    if (result?.message) throw new Error(`a non-supervisor received a session-start message: ${JSON.stringify(result)}`);
  }
}
const written = readdirSync(`${process.env.FM_HOME}/state`);
if (written.length) throw new Error(`a non-supervisor wrote home state: ${written.join(",")}`);
EOF
  )
  status=$?
  expect_code 0 "$status" "omp non-supervisor guard extension: $out"
  [ -z "$out" ] || fail "omp non-supervisor guard extension test printed output: $out"
  pass ".omp turn-end guard: a non-supervisor session publishes no home state and gets no digest"
}

fm_test_run_cases \
  test_turnend_guard_extension_publishes_nothing_for_a_non_supervisor \
  -- "$@"
