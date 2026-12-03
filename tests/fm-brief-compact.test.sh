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

  mkdir -p "$TMP_ROOT/moved-data"
  FM_HOME="$home" FM_DATA_OVERRIDE="$TMP_ROOT/moved-data" "$BRIEF_BIN" --render-launch "$scout_brief" > "$TMP_ROOT/scout-moved.md" \
    || fail "a scout must render against a different data directory"
  assert_grep "$TMP_ROOT/moved-data/compact-scout/report.md" "$TMP_ROOT/scout-moved.md" "the scout report destination follows the launch data directory"
  assert_no_grep "$home/data/compact-scout/report.md" "$TMP_ROOT/scout-moved.md" "the scaffold persists no second report destination"
  pass "ship and scout scaffolds stay < 4 KB on disk while rendering the complete worker contract"
}

test_promoted_scout_drive_guidance_follows_the_launch_wait_setting() {
  local home="$TMP_ROOT/promoted-wait-home" brief out promoted_with flag
  mkdir -p "$home/data" "$home/config" "$home/state"
  FM_HOME="$home" "$BRIEF_BIN" promoted-wait sample-proj --scout >/dev/null
  brief="$home/data/promoted-wait/brief.md"
  fill_compact_brief "$brief" "Investigate then ship." "Write findings."
  cp "$brief" "$brief.scout"
  for promoted_with in off on; do
    cp "$brief.scout" "$brief"
    rm -f "$home/config/wait-no-turns"
    [ "$promoted_with" = off ] || : > "$home/config/wait-no-turns"
    {
      CONFIG="$home/config" bash -c '. "$1/bin/fm-dod-lib.sh"; d=$(fm_nm_driving_block none); printf "\n# Home brief additions\n\140\140\140\n# Current delivery mode contract\nThis task is now kind=ship with mode=no-mistakes.\n# Definition of done\n%s\nFENCED EXAMPLE MIDDLE\n%s\n\140\140\140\n" "$(printf "%s\n" "$d" | head -n 1)" "$(printf "%s\n" "$d" | tail -n 1)"' _ "$ROOT"
      printf '\n# Current delivery mode contract\nThis task is now kind=ship with mode=no-mistakes.\n'
      CONFIG="$home/config" bash -c '. "$1/bin/fm-dod-lib.sh"; fm_dod_block no-mistakes promoted-wait fm/promoted-wait none "" "" "$2"' _ "$ROOT" "$brief.scout"
      printf '\n## Progress note (relaunch)\n\nNOTE AFTER THE CONTRACT\n'
      printf 'You drive no-mistakes by responding to its gates, not by implementing fixes.\n'
    } >> "$brief"
    for flag in off on; do
      rm -f "$home/config/wait-no-turns"
      [ "$flag" = off ] || : > "$home/config/wait-no-turns"
      out=$(FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief") || fail "promoted scout must render"
      if [ "$flag" = on ]; then
        assert_contains "$out" "Drive the run with ONE foreground" "promoted $promoted_with, launched on: foreground drive"
        assert_not_contains "$out" "So background the drive call instead" "promoted $promoted_with, launched on: no background drive"
      else
        assert_contains "$out" "So background the drive call instead" "promoted $promoted_with, launched off: background drive"
        assert_not_contains "$out" "Drive the run with ONE foreground" "promoted $promoted_with, launched off: no foreground drive"
      fi
      assert_contains "$out" "FENCED EXAMPLE MIDDLE" "a fenced promotion example before the real contract stays verbatim"
      assert_contains "$out" "NOTE AFTER THE CONTRACT"$'\n'"You drive no-mistakes by responding" "a later note quoting the contract survives verbatim"
    done
  done
  pass "a promoted scout's drive guidance follows the launch-time wait-no-turns setting"
}

test_unclosed_fence_hiding_compact_setup_refuses_and_equals_filenames_render() {
  local home="$TMP_ROOT/fence-home" brief out
  mkdir -p "$home/data" "$home/config" "$home/state"
  FM_HOME="$home" "$BRIEF_BIN" fenced-scout sample-proj --scout >/dev/null
  brief="$home/data/fenced-scout/brief.md"
  fill_compact_brief "$brief" "Investigate fences." "Write findings."

  cp "$brief" "$home/data/fenced-scout/brief=copy.md"
  out=$(cd "$home/data/fenced-scout" && FM_HOME="$home" "$BRIEF_BIN" --render-launch brief=copy.md < /dev/null) \
    || fail "a relative brief filename containing = must render"
  assert_contains "$out" "# Firstmate instruction inbox" "a filename containing = is read as a file"

  { printf '```\n'; cat "$brief"; } > "$brief.open"
  if FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief.open" > "$home/open.out" 2> "$home/open.err"; then
    fail "an unclosed fence hiding compact Setup must refuse the render"
  fi
  assert_grep 'unclosed Markdown fence hides compact # Setup' "$home/open.err" "the refusal names the cause"
  if bash -c '. "$1/bin/fm-brief-contract-lib.sh"; fm_brief_relaunch_admission "$2" fenced-scout scout /dev/null "$1"' \
    _ "$ROOT" "$brief.open" 2> "$home/admit.err"; then
    fail "an unclosed fence hiding compact Setup must refuse relaunch admission"
  fi

  { printf '```\n'; cat "$brief"; printf '```\n'; } > "$brief.closed"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$brief.closed" > "$home/closed.out" \
    || fail "a legacy brief with a closed fenced compact example must pass through"
  cmp -s "$brief.closed" "$home/closed.out" || fail "legacy passthrough must stay byte-exact"
  pass "an unclosed fence hiding compact Setup refuses, and filenames containing = render"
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
  FM_HOME="$home" "$BRIEF_BIN" rel-nm sample-proj --mode no-mistakes >/dev/null
  (cd "$home/data/rel-nm" && FM_HOME="$home" "$BRIEF_BIN" --render-launch brief.md) > "$out"
  assert_grep "$home/data/rel-nm/verification-plan.md" "$out" "a relative brief path must place the verification plan beside the brief"
  assert_no_grep "brief.md/verification-plan.md" "$out" "the verification plan must not sit under the brief file"

  printf '# Task\nold brief\n# Rules\n1. Legacy rule.\n' > "$TMP_ROOT/legacy.md"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$TMP_ROOT/legacy.md" > "$out"
  cmp -s "$TMP_ROOT/legacy.md" "$out" || fail "a legacy brief must pass through unchanged"
  printf '# Task\r\nold brief\r\n# Rules\r\n1. Legacy rule.' > "$TMP_ROOT/legacy-crlf.md"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$TMP_ROOT/legacy-crlf.md" > "$out"
  cmp -s "$TMP_ROOT/legacy-crlf.md" "$out" \
    || fail "a legacy brief must keep its carriage returns and its missing final newline"

  mkdir -p "$home/state" "$home/alt-state" "$home/alt-data"
  home=$(cd "$home" && pwd -P)
  (cd "$home/.." && FM_HOME=rel-home "$BRIEF_BIN" --render-launch rel-home/data/rel-task/brief.md) > "$out"
  assert_grep "$home/state/rel-task.status" "$out" "a relative FM_HOME must render an absolute status path"
  ! sed "s|$home/||g" "$out" | grep -qF 'rel-home/' || fail "a relative FM_HOME path reached the worker contract"
  (cd "$home" && FM_HOME="$home" FM_STATE_OVERRIDE=alt-state FM_DATA_OVERRIDE=alt-data FM_CONFIG_OVERRIDE=alt-config \
    "$BRIEF_BIN" --render-launch data/rel-nm/brief.md) > "$out"
  assert_grep "$home/alt-state/rel-nm.status" "$out" "a relative state override must render an absolute status path"
  assert_grep "$home/alt-data/rel-nm/" "$out" "a relative data override must render absolute data paths"
  assert_grep "$home/alt-config/fleet-ledger" "$out" "a relative config override must render an absolute config path"
  ! sed "s|$home/alt-||g" "$out" | grep -qE 'alt-(state|data|config)' \
    || fail "a relative state, data, or config override path reached the worker contract"
  bash -c '. "$1/bin/fm-brief-contract-lib.sh"; fm_brief_render_worker_contract "$2"' _ "$ROOT" "$TMP_ROOT/absent.md" \
    > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable legacy brief must fail the render"
  pass "the render resolves relative brief, home, and override paths, keeps legacy bytes, and fails when the brief cannot be read"
}

expect_render_refusal() {  # <home> <brief> <label> <expected-stderr-text>
  local out="$TMP_ROOT/refusal.out" err="$TMP_ROOT/refusal.err" rc=0
  FM_HOME="$1" "$BRIEF_BIN" --render-launch "$2" > "$out" 2> "$err" || rc=$?
  [ "$rc" -ne 0 ] || fail "$3: the render must refuse"
  [ ! -s "$out" ] || fail "$3: a refused render must print no contract"
  assert_grep "$4" "$err" "$3: the refusal must name the Setup problem"
}

test_render_refuses_a_compact_brief_with_invalid_setup_metadata() {
  local home="$TMP_ROOT/strict-home" ship scout bad label edit expect
  mkdir -p "$home/data"
  FM_HOME="$home" "$BRIEF_BIN" strict-ship sample-proj --mode direct-PR >/dev/null
  ship="$home/data/strict-ship/brief.md"
  fill_compact_brief "$ship" "Ship it." "Keep it small."
  FM_HOME="$home" "$BRIEF_BIN" strict-scout sample-proj --scout >/dev/null
  scout="$home/data/strict-scout/brief.md"
  fill_compact_brief "$scout" "Look at it." "Report it."
  bad="$TMP_ROOT/strict-bad.md"

  while IFS='|' read -r label edit expect; do
    [ -n "$label" ] || continue
    sed "$edit" "$ship" > "$bad"
    expect_render_refusal "$home" "$bad" "$label" "$expect"
  done <<'ROWS'
a ship without its delivery contract|/^Delivery contract: /d|exactly one kind line
an unknown mode|s/^Delivery contract: .*/Delivery contract: mode=nope/|unknown delivery mode
an unknown forge|s/^Delivery contract: .*/& forge=gitlab/|unknown forge
a ship without its branch|/^Ship branch: /d|Ship branch: <valid git branch>
an invalid ship branch|s/^Ship branch: .*/Ship branch: bad..name/|Ship branch: <valid git branch>
a missing Herdr lifecycle|/^Herdr lifecycle: /d|Herdr lifecycle: enabled
an unknown Herdr lifecycle|s/^Herdr lifecycle: .*/Herdr lifecycle: maybe/|Herdr lifecycle: enabled
a gerrit stack shape|s/^Delivery contract: .*/& forge=gerrit shape=stack/|only shape=squash is supported
an unknown gerrit shape|s/^Delivery contract: .*/& forge=gerrit shape=chain/|only shape=squash is supported
duplicate conflicting gerrit shape tokens|s/^Delivery contract: .*/& forge=gerrit shape=stack shape=squash/|only shape=squash is supported
duplicate identical gerrit shape tokens|s/^Delivery contract: .*/& forge=gerrit shape=squash shape=squash/|multiple shape= tokens
an empty gerrit shape token|s/^Delivery contract: .*/& forge=gerrit shape=/|only shape=squash is supported
a shape token without forge=gerrit|s/^Delivery contract: .*/& shape=squash/|without forge=gerrit
ROWS
  for edit in 's/^Delivery contract: .*/& forge=gerrit shape=squash/' 's/^Delivery contract: .*/& forge=gerrit/'; do
    sed "$edit" "$ship" > "$bad"
    FM_HOME="$home" "$BRIEF_BIN" --render-launch "$bad" > "$TMP_ROOT/shape.out" 2> "$TMP_ROOT/shape.err" \
      || fail "a gerrit contract with a squash or omitted shape must render: $(cat "$TMP_ROOT/shape.err")"
    assert_grep "refs/for/" "$TMP_ROOT/shape.out" "a gerrit contract must render its publish step"
  done
  while IFS='|' read -r label edit expect; do
    [ -n "$label" ] || continue
    { cat "$scout"; printf '\n# Current delivery mode contract\nDelivery contract: mode=direct-PR%s\nShip branch: fm/strict-scout\n' "$edit"; } > "$bad"
    expect_render_refusal "$home" "$bad" "$label" "$expect"
  done <<'ROWS'
a promoted scout with a gerrit stack shape| forge=gerrit shape=stack|only shape=squash is supported
a promoted scout with duplicate shape tokens| forge=gerrit shape=squash shape=squash|multiple shape= tokens
a promoted scout with an empty shape token| forge=gerrit shape=|only shape=squash is supported
a promoted scout with a shape and no gerrit forge| shape=squash|without forge=gerrit
ROWS
  for edit in ' forge=gerrit shape=squash' ''; do
    { cat "$scout"; printf '\n# Current delivery mode contract\nDelivery contract: mode=direct-PR%s\nShip branch: fm/strict-scout\n' "$edit"; } > "$bad"
    FM_HOME="$home" "$BRIEF_BIN" --render-launch "$bad" > "$TMP_ROOT/shape.out" 2> "$TMP_ROOT/shape.err" \
      || fail "a promoted scout with a squash or omitted shape must render: $(cat "$TMP_ROOT/shape.err")"
  done
  { cat "$scout"; printf '\n# Home brief additions\nDelivery contract: project policy\n\n# Current delivery mode contract\nDelivery contract: mode=direct-PR forge=gerrit shape=stack\nShip branch: fm/strict-scout\n'; } > "$bad"
  expect_render_refusal "$home" "$bad" "a promoted scout with an earlier Delivery contract prose line and an appended stack shape" "only shape=squash is supported"
  { cat "$scout"; printf '\n# Home brief additions\nDelivery contract: project policy\n\n# Current delivery mode contract\nDelivery contract: mode=direct-PR\nShip branch: fm/strict-scout\n'; } > "$bad"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$bad" > "$TMP_ROOT/shape.out" 2> "$TMP_ROOT/shape.err" \
    || fail "a promoted scout with an earlier Delivery contract prose line and valid appended contract must render: $(cat "$TMP_ROOT/shape.err")"
  { cat "$scout"; printf '\n# Home brief additions\nDelivery contract: mode=direct-PR forge=gerrit shape=stack\n'; } > "$bad"
  FM_HOME="$home" "$BRIEF_BIN" --render-launch "$bad" > "$TMP_ROOT/shape.out" 2> "$TMP_ROOT/shape.err" \
    || fail "an authored example contract before any promotion must not reject a scout: $(cat "$TMP_ROOT/shape.err")"
  { cat "$scout"; printf '\n# Home brief additions\nDelivery contract: mode=local-only\n\n# Current delivery mode contract\nDelivery contract: mode=direct-PR forge=gerrit shape=stack\nShip branch: fm/strict-scout\n'; } > "$bad"
  expect_render_refusal "$home" "$bad" "a promoted scout whose generated contract carries a stack shape beside an authored example" "only shape=squash is supported"
  { printf '# Task\n\n# Setup\nauthored\n\n'; cat "$ship"; } > "$bad"
  expect_render_refusal "$home" "$bad" "an authored unfenced # Setup before the scaffold Setup" "unfenced '# Setup' sections"
  awk '{ print } /^Ship branch: / { print "This is a SCOUT task: the deliverable is a written report, not a PR." }' "$ship" > "$bad"
  expect_render_refusal "$home" "$bad" "a ship that also carries the scout line" "exactly one kind line"
  sed '/^This is a SCOUT task: /d' "$scout" > "$bad"
  expect_render_refusal "$home" "$bad" "a scout without its scout line" "exactly one kind line"
  pass "the render refuses a compact brief whose Setup kind, mode, forge, shape, branch, Herdr lifecycle, or promoted ship contract shape is missing or invalid"
}

run_admission_spawn() {  # <home> <proj> <task-id> <spawn-args...>: stderr of a spawn that must refuse
  local home=$1 proj=$2 id=$3 rc=0
  shift 3
  FM_HOME="$home" "$SPAWN_BIN" "$id" "$proj" --yolo off --model claude-sonnet-4-6 "$@" \
    > /dev/null 2> "$TMP_ROOT/admission.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "$id: spawn $* must refuse"
  [ ! -e "$home/state/$id.meta" ] || fail "$id: a refused spawn must record no task"
}

test_spawn_admits_a_compact_brief_only_on_its_own_setup_metadata() {
  local home="$TMP_ROOT/admit-home" proj="$TMP_ROOT/admit-home/projects/sample-proj" brief spec
  mkdir -p "$home/data" "$home/config" "$home/state" "$home/projects"
  fm_git_init_commit "$proj"
  printf -- '- sample-proj [direct-PR] - fixture (added 2026-12-01)\n' > "$home/data/projects.md"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf 'tmux\n' > "$home/config/runtime-backend"
  printf 'claude\n' > "$home/config/crew-harness"

  FM_HOME="$home" "$BRIEF_BIN" admit-nocontract sample-proj --mode direct-PR >/dev/null
  brief="$home/data/admit-nocontract/brief.md"
  fill_compact_brief "$brief" "Ship it." "Keep it small."
  sed '/^Delivery contract: /d' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
  run_admission_spawn "$home" "$proj" admit-nocontract --mode direct-PR
  assert_grep "exactly one kind line" "$TMP_ROOT/admission.err" "a compact ship brief without a delivery contract must refuse"
  assert_no_grep "records no delivery contract line" "$TMP_ROOT/admission.err" "a compact brief must not take the legacy warning path"

  FM_HOME="$home" "$BRIEF_BIN" admit-scout sample-proj --scout >/dev/null
  brief="$home/data/admit-scout/brief.md"
  fill_compact_brief "$brief" "Look at it." "Report it."
  run_admission_spawn "$home" "$proj" admit-scout --mode direct-PR
  assert_grep "compact scout brief but this launch is a ship task" "$TMP_ROOT/admission.err" \
    "a fresh ship spawn must refuse a compact scout brief"

  spec=$(printf '%s\n' 'Quote this sample:' '```' \
    'You are in a disposable git worktree of x, at a detached HEAD on a clean copy of its base branch.' \
    'Base branch: sample-base' \
    'Delivery contract: mode=local-only upstream-consent=github.com/sample/quoted' \
    'Ship branch: wrong/branch' '```')
  FM_HOME="$home" "$BRIEF_BIN" admit-fenced sample-proj --mode direct-PR >/dev/null
  brief="$home/data/admit-fenced/brief.md"
  fill_compact_brief "$brief" "Ship it." "$spec"
  run_admission_spawn "$home" "$proj" admit-fenced --mode local-only
  assert_grep "the brief says mode=direct-PR but this spawn passed --mode local-only" "$TMP_ROOT/admission.err" \
    "a spawn flag matching only the fenced example must refuse on the Setup mode"
  run_admission_spawn "$home" "$proj" admit-fenced --mode direct-PR --upstream-consent github.com/sample/quoted
  assert_grep "records upstream-consent=none but this spawn passed github.com/sample/quoted" "$TMP_ROOT/admission.err" \
    "a fenced consent token must not authorize the spawn"
  assert_no_grep "delivery mismatch" "$TMP_ROOT/admission.err" "a fenced mode must not override the Setup mode"
  assert_no_grep "branch mismatch" "$TMP_ROOT/admission.err" "a fenced ship branch must not override the Setup branch"
  assert_no_grep "Base branch" "$TMP_ROOT/admission.err" "a fenced base branch must not be required of the spawn"
  pass "fm-spawn admits a compact brief on the same unfenced Setup metadata the render reads and refuses a kind mismatch"
}

test_scaffold_refuses_upstream_consent_on_local_only() {
  local home="$TMP_ROOT/consent-home" out rc=0
  mkdir -p "$home/data"
  out=$(FM_HOME="$home" "$BRIEF_BIN" consent-local sample-proj --mode local-only --upstream-consent github.com/sample/repo 2>&1) || rc=$?
  expect_code 1 "$rc" "local-only with --upstream-consent must be refused: $out"
  assert_contains "$out" "local-only never performs" "the refusal must name the publication local-only never performs"
  [ ! -e "$home/data/consent-local/brief.md" ] || fail "a refused scaffold left a brief behind"
  pass "fm-brief.sh refuses --upstream-consent on a local-only brief"
}

test_spawn_relaunch_refuses_a_compact_brief_whose_base_branch_drifted() {
  (
    # shellcheck source=tests/fm-control-relaunch-helpers.sh
    . "$ROOT/tests/fm-control-relaunch-helpers.sh"
    local dir out rc brief
    dir=$(new_case basedrift rl43)
    add_ship_task "$dir" rl43 claude
    brief="$dir/home/data/rl43/brief.md"
    rm -f "$brief"
    FM_HOME="$dir/home" "$BRIEF" rl43 proj --mode no-mistakes --base-branch release/1 >/dev/null \
      || fail "could not scaffold the compact brief"
    sed -e 's/{TASK}/Exercise relaunch behavior./' -e 's/{FIRSTMATE_SPEC}/Keep the recorded base./' "$brief" > "$brief.new" \
      && mv "$brief.new" "$brief"
    printf 'base_branch=release/1\n' >> "$dir/home/state/rl43.meta"
    printf 'zsh' > "$dir/fake/command"
    out=$(run_spawn "$dir" rl43 --relaunch) || fail "a relaunch on the recorded base must succeed: $out"
    assert_contains "$out" "spawned rl43" "the matching relaunch should complete"
    printf 'zsh' > "$dir/fake/command"
    awk '{ print } /^Base branch: / { print }' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
    out=$(run_spawn "$dir" rl43 --relaunch) || fail "a repeated identical Base branch line must still relaunch: $out"

    printf 'zsh' > "$dir/fake/command"
    sed 's|^Base branch: .*|Base branch: release/2|' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
    out=$(run_spawn "$dir" rl43 --relaunch); rc=$?
    expect_code 1 "$rc" "a changed Base branch must refuse the relaunch: $out"
    assert_contains "$out" "admitted on (release/1)" "the refusal should name the recorded base"
    assert_no_grep "release/2" "$dir/home/data/rl43/launch-brief.md" "a refused relaunch must not render the drifted base"

    printf 'claude' > "$dir/fake/command"
    cp "$brief" "$dir/brief.before"
    out=$(run_control "$dir" rl43 relaunch --note "pick up where the last worker stopped" 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "a control relaunch on a drifted Base branch must refuse: $out"
    assert_contains "$out" "admitted on (release/1)" "the control refusal should name the recorded base"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "the drifted-base refusal stopped the running agent"
    cmp -s "$brief" "$dir/brief.before" || fail "the drifted-base refusal rewrote the task's instructions"
    printf 'zsh' > "$dir/fake/command"

    sed 's|^Base branch: .*|Base branch: release/1|' "$brief" > "$dir/brief.valid"
    while IFS='|' read -r label edit expect; do
      [ -n "$label" ] || continue
      sed "$edit" "$dir/brief.valid" > "$brief"
      printf 'claude' > "$dir/fake/command"
      out=$(run_control "$dir" rl43 relaunch --note "pick up where the last worker stopped" 2>&1); rc=$?
      [ "$rc" -ne 0 ] || fail "control relaunch with $label must refuse: $out"
      assert_contains "$out" "$expect" "control relaunch refusal for $label"
      [ "$(cat "$dir/fake/command")" = claude ] || fail "control relaunch for $label stopped the running agent"
    done <<'ROWS'
an unknown mode|s/^Delivery contract: .*/Delivery contract: mode=invalid/|unknown delivery mode
an unknown forge|s/^Delivery contract: .*/& forge=bogus/|unknown forge
an empty forge token|s/^Delivery contract: .*/& forge=/|empty forge= token
a mismatched recorded mode|s/^Delivery contract: .*/Delivery contract: mode=direct-PR/|the brief says mode=direct-PR
a mismatched recorded ship branch|s/^Ship branch: .*/Ship branch: fm\/other/|the brief says branch=fm/other
ROWS
    cp "$dir/brief.valid" "$brief"
    printf 'zsh' > "$dir/fake/command"

    sed '/^Base branch: /d' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
    out=$(run_spawn "$dir" rl43 --relaunch); rc=$?
    expect_code 1 "$rc" "a removed Base branch must refuse the relaunch: $out"
    assert_contains "$out" "admitted on (release/1)" "the refusal should name the recorded base"

    cp "$brief" "$dir/brief.ship"
    rm -f "$brief"
    FM_HOME="$dir/home" "$BRIEF" rl43 proj --scout --base-branch release/1 >/dev/null \
      || fail "could not scaffold the compact scout brief"
    sed -e 's/{TASK}/Exercise relaunch behavior./' -e 's/{FIRSTMATE_SPEC}/Keep the recorded base./' "$brief" > "$brief.new" \
      && mv "$brief.new" "$brief"
    printf '\n# Home brief additions\nDelivery contract: project policy\n\n# Current delivery mode contract\nDelivery contract: mode=no-mistakes forge=gerrit shape=stack\nShip branch: fm/rl43\n' >> "$brief"
    printf 'claude' > "$dir/fake/command"
    out=$(run_control "$dir" rl43 relaunch --note "pick up where the last worker stopped" 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "control relaunch on promoted scout with earlier prose line and appended shape=stack must refuse: $out"
    assert_contains "$out" "only shape=squash is supported" "the control relaunch refusal should name the appended shape"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "promoted scout shape refusal stopped the running agent"
    printf 'zsh' > "$dir/fake/command"
    out=$(run_spawn "$dir" rl43 --relaunch); rc=$?
    expect_code 1 "$rc" "a promoted scout whose appended contract carries shape=stack must refuse the relaunch: $out"
    assert_contains "$out" "only shape=squash is supported" "the relaunch refusal should name the appended shape"
    cp "$dir/brief.ship" "$brief"
    sed '/^Base branch: /d' "$brief" > "$brief.new" && mv "$brief.new" "$brief"

    grep -v '^base_branch=' "$dir/home/state/rl43.meta" > "$dir/home/state/rl43.meta.new" \
      && mv "$dir/home/state/rl43.meta.new" "$dir/home/state/rl43.meta"
    out=$(run_spawn "$dir" rl43 --relaunch) || fail "a relaunch with no recorded and no brief base must succeed: $out"
    printf 'zsh' > "$dir/fake/command"
    awk '{ print } /^Ship branch: / { print "Base branch: release/2" }' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
    out=$(run_spawn "$dir" rl43 --relaunch); rc=$?
    expect_code 1 "$rc" "a Base branch added after admission must refuse the relaunch: $out"
    assert_contains "$out" "admitted on (none" "the refusal should say no base was recorded"
  ) || exit 1
  pass "fm-spawn --relaunch and fm-control relaunch: a compact brief must still record the base branch the task was admitted on, checked before the worker stops"
}

test_compact_ship_and_scout_scaffolds_stay_under_4kb_and_render_full_contract
test_promoted_scout_drive_guidance_follows_the_launch_wait_setting
test_unclosed_fence_hiding_compact_setup_refuses_and_equals_filenames_render
test_compact_detection_ignores_authored_markdown_and_line_endings
test_render_reads_only_unfenced_setup_and_keeps_authored_text
test_render_resolves_a_relative_brief_and_reports_read_failure
test_spawn_enforces_4kb_default_and_8kb_high_stakes_brief_cap
test_render_refuses_a_compact_brief_with_invalid_setup_metadata
test_spawn_admits_a_compact_brief_only_on_its_own_setup_metadata
test_scaffold_refuses_upstream_consent_on_local_only
test_spawn_relaunch_refuses_a_compact_brief_whose_base_branch_drifted
