#!/usr/bin/env bash
# Live check: real host lsof (C locale), real git worktree copies, real
# processes, real bin/fm-copy-sweep.sh --apply in a throwaway world.
# Usage: live-copy-sweep-ctrl-chars.sh <worktree> [sweep-bin]
set -u
WT=$1
export FM_COPY_SWEEP_BIN=${2:-$WT/bin/fm-copy-sweep.sh}
. "$WT/tests/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-copy-sweep-live)
SWEEP=$FM_COPY_SWEEP_BIN
ORIGINAL_PATH=$PATH
REAL_GIT=$(command -v git)
REAL_RM=$(command -v rm)
GIB=1048576
fm_git_identity
. "$WT/tests/fm-copy-sweep-helpers.sh"
echo "sweep under test: $SWEEP"

real_lsof_fakebin() {
  mkdir -p "$W/fakebin-real-lsof"
  cp "$FAKEBIN/uptime" "$FAKEBIN/nice" "$FAKEBIN/du" "$FAKEBIN/git" "$FAKEBIN/rm" "$W/fakebin-real-lsof/"
}
class_of() { printf '%s\n' "$OUT" | while IFS=$'\t' read -r class _ path _; do [ "$path" != "$1" ] || printf '%s\n' "$class"; done; }

# Case A: a decoy process whose cwd name holds a newline + tab and ends with
# the copy path, started before a genuine holder inside the copy.
make_world live-decoy
add_copy busy
copy=$(copy_path busy)
decoy="$W/decoy"$'\n\t'"$copy"
mkdir -p "$decoy"
(cd "$decoy" && exec sleep 60) & dpid=$!
(cd "$copy" && exec sleep 60) & hpid=$!
sleep 1
real_lsof_fakebin
LC_ALL=C LANG=C FAKEBIN="$W/fakebin-real-lsof" run_sweep --apply
kill "$dpid" "$hpid" 2>/dev/null; wait 2>/dev/null
echo "== Case A (decoy pid $dpid with newline+tab cwd, holder pid $hpid) rc=$RC"
printf "%s\n" "$OUT" | cat -A 2>/dev/null || printf "%s\n" "$OUT" | cat -vt
echo "class=$(class_of "$copy") copy_present=$([ -d "$copy" ] && echo yes || echo no)"

# Case B (context only, not proof of the fix): the copy's own name holds a tab;
# the report row breaks at the tab in both old and new scripts (old behavior).
make_world live-tab
add_copy busy
copy="$SLOT/.claude/worktrees/busy"$'\t'"copy"
git -C "$SLOT" worktree move "$(copy_path busy)" "$copy"
mkdir -p "$copy/sub"
(cd "$copy/sub" && exec sleep 60) & hpid=$!
sleep 1
real_lsof_fakebin
LC_ALL=C LANG=C FAKEBIN="$W/fakebin-real-lsof" run_sweep --apply
kill "$hpid" 2>/dev/null; wait 2>/dev/null
echo "== Case B (copy name with a tab, holder pid $hpid in copy/sub) rc=$RC"
printf "%s\n" "$OUT" | cat -A 2>/dev/null || printf "%s\n" "$OUT" | cat -vt
echo "class=$(class_of "$copy") copy_present=$([ -d "$copy" ] && echo yes || echo no)"
