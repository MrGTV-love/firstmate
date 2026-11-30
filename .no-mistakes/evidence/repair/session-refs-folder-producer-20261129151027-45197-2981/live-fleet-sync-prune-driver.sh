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
say "S5 prune of a gone fm/<id> branch in a [no-mistakes branch=fix/] project restores refs/heads/fix and refs/heads/fm"
printf -- '- pfx [no-mistakes branch=fix/] - lab\n' > "$LAB/data/projects.md"
mkproj pfx; P=$LAB/projects/pfx
q git -C "$P" checkout -q -b fm/gone; q git -C "$P" push -q -u origin fm/gone 2>/dev/null; q git -C "$P" checkout -q main
q git -C "$P" branch fix/x; q git -C "$P" branch -q -D fix/x >/dev/null
q git -C "$LAB/remotes/pfx.git" branch -q -D fm/gone >/dev/null
echo "fm/gone is the only loose ref under refs/heads/fm: $(find "$P/.git/refs/heads/fm" -type f | sed "s|$P/.git/||")"
folder "$P" fix; folder "$P" fm
bin/fm-fleet-sync.sh pfx; echo "fleet-sync rc=$?"
echo "branch fm/gone still exists? $(git -C "$P" show-ref --verify --quiet refs/heads/fm/gone && echo yes || echo no)"
folder "$P" fix; folder "$P" fm
for d in fix fm; do [ -d "$P/.git/logs/refs/heads/$d" ] && echo "logs/refs/heads/$d: present" || echo "logs/refs/heads/$d: ABSENT"; done
echo "control: plain git branch -D of a last loose ref removes its folder:"
q git -C "$P" branch fm/solo; q git -C "$P" branch -q -D fm/solo >/dev/null; folder "$P" fm
say "teardown"
chmod -R u+w "$LAB"; rm -rf "$LAB"; echo "removed lab"
