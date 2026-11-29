#!/usr/bin/env bash
# Live drive of bin/fm-guard-readiness.py on the REAL docs/guards/registry.json.
# Usage: live-real-registry-drive.sh <worktree> <base> <head>
set -u
WT=$1 B=$2 H=$3
GATE="$WT/bin/fm-guard-readiness.py"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-reg.XXXXXX"); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/emptyrec"
g() { local r=$1; shift; git -C "$r" -c user.name=Live -c user.email=live@example.invalid "$@"; }
show() { printf '\n### %s\nexit=%s\n%s\n' "$1" "$2" "$(jq -c '{ok,in_scope,reason:.reasons}' <<<"$3" 2>/dev/null || echo "$3")"; }
rc=0; out=$(python3 "$GATE" check --auto --json --record-dir "$T/emptyrec" --repo-dir "$WT" --base "$B" --head "$H" 2>&1) || rc=$?
show "R1 this PR's own diff ($B..$H), no scope, empty record dir (PR adds irreversible guard-readiness-gate)" "$rc" "$out"
rc=0; out=$(python3 "$GATE" check --auto --json --scope exempt-p12 --record-dir "$T/emptyrec" --repo-dir "$WT" --base "$B" --head "$H" 2>&1) || rc=$?
show "R2 same diff with scope=exempt-p12" "$rc" "$out"
# Real registry as base; routine / contract edits on a real irreversible guard as head
R="$T/repo"; mkdir -p "$R/docs/guards"; g "$R" init -q -b main
git -C "$WT" show "$H:docs/guards/registry.json" > "$R/docs/guards/registry.json"; g "$R" add -A; g "$R" commit -qm base; BASE=$(g "$R" rev-parse HEAD)
ID=$(jq -r '[.guards[]|select(.harm=="irreversible")][0].id' "$R/docs/guards/registry.json")
echo "(real irreversible guard used: $ID; registry guards=$(jq '.guards|length' "$R/docs/guards/registry.json"))"
edit() { # label jqexpr
  g "$R" checkout -q -B "c$RANDOM" "$BASE"
  jq --arg id "$ID" "$2" "$R/docs/guards/registry.json" > "$T/x" && mv "$T/x" "$R/docs/guards/registry.json"
  g "$R" add -A; g "$R" commit -qm edit; HEAD=$(g "$R" rev-parse HEAD)
  rc=0; out=$(python3 "$GATE" check --auto --json --record-dir "$T/emptyrec" --repo-dir "$R" --base "$BASE" --head "$HEAD" 2>&1) || rc=$?
  show "$1" "$rc" "$out"
}
edit "R3 real registry: sites[0].count bump on $ID (routine)" '(.guards[]|select(.id==$id)|.sites[0].count) |= ((. // 1) + 1)'
edit "R4 real registry: append a sites entry on $ID (routine)" '(.guards[]|select(.id==$id)|.sites) += [{"file":"bin/x.sh","match":"y","count":1}]'
edit "R5 real registry: change remedy wording on $ID (contract)" '(.guards[]|select(.id==$id)|.remedy) = "changed remedy wording"'
edit "R6 real registry: downgrade $ID to reversible tier C" '(.guards[]|select(.id==$id)) |= (.harm="reversible"|.tier="C")'
edit "R7 real registry: delete $ID" 'del(.guards[]|select(.id==$id))'
edit "R8 real registry: change test + layer_note on $ID (routine)" '(.guards[]|select(.id==$id)) |= (.test="tests/x.test.sh"|.layer_note="moved")'
