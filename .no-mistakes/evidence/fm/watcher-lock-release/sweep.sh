. $S/lib.sh
root=$1; label=$2
for stale in 0 1; do
 clean=0; preclaim=0; bad=0
 for ms in $(seq 100 40 2060); do
  h=$(newhome); [ $stale = 1 ] && { mkdir $h/state/.watch.lock; echo 999999999 > $h/state/.watch.lock/pid; }
  start $root $h 30; perl -e "select undef,undef,undef,$ms/1000"; kill -TERM -- -$CP 2>/dev/null; wait $CP 2>/dev/null; sleep 0.3; quiesce $root
  s=$h/state; pid=$(cat $s/.watch.lock/pid 2>/dev/null)
  if { [ -e $s/.watch.lock.steal ] || [ -L $s/.watch.lock.steal ]; } || { [ -e $s/.watch.lock ] && [ "$pid" != 999999999 ]; }; then bad=$((bad+1)); echo " LEFT BEHIND stale_preseed=$stale cancel_at=${ms}ms"; show $h
  elif [ "$pid" = 999999999 ]; then preclaim=$((preclaim+1))
  elif grep -q '^pending:downtime:' $s/.watcher-down 2>/dev/null; then clean=$((clean+1))
  else preclaim=$((preclaim+1)); fi
  rm -rf $h
 done
 echo "$label stale_lock_preseeded=$stale: released+downtime-published=$clean stopped-before-claim=$preclaim left-behind=$bad"
done
