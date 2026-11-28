#!/usr/bin/env bash
set -u
ROOT=$1; LAB=$2
LOOP="$ROOT/bin/fm-landing-loop.py"
. "$(dirname "$0")/shims.sh"
say() { printf '\n$ %s\n' "$*"; }
U="https://github.com/example/repo/pull"
echo "=== S7 train: prove cumulative conflict-free batch, build Train-member branch, restore on failed build ==="
H="$LAB/t/home"; SHIM="$LAB/t/shim"; mkdir -p "$H/state"
bare="$LAB/t/origin.git"; wt="$LAB/t/wt"; git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
git -C "$wt" config user.name 'Live Lab'; git -C "$wt" config user.email 'lab@example.invalid'
git -C "$wt" checkout -q -b main; echo base > "$wt/README.md"; git -C "$wt" add .; git -C "$wt" commit -q -m base; git -C "$wt" push -q -u origin main
tip=$(git -C "$wt" rev-parse HEAD)
mk() { git -C "$wt" checkout -q -b "$1" main; printf '%s\n' "$3" > "$wt/$2"; git -C "$wt" add "$2"; git -C "$wt" commit -q -m "$1"; git -C "$wt" push -q origin "$1"; git -C "$wt" rev-parse HEAD; }
h1=$(mk fm/t701 a.txt 'from 701'); h2=$(mk fm/t702 b.txt 'from 702'); h3=$(mk fm/t703 a.txt 'conflicting 703'); h4=$(mk fm/t704 c.txt 'from 704')
git -C "$wt" checkout -q main
ent() { printf '"%s/%s": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "%s", "headRefName": "%s", "baseRefName": "main", "baseRefOid": "%s", "statusCheckRollup": []}}' "$U" "$1" "$2" "$3" "$tip"; }
cat > "$LAB/t/gh.json" <<JSON
{"prs": {$(ent 701 "$h1" fm/t701), $(ent 702 "$h2" fm/t702), $(ent 703 "$h3" fm/t703), $(ent 704 "$h4" fm/t704)}, "compares": {"$h1": {"base_commit": {"sha": "$tip"}, "behind_by": 0}}}
JSON
write_shims "$SHIM" "$LAB/t/gh.json" "$LAB/t/nm"
tr() { say "fm-landing-loop.py $*"; PATH="$SHIM:$PATH" FM_HOME="$H" python3 "$LOOP" "$@"; echo "[exit $?]"; }
tr train --repo example/repo --prs 701,702,703,704
say "git -C <wt> config core.hooksPath <failing pre-merge-commit hook>   # force a member merge to fail mid-build"
mkdir -p "$LAB/t/hooks"; printf '#!/bin/sh\necho hook-refused >&2\nexit 1\n' > "$LAB/t/hooks/pre-merge-commit"; chmod +x "$LAB/t/hooks/pre-merge-commit"
git -C "$wt" config core.hooksPath "$LAB/t/hooks"
tr train --repo example/repo --prs 701,702,703,704 --worktree "$wt" --branch fm/train-live-1 --build
echo "after failed build: HEAD=$(git -C "$wt" symbolic-ref --short HEAD); branch fm/train-live-1 exists? $(git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-live-1 && echo yes || echo no); status='$(git -C "$wt" status --porcelain)'"
git -C "$wt" config --unset core.hooksPath
tr train --repo example/repo --prs 701,702,703,704 --worktree "$wt" --branch fm/train-live-1 --build
echo "after good build: HEAD=$(git -C "$wt" symbolic-ref --short HEAD)"
git -C "$wt" log --oneline --graph main..HEAD
echo "files: a.txt='$(cat "$wt/a.txt")' b.txt='$(cat "$wt/b.txt")' c.txt='$(cat "$wt/c.txt")'"
tr train --repo example/repo --prs 701,702 --worktree "$wt" --branch fm/train-live-1 --build
echo "--- persisted train intent files:"; ls "$H/state/.landing-loop/trains/" 2>/dev/null

echo; echo "=== S8 installer renders a valid launchd plist (--print, no system change) ==="
say "FM_HOME=<lab home> bin/fm-landing-loop-install.sh install --interval 90 --print"
FM_HOME="$H" "$ROOT/bin/fm-landing-loop-install.sh" install --interval 90 --print > "$LAB/agent.plist"; echo "[exit $?]"
cat "$LAB/agent.plist"
say "plutil -lint; parse with plistlib"
plutil -lint "$LAB/agent.plist"
python3 -c 'import plistlib,sys; p=plistlib.load(open(sys.argv[1],"rb")); print("Label:",p["Label"]); print("StartInterval:",p["StartInterval"]); print("ProgramArguments:",p["ProgramArguments"]); print("FM_HOME:",p["EnvironmentVariables"].get("FM_HOME")); print("RunAtLoad:",p.get("RunAtLoad"))' "$LAB/agent.plist"
say "installer refuses interval below minimum"
FM_HOME="$H" "$ROOT/bin/fm-landing-loop-install.sh" install --interval 5 --print >/dev/null; echo "[exit $?]"

echo; echo "=== S1 step runs the REAL bin/fm-pr-ready-reconcile.sh (no seam) and records its status ==="
H2="$LAB/rec/home"; mkdir -p "$H2/state" "$H2/config" "$H2/data"
say "FM_HOME=<empty lab home> fm-landing-loop.py step"
env -u FM_TEST_SEAM PATH="$SHIM:$PATH" FM_HOME="$H2" python3 "$LOOP" step; echo "[exit $?]"
python3 -c 'import json,sys; print("last_reconcile:", json.load(open(sys.argv[1])).get("last_reconcile"))' "$H2/state/.landing-loop/state.json"
ls -d "$H2/state/.pr-ready-reconcile" && echo "(real reconcile created its own cache dir in the lab home)"
say "fm-landing-loop.py step --no-reconcile without FM_TEST_SEAM (must be refused)"
env -u FM_TEST_SEAM FM_HOME="$H2" python3 "$LOOP" step --no-reconcile; echo "[exit $?]"
