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

  # An unrelated shell that is not the session lock owner is refused.
  rc=0
  out=$(FM_HOME="$W_HOME" FM_SUPERVISION_ACTOR=main FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" return-orphan-slot --home "$W_HOME" --slot "${W_SLOTS[0]}" --approved-id 1 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "return-orphan-slot allowed a caller that does not own the session lock"
  cat > "$W_FAKEBIN/ps" <<SH
#!/usr/bin/env bash
[ "\$*" = "-o comm= -p $$" ] && { echo claude; exit 0; }
exec $(command -v ps) "\$@"
SH
  chmod +x "$W_FAKEBIN/ps"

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

test_acquire_guards_lease_branch_checkpoint_and_timeout() {
  local out rc res_json old_sha new_sha
  make_pool_world acq-guards t-guards 2

  # Finding 6 (compat-slot-check-missing): fm-task-copy-compat-lib.sh restores fm_treehouse_pool_slot.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-task-copy-compat-lib.sh"
    fm_treehouse_pool_slot "$W_PROJ" "${W_SLOTS[0]}"
  ) || fail "compat fm_treehouse_pool_slot rejected a real pool slot"
  if (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-task-copy-compat-lib.sh"
    fm_treehouse_pool_slot "$W_PROJ" "$W_PROJ"
  ); then
    fail "compat fm_treehouse_pool_slot accepted the primary checkout as a pool slot"
  fi

  # Finding 13 (unbounded-treehouse-get): hanging treehouse get times out cleanly under FM_TREEHOUSE_GET_TIMEOUT.
  cat > "$W_FAKEBIN/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pool-dir) printf '%s\\n' "$W_POOL" ;;
  get) sleep 10 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$W_FAKEBIN/treehouse"
  rc=0
  out=$(FM_TREEHOUSE_GET_TIMEOUT=1 FM_HOME="$W_HOME" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" acquire --home "$W_HOME" --project "$W_PROJ" --task t-timeout --mode fresh --kind ship 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hanging treehouse get did not time out: $out"
  assert_contains "$out" "timed out" "treehouse get timeout did not explain the timeout"

  # Finding 1 (fresh-lease-not-proved): treehouse get that leaves leased=false in treehouse-state.json refuses.
  cat > "$W_FAKEBIN/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pool-dir) printf '%s\\n' "$W_POOL" ;;
  get) printf '{"path":"%s","name":"1"}\\n' "${W_SLOTS[0]}" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$W_FAKEBIN/treehouse"
  rc=0
  out=$(FM_HOME="$W_HOME" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" acquire --home "$W_HOME" --project "$W_PROJ" --task t-nolease --mode fresh --kind ship 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "unproved fresh lease was accepted: $out"
  assert_contains "$out" "durable lease" "unproved fresh lease refusal did not name durable lease failure"
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$W_LAUNCH_LOG" FM_FAKE_PANE_LOG="$W_PANE_LOG" \
    fm_test_run_spawn "$W_HOME" "$W_PROJ" "$W_FAKEBIN" t-guards "$W_PROJ" codex --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-spawn accepted unproved fresh lease: $out"
  [ ! -e "$W_HOME/state/t-guards.meta" ] || fail "unproved fresh lease published task metadata"

  # Findings 2, 12, 13 (governed-branch-stale, recovery-checkpoint-before-branch, --no-fetch on fresh get):
  # Make project governed, pre-create fm/t-stale at older commit, advance main/origin, and verify stale branch refuses with no prepared_head.
  install_pool_treehouse "$W_FAKEBIN"
  : > "$W_LOG"
  mkdir -p "$W_PROJ/scripts/git-stability"
  printf '#!/usr/bin/env python3\nimport sys; sys.exit(0)\n' > "$W_PROJ/scripts/git-stability/provision_existing_slot.py"
  git -C "$W_PROJ" add scripts/git-stability/provision_existing_slot.py
  git -C "$W_PROJ" "${GITID[@]}" commit -qm governed-marker
  git -C "$W_PROJ" push -q origin main
  git -C "$W_PROJ" fetch -q origin
  old_sha=$(git -C "$W_PROJ" rev-parse HEAD)
  git -C "${W_SLOTS[0]}" checkout -q --detach "$old_sha"
  git -C "$W_PROJ" branch fm/t-stale "$old_sha"
  printf 'newer\n' > "$W_PROJ/newer.txt"
  git -C "$W_PROJ" add newer.txt
  git -C "$W_PROJ" "${GITID[@]}" commit -qm newer
  git -C "$W_PROJ" push -q origin main
  git -C "$W_PROJ" fetch -q origin
  new_sha=$(git -C "$W_PROJ" rev-parse HEAD)
  res_json="$W_DIR/stale-res.json"
  rc=0
  out=$(FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" acquire --home "$W_HOME" --project "$W_PROJ" \
    --task t-stale --mode fresh --kind ship --branch fm/t-stale --base-sha "$new_sha" --owned-path README.md --defer-provision --result-file "$res_json" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "stale pre-existing task branch was accepted: $out"
  assert_contains "$out" "fm/t-stale" "stale branch refusal did not name the stale branch"
  assert_equals "$old_sha" "$(git -C "$W_PROJ" rev-parse refs/heads/fm/t-stale)" "stale branch ref was overwritten"
  assert_grep '--no-fetch' "$W_LOG" "fresh treehouse get did not pass --no-fetch"
  if [ -s "$res_json" ]; then
    python3 - "$res_json" <<'PY' || fail "stale branch refusal published a prepared_head checkpoint"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert not doc.get("prepared_head"), doc
PY
  fi
  pass "acquire guards prove fresh leases, refuse stale branches without prepared_head, pass --no-fetch, bound get timeouts, and keep compat slot check"
}

test_spawn_abort_keeps_uncreated_branch_and_deferred_move_uses_project_cwd() {
  local out rc zlog
  # Finding 8 (abort-deletes-uncreated-branch): aborting after checkout of a pre-existing branch must keep it.
  make_pool_world abort-keep t-abort 1
  git -C "$W_PROJ" branch fm/t-abort "$W_BASE"
  cat > "$W_FAKEBIN/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  send-keys) echo "injected send-keys failure" >&2; exit 1 ;;
esac
exec "$W_FAKEBIN/tmux.base" "\$@"
SH
  chmod +x "$W_FAKEBIN/tmux"
  rc=0
  out=$(FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" \
    FM_FAKE_LAUNCH_LOG="$W_LAUNCH_LOG" FM_FAKE_PANE_LOG="$W_PANE_LOG" \
    fm_test_run_spawn "$W_HOME" "$W_PROJ" "$W_FAKEBIN" t-abort "$W_PROJ" codex --mode no-mistakes --yolo off) || rc=$?
  [ "$rc" -ne 0 ] || fail "spawn with failing send-keys unexpectedly succeeded: $out"
  git -C "$W_PROJ" rev-parse --verify --quiet refs/heads/fm/t-abort >/dev/null \
    || fail "spawn_abort_cleanup deleted pre-existing branch fm/t-abort that it did not create"

  # Finding 7 (deferred-move-pane-holder): fresh local-only zellij spawn starts pane in project dir before move-forward.
  make_pool_world zdefer t-zdefer 1
  zlog="$W_DIR/zellij.log"
  : > "$zlog"
  cat > "$W_FAKEBIN/zellij" <<SH
#!/usr/bin/env bash
set -u
LOG="$zlog"
SCR="$W_DIR/zellij-screen.txt"
CWD_FILE="$W_DIR/zellij-cwd.txt"
TAB_FILE="$W_DIR/zellij-tab.txt"
printf '%s\n' "\$*" >> "\$LOG"
if [ "\${1:-}" = --session ] || [ "\${1:-}" = -s ]; then
  shift 2
fi
case "\${1:-}" in
  --version) printf 'zellij 0.44.0\n'; exit 0 ;;
  list-sessions) printf 'firstmate\n'; exit 0 ;;
  action)
    shift
    case "\${1:-}" in
      list-tabs)
        if [ -s "\$TAB_FILE" ]; then
          printf '[{"tab_id":3,"name":"%s","active":false}]\n' "\$(cat "\$TAB_FILE")"
        else
          printf '[]\n'
        fi
        ;;
      new-tab)
        prev=""
        for a in "\$@"; do
          [ "\$prev" != --cwd ] || printf '%s\n' "\$a" > "\$CWD_FILE"
          [ "\$prev" != --name ] || printf '%s\n' "\$a" > "\$TAB_FILE"
          prev=\$a
        done
        printf '3\n'
        ;;
      list-panes) printf '[{"id":7,"tab_id":3,"is_plugin":false}]\n' ;;
      paste)
        txt=\${@: -1}
        case "\$txt" in
          *'__FM_PANE_PID_BEGIN_'*)
            b=\$(printf '%s' "\$txt" | sed -n 's/.*\\(__FM_PANE_PID_BEGIN_[^ ;'"'"']*\\).*/\\1/p')
            e=\$(printf '%s' "\$txt" | sed -n 's/.*\\(__FM_PANE_PID_END_[^ ;'"'"']*\\).*/\\1/p')
            printf '%s\n%s\n%s\n' "\$b" "\$PPID" "\$e" > "\$SCR"
            ;;
          *'__FM_ZELLIJ_CWD_BEGIN__'*|*'__FM_CWD_BEGIN_'*)
            printf '__FM_ZELLIJ_CWD_BEGIN__\n%s\n__FM_ZELLIJ_CWD_END__\n' "\$(cat "\$CWD_FILE" 2>/dev/null || echo "$W_PROJ")" > "\$SCR"
            ;;
          *'cd '*|*'cd -- '*)
            target=\$(printf '%s' "\$txt" | sed -n "s/.*cd -- '\\([^']*\\)'.*/\\1/p")
            [ -n "\$target" ] || target=\$(printf '%s' "\$txt" | sed -n "s/.*cd '\\([^']*\\)'.*/\\1/p")
            [ -n "\$target" ] || target=\$(printf '%s' "\$txt" | sed -n 's/.*cd -- \([^ ;]*\).*/\1/p')
            [ -n "\$target" ] || target=\$(printf '%s' "\$txt" | sed -n 's/.*cd \([^ ;]*\).*/\1/p')
            [ -z "\$target" ] || printf '%s\n' "\$target" > "\$CWD_FILE"
            ;;
        esac
        ;;
      dump-screen)
        [ -f "\$SCR" ] && cat "\$SCR" || true
        ;;
    esac
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$W_FAKEBIN/zellij"
  rc=0
  out=$(FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" \
    FM_FAKE_LAUNCH_LOG="$W_LAUNCH_LOG" FM_FAKE_PANE_LOG="$W_PANE_LOG" \
    fm_test_run_spawn "$W_HOME" "$W_PROJ" "$W_FAKEBIN" t-zdefer "$W_PROJ" codex --backend zellij --mode local-only --yolo off) || rc=$?
  expect_code 0 "$rc" "deferred local-only zellij spawn failed"$'\n'"$out"
  assert_grep "new-tab --cwd $W_PROJ" "$zlog" "deferred local-only zellij pane did not start in project root before move-forward"
  pass "abort preserves uncreated branches and deferred local-only zellij spawn starts pane outside the pool slot before move-forward"
}

test_teardown_reproves_late_own_copy_work_and_preserves_unproved_branch() {
  local out rc canon_home nested plan_file unlanded_sha
  # Finding 3 (late-own-copy-work-discarded): dirt added to enclosing slot or own nested copy after prepare refuses finalize.
  make_pool_world late-work t-late 2
  canon_home=$(CDPATH='' cd -- "$W_HOME" && pwd -P)
  nested="${W_SLOTS[0]}/.claude/worktrees/sub-late"
  mkdir -p "${W_SLOTS[0]}/.claude/worktrees"
  git -C "$W_PROJ" worktree add -q -b fm/t-late "$nested" "$W_BASE"
  python3 - "$W_POOL/treehouse-state.json" "$canon_home" <<'PY'
import json, sys
sf, ch = sys.argv[1], sys.argv[2]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][0].update({"leased": True, "lease_holder": f"{ch}:t-late", "lease_id": "L-1"})
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  fm_write_meta "$W_HOME/state/t-late.meta" \
    "window=firstmate:fm-t-late" "endpoint_task_id=t-late" "kind=ship" "backend=tmux" \
    "worktree=$nested" "prior_worktree=${W_SLOTS[0]}" "project=$W_PROJ" "branch=fm/t-late" "spawn_gen=g-late"
  plan_file="$W_HOME/state/.t-late.custody-plan.json"
  FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" release-task --home "$W_HOME" --task t-late \
    --stage prepare --plan-file "$plan_file" >/dev/null || fail "prepare failed on clean nested copy"
  printf 'late-slot-work\n' > "${W_SLOTS[0]}/late-slot.txt"
  rc=0
  out=$(FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" release-task --home "$W_HOME" --task t-late \
    --stage finalize --plan-file "$plan_file" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "finalize discarded late uncommitted file in enclosing slot: $out"
  assert_present "${W_SLOTS[0]}/late-slot.txt" "late uncommitted file in enclosing slot was lost"
  rm -f "${W_SLOTS[0]}/late-slot.txt"
  printf 'late-nested-work\n' > "$nested/late-nested.txt"
  rc=0
  out=$(FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" release-task --home "$W_HOME" --task t-late \
    --stage finalize --plan-file "$plan_file" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "finalize discarded late uncommitted file in own nested copy: $out"
  assert_present "$nested/late-nested.txt" "late uncommitted file in own nested copy was lost"

  # Finding 4 (unproved-branch-deletion): unlanded recorded branch is preserved when worktree switched to a landed branch,
  # and pool slot HEAD is detached before treehouse return runs.
  git -C "${W_SLOTS[1]}" checkout -q -b fm/t-keepbr "$W_BASE"
  printf 'unique-unlanded\n' > "${W_SLOTS[1]}/unique.txt"
  git -C "${W_SLOTS[1]}" add unique.txt
  git -C "${W_SLOTS[1]}" "${GITID[@]}" commit -qm "unlanded on recorded branch"
  unlanded_sha=$(git -C "${W_SLOTS[1]}" rev-parse HEAD)
  git -C "${W_SLOTS[1]}" checkout -q -b fm/t-landed "$W_BASE"
  python3 - "$W_POOL/treehouse-state.json" "$canon_home" <<'PY'
import json, sys
sf, ch = sys.argv[1], sys.argv[2]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][1].update({"leased": True, "lease_holder": f"{ch}:t-keepbr", "lease_id": "L-2"})
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  fm_write_meta "$W_HOME/state/t-keepbr.meta" \
    "window=firstmate:fm-t-keepbr" "endpoint_task_id=t-keepbr" "kind=ship" "backend=tmux" \
    "worktree=${W_SLOTS[1]}" "project=$W_PROJ" "branch=fm/t-keepbr" "spawn_gen=g-keepbr"
  mv "$W_FAKEBIN/treehouse" "$W_FAKEBIN/treehouse.real"
  cat > "$W_FAKEBIN/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  slot=
  skip=0
  for arg in "\${@:2}"; do
    if [ "\$skip" = 1 ]; then skip=0; continue; fi
    case "\$arg" in
      --if-lease-holder|--if-lease-id|--if-head|--if-reset-ref) skip=1 ;;
      -*) ;;
      *) slot=\$arg; break ;;
    esac
  done
  if ! git -C "\$slot" rev-parse --git-dir >/dev/null 2>&1; then
    echo "ERROR: cannot inspect slot \$slot before treehouse return" >&2
    exit 98
  fi
  if git -C "\$slot" symbolic-ref -q HEAD >/dev/null 2>&1; then
    echo "ERROR: slot was not detached before treehouse return" >&2
    exit 99
  fi
fi
exec "$W_FAKEBIN/treehouse.real" "\$@"
SH
  chmod +x "$W_FAKEBIN/treehouse"
  rc=0
  out=$(run_teardown_in_world t-keepbr) || rc=$?
  expect_code 0 "$rc" "teardown of landed replacement branch failed"$'\n'"$out"
  assert_equals "$unlanded_sha" "$(git -C "$W_PROJ" rev-parse --verify refs/heads/fm/t-keepbr 2>/dev/null || true)" \
    "teardown deleted unproved recorded branch fm/t-keepbr"
  if git -C "$W_PROJ" rev-parse --verify --quiet refs/heads/fm/t-landed >/dev/null 2>&1; then
    fail "teardown did not delete proved landed branch fm/t-landed"
  fi
  pass "finalize reproves late own-copy work, detaches pool slot before return, and never deletes an unproved recorded branch"
}

test_teardown_empty_worktree_missing_slot_and_ambiguous_endpoint() {
  local out rc canon_home now_ts
  make_pool_world edge-td t-edge 2
  canon_home=$(CDPATH='' cd -- "$W_HOME" && pwd -P)

  # Finding 9 (empty-worktree-landing-bypass): empty worktree= without landed branch or merged PR refuses.
  fm_write_meta "$W_HOME/state/t-emptywt.meta" \
    "window=firstmate:fm-t-emptywt" "endpoint_task_id=t-emptywt" "kind=ship" "backend=tmux" \
    "worktree=" "project=$W_PROJ" "branch=fm/t-emptywt" "spawn_gen=g-empty"
  rc=0
  out=$(run_teardown_in_world t-emptywt) || rc=$?
  [ "$rc" -ne 0 ] || fail "empty worktree= ship record bypassed landing proof: $out"
  assert_present "$W_HOME/state/t-emptywt.meta" "empty worktree= refusal deleted task record"

  # Finding 5 (failed-return-retires-record): missing pool slot with failing treehouse return exits 1 and keeps record.
  python3 - "$W_POOL/treehouse-state.json" "$canon_home" <<'PY'
import json, sys
sf, ch = sys.argv[1], sys.argv[2]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][0].update({"leased": True, "lease_holder": f"{ch}:t-miss", "lease_id": "L-1"})
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  git -C "$W_PROJ" branch fm/t-miss "$W_BASE"
  rm -rf "${W_SLOTS[0]}"
  fm_write_meta "$W_HOME/state/t-miss.meta" \
    "window=firstmate:fm-t-miss" "endpoint_task_id=t-miss" "kind=ship" "backend=tmux" \
    "worktree=${W_SLOTS[0]}" "project=$W_PROJ" "branch=fm/t-miss" "spawn_gen=g-miss"
  cat > "$W_FAKEBIN/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  pool-dir) printf '%s\\n' "$W_POOL" ;;
  return) echo "simulated return failure" >&2; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$W_FAKEBIN/treehouse"
  rc=0
  out=$(run_teardown_in_world t-miss) || rc=$?
  expect_code 1 "$rc" "missing slot with failed return must exit 1, not 0 or 4"$'\n'"$out"
  assert_present "$W_HOME/state/t-miss.meta" "failed slot return retired task record"

  # Finding 11 (endpoint-ownership-not-proved): multi-pane tmux window refuses close even with zero processes in copy.
  install_pool_treehouse "$W_FAKEBIN"
  python3 - "$W_POOL/treehouse-state.json" "$canon_home" <<'PY'
import json, sys
sf, ch = sys.argv[1], sys.argv[2]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][1].update({"leased": True, "lease_holder": f"{ch}:t-ambig", "lease_id": "L-2"})
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  git -C "${W_SLOTS[1]}" checkout -q -b fm/t-ambig "$W_BASE"
  fm_write_meta "$W_HOME/state/t-ambig.meta" \
    "window=firstmate:fm-t-ambig" "endpoint_task_id=t-ambig" "kind=ship" "backend=tmux" \
    "worktree=${W_SLOTS[1]}" "project=$W_PROJ" "branch=fm/t-ambig" "spawn_gen=g-ambig"
  : > "$W_DIR/kill.log"
  cat > "$W_FAKEBIN/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  list-windows) printf 'fm-t-ambig\\n' ;;
  list-panes) printf 'fm-t-ambig\\t%%1\\t%s\\nfm-t-ambig\\t%%2\\t%s\\n' "\$PPID" "\$PPID" ;;
  kill-window) printf '%s\\n' "\$*" >> "$W_DIR/kill.log" ;;
esac
exit 0
SH
  chmod +x "$W_FAKEBIN/tmux"
  rc=0
  out=$(run_teardown_in_world t-ambig) || rc=$?
  [ "$rc" -ne 0 ] || fail "ambiguous multi-pane tmux endpoint was not refused: $out"
  [ ! -s "$W_DIR/kill.log" ] || fail "ambiguous endpoint teardown invoked kill-window: $(cat "$W_DIR/kill.log")"
  assert_present "$W_HOME/state/t-ambig.meta" "ambiguous endpoint refusal removed task record"

  # Finding 15 (interrupted-teardown-age): open-loops age derives from custody-close mtime, not older meta mtime.
  now_ts=$(date +%s)
  assert_present "$W_HOME/state/t-ambig.custody-close" "ambiguous endpoint refusal did not leave custody-close marker"
  fm_touch_epoch "$((now_ts - 7200))" "$W_HOME/state/t-ambig.meta"
  fm_touch_epoch "$((now_ts - 60))" "$W_HOME/state/t-ambig.custody-close"
  python3 - "$ROOT/bin" "$W_HOME" "$now_ts" <<'PY' || fail "interrupted_teardown age did not use custody-close mtime"
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_open_loops as ol
home = Path(sys.argv[2])
now = int(sys.argv[3])
rec = ol.Collector(home, now)
rec.read_state_inventory()
rec.interrupted_teardown_rows()
hit = [r for r in rec.rows.values() if r["category"] == "interrupted_teardown" and r["subject"] == "t-ambig"]
assert len(hit) == 1, rec.rows
age = hit[0]["age_seconds"]
assert 30 <= age <= 120, f"expected ~60s from custody-close mtime, got {age}s"
PY
  pass "empty worktree refuses, failed missing-slot return keeps record, ambiguous multi-pane endpoint refuses close, and interrupted-teardown age tracks close marker"
}

test_peer_lease_handoff_allows_last_peer_to_return_slot() {
  local out rc canon_home peer_a peer_b
  make_pool_world peer-ho t-peer 1
  canon_home=$(CDPATH='' cd -- "$W_HOME" && pwd -P)
  mkdir -p "${W_SLOTS[0]}/.claude/worktrees"
  peer_a="${W_SLOTS[0]}/.claude/worktrees/peer-a"
  peer_b="${W_SLOTS[0]}/.claude/worktrees/peer-b"
  git -C "$W_PROJ" worktree add -q -b fm/peer-a "$peer_a" "$W_BASE"
  git -C "$W_PROJ" worktree add -q -b fm/peer-b "$peer_b" "$W_BASE"
  python3 - "$W_POOL/treehouse-state.json" "$canon_home" <<'PY'
import json, sys
sf, ch = sys.argv[1], sys.argv[2]
doc = json.loads(open(sf, encoding="utf-8").read())
doc["worktrees"][0].update({"leased": True, "lease_holder": f"{ch}:peer-a", "lease_id": "L-1"})
open(sf, "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
  fm_write_meta "$W_HOME/state/peer-a.meta" \
    "window=firstmate:fm-peer-a" "endpoint_task_id=peer-a" "kind=ship" "backend=tmux" \
    "worktree=$peer_a" "prior_worktree=${W_SLOTS[0]}" "project=$W_PROJ" "branch=fm/peer-a" "spawn_gen=g-pa"
  fm_write_meta "$W_HOME/state/peer-b.meta" \
    "window=firstmate:fm-peer-b" "endpoint_task_id=peer-b" "kind=ship" "backend=tmux" \
    "worktree=$peer_b" "prior_worktree=${W_SLOTS[0]}" "project=$W_PROJ" "branch=fm/peer-b" "spawn_gen=g-pb"

  # Retire lease-holding peer-a first: must keep slot leased and record durable handoff to peer-b.
  rc=0
  out=$(run_teardown_in_world peer-a) || rc=$?
  expect_code 0 "$rc" "lease-holding peer-a teardown failed"$'\n'"$out"
  assert_absent "$W_HOME/state/peer-a.meta" "peer-a meta survived"
  assert_absent "$peer_a" "peer-a nested copy survived"
  assert_present "$peer_b/.git" "peer-b nested copy was damaged by peer-a teardown"
  assert_present "$W_HOME/state/peer-lease-handoffs.json" "peer-a did not record peer-lease handoff"
  python3 - "$W_HOME/state/peer-lease-handoffs.json" "$canon_home" <<'PY' \
    || fail "peer-lease handoff did not bind peer-a lease holder/id to peer-b"
import json, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
entries = list(doc.values())
assert len(entries) == 1, doc
e = entries[0]
assert e.get("lease_holder") == f"{sys.argv[2]}:peer-a" and e.get("lease_id") == "L-1", e
assert any(p.get("task_id") == "peer-b" for p in (e.get("to_peers") or [])), e
PY

  # Retire last surviving peer-b: must inherit lease custody and return slot 1 cleanly without stranding the lease.
  : > "$W_LOG"
  rc=0
  out=$(run_teardown_in_world peer-b) || rc=$?
  expect_code 0 "$rc" "last surviving peer-b teardown failed to return slot"$'\n'"$out"
  assert_absent "$W_HOME/state/peer-b.meta" "peer-b meta survived"
  assert_grep "return --force ${W_SLOTS[0]}" "$W_LOG" "peer-b did not return slot 1"
  python3 - "$W_POOL/treehouse-state.json" "$W_HOME/state/peer-lease-handoffs.json" <<'PY' \
    || fail "slot 1 still leased or handoff entry not pruned after last peer retired"
import json, os, sys
doc = json.loads(open(sys.argv[1], encoding="utf-8").read())
assert not doc["worktrees"][0].get("leased"), doc
if os.path.exists(sys.argv[2]):
    ho = json.loads(open(sys.argv[2], encoding="utf-8").read())
    assert not ho, ho
PY
  pass "peer lease handoff lets the last surviving peer return the pool slot without stranding the lease"
}

test_leased_slot_stays_recorded_across_detach_refusal_and_missing_pool_state() {
  local out rc res_json real_git state
  make_pool_world detach-owed t-detach 1
  mkdir -p "$W_PROJ/scripts/git-stability"
  printf '#!/usr/bin/env python3\n' > "$W_PROJ/scripts/git-stability/provision_existing_slot.py"
  git -C "$W_PROJ" add scripts/git-stability/provision_existing_slot.py
  git -C "$W_PROJ" "${GITID[@]}" commit -qm governed-marker
  git -C "$W_PROJ" push -q origin main
  git -C "${W_SLOTS[0]}" checkout -q --detach "$(git -C "$W_PROJ" rev-parse HEAD)"
  real_git=$(command -v git)
  cat > "$W_FAKEBIN/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" checkout --quiet --detach "*) echo "fatal: detach refused" >&2; exit 128 ;; esac
exec "$real_git" "\$@"
SH
  chmod +x "$W_FAKEBIN/git"
  res_json="$W_DIR/detach-res.json"
  rc=0
  out=$(FM_HOME="$W_HOME" FM_TEST_TH_POOL="$W_POOL" FM_TEST_TH_LOG="$W_LOG" PATH="$W_FAKEBIN:$PATH" \
    python3 -I "$ROOT/bin/fm_copy_custody.py" acquire --home "$W_HOME" --project "$W_PROJ" \
    --task t-detach --mode fresh --kind ship --owned-path README.md --defer-provision --result-file "$res_json" 2>&1) || rc=$?
  rm -f "$W_FAKEBIN/git"
  [ "$rc" -ne 0 ] || fail "a governed slot that cannot be detached was admitted: $out"
  python3 - "$res_json" <<'PY' || fail "detach refusal did not publish the leased slot: $out"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["governed"] and doc["worktree"] and doc["lease_holder"].endswith(":t-detach"), doc
PY
  state="$W_HOME/state"
  fm_write_meta "$state/t-detach.meta" "worktree=${W_SLOTS[0]}" "project=$W_PROJ" "kind=ship" "spawn_gen=g1"
  printf '{"spawn_gen":"g1","route":"exclusive","finalize_started":true,"return_slot":"%s"}\n' "${W_SLOTS[0]}" > "$state/t-detach.custody-close"
  mv "$W_POOL/treehouse-state.json" "$W_DIR/pool-state.away"
  python3 - "$ROOT/bin" "$W_HOME" <<'PY' || fail "a recorded slot return was dropped while its pool state was unavailable"
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import fm_copy_custody as cc
home = pathlib.Path(sys.argv[2])
owed = cc.owes_slot_return(home, home / "state", "t-detach")
assert owed.owed, owed
PY
  pass "a leased slot stays recorded across a refused detach and an unavailable pool state"
}

test_spawn_worktree_isolation_refuses_primary_checkout
test_programmatic_acquire_skips_dirty_slot_and_records_durable_lease_holder
test_classify_pool_read_only_and_return_orphan_slot_authority
test_acquire_guards_lease_branch_checkpoint_and_timeout
test_spawn_abort_keeps_uncreated_branch_and_deferred_move_uses_project_cwd
test_teardown_reproves_late_own_copy_work_and_preserves_unproved_branch
test_teardown_empty_worktree_missing_slot_and_ambiguous_endpoint
test_peer_lease_handoff_allows_last_peer_to_return_slot
test_leased_slot_stays_recorded_across_detach_refusal_and_missing_pool_state
