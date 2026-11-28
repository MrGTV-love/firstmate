#!/usr/bin/env bash
. "$(dirname "$0")/drive-spawn.sh"
D=$FM_HOME/data
REC=$D/reviewed-work/brief.md
: > "$EVENTS"
echo "### A: record deleted after scaffold"
"$ROOT/bin/fm-brief.sh" rv-gone proj --scout --review-of reviewed-work >/dev/null; fill $D/rv-gone/brief.md
mv "$REC" "$REC.bak"; spawn rv-gone --scout
echo "### B: record emptied"
: > "$REC"; spawn rv-gone --scout
mv "$REC.bak" "$REC"
echo "### C: relative record path"
"$ROOT/bin/fm-brief.sh" rv-rel proj --scout --review-of reviewed-work >/dev/null; fill $D/rv-rel/brief.md
sed -i '' 's#^Reviewed task record: .*#Reviewed task record: data/reviewed-work/brief.md#' $D/rv-rel/brief.md
spawn rv-rel --scout
echo "### D: two disagreeing record lines"
"$ROOT/bin/fm-brief.sh" rv-twins proj --scout --review-of reviewed-work >/dev/null; fill $D/rv-twins/brief.md
awk '/^Reviewed task record:/ && !d {print; print "Reviewed task record: none"; d=1; next} {print}' $D/rv-twins/brief.md > x.$$ && mv x.$$ $D/rv-twins/brief.md
spawn rv-twins --scout
echo "### E: sound record (restored)"
spawn rv-gone --scout
grep '^Reviewed task record' $D/rv-gone/launch-brief.md 2>/dev/null
echo "### F: none"
"$ROOT/bin/fm-brief.sh" rv-none proj --scout --review-of none >/dev/null; fill $D/rv-none/brief.md
spawn rv-none --scout
echo "### G: plain scout, no record line"
"$ROOT/bin/fm-brief.sh" rv-plain proj --scout >/dev/null; fill $D/rv-plain/brief.md
spawn rv-plain --scout
echo "### guard events (guard decision task)"
jq -r '[.guard,.decision,.task, (.source_ok // .sourceOk // "" | tostring)] | @tsv' "$EVENTS"
