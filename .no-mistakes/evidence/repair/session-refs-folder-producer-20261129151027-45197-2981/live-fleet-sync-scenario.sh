#!/usr/bin/env bash
# Live drive: real bin/fm-fleet-sync.sh against a disposable FM_HOME.
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-fs.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/empty" XDG_CONFIG_HOME="$T/empty" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@e.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@e.invalid
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
mkdir -p "$T/empty"
H="$T/home"; mkdir -p "$H/projects" "$H/data"
git init -q -b main "$H"; git -C "$H" commit -q --allow-empty -m home
printf -- '- proj [no-mistakes branch=fix/] - live fixture\n' > "$H/data/projects.md"
git init -q -b main "$T/work"; git -C "$T/work" commit -q --allow-empty -m c0
git clone -q --bare "$T/work" "$T/origin.git"
git -C "$T/work" remote add origin "$T/origin.git"
git -C "$T/work" push -q origin main main:fix/t1
git clone -q "$T/origin.git" "$H/projects/proj"
C="$H/projects/proj"
git -C "$C" branch -q --track fix/t1 origin/fix/t1
echo "## before sync"
echo "clone key: [$(git -C "$C" config --local --get maintenance.pack-refs.enabled)]"
echo "home key:  [$(git -C "$H" config --local --get maintenance.pack-refs.enabled)]"
echo "loose refs/heads/fix: $(ls "$C/.git/refs/heads/fix")"
echo "## origin deletes fix/t1 (its PR merged)"
git -C "$T/work" push -q origin :fix/t1
echo "## run: FM_HOME=\$H bin/fm-fleet-sync.sh   (whole fleet)"
FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" "$ROOT/bin/fm-fleet-sync.sh" 2>&1
echo "## after sync"
echo "clone key: [$(git -C "$C" config --local --get maintenance.pack-refs.enabled)]"
echo "home key:  [$(git -C "$H" config --local --get maintenance.pack-refs.enabled)]"
echo "fix/t1 ref: $(git -C "$C" show-ref --verify refs/heads/fix/t1 2>&1 | head -1)"
for d in refs/heads/fix logs/refs/heads/fix; do [ -d "$C/.git/$d" ] && echo "$d: present (empty: $(ls -A "$C/.git/$d" | wc -l | tr -d ' ') entries)" || echo "$d: ABSENT"; done
echo "## worker in a linked worktree on fix/w0, 20 loose fix refs, commit triggers auto maintenance"
git -C "$C" worktree add -q -b fix/w0 "$T/wt" main
for i in $(seq 1 19); do git -C "$C" branch -q "fix/x$i" main; done
echo "loose refs before: $(find "$C/.git/refs/heads" -type f | wc -l | tr -d ' ')"
git -C "$T/wt" -c maintenance.autoDetach=false commit -q --allow-empty -m w1 && echo "commit: ok"
echo "loose refs/heads/fix after: $(find "$C/.git/refs/heads/fix" -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "refs/heads/fix folder after commit: $([ -d "$C/.git/refs/heads/fix" ] && echo present || echo ABSENT)"
echo "## control: same commit with key removed"
git -C "$C" config --local --unset-all maintenance.pack-refs.enabled
git -C "$T/wt" -c maintenance.autoDetach=false commit -q --allow-empty -m w2 && echo "commit: ok"
[ -d "$C/.git/refs/heads/fix" ] && echo "control refs/heads/fix: present ($(find "$C/.git/refs/heads/fix" -type f | wc -l | tr -d ' ') loose)" || echo "control refs/heads/fix: ABSENT (packed away by git maintenance)"
echo "## new project: fresh clone registered, then the init step bin/fm-fleet-sync.sh <name>"
git clone -q "$T/origin.git" "$H/projects/newproj"
printf -- '- newproj [local-only] - new project\n' >> "$H/data/projects.md"
echo "newproj key before: [$(git -C "$H/projects/newproj" config --local --get maintenance.pack-refs.enabled)]"
FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" "$ROOT/bin/fm-fleet-sync.sh" newproj 2>&1
echo "newproj key after:  [$(git -C "$H/projects/newproj" config --local --get maintenance.pack-refs.enabled)]"
echo "## adversarial: key-write failure warns and sync continues (unwritable .git dir)"
git -C "$H/projects/newproj" config --local --unset-all maintenance.pack-refs.enabled
chmod a-w "$H/projects/newproj/.git"
FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$H/data" "$ROOT/bin/fm-fleet-sync.sh" newproj 2>&1; echo "fleet-sync exit: $?"
chmod u+w "$H/projects/newproj/.git"
