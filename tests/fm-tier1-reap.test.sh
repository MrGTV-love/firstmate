#!/usr/bin/env bash
# Behavior tests for bin/fm-tier1-reap.sh (bounded retention for remaining Tier 1
# leak buckets) and every hard safety invariant: age floor (including macOS find
# -mmin rounding boundary), exact-path-boundary ps matching, mid-run ps/lsof
# re-verification, active state/*.meta (including local secondmates), socket/daemon/
# nested-symlink protection, live WAL SQLite DB (*.sqlite*) protection, operational
# markdown/record and enclosing protected-root protection, real-layout per-project
# OMP session retention, coordinated uv cache prune, and fail-closed ps/lsof.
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
  FM_TIER1_UV_BIN="$w/bin/uv" \
  FM_TEST_UV_LOG="$w/uv.log" \
  FM_TIER1_GO_CACHE="$w/go-build" \
  FM_TIER1_PS_CMD="$ps_cmd" \
  FM_TIER1_LSOF_CMD="$lsof_cmd" \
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

  mkdir -p "$w/graft/projects/dead-wt"
  printf 'x\n' > "$w/graft/projects/dead-wt/index.bin"
  set_age_hours "$w/graft/projects/dead-wt/index.bin" 60
  set_age_hours "$w/graft/projects/dead-wt" 60

  # Age the uv cache root past 48h so coordinated prune is eligible.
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
  assert_contains "$out" "would-run uv-cache" "dry-run did not report coordinated uv cache prune"
  assert_present "$w/tmp/claude-999/old-proj" "dry-run deleted claude-tmp entry"
  assert_absent "$w/uv.log" "dry-run invoked uv cache prune"

  # Apply: removes all eligible entries, runs uv cache prune, keeps recent session and README.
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
  assert_absent "$w/graft/projects/dead-wt" "apply did not remove graft-projects"
  assert_absent "$w/go-build/ab" "apply did not remove go-build-cache"
  assert_present "$w/go-build/README" "apply removed non-hex go-build README"
  assert_contains "$(cat "$w/uv.log")" "uv cache prune --cache-dir $w/uv" "apply did not run coordinated uv cache prune"
  pass "dry-run and --apply enforce age floors, real-layout OMP retention, and coordinated uv cache prune across all 7 Tier 1 buckets"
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
  pass "exact-path-boundary ps check and pre-remove lsof re-verification protect active and newly opened entries"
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

  # uv-cache respects protected-root, age floor, operational-record, and failing ps.
  mkdir -p "$w/home/data/uv-inside-data"
  set_age_hours "$w/home/data/uv-inside-data" 72
  rc=0
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" FM_DATA_OVERRIDE="$w/home/data" \
    FM_TIER1_UV_CACHE="$w/home/data/uv-inside-data" FM_TIER1_UV_BIN="$w/bin/uv" FM_TEST_UV_LOG="$w/uv-prot.log" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket uv-cache --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "uv protected-root check failed: $out"
  assert_contains "$out" "kept uv-cache $w/home/data/uv-inside-data reason=protected-root" "uv-cache did not enforce protected-root"
  assert_absent "$w/uv-prot.log" "uv cache prune ran on a protected root"

  # Young uv-cache (freshly touched) must NOT be pruned.
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket uv-cache --apply) || rc=$?
  expect_code 0 "$rc" "young uv-cache check failed: $out"
  assert_contains "$out" "kept uv-cache $w/uv reason=young-or-unreadable" "young uv-cache was not kept"
  assert_absent "$w/uv.log" "uv cache prune ran on young cache"

  # Aged uv-cache holding a decision-* record must NOT be pruned.
  printf 'keep\n' > "$w/uv/decision-1.md"
  set_age_hours "$w/uv/decision-1.md" 72
  set_age_hours "$w/uv" 72
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket uv-cache --apply) || rc=$?
  expect_code 0 "$rc" "uv operational-record check failed: $out"
  assert_contains "$out" "kept uv-cache $w/uv reason=operational-record" "uv-cache with decision-* record was not kept"
  assert_absent "$w/uv.log" "uv cache prune ran on cache with operational record"
  rm -f "$w/uv/decision-1.md"
  set_age_hours "$w/uv" 72

  rc=0
  out=$(run_reap "$w" "exit 1" "printf 'n/unrelated\n'" --bucket uv-cache --apply) || rc=$?
  expect_code 3 "$rc" "failing ps on uv-cache must exit 3: $out"
  assert_contains "$out" "kept uv-cache $w/uv reason=ps-failed" "uv-cache did not fail closed on ps failure"
  assert_absent "$w/uv.log" "uv cache prune ran despite failing ps"
  pass "invalid age floors exit 2 and failing ps/lsof/protected-root/age/record fail closed for all buckets including uv-cache"
}

tier1_reap_test_cases=(
test_dry_run_and_apply_across_all_buckets
test_exact_path_boundary_ps_and_mid_run_lsof_recheck
test_active_meta_secondmate_and_hard_safety_invariants
test_fail_closed_on_ps_lsof_and_invalid_age
)

fm_test_run_cases "${tier1_reap_test_cases[@]}" -- "$@"
