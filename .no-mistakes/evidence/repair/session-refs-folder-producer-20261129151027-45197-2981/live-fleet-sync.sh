#!/usr/bin/env bash
# Live driver: runs this checkout's real bin/fm-fleet-sync.sh against a disposable
# firstmate home and real git clones. Usage: live-fleet-sync.sh <repo-root> <lab-dir>
set -u
ROOT=$1 LAB=$2
export HOME="$LAB/userhome" XDG_CONFIG_HOME="$LAB/userhome/.config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE CDPATH
mkdir -p "$HOME"
H="$LAB/home"; mkdir -p "$H/projects" "$H/data" "$LAB/remotes"
q() { GIT_CONFIG_PARAMETERS="'maintenance.auto'='false'" "$@"; }   # setup only: no auto maintenance
key() { git -C "$1" config --local --get-all maintenance.pack-refs.enabled 2>/dev/null | tr '\n' ' '; }
sync() { echo "\$ FM_HOME=$H bin/fm-fleet-sync.sh $*"; FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" "$@" 2>&1 | sed 's/^/  | /'; }
mkclone() {  # <name>: bare origin + clone with one commit on main
  local n=$1 w="$LAB/work-$1"
  git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main
  echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" commit -qm C0
  git clone -q --bare "$w" "$LAB/remotes/$n.git"
  git -C "$w" remote add origin "file://$LAB/remotes/$n.git"; git -C "$w" fetch -q origin
  git clone -q "file://$LAB/remotes/$n.git" "$H/projects/$n"
}
# home repo = a git work tree (the firstmate checkout layout)
git init -q "$H"; printf 'projects/\n' > "$H/.gitignore"; git -C "$H" add .gitignore; git -C "$H" commit -qm home

echo "=== S1 root cause: git auto maintenance deletes refs/heads/fm (keyless) vs keeps it (key set by fleet-sync <name>) ==="
for n in keyless keyed; do
  mkclone $n
  c="$H/projects/$n"
  for i in $(seq 1 20); do q git -C "$c" branch "fm/t$i" main; done
  q git -C "$c" worktree add -q -b fm/worker "$LAB/wt-$n" main
done
echo "- [keyed] ($n registered default prefix fm/)"
printf -- '- keyed - lab (added 2026-11-30)\n- keyless - lab (added 2026-11-30)\n' > "$H/data/projects.md"
echo "key before: keyed=[$(key "$H/projects/keyed")]"
sync keyed
echo "key after:  keyed=[$(key "$H/projects/keyed")]  keyless=[$(key "$H/projects/keyless")]"
for n in keyless keyed; do
  wt="$LAB/wt-$n"; echo x > "$wt/g"; git -C "$wt" add g
  git -c maintenance.autoDetach=false -C "$wt" commit -qm worker-commit
  loose=$(find "$H/projects/$n/.git/refs/heads/fm" -type f 2>/dev/null | wc -l | tr -d ' ')
  if [ -d "$H/projects/$n/.git/refs/heads/fm" ]; then st=present; else st=ABSENT; fi
  echo "[$n] after a worker commit from a linked worktree: refs/heads/fm $st, loose fm refs=$loose"
done
# the confined-worker symptom: delete the folder, then try to create a new fm ref under a no-create grant (emulated: refs/heads read-only)
c="$H/projects/keyless"; chmod a-w "$c/.git/refs/heads"
git -C "$c" branch fm/next main 2>&1 | sed 's/^/  [keyless, refs\/heads not writable] /'
chmod u+w "$c/.git/refs/heads"

echo; echo "=== S2 whole-fleet sync: pre-pass writes every clone + home key before a hanging fetch ==="
rm -rf "$H/projects/keyless" "$H/projects/keyed"
for n in aaa-slow bbb ccc; do mkclone $n; done
printf -- '- aaa-slow - lab (added 2026-11-30)\n- bbb - lab (added 2026-11-30)\n- ccc - lab (added 2026-11-30)\n' > "$H/data/projects.md"
git -C "$H/projects/aaa-slow" remote set-url origin "ssh://lab.invalid/slow.git"
git -C "$H/projects/aaa-slow" config core.sshCommand "sleep 60 #"
echo "keys before: home=[$(key "$H")] aaa-slow=[$(key "$H/projects/aaa-slow")] bbb=[$(key "$H/projects/bbb")] ccc=[$(key "$H/projects/ccc")]"
echo "\$ timeout 6 bin/fm-fleet-sync.sh   (whole fleet; aaa-slow's fetch hangs 20s)"
start=$(date +%s); FM_HOME="$H" timeout 6 "$ROOT/bin/fm-fleet-sync.sh" 2>&1 | sed 's/^/  | /'; echo "  exit=${PIPESTATUS[0]} after $(( $(date +%s) - start ))s"
echo "keys after:  home=[$(key "$H")] aaa-slow=[$(key "$H/projects/aaa-slow")] bbb=[$(key "$H/projects/bbb")] ccc=[$(key "$H/projects/ccc")]"
rm -rf "$H/projects/aaa-slow"

echo; echo "=== S3 existing values are normalized; an already-false key is not rewritten ==="
c="$H/projects/bbb"
for v in true multi bare; do
  git -C "$c" config --local --unset-all maintenance.pack-refs.enabled
  case $v in
    true) git -C "$c" config --local maintenance.pack-refs.enabled true ;;
    multi) git -C "$c" config --local --add maintenance.pack-refs.enabled false; git -C "$c" config --local --add maintenance.pack-refs.enabled true ;;
    bare) printf '[maintenance "pack-refs"]\n\tenabled\n' >> "$c/.git/config" ;;
  esac
  echo "[$v] before: [$(key "$c")] effective=$(git -C "$c" config --type=bool maintenance.pack-refs.enabled)"
  sync bbb >/dev/null; echo "[$v] after:  [$(key "$c")] effective=$(git -C "$c" config --type=bool maintenance.pack-refs.enabled)"
done
before=$(stat -f '%m %i' "$c/.git/config"; shasum "$c/.git/config"); sleep 1; sync bbb >/dev/null
after=$(stat -f '%m %i' "$c/.git/config"; shasum "$c/.git/config")
[ "$before" = "$after" ] && echo "[already false] .git/config mtime/inode/bytes unchanged" || echo "[already false] REWRITTEN: $before -> $after"
echo "other maintenance keys switched off? maintenance.auto=[$(git -C "$c" config --get maintenance.auto)] gc.auto=[$(git -C "$c" config --get gc.auto)]"

echo; echo "=== S4 key write failure prints one warning and the sync continues ==="
c="$H/projects/ccc"; git -C "$c" config --local --unset-all maintenance.pack-refs.enabled
chmod a-w "$c/.git"
sync ccc
echo "(whole fleet)"; git -C "$H" config --local --unset-all maintenance.pack-refs.enabled; chmod a-w "$H/.git"
sync
chmod u+w "$c/.git" "$H/.git"
echo "warning lines relayed by bootstrap's filter:"; 
FM_HOME="$H" "$ROOT/bin/fm-fleet-sync.sh" >/dev/null 2>&1   # heal
