set -u
. "$1/reenter.sh"
echo $$ > "$FM_HOME/state/.lock"
mkbrief o1; "$ROOT/bin/fm-spawn.sh" o1 "$PROJ" --mode local-only --yolo off --harness 'sleep 900; true' 2>&1 | tail -1
W=$(metaget o1 worktree); tmux kill-window -t firstmate:fm-o1; rm "$FM_HOME/state/o1.meta"
echo "## orphan: lease without a record"; custody classify-pool --home "$FM_HOME" | cut -c1-260
ret() { custody return-orphan-slot --home "$FM_HOME" --slot "$W" --approved-id "$1" 2>&1 | head -4; echo "rc=${PIPESTATUS[0]}"; }
echo "## pool wake: two reap passes queue one orphan wake"
for n in 1 2; do "$ROOT/bin/fm-idle-session-reap.sh" reap > /tmp/r5-reap$n.log 2>&1; echo "pass $n rc=$? queued o1/orphan wake lines: $(cat "$FM_HOME"/state/.wake-queue* 2>/dev/null | grep -ci orphan)"; done
cat "$FM_HOME"/state/.wake-queue* 2>/dev/null | grep -i orphan | cut -c1-260
echo "## wrong approved id"; ret wrong-id
echo "## dirty orphan"; echo x >> "$W/README.md"; ret o1; git -C "$W" checkout -q README.md
echo "## as a worker (FM_TASK_ID set)"; FM_TASK_ID=zz custody return-orphan-slot --home "$FM_HOME" --slot "$W" --approved-id o1 2>&1 | head -2
echo "pool: $(poolstate | tr '\n' ' ')"
echo "## exact id, clean"; ret o1; echo "pool: $(poolstate | tr '\n' ' ')"
