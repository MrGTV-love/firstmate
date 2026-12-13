#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh custody/meta guards, bootstrap
# crash-window recovery, legacy pre-spawn_gen teardown migration, and
# implicit-home refusal in dev checkouts and linked worktrees.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi-custody)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

if ! command -v tasks-axi >/dev/null 2>&1; then
  echo "error: tasks-axi binary is required for mandatory custody suite" >&2
  exit 1
fi

empty_backlog() {  # <path>
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

make_split() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

wrapper_from_code() {  # <case-dir> <tasks-axi args...>
  local dir=$1 tx_bin=${FM_TASKS_AXI_BIN:-}
  shift
  [ ! -x "$dir/fakebin/tasks-axi" ] || tx_bin="$dir/fakebin/tasks-axi"
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" FM_TASKS_AXI_BIN="$tx_bin" "$WRAPPER" "$@")
}

bootstrap_backlog_lines() {  # <code-root> [<home>]
  local code=$1 home=${2:-}
  if [ -n "$home" ]; then
    PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  else
    PATH="$BASE_PATH" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  fi
}

row_state() {  # <case-dir> <id>
  grep -E "^- \[[x ]\] $2 " "$1/home/data/backlog.md" | sed -E 's/^- \[(.)\].*/\1/'
}

test_start_refuses_missing_empty_malformed_missing_field_wrong_kind_and_symlink_meta() {
  local dir out rc before
  dir=$(make_split start-meta-guard)
  wrapper_from_code "$dir" add ship-m1 "ship item" --kind ship --repo firstmate >/dev/null || fail "add ship-m1 failed"
  wrapper_from_code "$dir" add scout-m1 "scout item" --kind scout --repo firstmate >/dev/null || fail "add scout-m1 failed"
  wrapper_from_code "$dir" add task-m1 "plain task item" --kind task --repo firstmate >/dev/null || fail "add task-m1 failed"
  before=$(cat "$dir/home/data/backlog.md")

  # Missing state/<id>.meta on ship and scout rows must refuse with exit 2 and leave backlog unchanged.
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship without .meta (got: $out)"
  assert_contains "$out" "bin/fm-spawn.sh" "ship start refusal must name bin/fm-spawn.sh"
  assert_contains "$out" "--lease-only" "ship start refusal must name --lease-only"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused ship start must not mutate backlog.md"

  out=$(wrapper_from_code "$dir" start scout-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start scout without .meta (got: $out)"
  assert_contains "$out" "bin/fm-spawn.sh" "scout start refusal must name bin/fm-spawn.sh"
  assert_contains "$out" "--lease-only" "scout start refusal must name --lease-only"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused scout start must not mutate backlog.md"

  # Symlinked .meta must refuse with exit 2.
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.1.0\n' \
    "$dir" "$dir" > "$dir/decoy.meta"
  ln -s "$dir/decoy.meta" "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with symlinked .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused symlinked-.meta ship start must not mutate backlog.md"
  rm -f "$dir/home/state/ship-m1.meta"

  # Empty and malformed .meta must refuse with exit 2.
  : > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with empty .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused empty-.meta ship start must not mutate backlog.md"

  printf 'corrupt-line-no-equals\n' > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with malformed .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused malformed-.meta ship start must not mutate backlog.md"

  # Missing project= or worktree= must refuse with exit 2.
  printf 'kind=ship\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.1.0\n' "$dir" > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with missing project= in .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused missing-project .meta must not mutate backlog.md"

  printf 'kind=ship\nproject=%s/code\nharness=headless\nspawn_gen=s1.1.0\n' "$dir" > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with missing worktree= in .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused missing-worktree .meta must not mutate backlog.md"

  # Wrong kind= and explicitly empty kind= (even when window= is present) must refuse with exit 2.
  printf 'kind=scout\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.1.0\n' \
    "$dir" "$dir" > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with wrong kind=scout .meta (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused wrong-kind .meta must not mutate backlog.md"

  printf 'kind=\nwindow=firstmate:fm-ship-m1\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.1.0\n' \
    "$dir" "$dir" > "$dir/home/state/ship-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with explicitly empty kind= and window= must refuse (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused empty-kind= .meta must not mutate backlog.md"

  # Truly kind-less legacy record (kind= omitted, window=/project=/worktree= non-empty) is rejected for scout.
  printf 'window=firstmate:fm-legacy-ship\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.1.0\n' \
    "$dir" "$dir" > "$dir/home/state/scout-m1.meta"
  out=$(wrapper_from_code "$dir" start scout-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start scout with legacy implicit-ship .meta must refuse (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused legacy-ship-on-scout .meta must not mutate backlog.md"
  rm -f "$dir/home/state/scout-m1.meta"

  # Pending .backlog-close blocks start even alongside valid .meta.
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.1.1\n' \
    "$dir" "$dir" > "$dir/home/state/ship-m1.meta"
  printf 'id=ship-m1\ndata=%s/home/data\nspawn_gen=s1.1.1\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local main\n' \
    "$dir" > "$dir/home/state/ship-m1.backlog-close"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 2 "$rc" "start ship with existing .backlog-close must refuse (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "refused start with .backlog-close must not mutate backlog.md"
  rm -f "$dir/home/state/ship-m1.backlog-close"

  # Truly kind-less legacy record (kind= omitted, window=/project=/worktree= non-empty) allows start for ship.
  wrapper_from_code "$dir" add leg-kindless "legacy kindless ship" --kind ship --repo firstmate >/dev/null || fail "add leg-kindless failed"
  printf 'window=firstmate:fm-legacy-ship\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.1.0\n' \
    "$dir" "$dir" > "$dir/home/state/leg-kindless.meta"
  out=$(wrapper_from_code "$dir" start leg-kindless 2>&1); rc=$?
  expect_code 0 "$rc" "start legacy kind-less ship with non-empty window= failed: $out"

  # Regular valid state/<id>.meta allows start for ship and scout.
  printf 'kind=scout\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.1.2\n' \
    "$dir" "$dir" > "$dir/home/state/scout-m1.meta"
  out=$(wrapper_from_code "$dir" start ship-m1 2>&1); rc=$?
  expect_code 0 "$rc" "start ship with valid regular .meta failed: $out"
  out=$(wrapper_from_code "$dir" start scout-m1 2>&1); rc=$?
  expect_code 0 "$rc" "start scout with valid regular .meta failed: $out"

  # Non-delivery kind=task starts cleanly without .meta.
  out=$(wrapper_from_code "$dir" start task-m1 2>&1); rc=$?
  expect_code 0 "$rc" "start kind=task without .meta failed: $out"
  pass "fm-tasks-axi.sh start refuses missing/empty/malformed/missing-field/wrong-kind/symlink .meta and .backlog-close"
}

test_reopen_refuses_live_meta_and_backlog_close() {
  local dir out rc
  dir=$(make_split reopen-meta-guard)
  wrapper_from_code "$dir" add ship-r1 "ship reopen" --kind ship --repo firstmate >/dev/null || fail "add ship-r1 failed"
  wrapper_from_code "$dir" add scout-r1 "scout reopen" --kind scout --repo firstmate >/dev/null || fail "add scout-r1 failed"
  wrapper_from_code "$dir" add task-r1 "task reopen" --kind task --repo firstmate >/dev/null || fail "add task-r1 failed"

  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.2.1\n' \
    "$dir" "$dir" > "$dir/home/state/ship-r1.meta"
  printf 'kind=scout\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.2.2\n' \
    "$dir" "$dir" > "$dir/home/state/scout-r1.meta"
  wrapper_from_code "$dir" start ship-r1 >/dev/null || fail "start ship-r1 failed"
  wrapper_from_code "$dir" start scout-r1 >/dev/null || fail "start scout-r1 failed"

  # Live regular .meta must refuse reopen (exit 2) naming bin/fm-teardown.sh.
  out=$(wrapper_from_code "$dir" reopen ship-r1 2>&1); rc=$?
  expect_code 2 "$rc" "reopen ship with live regular .meta (got: $out)"
  assert_contains "$out" "bin/fm-teardown.sh" "reopen ship refusal must name bin/fm-teardown.sh"

  out=$(wrapper_from_code "$dir" reopen scout-r1 2>&1); rc=$?
  expect_code 2 "$rc" "reopen scout with live regular .meta (got: $out)"
  assert_contains "$out" "bin/fm-teardown.sh" "reopen scout refusal must name bin/fm-teardown.sh"

  # Symlinked .meta must also refuse reopen (exit 2).
  mv "$dir/home/state/ship-r1.meta" "$dir/ship-r1-target.meta"
  ln -s "$dir/ship-r1-target.meta" "$dir/home/state/ship-r1.meta"
  out=$(wrapper_from_code "$dir" reopen ship-r1 2>&1); rc=$?
  expect_code 2 "$rc" "reopen ship with symlinked .meta must refuse (got: $out)"
  rm -f "$dir/home/state/ship-r1.meta" "$dir/home/state/scout-r1.meta"

  # Pending .backlog-close (regular or symlink) must refuse reopen even after .meta is gone.
  printf 'id=ship-r1\ndata=%s/home/data\nspawn_gen=s1.2.1\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local main\n' \
    "$dir" > "$dir/home/state/ship-r1.backlog-close"
  printf 'id=scout-r1\ndata=%s/home/data\nspawn_gen=s1.2.2\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local main\n' \
    "$dir" > "$dir/scout-r1-bc"
  ln -s "$dir/scout-r1-bc" "$dir/home/state/scout-r1.backlog-close"

  out=$(wrapper_from_code "$dir" reopen ship-r1 2>&1); rc=$?
  expect_code 2 "$rc" "reopen ship with pending .backlog-close must refuse (got: $out)"
  out=$(wrapper_from_code "$dir" reopen scout-r1 2>&1); rc=$?
  expect_code 2 "$rc" "reopen scout with symlinked .backlog-close must refuse (got: $out)"
  rm -f "$dir/home/state/ship-r1.backlog-close" "$dir/home/state/scout-r1.backlog-close"

  # Recordless reopen (no .meta, no .backlog-close) succeeds.
  wrapper_from_code "$dir" start task-r1 >/dev/null || fail "start task-r1 failed"
  wrapper_from_code "$dir" "done" task-r1 >/dev/null || fail "done task-r1 failed"
  out=$(wrapper_from_code "$dir" reopen task-r1 2>&1); rc=$?
  expect_code 0 "$rc" "recordless reopen failed: $out"

  printf 'drop for recordless reopen\n' > "$dir/drop.txt"
  wrapper_from_code "$dir" "done" ship-r1 --drop-file "$dir/drop.txt" >/dev/null || fail "done ship-r1 failed"
  out=$(wrapper_from_code "$dir" reopen ship-r1 2>&1); rc=$?
  expect_code 0 "$rc" "recordless done ship reopen failed: $out"
  pass "fm-tasks-axi.sh reopen refuses live/symlink .meta and .backlog-close while allowing recordless reopen"
}

test_direct_done_close_refuses_regular_and_symlink_meta() {
  local dir out rc fakebin
  dir=$(make_split done-meta-guard)
  fakebin=$(fm_fakebin "$dir")
  printf 'Drop words.\n' > "$dir/words.txt"
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf 'api_response:\n  body: merged=true\n'
SH
  chmod +x "$fakebin/gh-axi"

  wrapper_from_code "$dir" add ship-d1 "ship done" --kind ship --repo p >/dev/null || fail "add ship-d1 failed"
  wrapper_from_code "$dir" add scout-d1 "scout done" --kind scout --repo p >/dev/null || fail "add scout-d1 failed"
  mkdir -p "$dir/home/data/scout-d1"
  printf '# findings\n' > "$dir/home/data/scout-d1/report.md"

  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.3.1\n' \
    "$dir" "$dir" > "$dir/home/state/ship-d1.meta"
  ln -s "$dir/nonexistent-scout.meta" "$dir/home/state/scout-d1.meta"

  out=$(PATH="$fakebin:$PATH" wrapper_from_code "$dir" "done" ship-d1 --pr https://github.com/o/r/pull/9 2>&1); rc=$?
  expect_code 2 "$rc" "direct done on ship with regular .meta must exit 2 (got: $out)"
  assert_contains "$out" "fm-teardown.sh ship-d1" "refusal must point at fm-teardown.sh"

  out=$(wrapper_from_code "$dir" "close" ship-d1 --drop-file "$dir/words.txt" 2>&1); rc=$?
  expect_code 2 "$rc" "direct close on ship with regular .meta must exit 2 (got: $out)"

  out=$(wrapper_from_code "$dir" "done" scout-d1 --report data/scout-d1/report.md 2>&1); rc=$?
  expect_code 2 "$rc" "direct done on scout with symlink .meta must exit 2 (got: $out)"

  out=$(wrapper_from_code "$dir" "close" scout-d1 --drop-file "$dir/words.txt" 2>&1); rc=$?
  expect_code 2 "$rc" "direct close on scout with symlink .meta must exit 2 (got: $out)"

  [ "$(row_state "$dir" ship-d1)" = " " ] || fail "refused done must not close ship-d1"
  [ "$(row_state "$dir" scout-d1)" = " " ] || fail "refused done must not close scout-d1"
  pass "fm-tasks-axi.sh done/close refuses regular and symlink .meta"
}

test_update_edit_refuses_state_status_and_unsafe_kind_mutations() {
  local dir out rc before
  dir=$(make_split update-edit-guard)
  wrapper_from_code "$dir" add task-u1 "plain task to mutate" --kind task --repo firstmate >/dev/null || fail "add task-u1 failed"
  wrapper_from_code "$dir" add ship-u1 "done ship" --kind ship --repo firstmate >/dev/null || fail "add ship-u1 failed"
  wrapper_from_code "$dir" start task-u1 >/dev/null || fail "start task-u1 failed"
  printf 'Drop.\n' > "$dir/words.txt"
  wrapper_from_code "$dir" "done" ship-u1 --drop-file "$dir/words.txt" >/dev/null || fail "done ship-u1 failed"
  before=$(cat "$dir/home/data/backlog.md")

  # --state / --status flags are refused on update and edit (exit 2).
  for flag in '--state' '--status'; do
    out=$(wrapper_from_code "$dir" update task-u1 "$flag" "done" 2>&1); rc=$?
    expect_code 2 "$rc" "update $flag must refuse (got: $out)"
    out=$(wrapper_from_code "$dir" edit task-u1 "$flag=done" 2>&1); rc=$?
    expect_code 2 "$rc" "edit $flag= must refuse (got: $out)"
  done
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "--state/--status refusals must not change backlog.md"

  # Mutating in_flight row to --kind ship or --kind scout without valid .meta must refuse (exit 2).
  out=$(wrapper_from_code "$dir" update task-u1 --kind ship 2>&1); rc=$?
  expect_code 2 "$rc" "update in_flight row --kind ship without .meta must refuse (got: $out)"
  out=$(wrapper_from_code "$dir" edit task-u1 --kind=scout 2>&1); rc=$?
  expect_code 2 "$rc" "edit in_flight row --kind=scout without .meta must refuse (got: $out)"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "--kind ship|scout on in_flight without .meta must not mutate backlog"

  # Mutating done row while .meta or .backlog-close exists must refuse (exit 2).
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.4.1\n' \
    "$dir" "$dir" > "$dir/home/state/ship-u1.meta"
  out=$(wrapper_from_code "$dir" update ship-u1 --kind docs 2>&1); rc=$?
  expect_code 2 "$rc" "update done row --kind docs with .meta must refuse (got: $out)"
  rm -f "$dir/home/state/ship-u1.meta"

  printf 'id=ship-u1\ndata=%s/home/data\nspawn_gen=s1.4.1\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local main\n' \
    "$dir" > "$dir/home/state/ship-u1.backlog-close"
  out=$(wrapper_from_code "$dir" edit ship-u1 --kind=ship 2>&1); rc=$?
  expect_code 2 "$rc" "edit done row --kind=ship with .backlog-close must refuse (got: $out)"
  rm -f "$dir/home/state/ship-u1.backlog-close"

  # Ordinary title/body update on queued row succeeds.
  wrapper_from_code "$dir" add q-u1 "queued item" --kind ship --repo firstmate >/dev/null || fail "add q-u1 failed"
  out=$(wrapper_from_code "$dir" update q-u1 --title "updated title" 2>&1); rc=$?
  expect_code 0 "$rc" "ordinary update --title on queued row failed: $out"
  pass "fm-tasks-axi.sh update/edit refuses --state/--status and unsafe --kind ship|scout mutations"
}

test_captain_hold_unmodified_preserves_in_flight_and_meta_rows() {
  local dir out
  dir=$(make_split captain-hold-compat)
  printf 'Proceed.\n' > "$dir/answer.txt"

  # 1. in_flight ship with valid regular .meta and captain hold -> answer unholds only, row stays in_flight.
  wrapper_from_code "$dir" add ch-inflight "held in-flight ship" --kind ship --repo sample >/dev/null || fail "add ch-inflight failed"
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.5.1\n' \
    "$dir" "$dir" > "$dir/home/state/ch-inflight.meta"
  wrapper_from_code "$dir" start ch-inflight >/dev/null || fail "start ch-inflight failed"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    hold ch-inflight --reason "need choice" --boundary owner-rule-change --if-no "Keep" >/dev/null \
    || fail "hold ch-inflight failed"
  out=$(FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    answer ch-inflight --decision-file "$dir/answer.txt" --auto-release 2>&1) || fail "answer ch-inflight failed: $out"
  assert_contains "$(wrapper_from_code "$dir" show ch-inflight --full)" "state: in_flight" \
    "unmodified fm-captain-hold.sh must never close an in_flight row"

  # 2. queued ship with valid regular .meta -> live_work_item (-f .meta) unholds only, row stays queued.
  wrapper_from_code "$dir" add ch-meta "held queued with valid meta" --kind ship --repo sample >/dev/null || fail "add ch-meta failed"
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.5.2\n' \
    "$dir" "$dir" > "$dir/home/state/ch-meta.meta"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    hold ch-meta --reason "need choice" --boundary owner-rule-change --if-no "Keep" >/dev/null \
    || fail "hold ch-meta failed"
  out=$(FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    answer ch-meta --decision-file "$dir/answer.txt" --auto-release 2>&1) || fail "answer ch-meta failed: $out"
  assert_contains "$(wrapper_from_code "$dir" show ch-meta --full)" "state: queued" \
    "unmodified fm-captain-hold.sh must never close a row with valid regular .meta"

  # 3. dangling symlink .meta (not fm_backlog_worker_meta_valid) does not violate valid-meta => ~done.
  wrapper_from_code "$dir" add ch-symlink "held dangling symlink meta" --kind captain >/dev/null || fail "add ch-symlink failed"
  ln -s "$dir/nonexistent-target.meta" "$dir/home/state/ch-symlink.meta"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    hold ch-symlink --reason "need choice" --boundary owner-rule-change --if-no "Keep" >/dev/null \
    || fail "hold ch-symlink failed"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$ROOT/bin/fm-captain-hold.sh" \
    answer ch-symlink --decision-file "$dir/answer.txt" --auto-release >/dev/null || fail "answer ch-symlink failed"
  assert_contains "$(wrapper_from_code "$dir" show ch-symlink --full)" "state: done" \
    "dangling symlink .meta is not live valid meta"
  pass "unmodified bin/fm-captain-hold.sh preserves in_flight and valid regular .meta rows"
}

test_bootstrap_refuses_invalid_meta_and_invalid_backlog_close_markers() {
  local dir out tx_dir jq_dir rc
  dir=$(make_split bootstrap-invalid)
  : > "$dir/home/.fm-primary-home"
  tx_dir=$(dirname "$(command -v tasks-axi)")
  jq_dir=$(dirname "$(command -v jq)")

  # 1a. Queued ship with regular invalid .meta variants must NOT be promoted to in_flight and must emit BACKLOG_RECONCILE.
  local tag
  for tag in empty malformed missing-proj wrong-kind; do
    wrapper_from_code "$dir" add "q-$tag" "queued $tag" --kind ship --repo firstmate >/dev/null || fail "add q-$tag failed"
    case "$tag" in
      empty) : > "$dir/home/state/q-$tag.meta" ;;
      malformed) printf 'not-key-value\n' > "$dir/home/state/q-$tag.meta" ;;
      missing-proj) printf 'kind=ship\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.6.1\n' "$dir" > "$dir/home/state/q-$tag.meta" ;;
      wrong-kind) printf 'kind=scout\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.6.1\n' "$dir" "$dir" > "$dir/home/state/q-$tag.meta" ;;
    esac
  done

  out=$(PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" 2>&1) || fail "bootstrap failed on invalid regular metas: $out"
  for tag in empty malformed missing-proj wrong-kind; do
    assert_contains "$out" "BACKLOG_RECONCILE:" "bootstrap must emit BACKLOG_RECONCILE for invalid $tag .meta"
    assert_contains "$(wrapper_from_code "$dir" show "q-$tag" --full)" "state: queued" \
      "bootstrap must NOT promote q-$tag with $tag .meta to in_flight"
    rm -f "$dir/home/state/q-$tag.meta"
  done

  # 1b. Symlinked .meta triggers unsafe worker record refusal (rc 1) with BACKLOG_RECONCILE without promoting.
  wrapper_from_code "$dir" add "q-symlink" "queued symlink" --kind ship --repo firstmate >/dev/null || fail "add q-symlink failed"
  printf 'kind=ship\nproject=%s/code\nworktree=%s/wt\nharness=headless\nspawn_gen=s1.6.1\n' "$dir" "$dir" > "$dir/sym-target.meta"
  ln -s "$dir/sym-target.meta" "$dir/home/state/q-symlink.meta"
  rc=0
  out=$(PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" 2>&1) || rc=$?
  [ "$rc" -le 1 ] || fail "bootstrap failed unexpectedly on symlink .meta (rc=$rc): $out"
  assert_contains "$out" "BACKLOG_RECONCILE:" "bootstrap must emit BACKLOG_RECONCILE for symlink .meta"
  assert_contains "$(wrapper_from_code "$dir" show q-symlink --full)" "state: queued" \
    "bootstrap must NOT promote q-symlink"
  rm -f "$dir/home/state/q-symlink.meta"

  # 2a. Pre-existing orphaned in_flight ship/scout rows (no .meta or malformed .backlog-close)
  #     must emit BACKLOG_RECONCILE: and NOT close unverified work.
  empty_backlog "$dir/home/data/backlog.md"
  "$(command -v tasks-axi)" add orphan-plain "pre-existing orphan ship" --kind ship --repo firstmate --start --file "$dir/home/data/backlog.md" >/dev/null \
    || fail "seed orphan-plain failed"
  "$(command -v tasks-axi)" add orphan-bad-bc "orphan with malformed marker" --kind scout --repo firstmate --start --file "$dir/home/data/backlog.md" >/dev/null \
    || fail "seed orphan-bad-bc failed"
  printf 'id=wrong-id\ndata=%s/home/data\nspawn_gen=s1.6.3\ncleanup_incomplete=0\nmode=close\n' \
    "$dir" > "$dir/home/state/orphan-bad-bc.backlog-close"

  out=$(PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" 2>&1) || fail "bootstrap failed on orphan rows: $out"
  assert_contains "$out" "BACKLOG_RECONCILE:" "bootstrap must emit BACKLOG_RECONCILE on orphaned in_flight rows"
  for tag in orphan-plain orphan-bad-bc; do
    assert_contains "$out" "$tag" "bootstrap BACKLOG_RECONCILE must name $tag"
    assert_contains "$(wrapper_from_code "$dir" show "$tag" --full)" "state: in_flight" \
      "bootstrap must NOT close unverified $tag"
  done
  rm -f "$dir/home/state/orphan-bad-bc.backlog-close"

  # 2b. Symlink and directory .backlog-close markers emit BACKLOG_RECONCILE without closing unverified rows.
  printf 'id=orphan-sym-bc\ndata=%s/home/data\nspawn_gen=s1.6.2\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local main\n' \
    "$dir" > "$dir/sym-bc-target"
  ln -s "$dir/sym-bc-target" "$dir/home/state/orphan-plain.backlog-close"
  rc=0
  out=$(PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" 2>&1) || rc=$?
  assert_contains "$out" "BACKLOG_RECONCILE:" "bootstrap must emit BACKLOG_RECONCILE on symlink .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show orphan-plain --full)" "state: in_flight" \
    "bootstrap must NOT close orphan-plain with symlink .backlog-close"
  rm -f "$dir/home/state/orphan-plain.backlog-close"

  mkdir -p "$dir/home/state/orphan-bad-bc.backlog-close"
  rc=0
  out=$(PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
    FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" 2>&1) || rc=$?
  assert_contains "$out" "BACKLOG_RECONCILE:" "bootstrap must emit BACKLOG_RECONCILE on directory .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show orphan-bad-bc --full)" "state: in_flight" \
    "bootstrap must NOT close orphan-bad-bc with directory .backlog-close"
  pass "fm-bootstrap.sh refuses invalid .meta, rejects symlink/dir/malformed .backlog-close, and reports orphaned in_flight rows"
}

test_bootstrap_converges_all_four_crash_windows_idempotently() {
  local dir tx_dir jq_dir round
  dir=$(make_split bootstrap-crash-windows)
  : > "$dir/home/.fm-primary-home"
  tx_dir=$(dirname "$(command -v tasks-axi)")
  jq_dir=$(dirname "$(command -v jq)")

  # Window 1 (pre-start): queued + valid headless .meta -> replays to in_flight.
  wrapper_from_code "$dir" add cw-prestart "pre-start crash" --kind ship --repo firstmate >/dev/null || fail "add cw-prestart failed"
  printf 'kind=ship\nharness=headless\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.7.1\n' \
    "$dir" "$dir" > "$dir/home/state/cw-prestart.meta"

  # Window 2a (T1->T2 matching spawn_gen): in_flight + valid .backlog-close + matching .meta -> done, both unlinked.
  wrapper_from_code "$dir" add cw-t1t2-match "t1->t2 match crash" --kind ship --repo firstmate >/dev/null || fail "add cw-t1t2-match failed"
  printf 'kind=ship\nharness=headless\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.7.2\n' \
    "$dir" "$dir" > "$dir/home/state/cw-t1t2-match.meta"
  wrapper_from_code "$dir" start cw-t1t2-match >/dev/null || fail "start cw-t1t2-match failed"
  printf 'id=cw-t1t2-match\ndata=%s/home/data\nspawn_gen=s1.7.2\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local%%20main\n' \
    "$dir" > "$dir/home/state/cw-t1t2-match.backlog-close"

  # Window 2b (T1->T2 mismatched spawn_gen): in_flight + stale .backlog-close + newer .meta -> removes ONLY stale marker.
  wrapper_from_code "$dir" add cw-t1t2-stale "t1->t2 mismatch crash" --kind ship --repo firstmate >/dev/null || fail "add cw-t1t2-stale failed"
  printf 'kind=ship\nharness=headless\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.7.3\n' \
    "$dir" "$dir" > "$dir/home/state/cw-t1t2-stale.meta"
  wrapper_from_code "$dir" start cw-t1t2-stale >/dev/null || fail "start cw-t1t2-stale failed"
  printf 'id=cw-t1t2-stale\ndata=%s/home/data\nspawn_gen=s1.7.0\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local%%20main\n' \
    "$dir" > "$dir/home/state/cw-t1t2-stale.backlog-close"

  # Window 3 (T2->T3): in_flight + valid .backlog-close (no .meta) -> done, marker unlinked.
  wrapper_from_code "$dir" add cw-t2t3 "t2->t3 crash" --kind ship --repo firstmate >/dev/null || fail "add cw-t2t3 failed"
  printf 'kind=ship\nharness=headless\nproject=%s/code\nworktree=%s/wt\nspawn_gen=s1.7.4\n' \
    "$dir" "$dir" > "$dir/home/state/cw-t2t3.meta"
  wrapper_from_code "$dir" start cw-t2t3 >/dev/null || fail "start cw-t2t3 failed"
  rm -f "$dir/home/state/cw-t2t3.meta"
  printf 'id=cw-t2t3\ndata=%s/home/data\nspawn_gen=s1.7.4\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local%%20main\n' \
    "$dir" > "$dir/home/state/cw-t2t3.backlog-close"

  # Window 4 (T3->T4): done + valid .backlog-close (no .meta) -> stays done, marker unlinked.
  printf 'Drop cw-t3t4.\n' > "$dir/cw-drop.txt"
  wrapper_from_code "$dir" add cw-t3t4 "t3->t4 crash" --kind ship --repo firstmate >/dev/null || fail "add cw-t3t4 failed"
  wrapper_from_code "$dir" "done" cw-t3t4 --drop-file "$dir/cw-drop.txt" >/dev/null || fail "done cw-t3t4 failed"
  printf 'id=cw-t3t4\ndata=%s/home/data\nspawn_gen=s1.7.5\ncleanup_incomplete=0\nmode=close\narg=--note\narg=local%%20main\n' \
    "$dir" > "$dir/home/state/cw-t3t4.backlog-close"

  # Run bootstrap replay TWICE to prove convergence and idempotency across repeated replays.
  for round in 1 2; do
    PATH="$BASE_PATH:$tx_dir:$jq_dir:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" \
      FM_BOOTSTRAP_NETWORK=skip FM_BOOTSTRAP_DETECT_ONLY=0 "$BOOTSTRAP" >/dev/null 2>&1 \
      || fail "fm-bootstrap.sh crash-window replay round $round failed"
  done

  assert_present "$dir/home/state/cw-prestart.meta" "pre-start .meta must remain after promotion"
  assert_contains "$(wrapper_from_code "$dir" show cw-prestart --full)" "state: in_flight" \
    "pre-start replay must transition cw-prestart to in_flight"

  assert_absent "$dir/home/state/cw-t1t2-match.meta" "T1->T2 matching replay must remove .meta"
  assert_absent "$dir/home/state/cw-t1t2-match.backlog-close" "T1->T2 matching replay must remove .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show cw-t1t2-match --full)" "state: done" \
    "T1->T2 matching replay must close cw-t1t2-match to done"

  assert_present "$dir/home/state/cw-t1t2-stale.meta" "T1->T2 mismatched replay must preserve newer .meta"
  assert_absent "$dir/home/state/cw-t1t2-stale.backlog-close" "T1->T2 mismatched replay must remove stale .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show cw-t1t2-stale --full)" "state: in_flight" \
    "T1->T2 mismatched replay must keep cw-t1t2-stale in_flight"

  assert_absent "$dir/home/state/cw-t2t3.backlog-close" "T2->T3 replay must remove .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show cw-t2t3 --full)" "state: done" \
    "T2->T3 replay must close cw-t2t3 to done"

  assert_absent "$dir/home/state/cw-t3t4.backlog-close" "T3->T4 replay must remove .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show cw-t3t4 --full)" "state: done" \
    "T3->T4 replay must keep cw-t3t4 done"
  pass "fm-bootstrap.sh converges all 4 crash windows (including T1->T2 gen match & mismatch) idempotently"
}

test_legacy_pre_spawn_gen_teardown_migration_and_interrupted_stamp() {
  local dir fakebin proj wt out rc pre_size
  dir=$(make_split legacy-migration)
  fakebin=$(fm_fakebin "$dir")
  proj="$dir/proj"
  wt="$dir/wt"
  fm_git_init_commit "$proj"
  git -C "$proj" branch -M main
  git -C "$proj" checkout -q -b fm/leg1
  printf 'leg1\n' > "$proj/leg1.txt"
  git -C "$proj" add leg1.txt
  git -C "$proj" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm "leg1"
  git -C "$proj" checkout -q main
  git -C "$proj" merge -q --ff-only fm/leg1
  git -C "$proj" worktree add -q "$wt" fm/leg1

  # Fake tmux reporting no live window/pane (endpoint missing/dead), or alive when FM_TEST_TMUX_ALIVE=1.
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_TMUX_ALIVE:-0}" = 1 ]; then
  case "${1:-}" in
    list-windows) printf 'fm-leg-rb\nfm-leg-ok\n'; exit 0 ;;
    list-panes) printf 'codex\n'; exit 0 ;;
    display-message) printf 'codex\n'; exit 0 ;;
    has-session) exit 0 ;;
  esac
fi
echo "no server running on /tmp/tmux-test/default" >&2
exit 1
SH
  chmod +x "$fakebin/tmux"
  fm_fake_docker "$fakebin"
  fm_fake_exit0 "$fakebin" lsof treehouse gh gh-axi

  # 1. Pre-spawn_gen legacy record: marker publish failure rolls back spawn_gen=legacy-... to pre-stamp byte size.
  wrapper_from_code "$dir" add leg-rb "legacy rollback" --kind ship --repo proj >/dev/null || fail "add leg-rb failed"
  printf 'window=firstmate:fm-leg-rb\nbackend=tmux\nproject=%s\nworktree=%s\nbranch=fm/leg1\nmodel=gpt-5.1-codex\n' \
    "$proj" "$wt" > "$dir/home/state/leg-rb.meta"
  wrapper_from_code "$dir" start leg-rb >/dev/null || fail "start legacy leg-rb failed"
  pre_size=$(wc -c < "$dir/home/state/leg-rb.meta" | tr -d ' ')
  # Pre-create state/leg-rb.backlog-close as a directory so T1 publish fails and triggers rollback.
  mkdir -p "$dir/home/state/leg-rb.backlog-close"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEARDOWN_GUARD_DONE=1 "$ROOT/bin/fm-teardown.sh" leg-rb --legacy-record 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "legacy teardown must fail when .backlog-close publish fails"
  assert_equals "$pre_size" "$(wc -c < "$dir/home/state/leg-rb.meta" | tr -d ' ')" \
    "legacy stamp rollback must restore exact pre-stamp .meta byte size"
  assert_no_grep '^spawn_gen=' "$dir/home/state/leg-rb.meta" \
    "legacy stamp rollback must remove appended spawn_gen=legacy-..."
  rmdir "$dir/home/state/leg-rb.backlog-close"

  # 2. Interrupted legacy-* stamp on disk still re-verifies endpoint death before allowing teardown.
  printf 'spawn_gen=legacy-20261212T000000Z-999\n' >> "$dir/home/state/leg-rb.meta"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_TEST_TMUX_ALIVE=1 FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEARDOWN_GUARD_DONE=1 "$ROOT/bin/fm-teardown.sh" leg-rb --legacy-record 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "interrupted legacy-* stamp with live endpoint must refuse"

  # Without --legacy-record, interrupted legacy-* stamp on windowed record refuses; with --legacy-record & dead endpoint, completes T1..T4.
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEARDOWN_GUARD_DONE=1 "$ROOT/bin/fm-teardown.sh" leg-rb 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "interrupted legacy-* stamp without --legacy-record must refuse"

  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEARDOWN_GUARD_DONE=1 "$ROOT/bin/fm-teardown.sh" leg-rb --legacy-record 2>&1); rc=$?
  expect_code 0 "$rc" "interrupted legacy-* stamp with --legacy-record and dead endpoint failed: $out"
  assert_absent "$dir/home/state/leg-rb.meta" "completed legacy teardown must remove .meta"
  assert_absent "$dir/home/state/leg-rb.backlog-close" "completed legacy teardown must remove .backlog-close"
  assert_contains "$(wrapper_from_code "$dir" show leg-rb --full)" "state: done" \
    "completed legacy teardown must move leg-rb to done"

  # 3. Fresh pre-spawn_gen record completes --legacy-record teardown cleanly through T1..T4.
  git -C "$proj" branch -q fm/leg2 main
  git -C "$proj" worktree add -q "$wt-2" fm/leg2
  wrapper_from_code "$dir" add leg-ok "legacy ok" --kind ship --repo proj >/dev/null || fail "add leg-ok failed"
  printf 'window=firstmate:fm-leg-ok\nbackend=tmux\nproject=%s\nworktree=%s\nbranch=fm/leg2\nmodel=gpt-5.1-codex\n' \
    "$proj" "$wt-2" > "$dir/home/state/leg-ok.meta"
  wrapper_from_code "$dir" start leg-ok >/dev/null || fail "start legacy leg-ok failed"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEARDOWN_GUARD_DONE=1 "$ROOT/bin/fm-teardown.sh" leg-ok --legacy-record 2>&1); rc=$?
  expect_code 0 "$rc" "fresh pre-spawn_gen --legacy-record teardown failed: $out"
  assert_absent "$dir/home/state/leg-ok.meta" "legacy teardown must remove .meta"
  assert_contains "$(wrapper_from_code "$dir" show leg-ok --full)" "state: done" \
    "legacy teardown must move leg-ok to done"
  pass "legacy pre-spawn_gen --legacy-record migration, rollback, and interrupted legacy-* stamp re-check work cleanly"
}

test_implicit_home_refuses_dev_checkout_and_linked_worktree() {
  local dir out rc
  dir="$TMP_ROOT/implicit-home-guard"
  mkdir -p "$dir/dev/bin" "$dir/dev/data"
  printf '# agents\n' > "$dir/dev/AGENTS.md"
  : > "$dir/dev/.fm-dev-checkout"
  fm_test_tasks_toml "$dir/dev/.tasks.toml"

  out=$(cd "$dir/dev" && env -u FM_HOME -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$dir/dev" "$WRAPPER" add dev-1 "should refuse" 2>&1); rc=$?
  expect_code 2 "$rc" "unset FM_HOME inside .fm-dev-checkout (got: $out)"
  assert_contains "$out" "FM_HOME" "dev-checkout refusal must name FM_HOME"
  assert_absent "$dir/dev/data/backlog.md" "dev-checkout refusal must not fork data/backlog.md"

  mkdir -p "$dir/repo/bin" "$dir/repo/data"
  printf '# agents\n' > "$dir/repo/AGENTS.md"
  printf '#!/usr/bin/env bash\n' > "$dir/repo/bin/keep.sh"
  fm_test_tasks_toml "$dir/repo/.tasks.toml"
  empty_backlog "$dir/repo/data/backlog.md"
  git -C "$dir/repo" init -q -b main
  git -C "$dir/repo" add AGENTS.md bin/keep.sh .tasks.toml
  git -C "$dir/repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm base
  git -C "$dir/repo" worktree add -q -b linked-wt "$dir/linked-wt"
  mkdir -p "$dir/linked-wt/data"

  out=$(cd "$dir/linked-wt" && env -u FM_HOME -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$dir/linked-wt" "$WRAPPER" add wt-1 "should refuse" 2>&1); rc=$?
  expect_code 2 "$rc" "unset FM_HOME inside linked git worktree (got: $out)"
  assert_contains "$out" "FM_HOME" "linked-worktree refusal must name FM_HOME"
  assert_absent "$dir/linked-wt/data/backlog.md" "linked-worktree refusal must not fork data/backlog.md"

  out=$(cd "$dir/repo" && env -u FM_HOME -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_ROOT_OVERRIDE="$dir/repo" "$WRAPPER" add primary-1 "single-home ok" 2>&1); rc=$?
  expect_code 0 "$rc" "single-home primary git checkout with unset FM_HOME failed: $out"
  assert_grep "primary-1" "$dir/repo/data/backlog.md" "single-home primary git checkout must still write its backlog"

  # Missing tasks-axi binary must fail closed (exit 1) rather than skipping with exit 0.
  local no_tx_out no_tx_rc=0
  no_tx_out=$(PATH="$BASE_PATH" /bin/bash "${BASH_SOURCE[0]}" test_implicit_home_refuses_dev_checkout_and_linked_worktree 2>&1) || no_tx_rc=$?
  expect_code 1 "$no_tx_rc" "custody suite without tasks-axi on PATH must fail closed (got: $no_tx_out)"
  assert_not_contains "$no_tx_out" "skip:" "custody suite without tasks-axi must never emit skip:"
  pass "fm-tasks-axi.sh refuses unset FM_HOME in .fm-dev-checkout and linked worktrees while keeping single-home checkouts working"
}

if [ "$#" -gt 0 ]; then
  fm_test_run_cases -- "$@"
  exit 0
fi

test_start_refuses_missing_empty_malformed_missing_field_wrong_kind_and_symlink_meta
test_reopen_refuses_live_meta_and_backlog_close
test_direct_done_close_refuses_regular_and_symlink_meta
test_update_edit_refuses_state_status_and_unsafe_kind_mutations
test_captain_hold_unmodified_preserves_in_flight_and_meta_rows
test_bootstrap_refuses_invalid_meta_and_invalid_backlog_close_markers
test_bootstrap_converges_all_four_crash_windows_idempotently
test_legacy_pre_spawn_gen_teardown_migration_and_interrupted_stamp
test_implicit_home_refuses_dev_checkout_and_linked_worktree
