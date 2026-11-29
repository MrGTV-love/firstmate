#!/usr/bin/env bash
# Live drive of bin/fm-landing-loop.py against a disposable non-git home, real local git
# repositories, and a git-backed fake GitHub (fake-forge-gh.py). Never reaches real GitHub.
set -u
ROOT=$1; E=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
LAB=$(mktemp -d /tmp/fmll-live.XXXXXX); LAB=$(cd -P "$LAB" && pwd -P)
echo "LAB=$LAB"
home="$LAB/home"; mkdir -p "$home/state" "$home/config" "$home/data" "$LAB/shim"
cp "$E/driver/fake-forge-gh.py" "$LAB/shim/gh"
bare="$LAB/origin.git"; wt="$LAB/wt"
g() { git -C "$wt" "$@"; }
git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
g config user.name lab; g config user.email lab@example.invalid
g checkout -q -b main; echo base > "$wt/README.md"; echo c0 > "$wt/c.txt"; g add .; g commit -qm base; g push -q -u origin main
mk() { g checkout -q -b "$1" main; printf '%s\n' "$3" > "$wt/$2"; g add "$2"; g commit -qm "$1"; g push -q origin "$1"; }
mk fm/t401 a.txt 'from 401'
mk fm/t402 b.txt 'from 402'
mk fm/t403 c.txt 'conflicting 403'
mk fm/t404 d.txt 'from 404'
g checkout -q main; echo 'main moved' > "$wt/c.txt"; echo m > "$wt/m.txt"; g add .; g commit -qm 'main advance'; g push -q origin main
g checkout -q fm/t401
cat > "$LAB/forge.json" <<JSON
{"bare": "$bare", "log": "$LAB/gh-calls.log",
 "prs": {"401": {"branch": "fm/t401"}, "402": {"branch": "fm/t402"}, "403": {"branch": "fm/t403"}, "404": {"branch": "fm/t404", "fail_update": true}}}
JSON
for n in 401 402 403 404; do
  printf 'kind=ship\nmode=direct-PR\nbranch=fm/t%s\nworktree=%s\npr=https://github.com/example/repo/pull/%s\n' "$n" "$wt" "$n" > "$home/state/t$n.meta"
done
cat > "$LAB/reconcile.sh" <<R
#!/usr/bin/env bash
printf 'reconcile ran for FM_HOME=%s timeout=%s\n' "\$FM_HOME" "\$FM_PR_READY_RECONCILE_TIMEOUT" >> "$LAB/reconcile.log"
R
chmod +x "$LAB/reconcile.sh"
run() { env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_ROOT_OVERRIDE \
  PATH="$LAB/shim:$PATH" FAKE_FORGE_CFG="$LAB/forge.json" FM_HOME="$home" FM_TEST_SEAM=1 \
  FM_LANDING_LOOP_RECONCILE_BIN="$LAB/reconcile.sh" FM_LANDING_LOOP_UPDATE_POLL_SECS=5 "$@"; }
hdr() { printf '\n===== %s =====\n' "$*"; }
behind() { for n in 401 402 403 404; do printf 'PR %s behind main by %s\n' "$n" "$(git -C "$bare" rev-list --count fm/t$n..main)"; done; }
wakes() { echo "--- wake queue ($home/state/.wake-queue):"; cat "$home/state/.wake-queue" 2>/dev/null || echo '(empty)'; }

hdr "S0 home is not a git repository"; git -C "$home" rev-parse --git-dir 2>&1 | head -1
hdr "S0 before any pass"; behind
hdr "S1 plan --json (read-only)"; run python3 "$LOOP" plan --json; echo "rc=$?"
for pass in 1 2 3 4 5 6; do
  hdr "step pass $pass"; run python3 "$LOOP" step; echo "rc=$?"
  sleep 3
  behind
  echo "--- inflight: $(jq -c '.inflight | keys' "$home/state/.landing-loop/state.json")"
  echo "--- tasks: $(jq -c '.tasks | with_entries(.value |= .action)' "$home/state/.landing-loop/state.json")"
  wakes
done
hdr "update-branch PUT calls seen by the forge"; grep 'update-branch' "$LAB/gh-calls.log"
hdr "reconcile helper runs"; cat "$LAB/reconcile.log"
hdr "status"; run python3 "$LOOP" status
hdr "events"; run python3 "$LOOP" events --limit 40
hdr "backoff/completed in state.json"; jq '{backoff, completed}' "$home/state/.landing-loop/state.json"

hdr "S4 train --json WITHOUT --worktree (home is not git)"; run python3 "$LOOP" train --json; echo "rc=$?"
echo "home/.git exists? $( [ -e "$home/.git" ] && echo YES || echo no )"
hdr "S5 train --repo example/repo --prs 401,402 WITHOUT --worktree"; run python3 "$LOOP" train --repo example/repo --prs 401,402 --json; echo "rc=$?"
hdr "S5b train --repo example/repo --prs 401,402,403 --worktree"; run python3 "$LOOP" train --repo example/repo --prs 401,402,403 --worktree "$wt" --json; echo "rc=$?"
hdr "S7 train --build --worktree --branch train/batch-1"; g status --short; run python3 "$LOOP" train --build --worktree "$wt" --branch train/batch-1; echo "rc=$?"
echo "--- worktree HEAD now: $(g rev-parse --abbrev-ref HEAD)"; g log --oneline --graph -6 train/batch-1 2>&1
echo "--- files on train/batch-1:"; g ls-tree --name-only train/batch-1
ls "$home/state/.landing-loop/trains/" 2>&1; cat "$home/state/.landing-loop/trains/"* 2>/dev/null
hdr "S7b train --build again with same branch (must refuse, exit 1)"; run python3 "$LOOP" train --build --worktree "$wt" --branch train/batch-1; echo "rc=$?"
hdr "S6 first candidate's recorded worktree missing"
for n in 401 402 403 404; do sed -i '' "s|^worktree=.*|worktree=$LAB/gone|" "$home/state/t$n.meta"; done
run python3 "$LOOP" train --json; echo "rc=$?"
hdr "S8 --no-reconcile refused outside test seam"; env -u FM_TEST_SEAM PATH="$LAB/shim:$PATH" FAKE_FORGE_CFG="$LAB/forge.json" FM_HOME="$home" python3 "$LOOP" step --no-reconcile; echo "rc=$?"
echo "LAB_DONE=$LAB"
