#!/usr/bin/env bash
# Direct interface tests for fm_core primitives and unified WorkspaceCustody
# CopyHygiene, LandedWorkProof, and TreehouseAdapter / pane quiescence modules.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-workspace-custody-unified)
TMP_ROOT=$(mkdir -p "$TMP_ROOT" && cd "$TMP_ROOT" && pwd -P)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT
fm_git_identity

PY_BIN="${FM_TEST_PYTHON:-python3}"

test_fm_core_primitives_and_project_hooks() {
  "$PY_BIN" - "$ROOT/bin" "$TMP_ROOT" <<'PY' || fail "fm_core interface checks failed"
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, sys.argv[1])
tmp = Path(sys.argv[2]) / "core"
tmp.mkdir(parents=True, exist_ok=True)

from fm_core import (
    ProjectHooks,
    SafeIOError,
    atomic_write_bytes,
    is_strict_int,
    parse_pr_url,
    read_regular_bytes,
    read_task_meta,
)

assert is_strict_int(7) is True
assert is_strict_int(True) is False
assert is_strict_int(False) is False

reg = tmp / "task.meta"
atomic_write_bytes(
    reg,
    (
        b"# comment\n"
        b"kind=ship\n"
        b"mode=no-mistakes\n"
        b"herdr_session=default\n"
        b"herdr_pane_id=w1:p9\n"
        b"backend=herdr\n"
        b"prior_worktree=/pool/1\n"
        b"prior_worktree=/pool/2\n"
    ),
)
meta = read_task_meta(reg)
assert meta.get("kind") == "ship"
assert meta.get("mode") == "no-mistakes"
assert meta.normalized_mode == "direct-PR"
assert meta.backend == "herdr"
assert meta.target == "default:w1:p9"
assert meta.get_all("prior_worktree") == ("/pool/1", "/pool/2")

sym = tmp / "link.meta"
os.symlink(str(reg), str(sym))
try:
    read_regular_bytes(sym)
    raise AssertionError("symlink read must fail closed")
except SafeIOError:
    pass

gh = parse_pr_url("https://github.com/MrGTV-love/firstmate/pull/745")
assert gh is not None and gh.provider == "github" and gh.repo_path == "MrGTV-love/firstmate" and gh.number == 745
gl = parse_pr_url("https://gitlab.example.com/group/sub/repo/-/merge_requests/42")
assert gl is not None and gl.provider == "gitlab" and gl.repo_path == "group/sub/repo" and gl.number == 42
assert parse_pr_url("https://github.com/MrGTV-love/firstmate/issues/1") is None

proj = tmp / "proj"
(proj / ".firstmate").mkdir(parents=True)
atomic_write_bytes(
    proj / ".firstmate" / "project-hooks.json",
    json.dumps({"slot_provisioner": "bin/prov.py", "closeout_driver": "bin/close.py"}).encode("utf-8"),
)
hooks = ProjectHooks.for_project(proj)
assert hooks.slot_provisioner == "bin/prov.py"
assert hooks.closeout_driver == "bin/close.py"
assert hooks.commit_intent_path == ".claude/commit-intent.json"
PY
  pass "fm_core safe_io, TaskMeta (legacy mode=no-mistakes tolerance), parse_pr_url, and ProjectHooks pass"
}

test_unified_copy_hygiene_and_landed_proof() {
  "$PY_BIN" - "$ROOT/bin" "$TMP_ROOT" <<'PY' || fail "unified CopyHygiene and LandedWorkProof checks failed"
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, sys.argv[1])
tmp = Path(sys.argv[2]) / "hygiene"
tmp.mkdir(parents=True, exist_ok=True)

from fm_workspace_custody_hygiene import (
    archive_preserved_entries,
    audit_copy_hygiene,
    find_nested_copies,
    prove_copy_git,
)

def git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True)

origin = tmp / "origin.git"
subprocess.run(["git", "init", "--bare", "--quiet", "-b", "main", str(origin)], check=True)

seed = tmp / "seed"
subprocess.run(["git", "clone", "--quiet", str(origin), str(seed)], check=True)
git(seed, "config", "user.email", "test@example.com")
git(seed, "config", "user.name", "Test")
(seed / "README.md").write_text("base\n", encoding="utf-8")
(seed / ".gitignore").write_text(".venv/\n.claude/\ndata/\nstate/\nprecious.local\n", encoding="utf-8")
git(seed, "add", "README.md", ".gitignore")
git(seed, "commit", "-q", "-m", "initial")
git(seed, "push", "-q", "-u", "origin", "main")

copy = tmp / "copy"
subprocess.run(["git", "clone", "--quiet", str(origin), str(copy)], check=True)
git(copy, "config", "user.email", "test@example.com")
git(copy, "config", "user.name", "Test")
git(copy, "checkout", "-q", "-b", "fm/task-1")
(copy / "feature.txt").write_text("shipped via squash\n", encoding="utf-8")
git(copy, "add", "feature.txt")
git(copy, "commit", "-q", "-m", "feature commit")

# Unlanded commit must refuse reclamation.
unlanded = prove_copy_git(copy, fetch=True, scope="all")
assert unlanded.verdict == "keep" and "not landed" in unlanded.reason, unlanded

# Squash-merge identical content onto origin/main under a distinct SHA.
(seed / "feature.txt").write_text("shipped via squash\n", encoding="utf-8")
git(seed, "add", "feature.txt")
git(seed, "commit", "-q", "-m", "squash landed (#99)")
git(seed, "push", "-q", "origin", "main")

landed = prove_copy_git(copy, fetch=True, scope="all")
assert landed.verdict == "ok", landed

# Populate scratch + runtime telemetry + preservable evidence -> ok with preserve list.
(copy / ".venv").mkdir()
(copy / ".venv" / "pyvenv.cfg").write_text("home = /usr/bin\n", encoding="utf-8")
(copy / "data").mkdir()
(copy / "data" / "command-durations.jsonl").write_text("{}\n", encoding="utf-8")
(copy / ".claude" / "bug-evidence").mkdir(parents=True)
(copy / ".claude" / "bug-evidence" / "proof.txt").write_text("evidence-bytes\n", encoding="utf-8")

audit = audit_copy_hygiene(copy, task_branch="fm/task-1")
assert audit.verdict == "ok" and audit.preserve == [".claude/bug-evidence"], audit

archive_dir = tmp / "archived"
ok, err = archive_preserved_entries(copy, audit.preserve, archive_dir)
assert ok and not err, err
assert (archive_dir / ".claude" / "bug-evidence" / "proof.txt").read_text(encoding="utf-8") == "evidence-bytes\n"
assert (archive_dir / "SHA256SUMS").is_file()

# Unknown ignored file must fail closed with keep verdict.
(copy / "precious.local").write_text("do not delete\n", encoding="utf-8")
blocked = audit_copy_hygiene(copy, task_branch="fm/task-1")
assert blocked.verdict == "keep" and "precious.local" in blocked.reason, blocked

# Nested clone inside scratch directory is discovered by find_nested_copies.
nested_dir = copy / ".venv" / "nested-repo"
subprocess.run(["git", "init", "-q", str(nested_dir)], check=True)
v, r, nested = find_nested_copies(copy)
assert v == "ok" and len(nested) == 1 and nested[0].endswith("nested-repo"), (v, r, nested)
PY
  pass "unified CopyHygiene, SHA-256 preservation, squash-merge LandedWorkProof, and nested-copy discovery pass"
}

test_fm_core_primitives_and_project_hooks
test_unified_copy_hygiene_and_landed_proof
echo "PASS: all fm-workspace-custody-unified tests passed"
