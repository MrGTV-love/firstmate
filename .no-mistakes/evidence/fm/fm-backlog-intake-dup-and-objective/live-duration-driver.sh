#!/usr/bin/env bash
# Live: real bin/fm-duration.py timeout filing into a throwaway home through the real wrapper.
set -u
ROOT=$1
S=$(mktemp -d "${TMPDIR:-/tmp}/fm-dur-XXXXXX"); trap 'rm -rf "$S"' EXIT
unset FM_HOME FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DURATION_FILE TASKS_AXI_FILE NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS
H=$S/home; mkdir -p "$H/data" "$H/state" "$H/config"; printf '## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
ln -s "$ROOT/bin" "$H/bin"   # an owning home carries bin/, as fm-spawn's owning home does
R=$S/demo-repo; mkdir -p "$R"; (cd "$R" && git init -q && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m init)
export FM_DURATION_HOME=$H
dur() { echo; echo "\$ fm-duration.py $*"; (cd "$R" && python3 "$ROOT/bin/fm-duration.py" "$@" 2>&1); echo "[exit $?]"; }
fm() { (cd "$S" && FM_HOME="$H" "$ROOT/bin/fm-tasks-axi.sh" "$@" 2>&1); }
rows() { echo "--- backlog items:"; grep -E '^- \[.\] ' "$H/data/backlog.md" | cut -c1-140; echo "--- backlog-review.tsv:"; cat -t "$H/data/backlog-review.tsv" 2>/dev/null; }
echo "=== D4 an open fm-timeout- item with the exact same title: occurrence appended to it, nothing filed"
fm add fm-timeout-00000000deadbeef "Measure and repair repeated timeout: demo-repo k.three" --objective O7 --kind ship --body "filed on another host" | head -1
dur timeout k.three 200000 --event-id t1
dur timeout k.three 210000 --event-id t2
rows; fm show fm-timeout-00000000deadbeef --full | grep body: | cut -c1-300
echo; echo "=== D5 a hand-filed neighbour: the filing stops and names it for the operator"
fm add hand-made "Measure and repair repeated timeout: demo-repo k.two flake" --objective O7 --kind ship --not-dup fm-timeout-00000000deadbeef | head -1
dur timeout k.two 300000 --event-id h1
dur timeout k.two 310000 --event-id h2
rows

echo; echo "=== (fresh backlog and ledger for D1-D3)"; printf '## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"; rm -f "$H/data/backlog-review.tsv" "$H/data/command-durations.jsonl" "$H/data/done-archive.md"
echo "=== D1 two timeouts of one key file one item naming O7"
dur timeout k.one 120000 --event-id e1
dur timeout k.one 130000 --event-id e2
rows
echo; echo "=== D2 a third timeout files nothing new"
dur timeout k.one 140000 --event-id e3
rows
first=$(grep -oE 'fm-timeout-[0-9a-f]{16}' "$H/data/backlog.md" | head -1)
echo; echo "=== D3 close $first, timeout recurs: a new item naming the old one (overlaps its own previous item)"
(cd "$H" && TASKS_AXI_FILE="$H/data/backlog.md" tasks-axi done "$first" --note "limit repaired" >/dev/null)
dur timeout k.one 150000 --event-id e4
dur timeout k.one 150000 --event-id e5
rows; fm show "$first-2" --full | grep -E 'state:|body:' | cut -c1-200
