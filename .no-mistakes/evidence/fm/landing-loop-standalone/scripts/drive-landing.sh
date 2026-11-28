#!/usr/bin/env bash
# Live drive of bin/fm-landing-loop.py in a disposable lab home.
set -u
ROOT=$1; LAB=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
. "$(dirname "$0")/shims.sh"
H="$LAB/home"; SHIM="$LAB/shim"; NM="$LAB/nm"
mkdir -p "$H/state" "$H/config" "$H/data"
say() { printf '\n$ %s\n' "$*"; }
loop() { say "fm-landing-loop.py $*"; PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$SHIM/fake-duration.py" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" "$@"; echo "[exit $?]"; }
read -r WA HA TA <<<"$(make_git_pair "$LAB/ra" fm/live-a a.txt ma.txt 0)"
read -r WB HB TB <<<"$(make_git_pair "$LAB/rb" fm/live-b b.txt mb.txt 0)"
read -r WC HC TC <<<"$(make_git_pair "$LAB/rc" fm/live-c c.txt mc.txt 1)"
U="https://github.com/example/repo/pull"
meta() { printf 'kind=ship\nmode=no-mistakes\nbranch=fm/live-%s\nworktree=%s\npr=%s\n' "$1" "$2" "$3" > "$H/state/live-$1.meta"; }
meta a "$WA" "$U/301"; meta b "$WB" "$U/302"; meta c "$WC" "$U/303"
cat > "$LAB/gh.json" <<JSON
{"prs": {$(pr_entry "$U/301" "$HA" fm/live-a "$TA"), $(pr_entry "$U/302" "$HB" fm/live-b "$TB"), $(pr_entry "$U/303" "$HC" fm/live-c "$TC")},
 "compares": {"$HA": {"base_commit": {"sha": "$TA"}, "behind_by": 1}, "$HB": {"base_commit": {"sha": "$TB"}, "behind_by": 1}, "$HC": {"base_commit": {"sha": "$TC"}, "behind_by": 1}}}
JSON
write_shims "$SHIM" "$LAB/gh.json" "$NM"
write_duration_shim "$SHIM" "$NM/duration.log"

echo "=== S2 serial admission + S3 conflict wake ==="
loop plan
loop step --no-reconcile
loop status
sleep 1
echo "--- no-mistakes rerun calls so far:"; cat "$NM/calls.log"
echo "--- fm-duration.py args the loop requested:"; cat "$NM/duration.log"
echo "--- wake queue:"; cat "$H/state/.wake-queue" 2>/dev/null
loop step --no-reconcile
echo "--- slot still held by live-a (run 01LIVEfm_live_a reports running); live-b must NOT have started:"
cat "$NM/calls.log"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"])); print({k:v["action"] for k,v in d["tasks"].items()})' "$H/state/.landing-loop/state.json"
echo "--- wake queue after repeat pass (conflict wake must stay at 1):"; grep -c 'landing-loop live-c' "$H/state/.wake-queue"

echo; echo "=== S6a library classifier: status 'passed' is not a terminal word; slot stays held ==="
printf 'id: "01LIVEfm_live_a"\nstatus: passed\nbranch: fm/live-a\n' > "$NM/run-01LIVEfm_live_a"
loop step --no-reconcile
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"])); print("completed_heads:", list(d.get("completed_heads",{})))' "$H/state/.landing-loop/state.json"

echo; echo "=== S6b terminal 'completed' releases slot as passed; next PR admitted ==="
printf 'id: "01LIVEfm_live_a"\nstatus: completed\nbranch: fm/live-a\n' > "$NM/run-01LIVEfm_live_a"
loop step --no-reconcile
sleep 1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"])); print("completed_heads:", list(d.get("completed_heads",{}))); print({k:v["action"] for k,v in d["tasks"].items()})' "$H/state/.landing-loop/state.json"
echo "--- no-mistakes rerun calls:"; cat "$NM/calls.log"

echo; echo "=== S6c parked gate (top-level status running + gate block) fails fast into backoff + wake ==="
cat > "$NM/run-01LIVEfm_live_b" <<'T'
run:
  id: "01LIVEfm_live_b"
  branch: fm/live-b
  status: running
  awaiting_agent: parked 10s
gate:
  step: review
  status: awaiting_approval
T
loop step --no-reconcile
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"])); print("backoff:", list(d.get("backoff",{})))' "$H/state/.landing-loop/state.json"
echo "--- wake queue:"; cat "$H/state/.wake-queue"
loop events --limit 20
