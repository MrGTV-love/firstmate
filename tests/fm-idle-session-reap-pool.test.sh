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
  list-panes) printf 'fm-live-ship\t%%1\t%s\n' "\$\$" ;;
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
    want_holder = None
    i = 1
    while i < len(args):
        tok = args[i]
        if tok == "--if-lease-holder" and i + 1 < len(args):
            want_holder = args[i + 1]
            i += 2
            continue
        if tok.startswith("--if-lease-holder="):
            want_holder = tok.split("=", 1)[1]
            i += 1
            continue
        if tok.startswith("-"):
            i += 1
            continue
        slot = os.path.realpath(tok)
        i += 1
    doc = json.loads(sf.read_text(encoding="utf-8"))
    for row in doc.get("worktrees", []):
        if slot and os.path.realpath(row["path"]) == slot:
            if want_holder is not None and row.get("lease_holder") != want_holder:
                sys.exit(1)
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

test_pool_wake_dedupe_survives_ordinary_sweep_and_dedups_within_sweep() {
  local out count1 count2 count_dup
  make_pool_reap_world targeted-and-dup-dedupe 3
  lease_slot_for_task 0 "$W_CANON_HOME:live-ship"
  seed_pool_task live-ship "${W_SLOTS[0]}" ship busy "working [at=$T_BASE]: active" "$T_BASE"
  # Two skipped slots for the same task produce identical (id, HELD, skipped-preservation) keys in one sweep.
  lease_slot_for_task 1 "$W_CANON_HOME:live-ship"
  lease_slot_for_task 2 "$W_CANON_HOME:live-ship"
  mkdir -p "$W_HOME/data/live-ship"
  printf '%s\tdirty\t%s:live-ship\t%s\n%s\tdirty\t%s:live-ship\t%s\n' \
    "${W_SLOTS[1]}" "$W_CANON_HOME" "$T_OLD" \
    "${W_SLOTS[2]}" "$W_CANON_HOME" "$T_OLD" > "$W_HOME/data/live-ship/skipped-copies.tsv"

  # Targeted reap emits LIVE:not-eligible once, and the two skipped slots emit HELD:skipped-preservation only once.
  out=$(run_pool_reap "$T_BASE" reap --only live-ship) || fail "targeted reap 1 failed: $out"
  count1=$(grep -c 'pool:live-ship:LIVE:not-eligible' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count1" "expected 1 LIVE:not-eligible wake on targeted reap"
  count_dup=$(grep -c 'pool:live-ship:HELD:skipped-preservation' "$W_HOME/state/.wake-queue" || true)
  assert_equals 1 "$count_dup" "two skipped slots for the same task duplicated wake in one sweep"

  # Intervening ordinary reap omits LIVE:not-eligible but must preserve its still-current dedupe timestamp.
  rm -f "$W_HOME/state/.wake-queue"
  out=$(run_pool_reap "$((T_BASE + 60))" reap) || fail "ordinary reap failed: $out"
  out=$(run_pool_reap "$((T_BASE + 120))" reap --only live-ship) || fail "targeted reap 2 failed: $out"
  if [ -e "$W_HOME/state/.wake-queue" ]; then
    count2=$(grep -c 'pool:live-ship:LIVE:not-eligible' "$W_HOME/state/.wake-queue" || true)
    assert_equals 0 "$count2" "ordinary reap dropped LIVE:not-eligible dedupe timestamp before T_rewake"
  fi
  pass "pool wake dedupe preserves still-current timestamps across ordinary sweeps and deduplicates within one sweep"
}

test_pool_reap_only_isolates_named_task_and_emits_not_eligible_once
test_pool_wake_dedupe_survives_ack_and_rewakes_at_t_rewake
test_pool_wake_single_emission_on_return_declined_and_real_teardown_return
test_pool_wake_dedupe_survives_ordinary_sweep_and_dedups_within_sweep
