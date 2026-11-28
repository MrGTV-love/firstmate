#!/usr/bin/env bash
. "$(dirname "$0")/drive-spawn.sh"
D=$FM_HOME/data
: > "$EVENTS"
echo "### O: ship brief with a blank ### Out of scope list (kept main decision: accepted)"
"$ROOT/bin/fm-brief.sh" oos-blank proj --mode direct-PR >/dev/null; fill $D/oos-blank/brief.md
awk '$0=="None." && prev=="### Out of scope" {prev=$0; next} {print; prev=$0}' $D/oos-blank/brief.md > x.$$ && mv x.$$ $D/oos-blank/brief.md
echo "--- the Out of scope subsection as spawned ---"; awk '/^### Out of scope/{p=1} p{print; if(++n>3) exit}' $D/oos-blank/brief.md
spawn oos-blank --mode direct-PR --yolo off
echo "### P: relative Reviewed task record plus leftover {TASK}/{FIRSTMATE_SPEC} placeholders (both guards deny)"
mkdir -p $D/rw; printf '# Task\n## Firstmate spec\nBuild it.\n' > $D/rw/brief.md
"$ROOT/bin/fm-brief.sh" rv-mixed proj --scout --review-of rw >/dev/null
sed -i '' 's#^Reviewed task record: .*#Reviewed task record: data/rw/brief.md#' $D/rv-mixed/brief.md
echo "\$ bin/fm-spawn.sh rv-mixed ... --scout   (full refusal, placeholder lines included)"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS FM_HOME="$FM_HOME" FM_GUARD_EVENT_LOG="$EVENTS" FM_MEMORY_GUARD_BIN=/usr/bin/true \
  FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-spawn.sh" rv-mixed "$FM_HOME/projects/proj" claude --scout 2>&1 | sed -n '/cannot be dispatched\|still contains/,/^error: repair: a/p' | cut -c1-240
echo "launch-brief written: $(test -e $D/rv-mixed/launch-brief.md && echo yes || echo no)"
echo
echo "### Q: --verification-plan on a brief whose DoD file line is relative"
printf '# Task\n## Firstmate spec\nDo it.\n## Definition Of Done (task)\nDoD file: data/crit.md\n## How You'"'"'re Graded\nAll pass.\n' > $D/rel-plan.md
echo "\$ bash bin/fm-dod-lib.sh --verification-plan data/rel-plan.md"
(cd "$FM_HOME" && bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan data/rel-plan.md 2>&1 | head -3; echo "exit=${PIPESTATUS[0]}")
echo
echo "### brief-guard events (guard decision task)"
jq -r 'select(.guard|test("dod|review")) | [.guard,.decision,.task] | @tsv' "$EVENTS"
