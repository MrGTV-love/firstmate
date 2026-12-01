#!/usr/bin/env bash
# Residual producer probe: an unconfined no-op ref write on a packed-only branch removes an empty, restored refs/heads/fm.
set -u
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-noopprobe.XXXXXX"); cd "$W" || exit 1
export GIT_AUTHOR_NAME=l GIT_AUTHOR_EMAIL=l@x GIT_COMMITTER_NAME=l GIT_COMMITTER_EMAIL=l@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
git init -q p && cd p && echo v>f && git add f && git commit -qm c && git branch fm/t2
git worktree add -q -b fm/t1 ../wt
git config maintenance.pack-refs.enabled false   # the key this change writes
git pack-refs --all --prune                       # refs packed BEFORE the key existed (e.g. an existing clone)
echo "$(git --version); key=$(git config --get maintenance.pack-refs.enabled); every fm/ ref is packed-only"
probe() { mkdir -p .git/refs/heads/fm; "$@" >/dev/null 2>&1; printf '  restored empty refs/heads/fm, then %-48s -> %s\n' "$*" "$([ -d .git/refs/heads/fm ] && echo present || echo ABSENT)"; }
S=$(git rev-parse fm/t1)
probe git rev-parse fm/t1
probe git for-each-ref refs/heads/fm
probe git -C ../wt reset -q HEAD
probe git update-ref refs/heads/fm/t1 "$S"
probe git branch -f fm/t2 fm/t1
cd / && rm -rf "$W"
