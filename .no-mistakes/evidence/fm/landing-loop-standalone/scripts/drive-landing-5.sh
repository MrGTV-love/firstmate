#!/usr/bin/env bash
# Adversarial drives for the 12edc3320 changes: positive ENOENT teardown proof
# (worktree AND task record must both be provably absent) and train --build
# rollback after a failing post-checkout hook.
set -u
ROOT=$1; LAB=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
. "$(dirname "$0")/shims.sh"
say() { printf '\n$ %s\n' "$*"; }
U="https://github.com/example/repo/pull"
st() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("inflight:", list(d["inflight"]), "| backoff:", list(d.get("backoff",{}))); print("tasks:", {k:v["action"] for k,v in d["tasks"].items()})' "$1/state/.landing-loop/state.json"; }

setup_pair() {  # <sub>
  H="$LAB/$1/home"; SHIM="$LAB/$1/shim"; NM="$LAB/$1/nm"; mkdir -p "$H/state"
  loop() { say "fm-landing-loop.py $*"; PATH="$SHIM:$PATH" FM_HOME="$H" FM_TEST_SEAM=1 FM_LANDING_LOOP_DURATION_BIN="$SHIM/fake-duration.py" FM_LANDING_LOOP_MAX_INFLIGHT=1 python3 "$LOOP" "$@"; echo "[exit $?]"; }
  read -r WA HA TA <<<"$(make_git_pair "$LAB/$1/ra" fm/$1-a a.txt ma.txt 0)"
  read -r WB HB TB <<<"$(make_git_pair "$LAB/$1/rb" fm/$1-b b.txt mb.txt 0)"
  printf 'kind=ship\nmode=no-mistakes\nbranch=fm/%s-a\nworktree=%s\npr=%s/411\n' "$1" "$WA" "$U" > "$H/state/$1-a.meta"
  printf 'kind=ship\nmode=no-mistakes\nbranch=fm/%s-b\nworktree=%s\npr=%s/412\n' "$1" "$WB" "$U" > "$H/state/$1-b.meta"
  cat > "$LAB/$1/gh.json" <<JSON
{"prs": {$(pr_entry "$U/411" "$HA" fm/$1-a "$TA"), $(pr_entry "$U/412" "$HB" fm/$1-b "$TB")},
 "compares": {"$HA": {"base_commit": {"sha": "$TA"}, "behind_by": 1}, "$HB": {"base_commit": {"sha": "$TB"}, "behind_by": 1}}}
JSON
  write_shims "$SHIM" "$LAB/$1/gh.json" "$NM"; write_duration_shim "$SHIM" "$NM/duration.log"
  loop step --no-reconcile; sleep 1
  loop step --no-reconcile; st "$H"
}

echo "=== A1 worktree removed but task record (.meta) still present: slot stays HELD (no positive teardown proof) ==="
setup_pair half
say "rm -rf <half-a worktree>   # meta left in place"
rm -rf "$WA"
loop step --no-reconcile; st "$H"
loop step --no-reconcile; st "$H"
echo "--- rerun calls (expect only half-a):"; sed "s#$LAB#<LAB>#g" "$NM/calls.log"
echo "--- update-released events (expect 0):"; grep -c update-released "$H/state/.landing-loop/events.jsonl" 2>/dev/null || true
say "rm <half-a meta>   # now both are gone"
rm -f "$H/state/half-a.meta"
loop step --no-reconcile; st "$H"
loop events --limit 6 | sed "s#$LAB#<LAB>#g"

echo; echo "=== A2 worktree path unreadable (EACCES on lstat) and meta removed: slot stays HELD (fail closed) ==="
setup_pair perm
PARENT=$(dirname "$WA")
say "rm <perm-a meta>; chmod 000 <perm-a worktree parent>   # lstat(worktree) -> EACCES, not ENOENT"
rm -f "$H/state/perm-a.meta"; chmod 000 "$PARENT"
python3 -c 'import os,sys
try: os.lstat(sys.argv[1]); print("lstat ok")
except OSError as e: print("lstat errno:", e.errno, e.strerror)' "$WA"
loop step --no-reconcile; st "$H"
echo "--- update-released events (expect 0):"; grep -c update-released "$H/state/.landing-loop/events.jsonl" 2>/dev/null || true
chmod 755 "$PARENT"
say "chmod 755 <parent>; rm -rf <perm-a worktree>   # now provably absent"
rm -rf "$WA"
loop step --no-reconcile; st "$H"
loop events --limit 4 | sed "s#$LAB#<LAB>#g"

echo; echo "=== A3 train --build: failing post-checkout hook on 'checkout -b' rolls back to original branch and deletes the new branch ==="
H="$LAB/tp/home"; SHIM="$LAB/tp/shim"; mkdir -p "$H/state"
bare="$LAB/tp/origin.git"; wt="$LAB/tp/wt"; git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
git -C "$wt" config user.name 'Live Lab'; git -C "$wt" config user.email 'lab@example.invalid'
git -C "$wt" checkout -q -b main; echo base > "$wt/README.md"; git -C "$wt" add .; git -C "$wt" commit -q -m base; git -C "$wt" push -q -u origin main
tip=$(git -C "$wt" rev-parse HEAD)
mk() { git -C "$wt" checkout -q -b "$1" main; printf '%s\n' "$3" > "$wt/$2"; git -C "$wt" add "$2"; git -C "$wt" commit -q -m "$1"; git -C "$wt" push -q origin "$1"; git -C "$wt" rev-parse HEAD; }
h1=$(mk fm/p801 a.txt 'from 801'); h2=$(mk fm/p802 b.txt 'from 802')
git -C "$wt" checkout -q -b operator-work main
ent() { printf '"%s/%s": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "%s", "headRefName": "%s", "baseRefName": "main", "baseRefOid": "%s", "statusCheckRollup": []}}' "$U" "$1" "$2" "$3" "$tip"; }
cat > "$LAB/tp/gh.json" <<JSON
{"prs": {$(ent 801 "$h1" fm/p801), $(ent 802 "$h2" fm/p802)}, "compares": {"$h1": {"base_commit": {"sha": "$tip"}, "behind_by": 0}}}
JSON
write_shims "$SHIM" "$LAB/tp/gh.json" "$LAB/tp/nm"
tr() { say "fm-landing-loop.py $*"; PATH="$SHIM:$PATH" FM_HOME="$H" python3 "$LOOP" "$@"; echo "[exit $?]"; }
mkdir -p "$LAB/tp/hooks"; printf '#!/bin/sh\necho post-checkout-refused >&2\nexit 1\n' > "$LAB/tp/hooks/post-checkout"; chmod +x "$LAB/tp/hooks/post-checkout"
git -C "$wt" config core.hooksPath "$LAB/tp/hooks"
echo "before: HEAD=$(git -C "$wt" symbolic-ref --short HEAD) at $(git -C "$wt" rev-parse --short HEAD)"
tr train --repo example/repo --prs 801,802 --worktree "$wt" --branch fm/train-hook --build
echo "after failed build: HEAD=$(git -C "$wt" symbolic-ref --short HEAD 2>/dev/null || echo detached); branch fm/train-hook exists? $(git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-hook && echo yes || echo no); status='$(git -C "$wt" status --porcelain)'; hooksPath still=$(git -C "$wt" config core.hooksPath | sed "s#$LAB#<LAB>#")"
git -C "$wt" config --unset core.hooksPath
tr train --repo example/repo --prs 801,802 --worktree "$wt" --branch fm/train-hook --build
echo "after retry with same --branch: HEAD=$(git -C "$wt" symbolic-ref --short HEAD)"; git -C "$wt" log --oneline main..HEAD
