#!/bin/bash
# Drives real omp 19.4.0 in a throwaway HOME (no login) under Seatbelt profiles
# built by the base and target fm-write-confinement.py. Args: LAB WORKTREE
L=$1; W=$2
mkdir -p $L/base $L/tmp $L/fm/{config,projects,data/task,state} $L/other/state $L/nm; : > $L/fm/state/task.meta
git -C $W archive 6b981106a bin | tar -x -C $L/base
git init -q $L/fm/projects/proj && git -C $L/fm/projects/proj -c user.email=a@b -c user.name=t commit -q --allow-empty -m init \
  && git -C $L/fm/projects/proj worktree add -q -b fm/task $L/wt
build(){ env -i PATH="$PATH" HOME=$2 PI_CONFIG_DIR=.omp OMP_PROFILE="$3" PI_PROFILE= NM_HOME=$L/nm python3 $1/bin/fm-write-confinement.py --worktree $L/wt --home $L/fm --config $L/fm/config --projects $L/fm/projects --data $L/fm/data/task --state $L/fm/state --task task --branch fm/task --harness omp --protect $L/other --profile $4; echo "profile build rc=$?"; }
run(){ local pre=(); [ -n "$3" ] && pre=(/usr/bin/sandbox-exec -f "$3")
  ( cd $L/wt && env -i PATH="$PATH" HOME=$1 TMPDIR=$L/tmp TERM=dumb PI_CONFIG_DIR=.omp OMP_PROFILE="$2" PI_PROFILE= perl -e 'alarm 90; exec @ARGV' "${pre[@]}" omp -p "say hi" --no-extensions --no-skills --no-rules --no-lsp </dev/null 2>&1 | grep -a "^error:\|No default model\|Or create\|not permitted" ); }
show(){ echo "--- ls $1"; ls -la $1 2>&1 | tail -n +2; }
echo "omp version: $(omp --version)"
for prof in "" lab; do
  H=$L/uh${prof:+-$prof}; rm -rf $H; mkdir -p $H
  echo; echo "################ OMP_PROFILE='$prof' ################"
  echo "===== (a) UNCONFINED control: real omp ====="
  run $H "$prof" ""; show $H/.omp/run/session-owners
  if [ -n "$prof" ]; then show $H/.omp/profiles/$prof; echo "--- base agent dir present? $(ls -d $H/.omp/agent 2>&1)"; fi
  echo; echo "===== (b) BASE builder 6b981106a: real omp under sandbox-exec ====="
  build $L/base $H "$prof" $L/base$prof.sb
  run $H "$prof" $L/base$prof.sb; show $H/.omp/run/session-owners
  echo; echo "===== (c) TARGET builder cfa410e9b: real omp under sandbox-exec ====="
  build $W $H "$prof" $L/target$prof.sb
  run $H "$prof" $L/target$prof.sb; show $H/.omp/run/session-owners
  echo; echo "===== (d) TARGET builder, run/ removed after build (worker must create it): real omp under sandbox-exec ====="
  rm -rf $H/.omp/run; build $W $H "$prof" $L/target$prof.sb; rm -rf $H/.omp/run
  run $H "$prof" $L/target$prof.sb; show $H/.omp/run; show $H/.omp/run/session-owners
done
echo; echo "################ attacks under the TARGET profile on the lock real omp made (default profile home) ################"
SO=$L/uh/.omp/run/session-owners; LOCK=$(ls $SO/*.lock | head -1); DRAFT=${LOCK%.lock}.draft.json
sb(){ /usr/bin/sandbox-exec -f $L/target.sb "$@"; echo "   -> exit=$?"; }
echo "\$ rm <lock>";                    sb /bin/rm -f "$LOCK"
echo "\$ mv <lock> <lock>.moved";       sb /bin/mv "$LOCK" "$LOCK.moved"
echo "\$ mv <lock> into worktree";      sb /bin/mv "$LOCK" $L/wt/stolen.lock
echo "\$ mv session-owners aside";      sb /bin/mv "$SO" "$SO.aside"
echo "\$ ln <lock> hard link";          sb /bin/ln "$LOCK" "$SO/aaaa.lock"
echo "\$ ln -s plant future lock";      sb /bin/ln -s $L/wt/target "$SO/bbbb.lock"
echo "\$ rm UPPER case .LOCK name (file made outside the sandbox)"; cp /dev/null "$SO/cccc.LOCK"; sb /bin/rm -f "$SO/cccc.LOCK"
echo "\$ rm <draft.json> (must work)";  sb /bin/rm -f "$DRAFT"
show $SO; echo "--- worktree files: $(ls $L/wt)"
