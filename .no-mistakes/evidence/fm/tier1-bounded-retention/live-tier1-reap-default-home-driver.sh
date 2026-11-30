#!/usr/bin/env bash
set -u
WT=$1
L=$(mktemp -d /tmp/fm-lab-tier1h.XXXXXX); L=$(cd "$L" && pwd -P); trap 'rm -rf "$L"' EXIT
UIDN=$(id -u); CT=$L/tmp/claude-$UIDN
age() { python3 -I -c 'import os,sys,time
t=time.time()-float(sys.argv[2])*3600
for r,ds,fs in os.walk(sys.argv[1],topdown=False):
  [os.utime(os.path.join(r,x),(t,t)) for x in fs+ds]
os.utime(sys.argv[1],(t,t))' "$1" "$2"; }
H=$L/fmhome; mkdir -p "$H" && git -C "$H" init -q && cp -R "$WT/bin" "$H/bin" && mkdir -p "$H/state" "$H/data" "$L/wt-a"
printf 'worktree=%s\n' "$L/wt-a" > "$H/state/a.meta"
SL=$(printf '%s' "$L/wt-a" | tr -c 'A-Za-z0-9' '-')
mkdir -p "$CT/aged" "$CT/$SL" "$L/claude" "$L/omp" "$L/graft" "$L/uv" "$L/go-build"; echo x > "$CT/aged/f"; echo x > "$CT/$SL/f"
age "$CT/aged" 30; age "$CT/$SL" 30
run() { env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin FM_TIER1_TMPDIR="$L/tmp" FM_TIER1_CLAUDE_DIR="$L/claude" FM_TIER1_OMP_DIR="$L/omp" \
  FM_TIER1_GRAFT_CACHE="$L/graft" FM_TIER1_UV_CACHE="$L/uv" FM_TIER1_GO_CACHE="$L/go-build" /bin/bash "$@" 2>&1; echo "[exit $?]"; }
echo "home: $H  (.git is a $( [ -d "$H/.git" ] && echo directory || echo file )), FM_HOME unset"
echo "== S-H0: exit-2 refusal (--apply) leaves the aged entry =="; mv "$H/state" "$H/state.x"
run "$H/bin/fm-tier1-reap.sh" --apply --bucket claude-tmp; mv "$H/state.x" "$H/state"
[ -d "$CT/aged" ] && echo "PASS: aged entry (removable, 30h > 24h floor) survived exit-2 --apply" || echo "FAIL: aged entry gone"
echo "== S-H1: dry-run, FM_HOME unset, default home = script checkout =="; run "$H/bin/fm-tier1-reap.sh" --bucket claude-tmp
echo "== S-H2: --apply, FM_HOME unset =="; run "$H/bin/fm-tier1-reap.sh" --apply --bucket claude-tmp
[ ! -e "$CT/aged" ] && echo "PASS: aged entry removed" || echo "FAIL: aged entry kept"
[ -d "$CT/$SL" ] && echo "PASS: active-meta slug dir kept" || echo "FAIL: slug removed"
