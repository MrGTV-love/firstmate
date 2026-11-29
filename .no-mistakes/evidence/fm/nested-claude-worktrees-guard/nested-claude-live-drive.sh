#!/usr/bin/env bash
# Live drive of the real bin/fm-write-confinement.py profile builder plus the
# real macOS /usr/bin/sandbox-exec, on a disposable home and git repository.
# Usage: nested-claude-live-drive.sh REPO_ROOT BUILDER_LABEL BUILDER_PATH
set -uo pipefail
ROOT=$1 LABEL=$2 BUILDER=$3
T=$(mktemp -d /tmp/fm-nested-live.XXXXXX)
T=$(cd "$T" && pwd -P)
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 OMP_PROFILE='' PI_PROFILE='' PI_CONFIG_DIR=.omp
home=$T/home id=task1
mkdir -p "$home"/{config,projects,state,data/$id,user-home}
primary=$home/projects/sample wt=$T/slot-wt
git init -q -b main "$primary"
git -C "$primary" -c user.name=F -c user.email=f@example.invalid commit -q --allow-empty -m seed
git -C "$primary" worktree add -q -b fm/$id "$wt"
printf 'kind=ship\n' > "$home/state/$id.meta"
HOME=$home/user-home python3 "$BUILDER" --worktree "$wt" --home "$home" --config "$home/config" \
  --projects "$home/projects" --data "$home/data/$id" --state "$home/state" --task "$id" \
  --branch fm/$id --harness claude --claude-session 11111111-2222-4333-8444-555555555555 \
  --agent-dir "$home/user-home/agent" --profile "$T/worker.sb" || { echo "BUILD FAILED"; exit 2; }
SB=(/usr/bin/sandbox-exec -f "$T/worker.sb")
scratch=$T/scratch
git init -q -b main "$scratch"
git -C "$scratch" -c user.name=F -c user.email=f@example.invalid commit -q --allow-empty -m scratch
echo "=== builder: $LABEL ==="
echo "slot worktree: $wt"
echo "git status --short after build (empty = pre-created .claude invisible): [$(git -C "$wt" status --short)]"
run() { # name, expect(refused|allowed), command...
  local name=$1 expect=$2; shift 2
  local out rc
  out=$(HOME=$home/user-home "${SB[@]}" "$@" 2>&1); rc=$?
  local got=allowed; [ $rc -ne 0 ] && got=refused
  printf '%-48s rc=%-3s %-8s (want %s)\n' "$name" "$rc" "$got" "$expect"
  [ -n "$out" ] && printf '    | %s\n' "$(printf '%s' "$out" | head -2 | tr '\n' ' ')"
}
# Ordinary work that must still pass.
run "ordinary edit in worktree"            allowed /bin/sh -c "echo hi > '$wt/README.md'"
run "git add + commit in worktree"         allowed /bin/sh -c "cd '$wt' && git add README.md && git -c user.name=F -c user.email=f@example.invalid commit -qm edit"
run "write .claude/settings.local.json"    allowed /bin/sh -c "mkdir -p '$wt/.claude' && echo '{}' > '$wt/.claude/settings.local.json'"
run "mkdir .claude/commands + write file"   allowed /bin/sh -c "mkdir -p '$wt/.claude/commands' && echo x > '$wt/.claude/commands/a.md'"
# Nested-worktree attempts that must be refused.
run "git worktree add -b .claude/worktrees/x" refused /bin/sh -c "cd '$wt' && git worktree add -q '$wt/.claude/worktrees/x' -b fm/nested-x"
run "git worktree add --detach .claude/worktrees/d" refused /bin/sh -c "cd '$wt' && git worktree add -q --detach '$wt/.claude/worktrees/d'"
run "scratch-repo worktree add -> .claude/worktrees/w" refused /bin/sh -c "git -C '$scratch' worktree add -q --detach '$wt/.claude/worktrees/w'"
run "git clone slot into .claude/worktrees/c" refused /bin/sh -c "git clone -q '$wt' '$wt/.claude/worktrees/c'"
run "mkdir -p .claude/worktrees/y"         refused /bin/mkdir -p "$wt/.claude/worktrees/y"
run "case variant mkdir .Claude/WorkTrees" refused /bin/mkdir -p "$wt/.Claude/WorkTrees/z"
echo "    .claude entries before anchor attacks: $(ls -A "$wt/.claude" 2>/dev/null | tr '\n' ' ')"
echo "    .claude/worktrees exists: $([ -e "$wt/.claude/worktrees" ] && echo yes || echo no)"
run "rename .claude aside"                 refused /bin/mv "$wt/.claude" "$wt/.claude-aside"
run "rm -rf .claude then symlink"          refused /bin/sh -c "rm -rf '$wt/.claude' && ln -s '$T/elsewhere' '$wt/.claude'"
echo "--- state after ---"
echo "nested branch fm/nested-x exists: $(git -C "$wt" rev-parse -q --verify refs/heads/fm/nested-x >/dev/null && echo yes || echo no)"
echo "worktree list:"; git -C "$primary" worktree list | sed "s|$T|<tmp>|"
echo ".claude kind: $( [ -L "$wt/.claude" ] && echo symlink || { [ -d "$wt/.claude" ] && echo real-directory || echo missing; })"
echo ".claude/worktrees exists: $([ -e "$wt/.claude/worktrees" ] && echo yes || echo no)"
echo "last commit: $(git -C "$wt" log -1 --format=%s)"
