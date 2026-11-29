#!/usr/bin/env bash
# Extra live checks: (a) no second "outranking value" warning when a higher-rank
# source says true; (b) named error stand-in: unwritable refs/heads after folder loss.
set -u
WT_ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-extra.XXXXXX"); trap 'chmod -R u+w "$T"; rm -rf "$T"' EXIT
export HOME="$T/eh" XDG_CONFIG_HOME="$T/eh" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME"; unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
q() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false "$@"; }
mk() { local h=$1; q git init -q -b main "$h"; q git -C "$h" commit -q --allow-empty -m h; mkdir -p "$h/projects" "$h/data"
  printf -- '- p [no-mistakes] - x\n' > "$h/data/projects.md"
  q git init -q -b main "$h/w"; q git -C "$h/w" commit -q --allow-empty -m c
  q git clone -q --bare "$h/w" "$h/r.git"; q git clone -q "file://$h/r.git" "$h/projects/p"; }
echo "=== (a) a higher-rank env value true does not add a second warning ==="
mk "$T/a"
out=$(FM_HOME="$T/a" FM_ROOT_OVERRIDE="$WT_ROOT" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.pack-refs.enabled GIT_CONFIG_VALUE_0=true "$WT_ROOT/bin/fm-fleet-sync.sh" 2>&1); echo "exit=$?"
echo "$out"
echo "warning lines: $(printf '%s\n' "$out" | grep -c warning)"
echo "local key: $(git -C "$T/a/projects/p" config --local --get maintenance.pack-refs.enabled)"
echo "home key: $(git -C "$T/a" config --local --get maintenance.pack-refs.enabled)"
echo "=== (b) stand-in for a missing create grant: refs/heads made read-only after a commit ==="
for side in keyed keyless; do
  h="$T/b-$side"; mk "$h"; C="$h/projects/p"
  [ $side = keyed ] && FM_HOME="$h" FM_ROOT_OVERRIDE="$WT_ROOT" "$WT_ROOT/bin/fm-fleet-sync.sh" p >/dev/null 2>&1
  git -C "$C" config maintenance.autoDetach false
  q git -C "$C" worktree add -q -b fm/task "$T/wt-$side"; for i in $(seq 1 19); do q git -C "$C" branch "fm/o$i"; done
  printf x > "$T/wt-$side/f"; q git -C "$T/wt-$side" add f; git -C "$T/wt-$side" commit -q -m one
  chmod a-w "$C/.git/refs/heads" "$C/.git/logs/refs/heads"
  printf y > "$T/wt-$side/g"; q git -C "$T/wt-$side" add g
  err=$(q git -C "$T/wt-$side" commit -q -m two 2>&1); rc=$?
  chmod u+w "$C/.git/refs/heads" "$C/.git/logs/refs/heads"
  echo "$side: key=$(git -C "$C" config --local --get maintenance.pack-refs.enabled || echo unset) refs/heads/fm=$([ -d "$C/.git/refs/heads/fm" ] && echo present || echo ABSENT) second-commit exit=$rc stderr_bytes=${#err}"
  [ -n "$err" ] && echo "  stderr: $err"
done
