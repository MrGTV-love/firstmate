#!/usr/bin/env bash
# Live lab: drive the real bin/fm-fleet-sync.sh against a disposable FM_HOME.
set -u
ROOT=$1
H=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleetlab.XXXXXX")
H=$(cd "$H" && pwd -P)
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@x GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@x
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
say() { printf '\n### %s\n' "$*"; }
# home repo
git init -q "$H"; git -C "$H" symbolic-ref HEAD refs/heads/main
mkdir -p "$H/data" "$H/projects" "$H/remotes"
cat > "$H/data/projects.md" <<'R'
- alpha [direct-PR] - default fm/ prefix (added 2026-11-30)
- beta [direct-PR branch=fix/] - registered fix/ prefix (added 2026-11-30)
- gamma [local-only] - local only, no remote (added 2026-11-30)
R
printf 'projects/\n' > "$H/.gitignore"; git -C "$H" add -A; git -C "$H" commit -qm home
mk() { # name
  local n=$1 w="$H/work-$1" r="$H/remotes/$1.git"
  git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main
  echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" commit -qm c0
  git clone -q --bare "$w" "$r"; git -C "$w" remote add origin "file://$r"; git -C "$w" push -q -u origin main
  git clone -q "file://$r" "$H/projects/$n"
}
mk alpha; mk beta
git init -q "$H/projects/gamma"; git -C "$H/projects/gamma" symbolic-ref HEAD refs/heads/main
echo x > "$H/projects/gamma/f"; git -C "$H/projects/gamma" add f; git -C "$H/projects/gamma" commit -qm g
# alpha: one ship branch fm/t1 whose upstream is gone (PR merged)
git -C "$H/projects/alpha" switch -q -c fm/t1; echo a > "$H/projects/alpha/a"; git -C "$H/projects/alpha" add a; git -C "$H/projects/alpha" commit -qm a
git -C "$H/projects/alpha" push -q -u origin fm/t1; git -C "$H/projects/alpha" switch -q main
git -C "$H/remotes/alpha.git" branch -D fm/t1 >/dev/null
# beta: ship branch fm/t9 spawned under default prefix although registry says fix/, upstream gone
git -C "$H/projects/beta" switch -q -c fm/t9; echo b > "$H/projects/beta/b"; git -C "$H/projects/beta" add b; git -C "$H/projects/beta" commit -qm b
git -C "$H/projects/beta" push -q -u origin fm/t9; git -C "$H/projects/beta" switch -q main
git -C "$H/remotes/beta.git" branch -D fm/t9 >/dev/null
# adversarial pre-existing key values
printf '[maintenance "pack-refs"]\n\tenabled\n' >> "$H/projects/alpha/.git/config"   # bare boolean = true
git -C "$H/projects/beta" config --add maintenance.pack-refs.enabled true
git -C "$H/projects/beta" config --add maintenance.pack-refs.enabled false            # two values
say "BEFORE sync: maintenance.pack-refs.enabled per repo (--local --get-all)"
for d in "$H" "$H/projects/alpha" "$H/projects/beta" "$H/projects/gamma"; do
  printf '%-10s %s\n' "${d#$H}" "$(git -C "$d" config --local --get-all --type=bool maintenance.pack-refs.enabled 2>/dev/null | tr '\n' ',' || true)"
done
say "BEFORE sync: ref folders"
for p in alpha beta; do printf '%s: ' $p; (cd "$H/projects/$p/.git" && find refs/heads logs/refs/heads -mindepth 1 -type d | sort | tr '\n' ' '); echo; done
say "RUN whole-fleet: FM_HOME=<lab> bin/fm-fleet-sync.sh  (CDPATH exported to a bogus dir)"
( cd "$H" && CDPATH=/nonexistent:/tmp FM_HOME="$H" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-fleet-sync.sh" 2>&1 ); echo "exit=$?"
say "AFTER sync: maintenance.pack-refs.enabled per repo (raw --local --get-all)"
for d in "$H" "$H/projects/alpha" "$H/projects/beta" "$H/projects/gamma"; do
  printf '%-16s [%s]\n' "${d#$H}" "$(git -C "$d" config --local --get-all maintenance.pack-refs.enabled 2>&1 | tr '\n' ',')"
done
say "AFTER sync: ref folders (pruned branches gone, folders restored)"
for p in alpha beta; do printf '%s branches: %s\n' $p "$(git -C "$H/projects/$p" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' ')"; printf '%s dirs: ' $p; (cd "$H/projects/$p/.git" && find refs/heads logs/refs/heads -mindepth 1 -type d | sort | tr '\n' ' '); echo; done
echo "$H" > /tmp/fmlab-scripts/lastlab
