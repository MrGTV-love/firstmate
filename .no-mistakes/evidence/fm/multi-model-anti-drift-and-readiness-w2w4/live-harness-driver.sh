#!/bin/bash
# live-harness-driver.sh <labdir> <pi|omp|opencode> <case> [ENV=VAL...]
# Runs the real harness TUI in a fresh disposable primary home on the private
# fm-lab tmux socket, against a local mock model endpoint, then records state.
L=$1; h=$2; n=$3; shift 3
. "$L/labenv"
SOCKDIR=$TMUX_TMPDIR
d=$("$L/mk.sh" "$n"); H=$L/home-$n; PORT=$((18000 + RANDOM % 2000)); LOG=$L/$n.requests; : > "$LOG"
python3 "$L/${MOCKPY:-mock.py}" "$PORT" "$LOG" & MOCK=$!
mkdir -p "$H/agent"
case $h in
  pi)
    printf '{"providers":{"mock":{"baseUrl":"http://127.0.0.1:%s/v1","api":"openai-completions","apiKey":"x","models":[{"id":"mock-model"}]}}}\n' "$PORT" > "$H/agent/models.json"
    CMD="pi --approve --offline --model mock/mock-model 'Reply OK'" ;;
  omp)
    printf 'providers:\n  mock:\n    baseUrl: http://127.0.0.1:%s/v1\n    api: openai-completions\n    apiKey: x\n    models:\n      - id: mock-model\n        name: mock-model\n' "$PORT" > "$H/agent/models.yml"
    printf 'setupVersion: 99\n' > "$H/agent/config.yml"
    CMD="omp --model mock/mock-model --no-title --auto-approve 'Reply OK'" ;;
  opencode)
    printf '{"provider":{"mock":{"npm":"@ai-sdk/openai-compatible","name":"mock","options":{"baseURL":"http://127.0.0.1:%s/v1","apiKey":"x"},"models":{"mock-model":{"name":"mock-model"}}}},"model":"mock/mock-model","autoupdate":false}\n' "$PORT" > "$d/opencode.json"
    CMD="$L/oc/node_modules/.bin/opencode --prompt 'Reply OK'" ;;
esac
RUNPATH=$HOME/.npm-global/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
env -i HOME="$H" PATH="$RUNPATH" TMUX_TMPDIR="$SOCKDIR" TERM=xterm-256color \
  tmux -L fm-lab new-session -d -s primary -x 160 -y 50 -c "$d" \
  "env -i HOME=$H USER=$USER TERM=xterm-256color SHELL=/bin/bash LANG=en_US.UTF-8 TMPDIR=$TMPDIR PATH=$RUNPATH PI_CODING_AGENT_DIR=$H/agent FM_HOME=$d $* $CMD; echo EXITED; sleep 600"
sleep "${WAIT:-60}"
TMUX_TMPDIR="$SOCKDIR" tmux -L fm-lab capture-pane -p -t primary > "$L/$n.pane"
ps -Ao pid,ppid,command | grep -F "$d/bin/fm-watch" | grep -v grep | cut -c1-200 > "$L/$n.procs"
ls -A "$d/state" > "$L/$n.state"
echo "== $h $n [$*]"
echo "model requests=$(wc -l < "$LOG" | tr -d ' ') requests containing a Firstmate digest=$(grep -c 'SESSION START - ' "$LOG")"
echo "state/ ($(wc -l < "$L/$n.state" | tr -d ' ') entries): $(grep -E 'lock|extension|loaded|live-model|session-start-complete|watch|beat|lab-task|pi-|omp|opencode|branch' "$L/$n.state" | tr '\n' ' ')"
echo "watcher processes: $(wc -l < "$L/$n.procs" | tr -d ' ')"
sed 's/^/  /' "$L/$n.procs"
echo "pane (tail):"; grep -v '^[[:space:]]*$' "$L/$n.pane" | tail -14 | cut -c1-150
TMUX_TMPDIR="$SOCKDIR" tmux -L fm-lab kill-server
env -i HOME="$HOME" PATH=/opt/homebrew/bin:/usr/bin:/bin FM_HOME="$d" python3 "$d/bin/fm-github-accounting.py" stop >/dev/null 2>&1
kill $MOCK
