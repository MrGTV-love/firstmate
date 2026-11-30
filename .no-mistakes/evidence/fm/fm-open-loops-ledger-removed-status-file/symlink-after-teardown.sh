#!/usr/bin/env bash
# Live drive: symbolic-link statuses after a REAL bin/fm-teardown.sh, and for a live
# task, read by the real open-work ledger in disposable lab homes. Usage: <repo-root>
set -u
ROOT=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-link.XXXXXX"); W=$(cd "$W" && pwd -P)
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 1
LOG='needs-decision [at=1783814400] [key=choice]: choose rollout order'
SCRUB=(env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE
       -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u NM_HOME -u FM_ROOT_OVERRIDE)
cat > "$W/report.py" <<'PY'
import json, sys
label, raw, ident = sys.argv[1:]
r = json.loads(raw)
cov = [x["evidence"] for x in r["rows"] if x["subject"] == "ledger degraded"]
qs = sorted(x["subject"] for x in r["rows"] if x["category"] == "unanswered_question")
print(f"  RESULT {label}: complete={r['complete']} questions={qs} degraded={cov}")
PY
home() {  # <case> <id> [manual|nobacklog|markdown]
  C=$W/$1 FB=$W/$1/fakebin; mkdir -p "$C/user-home" "$FB"
  H=$("$ROOT/bin/fm-lab-home.sh" create "$C/home") || exit 1
  mkdir -p "$H/data/$2"; touch "$H/state/.last-watcher-beat"
  printf '%s\n' claude > "$H/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$H/data/backlog.md"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$H/.tasks.toml"
  printf '#!/usr/bin/env bash\ncase "${1:-}" in display-message) printf "firstmate\\n" ;; esac\nexit 0\n' > "$FB/tmux"
  for t in treehouse gh gh-axi no-mistakes; do printf '#!/bin/sh\nexit 0\n' > "$FB/$t"; done
  chmod +x "$FB"/*
  git init -q -b main "$C/project"; git -C "$C/project" -c user.name=l -c user.email=l@example.invalid commit -q --allow-empty -m b
  git -C "$C/project" worktree add --quiet -b pooled "$C/wt"
  case "${3:-markdown}" in
    manual) printf 'manual\n' > "$H/config/backlog-backend" ;;
    *) tasks-axi add "$2" item --kind ship --file "$H/data/backlog.md" >/dev/null
       tasks-axi start "$2" --file "$H/data/backlog.md" >/dev/null ;;
  esac
  printf '%s\n' "window=firstmate:fm-$2" "endpoint_task_id=$2" "worktree=$C/wt" "project=$C/project" \
    harness=claude kind=ship mode=no-mistakes yolo=off "spawn_gen=s-lab-$2" > "$H/state/$2.meta"
  printf '%s\n' "$LOG" > "$H/state/$2.status"
  [ "${3:-}" != nobacklog ] || rm -f "$H/data/backlog.md"
}
teardown() { "${SCRUB[@]}" FM_HOME="$H" HOME="$C/user-home" PATH="$FB:$PATH" "$ROOT/bin/fm-teardown.sh" "$1" > "$C/td.log" 2>&1 \
  && echo "  real teardown $1: ok; status-retired=$(cat "$H/state/$1.status-retired" 2>/dev/null || echo none); meta=$([ -e "$H/state/$1.meta" ] && echo present || echo gone)" \
  || { echo "  teardown failed"; tail -3 "$C/td.log"; }; }
ledger() { "${SCRUB[@]}" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" HOME="$C/user-home" NM_HOME="$C/nm" FM_DURATION_FILE=off \
  FM_CREW_STATE_NO_FORGE=1 FM_OPEN_LOOPS_NOW=1783821600 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
  PATH="$FB:$PATH" "$ROOT/bin/fm-open-loops.sh" --json; }
links() {  # <label> <id>
  printf '%s\n' "$LOG" > "$C/target"; ln -s "$C/target" "$H/state/$2.status"
  python3 "$W/report.py" "$1: linked status" "$(ledger)" "$2"
  rm "$C/target"; python3 "$W/report.py" "$1: dangling linked status" "$(ledger)" "$2"
  rm "$H/state/$2.status"
}
echo "== markdown backlog: closed (Done) by real teardown =="
home md lab-md; teardown lab-md; links "closed (Done row)" lab-md
echo "== manual backlog: retired by real teardown (status-retired record, meta gone) =="
home man lab-man manual; teardown lab-man; python3 "$W/report.py" "manual retired, status gone" "$(ledger)" lab-man; links "manual retired (record only)" lab-man
echo "== live in-flight task (meta present, no retirement) =="
home live lab-live; rm "$H/state/lab-live.status"; links "live" lab-live
echo "== no-markdown-backlog control: no status, no teardown =="
home nobl lab-nobl nobacklog; rm "$H/state/lab-nobl.status"; python3 "$W/report.py" "no backlog file, no status" "$(ledger)" lab-nobl
