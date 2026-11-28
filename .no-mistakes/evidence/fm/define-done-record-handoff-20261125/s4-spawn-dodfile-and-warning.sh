#!/usr/bin/env bash
. "$(dirname "$0")/drive-spawn.sh"
D=$FM_HOME/data
: > "$EVENTS"
crit() { printf '## Definition Of Done\n### Mandatory items\n%s\n' "$1 Source: captain. Expected: works. Verify: run. Edge/negative: refused. Evidence place: log. Authority: grader"; }
adddod() { awk -v l="DoD file: $2" '{print} $0=="## Definition Of Done (task)"{print l}' "$1" > "$1.n" && mv "$1.n" "$1"; }
mkdir -p $D/crit; crit C1 > $D/crit/one.md; crit C2 > $D/crit/two.md
echo "### H: one DoD file line naming a finished file (control)"
"$ROOT/bin/fm-brief.sh" df-one proj --mode direct-PR >/dev/null; fill $D/df-one/brief.md; adddod $D/df-one/brief.md $D/crit/one.md
spawn df-one --mode direct-PR --yolo off
echo "### I: two DoD file lines naming different files"
"$ROOT/bin/fm-brief.sh" df-twins proj --mode direct-PR >/dev/null; fill $D/df-twins/brief.md; adddod $D/df-twins/brief.md $D/crit/two.md; adddod $D/df-twins/brief.md $D/crit/one.md
spawn df-twins --mode direct-PR --yolo off
echo "### J: a relative DoD file line"
"$ROOT/bin/fm-brief.sh" df-rel proj --mode direct-PR >/dev/null; fill $D/df-rel/brief.md; adddod $D/df-rel/brief.md data/crit/one.md
spawn df-rel --mode direct-PR --yolo off
echo "### K: same file named twice (not a conflict)"
"$ROOT/bin/fm-brief.sh" df-dup proj --mode direct-PR >/dev/null; fill $D/df-dup/brief.md; adddod $D/df-dup/brief.md $D/crit/one.md; adddod $D/df-dup/brief.md $D/crit/one.md
spawn df-dup --mode direct-PR --yolo off
echo "### L: leftover placeholder plus two DoD file lines (both guards deny)"
"$ROOT/bin/fm-brief.sh" df-mixed proj --mode direct-PR >/dev/null; adddod $D/df-mixed/brief.md $D/crit/two.md; adddod $D/df-mixed/brief.md $D/crit/one.md
spawn df-mixed --mode direct-PR --yolo off
echo "### M: no-mistakes ship brief with no task DoD section"
mkdir -p $D/nm-legacy; printf 'You are a crewmate.\n\n# Task\n## Captain'\''s intent\nDo it.\n\n## Firstmate spec\nKeep it small.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' > $D/nm-legacy/brief.md
spawn nm-legacy --mode no-mistakes --yolo off
echo "### N: direct-PR ship brief with no task DoD section (old warning kept)"
mkdir -p $D/pr-legacy; printf 'You are a crewmate.\n\n# Task\n## Captain'\''s intent\nDo it.\n\n## Firstmate spec\nKeep it small.\n\n# Definition of done\nDelivery contract: mode=direct-PR\n' > $D/pr-legacy/brief.md
spawn pr-legacy --mode direct-PR --yolo off
echo "### guard events for the brief guards"
jq -r 'select(.guard|test("dod|review")) | [.guard,.decision,.task,(.source_ok|tostring)] | @tsv' "$EVENTS"
