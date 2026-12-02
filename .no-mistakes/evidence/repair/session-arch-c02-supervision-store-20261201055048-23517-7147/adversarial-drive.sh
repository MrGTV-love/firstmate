#!/usr/bin/env bash
# Evidence driver: concurrency, read-only, and lock scenarios against the real bin/ scripts.
T=$1; W=$2; unset NO_MISTAKES_GATE
echo "## A. 40 parallel wake appends (real CLI, one sqlite store)"
S=$T/conc/state; mkdir -p "$S"
for i in $(seq 1 40); do ( python3 "$W/bin/fm_supervision_store.py" wake append --state "$S" signal "task-$i.status" "done: n$i" >/dev/null 2>>"$T/conc.err"; echo "$i rc=$?" >>"$T/conc.rc" ) & done; wait
echo "nonzero exits: $(grep -vc 'rc=0' "$T/conc.rc")"; echo "stderr bytes: $(wc -c <"$T/conc.err")"
python3 - "$S/supervision.sqlite" <<PY
import sqlite3,sys
c=sqlite3.connect(sys.argv[1]); r=c.execute("select * from wake_queue").fetchall()
print("rows",len(r),"distinct seq",len({x[0] for x in r}),"distinct keys",len({x[3] for x in r}),"seq range",min(x[0] for x in r),max(x[0] for x in r))
PY
echo "## B. Read-only commands against an ABSENT state dir"
A=$T/absent/home; mkdir -p "$A"
echo "\$ drain pending-count --readonly"; python3 "$W/bin/fm_supervision_store.py" drain pending-count --readonly --state "$A/state"; echo "rc=$?"
echo "\$ wake queued-keys --readonly"; python3 "$W/bin/fm_supervision_store.py" wake queued-keys --readonly --state "$A/state" signal; echo "rc=$?"
echo "\$ fm-afk-return.sh guard"; FM_HOME=$A "$W/bin/fm-afk-return.sh" guard; echo "rc=$?"
echo "\$ fm-afk-return.sh catchup-summary"; FM_HOME=$A "$W/bin/fm-afk-return.sh" catchup-summary; echo "rc=$?"
echo "\$ ls -A home:"; ls -A "$A"; if [ -e "$A/state" ]; then echo "STATE DIR WAS CREATED"; else echo "state dir still absent"; fi
echo "## C. Lock contention and dead-holder reclaim (bin/fm-lock-core-lib.sh)"
L=$T/lock/demo.lock; mkdir -p "$T/lock"
( . "$W/bin/fm-lock-core-lib.sh"; fm_lock_try_acquire "$L" && echo "holder acquired pid=$FM_LOCK_HELD_PID"; touch "$T/held"; sleep 4; fm_lock_release "$L"; echo "holder released" ) &
while [ ! -e "$T/held" ]; do sleep 0.1; done
( . "$W/bin/fm-lock-core-lib.sh"
  if fm_lock_try_acquire "$L"; then echo "CONTENDER WRONGLY ACQUIRED"; else echo "contender refused while held (busy=$FM_LOCK_BUSY holder=$FM_LOCK_HELD_PID)"; fi
  SECONDS=0; fm_lock_acquire_wait "$L" 15 && echo "contender acquired after waiting ${SECONDS}s"; fm_lock_release "$L" )
wait
D=$T/lock/dead.lock
( . "$W/bin/fm-lock-core-lib.sh"; fm_lock_try_acquire "$D" && touch "$T/dheld"; sleep 600 ) &
doomed=$!
while [ ! -e "$T/dheld" ]; do sleep 0.1; done
echo "doomed holder pid=$doomed holds lock:"; ls -la "$T/lock"
kill -9 "$doomed"; wait "$doomed" 2>/dev/null
echo "doomed holder stopped with SIGKILL; lock path still exists: $([ -e "$D" ] || [ -L "$D" ] && echo yes || echo no)"
sleep 3
( . "$W/bin/fm-lock-core-lib.sh"; SECONDS=0; if fm_lock_acquire_wait "$D" 15; then echo "new process reclaimed dead holder lock after ${SECONDS}s; recovered pid=$FM_LOCK_RECOVERED_PID"; else echo "RECLAIM FAILED"; fi; fm_lock_release "$D"; [ ! -e "$D" ] && echo "lock gone after release" )
