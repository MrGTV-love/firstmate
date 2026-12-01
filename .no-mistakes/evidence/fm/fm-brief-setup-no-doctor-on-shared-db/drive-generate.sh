#!/usr/bin/env bash
# Generates real briefs with bin/fm-brief.sh on base and head in scratch homes.
# The diff replaces the scratch home with HOME and each source tree root with TREE.
# Usage: drive-generate.sh <scratch> <head-tree> <evidence-dir>
set -u
S=$1; HEAD_TREE=$2; EV=$3
gen() {
  local tree=$1 label=$2 home="$S/home-$2" id mode forge
  mkdir -p "$home/data" "$home/config" "$home/state"
  while IFS='|' read -r id mode forge; do
    env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_PROJECTS_OVERRIDE \
      FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FM_STATE_OVERRIDE="$home/state" \
      "$tree/bin/fm-brief.sh" "$id" demo --mode "$mode" --forge "$forge" >"$S/gen-$label-$id.out" 2>&1 || { echo "GEN FAIL $label $id rc=$?"; cat "$S/gen-$label-$id.out"; }
    [ -s "$home/data/$id/brief.md" ] || echo "MISSING $label $id"
  done <<'C'
setup-default|no-mistakes|none
setup-gerrit|no-mistakes|gerrit
setup-forgejo|no-mistakes|forgejo
setup-direct|direct-PR|none
setup-local|local-only|none
C
}
gen "$S/base" base; gen "$HEAD_TREE" head
setup() { awk '$0 == "# Setup" { f = 1; print; next } f && /^# / { exit } f { print }' "$1"; }
for label in base head; do
  {
  for id in setup-default setup-gerrit setup-forgejo setup-direct setup-local; do
    b="$S/home-$label/data/$id/brief.md"
    echo "================ $id ($label) ================"
    grep '^Delivery contract:' "$b"
    setup "$b"
    echo "--- whole-brief grep: doctor/init run text or gate remote key:"
    grep -nE 'no-mistakes[[:blank:]]+(doctor|init)|remote\.no-mistakes\.url' "$b" || echo "(none)"
    echo
  done
  } > "$EV/$label-generated-setup-sections.txt"
done
{
for id in setup-default setup-gerrit setup-forgejo setup-direct setup-local; do
  echo "================ $id: diff of full brief.md, base 6b981106a -> head 9313f5fc3 ================"
  diff <(sed -e "s#$S/home-base#HOME#g" -e "s#$S/base#TREE#g" "$S/home-base/data/$id/brief.md") <(sed -e "s#$S/home-head#HOME#g" -e "s#$HEAD_TREE#TREE#g" "$S/home-head/data/$id/brief.md") && echo "(identical)"
  echo
done
} > "$EV/base-vs-head-brief-diff.txt"
