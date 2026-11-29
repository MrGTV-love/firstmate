#!/usr/bin/env bash
# Second live drive: cumulative train proof, no-mistakes merge-train rerun + completed-head dedup,
# single-flight lock, and the real bin/fm-pr-ready-reconcile.sh on an empty home.
# GitHub is the local git-backed shim fake-forge-gh.py; no-mistakes and fm-duration are local shims.
set -u
ROOT=$1; E=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
LAB=$(mktemp -d /tmp/fmll-live2.XXXXXX); LAB=$(cd -P "$LAB" && pwd -P)
echo "LAB=$LAB"
home="$LAB/home"; mkdir -p "$home/state" "$home/config" "$home/data" "$LAB/shim"
cp "$E/driver/fake-forge-gh.py" "$LAB/shim/gh"
cat > "$LAB/shim/no-mistakes" <<NM
#!/usr/bin/env bash
if [ "\$1" = axi ] && [ "\$2" = status ]; then printf 'status: completed\nbranch: %s\n' "\$(git rev-parse --abbrev-ref HEAD)"; exit 0; fi
printf '%s | no-mistakes %s\n' "\$PWD" "\$*" >> "$LAB/nm.log"; exit 0
NM
cat > "$LAB/shim/fake-duration.py" <<PY
#!/usr/bin/env python3
import subprocess, sys
a = sys.argv[1:]; s = a.index("--")
open("$LAB/duration.log", "a").write("fm-duration.py " + " ".join(a) + "\n")
sys.exit(subprocess.run(a[s + 1:]).returncode)
PY
chmod +x "$LAB/shim/"*
bare="$LAB/origin.git"; wt="$LAB/wt"; g() { git -C "$wt" "$@"; }
git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
g config user.name lab; g config user.email lab@example.invalid
g checkout -q -b main; echo base > "$wt/README.md"; g add .; g commit -qm base; g push -q -u origin main
mk() { g checkout -q -b "$1" main; printf '%s\n' "$3" > "$wt/$2"; g add "$2"; g commit -qm "$1"; g push -q origin "$1"; }
mk fm/t501 a.txt 'from 501'
mk fm/t502 b.txt 'from 502'
mk fm/t503 a.txt 'different a.txt from 503'   # clean vs main, conflicts only with 501
mk fm/t510 n.txt 'no-mistakes task 510'
g checkout -q main; echo m > "$wt/m.txt"; g add .; g commit -qm 'main advance'; g push -q origin main
g checkout -q fm/t501
git -C "$wt" worktree add -q "$LAB/wt510" fm/t510
cat > "$LAB/forge.json" <<JSON
{"bare": "$bare", "log": "$LAB/gh-calls.log",
 "prs": {"501": {"branch": "fm/t501"}, "502": {"branch": "fm/t502"}, "503": {"branch": "fm/t503"}, "510": {"branch": "fm/t510"}}}
JSON
for n in 501 502 503; do
  printf 'kind=ship\nmode=direct-PR\nbranch=fm/t%s\nworktree=%s\npr=https://github.com/example/repo/pull/%s\n' "$n" "$wt" "$n" > "$home/state/t$n.meta"
done
printf 'kind=ship\nmode=no-mistakes\nbranch=fm/t510\nworktree=%s\npr=https://github.com/example/repo/pull/510\n' "$LAB/wt510" > "$home/state/t510.meta"
base_env() { env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ROOT_OVERRIDE \
  PATH="$LAB/shim:$PATH" FAKE_FORGE_CFG="$LAB/forge.json" FM_HOME="$home" "$@"; }
seam() { base_env FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$LAB/shim/fake-duration.py" FM_LANDING_LOOP_UPDATE_POLL_SECS=5 "$@"; }
hdr() { printf '\n===== %s =====\n' "$*"; }

hdr "S-cumulative: train --json, no --worktree; 503 is clean vs main but conflicts with 501"
printf 'merge-tree main+503 alone: '; git -C "$bare" merge-tree --write-tree main fm/t503 >/dev/null && echo clean || echo CONFLICT
printf 'merge-tree 501+503: '; git -C "$bare" merge-tree --write-tree fm/t501 fm/t503 >/dev/null && echo clean || echo CONFLICT
seam python3 "$LOOP" train --json | jq '{selected: [.selected[].pr], excluded, closes_block}'; echo "rc=${PIPESTATUS[0]}"

hdr "S-single-flight: two overlapping steps"
cat > "$LAB/slow-reconcile.sh" <<R
#!/usr/bin/env bash
echo "reconcile start \$(date +%s)" >> "$LAB/reconcile.log"; sleep 8; echo "reconcile end \$(date +%s)" >> "$LAB/reconcile.log"
R
chmod +x "$LAB/slow-reconcile.sh"
FM_LANDING_LOOP_RECONCILE_BIN="$LAB/slow-reconcile.sh" seam python3 "$LOOP" step > "$LAB/stepA.out" 2>&1 &
pidA=$!
sleep 2
t0=$(date +%s); FM_LANDING_LOOP_RECONCILE_BIN="$LAB/slow-reconcile.sh" seam python3 "$LOOP" step; rcB=$?; t1=$(date +%s)
echo "second step: rc=$rcB, took $((t1 - t0))s while the first held the lock"
wait $pidA; echo "first step: rc=$?"
echo "--- reconcile.log (one start/end pair = one pass ran reconcile):"; cat "$LAB/reconcile.log"
echo "--- update-branch PUTs so far:"; grep -c update-branch "$LAB/gh-calls.log"; grep update-branch "$LAB/gh-calls.log"
echo "--- inflight: $(jq -c '.inflight | keys' "$home/state/.landing-loop/state.json")"

hdr "S-no-mistakes merge-train + completed-head dedup: keep stepping"
for pass in 1 2 3 4 5 6 7 8; do
  seam python3 "$LOOP" step --no-reconcile; sleep 2
  echo "pass $pass: inflight=$(jq -c '.inflight | keys' "$home/state/.landing-loop/state.json") tasks=$(jq -c '.tasks | with_entries(.value |= .action)' "$home/state/.landing-loop/state.json")"
done
echo "--- fm-duration invocations (rerun wrapper):"; cat "$LAB/duration.log" 2>/dev/null || echo '(none)'
echo "--- no-mistakes rerun invocations:"; cat "$LAB/nm.log" 2>/dev/null || echo '(none)'
echo "--- completed_heads:"; jq '.completed_heads' "$home/state/.landing-loop/state.json"
echo "--- t510 row:"; seam python3 "$LOOP" status | grep t510
echo "--- forge PR 510 head unchanged (rerun shim does not push): $(git -C "$bare" rev-parse fm/t510)"
echo "--- wake queue:"; cat "$home/state/.wake-queue" 2>/dev/null || echo '(empty)'

hdr "S-real-reconcile: real bin/fm-pr-ready-reconcile.sh, no seam, fresh home with zero metas"
h2="$LAB/home-empty"; mkdir -p "$h2/state" "$h2/config" "$h2/data"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_TEST_SEAM -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ROOT_OVERRIDE \
  PATH="$LAB/shim:$PATH" FAKE_FORGE_CFG="$LAB/forge.json" FM_HOME="$h2" python3 "$LOOP" step; echo "rc=$?"
jq '.last_reconcile' "$h2/state/.landing-loop/state.json"
echo "LAB_DONE=$LAB"
