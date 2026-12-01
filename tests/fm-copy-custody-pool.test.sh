#!/usr/bin/env bash
# tests/fm-copy-custody-pool.test.sh - pool acquisition, isolation, teardown return,
# and explicit-ID orphan slot return through bin/fm-spawn.sh, bin/fm-teardown.sh,
# and bin/fm_copy_custody.py against scratch git worktrees and pool state JSON.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-copy-custody-pool)
export FM_TEST_STUB_SUMMARY_REFRESH=1
trap 'fm_test_cleanup' EXIT

GITID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')

# Install a scratch treehouse CLI into <fakebin>/treehouse backed by
# FM_TEST_TH_POOL and FM_TEST_TH_LOG. Uses real git worktree detached resets.
install_pool_treehouse() {  # <fakebin>
  local fakebin=$1
  cat > "$fakebin/treehouse" <<'PY'
#!/usr/bin/env python3
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys

POOL = Path(os.environ["FM_TEST_TH_POOL"])
LOG = Path(os.environ["FM_TEST_TH_LOG"])
STATE_FILE = POOL / "treehouse-state.json"

with LOG.open("a", encoding="utf-8") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\n")

args = sys.argv[1:]
# Strip optional --root <dir>
if len(args) >= 2 and args[0] == "--root":
    args = args[2:]

if not args:
    sys.exit(2)

sub = args[0]

def load_state() -> dict:
    return json.loads(STATE_FILE.read_text(encoding="utf-8"))

def save_state(doc: dict) -> None:
    tmp = STATE_FILE.with_name(f".state.{os.getpid()}.json")
    tmp.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, STATE_FILE)

if sub == "pool-dir":
    print(str(POOL.resolve()))
    sys.exit(0)

if sub == "status":
    doc = load_state()
    rows = []
    for row in doc.get("worktrees", []):
        rows.append(
            {
                "name": row.get("name", ""),
                "path": row["path"],
                "status": "leased" if row.get("leased") else "available",
                "lease_id": row.get("lease_id") or "",
                "lease_holder": row.get("lease_holder") or "",
                "processes": [],
            }
        )
    print(json.dumps(rows))
    sys.exit(0)

if sub == "lease" and "--help" in args:
    print("usage: treehouse lease [--path PATH | SLOT] --lease-holder HOLDER [--recover] [--if-lease-holder HOLDER] [--json]")
    sys.exit(0)

if sub == "get":
    holder = None
    want_json = False
    i = 1
    while i < len(args):
        if args[i] == "--lease-holder" and i + 1 < len(args):
            holder = args[i + 1]
            i += 2
        elif args[i] == "--json":
            want_json = True
            i += 1
        elif args[i] in ("--base",):
            i += 2
        else:
            i += 1
    if not holder:
        print("missing --lease-holder", file=sys.stderr)
        sys.exit(2)
    doc = load_state()
    for row in doc.get("worktrees", []):
        if not row.get("leased"):
            row["leased"] = True
            row["lease_holder"] = holder
            row["lease_id"] = f"L-{row['name']}"
            row["leased_at"] = "2026-12-01T12:00:00Z"
            save_state(doc)
            if want_json:
                print(json.dumps({"path": row["path"], "name": row["name"], "lease_holder": holder, "lease_id": row["lease_id"]}))
            else:
                print(row["path"])
            sys.exit(0)
    print("error: no available pool slots", file=sys.stderr)
    sys.exit(1)

if sub == "lease":
    holder = None
    path_arg = None
    want_json = False
    i = 1
    while i < len(args):
        if args[i] == "--path" and i + 1 < len(args):
            path_arg = os.path.realpath(args[i + 1])
            i += 2
        elif args[i] == "--lease-holder" and i + 1 < len(args):
            holder = args[i + 1]
            i += 2
        elif args[i] == "--if-lease-holder":
            i += 2
        elif args[i] in ("--recover", "--json"):
            if args[i] == "--json":
                want_json = True
            i += 1
        else:
            i += 1
    doc = load_state()
    for row in doc.get("worktrees", []):
        if os.path.realpath(row["path"]) == path_arg:
            row["leased"] = True
            if holder:
                row["lease_holder"] = holder
            if not row.get("lease_id"):
                row["lease_id"] = f"L-{row['name']}"
            save_state(doc)
            if want_json:
                print(json.dumps({"path": row["path"], "lease_holder": row.get("lease_holder"), "lease_id": row.get("lease_id")}))
            sys.exit(0)
    print(f"slot not found: {path_arg}", file=sys.stderr)
    sys.exit(1)

if sub == "return":
    slot_arg = None
    force = False
    if_holder = None
    if_id = None
    i = 1
    while i < len(args):
        if args[i] == "--force":
            force = True
            i += 1
        elif args[i] == "--if-lease-holder" and i + 1 < len(args):
            if_holder = args[i + 1]
            i += 2
        elif args[i] == "--if-lease-id" and i + 1 < len(args):
            if_id = args[i + 1]
            i += 2
        elif args[i] in ("--if-head", "--if-reset-ref"):
            i += 2
        elif not args[i].startswith("-"):
            slot_arg = os.path.realpath(args[i])
            i += 1
        else:
            i += 1
    doc = load_state()
    for row in doc.get("worktrees", []):
        if os.path.realpath(row["path"]) == slot_arg:
            if if_holder and row.get("lease_holder") != if_holder:
                print(f"lease holder mismatch: {row.get('lease_holder')} != {if_holder}", file=sys.stderr)
                sys.exit(1)
            if if_id and row.get("lease_id") != if_id:
                print(f"lease id mismatch: {row.get('lease_id')} != {if_id}", file=sys.stderr)
                sys.exit(1)
            if not force:
                st = subprocess.run(["git", "-C", slot_arg, "status", "--porcelain"], capture_output=True, text=True)
                if st.stdout.strip():
                    print("worktree dirty without --force", file=sys.stderr)
                    sys.exit(1)
            row["leased"] = False
            row.pop("lease_holder", None)
            row.pop("lease_id", None)
            row.pop("leased_at", None)
            save_state(doc)
            sys.exit(0)
    print(f"slot not found: {slot_arg}", file=sys.stderr)
    sys.exit(1)

print(f"unsupported subcommand: {sub}", file=sys.stderr)
sys.exit(2)
PY
  chmod +x "$fakebin/treehouse"
}

make_pool_world() {  # <name> <id> [slot-count]
  local name=$1 id=$2 count=${3:-2}
  W_DIR="$TMP_ROOT/$name"
  W_HOME="$W_DIR/home"
  W_PROJ="$W_DIR/project"
  W_ORIGIN="$W_DIR/origin.git"
  W_POOL="$W_DIR/pool"
  W_LOG="$W_DIR/treehouse.log"
  W_LAUNCH_LOG="$W_DIR/launch.log"
  W_PANE_LOG="$W_DIR/pane.log"
  mkdir -p "$W_DIR" "$W_POOL"
  fm_test_spawn_home "$W_HOME" codex
  printf '%s\n' "$$" > "$W_HOME/state/.lock"
  fm_test_spawn_brief "$W_HOME" "$id"

  git init --quiet -b main "$W_PROJ"
  printf 'base\n' > "$W_PROJ/README.md"
  git -C "$W_PROJ" add README.md
  git -C "$W_PROJ" "${GITID[@]}" commit -qm initial
  git clone --quiet --bare "$W_PROJ" "$W_ORIGIN"
  git -C "$W_PROJ" remote add origin "file://$W_ORIGIN"
  git -C "$W_PROJ" fetch --quiet origin
  W_BASE=$(git -C "$W_PROJ" rev-parse HEAD)

  W_SLOTS=()
  local n slot
  for ((n = 1; n <= count; n++)); do
    slot="$W_POOL/$n/repo"
    mkdir -p "$W_POOL/$n"
    git -C "$W_PROJ" worktree add --quiet --detach "$slot" "$W_BASE"
    W_SLOTS+=("$(CDPATH='' cd -- "$slot" && pwd -P)")
  done

  python3 - "$W_POOL/treehouse-state.json" "${W_SLOTS[@]}" <<'PY'
import json, sys
out = sys.argv[1]
rows = [
    {"name": str(i), "path": p, "leased": False, "destroying": False, "created_at": "2026-12-01T10:00:00Z"}
    for i, p in enumerate(sys.argv[2:], 1)
]
open(out, "w", encoding="utf-8").write(json.dumps({"version": 1, "worktrees": rows}, indent=2) + "\n")
PY

  W_FAKEBIN=$(fm_fakebin "$W_DIR")
  fm_test_fake_tmux_spawn "$W_FAKEBIN"
  mv "$W_FAKEBIN/tmux" "$W_FAKEBIN/tmux.base"
  cat > "$W_FAKEBIN/tmux" <<SH
#!/usr/bin/env bash
set -u
pane_file="$W_DIR/pane-path"
if [ "\${1:-}" = new-window ]; then
  prev=""
  for arg in "\$@"; do
    if [ "\$prev" = -c ]; then
      printf '%s\n' "\$arg" > "\$pane_file"
      break
    fi
    prev=\$arg
  done
fi
case "\$*" in
  *"#{pane_current_path}"*)
    if [ -s "\$pane_file" ]; then
      cat "\$pane_file"
      exit 0
    fi
    ;;
esac
exec "$W_FAKEBIN/tmux.base" "\$@"
SH
  chmod +x "$W_FAKEBIN/tmux"
  fm_fake_exit0 "$W_FAKEBIN" codex
  fm_test_fake_gh "$W_FAKEBIN"
  fm_test_fake_gh_axi "$W_FAKEBIN"
  fm_test_fake_no_mistakes "$W_FAKEBIN"
  install_pool_treehouse "$W_FAKEBIN"
  : > "$W_LOG"
  : > "$W_LAUNCH_LOG"
  : > "$W_PANE_LOG"
}

run_teardown_in_world() {  # <task-id> [extra args...]
  local tid=$1
  shift
  FM_HOME="$W_HOME" FM_STATE_OVERRIDE="$W_HOME/state" FM_DATA_OVERRIDE="$W_HOME/data" \
  FM_CONFIG_OVERRIDE="$W_HOME/config" FM_PROJECTS_OVERRIDE="$W_HOME/projects" \
  FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    "$ROOT/bin/fm-teardown.sh" "$tid" "$@" 2>&1
}

test_spawn_worktree_isolation_refuses_primary_checkout() {
  local out rc
  make_pool_world iso t-iso 1
  cat > "$W_FAKEBIN/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pool-dir) printf '%s\\n' "$W_POOL" ;;
  get) printf '{"path":"%s","lease_holder":"%s:t-iso","lease_id":"L-bad"}\\n' "$W_PROJ" "$W_HOME" ;;
  return) exit 0 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$W_FAKEBIN/treehouse"

  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$W_LAUNCH_LOG" FM_FAKE_PANE_LOG="$W_PANE_LOG" \
    fm_test_run_spawn "$W_HOME" "$W_PROJ" "$W_FAKEBIN" t-iso "$W_PROJ" codex --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail "spawn onto primary checkout was not refused: $out"
  assert_contains "$out" "spawn-worktree-isolation" "isolation refusal did not carry spawn-worktree-isolation guard"
  assert_contains "$out" "not an isolated worktree" "isolation refusal did not name primary tangle risk"
  [ ! -s "$W_LAUNCH_LOG" ] || fail "refused un-isolated spawn launched an agent"
  [ ! -e "$W_HOME/state/t-iso.meta" ] || fail "refused spawn published task metadata"
  pass "spawn-worktree-isolation refuses primary checkout without launching or publishing"
}

test_programmatic_acquire_skips_dirty_slot_and_records_durable_lease_holder() {
  local out rc canon_home wt
  make_pool_world acq t-acq 2
  # Make slot 1 dirty: acquire must preserve uncommitted bytes and move to slot 2.
  printf 'preserve uncommitted\n' > "${W_SLOTS[0]}/dirty.txt"

  rc=0
  out=$(FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" \
    FM_FAKE_LAUNCH_LOG="$W_LAUNCH_LOG" FM_FAKE_PANE_LOG="$W_PANE_LOG" \
    fm_test_run_spawn "$W_HOME" "$W_PROJ" "$W_FAKEBIN" t-acq "$W_PROJ" codex --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "spawn should succeed after skipping dirty slot 1"$'\n'"$out"

  canon_home=$(CDPATH='' cd -- "$W_HOME" && pwd -P)
  wt=$(sed -n 's/^worktree=//p' "$W_HOME/state/t-acq.meta" | head -1)
  assert_equals "${W_SLOTS[1]}" "$(CDPATH='' cd -- "$wt" && pwd -P)" "spawn did not select clean slot 2"
  assert_present "${W_SLOTS[0]}/dirty.txt" "pooled-copy-no-discard: dirty slot 1 file was lost"
  assert_equals "preserve uncommitted" "$(cat "${W_SLOTS[0]}/dirty.txt")" "dirty slot 1 file contents changed"

  # No interactive treehouse get typed into pane, and retired sidecars absent.
  ! grep -q 'treehouse get' "$W_PANE_LOG" "$W_LAUNCH_LOG" 2>/dev/null \
    || fail "interactive treehouse get was typed into pane"
  assert_absent "$W_POOL/1/.fm-slot-owner" "legacy .fm-slot-owner written beside skipped slot 1"
  assert_absent "$W_POOL/2/.fm-slot-owner" "legacy .fm-slot-owner written beside acquired slot 2"
  assert_absent "$W_HOME/data/t-acq/acquisition-pane.tsv" "retired acquisition-pane.tsv created"

  assert_grep "${W_SLOTS[0]}" "$W_HOME/data/t-acq/skipped-copies.tsv" "skipped slot 1 missing from skipped-copies.tsv"
  python3 - "$W_POOL/treehouse-state.json" "${W_SLOTS[0]}" "${W_SLOTS[1]}" "$canon_home" <<'PY' \
    || fail "treehouse-state.json lease_holder mismatch"
import json, os, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
by_path = {os.path.realpath(r["path"]): r for r in doc["worktrees"]}
s1, s2 = by_path[os.path.realpath(sys.argv[2])], by_path[os.path.realpath(sys.argv[3])]
home = sys.argv[4]
assert s1.get("leased") and s1.get("lease_holder") == f"{home}:t-acq", s1
assert s2.get("leased") and s2.get("lease_holder") == f"{home}:t-acq", s2
PY

  # Unlanded commit on slot 2 must refuse teardown and keep leases intact.
  printf 'unlanded\n' > "$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" "${GITID[@]}" commit -qm "unlanded work"
  rc=0
  out=$(run_teardown_in_world t-acq) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown returned pool slot holding unlanded work: $out"
  assert_present "$W_HOME/state/t-acq.meta" "refused teardown removed task record"

  # Push onto bare origin/main so commit is landed, then teardown returns BOTH slot 2 and clean skipped slot 1.
  git -C "$wt" push -q origin HEAD:main
  git -C "$W_PROJ" fetch -q origin
  rm -f "${W_SLOTS[0]}/dirty.txt"
  rc=0
  out=$(run_teardown_in_world t-acq) || rc=$?
  expect_code 0 "$rc" "landed teardown failed"$'\n'"$out"
  assert_absent "$W_HOME/state/t-acq.meta" "completed teardown left task record behind"
  assert_absent "$W_HOME/state/t-acq.teardown-return-pending" "retired .teardown-return-pending written"

  python3 - "$W_POOL/treehouse-state.json" <<'PY' || fail "teardown did not release leased slots"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert all(not r.get("leased") for r in doc["worktrees"]), doc
PY
  pass "programmatic acquire skips dirty slots, records <home>:<task> lease_holder, and landed teardown releases all slots"
}

test_classify_pool_read_only_and_return_orphan_slot_authority() {
  local out rc before after
  make_pool_world orphan t-keep 2
  # Acquire slot 1 for a non-existent task (ORPHAN clean) and slot 2 for an unpushed ORPHAN (dirty -> refused).
  python3 - "$W_POOL/treehouse-state.json" "$W_HOME" <<'PY'
import json, os, sys
sf = sys.argv[1]
ch = os.path.realpath(sys.argv[2])
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][0]["leased"] = True
doc["worktrees"][0]["lease_holder"] = f"{ch}:gone-clean"
doc["worktrees"][0]["lease_id"] = "L-1"
doc["worktrees"][1]["leased"] = True
doc["worktrees"][1]["lease_holder"] = f"{ch}:gone-dirty"
doc["worktrees"][1]["lease_id"] = "L-2"
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  printf 'dirty orphan bytes\n' > "${W_SLOTS[1]}/orphan-dirty.txt"
  before=$(shasum -a 256 "$W_POOL/treehouse-state.json")
  : > "$W_LOG"

  out=$(FM_HOME="$W_HOME" TREEHOUSE_ROOT="$W_POOL" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" classify-pool --home "$W_HOME" --pool-root "$W_POOL" --format table 2>&1) || fail "classify-pool failed: $out"
  after=$(shasum -a 256 "$W_POOL/treehouse-state.json")
  assert_equals "$before" "$after" "classify-pool mutated treehouse-state.json"
  [ ! -s "$W_LOG" ] || fail "classify-pool invoked treehouse mutating command: $(cat "$W_LOG")"
  [ ! -e "$W_HOME/state/.wake-queue" ] || fail "classify-pool emitted a wake directly"

  # Wrong approved-id refuses.
  rc=0
  out=$(FM_HOME="$W_HOME" FM_SUPERVISION_ACTOR=main FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" return-orphan-slot --home "$W_HOME" --slot "${W_SLOTS[0]}" --approved-id wrong 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "return-orphan-slot accepted mismatched approved-id"

  # Dirty ORPHAN refuses and preserves uncommitted bytes.
  rc=0
  out=$(FM_HOME="$W_HOME" FM_SUPERVISION_ACTOR=main FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" return-orphan-slot --home "$W_HOME" --slot "${W_SLOTS[1]}" --approved-id 2 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "return-orphan-slot returned dirty ORPHAN slot"
  assert_present "${W_SLOTS[1]}/orphan-dirty.txt" "return-orphan-slot discarded dirty orphan work"

  # Worker context (FM_TASK_ID set) refuses even for clean ORPHAN.
  rc=0
  out=$(FM_TASK_ID=worker-1 FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" return-orphan-slot --home "$W_HOME" --slot "${W_SLOTS[0]}" --approved-id 1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "return-orphan-slot allowed worker context"

  # Clean ORPHAN with matching approved-id and primary session lock succeeds without prune or --force.
  rc=0
  out=$(FM_HOME="$W_HOME" FM_SUPERVISION_ACTOR=main FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" return-orphan-slot --home "$W_HOME" --slot "${W_SLOTS[0]}" --approved-id 1 2>&1) || rc=$?
  expect_code 0 "$rc" "clean explicit-ID orphan slot return failed"$'\n'"$out"
  ! grep -qE '(^| )(prune|--force)( |$)' "$W_LOG" || fail "return-orphan-slot used prune or --force: $(cat "$W_LOG")"
  python3 - "$W_POOL/treehouse-state.json" <<'PY' || fail "slot 1 was not released or slot 2 was altered"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert not doc["worktrees"][0].get("leased"), doc
assert doc["worktrees"][1].get("leased"), doc
PY
  pass "classify-pool is strictly read-only and return-orphan-slot enforces exact ID, clean, ORPHAN, and primary authority"
}

test_spawn_worktree_isolation_refuses_primary_checkout
test_programmatic_acquire_skips_dirty_slot_and_records_durable_lease_holder
test_classify_pool_read_only_and_return_orphan_slot_authority
