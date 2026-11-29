#!/usr/bin/env bash
# Live drive of bin/fm-landing-loop.py and bin/fm-landing-loop-install.sh against
# disposable lab homes, a real local git forge, and a network-free gh stand-in.
# Usage: live-drive.sh <repo-root> <evidence-dir>
set -u
ROOT=$1 EV=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-landing-live.XXXXXX")
LAB=$(cd -P "$LAB" && pwd -P)
trap 'rm -rf "$LAB"' EXIT
SHIM="$LAB/shim"
mkdir -p "$SHIM"
cp "$EV/forge-gh.py" "$SHIM/gh"; cp "$EV/fake-no-mistakes.sh" "$SHIM/no-mistakes"
printf '#!/bin/sh\necho "lab: gh-axi disabled" >&2\nexit 1\n' > "$SHIM/gh-axi"
chmod +x "$SHIM/gh" "$SHIM/no-mistakes" "$SHIM/gh-axi"
# Even if the stub were bypassed, real gh has no credentials here.
export GH_CONFIG_DIR="$LAB/no-gh-config" GH_TOKEN=invalid-lab-token GITHUB_TOKEN=invalid-lab-token
export PATH="$SHIM:$PATH"
unset FM_REVIEW_RUNNER NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid

say() { printf '\n===== %s =====\n' "$*"; }
run() { printf '$ %s\n' "$*"; "$@"; local rc=$?; printf '[exit %s]\n' "$rc"; return 0; }

# build_forge <forge_dir>: one real bare origin with main + PR branches, each checked out in its own worktree.
build_forge() {
  local F=$1
  mkdir -p "$F"
  git init -q --bare "$F/origin.git"
  git clone -q "$F/origin.git" "$F/seed" 2>/dev/null
  ( cd "$F/seed" && git checkout -q -b main && printf 'base\n' > README.md && printf 'shared v1\n' > shared.txt \
      && git add . && git commit -q -m 'base' && git push -q -u origin main )
  mkbranch() {  # <branch> <file> <content>
    ( cd "$F/seed" && git checkout -q -b "$1" main && printf '%s\n' "$3" > "$2" && git add "$2" \
        && git commit -q -m "work on $1" && git push -q -u origin "$1" && git checkout -q main )
  }
  shift; "$@"
  # main advances AFTER the PR branches were cut, so every PR is stale-base.
  ( cd "$F/seed" && printf 'shared v2 from main\n' > shared.txt && printf 'main advance\n' > main-only.txt \
      && git add . && git commit -q -m 'main advance' && git push -q origin main )
}
add_wt() {  # <forge> <branch> -> path
  local F=$1 b=$2 p="$1/wt-${2##*/}"
  git clone -q "$F/origin.git" "$p" && git -C "$p" checkout -q "$b"
  printf '%s' "$p"
}
meta() {  # <home> <task> <mode> <branch> <wt> <num>
  printf 'kind=ship\nmode=%s\nbranch=%s\nworktree=%s\npr=https://github.com/example/landing/pull/%s\n' "$3" "$4" "$5" "$6" > "$1/state/$2.meta"
}
lab_home() { "$ROOT/bin/fm-lab-home.sh" create "$1" >/dev/null && printf '%s' "$1"; }

########## Lab A: step (reconcile, serial updates, conflict wake, dedup, failure backoff) ##########
say "LAB A setup: 4 stale-base PRs on one real git forge"
FA="$LAB/forgeA"
build_forge "$FA" true
# Recreate branches from the pre-advance base explicitly.
( cd "$FA/seed" && base=$(git rev-parse main~1)
  for spec in "fm/alpha alpha.txt alpha" "fm/beta beta.txt beta" "fm/gamma gamma.txt gamma" "fm/delta shared.txt delta-edits-shared" "fm/eps eps.txt eps" "fm/zeta zeta.txt zeta"; do
    set -- $spec
    git checkout -q -B "$1" "$base" && printf '%s\n' "$3" > "$2" && git add "$2" && git commit -q -m "work on $1" && git push -q -f origin "$1"
  done; git checkout -q main )
cat > "$FA/prs.json" <<'J'
{"201": {"branch": "fm/alpha"}, "202": {"branch": "fm/beta"}, "203": {"branch": "fm/gamma"}, "204": {"branch": "fm/delta"}, "205": {"branch": "fm/eps"}, "206": {"branch": "fm/zeta"}}
J
HA=$(lab_home "$LAB/homeA")
meta "$HA" alpha direct-PR fm/alpha "$(add_wt "$FA" fm/alpha)" 201
meta "$HA" delta direct-PR fm/delta "$(add_wt "$FA" fm/delta)" 204
WT_BETA=$(add_wt "$FA" fm/beta); WT_GAMMA=$(add_wt "$FA" fm/gamma); WT_EPS=$(add_wt "$FA" fm/eps); WT_ZETA=$(add_wt "$FA" fm/zeta)
ALPHA_OLD=$(git --git-dir "$FA/origin.git" rev-parse fm/alpha); MAIN_TIP=$(git --git-dir "$FA/origin.git" rev-parse main)
export FORGE_DIR="$FA"
for n in 201 202 203 204 205 206; do
  printf 'PR %s behind main by: ' "$n"; gh api "repos/example/landing/compare/main...$(gh pr view https://github.com/example/landing/pull/$n --json x | python3 -c 'import json,sys;print(json.load(sys.stdin)["headRefOid"])')?per_page=1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["behind_by"])'
done
: > "$FA/gh-calls.log"
STEP_ENV=(env FM_HOME="$HA" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$EV/record-duration.py" FM_LANDING_LOOP_UPDATE_POLL_SECS=10 NM_FAIL_BRANCH=fm/eps NM_NOPUSH_BRANCH=fm/zeta)

say "A1 read-only plan before any pass"
run "${STEP_ENV[@]}" python3 "$LOOP" plan

say "A2 step #1 WITH phase-1 reconcile (real bin/fm-pr-ready-reconcile.sh; no watcher running; only direct-PR metas registered so no real fm-duration/cpu-pool call is possible)"
ls "$HA/state"/*.meta
pgrep -fl 'fm-watch.sh' | grep -F "$HA" || echo "no fm-watch.sh process for lab home A (watcher is down)"
run env FM_HOME="$HA" FM_LANDING_LOOP_UPDATE_POLL_SECS=10 NM_FAIL_BRANCH=fm/eps python3 "$LOOP" step
echo "-- state.last_reconcile:"; python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("last_reconcile"))' "$HA/state/.landing-loop/state.json"
echo "-- real auto-review sidecars written by the reconcile pass:"; ls "$HA/state/.pr-auto-review/" 2>/dev/null || echo "(none)"
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("alpha sidecar keys:",sorted(d))' "$HA/state/.pr-auto-review/alpha.json"
for t in alpha beta; do [ -f "$HA/state/.pr-auto-review/$t.json" ] && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(sys.argv[2], [e if isinstance(e,str) else e.get("text", e) for e in d.get("events",[])][-2:])' "$HA/state/.pr-auto-review/$t.json" "$t"; done
echo "-- gh calls made during step #1 (reconcile + loop):"; sort "$FA/gh-calls.log" | uniq -c | sed 's/^/   /'
echo "-- update-branch PUT calls so far:"; grep -c 'update-branch' "$FA/gh-calls.log"
run env FM_HOME="$HA" python3 "$LOOP" status
echo "-- the real reconcile helper run directly once on lab home A (output the loop sends to /dev/null):"
n0=$(wc -l < "$FA/gh-calls.log")
run env FM_HOME="$HA" "$ROOT/bin/fm-pr-ready-reconcile.sh"
echo "-- gh calls made by the direct reconcile run:"; tail -n +"$((n0 + 1))" "$FA/gh-calls.log" | sort | uniq -c | sed 's/^/   /'
echo "-- auto-review state for alpha (real bin/fm-pr-auto-review.py):"; run env FM_HOME="$HA" python3 "$ROOT/bin/fm-pr-auto-review.py" state alpha; run env FM_HOME="$HA" python3 "$ROOT/bin/fm-pr-auto-review.py" events alpha

say "A2b register the no-mistakes PRs (beta 202, gamma 203, eps 205 rerun fails, zeta 206 rerun completes without moving the head)"
meta "$HA" beta no-mistakes fm/beta "$WT_BETA" 202
meta "$HA" gamma no-mistakes fm/gamma "$WT_GAMMA" 203
meta "$HA" eps no-mistakes fm/eps "$WT_EPS" 205
meta "$HA" zeta no-mistakes fm/zeta "$WT_ZETA" 206

say "A3 drive further passes (no reconcile, test seam) until every slot drains"
for i in $(seq 1 14); do
  "${STEP_ENV[@]}" python3 "$LOOP" step --no-reconcile >/dev/null 2>&1
  inflight=$(python3 -c 'import json,sys;print(",".join(json.load(open(sys.argv[1])).get("inflight",{})))' "$HA/state/.landing-loop/state.json")
  printf 'pass %2d inflight=[%s]\n' "$i" "$inflight"
  sleep 0.5
done
run env FM_HOME="$HA" python3 "$LOOP" status
echo "-- rerun launches (exact runner argv, in order):"; cat "$FA/duration-calls.log" 2>/dev/null
echo "-- no-mistakes calls:"; sed "s|$FA/||" "$FA/nm-calls.log" 2>/dev/null
echo "-- update-branch PUT calls (direct-PR):"; grep 'update-branch' "$FA/gh-calls.log"
echo "-- '--yes' passed anywhere?"; grep -c -- '--yes' "$FA/duration-calls.log" "$FA/nm-calls.log" 2>/dev/null
echo "-- events in order (admit/finish):"; FM_HOME="$HA" python3 "$LOOP" events --limit 60 | grep -Ei 'admit|launch|finish|complete|fail|conflict|wake|update' | sed 's/^/   /'
echo "-- alpha (direct-PR) new forge head parents (expect old head $ALPHA_OLD and base tip $MAIN_TIP):"
git --git-dir "$FA/origin.git" log -1 --format='   %H parents: %P  "%s"' fm/alpha
echo "-- PR behind_by now:"
for n in 201 202 203 204 205 206; do
  h=$(gh pr view https://github.com/example/landing/pull/$n --json x | python3 -c 'import json,sys;print(json.load(sys.stdin)["headRefOid"])')
  printf '   PR %s behind_by=%s\n' "$n" "$(gh api "repos/example/landing/compare/main...$h?per_page=1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["behind_by"])')"
done
echo "-- wake queue (Main wakes):"; cat "$HA/state/.wake-queue" 2>/dev/null | sed 's/^/   /'

say "A4 adversarial: 5 more passes must not re-wake, re-update, or retry backoff"
before_put=$(grep -c update-branch "$FA/gh-calls.log"); before_wake=$(wc -l < "$HA/state/.wake-queue"); before_nm=$(wc -l < "$FA/nm-calls.log")
for i in 1 2 3 4 5; do "${STEP_ENV[@]}" python3 "$LOOP" step --no-reconcile >/dev/null 2>&1; done
printf 'update-branch PUTs: %s -> %s\nwake lines: %s -> %s\nno-mistakes calls: %s -> %s\n' \
  "$before_put" "$(grep -c update-branch "$FA/gh-calls.log")" "$before_wake" "$(wc -l < "$HA/state/.wake-queue")" "$before_nm" "$(wc -l < "$FA/nm-calls.log")"
run env FM_HOME="$HA" python3 "$LOOP" status

say "A5 adversarial: a concurrent pass while one holds the lock is a no-op (single-flight)"
python3 -c 'import fcntl,sys,time;f=open(sys.argv[1],"a+");fcntl.flock(f,fcntl.LOCK_EX);open(sys.argv[2],"w").close();time.sleep(5)' "$HA/state/.landing-loop/lock" "$LAB/held" &
holder=$!
while [ ! -e "$LAB/held" ]; do sleep 0.1; done
cp "$HA/state/.landing-loop/state.json" "$LAB/state-before"
t0=$(date +%s); "${STEP_ENV[@]}" python3 "$LOOP" step --no-reconcile; rc=$?; t1=$(date +%s)
printf 'concurrent step exit=%s after %ss while another pass holds the lock\n' "$rc" "$((t1 - t0))"
cmp -s "$LAB/state-before" "$HA/state/.landing-loop/state.json" && echo "state.json unchanged by the locked-out pass" || echo "state.json CHANGED by locked-out pass"
wait "$holder"

say "A6 adversarial: train on home A when the first (at-tip) candidate's recorded worktree is unusable"
cp "$HA/state/alpha.meta" "$LAB/alpha.meta.bak"
WT_ALPHA=$(sed -n 's/^worktree=//p' "$HA/state/alpha.meta")
for bad in "$LAB/does-not-exist" "$LAB/plain-a" "$WT_ALPHA/plain-subdir"; do
  mkdir -p "$LAB/plain-a" "$WT_ALPHA/plain-subdir"
  sed -i '' "s|^worktree=.*|worktree=$bad|" "$HA/state/alpha.meta"
  [ "$bad" = "$LAB/does-not-exist" ] && echo "(worktree missing)"; [ "$bad" = "$LAB/plain-a" ] && echo "(non-git dir)"; [ "$bad" = "$WT_ALPHA/plain-subdir" ] && echo "(subdir inside a checkout)"
  run env FM_HOME="$HA" python3 "$LOOP" train --json
done
rmdir "$WT_ALPHA/plain-subdir"; cp "$LAB/alpha.meta.bak" "$HA/state/alpha.meta"
echo "(restored worktree)"; run env FM_HOME="$HA" python3 "$LOOP" train

########## Lab B: train ##########
say "LAB B setup: 5 PRs for a compound train (one conflicts with main, two conflict with each other)"
FB="$LAB/forgeB"
mkdir -p "$FB"
git init -q --bare "$FB/origin.git"
git clone -q "$FB/origin.git" "$FB/seed" 2>/dev/null
( cd "$FB/seed" && git checkout -q -b main && printf 'base\n' > README.md && printf 'shared v1\n' > shared.txt && git add . && git commit -q -m base && git push -q -u origin main
  base=$(git rev-parse HEAD)
  for spec in "fm/t1 t1.txt one" "fm/t2 t2.txt two" "fm/t3 shared.txt t3-edits-shared" "fm/t4 pair.txt from-t4" "fm/t5 pair.txt from-t5"; do
    set -- $spec
    git checkout -q -B "$1" "$base" && printf '%s\n' "$3" > "$2" && git add "$2" && git commit -q -m "work on $1" && git push -q -u origin "$1"
  done
  git checkout -q main && printf 'shared v2 from main\n' > shared.txt && git add . && git commit -q -m 'main advance' && git push -q origin main )
cat > "$FB/prs.json" <<'J'
{"301": {"branch": "fm/t1"}, "302": {"branch": "fm/t2"}, "303": {"branch": "fm/t3"}, "304": {"branch": "fm/t4"}, "305": {"branch": "fm/t5"}}
J
HB=$(lab_home "$LAB/homeB")
for n in 1 2 3 4 5; do meta "$HB" "t$n" direct-PR "fm/t$n" "$(add_wt "$FB" "fm/t$n")" "30$n"; done
export FORGE_DIR="$FB"
echo "lab home B is a git repo? $(git -C "$HB" rev-parse --git-dir >/dev/null 2>&1 && echo yes || echo no)"

say "B1 train plan without --worktree (proves in first candidate's recorded worktree)"
run env FM_HOME="$HB" python3 "$LOOP" train
run env FM_HOME="$HB" python3 "$LOOP" train --json
PROVED_TREE=$(FM_HOME="$HB" python3 "$LOOP" train --json | python3 -c 'import json,sys;print(json.load(sys.stdin)["final_tree"])')
echo "home B .git created? $([ -e "$HB/.git" ] && echo YES-BAD || echo no)"

say "B2 train --build: build the Train-member branch"
TW="$LAB/train-wt"; git clone -q "$FB/origin.git" "$TW"; git -C "$TW" checkout -q main
run env FM_HOME="$HB" python3 "$LOOP" train --build --worktree "$TW" --branch train/lab-batch-1
echo "-- train branch log:"; git -C "$TW" log --oneline --graph train/lab-batch-1 | sed 's/^/   /'
printf -- '-- built tree %s vs proved final_tree from B1 --json %s\n' "$(git -C "$TW" rev-parse 'train/lab-batch-1^{tree}')" "$PROVED_TREE"
echo "-- files on train branch:"; git -C "$TW" ls-tree --name-only train/lab-batch-1 | sed 's/^/   /'
echo "-- shared.txt on train branch (must be main's v2):"; git -C "$TW" show train/lab-batch-1:shared.txt
echo "-- persisted intent file:"; cat "$HB/state/.landing-loop/trains/"*.intent.txt 2>/dev/null

say "B3 adversarial: same --branch again must refuse, not clobber"
run env FM_HOME="$HB" python3 "$LOOP" train --build --worktree "$TW" --branch train/lab-batch-1

say "B4 adversarial: train --prs without --worktree"
run env FM_HOME="$HB" python3 "$LOOP" train --repo example/landing --prs 301,302
say "B5 adversarial: --worktree is a plain subdirectory inside a checkout"
mkdir -p "$TW/sub"
run env FM_HOME="$HB" python3 "$LOOP" train --worktree "$TW/sub" --json
rmdir "$TW/sub"
say "B6 adversarial: --worktree is a non-git directory"
mkdir -p "$LAB/plain"
run env FM_HOME="$HB" python3 "$LOOP" train --worktree "$LAB/plain"
say "B7 adversarial: first behind-base candidate t1 has its recorded worktree removed -> t1 held in excluded, train proceeds from t2"
rm -rf "$FB/wt-t1"
run env FM_HOME="$HB" python3 "$LOOP" train --json
say "B8 train --prs with --worktree (explicit PR list)"
run env FM_HOME="$HB" python3 "$LOOP" train --repo example/landing --prs 302,304,305 --worktree "$TW" --json

########## Installer ##########
say "C installer: --print renders a valid launchd plist; install/status/uninstall into a lab agent dir"
AG="$LAB/LaunchAgents"; mkdir -p "$AG"
FLC="$LAB/launchctl"; LOADED="$LAB/loaded"
cat > "$FLC" <<SH
#!/usr/bin/env bash
printf 'launchctl %s\n' "\$*" >> "$LAB/launchctl.log"
case "\$1" in print) [ -f "$LOADED" ] ;; bootstrap) touch "$LOADED" ;; bootout) rm -f "$LOADED" ;; *) exit 1 ;; esac
SH
chmod +x "$FLC"
FM_HOME="$HB" "$ROOT/bin/fm-landing-loop-install.sh" install --interval 90 --print > "$LAB/print.plist"; echo "[--print exit $?]"
run plutil -lint "$LAB/print.plist"
plutil -convert json -o - "$LAB/print.plist" | python3 -m json.tool
I=(env FM_TEST_SEAM=1 FM_HOME="$HB" FM_LANDING_LOOP_AGENT_DIR="$AG" FM_LANDING_LOOP_LAUNCHCTL="$FLC" "$ROOT/bin/fm-landing-loop-install.sh")
run "${I[@]}" install --interval 60
ls "$AG"
run "${I[@]}" status
echo "-- run the installed plist's ProgramArguments exactly as launchd would (env from plist, lab home B: direct-PR metas only):"
PROG=$(plutil -extract ProgramArguments json -o - "$AG"/*.plist)
ENVJ=$(plutil -extract EnvironmentVariables json -o - "$AG"/*.plist)
python3 - "$PROG" "$ENVJ" "$FB" <<'PY'
import json, os, subprocess, sys
prog, envj, forge = json.loads(sys.argv[1]), json.loads(sys.argv[2]), sys.argv[3]
env = dict(envj); env["PATH"] = os.environ["PATH"]; env["FORGE_DIR"] = forge
for k in ("GH_CONFIG_DIR", "GH_TOKEN", "GITHUB_TOKEN", "HOME", "TMPDIR"): env[k] = os.environ.get(k, "")
print("$", " ".join(prog), " (FM_HOME=%s)" % env.get("FM_HOME"))
r = subprocess.run(prog, env=env, cwd=env["FM_HOME"])
print("[exit %s]" % r.returncode)
PY
echo "-- lab home B status after the launchd-shaped pass:"; FM_HOME="$HB" python3 "$LOOP" status
echo "-- update-branch calls made by that pass:"; grep update-branch "$FB/gh-calls.log"
run "${I[@]}" uninstall
run "${I[@]}" status
echo "-- launchctl calls:"; cat "$LAB/launchctl.log"
say "C2 adversarial: test seam without overrides must refuse (never touch ~/Library/LaunchAgents)"
run env FM_TEST_SEAM=1 FM_HOME="$HB" "$ROOT/bin/fm-landing-loop-install.sh" status

say "DONE (lab $LAB removed on exit)"
