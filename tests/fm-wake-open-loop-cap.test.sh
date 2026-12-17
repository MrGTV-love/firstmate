#!/usr/bin/env bash
# tests/fm-wake-open-loop-cap.test.sh - behavior and fault boundaries for the
# per-exact-key unclaimed open-loop-ledger* cap in bin/fm-wake-lib.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

LIB="$ROOT/bin/fm-wake-lib.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-ledger-cap)
export FM_OPEN_LOOPS_INTERVAL=99999999 FM_HOME_SUMMARY_INTERVAL=99999999

PIDS=()
cleanup() {
  local p
  for p in "${PIDS[@]+"${PIDS[@]}"}"; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  chmod -R u+rwx "$TMP_ROOT" 2>/dev/null || true
}
trap cleanup EXIT

count_key() { # <queue> <key>
  awk -F '\t' -v k="$2" 'NF >= 5 && $3 == "check" && $4 == k { n++ } END { print n + 0 }' "$1"
}

seed_spill() { # <state> <seq_num> <kind> <key> <payload>
  printf '%s\n%s\n%s\n' "$3" "$4" "$5" > "$1/.wake-spill.$2"
}

start_detached_owner() {
  python3 -c 'import subprocess; p = subprocess.Popen(["sleep", "300"], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); print(p.pid)'
}

test_unclaimed_cap_coexistence_spill_and_non_ledger() {
  local dir state i q pids=() pid spybin
  dir=$(make_case cap-basic); state="$dir/state"; q="$state/.wake-queue"

  # 5 consecutive unclaimed open-loop-ledger calls -> 1 row, seq=1, rc=0.
  for i in 1 2 3 4 5; do
    append_wake "$state" check open-loop-ledger "check: open-loop-ledger ($i overdue)" \
      || fail "coalesced open-loop-ledger call $i returned non-zero"
  done
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 1 ] || fail "expected 1 row, got $(wc -l < "$q")"
  [ "$(cat "$state/.wake-queue.seq")" = 1 ] || fail "seq advanced on coalesced call"
  grep -Fq '1 overdue' "$q" || fail "first row payload was lost"

  # Distinct ledger keys cap independently and coexist.
  for i in 1 2 3; do
    append_wake "$state" check open-loop-ledger-resurface "check: open-loop-ledger-resurface ($i)" || fail "resurface failed"
    append_wake "$state" check open-loop-ledger-stale "check: open-loop-ledger-stale ($i)" || fail "stale failed"
  done
  append_wake "$state" check $'open-loop-ledger\textra' "tab payload 1" || fail "tab key 1 failed"
  append_wake "$state" check 'open-loop-ledger extra' "tab payload 2" || fail "tab key 2 failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 1 ] || fail "open-loop-ledger count != 1"
  [ "$(count_key "$q" open-loop-ledger-resurface)" -eq 1 ] || fail "resurface count != 1"
  [ "$(count_key "$q" open-loop-ledger-stale)" -eq 1 ] || fail "stale count != 1"
  [ "$(count_key "$q" 'open-loop-ledger extra')" -eq 1 ] || fail "tab-normalized key not coalesced"
  [ "$(cat "$state/.wake-queue.seq")" = 4 ] || fail "expected seq=4, got $(cat "$state/.wake-queue.seq")"

  # Non-ledger wakes & unrelated checks remain strictly monotonic.
  append_wake "$state" check other-check "c1" || fail "other check 1 failed"
  append_wake "$state" check other-check "c2" || fail "other check 2 failed"
  append_wake "$state" signal task-a "s1" || fail "signal 1 failed"
  append_wake "$state" signal task-a "s2" || fail "signal 2 failed"
  append_wake "$state" stale win-a "st1" || fail "stale 1 failed"
  append_wake "$state" stale win-a "st2" || fail "stale 2 failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "hb 1 failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "hb 2 failed"
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 12 ] || fail "non-ledger wakes were suppressed"
  [ "$(cat "$state/.wake-queue.seq")" = 12 ] || fail "seq mismatch on non-ledger wakes"

  # Pre-existing duplicated queue keeps existing rows and coalesces without growing.
  dir=$(make_case cap-predup); state="$dir/state"; q="$state/.wake-queue"
  printf '100\t1\tcheck\topen-loop-ledger\tfirst\n101\t2\tcheck\topen-loop-ledger\tsecond\n102\t3\tcheck\topen-loop-ledger\tthird\n' > "$q"
  printf '3\n' > "$state/.wake-queue.seq"
  append_wake "$state" check open-loop-ledger "fourth" || fail "pre-duplicated coalesce returned non-zero"
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 3 ] || fail "pre-duplicated queue grew"
  [ "$(cat "$state/.wake-queue.seq")" = 3 ] || fail "pre-duplicated queue advanced seq"

  # Healthy FIFO spill replay + duplicate ledger spill + outer duplicate ledger.
  dir=$(make_case cap-spill-healthy); state="$dir/state"; q="$state/.wake-queue"
  append_wake "$state" check open-loop-ledger "initial" || fail "seed failed"
  seed_spill "$state" 0000000001 signal worker-spill "done: spill"
  seed_spill "$state" 0000000002 check open-loop-ledger "spilled dup"
  append_wake "$state" check open-loop-ledger "outer dup" || fail "healthy spill replay failed"
  [ ! -e "$state/.wake-spill.0000000001" ] && [ ! -e "$state/.wake-spill.0000000002" ] || fail "spills left behind"
  [ "$(count_key "$q" open-loop-ledger)" -eq 1 ] || fail "duplicate ledger spills not coalesced"
  grep -Fq $'\tsignal\tworker-spill\t' "$q" || fail "healthy non-ledger spill missing"
  [ "$(cat "$state/.wake-queue.seq")" = 2 ] || fail "expected seq=2 after 1 non-ledger spill"

  # fm_wake_append_locked coalesces duplicates while keeping caller lock held.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    fm_wake_append_locked check open-loop-ledger "locked dup" || exit 1
    fm_wake_append_locked signal locked-sig "ok" || exit 1
    [ -d "$FM_WAKE_QUEUE_LOCK" ] || exit 2
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  ' _ "$LIB" || fail "fm_wake_append_locked check failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 1 ] || fail "locked append duplicated ledger row"
  grep -Fq $'\tsignal\tlocked-sig\t' "$q" || fail "locked non-ledger row missing"

  # Concurrent overlapping producers yield 1 row, seq=1, all rc=0, zero lock/spill leftovers.
  dir=$(make_case cap-concurrent); state="$dir/state"; q="$state/.wake-queue"
  for i in 1 2 3 4 5 6 7 8; do
    (append_wake "$state" check open-loop-ledger "concurrent $i") &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail "concurrent append exited non-zero"
  done
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 1 ] || fail "concurrent appends produced $(wc -l < "$q") rows"
  [ "$(cat "$state/.wake-queue.seq")" = 1 ] || fail "concurrent seq != 1"
  [ ! -e "$state/.wake-queue.lock" ] || fail "concurrent lock left behind"

  # Empty-queue fast path runs zero awk or ps subprocesses.
  dir=$(make_case cap-fastpath); state="$dir/state"; spybin="$dir/spybin"; mkdir -p "$spybin"
  for cmd in awk ps; do
    printf '#!/usr/bin/env bash\nprintf "unexpected %s call\\n" "%s" >> "%s/spy.log"\nexit 99\n' \
      "$cmd" "$cmd" "$dir" > "$spybin/$cmd"
    chmod +x "$spybin/$cmd"
  done
  PATH="$spybin:$PATH" append_wake "$state" check open-loop-ledger "fast" || fail "empty-queue fast path failed"
  [ ! -s "$dir/spy.log" ] || fail "empty-queue fast path invoked awk/ps: $(cat "$dir/spy.log")"

  pass "R1: unclaimed per-key cap, coexistence, pre-dup, FIFO spill, locked, concurrent, and fast path hold"
}

test_claim_ack_branch_grant_torn_and_fault_boundaries() {
  local dir state q drain_err gen owner_pid count fakebin rc
  dir=$(make_case cap-claim-ack); state="$dir/state"; q="$state/.wake-queue"

  # Drain presentation claim allows 1 fresh append; older ack cutoff keeps seq=2.
  append_wake "$state" check open-loop-ledger "beat 1" || fail "beat 1 failed"
  drain_err="$dir/drain1.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > /dev/null 2> "$drain_err" || fail "drain 1 failed"
  grep -qx '1' "$state/.main-eligible-rows" || fail "drain 1 did not claim row 1"
  gen=$(awk -F '--recovery-generation ' 'NF > 1 { split($2, a, " "); print a[1] }' "$drain_err")
  append_wake "$state" check open-loop-ledger "beat 2" || fail "beat 2 after claim failed"
  append_wake "$state" check open-loop-ledger "beat 2 dup" || fail "beat 2 dup failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 2 ] || fail "expected 2 rows (1 claimed, 1 unclaimed)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 1 --recovery-generation "$gen" >/dev/null 2>&1 || fail "ack 1 failed"
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 1 ] || fail "ack-through 1 deleted unclaimed seq 2"
  grep -Fq 'beat 2' "$q" || fail "surviving row is not beat 2"
  drain_err="$dir/drain2.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > /dev/null 2> "$drain_err" || fail "drain 2 failed"
  gen=$(awk -F '--recovery-generation ' 'NF > 1 { split($2, a, " "); print a[1] }' "$drain_err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 2 --recovery-generation "$gen" >/dev/null 2>&1 || fail "ack 2 failed"
  [ ! -s "$q" ] || fail "queue not empty after ack 2"
  append_wake "$state" check open-loop-ledger "beat 3" || fail "beat 3 after full ack failed"
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 1 ] || fail "expected 1 row for beat 3"

  # 0-byte .main-eligible-rows counts as 0 claimed rows cleanly.
  dir=$(make_case cap-zero-main); state="$dir/state"; q="$state/.wake-queue"
  : > "$state/.main-eligible-rows"
  append_wake "$state" check open-loop-ledger "row 1" || fail "0-byte claim blocked append"
  append_wake "$state" check open-loop-ledger "row 2" || fail "0-byte claim coalesce failed"
  [ "$(wc -l < "$q" | tr -d ' ')" -eq 1 ] || fail "0-byte claim did not cap duplicate"

  # Readable torn rows (truncated <5 fields, bad ts, bad seq) are ignored without suppressing valid rows.
  dir=$(make_case cap-torn); state="$dir/state"; q="$state/.wake-queue"
  printf '1700000000\t1\tcheck\topen-loop-ledger\nbadts\t2\tcheck\topen-loop-ledger\tbad ts\n1700000000\tbadseq\tcheck\topen-loop-ledger\tbad seq\n' > "$q"
  printf '2\n' > "$state/.wake-queue.seq"
  append_wake "$state" check open-loop-ledger "valid after torn" || fail "torn rows blocked append"
  [ "$(count_key "$q" open-loop-ledger)" -eq 3 ] || fail "valid row not appended after torn rows"
  grep -Fq 'valid after torn' "$q" || fail "valid row payload missing after torn rows"
  append_wake "$state" check open-loop-ledger "dup after valid" || fail "dup after torn failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 3 ] || fail "duplicate not coalesced after valid append"

  # Branch grant: live allows seq 2; claim loss -> dead owner coalesces at 2; invalid owners coalesce at 1.
  dir=$(make_case cap-branch); state="$dir/state"; q="$state/.wake-queue"
  append_wake "$state" check open-loop-ledger "branch row 1" || fail "branch row 1 failed"
  owner_pid=$(start_detached_owner)
  PIDS+=("$owner_pid")
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$owner_pid" gen1 || fail "grant activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish gen1 1 || fail "grant publish failed"
  append_wake "$state" check open-loop-ledger "branch row 2" || fail "live branch should allow row 2"
  [ "$(count_key "$q" open-loop-ledger)" -eq 2 ] || fail "live branch blocked row 2"
  kill -TERM "$owner_pid" 2>/dev/null || true
  while kill -0 "$owner_pid" 2>/dev/null; do sleep 0.01; done
  append_wake "$state" check open-loop-ledger "after claim loss" || fail "claim-loss append returned non-zero"
  [ "$(count_key "$q" open-loop-ledger)" -eq 2 ] || fail "claim loss grew queue past existing 2 rows"

  # Absent / stale-identity / malformed branch owner files count as unclaimed.
  dir=$(make_case cap-branch-bad); state="$dir/state"; q="$state/.wake-queue"
  append_wake "$state" check open-loop-ledger "one" || fail "seed bad branch failed"
  printf '1\n' > "$state/.branch-eligible-rows"
  append_wake "$state" check open-loop-ledger "no owner" || fail "absent owner failed"
  printf 'fm-branch-eligible-owner-v1\n%s\nwrong-ident\ngen1\n' "$$" > "$state/.branch-eligible-owner"
  append_wake "$state" check open-loop-ledger "stale ident" || fail "stale ident failed"
  printf 'bad-version\n%s\nident\ngen1\n' "$$" > "$state/.branch-eligible-owner"
  append_wake "$state" check open-loop-ledger "bad version" || fail "malformed owner failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 1 ] || fail "invalid branch owners allowed duplicates"

  # Deterministic mid-lock-hold owner exit after preflight snapshot: snapshot-live hold appends once, next coalesces.
  dir=$(make_case cap-midhold); state="$dir/state"; q="$state/.wake-queue"; fakebin="$dir/fakebin"
  append_wake "$state" check open-loop-ledger "r1" || fail "midhold r1 failed"
  owner_pid=$(start_detached_owner)
  PIDS+=("$owner_pid")
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$owner_pid" genm || fail "midhold activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish genm 1 || fail "midhold publish failed"
  seed_spill "$state" 0000000001 signal trigger-exit "payload"
  printf '#!/bin/bash\nkill -TERM "%s" 2>/dev/null || true\nwhile kill -0 "%s" 2>/dev/null; do sleep 0.01; done\nexec /bin/date "$@"\n' \
    "$owner_pid" "$owner_pid" > "$fakebin/date"
  chmod +x "$fakebin/date"
  PATH="$fakebin:$PATH" append_wake "$state" check open-loop-ledger "r2 midhold" || fail "midhold failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 2 ] || fail "snapshot-live hold did not admit r2"
  append_wake "$state" check open-loop-ledger "r3 post-exit" || fail "post-exit failed"
  [ "$(count_key "$q" open-loop-ledger)" -eq 2 ] || fail "post-exit lock hold did not coalesce"

  # File-level pre-replay faults on direct ledger calls: queue, seq, marker, spills untouched, rc=1.
  local fault_kind q_sum seq_sum mk_sum sp_sum
  for fault_kind in q_sym q_000 q_dir m_sym m_000 m_dir m_nonnum m_dup; do
    dir=$(make_case "fault-$fault_kind"); state="$dir/state"; q="$state/.wake-queue"
    append_wake "$state" signal seed-ok "seed" || fail "seed $fault_kind failed"
    printf 'acked:downtime:seed\n' > "$state/.watcher-down"
    seed_spill "$state" 0000000001 signal pending-spill "keep-me"
    case "$fault_kind" in
      q_sym) rm -f "$q" && ln -s /nonexistent "$q" ;;
      q_000) chmod 000 "$q" ;;
      q_dir) rm -f "$q" && mkdir "$q" ;;
      m_sym) ln -s /nonexistent "$state/.main-eligible-rows" ;;
      m_000) printf '1\n' > "$state/.main-eligible-rows" && chmod 000 "$state/.main-eligible-rows" ;;
      m_dir) mkdir "$state/.main-eligible-rows" ;;
      m_nonnum) printf 'abc\n' > "$state/.main-eligible-rows" ;;
      m_dup) printf '1\n1\n' > "$state/.main-eligible-rows" ;;
    esac
    seq_sum=$(cat "$state/.wake-queue.seq")
    mk_sum=$(cat "$state/.watcher-down")
    sp_sum=$(cat "$state/.wake-spill.0000000001")
    [ ! -f "$q" ] || [ ! -r "$q" ] || q_sum=$(cksum "$q")
    rc=0; append_wake "$state" check open-loop-ledger "fail" 2>/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "fault $fault_kind exited 0"
    [ "$(cat "$state/.wake-queue.seq")" = "$seq_sum" ] || fail "fault $fault_kind modified seq"
    [ "$(cat "$state/.watcher-down")" = "$mk_sum" ] || fail "fault $fault_kind modified marker"
    [ -f "$state/.wake-spill.0000000001" ] && [ "$(cat "$state/.wake-spill.0000000001")" = "$sp_sum" ] \
      || fail "fault $fault_kind replayed/altered spill"
    if [ -f "$q" ] && [ -r "$q" ]; then
      [ "$(cksum "$q")" = "$q_sum" ] || fail "fault $fault_kind modified queue"
    fi
    chmod u+rwx "$q" "$state/.main-eligible-rows" 2>/dev/null || true
  done

  # Spill-time ledger fault FIFO propagation across outer non-ledger append, append_locked, and spill_replay.
  for fault_kind in outer locked replay; do
    dir=$(make_case "spillfault-$fault_kind"); state="$dir/state"; q="$state/.wake-queue"
    printf 'abc\n' > "$state/.main-eligible-rows"
    seed_spill "$state" 0000000001 signal first "s1"
    seed_spill "$state" 0000000002 check open-loop-ledger "ledger"
    seed_spill "$state" 0000000003 signal later "s3"
    rc=0
    case "$fault_kind" in
      outer) append_wake "$state" signal direct "out" 2>/dev/null || rc=$? ;;
      locked)
        FM_STATE_OVERRIDE="$state" bash -c '
          . "$1"; fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 9
          rc=0; fm_wake_append_locked signal direct "out" 2>/dev/null || rc=$?
          fm_lock_release "$FM_WAKE_QUEUE_LOCK"; exit "$rc"
        ' _ "$LIB" || rc=$?
        ;;
      replay) FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_spill_replay' _ "$LIB" 2>/dev/null || rc=$? ;;
    esac
    [ "$rc" -ne 0 ] || fail "spillfault $fault_kind exited 0"
    grep -Fq $'\tsignal\tfirst\t' "$q" || fail "spillfault $fault_kind skipped spill 1"
    [ ! -e "$state/.wake-spill.0000000001" ] || fail "spillfault $fault_kind left spill 1"
    [ -f "$state/.wake-spill.0000000002" ] && [ -f "$state/.wake-spill.0000000003" ] \
      || fail "spillfault $fault_kind dropped failed/later spills"
    ! grep -Fq $'\tsignal\tdirect\t' "$q" || fail "spillfault $fault_kind let direct append overtake"
    [ ! -e "$state/.wake-queue.lock" ] || fail "spillfault $fault_kind leaked lock"
    rm -f "$state/.main-eligible-rows"
    FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_spill_replay' _ "$LIB" || fail "post-repair replay failed"
    grep -Fq $'\tcheck\topen-loop-ledger\t' "$q" || fail "post-repair replay missed ledger spill"
    grep -Fq $'\tsignal\tlater\t' "$q" || fail "post-repair replay missed later spill"
  done

  # Single-pass validation & branch-liveness check per lock hold across multiple spills.
  dir=$(make_case cap-once); state="$dir/state"; q="$state/.wake-queue"
  append_wake "$state" check open-loop-ledger "r1" || fail "once r1 failed"
  append_wake "$state" check open-loop-ledger-resurface "r2" || fail "once r2 failed"
  owner_pid=$(start_detached_owner)
  PIDS+=("$owner_pid")
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$owner_pid" geno || fail "once activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish geno 1 2 || fail "once publish failed"
  printf '99\n' > "$state/.main-eligible-rows"
  seed_spill "$state" 0000000001 check open-loop-ledger "sp1"
  seed_spill "$state" 0000000002 check open-loop-ledger-resurface "sp2"
  count=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    v_cnt=0 b_cnt=0
    eval "orig_v() $(declare -f fm_wake_grant_rows_valid | sed 1d)"
    eval "orig_b() $(declare -f fm_wake_branch_grant_live | sed 1d)"
    fm_wake_grant_rows_valid() { v_cnt=$((v_cnt + 1)); orig_v "$@"; }
    fm_wake_branch_grant_live() { b_cnt=$((b_cnt + 1)); orig_b "$@"; }
    fm_wake_append check open-loop-ledger "outer" || exit 9
    printf "%s:%s\n" "$v_cnt" "$b_cnt"
  ' _ "$LIB") || fail "single-pass counter subshell failed"
  # fm_wake_branch_grant_live itself calls fm_wake_grant_rows_valid once, so total valid<=2, live=1.
  [ "$count" = "2:1" ] || fail "expected 1 main + 1 branch check (2:1), got $count"

  pass "R2: claim/ack, branch grant/loss, torn rows, pre-replay/spill faults, and single-pass cost hold"
}

fm_test_run_cases \
  test_unclaimed_cap_coexistence_spill_and_non_ledger \
  test_claim_ack_branch_grant_torn_and_fault_boundaries \
  -- "$@"
