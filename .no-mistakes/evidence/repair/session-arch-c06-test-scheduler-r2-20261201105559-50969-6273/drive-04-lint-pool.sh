#!/bin/bash
# Driver: data-driven lint partition and the host CPU pass semaphore.
# Run from the worktree root. Uses a private throwaway pool directory.
T=$(mktemp -d /tmp/fm-lab-pool.XXXXXX)
export FM_CPU_POOL_DIR="$T/pool"; mkdir -m 700 "$FM_CPU_POOL_DIR"
unset FM_CPU_PASS_HELD FM_CPU_PASS_TOKENS
CP="python3 bin/fm-cpu-pass.py"
show() { echo; echo "\$ $*"; }
now() { python3 -c 'import time; print(time.time())'; }

echo "## 1. lint partition (scheduler owns it)"
git ls-files 'bin/*.sh' 'tests/*.sh' > "$T/roots"
echo "inventory: $(wc -l < "$T/roots") shell files"
: > "$T/u"
for k in 1 2 3; do
  python3 bin/fm_test_scheduler.py lint-partition --repo-root . --shard "${k}of3" < "$T/roots" > "$T/p$k"; rc=$?
  python3 bin/fm_test_scheduler.py lint-partition --repo-root . --shard "${k}of3" < "$T/roots" > "$T/p$k.again"
  bytes=$(tr '\n' '\0' < "$T/p$k" | xargs -0 cat | wc -c | tr -d ' ')
  echo "partition ${k}of3: rc=$rc files=$(wc -l < "$T/p$k" | tr -d ' ') bytes=$bytes repeat_identical=$(cmp -s "$T/p$k" "$T/p$k.again" && echo yes || echo NO)"
  cat "$T/p$k" >> "$T/u"
done
echo "union=$(wc -l < "$T/u" | tr -d ' ') duplicates=$(sort "$T/u" | uniq -d | wc -l | tr -d ' ') matches_inventory=$(sort "$T/u" | cmp -s - <(sort "$T/roots") && echo yes || echo NO)"
for bad in 4of3 0of3 1of2 x; do
  show "fm_test_scheduler.py lint-partition --shard $bad"
  python3 bin/fm_test_scheduler.py lint-partition --repo-root . --shard "$bad" < "$T/roots" 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
done
for flag in "--partition 4of3" "--shard 1" "--shards 3" "--print-partition" "--partition 1of3 --fast"; do
  show "bin/fm-lint.sh $flag"
  timeout 60 bin/fm-lint.sh $flag 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
done

echo
echo "## 2. host CPU pass semaphore (private pool: \$FM_CPU_POOL_DIR)"
show fm-cpu-pass.py size; SIZE=$($CP size); echo "$SIZE  (host cpu count: $(sysctl -n hw.ncpu))"
show fm-cpu-pass.py status; $CP status; echo "rc=$?"
show "fm-cpu-pass.py run --passes 1 -- sh -c 'echo held=\$FM_CPU_PASS_HELD; ls \$FM_CPU_PASS_TOKENS'"
$CP run --passes 1 --label probe -- sh -c 'echo held=$FM_CPU_PASS_HELD; echo tokens: $(ls "$FM_CPU_PASS_TOKENS")'; echo "rc=$?"
show "exit code passes through: run -- sh -c 'exit 7'"; $CP run --passes 1 -- sh -c 'exit 7'; echo "rc=$?"

echo
echo "## 3. a full pool makes the next request wait (holder takes all $SIZE passes for 4s)"
t0=$(now)
$CP run --passes "$SIZE" --label holder -- sleep 4 &
H=$!
sleep 1.5
show "fm-cpu-pass.py status --json   (while the holder runs)"
$CP status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print({k:(v if not isinstance(v,list) else len(v)) for k,v in d.items()})'
timeout 60 $CP run --passes 1 --label waiter -- python3 -c "import time; print('waiter started after %.1fs' % (time.time()-$t0))"
echo "waiter rc=$?"
wait $H; echo "holder rc=$?"
show "fm-cpu-pass.py status   (after both end)"; $CP status | head -3

echo
echo "## 4. nested leasing: 3 children under a 1-pass holder never overlap"
: > "$T/log"
cat > "$T/child.sh" <<SH
#!/bin/bash
echo "start \$1 \$(python3 -c 'import time; print(time.time())')" >> "$T/log"
sleep 1
echo "end \$1 \$(python3 -c 'import time; print(time.time())')" >> "$T/log"
SH
chmod +x "$T/child.sh"
cat > "$T/parent.sh" <<SH
#!/bin/bash
for i in 1 2 3; do python3 bin/fm-cpu-pass.py run --passes 1 --label child-\$i -- "$T/child.sh" \$i & done
wait
SH
chmod +x "$T/parent.sh"
timeout 120 $CP run --passes 1 --label parent -- "$T/parent.sh"; echo "parent rc=$?"
python3 - "$T/log" <<'PY'
import sys
ev = sorted((float(t), k, n) for k, n, t in (l.split() for l in open(sys.argv[1])))
live = peak = 0
for _, k, n in ev:
    live += 1 if k == "start" else -1
    peak = max(peak, live)
print("events:", " ".join(f"{k}{n}" for _, k, n in ev))
print("children run:", sum(1 for e in ev if e[1] == "start"), "peak concurrent children:", peak)
PY

echo
echo "## 5. nested request never deadlocks when the parent owns the whole pool"
timeout 60 $CP run --passes "$SIZE" --label all -- python3 bin/fm-cpu-pass.py run --passes 1 --label inner -- echo "inner ran under a full pool"; echo "rc=$?"

echo
echo "## 6. bad counts and removed modes are refused"
for a in "--passes 0" "--passes $((SIZE+1))" "--passes x" "--dynamic" "--Dynamic"; do
  show "fm-cpu-pass.py run $a -- echo SHOULD-NOT-RUN"
  timeout 30 $CP run $a -- echo SHOULD-NOT-RUN 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
done
show "FM_CPU_PASS_HELD=1 fm-cpu-pass.py run --passes 2 -- echo SHOULD-NOT-RUN  (above inherited count)"
FM_CPU_PASS_HELD=1 timeout 30 $CP run --passes 2 -- echo SHOULD-NOT-RUN 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
show "FM_CPU_PASS_HELD=abc fm-cpu-pass.py run --passes 1 -- echo SHOULD-NOT-RUN  (malformed marker)"
FM_CPU_PASS_HELD=abc timeout 30 $CP run --passes 1 -- echo SHOULD-NOT-RUN 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
show "FM_CPU_PASS_HELD=1 (marker only, no tokens) fm-cpu-pass.py run --passes 1 -- echo marker-only-ran"
FM_CPU_PASS_HELD=1 timeout 30 $CP run --passes 1 -- echo marker-only-ran 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"

echo
echo "## 7. degrade, never block: unusable pool directory"
show "FM_CPU_POOL_DIR=/dev/null/nope fm-cpu-pass.py run --passes 1 -- echo ran-without-pass"
FM_CPU_POOL_DIR=/dev/null/nope timeout 30 $CP run --passes 1 -- echo ran-without-pass 2>&1 | tail -3; echo "rc=${PIPESTATUS[0]}"

echo
echo "## 8. kill -9 of the owner does not free the pass while the command lives"
$CP run --passes "$SIZE" --label victim -- sleep 6 &
V=$!
sleep 1.5; t0=$(now); kill -9 $V 2>/dev/null; wait $V 2>/dev/null
timeout 60 $CP run --passes 1 --label after-kill -- python3 -c "import time; print('next holder started %.1fs after the owner was killed (sleep had ~4.5s left)' % (time.time()-$t0))"
echo "rc=$?"

echo
echo "## 9. the semaphore module has no SQLite or pipeline imports at runtime"
python3 - <<'PY'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("fm_cpu_semaphore", "bin/fm_cpu_semaphore.py")
m = importlib.util.module_from_spec(spec); sys.modules["fm_cpu_semaphore"] = m; spec.loader.exec_module(m)
print("sqlite3 loaded:", "sqlite3" in sys.modules, "| fm_pipeline_admission loaded:", any("admission" in k for k in sys.modules))
PY
show "fm-duration.py gate --passes 1 probe.key -- echo gate-ran  (duration wiring after the split)"
FM_DURATION_FILE="$T/dur.tsv" timeout 60 python3 bin/fm-duration.py gate --passes 1 --cpu-pass probe lab.probe -- echo gate-ran 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"
show "fm-duration.py gate --passes $((SIZE+1))  (oversized)"
FM_DURATION_FILE="$T/dur.tsv" timeout 60 python3 bin/fm-duration.py gate --passes $((SIZE+1)) --cpu-pass probe lab.probe -- echo SHOULD-NOT-RUN 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
rm -rf "$T"
