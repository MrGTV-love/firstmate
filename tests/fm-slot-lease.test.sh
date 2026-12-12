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

# --- C07: Continuous fcntl.flock serialization proof ---
j_flk=$(FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" lease --repo "$REPO" --json)
lid_flk=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["lease_id"])' "$j_flk")
PAUSE_MARK="$TMP_ROOT/holding-flock.mark"
FM_TEST_SEAM=1 FM_SLOT_LEASE_TEST_CRASH_AT="pause_during_release_ms:1200" FM_SLOT_LEASE_TEST_PAUSE_MARKER="$PAUSE_MARK" \
  FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" release --repo "$REPO" --lease-id "$lid_flk" >/dev/null &
BG_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$PAUSE_MARK" ] && break; sleep 0.05; done
t0=$(python3 -c 'import time; print(time.monotonic())')
FM_SLOT_FORCE_FALLBACK=1 FM_SLOT_FALLBACK_POOL="$FB_POOL" bash "$LEASE_CLI" status --repo "$REPO" >/dev/null
t1=$(python3 -c 'import time; print(time.monotonic())')
wait "$BG_PID"
waited_ok=$(python3 -c "import sys; print('1' if (float('$t1') - float('$t0')) >= 0.4 else '0')")
assert_equals "1" "$waited_ok" "C07: concurrent status waited on continuous fcntl.flock(LOCK_EX)"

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
    print(st_file.read_text())
    sys.exit(0)
if args[0] == "get":
    holder = args[args.index("--lease-holder") + 1]
    br = args[args.index("-b") + 1]
    base = args[args.index("--base") + 1]
    slot = Path("$FAKE_TH_POOL") / ("slot-" + br.split("-")[-1])
    subprocess.run(["git", "worktree", "add", "-q", "-b", br, str(slot), base], check=True)
    rows = json.loads(st_file.read_text())
    rows.append({"path": str(slot), "lease_holder": holder, "lease_id": "th-" + br.split("-")[-1]})
    st_file.write_text(json.dumps(rows))
    print(json.dumps({"path": str(slot), "lease_id": "th-" + br.split("-")[-1]}))
    sys.exit(0)
if args[0] == "return":
    slot = os.path.realpath(args[1])
    subprocess.run(["git", "worktree", "remove", slot], check=True)
    rows = [r for r in json.loads(st_file.read_text()) if os.path.realpath(r["path"]) != slot]
    st_file.write_text(json.dumps(rows))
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

pass "fm-slot-lease"
