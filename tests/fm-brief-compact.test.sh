#!/usr/bin/env bash
# Behavior tests for compact (< 4 KB) task briefs scaffolded by bin/fm-brief.sh,
# worker launch-contract rendering, and bin/fm-spawn.sh brief size caps.
#
# Contract validation record:
# 1. Invariant: Scaffolded ship and scout briefs stay < 4096 bytes on disk while
#    preserving machine-checked Setup headers and rendering the full worker
#    contract into launch-brief.md; fresh spawns enforce <= 4096B (<= 8192B with
#    --high-stakes-brief).
# 2. Authority: Validated solution.md Seam 1 + docs/guards/registry.json (spawn-brief-size-cap).
# 3. Boundary: bin/fm-brief.sh and bin/fm-spawn.sh dispatch preflight.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BRIEF_BIN="$ROOT/bin/fm-brief.sh"
SPAWN_BIN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-brief-compact)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

fill_compact_brief() { # <brief> <intent> <spec>
  local file=$1 intent=$2 spec=$3 item
  item=$(fm_test_dod_item C1)
  python3 - "$file" "$intent" "$spec" "$item" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
txt = p.read_text()
txt = txt.replace("{TASK}", sys.argv[2]).replace("{FIRSTMATE_SPEC}", sys.argv[3])
txt = txt.replace("{DOD_CAPABILITY}", "Deliver compact brief behavior.")
txt = txt.replace("{DOD_MANDATORY_ITEMS}", sys.argv[4])
txt = txt.replace("{DOD_SUPPORTING_ITEMS}", "None.")
txt = txt.replace("{DOD_HARD_GATES}", "Tests pass.")
txt = txt.replace("{DOD_HONESTY_RULE}", "Report measured results only.")
p.write_text(txt)
PY
}

test_compact_ship_and_scout_scaffolds_stay_under_4kb_and_render_full_contract() {
  local home="$TMP_ROOT/compact-home" ship_brief scout_brief ship_bytes scout_bytes rendered
  mkdir -p "$home/data" "$home/config" "$home/state"
  : > "$home/config/wait-no-turns"

  FM_HOME="$home" "$BRIEF_BIN" compact-ship sample-proj --mode no-mistakes --branch-prefix feat/ >/dev/null
  ship_brief="$home/data/compact-ship/brief.md"
  fill_compact_brief "$ship_brief" "Implement compact brief support." "Keep brief.md concise."
  ship_bytes=$(LC_ALL=C wc -c < "$ship_brief" | tr -d '[:space:]')
  [ "$ship_bytes" -lt 4096 ] || fail "compact ship brief exceeded 4096 bytes: $ship_bytes"
  assert_grep "Delivery contract: mode=no-mistakes" "$ship_brief" "compact ship brief preserves Delivery contract line"
  assert_grep "Ship branch: feat/compact-ship" "$ship_brief" "compact ship brief preserves Ship branch line"
  assert_no_grep "# Rules" "$ship_brief" "compact ship brief omits fixed # Rules boilerplate on disk"

  rendered="$TMP_ROOT/ship-rendered.md"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$ship_brief" > "$rendered"
  assert_grep "# Rules" "$rendered" "rendered worker launch contract includes # Rules"
  assert_grep "# Waiting" "$rendered" "rendered worker launch contract includes # Waiting when wait-no-turns is set"
  assert_grep "# Firstmate instruction inbox" "$rendered" "rendered worker launch contract includes inbox protocol"
  assert_grep "# Project memory" "$rendered" "rendered worker launch contract includes # Project memory"
  assert_grep "# Definition of done" "$rendered" "rendered worker launch contract includes mode # Definition of done"
  assert_grep "## Definition Of Done (task)" "$rendered" "rendered worker launch contract preserves task DoD"

  FM_HOME="$home" "$BRIEF_BIN" compact-scout sample-proj --scout >/dev/null
  scout_brief="$home/data/compact-scout/brief.md"
  fill_compact_brief "$scout_brief" "Investigate brief size." "Write findings to report.md."
  scout_bytes=$(LC_ALL=C wc -c < "$scout_brief" | tr -d '[:space:]')
  [ "$scout_bytes" -lt 4096 ] || fail "compact scout brief exceeded 4096 bytes: $scout_bytes"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$scout_brief" > "$TMP_ROOT/scout-rendered.md"
  assert_grep "This is a SCOUT task: the deliverable is a written report, not a PR." "$TMP_ROOT/scout-rendered.md" \
    "rendered scout launch contract includes scout Setup prose"

  pass "ship and scout scaffolds stay < 4 KB on disk while rendering the complete worker contract"
}

test_spawn_enforces_4kb_default_and_8kb_high_stakes_brief_cap() {
  local home="$TMP_ROOT/cap-home" proj="$TMP_ROOT/cap-home/projects/sample-proj" brief rc pad5k pad9k
  mkdir -p "$home/data" "$home/config" "$home/state" "$home/projects"
  fm_git_init_commit "$proj"
  printf -- '- sample-proj [direct-PR] - fixture (added 2026-12-01)\n' > "$home/data/projects.md"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf 'tmux\n' > "$home/config/runtime-backend"
  printf 'claude\n' > "$home/config/crew-harness"

  FM_HOME="$home" "$BRIEF_BIN" cap-task sample-proj --mode direct-PR >/dev/null
  brief="$home/data/cap-task/brief.md"
  pad5k=$(python3 -c 'print("Spec line. " * 260)')
  fill_compact_brief "$brief" "Ship bounded feature." "$pad5k"

  # 1. > 4096 B brief without --high-stakes-brief fails closed at spawn preflight.
  rc=0
  FM_GUARD_EVENT_LOG="$TMP_ROOT/guard-events.jsonl" FM_HOME="$home" "$SPAWN_BIN" cap-task "$proj" --mode direct-PR --yolo off --model claude-sonnet-4-6 \
    > "$TMP_ROOT/spawn1.out" 2> "$TMP_ROOT/spawn1.err" || rc=$?
  expect_code 1 "$rc" "5 KB compact brief without --high-stakes-brief must fail closed"
  assert_grep '4096 byte brief cap' "$TMP_ROOT/spawn1.err" "refusal cites 4096 byte brief cap"
  assert_grep '"guard":"spawn-brief-size-cap"' "$TMP_ROOT/guard-events.jsonl" "guard event recorded"

  # 2. > 8192 B brief fails closed even WITH --high-stakes-brief.
  pad9k=$(python3 -c 'print("Spec line. " * 680)')
  rm -f "$brief"
  FM_HOME="$home" "$BRIEF_BIN" cap-task sample-proj --mode direct-PR >/dev/null
  fill_compact_brief "$brief" "Ship bounded feature." "$pad9k"
  rc=0
  FM_HOME="$home" "$SPAWN_BIN" cap-task "$proj" --mode direct-PR --yolo off --high-stakes-brief --model claude-sonnet-4-6 \
    > "$TMP_ROOT/spawn2.out" 2> "$TMP_ROOT/spawn2.err" || rc=$?
  expect_code 1 "$rc" "9 KB compact brief must fail closed even with --high-stakes-brief"
  assert_grep '8192 byte brief cap' "$TMP_ROOT/spawn2.err" "refusal cites 8192 byte ceiling"

  pass "fm-spawn enforces 4096-byte default and 8192-byte --high-stakes-brief ceilings on fresh compact briefs"
}

count_lines() {  # <exact-line> <file>
  grep -cxF -- "$1" "$2" || true
}

test_compact_detection_ignores_authored_markdown_and_line_endings() {
  local home="$TMP_ROOT/detect-home" brief out="$TMP_ROOT/detect.md"
  mkdir -p "$home/data"
  FM_HOME="$home" "$BRIEF_BIN" detect-ship sample-proj --mode direct-PR >/dev/null
  brief="$home/data/detect-ship/brief.md"
  fill_compact_brief "$brief" "Ship it." "Keep it small."
  printf '\n# Home brief additions\nStanding additions.\n# Rules\nHome rule text.\n' >> "$brief"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief" > "$out"
  assert_grep "# Project memory" "$out" "a home addition holding # Rules must not turn off the worker contract"
  assert_grep "Home rule text." "$out" "the home addition must reach the worker"
  [ "$(count_lines '# Herdr lifecycle declaration - NOT ENABLED' "$out")" = 1 ] \
    || fail "the unenabled Herdr gate must render exactly once"
  assert_no_grep "Brief format: compact-v1" "$out" "the rendered contract must not read as a compact brief again"

  python3 -c 'import sys, pathlib; p = pathlib.Path(sys.argv[1]); p.write_bytes(p.read_bytes().replace(b"\n", b"\r\n"))' "$brief"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief" > "$out"
  assert_grep "# Project memory" "$out" "a CRLF compact brief must still render the worker contract"
  assert_grep "git checkout -b fm/detect-ship --" "$out" "a CRLF compact brief must keep its ship branch"
  pass "compact detection follows the Setup format line, not authored Markdown or line endings"
}

test_render_reads_only_unfenced_setup_and_keeps_authored_text() {
  local home="$TMP_ROOT/scope-home" brief out="$TMP_ROOT/scope.md" spec
  mkdir -p "$home/data"
  spec=$(printf '%s\n' 'Quote this sample brief:' '```' '# Setup' 'Herdr lifecycle: disabled' \
    'Delivery contract: mode=direct-PR' 'Ship branch: wrong/branch' '```' 'AFTER-FENCE-SPEC')
  FM_HOME="$home" "$BRIEF_BIN" scope-scout sample-proj --scout --herdr-lab >/dev/null
  brief="$home/data/scope-scout/brief.md"
  fill_compact_brief "$brief" "Inspect Herdr." "$spec"
  sed 's/^Herdr lifecycle: enabled$/&\
Use the staging fixture host./' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief" > "$out"
  assert_grep "AFTER-FENCE-SPEC" "$out" "a fenced # Setup example must not end the task section"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$out" "a quoted lifecycle line must not drop the isolation contract"
  assert_grep "1. Never push to any remote and never open a PR." "$out" "a quoted delivery contract must not turn a scout into a ship"
  assert_no_grep "git checkout -b" "$out" "a scout render must carry no ship branch step"
  assert_grep "Use the staging fixture host." "$out" "an authored Setup line must reach the worker"
  [ "$(count_lines 'This is a SCOUT task: the deliverable is a written report, not a PR.' "$brief")" = 1 ] \
    || fail "the on-disk scout Setup must carry the scout line dispatch routing reads"
  [ "$(count_lines 'This is a SCOUT task: the deliverable is a written report, not a PR.' "$out")" = 1 ] \
    || fail "the scout line must render exactly once"

  FM_HOME="$home" "$BRIEF_BIN" scope-ship sample-proj --mode no-mistakes --branch-prefix feat/ >/dev/null
  brief="$home/data/scope-ship/brief.md"
  fill_compact_brief "$brief" "Ship it." "$spec"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief" > "$out"
  assert_grep "git checkout -b feat/scope-ship --" "$out" "a quoted ship branch must not replace the Setup one"
  assert_grep "no-mistakes doctor" "$out" "a quoted delivery contract must not replace the Setup mode"
  assert_no_grep "git checkout -b wrong/branch" "$out" "a quoted ship branch must not become the branch step"
  pass "the render reads metadata only from unfenced Setup and keeps authored task and Setup text"
}

test_render_resolves_a_relative_brief_and_reports_read_failure() {
  local home="$TMP_ROOT/rel-home" out="$TMP_ROOT/rel.md" rc=0
  mkdir -p "$home/data"
  FM_HOME="$home" "$BRIEF_BIN" rel-task sample-proj --mode direct-PR >/dev/null
  (cd "$home/data/rel-task" && FM_HOME="$home" "$BRIEF_BIN" --render-launch brief.md) > "$out"
  assert_grep "$home/state/rel-task.status" "$out" "a relative brief path must still name its task status file"
  assert_grep "git checkout -b fm/rel-task --" "$out" "a relative brief path must keep its task branch"

  printf '# Task\nold brief\n# Rules\n1. Legacy rule.\n' > "$TMP_ROOT/legacy.md"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$TMP_ROOT/legacy.md" > "$out"
  cmp -s "$TMP_ROOT/legacy.md" "$out" || fail "a legacy brief must pass through unchanged"
  bash -c '. "$1/bin/fm-brief-contract-lib.sh"; fm_brief_render_worker_contract "$2"' _ "$ROOT" "$TMP_ROOT/absent.md" \
    > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable legacy brief must fail the render"
  pass "the render resolves a relative brief path and fails when the brief cannot be read"
}

test_compact_ship_and_scout_scaffolds_stay_under_4kb_and_render_full_contract
test_compact_detection_ignores_authored_markdown_and_line_endings
test_render_reads_only_unfenced_setup_and_keeps_authored_text
test_render_resolves_a_relative_brief_and_reports_read_failure
test_spawn_enforces_4kb_default_and_8kb_high_stakes_brief_cap
