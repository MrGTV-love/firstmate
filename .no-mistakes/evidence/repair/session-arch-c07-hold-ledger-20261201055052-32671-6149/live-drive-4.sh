#!/usr/bin/env bash
# Manual live drive, part 4: reconcile close retry rules with --verified-outcome.
set -u
ROOT="$1"; H="$2"; CH="$ROOT/bin/fm-captain-hold.sh"
export FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" FM_DURATION_FILE=off
L="$H/data/hold-ledger.json"
run() { echo; echo "\$ ${*/$ROOT\/bin\//bin/}"; "$@"; echo "[rc=$?]"; }
echo "=== S11c rc-2 was closed with --verified-outcome moot and rev.txt"
before=$(jq -c '.entries["rc-2"].resolutions | length' "$L")
run "$CH" reconcile close rc-2 --evidence-file "$H/rev.txt" --verified-outcome moot
run "$CH" reconcile close rc-2 --evidence-file "$H/rev2.txt" --verified-outcome moot
run "$CH" reconcile close rc-2 --evidence-file "$H/rev.txt" --verified-outcome answered
run "$CH" reconcile close rc-2 --evidence-file "$H/rev.txt" --verified-outcome maybe
echo "resolutions before=$before after=$(jq -c '.entries["rc-2"].resolutions | length' "$L")"
