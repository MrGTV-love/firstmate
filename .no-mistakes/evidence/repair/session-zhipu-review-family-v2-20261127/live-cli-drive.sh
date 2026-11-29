#!/usr/bin/env bash
# Drives bin/fm-review-record.py review + verify in disposable FM_HOME/NM_HOME dirs.
set -u
W=$1
cd "$W"
. tests/lib.sh
RECORD="$W/bin/fm-review-record.py"
T=$(mktemp -d /tmp/fm-zhipu-live.XXXXXX)
URL=https://github.com/example/repo/pull/9
fm_test_empty_pipeline_db "$T/nm"
fm_git_init_commit "$T/tpl"
BASE=$(git -C "$T/tpl" rev-parse HEAD)
git -C "$T/tpl" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m impl
HEAD1=$(git -C "$T/tpl" rev-parse HEAD)
drive() { # name author reader
  local d="$T/$1"; mkdir -p "$d/home/state"; cp -R "$T/tpl" "$d/wt"
  fm_write_meta "$d/home/state/task-x1.meta" "worktree=$d/wt" kind=ship "model=$2" branch=fm/x mode=direct-PR
  printf 'VERDICT: PASS head=%s\nreader evidence\n' "$HEAD1" > "$d/r.md"
  echo "=== case $1: author=$2 reader=$3"
  echo "\$ fm-review-record.py review --reader-model $3 --author-groups {\"ship\":[\"$2\"]} ..."
  FM_HOME="$d/home" "$RECORD" review --pr "$URL" --head "$HEAD1" --verdict PASS --reader-model "$3" \
    --author-groups "{\"ship\":[\"$2\"]}" --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --report "$d/r.md" >/dev/null 2>&1; echo "review rc=$?"
  echo "\$ fm-review-record.py verify --review-only --json"
  NM_HOME="$T/nm" FM_HOME="$d/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" --task task-x1 --base "$BASE" --review-only --json
  echo "verify rc=$?"; echo
}
drive glm-covers-claude claude-opus-5-5 zai/glm-5.4
drive glm-self-review glm-5.4 zai/glm-5.4
drive malformed-glm-reader claude-opus-5-5 'zai/glm-5.4---'
drive claude-covers-glm glm-5.4 claude-opus-5-5
rm -rf "$T"
