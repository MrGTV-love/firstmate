#!/usr/bin/env bash
# Behavior tests for single-task parent-to-secondmate steering (--task, <= 4096B
# cap, registry-backed multi-task bundling refusal, and --bulk-reconcile).
#
# Contract validation record:
# 1. Invariant: Every unflagged marked parent-to-secondmate steer stays <= 4096
#    bytes and references at most one existing task in the target secondmate home.
# 2. Authority: Validated solution.md Seam 3 + docs/guards/registry.json (send-secondmate-single-task).
# 3. Boundary: bin/fm-send.sh invoked against a local secondmate target.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-single-task)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

make_tmux_stub() {
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat >"$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  send-keys) exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) printf 'fm-machinery\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  printf '%s' "$fb"
}

setup_parent_and_secondmate() {
  local case_dir="$TMP_ROOT/$1"
  mkdir -p "$case_dir/main/state" "$case_dir/main/data" "$case_dir/main/config"
  mkdir -p "$case_dir/sm/state" "$case_dir/sm/data" "$case_dir/sm/config"
  printf 'window=fm-machinery\nbackend=tmux\nharness=claude\nkind=secondmate\nworktree=%s\n' \
    "$case_dir/sm" > "$case_dir/main/state/fm-machinery.meta"
  printf -- '- fm-machinery - Machinery domain (home: %s; scope: Firstmate tasks; projects: ; added 2026-12-01)\n' \
    "$case_dir/sm" > "$case_dir/main/data/secondmates.md"
  printf 'window=fm-task-alpha\nkind=ship\n' > "$case_dir/sm/state/task-alpha.meta"
  printf 'window=fm-task-beta\nkind=ship\n' > "$case_dir/sm/state/task-beta.meta"
  cat > "$case_dir/sm/data/backlog.md" <<'EOF'
## In flight
- [task-alpha] Alpha slice

## Queued
- [id: task-gamma] Gamma queued slice
EOF
  printf '%s' "$case_dir"
}

test_single_task_send_writes_task_header_and_admits() {
  local case_dir fb rc rec body
  case_dir=$(setup_parent_and_secondmate single-ok)
  fb=$(make_tmux_stub "$case_dir")
  rc=0
  PATH="$fb:$PATH" FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" \
    "$SEND" fm-machinery --answers-none --task task-alpha \
    "Ship task-alpha via bin/fm-control.sh and report via fm-from-firstmate." \
    > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  expect_code 0 "$rc" "single-task marked secondmate send must succeed: $(cat "$case_dir/err")"
  rec="$case_dir/main/state/fm-machinery.inbox/001.msg"
  assert_present "$rec" "inbox record 001.msg was written"
  assert_grep 'task=task-alpha' "$rec" "inbox header records task=task-alpha"
  body=$(fm_task_inbox_body "$rec")
  assert_contains "$body" "Ship task-alpha via bin/fm-control.sh" "inbox body round-trips intact"
  assert_grep '"guard":"send-secondmate-single-task"' "$case_dir/guard-events.jsonl" \
    "guard telemetry records allow decision"
  pass "single-task marked secondmate send writes task=<id> header without false positives on script/marker names"
}

test_multi_task_and_oversized_sends_refuse_unless_bulk_reconcile() {
  local case_dir fb rc big_body
  case_dir=$(setup_parent_and_secondmate bundle-refuse)
  fb=$(make_tmux_stub "$case_dir")

  # 1. Bundling two existing tasks from state/*.meta and backlog.md refuses before enqueue.
  rc=0
  PATH="$fb:$PATH" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" \
    "$SEND" fm-machinery --answers-none \
    "Merge task-alpha and start queued task-gamma next." \
    > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  expect_code 1 "$rc" "unflagged multi-task secondmate send must fail closed"
  assert_grep 'references multiple existing tasks in fm-machinery (task-alpha, task-gamma)' "$case_dir/err" \
    "refusal names the bundled tasks"
  assert_absent "$case_dir/main/state/fm-machinery.inbox/001.msg" "refused send writes no inbox record"

  # 2. Oversized (> 4096 byte) single-task send refuses before enqueue.
  big_body="Ship task-alpha: $(python3 -c 'print("x" * 4100)')"
  rc=0
  PATH="$fb:$PATH" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" \
    "$SEND" fm-machinery --answers-none --task task-alpha "$big_body" \
    > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  expect_code 1 "$rc" "oversized marked secondmate send must fail closed"
  assert_grep '4096 byte single-task limit' "$case_dir/err" "refusal cites 4096 byte limit"
  assert_absent "$case_dir/main/state/fm-machinery.inbox/001.msg" "oversized refusal writes no inbox record"

  # 3. Explicit --bulk-reconcile permits an intentional multi-task reconciliation sweep.
  rc=0
  PATH="$fb:$PATH" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" \
    "$SEND" fm-machinery --answers-none --bulk-reconcile \
    "Reconcile task-alpha, task-beta, and task-gamma after restart." \
    > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  expect_code 0 "$rc" "--bulk-reconcile must permit explicit multi-task sweep: $(cat "$case_dir/err")"
  assert_present "$case_dir/main/state/fm-machinery.inbox/001.msg" "bulk-reconcile sweep writes inbox record"

  pass "multi-task and >4096B secondmate requests fail closed before correlation/enqueue unless --bulk-reconcile is passed"
}

test_single_task_send_writes_task_header_and_admits
test_multi_task_and_oversized_sends_refuse_unless_bulk_reconcile
