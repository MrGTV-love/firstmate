set -u
. "$1/reenter.sh"; FB=$FM_HOME/fakeps; echo $$ > $FM_HOME/fake/primary-pid; echo $$ > $FM_HOME/state/.lock
mkbrief q1; "$ROOT/bin/fm-spawn.sh" q1 "$PROJ" --mode local-only --yolo off --harness 'sleep 900; true' 2>&1 | tail -1
W=$(metaget q1 worktree); N="$W/.claude/worktrees/q1-nested"
git -C "$W" worktree add -q -b fm/q1-v2 "$N" HEAD
( cd "$N" && echo q > q.txt && git add q.txt && git commit -qm "q1 nested work" )
echo "## reassociate q1 into its own nested copy"
( PATH=$FB:$PATH "$ROOT/bin/fm-control.sh" q1 reassociate --worktree "$N" --note "work moved to nested copy" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}" )
printf 'unique-ignored-payload\n' > "$N/keep.secret"
echo "ignored file sha256=$(shasum -a 256 "$N/keep.secret" | cut -d' ' -f1)"
"$ROOT/bin/fm-merge-local.sh" q1 2>&1 | grep -v '^●' | grep -i "merged\|error\|refus"
echo "## teardown q1: landed own nested copy holds an ignored file"
"$ROOT/bin/fm-teardown.sh" q1 > /tmp/r5-td7.log 2>&1; echo "teardown rc=$?"; grep -v '^●' /tmp/r5-td7.log | grep -i "preserv\|removed\|REFUSED\|remedy\|complete" | cut -c1-500
echo "nested copy present? $(ls -d "$N" 2>/dev/null || echo removed)"
find "$FM_HOME/data/q1" -name keep.secret | while read -r f; do echo "preserved: $f"; echo "preserved sha256=$(shasum -a 256 "$f" | cut -d' ' -f1)"; done
echo "pool: $(poolstate | tr '\n' ' ')"
