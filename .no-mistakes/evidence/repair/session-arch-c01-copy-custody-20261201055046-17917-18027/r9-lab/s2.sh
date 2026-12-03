set -u
. "$1/lab.sh"
trap 'lab_down; echo "lab removed"' EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
mkbrief a1; spawn a1 >/dev/null 2>&1; echo "a1 spawned rc=$?"
S=$(ls "$TREEHOUSE_ROOT"/.treehouse/*/treehouse-state.json); cp "$S" "$FM_HOME/good.json"
echo "good state:"; poolstate
try() { # label
  mkbrief a2; spawn a2 > /tmp/r9-a2.log 2>&1; rc=$?
  echo "[$1] spawn a2 rc=$rc; $(grep -v '^notice\|^fm-gate' /tmp/r9-a2.log | tail -2 | cut -c1-260)"
  echo "   a2 meta: $([ -e $FM_HOME/state/a2.meta ] && echo present || echo absent); slots in pool dir: $(ls $(dirname $S) | grep -c '^[0-9]')"
  rm -f "$FM_HOME/state/a2.meta"
}
echo "## adversarial 1: wrong field type (lease_holder=123 on row 0)"
jq '.worktrees[0].lease_holder=123' "$FM_HOME/good.json" > "$S"; try wrong-type; cp "$FM_HOME/good.json" "$S"
echo "## adversarial 2: cut-off JSON"
head -c 40 "$FM_HOME/good.json" > "$S"; try truncated; cp "$FM_HOME/good.json" "$S"
echo "## adversarial 3: state file replaced by a symlink"
mv "$S" "$S.real"; ln -s "$S.real" "$S"; try symlink; [ -L "$S" ] && echo "   symlink still a symlink (untouched)"; rm "$S"; mv "$S.real" "$S"
echo "## control: restored state still spawns"
mkbrief a2; spawn a2 > /tmp/r9-a2.log 2>&1; echo "spawn a2 rc=$?"; poolstate
