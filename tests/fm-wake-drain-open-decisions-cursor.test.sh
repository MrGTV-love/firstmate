#!/usr/bin/env bash
# tests/fm-wake-drain-open-decisions-cursor.test.sh - end-to-end behavior tests
# for the incremental, cursor-backed OPEN DECISIONS scan
# (fm-classify-lib.sh's status_open_decisions_incremental /
# scan_open_decisions_incremental, wired into bin/fm-wake-drain.sh). These drive
# the REAL drain script across MANY successive invocations over a status log
# that keeps growing, and assert both the printed output and a bounded-cost
# property, not the fold's own source text. tests/fm-wake-drain-open-decisions.test.sh
# already covers the fold's single-drain correctness; this file covers the
# cursor's cross-drain persistence and cost bound.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-open-decisions-cursor-tests)

# Append <count> harmless filler lines (routine working: notes, never a
# needs-decision/blocked/resolved verb) to <file> and print the exact number of
# bytes appended, so a test can assert the read-probe's byte count against a
# known ground truth rather than an approximation.
append_filler() {  # <file> <count>
  local file=$1 count=$2 i=0 before after
  before=$(LC_ALL=C wc -c < "$file" 2>/dev/null | tr -d '[:space:]')
  [ -n "$before" ] || before=0
  while [ "$i" -lt "$count" ]; do
    printf 'working: routine filler padding line %04d of growing status log\n' "$i" >> "$file"
    i=$((i + 1))
  done
  after=$(LC_ALL=C wc -c < "$file" 2>/dev/null | tr -d '[:space:]')
  printf '%s\n' "$((after - before))"
}

# The byte count the read-probe recorded for <file> on its MOST RECENT
# incremental fold call (last matching line in the probe log).
last_probe_bytes() {  # <probe-file> <status-file>
  grep -F "$(printf '%s\t' "$2")" "$1" 2>/dev/null | tail -1 | cut -f2
}

cursor_dump() {  # <state> <task>
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys,os
p=os.path.join(sys.argv[1],"supervision.sqlite")
if not os.path.exists(p): sys.exit(0)
conn=sqlite3.connect(p)
r=conn.execute("SELECT file_ident,presentation_offset,backstop_offset,fold_version,fold_offset,open_decisions_json FROM status_cursors WHERE task_id=?",(sys.argv[2],)).fetchone()
if r: print("\n".join(str(x) for x in r))' "$1" "$2" 2>/dev/null
}

cursor_col() {  # <state> <task> <col>
  [ -e "$1/supervision.sqlite" ] || return 0
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 -noheader -batch "$1/supervision.sqlite" "SELECT $3 FROM status_cursors WHERE task_id='${2//\'/\'\'}' LIMIT 1;" 2>/dev/null
    return
  fi
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys
conn=sqlite3.connect(sys.argv[1]+"/supervision.sqlite")
r=conn.execute("SELECT "+sys.argv[3]+" FROM status_cursors WHERE task_id=?",(sys.argv[2],)).fetchone()
print("" if not r or r[0] is None else r[0])' "$1" "$2" "$3" 2>/dev/null
}

cursor_set() {  # <state> <task> <version> <offset> <ident> [open_json]
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys
s,t,v,o,fi,oj=sys.argv[1:7]
conn=sqlite3.connect(s+"/supervision.sqlite")
row=conn.execute("SELECT 1 FROM status_cursors WHERE task_id=?",(t,)).fetchone()
if row:
  conn.execute("UPDATE status_cursors SET fold_version=?,fold_offset=?,file_ident=?,open_decisions_json=? WHERE task_id=?",(v,int(o),fi,oj,t))
else:
  conn.execute("INSERT INTO status_cursors(task_id,file_ident,presentation_offset,backstop_offset,fold_version,fold_offset,open_decisions_json,watcher_seen_offset,watcher_reported_sig,hb_surfaced_offset,hb_reported_sig,daemon_seen_offset,daemon_reported_sig) VALUES(?,?,0,0,?,?,?,0,\"\",0,\"\",0,\"\")",(t,fi,v,int(o),oj))
conn.commit()' "$1" "$2" "$3" "$4" "$5" "${6:-[]}"
}

cursor_delete() {  # <state> <task>
  [ -e "$1/supervision.sqlite" ] || return 0
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 -batch "$1/supervision.sqlite" "DELETE FROM status_cursors WHERE task_id='${2//\'/\'\'}';" 2>/dev/null
    return
  fi
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys
conn=sqlite3.connect(sys.argv[1]+"/supervision.sqlite"); conn.execute("DELETE FROM status_cursors WHERE task_id=?",(sys.argv[2],)); conn.commit()' "$1" "$2"
}

cursor_set_pres() {  # <state> <task> <ident> <pres_off> <bs_off>
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys
s,t,fi,po,bo=sys.argv[1:6]
conn=sqlite3.connect(s+"/supervision.sqlite")
conn.execute("UPDATE status_cursors SET file_ident=?,presentation_offset=?,backstop_offset=? WHERE task_id=?",(fi,int(po),int(bo),t))
conn.commit()' "$1" "$2" "$3" "$4" "$5"
}

cursor_pres_cols() {  # <state> <task>
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys
s,t=sys.argv[1:3]
conn=sqlite3.connect(s+"/supervision.sqlite")
r=conn.execute("SELECT file_ident,presentation_offset,backstop_offset FROM status_cursors WHERE task_id=?",(t,)).fetchone()
if r: print("\t".join(str(x) for x in r))' "$1" "$2"
}

export -f cursor_dump cursor_col cursor_set cursor_delete cursor_set_pres cursor_pres_cols

test_buried_decision_survives_many_growing_drains_and_resolution_clears_it() {
  local dir state out probe status bootstrap_bytes total_size round increment_bytes probe_bytes
  dir=$(make_case cursor-lifecycle)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task1.status"
  : > "$probe"

  # Open a keyed decision, buried under an initial filler round big enough to
  # make a full-file rescan cost visibly more than a small incremental one.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$status"
  append_filler "$status" 400 >/dev/null

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "first drain over a large buried decision failed"
  grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "the buried decision did not surface on the bootstrap drain"
  bootstrap_bytes=$(last_probe_bytes "$probe" "$status")
  [ -n "$bootstrap_bytes" ] && [ "$bootstrap_bytes" -gt 0 ] \
    || fail "the bootstrap drain recorded no incremental read at all"

  # Many further drains, each appending only a SMALL increment while the total
  # log keeps growing large. The buried decision must resurface on EVERY one of
  # them (never dropped just because it is old or buried under more appends),
  # and each drain's read-probe byte count must match ONLY that round's small
  # increment - never the ever-growing total file size - proving the read cost
  # is bounded by new appends, not by total log size.
  for round in 1 2 3 4 5; do
    increment_bytes=$(append_filler "$status" 20)
    FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
      || fail "drain $round over a growing log failed"
    grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
      || fail "the buried decision was dropped on growth round $round"
    probe_bytes=$(last_probe_bytes "$probe" "$status")
    [ "$probe_bytes" = "$increment_bytes" ] \
      || fail "round $round read $probe_bytes bytes, expected exactly this round's $increment_bytes-byte increment (cost is not bounded)"
  done
  total_size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  [ "$total_size" -gt "$bootstrap_bytes" ] \
    || fail "test setup error: the log never grew past its bootstrap size"

  # Now resolve it. The very next drain's own read (a small increment) must
  # clear it - not by rescanning the whole now-large file, but by folding the
  # small resolved line into the still-persisted open set.
  increment_bytes=$(printf 'resolved [key=api-shape]: went with REST\n' | tee -a "$status" | LC_ALL=C wc -c | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "resolution drain failed"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the resolved decision still printed as open right after resolution: $(cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$increment_bytes" ] \
    || fail "the resolution drain read $probe_bytes bytes, expected exactly the $increment_bytes-byte resolved line (cost is not bounded)"

  # Grow the log again after resolution: the decision must stay cleared (a
  # closed decision is not resurrected by unrelated later growth), and the read
  # cost for this final round must still be bounded to that round's increment.
  increment_bytes=$(append_filler "$status" 20)
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-resolution growth drain failed"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "a resolved decision reappeared after later unrelated growth: $(cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$increment_bytes" ] \
    || fail "the post-resolution drain read $probe_bytes bytes, expected exactly the $increment_bytes-byte increment (cost is not bounded)"

  pass "a buried decision survives many growing drains with bounded read cost, and resolution durably clears it at bounded cost too"
}

test_truncated_log_falls_back_to_a_full_refold_not_a_dropped_decision() {
  local dir state out probe status rewritten_bytes probe_bytes
  dir=$(make_case cursor-truncation)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task2.status"
  : > "$probe"

  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$status"
  append_filler "$status" 100 >/dev/null
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "initial drain before truncation failed"
  grep -F 'task2' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "the decision did not surface before truncation"

  # Simulate a rewritten/truncated log (shrunk below the persisted cursor
  # offset): the decision is re-opened by a fresh needs-decision line in the
  # rewritten content, and the incremental scan must fall back to a full
  # re-fold of the new, smaller file rather than trusting a now-invalid cursor.
  printf 'needs-decision [key=migration]: rewritten after truncation\n' > "$status"
  rewritten_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-truncation drain failed"
  grep -F 'task2' "$out" | grep -F '[key=migration]' | grep -F 'rewritten after truncation' >/dev/null \
    || fail "the rewritten decision after truncation did not surface"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$rewritten_bytes" ] \
    || fail "post-truncation drain read $probe_bytes bytes, expected a full re-fold of the $rewritten_bytes-byte rewritten file"

  pass "a truncated/rewritten log falls back to a full re-fold instead of dropping or misreading the decision"
}

test_same_size_rewrite_is_detected_via_inode_identity() {
  local dir state out probe status new_bytes probe_bytes
  dir=$(make_case cursor-rotation)
  state="$dir/state"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  status="$state/task3.status"
  : > "$probe"

  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$status"
  append_filler "$status" 100 >/dev/null
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "initial drain before rotation failed"
  grep -F 'task3' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "the decision did not surface before rotation"

  # Replace the file at the same path with a DIFFERENT file of the SAME byte
  # size (mv gives the destination path a new inode) - a same-size rewrite,
  # which a plain offset>size shrink check alone would NOT catch. The buried
  # decision must still surface: the device+inode identity check must detect
  # this as a rotation/recreation and fall back to a full re-fold.
  new_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  printf 'needs-decision [key=migration]: rewritten via rotation\n' > "$dir/replacement"
  padded=$(LC_ALL=C wc -c < "$dir/replacement" | tr -d '[:space:]')
  pad=$((new_bytes - padded))
  [ "$pad" -gt 0 ] && head -c "$pad" /dev/zero | tr '\0' 'x' >> "$dir/replacement"
  mv "$dir/replacement" "$status"
  [ "$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')" = "$new_bytes" ] \
    || fail "test setup error: the rotated replacement is not the same size as the original"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "post-rotation drain failed"
  grep -F 'task3' "$out" | grep -F '[key=migration]' | grep -F 'rewritten via rotation' >/dev/null \
    || fail "the same-size rotated file's decision did not surface (inode-identity check did not fire)"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$new_bytes" ] \
    || fail "post-rotation drain read $probe_bytes bytes, expected a full re-fold of the $new_bytes-byte replacement"

  pass "a same-size file rotation (new inode) is detected and falls back to a full re-fold"
}

test_read_failure_preserves_state_for_retry() {
  local dir state reader statusfile out before_cursor after_cursor
  dir=$(make_case cursor-read-failure)
  state="$dir/state"
  reader="$dir/fail-reader"
  statusfile="$state/task4.status"
  out="$dir/drain.out"

  printf 'needs-decision [key=x]: something important\n' > "$statusfile"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain before the injected read failure failed"
  grep -F 'task4' "$out" | grep -F '[key=x]' | grep -F 'something important' >/dev/null \
    || fail "the decision did not surface on the bootstrap drain"
  before_cursor=$(cursor_dump "$state" task4)
  [ -n "$before_cursor" ] || fail "no cursor was persisted after the bootstrap drain"

  printf 'working: more routine content\n' >> "$statusfile"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$reader"
  chmod +x "$reader"

  FM_STATE_OVERRIDE="$state" FM_STATUS_SPAN_READER="$reader" "$DRAIN" > "$out" \
    || fail "wake drain failed instead of preserving state after the injected read failure"
  [ ! -s "$out" ] \
    || fail "the failed presentation read emitted a partial status presentation: $(command cat "$out")"
  after_cursor=$(cursor_dump "$state" task4)
  [ "$after_cursor" = "$before_cursor" ] \
    || fail "the failed read advanced or rewrote the persisted cursor"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "wake drain did not recover after the injected read failure"
  grep -F 'task4' "$out" | grep -F '[key=x]' | grep -F 'something important' >/dev/null \
    || fail "the open decision disappeared when presentation reads recovered: $(command cat "$out")"

  pass "a failed presentation read preserves status state for retry"
}

test_cursor_cache_read_failure_refolds_without_replaying_unread_status() {
  local dir state statusfile out probe status_bytes probe_bytes cur
  dir=$(make_case cursor-cache-read-failure)
  state="$dir/state"
  statusfile="$state/task5.status"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"

  {
    printf 'needs-decision [key=cache]: recover from authoritative status\n'
    printf 'note: already handled informational status\n'
  } > "$statusfile"
  append_filler "$statusfile" 40 >/dev/null
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain before the cursor-cache read failure failed"
  grep -F 'task5' "$out" | grep -F '[key=cache]' | grep -F 'authoritative status' >/dev/null \
    || fail "the decision did not surface before the cursor-cache read failure"
  grep -F 'task5 note: already handled informational status' "$out" >/dev/null \
    || fail "the bootstrap drain did not surface the informational status"
  cur=$(cursor_dump "$state" task5)
  [ -n "$cur" ] || fail "no cursor was persisted before the cursor-cache read failure"

  printf 'working: appended before cache failure\n' >> "$statusfile"
  status_bytes=$(LC_ALL=C wc -c < "$statusfile" | tr -d '[:space:]')
  : > "$probe"
  "$FM_TEST_REAL_PYTHON3" -c 'import sqlite3,sys; conn=sqlite3.connect(sys.argv[1]+"/supervision.sqlite"); conn.execute("UPDATE status_cursors SET open_decisions_json=? WHERE task_id=?",("{corrupt-json","task5")); conn.commit()' "$state"
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "wake drain failed instead of refolding after corrupt fold cache"
  grep -F 'task5' "$out" | grep -F '[key=cache]' | grep -F 'authoritative status' >/dev/null \
    || fail "the corrupt fold cache hid the recurring open decision: $(command cat "$out")"
  if grep -F 'UNREAD STATUS' "$out" >/dev/null \
    || grep -F 'already handled informational status' "$out" >/dev/null; then
    fail "the corrupt fold cache replayed handled informational status as new: $(command cat "$out")"
  fi
  probe_bytes=$(last_probe_bytes "$probe" "$statusfile")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the corrupt fold cache read $probe_bytes bytes, expected a full $status_bytes-byte authoritative refold"

  pass "a corrupt fold cache refolds decisions without replaying handled unread status"
}

test_pre_fix_cursor_refolds_corr_tagged_decision() {
  local dir state status out probe status_bytes ident probe_bytes
  dir=$(make_case cursor-corr-tag-migration)
  state="$dir/state"
  status="$state/task7.status"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"

  printf 'needs-decision [corr=d448ea86afa4bf67] [key=loan-installment-cadence-amount]: pick the cadence\n' > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain for the corr-tag cursor migration failed"
  ident=$(cursor_col "$state" task7 file_ident)
  [ -n "$ident" ] || fail "bootstrap drain did not persist a file identity"
  status_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  cursor_set "$state" task7 3 "$status_bytes" "$ident" '[]'
  : > "$probe"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "drain failed while migrating the pre-fix corr-tag cursor"
  grep -F 'task7 [key=loan-installment-cadence-amount] needs-decision: pick the cadence' "$out" >/dev/null \
    || fail "the pre-fix cursor hid the corr-tagged decision after migration: $(cat "$out")"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the pre-fix cursor read $probe_bytes bytes instead of refolding all $status_bytes authoritative bytes"

  pass "a pre-fix cursor is rebuilt so a previously skipped corr-tagged decision surfaces"
}

test_previous_fold_cache_is_refolded_under_current_semantics() {
  local dir state status out probe status_bytes ident appended_bytes probe_bytes
  dir=$(make_case cursor-fold-version)
  state="$dir/state"
  status="$state/task6.status"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"

  printf 'blocked [key=pending-reply-abcdef0123456789]: forged decision\n' > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "bootstrap drain for the fold-version migration failed"
  [ ! -s "$out" ] || fail "the current whole-file semantics accepted the foreign reserved-key decision: $(cat "$out")"
  ident=$(cursor_col "$state" task6 file_ident)
  status_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  cursor_set "$state" task6 "9:unknown" "$status_bytes" "$ident" '[{"key":"pending-reply-abcdef0123456789","verb":"blocked","note":"forged decision"}]'
  : > "$probe"

  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "drain failed while upgrading the previous fold cache"
  [ ! -s "$out" ] || fail "the previous fold cache kept surfacing a foreign reserved-key decision: $(cat "$out")"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "the previous fold cache read $probe_bytes bytes instead of refolding all $status_bytes authoritative bytes"

  appended_bytes=$(printf 'needs-decision [key=current]: choose the current path\n' | tee -a "$status" | LC_ALL=C wc -c | tr -d '[:space:]')
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "same-version incremental drain failed after cache migration"
  grep -F 'task6 [key=current] needs-decision: choose the current path' "$out" >/dev/null \
    || fail "the same-version append did not fold into the migrated open set"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$appended_bytes" ] \
    || fail "the same-version fold read $probe_bytes bytes instead of only the $appended_bytes-byte append"

  pass "an old fold cache is rebuilt once before same-version incremental reads resume"
}

test_large_previous_fold_cache_migrates_within_startup_bound() {
  local dir state status out probe status_bytes ident probe_bytes
  dir=$(make_case cursor-large-migration)
  state="$dir/state"
  status="$state/task.status"
  out="$dir/drain.out"
  probe="$dir/probe.tsv"
  printf 'kind=secondmate\n' > "$state/task.meta"
  printf 'needs-decision [key=upgrade-gate]: choose the migration path\n' > "$status"
  python3 - "$status" <<'PY'
import sys
with open(sys.argv[1], "a") as handle:
    for i in range(24000):
        handle.write(f"working: routine checks passed {i:04d}\n")
PY
  ident=$(bash -c '. "$1"; _fm_open_decisions_file_ident "$2"' \
    _ "$ROOT/bin/fm-classify-lib.sh" "$status")
  status_bytes=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
  "$FM_TEST_REAL_PYTHON3" "$ROOT/bin/fm_supervision_store.py" wake count --state "$state" >/dev/null
  cursor_set "$state" task "9:secondmate" "$status_bytes" "$ident" '[]'
  : > "$probe"
  bash -c '. "$1"; fm_run_timed 120 env FM_STATE_OVERRIDE="$2" FM_OPEN_DECISIONS_READ_PROBE="$3" "$4"' \
    _ "$ROOT/bin/fm-timeout-lib.sh" "$state" "$probe" "$DRAIN" > "$out" \
    || fail "previous-version large-history drain exhausted the startup bound"
  assert_contains "$(cat "$out")" 'task [key=upgrade-gate] needs-decision: choose the migration path' \
    "large-history migration lost the buried decision"
  probe_bytes=$(last_probe_bytes "$probe" "$status")
  [ "$probe_bytes" = "$status_bytes" ] \
    || fail "large-history migration trusted the obsolete checkpoint instead of folding $status_bytes bytes"
  FM_STATE_OVERRIDE="$state" FM_OPEN_DECISIONS_READ_PROBE="$probe" "$DRAIN" > "$out" \
    || fail "cached drain after large-history migration failed"
  assert_contains "$(cat "$out")" 'task [key=upgrade-gate] needs-decision: choose the migration path' \
    "migrated checkpoint lost the buried decision on reuse"
  pass "a previous-version large-history checkpoint rebuilds within the startup bound"
}

test_terminal_supersession_reaches_cached_drains() {
  local dir state status out kind terminal expected closing ident size span pass_number
  for kind in scout ship secondmate; do
    for terminal in 'done' failed; do
      dir=$(make_case "terminal-$kind-$terminal")
      state="$dir/state"; status="$state/task.status"; out="$dir/drain.out"
      printf 'kind=%s\n' "$kind" > "$state/task.meta"
      printf 'blocked [key=access]: waiting\n' > "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "initial blocked drain failed"
      assert_contains "$(cat "$out")" 'task [key=access] blocked: waiting' "initial blocker must surface"
      printf '%s: report saved\nnote: cleanup complete\n' "$terminal" >> "$status"
      expected=''; closing=$terminal
      if [ "$kind" = secondmate ]; then expected=$'access\tblocked\twaiting'; closing=blocked; fi
      for pass_number in 1 2; do
        if [ "$pass_number" = 2 ]; then
          ident=$(cursor_col "$state" task file_ident)
          size=$(LC_ALL=C wc -c < "$status" | tr -d '[:space:]')
          cursor_set "$state" task "5" "$size" "$ident" '[{"key":"access","verb":"blocked","note":"waiting"}]'
        fi
        FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "$kind terminal drain failed"
        if [ "$kind" = secondmate ]; then
          assert_contains "$(cat "$out")" 'task [key=access] blocked: waiting' "secondmate blocker must survive $terminal and cache migration"
        else
          assert_not_contains "$(cat "$out")" 'OPEN DECISIONS' "$kind pre-terminal blocker resurfaced after $terminal or cache migration"
        fi
        bash -c '. "$1"; [ "$(status_open_decisions "$2")" = "$3" ] && [ "$(status_open_decisions_incremental "$2")" = "$3" ] && [ "$(status_key_closing_verb "$2" access)" = "$4" ]' \
          _ "$ROOT/bin/fm-classify-lib.sh" "$status" "$expected" "$closing" \
          || fail "$kind whole-file, incremental, and key-history reads disagree with terminal supersession"
      done
      span=$(bash -c '. "$1"; status_span_first_actionable "$2" 0' _ "$ROOT/bin/fm-classify-lib.sh" "$status")
      if [ "$kind" = secondmate ]; then
        assert_contains "$span" 'blocked [key=access]: waiting' "secondmate opening must remain actionable"
      else
        assert_not_contains "$span" 'waiting' "$kind superseded opening remained actionable in a captured span"
      fi
      printf 'blocked [key=access]: reopened\nneeds-decision [key=new]: a new decision\nnote: more cleanup\n' >> "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "reopened drain failed"
      assert_contains "$(cat "$out")" 'task [key=access] blocked: reopened' "post-terminal reopening must surface"
      assert_contains "$(cat "$out")" 'task [key=new] needs-decision: a new decision' "post-terminal new key must surface"
      printf 'resolved [key=access]: answered\nresolved [key=new]: answered\nnote: final cleanup\n' >> "$status"
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$dir/drain.err" || fail "resolved drain failed"
      assert_not_contains "$(cat "$out")" 'OPEN DECISIONS' "matching resolutions must close reopened decisions"
    done
  done
  pass "terminal supersession reaches whole-file reads, incremental drains, old caches, and captured spans"
}

test_kind_changes_invalidate_folded_decisions() {
  local dir state status kind expected
  dir=$(make_case cursor-kind-change); state="$dir/state"; status="$state/task.status"
  printf 'blocked [key=access]: waiting\ndone: report saved\nnote: cleanup complete\n' > "$status"
  for kind in unknown ship secondmate scout; do
    [ "$kind" = unknown ] || printf 'kind=%s\n' "$kind" >> "$state/task.meta"
    case "$kind" in unknown|secondmate) expected=$'access\tblocked\twaiting' ;; *) expected='' ;; esac
    bash -c '. "$1"; [ "$(status_open_decisions_incremental "$2")" = "$3" ] && [ "$(status_open_decisions "$2")" = "$3" ]' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$status" "$expected" \
      || fail "cached decisions did not follow the current $kind metadata without a status append"
  done
  pass "folded decisions are rebuilt when task-kind evidence changes"
}

UTF8_LOCALE=
for CANDIDATE in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
  if locale -a 2>/dev/null | grep -qx "$CANDIDATE"; then UTF8_LOCALE=$CANDIDATE; break; fi
done

test_utf8_whitespace_uses_full_fold_locale() {
  local dir state out
  if [ -z "$UTF8_LOCALE" ]; then
    printf 'SKIP: UTF-8 fold locale: no UTF-8 locale is installed\n'
    return 0
  fi
  dir=$(make_case utf8-locale); state="$dir/state"
  printf 'kind=secondmate\n' > "$state/task.meta"
  mkdir -p "$dir/copy"
  out=$(LC_ALL="$UTF8_LOCALE" bash -c '
    . "$1"
    f=$2 copy=$3 state=$(dirname "$2") copydir=$(dirname "$3")
    printf "needs-decision:\342\200\203[key=api] choose café" > "$f"
    expected=$'"'"'api\tneeds-decision\tchoose café'"'"'
    [ "$(status_open_decisions "$f")" = "$expected" ] || { echo "locale does not recognize UTF-8 whitespace"; exit 1; }
    [ "$(status_open_decisions_incremental "$f")" = "$expected" ] || { echo "partial fold changed locale"; exit 1; }
    printf "\n" >> "$f"
    [ "$(status_open_decisions_incremental "$f")" = "$expected" ] || { echo "complete fold changed locale"; exit 1; }
    size=$(LC_ALL=C wc -c < "$f" | tr -d "[:space:]")
    [ "$(cursor_col "$state" task fold_offset)" = "$size" ] || { echo "checkpoint offset counted characters"; exit 1; }
    ident=$(_fm_open_decisions_file_ident "$f")
    cp "$f" "$copy"; cp "${f%.status}.meta" "${copy%.status}.meta"
    status_open_decisions_checkpoint_carry "$f" "$copy" "$ident"
    [ "$(status_open_decisions "$copy")" = "$expected" ] || { echo "snapshot fold changed locale"; exit 1; }
    printf "resolved [key=api]: settled\n" >> "$f"
    [ -z "$(status_open_decisions_incremental "$f")" ] || { echo "resolution left a phantom decision"; exit 1; }
    size=$(LC_ALL=C wc -c < "$f" | tr -d "[:space:]")
    cursor_set "$state" task "10:secondmate" "$size" "$ident" "[{\"key\":\"default\",\"verb\":\"needs-decision\",\"note\":\"phantom\"}]"
    [ -z "$(status_open_decisions "$f")" ] || { echo "full fold accepted divergent checkpoint"; exit 1; }
    cp "$f" "$copy"
    cursor_delete "$copydir" task
    status_open_decisions_checkpoint_carry "$f" "$copy" "$ident"
    [ -z "$(cursor_col "$copydir" task fold_offset)" ] || { echo "divergent checkpoint reached snapshot"; exit 1; }
    [ -z "$(status_open_decisions_incremental "$f")" ] || { echo "incremental accepted divergent checkpoint"; exit 1; }
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$state/task.status" "$dir/copy/task.status" 2>&1) \
    || fail "UTF-8 fold locale: $out"
  pass "UTF-8 fold locale matches full parsing with byte offsets and legacy invalidation"
}

test_checkpoint_rejects_a_previous_parsing_locale() {
  local dir state out from to
  if [ -z "$UTF8_LOCALE" ]; then
    printf 'SKIP: cross-locale checkpoint reuse: no UTF-8 locale is installed\n'
    return 0
  fi
  dir=$(make_case cross-locale); state="$dir/state"
  printf 'kind=secondmate\n' > "$state/task.meta"
  mkdir -p "$dir/copy"
  printf 'kind=secondmate\n' > "$dir/copy/task.meta"
  for from in C "$UTF8_LOCALE"; do
    if [ "$from" = C ]; then to=$UTF8_LOCALE; else to=C; fi
    printf 'needs-decision:\342\200\203[key=api] choose a plan\n' > "$state/task.status"
    cursor_delete "$state" task
    cursor_delete "$dir/copy" task
    LC_ALL="$from" bash -c '. "$1"; status_open_decisions_incremental "$2" >/dev/null' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$state/task.status" || fail "could not seed $from checkpoint"
    cp "$state/task.status" "$dir/copy/task.status"
    out=$(LC_ALL="$to" bash -c '
      . "$1"
      f=$2 copy=$3 state=$(dirname "$2") copydir=$(dirname "$3")
      cp "$f" "$copy"
      expected=$(status_open_decisions "$copy")
      before=$(cursor_dump "$state" task)
      [ "$(status_open_decisions "$f")" = "$expected" ] || { echo "whole-file reused another locale"; exit 1; }
      [ "$(cursor_dump "$state" task)" = "$before" ] || { echo "read-only fold wrote its checkpoint"; exit 1; }
      [ "$(status_open_decisions_cursor_offset "$f")" = 0 ] || { echo "wake reader accepted another locale"; exit 1; }
      status_open_decisions_checkpoint_carry "$f" "$copy" "$(_fm_open_decisions_file_ident "$f")"
      [ -z "$(cursor_col "$copydir" task fold_offset)" ] || { echo "snapshot carried another locale"; exit 1; }
      [ "$(status_open_decisions_incremental "$f")" = "$expected" ] || { echo "incremental reused another locale"; exit 1; }
      [ "$(cursor_dump "$state" task)" != "$before" ] || { echo "incremental did not replace the signature"; exit 1; }
      printf "resolved [key=api]: settled\n" >> "$f"
      printf "resolved [key=api]: settled\n" >> "$copy"
      [ "$(status_open_decisions_incremental "$f")" = "$(status_open_decisions "$copy")" ] || { echo "resolution diverged"; exit 1; }
    ' _ "$ROOT/bin/fm-classify-lib.sh" "$state/task.status" "$dir/copy/task.status" 2>&1) \
      || fail "$from to $to checkpoint reuse: $out"
  done
  pass "locale changes invalidate incremental, read-only, wake and snapshot checkpoint reuse"
}

fm_test_only

test_checkpoint_rejects_a_previous_parsing_locale
test_utf8_whitespace_uses_full_fold_locale
test_terminal_supersession_reaches_cached_drains
test_kind_changes_invalidate_folded_decisions
test_truncated_log_falls_back_to_a_full_refold_not_a_dropped_decision
test_same_size_rewrite_is_detected_via_inode_identity
test_read_failure_preserves_state_for_retry
test_cursor_cache_read_failure_refolds_without_replaying_unread_status
test_pre_fix_cursor_refolds_corr_tagged_decision
test_previous_fold_cache_is_refolded_under_current_semantics
test_large_previous_fold_cache_migrates_within_startup_bound
test_buried_decision_survives_many_growing_drains_and_resolution_clears_it
