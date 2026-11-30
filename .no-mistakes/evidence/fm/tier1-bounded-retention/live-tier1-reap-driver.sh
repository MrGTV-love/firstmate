#!/usr/bin/env bash
# Live driver for bin/fm-tier1-reap.sh against a disposable lab, using the REAL
# ps and lsof (no FM_TIER1_PS_CMD / FM_TIER1_LSOF_CMD fakes) except where named.
set -u
WT=$1          # worktree root
EV=$2          # evidence dir
REAP=$WT/bin/fm-tier1-reap.sh
L=$(mktemp -d /tmp/fm-lab-tier1.XXXXXX)
L=$(cd "$L" && pwd -P)   # /private/tmp/...
LT=${L#/private}         # /tmp/... alias spelling
UIDN=$(id -u)
PIDS=()
cleanup() { for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$L"; }
trap cleanup EXIT
FAIL=0
ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; FAIL=1; }
chk()  { if eval "$1"; then ok "$2"; else bad "$2"; fi; }

age_tree() { # <path> <hours>  bottom-up, files+dirs, no symlink follow
  python3 -I -c '
import os, sys, time
p, h = sys.argv[1], float(sys.argv[2]); t = time.time() - h*3600
def u(x):
    try: os.utime(x, (t, t), follow_symlinks=False)
    except (NotImplementedError, OSError): pass
if os.path.isdir(p) and not os.path.islink(p):
    for root, dirs, files in os.walk(p, topdown=False):
        for f in files: u(os.path.join(root, f))
        for d in dirs: u(os.path.join(root, d))
u(p)' "$1" "$2"
}
age_secs() { python3 -I -c 'import os,sys,time; t=time.time()-int(sys.argv[2]); os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

# Containment wrapper: every run points every bucket root at the lab.
reap() { # <fm_home or ''> [args...]
  local home=$1; shift
  local v
  for v in "$L/tmp" "$L/claude" "$L/omp" "$L/graft" "$L/uv" "$L/go-build"; do
    case "$v" in "$L"/*) ;; *) echo "CONTAINMENT VIOLATION $v"; exit 99 ;; esac
  done
  local -a envs=(FM_TIER1_TMPDIR="$L/tmp" FM_TIER1_CLAUDE_DIR="$L/claude" FM_TIER1_OMP_DIR="$L/omp"
    FM_TIER1_GRAFT_CACHE="$L/graft" FM_TIER1_UV_CACHE="$L/uv" FM_TIER1_GO_CACHE="$L/go-build"
    PATH="${REAP_PATH:-$L/shim:/usr/bin:/bin:/usr/sbin:/sbin}" HOME="$HOME")
  [ -n "$home" ] && envs+=(FM_HOME="$home")
  [ -n "${REAP_PS_CMD:-}" ] && envs+=(FM_TIER1_PS_CMD="$REAP_PS_CMD")
  [ -n "${REAP_DATA:-}" ] && envs+=(FM_DATA_OVERRIDE="$REAP_DATA")
  env -i "${envs[@]}" /bin/bash "${REAP_BIN:-$REAP}" "$@" 2>&1
}

snapshot() { (cd "$L" && find . -path ./shim -prune -o -path ./ready -prune -o -print | LC_ALL=C sort) ; }

########## Build the lab world ##########
H=$L/home
CT=$L/tmp/claude-$UIDN
J=$L/claude/jobs
T=$L/claude/logs/harness-telemetry
O=$L/omp/agent/sessions/proj
G=$L/graft/projects
GO=$L/go-build
mkdir -p "$H/state" "$H/data" "$CT" "$J" "$T" "$O" "$G" "$GO" "$L/uv" "$L/shim" "$L/ready" "$L/canary" \
  "$L/wt-active" "$L/sm-home/state" "$L/sm-wt"
cat > "$L/shim/uv" <<SH
#!/bin/sh
echo "uv \$*" >> "$L/uv-invoked.log"
SH
chmod +x "$L/shim/uv"
echo precious > "$L/canary/precious.txt"
SID=11111111-2222-4333-8444-555555555555
slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '-'; }
printf 'worktree=%s\ntasktmp=%s\nclaude_session_id=%s\n' "$L/wt-active" "$CT/tasktmp-x" "$SID" > "$H/state/t1.meta"
printf '{"task_session_file":"%s","current_session_file":null}\n' "$O/D.jsonl" > "$H/state/t2.omp-session.json"
printf -- '- mate-1 - local lab mate (home: %s; scope: lab; projects: p1; added 2026-11-01)\n' "$L/sm-home" > "$H/data/secondmates.md"
printf 'worktree=%s\n' "$L/sm-wt" > "$L/sm-home/state/s.meta"

# claude-tmp
for d in old-eligible young proj-a proj-ab held "$(slug "$L/wt-active")" tasktmp-x "$(slug "$L/sm-wt")" \
    com.apple.launchd.lab tmux-lab gitdir/.git slotdir sockdir dbdir encl/data noted; do mkdir -p "$CT/$d"; done
echo x > "$CT/old-eligible/a.log"; echo x > "$CT/young/a.log"; echo x > "$CT/proj-a/f"; echo x > "$CT/proj-ab/f"
echo x > "$CT/held/file.log"; : > "$CT/slotdir/.fm-slot-owner"; echo x > "$CT/dbdir/state.db-wal"
echo x > "$CT/cache.sqlite3"; echo x > "$CT/captain-notes.md"; echo x > "$CT/noted/decision-log.md"
mkfifo "$CT/fifo"; ln -s "$L/canary" "$CT/link"
python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.bind' "$CT/sock"
python3 -I -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$CT/sockdir/inner.sock"
# claude-jobs
mkdir -p "$J/job-old" "$J/job-$SID"; echo x > "$J/job-old/out"; echo x > "$J/job-$SID/out"
# telemetry
echo x > "$T/old.jsonl"; echo x > "$T/recent.jsonl"
# omp groups
for s in A B C D; do echo "$s" > "$O/$s.jsonl"; mkdir -p "$O/$s"; echo blob > "$O/$s/blob"; : > "$O/.$s.jsonl.lock.os"; done
# graft / go / uv
mkdir -p "$G/dead" "$G/cachedb"; echo x > "$G/dead/index.bin"; echo x > "$G/cachedb/judgment-cache.db"
mkdir -p "$GO/ab" "$GO/zz"; echo x > "$GO/ab/obj"; echo x > "$GO/zz/obj"; echo x > "$GO/README"
echo keep-uv > "$L/uv/entry.bin"

# Ages (last step, bottom-up).
for e in "$CT"/* "$CT"/.[!.]*; do [ -e "$e" ] || [ -L "$e" ] && age_tree "$e" 30; done
age_tree "$CT/young" 1
age_tree "$J" 30; age_tree "$T/old.jsonl" 60; age_tree "$T/recent.jsonl" 30
for s in A C D; do age_tree "$O/$s.jsonl" 200; age_tree "$O/$s" 200; age_tree "$O/.$s.jsonl.lock.os" 200; done
age_tree "$O/B.jsonl" 96; age_tree "$O/B" 240; age_tree "$O/.B.jsonl.lock.os" 240
age_tree "$G" 60; age_tree "$GO" 60; age_tree "$L/uv" 60

# Real holders. ps holder names proj-ab (alias /tmp spelling) in argv; lsof holders get paths via env only.
python3 -I -c 'import time; time.sleep(900)' "$LT/tmp/claude-$UIDN/proj-ab" & PIDS+=($!)
HOLD="$CT/held/file.log" READY="$L/ready/held" python3 -I -c 'import os,time; f=open(os.environ["HOLD"]); open(os.environ["READY"],"w").close(); time.sleep(900)' & PIDS+=($!)
HOLD="$O/.C.jsonl.lock.os" READY="$L/ready/omp" python3 -I -c 'import os,time; f=open(os.environ["HOLD"]); open(os.environ["READY"],"w").close(); time.sleep(900)' & PIDS+=($!)
for i in $(seq 1 50); do [ -e "$L/ready/held" ] && [ -e "$L/ready/omp" ] && ps -ax -o args= | grep -q "claude-$UIDN/proj-ab" && break; sleep 0.1; done

echo "=== lab: $L (uid $UIDN) ==="
echo "=== holder processes (real) ==="; ps -o pid=,args= -p "$(IFS=,; echo "${PIDS[*]}")"
echo "=== lsof (real) on held files ==="; lsof -n -P -F n 2>/dev/null | grep -E "^n($CT/held|$O/\.C)" | sort -u

########## S-A1 dry-run ##########
echo; echo "############ S-A1: default dry-run, real ps/lsof ############"
before=$(snapshot)
out=$(reap "$H"); rc=$?
echo "$out"; echo "[exit $rc]"
after=$(snapshot)
chk '[ "$rc" = 0 ]' "dry-run exit 0"
chk '[ "$before" = "$after" ]' "dry-run changed nothing on disk (recursive listing identical)"
expect() { # <out> <line>
  if printf '%s\n' "$1" | grep -qxF -- "$2"; then ok "line: $2"; else bad "missing line: $2"; fi
}
for k in "would-remove claude-tmp $CT/old-eligible age>=24h" "would-remove claude-tmp $CT/proj-a age>=24h" \
  "kept claude-tmp $CT/proj-ab reason=active-ps" "kept claude-tmp $CT/held reason=open-handle" \
  "kept claude-tmp $CT/young reason=young-or-unreadable" \
  "kept claude-tmp $CT/$(slug "$L/wt-active") reason=active-meta" "kept claude-tmp $CT/tasktmp-x reason=active-meta" \
  "kept claude-tmp $CT/$(slug "$L/sm-wt") reason=active-meta" \
  "kept claude-tmp $CT/com.apple.launchd.lab reason=daemon-protected" "kept claude-tmp $CT/tmux-lab reason=daemon-protected" \
  "kept claude-tmp $CT/gitdir reason=git-or-slot" "kept claude-tmp $CT/slotdir reason=git-or-slot" \
  "kept claude-tmp $CT/dbdir reason=sqlite-db" "kept claude-tmp $CT/cache.sqlite3 reason=sqlite-db" \
  "kept claude-tmp $CT/captain-notes.md reason=operational-record" "kept claude-tmp $CT/noted reason=operational-record" \
  "kept claude-tmp $CT/sock reason=special-file" "kept claude-tmp $CT/fifo reason=special-file" \
  "kept claude-tmp $CT/link reason=special-file" "kept claude-tmp $CT/sockdir reason=contains-special-file" \
  "would-remove claude-jobs $J/job-old age>=24h" "kept claude-jobs $J/job-$SID reason=active-meta" \
  "would-remove claude-telemetry $T/old.jsonl age>=48h" "kept claude-telemetry $T/recent.jsonl reason=young-or-unreadable" \
  "would-remove omp-sessions $O/A.jsonl age>=168h" "would-remove omp-sessions $O/A age>=168h" "would-remove omp-sessions $O/.A.jsonl.lock.os age>=168h" \
  "kept omp-sessions $O/B.jsonl reason=young-or-unreadable" "kept omp-sessions $O/B reason=young-or-unreadable" "kept omp-sessions $O/.B.jsonl.lock.os reason=young-or-unreadable" \
  "kept omp-sessions $O/C.jsonl reason=open-handle" "kept omp-sessions $O/C reason=open-handle" "kept omp-sessions $O/.C.jsonl.lock.os reason=open-handle" \
  "kept omp-sessions $O/D.jsonl reason=active-meta" "kept omp-sessions $O/D reason=active-meta" "kept omp-sessions $O/.D.jsonl.lock.os reason=active-meta" \
  "would-remove graft-projects $G/dead age>=48h" "kept graft-projects $G/cachedb reason=sqlite-db" \
  "would-remove go-build-cache $GO/ab age>=48h"; do expect "$out" "$k"; done
chk '! printf "%s\n" "$out" | grep -qE "go-build/(zz|README)"' "go-build non-hex entries (zz, README) are not touched"
chk 'printf "%s\n" "$out" | grep -q "^advisory uv-cache $L/uv size_kb=[0-9]* run: uv cache prune --cache-dir $L/uv"' "uv-cache advisory line printed"
DRY_WR=$(printf '%s\n' "$out" | awk '$1=="would-remove"{print $3}' | LC_ALL=C sort)

########## S-A2 apply ##########
echo; echo "############ S-A2: --apply, real ps/lsof re-verified before each delete ############"
out=$(reap "$H" --apply); rc=$?
echo "$out"; echo "[exit $rc]"
chk '[ "$rc" = 0 ]' "apply exit 0"
APPLY_RM=$(printf '%s\n' "$out" | awk '$1=="removed"{print $3}' | LC_ALL=C sort)
chk '[ "$DRY_WR" = "$APPLY_RM" ]' "apply removed exactly the dry-run would-remove set"
for p in $APPLY_RM; do [ ! -e "$p" ] && [ ! -L "$p" ] || bad "still exists after removed: $p"; done
for p in $(printf '%s\n' "$out" | awk '$1=="kept"{print $3}'); do [ -e "$p" ] || [ -L "$p" ] || bad "kept path missing: $p"; done
ok "every removed path is gone and every kept path exists (checked above, FAIL lines would show)"
chk '[ -f "$L/canary/precious.txt" ]' "symlink target canary survived"
chk '[ -f "$L/uv/entry.bin" ]' "uv cache file survived (advisory only)"
chk '[ ! -e "$L/uv-invoked.log" ]' "uv binary never invoked (PATH-first shim logged nothing)"
chk '[ -f "$GO/zz/obj" ] && [ -f "$GO/README" ]' "go-build non-hex entries survive"

########## S-B protected root enclosing ##########
echo; echo "############ S-B: candidate that encloses a protected root (FM_DATA_OVERRIDE inside it) ############"
mkdir -p "$CT/encl/data"; echo x > "$CT/encl/data/f"; age_tree "$CT/encl" 30
out=$(REAP_DATA="$CT/encl/data" reap "$H" --apply --bucket claude-tmp); rc=$?
printf '%s\n' "$out" | grep -E "encl|^\[" ; echo "[exit $rc]"
expect "$out" "kept claude-tmp $CT/encl reason=protected-root"
chk '[ -d "$CT/encl/data" ]' "enclosing dir survived --apply"

########## S-C age floor boundary + arg validation ##########
echo; echo "############ S-C: age floor (>=6h, 1-minute -mmin margin) and argument validation ############"
echo x > "$T/edge-under.jsonl"; age_secs "$T/edge-under.jsonl" $((6*3600+30))
echo x > "$T/edge-over.jsonl";  age_secs "$T/edge-over.jsonl" $((6*3600+125))
out=$(reap "$H" --bucket claude-telemetry --min-age-hours 6); rc=$?
echo "$out"; echo "[exit $rc]"
expect "$out" "kept claude-telemetry $T/edge-under.jsonl reason=young-or-unreadable"
expect "$out" "would-remove claude-telemetry $T/edge-over.jsonl age>=6h"
for a in "--min-age-hours 5" "--min-age-hours 024" "--min-age-hours 99999999999999999999" "--min-age-hours abc" \
         "--session-age-hours 23" "--session-age-hours 024" "--session-age-hours 1234567" "--bucket nope"; do
  # shellcheck disable=SC2086
  out=$(reap "$H" --apply $a); rc=$?
  echo "\$ fm-tier1-reap.sh --apply $a -> [exit $rc] $(printf '%s' "$out" | head -1)"
  chk '[ "$rc" = 2 ]' "invalid '$a' exits 2"
done
chk '[ -f "$T/edge-over.jsonl" ]' "nothing removed by any invalid-argument --apply run"

########## S-D fail-closed exit 3 ##########
echo; echo "############ S-D: ps/lsof failure fails closed with exit 3 (with --apply) ############"
out=$(REAP_PATH="$L/shim:/usr/bin:/bin" reap "$H" --apply --bucket claude-telemetry --min-age-hours 6); rc=$?
echo "(lsof absent from PATH)"; echo "$out"; echo "[exit $rc]"
chk '[ "$rc" = 3 ]' "missing lsof exits 3"
expect "$out" "kept claude-telemetry $T/edge-over.jsonl reason=lsof-failed"
mkdir -p "$L/badps"; printf '#!/bin/sh\necho "ps: simulated failure" >&2\nexit 1\n' > "$L/badps/ps"; chmod +x "$L/badps/ps"
out=$(REAP_PATH="$L/badps:$L/shim:/usr/bin:/bin:/usr/sbin" reap "$H" --apply --bucket claude-telemetry --min-age-hours 6); rc=$?
echo "(ps on PATH exits 1)"; echo "$out"; echo "[exit $rc]"
chk '[ "$rc" = 3 ]' "failing ps exits 3"
expect "$out" "kept claude-telemetry $T/edge-over.jsonl reason=ps-failed"
chk '[ -f "$T/edge-over.jsonl" ]' "eligible entry survived both exit-3 runs"

########## S-E refusals exit 2 ##########
echo; echo "############ S-E: record-loading refusals exit 2 before any bucket (with --apply) ############"
mkdir -p "$L/nostate"
out=$(reap "$L/nostate" --apply); rc=$?; echo "missing state dir -> [exit $rc] $out"; chk '[ "$rc" = 2 ]' "missing state dir exits 2"
cp "$H/state/t2.omp-session.json" "$L/t2.bak"; echo '{not json' > "$H/state/t2.omp-session.json"
out=$(reap "$H" --apply); rc=$?; echo "unparseable omp-session.json -> [exit $rc] $out"; chk '[ "$rc" = 2 ]' "unparseable .omp-session.json exits 2"
cp "$L/t2.bak" "$H/state/t2.omp-session.json"
mv "$L/sm-home" "$L/sm-home.gone"
out=$(reap "$H" --apply); rc=$?; echo "registered secondmate home missing -> [exit $rc] $out"; chk '[ "$rc" = 2 ]' "unavailable registered secondmate exits 2"
mv "$L/sm-home.gone" "$L/sm-home"
echo sm > "$L/sm-home/.fm-secondmate-home"
out=$(reap "$L/sm-home" --apply); rc=$?; echo "secondmate home without parent binding -> [exit $rc] $out"; chk '[ "$rc" = 2 ]' "secondmate without parent binding exits 2"
# Linked git worktree WITH a state/ dir, FM_HOME unset.
( cd "$L" && git init -q repo && cd repo && git -c user.email=lab@lab -c user.name=lab commit -q --allow-empty -m init && git worktree add -q "$L/linked" ) >/dev/null 2>&1
mkdir -p "$L/linked/bin" "$L/linked/state"
for f in fm-tier1-reap.sh fm-secondmate-registry-lib.sh fm-wake-lib.sh fm-path-lib.sh fm-secondmate-parent-lib.sh; do cp "$WT/bin/$f" "$L/linked/bin/"; done
out=$(REAP_BIN="$L/linked/bin/fm-tier1-reap.sh" reap "" --apply); rc=$?
echo "linked worktree with state/, FM_HOME unset -> [exit $rc] $out"; chk '[ "$rc" = 2 ]' "linked worktree default home exits 2 even with state/"
chk '[ -f "$T/edge-over.jsonl" ]' "eligible entry survived every exit-2 --apply run"

########## S-F run from a secondmate home ##########
echo; echo "############ S-F: run from a secondmate home loads the primary's records ############"
printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$H" > "$L/sm-home/.fm-secondmate-parent"
out=$(reap "$L/sm-home" --bucket claude-tmp --bucket claude-jobs); rc=$?
echo "$out" | grep -E "active-meta|^would" ; echo "[exit $rc]"
chk '[ "$rc" = 0 ]' "secondmate-home run exit 0"
expect "$out" "kept claude-tmp $CT/$(slug "$L/wt-active") reason=active-meta"
expect "$out" "kept claude-jobs $J/job-$SID reason=active-meta"
expect "$out" "kept claude-tmp $CT/$(slug "$L/sm-wt") reason=active-meta"

########## S-G late open caught by pre-remove re-verify ##########
echo; echo "############ S-G: handle opened AFTER the first lsof snapshot is caught by the pre-remove recheck ############"
rm -f "$T/edge-under.jsonl" "$T/recent.jsonl"
LATE="$T/late.jsonl"; echo x > "$LATE"; age_tree "$LATE" 60
TRIG="$L/ready/trigger"; ACK="$L/ready/ack"
HOLD="$LATE" TRIG="$TRIG" READY="$ACK" python3 -I -c '
import os,time
while not os.path.exists(os.environ["TRIG"]): time.sleep(0.02)
f=open(os.environ["HOLD"]); open(os.environ["READY"],"w").close(); time.sleep(900)' & PIDS+=($!)
cat > "$L/pswrap.sh" <<SH
#!/bin/sh
# Sync hook only: on the 2nd ps call (the pre-remove recheck) signal the holder
# to open the file, wait for its ack, then run the REAL ps.
n=\$(cat "$L/ps.count" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n > "$L/ps.count"
if [ "\$n" -eq 2 ]; then : > "$TRIG"; i=0; while [ ! -e "$ACK" ] && [ \$i -lt 200 ]; do sleep 0.05; i=\$((i+1)); done; fi
LC_ALL=C ps -ax -o args=
SH
chmod +x "$L/pswrap.sh"
lsof -n -P -F n 2>/dev/null | grep -c "^n$LATE" | sed 's/^/lsof handles on late.jsonl before run: /'
out=$(REAP_PS_CMD="$L/pswrap.sh" reap "$H" --apply --bucket claude-telemetry); rc=$?
echo "$out"; echo "[exit $rc] ps calls: $(cat "$L/ps.count")"
expect "$out" "kept claude-telemetry $LATE reason=open-handle"
chk '[ -f "$LATE" ]' "late-opened file survived --apply"

echo; [ "$FAIL" = 0 ] && echo "ALL LIVE CHECKS PASSED" || echo "SOME LIVE CHECKS FAILED"
exit "$FAIL"
