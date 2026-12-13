#!/usr/bin/env bash
# Two-sided tests for bin/fm-slot-lease.sh (flock, wrapper $PPID, locked fallback, fail-closed probes, fsync WAL crash recovery, sentinel preservation).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-slot-lease)
LEASE_CLI="$ROOT/bin/fm-slot-lease.sh"
unset TMUX_PANE

make_repo_with_origin() {
  local name=$1
  local bare="$TMP_ROOT/${name}-origin.git"
  local repo="$TMP_ROOT/$name"
  git init -q --bare -b main "$bare"
  git init -q -b main "$repo"
  git -C "$repo" config user.name fixture
  git -C "$repo" config user.email fixture@example.invalid
  printf 'v1\n' > "$repo/app.txt"
  git -C "$repo" add app.txt
  git -C "$repo" commit -q -m "v1"
  git -C "$repo" remote add origin "$bare"
  git -C "$repo" push -q -u origin main
  printf '%s\n' "$repo"
}

spawn_dead_pid() {
  python3 -c 'import subprocess; p = subprocess.Popen(["true"]); p.wait(); print(p.pid)'
}

REPO=$(make_repo_with_origin proj-a)
FB_POOL="$TMP_ROOT/fb-pool"

# --- C07: Fallback lease (--lock, wrapper $PPID owner_pid, --base <ref>, status, tolerant unlock & release) ---
git -C "$REPO" branch custom-base HEAD
lease_json=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --base custom-base --slug demo --json)
assert_equals "0" "$?" "C07: fallback lease exits 0"
slot1=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["slot_path"])' "$lease_json")
lid1=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["lease_id"])' "$lease_json")
opid1=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["owner_pid"])' "$lease_json")
assert_equals "$$" "$opid1" "C07: wrapper \$PPID recorded as owner_pid (not transient Python PID)"
assert_present "$slot1" "C07: fallback slot created on disk"
porcelain=$(git -C "$REPO" worktree list --porcelain)
assert_contains "$porcelain" "locked fm-slot-$lid1" "C07: fallback slot created with git worktree --lock"

# Tolerant release when already unlocked manually!
git -C "$REPO" worktree unlock "$slot1"
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid1" >/dev/null
assert_equals "0" "$?" "C07: release tolerates already-unlocked fallback worktree"
assert_absent "$slot1" "C07: released fallback worktree removed"
assert_absent "$REPO/.git/fm-slot-leases/$lid1.json" "C07: released WAL record unlinked"

# Nested fallback pool (e.g. $HOME as a dotfiles git repo) fails closed naming FM_SLOT_FALLBACK_POOL!
DOTFILES_HOME="$TMP_ROOT/dotfiles-home"
git init -q -b main "$DOTFILES_HOME"
out=$(HOME="$DOTFILES_HOME" FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="" bash "$LEASE_CLI" lease --repo "$REPO" 2>&1)
assert_equals "1" "$?" "C07: dotfiles-git \$HOME fallback pool refused fail-closed"
assert_contains "$out" "FM_SLOT_FALLBACK_POOL" "C07: nested fallback pool refusal names FM_SLOT_FALLBACK_POOL"

# --- C07: Active reap conditions (each failed condition individually prevents reap!) ---
DEAD_PID=$(spawn_dead_pid)

# 1) Dead owner + TTL NOT expired -> held (ttl_active).
j_ttl=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl 3600 --json)
lid_ttl=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_ttl")
reap_out=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_out" "\"ttl_active\"" "C07: dead owner with unexpired TTL is held (ttl_active)"
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_ttl" >/dev/null

# 2) Expired TTL + LIVE owner_pid ($$) -> held (owner_alive)!
j_live=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --ttl -10 --json)
lid_live=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_live")
reap_out=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_out" "owner_alive" "C07: expired TTL with live wrapper PPID is NEVER reaped"
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_live" >/dev/null

# 3) Expired TTL + dead owner + dirty worktree -> held (dirty_worktree); + unmerged commit -> held; + clean & merged -> reaped!
j_exp=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl -10 --json)
lid_exp=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_exp")
slot_exp=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["slot_path"])' "$j_exp")

printf 'untracked\n' > "$slot_exp/dirty.txt"
reap_dirty=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_dirty" "dirty_worktree" "C07: dirty expired slot is held"
assert_present "$slot_exp" "C07: dirty expired slot preserved on disk"

# Fail-closed lsof (rc=1 with non-empty stdout -> treated as occupied/unknown, NOT idle!) and failing ps shim!
rm -f "$slot_exp/dirty.txt"
FAKE_PROBES="$TMP_ROOT/fake-probes"
mkdir -p "$FAKE_PROBES"
cat > "$FAKE_PROBES/lsof" <<'EOF'
#!/bin/sh
echo "COMMAND PID USER"
exit 1
EOF
chmod 0755 "$FAKE_PROBES/lsof"
reap_lsof=$(PATH="$FAKE_PROBES:$PATH" FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_lsof" "liveness_unknown_lsof_busy_or_failed" "C07/D9: lsof rc=1 with stdout fails closed"
assert_present "$slot_exp" "C07/D9: slot preserved when lsof reports busy output on rc=1"
rm -f "$FAKE_PROBES/lsof"

# Unmerged commit holds reap (and branch -d holds if main lags).
printf 'unmerged\n' > "$slot_exp/u.txt"
git -C "$slot_exp" add u.txt
git -C "$slot_exp" commit -q -m "unmerged commit"
reap_unmerged=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_unmerged" "unmerged_into_origin/main" "C07: unmerged expired slot is held"
assert_present "$slot_exp" "C07: unmerged expired slot preserved"

# Push to origin/main AND fast-forward primary main -> now clean + merged + dead owner + expired TTL -> reaped!
git -C "$slot_exp" push -q origin HEAD:main
git -C "$REPO" pull -q --ff-only origin main
reap_clean=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_clean" "\"$lid_exp\"" "C07: clean+merged+expired+dead-owner slot reaped"
assert_absent "$slot_exp" "C07: reaped slot removed from disk"
assert_absent "$REPO/.git/fm-slot-leases/$lid_exp.json" "C07: reaped WAL unlinked"

# --- C07: Continuous fcntl.flock serialization proof (deterministic FIFO + LOCK_NB, zero sleep/wall-clock threshold) ---
j_flk=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --json)
lid_flk=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_flk")
READY_FIFO="$TMP_ROOT/flock-ready.fifo"
RESUME_FIFO="$TMP_ROOT/flock-resume.fifo"
STATUS_LAUNCHED_FIFO="$TMP_ROOT/status-launched.fifo"
STATUS_DONE_MARK="$TMP_ROOT/status-done.mark"
mkfifo "$READY_FIFO" "$RESUME_FIFO" "$STATUS_LAUNCHED_FIFO"

FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="pause_during_release_fifo" \
  FM_SLOT_LEASE_TEST_READY_FIFO="$READY_FIFO" FM_SLOT_LEASE_TEST_RESUME_FIFO="$RESUME_FIFO" \
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_flk" >/dev/null &
BG_PID=$!

# Block deterministically until release confirms it holds fcntl.flock(LOCK_EX)
read -r ready_tok < "$READY_FIFO"
assert_equals "holding_flock" "$ready_tok" "C07: release signaled FIFO inside fcntl.flock(LOCK_EX)"

# Non-blocking OS flock probe proves .leases.lock is actively locked by BG_PID
lock_held=$(python3 - "$REPO/.git/fm-slot-leases/.leases.lock" <<'PY'
import errno, fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print("0")
except OSError as exc:
    print("1" if exc.errno in (errno.EAGAIN, errno.EACCES) else f"err:{exc.errno}")
finally:
    os.close(fd)
PY
)
assert_equals "1" "$lock_held" "C07: non-blocking LOCK_NB confirms continuous fcntl.flock(LOCK_EX) is held"

# Launch concurrent status and verify it cannot complete while release holds the lock
(
  printf 'started\n' > "$STATUS_LAUNCHED_FIFO"
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" status --repo "$REPO" >/dev/null && \
    touch "$STATUS_DONE_MARK"
) &
STATUS_PID=$!
read -r _ < "$STATUS_LAUNCHED_FIFO"
# Spin on process table until status python child is live (bounded iteration, zero fixed sleep assertion)
python3 - "$STATUS_PID" "$STATUS_DONE_MARK" <<'PY'
import os, subprocess, sys
spid, done_mark = sys.argv[1], sys.argv[2]
for _ in range(200):
    p = subprocess.run(["ps", "-o", "pid=,ppid=,comm="], capture_output=True, text=True, check=False)
    if any(parts[1] == spid for line in p.stdout.splitlines() if len(parts := line.split()) >= 3):
        break
assert not os.path.exists(done_mark), "status completed while release still held LOCK_EX!"
PY
assert_absent "$STATUS_DONE_MARK" "C07: concurrent status remains blocked while release holds fcntl.flock(LOCK_EX)"

# Unblock release via RESUME_FIFO and verify both complete cleanly
printf 'resume\n' > "$RESUME_FIFO"
wait "$BG_PID"
assert_equals "0" "$?" "C07: paused release completed exit 0"
wait "$STATUS_PID"
assert_equals "0" "$?" "C07: concurrent status completed exit 0 after flock release"
assert_present "$STATUS_DONE_MARK" "C07: concurrent status finished after release dropped fcntl.flock(LOCK_EX)"

# --- C08 & D9: Crash recovery (creating post-add, two-stage releasing post-remove, branch -d safety, fake Treehouse & unmount preservation, unknown provenance) ---
# 1) Crash after fallback add while WAL is still status="creating" + dead creator PID -> reconciled cleanly!
FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="creating_post_add" \
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" >/dev/null 2>&1
assert_equals "99" "$?" "C08: simulated crash at creating_post_add exited 99"
crashed_creating=$(find "$REPO/.git/fm-slot-leases" -maxdepth 1 -name '*.json' | head -n 1)
assert_present "$crashed_creating" "C08: creating WAL persisted on disk across crash"
reap_cr=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_cr" "\"reaped\"" "C08: crashed creating reap JSON emitted"
assert_absent "$crashed_creating" "C08: crashed creating WAL reconciled and unlinked by reap"

# 2) Crash mid-release at releasing_post_remove + git branch -d hold when primary main lags origin/main!
j_rel=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --json)
lid_rel=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_rel")
br_rel=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_rel")
slot_rel=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["slot_path"])' "$j_rel")
printf 'lag\n' > "$slot_rel/lag.txt"
git -C "$slot_rel" add lag.txt
git -C "$slot_rel" commit -q -m "pushed to origin only"
git -C "$slot_rel" push -q origin HEAD:main
# Notice: slot HEAD is merged into origin/main, while local primary main still lags origin/main by 1 commit!
FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="releasing_post_remove" \
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_rel" >/dev/null 2>&1
assert_equals "99" "$?" "C08: simulated crash at releasing_post_remove exited 99"
assert_absent "$slot_rel" "C08: worktree removed before crash"
assert_present "$REPO/.git/fm-slot-leases/$lid_rel.json" "C08: stage=branch_delete WAL persisted"

# Because local main lags origin/main, `git branch -d` refuses safely (never -D!), keeping branch + releasing WAL intact!
reap_lag=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_lag" "branch_delete_held" "C08: git branch -d refuses safely when local main lags, never falling back to -D"
assert_present "$REPO/.git/fm-slot-leases/$lid_rel.json" "C08: releasing WAL kept while branch_delete held"
git -C "$REPO" show-ref --verify --quiet "refs/heads/$br_rel"
assert_equals "0" "$?" "C08: branch preserved intact until local main catches up"

# Fast-forward primary main -> next reap finishes branch_delete and removes WAL!
git -C "$REPO" pull -q --ff-only origin main
reap_fin=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_fin" "\"$lid_rel\"" "C08: releasing WAL reported reaped once local main caught up"
assert_absent "$REPO/.git/fm-slot-leases/$lid_rel.json" "C08: releasing WAL completed once local main caught up"

# 3) Treehouse capability preflight refusal, Treehouse unmounted-sentinel WAL preservation, and unknown-provenance preservation!
FAKE_TH_BIN="$TMP_ROOT/fake-th-bad"
cat > "$FAKE_TH_BIN" <<'EOF'
#!/bin/sh
echo "old treehouse without flags"
exit 0
EOF
chmod 0755 "$FAKE_TH_BIN"
FAKE_TH_POOL="$TMP_ROOT/th-pool"
mkdir -p "$FAKE_TH_POOL/.treehouse"
out=$(FM_TREEHOUSE_BIN="$FAKE_TH_BIN" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" 2>&1)
assert_equals "1" "$?" "D9: treehouse binary lacking --json / --if-lease-* fails closed"

# Working fake treehouse CLI for unmounted-sentinel & foreign-holder tests.
FAKE_TH_OK="$TMP_ROOT/fake-th-ok"
TH_STATE_JSON="$TMP_ROOT/th-state.json"
printf '[{"path":"%s/foreign-slot","lease_holder":"foreign-agent","lease_id":"th-999"}]\n' "$FAKE_TH_POOL" > "$TH_STATE_JSON"
cat > "$FAKE_TH_OK" <<EOF
#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
st_file = Path("$TH_STATE_JSON")
if "--help" in args:
    print("--json --if-lease-holder --if-lease-id --if-clean")
    sys.exit(0)
if args[0] == "status":
    mode = os.environ.get("FAKE_STATUS_MODE", "")
    if mode == "empty_stdout":
        sys.exit(0)
    if mode == "bad_dict":
        print("{}")
        sys.exit(0)
    print(st_file.read_text())
    sys.exit(0)
if args[0] == "get":
    holder = args[args.index("--lease-holder") + 1]
    br = args[args.index("-b") + 1]
    base = args[args.index("--base") + 1]
    slot = Path("$FAKE_TH_POOL") / ("slot-" + br.split("-")[-1])
    subprocess.run(["git", "worktree", "add", "-q", "-b", br, str(slot), base], check=True)
    rows = json.loads(st_file.read_text())
    rows.append({"path": str(slot), "branch": br, "lease_holder": holder, "lease_id": "th-" + br.split("-")[-1]})
    st_file.write_text(json.dumps(rows))
    print(json.dumps({"path": str(slot), "lease_id": "th-" + br.split("-")[-1]}))
    sys.exit(0)
if args[0] == "return":
    slot = os.path.realpath(args[1])
    exp_holder = args[args.index("--if-lease-holder") + 1] if "--if-lease-holder" in args else ""
    exp_id = args[args.index("--if-lease-id") + 1] if "--if-lease-id" in args else ""
    rows = json.loads(st_file.read_text())
    cur = next((r for r in rows if os.path.realpath(r["path"]) == slot), None)
    if cur is None:
        sys.stderr.write("slot not found\n")
        sys.exit(1)
    if (exp_holder and cur.get("lease_holder") != exp_holder) or (exp_id and cur.get("lease_id") != exp_id):
        sys.stderr.write("lease precondition failed\n")
        sys.exit(1)
    subprocess.run(["git", "worktree", "remove", slot], check=True)
    st_file.write_text(json.dumps([r for r in rows if os.path.realpath(r["path"]) != slot]))
    sys.exit(0)
EOF
chmod 0755 "$FAKE_TH_OK"

j_th=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl -10 --json)
assert_equals "0" "$?" "C08: fake treehouse lease succeeds"
lid_th=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_th")

# Unrecorded fallback orphan directory + foreign treehouse holder -> both preserved as unknown_provenance_preserved!
UNREC_DIR="$FB_POOL/workspaces/proj-a/unrecorded-orphan"
mkdir -p "$UNREC_DIR"

# Unmount sentinel -> WAL preserved untouched!
rmdir "$FAKE_TH_POOL/.treehouse"
reap_unmnt=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_unmnt" "sentinel_unmounted_preserved" "C08/D9: unmounted sentinel preserves treehouse WAL"
assert_present "$REPO/.git/fm-slot-leases/$lid_th.json" "C08/D9: treehouse WAL file preserved while sentinel unmounted"
assert_present "$UNREC_DIR" "C08/D9: unrecorded fallback directory preserved"

# Remount sentinel -> expired dead-owner treehouse lease reaps cleanly while foreign-agent holder stays preserved!
mkdir -p "$FAKE_TH_POOL/.treehouse"
reap_mnt=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_mnt" "\"$lid_th\"" "C08: remounted treehouse lease reaps cleanly"
assert_contains "$reap_mnt" "foreign-agent" "C08: unmatched foreign treehouse holder preserved"
assert_contains "$reap_mnt" "unknown_provenance_preserved" "C08: unknown provenance reported"
assert_present "$UNREC_DIR" "C08: unrecorded fallback directory still untouched"

# 4) Interrupted Treehouse release at release_stage="branch_delete" followed by unmounted sentinel MUST preserve WAL & branch!
j_th_stg=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --json)
assert_equals "0" "$?" "C08: treehouse lease for interrupted branch_delete stage test succeeds"
lid_th_stg=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_th_stg")
br_th_stg=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_th_stg")
FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="releasing_post_remove" \
  FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_th_stg" >/dev/null 2>&1
assert_equals "99" "$?" "C08: simulated crash at treehouse releasing_post_remove exited 99"
rmdir "$FAKE_TH_POOL/.treehouse"
reap_stg_off=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_stg_off" "sentinel_unmounted_preserved" "C08/D9: unmounted sentinel preserves interrupted branch_delete Treehouse WAL"
assert_present "$REPO/.git/fm-slot-leases/$lid_th_stg.json" "C08/D9: interrupted branch_delete WAL preserved while sentinel unmounted"
git -C "$REPO" show-ref --verify --quiet "refs/heads/$br_th_stg"
assert_equals "0" "$?" "C08/D9: branch preserved while Treehouse sentinel is unmounted at branch_delete stage"
mkdir -p "$FAKE_TH_POOL/.treehouse"
reap_stg_on=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_stg_on" "\"$lid_th_stg\"" "C08: remounted interrupted branch_delete Treehouse WAL completes cleanly"
assert_absent "$REPO/.git/fm-slot-leases/$lid_th_stg.json" "C08: interrupted branch_delete WAL unlinked after remount"

# 5) Nonzero treehouse get AFTER creating partial side effects reconciles/preserves WAL custody instead of blindly erasing WAL!
FAKE_TH_PARTIAL="$TMP_ROOT/fake-th-partial"
cat > "$FAKE_TH_PARTIAL" <<EOF
#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
args = sys.argv[1:]
st_file = Path("$TH_STATE_JSON")
if "--help" in args:
    print("--json --if-lease-holder --if-lease-id --if-clean")
    sys.exit(0)
if args[0] == "status":
    if os.environ.get("FAKE_STATUS_FAIL") == "1":
        sys.exit(2)
    print(st_file.read_text())
    sys.exit(0)
if args[0] == "get":
    holder = args[args.index("--lease-holder") + 1]
    br = args[args.index("-b") + 1]
    base = args[args.index("--base") + 1]
    slot = Path("$FAKE_TH_POOL") / ("partial-" + br.split("-")[-1])
    subprocess.run(["git", "worktree", "add", "-q", "-b", br, str(slot), base], check=True)
    if os.environ.get("FAKE_DIRTY_PARTIAL") == "1":
        (slot / "dirty.txt").write_text("unclean partial side effect\n")
    rows = json.loads(st_file.read_text())
    rows.append({"path": str(slot), "lease_holder": holder, "lease_id": "th-part"})
    st_file.write_text(json.dumps(rows))
    sys.stderr.write("simulated partial failure after side effects\n")
    sys.exit(1)
if args[0] == "return":
    slot = os.path.realpath(args[1])
    subprocess.run(["git", "worktree", "remove", slot], check=True)
    rows = [r for r in json.loads(st_file.read_text()) if os.path.realpath(r["path"]) != slot]
    st_file.write_text(json.dumps(rows))
    sys.exit(0)
EOF
chmod 0755 "$FAKE_TH_PARTIAL"

# 5a) Dirty partial side effect + nonzero get -> WAL MUST remain on disk (never erased) so custody is preserved!
before_wals=$(find "$REPO/.git/fm-slot-leases" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
FAKE_DIRTY_PARTIAL=1 FM_TREEHOUSE_BIN="$FAKE_TH_PARTIAL" FM_POOL_ROOT="$FAKE_TH_POOL" \
  bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" >/dev/null 2>&1
assert_equals "1" "$?" "C08/D9: nonzero treehouse get with dirty partial side effect exits 1"
after_wals=$(find "$REPO/.git/fm-slot-leases" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
assert_not_equals "$before_wals" "$after_wals" "C08/D9: WAL custody preserved on disk when nonzero get left dirty partial slot"
dirty_wal=$(find "$REPO/.git/fm-slot-leases" -maxdepth 1 -name '*.json' | head -n 1)
dirty_holder=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["holder"])' "$dirty_wal")
dirty_slot=$(python3 -c 'import json,sys; rows=json.load(open(sys.argv[1])); print([r["path"] for r in rows if r["lease_holder"]==sys.argv[2]][0])' "$TH_STATE_JSON" "$dirty_holder")
rm -f "$dirty_slot/dirty.txt"
reap_part=$(FM_TREEHOUSE_BIN="$FAKE_TH_PARTIAL" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_equals "0" "$?" "C08: reap on cleaned partial slot exits 0"
assert_contains "$reap_part" "${dirty_holder#fm-slot-}" "C08: reap output records retired partial lease id"
assert_absent "$dirty_wal" "C08: once partial slot is clean, reap retires slot, branch, and WAL safely"

# 5b) Clean partial side effect + nonzero get -> reconciled immediately without stranding slot or branch!
FM_TREEHOUSE_BIN="$FAKE_TH_PARTIAL" FM_POOL_ROOT="$FAKE_TH_POOL" \
  bash "$LEASE_CLI" lease --repo "$REPO" --branch "repair/clean-partial-test" --owner-pid "$DEAD_PID" >/dev/null 2>&1
assert_equals "1" "$?" "C08: nonzero treehouse get with clean partial side effect exits 1"
git -C "$REPO" show-ref --verify --quiet "refs/heads/repair/clean-partial-test"
assert_not_equals "0" "$?" "C08: clean partial branch retired automatically on failed get"

# 5c) Pre-existing independently owned merged branch MUST NOT be deleted when fallback/treehouse acquisition fails!
git -C "$REPO" branch "feature/preexisting-merged" HEAD
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" \
  bash "$LEASE_CLI" lease --repo "$REPO" --branch "feature/preexisting-merged" --owner-pid "$DEAD_PID" >/dev/null 2>&1
assert_equals "1" "$?" "C08: fallback lease with pre-existing branch fails acquisition"
git -C "$REPO" show-ref --verify --quiet "refs/heads/feature/preexisting-merged"
assert_equals "0" "$?" "C08: pre-existing merged branch preserved intact after failed acquisition"

# 6) F3: Reassigned still-locked fallback slot AND branch reassignment between release stages preserve custody & WAL!
j_fb_sw=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl -10 --json)
assert_equals "0" "$?" "F3: fallback lease for switched-branch test succeeds"
lid_fb_sw=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_fb_sw")
slot_fb_sw=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["slot_path"])' "$j_fb_sw")
br_fb_sw=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_fb_sw")
git -C "$slot_fb_sw" checkout -q -b "repair/switched-while-locked" HEAD
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_fb_sw" >/dev/null 2>&1
assert_equals "1" "$?" "F3: release refuses switched still-locked fallback slot"
assert_present "$slot_fb_sw" "F3: switched still-locked fallback slot worktree preserved"
assert_present "$REPO/.git/fm-slot-leases/$lid_fb_sw.json" "F3: WAL preserved when locked fallback slot switched branches"
git -C "$slot_fb_sw" checkout -q "$br_fb_sw"
git -C "$REPO" branch -d "repair/switched-while-locked" >/dev/null 2>&1
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_fb_sw" >/dev/null 2>&1
assert_equals "0" "$?" "F3: release succeeds once original branch ownership restored"

# F3b: Branch reassignment between worktree_remove and branch_delete preserves reassigned branch & WAL!
j_fb_mid=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl -10 --json)
lid_fb_mid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_fb_mid")
br_fb_mid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_fb_mid")
FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="releasing_post_remove" \
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_fb_mid" >/dev/null 2>&1
assert_equals "99" "$?" "F3b: crash at releasing_post_remove exited 99"
printf 'reassigned-merged\n' >> "$REPO/README.md"
git -C "$REPO" add README.md
git -C "$REPO" commit -q -m "advance main for merged reassignment"
git -C "$REPO" push -q origin main
NEW_MAIN_SHA=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" branch -f "$br_fb_mid" "$NEW_MAIN_SHA"
reap_mid=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_mid" "branch_reassigned_sha_mismatch" "F3b: branch reassigned to new merged tip between stages is refused"
assert_present "$REPO/.git/fm-slot-leases/$lid_fb_mid.json" "F3b: WAL preserved when branch reassigned between release stages"
git -C "$REPO" show-ref --verify --quiet "refs/heads/$br_fb_mid"
assert_equals "0" "$?" "F3b: reassigned branch preserved on disk"
rm -f "$REPO/.git/fm-slot-leases/$lid_fb_mid.json"

# 7) F4: Unavailable/malformed status (empty stdout & dict missing worktrees/slots) preserves creating WAL, and conditional return mismatch is refused!
git -C "$REPO" branch "repair/creating-interrupted" HEAD
cat > "$REPO/.git/fm-slot-leases/creating-test.json" <<EOF
{"schema":"fm-slot-lease.v1","lease_id":"creating-test","status":"creating","pool_kind":"treehouse","pool_root":"$FAKE_TH_POOL","sentinel":"$FAKE_TH_POOL/.treehouse","slot_path":"","treehouse_lease_id":"","holder":"fm-slot-creating-test","branch":"repair/creating-interrupted","branch_owned":true,"base_ref":"origin/main","base_sha":"$NEW_MAIN_SHA","owner_pid":$DEAD_PID,"tmux_pane":"","created_at":"2026-12-12T00:00:00Z","created_epoch":1,"ttl":1}
EOF
reap_empty_out=$(FAKE_STATUS_MODE=empty_stdout FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_empty_out" "treehouse_status_empty_stdout" "F4: empty treehouse status stdout rejected"
assert_present "$REPO/.git/fm-slot-leases/creating-test.json" "F4: creating WAL preserved on empty status stdout"
git -C "$REPO" show-ref --verify --quiet "refs/heads/repair/creating-interrupted"
assert_equals "0" "$?" "F4: creating branch preserved on empty status stdout"

reap_baddict=$(FAKE_STATUS_MODE=bad_dict FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_baddict" "treehouse_status_bad_shape" "F4: dict lacking worktrees/slots rejected"
assert_present "$REPO/.git/fm-slot-leases/creating-test.json" "F4: creating WAL preserved on malformed status dict"

printf '[]\n' > "$TH_STATE_JSON"
reap_norm_empty=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_contains "$reap_norm_empty" "\"creating-test\"" "F4: genuine empty JSON array [] retires unallocated creating WAL"
assert_absent "$REPO/.git/fm-slot-leases/creating-test.json" "F4: creating WAL unlinked on genuine [] status"
git -C "$REPO" show-ref --verify --quiet "refs/heads/repair/creating-interrupted"
assert_not_equals "0" "$?" "F4: unallocated creating branch retired on genuine [] status"

# F4b: Concurrent lease_id change at consumer boundary causes conditional treehouse return refusal!
j_th_cond=$(FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --owner-pid "$DEAD_PID" --ttl -10 --json)
lid_th_cond=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_th_cond")
slot_th_cond=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["slot_path"])' "$j_th_cond")
python3 - "$TH_STATE_JSON" <<'PY'
import json, sys
p = sys.argv[1]
rows = json.load(open(p))
rows[0]["lease_id"] = "th-mutated-concurrently"
open(p, "w").write(json.dumps(rows))
PY
FM_TREEHOUSE_BIN="$FAKE_TH_OK" FM_POOL_ROOT="$FAKE_TH_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_th_cond" >/dev/null 2>&1
assert_equals "1" "$?" "F4b: conditional treehouse return refuses mutated lease_id"
assert_present "$slot_th_cond" "F4b: slot preserved when conditional --if-lease-id check fails"
assert_present "$REPO/.git/fm-slot-leases/$lid_th_cond.json" "F4b: WAL preserved when conditional return fails"
git -C "$REPO" worktree remove -f "$slot_th_cond"
rm -f "$REPO/.git/fm-slot-leases/$lid_th_cond.json"

# 8) E2: Real installed treehouse binary end-to-end interoperability (lease, status, conditional holder refusal, release, and interrupted creating recovery)!
REAL_TH_BIN=$(command -v treehouse || true)
assert_not_equals "" "$REAL_TH_BIN" "E2: real treehouse binary installed on host"
REAL_TH_POOL="$TMP_ROOT/real-treehouse-pool"
mkdir -p "$REAL_TH_POOL/.treehouse"
j_rth=$(FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --base origin/main --slug "real-e2e" --owner-pid "$DEAD_PID" --ttl -10 --json)
assert_equals "0" "$?" "E2: real treehouse get --lease succeeds ($j_rth)"
lid_rth=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_rth")
slot_rth=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["slot_path"])' "$j_rth")
br_rth=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_rth")
st_rth=$(FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" status --repo "$REPO" --json)
assert_contains "$st_rth" "\"$lid_rth\"" "E2: fm-slot-lease status lists real treehouse lease"

# Concurrent real treehouse holder change -> release refuses and preserves custody!
"$REAL_TH_BIN" return "$slot_rth" --root "$REAL_TH_POOL" --if-clean >/dev/null 2>&1
"$REAL_TH_BIN" lease --path "$slot_rth" --root "$REAL_TH_POOL" --lease-holder "concurrent-real-operator" >/dev/null 2>&1
assert_equals "0" "$?" "E2: real treehouse lease --path reassigns slot to concurrent-real-operator"
FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_rth" >/dev/null 2>&1
assert_equals "1" "$?" "E2: release against real treehouse refuses slot reassigned to concurrent-real-operator"
assert_present "$REPO/.git/fm-slot-leases/$lid_rth.json" "E2: WAL preserved when real treehouse slot reassigned"
"$REAL_TH_BIN" return "$slot_rth" --root "$REAL_TH_POOL" --force >/dev/null 2>&1
rm -f "$REPO/.git/fm-slot-leases/$lid_rth.json"
git -C "$REPO" branch -d "$br_rth" >/dev/null 2>&1 || true

# Real treehouse clean lease + conditional release + interrupted creating_post_add reaper recovery!
j_rth2=$(FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --base origin/main --slug "real-rel" --json)
assert_equals "0" "$?" "E2: second real treehouse lease succeeds"
lid_rth2=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_rth2")
br_rth2=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["branch"])' "$j_rth2")
FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_rth2"
assert_equals "0" "$?" "E2: conditional release against real treehouse succeeds"
assert_absent "$REPO/.git/fm-slot-leases/$lid_rth2.json" "E2: WAL unlinked after real treehouse release"
git -C "$REPO" show-ref --verify --quiet "refs/heads/$br_rth2"
assert_not_equals "0" "$?" "E2: owned branch retired after real treehouse release"

FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="creating_post_add" \
  FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --base origin/main --owner-pid "$DEAD_PID" --ttl -10 >/dev/null 2>&1
assert_equals "99" "$?" "E2: simulated crash at real treehouse creating_post_add exited 99"
reap_rth=$(FM_TREEHOUSE_BIN="$REAL_TH_BIN" FM_POOL_ROOT="$REAL_TH_POOL" FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" reap --repo "$REPO" --json)
assert_equals "0" "$?" "E2: reaper recovers interrupted real treehouse creating WAL ($reap_rth)"
rem_wals=$(find "$REPO/.git/fm-slot-leases" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
assert_equals "0" "$rem_wals" "E2: zero lingering WALs after real treehouse interrupted-creation reap"

pass "fm-slot-lease"
