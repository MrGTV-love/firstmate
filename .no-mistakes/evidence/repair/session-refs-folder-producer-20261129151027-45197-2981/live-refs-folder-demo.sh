#!/usr/bin/env bash
# Live demo: real bin/fm-fleet-sync.sh against a disposable FM_HOME.
# "Confined worker" = refs/heads made read-only (no create grant there), refs/heads/<prefix> stays writable.
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-refsdemo.XXXXXX")
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T/emptyhome" XDG_CONFIG_HOME="$T/emptyhome" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME"
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export GIT_AUTHOR_NAME=demo GIT_AUTHOR_EMAIL=demo@example.invalid GIT_COMMITTER_NAME=demo GIT_COMMITTER_EMAIL=demo@example.invalid
H="$T/home"; mkdir -p "$H/projects" "$H/data" "$T/remotes"
git init -q "$H"; git -C "$H" commit -q --allow-empty -m home
printf -- '- proj [no-mistakes] - demo\n- fixproj [no-mistakes branch=fix/] - demo\n' > "$H/data/projects.md"
mkrepo() {  # <name>
  local w="$T/work-$1"
  git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main
  echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" commit -qm C0
  git clone -q --bare "$w" "$T/remotes/$1.git"
  git clone -q "file://$T/remotes/$1.git" "$2"
}
say() { printf '\n### %s\n' "$*"; }
keyof() { git -C "$1" config --local --get-all maintenance.pack-refs.enabled || echo "(unset)"; }
fmdir() { [ -d "$1/.git/refs/heads/$2" ] && echo "refs/heads/$2 PRESENT" || echo "refs/heads/$2 ABSENT"; }

mkrepo proj "$H/projects/proj"
mkrepo fixproj "$H/projects/fixproj"
mkrepo control "$T/control"   # never synced: the before-fix control

say "S1: whole-fleet fleet-sync writes the key in every clone and the home repo"
echo "before: proj=$(keyof "$H/projects/proj") fixproj=$(keyof "$H/projects/fixproj") home=$(keyof "$H")"
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 | sed 's/^/  fleet-sync> /'
echo "after:  proj=$(keyof "$H/projects/proj") fixproj=$(keyof "$H/projects/fixproj") home=$(keyof "$H")"

say "S2: git's own auto maintenance (21 loose refs, commit from a linked worktree) vs the folder"
for c in "$T/control" "$H/projects/proj"; do
  for i in $(seq 1 20); do git -C "$c" -c maintenance.auto=false branch "fm/n$i" main; done
  git -C "$c" -c maintenance.auto=false worktree add -q -b fm/task-1 "$T/$(basename "$c")-wt" main
  echo x > "$T/$(basename "$c")-wt/g"; git -C "$T/$(basename "$c")-wt" add g
  git -C "$T/$(basename "$c")-wt" -c maintenance.autoDetach=false commit -qm work >/dev/null 2>&1
  # Drop every other fm ref the way prune/teardown would, leaving only the worktree's branch.
  echo "$(basename "$c"): key=$(keyof "$c") after commit -> $(fmdir "$c" fm), packed-refs fm lines=$(grep -c 'refs/heads/fm/' "$c/.git/packed-refs" 2>/dev/null; true)"
done

say "S3: confined worker's next commit (refs/heads not writable, like a profile with no create grant)"
for c in "$T/control" "$H/projects/proj"; do
  chmod a-w "$c/.git/refs/heads"
  echo y >> "$T/$(basename "$c")-wt/g"; git -C "$T/$(basename "$c")-wt" add g
  if out=$(git -C "$T/$(basename "$c")-wt" -c maintenance.auto=false commit -qm next 2>&1); then
    echo "$(basename "$c"): confined commit OK"
  else
    echo "$(basename "$c"): confined commit FAILED: $out"
  fi
  chmod u+w "$c/.git/refs/heads"
done

say "S3b: same next commit under a real macOS Seatbelt profile that denies creating refs/heads/fm (sandbox-exec)"
for c in "$T/control" "$H/projects/proj"; do
  common=$(cd "$c/.git" && pwd -P)
  echo z >> "$T/$(basename "$c")-wt/g"; git -C "$T/$(basename "$c")-wt" add g
  if out=$(sandbox-exec -p "(version 1)(allow default)(deny file-write-create (literal \"$common/refs/heads/fm\"))" git -C "$T/$(basename "$c")-wt" -c maintenance.auto=false commit -qm seatbelt 2>&1); then
    echo "$(basename "$c"): seatbelt-confined commit OK ($(fmdir "$c" fm))"
  else
    echo "$(basename "$c"): seatbelt-confined commit FAILED: $out"
  fi
done

say "S4: fleet-sync prune of the LAST loose fm ref restores refs/heads/fm (registered fm/)"
P="$H/projects/proj"
git -C "$P" -c maintenance.auto=false worktree remove --force "$T/proj-wt"
git -C "$P" branch -q -D fm/task-1; for i in $(seq 1 20); do git -C "$P" branch -q -D "fm/n$i" 2>/dev/null; done
git -C "$P" pack-refs --all --prune
git -C "$T/work-proj" push -q "file://$T/remotes/proj.git" main:refs/heads/fm/done
git -C "$P" fetch -q origin; git -C "$P" branch -q --track fm/done origin/fm/done
echo "before prune: loose fm refs=$(ls "$P/.git/refs/heads/fm" 2>/dev/null | tr '\n' ' ')"
git --git-dir="$T/remotes/proj.git" update-ref -d refs/heads/fm/done
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj 2>&1 | sed 's/^/  fleet-sync> /'
echo "after prune: $(fmdir "$P" fm); logs: $([ -d "$P/.git/logs/refs/heads/fm" ] && echo present || echo ABSENT)"
chmod a-w "$P/.git/refs/heads"
if out=$(git -C "$P" -c maintenance.auto=false worktree add -q -b fm/task-2 "$T/proj-wt2" main 2>&1); then echo "confined worker creates fm/task-2: OK"; else echo "confined create FAILED: $out"; fi
chmod u+w "$P/.git/refs/heads"
echo "control (plain git branch -D of the last fm ref, no restore):"
C="$T/control"; git -C "$C" worktree remove --force "$T/control-wt"; git -C "$C" branch -q -D fm/task-1 2>/dev/null; for i in $(seq 1 20); do git -C "$C" branch -q -D "fm/n$i" 2>/dev/null; done
git -C "$C" branch -q fm/last main; git -C "$C" branch -q -D fm/last; echo "  control: $(fmdir "$C" fm)"
chmod a-w "$C/.git/refs/heads"
if out=$(git -C "$C" -c maintenance.auto=false branch fm/task-2 main 2>&1); then echo "  control confined create: OK"; else echo "  control confined create FAILED: $out"; fi
chmod u+w "$C/.git/refs/heads"

say "S5: registered prefix fix/ - prune of the last fm/ ref restores BOTH fix and fm folders"
F="$H/projects/fixproj"
git -C "$T/work-fixproj" push -q "file://$T/remotes/fixproj.git" main:refs/heads/fm/odd
git -C "$F" fetch -q origin; git -C "$F" branch -q --track fm/odd origin/fm/odd
echo "before: $(fmdir "$F" fix), $(fmdir "$F" fm)"
git --git-dir="$T/remotes/fixproj.git" update-ref -d refs/heads/fm/odd
CDPATH=/nonexistent FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" fixproj 2>&1 | sed 's/^/  fleet-sync> /'
echo "after:  $(fmdir "$F" fix), $(fmdir "$F" fm)  (run with CDPATH exported)"

say "S6: key write failure warns once and sync continues"
git -C "$F" config --local --unset-all maintenance.pack-refs.enabled
chmod a-w "$F/.git"; touch "$F/.git/config.lock" 2>/dev/null; chmod u+w "$F/.git"; touch "$F/.git/config.lock"
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 | sed 's/^/  fleet-sync> /'
rm -f "$F/.git/config.lock"
echo "fixproj key now: $(keyof "$F")"

say "S8: new clone through the guarded init step (bin/fm-fleet-sync.sh <name>) gets the key"
mkrepo newproj "$H/projects/newproj"
echo "before: newproj=$(keyof "$H/projects/newproj")"
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" newproj 2>&1 | sed 's/^/  fleet-sync> /'
echo "after:  newproj=$(keyof "$H/projects/newproj")"

say "S9: home repository key write failure names firstmate"
git -C "$H" config --local --unset-all maintenance.pack-refs.enabled; touch "$H/.git/config.lock"
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 | sed 's/^/  fleet-sync> /'
rm -f "$H/.git/config.lock"

say "S7: idempotent - second run leaves proj .git/config byte-identical; trailing bare boolean replaced"
before=$(shasum "$P/.git/config"); FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj >/dev/null 2>&1; after=$(shasum "$P/.git/config")
[ "$before" = "$after" ] && echo "byte-identical: yes" || echo "byte-identical: NO"
printf '[maintenance "pack-refs"]\n\tenabled\n' >> "$P/.git/config"
echo "after appending a bare boolean: $(git -C "$P" config --get-all maintenance.pack-refs.enabled | tr '\n' ',')"
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" proj >/dev/null 2>&1
echo "after sync: $(git -C "$P" config --get-all maintenance.pack-refs.enabled | tr '\n' ',')"
