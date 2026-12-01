#!/usr/bin/env bash
# Live driver: runs the real Claude hook entrypoints (candidate HEAD vs base
# 609f30817) against disposable FM homes, under a claude-named ancestor, with
# DSH_PROFILE=web, a real Seatbelt sandbox (sandbox-exec) that denies exec of
# /bin/ps, and a 0.40s python3
# startup delay that stands in for high CPU load. Usage: live-drive.sh <repo>
set -u
REPO=$1
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-drive.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
PY_REAL=/usr/bin/python3; [ -x /opt/homebrew/bin/python3 ] && PY_REAL=/opt/homebrew/bin/python3
TAG=$(printf 'cap%s' tain)

mkdir -p "$WORK/fakebin" "$WORK/shim"
ln -s /bin/bash "$WORK/fakebin/claude"
CLAUDE="$WORK/fakebin/claude"
REAL_PS=$(command -v ps)
cat > "$WORK/shim/python3" <<SH
#!/usr/bin/env bash
case "\$*" in
  *fm-proc-chain.py*) printf 'py-chain\n' >> "\$FM_LOG"
    # S8 attack only: on walk 2, let the ancestor exec into dsh before reading.
    if [ -n "\${FM_S8_SYNC:-}" ] && [ "\$(grep -c '^py-chain\$' "\$FM_LOG")" -eq 2 ]; then
      : > "\$FM_S8_SYNC/walk2.start"; i=0
      while [ ! -s "\$FM_S8_SYNC/dsh.ready" ] && [ \$i -lt 300 ]; do sleep 0.01; i=\$((i+1)); done
    fi ;;
  *) printf 'py-other\n' >> "\$FM_LOG" ;;
esac
sleep "\${FM_PY_DELAY:-0.40}"
exec "$PY_REAL" "\$@"
SH
chmod +x "$WORK/shim/python3"
SB='(version 1)(allow default)(deny process-exec (literal "/bin/ps"))'

# Two bin trees: candidate (this worktree) and base commit.
mkdir -p "$WORK/bin-base"
git -C "$REPO" archive 609f3081783d992acd0938cff8631a6e873cf885 bin | tar -x -C "$WORK/bin-base"
BIN_BASE="$WORK/bin-base/bin"; BIN_CAND="$REPO/bin"

mkhome() {  # <name> <bin-dir> [nolib]
  local h="$WORK/$1" e
  mkdir -p "$h/state" "$h/config" "$h/bin"; git -C "$h" init -q; : > "$h/AGENTS.md"
  : > "$h/config/supervision-host"
  for e in "$2"/*; do ln -s "$e" "$h/bin/${e##*/}"; done
  [ "${3:-}" = nolib ] && rm -f "$h/bin/fm-claude-fast-lock-lib.sh"
  printf '%s\n' "$h"
}

deadline() {  # <secs> <cmd...>  -> exit 124 on timeout, kills whole group
  perl -e '
    use POSIX qw(setsid WNOHANG); use Time::HiRes qw(time);
    my $t=shift @ARGV; my $pid=fork(); if(!$pid){ setsid(); exec @ARGV; exit 127 }
    my $dl=time()+$t;
    while(1){ my $r=waitpid($pid,WNOHANG);
      exit(($?&127)?128+($?&127):($?>>8)) if $r>0;
      if(time()>=$dl){ kill -15,$pid; select(undef,undef,undef,0.5); kill -9,$pid; waitpid($pid,0); exit 124 }
      select(undef,undef,undef,0.05) }' "$@"
}

# Run a hook as Claude does: claude -> sh -c -> hook, with .lock = claude pid.
# <home> <hook-relpath> <payload> [lock-mode: self|foreign|dead]
run_hook() {
  local h=$1 hook=$2 payload=$3 mode=${4:-self} t0 t1 rc=0 fpid=''
  : > "$h/run.log"
  case "$mode" in
    foreign) "$CLAUDE" -c 'sleep 60; :' & fpid=$!; sleep 0.2; printf '%s\n' "$fpid" > "$h/state/.lock" ;;
    dead) bash -c 'exit 0' & wait $!; printf '%s\n' "$!" > "$h/state/.lock" ;;
  esac
  local SBX=(sandbox-exec -p "$SB"); [ -z "${FM_NO_SB:-}" ] || SBX=(env)
  t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  DSH_PROFILE=web FM_LOG="$h/run.log" PATH="$WORK/shim:$PATH" deadline "${FM_DEADLINE:-10}" "${SBX[@]}" "$CLAUDE" -c '
    [ "$4" = self ] && printf "%s\n" "$$" > "$1/state/.lock"
    printf "%s" "$3" | /bin/sh -c "FM_HOME=\"$1\" FM_ROOT_OVERRIDE=\"$1\" FM_STATE_OVERRIDE=\"$1/state\" FM_CONFIG_OVERRIDE=\"$1/config\" \"$1\"/$2"
  ' _ "$h" "$hook" "$payload" "$mode" > "$h/hook.out" 2>&1 || rc=$?
  t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  [ -z "$fpid" ] || { kill "$fpid" 2>/dev/null; wait "$fpid" 2>/dev/null; }
  printf 'rc=%s elapsed=%.2fs proc_chain_py_runs=%s other_py_runs=%s' "$rc" "$(echo "$t1 - $t0" | bc)" \
    "$(grep -c '^py-chain$' "$h/run.log")" "$(grep -c '^py-other$' "$h/run.log")"
}

UPS='{"hook_event_name":"UserPromptSubmit","prompt_id":"live1","prompt":"hello live mirror"}'
mirror_rows() { [ -f "$1/state/.host-mirror.jsonl" ] && grep -c "\"tag\":\"$TAG\"" "$1/state/.host-mirror.jsonl" || echo 0; }
held() { [ -e "$1/state/.main-eligible-rows.held" ] && echo present || echo absent; }

if [ -z "${FM_ONLY_S8:-}" ]; then
echo "== S1 UserPromptSubmit fm-host-mirror.sh hook claude (DSH_PROFILE=web, Seatbelt denies /bin/ps, python +${FM_PY_DELAY:-0.40}s)"
for side in base cand; do
  b=$BIN_BASE; [ $side = cand ] && b=$BIN_CAND
  h=$(mkhome "s1-$side" "$b")
  r=$(run_hook "$h" bin/fm-host-mirror.sh\ hook\ claude "$UPS")
  echo "  $side: $r mirror_rows=$(mirror_rows "$h")"
done

echo "== S2 fm-claude-hold-release.sh releases stranded .main-eligible-rows.held (same conditions)"
for side in base cand; do
  b=$BIN_BASE; [ $side = cand ] && b=$BIN_CAND
  h=$(mkhome "s2-$side" "$b"); printf '123 1700000000 42\n' > "$h/state/.main-eligible-rows.held"
  r=$(run_hook "$h" bin/fm-claude-hold-release.sh '{}')
  echo "  $side: $r held_after=$(held "$h")"
done

echo "== S3 foreign live lock owner (another claude process) must be refused by candidate"
h=$(mkhome s3-mirror "$BIN_CAND"); r=$(run_hook "$h" bin/fm-host-mirror.sh\ hook\ claude "$UPS" foreign)
echo "  mirror: $r mirror_rows=$(mirror_rows "$h")"
h=$(mkhome s3-hold "$BIN_CAND"); printf 'tok\n' > "$h/state/.main-eligible-rows.held"
r=$(run_hook "$h" bin/fm-claude-hold-release.sh '{}' foreign); echo "  hold: $r held_after=$(held "$h")"

echo "== S4 dead lock owner pid must be refused by candidate"
h=$(mkhome s4-mirror "$BIN_CAND"); r=$(run_hook "$h" bin/fm-host-mirror.sh\ hook\ claude "$UPS" dead)
echo "  mirror: $r mirror_rows=$(mirror_rows "$h")"
h=$(mkhome s4-hold "$BIN_CAND"); printf 'tok\n' > "$h/state/.main-eligible-rows.held"
r=$(run_hook "$h" bin/fm-claude-hold-release.sh '{}' dead); echo "  hold: $r held_after=$(held "$h")"

echo "== S5 fast lib absent: candidate hooks fall back to untouched fm-session-lock-lib.sh (no sandbox, no delay)"
export FM_NO_SB=1 FM_PY_DELAY=0
h=$(mkhome s5-mirror "$BIN_CAND" nolib); r=$(run_hook "$h" bin/fm-host-mirror.sh\ hook\ claude "$UPS")
echo "  mirror: $r mirror_rows=$(mirror_rows "$h")"
h=$(mkhome s5-hold "$BIN_CAND" nolib); printf 'tok\n' > "$h/state/.main-eligible-rows.held"
r=$(run_hook "$h" bin/fm-claude-hold-release.sh '{}'); echo "  hold: $r held_after=$(held "$h")"
unset FM_NO_SB FM_PY_DELAY

echo "== S6 posttool and Stop autoarm hooks: owner acts, foreign stands down (Seatbelt + delay)"
for mode in self foreign; do
  h=$(mkhome "s6-post-$mode" "$BIN_CAND")
  mkdir -p "$h/state/procevent-inbox"
  printf 'lavish\n' > "$h/state/procevent-inbox/lavish-live.1.adapter"
  printf '{"kind":"done"}\n' > "$h/state/procevent-inbox/lavish-live.1.result"
  r=$(run_hook "$h" bin/fm-procevent-posttool-check.sh '{"tool_name":"Bash"}' "$mode")
  ctx=no; grep -q 'additionalContext.*lavish-live' "$h/hook.out" && ctx=yes
  echo "  posttool $mode: $r additionalContext_names_event=$ctx"
done

for mode in self foreign foreign-base; do
  b=$BIN_CAND; m=$mode; [ "$mode" = foreign-base ] && { b=$BIN_BASE; m=foreign; }
  h=$(mkhome "s6-arm-$mode" "$b")
  rm -f "$h/bin/fm-watch-arm.sh"; printf '#!/usr/bin/env bash\nprintf "signal: demo.status wake\\n"\n' > "$h/bin/fm-watch-arm.sh"; chmod +x "$h/bin/fm-watch-arm.sh"
  : > "$h/state/task.meta"; printf 'pending:downtime:1\n' > "$h/state/.watcher-down"
  rm -f "$h/config/supervision-host"; : > "$h/config/supervision-host-off"
  r=$(FM_DEADLINE=60 run_hook "$h" bin/fm-claude-stop-autoarm.sh '{"session_id":"live-arm","stop_hook_active":false}' "$m")
  echo "  stop-autoarm $mode: $r (rc=2 means it re-woke main; 0 means stood down; 60s deadline, real hook timeout is 28800s)"
done
echo "== S7 Stop event fm-host-mirror.sh hook claude records the assistant reply (Seatbelt + delay)"
for side in base cand; do
  b=$BIN_BASE; [ $side = cand ] && b=$BIN_CAND
  h=$(mkhome "s7-$side" "$b")
  r=$(run_hook "$h" bin/fm-host-mirror.sh\ hook\ claude '{"hook_event_name":"Stop","prompt_id":"live7","last_assistant_message":"live reply"}')
  rows=0; [ -f "$h/state/.host-mirror.jsonl" ] && rows=$(grep -c 'live reply' "$h/state/.host-mirror.jsonl")
  echo "  $side: $r reply_rows=$rows"
done
fi

echo "== S8 DSH Web guard: claude ancestor P execs into node @deepseek-ai/dsh between walk 1 and walk 2 of fm-claude-hold-release.sh"
mkdir -p "$WORK/nm/@deepseek-ai/dsh/lib"
printf 'require("fs").writeFileSync(process.env.DSH_READY,String(process.pid));setTimeout(()=>{},30000);\n' > "$WORK/nm/@deepseek-ai/dsh/lib/bin.js"
NODE=$(command -v node)
for mode in control attack; do
  h=$(mkhome "s8-$mode" "$BIN_CAND"); sync="$h/sync"; mkdir -p "$sync"; : > "$h/run.log"
  printf 'tok-s8\n' > "$h/state/.main-eligible-rows.held"
  S8_SYNC=''; [ $mode = attack ] && S8_SYNC=$sync
  DSH_PROFILE=web FM_PY_DELAY=0.40 FM_LOG="$h/run.log" FM_S8_SYNC="$S8_SYNC" DSH_READY="$sync/dsh.ready" PATH="$WORK/shim:$PATH" \
    "$CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"; printf "sid-s8\n" > "$1/state/.lock-session"
      CLAUDE_CODE_SESSION_ID=sid-s8 CLAUDE_PID=$$ FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
        "$1/bin/fm-claude-hold-release.sh" </dev/null >/dev/null 2>&1 &
      hp=$!
      if [ "$2" = attack ]; then
        i=0; while [ ! -e "$1/sync/walk2.start" ] && [ $i -lt 1000 ]; do sleep 0.01; i=$((i+1)); done
        exec "$3" "$4"
      fi
      wait $hp; printf done > "$1/sync/control.done"
    ' _ "$h" "$mode" "$NODE" "$WORK/nm/@deepseek-ai/dsh/lib/bin.js" &
  p_pid=$!
  i=0
  while [ $i -lt 1000 ]; do
    if [ $mode = control ]; then [ -e "$sync/control.done" ] && break
    else [ -s "$sync/dsh.ready" ] && [ "$(grep -c '^py-chain$' "$h/run.log")" -ge 2 ] && { sleep 1.5; break; }
    fi
    sleep 0.02; i=$((i+1))
  done
  args_now=$(/bin/ps -o args= -p "$p_pid" 2>/dev/null || echo exited)
  kill "$p_pid" 2>/dev/null; wait "$p_pid" 2>/dev/null
  echo "  $mode: lock_owner_pid=$p_pid dsh_ready_pid=$(cat "$sync/dsh.ready" 2>/dev/null || echo none) owner_args_at_end='${args_now}' proc_chain_walks=$(grep -c '^py-chain$' "$h/run.log") held_after=$(held "$h")"
done
