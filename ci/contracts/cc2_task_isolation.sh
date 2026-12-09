#!/usr/bin/env bash
# CC2 — Task Isolation & Witness 6508f5892 coverage contract (stock Bash 3.2 safe).
# Verifies:
#   1. Teardown reaper ownership cases (6508f5892).
#   2. Gate-worktree refusal on populated home & lab-home marker discipline.
#   3. Self-repo role boundary refusal on user/operator home.
#   4. Worker environment confinement suite.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

for req in git jq python3 perl lsof ps; do
  if ! command -v "$req" >/dev/null 2>&1; then
    printf 'CI_OUTAGE: missing required tool: %s\n' "$req" >&2
    exit 30
  fi
done

if [ -x /bin/bash ]; then
  BASH_BIN=/bin/bash
else
  BASH_BIN="$(command -v bash)"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fm-cc2.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

fail() {
  printf 'CC2 FAIL: %s\n' "$*" >&2
  exit 10
}

# Sub-check 1: Witness 6508f5892 teardown reaper ownership cases.
"$BASH_BIN" "$ROOT/tests/fm-teardown-reaper-ownership.test.sh" \
  test_teardown_spares_a_detached_daemon_at_the_copy_root \
  test_teardown_reaps_a_leaked_child_of_the_task_pane \
  test_teardown_mixed_copy_signals_nothing \
  test_teardown_ownership_fault_control_kills_the_detached_daemon \
  || fail "sub-check 1: teardown reaper ownership witness 6508f5892 failed"

# Sub-check 2: Gate-worktree refusal on populated home + lab marker check.
populated_home="$WORK_DIR/populated-home"
mkdir -p "$populated_home/state" "$populated_home/data" "$populated_home/config" "$populated_home/projects"
printf 'sentinel\n' > "$populated_home/state/sentinel"

gate_rc=0
env -u FM_GATE_REFUSE_BYPASS \
  NO_MISTAKES_GATE=1 \
  FM_HOME="$populated_home" \
  "$BASH_BIN" "$ROOT/bin/fm-teardown.sh" fake-task >"$WORK_DIR/gate.out" 2>&1 || gate_rc=$?
if [ "$gate_rc" -ne 3 ]; then
  cat "$WORK_DIR/gate.out" >&2
  fail "sub-check 2: expected gate refusal exit 3, got $gate_rc"
fi

empty_lab="$WORK_DIR/empty-lab"
mkdir -p "$empty_lab"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$ROOT/bin/fm-gate-refuse-lib.sh"
if fm_gate_lab_mark "$populated_home" >/dev/null 2>&1; then
  fail "sub-check 2: fm_gate_lab_mark unexpectedly marked a populated home"
fi
fm_gate_lab_mark "$empty_lab" || fail "sub-check 2: fm_gate_lab_mark failed on empty dir"
fm_gate_lab_home "$empty_lab" || fail "sub-check 2: fm_gate_lab_home did not recognize marked dir"

# Sub-check 3: Self-repo role boundary refusal.
user_home="$WORK_DIR/user-home"
mkdir -p "$user_home/config"
# shellcheck source=bin/fm-role-lib.sh
. "$ROOT/bin/fm-role-lib.sh"
role_rc=0
fm_role_gate_self_publish "$user_home" "$user_home/config" "$ROOT" "$ROOT" "" direct-pr \
  >"$WORK_DIR/role.out" 2>&1 || role_rc=$?
if [ "$role_rc" -ne 1 ]; then
  cat "$WORK_DIR/role.out" >&2
  fail "sub-check 3: expected fm_role_gate_self_publish exit 1 on user home, got $role_rc"
fi

# Sub-check 4: Worker environment confinement.
python3 "$ROOT/tests/fm-worker-env.py" "$ROOT" || fail "sub-check 4: tests/fm-worker-env.py failed"

printf 'CC2 PASS: teardown ownership (6508f5892), gate refusal, self-repo role boundary, and worker env verified\n'
