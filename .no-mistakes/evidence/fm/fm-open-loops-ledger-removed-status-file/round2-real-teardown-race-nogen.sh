#!/usr/bin/env bash
# Variant: task records WITHOUT a spawn_gen line (older tasks). Live drive: the real bin/fm-teardown.sh runs between the open-work ledger's
# state listing (bin/fm_open_loops.py Collector: state.iterdir) and its status
# read, in disposable fixture homes. Usage: real-teardown-race.sh <repo-root>
set -u
ROOT=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab-retire.XXXXXX")
W=$(cd "$W" && pwd -P)
trap 'chmod -R u+rwx "$W" 2>/dev/null; rm -rf "$W"' EXIT
cd "$W" || exit 1
LOG='needs-decision [at=1783814400] [key=choice]: choose rollout order'
SCRUB=(env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE
       -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u NM_HOME -u FM_ROOT_OVERRIDE)

# Ledger code: a copy of the head bin with fm-fleet-snapshot.sh wrapped. The
# wrapper runs the REAL teardown (from the head checkout) either before or after
# the inner snapshot, both after the ledger listed state/.
CODE=$W/code
cp -R "$ROOT/bin" "$CODE"
mv "$CODE/fm-fleet-snapshot.sh" "$CODE/inner-fleet-snapshot.sh"
cat > "$CODE/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
set -e
teardown() {
  [ -n "${LAB_TEARDOWN_ID:-}" ] || return 0
  test -f "$FM_HOME/state/$LAB_TEARDOWN_ID.status"
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    -u FM_ROOT_OVERRIDE -u FM_GATE_REFUSE_BYPASS -u NO_MISTAKES_GATE FM_HOME="$FM_HOME" HOME="$LAB_USER_HOME" PATH="$LAB_FAKEBIN:$LAB_PATH" \
    ${LAB_DATA:+FM_DATA_OVERRIDE="$LAB_DATA"} \
    "$LAB_ROOT/bin/fm-teardown.sh" "$LAB_TEARDOWN_ID" > "$LAB_TEARDOWN_LOG" 2>&1 \
    || { echo "teardown failed rc=$?" >> "$LAB_TEARDOWN_LOG"; exit 3; }
  test ! -e "$FM_HOME/state/$LAB_TEARDOWN_ID.status"
}
if [ "$1" = --home-input ] && [ "${LAB_WHEN:-}" = before ]; then teardown; fi
out=$(bash "${BASH_SOURCE[0]%/*}/inner-fleet-snapshot.sh" "$@")
if [ "$1" = --home-input ] && [ "${LAB_WHEN:-}" = after ]; then teardown; fi
printf '%s\n' "$out"
SH
chmod +x "$CODE/fm-fleet-snapshot.sh"

make_home() {  # <case> <id> -> sets C H FB
  C=$W/$1 FB=$W/$1/fakebin
  mkdir -p "$C/user-home" "$FB"
  # The supported gate-agent lab home: marked, canonical, stock layout.
  H=$("$ROOT/bin/fm-lab-home.sh" create "$C/home") || { echo "lab home create failed"; return 1; }
  mkdir -p "$H/state" "$H/config" "$H/data/$2" "$H/projects"
  touch "$H/state/.last-watcher-beat"
  printf '%s\n' claude > "$H/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$H/data/backlog.md"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$H/.tasks.toml"
  printf '%s\n' '# Task' "## Captain's intent" "Lab $2." '' '## Firstmate spec' 'Lab.' '' \
    '# Definition of done' 'Delivery contract: mode=no-mistakes' > "$H/data/$2/brief.md"
  cat > "$FB/tmux" <<'T'
#!/usr/bin/env bash
case "$*" in *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;; esac
case "${1:-}" in display-message) printf 'firstmate\n'; exit 0 ;; esac
exit 0
T
  for t in treehouse gh gh-axi no-mistakes; do printf '#!/bin/sh\nexit 0\n' > "$FB/$t"; done
  chmod +x "$FB"/*
  git init -q -b main "$C/project"
  git -C "$C/project" -c user.name=lab -c user.email=lab@example.invalid commit -q --allow-empty -m base
  git init -q --bare "$C/project.origin.git"
  git -C "$C/project" remote add origin "$C/project.origin.git"
  git -C "$C/project" push -q origin main
  git -C "$C/project" worktree add --quiet -b pooled "$C/wt"
}

spawn() {  # <id> <target> [args]
  local id=$1; shift
  "${SCRUB[@]}" FM_HOME="$H" HOME="$C/user-home" FM_SPAWN_NO_GUARD=1 \
    FM_FAKE_PANE_PATH="$C/wt" TMUX="fake,1,0" CLAUDE_CONFIG_DIR='' PATH="$FB:$PATH" \
    ${DATA:+FM_DATA_OVERRIDE="$DATA"} "$ROOT/bin/fm-spawn.sh" "$id" "$@" > "$C/spawn.log" 2>&1
}

write_meta() {  # <id> <kind>: the record a ship spawn publishes, generation included
  printf '%s\n' "window=firstmate:fm-$1" "endpoint_task_id=$1" "worktree=$C/wt" "project=$C/project" \
    harness=claude "kind=$2" mode=no-mistakes yolo=off > "$H/state/$1.meta"
}

ledger() {  # <when> <teardown-id or ''>
  "${SCRUB[@]}" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" HOME="$C/user-home" NM_HOME="$C/nm" \
    FM_DURATION_FILE=off FM_CREW_STATE_NO_FORGE=1 FM_OPEN_LOOPS_NOW=1783821600 \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null PATH="$FB:$PATH" \
    ${DATA:+FM_DATA_OVERRIDE="$DATA"} \
    LAB_WHEN="$1" LAB_TEARDOWN_ID="$2" LAB_ROOT="$ROOT" LAB_USER_HOME="$C/user-home" LAB_FAKEBIN="$FB" \
    LAB_PATH="$PATH" LAB_DATA="${DATA:-}" LAB_TEARDOWN_LOG="$C/teardown.log" \
    "$CODE/fm-open-loops.sh" --json
}

cat > "$W/report.py" <<'PY2'
import json, sys
label, raw, ident = sys.argv[1:]
r = json.loads(raw)
cov = [x["evidence"] for x in r["rows"] if x["subject"] == "ledger degraded"]
qs = sorted(x["subject"] for x in r["rows"] if x["category"] == "unanswered_question")
mine = [e for e in cov if ident in e]
print(f"  RESULT {label}: complete={r['complete']} questions={qs} degraded_naming_task={mine} all_degraded={cov}")
PY2
report() { python3 "$W/report.py" "$@"; }  # <label> <json> <id>

run_case() {  # <label> <id> <when>
  local id=$2 out rec
  printf '%s\n' "$LOG" > "$H/state/$id.status"
  out=$(ledger "$3" "$id") || { echo "$1: LEDGER FAILED"; cat "$C/teardown.log"; return; }
  rec=$(cat "$H/state/$id.status-retired" 2>/dev/null || echo '<none>')
  echo "$1: teardown log tail: $(tail -1 "$C/teardown.log" 2>/dev/null)"; echo "   status present after=$([ -e "$H/state/$id.status" ] && echo yes || echo no);" \
    "meta present after=$([ -e "$H/state/$id.meta" ] && echo yes || echo no); status-retired=$rec;" \
    "spawned gen=$GEN"
  report "$1" "$out" "$id"
}

for when in after before; do
  echo "=== teardown injected $when the ledger's inner fleet snapshot (always after state listing) ==="
  # 1. manual-backlog home (no backlog transition applies)
  DATA=; make_home "manual-$when" lab-manual
  printf '%s\n' manual > "$H/config/backlog-backend"
  write_meta lab-manual ship
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-manual.meta")
  run_case "manual-backlog teardown" lab-manual "$when"

  # 2. secondmate (secondmates are not backlog items)
  make_home "mate-$when" lab-mate
  M=$C/mate-home
  mkdir -p "$M/bin" "$M/data"
  printf '# Firstmate\n' > "$M/AGENTS.md"; printf 'lab-mate\n' > "$M/.fm-secondmate-home"
  printf 'charter\n' > "$M/data/charter.md"
  printf '%s\n' projects/ state/ data/ config/ .no-mistakes/ > "$M/.gitignore"
  git init -q -b main "$M"
  spawn lab-mate "$M" --secondmate || { echo "mate spawn failed"; cat "$C/spawn.log"; }
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-mate.meta")
  run_case "secondmate teardown" lab-mate "$when"

  # 3. home without a markdown backlog file
  make_home "nobacklog-$when" lab-nobl
  tasks-axi add lab-nobl "item" --kind ship --file "$H/data/backlog.md" >/dev/null
  tasks-axi start lab-nobl --file "$H/data/backlog.md" >/dev/null
  write_meta lab-nobl ship
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-nobl.meta")
  rm -f "$H/data/backlog.md"
  run_case "no-markdown-backlog teardown" lab-nobl "$when"

  # 4. captain-held retain (open captain hold returns the row to Queued)
  make_home "retain-$when" lab-retain
  tasks-axi add lab-retain "item" --kind ship --file "$H/data/backlog.md" >/dev/null
  tasks-axi start lab-retain --file "$H/data/backlog.md" >/dev/null
  write_meta lab-retain ship
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-retain.meta")
  tasks-axi hold lab-retain --reason "captain decision pending" --kind captain --file "$H/data/backlog.md" >/dev/null
  run_case "captain-held retain teardown" lab-retain "$when"
  echo "  retain backlog row: $(grep -n 'lab-retain' "$H/data/backlog.md" | head -1) (Queued header line $(grep -n '## Queued' "$H/data/backlog.md" | cut -d: -f1))"
  grep -qi 'retain\|Queued' "$C/teardown.log" && echo "  retain teardown log mentions retain/Queued: yes"

  # 5. ordinary markdown-backlog ship close (backlog-close + Done path)
  make_home "close-$when" lab-close
  tasks-axi add lab-close "item" --kind ship --file "$H/data/backlog.md" >/dev/null
  tasks-axi start lab-close --file "$H/data/backlog.md" >/dev/null
  write_meta lab-close ship
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-close.meta")
  run_case "markdown-backlog close teardown" lab-close "$when"

  # 6. LIVE control: a live task whose status vanishes with NO teardown must degrade.
  make_home "live-$when" lab-live
  tasks-axi add lab-live "item" --kind ship --file "$H/data/backlog.md" >/dev/null
  tasks-axi start lab-live --file "$H/data/backlog.md" >/dev/null
  write_meta lab-live ship
  GEN=$(sed -n 's/^spawn_gen=//p' "$H/state/lab-live.meta")
  mv "$CODE/fm-teardown.sh" "$CODE/fm-teardown.sh.keep" 2>/dev/null || true
  printf '%s\n' "$LOG" > "$H/state/lab-live.status"
  out=$("${SCRUB[@]}" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" HOME="$C/user-home" NM_HOME="$C/nm" \
    FM_DURATION_FILE=off FM_CREW_STATE_NO_FORGE=1 FM_OPEN_LOOPS_NOW=1783821600 \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null PATH="$FB:$PATH" \
    LAB_WHEN= LAB_RM="$H/state/lab-live.status" \
    bash -c 'f=$1/fm-fleet-snapshot.sh; mv "$f" "$f.lab"; printf "%s\n" "#!/usr/bin/env bash" \
      "out=\$(bash \"\${BASH_SOURCE[0]%/*}/fm-fleet-snapshot.sh.lab\" \"\$@\") || exit \$?" \
      "[ \"\$1\" != --home-input ] || rm -- \"\$LAB_RM\"" "printf \"%s\\n\" \"\$out\"" > "$f"; chmod +x "$f"
      "$1/fm-open-loops.sh" --json; rc=$?; mv "$f.lab" "$f"; exit $rc' _ "$CODE")
  mv "$CODE/fm-teardown.sh.keep" "$CODE/fm-teardown.sh" 2>/dev/null || true
  echo "live control (status rm after listing, no teardown): meta present=$([ -e "$H/state/lab-live.meta" ] && echo yes || echo no) status-retired=$(cat "$H/state/lab-live.status-retired" 2>/dev/null || echo '<none>')"
  report "live control" "$out" lab-live
done
