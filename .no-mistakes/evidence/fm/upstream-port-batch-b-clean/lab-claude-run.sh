#!/bin/bash
# usage: claude-run.sh <lab> <worktree> <tree: base|target> <mode: worker|home>
L=$1; W=$2; T=$3; M=$4; C=/Users/charlesabrooker/.local/share/claude/versions/2.1.336
D=$L/run-$T-$M; MATE=$D/mate; P=$D/parent-state; mkdir -p $MATE $P $D/home/.claude
if [ $T = base ]; then cp -R $L/base/. $MATE/; else git -C $W archive HEAD | tar -x -C $MATE; fi
git -C $MATE init -q; git -C $MATE add -A >/dev/null 2>&1; git -C $MATE -c user.name=lab -c user.email=lab@example.invalid commit -qm lab --no-verify
mkdir -p $MATE/state $MATE/data $MATE/config $MATE/projects
printf 'mate-1\n' > $MATE/.fm-secondmate-home
GEN=$(bash $MATE/bin/fm-busy-event.sh arm $P mate-1)
printf 'writer=%s\nstate=%s\nid=mate-1\ngen=%s\n' $MATE/bin/fm-busy-event.sh $P $GEN > $MATE/.fm-busy-stop
cp $P/mate-1.busy $D/parent-before 2>/dev/null || cat $P/mate-1.* > $D/parent-before
python3 -I $L/mock.py $D/api.jsonl $D/port & MP=$!
for i in $(seq 50); do [ -s $D/port ] && break; sleep 0.1; done
TASK=; [ $M = worker ] && TASK="FM_TASK_ID=worker-1"
cat > $D/launch.sh <<LAUNCH
#!/bin/bash
cd $MATE
env -i PATH=/opt/homebrew/bin:/usr/bin:/bin HOME=$D/home CLAUDE_CONFIG_DIR=$D/home/.claude TERM=xterm-256color SHELL=/bin/bash \
  ANTHROPIC_BASE_URL=http://127.0.0.1:$(cat $D/port) ANTHROPIC_API_KEY=lab-fake-key CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  FM_HOME=$MATE $TASK \
  perl -e 'alarm 90; exec @ARGV' $C -p "Arm the watcher." --dangerously-skip-permissions --output-format stream-json --verbose --include-hook-events > $D/claude.jsonl 2> $D/claude.err
echo \$? > $D/rc
LAUNCH
tmux -S $L/sock/c -f /dev/null new-session -d -s primary -x 160 -y 50 "/bin/bash $D/launch.sh"
for i in $(seq 200); do [ -s $D/rc ] && break; sleep 0.5; done
sleep 2
tmux -S $L/sock/c kill-server 2>/dev/null
kill $MP; wait $MP 2>/dev/null
cat $P/mate-1.busy > $D/parent-after 2>/dev/null || cat $P/mate-1.* > $D/parent-after
echo "== [$T] $M: rc=$(cat $D/rc 2>/dev/null)"; echo "-- parent files:"; ls -a $P
echo "-- parent busy record before:"; cat $D/parent-before; echo "-- after:"; cat $D/parent-after
