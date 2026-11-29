#!/usr/bin/env bash
# Real-entry slow binding child for the second person's check, on a disposable copy of the exact head (git archive).
# Only the binding child is slowed: bin/fm-captain-hold.sh becomes a wrapper that sleeps 40 s before `binding` while
# $FM_HOME/slow-binding exists, then runs the real script. Fake Slack (replay) only, throwaway home.
# Usage: slow-binding-driver.sh <worktree> <rev> [trials] [diag]   (diag is required: it adds the one run-origin stamp line to the disposable copy)
set -uo pipefail
export FM_SLACK_NO_NETWORK=1
SRC=${1:?worktree}; REV=${2:?rev}; TRIALS=${3:-3}; DIAG=${4:-}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-slowbind.XXXXXX")
ROOT="$TMP/code"; mkdir -p "$ROOT"; git -C "$SRC" archive "$REV" bin tests | tar -x -C "$ROOT"
mv "$ROOT/bin/fm-captain-hold.sh" "$ROOT/bin/fm-captain-hold.real.sh"
cat > "$ROOT/bin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
real="$(dirname "${BASH_SOURCE[0]}")/fm-captain-hold.real.sh"
if [ "${1:-}" = binding ] && [ -f "$FM_HOME/slow-binding" ]; then
  # One process (no orphan grandchild): sleep 40 s, then become the real binding check.
  exec python3 -c 'import os, sys, time; time.sleep(40); os.execvp("bash", ["bash"] + sys.argv[1:])' "$real" "$@"
fi
exec bash "$real" "$@"
SH
chmod +x "$ROOT/bin/fm-captain-hold.sh"
if [ -n "$DIAG" ]; then
  # Diagnostic copy only: stamp the wall clock where the plane sets its own run origin (the start its 27 s + 1 s are counted from).
  python3 - "$ROOT/bin/fm_slack_watch.py" <<'PY2'
import sys
p = sys.argv[1]; s = open(p).read()
anchor = '        Watch.run_origin = monotonic()\n'
assert s.count(anchor) >= 1
s = s.replace(anchor, anchor + "        __import__('os').environ.get('FM_ORIGIN') and open(__import__('os').environ['FM_ORIGIN'], 'a').write('%r\\n' % __import__('time').time())\n", 1)
open(p, 'w').write(s)
PY2
fi
FIX="$ROOT/tests/fixtures/slack"; TS="$FIX/second-person/transcript.json"; HELPER="$ROOT/tests/fm_slack_watch_test.py"
SID=U0SYNTHSEC1; SDM=D0SECONDDM1
# Interpreter-start stamp (before the plane's own run origin) so the elapsed time can be read from Python start to process exit too.
mkdir -p "$TMP/hook"; printf 'import os, time\np = os.environ.get("FM_PYSTART")\nif p:\n    open(p, "a").write("%%r\\n" %% time.time())\n    import atexit\n    atexit.register(lambda: open(p + ".end", "a").write("%%r\\n" %% time.time()))\n' > "$TMP/hook/sitecustomize.py"
acks() { python3 - "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$1" <<'PY'
import json, sys
print(sum(1 for l in open(sys.argv[1]) if (r := json.loads(l)).get('method') == 'chat.postMessage' and 'error' not in r and r.get('channel') == 'D0SECONDDM1' and r.get('thread_ts') == sys.argv[2]))
PY
}
fails=0
for t in $(seq 1 "$TRIALS"); do
  H=$(mktemp -d "$TMP/home.XXXXXX"); bash "$FIX/make-home.sh" intake "$H" >/dev/null
  export FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" FM_SLACK_SECOND_USER=$SID
  "$ROOT/bin/fm-captain-hold.sh" bind slack-dm >/dev/null
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$TS" >/dev/null
  "$ROOT/bin/fm-slack-poll.sh" --replay "$TS" >/dev/null
  rf=$(python3 "$HELPER" replay-file "$H/state/slack-watch")
  python3 "$HELPER" owner-message "$rf" 2000.000200 "$SID" 'a request while binding is slow' '{"channel": "D0SECONDDM1"}'
  FM_CHECK_SWEEP=sb.$t.1 "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" >/dev/null 2>&1
  touch "$H/slow-binding"
  # One already-running Python times the entry (time.time just before the launch and just after the exit), as tests/fm_slack_deadline_test.py does.
  timing=$(PYTHONPATH="$TMP/hook" FM_PYSTART="$H/pystart" FM_ORIGIN="$H/origin" FM_CHECK_SWEEP=sb.$t.1 python3 -I - "$ROOT/bin/fm-slack-check.sh" "$TS" "$H/out.txt" <<'PY2'
import os, subprocess, sys, time
s = time.time()
r = subprocess.run(['bash', sys.argv[1], 'check-second', '--replay', sys.argv[2]], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
end = time.time()
open(sys.argv[3], 'w').write(r.stdout)
print(r.returncode, repr(s), repr(end))
PY2
)
  read -r rc s end <<<"$timing"; out=$(cat "$H/out.txt")
  e=$(python3 -c "print(round($end-$s, 3))")
  ep=$(python3 -c "print(round($end-$(head -1 "$H/pystart"), 3))")
  eo=$(python3 -c "print(round($end-$(head -1 "$H/origin"), 3))")
  pending_acks=$(acks 2000.000200)
  rm -f "$H/slow-binding"
  live=$(pgrep -f "fm-captain-hold.real.sh binding" | wc -l | tr -d ' ')
  FM_CHECK_SWEEP=sb.$t.2 "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" >/dev/null 2>&1
  out2=$(FM_CHECK_SWEEP=sb.$t.2 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1)
  FM_CHECK_SWEEP=sb.$t.3 "$ROOT/bin/fm-slack-check.sh" check --replay "$TS" >/dev/null 2>&1
  out3=$(FM_CHECK_SWEEP=sb.$t.3 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$TS" 2>&1)
  after=$(acks 2000.000200)
  woke=$(printf '%s\n%s\n' "$out2" "$out3" | grep -c "check: slack request 2000.000200 from $SID" || true)
  if [ -n "$DIAG" ]; then
    python3 - "$H/pystart" "$H/origin" "$H/pystart.end" "$s" "$end" <<'PY2'
import sys
start = float(open(sys.argv[1]).readline()); origin = float(open(sys.argv[2]).readline()); pyend = float(open(sys.argv[3]).readline())
shell, end = float(sys.argv[4]), float(sys.argv[5])
print('  diag: shell->python start %.3f | python start->run origin %.3f | run origin->python atexit %.3f | atexit->process exit seen %.3f | run origin->exit %.3f'
      % (start - shell, origin - start, pyend - origin, end - pyend, end - origin))
PY2
  fi
  verdict=PASS
  python3 -c "import sys; sys.exit(0 if $eo <= 28.0 else 1)" || verdict=FAIL
  [ "$pending_acks" = 0 ] && [ "$after" = 1 ] && [ "$woke" = 1 ] || verdict=FAIL
  [ $verdict = PASS ] || fails=$((fails+1))
  printf '%s trial %s: slow check-second rc=%s run-origin-to-exit=%ss (bound 28.0, counted from Watch.run_origin) python-start-to-exit=%ss shell-start-to-exit=%ss leftover-binding-children=%s python-stamps=%s receipts-while-pending=%s; after recovery receipts=%s woken=%s; slow-run output=[%s]\n' \
    "$verdict" "$t" "$rc" "$eo" "$ep" "$e" "$live" "$(wc -l < "$H/pystart" | tr -d " ")" "$pending_acks" "$after" "$woke" "$(printf '%s' "$out" | tr '\n' '|')"
done
rm -rf "$TMP"
echo "slow-binding trials=$TRIALS fails=$fails"
[ $fails = 0 ]
