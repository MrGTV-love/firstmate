#!/usr/bin/env bash
# Evidence driver: wake round trip and stale-generation ack against the real bin/ scripts in a lab home.
W=$1; EV=$2; cd "$W" || exit 1
q(){ bin/fm-wake-drain.sh --queued 2>/dev/null; }
echo "FM_HOME=$FM_HOME"
echo "## 1. Append 3 wakes through bin/fm-wake-lib.sh"
( . bin/fm-wake-lib.sh; fm_wake_append signal t1.status "done: one"; fm_wake_append check t2.check "check: two"; fm_wake_append signal t3.status "blocked: three"; echo "append rc=$?" )
python3 "$EV/dump.py" "$FM_HOME/state/supervision.sqlite"
echo "## 2. Present"
out=$(bin/fm-wake-drain.sh 2>&1); printf '%s\n' "$out" | grep -v '^●'
gen=$(printf '%s\n' "$out" | sed -n 's/.*--recovery-generation \([^ ]*\).*/\1/p' | head -1); echo "generation=$gen"
echo "## 3. Ack through 1 with the correct generation"
bin/fm-wake-drain.sh --ack-through 1 --recovery-generation "$gen" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}"
echo "--queued now:"; q
echo "## 4. Ack through 3 with the correct generation"
bin/fm-wake-drain.sh --ack-through 3 --recovery-generation "$gen" 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}"
echo "--queued now: [$(q)]"; echo "recovery snapshot: $(python3 bin/fm_supervision_store.py recovery snapshot --readonly --state "$FM_HOME/state")"
echo "## 5. Stale generation: append, present, ack with a bogus generation"
( . bin/fm-wake-lib.sh; fm_wake_append signal t4.status "done: four" )
bin/fm-wake-drain.sh 2>&1 | grep -v '^●'
echo "snapshot before: $(python3 bin/fm_supervision_store.py recovery snapshot --readonly --state "$FM_HOME/state")"
bin/fm-wake-drain.sh --ack-through 4 --recovery-generation bogus.1.1 2>&1 | grep -v '^●'; echo "rc=${PIPESTATUS[0]}"
echo "snapshot after:  $(python3 bin/fm_supervision_store.py recovery snapshot --readonly --state "$FM_HOME/state")"
echo "--queued now: [$(q)]"
echo "## 6. State directory listing (no .wake-queue dotfile)"; ls -A "$FM_HOME/state"
