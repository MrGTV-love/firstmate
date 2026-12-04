. $S/lib.sh
warm() { local h=$1 n rc ack; for n in 1 2 3 4 5 6; do start $W $h 6; wait $CP; rc=$?; quiesce $W; echo "  warm-up run $n exit=$rc: $(head -1 $h/out.txt | cut -c1-90)"; [ $rc = 124 ] && return 0; FM_HOME=$h $W/bin/fm-wake-drain.sh >/dev/null 2>$h/drain.err; ack=$(grep -o -- '--ack-through [0-9]* --recovery-generation [^ ]*' $h/drain.err | tail -1); [ -n "$ack" ] && FM_HOME=$h $W/bin/fm-wake-drain.sh $ack >/dev/null 2>&1; done; return 1; }
gone() { local i=0; while kill -0 $1 2>/dev/null; do sleep 0.1; i=$((i+1)); [ $i -lt 150 ] || return 1; done; }
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

echo "## S3 downtime lock held by a live foreign process past the default 2s cleanup bound"
h=$(newhome); start $W $h 30; upr $h; wp=$(cat $h/state/.watch.lock/pid); holder $h 0; t0=$(now); kill -TERM -- -$CP; wait $CP 2>/dev/null; gone $wp
echo "  watcher alive: $(kill -0 $wp 2>/dev/null && echo yes || echo no) after $(perl -e "printf '%.1f', $(now)-$t0")s; foreign holder alive: $(kill -0 $HP 2>/dev/null && echo yes || echo no)"; show $h; sed 's/^/    /' $h/err.txt
: > $h/go; wait $HP; quiesce $W
echo "  holder released; next checkpoint:"; start $W $h 6; wait $CP; echo "  exit=$?"; cut -c1-160 $h/out.txt $h/err.txt | sed 's/^/    /'; quiesce $W; show $h

echo "## S4 cancel stop (INT, follow-up TERM 1s later) while the downtime lock stays busy 3s of a 5s bound"
export FM_WATCHER_CLEANUP_LOCK_BOUND=5
for n in 1 2 3; do h=$(newhome); start $W $h 30; upr $h; wp=$(cat $h/state/.watch.lock/pid); holder $h 3; t0=$(now); : > $h/go; kill -TERM -- -$CP; wait $CP 2>/dev/null; sleep 2; echo "  at +2s watcher alive=$(kill -0 $wp 2>/dev/null && echo yes || echo no) (follow-up TERM already sent)"; show $h; wait $HP; gone $wp; echo "  watcher exited $(perl -e "printf '%.1f', $(now)-$t0")s after stop"; quiesce $W; show $h; done
echo "## S4b deadline stop (INT, follow-up TERM 1s later) while the downtime lock stays busy ~3s past the 8s deadline (5s bound)"
export FM_WATCHER_CLEANUP_LOCK_BOUND=5
h=$(newhome); warm $h; start $W $h 8; upr $h; wp=$(cat $h/state/.watch.lock/pid); t0=$(now); holder $h 11; : > $h/go; sleep 9.5; echo "  ~9.5s: watcher alive=$(kill -0 $wp 2>/dev/null && echo yes || echo no)"; show $h; wait $CP; rc=$?; echo "  checkpoint exit=$rc after $(perl -e "printf '%.1f', $(now)-$t0")s: $(head -1 $h/out.txt)"; wait $HP; quiesce $W; show $h
