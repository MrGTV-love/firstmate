#!/usr/bin/env bash
# Live drive of bin/fm-fleet-sync.sh + git maintenance in a disposable lab home.
set -u
REPO=$1
cd "$REPO"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
bin/fm-lab-home.sh create "$LAB" >/dev/null
LAB=$(cd "$LAB" && pwd -P)
export FM_HOME=$LAB
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export HOME=$LAB/fakehome XDG_CONFIG_HOME=$LAB/fakehome GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
q() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false "$@"; }
say() { printf '\n### %s\n' "$*"; }
folder() { [ -d "$1/.git/refs/heads/$2" ] && echo "refs/heads/$2: present" || echo "refs/heads/$2: ABSENT"; }
mkproj() { # name
  local n=$1; local w=$LAB/work-$n o=$LAB/remotes/$n.git
  mkdir -p "$LAB/remotes"
  q git init -q -b main "$w"; q git -C "$w" commit -q --allow-empty -m c0
  q git clone -q --bare "$w" "$o"
  q git clone -q "file://$o" "$LAB/projects/$n"
}
seed_refs() { # clone count
  local c=$1 i; for i in $(seq 1 "$2"); do q git -C "$c" branch "fm/t$i"; done
}

say "S1 control: keyless clone, 20 loose refs/heads/fm/*, worker commit from a linked worktree"
mkproj ctrl; C=$LAB/projects/ctrl; seed_refs "$C" 20
q git -C "$C" worktree add -q -b fm/work "$LAB/wt-ctrl" main
folder "$C" fm; echo "loose fm refs: $(find "$C/.git/refs/heads/fm" -type f | wc -l | tr -d ' ')"
git -C "$LAB/wt-ctrl" -c maintenance.autoDetach=false commit -q --allow-empty -m work
folder "$C" fm

say "S2 single-project fleet-sync writes the key, then the same commit keeps the folder"
printf -- '- keyed [local-only] - lab\n- pfx [local-only branch=fix/] - lab\n' > "$LAB/data/projects.md"
mkproj keyed; K=$LAB/projects/keyed; seed_refs "$K" 20
q git -C "$K" worktree add -q -b fm/work "$LAB/wt-keyed" main
echo "key before: '$(git -C "$K" config --local --get-all maintenance.pack-refs.enabled)'"
bin/fm-fleet-sync.sh keyed; echo "fleet-sync rc=$?"
echo "key after: '$(git -C "$K" config --local --get-all maintenance.pack-refs.enabled)'"
git -C "$LAB/wt-keyed" -c maintenance.autoDetach=false commit -q --allow-empty -m work
folder "$K" fm; echo "loose fm refs: $(find "$K/.git/refs/heads/fm" -type f | wc -l | tr -d ' ')"

say "S3 trailing bare boolean 'enabled' (means true) is replaced by false"
printf '[maintenance "pack-refs"]\n\tenabled = false\n\tenabled\n' >> "$K/.git/config"
echo "values before: $(git -C "$K" config --local --get-all --type=bool maintenance.pack-refs.enabled | tr '\n' ' ')"
bin/fm-fleet-sync.sh keyed >/dev/null
echo "values after: $(git -C "$K" config --local --get-all maintenance.pack-refs.enabled | tr '\n' ' ')"

say "S4 key-write failure prints exactly one warning line and the sync continues"
chmod a-w "$K/.git"; git -C "$K" config --local --replace-all maintenance.pack-refs.enabled true 2>&1 | head -1
chmod u+w "$K/.git"; git -C "$K" config --local --replace-all maintenance.pack-refs.enabled true; chmod a-w "$K/.git"
out=$(bin/fm-fleet-sync.sh keyed 2>&1); rc=$?; chmod u+w "$K/.git"
printf '%s\n' "$out"; echo "rc=$rc warning-lines=$(printf '%s\n' "$out" | grep -c 'warning:')"

say "S5 prune of a gone fm/<id> branch in a branch=fix/ project restores refs/heads/fix and refs/heads/fm"
mkproj pfx; P=$LAB/projects/pfx; W=$LAB/work-pfx
q git -C "$P" checkout -q -b fm/gone; q git -C "$P" push -q -u origin fm/gone; q git -C "$P" checkout -q main
q git -C "$P" branch fix/x; q git -C "$P" branch -D fix/x   # git removes the then-empty fix folder
q git -C "$LAB/remotes/pfx.git" branch -D fm/gone
folder "$P" fix; folder "$P" fm
bin/fm-fleet-sync.sh pfx; echo "fleet-sync rc=$?"
echo "branch fm/gone still exists? $(git -C "$P" show-ref --verify --quiet refs/heads/fm/gone && echo yes || echo no)"
folder "$P" fix; folder "$P" fm
[ -d "$P/.git/logs/refs/heads/fix" ] && echo "logs/refs/heads/fix: present"; [ -d "$P/.git/logs/refs/heads/fm" ] && echo "logs/refs/heads/fm: present"

say "S6 whole-fleet: home repo gets the key; pre-pass keys the later clone zzz while the earlier clone aaa's fetch still hangs"
git -C "$LAB" init -q -b main; git -C "$LAB" commit -q --allow-empty -m home
mkproj aaa; mkproj zzz
git -C "$LAB/projects/aaa" remote set-url origin "ssh://hang.invalid/x.git"
printf '#!/bin/sh\nsleep 8\nexit 1\n' > "$LAB/hang-ssh"; chmod +x "$LAB/hang-ssh"
for d in "$LAB" "$LAB/projects/aaa" "$LAB/projects/zzz"; do echo "before ${d#$LAB}/: '$(git -C "$d" config --local --get-all maintenance.pack-refs.enabled)'"; done
GIT_SSH_COMMAND="$LAB/hang-ssh" bin/fm-fleet-sync.sh > "$LAB/whole.out" 2>&1 &
pid=$!
sleep 3
echo "at t=3s: fleet-sync still running? $(ps -p $pid >/dev/null && echo yes || echo no); output so far: [$(tr '\n' '|' < "$LAB/whole.out")]"
for d in "$LAB" "$LAB/projects/aaa" "$LAB/projects/zzz"; do echo "at t=3s ${d#$LAB}/: '$(git -C "$d" config --local --get-all maintenance.pack-refs.enabled)'"; done
wait $pid; echo "whole-fleet rc=$?"; sed 's/^/  /' "$LAB/whole.out"

say "teardown"
chmod -R u+w "$LAB"; rm -rf "$LAB"; echo "removed lab"
