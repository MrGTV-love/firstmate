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

test_compact_ship_and_scout_scaffolds_stay_under_4kb_and_render_full_contract
test_spawn_enforces_4kb_default_and_8kb_high_stakes_brief_cap
