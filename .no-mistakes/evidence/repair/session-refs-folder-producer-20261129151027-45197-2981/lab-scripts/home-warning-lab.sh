#!/usr/bin/env bash
# Live: home-repo key, its 'firstmate' warning + bootstrap relay, single-project form leaves home alone,
# and no second warning when a higher-precedence value outranks the clone's local key.
set -u
R=$1
H=$(mktemp -d "${TMPDIR:-/tmp}/fm-homelab.XXXXXX"); H=$(cd "$H" && pwd -P)
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@x GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
git init -q "$H"; mkdir -p "$H/data" "$H/projects" "$H/remotes"
printf -- '- one [direct-PR] - lab (added 2026-11-30)\n' > "$H/data/projects.md"
printf 'projects/\nremotes/\nwork/\n' > "$H/.gitignore"; git -C "$H" add -A; git -C "$H" commit -qm home
git init -q "$H/work"; echo v > "$H/work/f"; git -C "$H/work" add f; git -C "$H/work" commit -qm c
git clone -q --bare "$H/work" "$H/remotes/one.git"; git clone -q "file://$H/remotes/one.git" "$H/projects/one"
key() { git -C "$1" config --local --get-all maintenance.pack-refs.enabled 2>/dev/null | tr '\n' ',' ; }
sync() { (cd /tmp && FM_HOME="$H" FM_ROOT_OVERRIDE="$R" "$R/bin/fm-fleet-sync.sh" "$@" 2>/dev/null); echo "  exit=$?"; }
echo "### 1. single-project form (fm-fleet-sync.sh one): clone gets the key, the home repo is left alone"
sync one; echo "  home key=[$(key "$H")]  projects/one key=[$(key "$H/projects/one")]"
echo "### 2. whole-fleet form with a stale \$FM_HOME/.git/config.lock: one 'firstmate: warning' line, clones still sync"
git -C "$H/projects/one" config --local --unset-all maintenance.pack-refs.enabled
: > "$H/.git/config.lock"
sync; echo "  home key=[$(key "$H")]  projects/one key=[$(key "$H/projects/one")]"
echo "### 3. bin/fm-bootstrap.sh on the same home relays it (FLEET_SYNC lines only)"
out=$(cd /tmp && FM_HOME="$H" FM_ROOT_OVERRIDE="$R" "$R/bin/fm-bootstrap.sh" 2>/dev/null); echo "  bootstrap exit=$?"; printf '%s\n' "$out" | grep '^FLEET_SYNC' | sed 's/^/  /'
rm -f "$H/.git/config.lock"
echo "### 4. outranking values: worktree-config true and GIT_CONFIG_PARAMETERS true -> no second warning"
git -C "$H/projects/one" config --local extensions.worktreeConfig true
git -C "$H/projects/one" config --worktree maintenance.pack-refs.enabled true
echo "  effective in clone before: $(git -C "$H/projects/one" config --get maintenance.pack-refs.enabled)"
(cd /tmp && GIT_CONFIG_PARAMETERS="'maintenance.pack-refs.enabled'='true'" FM_HOME="$H" FM_ROOT_OVERRIDE="$R" "$R/bin/fm-fleet-sync.sh" 2>/dev/null); echo "  exit=$?"
echo "  local key after=[$(key "$H/projects/one")]"
chmod -R u+w "$H"; rm -rf "$H"
