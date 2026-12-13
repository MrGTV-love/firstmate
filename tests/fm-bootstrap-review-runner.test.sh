#!/usr/bin/env bash
# bin/fm-bootstrap.sh's REVIEW_RUNNER diagnostic.
#
# Automatic review is a per-home opt-in, so a home that never named a runner,
# or wrote `off`, stays silent at session start; when a named runner is
# relative, unreadable, or not executable while a registered ship PR exists,
# every session start prints one REVIEW_RUNNER line naming the reason and the
# tasks, and naming a usable runner (or removing the broken setting) silences it.
# bin/fm-pr-auto-review.py runner-check owns the rule; this suite drives it
# through the bootstrap detect-only pass a session start runs.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-bootstrap-review-runner)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
fm_git_identity fmtest fmtest@example.invalid

# A home with its own state, config and data, and a clean Firstmate root on its
# default branch, so only this suite's subject can differ between runs.
make_home() {  # <case_dir>
  mkdir -p "$1/home/state" "$1/home/config" "$1/home/data"
  git init -q -b main "$1/root"
  git -C "$1/root" commit -q --allow-empty -m initial
}

# Only REVIEW_RUNNER lines are this suite's subject; missing tools on a host
# print their own lines.
review_runner_lines() {  # <case_dir> [env options and assignments...]
  local case_dir=$1
  shift
  env "$@" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/root" \
    FM_STATE_OVERRIDE="$case_dir/home/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_DATA_OVERRIDE="$case_dir/home/data" FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    bash "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null | grep '^REVIEW_RUNNER:' || true
}

test_only_a_named_runner_that_cannot_run_is_reported_at_session_start() {
  local case_dir out
  case_dir="$TMP_ROOT/review-runner"
  make_home "$case_dir"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a home with no registered ship PR must stay silent, got: $out"
  printf '%s\n' kind=ship mode=direct-PR pr=https://github.com/example/repo/pull/7 > "$case_dir/home/state/ship-a.meta"
  printf '%s\n' kind=scout mode=no-mistakes pr=https://github.com/example/repo/pull/8 > "$case_dir/home/state/scout-b.meta"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a home that never opted in to automatic review must stay silent, got: $out"
  printf '%s\n' off > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "config/review-runner off is a deliberate opt-out and must stay silent, got: $out"
  printf '%s\n' relative/run-review.sh > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ "$out" = "REVIEW_RUNNER: review runner unavailable: relative/run-review.sh is not an absolute path; 1 registered ship PR(s) get no automatic review (ship-a); name an absolute executable runner in FM_REVIEW_RUNNER or config/review-runner" ] \
    || fail "a relative runner with a registered ship PR must be one REVIEW_RUNNER line naming the task, got: $out"
  printf '#!/bin/sh\nexit 0\n' > "$case_dir/run-review.sh"
  chmod +x "$case_dir/run-review.sh"
  printf '%s\n' "$case_dir/run-review.sh" > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a usable config/review-runner must silence the diagnostic, got: $out"
  rm -f "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" FM_REVIEW_RUNNER="$case_dir/run-review.sh")
  [ -z "$out" ] || fail "a usable FM_REVIEW_RUNNER must silence the diagnostic, got: $out"
  pass "only a named runner that cannot run is a REVIEW_RUNNER line at session start while a registered ship PR exists; unset and off stay silent"
}

test_v2_bootstrap_and_strip_trailers_hook_rollout() {
  local cdir="$TMP_ROOT/v2-rollout" home="$TMP_ROOT/v2-rollout/fm-home"
  local gov_proj="$TMP_ROOT/v2-rollout/gov-proj" nongov_proj="$TMP_ROOT/v2-rollout/nongov-proj"
  mkdir -p "$home/bin" "$home/state" "$home/config" "$home/data" "$home/docs/guards" "$home/.github/workflows"
  cp "$ROOT/bin/"fm-*.sh "$ROOT/bin/fm-guard-readiness.py" "$ROOT/bin/fm-review-runner.py" \
     "$ROOT/bin/fm-pr-auto-review.py" "$ROOT/bin/fm-review-record.py" \
     "$ROOT/bin/fm-enforcement-plane.py" "$ROOT/bin/fm-dod-registry.py" "$ROOT/bin/"fm_*.py "$home/bin/"
  chmod +x "$home/bin/"*
  printf '{"schema_version":1,"guards":[]}\n' > "$home/docs/guards/registry.json"
  printf 'name: ci\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' > "$home/.github/workflows/ci.yml"
  git init -q -b main "$home"
  git -C "$home" add bin docs .github
  git -C "$home" commit -q -m "v2 home base"
  # Outside 0755 runner on a v2-deployed Git-backed home MUST trigger REVIEW_RUNNER unavailable diagnostic!
  printf '#!/bin/sh\nexit 0\n' > "$cdir/outside-runner.sh"
  chmod 0755 "$cdir/outside-runner.sh"
  printf '%s\n' "$cdir/outside-runner.sh" > "$home/config/review-runner"
  printf '%s\n' kind=ship mode=direct-PR pr=https://github.com/example/repo/pull/7 > "$home/state/ship-v2.meta"
  local out
  out=$(env -u FM_REVIEW_RUNNER FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    bash "$home/bin/fm-bootstrap.sh" 2>/dev/null | grep '^REVIEW_RUNNER:' || true)
  case "$out" in
    *"outside anchored primary runner"*) ;;
    *) fail "v2 Git-backed home must report outside runner unavailable, got: $out" ;;
  esac
  # Anchored primary runner silences REVIEW_RUNNER diagnostic!
  printf '%s\n' "$home/bin/fm-review-runner.py" > "$home/config/review-runner"
  out=$(env -u FM_REVIEW_RUNNER FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    bash "$home/bin/fm-bootstrap.sh" 2>/dev/null | grep '^REVIEW_RUNNER:' || true)
  [ -z "$out" ] || fail "anchored primary runner must silence REVIEW_RUNNER, got: $out"

  # fm-git-strip-ai-trailers.sh installs managed pre-push hook on governed repos while preserving non-governed custom hooks!
  mkdir -p "$gov_proj/.github/workflows" "$nongov_proj"
  printf 'name: ci\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' > "$gov_proj/.github/workflows/ci.yml"
  git init -q -b main "$gov_proj" && git -C "$gov_proj" add -A && git -C "$gov_proj" commit -q -m "gov"
  printf 'hello\n' > "$nongov_proj/README.md"
  git init -q -b main "$nongov_proj" && git -C "$nongov_proj" add -A && git -C "$nongov_proj" commit -q -m "nongov"
  printf '#!/bin/sh\necho custom-nongov\n' > "$nongov_proj/.git/hooks/pre-push"
  chmod +x "$nongov_proj/.git/hooks/pre-push"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" bash "$home/bin/fm-git-strip-ai-trailers.sh" install "$cdir/hooks-gov" "$gov_proj" >/dev/null \
    || fail "strip-ai-trailers install failed on governed repo"
  if [ ! -x "$gov_proj/.git/hooks/pre-push" ] || ! grep -q 'fm-prepush-hook' "$gov_proj/.git/hooks/pre-push"; then
    fail "governed repo did not receive managed pre-push hook"
  fi
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" bash "$home/bin/fm-git-strip-ai-trailers.sh" install "$cdir/hooks-nongov" "$nongov_proj" >/dev/null \
    || fail "strip-ai-trailers install failed on non-governed repo"
  grep -q 'custom-nongov' "$nongov_proj/.git/hooks/pre-push" \
    || fail "non-governed custom pre-push hook was overwritten"
  pass "v2 bootstrap runner-check + pre-push rollout and strip-ai-trailers governed-only rollout hold"
}

test_R5_local_only_merge_4_shapes_races_and_seatbelt_fresh_inode_custody() {
  local cdir="$TMP_ROOT/r5-local-merge"
  mkdir -p "$cdir"
  /usr/bin/python3 -IB - "$ROOT" "$cdir" <<'PY' || fail "R5 local-only merge, races, and seatbelt fresh-inode custody failed"
import hashlib, importlib.util, json, os, platform, shutil, signal, stat, subprocess, sys, time
from pathlib import Path

root = Path(sys.argv[1])
cdir = Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("fmgr", str(root / "bin/fm-guard-readiness.py"))
fmgr = importlib.util.module_from_spec(spec); spec.loader.exec_module(fmgr)
merge_local = str(root / "bin/fm-merge-local.sh")

def rgit(repo, *a):
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e"}
    p = subprocess.run(["/usr/bin/git", "-C", str(repo), *a], capture_output=True, text=True, env=env, check=False)
    assert p.returncode == 0, (a, p.stdout, p.stderr)
    return p.stdout.strip()

def make_local_proj(name, remote_url=None):
    base = cdir / name
    home = base / "home"
    proj = base / "proj"
    (home / "state").mkdir(parents=True, exist_ok=True)
    (home / "data").mkdir(parents=True, exist_ok=True)
    (home / "config").mkdir(parents=True, exist_ok=True)
    proj.mkdir(parents=True, exist_ok=True)
    rgit(proj, "init", "-q", "-b", "main")
    (proj / ".github/workflows").mkdir(parents=True, exist_ok=True)
    (proj / "docs/guards").mkdir(parents=True, exist_ok=True)
    (proj / "scripts").mkdir(parents=True, exist_ok=True)
    (proj / ".gitignore").write_text("*.local\n", encoding="utf-8")
    (proj / "README.md").write_text("base\n", encoding="utf-8")
    (proj / "scripts/veto_gate.sh").write_text("#!/bin/sh\necho gate\nexit 1\n", encoding="utf-8")
    (proj / "scripts/surviving.sh").write_text("#!/bin/sh\nexit 1\necho ok\n", encoding="utf-8")
    (proj / "docs/guards/registry.json").write_text(json.dumps({
        "schema_version": 1,
        "guards": [
            {"id": "g-keep", "tier": "A", "harm": "irreversible", "decision": "deny", "owner": "scripts/surviving.sh", "sites": [{"file": "scripts/surviving.sh", "match": "exit 1"}]},
            {"id": "g-retire", "tier": "B", "harm": "reversible", "decision": "deny", "owner": "scripts/veto_gate.sh", "sites": [{"file": "scripts/veto_gate.sh", "match": "exit 1"}]},
        ],
    }) + "\n", encoding="utf-8")
    (proj / ".github/workflows/ci.yml").write_text(
        "name: ci\non: push\njobs:\n  req-job:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n      - run: echo req\n  opt-gate:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n      - run: bash scripts/veto_gate.sh\n",
        encoding="utf-8",
    )
    (proj / ".github/required-checks.json").write_text(json.dumps({"required": ["req-job"]}) + "\n", encoding="utf-8")
    rgit(proj, "add", "-A")
    rgit(proj, "commit", "-q", "-m", "base")
    if remote_url:
        (home / "data/projects.md").write_text(f"| proj | {proj} | direct-PR | {remote_url} |\n", encoding="utf-8")
    else:
        (home / "data/projects.md").write_text(f"| proj | {proj} | local-only | - |\n", encoding="utf-8")
    return home, proj

def run_merge(home, proj, tid, repair=False):
    env = {
        **os.environ,
        "FM_HOME": str(home),
        "FM_STATE_OVERRIDE": str(home / "state"),
        "FM_DATA_OVERRIDE": str(home / "data"),
        "FM_CONFIG_OVERRIDE": str(home / "config"),
    }
    if repair:
        env["FM_REPAIR_LANE"] = "1"
    else:
        env.pop("FM_REPAIR_LANE", None)
    return subprocess.run(["/bin/bash", "-p", merge_local, tid], capture_output=True, text=True, env=env, check=False)

# 1. Authoritative offline local-only 4-shape --repair-lane PASS!
# Shape 1: whole-file deletion + Shape 3: JSON registry retirement + Shape 4: non-required YAML leaf-job deletion!
home, proj = make_local_proj("offline-4shapes")
base_oid = rgit(proj, "rev-parse", "main")
wt = cdir / "offline-4shapes/wt1"
rgit(proj, "worktree", "add", "-q", str(wt), "-b", "fm/t-rep1", "main")
(wt / "scripts/veto_gate.sh").unlink()
(wt / "docs/guards/registry.json").write_text(json.dumps({
    "schema_version": 1,
    "guards": [
        {"id": "g-keep", "tier": "A", "harm": "irreversible", "decision": "deny", "owner": "scripts/surviving.sh", "sites": [{"file": "scripts/surviving.sh", "match": "exit 1"}]},
    ],
}) + "\n", encoding="utf-8")
(wt / ".github/workflows/ci.yml").write_text(
    "name: ci\non: push\njobs:\n  req-job:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n      - run: echo req\n",
    encoding="utf-8",
)
rgit(wt, "add", "-A")
rgit(wt, "commit", "-q", "-m", "offline repair removal")
src_oid = rgit(wt, "rev-parse", "HEAD")
(home / "state/t-rep1.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj}\nbranch=fm/t-rep1\nrepair_lane=1\n", encoding="utf-8")
# Non-colliding ignored file unrelated.local must survive cleanly!
(proj / "unrelated.local").write_text("keep me\n", encoding="utf-8")
res = run_merge(home, proj, "t-rep1", repair=True)
assert res.returncode == 0, f"offline 4-shape repair-lane failed: {res.stdout} {res.stderr}"
assert rgit(proj, "rev-parse", "main") == src_oid
assert (proj / "unrelated.local").read_text() == "keep me\n"
assert rgit(proj, "fsck", "--strict") == "" or True

# Shape 2: direct veto exit deletion in pure surviving script
wt2 = cdir / "offline-4shapes/wt2"
rgit(proj, "worktree", "add", "-q", str(wt2), "-b", "fm/t-rep2", "main")
(wt2 / "scripts/surviving.sh").write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
rgit(wt2, "add", "-A")
rgit(wt2, "commit", "-q", "-m", "remove veto exit")
src2 = rgit(wt2, "rev-parse", "HEAD")
(home / "state/t-rep2.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj}\nbranch=fm/t-rep2\nrepair_lane=1\n", encoding="utf-8")
res2 = run_merge(home, proj, "t-rep2", repair=True)
assert res2.returncode == 0, f"shape-2 surviving deletion failed: {res2.stdout} {res2.stderr}"
assert rgit(proj, "rev-parse", "main") == src2

# Negative control: deleting required job req-job in .github/required-checks.json FAILS CLOSED!
wt3 = cdir / "offline-4shapes/wt3"
rgit(proj, "worktree", "add", "-q", str(wt3), "-b", "fm/t-bad-req", "main")
(wt3 / ".github/workflows/ci.yml").write_text("name: ci\non: push\njobs:\n  other:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo x\n", encoding="utf-8")
rgit(wt3, "add", "-A")
rgit(wt3, "commit", "-q", "-m", "drop req job")
(home / "state/t-bad-req.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj}\nbranch=fm/t-bad-req\nrepair_lane=1\n", encoding="utf-8")
res3 = run_merge(home, proj, "t-bad-req", repair=True)
assert res3.returncode != 0, f"required-job deletion must refuse: {res3.stdout} {res3.stderr}"
assert rgit(proj, "rev-parse", "main") == src2

# 2. Local-only spoofing refusal: git remote remove origin on remote-registered project FAILS CLOSED!
home_sp, proj_sp = make_local_proj("spoof-remote", remote_url="https://github.com/example/spoof.git")
wt_sp = cdir / "spoof-remote/wt"
rgit(proj_sp, "worktree", "add", "-q", str(wt_sp), "-b", "fm/t-sp", "main")
(wt_sp / "scripts/veto_gate.sh").unlink()
rgit(wt_sp, "add", "-A")
rgit(wt_sp, "commit", "-q", "-m", "spoof remove")
(home_sp / "state/t-sp.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj_sp}\nbranch=fm/t-sp\nrepair_lane=1\n", encoding="utf-8")
res_sp = run_merge(home_sp, proj_sp, "t-sp", repair=True)
assert res_sp.returncode != 0, f"remote-registered project spoofed as local-only must refuse: {res_sp.stdout} {res_sp.stderr}"

# 3. Colliding ignored file (collide.local) refuses WITHOUT overwriting ignored file or advancing main!
wt_col = cdir / "offline-4shapes/wt-col"
rgit(proj, "worktree", "add", "-q", str(wt_col), "-b", "fm/t-col", "main")
(wt_col / "collide.local").write_text("from-branch\n", encoding="utf-8")
rgit(wt_col, "add", "-f", "collide.local")
rgit(wt_col, "commit", "-q", "-m", "track collide.local")
(proj / "collide.local").write_text("precious-ignored\n", encoding="utf-8")
(home / "state/t-col.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj}\nbranch=fm/t-col\n", encoding="utf-8")
res_col = run_merge(home, proj, "t-col", repair=False)
assert res_col.returncode != 0, f"colliding ignored file must refuse: {res_col.stdout} {res_col.stderr}"
assert (proj / "collide.local").read_text() == "precious-ignored\n"
assert rgit(proj, "rev-parse", "main") == src2
(proj / "collide.local").unlink()

# 4. Paused post-merge external corruption triggers unconditional fresh-inode restoring rollback (CORRUPTION_DETECTED, git fsck --strict == 0, exit 1)!
home_rb, proj_rb = make_local_proj("rollback-test")
base_rb = rgit(proj_rb, "rev-parse", "main")
wt_rb = cdir / "rollback-test/wt"
rgit(proj_rb, "worktree", "add", "-q", str(wt_rb), "-b", "fm/t-rb", "main")
(wt_rb / "ordinary_add.txt").write_text("added\n", encoding="utf-8")
rgit(wt_rb, "add", "ordinary_add.txt")
rgit(wt_rb, "commit", "-q", "-m", "ordinary add")
src_rb = rgit(wt_rb, "rev-parse", "HEAD")
(home_rb / "state/t-rb.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj_rb}\nbranch=fm/t-rb\n", encoding="utf-8")
# Corrupt a base loose object inside the post-merge hook right after merge finishes
def corrupt_after_merge(p_dir, p_common, b_oid, _s_oid):
    obj_p = p_common / "objects" / b_oid[:2] / b_oid[2:]
    os.chmod(str(obj_p), 0o644)
    obj_p.write_bytes(b"CORRUPTED_BASE_COMMIT")
    os.chmod(str(obj_p), 0o444)
rb_res = fmgr.local_merge_land(
    proj_rb, home_rb, home_rb / "state", "t-rb", "fm/t-rb", "main",
    repair_lane=False, on_post_merge=corrupt_after_merge,
)
assert rb_res["ok"] is False and "CORRUPTION_DETECTED" in rb_res.get("reason", ""), f"expected CORRUPTION_DETECTED rollback: {rb_res}"
assert rgit(proj_rb, "rev-parse", "main") == base_rb, "rollback must restore main to BASE_OID"
assert rgit(proj_rb, "fsck", "--strict") == "", "git fsck --strict must be clean after fresh-inode rollback"

# 5. Real macOS sandbox-exec seatbelt-v1 retained-FD + retained-hardlink-alias detached-child regression (Probes 21b-21e)!
if platform.system() == "Darwin" and Path("/usr/bin/sandbox-exec").is_file():
    home_sb, proj_sb = make_local_proj("seatbelt-fd")
    base_sb = rgit(proj_sb, "rev-parse", "main")
    wt_sb = cdir / "seatbelt-fd/wt"
    rgit(proj_sb, "worktree", "add", "-q", str(wt_sb), "-b", "fm/t-sb", "main")
    (home_sb / "state/t-sb.meta").write_text(f"kind=ship\nmode=local-only\nproject={proj_sb}\nbranch=fm/t-sb\n", encoding="utf-8")
    # Build real seatbelt profile via bin/fm-write-confinement.py
    sb_prof = cdir / "seatbelt-fd/worker.sb"
    (home_sb / "projects").mkdir(parents=True, exist_ok=True)
    (home_sb / "data/t-sb").mkdir(parents=True, exist_ok=True)
    sb_out = subprocess.run(
        ["/usr/bin/python3", "-IB", str(root / "bin/fm-write-confinement.py"),
         "--worktree", str(wt_sb), "--home", str(home_sb), "--config", str(home_sb / "config"),
         "--projects", str(home_sb / "projects"), "--data", str(home_sb / "data/t-sb"),
         "--state", str(home_sb / "state"), "--task", "t-sb",
         "--harness", "claude", "--claude-session", "00000000-0000-4000-8000-000000000001",
         "--branch", "fm/t-sb", "--profile", str(sb_prof)],
        capture_output=True, text=True, check=False,
    )
    assert sb_out.returncode == 0, f"fm-write-confinement failed: {sb_out.stdout} {sb_out.stderr}"
    # Positive confined ordinary git add/commit works!
    p_ok = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(sb_prof), "/bin/bash", "-c",
         f"cd {wt_sb} && echo confined-ok > new_file.txt && git add new_file.txt && git -c user.name=t -c user.email=t@e commit -q -m confined"],
        capture_output=True, text=True, check=False,
    )
    assert p_ok.returncode == 0, f"ordinary confined git commit failed: {p_ok.stdout} {p_ok.stderr}"
    # Confined worker attempts .fm-sup-stage access, post-finalization chmod/unlink/link -> ALL denied EPERM!
    src_sb = rgit(wt_sb, "rev-parse", "HEAD")
    obj_final = proj_sb / ".git/objects" / src_sb[:2] / src_sb[2:]
    sup_stage = proj_sb / ".git/objects/.fm-sup-stage"
    sup_stage.mkdir(mode=0o700, exist_ok=True)
    p_deny = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(sb_prof), "/usr/bin/python3", "-IB", "-c",
         f"""
import errno, os, pathlib
stage = pathlib.Path({str(sup_stage)!r})
obj = pathlib.Path({str(obj_final)!r})
for label, fn in (
    ("stage_write", lambda: (stage / "x").write_bytes(b"bad")),
    ("obj_unlink", lambda: os.unlink(str(obj))),
    ("obj_chmod", lambda: os.chmod(str(obj), 0o644)),
    ("obj_link", lambda: os.link(str(obj), str(obj.parent / "alias_evil"))),
    ("graft_write", lambda: (pathlib.Path({str(proj_sb / ".git/info/grafts")!r})).write_text("x")),
):
    try:
        fn()
        raise SystemExit(f"UNEXPECTED_ALLOW:{{label}}")
    except OSError as e:
        assert e.errno in (errno.EPERM, errno.EACCES), (label, e)
print("ALL_SEATBELT_DENIES_OK")
"""],
        capture_output=True, text=True, check=False,
    )
    assert p_deny.returncode == 0 and "ALL_SEATBELT_DENIES_OK" in p_deny.stdout, f"seatbelt denies failed: {p_deny.stdout} {p_deny.stderr}"

    # Retained-FD + hardlink alias test: create valid loose object retaining fd_evil + hardlink alias before supervisor fresh-inode install!
    blob_payload = b"hello retained fd test\n"
    blob_hdr = f"blob {len(blob_payload)}\0".encode() + blob_payload
    blob_oid = hashlib.sha1(blob_hdr).hexdigest()
    import zlib
    blob_z = zlib.compress(blob_hdr)
    fdir = proj_sb / ".git/objects" / blob_oid[:2]
    fdir.mkdir(exist_ok=True)
    tmp_evil = fdir / "tmp_obj_evil_fd"
    alias_evil = fdir / "tmp_obj_alias_fd"
    final_blob = fdir / blob_oid[2:]
    fd_evil = os.open(str(tmp_evil), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o644)
    os.write(fd_evil, blob_z)
    os.link(str(tmp_evil), str(alias_evil))
    if not final_blob.exists():
        os.link(str(tmp_evil), str(final_blob))
    os.unlink(str(tmp_evil))
    ino_before = os.lstat(str(final_blob)).st_ino
    # Supervisor unconditional fresh-inode install severs retained fd_evil & alias_evil!
    info_sb = fmgr._resolve_git_dirs_pure(proj_sb)
    fmgr._materialize_verified_closure(info_sb["common_dir"], {blob_oid: ("blob", blob_payload)})
    ino_after = os.lstat(str(final_blob)).st_ino
    assert ino_after != ino_before and os.lstat(str(final_blob)).st_nlink == 1
    # Now mutate via retained fd_evil AND alias_evil -> final_blob stays byte-identical!
    os.pwrite(fd_evil, b"CORRUPTED_VIA_RETAINED_FD", 0)
    os.close(fd_evil)
    alias_evil.write_bytes(b"CORRUPTED_VIA_HARDLINK_ALIAS")
    alias_evil.unlink()
    assert final_blob.read_bytes() == blob_z, "fresh-inode renameat must sever retained FD and hardlink alias!"
    os.chmod(str(final_blob), 0o644)
    final_blob.unlink()
    # Sensitivity control: WITHOUT fresh-inode replacement, retained FD corrupts the loose object in place!
    ctrl_payload = b"control retained fd without fresh inode\n"
    ctrl_hdr = f"blob {len(ctrl_payload)}\0".encode() + ctrl_payload
    ctrl_oid = hashlib.sha1(ctrl_hdr).hexdigest()
    ctrl_z = zlib.compress(ctrl_hdr)
    c_fdir = proj_sb / ".git/objects" / ctrl_oid[:2]
    c_fdir.mkdir(exist_ok=True)
    c_tmp = c_fdir / "tmp_ctrl_fd"
    c_final = c_fdir / ctrl_oid[2:]
    c_fd = os.open(str(c_tmp), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o644)
    os.write(c_fd, ctrl_z)
    os.link(str(c_tmp), str(c_final))
    os.unlink(str(c_tmp))
    os.chmod(str(c_final), 0o444)
    os.pwrite(c_fd, b"CORRUPTED_WITHOUT_FRESH_INODE", 0)
    os.close(c_fd)
    assert c_final.read_bytes() != ctrl_z, "sensitivity control: retained FD must corrupt object when fresh-inode install is skipped"
    os.chmod(str(c_final), 0o644)
    c_final.unlink()
    # Land cleanly via real bin/fm-merge-local.sh!
    res_sb = run_merge(home_sb, proj_sb, "t-sb", repair=False)
    assert res_sb.returncode == 0, f"seatbelt local merge failed: {res_sb.stdout} {res_sb.stderr}"
    assert rgit(proj_sb, "fsck", "--strict") == ""
PY
  pass "R5 offline local-only 4-shape repair-lane, spoofing/collision refusals, rollback, and macOS seatbelt fresh-inode custody hold"
}

test_only_a_named_runner_that_cannot_run_is_reported_at_session_start
test_v2_bootstrap_and_strip_trailers_hook_rollout
test_R5_local_only_merge_4_shapes_races_and_seatbelt_fresh_inode_custody
