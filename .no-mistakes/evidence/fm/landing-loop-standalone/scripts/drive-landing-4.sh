#!/usr/bin/env bash
set -u
ROOT=$1; LAB=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
. "$(dirname "$0")/shims.sh"
say() { printf '\n$ %s\n' "$*"; }
U="https://github.com/example/repo/pull"

echo "=== S10 single-flight: two concurrent step passes, only one runs ==="
H="$LAB/sf/home"; mkdir -p "$H/state" "$LAB/sf"
printf '#!/usr/bin/env bash\necho "reconcile pass pid $$ start $(date +%%s)" >> "%s/ran"\nsleep 4\necho "reconcile pass pid $$ end $(date +%%s)" >> "%s/ran"\n' "$LAB/sf" "$LAB/sf" > "$LAB/sf/reconcile.sh"; chmod +x "$LAB/sf/reconcile.sh"
say "start two 'fm-landing-loop.py step' at the same time (reconcile helper sleeps 4s)"
( FM_TEST_SEAM=1 FM_LANDING_LOOP_RECONCILE_BIN="$LAB/sf/reconcile.sh" FM_HOME="$H" python3 "$LOOP" step; echo "[pass 1 exit $?]" ) &
p1=$!
sleep 0.5
( FM_TEST_SEAM=1 FM_LANDING_LOOP_RECONCILE_BIN="$LAB/sf/reconcile.sh" FM_HOME="$H" python3 "$LOOP" step; echo "[pass 2 exit $?]" ) &
p2=$!
wait $p1 $p2
echo "--- reconcile helper runs recorded:"; cat "$LAB/sf/ran"

echo; echo "=== S11 reconcile hands a registered ship PR to bin/fm-pr-auto-review.py (real helpers, fake forge, no review runner) ==="
H="$LAB/ar/home"; SHIM="$LAB/ar/shim"; mkdir -p "$H/state" "$H/config" "$H/data"
read -r W HD TD <<<"$(make_git_pair "$LAB/ar/r" fm/ar-a ar.txt mar.txt 0)"
printf 'kind=ship\nmode=no-mistakes\nbranch=fm/ar-a\nworktree=%s\npr=%s/801\n' "$W" "$U" > "$H/state/ar-a.meta"
cat > "$LAB/ar/gh.json" <<JSON
{"prs": {$(pr_entry "$U/801" "$HD" fm/ar-a "$TD")}, "compares": {"$HD": {"base_commit": {"sha": "$TD"}, "behind_by": 0}}}
JSON
write_shims "$SHIM" "$LAB/ar/gh.json" "$LAB/ar/nm"
say "FM_HOME=<lab> fm-landing-loop.py step   (no test seam; FM_REVIEW_RUNNER unset)"
env -u FM_TEST_SEAM -u FM_REVIEW_RUNNER PATH="$SHIM:$PATH" FM_HOME="$H" python3 "$LOOP" step; echo "[exit $?]"
python3 -c 'import json,sys; print("last_reconcile:", json.load(open(sys.argv[1])).get("last_reconcile"))' "$H/state/.landing-loop/state.json"
say "fm-pr-auto-review.py events ar-a"
env -u FM_REVIEW_RUNNER FM_HOME="$H" python3 "$ROOT/bin/fm-pr-auto-review.py" events ar-a; echo "[exit $?]"
say "fm-pr-auto-review.py state ar-a"
env -u FM_REVIEW_RUNNER FM_HOME="$H" python3 "$ROOT/bin/fm-pr-auto-review.py" state ar-a; echo "[exit $?]"
echo "--- forge calls made by that pass (fake gh log):"; cat "$LAB/ar/gh.json.calls"
echo "--- any merge call? "; grep -E '^pr merge|merge' "$LAB/ar/gh.json.calls" || echo none

echo; echo "=== S4b routine direct-PR update raises no wake ==="
H="$LAB/d/home"; SHIM="$LAB/d/shim"; mkdir -p "$H/state"
read -r WD HD TD <<<"$(make_git_pair "$LAB/d/r" fm/direct-a d.txt md.txt 0)"
printf 'kind=ship\nmode=direct-PR\nbranch=fm/direct-a\nworktree=%s\npr=%s/501\n' "$WD" "$U" > "$H/state/direct-a.meta"
cat > "$LAB/d/gh.json" <<JSON
{"update_advance_head": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "prs": {$(pr_entry "$U/501" "$HD" fm/direct-a "$TD")}, "compares": {"$HD": {"base_commit": {"sha": "$TD"}, "behind_by": 1}}}
JSON
write_shims "$SHIM" "$LAB/d/gh.json" "$LAB/d/nm"
for i in 1 2 3 4 5 6; do PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 python3 "$LOOP" step --no-reconcile; sleep 1; done
PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 python3 "$LOOP" events --limit 5
echo "--- wake queue for direct-a (expect none):"; if [ -f "$H/state/.wake-queue" ]; then cat "$H/state/.wake-queue"; else echo "(no wake queue file)"; fi

echo; echo "=== S7b train --build from a detached HEAD restores the detached commit after a failed build ==="
H="$LAB/t/home"; SHIM="$LAB/t/shim"; mkdir -p "$H/state"
bare="$LAB/t/origin.git"; wt="$LAB/t/wt"; git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
git -C "$wt" config user.name 'Live Lab'; git -C "$wt" config user.email 'lab@example.invalid'
git -C "$wt" checkout -q -b main; echo base > "$wt/README.md"; git -C "$wt" add .; git -C "$wt" commit -q -m base; git -C "$wt" push -q -u origin main
tip=$(git -C "$wt" rev-parse HEAD)
git -C "$wt" checkout -q -b fm/t901 main; echo x > "$wt/x.txt"; git -C "$wt" add .; git -C "$wt" commit -q -m t901; git -C "$wt" push -q origin fm/t901; h1=$(git -C "$wt" rev-parse HEAD)
git -C "$wt" checkout -q --detach "$tip"
cat > "$LAB/t/gh.json" <<JSON
{"prs": {"$U/901": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h1", "headRefName": "fm/t901", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}}}, "compares": {}}
JSON
write_shims "$SHIM" "$LAB/t/gh.json" "$LAB/t/nm"
mkdir -p "$LAB/t/hooks"; printf '#!/bin/sh\nexit 1\n' > "$LAB/t/hooks/pre-merge-commit"; chmod +x "$LAB/t/hooks/pre-merge-commit"; git -C "$wt" config core.hooksPath "$LAB/t/hooks"
echo "before: HEAD=$(git -C "$wt" rev-parse HEAD) symbolic=$(git -C "$wt" symbolic-ref -q --short HEAD || echo detached)"
say "fm-landing-loop.py train --repo example/repo --prs 901 --worktree <wt> --branch fm/train-det --build"
PATH="$SHIM:$PATH" FM_HOME="$H" python3 "$LOOP" train --repo example/repo --prs 901 --worktree "$wt" --branch fm/train-det --build; echo "[exit $?]"
echo "after: HEAD=$(git -C "$wt" rev-parse HEAD) symbolic=$(git -C "$wt" symbolic-ref -q --short HEAD || echo detached) branch-left=$(git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-det && echo yes || echo no) status='$(git -C "$wt" status --porcelain)'"
