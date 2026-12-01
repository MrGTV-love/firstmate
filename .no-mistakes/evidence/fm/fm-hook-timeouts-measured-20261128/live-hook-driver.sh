#!/usr/bin/env bash
# Live driver: run the real Claude hook entry points (base commit vs candidate)
# inside a real macOS Seatbelt sandbox that denies exec of /bin/ps, under the
# host's ambient CPU load, with DSH_PROFILE=web, from a real OS process tree
# whose harness ancestor is a process named "claude" (a /bin/bash symlink, the
# same stand-in tests/fm-claude-fast-hooks.test.sh uses) that holds the lock.
# A perl 10s process-group deadline stands in for Claude's 10s hook timeout.
# Usage: live-hook-driver.sh <worktree> <base-commit> [samples]
set -u
WT=$1 BASE=$2 N=${3:-3}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-hooks.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/base-src" "$WORK/bin"
git -C "$WT" archive "$BASE" bin | tar -x -C "$WORK/base-src"
ln -s /bin/bash "$WORK/bin/claude"
CLAUDE="$WORK/bin/claude"
SB="$WORK/deny-ps.sb"
printf '(version 1)\n(allow default)\n(deny process-exec (literal "/bin/ps"))\n' > "$SB"
# Strip the gate agent's own Claude/fleet identity so only the fixture's apply.
CLEAN=(env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u CLAUDECODE -u CURSOR_AGENT -u CURSOR_INVOKED_AS
  -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_PROJECTS_OVERRIDE
  -u DSH_SESSION_ID -u DSH_SHELL -u FM_DSH_HARNESS)

cat > "$WORK/hop.sh" <<'SH'
#!/usr/bin/env bash
# hop.sh <n> <home> <cmd...>: n intermediate bash hops, then run the hook pinned to <home>
n=$1; shift
if [ "$n" -gt 0 ]; then "$0" $((n - 1)) "$@"; exit $?; fi
h=$1; shift
FM_HOME="$h" FM_ROOT_OVERRIDE="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config" "$@"
SH
chmod +x "$WORK/hop.sh"

make_home() {  # <name> <bin-src-dir>
  local h="$WORK/$1"
  mkdir -p "$h/state" "$h/config"
  git -C "$h" init -q
  : > "$h/AGENTS.md"
  ln -s "$2" "$h/bin"
  : > "$h/config/supervision-host"
  printf '%s\n' "$h"
}

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'; }

DEADLINE='use POSIX qw(setsid WNOHANG); use Time::HiRes qw(time);
  my $t = shift @ARGV; my $pid = fork(); die unless defined $pid;
  if ($pid == 0) { setsid(); exec @ARGV; exit 127; }
  my $dl = time() + $t;
  while (1) { my $r = waitpid($pid, WNOHANG);
    exit(($? & 127) ? (128 + ($? & 127)) : ($? >> 8)) if $r > 0;
    if (time() >= $dl) { kill -15, $pid; select(undef,undef,undef,1); kill -9, $pid; waitpid($pid,0); exit 124; }
    select(undef,undef,undef,0.05); }'

# run_owned <home> <hook-cmd...>: claude (writes its pid to .lock) -> 3 bash hops -> hook
run_owned() {
  local home=$1; shift
  "${CLEAN[@]}" DSH_PROFILE=web sandbox-exec -f "$SB" perl -e "$DEADLINE" 10 \
    "$CLAUDE" -c 'printf "%s\n" "$$" > "$1/state/.lock"; hop=$2; shift 2; "$hop" 3 "$@"' _ "$home" "$WORK/hop.sh" "$home" "$@"
}

echo "host: $(sysctl -n hw.ncpu) cpus, $(uptime | sed 's/.*load/load/')"
echo "ps inside sandbox (bash -> ps): $(sandbox-exec -f "$SB" bash -c 'ps -o comm= -p $$ 2>&1; echo "rc=$?"' | tr '\n' ' ')"
echo

for variant in base candidate; do
  if [ "$variant" = base ]; then SRC="$WORK/base-src/bin"; else SRC="$WT/bin"; fi
  for i in $(seq 1 "$N"); do
    # S1: UserPromptSubmit -> fm-host-mirror.sh hook claude
    H=$(make_home "$variant-mirror-$i" "$SRC")
    t0=$(now_ms)
    printf '{"hook_event_name":"UserPromptSubmit","prompt_id":"live-%s-%s","prompt":"live mirror %s %s"}' "$variant" "$i" "$variant" "$i" \
      | run_owned "$H" "$H/bin/fm-host-mirror.sh" hook claude; rc=$?
    t1=$(now_ms)
    if grep -q "\"text\":\"live mirror $variant $i\"" "$H/state/.host-mirror.jsonl" 2>/dev/null; then rec=recorded; else rec=MISSING; fi
    echo "[$variant] S1 mirror #$i: rc=$rc wall=$((t1-t0))ms prompt=$rec hook_lock_left=$([ -e "$H/state/.host-mirror.lock" ] && echo YES || echo no)"
    [ "$i" -eq 1 ] && echo "[$variant] S1 row: $(head -c 300 "$H/state/.host-mirror.jsonl" 2>/dev/null)"

    # S2: fm-claude-hold-release.sh with a stranded presentation hold
    H=$(make_home "$variant-hold-$i" "$SRC")
    printf '123 1700000000 42\n' > "$H/state/.main-eligible-rows.held"
    t0=$(now_ms)
    printf '{}' | run_owned "$H" "$H/bin/fm-claude-hold-release.sh"; rc=$?
    t1=$(now_ms)
    echo "[$variant] S2 hold-release #$i: rc=$rc wall=$((t1-t0))ms held=$([ -e "$H/state/.main-eligible-rows.held" ] && echo STILL-HELD || echo released)"
  done

  # S3 (adversarial): a live foreign process named claude owns the lock.
  H=$(make_home "$variant-foreign" "$SRC")
  "$CLAUDE" -c 'sleep 60 & sp=$!; trap "kill \$sp 2>/dev/null; exit 0" EXIT TERM INT; printf "%s\n" "$$" > "$1/state/.lock"; wait "$sp"' _ "$H" </dev/null >/dev/null 2>&1 &
  FPID=$!
  for _ in $(seq 1 100); do [ -s "$H/state/.lock" ] && break; sleep 0.05; done
  printf '123 1700000000 42\n' > "$H/state/.main-eligible-rows.held"
  t0=$(now_ms)
  "${CLEAN[@]}" DSH_PROFILE=web sandbox-exec -f "$SB" perl -e "$DEADLINE" 10 "$CLAUDE" -c '
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"f\",\"prompt\":\"foreign must not write\"}" | "$2" 3 "$1" "$1/bin/fm-host-mirror.sh" hook claude
    printf "{}" | "$2" 3 "$1" "$1/bin/fm-claude-hold-release.sh"
  ' _ "$H" "$WORK/hop.sh"; rc=$?
  t1=$(now_ms)
  echo "[$variant] S3 foreign live owner (pid $(cat "$H/state/.lock"), comm=$(ps -o comm= -p "$FPID" | xargs basename)): rc=$rc wall=$((t1-t0))ms mirror=$([ -s "$H/state/.host-mirror.jsonl" ] && echo WRITTEN || echo none) held=$([ -e "$H/state/.main-eligible-rows.held" ] && echo kept || echo RELEASED)"
  kill "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null
  echo
done
