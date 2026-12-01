#!/usr/bin/env bash
# Manual live drive of bin/fm-captain-hold.sh against a disposable home.
set -u
ROOT="$1"; H="$2"
CH="$ROOT/bin/fm-captain-hold.sh"
mkdir -p "$H/data" "$H/state" "$H/config" "$H/projects"
printf 'backend = "markdown"\n' > "$H/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
export FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" FM_STATE_OVERRIDE="$H/state" FM_CONFIG_OVERRIDE="$H/config" FM_PROJECTS_OVERRIDE="$H/projects" FM_DURATION_FILE=off
L="$H/data/hold-ledger.json"; B="$H/data/backlog.md"
run() { echo; echo "\$ $*"; "$@"; echo "[rc=$?]"; }
mode() { /usr/bin/stat -f %Lp "$L"; }
sum() { shasum "$L" | cut -c1-12; }

echo "=== S1 hold creates typed ledger"
run "$CH" hold call-a --title "Approve spend A" --reason "Buy the (big) server?" --boundary spend --if-no "Do not buy" --recommendation "yes"
echo "ledger path: $L"; echo "mode: $(mode)"; jq '{schema: (.schema // .schema_version // .version), keys: keys}' "$L"
jq '.' "$L" | head -60
run "$CH" open call-a
run "$CH" open call-a --identity
run "$CH" open nope --distinguish-absent
run "$CH" open nope

echo "=== S2 bad holds refused"
run "$CH" hold bad-1 --title "x" --reason "r" --boundary sillyname --if-no "n"
run "$CH" hold bad-2 --title "x" --reason "r" --boundary spend
run "$CH" open bad-1 --distinguish-absent
run "$CH" open bad-2 --distinguish-absent

echo "=== S3 freeze / frozen"
run "$CH" frozen call-a
run "$CH" freeze call-a --project demo
run "$CH" frozen call-a
echo "mode after freeze: $(mode)"

echo "=== S4 read-only views do not change ledger bytes"
before=$(sum)
for v in holds open frozen diverged reconcile-list; do
  echo; echo "\$ query --view $v"; "$CH" query --view $v > "$H/q.out" 2> "$H/q.err"; echo "[rc=$?]"; jq -c . "$H/q.out" | cut -c1-400 || { echo "NOT JSON:"; cat "$H/q.out" "$H/q.err"; }
done
run "$CH" query --view open --task call-a
run "$CH" query --view teardown-gate --origin call-a
run "$CH" diverged
run "$CH" reconcile list
after=$(sum); echo "ledger digest before=$before after=$after"

echo "=== S5 answer: empty / oversize refused; exact retry ok; changed decision refused"
: > "$H/empty.txt"; head -c 9000 /dev/zero | tr '\0' 'x' > "$H/big.txt"; printf 'yes\n' > "$H/yes.txt"; printf 'no, never\n' > "$H/no.txt"
run "$CH" answer call-a --decision-file "$H/empty.txt"
run "$CH" answer call-a --decision-file "$H/big.txt"
run "$CH" open call-a
run "$CH" answer call-a --decision-file "$H/yes.txt"
run "$CH" open call-a
run "$CH" frozen call-a
run "$CH" answer call-a --decision-file "$H/yes.txt"
run "$CH" answer call-a --decision-file "$H/no.txt"
echo "--- delay line (answer equals recommendation):"; cat "$H/data/error-log.jsonl" 2>/dev/null
echo "--- backlog row:"; grep -n "call-a" "$B"
run "$CH" hold call-a --reason "again" --boundary spend --if-no "n"
echo "mode: $(mode)"

echo "=== S6 answer --release"
tasks-axi add work-b "Work B" --kind ship --repo firstmate --file "$B" >/dev/null
run "$CH" hold work-b --reason "Ship B?" --boundary irreversible --if-no "Hold B"
run "$CH" answer work-b --decision-file "$H/yes.txt" --release
run "$CH" open work-b
echo "--- backlog row:"; grep -n "work-b" "$B"
jq '.' "$L" > "$H/ledger-after-s6.json"; echo "ledger still valid JSON: rc=$?"
