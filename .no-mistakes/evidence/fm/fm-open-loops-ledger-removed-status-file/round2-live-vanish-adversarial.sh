#!/usr/bin/env bash
# Adversarial live drive: a LIVE task (no teardown) loses its status AND its task
# record (meta) after the ledger's state listing but before its fleet snapshot.
# A stray status-retired record for an OLDER generation, or none, must not prove
# retirement: the ledger must still degrade by name. A matching record (control)
# proves retirement. Usage: round2-live-vanish-adversarial.sh <repo-root>
set -u
ROOT=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-vanish.XXXXXX"); W=$(cd "$W" && pwd -P)
trap 'rm -rf "$W"' EXIT
SCRUB=(env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE
       -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u NM_HOME -u FM_ROOT_OVERRIDE)
CODE=$W/code; cp -R "$ROOT/bin" "$CODE"
mv "$CODE/fm-fleet-snapshot.sh" "$CODE/inner-fleet-snapshot.sh"
cat > "$CODE/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
set -e
if [ "$1" = --home-input ] && [ -n "${LAB_ID:-}" ]; then
  test -f "$FM_HOME/state/$LAB_ID.status"; test -f "$FM_HOME/state/$LAB_ID.meta"
  rm -- "$FM_HOME/state/$LAB_ID.status" "$FM_HOME/state/$LAB_ID.meta"
fi
exec bash "${BASH_SOURCE[0]%/*}/inner-fleet-snapshot.sh" "$@"
SH
chmod +x "$CODE/fm-fleet-snapshot.sh"
FB=$W/fakebin; mkdir -p "$FB" "$W/user-home"
printf '#!/bin/sh\nexit 0\n' > "$FB/tmux"; for t in treehouse gh gh-axi no-mistakes; do printf '#!/bin/sh\nexit 0\n' > "$FB/$t"; done; chmod +x "$FB"/*
cat > "$W/report.py" <<'PY'
import json, sys
label, raw, ident = sys.argv[1:]
r = json.loads(raw)
cov = [x["evidence"] for x in r["rows"] if x["subject"] == "ledger degraded"]
print(f"  RESULT {label}: complete={r['complete']} degraded={cov} names_task={any(ident in e for e in cov)}")
PY
run() {  # <label> <record: none|old|match>
  local C=$W/$2 id=lab-live
  H=$("$ROOT/bin/fm-lab-home.sh" create "$C/home") || { echo "lab home create failed"; return 1; }
  mkdir -p "$H/state" "$H/config" "$H/data/$id" "$H/projects"
  touch "$H/state/.last-watcher-beat"; printf 'claude\n' > "$H/config/crew-harness"
  printf '%s\n' manual > "$H/config/backlog-backend"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$H/data/backlog.md"
  printf '%s\n' "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$C/wt" harness=claude kind=ship \
    mode=no-mistakes yolo=off "spawn_gen=s-cur" > "$H/state/$id.meta"
  printf '%s\n' 'needs-decision [at=1783814400] [key=choice]: choose rollout order' > "$H/state/$id.status"
  case $2 in old) printf 'spawn_gen=s-old\n' > "$H/state/$id.status-retired" ;;
             match) printf 'spawn_gen=s-cur\n' > "$H/state/$id.status-retired" ;; esac
  out=$("${SCRUB[@]}" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" HOME="$W/user-home" NM_HOME="$W/nm" \
    FM_DURATION_FILE=off FM_CREW_STATE_NO_FORGE=1 FM_OPEN_LOOPS_NOW=1783821600 \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null PATH="$FB:$PATH" LAB_ID=$id \
    "$CODE/fm-open-loops.sh" --json) || { echo "$1: LEDGER FAILED"; return; }
  echo "$1: status after=$([ -e "$H/state/$id.status" ] && echo present || echo gone) meta after=$([ -e "$H/state/$id.meta" ] && echo present || echo gone) record=$(cat "$H/state/$id.status-retired" 2>/dev/null || echo none)"
  python3 "$W/report.py" "$1" "$out" "$id"
}
run "live task, status+meta vanish, no record (must degrade)" none
run "live task, status+meta vanish, record for older generation (must degrade)" old
run "control: status+meta vanish, record for listed generation (must not degrade)" match
