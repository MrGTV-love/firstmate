#!/bin/bash
# usage: fleet.sh <code-tree> <label>  - real fm-watch.sh against a disposable lab home + private tmux server
tree=$1 label=$2; W=/Users/charlesabrooker/tmp/fm-val.rEnaan; T=/Users/charlesabrooker/.no-mistakes/worktrees/e2f2c2589455/01M8X7ERS2SNYA4K1CWZ3FK2D3
unset TMUX TMUX_PANE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
eval "$($T/bin/fm-lab-home.sh env 2>/dev/null)"
cleanup() { tmux kill-server 2>/dev/null; $T/bin/fm-lab-home.sh teardown "$FM_HOME" && rm -rf "$FM_HOME"; }
trap cleanup EXIT
S=$FM_HOME/state; R=$W/run-$label; rm -rf $R; mkdir -p $R/shim; : > $R/exec.log
printf "## In flight\n\n## Queued\n\n## Done\n" > $FM_HOME/data/backlog.md
for t in grep cut; do real=$(command -v $t); printf '#!/bin/bash\ncase "$*" in *.meta*|"-d= -f2-"|"^kind="*|"^backend="*|"^harness="*) echo "%s $*" >> %s/exec.log;; esac\nexec %s "$@"\n' $t $R $real > $R/shim/$t; done
rt=$(command -v tmux); printf '#!/bin/bash\necho "$*" >> %s/tmux.log\nexec %s "$@"\n' $R $rt > $R/shim/tmux; chmod +x $R/shim/*
tmux new-session -d -s lab -n base 'sleep 600'
win() { tmux new-window -d -t lab: -n "$1" "printf 'idle pane $1\n'; sleep 600"; }
meta() { printf 'window=lab:fm-%s\nkind=%s\nbackend=tmux\nharness=claude\n' "$1" "$2" > $S/$1.meta; }
for i in $(seq -w 1 5); do win fm-w$i; meta w$i ship; echo "paused: waiting on external release" > $S/w$i.status; done
win fm-mate; meta mate secondmate; echo "done: mate finished a thing" > $S/mate.status
export FM_OPEN_LOOPS_BIN=/usr/bin/true FM_MEMORY_GUARD_BIN=/usr/bin/true FM_POLL=1 FM_SIGNAL_GRACE=1 FM_HEARTBEAT=100000 FM_CHECK_INTERVAL=100000 FM_STALE_ESCALATE_SECS=100000
watch() { # <seconds>: run one watcher cycle in the background, bounded; prints its wake output
  PATH=$R/shim:$PATH /bin/bash $tree/bin/fm-watch.sh > $R/out 2>$R/err & wp=$!
  i=0; while kill -0 $wp 2>/dev/null && [ $i -lt $(($1*5)) ]; do sleep 0.2; i=$((i+1)); done
  if kill -0 $wp 2>/dev/null; then kill $!; wait $wp 2>/dev/null; echo "(no wake within ${1}s)"; else wait $wp; echo "(watcher exited rc=$?)"; fi
  cat $R/out | sed "s|$S/||g; s|$FM_HOME|<lab>|g"; grep -v '^$' $R/err | head -5
  if [ -s $R/out ]; then
    /bin/bash $T/bin/fm-wake-drain.sh > $R/drain 2>&1
    ack=$(grep -o 'fm-wake-drain.sh --ack[^`"]*' $R/drain | head -1)
    [ -z "$ack" ] || /bin/bash $T/bin/${ack} > $R/ack 2>&1 || { echo "ack failed:"; head -5 $R/ack; }
  fi
}
settle() { for n in $(seq 1 30); do watch 30 > $R/pre; sed 's/^/  settle: /' $R/pre | cut -c1-200; grep -q '^(no wake' $R/pre && return 0; done; echo "did not settle"; }
echo "== $label: arm until the pre-existing fleet is quiet"
settle
echo "== $label: quiet fleet (5 paused ships + 1 idle secondmate with a done: status)"
watch 10 >/dev/null   # consume the recovery wake that follows a stopped cycle
: > $R/exec.log; : > $R/tmux.log; watch 30
polls=$(grep -c 'capture-pane.*fm-w1' $R/tmux.log); n=$(wc -l < $R/exec.log | tr -d ' ')
echo "polls capturing w1=$polls ; grep/cut execs over metadata=$n"
sed 's/ .*\/state\// state\//' $R/exec.log | awk '{print $1}' | sort | uniq -c
echo "secondmate pane captured $(grep -c 'capture-pane.*fm-mate' $R/tmux.log) times"
echo "== $label: while ONE watcher is sleeping between polls, flip the mate record to kind=ship"
watch 10 >/dev/null
: > $R/tmux.log
( sleep 12; echo "flipped at $(date +%T)" > $R/flip; meta mate ship ) &
f=$!; echo "armed at $(date +%T)"; watch 60 > $R/fl; echo "ended at $(date +%T)"; cut -c1-200 $R/fl; wait $f; cat $R/flip
echo "secondmate pane captures in that watcher: $(grep -c 'capture-pane.*fm-mate' $R/tmux.log)"
echo "== $label: new terminal-status ship appears (lexically first) with a stale idle pane"
win fm-aaa; meta aaa ship; echo "done: PR https://example.invalid/pr/1 checks green" > $S/aaa.status
for n in 1 2 3 4 5 6; do watch 40 > $R/pre; cut -c1-200 $R/pre; grep -q '^stale: lab:fm-aaa' $R/pre && break; done
echo "leftover lock owner entries in state: $(find $S -name '*.owner.*' | wc -l | tr -d ' ')"
find $S -name '*.owner.*' | sed "s|$S/||"
echo "window cache files written into state: $(ls -A $S | grep -ci cache)"
