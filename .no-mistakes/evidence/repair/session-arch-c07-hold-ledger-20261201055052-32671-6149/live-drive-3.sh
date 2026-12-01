#!/usr/bin/env bash
# Manual live drive, part 3: reconcile close with a board request, unreadable ledger, parallel writers, secondmate owner, legacy hydration.
set -u
ROOT="$1"; H="$2"
CH="$ROOT/bin/fm-captain-hold.sh"
export FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" FM_DURATION_FILE=off
L="$H/data/hold-ledger.json"; B="$H/data/backlog.md"
run() { echo; echo "\$ ${*/$ROOT\/bin\//bin/}"; "$@"; echo "[rc=$?]"; }
mode() { /usr/bin/stat -f %Lp "$L"; }
H_() { "$CH" hold "$1" --title "Call $1" --reason "${2:-Approve $1?}" --boundary spend --if-no "Do nothing" >/dev/null; echo "(held $1 rc=$?)"; }
printf 'yes\n' > "$H/yes.txt"

echo "=== S11b reconcile close with a pending board request"
H_ rc-3
printf 'rc-3\n' | "$CH" reconcile-requests --source-id src-2 --source "board run 2"; echo "[rc=$?]"
: > "$H/empty.txt"
run "$CH" reconcile close rc-3 --evidence-file "$H/empty.txt"
run "$CH" reconcile list
run "$CH" reconcile close rc-3 --evidence-file "$H/rev.txt"
run "$CH" open rc-3
run "$CH" reconcile list
run "$CH" reconcile close rc-3 --evidence-file "$H/rev.txt"
run "$CH" reconcile close rc-3 --evidence-file "$H/rev2.txt"
jq '.entries["rc-3"] | {active, resolutions: [.resolutions[] | {mode, verified_outcome, digest, resolves_hold_set}]}' "$L"

echo "=== S12 unreadable ledger gives exit 2, never exit 1"
H_ live-call
"$CH" freeze live-call --project demo >/dev/null
"$CH" bind src-3 >/dev/null
cp -p "$L" "$H/ledger.good"
printf '{not json' > "$L"
run "$CH" open live-call
run "$CH" frozen worker-x
run "$CH" open-bound src-3 live-call
run "$CH" query --view holds
run "$CH" hold new-on-corrupt --title "New" --reason "r" --boundary spend --if-no "n"
run "$CH" answer live-call --decision-file "$H/yes.txt"
echo "corrupt bytes still on disk: $(cat "$L")"
cp -p "$H/ledger.good" "$L"
run "$CH" open live-call
run "$CH" frozen worker-x
"$CH" answer live-call --decision-file "$H/yes.txt"

echo "=== S13 ten parallel holds keep every entry"
before=$(jq '.entries | length' "$L")
for i in 1 2 3 4 5 6 7 8 9 10; do
  "$CH" hold "par-$i" --title "Parallel $i" --reason "Approve $i?" --boundary spend --if-no "No" > "$H/par-$i.out" 2>&1 &
done
wait
after=$(jq '.entries | length' "$L"); echo "entries before=$before after=$after (jq rc=$?)"
jq -r '[.entries | keys[] | select(startswith("par-"))] | length' "$L"
grep -c "^- \[ \] par-" "$B"
cat "$H"/par-*.out | sort | tr '\n' ' '; echo
echo "mode: $(mode)"; echo "data dir files:"; ls -a "$H/data" | grep -v '^\.\.\?$' | tr '\n' ' '; echo

echo "=== S14 secondmate home needs --owner captain"
M="$H/../mate"; mkdir -p "$M/data" "$M/state" "$M/config" "$M/projects"
printf 'backend = "markdown"\n' > "$M/.tasks.toml"; printf '## In flight\n\n## Queued\n\n## Done\n' > "$M/data/backlog.md"
printf 'mate-a\n' > "$M/.fm-secondmate-home"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$H" > "$M/.fm-secondmate-parent"
mate() { FM_HOME="$M" FM_DATA_OVERRIDE="$M/data" FM_STATE_OVERRIDE="$M/state" FM_CONFIG_OVERRIDE="$M/config" FM_PROJECTS_OVERRIDE="$M/projects" "$@"; }
run mate "$CH" hold mate-q --title "Mate call" --reason "Need token" --boundary credential --if-no "Keep local"
run mate "$CH" open mate-q --distinguish-absent
run mate "$CH" hold mate-q --title "Mate call" --reason "Need token" --boundary credential --if-no "Keep local" --owner captain
run mate "$CH" open mate-q
echo "mate ledger mode: $(/usr/bin/stat -f %Lp "$M/data/hold-ledger.json")"; jq -c '.entries["mate-q"] | {owner, active, category}' "$M/data/hold-ledger.json"
echo "main ledger has mate-q: $(jq '.entries | has("mate-q")' "$L")"

echo "=== S15 one-way legacy hydration: pre-ledger live task and done-archive.md"
python3 - "$B" "$H/data/done-archive.md" <<'PY'
import base64, hashlib, sys
b, arch = sys.argv[1], sys.argv[2]
enc = "fm-hold-v1:" + base64.b64encode(b"Old question (A or B)\nline two").decode()
row = (f"- [ ] old-live - Old live call (repo: firstmate) (kind: captain) (since 2026-10-01) (hold: {enc}) (hold-kind: captain)\n"
       "  Captain hold set: 2026-10-01T00:00:00Z\n  Decision owner: captain\n")
t = open(b, encoding="utf-8").read()
open(b, "w", encoding="utf-8").write(t.replace("## Queued\n", "## Queued\n" + row, 1))
dec = "Drop old-moot, use plan B."
dig = hashlib.sha256(dec.encode()).hexdigest()
open(arch, "w", encoding="utf-8").write(
  "## Archived 2026-11-01\n"
  f"- [x] arch-ruling - Old ruling (repo: firstmate) (kind: captain) (hold: {enc}) (hold-kind: captain)\n"
  "  Captain hold set: 2026-10-30T00:00:00Z\n  Decision owner: captain\n\n"
  "  Resolution recorded by fm-captain-hold.\n"
  f"  Decision digest: {dig}\n  Resolution mode: answered\n  Resolves hold set: 2026-10-30T00:00:00Z\n  Resolved at: 2026-10-31T00:00:00Z\n\n"
  f"  Captain decision:\n  {dec}\n")
PY
echo "ledger has old-live before: $(jq '.entries | has("old-live")' "$L"); has arch-ruling: $(jq '.entries | has("arch-ruling")' "$L")"
run "$CH" open old-live --identity
run "$CH" query --view open --task old-live
FM_CAPTAIN_HOLD_NOW=2026-10-15T00:00:00Z "$CH" hold old-moot --title "Old moot call" --reason "Still needed?" --boundary spend --if-no "No" >/dev/null; echo "(held old-moot backdated rc=$?)"
jq -c '.entries["old-moot"].hold_set' "$L"
run "$CH" withdraw old-moot --evidence-file "$H/ev.txt" --ruling arch-ruling
run "$CH" open old-moot
run "$CH" answer old-live --decision-file "$H/yes.txt"
run "$CH" open old-live
jq '.entries["old-live"] | {active, hold_set, owner, reason, resolutions: [.resolutions[] | {mode, text, resolves_hold_set}]}' "$L"
echo "backlog and archive rows:"; grep -n "old-live\|old-moot" "$B"; grep -c "arch-ruling" "$H/data/done-archive.md"
echo "final: ledger schema=$(jq -r .schema "$L") mode=$(mode) entries=$(jq '.entries|length' "$L")"
