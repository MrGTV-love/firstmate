# Away return health snapshot at FM_POLL=300 with a 330s and a 365s beacon.
export S=$1 CODE=$2 AGE=$3
eval "$($CODE/bin/fm-lab-home.sh env 2>$S/lab.r.$$.err)"
export FM_HOME TMUX_TMPDIR FM_POLL=300; unset TMUX
printf 'away\n' > $FM_HOME/state/.afk
python3 -I -c 'import os,sys,time; p=sys.argv[1]; open(p,"a").close(); t=time.time()-int(sys.argv[2]); os.utime(p,(t,t))' $FM_HOME/state/.last-watcher-beat $AGE
env $CODE/bin/fm-afk-return.sh begin 2>&1 | grep -A6 -m1 -i 'supervisor health'
$CODE/bin/fm-lab-home.sh teardown $FM_HOME >/dev/null 2>&1; rm -rf $FM_HOME
