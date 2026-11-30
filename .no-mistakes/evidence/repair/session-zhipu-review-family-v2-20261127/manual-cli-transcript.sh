#!/usr/bin/env bash
# Manual drive of the real bin/fm-review-record.py CLI in a disposable temp home.
set -u
WT=${1:?worktree}; R="$WT/bin/fm-review-record.py"; URL=https://github.com/example/repo/pull/9
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/nm"; python3 -c 'import sqlite3,sys; sqlite3.connect(sys.argv[1]).executescript("CREATE TABLE repos (id TEXT, working_path TEXT); CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT); CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);")' "$T/nm/state.sqlite"
git init -q -b main "$T/tpl"; echo x > "$T/tpl/a"; git -C "$T/tpl" add a; git -C "$T/tpl" -c user.name=t -c user.email=t@e.invalid commit -qm init
BASE=$(git -C "$T/tpl" rev-parse HEAD); git -C "$T/tpl" -c user.name=t -c user.email=t@e.invalid commit -q --allow-empty -m ship; HEAD=$(git -C "$T/tpl" rev-parse HEAD)
scenario() { # name author reader
  local d="$T/$1"; mkdir -p "$d/home/state"; cp -R "$T/tpl" "$d/wt"
  printf '%s\n' "worktree=$d/wt" kind=ship "model=$2" branch=fm/fixture mode=direct-PR > "$d/home/state/task-x1.meta"
  printf 'VERDICT: PASS head=%s\nIndependent reader evidence.\n' "$HEAD" > "$d/report.md"
  echo "=== $1: author=$2 reader=$3"
  echo "\$ fm-review-record.py review --reader-model '$3' --author-groups '{\"ship\":[\"$2\"]}' ..."
  FM_HOME="$d/home" "$R" review --pr "$URL" --head "$HEAD" --verdict PASS --reader-model "$3" \
    --author-groups "{\"ship\":[\"$2\"]}" --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --report "$d/report.md" >/dev/null; echo "review rc=$?"
  echo "\$ fm-review-record.py verify --review-only --json"
  NM_HOME="$T/nm" FM_HOME="$d/home" "$R" verify --pr "$URL" --head "$HEAD" --task task-x1 --base "$BASE" --review-only --json; echo "verify rc=$?"
  echo
}
scenario glm-reads-claude claude-opus-5-5 zai/glm-5.4
scenario glm-reads-glm openrouter/z-ai/glm-5.4 zai/glm-5.4
scenario malformed-glm-reader claude-opus-5-5 'glm!!!'
scenario nonascii-glm-reader claude-opus-5-5 "$(python3 -c 'print("zai/glm-5.4ſ")')"
scenario bare-zai-route-reader claude-opus-5-5 'z-ai/mystery-1'
