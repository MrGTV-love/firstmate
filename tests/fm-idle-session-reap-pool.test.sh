#!/usr/bin/env bash
# tests/fm-idle-session-reap-pool.test.sh - POOL-GHOST sec 3.2 contracts for
# bin/fm-idle-session-reap.sh and bin/fm_copy_custody.py:
#   1. reap --only <id> isolates the named task without touching other eligible tasks.
#   2. Durable per-(id, class, blocker) dedupe in state/.idle-reap/pool-wakes.json
#      survives wake-queue acknowledgement and re-raises only once T_rewake elapses.
#   3. A declined return or not-eligible --only target emits one wake and stays
#      quiet across repeated passes until T_rewake.
#   4. classify-pool and fm-idle-session-reap.sh report are strictly read-only.
#   5. Eligible FINISHED pool-slot tasks return their pool slot through real teardown.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_HOME

REAP="$ROOT/bin/fm-idle-session-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-idle-session-reap-pool)
trap 'fm_test_cleanup' EXIT

GITID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')
T_BASE=$(date +%s)
T_OLD=$((T_BASE - 7200))

make_pool_reap_world() {  # <name> [slots]
  local name=$1 count=${2:-2} i slot
  W_DIR="$TMP_ROOT/$name"
  W_HOME="$W_DIR/home"
  W_PROJ="$W_DIR/project"
  W_ORIGIN="$W_DIR/origin.git"
  W_POOL="$W_DIR/pool"
  W_FAKEBIN=$(fm_fakebin "$W_DIR")
  W_TH_LOG="$W_DIR/treehouse.log"
  W_TD_LOG="$W_DIR/teardown.log"
  mkdir -p "$W_HOME/state" "$W_HOME/data" "$W_HOME/config" "$W_HOME/projects" "$W_POOL"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$W_HOME/.tasks.toml"
  printf 'default-mode: no-mistakes\nprojects:\n- project: %s (mode: no-mistakes, yolo: off)\n' "$W_PROJ" > "$W_HOME/data/projects.md"

  git init --quiet -b main "$W_PROJ"
  printf 'seed\n' > "$W_PROJ/README.md"
  git -C "$W_PROJ" add README.md
  git -C "$W_PROJ" "${GITID[@]}" commit -qm initial
  git clone --quiet --bare "$W_PROJ" "$W_ORIGIN"
  git -C "$W_PROJ" remote add origin "file://$W_ORIGIN"
  git -C "$W_PROJ" fetch --quiet origin
  W_BASE=$(git -C "$W_PROJ" rev-parse HEAD)

  W_SLOTS=()
  for ((i = 1; i <= count; i++)); do
    slot="$W_POOL/$i/repo"
    mkdir -p "$W_POOL/$i"
    git -C "$W_PROJ" worktree add --quiet --detach "$slot" "$W_BASE"
    W_SLOTS+=("$(CDPATH='' cd -- "$slot" && pwd -P)")
  done

  W_CANON_HOME=$(CDPATH='' cd -- "$W_HOME" && pwd -P)
  python3 - "$W_POOL/treehouse-state.json" "${W_SLOTS[@]}" <<'PY'
import json, sys
rows = [
    {"name": str(i), "path": p, "leased": False, "destroying": False, "created_at": "2026-12-01T10:00:00Z"}
    for i, p in enumerate(sys.argv[2:], 1)
]
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps({"version": 1, "worktrees": rows}, indent=2) + "\n")
PY

  fm_fake_exit0 "$W_FAKEBIN" gh gh-axi no-mistakes
  cat > "$W_FAKEBIN/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  list-windows) printf '%s\n' 'fm-live-ship' 'fm-ready-scout' 'fm-fin-ship' ;;
  list-panes) printf 'fm-live-ship\t%%1\t%s\nfm-ready-scout\t%%2\t%s\nfm-fin-ship\t%%3\t%s\n' "\$PPID" "\$PPID" "\$PPID" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$W_FAKEBIN/tmux"
  cat > "$W_FAKEBIN/treehouse" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

pool = Path(os.environ["FM_TEST_TH_POOL"])
log = Path(os.environ["FM_TEST_TH_LOG"])
sf = pool / "treehouse-state.json"
with log.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")
args = sys.argv[1:]
if len(args) >= 2 and args[0] == "--root":
    args = args[2:]
if not args:
    sys.exit(2)
sub = args[0]
if sub == "pool-dir":
    print(str(pool.resolve()))
    sys.exit(0)
if sub == "lease" and "--help" in args:
    print("usage: treehouse lease [--path PATH | SLOT] --lease-holder HOLDER [--recover] [--if-lease-holder HOLDER] [--json]")
    sys.exit(0)
if sub == "return":
    slot = None
    rest = args[1:]
    k = 0
    while k < len(rest):
        if rest[k] in ("--if-lease-holder", "--if-lease-id", "--if-head", "--if-reset-ref"):
            k += 2
        elif rest[k].startswith("-"):
            k += 1
        else:
            slot = os.path.realpath(rest[k])
            break
    doc = json.loads(sf.read_text(encoding="utf-8"))
    for row in doc.get("worktrees", []):
        if slot and os.path.realpath(row["path"]) == slot:
            row["leased"] = False
            row.pop("lease_holder", None)
            row.pop("lease_id", None)
            row.pop("leased_at", None)
            sf.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
            sys.exit(0)
    sys.exit(1)
sys.exit(0)
PY
  chmod +x "$W_FAKEBIN/treehouse"
  : > "$W_TH_LOG"
  : > "$W_TD_LOG"
}

lease_slot_for_task() {  # <idx-0based> <holder>
  python3 - "$W_POOL/treehouse-state.json" "$1" "$2" <<'PY'
import json, sys
sf, idx, holder = sys.argv[1], int(sys.argv[2]), sys.argv[3]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][idx]["leased"] = True
doc["worktrees"][idx]["lease_holder"] = holder
doc["worktrees"][idx]["lease_id"] = f"L-{idx + 1}"
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
}

seed_pool_task() {  # <id> <slot-path> <kind> <busy> <status-line> [epoch-ts] [pr-url]
  local id=$1 slot=$2 kind=$3 busy=$4 status=$5 ts=${6:-$T_OLD} pr=${7:-} ev=Stop
  [ "$busy" != busy ] || ev=UserPromptSubmit
  if [ -n "$pr" ]; then
    fm_write_meta "$W_HOME/state/$id.meta" "window=w:fm-$id" "kind=$kind" "harness=claude" "backend=tmux" "worktree=$slot" "project=$W_PROJ" "branch=fm/$id" "spawn_gen=gen-$id" "pr=$pr"
  else
    fm_write_meta "$W_HOME/state/$id.meta" "window=w:fm-$id" "kind=$kind" "harness=claude" "backend=tmux" "worktree=$slot" "project=$W_PROJ" "branch=fm/$id" "spawn_gen=gen-$id"
  fi
  printf '%s\n' "$status" > "$W_HOME/state/$id.status"
  printf 'g1.1.1\n' > "$W_HOME/state/$id.busy-gen"
  printf 'v1 gen=g1.1.1 seq=1 state=%s source=claude-hook event=%s ts=%s\n' "$busy" "$ev" "$ts" > "$W_HOME/state/$id.busy-state"
  if [ "$kind" = scout ]; then
    mkdir -p "$W_HOME/data/$id"
    printf '# report\nok\n' > "$W_HOME/data/$id/report.md"
    fm_touch_epoch "$ts" "$W_HOME/data/$id/report.md"
  fi
}

run_pool_reap() {  # <now-epoch> <subcommand and args...>
  local now=$1
  shift
  FM_HOME="$W_HOME" FM_STATE_OVERRIDE="$W_HOME/state" FM_DATA_OVERRIDE="$W_HOME/data" \
  FM_CONFIG_OVERRIDE="$W_HOME/config" FM_CUSTODY_NOW_OVERRIDE="$now" \
  TREEHOUSE_ROOT="$W_POOL" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_TH_LOG" \
  PATH="$W_FAKEBIN:$PATH" "$REAP" "$@"
}

test_pool_reap_only_isolates_named_task_and_emits_not_eligible_once() {
  local out wakes_count
  make_pool_reap_world reap-only 2
  lease_slot_for_task 0 "$W_CANON_HOME:ready-scout"
  lease_slot_for_task 1 "$W_CANON_HOME:live-ship"
  seed_pool_task ready-scout "${W_SLOTS[0]}" scout idle "done [at=$T_OLD]: report ready" "$T_OLD"
  seed_pool_task live-ship "${W_SLOTS[1]}" ship busy "working [at=$T_BASE]: coding" "$T_BASE"

  cat > "$W_DIR/teardown-stub.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$W_TD_LOG"
rm -f "$W_HOME/state/\$1".*
exit 0
SH
  chmod +x "$W_DIR/teardown-stub.sh"

  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$T_BASE" reap --only live-ship) \
    || fail "reap --only live-ship failed: $out"
  [ ! -s "$W_TD_LOG" ] || fail "reap --only live-ship invoked teardown for ready-scout: $(cat "$W_TD_LOG")"
  assert_present "$W_HOME/state/ready-scout.meta" "reap --only touched unrelated ready task"
  assert_present "$W_HOME/state/.idle-reap/pool-wakes.json" "pool-wakes.json missing after reap --only"
  assert_grep '"live-ship"' "$W_HOME/state/.idle-reap/pool-wakes.json" "pool-wakes.json did not record live-ship"
  assert_grep 'not-eligible' "$W_HOME/state/.idle-reap/pool-wakes.json" "pool-wakes.json did not record not-eligible blocker"

  wakes_count=$(grep -c 'pool:live-ship:LIVE:not-eligible' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$wakes_count" "reap --only did not emit single not-eligible wake"
  pass "reap --only isolates the requested task and emits a single not-eligible wake"
}

test_pool_wake_dedupe_survives_ack_and_rewakes_at_t_rewake() {
  local out count1 count2 count3 before after
  make_pool_reap_world dedupe-rewake 1
  lease_slot_for_task 0 "$W_CANON_HOME:gone-orphan"

  cat > "$W_DIR/teardown-stub.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$W_DIR/teardown-stub.sh"

  # Pass 1 at T_BASE: emits 1 ORPHAN wake.
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$T_BASE" reap) \
    || fail "pass 1 reap failed: $out"
  count1=$(grep -c 'pool:gone-orphan:ORPHAN:orphan-ready' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count1" "initial ORPHAN wake count mismatch"

  # Simulate acknowledging/draining the wake queue.
  rm -f "$W_HOME/state/.wake-queue"

  # Pass 2 at T_BASE + 100 (< T_rewake=14400): dedupe survives queue ack -> 0 new wakes.
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$((T_BASE + 100))" reap) \
    || fail "pass 2 reap failed: $out"
  if [ -e "$W_HOME/state/.wake-queue" ]; then
    count2=$(grep -c 'pool:gone-orphan:ORPHAN:orphan-ready' "$W_HOME/state/.wake-queue" || true)
    assert_equals 0 "$count2" "dedupe failed after wake ack before T_rewake"
  fi

  # Pass 3 at T_BASE + 14400 (>= T_rewake=14400): re-raises once.
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$((T_BASE + 14400))" reap) \
    || fail "pass 3 reap failed: $out"
  count3=$(grep -c 'pool:gone-orphan:ORPHAN:orphan-ready' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count3" "ORPHAN wake did not re-raise at T_rewake"

  # classify-pool and report must be strictly read-only across queue, wakes JSON, and pool state.
  before=$(shasum -a 256 "$W_POOL/treehouse-state.json" "$W_HOME/state/.idle-reap/pool-wakes.json" "$W_HOME/state/.wake-queue")
  out=$(run_pool_reap "$((T_BASE + 18000))" report) || fail "report failed: $out"
  after=$(shasum -a 256 "$W_POOL/treehouse-state.json" "$W_HOME/state/.idle-reap/pool-wakes.json" "$W_HOME/state/.wake-queue")
  assert_equals "$before" "$after" "report mutated durable pool or wake files"
  [ ! -s "$W_TH_LOG" ] || fail "read-only report invoked mutating treehouse command: $(cat "$W_TH_LOG")"
  pass "pool wake dedupe survives ack, re-raises at T_rewake, and report/classify-pool stays strictly read-only"
}

test_pool_wake_single_emission_on_return_declined_and_real_teardown_return() {
  local out count1 count2
  make_pool_reap_world declined-and-return 1
  lease_slot_for_task 0 "$W_CANON_HOME:fin-ship"
  seed_pool_task fin-ship "${W_SLOTS[0]}" ship idle "done [at=$T_OLD]: merged" "$T_OLD" "https://github.com/acme/repo/pull/1"
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nacme/repo\n1\n' > "$W_HOME/state/fin-ship.pr-poll-merge-notified"
  chmod 0600 "$W_HOME/state/fin-ship.pr-poll-merge-notified"
  fm_touch_epoch "$T_OLD" "$W_HOME/state/fin-ship.pr-poll-merge-notified"

  cat > "$W_DIR/declining-teardown.sh" <<'SH'
#!/usr/bin/env bash
echo "REFUSED: test declined return" >&2
exit 1
SH
  chmod +x "$W_DIR/declining-teardown.sh"

  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/declining-teardown.sh" run_pool_reap "$T_BASE" reap) \
    || fail "reap with declining teardown failed: $out"
  count1=$(grep -c 'pool:fin-ship:FINISHED:return-declined' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count1" "expected single return-declined wake"

  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/declining-teardown.sh" run_pool_reap "$((T_BASE + 60))" reap) \
    || fail "second reap with declining teardown failed: $out"
  count2=$(grep -c 'pool:fin-ship:FINISHED:return-declined' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count2" "second pass duplicated return-declined wake"

  # Clear refusal memo & mark work landed cleanly on main so real fm-teardown.sh returns the pool slot.
  rm -f "$W_HOME/state/.idle-reap/fin-ship.refused" "$W_HOME/state/.wake-queue"
  git -C "${W_SLOTS[0]}" checkout -q -b fm/fin-ship
  out=$(run_pool_reap "$((T_BASE + 120))" reap) || fail "real teardown reap failed: $out"
  assert_absent "$W_HOME/state/fin-ship.meta" "eligible finished task meta survived automatic reap"$'\n'"$out"
  python3 - "$W_POOL/treehouse-state.json" <<'PY' || fail "automatic reap did not return slot 1"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert not doc["worktrees"][0].get("leased"), doc
PY
  pass "declined return wakes once per T_rewake, and real automatic teardown returns eligible finished pool slots"
}

test_pool_wake_not_recorded_when_append_fails_and_retries_next_pass() {
  local out count1
  make_pool_reap_world wake-fail-retry 1
  lease_slot_for_task 0 "$W_CANON_HOME:retry-orphan"

  cat > "$W_DIR/teardown-stub.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$W_DIR/teardown-stub.sh"

  # Block fm_wake_append by placing a directory at the wake-queue file path.
  mkdir -p "$W_HOME/state/.wake-queue"
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$T_BASE" reap 2>&1) || true
  if [ -f "$W_HOME/state/.idle-reap/pool-wakes.json" ]; then
    assert_no_grep '"retry-orphan"' "$W_HOME/state/.idle-reap/pool-wakes.json" \
      "failed wake append was erroneously recorded as sent in pool-wakes.json"
  fi

  # Remove the queue obstruction and retry immediately (before T_rewake): wake must now deliver and record.
  rmdir "$W_HOME/state/.wake-queue"
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$W_DIR/teardown-stub.sh" run_pool_reap "$((T_BASE + 10))" reap) \
    || fail "retry reap after queue recovery failed: $out"
  count1=$(grep -c 'pool:retry-orphan:ORPHAN:orphan-ready' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count1" "ORPHAN wake did not retry immediately after failed delivery"
  assert_grep '"retry-orphan"' "$W_HOME/state/.idle-reap/pool-wakes.json" \
    "pool-wakes.json did not record successfully delivered wake"
  pass "failed pool wake delivery is not recorded as sent and retries immediately on the next pass"
}

test_pool_reap_only_isolates_named_task_and_emits_not_eligible_once
test_pool_wake_dedupe_survives_ack_and_rewakes_at_t_rewake
test_pool_wake_single_emission_on_return_declined_and_real_teardown_return
test_pool_wake_not_recorded_when_append_fails_and_retries_next_pass
