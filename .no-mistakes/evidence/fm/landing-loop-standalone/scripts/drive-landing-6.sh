#!/usr/bin/env bash
set -u; ROOT=$1; LAB=$2; LOOP="$ROOT/bin/fm-landing-loop.py"; . "$(dirname "$0")/shims.sh"; say() { printf "
\$ %s
" "$*"; }; U="https://github.com/example/repo/pull"
echo; echo "=== S7b train --build from a detached HEAD restores the detached commit after a failed build ==="
H="$LAB/t/home"; SHIM="$LAB/t/shim"; mkdir -p "$H/state"
bare="$LAB/t/origin.git"; wt="$LAB/t/wt"; git init -q --bare "$bare"; git clone -q "$bare" "$wt" 2>/dev/null
git -C "$wt" config user.name 'Live Lab'; git -C "$wt" config user.email 'lab@example.invalid'
git -C "$wt" checkout -q -b main; echo base > "$wt/README.md"; git -C "$wt" add .; git -C "$wt" commit -q -m base; git -C "$wt" push -q -u origin main
tip=$(git -C "$wt" rev-parse HEAD)
git -C "$wt" checkout -q -b fm/t901 main; echo x > "$wt/x.txt"; git -C "$wt" add .; git -C "$wt" commit -q -m t901; git -C "$wt" push -q origin fm/t901; h1=$(git -C "$wt" rev-parse HEAD)
git -C "$wt" checkout -q --detach "$tip"
cat > "$LAB/t/gh.json" <<JSON
{"prs": {"$U/901": {"view": {"state": "OPEN", "isDraft": false, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefOid": "$h1", "headRefName": "fm/t901", "baseRefName": "main", "baseRefOid": "$tip", "statusCheckRollup": []}}}, "compares": {"$h1": {"base_commit": {"sha": "$tip"}, "behind_by": 0}}}
JSON
write_shims "$SHIM" "$LAB/t/gh.json" "$LAB/t/nm"
mkdir -p "$LAB/t/hooks"; printf '#!/bin/sh\nexit 1\n' > "$LAB/t/hooks/pre-merge-commit"; chmod +x "$LAB/t/hooks/pre-merge-commit"; git -C "$wt" config core.hooksPath "$LAB/t/hooks"
echo "before: HEAD=$(git -C "$wt" rev-parse HEAD) symbolic=$(git -C "$wt" symbolic-ref -q --short HEAD || echo detached)"
say "fm-landing-loop.py train --repo example/repo --prs 901 --worktree <wt> --branch fm/train-det --build"
PATH="$SHIM:$PATH" FM_HOME="$H" python3 "$LOOP" train --repo example/repo --prs 901 --worktree "$wt" --branch fm/train-det --build; echo "[exit $?]"
echo "after: HEAD=$(git -C "$wt" rev-parse HEAD) symbolic=$(git -C "$wt" symbolic-ref -q --short HEAD || echo detached) branch-left=$(git -C "$wt" show-ref --verify --quiet refs/heads/fm/train-det && echo yes || echo no) status='$(git -C "$wt" status --porcelain)'"
