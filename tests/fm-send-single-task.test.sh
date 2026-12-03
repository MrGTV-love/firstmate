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

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-send-single-task)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
FIXTURE_LIB_STATE="$TMP_ROOT/lib-home/state"
export FM_HOME="$TMP_ROOT/lib-home" FM_STATE_OVERRIDE="$FIXTURE_LIB_STATE"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"
unset FM_HOME FM_STATE_OVERRIDE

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
  printf 'window=fm-machinery\nbackend=tmux\nharness=claude\nkind=secondmate\nhome=%s\n' \
    "$case_dir/sm" > "$case_dir/main/state/fm-machinery.meta"
  printf -- '- fm-machinery - Machinery domain (home: %s; scope: Firstmate tasks; projects: ; added 2026-12-01)\n' \
    "$case_dir/sm" > "$case_dir/main/data/secondmates.md"
  printf 'window=fm-task-alpha\nkind=ship\n' > "$case_dir/sm/state/task-alpha.meta"
  printf 'window=fm-task-beta\nkind=ship\n' > "$case_dir/sm/state/task-beta.meta"
  cat > "$case_dir/sm/data/backlog.md" <<'EOF'
## In flight
- [ ] task-alpha - Alpha slice

## Queued
- [ ] task-gamma - Gamma queued slice

## Done
- [x] task-omega.v2 - Omega second cut (done 2026-11-30)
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

run_send() {  # <case-dir> <fakebin> <fm-send args...>; echoes the exit code
  local case_dir=$1 fb=$2 rc=0
  shift 2
  PATH="$fb:$PATH" FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" \
    "$SEND" "$@" > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  printf '%s' "$rc"
}

inbox_count() {  # <case-dir>
  find "$1/main/state/fm-machinery.inbox" -name '*.msg' 2>/dev/null | wc -l | tr -d '[:space:]'
}

test_task_mentions_follow_backlog_rows_and_punctuation() {
  local case_dir fb rc
  case_dir=$(setup_parent_and_secondmate mentions)
  fb=$(make_tmux_stub "$case_dir")

  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Finish task-alpha and start task-beta.")
  expect_code 1 "$rc" "a sentence-final period must not hide the second task"
  assert_grep '(task-alpha, task-beta)' "$case_dir/err" "refusal names both punctuation-delimited tasks"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Queue (task-gamma), then task-alpha: both today")
  expect_code 1 "$rc" "queued backlog rows without meta files are existing tasks"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --task task-beta "Ship it, then task-alpha.")
  expect_code 1 "$rc" "the --task binding counts as one of the mentioned tasks"
  [ "$(inbox_count "$case_dir")" = 0 ] || fail "a refused send wrote an inbox record"

  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "For task-alpha: mark x done and read state/task-beta.meta.")
  expect_code 0 "$rc" "a checkbox mark and a longer dotted name are not task mentions: $(cat "$case_dir/err")"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Reopen task-omega.v2.")
  expect_code 0 "$rc" "a dotted task id at the end of a sentence is one task: $(cat "$case_dir/err")"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Reopen task-omega.v2, then task-gamma")
  expect_code 1 "$rc" "a dotted task id still counts next to a second task"
  pass "task mentions use checkbox backlog rows and punctuation-delimited ids"
}

test_failed_task_lookup_refuses_the_send() {
  local case_dir fb rc
  [ "$(id -u)" != 0 ] || { pass "skipped as root: an unreadable backlog cannot be simulated"; return 0; }
  case_dir=$(setup_parent_and_secondmate lookup-fail)
  fb=$(make_tmux_stub "$case_dir")
  chmod 000 "$case_dir/sm/data/backlog.md"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge task-alpha and task-gamma.")
  chmod 644 "$case_dir/sm/data/backlog.md"
  expect_code 1 "$rc" "an unreadable backlog must refuse the send"
  assert_grep 'could not be read' "$case_dir/err" "refusal names the failed lookup"
  assert_grep '"source_ok":false' "$case_dir/guard-events.jsonl" "the deny event records the unreadable source"
  [ "$(inbox_count "$case_dir")" = 0 ] || fail "a failed lookup wrote an inbox record"
  [ -z "$(find "$case_dir/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "a failed lookup left a pending-reply expectation"

  pass "a failed task lookup refuses before any expectation or record"
}

set_secondmate_home() {  # <case-dir> <home-line-or-empty>
  printf 'window=fm-machinery\nbackend=tmux\nharness=claude\nkind=secondmate\n%s' "$2" \
    > "$1/main/state/fm-machinery.meta"
}

assert_lookup_refused() {  # <case-dir> <rc> <what>
  expect_code 1 "$2" "$3 must refuse the send"
  assert_grep 'could not be read' "$1/err" "$3: refusal names the failed lookup"
  assert_grep '"source_ok":false' "$1/guard-events.jsonl" "$3: the deny event records the failed source"
  [ "$(inbox_count "$1")" = 0 ] || fail "$3 wrote an inbox record"
  [ -z "$(find "$1/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "$3 left a pending-reply expectation"
}

test_unresolvable_or_unreachable_home_refuses_the_send() {
  local case_dir fb rc
  case_dir=$(setup_parent_and_secondmate home-fail)
  fb=$(make_tmux_stub "$case_dir")

  set_secondmate_home "$case_dir" "$(printf 'home=%s\n' "$case_dir/gone")"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Ship task-alpha.")
  assert_lookup_refused "$case_dir" "$rc" "a missing secondmate home"

  set_secondmate_home "$case_dir" ""
  : > "$case_dir/main/data/secondmates.md"; : > "$case_dir/guard-events.jsonl"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Ship task-alpha.")
  assert_lookup_refused "$case_dir" "$rc" "an unrecorded secondmate home"

  [ "$(id -u)" != 0 ] || { pass "skipped as root: an unsearchable ancestor cannot be simulated"; return 0; }
  mkdir -p "$case_dir/vault/sm/state"
  printf 'window=w\nkind=ship\n' > "$case_dir/vault/sm/state/task-alpha.meta"
  printf 'window=w\nkind=ship\n' > "$case_dir/vault/sm/state/task-beta.meta"
  set_secondmate_home "$case_dir" "$(printf 'home=%s\n' "$case_dir/vault/sm")"
  : > "$case_dir/guard-events.jsonl"
  chmod 000 "$case_dir/vault"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge task-alpha and task-beta.")
  chmod 755 "$case_dir/vault"
  assert_lookup_refused "$case_dir" "$rc" "a home under an unsearchable ancestor"
  pass "an unrecorded, missing, or unreachable local home refuses before any expectation or record"
}

test_backlog_rows_yield_only_their_task_ids() {
  local case_dir fb rc id
  case_dir=$(setup_parent_and_secondmate backlog-forms)
  fb=$(make_tmux_stub "$case_dir")
  rm -f "$case_dir/sm/state/"*.meta
  printf '%s\r\n' '## Queued' '- [ ] [task-alpha] Alpha slice' '- [~] Some prose [id: task-beta]' \
    '- [X] task-delta: Delta slice' '- [ ] Fix the login bug' '- [ ] Review the changes' \
    '- [ ] add tests for guard' '- [ ] _followup - Queued follow-up' '- **-lead** - Bold lead' \
    '- [ ] [_brk] Bracketed slice' '- [~] More prose [id: -tag]' > "$case_dir/sm/data/backlog.md"

  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge task-alpha and task-beta.")
  expect_code 1 "$rc" "a bracketed id and an [id: ] tag are both existing tasks"
  assert_grep '(task-alpha, task-beta)' "$case_dir/err" "refusal names the ids without brackets"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-delta, then task-alpha.")
  expect_code 1 "$rc" "a colon-delimited id on a checked row is an existing task"
  for id in _followup -lead _brk -tag; do
    rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge $id and task-alpha.")
    expect_code 1 "$rc" "a queued id that starts with _ or - is an existing task ($id)"
    assert_grep "($id, task-alpha)" "$case_dir/err" "refusal names the id that starts with _ or - ($id)"
  done
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Fix the build, Review it, then add Some tests for task-alpha.")
  expect_code 0 "$rc" "prose words that open a checkbox row are not task ids: $(cat "$case_dir/err")"
  printf '%s\n' '- [ ] fix: investigate timeout [id: task-alpha]' '- [ ] [note] Tagged [id: task-beta]' > "$case_dir/sm/data/backlog.md"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "For task-alpha, fix the timeout and note it.")
  expect_code 0 "$rc" "an [id: ] tag replaces the leading-title and bracketed-prefix guesses: $(cat "$case_dir/err")"
  printf '%s\n' '- [ ] fix: timeout [id=task-alpha]' '- [ ] note: slice id=task-beta' > "$case_dir/sm/data/backlog.md"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge task-alpha and task-beta.")
  expect_code 1 "$rc" "id= tags are both existing tasks"
  assert_grep '(task-alpha, task-beta)' "$case_dir/err" "refusal names the id= tag ids"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "For task-alpha, fix the timeout and note it.")
  expect_code 0 "$rc" "an id= tag replaces the leading-title guess: $(cat "$case_dir/err")"
  for id in '[id: task-dot.]' '[id=task-dot.]'; do
    printf '%s\n' "- [ ] Dotted slice $id" '- [ ] note: slice id=task-beta.' > "$case_dir/sm/data/backlog.md"
    rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --task task-dot. "Also finish task-beta today.")
    expect_code 1 "$rc" "a bracketed tag keeps its trailing period and a bare id= drops sentence punctuation ($id)"
    assert_grep '(task-dot., task-beta)' "$case_dir/err" "refusal names both exact ids ($id)"
  done
  printf '%s\n' '- [ ] Short slice [id: task-dot]' '- [ ] Dotted slice [id: task-dot.]' > "$case_dir/sm/data/backlog.md"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --task task-dot. "Finish task-dot.")
  expect_code 0 "$rc" "an id wholly inside the bound longer id is one task: $(cat "$case_dir/err")"
  pass "backlog rows yield bracketed, tagged, and delimited ids, never prose words"
}

test_registry_lookup_follows_the_configured_data_directory() {
  local case_dir fb rc
  case_dir=$(setup_parent_and_secondmate data-override)
  fb=$(make_tmux_stub "$case_dir")
  printf 'window=fm-machinery\nbackend=tmux\nharness=claude\nkind=secondmate\n' > "$case_dir/main/state/fm-machinery.meta"
  mkdir -p "$case_dir/other-data"
  mv "$case_dir/main/data/secondmates.md" "$case_dir/other-data/secondmates.md"
  rc=$(FM_DATA_OVERRIDE="$case_dir/other-data" run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge task-alpha and task-beta.")
  expect_code 1 "$rc" "the registry in the configured data directory names the home that owns the tasks"
  assert_grep '(task-alpha, task-beta)' "$case_dir/err" "refusal names the tasks of the registered home"
  pass "a secondmate without home= resolves its registry from the configured data directory"
}

test_child_named_like_the_secondmate_and_every_task_row_form_count() {
  local case_dir fb rc
  case_dir=$(setup_parent_and_secondmate rowforms)
  fb=$(make_tmux_stub "$case_dir")
  printf 'window=fm-own\nkind=ship\n' > "$case_dir/sm/state/fm-machinery.meta"
  printf '%s\n' '## Queued' '* [ ] task-star - Star slice' '*   [x]   task-wide - Wide slice' \
 '- [ ] task-gap  -  Gap slice' \
    '- **task-bold** - Bold slice' > "$case_dir/sm/data/backlog.md"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Merge fm-machinery, then task-alpha.")
  expect_code 1 "$rc" "a child task named like the secondmate is an existing task"
  assert_grep '(fm-machinery, task-alpha)' "$case_dir/err" "refusal names the child that shares the secondmate id"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-star, then task-alpha.")
  expect_code 1 "$rc" "a star-bullet checkbox row is an existing task"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-wide, then task-alpha.")
  expect_code 1 "$rc" "a checkbox row with wide spacing is an existing task"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-gap, then task-alpha.")
  expect_code 1 "$rc" "a checkbox row with a wide dash gap is an existing task"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-bold, then task-alpha.")
  expect_code 1 "$rc" "a bold-id row is an existing task"
  assert_grep '(task-alpha, task-bold)' "$case_dir/err" "refusal names the bold-row id without its markers"
  [ "$(inbox_count "$case_dir")" = 0 ] || fail "a refused send wrote an inbox record"
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Close task-star only.")
  expect_code 0 "$rc" "one star-row task must pass: $(cat "$case_dir/err")"
  pass "a child sharing the secondmate id and every backlog task row form count as existing tasks"
}

test_guard_checks_a_send_that_reuses_a_correlation() {
  local case_dir fb rc corr big_body
  case_dir=$(setup_parent_and_secondmate corr)
  fb=$(make_tmux_stub "$case_dir")
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "corr=0123456789abcdef Merge task-alpha and task-beta.")
  expect_code 1 "$rc" "an unknown correlation token must not exempt a multi-task request"
  assert_grep 'references multiple existing tasks' "$case_dir/err" "the stale-token request met the guard"
  rc=0
  PATH="$fb:$PATH" FM_SEND_SETTLE=0 FM_HOME="$case_dir/main" FM_PENDING_REPLY_EXISTING_CORR=0123456789abcdef \
    "$SEND" fm-machinery --fire-and-forget fedcba9876543210 "Merge task-alpha and task-beta." \
    > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  expect_code 1 "$rc" "fire-and-forget reuses no correlation, so the variable must not exempt it"
  assert_grep 'references multiple existing tasks' "$case_dir/err" "the fire-and-forget request met the guard"
  [ "$(inbox_count "$case_dir")" = 0 ] || fail "a refused send wrote an inbox record"

  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Ship task-alpha.")
  expect_code 0 "$rc" "the original single-task request must be admitted: $(cat "$case_dir/err")"
  corr=$(find "$case_dir/main/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | head -1)
  corr=${corr##*/}
  [ -n "$corr" ] || fail "the admitted request left no open correlation to reuse"
  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_send "$case_dir" "$fb" fm-machinery --answers-none \
    "Merge task-alpha and task-beta.")
  expect_code 1 "$rc" "a new multi-task message must not ride an open correlation"
  assert_grep 'references multiple existing tasks' "$case_dir/err" "the correlation-reusing request met the guard"
  big_body="Ship task-alpha: $(python3 -c 'print("x" * 4100)')"
  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_send "$case_dir" "$fb" fm-machinery --answers-none "$big_body")
  expect_code 1 "$rc" "a new oversized message must not ride an open correlation"
  assert_grep '4096 byte single-task limit' "$case_dir/err" "the oversized correlation-reusing request met the guard"
  [ "$(inbox_count "$case_dir")" = 1 ] || fail "a refused correlation-reusing send wrote an inbox record"

  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_send "$case_dir" "$fb" fm-machinery --answers-none "Ship task-alpha.")
  expect_code 0 "$rc" "a single-task retry on its correlation must pass: $(cat "$case_dir/err")"
  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_send "$case_dir" "$fb" fm-machinery --answers-none --bulk-reconcile \
    "Reconcile task-alpha and task-beta.")
  expect_code 0 "$rc" "a bulk retry on its correlation must pass with --bulk-reconcile: $(cat "$case_dir/err")"
  [ "$(inbox_count "$case_dir")" = 3 ] || fail "the admitted retries did not each write their record"
  [ "$(find "$case_dir/main/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "a correlation-reusing send minted a second expectation"
  pass "a send that reuses a correlation meets the guard like any other marked request"
}

test_recovery_repost_keeps_only_the_original_bulk_authorization() {
  local case_dir fb rc bulk corr rec expected
  for bulk in 1 0; do
    case_dir=$(setup_parent_and_secondmate "recovery-bulk-$bulk")
    fb=$(make_tmux_stub "$case_dir")
    rm -f "$case_dir/sm/state/"*.meta
    : > "$case_dir/sm/data/backlog.md"
    if [ "$bulk" = 1 ]; then
      rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --bulk-reconcile "Reconcile task-alpha and task-beta.")
    else
      rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none "Reconcile task-alpha and task-beta.")
    fi
    expect_code 0 "$rc" "the original request must be admitted: $(cat "$case_dir/err")"
    printf '%s\n' '- [ ] [task-alpha] Alpha' '- [ ] [task-beta] Beta' > "$case_dir/sm/data/backlog.md"
    corr=$(find "$case_dir/main/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | head -1)
    corr=${corr##*/}
    rec="$case_dir/main/state/pending-replies/$corr"
    PATH="$fb:$PATH" FM_SEND_SETTLE=0 bash -c '
      . "$1/bin/fm-pending-reply-lib.sh"
      fm_pending_reply_set "$3" request_turn_completed_epoch 1
      fm_pending_reply_set "$3" grace_secs 0
      fm_pending_reply_send_recovery "$2" "$4"
    ' _ "$ROOT" "$case_dir/main/state" "$rec" "$corr" > "$case_dir/out" 2> "$case_dir/err" || true
    expected=$((1 + bulk))
    [ "$(inbox_count "$case_dir")" = "$expected" ] \
      || fail "bulk=$bulk recovery left $(inbox_count "$case_dir") records, expected $expected: $(cat "$case_dir/err")"
  done
  pass "a recovery repost passes --bulk-reconcile only when the original send did"
}

test_recovery_repost_keeps_the_original_task_binding() {
  local case_dir fb rc corr
  case_dir=$(setup_parent_and_secondmate recovery-task)
  fb=$(make_tmux_stub "$case_dir")
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --task task-alpha "Report the current status.")
  expect_code 0 "$rc" "the original bound request must be admitted: $(cat "$case_dir/err")"
  corr=$(find "$case_dir/main/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | head -1)
  corr=${corr##*/}
  PATH="$fb:$PATH" FM_SEND_SETTLE=0 bash -c '
    . "$1/bin/fm-pending-reply-lib.sh"
    rec="$2/pending-replies/$3"
    fm_pending_reply_set "$rec" request_turn_completed_epoch 1
    fm_pending_reply_set "$rec" grace_secs 0
    fm_pending_reply_send_recovery "$2" "$3"
  ' _ "$ROOT" "$case_dir/main/state" "$corr" > "$case_dir/out" 2> "$case_dir/err" || true
  assert_present "$case_dir/main/state/fm-machinery.inbox/002.msg" "recovery writes its record: $(cat "$case_dir/err")"
  assert_grep 'task=task-alpha' "$case_dir/main/state/fm-machinery.inbox/002.msg" "the repost keeps the task binding"
  pass "a recovery repost keeps the original --task binding"
}

test_task_binding_is_refused_on_the_typed_plane() {
  local case_dir fb rc
  case_dir=$(setup_parent_and_secondmate typed)
  fb=$(make_tmux_stub "$case_dir")
  rc=$(run_send "$case_dir" "$fb" fm-machinery --answers-none --task task-alpha "/compact")
  expect_code 1 "$rc" "--task on a slash command must be refused"
  assert_grep 'writes no record' "$case_dir/err" "refusal explains the typed plane"
  [ -z "$(find "$case_dir/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "the refused typed send left a pending-reply expectation"
  pass "--task is refused where no inbox record would carry it"
}

test_idempotent_enqueue_refuses_a_conflicting_task_binding() {
  local state="$TMP_ROOT/idem/state" first again rc=0
  mkdir -p "$state"
  first=$(fm_task_inbox_write_idempotent "$state" sm "same body" "" task-alpha) || fail "first bound enqueue failed"
  again=$(fm_task_inbox_write_idempotent "$state" sm "same body" "" task-alpha) || fail "identical bound enqueue failed"
  [ "$first" = "$again" ] || fail "an identical bound enqueue must land on the same record"
  fm_task_inbox_write_idempotent "$state" sm "same body" "" task-beta > "$TMP_ROOT/idem/out" 2> "$TMP_ROOT/idem/err" || rc=$?
  expect_code 2 "$rc" "the same body bound to another task must fail as a binding conflict"
  rc=0
  fm_task_inbox_write_idempotent "$state" sm "same body" "" > "$TMP_ROOT/idem/out" 2>> "$TMP_ROOT/idem/err" || rc=$?
  expect_code 2 "$rc" "the same body with no binding must not reuse a bound record"
  [ -d "$FIXTURE_LIB_STATE" ] || fail "sourcing the inbox library did not create its state under the fixture"
  [ "$(find "$state/sm.inbox" -name '*.msg' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "a conflicting enqueue wrote a second record"
  pass "an idempotent enqueue never reuses a record bound to a different task"
}

test_idempotent_enqueue_keeps_the_binding_check_across_a_mid_scan_ack() {
  local state="$TMP_ROOT/ackrace/state" first again rc=0
  mkdir -p "$state"
  first=$(fm_task_inbox_write_idempotent "$state" sm "raced body" "" task-alpha) || fail "first bound enqueue failed"
  eval "_real$(declare -f _fm_task_inbox_file_equals)"
  _fm_task_inbox_file_equals() {
    local rc=0
    _real_fm_task_inbox_file_equals "$@" || rc=$?
    if [ -e "$first" ]; then mkdir -p "${first%/*}/handled" && mv "$first" "${first%/*}/handled/"; fi
    return "$rc"
  }
  again=$(fm_task_inbox_write_idempotent "$state" sm "raced body" "" task-alpha) || rc=$?
  expect_code 0 "$rc" "an identical bound retry must survive an ack that lands mid-scan"
  [ "$again" = "${first%/*}/handled/${first##*/}" ] || fail "the retry must land on the acknowledged record, got '$again'"
  mv "$again" "$first"
  rc=0
  fm_task_inbox_write_idempotent "$state" sm "raced body" "" > "$TMP_ROOT/ackrace/out" 2> "$TMP_ROOT/ackrace/err" || rc=$?
  expect_code 2 "$rc" "an unbound retry must not adopt a bound record acknowledged mid-scan"
  mv "${first%/*}/handled/${first##*/}" "$first"
  rc=0
  fm_task_inbox_write_idempotent "$state" sm "raced body" "" task-beta > "$TMP_ROOT/ackrace/out" 2>> "$TMP_ROOT/ackrace/err" || rc=$?
  expect_code 2 "$rc" "a retry bound to another task must still conflict after a mid-scan ack"
  eval "$(declare -f _real_fm_task_inbox_file_equals | sed '1s/^_real//')"
  [ "$(find "$state/sm.inbox" -name '*.msg' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "a retry across an ack wrote a second record"
  pass "an ack that lands mid-scan neither fakes nor hides a task binding conflict"
}

# A remote secondmate: fm-send crosses the real fm-on.sh with a stub ssh that
# decodes the entrypoint argv and runs the real host-local command.
setup_remote_case() {  # <name> -> echoes case dir (parent home main/, remote home rsm/)
  local case_dir="$TMP_ROOT/$1" fb
  mkdir -p "$case_dir/main/state" "$case_dir/main/data" "$case_dir/rsm/state/parent-route" \
    "$case_dir/rsm/data" "$case_dir/rsm/bin"
  printf 'rsm\n' > "$case_dir/rsm/.fm-secondmate-home"
  printf '# remote fixture\n' > "$case_dir/rsm/AGENTS.md"
  fm_write_meta "$case_dir/rsm/state/parent-route/rsm.meta" "window=fm-remote:p1" "worktree=-" "project=-" \
    "backend=herdr" "endpoint_task_id=rsm" "harness=claude" "herdr_session=fm-remote" \
    "herdr_workspace_id=w1" "herdr_tab_id=t1" "herdr_pane_id=p1"
  printf 'window=w\nkind=ship\n' > "$case_dir/rsm/state/task-alpha.meta"
  printf -- '- [ ] task-gamma - Gamma queued slice\n' > "$case_dir/rsm/data/backlog.md"
  fm_write_meta "$case_dir/main/state/rsm.meta" "window=fm-remote:p1" "endpoint_task_id=rsm" "harness=claude" \
    "kind=secondmate" "mode=secondmate" "yolo=off" "remote_host=remote-mac" "remote_root=/remote/root" \
    "remote_backend=herdr" "remote_herdr_session=fm-remote" "remote_target=fm-remote:p1"
  printf -- '- rsm - remote domain (host: remote-mac; root: /remote/root; home: %s; scope: remote; projects: alpha; added 2026-12-01)\n' \
    "$case_dir/rsm" > "$case_dir/main/data/secondmates.md"
  fb=$(make_tmux_stub "$case_dir")
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
[ -z "${FM_FAKE_SSH_RC:-}" ] || exit "$FM_FAKE_SSH_RC"
while [ "$#" -gt 0 ]; do case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac; done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
rc=0
if [ "${rargs[1]:-}" = task-ids ] && [ -n "${FM_FAKE_SSH_TASK_IDS_BYTES:-}" ]; then
  env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" "$FM_REMOTE_CODE_ROOT/bin/${rargs[0]}" "${rargs[@]:1}" \
    | head -c "$FM_FAKE_SSH_TASK_IDS_BYTES"
  exit 0
fi
env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" "$FM_REMOTE_CODE_ROOT/bin/${rargs[0]}" "${rargs[@]:1}" || rc=$?
[ "${rargs[1]:-}" != send ] || [ -z "${FM_FAKE_SSH_LOSE_SEND:-}" ] || exit 255
exit "$rc"
SH
  chmod +x "$fb/fake-ssh"
  printf '%s' "$case_dir"
}

run_remote_send() {  # <case-dir> <fm-send args...>; echoes the exit code
  local case_dir=$1 rc=0
  shift
  PATH="$case_dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$case_dir/main" FM_SEND_SETTLE=0 \
    FM_SSH_BIN="$case_dir/fakebin/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
    "$SEND" "$@" > "$case_dir/out" 2> "$case_dir/err" || rc=$?
  printf '%s' "$rc"
}

test_remote_secondmate_is_checked_on_its_host_and_keeps_the_task_binding() {
  local case_dir rc rec
  case_dir=$(setup_remote_case remote)
  rc=$(run_remote_send "$case_dir" rsm "Merge task-alpha and start task-gamma.")
  expect_code 1 "$rc" "two tasks of the remote home must refuse the send"
  assert_grep '(task-alpha, task-gamma)' "$case_dir/err" "refusal names the remote home's tasks"
  [ -z "$(find "$case_dir/rsm/state/parent-route" -name '*.msg')" ] || fail "a refused remote send wrote a record"
  [ -z "$(find "$case_dir/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "a refused remote send left a pending-reply expectation"

  rc=0
  FM_FAKE_SSH_RC=255 run_remote_send "$case_dir" rsm "Ship task-alpha." > "$case_dir/rc" || true
  expect_code 1 "$(cat "$case_dir/rc")" "an unreachable remote task lookup must refuse the send"
  assert_grep 'could not be read' "$case_dir/err" "refusal names the failed remote lookup"
  [ -z "$(find "$case_dir/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "a failed remote lookup left a pending-reply expectation"

  rc=$(run_remote_send "$case_dir" rsm --task task-alpha "Ship task-alpha.")
  expect_code 0 "$rc" "a single-task remote send must succeed: $(cat "$case_dir/err")"
  rec=$(find "$case_dir/rsm/state/parent-route/rsm.inbox" -name '*.msg' | head -1)
  [ -n "$rec" ] || fail "the remote send wrote no record"
  assert_grep 'task=task-alpha' "$rec" "the remote record header carries the task binding"
  pass "a remote secondmate send is checked against its own home and keeps task=<id>"
}

test_remote_task_lookup_never_recreates_a_retired_home() {
  local case_dir rc out
  case_dir=$(setup_remote_case retired)
  rm -rf "$case_dir/rsm"
  rc=$(run_remote_send "$case_dir" rsm "Ship task-alpha.")
  expect_code 1 "$rc" "a send to a retired remote home must refuse"
  assert_grep 'could not be read' "$case_dir/err" "refusal names the failed remote lookup"
  [ ! -e "$case_dir/rsm" ] || fail "the send recreated the retired remote home"
  rc=0
  out=$(FM_HOME="$case_dir/rsm" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-remote-secondmate-control.sh" task-ids rsm 2>&1) || rc=$?
  expect_code 1 "$rc" "task-ids on an absent home must fail: $out"
  [ ! -e "$case_dir/rsm" ] || fail "task-ids recreated the retired remote home"
  out=$(FM_HOME="$case_dir/rsm" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-remote-secondmate-control.sh" retire rsm 2>&1) \
    || fail "retire after the lookup must take the already-retired path: $out"
  assert_contains "$out" "already-retired: rsm" "retire must still see the home as retired"
  pass "a task lookup on a retired remote home fails without recreating the home"
}

test_remote_task_list_cut_short_refuses_the_send() {
  local case_dir rc
  case_dir=$(setup_remote_case cut)
  rc=0
  FM_FAKE_SSH_TASK_IDS_BYTES=15 run_remote_send "$case_dir" rsm "Ship task-gamma." > "$case_dir/rc" || true
  expect_code 1 "$(cat "$case_dir/rc")" "a remote task list cut short by the transport must refuse the send"
  assert_grep 'could not be read' "$case_dir/err" "refusal names the incomplete remote lookup"
  [ -z "$(find "$case_dir/rsm/state/parent-route" -name '*.msg')" ] || fail "a send on a cut-short task list wrote a record"
  [ -z "$(find "$case_dir/main/state/pending-replies" -type f 2>/dev/null)" ] \
    || fail "a send on a cut-short task list left a pending-reply expectation"
  rm -f "$case_dir/rsm/state/"*.meta "$case_dir/rsm/data/backlog.md"
  rc=$(run_remote_send "$case_dir" rsm "Ship the first slice.")
  expect_code 0 "$rc" "a complete, empty remote task list must admit the send: $(cat "$case_dir/err")"
  pass "a remote task list is trusted only when its end-of-list line arrives"
}

test_remote_task_lookup_leaves_an_unseeded_state_dir_absent() {
  local case_dir rc=0 out
  case_dir=$(setup_remote_case nostate)
  rm -rf "$case_dir/rsm/state"
  out=$(FM_HOME="$case_dir/rsm" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-remote-secondmate-control.sh" task-ids rsm 2>&1) || rc=$?
  expect_code 1 "$rc" "task-ids on a home without state/ must fail: $out"
  [ ! -e "$case_dir/rsm/state" ] || fail "task-ids created state/ in a home that had none"
  rm -f "$case_dir/rsm/.fm-secondmate-home"
  rc=0
  out=$(FM_HOME="$case_dir/rsm" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-remote-secondmate-control.sh" task-ids rsm 2>&1) || rc=$?
  expect_code 1 "$rc" "task-ids on an unseeded home must fail: $out"
  [ ! -e "$case_dir/rsm/state" ] || fail "task-ids created state/ in an unseeded home"
  pass "a remote task lookup rejects a home without state/ and creates nothing there"
}

test_remote_binding_conflict_keeps_the_landed_delivery_uncertain() {
  local case_dir rc pend corr
  case_dir=$(setup_remote_case conflict)
  FM_FAKE_SSH_LOSE_SEND=1 run_remote_send "$case_dir" rsm --task task-alpha "Ship the slice." > "$case_dir/rc" || true
  expect_code 1 "$(cat "$case_dir/rc")" "a send whose transport is lost after landing must report unconfirmed"
  pend=$(find "$case_dir/main/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | head -1)
  [ -n "$pend" ] || fail "the unconfirmed send kept no expectation"
  corr=${pend##*/}
  assert_grep 'phase=delivery_unknown' "$pend" "the landed-but-lost send records unknown delivery"
  [ "$(find "$case_dir/rsm/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "the lost send did not land exactly one remote record"

  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_remote_send "$case_dir" rsm "Ship the slice.")
  expect_code 1 "$rc" "a retry that drops the original --task binding must be refused"
  assert_grep 'bound to a different --task' "$case_dir/err" "refusal names the binding conflict"
  assert_grep 'phase=delivery_unknown' "$pend" "a binding conflict must not mark the landed request undelivered"
  [ -e "$case_dir/main/state/pending-replies/.delivery-confirmed-$corr" ] \
    || fail "a binding conflict dropped the unresolved delivery attempt"
  [ "$(find "$case_dir/rsm/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "a binding conflict wrote a second remote record"

  rc=$(FM_PENDING_REPLY_EXISTING_CORR=$corr run_remote_send "$case_dir" rsm --task task-alpha "Ship the slice.")
  expect_code 0 "$rc" "the retry with the original binding must land on the existing record: $(cat "$case_dir/err")"
  [ "$(find "$case_dir/rsm/state/parent-route/rsm.inbox" -name '*.msg' | wc -l | tr -d '[:space:]')" = 1 ] \
    || fail "the correct retry wrote a second remote record"
  pass "a conflicting --task retry is refused without resetting the landed delivery to undelivered"
}

test_single_task_send_writes_task_header_and_admits
test_multi_task_and_oversized_sends_refuse_unless_bulk_reconcile
test_task_mentions_follow_backlog_rows_and_punctuation
test_failed_task_lookup_refuses_the_send
test_unresolvable_or_unreachable_home_refuses_the_send
test_backlog_rows_yield_only_their_task_ids
test_registry_lookup_follows_the_configured_data_directory
test_child_named_like_the_secondmate_and_every_task_row_form_count
test_guard_checks_a_send_that_reuses_a_correlation
test_recovery_repost_keeps_only_the_original_bulk_authorization
test_recovery_repost_keeps_the_original_task_binding
test_task_binding_is_refused_on_the_typed_plane
test_idempotent_enqueue_refuses_a_conflicting_task_binding
test_idempotent_enqueue_keeps_the_binding_check_across_a_mid_scan_ack
test_remote_secondmate_is_checked_on_its_host_and_keeps_the_task_binding
test_remote_task_lookup_never_recreates_a_retired_home
test_remote_task_list_cut_short_refuses_the_send
test_remote_task_lookup_leaves_an_unseeded_state_dir_absent
test_remote_binding_conflict_keeps_the_landed_delivery_uncertain
