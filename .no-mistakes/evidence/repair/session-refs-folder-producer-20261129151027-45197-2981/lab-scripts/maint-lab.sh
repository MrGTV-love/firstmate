#!/usr/bin/env bash
# Root cause, live: git's own auto maintenance on a commit in a linked worktree.
set -u
H=$(cat /tmp/fmlab-scripts/lastlab)
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@x GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
demo() { # label clone
  local L=$1 C=$2 wt i
  for i in $(seq 1 20); do git -C "$C" branch "fm/t$i" main; done
  wt="$C-wt"; git -C "$C" worktree add -q -b fm/work "$wt" main
  printf '%s: key=[%s] loose fm refs before=%s\n' "$L" "$(git -C "$C" config --local --get maintenance.pack-refs.enabled)" "$(ls "$C/.git/refs/heads/fm" | wc -l | tr -d ' ')"
  echo w >> "$wt/f"; git -C "$wt" commit -qam work-commit   # default maintenance.auto, detached
  for i in $(seq 1 30); do [ -e "$C/.git/packed-refs" ] && ! ls "$C/.git/refs/heads/fm" >/dev/null 2>&1 && break; sleep 1; done
  sleep 2
  if [ -d "$C/.git/refs/heads/fm" ]; then st="present ($(ls "$C/.git/refs/heads/fm" | wc -l | tr -d ' ') loose refs)"; else st=ABSENT; fi
  printf '%s: after commit in linked worktree, refs/heads/fm %s\n' "$L" "$st"
  git -C "$wt" worktree list >/dev/null
}
git clone -q "file://$H/remotes/alpha.git" "$H/nokey"
echo "### control: clone without the key"; demo control "$H/nokey"
echo "### keyed: clone whose key bin/fm-fleet-sync.sh wrote (projects/alpha)"; demo keyed "$H/projects/alpha"
echo "### control follow-up: next commit on a new fm/ branch in the folder-less clone (no confinement here, so git recreates it; a confined worker cannot)"
