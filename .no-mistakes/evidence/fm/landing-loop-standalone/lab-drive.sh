#!/usr/bin/env bash
# Manual live drive of bin/fm-landing-loop.py and bin/fm-landing-loop-install.sh
# in a disposable lab: local bare git origin, fake gh (stands in for GitHub only),
# fake no-mistakes (stands in for the daemon only), fake launchctl + temp agent dir.
# Real gh is never reachable: the shim dir is first on PATH, GH_TOKEN is a dummy,
# and GH_CONFIG_DIR is a temp dir.
set -u
ROOT=${ROOT:?}
LOOP="$ROOT/bin/fm-landing-loop.py"
INSTALL="$ROOT/bin/fm-landing-loop-install.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-landing-lab.XXXXXX")
HOME_DIR="$LAB/home"; SHIM="$LAB/shim"; REPO="$LAB/repo"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data" "$SHIM" "$LAB/ghcfg"
export GH_TOKEN=dummy-lab-token-not-real GH_CONFIG_DIR="$LAB/ghcfg"
export PATH="$SHIM:$PATH"
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$HOME_DIR"
banner() { printf '\n===== %s =====\n' "$*"; }
J() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2]), indent=1, sort_keys=True))' "$@"; }

banner "setup: lab at $LAB"
git init -q --bare "$REPO/origin.git"
git clone -q "$REPO/origin.git" "$REPO/main" 2>/dev/null
g() { git -C "$REPO/main" "$@"; }
g config user.name Lab; g config user.email lab@example.invalid
g checkout -q -b main
printf 'base\n' > "$REPO/main/README.md"; printf 'c original\n' > "$REPO/main/c.txt"
g add .; g commit -q -m base; g push -q -u origin main
mk_branch() {  # <branch> <file> <content>
  g checkout -q -b "$1" main; printf '%s\n' "$3" > "$REPO/main/$2"; g add "$2"; g commit -q -m "$1"; g push -q origin "$1"; g rev-parse HEAD
}
H301=$(mk_branch fm/t301 a.txt 'from 301')
H302=$(mk_branch fm/t302 b.txt 'from 302')
H303=$(mk_branch fm/t303 c.txt 'conflicting 303')
H305=$(mk_branch fm/t305 e.txt 'from 305')
g checkout -q main
printf 'main advanced\n' > "$REPO/main/m.txt"; printf 'c changed on main\n' > "$REPO/main/c.txt"
g add .; g commit -q -m 'main advance'; g push -q origin main
TIP=$(g rev-parse HEAD)
for b in t301 t302 t303 t305; do git -C "$REPO/main" worktree add -q "$REPO/$b" "fm/$b"; done
# The merge commit fake-GitHub will report as PR 302's new head after update-branch.
ADV302=$(git -C "$REPO/t302" commit-tree "$(git -C "$REPO/t302" merge-tree --write-tree "$TIP" "$H302")" -p "$H302" -p "$TIP" -m 'Merge main into fm/t302')
echo "base tip $TIP; heads 301=$H301 302=$H302 303=$H303 305=$H305; 302 server merge=$ADV302"
U="https://github.com/example/lab/pull"
w() { python3 - "$HOME_DIR/state/$1.meta" "${@:2}" <<'PY'
import sys; open(sys.argv[1],"w").write("".join(a+"\n" for a in sys.argv[2:]))
PY
}
w task-301 kind=ship mode=no-mistakes branch=fm/t301 "worktree=$REPO/t301" "pr=$U/301"
w task-302 kind=ship mode=direct-PR branch=fm/t302 "worktree=$REPO/t302" "pr=$U/302"
w task-303 kind=ship mode=no-mistakes branch=fm/t303 "worktree=$REPO/t303" "pr=$U/303"
w task-305 kind=ship mode=no-mistakes branch=fm/t305 "worktree=$REPO/t305" "pr=$U/305"

python3 - "$LAB/gh.json" <<PY
import json, sys
def v(n, h, br, merge="MERGEABLE"):
    return {"view": {"state": "OPEN", "isDraft": False, "mergeable": merge, "mergeStateStatus": "BEHIND",
      "headRefOid": h, "headRefName": br, "baseRefName": "main", "baseRefOid": "$TIP",
      "statusCheckRollup": [{"__typename": "CheckRun", "name": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-27T00:00:00Z"}]}}
d = {"prs": {"$U/301": v(301, "$H301", "fm/t301"), "$U/302": v(302, "$H302", "fm/t302"),
             "$U/303": v(303, "$H303", "fm/t303"), "$U/305": v(305, "$H305", "fm/t305")},
     "compares": {h: {"base_commit": {"sha": "$TIP"}, "behind_by": 1} for h in ["$H301", "$H302", "$H303", "$H305"]},
     "advance": {"302": "$ADV302"}, "log": "$LAB/gh-calls.log"}
d["compares"]["$ADV302"] = {"base_commit": {"sha": "$TIP"}, "behind_by": 0}
json.dump(d, open(sys.argv[1], "w"), indent=1)
PY
cat > "$SHIM/gh" <<SH
#!/usr/bin/env python3
# Fake GitHub for the lab only.
import json, sys
P = "$LAB/gh.json"
d = json.load(open(P)); a = sys.argv[1:]
open(d["log"], "a").write("gh " + " ".join(a) + "\n")
if a[:2] == ["pr", "view"]:
    e = d["prs"].get(a[2]);  print(json.dumps(e["view"])) if e else sys.exit(1); sys.exit(0)
if a[:1] == ["api"] and len(a) > 1 and "/compare/" in a[1]:
    for k, c in d["compares"].items():
        if k in a[1]: print(json.dumps(c)); sys.exit(0)
    sys.exit(1)
if a[:2] == ["api", "graphql"]:
    kv = dict(t.split("=", 1) for i, t in enumerate(a) if i and a[i-1] in ("-f", "-F") and "=" in t)
    e = d["prs"].get(f"https://github.com/{kv.get('owner')}/{kv.get('repo')}/pull/{kv.get('number')}")
    if not e: sys.exit(1)
    x = e["view"]
    print(json.dumps({"data": {"repository": {"pullRequest": {"state": x["state"], "isDraft": x["isDraft"],
      "baseRefName": x["baseRefName"], "headRefOid": x["headRefOid"], "baseRef": {"target": {"oid": x["baseRefOid"]}}}}}})); sys.exit(0)
if a[:3] == ["api", "-X", "PUT"] and a[3].endswith("/update-branch"):
    n = a[3].split("/")[-2]
    if n in d["advance"]:
        d["prs"][f"https://github.com/example/lab/pull/{n}"]["view"]["headRefOid"] = d["advance"][n]
        json.dump(d, open(P, "w"), indent=1)
    print(json.dumps({"message": "Updating pull request branch."})); sys.exit(0)
sys.exit(1)
SH
cat > "$SHIM/no-mistakes" <<'SH'
#!/usr/bin/env bash
# Fake no-mistakes daemon. Per-worktree status file .lab-nm-status: "<id> <status>".
br=$(git rev-parse --abbrev-ref HEAD); f="$PWD/.git-lab-nm-status"; f=$(git rev-parse --git-dir)/lab-nm-status
if [ "$1" = axi ] && [ "$2" = status ]; then
  if [ -f "$f" ]; then read -r id st < "$f"; else id=run_prior0001; st=completed; fi
  printf 'id: %s\nstatus: %s\nbranch: %s\n' "$id" "$st" "$br"; exit 0
fi
if [ "$1" = rerun ]; then
  printf '%s rerun %s\n' "$PWD" "$*" >> "$LAB_NM_LOG"
  id="run_${br##*/}lab01"; printf '%s running\n' "$id" > "$f"
  printf 'Rerun started for %s %s\n' "$br" "$id"; exit 0
fi
exit 1
SH
cat > "$SHIM/fake-duration.py" <<PY
#!/usr/bin/env python3
import subprocess, sys
a = sys.argv[1:]; s = a.index("--")
open("$LAB/duration.log", "a").write(" ".join(a[:s]) + "\n")
sys.exit(subprocess.run(a[s+1:]).returncode)
PY
cat > "$SHIM/reconcile.sh" <<SH
#!/usr/bin/env bash
printf 'reconcile ran FM_HOME=%s FM_PR_READY_RECONCILE_TIMEOUT=%s\n' "\$FM_HOME" "\$FM_PR_READY_RECONCILE_TIMEOUT" >> "$LAB/reconcile.log"
SH
chmod +x "$SHIM"/*
export LAB_NM_LOG="$LAB/nm.log"
echo "gh resolves to: $(command -v gh)"; echo "no-mistakes resolves to: $(command -v no-mistakes)"
SEAM=(env FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$SHIM/fake-duration.py" FM_LANDING_LOOP_RECONCILE_BIN="$SHIM/reconcile.sh" FM_LANDING_LOOP_UPDATE_POLL_SECS=20)
ST="$HOME_DIR/state/.landing-loop/state.json"
tasks() { J "$ST" '{k: v["action"] + " | " + v["reason"] for k, v in d["tasks"].items()}'; }
wakes() { echo "wake-queue lines:"; grep -n 'landing-loop' "$HOME_DIR/state/.wake-queue" 2>/dev/null || echo "(none)"; }
nmset() { printf '%s %s\n' "$2" "$3" > "$(git -C "$REPO/$1" rev-parse --git-dir)/lab-nm-status"; }

banner "S0 plan (read-only) before any pass"
python3 "$LOOP" plan

banner "S1+S2 step #1: reconcile phase runs, one clean stale PR admitted (serial), conflict wakes Main"
"${SEAM[@]}" python3 "$LOOP" step; echo "step rc=$?"
echo "reconcile.log:"; cat "$LAB/reconcile.log"
J "$ST" 'd["last_reconcile"]'
tasks; wakes
sleep 1; echo "nm.log:"; cat "$LAB/nm.log" 2>/dev/null; echo "duration.log:"; cat "$LAB/duration.log" 2>/dev/null

banner "S2 step #2 while 301 run is still running: slot stays held, 302 not admitted, conflict wake not repeated"
"${SEAM[@]}" python3 "$LOOP" step --no-reconcile; echo "step rc=$?"
tasks; wakes

banner "S5 single-flight: a second step while the lock is held does nothing and exits 0"
before=$(J "$ST" 'd["last_step_at"]')
python3 - "$HOME_DIR/state/.landing-loop/lock" "${SEAM[@]}" python3 "$LOOP" step --no-reconcile <<'PY'
import fcntl, subprocess, sys
f = open(sys.argv[1], "a+"); fcntl.flock(f, fcntl.LOCK_EX)
r = subprocess.run(sys.argv[2:]); print("locked step rc=", r.returncode)
PY
sleep 1; after=$(J "$ST" 'd["last_step_at"]'); echo "last_step_at before=$before after=$after"

banner "S3 301 run completes -> slot released, direct-PR 302 admitted, server-side update-branch with expected_head_sha"
nmset t301 run_t301lab01 completed
"${SEAM[@]}" python3 "$LOOP" step --no-reconcile; echo "step rc=$?"
tasks
for i in $(seq 1 30); do sleep 1; "${SEAM[@]}" python3 "$LOOP" step --no-reconcile; [ "$(J "$ST" 'len(d["inflight"])')" = 0 ] && break; done
echo "inflight after 302 settles: $(J "$ST" 'd["inflight"]')"
echo "update-branch calls:"; grep 'update-branch' "$LAB/gh-calls.log"
echo "302 worktree HEAD untouched: $(git -C "$REPO/t302" rev-parse HEAD) (was $H302)"
tasks; wakes

banner "S4 305 admitted; its rerun ends failed -> backoff + one update-failed wake; repeat passes do not relaunch"
J "$ST" '{k: v["action"] for k, v in d["tasks"].items()}'
"${SEAM[@]}" python3 "$LOOP" step --no-reconcile >/dev/null
nmset t305 run_t305lab01 failed
"${SEAM[@]}" python3 "$LOOP" step --no-reconcile; "${SEAM[@]}" python3 "$LOOP" step --no-reconcile; "${SEAM[@]}" python3 "$LOOP" step --no-reconcile
tasks
echo "backoff: $(J "$ST" 'd["backoff"]')"
echo "rerun launches per task:"; awk '{print $1}' "$LAB/nm.log" | sort | uniq -c
wakes

banner "S6 completed-head dedup: 301 head unchanged on forge -> not relaunched"
J "$ST" 'd["tasks"]["task-301"]'

banner "S7 status and events"
python3 "$LOOP" status
python3 "$LOOP" events --limit 30

banner "S8 train plan + build: cumulative conflict-free batch, Train-member closes block"
git -C "$REPO/main" checkout -q main
python3 "$LOOP" train --repo example/lab --prs 301,302,303,305 --base main
python3 "$LOOP" train --repo example/lab --prs 301,302,303,305 --base main --build --worktree "$REPO/main" --branch fm/train-lab-1; echo "train build rc=$?"
echo "branch now: $(git -C "$REPO/main" rev-parse --abbrev-ref HEAD)"
git -C "$REPO/main" log --oneline --graph -8
echo "files on train branch:"; git -C "$REPO/main" ls-tree --name-only HEAD
echo "--- re-build with same branch name must refuse:"
python3 "$LOOP" train --repo example/lab --prs 301,302 --base main --build --worktree "$REPO/main" --branch fm/train-lab-1; echo "rebuild rc=$?"
ls "$HOME_DIR/state/.landing-loop/trains/" 2>/dev/null

banner "S9 adversarial: --no-reconcile refused outside test seam"
env -u FM_TEST_SEAM python3 "$LOOP" step --no-reconcile; echo "rc=$?"

banner "S10 installer: --print renders a plist that passes plutil -lint"
python3 - <<'PY' >/dev/null
PY
FM_HOME="$HOME_DIR" bash "$INSTALL" install --print --interval 60 > "$LAB/rendered.plist"; echo "print rc=$?"
cat "$LAB/rendered.plist"
plutil -lint "$LAB/rendered.plist"
echo "--- interval below 30 refused:"; FM_HOME="$HOME_DIR" bash "$INSTALL" install --print --interval 10; echo "rc=$?"
cat > "$SHIM/launchctl" <<SH
#!/usr/bin/env bash
echo "launchctl \$*" >> "$LAB/launchctl.log"
case "\$1" in
  bootstrap) touch "$LAB/loaded";;
  bootout) rm -f "$LAB/loaded";;
  print) [ -f "$LAB/loaded" ];;
esac
SH
chmod +x "$SHIM/launchctl"
IS=(env FM_TEST_SEAM=1 FM_LANDING_LOOP_AGENT_DIR="$LAB/agents" FM_LANDING_LOOP_LAUNCHCTL="$SHIM/launchctl" FM_HOME="$HOME_DIR")
echo "--- seam without overrides refused:"; env FM_TEST_SEAM=1 FM_HOME="$HOME_DIR" bash "$INSTALL" status; echo "rc=$?"
"${IS[@]}" bash "$INSTALL" install --interval 60; echo "install rc=$?"
"${IS[@]}" bash "$INSTALL" status
"${IS[@]}" bash "$INSTALL" install --interval 90; echo "reinstall rc=$?"
grep -A1 StartInterval "$LAB/agents/"*.plist
"${IS[@]}" bash "$INSTALL" uninstall; echo "uninstall rc=$?"
"${IS[@]}" bash "$INSTALL" status
echo "launchctl.log:"; cat "$LAB/launchctl.log"
ls -la "$LAB/agents"
echo "--- state dir untouched by uninstall: $(ls "$HOME_DIR/state/.landing-loop")"

banner "teardown"
git -C "$REPO/main" worktree list
rm -rf "$LAB"; echo "removed $LAB"
