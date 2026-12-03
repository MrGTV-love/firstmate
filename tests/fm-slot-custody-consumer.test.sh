#!/usr/bin/env bash
# Contract tests for Firstmate's C09b consumer wiring to Vernant's
# `python3 -m scripts.git_management.slot_custody --json` across
# bin/fm_copy_custody.py, bin/fm-slot-provision-lib.sh,
# bin/fm-slot-manifest-retire.py, bin/fm-teardown-nested-lib.sh, and
# bin/fm-copy-sweep.sh, plus fail-closed refusals on older checkouts and
# Python hashlib non-Vernant ignored-byte preservation.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-slot-custody-consumer)
trap 'fm_test_cleanup' EXIT

GITID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')

# Write a realistic scripts/git_management/slot_custody.py test double implementing
# provision, status, retire, and release --json backed by a JSON state file.
install_slot_custody_stub() { # <project-dir>
  local proj=$1
  mkdir -p "$proj/scripts/git_management"
  : >"$proj/scripts/__init__.py"
  : >"$proj/scripts/git_management/__init__.py"
  cat >"$proj/scripts/git_management/slot_custody.py" <<'PY'
import argparse
import hashlib
import json
import os
import sys
from pathlib import Path


def state_file(repo_root: str) -> Path:
    return Path(repo_root) / ".slot-custody-stub-state.json"


def load_state(repo_root: str) -> dict:
    sf = state_file(repo_root)
    if sf.is_file():
        return json.loads(sf.read_text(encoding="utf-8"))
    return {"calls": [], "slots": {}, "behavior": {}}


def save_state(repo_root: str, st: dict) -> None:
    state_file(repo_root).write_text(json.dumps(st, indent=2) + "\n", encoding="utf-8")


def hash16(path: str) -> str:
    return hashlib.sha256(os.path.realpath(path).encode("utf-8")).hexdigest()[:16]


def main(argv=None) -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_prov = sub.add_parser("provision")
    p_prov.add_argument("--slot", required=True)
    p_prov.add_argument("--repo-root", required=True)
    p_prov.add_argument("--branch", required=True)
    p_prov.add_argument("--owner-id", required=True)
    p_prov.add_argument("--base-ref", default="refs/remotes/origin/main")
    if os.environ.get("FM_STUB_ALLOW_RECONCILED") == "1":
        p_prov.add_argument("--base-source")
        p_prov.add_argument("--source-declaration-sha256")
        p_prov.add_argument("--source-evidence-sha256")
    p_prov.add_argument("--owned-path", action="append", default=[])
    p_prov.add_argument("--supersedes")
    p_prov.add_argument("--task-id")
    p_prov.add_argument("--json", action="store_true")

    p_stat = sub.add_parser("status")
    p_stat.add_argument("--slot")
    p_stat.add_argument("--worktree")
    p_stat.add_argument("--repo-root", required=True)
    p_stat.add_argument("--archive")
    p_stat.add_argument("--json", action="store_true")

    p_ret = sub.add_parser("retire")
    p_ret.add_argument("--slot", required=True)
    p_ret.add_argument("--repo-root", required=True)
    p_ret.add_argument("--owner-id", required=True)
    p_ret.add_argument("--owner-branch", required=True)
    p_ret.add_argument("--proof-file", required=True)
    p_ret.add_argument("--json", action="store_true")

    p_rel = sub.add_parser("release")
    p_rel.add_argument("--worktree", required=True)
    p_rel.add_argument("--repo-root", required=True)
    p_rel.add_argument("--archive")
    p_rel.add_argument("--proof-file")
    p_rel.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    st = load_state(args.repo_root)
    st["calls"].append({"cmd": args.cmd, "argv": sys.argv[1:]})
    beh = st.get("behavior", {})

    if args.cmd == "provision":
        if beh.get("provision_refuse"):
            save_state(args.repo_root, st)
            print(json.dumps({"status": "refused", "reason": beh["provision_refuse"], "detail": "stub refused"}))
            return 1
        key = os.path.realpath(args.slot)
        norm_base_ref = "origin/main" if args.base_ref == "refs/remotes/origin/main" else args.base_ref
        manifest = {
            "schema_version": "1.0.0",
            "lifecycle_state": "worktree_active",
            "repo_root": os.path.realpath(args.repo_root),
            "worktree_path": key,
            "branch": args.branch,
            "base_ref": norm_base_ref,
            "base_sha": beh.get("base_sha"),
            "owner_id": beh.get("override_owner_id", args.owner_id),
            "owned_paths": list(args.owned_path),
            "created_at_iso": "2026-12-01T00:00:00Z",
        }
        if getattr(args, "base_source", None) and not beh.get("omit_base_source"):
            manifest["base_source"] = args.base_source
            if getattr(args, "source_declaration_sha256", None):
                manifest["source_declaration_sha256"] = args.source_declaration_sha256
            if getattr(args, "source_evidence_sha256", None):
                manifest["source_evidence_sha256"] = args.source_evidence_sha256
        st["slots"][key] = {"manifest_state": "active", "active_manifest": manifest}
        save_state(args.repo_root, st)
        print(json.dumps({
            "status": beh.get("provision_status", "provisioned"),
            "reason": None,
            "detail": "",
            "manifest": manifest,
            "retired_stale_manifest": False,
            "supersedence_marker_path": None,
            "carry": None,
        }))
        return 0

    if args.cmd == "status":
        target = os.path.realpath(args.slot or args.worktree or args.repo_root)
        slot_rec = st["slots"].get(target, {"manifest_state": "absent", "active_manifest": None})
        mstate = beh.get("status_manifest_state", slot_rec.get("manifest_state", "absent"))
        archive_proof = None
        if args.archive:
            archive_proof = {
                "archive_path": args.archive,
                "payload_sha256": beh.get("payload_sha256", "a" * 64),
                "entry_count": 1,
                "verified_live_match": bool(beh.get("archive_verified", True)),
                "reused_existing": True,
                "unrecoverable_entries": list(beh.get("unrecoverable_entries", [])),
            }
        save_state(args.repo_root, st)
        print(json.dumps({
            "target_path": target,
            "repo_root": os.path.realpath(args.repo_root),
            "slot_id_hash16": hash16(target),
            "manifest_state": mstate,
            "active_manifest": slot_rec.get("active_manifest") if mstate == "active" else None,
            "retired_receipt_path": slot_rec.get("retired_receipt_path"),
            "creation_lock": beh.get("creation_lock", {
                "locked": False, "reason": None, "launcher_pid": None, "is_governed_creation_lock": False,
            }),
            "preservable_ignored_paths": list(beh.get("preservable_ignored_paths", [])),
            "payload_sha256": beh.get("payload_sha256"),
            "cwd_occupancy": beh.get("cwd_occupancy", "clear"),
            "occupant_pids": list(beh.get("occupant_pids", [])),
            "archive_proof": archive_proof,
        }))
        return 0

    if args.cmd == "retire":
        key = os.path.realpath(args.slot)
        if beh.get("retire_refuse"):
            save_state(args.repo_root, st)
            print(json.dumps({"status": "refused", "reason": beh["retire_refuse"], "detail": "stub refused"}))
            return 1
        if not beh.get("retire_leave_active"):
            st["slots"][key] = {"manifest_state": "retired", "active_manifest": None, "retired_receipt_path": "/tmp/retired.json"}
        save_state(args.repo_root, st)
        print(json.dumps({"status": beh.get("retire_status", "retired"), "reason": None, "detail": "", "receipt_path": "/tmp/retired.json"}))
        return 0

    if args.cmd == "release":
        mode = beh.get("release_mode", "released")
        save_state(args.repo_root, st)
        if mode in ("released", "already_absent"):
            if beh.get("really_remove") and os.path.exists(args.worktree):
                import subprocess
                subprocess.run(["git", "-C", args.repo_root, "worktree", "unlock", args.worktree], check=False, capture_output=True)
                subprocess.run(["git", "-C", args.repo_root, "worktree", "remove", args.worktree], check=False, capture_output=True)
            print(json.dumps({"status": mode, "reason": None, "detail": "", "archive_path": args.archive, "lock_restored": False}))
            return 0
        if mode == "retained":
            print(json.dumps({
                "status": "refused",
                "reason": "cleanup_ignored_payload_archived_tree_retained",
                "detail": "retained",
                "archive_path": beh.get("retained_archive", "/tmp/retained.tar"),
                "lock_restored": True,
            }))
            return 1
        print(json.dumps({"status": "refused", "reason": mode, "detail": "release refused", "archive_path": None, "lock_restored": True}))
        return 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
PY
}

set_stub_behavior() { # <project-dir> <json-dict>
  python3 -I - "$1" "$2" <<'PY'
import json, sys
from pathlib import Path
sf = Path(sys.argv[1]) / ".slot-custody-stub-state.json"
st = json.loads(sf.read_text(encoding="utf-8")) if sf.is_file() else {"calls": [], "slots": {}, "behavior": {}}
st["behavior"] = json.loads(sys.argv[2])
sf.write_text(json.dumps(st, indent=2) + "\n", encoding="utf-8")
PY
}

# Build primary clone $C_PROJ (with scripts/git_management/slot_custody.py on main)
# and an older slot worktree $C_SLOT with NO scripts/ directory at all.
make_custody_repo() { # <name>
  local name=$1
  C_DIR="$TMP_ROOT/$name"
  C_PROJ="$C_DIR/project"
  C_SLOT="$C_DIR/slot"
  C_HOME="$C_DIR/home"
  C_STATE="$C_HOME/state"
  C_DATA="$C_HOME/data"
  mkdir -p "$C_STATE" "$C_DATA"
  git init --quiet -b main "$C_PROJ"
  mkdir -p "$C_PROJ/src"
  printf 'hello\n' >"$C_PROJ/src/a.txt"
  git -C "$C_PROJ" add -A
  git -C "$C_PROJ" "${GITID[@]}" commit -qm initial
  C_OLD_SHA=$(git -C "$C_PROJ" rev-parse HEAD)
  install_slot_custody_stub "$C_PROJ"
  git -C "$C_PROJ" add -A
  git -C "$C_PROJ" "${GITID[@]}" commit -qm 'add slot_custody'
  git clone --quiet --bare "$C_PROJ" "$C_DIR/origin.git"
  git -C "$C_PROJ" remote add origin "file://$C_DIR/origin.git"
  git -C "$C_PROJ" fetch --quiet origin
  # Create slot at the older commit (no scripts/ directory in $C_SLOT!)
  git -C "$C_PROJ" worktree add --quiet -b fm/t1 "$C_SLOT" "$C_OLD_SHA"
  [ ! -e "$C_SLOT/scripts" ] || fail "fixture vacuous: slot has scripts/"
}

test_fm_copy_custody_provision_and_adopt_via_slot_custody_json() {
  local out rc token
  make_custody_repo cc-prov-adopt
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\"}"

  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/prov-report.json" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "provision-slot via slot_custody failed (rc=$rc): $out"
  token=$(printf '%s' "$out" | tail -n 1 | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["manifest_path"])')
  case "$token" in slot_custody:*) ;; *) fail "expected slot_custody:<hash16> manifest token, got: $token" ;; esac

  # Adopt using the slot_custody:<hash16> token (slot itself has no scripts/)
  cat >"$C_STATE/t1.meta" <<META
worktree=$C_SLOT
project=$C_PROJ
branch=fm/t1
kind=ship
slot_manifest=$token
slot_base_sha=$C_OLD_SHA
slot_owned_path=src
META
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" adopt-check \
    --home "$C_HOME" --state-dir "$C_STATE" --project "$C_PROJ" --worktree "$C_SLOT" \
    --task t1 --branch fm/t1 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "adopt-check via slot_custody failed (rc=$rc): $out"

  # Disagreement fails closed
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\", \"status_manifest_state\": \"disagreed\"}"
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" adopt-check \
    --home "$C_HOME" --state-dir "$C_STATE" --project "$C_PROJ" --worktree "$C_SLOT" \
    --task t1 --branch fm/t1 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "disagreed manifest was adopted: $out"
  assert_contains "$out" manifest_records_disagree "disagreed adopt-check did not name manifest_records_disagree"

  # Refused provision propagates fail-closed
  set_stub_behavior "$C_PROJ" '{"provision_refuse": "active_owner_conflict"}'
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/prov-refuse.json" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "refused slot_custody provision succeeded: $out"
  assert_contains "$out" active_owner_conflict "refusal reason not propagated"

  # Mismatched owner attestation fails closed
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\", \"override_owner_id\": \"wrong-owner\"}"
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/prov-bad.json" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "mismatched owner_id attestation was accepted: $out"
  assert_contains "$out" owner_id "mismatch did not name owner_id"

  pass "fm_copy_custody: provision-slot and adopt-check wire to slot_custody --json from primary clone and fail closed on disagreement/refusal/mismatch"
}

test_fm_slot_provision_lib_shell_consumer_and_missing_refusal() {
  local out rc
  make_custody_repo shell-prov
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\"}"

  out=$(bash -euo pipefail -c '
    ROOT=$1 PROJ=$2 SLOT=$3 DIR=$4 STATE=$5 BASE=$6
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    fm_task_copy_other_record() { return 1; }
    fm_task_copy_enclosing_pool_slot() { return 1; }
    fm_treehouse_pool_slot() { return 1; }
    fm_meta_get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }
    fm_slot_required "$PROJ" "$SLOT"
    fm_slot_provision fm_slot_run_local "$PROJ" "$SLOT" t1 fm/t1 "$DIR/rep.json" "" "" src
    [ "$FM_SLOT_PROVISIONED" = 1 ]
    case "$FM_SLOT_MANIFEST" in slot_custody:*) ;; *) echo "bad manifest: $FM_SLOT_MANIFEST" >&2; exit 1 ;; esac
    printf "worktree=%s\nproject=%s\nbranch=fm/t1\nkind=ship\nslot_manifest=%s\nslot_base_sha=%s\nslot_owned_path=src\n" \
      "$SLOT" "$PROJ" "$FM_SLOT_MANIFEST" "$BASE" >"$STATE/t1.meta"
    fm_slot_adopt_check "$PROJ" "$SLOT" t1 fm/t1 "$STATE/t1.meta" "$STATE"
    [ "$FM_SLOT_ADOPTED" = 1 ]
    # Same-owner foresee succeeds; different-owner foresee refuses manifest_exists
    fm_slot_foresee_refusals "$PROJ" "$SLOT" t1 fm/t1 "$STATE/t1.meta" src
    if fm_slot_foresee_refusals "$PROJ" "$SLOT" t2 fm/t2 "$STATE/t1.meta" src 2>"$DIR/foresee.err"; then
      echo "conflicting foresee passed" >&2; exit 1
    fi
    grep -q "manifest_exists" "$DIR/foresee.err"
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" "$C_STATE" "$C_OLD_SHA" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-slot-provision-lib.sh slot_custody flow failed (rc=$rc): $out"

  # Older checkout lacking both slot_custody.py and provision_existing_slot.py fails closed naming missing module
  rm -f "$C_PROJ/scripts/git_management/slot_custody.py"
  out=$(bash -u -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    fm_slot_provision fm_slot_run_local "$2" "$3" t1 fm/t1 "$4/missing.json" "" "" src
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "missing slot_custody.py did not fail closed: $out"
  assert_contains "$out" "scripts/git_management/slot_custody.py" "missing-module refusal did not name slot_custody.py"

  pass "fm-slot-provision-lib.sh: provisions/adopts/foresees via slot_custody --json and fails closed when module is absent"
}

test_fm_slot_manifest_retire_via_slot_custody_and_refusals() {
  local out rc proof="$TMP_ROOT/proof.json"
  make_custody_repo retire-test
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\"}"

  # Provision first so slot has an active manifest in the stub
  PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/prov.json" --owned-path src --json >/dev/null 2>&1 || fail "setup provision failed"

  printf '{"pr_url":"https://github.com/o/r/pull/1","merged_pr_head_sha":"%s","merge_commit_sha":"%s"}\n' \
    "$C_OLD_SHA" "$C_OLD_SHA" >"$proof"

  # Post-retire still-active must fail closed
  set_stub_behavior "$C_PROJ" '{"retire_leave_active": true}'
  out=$(python3 -I "$ROOT/bin/fm-slot-manifest-retire.py" --project "$C_PROJ" --firstmate-state "$C_STATE" \
    --slot "$C_SLOT" --owner-id t1 --owner-branch fm/t1 --apply --proof-file "$proof" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "retire leaving manifest active was accepted: $out"
  assert_contains "$out" "manifest_state is active" "post-retire active check did not fire"

  # Disagreed status fails closed under --apply
  set_stub_behavior "$C_PROJ" '{"status_manifest_state": "disagreed"}'
  out=$(python3 -I "$ROOT/bin/fm-slot-manifest-retire.py" --project "$C_PROJ" --firstmate-state "$C_STATE" \
    --slot "$C_SLOT" --owner-id t1 --owner-branch fm/t1 --apply --proof-file "$proof" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "disagreed manifest passed retire --apply: $out"
  assert_contains "$out" "disagreed" "disagreed state not reported"

  # Clean retirement succeeds and re-run is idempotent
  set_stub_behavior "$C_PROJ" '{}'
  out=$(python3 -I "$ROOT/bin/fm-slot-manifest-retire.py" --project "$C_PROJ" --firstmate-state "$C_STATE" \
    --slot "$C_SLOT" --owner-id t1 --owner-branch fm/t1 --apply --proof-file "$proof" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "clean slot_custody retirement failed (rc=$rc): $out"
  out=$(python3 -I "$ROOT/bin/fm-slot-manifest-retire.py" --project "$C_PROJ" --firstmate-state "$C_STATE" \
    --slot "$C_SLOT" --owner-id t1 --owner-branch fm/t1 --apply --proof-file "$proof" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "idempotent re-retire failed (rc=$rc): $out"

  # Fleet sweep mode fails closed when slot_custody.py is missing
  rm -f "$C_PROJ/scripts/git_management/slot_custody.py"
  out=$(python3 -I "$ROOT/bin/fm-slot-manifest-retire.py" --project "$C_PROJ" --firstmate-state "$C_STATE" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fleet sweep without slot_custody.py did not fail closed: $out"
  assert_contains "$out" "slot_custody.py" "missing slot_custody.py not named"

  pass "fm-slot-manifest-retire.py: retires via slot_custody --json, enforces post-retire verification, and fails closed on missing module/disagreement"
}

test_fm_copy_custody_closeout_plan_and_release_via_slot_custody() {
  local out rc
  make_custody_repo closeout-cc

  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I - "$ROOT/bin" "$C_PROJ" "$C_SLOT" <<'PY' 2>&1
import json, sys
from pathlib import Path

bin_dir, proj_s, slot_s = sys.argv[1:4]
sys.path.insert(0, bin_dir)
import fm_copy_custody as cc

proj, slot = Path(proj_s), Path(slot_s)
adapter = cc.VernantGovernanceAdapter()
sf = proj / ".slot-custody-stub-state.json"

def set_beh(b):
    st = json.loads(sf.read_text(encoding="utf-8")) if sf.is_file() else {"calls": [], "slots": {}, "behavior": {}}
    st["behavior"] = b
    sf.write_text(json.dumps(st), encoding="utf-8")

# 1. Clear plan -> eligible
set_beh({"cwd_occupancy": "clear", "preservable_ignored_paths": []})
pl = adapter.plan_closeout(proj, slot, 30)
assert pl.eligible and pl.verdict == "allowed" and not pl.retains_tree, pl

# 2. Preservable ignored without archive_proof -> retains_tree
set_beh({"cwd_occupancy": "clear", "preservable_ignored_paths": ["notes.local"]})
pl = adapter.plan_closeout(proj, slot, 30)
assert not pl.eligible and pl.verdict == "allowed" and pl.retains_tree, pl

# 3. Occupied CWD -> refused
set_beh({"cwd_occupancy": "occupied", "occupant_pids": [99999]})
pl = adapter.plan_closeout(proj, slot, 30)
assert not pl.eligible and pl.verdict == "refused", pl

# 4. Foreign lock -> refused
set_beh({"cwd_occupancy": "clear", "creation_lock": {"locked": True, "reason": "manual", "launcher_pid": None, "is_governed_creation_lock": False}})
pl = adapter.plan_closeout(proj, slot, 30)
assert not pl.eligible and pl.verdict == "refused", pl

# 5. execute_closeout released / already_absent / retained / refused
set_beh({"release_mode": "released"})
co = adapter.execute_closeout(proj, slot)
assert co.released and co.verdict == "released" and co.exit_code == 0, co

set_beh({"release_mode": "already_absent"})
co = adapter.execute_closeout(proj, slot)
assert co.released and co.exit_code == 0, co

set_beh({"release_mode": "retained", "retained_archive": "/tmp/fake.tar"})
co = adapter.execute_closeout(proj, slot)
assert not co.released and co.retained and co.exit_code == 3, co

set_beh({"release_mode": "verification_window_expired"})
co = adapter.execute_closeout(proj, slot)
assert not co.released and not co.retained and co.verdict == "refused", co
PY
  ); rc=$?
  [ "$rc" -eq 0 ] || fail "VernantGovernanceAdapter slot_custody closeout checks failed: $out"

  pass "fm_copy_custody: plan_closeout and execute_closeout route cleanly through slot_custody status/release --json"
}

test_fm_teardown_nested_lib_slot_custody_and_non_vernant_hashlib() {
  local out rc
  make_custody_repo nested-lib
  local arch="$C_DIR/retained-payload.tar"
  printf 'fake tar payload\n' >"$arch"
  printf 'secret ignored bytes\n' >"$C_SLOT/local.env"
  printf 'local.env\n' >"$C_SLOT/.gitignore"
  set_stub_behavior "$C_PROJ" "{\"cwd_occupancy\":\"clear\",\"preservable_ignored_paths\":[\"local.env\"],\"payload_sha256\":\"$(printf 'b%.0s' {1..64})\",\"release_mode\":\"retained\",\"retained_archive\":\"$arch\",\"archive_verified\":true}"

  out=$(bash -euo pipefail -c '
    ROOT=$1 PROJ=$2 SLOT=$3 ARCH=$4 DIR=$5 DATA=$6
    ID=t1
    . "$ROOT/bin/fm-refuse-lib.sh"
    . "$ROOT/bin/fm-teardown-nested-lib.sh"
    fm_task_copy_canonical_dir() { CDPATH="" cd -- "$1" 2>/dev/null && pwd -P; }

    # Vernant slot_custody plan, retained payload, release -> exit 3, and archive live verification
    teardown_closeout_available "$SLOT"
    teardown_run_closeout "$SLOT" "$SLOT" plan
    teardown_closeout_plan_verdict_allows "$TEARDOWN_CLOSEOUT_STDOUT"
    teardown_closeout_plan_verdict_retains_tree "$TEARDOWN_CLOSEOUT_STDOUT"
    pl=$(teardown_retained_payload "$SLOT")
    [ "${#pl}" -eq 64 ]
    rrc=0
    teardown_run_closeout "$SLOT" "$SLOT" execute || rrc=$?
    [ "$rrc" -eq 3 ]
    teardown_closeout_kept
    teardown_retained_saved "$SLOT" "$TEARDOWN_CLOSEOUT_STDOUT"
    [ -n "$TEARDOWN_PRESERVE_DIR" ] && [ -f "$TEARDOWN_PRESERVE_DIR/files/local.env" ]

    # Non-Vernant Python hashlib helpers (sums, holds, digest) with special names and symlink escape
    nv_copy="$DIR/nv-copy" nv_pres="$DIR/nv-pres"
    mkdir -p "$nv_copy/sub" "$nv_pres/files/sub" "$nv_pres/meta"
    printf "alpha\n" >"$nv_copy/sub/a b.txt"
    printf "beta\n" >"$nv_copy/sub/back\\slash.txt"
    ln -s "a b.txt" "$nv_copy/sub/link"
    cp -RPp "$nv_copy/sub/a b.txt" "$nv_pres/files/sub/a b.txt"
    cp -RPp "$nv_copy/sub/back\\slash.txt" "$nv_pres/files/sub/back\\slash.txt"
    cp -RPp "$nv_copy/sub/link" "$nv_pres/files/sub/link"

    printf "%s\0%s\0" "$nv_pres/files/sub/a b.txt" "$nv_pres/files/sub/back\\slash.txt" >"$DIR/abs.list"
    : >"$nv_pres/meta/SHA256SUMS"
    teardown_sums_write "$nv_pres/files" "$DIR/abs.list" "$nv_pres/meta/SHA256SUMS"
    grep -q "sub/a b.txt" "$nv_pres/meta/SHA256SUMS"
    grep -q "^\\\\[0-9a-f]\\{64\\}  sub/back\\\\\\\\slash.txt$" "$nv_pres/meta/SHA256SUMS"

    printf "./sub/a b.txt\0./sub/back\\slash.txt\0./sub/link\0" >"$DIR/rel.list"
    teardown_own_preserve_holds "$nv_copy" "$nv_pres" "$DIR/rel.list"
    d1=$(teardown_hash_py digest "$nv_copy" <"$DIR/rel.list")
    d2=$(teardown_hash_py digest "$nv_pres/files" <"$DIR/rel.list")
    [ "$d1" = "$d2" ] && [ "${#d1}" -eq 64 ]

    # Mutating 1 byte must fail holds with exit 1
    printf "mutated\n" >"$nv_copy/sub/a b.txt"
    hrc=0
    teardown_own_preserve_holds "$nv_copy" "$nv_pres" "$DIR/rel.list" || hrc=$?
    [ "$hrc" -eq 1 ]
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$arch" "$C_DIR" "$C_DATA" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-teardown-nested-lib.sh checks failed (rc=$rc): $out"

  # Archive unverified -> teardown_retained_saved fails closed
  set_stub_behavior "$C_PROJ" "{\"cwd_occupancy\":\"clear\",\"preservable_ignored_paths\":[\"local.env\"],\"release_mode\":\"retained\",\"retained_archive\":\"$arch\",\"archive_verified\":false}"
  out=$(bash -u -c '
    ROOT=$1 PROJ=$2 SLOT=$3 ARCH=$4 DATA=$5
    ID=t1
    . "$ROOT/bin/fm-refuse-lib.sh"
    . "$ROOT/bin/fm-teardown-nested-lib.sh"
    fm_task_copy_canonical_dir() { CDPATH="" cd -- "$1" 2>/dev/null && pwd -P; }
    teardown_retained_saved "$SLOT" "{\"status\":\"refused\",\"reason\":\"cleanup_ignored_payload_archived_tree_retained\",\"archive_path\":\"$ARCH\"}"
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$arch" "$C_DATA" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "unverified archive passed teardown_retained_saved: $out"
  assert_contains "$out" "did not verify live archive match" "unverified archive refusal missing"

  pass "fm-teardown-nested-lib.sh: delegates Vernant status/release/archive-verify to slot_custody and preserves non-Vernant bytes via Python hashlib"
}

test_fm_copy_sweep_verdict_and_release_via_slot_custody() {
  local out rc proj nested
  C_DIR="$TMP_ROOT/sweep-custody"
  C_HOME="$C_DIR/home"
  proj="$C_HOME/projects/vernant"
  mkdir -p "$C_HOME/state" "$C_HOME/data" "$C_HOME/config" "$C_HOME/projects" "$C_DIR/th"
  git init --quiet -b main "$proj"
  printf 'x\n' >"$proj/README.md"
  install_slot_custody_stub "$proj"
  git -C "$proj" add -A
  git -C "$proj" "${GITID[@]}" commit -qm initial
  git clone --quiet --bare "$proj" "$C_DIR/origin.git"
  git -C "$proj" remote add origin "file://$C_DIR/origin.git"
  git -C "$proj" fetch --quiet origin
  nested="$proj/.claude/worktrees/landed-nested"
  mkdir -p "$(dirname "$nested")"
  git -C "$proj" worktree add --quiet -b fm/landed "$nested" origin/main
  git -C "$proj" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$nested"
  set_stub_behavior "$proj" '{"cwd_occupancy": "clear", "preservable_ignored_paths": [], "release_mode": "released", "really_remove": true}'

  out=$(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    FM_HOME="$C_HOME" FM_COPY_SWEEP_TREEHOUSE_ROOT="$C_DIR/th" FM_COPY_SWEEP_NO_SIZE=1 \
    bash "$ROOT/bin/fm-copy-sweep.sh" --apply 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-copy-sweep.sh --apply via slot_custody failed (rc=$rc): $out"
  [ ! -e "$nested" ] || fail "fm-copy-sweep.sh --apply did not release nested copy via slot_custody: $out"
  assert_contains "$(cat "$proj/.slot-custody-stub-state.json")" '"cmd": "status"' "fm-copy-sweep.sh did not call slot_custody status"
  assert_contains "$(cat "$proj/.slot-custody-stub-state.json")" '"cmd": "release"' "fm-copy-sweep.sh did not call slot_custody release"

  pass "fm-copy-sweep.sh: end-to-end --apply plans and releases a creation-locked nested copy via slot_custody --json"
}

test_reconciled_successor_forwarding_and_fail_closed() {
  local out rc decl ev rs_ref="refs/heads/rs-base"
  decl=$(printf 'd%.0s' {1..64})
  ev=$(printf 'e%.0s' {1..64})
  make_custody_repo reconciled-fwd
  git -C "$C_PROJ" update-ref "$rs_ref" "$C_OLD_SHA"
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\"}"

  # 1. Without reconciled-successor flag support in slot_custody.py, both consumers pass the flags and fail closed.
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/rs-refuse.json" --source-ref "$rs_ref" --base-sha "$C_OLD_SHA" \
    --source-kind reconciled-successor --source-declaration-sha256 "$decl" \
    --source-evidence-sha256 "$ev" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm_copy_custody admitted reconciled-successor against unsupported slot_custody: $out"
  assert_contains "$out" "--base-source" "unsupported slot_custody refusal did not come from forwarded --base-source flag"

  out=$(bash -u -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    FM_SLOT_SOURCE_KIND=reconciled-successor
    FM_SLOT_SOURCE_DECLARATION_SHA256=$6
    FM_SLOT_SOURCE_EVIDENCE_SHA256=$7
    fm_slot_provision fm_slot_run_local "$2" "$3" t1 fm/t1 "$4/rs-sh-refuse.json" "$5" "$8" src
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" "$rs_ref" "$decl" "$ev" "$C_OLD_SHA" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-slot-provision-lib.sh admitted reconciled-successor against unsupported slot_custody: $out"
  assert_contains "$out" "--base-source" "shell consumer refusal did not come from forwarded --base-source flag"

  # 2. When slot_custody.py accepts and attests the reconciled-successor flags, both consumers succeed.
  out=$(FM_STUB_ALLOW_RECONCILED=1 PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/rs-ok.json" --source-ref "$rs_ref" --base-sha "$C_OLD_SHA" \
    --source-kind reconciled-successor --source-declaration-sha256 "$decl" \
    --source-evidence-sha256 "$ev" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm_copy_custody reconciled-successor failed against capable slot_custody (rc=$rc): $out"
  assert_contains "$(cat "$C_PROJ/.slot-custody-stub-state.json")" '"--base-source"' "fm_copy_custody did not forward --base-source"
  assert_contains "$(cat "$C_PROJ/.slot-custody-stub-state.json")" "\"$decl\"" "fm_copy_custody did not forward declaration sha"
  assert_contains "$(cat "$C_PROJ/.slot-custody-stub-state.json")" "\"$ev\"" "fm_copy_custody did not forward evidence sha"

  out=$(FM_STUB_ALLOW_RECONCILED=1 bash -euo pipefail -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    FM_SLOT_SOURCE_KIND=reconciled-successor
    FM_SLOT_SOURCE_DECLARATION_SHA256=$6
    FM_SLOT_SOURCE_EVIDENCE_SHA256=$7
    fm_slot_provision fm_slot_run_local "$2" "$3" t1 fm/t1 "$4/rs-sh-ok.json" "$5" "$8" src
    [ "$FM_SLOT_PROVISIONED" = 1 ]
    case "$FM_SLOT_MANIFEST" in slot_custody:*) ;; *) echo "bad manifest: $FM_SLOT_MANIFEST" >&2; exit 1 ;; esac
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" "$rs_ref" "$decl" "$ev" "$C_OLD_SHA" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-slot-provision-lib.sh reconciled-successor failed against capable slot_custody (rc=$rc): $out"

  # 3. If slot_custody accepts the flags but fails to attest base_source, both consumers fail closed.
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$C_OLD_SHA\", \"omit_base_source\": true}"
  out=$(FM_STUB_ALLOW_RECONCILED=1 PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/rs-omit.json" --source-ref "$rs_ref" --base-sha "$C_OLD_SHA" \
    --source-kind reconciled-successor --source-declaration-sha256 "$decl" \
    --source-evidence-sha256 "$ev" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm_copy_custody admitted unattested reconciled-successor: $out"
  assert_contains "$out" "base_source" "unattested reconciled-successor refusal did not name base_source"

  out=$(FM_STUB_ALLOW_RECONCILED=1 bash -u -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    FM_SLOT_SOURCE_KIND=reconciled-successor
    FM_SLOT_SOURCE_DECLARATION_SHA256=$6
    FM_SLOT_SOURCE_EVIDENCE_SHA256=$7
    fm_slot_provision fm_slot_run_local "$2" "$3" t1 fm/t1 "$4/rs-sh-omit.json" "$5" "$8" src
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" "$rs_ref" "$decl" "$ev" "$C_OLD_SHA" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm-slot-provision-lib.sh admitted unattested reconciled-successor: $out"
  assert_contains "$out" "base_source" "shell consumer unattested refusal did not name base_source"

  pass "reconciled-successor: both fm_copy_custody.py and fm-slot-provision-lib.sh forward flags, attest fields, and fail closed when unsupported or unattested"
}

test_rerecord_slot_with_slot_custody_token() {
  local out rc token m0 m1 msha sh_msha fakebin real_ps
  make_custody_repo rr-token
  m0=$C_OLD_SHA
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$m0\"}"

  # Provision task t1 via slot_custody -> records slot_custody:<hash16> token
  out=$(PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/prov.json" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "setup provision failed (rc=$rc): $out"
  token=$(printf '%s' "$out" | tail -n 1 | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["manifest_path"])')
  case "$token" in slot_custody:*) ;; *) fail "expected slot_custody token, got: $token" ;; esac

  # Advance origin/main to m1, merge into slot, add an out-of-scope file, then renew slot_custody manifest
  mkdir -p "$C_PROJ/extra"
  printf 'm1\n' >"$C_PROJ/extra/base.txt"
  git -C "$C_PROJ" add -A
  git -C "$C_PROJ" "${GITID[@]}" commit -qm 'advance main'
  m1=$(git -C "$C_PROJ" rev-parse HEAD)
  git -C "$C_PROJ" push --quiet origin HEAD:main
  git -C "$C_SLOT" update-ref refs/remotes/origin/main "$m1"
  git -C "$C_SLOT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$C_SLOT" "${GITID[@]}" merge --quiet --no-edit refs/remotes/origin/main
  printf 'new work\n' >"$C_SLOT/extra/base.txt"
  git -C "$C_SLOT" add -A
  git -C "$C_SLOT" "${GITID[@]}" commit -qm 'branch work in extra/base.txt'

  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$m1\"}"
  PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/renew.json" --owned-path src --owned-path extra/base.txt --json >/dev/null 2>&1 \
    || fail "setup renewal provision failed"

  # Write task meta with prior m0/src and the slot_custody:<hash16> token; set up owner lock + dead tmux stub
  cat >"$C_STATE/t1.meta" <<META
worktree=$C_SLOT
project=$C_PROJ
branch=fm/t1
kind=ship
harness=claude
backend=tmux
window=fmses:fm-t1
slot_manifest=$token
slot_base_sha=$m0
slot_owned_path=src
META
  mkdir -p "$C_DATA/t1"
  fakebin="$C_DIR/fakebin"
  mkdir -p "$fakebin"
  real_ps=$(command -v ps)
  printf '%s\n' "$$" >"$C_STATE/.lock"
  cat >"$fakebin/ps" <<PS
#!/usr/bin/env bash
case "\$*" in
  "-o comm= -p $$"|"-o args= -p $$") printf 'omp\n'; exit 0 ;;
esac
exec "$real_ps" "\$@"
PS
  cat >"$fakebin/tmux" <<'TMUX'
#!/usr/bin/env bash
echo "no server running on /tmp/tmux-test" >&2
exit 1
TMUX
  chmod +x "$fakebin/ps" "$fakebin/tmux"

  # 1. fm-control.sh rerecord-slot --check succeeds with slot_custody:<hash16> token and emits canonical manifest_sha256
  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot --check 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-control.sh rerecord-slot --check failed on slot_custody token (rc=$rc): $out"
  assert_contains "$out" "base=$m0 -> $m1" "rerecord --check did not report forward base move"
  assert_contains "$out" "added_scope=extra/base.txt rule=b" "rerecord --check did not report added scope"
  assert_contains "$out" "write_would=pass" "rerecord --check did not report write_would=pass"
  msha=$(printf '%s\n' "$out" | sed -n 's/^manifest_sha256=//p' | head -n 1)
  [ "${#msha}" -eq 64 ] || fail "rerecord --check did not emit 64-hex manifest_sha256: $out"

  # 2. Shell sibling helpers agree on canonical manifest_sha256 and pass Proof 4 / verdict / binding / inputs_unchanged
  sh_msha=$(bash -euo pipefail -c '
    ROOT=$1 PROJ=$2 SLOT=$3 TOKEN=$4 M0=$5 MSHA=$6 META=$7
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    fm_task_copy_default_branch() { echo main; }
    fm_slot_rerecord_prove_records "$PROJ" "$SLOT" "$TOKEN"
    got=$(fm_slot_rerecord_manifest_sha "$PROJ" "$SLOT" "$TOKEN")
    [ "$got" = "$MSHA" ] || { echo "sha mismatch: $got != $MSHA" >&2; exit 1; }
    fm_slot_rerecord_binding_ok "$TOKEN" "$MSHA" "$PROJ" "$SLOT"
    verdict=$(fm_slot_rerecord_verdict "$TOKEN" "$SLOT" "$PROJ" t1 fm/t1 "$M0" src)
    [ "$(printf "%s\n" "$verdict" | sed -n 1p)" = "ok" ] || { echo "verdict failed: $verdict" >&2; exit 1; }
    head_sha=$(git -C "$SLOT" rev-parse HEAD)
    meta_sha=$(fm_slot_rerecord_sha "$META")
    fm_slot_rerecord_inputs_unchanged "$META" "$meta_sha" "$TOKEN" "$MSHA" "$SLOT" "$head_sha" "$PROJ"
    printf "%s\n" "$got"
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$token" "$m0" "$msha" "$C_STATE/t1.meta" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "shell rerecord sibling helpers failed on slot_custody token (rc=$rc): $sh_msha"
  [ "$sh_msha" = "$msha" ] || fail "shell manifest_sha256 ($sh_msha) differed from Python ($msha)"

  # 3. Wrong --manifest-sha fails closed with manifest_sha_mismatch
  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot \
      --manifest-sha "$(printf '0%.0s' {1..64})" --note 'bad digest' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "wrong --manifest-sha unexpectedly succeeded: $out"
  assert_contains "$out" "manifest_sha_mismatch" "wrong digest did not refuse manifest_sha_mismatch"

  # 4. Write run with bound --manifest-sha succeeds, preserves slot_manifest token, and subsequent --check is noop
  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot \
      --manifest-sha "$msha" --note 'approved token renewal' 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-control.sh rerecord-slot write failed on slot_custody token (rc=$rc): $out"
  assert_contains "$out" "rerecord-slot t1: base $m0 -> $m1" "rerecord write summary missing"
  assert_contains "$(cat "$C_STATE/t1.meta")" "slot_manifest=$token" "rerecord dropped slot_custody token"
  assert_contains "$(cat "$C_STATE/t1.meta")" "slot_base_sha=$m1" "rerecord did not update slot_base_sha"
  assert_contains "$(cat "$C_STATE/t1.meta")" "slot_owned_path=extra/base.txt" "rerecord did not add slot_owned_path"

  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot --check 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "post-write rerecord --check failed (rc=$rc): $out"
  assert_contains "$out" "already recorded" "post-write rerecord --check was not noop"

  # 5. Disagreed dual-store state and mismatched token hash both fail closed
  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$m1\", \"status_manifest_state\": \"disagreed\"}"
  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot --check 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "disagreed token rerecord unexpectedly succeeded: $out"
  assert_contains "$out" "manifest_records_disagree" "disagreed token did not report manifest_records_disagree"

  set_stub_behavior "$C_PROJ" "{\"base_sha\": \"$m1\"}"
  sed "s|^slot_manifest=.*|slot_manifest=slot_custody:0000000000000000|" "$C_STATE/t1.meta" >"$C_STATE/t1.meta.tmp"
  mv "$C_STATE/t1.meta.tmp" "$C_STATE/t1.meta"
  out=$(unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    PATH="$fakebin:$PATH" FM_HOME="$C_HOME" bash "$ROOT/bin/fm-control.sh" t1 rerecord-slot --check 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "shadowed token rerecord unexpectedly succeeded: $out"
  assert_contains "$out" "manifest_shadowed" "mismatched token did not report manifest_shadowed"

  pass "rerecord-slot: consumes slot_custody:<hash16> tokens end-to-end across fm-control.sh, fm_copy_custody.py, and fm-slot-provision-lib.sh"
}

test_invalid_vernant_python_override_fails_closed() {
  local out rc nonexec
  make_custody_repo bad-py-override
  nonexec="$C_DIR/non-exec-python"
  printf '#!/bin/sh\nexit 0\n' >"$nonexec"
  chmod 0644 "$nonexec"

  # 1. fm_slot_run_local via fm_slot_provision fails closed on non-executable FM_TEARDOWN_VERNANT_PYTHON (no PATH fallback)
  out=$(FM_TEARDOWN_VERNANT_PYTHON="$nonexec" bash -u -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    fm_task_copy_isolated() { return 0; }
    fm_slot_provision fm_slot_run_local "$2" "$3" t1 fm/t1 "$4/bad-py.json" "" "" src
  ' _ "$ROOT" "$C_PROJ" "$C_SLOT" "$C_DIR" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm_slot_run_local silently fell back to PATH python3 on invalid FM_TEARDOWN_VERNANT_PYTHON: $out"
  [ ! -e "$C_PROJ/.slot-custody-stub-state.json" ] || fail "slot_custody stub ran despite invalid FM_TEARDOWN_VERNANT_PYTHON"

  # 2. fm_copy_custody.py provision-slot fails closed with interpreter-unavailable on invalid FM_TEARDOWN_VERNANT_PYTHON
  out=$(FM_TEARDOWN_VERNANT_PYTHON="$nonexec" PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/bin/fm_copy_custody.py" provision-slot \
    --project "$C_PROJ" --worktree "$C_SLOT" --task t1 --branch fm/t1 \
    --report-path "$C_DIR/bad-py-cc.json" --owned-path src --json 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "fm_copy_custody.py silently succeeded on invalid FM_TEARDOWN_VERNANT_PYTHON: $out"
  assert_contains "$out" "no agent or ship transition admitted" "fm_copy_custody.py did not emit structured refusal"
  [ ! -e "$C_PROJ/.slot-custody-stub-state.json" ] || fail "slot_custody stub ran via fm_copy_custody.py despite invalid override"

  # 3. FM_SLOT_PROBE_PY holders mode reports U (unknown/refuse) on non-executable FM_TEARDOWN_VERNANT_PYTHON
  out=$(FM_TEARDOWN_VERNANT_PYTHON="$nonexec" bash -euo pipefail -c '
    . "$1/bin/fm-slot-provision-lib.sh"
    real=$(CDPATH="" cd -- "$2" && pwd -P)
    common=$(git -C "$2" rev-parse --path-format=absolute --git-common-dir)
    python3 -I -c "$FM_SLOT_PROBE_PY" holders "$2" "$real" "$$" "$common" 1 "" "" "" "$3"
  ' _ "$ROOT" "$C_SLOT" "$C_PROJ" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "FM_SLOT_PROBE_PY holders exited unexpectedly (rc=$rc): $out"
  case "$out" in
    U$'\t'*) ;;
    *) fail "FM_SLOT_PROBE_PY did not fail closed (U) on invalid FM_TEARDOWN_VERNANT_PYTHON: $out" ;;
  esac
  [ ! -e "$C_PROJ/.slot-custody-stub-state.json" ] || fail "slot_custody stub ran via FM_SLOT_PROBE_PY despite invalid override"

  pass "FM_TEARDOWN_VERNANT_PYTHON: invalid override fails closed across fm_slot_run_local, fm_copy_custody.py, and FM_SLOT_PROBE_PY"
}

test_fm_copy_sweep_primary_driver_lookup_and_bridge_deadline_cap() {
  local out rc pool_slot nested elapsed start_s end_s fake_py real_py sleep_pid_file bpid
  make_custody_repo sweep-primary-and-bridge
  # Pool slot sits on $C_OLD_SHA (lacking scripts/git_management/slot_custody.py and closeout_pr.py),
  # while its primary clone ($C_PROJ) has scripts/git_management/slot_custody.py.
  pool_slot="$C_DIR/th/pool1/1/repo"
  mkdir -p "$C_DIR/th/pool1/1" "$C_HOME/projects" "$C_HOME/config"
  git -C "$C_PROJ" worktree add -q --detach "$pool_slot" "$C_OLD_SHA"
  printf '{"worktrees":[{"name":"1","path":"%s","leased":false}]}\n' "$(CDPATH='' cd -- "$pool_slot" && pwd -P)" >"$C_DIR/th/pool1/treehouse-state.json"
  [ ! -f "$pool_slot/scripts/git_management/slot_custody.py" ] || fail "fixture error: old pool slot unexpectedly has slot_custody.py"
  [ -f "$C_PROJ/scripts/git_management/slot_custody.py" ] || fail "fixture error: primary missing slot_custody.py"
  nested="$pool_slot/.claude/worktrees/n-old"
  mkdir -p "$(dirname "$nested")"
  git -C "$C_PROJ" worktree add -q -b fm/old-nested "$nested" origin/main
  git -C "$C_PROJ" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$nested"
  set_stub_behavior "$C_PROJ" '{"cwd_occupancy": "clear", "preservable_ignored_paths": [], "release_mode": "released", "really_remove": true}'

  # 1. End-to-end --apply classifies and releases the creation-locked nested copy using primary's slot_custody.py.
  out=$(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    FM_HOME="$C_HOME" FM_COPY_SWEEP_TREEHOUSE_ROOT="$C_DIR/th" FM_COPY_SWEEP_NO_SIZE=1 \
    bash "$ROOT/bin/fm-copy-sweep.sh" --apply 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "fm-copy-sweep.sh --apply failed to use primary slot_custody.py for older pool slot (rc=$rc): $out"
  [ ! -e "$nested" ] || fail "fm-copy-sweep.sh --apply did not release nested copy via primary slot_custody.py: $out"
  assert_contains "$(cat "$C_PROJ/.slot-custody-stub-state.json")" '"cmd": "release"' "fm-copy-sweep.sh did not invoke primary slot_custody release"

  # 2. End-to-end check with FM_CHECK_TIMEOUT=14 (SCAN_DEADLINE=now+9) caps unready bridge wait at <=4s and kills child.
  # The bridge starts only with >5s left, so the 9s deadline leaves setup ~3s of slack on a loaded host.
  rm -f "$C_HOME/state/copy-sweep.record"
  fake_py="$C_DIR/fakebin-bridge"
  sleep_pid_file="$C_DIR/unready-bridge.pid"
  real_py=$(python3 -c 'import sys; print(sys.executable)')
  mkdir -p "$fake_py"
  cat >"$fake_py/python3" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = bridge ]; then
    echo \$\$ >"$sleep_pid_file"
    exec sleep 60
  fi
done
exec "$real_py" "\$@"
SH
  chmod +x "$fake_py/python3"
  start_s=$(date +%s)
  out=$(env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    PATH="$fake_py:$PATH" FM_HOME="$C_HOME" FM_COPY_SWEEP_TREEHOUSE_ROOT="$C_DIR/th" \
    FM_COPY_SWEEP_NO_SIZE=1 FM_CHECK_TIMEOUT=14 \
    bash "$ROOT/bin/fm-copy-sweep.sh" check 2>&1); rc=$?
  end_s=$(date +%s)
  elapsed=$((end_s - start_s))
  [ "$rc" -eq 0 ] || fail "fm-copy-sweep.sh check with unready bridge failed (rc=$rc): $out"
  [ -s "$sleep_pid_file" ] || fail "bridge startup was not exercised"
  [ "$elapsed" -lt 12 ] || fail "fm-copy-sweep.sh check waited ${elapsed}s instead of capping bridge startup before SCAN_DEADLINE - 5s"
  bpid=$(cat "$sleep_pid_file")
  ! kill -0 "$bpid" 2>/dev/null || fail "unready bridge child $bpid survived sweep_bridge_start cleanup"
  pass "fm-copy-sweep.sh: resolves primary slot_custody.py from older pool slots and bounds unready bridge startup to deadline reserve"
}

CASES=(
  test_fm_copy_custody_provision_and_adopt_via_slot_custody_json
  test_fm_slot_provision_lib_shell_consumer_and_missing_refusal
  test_fm_slot_manifest_retire_via_slot_custody_and_refusals
  test_fm_copy_custody_closeout_plan_and_release_via_slot_custody
  test_fm_teardown_nested_lib_slot_custody_and_non_vernant_hashlib
  test_fm_copy_sweep_verdict_and_release_via_slot_custody
  test_reconciled_successor_forwarding_and_fail_closed
  test_rerecord_slot_with_slot_custody_token
  test_invalid_vernant_python_override_fails_closed
  test_fm_copy_sweep_primary_driver_lookup_and_bridge_deadline_cap
)

fm_test_run_cases "${CASES[@]}" -- "$@"
echo "# all fm-slot-custody-consumer tests passed"
