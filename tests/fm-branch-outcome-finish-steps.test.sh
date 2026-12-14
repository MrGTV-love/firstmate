#!/usr/bin/env bash
# Tests for the finishing step bin/fm-branch-outcome.sh prints after each
# refusal (bin/fm-branch-outcome-steps-lib.sh): every refusal line names a step,
# and performing the printed step restores the nearest legitimate operation
# without editing the outcome store. The store, cursor, and processed-marker
# contracts themselves are tested in tests/fm-branch-supervision.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-branch-outcome-finish-steps)

# A disposable home whose bin/ is the script copy under test, so a printed
# finishing step runs exactly as written from the home directory.
outcome_step_home() { # <name> <bin-dir> -> prints the home path
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state"
  ln -s "$2" "$home/bin"
  printf '%s\n' "$home"
}

outcome_step_run() { # <home> <args...>: the outcome script run from the home
  local home=$1
  shift
  (cd "$home" && FM_HOME="$home" bin/fm-branch-outcome.sh "$@")
}

# The runnable step a refusal printed, verbatim.
outcome_step_command() { # <stderr>
  printf '%s\n' "$1" | sed -n 's/^completing-command: //p' | head -n 1
}

outcome_step_store_sum() { # <home>
  cksum < "$1/state/branch-outcomes.jsonl"
}

# The processed-marker cause: malformed, ahead of the cursor (through present,
# the shared out-of-order branch), and unreadable. Performing the printed step
# must let the nearest legitimate acknowledgement succeed.
outcome_step_check_marker() { # <bin-dir> <tag>
  local bin=$1 home out status step sum aside
  home=$(outcome_step_home "steps-marker-$2" "$bin")
  outcome_step_run "$home" append --task t1 --verdict captain --summary 'needs main' >/dev/null \
    || fail "marker fixture append failed"
  outcome_step_run "$home" mark-read --through 1 || fail "marker fixture mark-read failed"
  sum=$(outcome_step_store_sum "$home")

  printf '2x\n' > "$home/state/.branch-outcomes-processed"
  out=$(outcome_step_run "$home" unprocessed 2>&1)
  status=$?
  [ "$status" -eq 1 ] || fail "malformed marker refusal changed its exit status ($status)"
  assert_contains "$out" "error: refusing operation because the processed marker is malformed" "malformed marker refusal text changed"
  step=$(outcome_step_command "$out")
  [ -n "$step" ] || fail "malformed marker refusal named no finishing step"
  (cd "$home" && eval "$step") || fail "the printed marker step did not run: $step"
  [ ! -e "$home/state/.branch-outcomes-processed" ] || fail "the printed marker step left the malformed marker in place"
  aside=$(cat "$home"/state/.branch-outcomes-processed.bad-* 2>/dev/null)
  [ "$aside" = 2x ] || fail "the printed marker step did not keep the old marker for review"
  out=$(outcome_step_run "$home" unprocessed) || fail "unprocessed still failed after the printed marker step"
  assert_contains "$out" '"seq":1' "the delivered captain outcome was not presented again after the marker step"
  outcome_step_run "$home" mark-processed --through 1 || fail "acknowledgement failed after the printed marker step"
  [ "$(cat "$home/state/.branch-outcomes-processed")" = 1 ] || fail "acknowledgement after the marker step wrote the wrong marker"

  rm -f "$home"/state/.branch-outcomes-processed.bad-*
  printf '5\n' > "$home/state/.branch-outcomes-processed"
  out=$(outcome_step_run "$home" present 2>&1)
  status=$?
  [ "$status" -eq 1 ] || fail "out-of-order presentation changed its exit status ($status)"
  assert_contains "$out" "cursor or processed marker is out of order" "out-of-order presentation text changed"
  step=$(outcome_step_command "$out")
  (cd "$home" && eval "$step") || fail "the printed ahead-marker step did not run: $step"
  outcome_step_run "$home" present >/dev/null || fail "present still failed after the printed ahead-marker step"
  outcome_step_run "$home" processed-init || fail "processed-init still failed after the printed ahead-marker step"

  if [ "$(id -u)" != 0 ]; then
    printf '1\n' > "$home/state/.branch-outcomes-processed"
    chmod 000 "$home/state/.branch-outcomes-processed"
    out=$(outcome_step_run "$home" unprocessed 2>&1)
    status=$?
    [ "$status" -eq 1 ] || fail "unreadable marker refusal changed its exit status ($status)"
    assert_contains "$out" "processed marker is unreadable" "unreadable marker refusal text changed"
    step=$(outcome_step_command "$out")
    (cd "$home" && eval "$step") || fail "the printed unreadable-marker step did not run: $step"
    outcome_step_run "$home" unprocessed >/dev/null || fail "unprocessed still failed after the printed unreadable-marker step"
    [ "$(cat "$home/state/.branch-outcomes-processed")" = 1 ] || fail "the unreadable-marker step changed the marker value"
  fi
  [ "$(outcome_step_store_sum "$home")" = "$sum" ] || fail "a marker refusal or its step changed the outcome store"
}

test_outcome_refusals_name_a_finishing_step() {
  local home out status step sum diag mutbin f missing
  # Every refusal line in the script is followed by its finishing step.
  missing=$(awk '/echo "error: refusing/ { want = NR; text = $0 }
    want && /outcome_next_step/ { want = 0 }
    want && NR > want + 6 { print text; want = 0 }
    END { if (want) print text }' "$ROOT/bin/fm-branch-outcome.sh")
  [ -z "$missing" ] || fail "refusal lines without a finishing step: $missing"

  outcome_step_check_marker "$ROOT/bin" real

  # Cursor value: the captain chooses; the store and cursor stay untouched.
  home=$(outcome_step_home steps-cursor "$ROOT/bin")
  outcome_step_run "$home" append --task t1 --verdict routine --summary first >/dev/null || fail "cursor fixture append failed"
  sum=$(outcome_step_store_sum "$home")
  printf '1x2\n' > "$home/state/.branch-outcomes-cursor"
  out=$(outcome_step_run "$home" unread 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "unread accepted a malformed cursor"
  assert_contains "$out" "human-only-exit: the read cursor" "malformed cursor refusal named no owner decision"
  assert_contains "$out" "the captain chooses the value" "malformed cursor step did not name who decides"
  [ "$(cat "$home/state/.branch-outcomes-cursor")" = 1x2 ] || fail "malformed cursor refusal rewrote the cursor"
  [ "$(cd "$home" && tail -n 1 state/branch-outcomes.jsonl | jq .seq)" = 1 ] || fail "the quoted last-seq read did not print the store tail seq"
  # Append on a malformed cursor: read_cursor's own step is the only one.
  out=$(outcome_step_run "$home" append --task t2 --verdict routine --summary second 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "append accepted a malformed cursor"
  [ "$(printf '%s\n' "$out" | grep -c -E '^(human-only-exit|completing-command): ')" = 1 ] \
    || fail "append on a malformed cursor printed other than exactly one finishing step"
  assert_contains "$out" "the captain chooses the value" "append on a malformed cursor did not print the cursor-value step"
  case "$out" in *"but the store ends at seq"*) fail "append on a malformed cursor also printed the cursor-ahead step" ;; esac
  [ "$(outcome_step_store_sum "$home")" = "$sum" ] || fail "append on a malformed cursor changed the store"
  printf '1\n' > "$home/state/.branch-outcomes-cursor"
  outcome_step_run "$home" unread >/dev/null || fail "unread failed after the captain set an in-range cursor"

  printf '2\n' > "$home/state/.branch-outcomes-cursor"
  out=$(outcome_step_run "$home" unread 2>&1)
  assert_contains "$out" "names seq 2 but the store ends at seq 1" "ahead cursor step lost its numbers"
  out=$(outcome_step_run "$home" append --task t2 --verdict routine --summary second 2>&1)
  assert_contains "$out" "names seq 2 but the store ends at seq 1" "append ahead-cursor step lost its numbers"
  printf '1\n' > "$home/state/.branch-outcomes-cursor"
  outcome_step_run "$home" append --task t2 --verdict routine --summary second >/dev/null \
    || fail "append failed after the captain set the cursor back"

  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$home/state/.branch-outcomes-cursor"
    out=$(outcome_step_run "$home" unread 2>&1)
    assert_contains "$out" "chmod u+r state/.branch-outcomes-cursor" "unreadable cursor step lost its permission fix"
    (cd "$home" && chmod u+r state/.branch-outcomes-cursor) || fail "the quoted cursor permission fix did not run"
    outcome_step_run "$home" unread >/dev/null || fail "unread failed after the quoted cursor permission fix"
  fi

  # Store damage: only the captain repairs it; the quoted read-only check
  # names the first bad line, or nothing for a missing final newline.
  home=$(outcome_step_home steps-store "$ROOT/bin")
  printf '%s\n' \
    '{"seq":1,"epoch":1,"task":"t1","wake":"","verdict":"routine","summary":"a","silent":false}' \
    '{"seq":1,"epoch":2,"task":"t2","wake":"","verdict":"routine","summary":"b","silent":false}' \
    > "$home/state/branch-outcomes.jsonl"
  sum=$(outcome_step_store_sum "$home")
  out=$(outcome_step_run "$home" append --task t3 --verdict routine --summary c 2>&1)
  status=$?
  [ "$status" -eq 1 ] || fail "store refusal changed its exit status ($status)"
  assert_contains "$out" "human-only-exit: no command repairs state/branch-outcomes.jsonl" "store refusal named no owner decision"
  assert_not_contains "$out" "completing-command:" "store refusal offered a repair command"
  diag=$(printf '%s\n' "$out" | sed -n 's/.*whose seq is not its line number (\(jq .*exit }.\)).*/\1/p')
  [ -n "$diag" ] || fail "store step quoted no read-only check"
  [ "$(cd "$home" && eval "$diag")" = 2 ] || fail "the quoted store check did not name line 2"
  [ "$(outcome_step_store_sum "$home")" = "$sum" ] || fail "store refusal or its check changed the store"
  printf '%s' '{"seq":1,"epoch":1,"task":"t1","wake":"","verdict":"routine","summary":"a","silent":false}' \
    > "$home/state/branch-outcomes.jsonl"
  [ -z "$(cd "$home" && eval "$diag")" ] || fail "the quoted store check flagged a missing final newline as a bad line"
  printf '\n' >> "$home/state/branch-outcomes.jsonl"
  outcome_step_run "$home" append --task t3 --verdict routine --summary c >/dev/null \
    || fail "append failed after the captain repaired the store"

  # Argument causes: the printed command runs and the nearest legitimate call succeeds.
  home=$(outcome_step_home steps-args "$ROOT/bin")
  outcome_step_run "$home" append --task t1 --verdict captain --summary one >/dev/null || fail "args fixture append 1 failed"
  outcome_step_run "$home" append --task t2 --verdict routine --summary two >/dev/null || fail "args fixture append 2 failed"
  outcome_step_run "$home" append --task t3 --verdict captain --summary three >/dev/null || fail "args fixture append 3 failed"
  out=$(outcome_step_run "$home" mark-read --through 9 2>&1)
  assert_contains "$out" "never above 3" "mark-read step lost the store tail"
  step=$(outcome_step_command "$out")
  assert_contains "$(cd "$home" && eval "$step")" '"seq":3' "the printed mark-read step did not list the unread rows"
  outcome_step_run "$home" mark-read --through 2 || fail "mark-read failed within the printed bound"
  out=$(outcome_step_run "$home" mark-processed --through 3 2>&1)
  step=$(outcome_step_command "$out")
  assert_contains "$(cd "$home" && eval "$step")" '"seq":1' "the printed past-cursor step did not list the waiting outcome"
  out=$(outcome_step_run "$home" mark-processed --through 2 2>&1)
  assert_contains "$out" "routine outcomes need no acknowledgement" "routine-sequence step lost its reason"
  outcome_step_run "$home" mark-processed --through 1 || fail "acknowledgement of a listed outcome failed"
  out=$(outcome_step_run "$home" mark-processed --through 1 2>&1)
  assert_contains "$out" "must not be repeated" "already-processed step lost its do-not-retry"
  step=$(outcome_step_command "$out")
  [ -z "$(cd "$home" && eval "$step")" ] || fail "the printed already-processed step listed an acknowledged outcome"
  [ "$(cat "$home/state/.branch-outcomes-processed")" = 1 ] || fail "argument refusals moved the processed marker"
  out=$(outcome_step_run "$home" lookup --seqs 7 2>&1)
  step=$(outcome_step_command "$out")
  assert_contains "$(cd "$home" && eval "$step")" '"seq":3' "the printed lookup step did not show the store tail"
  outcome_step_run "$home" lookup --seqs 3 >/dev/null || fail "lookup of the shown tail seq failed"

  # Sensitivity control: a copy whose marker step names the wrong file must
  # fail the marker check for that reason. The shipped lib is untouched.
  mutbin="$TMP_ROOT/steps-mutant-bin"
  mkdir -p "$mutbin"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$mutbin/${f##*/}"; done
  rm -f "$mutbin/fm-branch-outcome-steps-lib.sh"
  sed 's#completing-command: mv state/.branch-outcomes-processed #completing-command: mv state/.branch-outcomes-cursor #' \
    "$ROOT/bin/fm-branch-outcome-steps-lib.sh" > "$mutbin/fm-branch-outcome-steps-lib.sh"
  chmod +x "$mutbin/fm-branch-outcome-steps-lib.sh"
  ! cmp -s "$ROOT/bin/fm-branch-outcome-steps-lib.sh" "$mutbin/fm-branch-outcome-steps-lib.sh" || fail "sensitivity mutation did not apply"
  out=$( (outcome_step_check_marker "$mutbin" mutant) 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the marker check passed a wrong finishing step"
  assert_contains "$out" "left the malformed marker in place" "the wrong marker step failed for an unexpected reason"
  pass "every outcome refusal names a finishing step that, performed as printed, restores the nearest legitimate operation"
}

test_outcome_refusals_name_a_finishing_step
