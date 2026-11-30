#!/usr/bin/env bash
# Live driver: a state.sqlite exactly as the installed no-mistakes binary leaves
# it after exit (WAL journal, no -wal/-shm sidecars), so SQLite mode=ro cannot
# open it. Compare base vs branch fm-review-record.py verify on an external
# cross-family PASS (the pre-existing, non-no-mistakes review path).
# Usage: stopped-daemon-driver.sh <repo-root> <pristine-db> <base-commit>
set -u
ROOT=$1; PRISTINE=$2; BASECOMMIT=$3
T=$(mktemp -d /tmp/fm-stopped.XXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/base"; git -C "$ROOT" archive "$BASECOMMIT" bin | tar -x -C "$T/base"
URL=https://github.com/example/repo/pull/9
G() { git -C "$T/wt" -c user.name=t -c user.email=t@example.invalid "$@"; }
mkdir -p "$T/wt" "$T/home/state" "$T/nm"
git -C "$T/wt" init -q -b main
echo base > "$T/wt/README.md"; G add README.md; G commit -qm base
BASE=$(G rev-parse HEAD)
G checkout -q -b fm/fixture
echo change > "$T/wt/app.txt"; G add app.txt; G commit -qm 'ship change'
HEAD1=$(G rev-parse HEAD)
cp "$PRISTINE" "$T/nm/state.sqlite"
echo "sidecars present: $(ls "$T/nm" | tr '\n' ' ')"
python3 -c 'import sqlite3,sys
try:
    sqlite3.connect("file:"+sys.argv[1]+"?mode=ro",uri=True).execute("select 1 from runs limit 1"); print("mode=ro open: ok")
except Exception as e: print("mode=ro open:", e)' "$T/nm/state.sqlite"
for mode in direct-PR no-mistakes; do
  printf '%s\n' "worktree=$T/wt" kind=ship model=claude-opus-4-6 branch=fm/fixture "mode=$mode" > "$T/home/state/task-x1.meta"
  rm -f "$T/home/state/review-records.jsonl"
  printf 'VERDICT: PASS head=%s\nProtected class: no - routine\n' "$HEAD1" > "$T/report.md"
  FM_HOME="$T/home" python3 "$ROOT/bin/fm-review-record.py" review --pr "$URL" --head "$HEAD1" --verdict PASS \
    --reader-model gpt-5.4 --author-groups '{"ship":["claude-opus-4-6"]}' --loosens-deny-allow-list no \
    --widens-guard no --customer-data-billing-spend no --report "$T/report.md" >/dev/null
  for which in base branch; do
    script="$ROOT/bin/fm-review-record.py"; [ "$which" = base ] && script="$T/base/bin/fm-review-record.py"
    echo "### task mode=$mode, external gpt-5.4 PASS recorded, $which fm-review-record.py verify --json"
    NM_HOME="$T/nm" FM_HOME="$T/home" python3 "$script" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json | cut -c1-400
    echo "exit=${PIPESTATUS[0]}"
  done
done
echo "### No NM_HOME database at all (branch), mode=no-mistakes"
mkdir -p "$T/empty-nm"
NM_HOME="$T/empty-nm" FM_HOME="$T/home" python3 "$ROOT/bin/fm-review-record.py" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --json | cut -c1-400
echo "exit=${PIPESTATUS[0]}"
