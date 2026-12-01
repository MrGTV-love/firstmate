#!/usr/bin/env bash
set -u
ROOT=$1; H=$(cat /tmp/fmlab-scripts/lastlab)
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@x GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
say() { printf '\n### %s\n' "$*"; }
say "CONTROL (plain git, no firstmate helper): deleting the last loose ref removes the folder"
C="$H/control"; git init -q "$C"; echo x > "$C/f"; git -C "$C" add f; git -C "$C" commit -qm c
git -C "$C" branch fm/only; ls -d "$C/.git/refs/heads/fm" ; git -C "$C" branch -D fm/only >/dev/null
ls -d "$C/.git/refs/heads/fm" 2>&1 || true
say "NEW CLONE, single-project form: bin/fm-fleet-sync.sh delta (project initialization step)"
git clone -q "file://$H/remotes/alpha.git" "$H/projects/delta"
echo '- delta [direct-PR] - new clone (added 2026-11-30)' >> "$H/data/projects.md"
printf 'before: [%s]\n' "$(git -C "$H/projects/delta" config --local --get-all maintenance.pack-refs.enabled)"
( cd /tmp && FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" delta 2>&1 ); echo "exit=$?"
printf 'after:  [%s]\n' "$(git -C "$H/projects/delta" config --local --get-all maintenance.pack-refs.enabled)"
say "ADVERSARIAL: key write fails (clone .git made read-only) -> one warning line, sync continues"
git -C "$H/projects/delta" config --local --unset-all maintenance.pack-refs.enabled
chmod a-w "$H/projects/delta/.git"
( cd /tmp && FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 ); echo "exit=$?"
chmod u+w "$H/projects/delta/.git"
say "IDEMPOTENT: second sync on an already-false key does not rewrite .git/config"
m1=$(stat -f %m:%i "$H/projects/alpha/.git/config"); sleep 1
( cd /tmp && FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" alpha >/dev/null 2>&1 )
m2=$(stat -f %m:%i "$H/projects/alpha/.git/config"); echo "alpha config mtime:inode before=$m1 after=$m2"
