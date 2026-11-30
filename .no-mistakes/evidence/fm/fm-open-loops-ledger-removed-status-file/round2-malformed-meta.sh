#!/usr/bin/env bash
# Live drive of the new pre-inventory task-record read (Collector.read_state_inventory):
# an unrelated task record (state/other.meta) in five bad shapes, read by the real
# ledger on the head and on the parent commit's fm_open_loops.py. The head must not
# crash and must not add a degraded row the parent lacks. Usage: <repo-root> <parent-sha>
set -u
ROOT=$1 PARENT=$2
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-meta.XXXXXX"); W=$(cd "$W" && pwd -P)
trap 'chmod -R u+rwx "$W" 2>/dev/null; rm -rf "$W"' EXIT
SCRUB=(env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE
       -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u NM_HOME -u FM_ROOT_OVERRIDE)
cp -R "$ROOT/bin" "$W/head-bin"; cp -R "$ROOT/bin" "$W/parent-bin"
git -C "$ROOT" show "$PARENT:bin/fm_open_loops.py" > "$W/parent-bin/fm_open_loops.py"
FB=$W/fakebin; mkdir -p "$FB" "$W/user-home"
for t in tmux treehouse gh gh-axi no-mistakes; do printf '#!/bin/sh\nexit 0\n' > "$FB/$t"; done; chmod +x "$FB"/*
cat > "$W/report.py" <<'PY'
import json, sys
label, raw = sys.argv[1:]
try:
    r = json.loads(raw)
except Exception as e:
    print(f"  {label}: NOT JSON ({e}): {raw[:300]!r}"); sys.exit()
cov = [x["evidence"] for x in r["rows"] if x["subject"] == "ledger degraded"]
qs = sorted(x["subject"] for x in r["rows"] if x["category"] == "unanswered_question")
print(f"  {label}: complete={r['complete']} questions={qs} degraded={cov}")
PY
shape() {  # <state-dir> <shape>
  local m=$1/other.meta
  case $2 in
    unreadable) printf 'kind=ship\nspawn_gen=s-x\n' > "$m"; chmod 000 "$m" ;;
    directory) mkdir "$m" ;;
    dangling-link) ln -s "$1/nowhere.meta" "$m" ;;
    non-utf8) printf 'kind=ship\nspawn_gen=s-\xff\xfe\n' > "$m" ;;
    no-gen) printf 'window=firstmate:fm-other\nendpoint_task_id=other\nkind=ship\n' > "$m" ;;
  esac
}
for s in unreadable directory dangling-link non-utf8 no-gen; do
  echo "== unrelated task record shape: $s (plus a live task with an open decision)"
  for which in parent head; do
    H=$("$ROOT/bin/fm-lab-home.sh" create "$W/$s-$which/home") || { echo "lab home create failed"; continue; }
    mkdir -p "$H/state" "$H/config" "$H/data/live" "$H/projects"
    touch "$H/state/.last-watcher-beat"; printf 'claude\n' > "$H/config/crew-harness"
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$H/data/backlog.md"
    printf '%s\n' window=firstmate:fm-live endpoint_task_id=live "worktree=$W" harness=claude kind=ship \
      mode=no-mistakes yolo=off spawn_gen=s-live > "$H/state/live.meta"
    printf '%s\n' 'needs-decision [at=1783814400] [key=choice]: choose rollout order' > "$H/state/live.status"
    shape "$H/state" "$s"
    out=$("${SCRUB[@]}" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" HOME="$W/user-home" NM_HOME="$W/nm" \
      FM_DURATION_FILE=off FM_CREW_STATE_NO_FORGE=1 FM_OPEN_LOOPS_NOW=1783821600 \
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null PATH="$FB:$PATH" \
      "$W/$which-bin/fm-open-loops.sh" --json 2>"$W/err"); rc=$?
    echo "  $which rc=$rc stderr=$(head -c 300 "$W/err" | tr '\n' ' ')"
    python3 "$W/report.py" "$which" "$out"
  done
done
