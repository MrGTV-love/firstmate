#!/usr/bin/env bash
W=$1
. "$W/tests/fm-task-delivery-helpers.sh"
rec=$(make_home oos); IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
id=blank-oos; FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1
fill_task_subsections "$home/data/$id/brief.md" "Fix the thing." "Keep it small."
fill_whole_dod "$home/data/$id/brief.md"
# blank the Out of scope list the fixture filled with None.
awk 'prev == "### Out of scope" && $0 == "None." { prev=$0; next } { print; prev=$0 }' "$home/data/$id/brief.md" > "$home/data/$id/b" && mv "$home/data/$id/b" "$home/data/$id/brief.md"
echo "--- Out of scope section of brief:"; awk '/^### Out of scope/{f=1} f&&/^#/&&!/Out of scope/{exit} f' "$home/data/$id/brief.md"
out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
printf '%s\n' "$out" | sed "s#$home#<FM_HOME>#g" | grep -Ei 'error|refus|cannot be dispatched|out of scope' | head -5
echo "launch-brief written: $([ -e "$home/data/$id/launch-brief.md" ] && echo yes || echo no)"
rm -rf "$TMP_ROOT"
