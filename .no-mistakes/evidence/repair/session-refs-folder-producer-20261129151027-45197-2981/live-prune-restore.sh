#!/usr/bin/env bash
# Live driver: fleet-sync's gone-upstream prune deletes the last loose ref under
# refs/heads/fix (registered prefix) and refs/heads/fm (another prefix); the real
# bin/fm-fleet-sync.sh must leave both folders (refs and logs) in place.
# Usage: live-prune-restore.sh <repo-root> <lab-dir>
set -u
ROOT=$1 LAB=$2
export HOME="$LAB/userhome" XDG_CONFIG_HOME="$LAB/userhome/.config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE CDPATH
mkdir -p "$HOME"; H="$LAB/home"; mkdir -p "$H/projects" "$H/data"
dirs() { local c=$1 s=""; for d in refs/heads/fix refs/heads/fm logs/refs/heads/fix logs/refs/heads/fm; do [ -d "$c/.git/$d" ] && s="$s $d=present" || s="$s $d=ABSENT"; done; echo "$s"; }
mk() {  # <name>: clone with fix/one and fm/two tracking origin branches that are then deleted on origin
  local n=$1 w="$LAB/work-$1"
  git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main; echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" commit -qm C0
  git -C "$w" branch fix/one; git -C "$w" branch fm/two
  git clone -q --bare "$w" "$LAB/$n.git"
  git clone -q "file://$LAB/$n.git" "$H/projects/$n"
  git -C "$H/projects/$n" branch -q --track fix/one origin/fix/one
  git -C "$H/projects/$n" branch -q --track fm/two origin/fm/two
  git -C "$LAB/$n.git" branch -D fix/one fm/two >/dev/null   # PRs merged: remote branches gone
}
printf -- '- proj [direct-PR branch=fix/] - lab (added 2026-11-30)\n- ctl [direct-PR branch=fix/] - lab (added 2026-11-30)\n' > "$H/data/projects.md"
echo "\$ bin/fm-project-mode.sh --branch-prefix proj  -> [$(FM_HOME=$H "$ROOT/bin/fm-project-mode.sh" --branch-prefix proj)]"
mk ctl; mk proj
echo "=== control: same deletes done by plain git (no helper) ==="
c="$H/projects/ctl"; git -C "$c" fetch -q --prune origin; echo "before:$(dirs "$c")"
git -C "$c" branch -D fix/one fm/two >/dev/null; echo "after plain git branch -D:$(dirs "$c")"
echo "=== product: bin/fm-fleet-sync.sh proj prunes the gone branches ==="
c="$H/projects/proj"; echo "before:$(dirs "$c")"
echo "\$ FM_HOME=$H bin/fm-fleet-sync.sh proj"; FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj 2>&1 | sed 's/^/  | /'
echo "branches left: $(git -C "$c" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' ')"
echo "after fleet-sync prune:$(dirs "$c")"
echo "=== a symlink planted at refs/heads/fm is never followed or replaced ==="
git -C "$c" branch -q --track fm/three origin/main 2>/dev/null; git -C "$c" branch -D fm/three >/dev/null; rm -rf "$c/.git/refs/heads/fm"; mkdir -p "$LAB/outside"; ln -s "$LAB/outside" "$c/.git/refs/heads/fm"
git -C "$c" branch -q fix/four main; git -C "$c" config branch.fix/four.remote origin; git -C "$c" config branch.fix/four.merge refs/heads/gone-four
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj 2>&1 | sed 's/^/  | /'
[ -L "$c/.git/refs/heads/fm" ] && echo "refs/heads/fm is still the planted link; outside dir entries: [$(ls -A "$LAB/outside")]"
echo "after:$(dirs "$c")"
echo "=== outranking GIT_CONFIG_PARAMETERS value: still exactly one warning-free run ==="
GIT_CONFIG_PARAMETERS="'maintenance.pack-refs.enabled'='true'" FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj 2>&1 | sed 's/^/  | /'
echo "local key: [$(git -C "$c" config --local --get-all maintenance.pack-refs.enabled)]"
