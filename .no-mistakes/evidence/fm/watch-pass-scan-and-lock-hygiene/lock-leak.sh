#!/usr/bin/env bash
# usage: lock-leak.sh <code-tree> <label>: drive the real bin/fm-wake-lib.sh locks in a disposable state dir
TREE=$1 L=$2
D=$(mktemp -d "${TMPDIR:-/tmp}/fm-lock.XXXXXX"); trap 'rm -rf "$D"' EXIT
export FM_HOME=$D FM_STATE_OVERRIDE=$D/state; mkdir -p "$D/state"; S=$D/state
echo "== [$L] 12 workers x 40 acquire/release attempts on one lock"
for w in $(seq 12); do
  bash -c '. "$1/bin/fm-wake-lib.sh"; n=0; for i in $(seq 40); do if fm_lock_try_create "$2"; then n=$((n+1)); fm_lock_release "$2"; fi; done; echo $n >> "$3"' _ "$TREE" "$S/.contend.lock" "$D/wins" &
done; wait
echo "successful holds: $(awk '{s+=$1}END{print s}' "$D/wins")"
echo "leftover owner dirs: $(find "$S" -maxdepth 1 -name '*.owner.*' | wc -l | tr -d ' ')  lock path still present: $([ -e "$S/.contend.lock" ] || [ -L "$S/.contend.lock" ] && echo yes || echo no)"
echo "== [$L] contender passes the existence check, then a holder wins before the contender's ln runs"
mkdir "$D/shim"
cat > "$D/shim/ln" <<'SH'
#!/bin/sh
# pause the contender's real ln until the holder owns the lock
: > "$GATE/contender-ready"; while [ ! -e "$GATE/holder-ready" ]; do sleep 0.05; done
/bin/ln "$@"; rc=$?
# hold here so the filesystem can be inspected before the contender cleans up
: > "$GATE/linked"; while [ ! -e "$GATE/inspected" ]; do sleep 0.05; done
exit $rc
SH
chmod +x "$D/shim/ln"
GATE=$D PATH="$D/shim:$PATH" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_create "$2"; echo "contender result rc=$?" ' _ "$TREE" "$S/.held.lock" &
c=$!
while [ ! -e "$D/contender-ready" ]; do sleep 0.05; done
GATE=$D bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_create "$2" || exit 9; owner=$(readlink "$2"); : > "$3/holder-ready"
  while [ ! -e "$3/linked" ]; do sleep 0.05; done
  echo "right after contender ln - links inside holder dir: $(find "$owner" -mindepth 1 -name "*.owner.*" | wc -l | tr -d " ")"; : > "$3/inspected"
  while [ ! -e "$3/contender-done" ]; do sleep 0.05; done
  echo "after contender returned - links inside holder dir: $(find "$owner" -mindepth 1 -name "*.owner.*" | wc -l | tr -d " ")"
  fm_lock_release "$2"; echo "holder owner dir survives release: $([ -d "$owner" ] && echo yes || echo no)"' _ "$TREE" "$S/.held.lock" "$D" &
h=$!
wait $c; : > "$D/contender-done"; wait $h
echo "leftover owner dirs: $(find "$S" -maxdepth 1 -name ".held.lock.owner.*" | wc -l | tr -d " ")"
echo "== [$L] release of an owner dir already polluted with nested contender symlinks"
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_create "$2" || exit 9
  owner=$(readlink "$2"); ln -s /nonexistent "$owner/x.owner.1"; ln -s /nonexistent "$owner/.y.owner.2"
  fm_lock_release "$2"; echo "owner dir survives: $([ -d "$owner" ] && echo yes || echo no)"' _ "$TREE" "$S/.polluted.lock"
echo "== [$L] legacy plain-directory lock containing a stray link (remove_path and release)"
bash -c '. "$1/bin/fm-wake-lib.sh"
  mkdir "$2"; echo 999999 > "$2/pid"; ln -s /nonexistent "$2/a.owner.1"; fm_lock_remove_path "$2"; echo "remove_path rc=$?, dir survives: $([ -d "$2" ] && echo yes || echo no)"
  mkdir "$3"; fm_current_pid me; echo $me > "$3/pid"; ln -s /nonexistent "$3/b.owner.1"; fm_lock_release "$3"; echo "release: dir survives: $([ -d "$3" ] && echo yes || echo no)"' _ "$TREE" "$S/.legacy1.lock" "$S/.legacy2.lock"
echo "== [$L] adversarial: real files / foreign symlinks / symlink targets are not deleted"
bash -c '. "$1/bin/fm-wake-lib.sh"
  mkdir "$2" "$4"; echo keep > "$4/keep"; echo 999999 > "$2/pid"; echo real > "$2/data.owner.file"; ln -s "$4" "$2/t.owner.1"; ln -s "$4/keep" "$2/other-link"
  fm_lock_remove_path "$2"; echo "rc=$? real file kept: $([ -f "$2/data.owner.file" ] && echo yes || echo no); non-owner link kept: $([ -L "$2/other-link" ] && echo yes || echo no); symlink target kept: $([ -f "$4/keep" ] && echo yes || echo no)"
  ln -s "$4" "$3"; ln -s /nonexistent "$4/z.owner.1"; fm_lock_clean_stray_owner_links "$3" 2>/dev/null; echo "symlinked dir not traversed: $([ -L "$4/z.owner.1" ] && echo yes || echo no)"' _ "$TREE" "$S/.adv.lock" "$S/.symdir" "$D/outside"
