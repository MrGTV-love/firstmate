#!/usr/bin/env bash
# Live: a commit under the real fm-write-confinement.py Seatbelt profile, with refs/heads/fm absent vs restored.
set -u
R=$1
H=$(mktemp -d "${TMPDIR:-/tmp}/fm-conflab.XXXXXX"); H=$(cd "$H" && pwd -P)
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@x GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
mkdir -p "$H/projects" "$H/data/t1" "$H/state" "$H/config" "$H/worktrees"
P="$H/projects/proj"; git init -q "$P"; git -C "$P" symbolic-ref HEAD refs/heads/main
echo v > "$P/f"; git -C "$P" add f; git -C "$P" commit -qm c0
git -C "$P" branch fm/other main          # another task's branch keeps... nothing; we delete it below
WT="$H/worktrees/t1"; git -C "$P" worktree add -q -b fm/t1 "$WT" main
printf 'task=t1\n' > "$H/state/t1.meta"
PROF="$H/t1.sb"
python3 "$R/bin/fm-write-confinement.py" --worktree "$WT" --home "$H" --config "$H/config" --projects "$H/projects" \
  --data "$H/data/t1" --state "$H/state" --task t1 --harness claude --claude-session 0f0e0d0c-0b0a-4908-8706-050403020100 --profile "$PROF" --branch fm/t1 || { echo "profile build failed"; exit 1; }
commit_confined() { echo "$1" >> "$WT/f"; git -C "$WT" add f
  sandbox-exec -f "$PROF" git -C "$WT" -c maintenance.auto=false commit -qm "$1" 2>&1; echo "  confined commit rc=$?"; }
echo "### A. folder present: the confined worker commits"
commit_confined A
echo "### B. an unconfined actor empties refs/heads/fm (pack-refs --all --prune, as git auto maintenance does without the key)"
git -C "$P" pack-refs --all --prune
[ -d "$P/.git/refs/heads/fm" ] && echo "  refs/heads/fm present" || echo "  refs/heads/fm ABSENT"
commit_confined B
echo "### C. bin/fm-branch-ref-dirs-lib.sh restores the folder (as fleet-sync/teardown/landing-loop call it), then the confined worker commits"
bash -c '. "$1"; FM_HOME="$2" fm_restore_branch_ref_dirs "$3" proj' _ "$R/bin/fm-branch-ref-dirs-lib.sh" "$H" "$P"
[ -d "$P/.git/refs/heads/fm" ] && echo "  refs/heads/fm present" || echo "  refs/heads/fm ABSENT"
ls -ld "$P/.git/refs/heads/fm" "$P/.git/logs/refs/heads/fm" | sed "s/^/  /"; git -C "$WT" status --short | sed "s/^/  status: /"; commit_confined C; [ -d "$P/.git/refs/heads/fm" ] && echo "  after C: refs/heads/fm present" || echo "  after C: refs/heads/fm ABSENT"
echo "  branch fm/t1 log: $(git -C "$WT" log --format=%s -3 | tr '\n' ' ')"
chmod -R u+w "$H"; rm -rf "$H"
