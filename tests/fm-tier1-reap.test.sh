#!/usr/bin/env bash
# Behavior tests for bin/fm-tier1-reap.sh (bounded retention for remaining Tier 1
# leak buckets) and every hard safety invariant: age floor (including macOS find
# -mmin rounding boundary), exact-path-boundary ps matching, mid-run ps/lsof
# re-verification, active state/*.meta and *.omp-session.json records from every
# local home (including runs from a secondmate home), fail-closed record loading,
# socket/daemon/nested-symlink protection, live WAL SQLite DB (*.sqlite*) protection, operational
# markdown/record and enclosing protected-root protection, real-layout per-project
# OMP session retention, advisory-only uv cache reporting, and fail-closed ps/lsof.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REAP="$ROOT/bin/fm-tier1-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tier1-reap)

# Set mtime of <path> to <seconds> ago using portable Python (macOS + Linux).
set_age_secs() { # <path> <seconds>
  python3 -c '
import os, sys, time
p, s = sys.argv[1], int(sys.argv[2])
t = time.time() - s
os.utime(p, (t, t))
' "$1" "$2"
}

set_age_hours() { # <path> <hours>
  set_age_secs "$1" "$(($2 * 3600))"
}

make_world() { # <name>
  local w="$TMP_ROOT/$1"
  mkdir -p \
    "$w/home/state" "$w/home/data" "$w/home/config" \
    "$w/tmp/claude-999" \
    "$w/claude/jobs" \
    "$w/claude/logs/harness-telemetry" \
    "$w/omp/agent/sessions" \
    "$w/graft/projects" \
    "$w/uv" \
    "$w/go-build" \
    "$w/bin"
  cat > "$w/bin/uv" <<'SH'
#!/usr/bin/env bash
printf 'uv %s\n' "$*" >> "${FM_TEST_UV_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$w/bin/uv"
  printf '%s\n' "$w"
}

run_reap() { # <world> <ps-cmd> <lsof-cmd> [reap-args...]
  local w=$1 ps_cmd=$2 lsof_cmd=$3
  shift 3
  FM_HOME="$w/home" \
  FM_STATE_OVERRIDE="$w/home/state" \
  FM_DATA_OVERRIDE="$w/home/data" \
  FM_TIER1_UID=999 \
  FM_TIER1_TMPDIR="$w/tmp" \
  FM_TIER1_CLAUDE_DIR="$w/claude" \
  FM_TIER1_OMP_DIR="$w/omp" \
  FM_TIER1_GRAFT_CACHE="$w/graft" \
  FM_TIER1_UV_CACHE="$w/uv" \
  FM_TEST_UV_LOG="$w/uv.log" \
  FM_TIER1_GO_CACHE="$w/go-build" \
  FM_TIER1_PS_CMD="$ps_cmd" \
  FM_TIER1_LSOF_CMD="$lsof_cmd" \
  PATH="$w/bin:$PATH" \
  bash "$REAP" "$@" 2>&1
}

test_dry_run_and_apply_across_all_buckets() {
  local w out rc=0
  w=$(make_world all-buckets)
  mkdir -p "$w/tmp/claude-999/old-proj"
  printf 'x\n' > "$w/tmp/claude-999/old-proj/a.log"
  set_age_hours "$w/tmp/claude-999/old-proj/a.log" 30
  set_age_hours "$w/tmp/claude-999/old-proj" 30

  mkdir -p "$w/claude/jobs/old-job"
  printf 'x\n' > "$w/claude/jobs/old-job/out.txt"
  set_age_hours "$w/claude/jobs/old-job/out.txt" 30
  set_age_hours "$w/claude/jobs/old-job" 30

  printf 'x\n' > "$w/claude/logs/harness-telemetry/old-tel.jsonl"
  set_age_hours "$w/claude/logs/harness-telemetry/old-tel.jsonl" 60

  # Real OMP layout: one project directory holding BOTH a recent (<7d) session
  # whose sibling asset directory is >7d old (must keep BOTH parts!) AND an
  # ancient (>=7d) session with its own >7d sibling directory (must remove BOTH!).
  mkdir -p "$w/omp/agent/sessions/proj-active/recent" "$w/omp/agent/sessions/proj-active/ancient"
  printf 'recent\n' > "$w/omp/agent/sessions/proj-active/recent.jsonl"
  set_age_hours "$w/omp/agent/sessions/proj-active/recent.jsonl" 96
  printf 'old-blob\n' > "$w/omp/agent/sessions/proj-active/recent/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-active/recent/blob.dat" 240
  set_age_hours "$w/omp/agent/sessions/proj-active/recent" 240
  printf 'ancient\n' > "$w/omp/agent/sessions/proj-active/ancient.jsonl"
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient.jsonl" 200
  printf 'ancient-blob\n' > "$w/omp/agent/sessions/proj-active/ancient/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient" 200
  : > "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os" 240
  : > "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock"
  set_age_hours "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock" 240
  : > "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os" 200

  mkdir -p "$w/graft/projects/dead-wt"
  printf 'x\n' > "$w/graft/projects/dead-wt/index.bin"
  set_age_hours "$w/graft/projects/dead-wt/index.bin" 60
  set_age_hours "$w/graft/projects/dead-wt" 60

  # uv-cache is advisory-only: create a file inside it and verify it is never deleted.
  printf 'keep-uv\n' > "$w/uv/entry.bin"
  set_age_hours "$w/uv/entry.bin" 60
  set_age_hours "$w/uv" 60

  mkdir -p "$w/go-build/ab"
  printf 'x\n' > "$w/go-build/ab/obj"
  set_age_hours "$w/go-build/ab/obj" 60
  set_age_hours "$w/go-build/ab" 60
  printf 'keep\n' > "$w/go-build/README"
  set_age_hours "$w/go-build/README" 60

  # Dry-run: prints would-remove / would-run and deletes nothing.
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'") || rc=$?
  expect_code 0 "$rc" "dry-run failed: $out"
  assert_contains "$out" "would-remove claude-tmp $w/tmp/claude-999/old-proj" "dry-run missed claude-tmp"
  assert_contains "$out" "would-remove omp-sessions $w/omp/agent/sessions/proj-active/ancient.jsonl" "dry-run missed ancient omp session in active project"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-active/recent.jsonl reason=young-or-unreadable" "recent omp session was not kept"
  assert_contains "$out" "advisory uv-cache $w/uv" "dry-run did not print uv-cache advisory"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv" "dry-run uv advisory did not target measured cache dir"
  assert_present "$w/tmp/claude-999/old-proj" "dry-run deleted claude-tmp entry"
  assert_present "$w/uv/entry.bin" "dry-run touched advisory uv-cache"
  assert_absent "$w/uv.log" "dry-run invoked uv binary"

  # Apply: removes all eligible entries across the 6 automated buckets, keeps uv-cache untouched, recent session, and README.
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --apply) || rc=$?
  expect_code 0 "$rc" "--apply failed: $out"
  assert_absent "$w/tmp/claude-999/old-proj" "apply did not remove claude-tmp"
  assert_absent "$w/claude/jobs/old-job" "apply did not remove claude-jobs"
  assert_absent "$w/claude/logs/harness-telemetry/old-tel.jsonl" "apply did not remove claude-telemetry"
  assert_absent "$w/omp/agent/sessions/proj-active/ancient.jsonl" "apply did not remove ancient omp session"
  assert_absent "$w/omp/agent/sessions/proj-active/ancient" "apply did not remove ancient omp session sibling dir"
  assert_present "$w/omp/agent/sessions/proj-active/recent.jsonl" "apply removed <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/recent/blob.dat" "apply removed >7d sibling dir of recent <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os" "apply removed >7d lock file of recent <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock" "apply removed >7d owner lock of recent <7d omp session"
  assert_absent "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os" "apply did not remove ancient omp session lock file"
  assert_absent "$w/graft/projects/dead-wt" "apply did not remove graft-projects"
  assert_absent "$w/go-build/ab" "apply did not remove go-build-cache"
  assert_present "$w/go-build/README" "apply removed non-hex go-build README"
  assert_present "$w/uv/entry.bin" "apply mutated advisory-only uv-cache"
  assert_absent "$w/uv.log" "apply invoked uv binary for advisory-only uv-cache"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv" "apply uv advisory did not target measured cache dir"

  # Advisory uv-cache with spaces in path emits shell-quoted --cache-dir.
  mkdir -p "$w/uv cache"
  rc=0
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" FM_DATA_OVERRIDE="$w/home/data" \
    FM_TIER1_UV_CACHE="$w/uv cache" FM_TEST_UV_LOG="$w/uv-space.log" PATH="$w/bin:$PATH" \
    bash "$REAP" --bucket uv-cache --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "space-path uv advisory failed: $out"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv\ cache" "uv advisory did not shell-quote path with spaces"
  assert_absent "$w/uv-space.log" "space-path uv advisory invoked uv"
  pass "dry-run and --apply enforce age floors, real-layout OMP retention, and shell-quoted advisory-only uv-cache across all Tier 1 buckets"
}

test_exact_path_boundary_ps_and_mid_run_lsof_recheck() {
  local w out rc=0 canon_s1 canon_s10 canon_race
  w=$(make_world ps-boundary)
  mkdir -p "$w/tmp/claude-999/slot-1" "$w/tmp/claude-999/slot-10"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  set_age_hours "$w/tmp/claude-999/slot-10" 48
  canon_s1=$(cd "$w/tmp/claude-999/slot-1" && pwd -P)
  canon_s10=$(cd "$w/tmp/claude-999/slot-10" && pwd -P)

  # Process referencing slot-10/work keeps slot-10 and does NOT keep shorter sibling slot-1.
  out=$(run_reap "$w" "printf 'python3 --cwd=%s/work\n' '$canon_s10'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps boundary run failed: $out"
  assert_present "$w/tmp/claude-999/slot-10" "active sibling slot-10 was wrongly removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/slot-10 reason=active-ps" "slot-10 not kept by active-ps"
  assert_absent "$w/tmp/claude-999/slot-1" "shorter sibling slot-1 was falsely protected by slot-10 substring"

  # Fault control: process referencing slot-1 itself keeps slot-1.
  mkdir -p "$w/tmp/claude-999/slot-1"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  rc=0
  out=$(run_reap "$w" "printf 'worker %s/sub\n' '$canon_s1'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps fault control failed: $out"
  assert_present "$w/tmp/claude-999/slot-1" "actively referenced slot-1 was removed"

  # Mid-run activation: first lsof snapshot is clean, second (pre-remove) snapshot
  # reports an open handle on race-dir -> must keep race-dir!
  mkdir -p "$w/tmp/claude-999/race-dir"
  set_age_hours "$w/tmp/claude-999/race-dir" 48
  canon_race=$(cd "$w/tmp/claude-999/race-dir" && pwd -P)
  cat > "$w/bin/racy-lsof" <<SH
#!/usr/bin/env bash
if [ ! -f "$w/lsof-called" ]; then
  : > "$w/lsof-called"
  printf 'n/unrelated\n'
else
  printf 'n%s/opened-late.log\n' "$canon_race"
fi
SH
  chmod +x "$w/bin/racy-lsof"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "$w/bin/racy-lsof" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "mid-run lsof recheck failed: $out"
  assert_present "$w/tmp/claude-999/race-dir" "candidate opened after initial lsof snapshot was removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/race-dir reason=open-handle" "mid-run open handle was not reported"

  # Late-opening OMP session group: initial lsof is clean, shared pre-remove
  # lsof reports the SECOND member (late/blob.dat, not late.jsonl) open ->
  # kills any per-member recheck mutant that would remove late.jsonl before
  # checking late/, and keeps all three companions (jsonl, sibling dir, lock).
  mkdir -p "$w/omp/agent/sessions/proj-race/late"
  printf 'x\n' > "$w/omp/agent/sessions/proj-race/late.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-race/late/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-race/late.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-race/late/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-race/late" 200
  : > "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os" 200
  local canon_omp_dir
  canon_omp_dir=$(cd "$w/omp/agent/sessions/proj-race/late" && pwd -P)
  cat > "$w/bin/racy-omp-lsof" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w/omp-lsof-count"
n=\$(wc -l < "$w/omp-lsof-count" | tr -d ' ')
if [ "\$n" -eq 1 ]; then
  printf 'n/unrelated\n'
else
  printf 'n%s/blob.dat\n' "$canon_omp_dir"
fi
SH
  chmod +x "$w/bin/racy-omp-lsof"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "$w/bin/racy-omp-lsof" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "late-opening OMP group check failed: $out"
  assert_present "$w/omp/agent/sessions/proj-race/late.jsonl" "late-opened OMP jsonl was removed before sibling check"
  assert_present "$w/omp/agent/sessions/proj-race/late/blob.dat" "sibling dir of late-opened OMP group was removed"
  assert_present "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os" "lock file of late-opened OMP group was removed"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-race/late.jsonl reason=open-handle" "OMP jsonl not kept on sibling late open"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-race/late reason=open-handle" "OMP sibling dir not kept on late open"
  assert_equals "2" "$(wc -l < "$w/omp-lsof-count" | tr -d ' ')" "group recheck must take one shared lsof snapshot (2 total calls: initial + shared recheck)"

  # Post-lsof process-start interleaving on an OMP session group: initial ps
  # (call 1) and pre-lsof ps (call 2) are clean, lsof is clean, and a process
  # starts during lsof naming pslate.jsonl on post-lsof ps (call 3) -> all
  # three companions stay intact with reason=active-ps.
  rm -rf "$w/omp/agent/sessions/proj-race"
  mkdir -p "$w/omp/agent/sessions/proj-psrace/pslate"
  printf 'x\n' > "$w/omp/agent/sessions/proj-psrace/pslate.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate" 200
  : > "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os" 200
  local canon_ps_jsonl
  canon_ps_jsonl=$(cd "$w/omp/agent/sessions/proj-psrace" && pwd -P)/pslate.jsonl
  cat > "$w/bin/racy-omp-ps" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w/omp-ps-count"
n=\$(wc -l < "$w/omp-ps-count" | tr -d ' ')
if [ "\$n" -ge 3 ]; then
  printf 'omp --session %s\n' "$canon_ps_jsonl"
else
  printf 'init\n'
fi
SH
  chmod +x "$w/bin/racy-omp-ps"
  rc=0
  out=$(run_reap "$w" "$w/bin/racy-omp-ps" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "post-lsof ps interleaving check failed: $out"
  assert_present "$w/omp/agent/sessions/proj-psrace/pslate.jsonl" "post-lsof active-ps OMP jsonl was removed"
  assert_present "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat" "post-lsof active-ps OMP sibling dir was removed"
  assert_present "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os" "post-lsof active-ps OMP lock file was removed"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-psrace/pslate.jsonl reason=active-ps" "post-lsof active-ps was not reported"
  assert_equals "3" "$(wc -l < "$w/omp-ps-count" | tr -d ' ')" "group recheck must take initial + pre-lsof + post-lsof ps snapshots (3 total calls)"

  # Control: an eligible inactive OMP group (jsonl + sibling dir + lock) is
  # removed completely under --apply when both ps and lsof are clean.
  rm -rf "$w/omp/agent/sessions/proj-psrace"
  mkdir -p "$w/omp/agent/sessions/proj-dead/dead"
  printf 'x\n' > "$w/omp/agent/sessions/proj-dead/dead.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-dead/dead/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead" 200
  : > "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os" 200
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "eligible inactive OMP group apply failed: $out"
  assert_absent "$w/omp/agent/sessions/proj-dead/dead.jsonl" "eligible inactive OMP jsonl was not removed"
  assert_absent "$w/omp/agent/sessions/proj-dead/dead" "eligible inactive OMP sibling dir was not removed"
  assert_absent "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os" "eligible inactive OMP lock file was not removed"
  pass "exact-path-boundary ps check, shared pre-remove lsof, and post-lsof ps re-verification protect active and newly opened entries including OMP groups"
}

test_active_meta_secondmate_and_hard_safety_invariants() {
  local w out rc=0 slug sm_slug
  w=$(make_world invariants)

  # Primary home active meta.
  mkdir -p "$w/active-wt"
  slug=$(printf '%s' "$w/active-wt" | tr -c 'A-Za-z0-9' '-')
  cat > "$w/home/state/task-live.meta" <<EOF
worktree=$w/active-wt
claude_session_id=11111111-2222-4333-8444-555555555555
EOF
  mkdir -p "$w/tmp/claude-999/$slug"
  set_age_hours "$w/tmp/claude-999/$slug" 48
  mkdir -p "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555"
  set_age_hours "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555" 48

  # Local secondmate home registered with authoritative `home:` format.
  mkdir -p "$w/sm-home/state" "$w/sm-active-wt"
  sm_slug=$(printf '%s' "$w/sm-active-wt" | tr -c 'A-Za-z0-9' '-')
  cat > "$w/home/data/secondmates.md" <<EOF
- mate-1 - local test mate (home: $w/sm-home; scope: test scope; projects: p1; added 2026-11-01)
EOF
  cat > "$w/sm-home/state/sm-task.meta" <<EOF
worktree=$w/sm-active-wt
EOF
  mkdir -p "$w/tmp/claude-999/$sm_slug"
  set_age_hours "$w/tmp/claude-999/$sm_slug" 48

  # Protected entries: daemons (top + nested), FIFO, nested symlink, *.sqlite*
  # (cache.sqlite3-wal), operational record, .git, enclosing protected root,
  # and macOS find -mmin rounding boundary (5h 59m 30s < 6h must stay!).
  mkdir -p "$w/tmp/claude-999/com.apple.launchd.abc" \
           "$w/tmp/claude-999/has-nested-daemon/cc-daemon-nested" \
           "$w/tmp/claude-999/has-fifo" \
           "$w/tmp/claude-999/has-nested-symlink" \
           "$w/tmp/claude-999/has-sqlite3" \
           "$w/tmp/claude-999/has-record" \
           "$w/tmp/claude-999/owner-answer-2026" \
           "$w/tmp/claude-999/has-git/.git" \
           "$w/tmp/claude-999/just-under-6h" \
           "$w/tmp/claude-999/just-over-6h"
  mkfifo "$w/tmp/claude-999/has-fifo/sock.pipe"
  ln -s "$w/active-wt" "$w/tmp/claude-999/has-nested-symlink/nested-link"
  printf 'wal' > "$w/tmp/claude-999/has-sqlite3/cache.sqlite3-wal"
  printf 'rec' > "$w/tmp/claude-999/has-record/decision-1.md"
  printf 'u' > "$w/tmp/claude-999/just-under-6h/f.txt"
  printf 'o' > "$w/tmp/claude-999/just-over-6h/f.txt"
  ln -s "$w/active-wt" "$w/tmp/claude-999/link-entry"

  for d in com.apple.launchd.abc has-nested-daemon has-fifo has-nested-symlink \
           has-sqlite3 has-record owner-answer-2026 has-git; do
    set_age_hours "$w/tmp/claude-999/$d" 72
  done
  set_age_hours "$w/tmp/claude-999/has-nested-daemon/cc-daemon-nested" 72
  set_age_hours "$w/tmp/claude-999/has-sqlite3/cache.sqlite3-wal" 72
  set_age_hours "$w/tmp/claude-999/has-record/decision-1.md" 72
  set_age_hours "$w/tmp/claude-999/has-git/.git" 72
  # 5h 59m 30s = 21570s (must be KEPT under --min-age-hours 6 even with macOS find rounding)
  set_age_secs "$w/tmp/claude-999/just-under-6h/f.txt" 21570
  set_age_secs "$w/tmp/claude-999/just-under-6h" 21570
  # 6h 2m = 21720s (must be REMOVED under --min-age-hours 6)
  set_age_secs "$w/tmp/claude-999/just-over-6h/f.txt" 21720
  set_age_secs "$w/tmp/claude-999/just-over-6h" 21720

  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --min-age-hours 6 --apply) || rc=$?
  expect_code 0 "$rc" "invariants run failed: $out"

  assert_present "$w/tmp/claude-999/$slug" "primary active meta slug was removed"
  assert_present "$w/tmp/claude-999/$sm_slug" "local secondmate active meta slug was removed"
  assert_present "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555" "active meta session id was removed"
  for d in com.apple.launchd.abc has-nested-daemon has-fifo has-nested-symlink \
           has-sqlite3 has-record owner-answer-2026 has-git just-under-6h; do
    assert_present "$w/tmp/claude-999/$d" "protected entry $d was removed"
  done
  assert_absent "$w/tmp/claude-999/just-over-6h" "eligible 6h+2m entry was not removed"
  [ -L "$w/tmp/claude-999/link-entry" ] || fail "symlink entry was removed"

  # Enclosing a protected root: a candidate whose tree contains FM_DATA_OVERRIDE must be kept.
  mkdir -p "$w/tmp/claude-999/enclosing/nested-data"
  set_age_hours "$w/tmp/claude-999/enclosing/nested-data" 72
  set_age_hours "$w/tmp/claude-999/enclosing" 72
  rc=0
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" \
    FM_DATA_OVERRIDE="$w/tmp/claude-999/enclosing/nested-data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "enclosing protected-root check failed: $out"
  assert_present "$w/tmp/claude-999/enclosing/nested-data" "candidate enclosing protected root was removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/enclosing reason=protected-root" "enclosing protected root not kept with protected-root reason"
  pass "primary/secondmate meta, nested daemons/symlinks/sqlite3, enclosing protected roots, and exact 6h rounding boundary are all enforced"
}

test_fail_closed_on_ps_lsof_and_invalid_age() {
  local w out rc=0
  w=$(make_world fail-closed)
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48

  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --min-age-hours 5) || rc=$?
  expect_code 2 "$rc" "--min-age-hours 5 must exit 2: $out"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --session-age-hours 12) || rc=$?
  expect_code 2 "$rc" "--session-age-hours 12 must exit 2: $out"
  local bad_age
  for bad_age in "--session-age-hours 024" "--min-age-hours 06" "--min-age-hours 99999999999999999999" "--session-age-hours 1000000"; do
    rc=0
    # shellcheck disable=SC2086
    out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" $bad_age) || rc=$?
    expect_code 2 "$rc" "$bad_age must exit 2: $out"
  done
  assert_present "$w/tmp/claude-999/eligible" "an invalid age argument still removed an entry"

  rc=0
  out=$(run_reap "$w" "exit 1" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing ps must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing ps still removed entry"
  assert_contains "$out" "reason=ps-failed" "failing ps did not report ps-failed"

  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "exit 1" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing lsof must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing lsof still removed entry"
  assert_contains "$out" "reason=lsof-failed" "failing lsof did not report lsof-failed"
  pass "invalid age floors exit 2 and failing ps/lsof fail closed with exit 3"
}

test_record_loading_fails_closed_and_spans_local_homes() {
  local w out rc=0 mode p p_slug sib_slug sess
  local -a args
  w=$(make_world records)
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48

  # A home without a state dir (a task worktree with no FM_HOME) refuses in
  # both modes, removes nothing, and does not create the state dir.
  mkdir -p "$w/bare-home"
  for mode in dry-run --apply; do
    args=(--bucket claude-tmp)
    [ "$mode" = dry-run ] || args+=("$mode")
    rc=0
    out=$(FM_HOME="$w/bare-home" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
      FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
      bash "$REAP" "${args[@]}" 2>&1) || rc=$?
    expect_code 2 "$rc" "missing state dir must exit 2 (mode $mode): $out"
    assert_not_contains "$out" "would-remove" "missing state dir still listed candidates"
  done
  assert_present "$w/tmp/claude-999/eligible" "missing state dir still removed an entry"
  assert_absent "$w/bare-home/state" "refused run created the state dir"

  # A copy run from a linked git worktree without FM_HOME refuses even when the
  # worktree has an (empty) state dir; the same copy in a primary checkout runs.
  mkdir -p "$w/wt/bin" "$w/wt/state"
  cp "$REAP" "$ROOT/bin/fm-secondmate-registry-lib.sh" "$ROOT/bin/fm-wake-lib.sh" \
    "$ROOT/bin/fm-lock-core-lib.sh" "$ROOT/bin/fm-slot-lock-lib.sh" \
    "$ROOT/bin/fm-path-lib.sh" "$ROOT/bin/fm-secondmate-parent-lib.sh" "$w/wt/bin/"
  printf 'gitdir: %s/nowhere\n' "$w" > "$w/wt/.git"
  rc=0
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$w/wt/bin/fm-tier1-reap.sh" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 2 "$rc" "worktree default home must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "worktree default home still removed an entry"
  rm -f "$w/wt/.git"
  mkdir "$w/wt/.git"
  rc=0
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$w/wt/bin/fm-tier1-reap.sh" --bucket claude-tmp 2>&1) || rc=$?
  expect_code 0 "$rc" "primary-checkout default home must run: $out"
  assert_contains "$out" "would-remove claude-tmp $w/tmp/claude-999/eligible" "primary-checkout default home did not list the inactive entry"

  # A run from a local secondmate home loads the primary's and a sibling
  # secondmate's records through the parent binding.
  mkdir -p "$w/sm-a/state" "$w/sm-a/data" "$w/sm-b/state" "$w/p-wt" "$w/b-wt"
  printf 'sm-a\n' > "$w/sm-a/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' \
    "$(cd "$w/home" && pwd -P)" > "$w/sm-a/.fm-secondmate-parent"
  {
    printf -- '- sm-a - mate a (home: %s; scope: a; projects: p1; added 2026-11-01)\n' "$w/sm-a"
    printf -- '- sm-b - mate b (home: %s; scope: b; projects: p1; added 2026-11-01)\n' "$w/sm-b"
  } > "$w/home/data/secondmates.md"
  printf 'worktree=%s\n' "$w/p-wt" > "$w/home/state/p-task.meta"
  printf 'worktree=%s\n' "$w/b-wt" > "$w/sm-b/state/b-task.meta"
  p_slug=$(printf '%s' "$w/p-wt" | tr -c 'A-Za-z0-9' '-')
  sib_slug=$(printf '%s' "$w/b-wt" | tr -c 'A-Za-z0-9' '-')
  mkdir -p "$w/tmp/claude-999/$p_slug" "$w/tmp/claude-999/$sib_slug"
  set_age_hours "$w/tmp/claude-999/$p_slug" 48
  set_age_hours "$w/tmp/claude-999/$sib_slug" 48
  rc=0
  out=$(FM_HOME="$w/sm-a" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "secondmate-home run failed: $out"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/$p_slug reason=active-meta" "secondmate-home run did not protect the primary's task"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/$sib_slug reason=active-meta" "secondmate-home run did not protect a sibling secondmate's task"
  assert_absent "$w/tmp/claude-999/eligible" "secondmate-home run did not remove an inactive entry"

  # A secondmate home without a parent binding refuses.
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48
  rm -f "$w/sm-a/.fm-secondmate-parent"
  rc=0
  out=$(FM_HOME="$w/sm-a" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 2 "$rc" "secondmate home without a parent binding must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "unbound secondmate home still removed an entry"

  # An OMP session record protects its whole aged session group; an
  # unrecorded aged group in the same project is still removed.
  sess="$w/omp/agent/sessions/proj"
  mkdir -p "$sess/kept" "$sess/gone"
  printf 'x\n' > "$sess/kept.jsonl"
  printf 'x\n' > "$sess/gone.jsonl"
  : > "$sess/.kept.jsonl.lock.os"
  for p in kept.jsonl kept .kept.jsonl.lock.os gone.jsonl gone; do
    set_age_hours "$sess/$p" 200
  done
  printf '{"version":1,"task_session_file":"%s","current_session_file":"%s"}\n' \
    "$sess/kept.jsonl" "$sess/kept.jsonl" > "$w/home/state/p-task.omp-session.json"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "OMP record run failed: $out"
  assert_contains "$out" "kept omp-sessions $sess/kept.jsonl reason=active-meta" "recorded OMP session was not kept"
  assert_present "$sess/kept" "recorded OMP session dir was removed"
  assert_present "$sess/.kept.jsonl.lock.os" "recorded OMP session lock was removed"
  assert_absent "$sess/gone.jsonl" "unrecorded aged OMP session was not removed"
  assert_absent "$sess/gone" "unrecorded aged OMP session dir was not removed"

  # An unparseable OMP session record refuses and removes nothing.
  printf 'not json\n' > "$w/home/state/p-task.omp-session.json"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 2 "$rc" "unparseable OMP session record must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "unparseable OMP record still removed an entry"
  pass "record loading fails closed and spans the primary, sibling secondmates, and OMP session records"
}

tier1_reap_test_cases=(
test_dry_run_and_apply_across_all_buckets
test_exact_path_boundary_ps_and_mid_run_lsof_recheck
test_active_meta_secondmate_and_hard_safety_invariants
test_fail_closed_on_ps_lsof_and_invalid_age
test_record_loading_fails_closed_and_spans_local_homes
)

fm_test_run_cases "${tier1_reap_test_cases[@]}" -- "$@"
