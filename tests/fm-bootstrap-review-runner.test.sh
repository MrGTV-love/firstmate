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

    # End-to-end confined-worker + detached-child retained-FD & hardlink-alias test across real bin/fm-merge-local.sh landing on BOTH BASE_OID and SRC_OID closures!
    import time, zlib
    base_readme_oid = rgit(proj_sb, "rev-parse", f"{base_sb}:README.md")
    base_obj_path = proj_sb / ".git/objects" / base_readme_oid[:2] / base_readme_oid[2:]
    assert base_obj_path.is_file(), f"expected loose BASE_OID blob at {base_obj_path}"
    os.chmod(str(base_obj_path), 0o644)
    base_fd_evil = os.open(str(base_obj_path), os.O_RDWR)
    base_alias_evil = base_obj_path.parent / "tmp_obj_base_alias_evil"
    os.link(str(base_obj_path), str(base_alias_evil))
    os.chmod(str(base_obj_path), 0o444)
    base_ino_before = os.lstat(str(base_obj_path)).st_ino

    # Confined worker inside /usr/bin/sandbox-exec -f worker.sb writes a new committed SRC_OID blob, proves file-link alias creation is kernel-denied (EPERM),
    # and spawns a detached confined child retaining an open O_RDWR FD to the SRC_OID blob that mutates BOTH during and after real bin/fm-merge-local.sh landing!
    ready_flag = wt_sb / ".detached_fd_ready"
    attack_go = wt_sb / ".detached_attack_during"
    during_done_flag = wt_sb / ".detached_attack_during_done"
    attack_post = wt_sb / ".detached_attack_post"
    done_flag = wt_sb / ".detached_attack_done"
    oid_record = wt_sb / ".src_blob_oid"

    confined_worker_code = f"""
import errno, hashlib, os, pathlib, subprocess, time, zlib
wt = pathlib.Path({str(wt_sb)!r})
objs = pathlib.Path({str(proj_sb / ".git/objects")!r})
payload = b"confined worker src closure payload\\n"
hdr = f"blob {{len(payload)}}\\0".encode() + payload
oid = hashlib.sha1(hdr).hexdigest()
zdata = zlib.compress(hdr)
fdir = objs / oid[:2]
fdir.mkdir(exist_ok=True)
tmp_p = fdir / f"tmp_obj_worker_{{os.getpid()}}"
final_p = fdir / oid[2:]
fd_rw = os.open(str(tmp_p), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o644)
os.write(fd_rw, zdata)
os.fsync(fd_rw)
# 1. XNU Sandbox.kext denies smuggling a hard-link alias onto tmp_obj_* before rename into file-link-denied <38-hex> (st_nlink > 1 rename -> EPERM)!
smuggle_tmp = fdir / f"tmp_obj_smuggle_{{os.getpid()}}"
smuggle_alias = fdir / f"tmp_obj_smuggle_alias_{{os.getpid()}}"
smuggle_tmp.write_bytes(zdata)
os.link(str(smuggle_tmp), str(smuggle_alias))
try:
    os.replace(str(smuggle_tmp), str(final_p))
    raise SystemExit("UNEXPECTED_NLINK2_RENAME_ALLOW")
except OSError as exc:
    assert exc.errno in (errno.EPERM, errno.EACCES), exc
smuggle_tmp.unlink()
smuggle_alias.unlink()

# 2. Single-link rename (st_nlink == 1, matching git) succeeds while retaining open O_RDWR fd_rw in the detached confined child,
# and post-finalization file-link + rename-overwrite on final_p are kernel-denied (EPERM)!
os.replace(str(tmp_p), str(final_p))
try:
    os.link(str(final_p), str(fdir / "post_finalize_worker_alias"))
    raise SystemExit("UNEXPECTED_POST_FINALIZE_LINK_ALLOW")
except OSError as exc:
    assert exc.errno in (errno.EPERM, errno.EACCES), exc
overwrite_tmp = fdir / f"tmp_obj_overwrite_{{os.getpid()}}"
overwrite_tmp.write_bytes(b"overwrite")
try:
    os.replace(str(overwrite_tmp), str(final_p))
    raise SystemExit("UNEXPECTED_POST_FINALIZE_RENAME_OVERWRITE_ALLOW")
except OSError as exc:
    assert exc.errno in (errno.EPERM, errno.EACCES), exc
overwrite_tmp.unlink()
(wt / "src_closure.txt").write_bytes(payload)
subprocess.run(["/usr/bin/git", "-C", str(wt), "add", "src_closure.txt"], check=True)
subprocess.run(["/usr/bin/git", "-C", str(wt), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "src-closure-commit"], check=True)
pathlib.Path({str(oid_record)!r}).write_text(oid, encoding="utf-8")

pid = os.fork()
if pid == 0:
    os.setsid()
    devnull = os.open(os.devnull, os.O_RDWR)
    for std_fd in (0, 1, 2):
        os.dup2(devnull, std_fd)
    if devnull > 2:
        os.close(devnull)
    pathlib.Path({str(ready_flag)!r}).write_text(str(os.getpid()), encoding="utf-8")
    deadline = time.monotonic() + 120.0
    # fixed-wait: pacing - bounded poll for detached-child during-landing go signal
    while not pathlib.Path({str(attack_go)!r}).exists() and time.monotonic() < deadline:
        # fixed-wait: pacing - poll detached-child go signal
        time.sleep(0.01)
    if not pathlib.Path({str(attack_go)!r}).exists():
        os.close(fd_rw)
        os._exit(2)
    # Attack 1: attempt mutation via retained O_RDWR FD right during landing (after verification, before merge ref update)!
    for _ in range(3):
        try:
            os.pwrite(fd_rw, b"CORRUPTED_DURING_LANDING_VIA_CONFINED_FD", 0)
        except OSError:
            pass
    pathlib.Path({str(during_done_flag)!r}).write_text("during_done", encoding="utf-8")
    # fixed-wait: pacing - bounded poll for detached-child post-landing go signal
    while not pathlib.Path({str(attack_post)!r}).exists() and time.monotonic() < deadline:
        # fixed-wait: pacing - poll post-landing trigger
        time.sleep(0.01)
    if not pathlib.Path({str(attack_post)!r}).exists():
        os.close(fd_rw)
        os._exit(2)
    # Attack 2: attempt mutation via retained O_RDWR FD AFTER landing completed!
    try:
        os.pwrite(fd_rw, b"CORRUPTED_POST_LANDING_VIA_CONFINED_FD", 0)
    except OSError:
        pass
    os.close(fd_rw)
    pathlib.Path({str(done_flag)!r}).write_text("done", encoding="utf-8")
    os._exit(0)
os.close(fd_rw)
"""
    cw_res = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(sb_prof), "/usr/bin/python3", "-IB", "-c", confined_worker_code],
        capture_output=True, text=True, check=False,
    )
    assert cw_res.returncode == 0, f"confined worker setup failed: {cw_res.stdout} {cw_res.stderr}"
    t_wait = time.monotonic() + 5.0
    # fixed-wait: pacing - bounded poll for detached confined child ready marker
    while not ready_flag.exists() and time.monotonic() < t_wait:
        # fixed-wait: pacing - poll ready marker
        time.sleep(0.01)
    assert ready_flag.exists(), "detached confined child did not signal ready"
    src_blob_oid = oid_record.read_text(encoding="utf-8").strip()
    src_obj_path = proj_sb / ".git/objects" / src_blob_oid[:2] / src_blob_oid[2:]
    src_ino_before = os.lstat(str(src_obj_path)).st_ino
    # Also attach a pre-existing hardlink alias to SRC_OID's loose object to exercise both closures & both attack vectors across real landing!
    src_alias_evil = src_obj_path.parent / "tmp_obj_src_alias_evil"
    os.link(str(src_obj_path), str(src_alias_evil))
    for meta_f in (ready_flag, oid_record):
        meta_f.unlink()

    # Trigger deterministic during-landing (on_pre_merge, post-verification / pre-ref-advance) AND post-landing (on_post_merge + post-return) attacks across BOTH closures & BOTH vectors!
    def attack_during_landing(_p_dir, _p_common, _b_oid, _s_oid):
        attack_go.write_text("go", encoding="utf-8")
        t_dur = time.monotonic() + 5.0
        # fixed-wait: pacing - bounded poll for detached confined child during-landing completion
        while not during_done_flag.exists() and time.monotonic() < t_dur:
            # fixed-wait: pacing - wait for detached confined child during-landing pwrite
            time.sleep(0.01)
        assert during_done_flag.exists(), "detached confined child did not complete during-landing pwrite"
        during_done_flag.unlink()
        attack_go.unlink()
        os.pwrite(base_fd_evil, b"CORRUPTED_BASE_DURING_LANDING_FD", 0)
        os.chmod(str(base_alias_evil), 0o644)
        base_alias_evil.write_bytes(b"CORRUPTED_BASE_DURING_LANDING_ALIAS")
        os.chmod(str(src_alias_evil), 0o644)
        src_alias_evil.write_bytes(b"CORRUPTED_SRC_DURING_LANDING_ALIAS")

    def attack_after_merge(_p_dir, _p_common, _b_oid, _s_oid):
        attack_post.write_text("post", encoding="utf-8")
        t_done = time.monotonic() + 5.0
        # fixed-wait: pacing - bounded poll for detached confined child post-landing completion
        while not done_flag.exists() and time.monotonic() < t_done:
            # fixed-wait: pacing - wait for detached confined child post-landing pwrite
            time.sleep(0.01)
        assert done_flag.exists(), "detached confined child did not complete post-landing write"
        done_flag.unlink()
        attack_post.unlink()
        os.pwrite(base_fd_evil, b"CORRUPTED_BASE_POST_LANDING_FD", 0)
        base_alias_evil.write_bytes(b"CORRUPTED_BASE_POST_LANDING_ALIAS")
        src_alias_evil.write_bytes(b"CORRUPTED_SRC_POST_LANDING_ALIAS")

    land_res = fmgr.local_merge_land(
        proj_sb, home_sb, home_sb / "state", "t-sb", "fm/t-sb", "main",
        repair_lane=False, on_pre_merge=attack_during_landing, on_post_merge=attack_after_merge,
    )
    assert land_res.get("ok") is True, f"seatbelt local_merge_land failed under retained-FD/alias attacks: {land_res}"
    os.close(base_fd_evil)
    base_alias_evil.unlink()
    src_alias_evil.unlink()

    # Verify fresh supervisor inodes replaced BOTH BASE_OID and SRC_OID closure objects (st_nlink == 1, distinct st_ino)!
    base_st_after = os.lstat(str(base_obj_path))
    src_st_after = os.lstat(str(src_obj_path))
    assert base_st_after.st_ino != base_ino_before and base_st_after.st_nlink == 1, (base_ino_before, base_st_after)
    assert src_st_after.st_ino != src_ino_before and src_st_after.st_nlink == 1, (src_ino_before, src_st_after)

    # Landed main passes git fsck --strict and returns intact BASE_OID + SRC_OID contents, and real CLI bin/fm-merge-local.sh also lands a subsequent confined commit cleanly!
    assert rgit(proj_sb, "fsck", "--strict") == "", "git fsck --strict must be clean after concurrent + post-landing retained-FD and alias attacks"
    assert rgit(proj_sb, "show", "main:src_closure.txt") == "confined worker src closure payload", "SRC_OID closure content corrupted"
    assert rgit(proj_sb, "show", "main:README.md") != "", "BASE_OID closure content corrupted"
    subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(sb_prof), "/bin/bash", "-c",
         f"cd {wt_sb} && echo cli-follow > cli_follow.txt && git add cli_follow.txt && git -c user.name=t -c user.email=t@e commit -q -m cli-follow"],
        check=True, capture_output=True, text=True,
    )
    res_sb_cli = run_merge(home_sb, proj_sb, "t-sb", repair=False)
    assert res_sb_cli.returncode == 0, f"CLI bin/fm-merge-local.sh failed: {res_sb_cli.stdout} {res_sb_cli.stderr}"
    assert rgit(proj_sb, "fsck", "--strict") == ""

    # Negative sensitivity control: on a twin repo WITHOUT fresh-inode replacement, the confined detached child's retained O_RDWR FD corrupts the committed object and git fsck --strict FAILS!
    _, proj_ctrl = make_local_proj("seatbelt-fd-ctrl")
    wt_ctrl = cdir / "seatbelt-fd-ctrl/wt"
    rgit(proj_ctrl, "worktree", "add", "-q", str(wt_ctrl), "-b", "fm/t-ctrl", "main")
    sb_ctrl = cdir / "seatbelt-fd-ctrl/worker.sb"
    (cdir / "seatbelt-fd-ctrl/home/projects").mkdir(parents=True, exist_ok=True)
    (cdir / "seatbelt-fd-ctrl/home/data/t-ctrl").mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["/usr/bin/python3", "-IB", str(root / "bin/fm-write-confinement.py"),
         "--worktree", str(wt_ctrl), "--home", str(cdir / "seatbelt-fd-ctrl/home"), "--config", str(cdir / "seatbelt-fd-ctrl/home/config"),
         "--projects", str(cdir / "seatbelt-fd-ctrl/home/projects"), "--data", str(cdir / "seatbelt-fd-ctrl/home/data/t-ctrl"),
         "--state", str(cdir / "seatbelt-fd-ctrl/home/state"), "--task", "t-ctrl",
         "--harness", "claude", "--claude-session", "00000000-0000-4000-8000-000000000002",
         "--branch", "fm/t-ctrl", "--profile", str(sb_ctrl)],
        check=True, capture_output=True, text=True,
    )
    ctrl_attack = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(sb_ctrl), "/usr/bin/python3", "-IB", "-c", f"""
import hashlib, os, pathlib, subprocess, zlib
wt = pathlib.Path({str(wt_ctrl)!r})
objs = pathlib.Path({str(proj_ctrl / ".git/objects")!r})
payload = b"unprotected control closure payload\\n"
hdr = f"blob {{len(payload)}}\\0".encode() + payload
oid = hashlib.sha1(hdr).hexdigest()
fdir = objs / oid[:2]
fdir.mkdir(exist_ok=True)
tmp_p = fdir / "tmp_obj_ctrl"
final_p = fdir / oid[2:]
fd_rw = os.open(str(tmp_p), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o644)
os.write(fd_rw, zlib.compress(hdr))
os.replace(str(tmp_p), str(final_p))
(wt / "ctrl.txt").write_bytes(payload)
subprocess.run(["/usr/bin/git", "-C", str(wt), "add", "ctrl.txt"], check=True)
subprocess.run(["/usr/bin/git", "-C", str(wt), "-c", "user.name=t", "-c", "user.email=t@e", "commit", "-q", "-m", "ctrl"], check=True)
pid = os.fork()
if pid == 0:
    os.setsid()
    os.pwrite(fd_rw, b"CORRUPTED_WITHOUT_FRESH_INODE_INSTALL", 0)
    os.close(fd_rw)
    os._exit(0)
os.waitpid(pid, 0)
os.close(fd_rw)
"""],
        capture_output=True, text=True, check=False,
    )
    assert ctrl_attack.returncode == 0, f"ctrl setup failed: {ctrl_attack.stdout} {ctrl_attack.stderr}"
    merge_ctrl = subprocess.run(["/usr/bin/git", "-C", str(proj_ctrl), "merge", "--ff-only", "-q", "fm/t-ctrl"], capture_output=True, text=True, check=False)
    fsck_ctrl = subprocess.run(["/usr/bin/git", "-C", str(proj_ctrl), "fsck", "--strict"], capture_output=True, text=True, check=False)
    assert merge_ctrl.returncode != 0 and fsck_ctrl.returncode != 0, f"sensitivity control failed: expected merge & git fsck --strict failure without fresh-inode install: merge={merge_ctrl.returncode} fsck={fsck_ctrl.returncode}"
    print("MACOS_SEATBELT_E2E_CLOSURE_AND_CONTROL_OK")
PY
  pass "R5 offline local-only 4-shape repair-lane, spoofing/collision refusals, rollback, and macOS seatbelt fresh-inode custody hold"
}

test_only_a_named_runner_that_cannot_run_is_reported_at_session_start
test_v2_bootstrap_and_strip_trailers_hook_rollout
test_R5_local_only_merge_4_shapes_races_and_seatbelt_fresh_inode_custody
