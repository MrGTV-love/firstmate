set -u -o pipefail
. "$1/lab.sh"
PIH=/tmp/r9-pihome; PISOCK=r9pi
cleanup() { tmux -L $PISOCK kill-server 2>/dev/null; lab_down; echo "lab removed"; }
trap cleanup EXIT
echo "## HEAD $(git -C "$ROOT" rev-parse --short HEAD)"
mkdir -p $PIH
env -u TMUX HOME=$PIH tmux -L $PISOCK new-session -d -x 160 -y 40 -s p -c "$PWD" "pi"; sleep 6
PIPID=$(tmux -L $PISOCK list-panes -F '#{pane_pid}'); echo "real pi harness pid=$PIPID comm=$(ps -o comm= -p $PIPID)"
mkbrief o1; spawn o1 >/dev/null 2>&1
W=$(metaget o1 worktree); tmux kill-window -t firstmate:fm-o1; rm "$FM_HOME/state/o1.meta"
echo $PIPID > "$FM_HOME/state/.lock"
echo "## orphan (lease with no record) classification"; custody classify-pool --home "$FM_HOME" | cut -c1-230
echo "## pool wake: two reap passes queue one orphan wake"
for n in 1 2; do "$ROOT/bin/fm-idle-session-reap.sh" reap > /tmp/r9-reap$n.log 2>&1; echo "pass $n rc=$? orphan wake lines in queue: $(cat "$FM_HOME"/state/.wake-queue* 2>/dev/null | grep -ci orphan)"; done
ret() { custody return-orphan-slot --home "$FM_HOME" --slot "$W" --approved-id "$1" 2>&1 | head -3 | cut -c1-300; echo "rc=${PIPESTATUS[0]}"; }
echo "## ADVERSARIAL: unrelated shell (not a descendant of the live lock-owning harness) tries the return"
ret 1; echo "pool: $(poolstate | tr '\n' ' ')"
echo "## ADVERSARIAL: wrong approved id from the real harness session"
piexec() { # label cmd...  -> run inside the real pi process via its ! bash mode
  local out=$FM_HOME/pi-out.txt; rm -f $out
  printf '#!/usr/bin/env bash\nexport FM_HOME=%q FM_BACKEND=tmux TREEHOUSE_ROOT=%q\n%s\n' "$FM_HOME" "$TREEHOUSE_ROOT" "$1" > $FM_HOME/pi-cmd.sh
  tmux -L $PISOCK send-keys -t p Escape; sleep 0.5
  tmux -L $PISOCK send-keys -t p -l "!bash $FM_HOME/pi-cmd.sh > $out 2>&1; echo \"rc=\$?\" >> $out"; sleep 0.5; tmux -L $PISOCK send-keys -t p Enter
  for i in $(seq 1 30); do grep -q '^rc=' $out 2>/dev/null && break; sleep 1; done; cut -c1-300 $out 2>/dev/null || { echo "(no output)"; tmux -L $PISOCK capture-pane -p -t p | tail -8; }
}
piexec "python3 $ROOT/bin/fm_copy_custody.py return-orphan-slot --home $FM_HOME --slot $W --approved-id 99 | head -3"
echo "pool: $(poolstate | tr '\n' ' ')"
echo "## ADVERSARIAL: dirty orphan from the real harness session"
echo x >> "$W/README.md"
piexec "python3 $ROOT/bin/fm_copy_custody.py return-orphan-slot --home $FM_HOME --slot $W --approved-id 1 2>&1 | head -3"
git -C "$W" checkout -q README.md
echo "## exact approved id (slot name), clean, from the lock-owning harness session"
piexec "python3 $ROOT/bin/fm_copy_custody.py return-orphan-slot --home $FM_HOME --slot $W --approved-id 1 2>&1 | head -3"
echo "pool: $(poolstate | tr '\n' ' ')"
