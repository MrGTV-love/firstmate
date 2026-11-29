#!/usr/bin/env bash
# Live driver: runs the real bin/fm-tier1-reap.sh against a disposable world,
# using the REAL system ps and lsof (no FM_TIER1_PS_CMD / FM_TIER1_LSOF_CMD stubs)
# except in the explicit fault-injection scenarios.
set -u
REPO=$1
REAP="$REPO/bin/fm-tier1-reap.sh"
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-tier1-live.XXXXXX")
W=$(cd -P "$W" && pwd -P)
PIDS=()
W2=
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$W"; [ -z "$W2" ] || rm -rf "$W2"; }
trap cleanup EXIT

age() { python3 -c 'import os,sys,time; t=time.time()-float(sys.argv[2]); os.utime(sys.argv[1],(t,t),follow_symlinks=False)' "$1" "$2"; }
ageh() { age "$1" "$(($2*3600))"; }
agetree() { find "$1" -depth -print0 | while IFS= read -r -d '' f; do age "$f" "$2"; done; }

mkdir -p "$W"/{home/state,home/data,home/config,tmp/claude-999,claude/jobs,claude/logs/harness-telemetry,omp/agent/sessions,graft/projects,uv,go-build,sm-home/state,fakebin}

reap() {
  env FM_HOME="$W/home" FM_STATE_OVERRIDE="$W/home/state" FM_DATA_OVERRIDE="$W/home/data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$W/tmp" FM_TIER1_CLAUDE_DIR="$W/claude" \
    FM_TIER1_OMP_DIR="$W/omp" FM_TIER1_GRAFT_CACHE="$W/graft" FM_TIER1_UV_CACHE="$W/uv" \
    FM_TIER1_GO_CACHE="$W/go-build" "$@"
}
sect() { printf '\n===== %s =====\n' "$1"; }
show() { printf '$ %s\n' "$*"; }
exists() { if [ -e "$1" ] || [ -L "$1" ]; then echo "  present: ${1#$W/}"; else echo "  GONE:    ${1#$W/}"; fi; }

H=3600
# ---------- fixtures ----------
# claude-tmp (24h)
mkdir -p "$W/tmp/claude-999/old-proj"; echo x > "$W/tmp/claude-999/old-proj/a.log"; agetree "$W/tmp/claude-999/old-proj" $((30*H))
mkdir -p "$W/tmp/claude-999/young-proj"; echo x > "$W/tmp/claude-999/young-proj/a.log"; agetree "$W/tmp/claude-999/young-proj" $((2*H))
# active-meta via claude slug of a worktree in primary state
ACTIVE_WT=/Users/someone/wt/active-task
SLUG=$(printf '%s' "$ACTIVE_WT" | tr -c 'A-Za-z0-9' '-')
mkdir -p "$W/tmp/claude-999/$SLUG"; echo x > "$W/tmp/claude-999/$SLUG/a"; agetree "$W/tmp/claude-999/$SLUG" $((30*H))
printf 'worktree=%s\n' "$ACTIVE_WT" > "$W/home/state/task-a.meta"
# active-meta via secondmate home state (session id)
printf 'claude_session_id=sess-sm-1234\n' > "$W/sm-home/state/sm-task.meta"
printf -- '- mate-1 - local test mate (home: %s; scope: test scope; projects: p1; added 2026-11-01)\n' "$W/sm-home" > "$W/home/data/secondmates.md"
mkdir -p "$W/claude/jobs/job-sess-sm-1234"; echo x > "$W/claude/jobs/job-sess-sm-1234/o"; agetree "$W/claude/jobs/job-sess-sm-1234" $((30*H))

# claude-jobs (24h): plain old, real-ps exact boundary pair, real-lsof open handle, protections
for d in old-job busy short short-longer openfile sock fifo symlinked gitrepo slotted wal sqlitey record nested-record; do
  mkdir -p "$W/claude/jobs/$d"; echo x > "$W/claude/jobs/$d/f"
done
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$W/claude/jobs/sock/s.sock"
mkfifo "$W/claude/jobs/fifo/p"
ln -s /etc/hosts "$W/claude/jobs/symlinked/link"
mkdir "$W/claude/jobs/gitrepo/.git"
: > "$W/claude/jobs/slotted/.fm-slot-owner"
: > "$W/claude/jobs/wal/state.db-wal"
: > "$W/claude/jobs/sqlitey/cache.sqlite3"
: > "$W/claude/jobs/nested-record/captain-notes.md"
mv "$W/claude/jobs/record" "$W/claude/jobs/decision-log"
ln -s "$W/claude/jobs/old-job" "$W/claude/jobs/top-symlink"
for d in "$W"/claude/jobs/*; do [ -L "$d" ] || agetree "$d" $((30*H)); done
age "$W/claude/jobs/top-symlink" $((30*H))

# claude-telemetry (48h)
echo t > "$W/claude/logs/harness-telemetry/old.jsonl"; ageh "$W/claude/logs/harness-telemetry/old.jsonl" 60
echo t > "$W/claude/logs/harness-telemetry/mid.jsonl"; ageh "$W/claude/logs/harness-telemetry/mid.jsonl" 30

# omp-sessions (168h): idle ancient group, live group (jsonl held open), young group w/ old parts
P="$W/omp/agent/sessions/-proj"
mkdir -p "$P/ancient" "$P/live" "$P/young"
for s in ancient live young; do echo "{}" > "$P/$s.jsonl"; echo b > "$P/$s/blob"; : > "$P/.$s.jsonl.lock.os"; done
agetree "$P/ancient" $((200*H)); ageh "$P/ancient.jsonl" 200; ageh "$P/.ancient.jsonl.lock.os" 200
agetree "$P/live" $((200*H)); ageh "$P/live.jsonl" 200; ageh "$P/.live.jsonl.lock.os" 200
agetree "$P/young" $((300*H)); ageh "$P/young.jsonl" 96; ageh "$P/.young.jsonl.lock.os" 300
# orphan lock (no jsonl) old
: > "$P/.orphan.jsonl.lock.os"; ageh "$P/.orphan.jsonl.lock.os" 200

# graft (48h)
mkdir -p "$W/graft/projects/dead-wt"; echo i > "$W/graft/projects/dead-wt/idx"; agetree "$W/graft/projects/dead-wt" $((60*H))
# uv advisory
echo u > "$W/uv/entry.bin"; agetree "$W/uv" $((60*H))
# go-build (48h): hex buckets only
mkdir -p "$W/go-build/ab" "$W/go-build/zz"; echo o > "$W/go-build/ab/o"; echo o > "$W/go-build/zz/o"; : > "$W/go-build/README"; : > "$W/go-build/trim.txt"
agetree "$W/go-build" $((60*H))

# ---------- real processes ----------
# real ps: a process whose argv names .../jobs/busy, and one naming .../jobs/short-longer (sibling prefix of "short")
# python keeps its argv (no exec replacement), so the path stays visible to ps
python3 -c 'import time; time.sleep(900)' "$W/claude/jobs/busy" & PIDS+=($!)
python3 -c 'import time; time.sleep(900)' "$W/claude/jobs/short-longer/x" & PIDS+=($!)
# real lsof: hold a file open in jobs/openfile and the live OMP session jsonl
# path passed by env var only, so ONLY lsof (not ps argv) can see these handles
FMP="$W/claude/jobs/openfile/f" python3 -c 'import os,time; f=open(os.environ["FMP"]); time.sleep(900)' & PIDS+=($!)
FMP="$P/live.jsonl" python3 -c 'import os,time; f=open(os.environ["FMP"]); time.sleep(900)' & PIDS+=($!)
echo "-- real ps rows naming the world (argv):"; ps -ax -o pid=,args= | grep -F "$W" | grep -v grep | sed "s#$W#<W>#g"
echo "-- real lsof rows naming the world (open handles):"; lsof -n -P -w -F pn 2>/dev/null | grep -F "n$W" | sed "s#$W#<W>#g"
sleep 1

sect "S1 dry-run is the default (real ps + real lsof)"
find "$W/claude" "$W/tmp" "$W/omp" "$W/graft" "$W/go-build" "$W/uv" -mindepth 1 | wc -l | sed 's/^/  entries on disk BEFORE dry-run: /'
show "fm-tier1-reap.sh   # no --apply"
reap bash "$REAP"; echo "exit=$?"
echo "-- after dry-run, every fixture still exists:"
find "$W/claude" "$W/tmp" "$W/omp" "$W/graft" "$W/go-build" "$W/uv" -mindepth 1 | wc -l | sed 's/^/  entries on disk AFTER dry-run: /'
exists "$W/claude/jobs/old-job"; exists "$P/ancient.jsonl"

sect "S2 --apply (real ps + real lsof)"
show "fm-tier1-reap.sh --apply"
reap bash "$REAP" --apply; echo "exit=$?"
echo "-- on-disk state after apply:"
for p in tmp/claude-999/old-proj tmp/claude-999/young-proj "tmp/claude-999/$SLUG" claude/jobs/job-sess-sm-1234 \
  claude/jobs/old-job claude/jobs/busy claude/jobs/short claude/jobs/short-longer claude/jobs/openfile \
  claude/jobs/sock claude/jobs/fifo claude/jobs/symlinked claude/jobs/top-symlink claude/jobs/gitrepo claude/jobs/slotted \
  claude/jobs/wal claude/jobs/sqlitey claude/jobs/decision-log claude/jobs/nested-record \
  claude/logs/harness-telemetry/old.jsonl claude/logs/harness-telemetry/mid.jsonl \
  omp/agent/sessions/-proj/ancient.jsonl omp/agent/sessions/-proj/ancient omp/agent/sessions/-proj/.ancient.jsonl.lock.os \
  omp/agent/sessions/-proj/live.jsonl omp/agent/sessions/-proj/live omp/agent/sessions/-proj/.live.jsonl.lock.os \
  omp/agent/sessions/-proj/young.jsonl omp/agent/sessions/-proj/young omp/agent/sessions/-proj/.young.jsonl.lock.os \
  omp/agent/sessions/-proj/.orphan.jsonl.lock.os \
  graft/projects/dead-wt uv/entry.bin go-build/ab go-build/zz go-build/README go-build/trim.txt; do exists "$W/$p"; done

sect "S3 enclosing protected root: FM data dir lives inside a bucket entry"
mkdir -p "$W/claude/jobs/encloser/fmdata"; echo x > "$W/claude/jobs/encloser/fmdata/f"; agetree "$W/claude/jobs/encloser" $((30*H))
show "FM_DATA_OVERRIDE=<jobs>/encloser/fmdata fm-tier1-reap.sh --apply --bucket claude-jobs"
reap env FM_DATA_OVERRIDE="$W/claude/jobs/encloser/fmdata" bash "$REAP" --apply --bucket claude-jobs | grep encloser; exists "$W/claude/jobs/encloser"

sect "S4 age floor + 1-minute find -mmin rounding margin at --min-age-hours 6"
mkdir -p "$W/claude/jobs/under6h" "$W/claude/jobs/over6h"
echo x > "$W/claude/jobs/under6h/f"; echo x > "$W/claude/jobs/over6h/f"
agetree "$W/claude/jobs/under6h" $((6*H-30)); agetree "$W/claude/jobs/over6h" $((6*H+90))
show "fm-tier1-reap.sh --apply --bucket claude-jobs --min-age-hours 6   # under6h = 5h59m30s, over6h = 6h01m30s"
reap bash "$REAP" --apply --bucket claude-jobs --min-age-hours 6 | grep -E 'under6h|over6h'
exists "$W/claude/jobs/under6h"; exists "$W/claude/jobs/over6h"

sect "S5 invalid age arguments exit 2"
for a in "--min-age-hours 5" "--min-age-hours 06" "--min-age-hours 99999999999999999999" "--min-age-hours abc" \
         "--session-age-hours 23" "--session-age-hours 024" "--session-age-hours 1234567" "--bucket nope"; do
  # shellcheck disable=SC2086
  out=$(reap bash "$REAP" $a 2>&1 >/dev/null); rc=$?; printf '  %-42s exit=%s  %s\n' "$a" "$rc" "$out"
done
out=$(reap bash "$REAP" --min-age-hours 6 --session-age-hours 24 --bucket uv-cache 2>&1); echo "  --min-age-hours 6 --session-age-hours 24 exit=$? (accepted)"

sect "S6 fail closed: ps fails (PATH ps shadowed by a failing ps)"
printf '#!/bin/sh\nexit 1\n' > "$W/fakebin/ps"; chmod +x "$W/fakebin/ps"
mkdir -p "$W/claude/jobs/victim-ps"; echo x > "$W/claude/jobs/victim-ps/f"; agetree "$W/claude/jobs/victim-ps" $((30*H))
show "PATH=<fakebin-with-failing-ps>:\$PATH fm-tier1-reap.sh --apply --bucket claude-jobs"
reap env PATH="$W/fakebin:$PATH" bash "$REAP" --apply --bucket claude-jobs | grep victim-ps; echo "exit=${PIPESTATUS[0]}"
exists "$W/claude/jobs/victim-ps"

sect "S7 fail closed: lsof fails (FM_TIER1_LSOF_CMD=false), real ps"
show "FM_TIER1_LSOF_CMD=false fm-tier1-reap.sh --apply --bucket claude-jobs"
reap env FM_TIER1_LSOF_CMD=false bash "$REAP" --apply --bucket claude-jobs | grep victim-ps; echo "exit=${PIPESTATUS[0]}"
exists "$W/claude/jobs/victim-ps"
echo "-- control: with real ps + real lsof the same entry is removed, exit 0"
reap bash "$REAP" --apply --bucket claude-jobs | grep victim-ps; echo "exit=${PIPESTATUS[0]}"
exists "$W/claude/jobs/victim-ps"

sect "S8 lsof re-verified before delete: file opened after first check is kept"
mkdir -p "$W/claude/jobs/late-open"; echo x > "$W/claude/jobs/late-open/f"; agetree "$W/claude/jobs/late-open" $((30*H))
# First lsof call returns a snapshot without the path; second (pre-remove) call uses real lsof after a real process opens the file.
cat > "$W/fakebin/lsof-late" <<EOF
#!/bin/sh
n=\$(cat "$W/lsof-count" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n > "$W/lsof-count"
if [ \$n -eq 1 ]; then echo p1; echo n/dev/null; exit 0; fi
# simulate a process opening the entry between eligibility and removal
tail -f "$W/claude/jobs/late-open/f" >/dev/null 2>&1 &
echo \$! > "$W/late-pid"; sleep 1
exec lsof -n -P -w -F n
EOF
chmod +x "$W/fakebin/lsof-late"
show "FM_TIER1_LSOF_CMD=<first call clean, second call real lsof after a process opens late-open/f> --apply --bucket claude-jobs"
reap env FM_TIER1_LSOF_CMD="$W/fakebin/lsof-late" bash "$REAP" --apply --bucket claude-jobs | grep late-open
kill "$(cat "$W/late-pid")" 2>/dev/null
exists "$W/claude/jobs/late-open"

sect "S9 daemon names are kept (top-level and nested)"
mkdir -p "$W/tmp/claude-999/tmux-501" "$W/tmp/claude-999/holder/cc-daemon-x" "$W/tmp/claude-999/com.apple.launchd.abc"
echo x > "$W/tmp/claude-999/tmux-501/f"; echo x > "$W/tmp/claude-999/holder/cc-daemon-x/f"; echo x > "$W/tmp/claude-999/com.apple.launchd.abc/f"
for d in tmux-501 holder com.apple.launchd.abc; do agetree "$W/tmp/claude-999/$d" $((30*H)); done
show "fm-tier1-reap.sh --apply --bucket claude-tmp"
reap bash "$REAP" --apply --bucket claude-tmp | grep -E 'tmux-501|holder|com.apple'
exists "$W/tmp/claude-999/tmux-501"; exists "$W/tmp/claude-999/holder"; exists "$W/tmp/claude-999/com.apple.launchd.abc"

sect "S10 session default 168h floor with 1-minute -mmin margin (group at 167h59m30s kept, 168h01m30s removed)"
Q="$W/omp/agent/sessions/-edge"; mkdir -p "$Q/under" "$Q/over"
for s in under over; do echo "{}" > "$Q/$s.jsonl"; echo b > "$Q/$s/blob"; : > "$Q/.$s.jsonl.lock.os"; : > "$Q/.$s.jsonl.owner.lock"; done
for f in "$Q/under/blob" "$Q/under" "$Q/under.jsonl" "$Q/.under.jsonl.lock.os" "$Q/.under.jsonl.owner.lock"; do age "$f" $((168*H-30)); done
for f in "$Q/over/blob" "$Q/over" "$Q/over.jsonl" "$Q/.over.jsonl.lock.os" "$Q/.over.jsonl.owner.lock"; do age "$f" $((168*H+90)); done
show "fm-tier1-reap.sh --apply --bucket omp-sessions   # default --session-age-hours 168"
reap bash "$REAP" --apply --bucket omp-sessions | grep -- '-edge'
for f in under.jsonl under .under.jsonl.lock.os .under.jsonl.owner.lock over.jsonl over .over.jsonl.lock.os .over.jsonl.owner.lock; do exists "$Q/$f"; done

sect "S11 old OMP group where a process holds ONLY .owner.lock open -> whole group kept (real lsof)"
R="$W/omp/agent/sessions/-lockheld"; mkdir -p "$R/s1"
echo "{}" > "$R/s1.jsonl"; echo b > "$R/s1/blob"; : > "$R/.s1.jsonl.lock.os"; : > "$R/.s1.jsonl.owner.lock"
for f in "$R/s1/blob" "$R/s1" "$R/s1.jsonl" "$R/.s1.jsonl.lock.os" "$R/.s1.jsonl.owner.lock"; do age "$f" $((200*H)); done
FMP="$R/.s1.jsonl.owner.lock" python3 -c 'import os,time; f=open(os.environ["FMP"]); time.sleep(900)' & PIDS+=($!); sleep 1
show "fm-tier1-reap.sh --apply --bucket omp-sessions"
reap bash "$REAP" --apply --bucket omp-sessions | grep -- '-lockheld'
for f in s1.jsonl s1 .s1.jsonl.lock.os .s1.jsonl.owner.lock; do exists "$R/$f"; done

sect "S12 tasktmp= in an active state/*.meta protects that dir"
mkdir -p "$W/claude/jobs/task-scratch"; echo x > "$W/claude/jobs/task-scratch/f"; agetree "$W/claude/jobs/task-scratch" $((30*H))
printf 'tasktmp=%s\n' "$W/claude/jobs/task-scratch" > "$W/home/state/task-b.meta"
show "fm-tier1-reap.sh --apply --bucket claude-jobs   # state/task-b.meta: tasktmp=<jobs>/task-scratch"
reap bash "$REAP" --apply --bucket claude-jobs | grep task-scratch; exists "$W/claude/jobs/task-scratch"

sect "S13 /private/tmp alias: a process naming /tmp/... protects the /private/tmp/... entry (real ps)"
W2=$(mktemp -d /private/tmp/fm-tier1-alias.XXXXXX); mkdir -p "$W2/claude-999/aliased" "$W2/claude-999/unaliased"
echo x > "$W2/claude-999/aliased/f"; echo x > "$W2/claude-999/unaliased/f"
agetree "$W2/claude-999/aliased" $((30*H)); agetree "$W2/claude-999/unaliased" $((30*H))
ALIAS="/tmp/${W2#/private/tmp/}/claude-999/aliased"
python3 -c 'import time; time.sleep(900)' "$ALIAS" & PIDS+=($!); sleep 1
echo "-- real ps row:"; ps -ax -o args= | grep -F "$ALIAS" | grep -v grep
show "FM_TIER1_TMPDIR=$W2 fm-tier1-reap.sh --apply --bucket claude-tmp"
reap env FM_TIER1_TMPDIR="$W2" bash "$REAP" --apply --bucket claude-tmp
exists "$W2/claude-999/aliased"; exists "$W2/claude-999/unaliased"
