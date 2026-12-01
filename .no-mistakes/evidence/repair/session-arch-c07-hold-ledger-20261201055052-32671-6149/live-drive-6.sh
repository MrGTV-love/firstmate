#!/usr/bin/env bash
# Manual live drive, part 6: teardown-gate view, same-task parallel answers, session-start and afk-return callers.
set -u
ROOT="$1"; T="$2"; CH="$ROOT/bin/fm-captain-hold.sh"
H=$("$ROOT/bin/fm-lab-home.sh" create "$T/lab") || { echo "lab home create failed"; exit 1; }
echo "lab home: $H"
printf 'backend = "markdown"\n' > "$H/.tasks.toml"
enc="fm-hold-v1:$(printf 'Legacy start question (P or Q)' | base64)"
printf '## In flight\n\n## Queued\n- [ ] legacy-start - Legacy start call (kind: captain) (since 2026-01-01) (hold: %s) (hold-kind: captain)\n\n## Done\n' "$enc" > "$H/data/backlog.md"
export FM_HOME="$H" FM_DURATION_FILE=off
unset FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
L="$H/data/hold-ledger.json"; B="$H/data/backlog.md"
run() { echo; echo "\$ ${*/$ROOT\/bin\//bin/}"; "$@"; echo "[rc=$?]"; }

echo "=== S17 query --view teardown-gate (scout origin) before and after complete"
tasks-axi add scout-g "Scout gate check" --kind scout --repo demo --file "$B" >/dev/null
printf 'kind=scout\nproject=%s/projects/demo\nspawn_gen=g1\n' "$H" > "$H/state/scout-g.meta"
run "$CH" query --view teardown-gate --task scout-g --kind scout
run "$CH" verify scout-g
run "$CH" complete scout-g --none
run "$CH" verify scout-g
run "$CH" query --view teardown-gate --task scout-g --kind scout
"$CH" hold gate-q --title "Gate call" --reason "Open?" --boundary spend --if-no "No" >/dev/null
run "$CH" query --view teardown-gate --task gate-q

echo "=== S18 five parallel answers on ONE task, same decision"
"$CH" hold race-1 --title "Race call" --reason "Go?" --boundary spend --if-no "No" --recommendation "yes" >/dev/null
printf 'yes\n' > "$T/yes.txt"
for i in 1 2 3 4 5; do "$CH" answer race-1 --decision-file "$T/yes.txt" > "$T/race-$i.out" 2>&1; echo "rc=$?" >> "$T/race-$i.out" & done; wait
cat "$T"/race-*.out | sort | uniq -c
echo "valid JSON rc: $(jq -e . "$L" >/dev/null; echo $?)  resolutions for race-1: $(jq '.entries["race-1"].resolutions | length' "$L")  active: $(jq '.entries["race-1"].active' "$L")"
echo "delay lines for race-1: $(grep -c '"hold_id":"race-1"' "$H/data/error-log.jsonl")"
echo "done rows for race-1: $(grep -c '^- \[x\] race-1 ' "$B")"
run "$CH" answer race-1 --decision-file "$T/yes.txt"
echo "after one more exact retry: resolutions=$(jq '.entries["race-1"].resolutions | length' "$L") delay lines=$(grep -c '"hold_id":"race-1"' "$H/data/error-log.jsonl")"
echo "lock files:"; ls -a "$H/data" "$H/state" | grep '\.lock' | sort | tr '\n' ' '; echo
echo "ledger mode: $(/usr/bin/stat -f %Lp "$L")"

echo "=== S19 fm-afk-return.sh shows the pre-ledger reason in plain text"
"$ROOT/bin/fm-afk-return.sh" > "$T/afk.out" 2>&1; echo "[rc=$?]"
grep -n -A6 "Waiting on you" "$T/afk.out" | cut -c1-300
echo "decoded reason lines: $(grep -c 'Legacy start question (P or Q)' "$T/afk.out")  encoded marker lines: $(grep -c 'fm-hold-v1:' "$T/afk.out")"
[ -s "$T/afk.out" ] && [ "$(grep -c 'Legacy start question' "$T/afk.out")" = 0 ] && { echo "--- full output head:"; head -30 "$T/afk.out" | cut -c1-300; }

echo "=== S20 fm-session-start.sh shows the pre-ledger reason in plain text"
"$ROOT/bin/fm-session-start.sh" > "$T/ss.out" 2>&1; echo "[rc=$?]"
grep -n "legacy-start\|gate-q" "$T/ss.out" | cut -c1-300
echo "decoded reason lines: $(grep -c 'Legacy start question (P or Q)' "$T/ss.out")  encoded marker lines: $(grep -c 'fm-hold-v1:' "$T/ss.out")"
[ "$(grep -c 'Legacy start question' "$T/ss.out")" = 0 ] && { echo "--- full output head:"; head -40 "$T/ss.out" | cut -c1-300; }
true
