. $S/lib.sh
warm() { local h=$1 n rc ack; for n in 1 2 3 4 5 6; do start $W $h 6; wait $CP; rc=$?; quiesce $W; echo "  warm-up run $n exit=$rc: $(head -1 $h/out.txt | cut -c1-90)"; [ $rc = 124 ] && return 0; FM_HOME=$h $W/bin/fm-wake-drain.sh >/dev/null 2>$h/drain.err; ack=$(grep -o -- '--ack-through [0-9]* --recovery-generation [^ ]*' $h/drain.err | tail -1); [ -n "$ack" ] && FM_HOME=$h $W/bin/fm-wake-drain.sh $ack >/dev/null 2>&1; done; return 1; }
gone() { local i=0; while kill -0 $1 2>/dev/null; do sleep 0.1; i=$((i+1)); [ $i -lt 150 ] || return 1; done; }
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

echo "## S1 quiet checkpoint reaches its deadline (home warmed past its first-run notices)"
h=$(newhome); warm $h; show $h; cat $h/out.txt
echo "## S2 one-second deadlines on the warmed home (15 runs)"
bad=0; q=0; for n in $(seq 15); do start $W $h 1; wait $CP; rc=$?; quiesce $W; [ $rc = 124 ] && q=$((q+1)); if [ -e $h/state/.watch.lock ] || [ -L $h/state/.watch.lock.steal ]; then bad=$((bad+1)); show $h; fi; done; echo "  quiet(124)=$q/15 left-behind=$bad/15"; show $h
echo "## S2b one-second deadlines with a dead-pid stale lock preseeded (15 runs)"
bad=0; for n in $(seq 15); do mkdir $h/state/.watch.lock; echo 999999999 > $h/state/.watch.lock/pid; start $W $h 1; wait $CP; rc=$?; quiesce $W; s=$h/state; p=$(cat $s/.watch.lock/pid 2>/dev/null); if [ -L $s/.watch.lock.steal ] || { [ -e $s/.watch.lock ] && [ "$p" != 999999999 ]; }; then bad=$((bad+1)); show $h; fi; rm -rf $s/.watch.lock; done; echo "  left-behind=$bad/15"

echo "## S3 downtime lock held by a live foreign process past the default 2s cleanup bound"
h=$(newhome); start $W $h 30; upr $h; wp=$(cat $h/state/.watch.lock/pid); holder $h 0; t0=$(now); kill -TERM -- -$CP; wait $CP 2>/dev/null; gone $wp
echo "  watcher alive: $(kill -0 $wp 2>/dev/null && echo yes || echo no) after $(perl -e "printf '%.1f', $(now)-$t0")s; foreign holder alive: $(kill -0 $HP 2>/dev/null && echo yes || echo no)"; show $h; sed 's/^/    /' $h/err.txt
: > $h/go; wait $HP; quiesce $W
echo "  holder released; next checkpoint:"; start $W $h 6; wait $CP; echo "  exit=$?"; cut -c1-160 $h/out.txt $h/err.txt | sed 's/^/    /'; quiesce $W; show $h

echo "## S4 cancel stop (INT, follow-up TERM 1s later) while the downtime lock stays busy 3s of a 5s bound"
export FM_WATCHER_CLEANUP_LOCK_BOUND=5
for n in 1 2 3; do h=$(newhome); start $W $h 30; upr $h; wp=$(cat $h/state/.watch.lock/pid); holder $h 3; t0=$(now); : > $h/go; kill -TERM -- -$CP; wait $CP 2>/dev/null; sleep 2; echo "  at +2s watcher alive=$(kill -0 $wp 2>/dev/null && echo yes || echo no) (follow-up TERM already sent)"; show $h; wait $HP; gone $wp; echo "  watcher exited $(perl -e "printf '%.1f', $(now)-$t0")s after stop"; quiesce $W; show $h; done
echo "## S4b deadline stop while the downtime lock stays busy past the deadline (released ~3s after it, 5s bound)"
h=$(newhome); warm $h >/dev/null; start $W $h 8; upr $h; sleep 1; wp=$(cat $h/state/.watch.lock/pid); holder $h 9; : > $h/go; t0=$(now); wait $CP; rc=$?; echo "  checkpoint exit=$rc after $(perl -e "printf '%.1f', $(now)-$t0")s: $(head -1 $h/out.txt)"; wait $HP; quiesce $W; show $h
unset FM_WATCHER_CLEANUP_LOCK_BOUND

echo "## S5 declared startup failure (spilled wake cannot be replayed into an unwritable queue)"
h=$(newhome); printf 'check\nspilled\ncheck: spilled\n' > $h/state/.wake-spill.1; mkdir $h/state/.wake-queue
start $W $h 8; wait $CP; echo "  exit=$?"; sed 's/^/    /' $h/out.txt $h/err.txt; quiesce $W; show $h

echo "## S6 a second checkpoint must not release a running peer's lock"
h=$(newhome); start $W $h 40; first=$CP; upr $h; wp=$(cat $h/state/.watch.lock/pid)
FM_HOME=$h $W/bin/fm-watch-checkpoint.sh --seconds 3 >$h/second.txt 2>&1; echo "  second exit=$?"; sed 's/^/    /' $h/second.txt; show $h; echo "  first watcher pid=$wp alive=$(kill -0 $wp 2>/dev/null && echo yes || echo no)"
kill -TERM -- -$first; wait $first 2>/dev/null; quiesce $W; echo "  after cancelling the first:"; show $h
