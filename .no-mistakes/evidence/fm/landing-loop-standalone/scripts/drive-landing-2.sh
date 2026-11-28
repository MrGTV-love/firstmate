#!/usr/bin/env bash
set -u
ROOT=$1; LAB=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
. "$(dirname "$0")/shims.sh"
say() { printf '\n$ %s\n' "$*"; }
U="https://github.com/example/repo/pull"
st() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"]), "| backoff:", list(d.get("backoff",{})), "| completed_heads:", list(d.get("completed_heads",{}))); print("tasks:", {k:v["action"] for k,v in d["tasks"].items()})' "$1/state/.landing-loop/state.json"; }

echo "=== S5 torn-down task worktree releases the held serial slot (no wake), next PR admitted ==="
H="$LAB/r1/home"; SHIM="$LAB/r1/shim"; NM="$LAB/r1/nm"; mkdir -p "$H/state"
loop() { say "fm-landing-loop.py $*"; PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$SHIM/fake-duration.py" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" "$@"; echo "[exit $?]"; }
read -r WA HA TA <<<"$(make_git_pair "$LAB/r1/ra" fm/rel-a a.txt ma.txt 0)"
read -r WB HB TB <<<"$(make_git_pair "$LAB/r1/rb" fm/rel-b b.txt mb.txt 0)"
printf 'kind=ship\nmode=no-mistakes\nbranch=fm/rel-a\nworktree=%s\npr=%s/401\n' "$WA" "$U" > "$H/state/rel-a.meta"
printf 'kind=ship\nmode=no-mistakes\nbranch=fm/rel-b\nworktree=%s\npr=%s/402\n' "$WB" "$U" > "$H/state/rel-b.meta"
cat > "$LAB/r1/gh.json" <<JSON
{"prs": {$(pr_entry "$U/401" "$HA" fm/rel-a "$TA"), $(pr_entry "$U/402" "$HB" fm/rel-b "$TB")},
 "compares": {"$HA": {"base_commit": {"sha": "$TA"}, "behind_by": 1}, "$HB": {"base_commit": {"sha": "$TB"}, "behind_by": 1}}}
JSON
write_shims "$SHIM" "$LAB/r1/gh.json" "$NM"; write_duration_shim "$SHIM" "$NM/duration.log"
loop step --no-reconcile; sleep 1
loop step --no-reconcile; st "$H"
say "rm -rf <rel-a worktree>; rm <rel-a meta>   # what fm-teardown.sh does while the rerun is still 'running'"
rm -rf "$WA"; rm -f "$H/state/rel-a.meta"
loop step --no-reconcile; st "$H"
loop events --limit 10
echo "--- wake queue lines for rel-a (expect none):"; grep -c 'landing-loop rel-a' "$H/state/.wake-queue" 2>/dev/null || echo 0
echo "--- no-mistakes rerun calls:"; cat "$NM/calls.log"

echo; echo "=== S4 direct-PR: server-side update-branch bound to expected_head_sha; local worktree untouched ==="
H="$LAB/d/home"; SHIM="$LAB/d/shim"; NM="$LAB/d/nm"; mkdir -p "$H/state"
read -r WD HD TD <<<"$(make_git_pair "$LAB/d/r" fm/direct-a d.txt md.txt 0)"
printf 'local unpushed\n' > "$WD/unpushed.txt"; git -C "$WD" add unpushed.txt; git -C "$WD" commit -q -m unpushed
LOCAL=$(git -C "$WD" rev-parse HEAD)
printf 'kind=ship\nmode=direct-PR\nbranch=fm/direct-a\nworktree=%s\npr=%s/501\n' "$WD" "$U" > "$H/state/direct-a.meta"
cat > "$LAB/d/gh.json" <<JSON
{"update_advance_head": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "prs": {$(pr_entry "$U/501" "$HD" fm/direct-a "$TD")},
 "compares": {"$HD": {"base_commit": {"sha": "$TD"}, "behind_by": 1}}}
JSON
write_shims "$SHIM" "$LAB/d/gh.json" "$NM"
loop step --no-reconcile
for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; [ "$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["inflight"]))' "$H/state/.landing-loop/state.json")" = 0 ] && break; PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 python3 "$LOOP" step --no-reconcile >/dev/null; done
loop step --no-reconcile; st "$H"
echo "--- gh calls that mutate (PUT):"; grep -- '-X PUT' "$LAB/d/gh.json.calls"
echo "--- any 'gh pr merge' or git push calls by the loop:"; grep -E '^pr merge' "$LAB/d/gh.json.calls" || echo none
echo "local HEAD before=$LOCAL after=$(git -C "$WD" rev-parse HEAD)"
echo "origin fm/direct-a=$(git --git-dir="$LAB/d/r/origin.git" rev-parse refs/heads/fm/direct-a) (PR head was $HD)"
loop events --limit 10

echo; echo "=== S9 failed update backs off and wakes Main once; no retry in backoff ==="
H="$LAB/f/home"; SHIM="$LAB/f/shim"; NM="$LAB/f/nm"; mkdir -p "$H/state" "$NM"
read -r WF HF TF <<<"$(make_git_pair "$LAB/f/r" fm/fail-a f.txt mf.txt 0)"
printf 'kind=ship\nmode=no-mistakes\nbranch=fm/fail-a\nworktree=%s\npr=%s/601\n' "$WF" "$U" > "$H/state/fail-a.meta"
cat > "$LAB/f/gh.json" <<JSON
{"prs": {$(pr_entry "$U/601" "$HF" fm/fail-a "$TF")}, "compares": {"$HF": {"base_commit": {"sha": "$TF"}, "behind_by": 1}}}
JSON
write_shims "$SHIM" "$LAB/f/gh.json" "$NM"; write_duration_shim "$SHIM" "$NM/duration.log"; echo 1 > "$NM/rerun-rc"
loop step --no-reconcile; sleep 1
loop step --no-reconcile; loop step --no-reconcile; st "$H"
echo "--- rerun attempts (expect 1):"; wc -l < "$NM/calls.log"
echo "--- wake lines for fail-a (expect 1):"; grep -c 'landing-loop fail-a' "$H/state/.wake-queue"
grep 'landing-loop fail-a' "$H/state/.wake-queue" | cut -f5 | sed "s#$LAB#<LAB>#g"
