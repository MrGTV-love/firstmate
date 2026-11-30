#!/usr/bin/env bash
# Live drive of bin/fm-fleet-sync.sh and git automatic maintenance against
# disposable firstmate homes. Usage: drive-fleet-sync.sh <checkout-root>
set -u
ROOT=$1
T=$(mktemp -d /tmp/fm-live-packrefs.XXXXXX)
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/empty-home"
export HOME="$T/empty-home" XDG_CONFIG_HOME="$T/empty-home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_STATE_OVERRIDE CDPATH
quiet() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false "$@"; }
say() { printf '%s\n' "$*"; }
folder() { if [ -d "$1/.git/refs/heads/fm" ]; then echo present; else echo ABSENT; fi; }
sync() { FM_HOME="$1" "$ROOT/bin/fm-fleet-sync.sh" ${2+"$2"} 2>&1; }

# fixture <home> <name>: origin + clone projects/<name> + linked worktree on fm/task + 19 fm/oN loose refs.
fixture() {
  local home=$1 name=$2 base i
  base="$T/$name-src"
  mkdir -p "$home/projects" "$home/data"
  quiet git init -q -b main "$base/pusher"
  quiet git -C "$base/pusher" commit -q --allow-empty -m first
  quiet git init -q --bare -b main "$base/origin.git"
  quiet git -C "$base/pusher" push -q "$base/origin.git" main
  quiet git clone -q "$base/origin.git" "$home/projects/$name"
  quiet git -C "$home/projects/$name" config maintenance.autoDetach false
  quiet git -C "$home/projects/$name" worktree add -q -b fm/task "$T/$name-wt"
  for i in $(seq 1 19); do quiet git -C "$home/projects/$name" branch "fm/o$i"; done
}

# confined_commit <clone> <wt>: refs/heads is made read-only, like a profile with no create grant.
confined_commit() {
  local out rc
  chmod a-w "$1/.git/refs/heads"
  out=$(git -C "$2" commit -q --allow-empty -m confined 2>&1); rc=$?
  chmod u+w "$1/.git/refs/heads"
  say "  confined commit rc=$rc ${out:+output: $out}"
}

say "### S1 control: keyless clone, a worker commit starts auto maintenance"
H1="$T/home1"; fixture "$H1" proj
C1="$H1/projects/proj"
say "  before: loose fm refs=$(find "$C1/.git/refs/heads/fm" -type f | wc -l | tr -d ' ') folder=$(folder "$C1")"
say "  key in .git/config: $(git -C "$C1" config --local --get maintenance.pack-refs.enabled || echo '<unset>')"
git -C "$T/proj-wt" commit -q --allow-empty -m worker1 2>&1
say "  after worker commit: folder=$(folder "$C1") packed-refs fm lines=$(grep -c 'refs/heads/fm/' "$C1/.git/packed-refs" 2>/dev/null || echo 0)"
confined_commit "$C1" "$T/proj-wt"

say ""
say "### S2 fix: real bin/fm-fleet-sync.sh proj writes the key, then every trigger keeps the folder"
H2="$T/home2"; fixture "$H2" proj2
C2="$H2/projects/proj2"; W2="$T/proj2-wt"
say "  fleet-sync output:"; quiet env FM_HOME="$H2" "$ROOT/bin/fm-fleet-sync.sh" proj2 2>&1 | sed 's/^/    /'
say "  key in clone .git/config: $(git -C "$C2" config --local --get-all maintenance.pack-refs.enabled)"
say "  worktree-scoped config file present: $( [ -f "$C2/.git/worktrees/proj2-wt/config.worktree" ] && echo yes || echo no)"
quiet git -C "$T/proj2-src/pusher" commit -q --allow-empty -m upstream
quiet git -C "$T/proj2-src/pusher" push -q "$T/proj2-src/origin.git" main
git -C "$W2" commit -q --allow-empty -m w1; say "  after commit: folder=$(folder "$C2")"
git -C "$W2" commit -q --amend --allow-empty -m w1b; say "  after amend: folder=$(folder "$C2")"
git -C "$W2" fetch -q origin 2>&1; say "  after fetch: folder=$(folder "$C2")"
git -C "$W2" rebase -q origin/main 2>&1; say "  after rebase: folder=$(folder "$C2")"
git -C "$W2" checkout -q -b fm/ff origin/main~1 2>&1; git -C "$W2" merge -q --ff-only origin/main 2>&1; say "  after merge --ff-only: folder=$(folder "$C2")"
git -C "$W2" checkout -q fm/task 2>&1
say "  loose fm refs now: $(find "$C2/.git/refs/heads/fm" -type f | wc -l | tr -d ' ')"
confined_commit "$C2" "$W2"

say ""
say "### S3 whole-fleet: home repo + every clone keyed before the first fetch, even when an early fetch hangs"
H3="$T/home3"; mkdir -p "$H3"
quiet git init -q -b main "$H3"; quiet git -C "$H3" commit -q --allow-empty -m home
fixture "$H3" aa-slow; fixture "$H3" zz-later
# aa-slow sorts first and its fetch hangs on an ssh remote that never answers.
git -C "$H3/projects/aa-slow" remote set-url origin ssh://slow.invalid/x.git
mkdir -p "$T/fakebin"; printf '#!/bin/sh\nsleep 120\n' > "$T/fakebin/ssh"; chmod +x "$T/fakebin/ssh"
say "  before: home=$(git -C "$H3" config --local --get maintenance.pack-refs.enabled || echo '<unset>') aa-slow=$(git -C "$H3/projects/aa-slow" config --local --get maintenance.pack-refs.enabled || echo '<unset>') zz-later=$(git -C "$H3/projects/zz-later" config --local --get maintenance.pack-refs.enabled || echo '<unset>')"
( PATH="$T/fakebin:$PATH" GIT_SSH_COMMAND="$T/fakebin/ssh" FM_HOME="$H3" "$ROOT/bin/fm-fleet-sync.sh" > "$T/s3.out" 2>&1 ) &
pid=$!
sleep 6
say "  fleet-sync still running after 6s (hung fetch): $(kill -0 $pid 2>/dev/null && echo yes || echo no) - killing it like a bootstrap timeout"
pkill -P $pid 2>/dev/null; kill $pid 2>/dev/null; wait $pid 2>/dev/null
pkill -f "$T/fakebin/ssh" 2>/dev/null
say "  output before kill: $(tr '\n' '|' < "$T/s3.out")"
say "  after: home=$(git -C "$H3" config --local --get maintenance.pack-refs.enabled || echo '<unset>') aa-slow=$(git -C "$H3/projects/aa-slow" config --local --get maintenance.pack-refs.enabled || echo '<unset>') zz-later=$(git -C "$H3/projects/zz-later" config --local --get maintenance.pack-refs.enabled || echo '<unset>')"

say ""
say "### S4 key-write failure warns once and sync continues; an already-false key is not rewritten"
H4="$T/home4"; fixture "$H4" ro; fixture "$H4" ok
quiet env FM_HOME="$H4" "$ROOT/bin/fm-fleet-sync.sh" ok >/dev/null 2>&1
m1=$(stat -f %m "$H4/projects/ok/.git/config"); i1=$(stat -f %i "$H4/projects/ok/.git/config")
chmod a-w "$H4/projects/ro/.git"
sleep 1
say "  whole-fleet fleet-sync output:"; FM_HOME="$H4" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 | sed 's/^/    /'
chmod u+w "$H4/projects/ro/.git"
m2=$(stat -f %m "$H4/projects/ok/.git/config"); i2=$(stat -f %i "$H4/projects/ok/.git/config")
say "  ok clone config untouched (mtime+inode same): $( [ "$m1/$i1" = "$m2/$i2" ] && echo yes || echo "NO $m1/$i1 -> $m2/$i2")"
say "  ro clone key: $(git -C "$H4/projects/ro" config --local --get maintenance.pack-refs.enabled || echo '<unset>')"

say ""
say "### S5 a trailing bare boolean 'enabled' (means true) is caught and replaced"
H5="$T/home5"; fixture "$H5" bare
printf '[maintenance "pack-refs"]\n\tenabled = false\n[maintenance "pack-refs"]\n\tenabled\n' >> "$H5/projects/bare/.git/config"
say "  before: effective=$(git -C "$H5/projects/bare" config --type=bool --get maintenance.pack-refs.enabled) all=[$(git -C "$H5/projects/bare" config --get-all maintenance.pack-refs.enabled | tr '\n' ',')]"
quiet env FM_HOME="$H5" "$ROOT/bin/fm-fleet-sync.sh" bare >/dev/null 2>&1
say "  after fleet-sync: effective=$(git -C "$H5/projects/bare" config --type=bool --get maintenance.pack-refs.enabled) all=[$(git -C "$H5/projects/bare" config --get-all maintenance.pack-refs.enabled | tr '\n' ',')]"

say ""
say "### S6 prune of the last loose fm/ ref restores the folder (registered prefix and the branch's own folder)"
H6="$T/home6"; mkdir -p "$H6/projects" "$H6/data"
printf -- '- pr [no-mistakes branch=team/fm/] - test (added 2026-11-29)\n' > "$H6/data/projects.md"
quiet git init -q -b main "$T/pr-pusher"; quiet git -C "$T/pr-pusher" commit -q --allow-empty -m first
quiet git init -q --bare -b main "$T/pr-origin.git"
quiet git -C "$T/pr-pusher" push -q "$T/pr-origin.git" main
quiet git -C "$T/pr-pusher" push -q "$T/pr-origin.git" main:fm/gone main:team/fm/gone2
quiet git clone -q "$T/pr-origin.git" "$H6/projects/pr"
P6="$H6/projects/pr"
quiet git -C "$P6" branch -q --track fm/gone origin/fm/gone
quiet git -C "$P6" branch -q --track team/fm/gone2 origin/team/fm/gone2
quiet git -C "$T/pr-pusher" push -q "$T/pr-origin.git" :fm/gone :team/fm/gone2
say "  before: refs/heads/fm=$( [ -d "$P6/.git/refs/heads/fm" ] && echo present || echo ABSENT) refs/heads/team/fm=$( [ -d "$P6/.git/refs/heads/team/fm" ] && echo present || echo ABSENT)"
say "  fleet-sync output:"; FM_HOME="$H6" "$ROOT/bin/fm-fleet-sync.sh" pr 2>&1 | sed 's/^/    /'
say "  after: branches=[$(git -C "$P6" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ',')]"
for d in refs/heads/fm refs/heads/team/fm logs/refs/heads/fm logs/refs/heads/team/fm; do
  say "  $d: $( [ -d "$P6/.git/$d" ] && echo present || echo ABSENT)"
done
say "  control (plain git branch -D of the last fm/ ref, no helper):"
quiet git -C "$P6" branch -q fm/x; quiet git -C "$P6" branch -q -D fm/x
say "    refs/heads/fm after plain delete: $( [ -d "$P6/.git/refs/heads/fm" ] && echo present || echo ABSENT)"
