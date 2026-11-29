#!/usr/bin/env bash
# Live drive of bin/fm-fleet-sync.sh (head vs base archive) against a disposable
# firstmate home. Usage: live-fleet-sync.sh <worktree> <base-sha>
set -u
WT_ROOT=$1 BASE=$2
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-packrefs.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T/emptyhome" XDG_CONFIG_HOME="$T/emptyhome" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_TRACE2_EVENT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE
mkdir -p "$HOME"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$T/base" && git -C "$WT_ROOT" archive "$BASE" bin | tar -x -C "$T/base"
HEAD_SHA=$(git -C "$WT_ROOT" rev-parse HEAD)
echo "git: $(git --version)"; echo "head: $HEAD_SHA"; echo "base: $BASE"
q() { GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false "$@"; }
key() { git -C "$1" config --local --show-origin --get-all maintenance.pack-refs.enabled 2>&1 || echo "(unset)"; }
fstate() { if [ -d "$1/.git/refs/heads/fm" ]; then echo "present ($(find "$1/.git/refs/heads/fm" -type f | wc -l | tr -d ' ') loose)"; else echo ABSENT; fi; }

# build_home <dir>: home repo with projects alpha(origin) beta(local-only, git init, no origin)
# gamma(dirty, off default branch, key=true) delta(fetch fails) klock(config.lock) notclone(plain dir)
build_home() {
  local h=$1
  q git init -q -b main "$h"; q git -C "$h" commit -q --allow-empty -m home
  mkdir -p "$h/projects" "$h/data" "$h/remotes"
  printf -- '- alpha [no-mistakes] - x\n- beta [local-only] - x\n- gamma [no-mistakes] - x\n- delta [no-mistakes] - x\n- klock [no-mistakes] - x\n' > "$h/data/projects.md"
  for n in alpha gamma delta klock; do
    q git init -q -b main "$h/work-$n"; q git -C "$h/work-$n" commit -q --allow-empty -m c0
    q git clone -q --bare "$h/work-$n" "$h/remotes/$n.git"
    q git clone -q "file://$h/remotes/$n.git" "$h/projects/$n"
  done
  q git init -q -b main "$h/projects/beta"; q git -C "$h/projects/beta" commit -q --allow-empty -m b0
  printf 'dirty\n' > "$h/projects/gamma/dirt"; q git -C "$h/projects/gamma" checkout -q -b side
  git -C "$h/projects/gamma" config maintenance.pack-refs.enabled true
  git -C "$h/projects/delta" remote set-url origin "file://$h/remotes/missing.git"
  : > "$h/projects/klock/.git/config.lock"
  mkdir -p "$h/projects/notclone"
}

echo; echo "=== S1: whole-fleet fleet-sync writes the key in every clone root and the home repo ==="
H="$T/home"; build_home "$H"
cp "$H/projects/alpha/.git/config" "$T/alpha.before"
echo "--- fleet-sync stdout (head) ---"
FM_HOME="$H" FM_ROOT_OVERRIDE="$WT_ROOT" "$WT_ROOT/bin/fm-fleet-sync.sh" 2>/dev/null; echo "exit=$?"
for n in alpha beta gamma delta klock; do echo "$n: $(key "$H/projects/$n")"; done
echo "home: $(key "$H")"
echo "notclone has own .git: $([ -e "$H/projects/notclone/.git" ] && echo yes || echo no)"
echo "alpha maintenance.auto: $(git -C "$H/projects/alpha" config --get maintenance.auto || echo unset)"
echo "--- alpha config diff before vs after (only the new key may appear) ---"
diff "$T/alpha.before" "$H/projects/alpha/.git/config"
echo "--- second run: config bytes stable ---"
s1=$(cat "$H/projects/"{alpha,beta,gamma,delta}/.git/config "$H/.git/config" | shasum)
FM_HOME="$H" FM_ROOT_OVERRIDE="$WT_ROOT" "$WT_ROOT/bin/fm-fleet-sync.sh" >/dev/null 2>&1
s2=$(cat "$H/projects/"{alpha,beta,gamma,delta}/.git/config "$H/.git/config" | shasum)
[ "$s1" = "$s2" ] && echo "second run changed no byte: yes" || echo "second run changed no byte: NO"
echo "--- base fleet-sync on a fresh home (red control) ---"
HB="$T/homeb"; build_home "$HB"; rm -f "$HB/projects/klock/.git/config.lock"
FM_HOME="$HB" FM_ROOT_OVERRIDE="$T/base" "$T/base/bin/fm-fleet-sync.sh" >/dev/null 2>&1
for n in alpha beta; do echo "base $n: $(key "$HB/projects/$n")"; done

echo; echo "=== S2: a commit from a linked worktree with 21 loose refs ==="
for side in keyed keyless; do
  if [ $side = keyed ]; then C="$H/projects/alpha"; else C="$HB/projects/alpha"; fi
  git -C "$C" config maintenance.autoDetach false
  q git -C "$C" worktree add -q -b fm/task "$T/wt-$side"
  for i in $(seq 1 19); do q git -C "$C" branch "fm/o$i"; done
  echo "$side before commit: refs/heads/fm $(fstate "$C")"
  printf 'x\n' > "$T/wt-$side/f"; q git -C "$T/wt-$side" add f
  GIT_TRACE2_EVENT="$T/trace-$side" git -C "$T/wt-$side" commit -q -m work
  echo "$side commit exit=$?; refs/heads/fm $(fstate "$C"); pack-refs child in trace2: $(grep -c '"argv":\["git","pack-refs"' "$T/trace-$side")"
  printf 'y\n' > "$T/wt-$side/g"; git -C "$T/wt-$side" add g 2>/dev/null
  out=$(git -C "$T/wt-$side" commit -q -m next 2>&1); echo "$side next commit exit=$? stderr_bytes=${#out}"
done

echo; echo "=== S3: prune of the last loose fm ref restores the folder (head vs base) ==="
for side in head base; do
  if [ $side = head ]; then R="$WT_ROOT"; HH="$T/ph"; else R="$T/base"; HH="$T/pb"; fi
  q git init -q -b main "$HH"; q git -C "$HH" commit -q --allow-empty -m h
  mkdir -p "$HH/projects" "$HH/data"; printf -- '- pr [no-mistakes] - x\n' > "$HH/data/projects.md"
  q git init -q -b main "$HH/w"; q git -C "$HH/w" commit -q --allow-empty -m c
  q git -C "$HH/w" branch fm/done
  q git clone -q --bare "$HH/w" "$HH/r.git"; q git clone -q "file://$HH/r.git" "$HH/projects/pr"
  q git -C "$HH/projects/pr" branch -q --track fm/done origin/fm/done
  q git -C "$HH/r.git" branch -D fm/done >/dev/null
  echo "$side before: refs/heads/fm $(fstate "$HH/projects/pr")"
  FM_HOME="$HH" FM_ROOT_OVERRIDE="$R" "$R/bin/fm-fleet-sync.sh" pr 2>/dev/null | grep -E 'pruned|warning'
  echo "$side after: refs/heads/fm $(fstate "$HH/projects/pr"); logs/refs/heads/fm $([ -d "$HH/projects/pr/.git/logs/refs/heads/fm" ] && echo present || echo ABSENT); fm/done exists: $(git -C "$HH/projects/pr" rev-parse -q --verify refs/heads/fm/done >/dev/null && echo yes || echo no)"
done

echo; echo "=== S4 (adversarial): a link at refs/heads/fm pointing outside the clone is not followed ==="
HH="$T/pl"; q git init -q -b main "$HH"; q git -C "$HH" commit -q --allow-empty -m h
mkdir -p "$HH/projects" "$HH/data" "$T/outside"; printf -- '- pl [no-mistakes] - x\n' > "$HH/data/projects.md"
q git init -q -b main "$HH/w"; q git -C "$HH/w" commit -q --allow-empty -m c; q git -C "$HH/w" branch fm/done
q git clone -q --bare "$HH/w" "$HH/r.git"; q git clone -q "file://$HH/r.git" "$HH/projects/pl"
q git -C "$HH/projects/pl" branch -q --track fm/done origin/fm/done
q git -C "$HH/projects/pl" pack-refs --all --prune
rm -rf "$HH/projects/pl/.git/refs/heads/fm"; ln -s "$T/outside" "$HH/projects/pl/.git/refs/heads/fm"
rm -rf "$HH/projects/pl/.git/logs/refs/heads/fm"
q git -C "$HH/r.git" branch -D fm/done >/dev/null
FM_HOME="$HH" FM_ROOT_OVERRIDE="$WT_ROOT" "$WT_ROOT/bin/fm-fleet-sync.sh" pl 2>/dev/null | grep -E 'pruned|warning'
echo "refs/heads/fm is still a link: $([ -L "$HH/projects/pl/.git/refs/heads/fm" ] && echo yes || echo no)"
echo "entries created in the link target: $(find "$T/outside" -mindepth 1 | wc -l | tr -d ' ')"
echo "done"
