#!/usr/bin/env bash
# Behavior tests for bin/fm-tier1-reap.sh (bounded retention for remaining Tier 1
# leak buckets) and every hard safety invariant: age floor, exact-path-boundary
# ps matching, active state/*.meta protection, socket/daemon protection, live
# WAL SQLite DB protection, operational markdown/record protection, .git/.fm-slot-owner
# protection, and fail-closed ps/lsof inspection.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REAP="$ROOT/bin/fm-tier1-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tier1-reap)

# Set mtime of <path> to <hours> ago using portable Python (works on macOS + Linux).
set_age_hours() { # <path> <hours>
  python3 -c '
import os, sys, time
p, h = sys.argv[1], int(sys.argv[2])
t = time.time() - h * 3600
os.utime(p, (t, t))
' "$1" "$2"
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
    "$w/uv/archive-v0" \
    "$w/go-build"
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
  FM_TIER1_GO_CACHE="$w/go-build" \
  FM_TIER1_PS_CMD="$ps_cmd" \
  FM_TIER1_LSOF_CMD="$lsof_cmd" \
  bash "$REAP" "$@" 2>&1
}

test_dry_run_and_apply_across_all_buckets() {
  local w out rc=0
  w=$(make_world all-buckets)
  # Create one aged eligible entry per bucket.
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

  # omp-sessions: one 100h old (<7d, must stay) and one 200h old (>=7d, eligible).
  mkdir -p "$w/omp/agent/sessions/recent-session" "$w/omp/agent/sessions/ancient-session"
  printf 'x\n' > "$w/omp/agent/sessions/recent-session/s.jsonl"
  set_age_hours "$w/omp/agent/sessions/recent-session/s.jsonl" 100
  set_age_hours "$w/omp/agent/sessions/recent-session" 100
  printf 'x\n' > "$w/omp/agent/sessions/ancient-session/s.jsonl"
  set_age_hours "$w/omp/agent/sessions/ancient-session/s.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/ancient-session" 200

  mkdir -p "$w/graft/projects/dead-wt"
  printf 'x\n' > "$w/graft/projects/dead-wt/index.bin"
  set_age_hours "$w/graft/projects/dead-wt/index.bin" 60
  set_age_hours "$w/graft/projects/dead-wt" 60

  mkdir -p "$w/uv/archive-v0/old-wheel"
  printf 'x\n' > "$w/uv/archive-v0/old-wheel/pkg"
  set_age_hours "$w/uv/archive-v0/old-wheel/pkg" 60
  set_age_hours "$w/uv/archive-v0/old-wheel" 60

  mkdir -p "$w/go-build/ab"
  printf 'x\n' > "$w/go-build/ab/obj"
  set_age_hours "$w/go-build/ab/obj" 60
  set_age_hours "$w/go-build/ab" 60
  printf 'keep\n' > "$w/go-build/README"
  set_age_hours "$w/go-build/README" 60

  # Dry-run: prints would-remove and deletes nothing.
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'") || rc=$?
  expect_code 0 "$rc" "dry-run failed: $out"
  assert_contains "$out" "would-remove claude-tmp $w/tmp/claude-999/old-proj" "dry-run missed claude-tmp"
  assert_contains "$out" "would-remove omp-sessions $w/omp/agent/sessions/ancient-session" "dry-run missed ancient omp-session"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/recent-session reason=young-or-unreadable" "recent omp-session was not kept under 7d floor"
  assert_present "$w/tmp/claude-999/old-proj" "dry-run deleted claude-tmp entry"
  assert_present "$w/omp/agent/sessions/ancient-session" "dry-run deleted ancient omp-session"

  # Apply: removes all 7 eligible entries, keeps recent omp-session and go-build/README.
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --apply) || rc=$?
  expect_code 0 "$rc" "--apply failed: $out"
  assert_absent "$w/tmp/claude-999/old-proj" "apply did not remove claude-tmp"
  assert_absent "$w/claude/jobs/old-job" "apply did not remove claude-jobs"
  assert_absent "$w/claude/logs/harness-telemetry/old-tel.jsonl" "apply did not remove claude-telemetry"
  assert_absent "$w/omp/agent/sessions/ancient-session" "apply did not remove ancient omp-session"
  assert_present "$w/omp/agent/sessions/recent-session" "apply removed <7d omp-session"
  assert_absent "$w/graft/projects/dead-wt" "apply did not remove graft-projects"
  assert_absent "$w/uv/archive-v0/old-wheel" "apply did not remove uv-cache"
  assert_absent "$w/go-build/ab" "apply did not remove go-build-cache"
  assert_present "$w/go-build/README" "apply removed non-hex go-build README"
  pass "dry-run and --apply enforce age floors across all 7 Tier 1 buckets"
}

test_exact_path_boundary_ps_check_no_substring_false_match() {
  local w out rc=0 canon_s1 canon_s10
  w=$(make_world ps-boundary)
  mkdir -p "$w/tmp/claude-999/slot-1" "$w/tmp/claude-999/slot-10"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  set_age_hours "$w/tmp/claude-999/slot-10" 48
  canon_s1=$(cd "$w/tmp/claude-999/slot-1" && pwd -P)
  canon_s10=$(cd "$w/tmp/claude-999/slot-10" && pwd -P)

  # A process referencing slot-10/work MUST keep slot-10 and MUST NOT keep shorter sibling slot-1.
  out=$(run_reap "$w" "printf 'python3 --cwd=%s/work\n' '$canon_s10'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps boundary run failed: $out"
  assert_present "$w/tmp/claude-999/slot-10" "active sibling slot-10 was wrongly removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/slot-10 reason=active-ps" "slot-10 not kept by active-ps"
  assert_absent "$w/tmp/claude-999/slot-1" "shorter sibling slot-1 was falsely protected by slot-10 substring"

  # Fault control: now a process referencing slot-1 itself DOES keep slot-1.
  mkdir -p "$w/tmp/claude-999/slot-1"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  rc=0
  out=$(run_reap "$w" "printf 'worker %s/sub\n' '$canon_s1'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps fault control failed: $out"
  assert_present "$w/tmp/claude-999/slot-1" "actively referenced slot-1 was removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/slot-1 reason=active-ps" "slot-1 not kept by exact ps match"
  pass "exact-path-boundary ps check keeps active paths without false-matching shorter sibling prefixes"
}

test_active_meta_and_hard_safety_invariants() {
  local w out rc=0 slug
  w=$(make_world invariants)

  # Active state/*.meta protecting a worktree slug and a Claude session id.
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

  # Daemon/socket names, FIFO, symlink, WAL SQLite DB, operational record, .git, young nested file.
  mkdir -p "$w/tmp/claude-999/com.apple.launchd.abc" \
           "$w/tmp/claude-999/cc-socks" \
           "$w/tmp/claude-999/cc-daemon-1" \
           "$w/tmp/claude-999/tmux-501" \
           "$w/tmp/claude-999/firstmate-herdr-1" \
           "$w/tmp/claude-999/has-fifo" \
           "$w/tmp/claude-999/has-wal" \
           "$w/tmp/claude-999/has-record" \
           "$w/tmp/claude-999/owner-answer-2026" \
           "$w/tmp/claude-999/has-git/.git" \
           "$w/tmp/claude-999/old-dir-young-child"
  mkfifo "$w/tmp/claude-999/has-fifo/sock.pipe"
  printf 'wal' > "$w/tmp/claude-999/has-wal/judgment-cache.db-wal"
  printf 'rec' > "$w/tmp/claude-999/has-record/decision-1.md"
  printf 'young' > "$w/tmp/claude-999/old-dir-young-child/fresh.txt"
  ln -s "$w/active-wt" "$w/tmp/claude-999/link-entry"

  for d in com.apple.launchd.abc cc-socks cc-daemon-1 tmux-501 firstmate-herdr-1 \
           has-fifo has-wal has-record owner-answer-2026 has-git; do
    set_age_hours "$w/tmp/claude-999/$d" 72
  done
  set_age_hours "$w/tmp/claude-999/has-wal/judgment-cache.db-wal" 72
  set_age_hours "$w/tmp/claude-999/has-record/decision-1.md" 72
  set_age_hours "$w/tmp/claude-999/has-git/.git" 72
  # Parent dir is old, child is brand new -> must be kept!
  set_age_hours "$w/tmp/claude-999/old-dir-young-child" 72

  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --apply) || rc=$?
  expect_code 0 "$rc" "invariants run failed: $out"

  assert_present "$w/tmp/claude-999/$slug" "active meta worktree slug was removed"
  assert_present "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555" "active meta session id was removed"
  for d in com.apple.launchd.abc cc-socks cc-daemon-1 tmux-501 firstmate-herdr-1 \
           has-fifo has-wal has-record owner-answer-2026 has-git old-dir-young-child; do
    assert_present "$w/tmp/claude-999/$d" "protected entry $d was removed"
  done
  [ -L "$w/tmp/claude-999/link-entry" ] || fail "symlink entry was removed"
  pass "active meta, daemons, FIFOs, symlinks, WAL SQLite DBs, operational records, .git, and young descendants are all preserved"
}

test_fail_closed_on_ps_lsof_and_invalid_age() {
  local w out rc=0
  w=$(make_world fail-closed)
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48

  # Invalid age floors refuse with exit 2.
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --min-age-hours 5) || rc=$?
  expect_code 2 "$rc" "--min-age-hours 5 must be refused with exit 2: $out"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --session-age-hours 12) || rc=$?
  expect_code 2 "$rc" "--session-age-hours 12 must be refused with exit 2: $out"

  # Failing ps keeps entry and exits 3.
  rc=0
  out=$(run_reap "$w" "exit 1" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing ps must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing ps still removed entry"
  assert_contains "$out" "reason=ps-failed" "failing ps did not report ps-failed"

  # Failing lsof keeps entry and exits 3.
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "exit 1" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing lsof must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing lsof still removed entry"
  assert_contains "$out" "reason=lsof-failed" "failing lsof did not report lsof-failed"

  # Open handle in lsof keeps entry and exits 0.
  local canon_e
  canon_e=$(cd "$w/tmp/claude-999/eligible" && pwd -P)
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n%s/open.log\n' '$canon_e'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "lsof open-handle run failed: $out"
  assert_present "$w/tmp/claude-999/eligible" "open-handle entry was removed"
  assert_contains "$out" "reason=open-handle" "open-handle reason not printed"
  pass "invalid age floors exit 2, failing ps/lsof fail closed with exit 3, and lsof open handles preserve entries"
}

tier1_reap_test_cases=(
test_dry_run_and_apply_across_all_buckets
test_exact_path_boundary_ps_check_no_substring_false_match
test_active_meta_and_hard_safety_invariants
test_fail_closed_on_ps_lsof_and_invalid_age
)

fm_test_run_cases "${tier1_reap_test_cases[@]}" -- "$@"
