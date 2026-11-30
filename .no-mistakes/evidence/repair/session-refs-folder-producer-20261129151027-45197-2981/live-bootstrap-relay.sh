#!/usr/bin/env bash
# Live driver: real bin/fm-bootstrap.sh in a disposable home relays fleet-sync's
# key-write warning for a project clone and for the home repository (firstmate).
# Usage: live-bootstrap-relay.sh <repo-root> <lab-dir>
set -u
ROOT=$1 LAB=$2
export HOME="$LAB/userhome" XDG_CONFIG_HOME="$LAB/userhome/.config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE CDPATH
mkdir -p "$HOME"; H="$LAB/home"; mkdir -p "$H/projects" "$H/data"
git init -q "$H"; printf 'projects/\nstate/\n' > "$H/.gitignore"; git -C "$H" add .gitignore; git -C "$H" commit -qm home
w="$LAB/work"; git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main; echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" commit -qm C0
git clone -q --bare "$w" "$LAB/klock.git"; git clone -q "file://$LAB/klock.git" "$H/projects/klock"
printf -- '- klock [direct-PR] - lab (added 2026-11-30)\n' > "$H/data/projects.md"
: > "$H/projects/klock/.git/config.lock"; : > "$H/.git/config.lock"
echo "\$ FM_HOME=$H FM_ROOT_OVERRIDE=$ROOT bin/fm-bootstrap.sh | grep FLEET_SYNC"
FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" timeout 120 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null | grep 'FLEET_SYNC' | sed 's/^/  | /'
rm -f "$H/projects/klock/.git/config.lock" "$H/.git/config.lock"
