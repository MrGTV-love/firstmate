set -u
. "$1/lab.sh"
trap 'lab_down; echo "lab removed"' EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
mkbrief p1; "$ROOT/bin/fm-spawn.sh" p1 "$PROJ" --mode local-only --yolo off --harness 'sleep 900; true' 2>&1 | tail -1
W=$(metaget p1 worktree); N="$W/.claude/worktrees/side"
( cd "$W" && { git checkout -q fm/p1 2>/dev/null || git checkout -qb fm/p1; } && echo p > p.txt && git add p.txt && git commit -qm "p1 work" )
"$ROOT/bin/fm-merge-local.sh" p1 2>&1 | grep merged
git -C "$W" worktree add -q --detach "$N" HEAD
printf 'unique-ignored-payload\n' > "$N/keep.secret"
SUM=$(shasum -a 256 "$N/keep.secret" | cut -d' ' -f1); echo "ignored file sha256=$SUM"
echo "## sweep-nested report and check (must not remove anything)"
custody sweep-nested --home "$FM_HOME" --mode report 2>&1 | head -30; ls "$N/keep.secret"
echo "## teardown p1 with a landed own nested copy holding an ignored file"
"$ROOT/bin/fm-teardown.sh" p1 > /tmp/r9-td6.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r9-td6.log | grep -i "preserv\|removed\|REFUSED\|remedy\|complete"
echo "nested copy present? $(ls -d "$N" 2>/dev/null || echo removed)"
find "$FM_HOME/data/p1" -name keep.secret | while read -r f; do echo "preserved: $f"; echo "preserved sha256=$(shasum -a 256 "$f" | cut -d' ' -f1)"; done
echo "pool: $(poolstate | tr '\n' ' ')"
