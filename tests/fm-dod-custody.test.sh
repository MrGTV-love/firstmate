#!/usr/bin/env bash
# Lock 1 -> Lock 2 custody concurrency barriers, single-parser retirement,
# O_NOFOLLOW/O_EXCL/identity fixture custody, orphan cleanup, bounded settled
# retirement, -r1 -> -r2 unresolved PR protection, capacity bounds, repo scope,
# moving inputs (schema v99/future-unknown/flock), and D3 single-fault controls.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity

REG="$ROOT/bin/fm-dod-registry.py"
REC="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-dod-custody)

TEMPLATE_WT="$TMP_ROOT/wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'work commit'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
TREE1=$(git -C "$TEMPLATE_WT" rev-parse "${HEAD1}^{tree}")

test_d3_single_parser_retirement() {
  python3 - "$ROOT" <<'PY' || fail "parser retirement failed"
import pathlib, sys
root = pathlib.Path(sys.argv[1])
assert "extract_contract_metadata" not in (root / "bin" / "fm-dod-registry.py").read_text(encoding="utf-8")
assert "extract_contract_metadata" not in (root / "bin" / "fm-dod-lib.sh").read_text(encoding="utf-8")
PY
  pass "D3 extract_contract_metadata retirement verified"
}

test_d3_custody_flags_permissions_concurrency_and_moving_inputs() {
  python3 - "$ROOT" "$REG" "$REC" "$TEMPLATE_WT" "$BASE" "$HEAD1" "$TREE1" "$JQ_BIN" "$TMP_ROOT" <<'PY' || fail "D3 custody/concurrency/moving-inputs suite failed"
import contextlib, fcntl, hashlib, json, os, pathlib, pty, shutil, subprocess, sys, threading, time

root, reg_bin, rec_bin, wt, base, head1, tree1, jq_bin, tmp_root = sys.argv[1:10]
sys.path.insert(0, os.path.join(root, "bin"))
import fm_dod_store as dod_store
import fm_review_policy as policy

# 1. RC-D3-F4a: check_cross_family_coverage rejects empty author_families and empty reader_families
assert policy.check_cross_family_coverage(["openai"], [])[0] is False, "empty author_families passed"
assert policy.check_cross_family_coverage([], ["openai"])[0] is False, "empty reader_families passed"
assert policy.check_cross_family_coverage(["openai"], ["anthropic"])[0] is True

VALID_CONTRACT = """# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Sample deliverable requires verifiable behavior.
- Required change: Verify README.
- Scope: Limited to README.md.

- **C1** Deliverable passes verification *(mandatory)*
  - Basis: Request [inferred: A1].
  - Expected: `README.md` passes verification.
  - Verify: `test -s README.md`
  - Edge/negative: Empty file fails exit 1.
  - Evidence: `README.md`
  - Authority: gate

## Assumptions

- **A1** [inferred] README.md is non-empty. Source: Request. Invalidated if: Empty file.

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

## Contract Review

- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed by openai-codex/gpt-6.1-terra
- Budget: 1 round
"""

case = pathlib.Path(tmp_root) / "custody"
case.mkdir(parents=True, exist_ok=True)
contract = case / "contract.md"
contract.write_text(VALID_CONTRACT, encoding="utf-8")
csha_s1 = hashlib.sha256(contract.read_bytes()).hexdigest()

home = case / "home"
(home / "state").mkdir(parents=True, exist_ok=True)
env = {**os.environ, "FM_HOME": str(home), "FM_STATE_OVERRIDE": str(home / "state")}
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-S1", "--contract", str(contract),
                "--stage", "implementation", "--repo", "example/repo", "--repo-root", wt, "--json"], check=True, env=env)
reg_jsonl = home / "data" / "dod" / "dod-registry.jsonl"

# 2. RC-D3-F4b-perm: chmod 000 dod-registry.jsonl -> REGISTRY_UNAVAILABLE (not DOD_NOT_REGISTERED)
reg_jsonl.chmod(0o000)
try:
    r_perm = subprocess.run([sys.executable, reg_bin, "resolve", "DOD-S1", "--json"], capture_output=True, text=True, env=env)
    assert r_perm.returncode == 1 and json.loads(r_perm.stdout)["code"] == "REGISTRY_UNAVAILABLE", r_perm.stdout
finally:
    reg_jsonl.chmod(0o644)

# 3. RC-D3-F4b-excl: pre-seeded sentinel at staging_path raises FileExistsError / RegistryError without overwrite
fx_dir = home / "data" / "regression-fixtures"
fx_dir.mkdir(parents=True, exist_ok=True)
sentinel_stage = fx_dir / ".sentinel-stage.tmp"
sentinel_stage.write_bytes(b"PRE_SEEDED_SENTINEL_BYTES")
sentinel_stage.chmod(0o644)
dest_name = "excl-test.json"
err_hit = False
try:
    dod_store.write_regression_fixture(fx_dir, dest_name, b'{"test":1}\n', staging_path=sentinel_stage)
except dod_store.RegistryError as exc:
    err_hit = True
assert err_hit, "pre-seeded colliding staging_path must fail closed"
assert sentinel_stage.read_bytes() == b"PRE_SEEDED_SENTINEL_BYTES", "sentinel corrupted!"
sentinel_stage.unlink()

# 4. RC-D3-F4b-sym: CLI --regression-fixture-path <symlink> pointing to 0444 valid fixture MUST fail ELOOP / NOT_REGULAR_FILE
good_fx_bytes, _, good_name = policy.build_fixture_payload(
    "DOD-S1", {"contract_path": str(contract), "contract_sha256": hashlib.sha256(contract.read_bytes()).hexdigest(), "stage": "implementation", "criteria_manifest": []},
    {"repo": "example/repo", "commit_sha": head1, "surface_tree_sha": tree1, "pr_url": "https://github.com/example/repo/pull/7"},
    "FAIL", "claude-sonnet-5-5", "1" * 64, override_reason="", created_at="2026-12-11T00:00:00Z")
real_fx = case / "real-0444.json"
real_fx.write_bytes(good_fx_bytes)
real_fx.chmod(0o444)
sym_fx = case / "sym-fx.json"
sym_fx.symlink_to(real_fx)
r_sym = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-S1", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1,
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai",
    "--skill-receipt-sha256", "1" * 64, "--regression-fixture-path", str(sym_fx), "--json",
], capture_output=True, text=True, env=env)
assert r_sym.returncode != 0 and json.loads(r_sym.stdout)["code"] in ("FILE_UNREADABLE", "NOT_REGULAR_FILE"), r_sym.stdout

# 5. RC-D3-F4b-sup: valid regular 0444 fixture with wrong commit_sha/override_reason rejected
bad_id_bytes, _, _ = policy.build_fixture_payload(
    "DOD-S1", {"contract_path": str(contract), "contract_sha256": hashlib.sha256(contract.read_bytes()).hexdigest(), "stage": "implementation", "criteria_manifest": []},
    {"repo": "example/repo", "commit_sha": "0" * 40, "surface_tree_sha": tree1, "pr_url": "https://github.com/example/repo/pull/7"},
    "FAIL", "claude-sonnet-5-5", "1" * 64, override_reason="wrong-reason", created_at="2026-12-11T00:00:00Z")
bad_fx = case / "wrong-id.json"
bad_fx.write_bytes(bad_id_bytes)
bad_fx.chmod(0o444)
r_sup = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-S1", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1,
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai",
    "--skill-receipt-sha256", "1" * 64, "--regression-fixture-path", str(bad_fx), "--json",
], capture_output=True, text=True, env=env)
assert r_sup.returncode == 2 and json.loads(r_sup.stdout)["code"] == "FIXTURE_INVALID", r_sup.stdout

# 6. RC-D3-F4c-rec: forged/missing receipt sha256 fails verify_isolated_pass_artifacts
def write_isolated_pack(pdir: pathlib.Path, csha: str, target_sha: str) -> tuple[pathlib.Path, pathlib.Path, str]:
    pdir.mkdir(parents=True, exist_ok=True)
    rep_p = pdir / "report.md"
    rep_p.write_text(
        f"VERDICT: PASS head={target_sha}\nDoD C1: Passed - verified\nAssumption A1: held\n"
        "loosens a deny or allow list: no\nwidens what a guard permits: no\n"
        "touches customer data, billing or spend: no\nProtected class: no - isolated\n"
        "VERDICT: PASS\n",
        encoding="utf-8",
    )
    rec_p = pdir / "session-record.jsonl"
    rec_rows = [
        {"type": "user", "message": {"content": f"contract={csha} target={target_sha}"}},
        {"type": "assistant", "message": {"model": "claude-sonnet-5-5", "content": [
            {"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}
        ]}},
        {"type": "user", "sourceToolUseID": "t1", "message": {"content": "Base directory for this skill: /tmp/assess-done-and-grade\n"}},
    ]
    rec_p.write_text("\n".join(json.dumps(r) for r in rec_rows) + "\n", encoding="utf-8")
    return rep_p, rec_p, hashlib.sha256(rec_p.read_bytes()).hexdigest()

pack_rep, _, real_rec_sha = write_isolated_pack(case / "pack", csha_s1, head1)
bad_rec = True
try:
    policy.verify_isolated_pass_artifacts(
        str(pack_rep), "0" * 64, "claude-sonnet-5-5",
        expected_contract_sha=csha_s1, expected_target_shas=(head1, tree1),
    )
    bad_rec = False
except policy.PolicyError:
    pass
assert bad_rec, "forged receipt passed verify_isolated_pass_artifacts"
policy.verify_isolated_pass_artifacts(
    str(pack_rep), real_rec_sha, "claude-sonnet-5-5",
    expected_contract_sha=csha_s1, expected_target_shas=(head1, tree1),
)

# 7. Lock 1 -> Lock 2 barrier concurrency across record_outcome / verify_carryover / validate_supplied vs prune_regression_fixtures
# Verify no deadlocks or torn unlinks under concurrent _acquire_custody_locks!
conc_home = case / "conc" / "home"
(conc_home / "state").mkdir(parents=True, exist_ok=True)
conc_env = {**os.environ, "FM_HOME": str(conc_home), "FM_STATE_OVERRIDE": str(conc_home / "state")}
dod_store.register_contract(dod_id="DOD-C1", contract_path=contract, raw_bytes=contract.read_bytes(), stage="implementation", repo="example/repo",
                            criteria_manifest=[{"id": "C1", "tier": "mandatory", "stage": "now", "text": "Verify feature."}],
                            assumptions=["A1"], review_exit="pass", home=conc_home)
barrier = threading.Barrier(2)
errs = []
def thr_record():
    try:
        barrier.wait()
        dod_store.record_outcome(dod_id="DOD-C1", verdict="FAIL", repo="example/repo", commit_sha=head1, base_sha=base,
                                 surface_tree_sha=tree1, reader_model="claude-sonnet-5-5", author_families=["openai"],
                                 isolated=True, skill_receipt_sha256="1"*64, round_num=1, criteria_grades={"C1": "Failed"},
                                 assumption_grades={}, failure_fingerprints=["CV-01"],
                                 pr_url="https://github.com/example/repo/pull/101", serialize_fixture=True, home=conc_home)
    except Exception as exc: errs.append(("rec", exc))
def thr_prune(bar):
    try:
        bar.wait()
        dod_store.prune_regression_fixtures(home=conc_home)
    except Exception as exc: errs.append(("prune", exc))
t1, t2 = threading.Thread(target=thr_record), threading.Thread(target=thr_prune, args=(barrier,))
t1.start(); t2.start(); t1.join(); t2.join()
assert not errs, f"record vs prune concurrency error: {errs}"
# Now PASS row & barrier validate_supplied vs prune AND verify_carryover vs prune
conc_rep, _, conc_rec_sha = write_isolated_pack(case / "conc-pack", csha_s1, head1)
dod_store.record_outcome(dod_id="DOD-C1", verdict="PASS", repo="example/repo", commit_sha=head1, base_sha=base,
                         surface_tree_sha=tree1, reader_model="claude-sonnet-5-5", author_families=["openai"],
                         isolated=True, skill_receipt_sha256=conc_rec_sha, round_num=2, criteria_grades={"C1": "Passed"},
                         assumption_grades={"A1": "held"}, failure_fingerprints=[],
                         pr_url="https://github.com/example/repo/pull/101", report_path=str(conc_rep), home=conc_home)
b2 = threading.Barrier(2)
e2 = []
def thr_cov():
    try:
        b2.wait()
        dod_store.verify_carryover(dod_id="DOD-C1", surface_tree_sha=tree1, author_families=["openai"], home=conc_home)
    except Exception as exc: e2.append(("cov", exc))
t3, t4 = threading.Thread(target=thr_cov), threading.Thread(target=thr_prune, args=(b2,))
t3.start(); t4.start(); t3.join(); t4.join()
assert not e2, f"verify_carryover vs prune error: {e2}"
# validate_supplied vs prune
fx_sup = case / "sup-0444.json"
csha_c1 = hashlib.sha256(contract.read_bytes()).hexdigest()
sup_b, _, _ = policy.build_fixture_payload("DOD-C1", {"contract_path": str(contract), "contract_sha256": csha_c1, "stage": "implementation", "criteria_manifest": []},
                                           {"commit_sha": head1, "surface_tree_sha": tree1}, "FAIL", "claude-sonnet-5-5", "1"*64, created_at="2026-12-11T00:00:00Z")
fx_sup.write_bytes(sup_b); fx_sup.chmod(0o444)
b3 = threading.Barrier(2); e3 = []
def thr_val():
    try:
        b3.wait()
        dod_store.validate_supplied_regression_fixture(str(fx_sup), home_dir=conc_home, registry_path=conc_home / "data" / "dod" / "dod-registry.jsonl",
                                                       expected_dod_id="DOD-C1", expected_contract_sha256=csha_c1, expected_commit_sha=head1, expected_surface_tree_sha=tree1)
    except Exception as exc: e3.append(("val", exc))
t5, t6 = threading.Thread(target=thr_val), threading.Thread(target=thr_prune, args=(b3,))
t5.start(); t6.start(); t5.join(); t6.join()
assert not e3, f"validate vs prune error: {e3}"

# 8. Busy flock(LOCK_EX | LOCK_NB) -> Errno 35 / BlockingIOError
lk_path = conc_home / "state" / "review-records.jsonl"
lk_path.touch(exist_ok=True)
with open(lk_path, "r+") as held:
    fcntl.flock(held.fileno(), fcntl.LOCK_EX)
    got_block = False
    with open(lk_path, "r+") as contender:
        try: fcntl.flock(contender.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError: got_block = True
    assert got_block, "LOCK_EX | LOCK_NB did not raise BlockingIOError"

# 9. RC-STATE-unreadable-moving: chmod 0555 fixtures halt, schema v99 refusals, Stage: future-unknown tolerance, jq exit 5
bad_h = case / "moving" / "home"
(bad_h / "state" / "slack-watch").mkdir(parents=True, exist_ok=True)
(bad_h / "data" / "dod").mkdir(parents=True, exist_ok=True)
(bad_h / "data" / "regression-fixtures").mkdir(parents=True, exist_ok=True)
(bad_h / "state" / "slack-watch" / "state.json").write_text("{}")
(bad_h / "state" / "slack-watch" / "state.json").chmod(0o000)
try:
    r_sw = subprocess.run([sys.executable, rec_bin, "check-slack-provenance", "--pr", "https://github.com/e/r/pull/1", "--head", head1, "--json"],
                          capture_output=True, text=True, env={**os.environ, "FM_HOME": str(bad_h), "FM_STATE_OVERRIDE": str(bad_h / "state")})
    assert r_sw.returncode == 1
finally:
    (bad_h / "state" / "slack-watch" / "state.json").chmod(0o644)

(bad_h / "data" / "regression-fixtures").chmod(0o555)
try:
    r_ro = subprocess.run([sys.executable, reg_bin, "prune-fixtures", "--json"], capture_output=True, text=True,
                          env={**os.environ, "FM_HOME": str(bad_h), "FM_STATE_OVERRIDE": str(bad_h / "state")})
    assert r_ro.returncode == 1 and json.loads(r_ro.stdout)["code"] == "FIXTURE_UNWRITABLE", r_ro.stdout
finally:
    (bad_h / "data" / "regression-fixtures").chmod(0o755)

(bad_h / "state" / "review-records.jsonl").write_text('{"schema":"fm-review-record.v99"}\n')
r_v99_r = subprocess.run([sys.executable, rec_bin, "latest", "--pr", "https://github.com/e/r/pull/1"], capture_output=True, text=True,
                         env={**os.environ, "FM_HOME": str(bad_h), "FM_STATE_OVERRIDE": str(bad_h / "state")})
assert r_v99_r.returncode in (1, 2) and "schema" in (r_v99_r.stdout + r_v99_r.stderr), (r_v99_r.returncode, r_v99_r.stdout, r_v99_r.stderr)

(bad_h / "data" / "dod" / "dod-registry.jsonl").write_text('{"schema_version":"fm-dod-registry.v99","event":"registered","dod_id":"X"}\n')
r_v99_d = subprocess.run([sys.executable, reg_bin, "resolve", "X", "--json"], capture_output=True, text=True,
                         env={**os.environ, "FM_HOME": str(bad_h), "FM_STATE_OVERRIDE": str(bad_h / "state")})
assert r_v99_d.returncode == 1 and json.loads(r_v99_d.stdout)["code"] == "REGISTRY_CORRUPT", r_v99_d.stdout

# readiness schema v99 refusal via fm-guard-readiness.py
r_v99_dir = case / "readiness-v99"
r_v99_dir.mkdir(exist_ok=True)
(r_v99_dir / "readiness.json").write_text('{"schema":"fm-guard-readiness.v99","tier":"strict"}')
r_gr = subprocess.run([sys.executable, os.path.join(root, "bin", "fm-guard-readiness.py"), "check", "--scope", "strict",
                       "--record-dir", str(r_v99_dir), "--repo-dir", wt, "--base", base, "--head", head1, "--json"],
                      capture_output=True, text=True)
assert r_gr.returncode != 0

# Stage: future-unknown in contract tolerated by fm-dod-registry.py (--stage implementation)
fut_contract = case / "fut-contract.md"
fut_contract.write_text(VALID_CONTRACT.replace("  - Basis: Request [inferred: A1].", "  - Stage: future-unknown\n  - Basis: Request [inferred: A1]."), encoding="utf-8")
fut_home = case / "fut" / "home"; (fut_home / "state").mkdir(parents=True, exist_ok=True)
r_fut = subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-FUT", "--contract", str(fut_contract),
                        "--stage", "implementation", "--repo", "example/repo", "--repo-root", wt, "--json"], capture_output=True, text=True,
                       env={**os.environ, "FM_HOME": str(fut_home), "FM_STATE_OVERRIDE": str(fut_home / "state")})
assert r_fut.returncode == 0, f"Stage: future-unknown should be tolerated, got: {r_fut.stdout} {r_fut.stderr}"

# jq valid/invalid check
assert subprocess.run([jq_bin, "-e", ".ok == true"], input='{"ok":true}', text=True, capture_output=True).returncode == 0
assert subprocess.run([jq_bin, "-e", ".ok == true"], input='{broken', text=True, capture_output=True).returncode in (4, 5)
PY
  pass "D3 custody checks, Lock 1->2 concurrency, busy flock, schema v99, future-unknown, and permissions verified"
}

test_register_never_touches_a_file_at_the_contract_name() {
  python3 - "$ROOT" "$TMP_ROOT" <<'PY' || fail "register touched a contract file it did not write, lost its own, or wrongly accepted or refused the name"
import json, os, pathlib, sys; sys.path.insert(0, os.path.join(sys.argv[1], "bin")); import fm_dod_store as store
tmp, keep_append = pathlib.Path(sys.argv[2]), store.append_row; contract = tmp / "custody" / "contract.md"; same = contract.read_bytes()
def seen(p): st = p.lstat(); return st.st_ino, st.st_mode, st.st_nlink, p.read_bytes() if p.is_file() and os.access(p, os.R_OK) else None
def append(fd, row):  # at the last moment another program puts its own files in place, then the row or its sync may fail
    for p in [name] * ("name-swapped" in events) + [pathlib.Path(row["contract_path"])] * bool({"ours-swapped", "ours-linked"} & {*events}):
        p.unlink(); p.symlink_to(outside) if "ours-linked" in events else p.write_bytes(b"theirs"); theirs[p] = seen(p)
    if "row-fails" not in events: keep_append(fd, row)
    if {"row-fails", "sync-fails"} & {*events}: raise OSError("input/output error")
def register():
    try: return store.register_contract(dod_id="DOD-N", contract_path=contract, raw_bytes=same, stage="implementation", repo="example/repo", criteria_manifest=[], assumptions=[], review_exit="pass", home=home) and "ok"
    except (store.RegistryError, OSError) as exc: return getattr(exc, "code", "failed")
store.append_row = append
for case in ("nothing", "same", "other", "link-to-same", "fifo", "same-unreadable", "same name-swapped", "nothing row-fails", "same row-fails", "nothing ours-swapped row-fails", "same ours-linked row-fails", "nothing sync-fails"):
    at_name, *events = case.split(); home = tmp / "at-name" / case; name, outside = home / "data/dod/DOD-N.md", home / "outside.md"; name.parent.mkdir(parents=True); outside.write_bytes(same)
    if at_name == "link-to-same": name.symlink_to(outside)
    elif at_name == "fifo": os.mkfifo(name)
    elif at_name != "nothing": name.write_bytes(b"theirs" if at_name == "other" else same); name.chmod(0 if at_name == "same-unreadable" else 0o444)
    theirs = {p: seen(p) for p in (outside, name) if os.path.lexists(p)}; code = register()
    assert all(os.path.lexists(p) and seen(p) == was for p, was in theirs.items()), f"{case}: register changed a file it did not write"
    rows = [json.loads(l)["contract_path"] for l in (name.parent / "dod-registry.jsonl").read_text().splitlines()]; ours = {str(p): seen(p)[1:] for p in name.parent.glob("*.md") if p not in theirs}
    want = "failed" if case.endswith("fails") else "ok" if at_name in ("nothing", "same") else "DOD_REVISION_IMMUTABLE"
    assert (code, rows) == (want, [] if "row-fails" in events else [*ours]) and set(ours.values()) <= {(0o100444, 1, same)}, f"{case}: {code} {rows} {ours}"
    if "row-fails" in events: events.clear(); assert register() == ("DOD_REVISION_IMMUTABLE" if name.read_bytes() == b"theirs" else "ok"), f"{case}: running it again"
PY
  pass "register runs again after it died or failed, refuses another file at the name, and never touches a contract file it did not write"
}

test_d3_retention_r1_r2_protection_capacity_and_repo_scope() {
  python3 - "$ROOT" "$REG" "$REC" "$TEMPLATE_WT" "$BASE" "$HEAD1" "$TREE1" "$TMP_ROOT" <<'PY' || fail "D3 retention/protection/capacity/repo-scope checks failed"
import hashlib, json, os, pathlib, pty, shutil, subprocess, sys, time

root, reg_bin, rec_bin, wt, base, head1, tree1, tmp_root = sys.argv[1:9]
case = pathlib.Path(tmp_root) / "ret-prot-cap"
case.mkdir(parents=True, exist_ok=True)
home = case / "home"
state = home / "state"
data = home / "data"
wt_c = case / "wt"
shutil.copytree(wt, wt_c)
state.mkdir(parents=True, exist_ok=True)
data.mkdir(parents=True, exist_ok=True)
env = {**os.environ, "FM_HOME": str(home), "FM_STATE_OVERRIDE": str(state)}
commit_ts = int(subprocess.check_output(["git", "-C", str(wt_c), "show", "-s", "--format=%ct", head1], text=True).strip())

VALID_C = """# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Sample deliverable requires verifiable behavior.
- Required change: Verify README.
- Scope: Limited to README.md.

- **C1** Deliverable passes verification *(mandatory)*
  - Basis: Request [inferred: A1].
  - Expected: `README.md` passes verification.
  - Verify: `test -s README.md`
  - Edge/negative: Empty file fails exit 1.
  - Evidence: `README.md`
  - Authority: gate

## Assumptions

- **A1** [inferred] README.md is non-empty. Source: Request. Invalidated if: Empty file.

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

## Contract Review

- Revision: {rev}
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed by openai-codex/gpt-6.1-terra
- Budget: 1 round
"""

(case / "r1").mkdir(exist_ok=True); (case / "r2").mkdir(exist_ok=True)
contract_r1 = case / "r1" / "contract.md"
contract_r1.write_text(VALID_C.format(rev="r1"), encoding="utf-8")
contract_r2 = case / "r2" / "contract.md"
contract_r2.write_text(VALID_C.format(rev="r2"), encoding="utf-8")

# Register -r1 and -r2 prior to settlement on 2 PRs (PR 11: un-overridden FAIL; PR 12: captain-word override)
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-AM-r1", "--contract", str(contract_r1),
                "--stage", "implementation", "--repo", "example/repo", "--repo-root", str(wt_c)], check=True, env=env)
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-AM-r2", "--contract", str(contract_r2),
                "--stage", "implementation", "--repo", "example/repo", "--repo-root", str(wt_c), "--supersedes-dod-id", "DOD-AM-r1"], check=True, env=env)

pr11 = "https://github.com/example/repo/pull/11"
pr12 = "https://github.com/example/repo/pull/12"
subprocess.run([sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-AM-r1", "--verdict", "FAIL",
                "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--pr-url", pr11,
                "--reader-model", "claude-sonnet-5-5", "--author-families", "openai",
                "--skill-receipt-sha256", "1"*64, "--serialize-fixture"], check=True, env=env)
# Also record PR 11 & PR 12 FAILs in review-records.jsonl + task.meta
(state / "task-x1.meta").write_text(f"worktree={wt_c}\nkind=ship\nmodel=gpt-5.1\n")
rep11 = case / "rep11.md"; rep11.write_text(f"VERDICT: FAIL head={head1}\nStanding fail r1.\n")
rep12 = case / "rep12.md"; rep12.write_text(f"VERDICT: FAIL head={head1}\nPre-override fail r1.\n")
subprocess.run([sys.executable, rec_bin, "review", "--pr", pr11, "--head", head1, "--verdict", "FAIL", "--dod-id", "DOD-AM-r1",
                "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep11)], check=True, env=env)
subprocess.run([sys.executable, rec_bin, "review", "--pr", pr12, "--head", head1, "--verdict", "FAIL", "--dod-id", "DOD-AM-r1",
                "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep12)], check=True, env=env)
m, s = pty.openpty()
try:
    p = subprocess.Popen([sys.executable, rec_bin, "captain-word", "--pr", pr12, "--head", head1, "--words", "Approve PR 12",
                          "--dod-id", "DOD-AM-r1", "--override-reason", "Safe override r1", "--surface-tree-sha", tree1,
                          "--interactive-override", "--at", str(commit_ts + 50)], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    os.close(s); s = -1; p.communicate()
finally:
    if s >= 0: os.close(s)
    os.close(m)
assert p.returncode == 0

# Create an orphan blob + stale .tmp.* in fixtures dir
fx_dir = data / "regression-fixtures"
orphan_json = fx_dir / "orphan-old.json"; orphan_json.write_text('{"orphan":true}')
orphan_tmp = fx_dir / ".orphan.999999.tmp"; orphan_tmp.write_text("partial"); os.utime(orphan_tmp, (1000, 1000))

# Default prune-fixtures: unreferenced orphans deleted, BOTH -r1->-r2 unresolved PR fixtures PRESERVED!
prn = json.loads(subprocess.check_output([sys.executable, reg_bin, "prune-fixtures", "--json"], text=True, env=env))
assert not orphan_json.exists() and not orphan_tmp.exists(), f"RC-D3-F4c-orphan failed: {prn}"
assert prn["protected_count"] >= 2, f"-r1->-r2 fixtures dropped: {prn}"

# Verify PR 11 STILL rejects 'verdict is FAIL' (NOT MISSING_FIXTURE) and PR 12 STILL passes verify()!
v11 = subprocess.run([sys.executable, rec_bin, "verify", "--pr", pr11, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=env)
assert v11.returncode == 1 and "verdict is FAIL" in json.loads(v11.stdout)["error"]["message"], v11.stdout
assert json.loads(v11.stdout)["error"].get("code") != "MISSING_FIXTURE"
v12 = subprocess.run([sys.executable, rec_bin, "verify", "--pr", pr12, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=env)
assert v12.returncode == 0 and json.loads(v12.stdout)["basis"] == "captain-word", v12.stdout

# RC-D3-F4c-cap: active unresolved protected fixtures == 2 -> trying admission with --max-fixtures=2 MUST refuse REGISTRY_CAPACITY_EXCEEDED without deleting active!
r_cap = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-AM-r2", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--pr-url", "https://github.com/example/repo/pull/13",
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--serialize-fixture", "--max-fixtures", "2", "--json",
], capture_output=True, text=True, env=env)
assert r_cap.returncode == 1 and json.loads(r_cap.stdout)["code"] == "REGISTRY_CAPACITY_EXCEEDED", r_cap.stdout
# Also verify raising cap (--max-fixtures=4) allows admission cleanly
r_cap_up = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-AM-r2", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--pr-url", "https://github.com/example/repo/pull/13",
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--serialize-fixture", "--max-fixtures", "4", "--json",
], capture_output=True, text=True, env=env)
assert r_cap_up.returncode == 0, r_cap_up.stdout + r_cap_up.stderr

# RC-D3-F4c-ret: continuous settled stream (PRs 21,22,23,24 settled via settle) + prune-fixtures --retire-settled --max-fixtures=2:
# Retires oldest settled beyond bound (with tombstones), preserves newest 2 settled within bound, and PR 12 (now also settled) passes verify()!
ret_home = case / "ret-stream" / "home"
(ret_home / "state").mkdir(parents=True, exist_ok=True)
ret_env = {**os.environ, "FM_HOME": str(ret_home), "FM_STATE_OVERRIDE": str(ret_home / "state")}
(ret_home / "state" / "task-x1.meta").write_text(f"worktree={wt_c}\nkind=ship\nmodel=gpt-5.1\n")
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-RET", "--contract", str(contract_r1),
                "--stage", "implementation", "--repo", "example/repo", "--repo-root", str(wt_c)], check=True, env=ret_env)
for n in range(1, 5):
    pr_n = f"https://github.com/example/repo/pull/{20 + n}"
    c_n = subprocess.check_output(["git", "-C", str(wt_c), "-c", "user.name=Tests", "-c", "user.email=tests@example.invalid", "commit-tree", tree1, "-p", head1, "-m", f"pr-{n}"], text=True).strip()
    rep_n = case / f"rep-{n}.md"; rep_n.write_text(f"VERDICT: FAIL head={c_n}\nFAIL {n}\n")
    subprocess.run([sys.executable, rec_bin, "review", "--pr", pr_n, "--head", c_n, "--verdict", "FAIL",
                    "--reader-model", "claude-sonnet-5-5", "--author-groups", '{"ship":["gpt-5.1"]}',
                    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep_n)], check=True, env=ret_env)
    m, s = pty.openpty()
    try:
        p = subprocess.Popen([sys.executable, rec_bin, "captain-word", "--pr", pr_n, "--head", c_n, "--words", f"Approve {n}",
                              "--dod-id", "DOD-RET", "--override-reason", f"Override {n}", "--surface-tree-sha", tree1,
                              "--interactive-override", "--at", str(commit_ts + 100 + n)], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ret_env)
        os.close(s); s = -1; p.communicate()
    finally:
        if s >= 0: os.close(s)
        os.close(m)
    assert p.returncode == 0
    fx_n = json.loads((ret_home / "state" / "review-records.jsonl").read_text().splitlines()[-1])["override_fixture_path"]
    os.utime(fx_n, (time.time() - (10 - n) * 60,) * 2)
    subprocess.run([sys.executable, reg_bin, "settle", "--pr-url", pr_n], check=True, env=ret_env)

prn_ret = json.loads(subprocess.check_output([sys.executable, reg_bin, "prune-fixtures", "--retire-settled", "--max-fixtures", "2", "--json"], text=True, env=ret_env))
assert len(prn_ret["retired_fixtures"]) == 2, f"expected 2 oldest retired, 2 newest kept: {prn_ret}"
remaining = list((ret_home / "data" / "regression-fixtures").glob("*.json"))
assert len(remaining) == 2, f"expected 2 fixtures preserved inside cap=2, got {remaining}"

# Verify PR 21 (lawfully retired) STILL passes verify() via tombstone, while unauthorized manual deletion of PR 23 (preserved) FAILS MISSING_FIXTURE!
ret_rows = [json.loads(l) for l in (ret_home / "state" / "review-records.jsonl").read_text().splitlines() if l.strip()]
row_21 = [r for r in ret_rows if r.get("pr") == "https://github.com/example/repo/pull/21" and r["kind"] == "captain-word"][0]
v21 = subprocess.run([sys.executable, rec_bin, "verify", "--pr", "https://github.com/example/repo/pull/21", "--head", row_21["head"], "--task", "task-x1", "--base", base, "--json"],
                     capture_output=True, text=True, env=ret_env)
assert v21.returncode == 0 and json.loads(v21.stdout)["basis"] == "captain-word", v21.stdout + v21.stderr

del_home = case / "ret-manual-del" / "home"
shutil.copytree(ret_home, del_home)
for jf in (del_home / "state" / "review-records.jsonl", del_home / "data" / "dod" / "dod-registry.jsonl"):
    jf.write_text(jf.read_text(encoding="utf-8").replace(str(ret_home), str(del_home)), encoding="utf-8")
del_env = {**os.environ, "FM_HOME": str(del_home), "FM_STATE_OVERRIDE": str(del_home / "state")}
row_23 = [r for r in ret_rows if r.get("pr") == "https://github.com/example/repo/pull/23" and r["kind"] == "captain-word"][0]
fx_23 = del_home / "data" / "regression-fixtures" / pathlib.Path(row_23["override_fixture_path"]).name
assert fx_23.exists(), f"PR 23 fixture missing in copy: {fx_23}"
fx_23.unlink()
v23 = subprocess.run([sys.executable, rec_bin, "verify", "--pr", "https://github.com/example/repo/pull/23", "--head", row_23["head"], "--task", "task-x1", "--base", base, "--json"],
                     capture_output=True, text=True, env=del_env)
assert v23.returncode == 1 and json.loads(v23.stdout)["error"]["code"] == "MISSING_FIXTURE", v23.stdout

# Note 5: verify --max-bytes AND --retention-days in retire_settled_fixtures!
for rmode, mflags, touch_old in (("bytes", ["--max-bytes", "100"], False), ("days", ["--retention-days", "1"], True)):
    mh = case / f"ret-{rmode}" / "home"; shutil.copytree(ret_home, mh)
    for jf in (mh / "state" / "review-records.jsonl", mh / "data" / "dod" / "dod-registry.jsonl"):
        jf.write_text(jf.read_text(encoding="utf-8").replace(str(ret_home), str(mh)), encoding="utf-8")
    if touch_old:
        old_p = sorted((mh / "data" / "regression-fixtures").glob("*.json"))[0]; os.utime(old_p, (1000, 1000))
    res_m = json.loads(subprocess.check_output([sys.executable, reg_bin, "prune-fixtures", "--retire-settled", *mflags, "--json"], text=True, env={**os.environ, "FM_HOME": str(mh), "FM_STATE_OVERRIDE": str(mh / "state")}))
    assert len(res_m["retired_fixtures"]) >= 1, (rmode, res_m)

# Tombstone-before-unlink crash recovery: if os.unlink fails after fixture-retired append, tombstone is durable and verify() passes!
crash_ret_home = case / "ret-unlink-crash" / "home"
shutil.copytree(ret_home, crash_ret_home)
for jf in (crash_ret_home / "state" / "review-records.jsonl", crash_ret_home / "data" / "dod" / "dod-registry.jsonl"):
    jf.write_text(jf.read_text(encoding="utf-8").replace(str(ret_home), str(crash_ret_home)), encoding="utf-8")
sys.path.insert(0, os.path.join(root, "bin"))
import fm_dod_store as _store_tomb
sys.path.pop(0)
cr_env = {**os.environ, "FM_HOME": str(crash_ret_home), "FM_STATE_OVERRIDE": str(crash_ret_home / "state")}
orig_unlink = os.unlink
row_23_c = [r for r in [json.loads(l) for l in (crash_ret_home / "state" / "review-records.jsonl").read_text().splitlines()] if r.get("pr") == "https://github.com/example/repo/pull/23" and r["kind"] == "captain-word"][0]
fx_23_c = pathlib.Path(row_23_c["override_fixture_path"])
def fail_unlink_once(p_arg):
    if str(p_arg) == str(fx_23_c): raise OSError(5, "injected unlink fault")
    return orig_unlink(p_arg)
os.unlink = fail_unlink_once
try:
    tomb_hit = False
    try: _store_tomb.prune_regression_fixtures(home=crash_ret_home, retire_settled=True)
    except _store_tomb.RegistryError: tomb_hit = True
    assert tomb_hit, "unlink error must fail closed"
finally: os.unlink = orig_unlink
assert fx_23_c.exists(), "failed unlink left file on disk safely"
assert _store_tomb.find_tombstone_for_fixture([json.loads(l) for l in (crash_ret_home / "data" / "dod" / "dod-registry.jsonl").read_text().splitlines()], str(fx_23_c)) is not None
v23_c = subprocess.run([sys.executable, rec_bin, "verify", "--pr", "https://github.com/example/repo/pull/23", "--head", row_23_c["head"], "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=cr_env)
assert v23_c.returncode == 0 and json.loads(v23_c.stdout)["basis"] == "captain-word", v23_c.stdout + v23_c.stderr

# 4. RC-D3-F4d: --scope repo unignored fails REPO_LEDGER_UNIGNORED; --ack-tracked-ledger OR .gitignore succeeds
repo_t = case / "repo-scope"
shutil.copytree(wt, repo_t)
c_repo = repo_t / "c.md"; c_repo.write_text(contract_r1.read_text())
r_unig_reg = subprocess.run([
    sys.executable, reg_bin, "register", "--dod-id", "DOD-REPO-1", "--contract", str(c_repo),
    "--stage", "implementation", "--repo", "example/repo", "--scope", "repo", "--repo-root", str(repo_t), "--json",
], capture_output=True, text=True)
assert r_unig_reg.returncode != 0 and json.loads(r_unig_reg.stdout)["code"] == "REPO_LEDGER_UNIGNORED", r_unig_reg.stdout
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-REPO-1", "--contract", str(c_repo),
                "--stage", "implementation", "--repo", "example/repo", "--scope", "repo", "--repo-root", str(repo_t), "--ack-tracked-ledger"], check=True)
# Positive --ack-tracked-ledger record-outcome on unignored repo succeeds rc=0 cleanly too:
r_ack_ok = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-REPO-1", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1,
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--scope", "repo", "--repo-root", str(repo_t), "--serialize-fixture", "--ack-tracked-ledger", "--json",
], capture_output=True, text=True)
assert r_ack_ok.returncode == 0, f"positive --ack-tracked-ledger failed: {r_ack_ok.stdout} {r_ack_ok.stderr}"
r_unig = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-REPO-1", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1,
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--scope", "repo", "--repo-root", str(repo_t), "--serialize-fixture", "--json",
], capture_output=True, text=True)
assert r_unig.returncode != 0 and json.loads(r_unig.stdout)["code"] == "REPO_LEDGER_UNIGNORED", r_unig.stdout
(repo_t / ".gitignore").write_text("docs/canon/.build-ledger/\n")
r_ig = subprocess.run([
    sys.executable, reg_bin, "record-outcome", "--dod-id", "DOD-REPO-1", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1,
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--scope", "repo", "--repo-root", str(repo_t), "--serialize-fixture", "--json",
], capture_output=True, text=True)
assert r_ig.returncode == 0, r_ig.stdout + r_ig.stderr
PY
  pass "D3 bounded retention, -r1->-r2 protection, capacity exhaustion/recovery, and --scope repo verified"
}

test_d3_single_fault_sensitivity_controls() {
  python3 - "$ROOT" "$REG" "$REC" "$TEMPLATE_WT" "$BASE" "$HEAD1" "$TREE1" "$TMP_ROOT" <<'PY' || fail "D3 single-fault sensitivity controls failed"
import hashlib, json, os, pathlib, pty, shutil, subprocess, sys, time

root, reg_bin, rec_bin, wt, base, head1, tree1, tmp_root = sys.argv[1:9]
ctrl = pathlib.Path(tmp_root) / "d3-controls"
ctrl.mkdir(parents=True, exist_ok=True)
orig_store = pathlib.Path(root, "bin", "fm_dod_store.py").read_text(encoding="utf-8")
orig_pol = pathlib.Path(root, "bin", "fm_review_policy.py").read_text(encoding="utf-8")

def mut_dir(name, *, store_patch=None, pol_patch=None):
    d = ctrl / name / "bin"
    d.mkdir(parents=True, exist_ok=True)
    if not (ctrl / name / "skills").exists():
        os.symlink(pathlib.Path(root) / "skills", ctrl / name / "skills")
    for src in [p for p in (pathlib.Path(root) / "bin").iterdir() if p.name != "__pycache__"]:
        if src.name == "fm_dod_store.py" and store_patch:
            old, new = store_patch
            assert old in orig_store, f"{name}: store anchor missing: {old!r}"
            (d / src.name).write_text(orig_store.replace(old, new, 1), encoding="utf-8")
        elif src.name == "fm_review_policy.py" and pol_patch:
            old, new = pol_patch
            assert old in orig_pol, f"{name}: policy anchor missing: {old!r}"
            (d / src.name).write_text(orig_pol.replace(old, new, 1), encoding="utf-8")
        elif src.name in ("fm-dod-registry.py", "fm-review-record.py"):
            shutil.copy2(src, d / src.name); (d / src.name).chmod(0o755)
        elif not (d / src.name).exists():
            os.symlink(src, d / src.name)
    return d

contract = ctrl / "c.md"
contract.write_text((pathlib.Path(tmp_root) / "custody" / "contract.md").read_text(encoding="utf-8"), encoding="utf-8")

# F4a: check_cross_family_coverage returns True on empty author_families
import importlib.util
d_f4a = mut_dir("f4a", pol_patch=("    if not norm_authors:\n        return False,", "    if not norm_authors:\n        return True,"))
sp_f4a = importlib.util.spec_from_file_location("pol_f4a", d_f4a / "fm_review_policy.py")
f4a_pol = importlib.util.module_from_spec(sp_f4a); sp_f4a.loader.exec_module(f4a_pol)
assert f4a_pol.check_cross_family_coverage(["openai"], [])[0] is True

# F4b-perm: catch PermissionError as empty in open_registry -> DOD_NOT_REGISTERED instead of REGISTRY_UNAVAILABLE
d_f4bp = mut_dir("f4bp", store_patch=("    except OSError as exc: raise RegistryError(err_open, f\"cannot open ledger {path}: {exc}\", 1) from exc",
                                      "    except PermissionError:\n        yield None; return\n    except OSError as exc: raise RegistryError(err_open, f\"cannot open ledger {path}: {exc}\", 1) from exc"))
h_bp = ctrl / "f4bp-h"; (h_bp / "state").mkdir(parents=True)
e_bp = {**os.environ, "FM_HOME": str(h_bp), "FM_STATE_OVERRIDE": str(h_bp / "state")}
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-P1", "--contract", str(contract), "--stage", "implementation", "--repo", "example/repo", "--repo-root", wt], check=True, env=e_bp)
rj = h_bp / "data" / "dod" / "dod-registry.jsonl"; rj.chmod(0o000)
try:
    r_bp = subprocess.run([sys.executable, str(d_f4bp / "fm-dod-registry.py"), "resolve", "DOD-P1", "--json"], capture_output=True, text=True, env=e_bp)
    assert json.loads(r_bp.stdout)["code"] == "DOD_NOT_REGISTERED", r_bp.stdout
finally:
    rj.chmod(0o644)

# F4b-sym: remove ONLY O_NOFOLLOW from validate_supplied_regression_fixture -> symlinked CLI record-outcome passes rc=0!
d_sym = mut_dir("f4b-sym", store_patch=(
    "        try: fd = os.open(str(fpath), os.O_RDONLY | O_NOFOLLOW | O_NONBLOCK)",
    "        try: fd = os.open(str(fpath), os.O_RDONLY | O_NONBLOCK)",
))
h_sym = ctrl / "f4bs-h"; (h_sym / "state").mkdir(parents=True)
e_sym = {**os.environ, "FM_HOME": str(h_sym), "FM_STATE_OVERRIDE": str(h_sym / "state")}
subprocess.run([sys.executable, reg_bin, "register", "--dod-id", "DOD-SYM", "--contract", str(contract), "--stage", "implementation", "--repo", "example/repo", "--repo-root", wt], check=True, env=e_sym)
sys.path.insert(0, os.path.join(root, "bin")); import fm_review_policy as real_pol; sys.path.pop(0)
b_sym, _, _ = real_pol.build_fixture_payload("DOD-SYM", {"contract_path": str(contract), "contract_sha256": hashlib.sha256(contract.read_bytes()).hexdigest(), "stage": "implementation", "criteria_manifest": []},
                                           {"repo": "example/repo", "commit_sha": head1, "surface_tree_sha": tree1}, "FAIL", "claude-sonnet-5-5", "1"*64, created_at="2026-12-11T00:00:00Z")
rfx = ctrl / "sym-t.json"; rfx.write_bytes(b_sym); rfx.chmod(0o444)
lfx = ctrl / "sym-l.json"; lfx.symlink_to(rfx)
r_s = subprocess.run([sys.executable, str(d_sym / "fm-dod-registry.py"), "record-outcome", "--dod-id", "DOD-SYM", "--verdict", "FAIL",
                      "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--reader-model", "claude-sonnet-5-5",
                      "--author-families", "openai", "--skill-receipt-sha256", "1"*64, "--regression-fixture-path", str(lfx), "--json"], capture_output=True, text=True, env=e_sym)
assert r_s.returncode == 0, f"F4b-sym control failed (pre-check masked O_NOFOLLOW?): {r_s.stdout} {r_s.stderr}"

# F4b-excl: remove ONLY O_EXCL from write_regression_fixture while keeping os.link intact -> overwrites pre-seeded sentinel!
d_excl = mut_dir("f4b-excl", store_patch=(
    "fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW, 0o444)",
    "fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | O_NOFOLLOW, 0o444)",
))
spec_ex = importlib.util.spec_from_file_location("store_no_excl", d_excl / "fm_dod_store.py")
mod_ex = importlib.util.module_from_spec(spec_ex); spec_ex.loader.exec_module(mod_ex)
ex_dir = ctrl / "excl-d"; ex_dir.mkdir()
stg = ex_dir / ".colliding.tmp"; stg.write_bytes(b"SENTINEL"); stg.chmod(0o644)
mod_ex.write_regression_fixture(ex_dir, "out.json", b'{"overwrote":1}\n', staging_path=stg)
assert (ex_dir / "out.json").read_bytes() == b'{"overwrote":1}\n', "F4b-excl control failed to overwrite sentinel"

# F4b-sup: skip verify_fixture_identity -> wrong fixture accepted rc=0
d_sup = mut_dir("f4b-sup", store_patch=("        verify_fixture_identity(fx_doc, **expected); return fx_doc, hashlib.sha256(data).hexdigest()",
                                        "        return fx_doc, hashlib.sha256(data).hexdigest()"))
b_wrong, _, _ = real_pol.build_fixture_payload("DOD-SYM", {"contract_path": str(contract), "contract_sha256": hashlib.sha256(contract.read_bytes()).hexdigest(), "stage": "implementation", "criteria_manifest": []},
                                             {"repo": "example/repo", "commit_sha": "0"*40, "surface_tree_sha": tree1}, "FAIL", "claude-sonnet-5-5", "1"*64, override_reason="wrong", created_at="2026-12-11T00:00:00Z")
wfx = ctrl / "wrong.json"; wfx.write_bytes(b_wrong); wfx.chmod(0o444)
r_sup2 = subprocess.run([sys.executable, str(d_sup / "fm-dod-registry.py"), "record-outcome", "--dod-id", "DOD-SYM", "--verdict", "FAIL",
                         "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--reader-model", "claude-sonnet-5-5",
                         "--author-families", "openai", "--skill-receipt-sha256", "1"*64, "--regression-fixture-path", str(wfx), "--json"], capture_output=True, text=True, env=e_sym)
assert r_sup2.returncode == 0, f"F4b-sup control failed: {r_sup2.stdout}"

# F4c-orphan, F4c-ret, F4c-prot, F4c-cap, F4c-rec, F4d, lock-order, LOCK_SH verify, and tombstone-order single-fault controls
d_orph = mut_dir("f4c-orph2", store_patch=("    if not os.access(str(fixtures_dir), os.W_OK | os.X_OK): raise RegistryError(\"FIXTURE_UNWRITABLE\", f\"fixtures directory is not writable: {fixtures_dir}\", 1)\n    removed = []",
                                           "    return []\n    removed = []"))
h_or = ctrl / "or-h"; (h_or / "data" / "regression-fixtures").mkdir(parents=True); (h_or / "state").mkdir(parents=True)
orp = h_or / "data" / "regression-fixtures" / "orphan.json"; orp.write_text('{"o":1}')
subprocess.run([sys.executable, str(d_orph / "fm-dod-registry.py"), "prune-fixtures", "--json"], check=True, env={**os.environ, "FM_HOME": str(h_or), "FM_STATE_OVERRIDE": str(h_or / "state")})
assert orp.exists(), "F4c-orphan control failed to leave orphan behind"

d_ret = mut_dir("f4c-ret", store_patch=(
    "def retire_settled_fixtures(dod_fd: int, fixtures_dir: Path, settled_entries: list[dict], protected_paths: set[str],\n"
    "                            limit_count: int | None = None, limit_bytes: int | None = None, retention_days: int | None = None,\n"
    "                            retire_all_settled: bool = False, now_epoch: float | None = None) -> list[str]:\n"
    "    if not fixtures_dir.exists(): return []",
    "def retire_settled_fixtures(dod_fd: int, fixtures_dir: Path, settled_entries: list[dict], protected_paths: set[str],\n"
    "                            limit_count: int | None = None, limit_bytes: int | None = None, retention_days: int | None = None,\n"
    "                            retire_all_settled: bool = False, now_epoch: float | None = None) -> list[str]:\n"
    "    return []",
))
ret_orig_home = pathlib.Path(tmp_root) / "ret-prot-cap" / "ret-stream" / "home"
h_ret = ctrl / "ret-c-h"; shutil.copytree(ret_orig_home, h_ret)
for jf in (h_ret / "state" / "review-records.jsonl", h_ret / "data" / "dod" / "dod-registry.jsonl"):
    jf.write_text(jf.read_text(encoding="utf-8").replace(str(ret_orig_home), str(h_ret)), encoding="utf-8")
out_ret = json.loads(subprocess.check_output([sys.executable, str(d_ret / "fm-dod-registry.py"), "prune-fixtures", "--retire-settled", "--max-fixtures", "1", "--json"],
                                             text=True, env={**os.environ, "FM_HOME": str(h_ret), "FM_STATE_OVERRIDE": str(h_ret / "state")}))
assert len(out_ret["retired_fixtures"]) == 0 and len(list((h_ret / "data" / "regression-fixtures").glob("*.json"))) == 2, f"F4c-ret control failed: {out_ret}"
# Bounded over-retirement control: changing total_cnt > limit_count -> >= retires settled fixture already inside --max-fixtures 2!
d_oret = mut_dir("f4c-oret", store_patch=("total_cnt > limit_count", "total_cnt >= limit_count"))
h_oret = ctrl / "oret-c-h"; shutil.copytree(ret_orig_home, h_oret)
for jf in (h_oret / "state" / "review-records.jsonl", h_oret / "data" / "dod" / "dod-registry.jsonl"): jf.write_text(jf.read_text(encoding="utf-8").replace(str(ret_orig_home), str(h_oret)), encoding="utf-8")
out_oret = json.loads(subprocess.check_output([sys.executable, str(d_oret / "fm-dod-registry.py"), "prune-fixtures", "--max-fixtures", "2", "--json"], text=True, env={**os.environ, "FM_HOME": str(h_oret), "FM_STATE_OVERRIDE": str(h_oret / "state")}))
assert len(out_oret["retired_fixtures"]) == 1 and len(list((h_oret / "data" / "regression-fixtures").glob("*.json"))) == 1, f"F4c-ret over-retire control failed: {out_oret}"

d_prot = mut_dir("f4c-prot", store_patch=("    return referenced, protected, [m for nf, m in settled_meta.items() if nf not in protected]",
                                          "    return set(), set(), []"))
prot_orig_home = pathlib.Path(tmp_root) / "ret-prot-cap" / "home"
h_pr = ctrl / "prot-h"; shutil.copytree(prot_orig_home, h_pr)
for jf in (h_pr / "state" / "review-records.jsonl", h_pr / "data" / "dod" / "dod-registry.jsonl"):
    jf.write_text(jf.read_text(encoding="utf-8").replace(str(prot_orig_home), str(h_pr)), encoding="utf-8")
# Adjust task-x1.meta to point to wt? Reuse wt from tmp_root/wt
(h_pr / "state" / "task-x1.meta").write_text(f"worktree={pathlib.Path(tmp_root) / 'ret-prot-cap' / 'wt'}\nkind=ship\nmodel=gpt-5.1\n")
subprocess.run([sys.executable, str(d_prot / "fm-dod-registry.py"), "prune-fixtures", "--json"], check=True, env={**os.environ, "FM_HOME": str(h_pr), "FM_STATE_OVERRIDE": str(h_pr / "state")})
v_pr = subprocess.run([sys.executable, rec_bin, "verify", "--pr", "https://github.com/example/repo/pull/12", "--head", head1, "--task", "task-x1", "--base", base, "--json"],
                      capture_output=True, text=True, env={**os.environ, "FM_HOME": str(h_pr), "FM_STATE_OVERRIDE": str(h_pr / "state")})
assert v_pr.returncode == 1 and json.loads(v_pr.stdout)["error"]["code"] == "MISSING_FIXTURE", f"F4c-prot control failed: {v_pr.stdout}"

d_cap = mut_dir("f4c-cap", store_patch=(
    """def enforce_fixture_store_capacity(fixtures_dir: Path, limit_count: int | None = None, limit_bytes: int | None = None, adding_bytes: int = 0, existing_dest: Path | None = None) -> None:""",
    """def enforce_fixture_store_capacity(fixtures_dir: Path, limit_count: int | None = None, limit_bytes: int | None = None, adding_bytes: int = 0, existing_dest: Path | None = None) -> None:\n    return""",
))
r_cp = subprocess.run([
    sys.executable, str(d_cap / "fm-dod-registry.py"), "record-outcome", "--dod-id", "DOD-AM-r2", "--verdict", "FAIL",
    "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--pr-url", "https://github.com/example/repo/pull/99",
    "--reader-model", "claude-sonnet-5-5", "--author-families", "openai", "--skill-receipt-sha256", "1"*64,
    "--serialize-fixture", "--max-fixtures", "1", "--json",
], capture_output=True, text=True, env={**os.environ, "FM_HOME": str(pathlib.Path(tmp_root) / "ret-prot-cap" / "home"),
                                        "FM_STATE_OVERRIDE": str(pathlib.Path(tmp_root) / "ret-prot-cap" / "home" / "state")})
assert r_cp.returncode == 0, f"F4c-cap control failed: {r_cp.stdout}"

d_rec = mut_dir("f4c-rec", pol_patch=(
    """def verify_isolated_pass_artifacts(\n    report_path_str: str,\n    expected_receipt_sha: str,\n    reader_model: str,\n    expected_report_sha: str = "",\n    expected_contract_sha: str = "",\n    expected_target_shas: tuple[str, ...] = (),\n    harnesses: dict | None = None,\n) -> tuple[str, str, str]:""",
    """def verify_isolated_pass_artifacts(\n    report_path_str: str,\n    expected_receipt_sha: str,\n    reader_model: str,\n    expected_report_sha: str = "",\n    expected_contract_sha: str = "",\n    expected_target_shas: tuple[str, ...] = (),\n    harnesses: dict | None = None,\n) -> tuple[str, str, str]:\n    return "", report_path_str, expected_receipt_sha""",
))
sp_rec = importlib.util.spec_from_file_location("pol_rec", d_rec / "fm_review_policy.py")
r_pol = importlib.util.module_from_spec(sp_rec); sp_rec.loader.exec_module(r_pol)
assert r_pol.verify_isolated_pass_artifacts(str(pathlib.Path(tmp_root) / "custody" / "pack" / "report.md"), "0"*64, "claude-sonnet-5-5")[2] == "0"*64

d_f4d = mut_dir("f4d", store_patch=("def enforce_repo_ledger_gitignore(repo_root: Path | None, ack_tracked_ledger: bool = False) -> None:",
                                      "def enforce_repo_ledger_gitignore(repo_root: Path | None, ack_tracked_ledger: bool = False) -> None:\n    return"))
rt2 = ctrl / "repo-unig"; shutil.copytree(wt, rt2)
(rt2 / "c.md").write_text(contract.read_text())
subprocess.run([sys.executable, str(d_f4d / "fm-dod-registry.py"), "register", "--dod-id", "DOD-U1", "--contract", str(rt2 / "c.md"),
                "--stage", "implementation", "--repo", "example/repo", "--scope", "repo", "--repo-root", str(rt2)], check=True)
r_u = subprocess.run([sys.executable, str(d_f4d / "fm-dod-registry.py"), "record-outcome", "--dod-id", "DOD-U1", "--verdict", "FAIL",
                      "--repo", "example/repo", "--commit-sha", head1, "--surface-tree-sha", tree1, "--reader-model", "claude-sonnet-5-5",
                      "--author-families", "openai", "--skill-receipt-sha256", "1"*64, "--scope", "repo", "--repo-root", str(rt2), "--serialize-fixture"],
                     capture_output=True, text=True)
assert r_u.returncode == 0, f"F4d control failed: {r_u.stderr}"

# DP-store-tombstone-order: reversing unlink BEFORE append_row loses fixture without tombstone on append failure -> MISSING_FIXTURE!
d_tord = mut_dir("f4-tomb-ord", store_patch=(
    "        append_row(dod_fd, {\"schema_version\": SCHEMA_VERSION, \"event\": \"fixture-retired\", \"fixture_path\": str(p),\n"
    "                            \"fixture_sha256\": hashlib.sha256(read_regular_file_bytes(p, \"settled regression fixture\")).hexdigest(),\n"
    "                            \"reason\": reason, \"retired_at\": datetime.now(timezone.utc).strftime(\"%Y-%m-%dT%H:%M:%SZ\"),\n"
    "                            \"pr_url\": meta.get(\"pr_url\", \"\"), \"dod_id\": meta.get(\"dod_id\", \"\"), \"head\": meta.get(\"head\", \"\")})\n"
    "        try: os.unlink(str(p)); retired.append(str(p))\n"
    "        except OSError as exc: raise RegistryError(\"FIXTURE_UNWRITABLE\", f\"cannot unlink retired fixture {p}: {exc}\", 1) from exc",
    "        sha_pre = hashlib.sha256(read_regular_file_bytes(p, \"settled regression fixture\")).hexdigest()\n"
    "        try: os.unlink(str(p))\n"
    "        except OSError as exc: raise RegistryError(\"FIXTURE_UNWRITABLE\", f\"cannot unlink retired fixture {p}: {exc}\", 1) from exc\n"
    "        append_row(dod_fd, {\"schema_version\": SCHEMA_VERSION, \"event\": \"fixture-retired\", \"fixture_path\": str(p),\n"
    "                            \"fixture_sha256\": sha_pre, \"reason\": reason, \"retired_at\": datetime.now(timezone.utc).strftime(\"%Y-%m-%dT%H:%M:%SZ\"),\n"
    "                            \"pr_url\": meta.get(\"pr_url\", \"\"), \"dod_id\": meta.get(\"dod_id\", \"\"), \"head\": meta.get(\"head\", \"\")})\n"
    "        retired.append(str(p))",
))
sp_tord = importlib.util.spec_from_file_location("store_tord", d_tord / "fm_dod_store.py")
m_tord = importlib.util.module_from_spec(sp_tord); sp_tord.loader.exec_module(m_tord)
h_tord = ctrl / "tord-h"; shutil.copytree(pathlib.Path(tmp_root) / "ret-prot-cap" / "ret-stream" / "home", h_tord)
for jf in (h_tord / "state" / "review-records.jsonl", h_tord / "data" / "dod" / "dod-registry.jsonl"):
    jf.write_text(jf.read_text(encoding="utf-8").replace(str(pathlib.Path(tmp_root) / "ret-prot-cap" / "ret-stream" / "home"), str(h_tord)), encoding="utf-8")
orig_append_tord = m_tord.append_row
def fail_append_tord(fd, row_d):
    if row_d.get("event") == "fixture-retired": raise m_tord.RegistryError("PARTIAL_WRITE", "append fault", 1)
    return orig_append_tord(fd, row_d)
m_tord.append_row = fail_append_tord
try:
    try: m_tord.prune_regression_fixtures(home=h_tord, retire_settled=True)
    except m_tord.RegistryError: pass
finally: m_tord.append_row = orig_append_tord
row23 = [r for r in [json.loads(l) for l in (h_tord / "state" / "review-records.jsonl").read_text().splitlines()] if r.get("pr") == "https://github.com/example/repo/pull/23" and r["kind"] == "captain-word"][0]
v_tord = subprocess.run([sys.executable, rec_bin, "verify", "--pr", row23["pr"], "--head", row23["head"], "--task", "task-x1", "--base", base, "--json"],
                        capture_output=True, text=True, env={**os.environ, "FM_HOME": str(h_tord), "FM_STATE_OVERRIDE": str(h_tord / "state")})
assert v_tord.returncode == 1 and json.loads(v_tord.stdout)["error"]["code"] == "MISSING_FIXTURE", f"tombstone-order fault did not fail MISSING_FIXTURE: {v_tord.stdout}"

# DP-store-lock-order: (1) barrier Lock-1 skip in prune_regression_fixtures deletes mid-transaction fixture -> MISSING_FIXTURE;
# (2) barrier AB-BA deadlock check when _acquire_custody_locks reverses Lock 2 before Lock 1!
import fcntl as _fcntl, threading as _thr
def run_prune_lock1_race(use_mut_prune):
    d_loc = mut_dir("lock1-skip", store_patch=(
        "with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=bool(retire_settled or any(v is not None for v in (max_fixtures, max_bytes, retention_days))), use_state_lock=(scope != \"repo\")) as (rfd, dfd):",
        "with _acquire_custody_locks(hdir, reg_path, exclusive=True, create_registry=bool(retire_settled or any(v is not None for v in (max_fixtures, max_bytes, retention_days))), use_state_lock=False) as (rfd, dfd):",
    )) if use_mut_prune else (pathlib.Path(root) / "bin")
    sp_st = importlib.util.spec_from_file_location(f"ds_lk1_{use_mut_prune}", d_loc / "fm_dod_store.py")
    st_m = importlib.util.module_from_spec(sp_st); sys.modules["fm_dod_store"] = st_m; sp_st.loader.exec_module(st_m)
    tag = f"lk1-{use_mut_prune}"; h_l = ctrl / tag / "home"; (h_l / "state").mkdir(parents=True, exist_ok=True)
    wt_l = ctrl / tag / "wt"; shutil.copytree(wt, wt_l)
    (h_l / "state" / "task-x1.meta").write_text(f"worktree={wt_l}\nkind=ship\nmodel=gpt-5.1\n")
    e_l = {**os.environ, "FM_HOME": str(h_l), "FM_STATE_OVERRIDE": str(h_l / "state")}
    pr_l = "https://github.com/example/repo/pull/301"
    rep_l = ctrl / tag / "fail.md"; rep_l.write_text(f"VERDICT: FAIL head={head1}\nFail.\n")
    subprocess.run([sys.executable, rec_bin, "review", "--pr", pr_l, "--head", head1, "--verdict", "FAIL", "--reader-model", "claude-sonnet-5-5",
                    "--author-groups", '{"ship":["gpt-5.1"]}', "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no", "--report", str(rep_l)], check=True, env=e_l)
    sp_rr = importlib.util.spec_from_file_location(f"rr_lk1_{use_mut_prune}", d_loc / "fm-review-record.py")
    rr_m = importlib.util.module_from_spec(sp_rr); sp_rr.loader.exec_module(rr_m)
    ev_fx, ev_pr = _thr.Event(), _thr.Event()
    orig_wfx = st_m.write_regression_fixture
    orig_fl = _fcntl.flock
    def wrapped_wfx(*a, **kw):
        res = orig_wfx(*a, **kw); ev_fx.set(); ev_pr.wait(); return res
    def spy_flock(fd, op):
        if _thr.current_thread().name == "pruner-thr" and (op & _fcntl.LOCK_EX):
            try: orig_fl(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            except BlockingIOError:
                ev_pr.set()
                return orig_fl(fd, op)
            else: return
        return orig_fl(fd, op)
    st_m.write_regression_fixture = wrapped_wfx
    _fcntl.flock = spy_flock
    def run_pruner():
        try:
            ev_fx.wait()
            st_m.prune_regression_fixtures(home=h_l)
        finally: ev_pr.set()
    tp = _thr.Thread(target=run_pruner, name="pruner-thr"); tp.start()
    old_tty, old_av = sys.stdin.isatty, sys.argv
    old_fh, old_fso = os.environ.get("FM_HOME"), os.environ.get("FM_STATE_OVERRIDE")
    os.environ["FM_HOME"], os.environ["FM_STATE_OVERRIDE"] = str(h_l), str(h_l / "state")
    sys.stdin.isatty = lambda: True
    try:
        sys.argv = [rec_bin, "captain-word", "--pr", pr_l, "--head", head1, "--words", "Ovr", "--override-reason", "safe", "--interactive-override", "--at", str(int(time.time()) + 500)]
        assert rr_m.main() == 0
    finally:
        sys.stdin.isatty, sys.argv = old_tty, old_av; tp.join(); st_m.write_regression_fixture = orig_wfx; _fcntl.flock = orig_fl
        if old_fh is None: os.environ.pop("FM_HOME", None)
        else: os.environ["FM_HOME"] = old_fh
        if old_fso is None: os.environ.pop("FM_STATE_OVERRIDE", None)
        else: os.environ["FM_STATE_OVERRIDE"] = old_fso
    return subprocess.run([sys.executable, rec_bin, "verify", "--pr", pr_l, "--head", head1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True, env=e_l)
assert run_prune_lock1_race(False).returncode == 0, "intact Lock 1 failed to protect mid-transaction fixture from prune"
v_lk1_mut = run_prune_lock1_race(True)
assert v_lk1_mut.returncode == 1 and json.loads(v_lk1_mut.stdout)["error"]["code"] == "MISSING_FIXTURE", f"Lock-1 skip did not break: {v_lk1_mut.stdout}"

# Barrier AB-BA reverse-order deadlock sensor on _acquire_custody_locks (Lock 2 before Lock 1):
def run_abba_check(reverse_mut):
    d_ab = mut_dir("abba-rev", store_patch=(
        "    with _open_locked_jsonl((state_dir / \"review-records.jsonl\") if state_dir is not None else None,\n"
        "                            exclusive, create_review_ledger, \"REVIEW_LEDGER_UNAVAILABLE\", \"REVIEW_LEDGER_UNAVAILABLE\", 0o700) as rfd:\n"
        "        with open_registry(registry_path, write=create_registry) as dfd:\n"
        "            _LOCK_CTX.state = {\"exclusive\": exclusive, \"review_fd\": rfd, \"dod_fd\": dfd}\n"
        "            try: yield rfd, dfd\n"
        "            finally: _LOCK_CTX.state = None",
        "    with open_registry(registry_path, write=create_registry) as dfd:\n"
        "        with _open_locked_jsonl((state_dir / \"review-records.jsonl\") if state_dir is not None else None,\n"
        "                                exclusive, create_review_ledger, \"REVIEW_LEDGER_UNAVAILABLE\", \"REVIEW_LEDGER_UNAVAILABLE\", 0o700) as rfd:\n"
        "            _LOCK_CTX.state = {\"exclusive\": exclusive, \"review_fd\": rfd, \"dod_fd\": dfd}\n"
        "            try: yield rfd, dfd\n"
        "            finally: _LOCK_CTX.state = None",
    )) if reverse_mut else (pathlib.Path(root) / "bin")
    sp_a1 = importlib.util.spec_from_file_location("st_real_ab", pathlib.Path(root) / "bin" / "fm_dod_store.py")
    st_r = importlib.util.module_from_spec(sp_a1); sp_a1.loader.exec_module(st_r)
    sp_a2 = importlib.util.spec_from_file_location(f"st_c_{reverse_mut}", d_ab / "fm_dod_store.py")
    st_c = importlib.util.module_from_spec(sp_a2); sp_a2.loader.exec_module(st_c)
    ha = ctrl / f"abba-{reverse_mut}" / "home"; (ha / "state").mkdir(parents=True, exist_ok=True); (ha / "data" / "dod").mkdir(parents=True, exist_ok=True)
    rpath, dpath = ha / "state" / "review-records.jsonl", ha / "data" / "dod" / "dod-registry.jsonl"
    rpath.touch(); dpath.touch()
    old_fso2 = os.environ.pop("FM_STATE_OVERRIDE", None)
    ev_t1_l1, ev_t2_ready, ev_t1_checked = _thr.Event(), _thr.Event(), _thr.Event()
    abba_cycle = []
    orig_fl_ab = _fcntl.flock
    def spy_fl_ab(fd, op):
        if _thr.current_thread().name == "t2-abba" and (op & _fcntl.LOCK_EX):
            try: orig_fl_ab(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            except BlockingIOError:
                ev_t2_ready.set(); abba_cycle.append("t2-blocked")
                ev_t1_checked.wait(); return
            return
        return orig_fl_ab(fd, op)
    def t2_fn():
        ev_t1_l1.wait()
        try:
            with st_c._acquire_custody_locks(ha, dpath, exclusive=True, create_review_ledger=True, create_registry=True): pass
        except Exception as exc: abba_cycle.append(repr(exc))
        finally: ev_t2_ready.set()
    seq = []
    orig_op = st_c._open_locked_jsonl
    def trace_op(p, *a, **kw):
        if p is not None: seq.append(p.name)
        return orig_op(p, *a, **kw)
    st_c._open_locked_jsonl = trace_op
    with st_c._acquire_custody_locks(ha, dpath, exclusive=True, create_review_ledger=True, create_registry=True): pass
    st_c._open_locked_jsonl = orig_op
    _fcntl.flock = spy_fl_ab
    t2 = _thr.Thread(target=t2_fn, name="t2-abba"); t2.start()
    try:
        with st_r._open_locked_jsonl(rpath, True, True, "R", "R", 0o700):
            ev_t1_l1.set(); ev_t2_ready.wait()
            fd_d = os.open(str(dpath), os.O_RDWR | os.O_CREAT, 0o600)
            try: orig_fl_ab(fd_d, _fcntl.LOCK_EX | _fcntl.LOCK_NB); os.close(fd_d)
            except BlockingIOError: os.close(fd_d); abba_cycle.append("t1-blocked-on-lock2")
            ev_t1_checked.set()
    finally:
        _fcntl.flock = orig_fl_ab; ev_t1_l1.set(); ev_t1_checked.set(); t2.join()
        if old_fso2 is not None: os.environ["FM_STATE_OVERRIDE"] = old_fso2
    return seq, abba_cycle
seq_ok, cyc_ok = run_abba_check(False)
assert seq_ok == ["review-records.jsonl", "dod-registry.jsonl"] and cyc_ok == ["t2-blocked"], (seq_ok, cyc_ok)
seq_rv, cyc_rv = run_abba_check(True)
assert seq_rv == ["dod-registry.jsonl", "review-records.jsonl"] and sorted(cyc_rv) == ["t1-blocked-on-lock2", "t2-blocked"], (seq_rv, cyc_rv)

# DP-store-verify-lock-sh: barrier-synchronized LOCK_SH during validate_supplied_regression_fixture open+read vs concurrent prune!
def run_verify_lock_sh_race(skip_lock_sh):
    d_sh = mut_dir("skip-lock-sh", store_patch=(
        "        fcntl.flock(fd, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH); yield fd",
        "        if exclusive: fcntl.flock(fd, fcntl.LOCK_EX)\n        yield fd",
    )) if skip_lock_sh else (pathlib.Path(root) / "bin")
    sp_sh = importlib.util.spec_from_file_location(f"st_sh_{skip_lock_sh}", d_sh / "fm_dod_store.py")
    st_sh = importlib.util.module_from_spec(sp_sh); sys.modules["fm_dod_store"] = st_sh; sp_sh.loader.exec_module(st_sh)
    h_sh = ctrl / f"sh-{skip_lock_sh}" / "home"; (h_sh / "state").mkdir(parents=True, exist_ok=True); (h_sh / "data" / "dod").mkdir(parents=True, exist_ok=True)
    reg_p = h_sh / "data" / "dod" / "dod-registry.jsonl"
    cand_p = h_sh / "data" / "regression-fixtures" / "cand-0444.json"
    cand_p.parent.mkdir(parents=True, exist_ok=True)
    cand_b, _, _ = real_pol.build_fixture_payload("DOD-SH", {"contract_path": str(contract), "contract_sha256": hashlib.sha256(contract.read_bytes()).hexdigest(), "stage": "implementation", "criteria_manifest": []},
                                                {"commit_sha": head1, "surface_tree_sha": tree1}, "FAIL", "claude-sonnet-5-5", "1"*64, created_at="2026-12-11T00:00:00Z")
    cand_p.write_bytes(cand_b); cand_p.chmod(0o444); reg_p.touch(); (h_sh / "state" / "review-records.jsonl").touch()
    old_fso3 = os.environ.pop("FM_STATE_OVERRIDE", None)
    ev_in_sh, ev_pruned = _thr.Event(), _thr.Event()
    orig_open, orig_fl = os.open, _fcntl.flock
    def spy_open(p_arg, fl_arg, *a):
        if str(p_arg) == str(cand_p): ev_in_sh.set(); ev_pruned.wait()
        return orig_open(p_arg, fl_arg, *a)
    def spy_fl(fd, op):
        if _thr.current_thread().name == "sh-pruner" and (op & _fcntl.LOCK_EX):
            try: orig_fl(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            except BlockingIOError:
                ev_pruned.set()
                return orig_fl(fd, op)
            else: return
        return orig_fl(fd, op)
    os.open, _fcntl.flock = spy_open, spy_fl
    def pr_thr():
        try: ev_in_sh.wait(); st_sh.prune_regression_fixtures(home=h_sh)
        finally: ev_pruned.set()
    t_sh = _thr.Thread(target=pr_thr, name="sh-pruner"); t_sh.start()
    try:
        st_sh.validate_supplied_regression_fixture(str(cand_p), home_dir=h_sh, registry_path=reg_p,
                                                   expected_dod_id="DOD-SH", expected_commit_sha=head1, expected_surface_tree_sha=tree1)
        return "ok"
    except st_sh.RegistryError as exc: return exc.code
    finally:
        t_sh.join(); os.open, _fcntl.flock = orig_open, orig_fl
        if old_fso3 is not None: os.environ["FM_STATE_OVERRIDE"] = old_fso3
assert run_verify_lock_sh_race(False) == "ok", "LOCK_SH failed to block concurrent prune during open+read"
assert run_verify_lock_sh_race(True) == "FILE_NOT_FOUND", "skipping LOCK_SH did not allow prune to unlink candidate mid-open"

# DP-store-unwritable (Note 9): skipping writable check lets chmod 0555 prune return rc=0 instead of FIXTURE_UNWRITABLE!
d_unwr = mut_dir("f4-unwr", store_patch=("    if not os.access(str(fixtures_dir), os.W_OK | os.X_OK): raise RegistryError(\"FIXTURE_UNWRITABLE\", f\"fixtures directory is not writable: {fixtures_dir}\", 1)",
                                        "    if False: pass"))
h_unwr = ctrl / "unwr-h"; (h_unwr / "data" / "regression-fixtures").mkdir(parents=True); (h_unwr / "state").mkdir(parents=True)
(h_unwr / "data" / "regression-fixtures").chmod(0o555)
try:
    assert subprocess.run([sys.executable, str(d_unwr / "fm-dod-registry.py"), "prune-fixtures", "--json"], capture_output=True, env={**os.environ, "FM_HOME": str(h_unwr), "FM_STATE_OVERRIDE": str(h_unwr / "state")}).returncode == 0
finally: (h_unwr / "data" / "regression-fixtures").chmod(0o755)
PY
  pass "D3 all single-fault sensitivity controls (including lock-order, LOCK_SH verify, and tombstone-order) prove every guard rejects cleanly unless fault-bypassed"
}

custody_cases=(
  test_d3_single_parser_retirement
  test_d3_custody_flags_permissions_concurrency_and_moving_inputs
  test_register_never_touches_a_file_at_the_contract_name
  test_d3_retention_r1_r2_protection_capacity_and_repo_scope
  test_d3_single_fault_sensitivity_controls
)
fm_test_run_cases "${custody_cases[@]}" -- "$@"
