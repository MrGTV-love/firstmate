#!/usr/bin/env bash
# Live drive: <worktree>/.claude is already a symlink to a real directory
# outside the worktree when the real profile builder runs. Probes run under
# the real /usr/bin/sandbox-exec on a disposable home and repository.
# Usage: nested-claude-symlinked-dotclaude-drive.sh BUILDER_LABEL BUILDER_PATH
set -uo pipefail
LABEL=$1 BUILDER=$2
T=$(mktemp -d /tmp/fm-nested-sym.XXXXXX)
T=$(cd "$T" && pwd -P)
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 OMP_PROFILE='' PI_PROFILE='' PI_CONFIG_DIR=.omp
home=$T/home id=task1
mkdir -p "$home"/{config,projects,state,data/$id,user-home} "$T/real-claude"
primary=$home/projects/sample wt=$T/slot-wt
git init -q -b main "$primary"
git -C "$primary" -c user.name=F -c user.email=f@example.invalid commit -q --allow-empty -m seed
git -C "$primary" worktree add -q -b fm/$id "$wt"
ln -s "$T/real-claude" "$wt/.claude"
printf 'kind=ship\n' > "$home/state/$id.meta"
HOME=$home/user-home python3 "$BUILDER" --worktree "$wt" --home "$home" --config "$home/config" \
  --projects "$home/projects" --data "$home/data/$id" --state "$home/state" --task "$id" \
  --branch fm/$id --harness claude --claude-session 11111111-2222-4333-8444-555555555555 \
  --agent-dir "$home/user-home/agent" --profile "$T/worker.sb" || { echo "BUILD FAILED"; exit 2; }
SB=(/usr/bin/sandbox-exec -f "$T/worker.sb")
echo "=== builder: $LABEL (.claude is a symlink to <tmp>/real-claude) ==="
run() {
  local name=$1 expect=$2; shift 2
  local out rc
  out=$(HOME=$home/user-home "${SB[@]}" "$@" 2>&1); rc=$?
  local got=allowed; [ $rc -ne 0 ] && got=refused
  printf '%-52s rc=%-3s %-8s (want %s)\n' "$name" "$rc" "$got" "$expect"
  [ -n "$out" ] && printf '    | %s\n' "$(printf '%s' "$out" | head -2 | tr '\n' ' ' | sed "s|$T|<tmp>|g")"
}
run "write .claude/settings.local.json (via symlink)" allowed /bin/sh -c "echo '{}' > '$wt/.claude/settings.local.json'"
run "mkdir -p .claude/worktrees/s (via symlink)"      refused /bin/mkdir -p "$wt/.claude/worktrees/s"
run "mkdir -p <target>/worktrees/s (direct)"          refused /bin/mkdir -p "$T/real-claude/worktrees/s"
run "mkdir -p .claude/WorkTrees/s (case, via symlink)" refused /bin/mkdir -p "$wt/.claude/WorkTrees/s"
run "mkdir -p <target>/WorkTrees/s (case, direct)"    refused /bin/mkdir -p "$T/real-claude/WorkTrees/s"
run "rm symlink, then mkdir .claude/worktrees/q"      refused /bin/sh -c "rm '$wt/.claude' && mkdir -p '$wt/.claude/worktrees/q'"
echo "--- state after ---"
echo "real-claude entries: $(ls -A "$T/real-claude" | tr '\n' ' ')"
echo ".claude kind: $( [ -L "$wt/.claude" ] && echo symlink || { [ -d "$wt/.claude" ] && echo real-directory || echo missing; })"
echo "worktrees anywhere: $(find "$T/real-claude" "$wt" -maxdepth 3 -iname worktrees 2>/dev/null | sed "s|$T|<tmp>|g" | tr '\n' ' ')"
