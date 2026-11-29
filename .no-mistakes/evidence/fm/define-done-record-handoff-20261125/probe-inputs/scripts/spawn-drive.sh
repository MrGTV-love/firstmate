#!/usr/bin/env bash
# Drives the real bin/fm-spawn.sh fresh-spawn checks in a disposable home (tmux refuses, so no window is made).
W=$1
. "$W/tests/fm-task-delivery-helpers.sh"
rec=$(make_home evidence); IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
ev="$TMP_ROOT/events.jsonl"
show(){ sed "s#$home#<FM_HOME>#g; s#$TMP_ROOT#<TMP>#g" | grep -E 'warning|error|refus|conflict|invalid|Reviewed' | head -6; }
events(){ [ -f "$ev" ] && jq -c '{guard,decision}' "$ev" | sort -u; : > "$ev"; }

echo "## S-a: no-mistakes ship brief with no task DoD section (legacy)"
id=legacy-nm; write_brief "$home" "$id" no-mistakes
FM_GUARD_EVENT_LOG="$ev" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode no-mistakes --yolo off | show
echo "launch-brief written: $([ -e "$home/data/$id/launch-brief.md" ] && echo yes || echo no)"
echo "### plan builder on the same brief:"; bash "$W/bin/fm-dod-lib.sh" --verification-plan "$home/data/$id/brief.md" 2>&1 | sed "s#$home#<FM_HOME>#g" | head -2
events; echo

echo "## S-b: direct-PR ship brief with no task DoD section (warning has no plan clause)"
id=legacy-dpr; write_brief "$home" "$id" direct-PR
run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off | show; : > "$ev"; echo

echo "## S-c: brief with two DoD file lines naming different files"
id=dodfile-twins; FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1
fill_task_subsections "$home/data/$id/brief.md" "Fix the thing." "Keep it small."
fm_test_dod_item C1 > "$home/data/$id/a.md"; fm_test_dod_item C2 > "$home/data/$id/b.md"
add_dod_file_line "$home/data/$id/brief.md" "$home/data/$id/a.md"; add_dod_file_line "$home/data/$id/brief.md" "$home/data/$id/b.md"
FM_GUARD_EVENT_LOG="$ev" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off | show
echo "launch-brief written: $([ -e "$home/data/$id/launch-brief.md" ] && echo yes || echo no)"
echo "guard events:"; events; echo

echo "## S-d: review scout whose record file was deleted after scaffold"
mkdir -p "$home/data/reviewed"; printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$home/data/reviewed/brief.md"
id=review-gone; FM_HOME="$home" "$BRIEF" "$id" proj --scout --review-of reviewed >/dev/null 2>&1
fill_task_subsections "$home/data/$id/brief.md" "Review it." "Report."; fill_whole_dod "$home/data/$id/brief.md"
rm -f "$home/data/reviewed/brief.md"
FM_GUARD_EVENT_LOG="$ev" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout | show
echo "launch-brief written: $([ -e "$home/data/$id/launch-brief.md" ] && echo yes || echo no)"
echo "guard events:"; events
echo "### restore record and respawn:"
printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$home/data/reviewed/brief.md"
FM_GUARD_EVENT_LOG="$ev" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout | show
echo "launch-brief written: $([ -e "$home/data/$id/launch-brief.md" ] && echo yes || echo no)"
grep -h 'Reviewed task record' "$home/data/$id/launch-brief.md" | sed "s#$home#<FM_HOME>#g"
echo "guard events:"; events
echo; echo "## S-e: review scout with a relative record path"
id=review-rel; FM_HOME="$home" "$BRIEF" "$id" proj --scout --review-of reviewed >/dev/null 2>&1
fill_task_subsections "$home/data/$id/brief.md" "Review it." "Report."; fill_whole_dod "$home/data/$id/brief.md"
sed -i '' 's#^Reviewed task record: .*#Reviewed task record: data/reviewed/brief.md#' "$home/data/$id/brief.md"
run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout | show
rm -rf "$TMP_ROOT"
