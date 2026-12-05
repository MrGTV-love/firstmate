export S=$1 TGT=$2 BASE=$3
. <(:)
labs=(); arms=()
for v in tgt base; do
  C=$TGT; [ $v = base ] && C=$BASE
  eval "$($C/bin/fm-lab-home.sh env 2>$S/lab.$v.err)"
  export FM_HOME TMUX_TMPDIR; unset TMUX
  tmux -L default new-session -d -s firstmate -n fm-task 'sleep 3000'
  printf 'window=firstmate:fm-task\nkind=ship\n' > $FM_HOME/state/task.meta
  env FM_SUPERVISION_MODEL=persistent $C/bin/fm-watch-arm.sh > $S/perfarm.$v 2>&1 & arms+=($!)
  for i in $(seq 300); do grep -q '^watcher: ' $S/perfarm.$v && break; sleep 0.2; done
  echo "$v: $(grep -m1 '^watcher' $S/perfarm.$v)"
  sleep 2 2>/dev/null; WP=$(cat $FM_HOME/state/.watch.lock/pid); /bin/kill -STOP $WP; touch $FM_HOME/state/.last-watcher-beat; eval "P_$v=$WP"
  eval "H_$v=$FM_HOME T_$v=$TMUX_TMPDIR C_$v=$C"
done
python3 -I - "$H_tgt" "$C_tgt" "$H_base" "$C_base" <<'PY'
import subprocess,time,os,sys,statistics as st
h={'target':(sys.argv[1],sys.argv[2]),'trunk':(sys.argv[3],sys.argv[4])}
def run(v):
    home,code=h[v]
    env={k:x for k,x in os.environ.items() if not k.startswith(('FM_','TMUX'))}
    env.update(FM_HOME=home,FM_SUPERVISION_MODEL='persistent')
    t=time.perf_counter()
    r=subprocess.run(['bash',code+'/bin/fm-turnend-guard.sh'],input=b'{"stop_hook_active":false}',env=env,capture_output=True)
    return (time.perf_counter()-t)*1000, r.returncode
res={'target':[], 'trunk':[]}
rc={'target':set(),'trunk':set()}
for i in range(60):
    for v in (('target','trunk') if i%2 else ('trunk','target')):
        d,c=run(v); res[v].append(d); rc[v].add(c)
for v,x in res.items():
    x=sorted(x)
    print(f"{v:6}: n={len(x)} median={st.median(x):.1f}ms p90={x[int(len(x)*.9)]:.1f}ms min={x[0]:.1f}ms exit_codes={sorted(rc[v])}")
PY
echo "== grace override / malformed grace against the live target watcher"
export FM_HOME=$H_tgt TMUX_TMPDIR=$T_tgt
python3 -I -c 'import os,sys,time; t=time.time()-250; os.utime(sys.argv[1],(t,t))' $FM_HOME/state/.last-watcher-beat
for g in "" 200 abc; do s=0; printf '{"stop_hook_active":false}' | env FM_SUPERVISION_MODEL=persistent ${g:+FM_GUARD_GRACE=$g} bash $C_tgt/bin/fm-turnend-guard.sh >/dev/null 2>&1 || s=$?; echo "beacon 250s FM_GUARD_GRACE='${g}' turn-end exit $s"; done
for v in tgt base; do eval "export FM_HOME=\$H_$v TMUX_TMPDIR=\$T_$v C=\$C_$v"; eval "/bin/kill -CONT \$P_$v"; env $C/bin/fm-watch-arm.sh --stop 2>&1 | tail -1; tmux -L default kill-server 2>/dev/null; $C/bin/fm-lab-home.sh teardown $FM_HOME >/dev/null 2>&1; echo "teardown $v $?"; rm -rf $FM_HOME; done
wait
