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

test_invalid_inputs_fail_closed() {
  "$PY_BIN" - "$ROOT/bin" "$TMP_ROOT" <<'PY' || fail "fail-closed invalid-input checks failed"
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

sys.path.insert(0, sys.argv[1])
tmp = Path(sys.argv[2]) / "invalid"
tmp.mkdir(parents=True, exist_ok=True)

from fm_core import ProjectHooks, SafeIOError, atomic_write_bytes
from fm_workspace_custody_hygiene import archive_preserved_entries, audit_copy_hygiene

proj = tmp / "proj"
(proj / ".firstmate").mkdir(parents=True)
manifest = proj / ".firstmate" / "project-hooks.json"

for body in (b"{not json", b"[]", b'{"slot_provisioner": 7}'):
    manifest.write_bytes(body)
    try:
        ProjectHooks.for_project(proj)
        raise AssertionError("a malformed project hook manifest was accepted: %r" % body)
    except (ValueError, SafeIOError):
        pass
manifest.unlink()
(proj / ".firstmate" / "real-hooks.json").write_text("{}", encoding="utf-8")
os.symlink(str(proj / ".firstmate" / "real-hooks.json"), str(manifest))
try:
    ProjectHooks.for_project(proj)
    raise AssertionError("a symlinked project hook manifest was accepted")
except SafeIOError:
    pass
manifest.unlink()

fifo = tmp / "target.fifo"
os.mkfifo(str(fifo))
try:
    atomic_write_bytes(fifo, b"payload")
    raise AssertionError("an atomic write replaced a FIFO")
except SafeIOError as exc:
    assert exc.code == "non_regular_target_refused", exc.code
assert stat.S_ISFIFO(os.lstat(str(fifo)).st_mode), "the FIFO target was disturbed"

adir = tmp / "target.dir"
adir.mkdir()
try:
    atomic_write_bytes(adir, b"payload")
    raise AssertionError("an atomic write replaced a directory")
except SafeIOError as exc:
    assert exc.code == "non_regular_target_refused", exc.code
assert adir.is_dir(), "the directory target was disturbed"

copy = tmp / "copy"
subprocess.run(["git", "init", "-q", str(copy)], check=True)
(copy / ".gitignore").write_text(".claude/\n.opencode/\ndata/\nstate/\n", encoding="utf-8")
for rel in (".claude", ".opencode", "data", "state"):
    (copy / rel).mkdir()
    os.symlink("/nonexistent", str(copy / rel / "link"))
blocked = audit_copy_hygiene(copy)
assert blocked.verdict == "keep" and "symlink" in blocked.reason, blocked
os.unlink(str(copy / ".claude" / "link"))
os.symlink(str(tmp / "missing-target"), str(copy / ".claude" / "commit-intent.json"))
scratch = audit_copy_hygiene(copy)
assert scratch.verdict == "keep", scratch  # the other three symlinks still keep it

src = tmp / "src"
(src / ".claude" / "bug-evidence").mkdir(parents=True)
(src / ".claude" / "bug-evidence" / "proof.txt").write_text("bytes\n", encoding="utf-8")
dest = tmp / "dest"
ok, err = archive_preserved_entries(src, [".claude/bug-evidence"], dest)
assert ok and (dest / ".claude" / "bug-evidence" / "proof.txt").read_text(encoding="utf-8") == "bytes\n", err

missing = tmp / "missing"
(missing / ".claude").mkdir(parents=True)
ok, err = archive_preserved_entries(missing, [".claude/absent.txt"], tmp / "dest2")
assert not ok and "does not exist" in err, (ok, err)

linked = tmp / "linked"
(linked / ".claude").mkdir(parents=True)
(linked / ".claude" / "real.txt").write_text("real\n", encoding="utf-8")
os.symlink(str(linked / ".claude" / "real.txt"), str(linked / ".claude" / "link.txt"))
ok, err = archive_preserved_entries(linked, [".claude/link.txt"], tmp / "dest3")
assert not ok and "symlink" in err, (ok, err)
ok, err = archive_preserved_entries(linked, [".claude"], tmp / "dest4")
assert not ok and "symlink" in err, (ok, err)

staging = tmp / "staging"
(staging / ".claude").mkdir(parents=True)
(staging / "victim.txt").write_text("victim\n", encoding="utf-8")
os.symlink(str(staging / "victim.txt"), str(staging / ".claude" / "bug-evidence"))
ok, err = archive_preserved_entries(src, [".claude/bug-evidence"], staging)
assert not ok and "symlink" in err, (ok, err)
assert (staging / "victim.txt").read_text(encoding="utf-8") == "victim\n"
PY
  pass "malformed manifests, non-regular atomic targets, symlinked preservation, and unreadable paths fail closed"
}

test_framed_outputs_and_lsof_table() {
  "$PY_BIN" - "$ROOT/bin" "$TMP_ROOT" <<'PY' || fail "framed-output and lsof checks failed"
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

sys.path.insert(0, sys.argv[1])
tmp = Path(sys.argv[2]) / "framing"
tmp.mkdir(parents=True, exist_ok=True)
cli = str(Path(sys.argv[1]) / "fm_workspace_custody.py")
copy = tmp / "copy"
subprocess.run(["git", "init", "-q", str(copy)], check=True)
(copy / ".gitignore").write_text(".venv/\n", encoding="utf-8")
(copy / ".venv").mkdir()
(copy / ".venv" / "x").write_text("x\n", encoding="utf-8")
(copy / "intent.json").write_text("{}", encoding="utf-8")
meta = tmp / "t.meta"
meta.write_text("kind=ship\n", encoding="utf-8")

commands = [
    ["audit-hygiene", "--lines", "--copy", str(copy)],
    ["preserve-entries", "--lines", "--copy", str(copy), "--dest", str(tmp / "d"), ".venv/x"],
    ["check-commit-intent", "--lines", "--path", str(copy / "intent.json")],
    ["find-nested", "--lines", "--copy", str(copy)],
    ["prove-git", "--lines", "--copy", str(copy), "--nofetch"],
    ["pane-agent-gone", "--lines", "--meta", str(meta)],
    ["prove-pane-idle", "--lines", "--copy", str(copy), "--pane-pid", ""],
    ["prove-unused", "--lines", "--copy", str(copy), "--pane-pid", ""],
    ["end-pane-shell", "--lines", "--shell-pid", "999999", "--pane-pid", "1", "--copy", str(copy), "--wait-secs", "0"],
]
for cmd in commands:
    res = subprocess.run([sys.executable, cli] + cmd, capture_output=True, text=True, check=False)
    assert res.returncode == 0, (cmd, res.returncode, res.stderr)
    lines = res.stdout.splitlines()
    assert lines, (cmd, "no output")
    assert lines[-1] == "END_FRAME:%d" % (len(lines) - 1), (cmd, lines)

from fm_workspace_custody_treehouse import prove_copy_unused

fake = tmp / "fakebin"
fake.mkdir()
old_path = os.environ.get("PATH", "")
os.environ["PATH"] = str(fake)
try:
    verdict, reason, shell_pid = prove_copy_unused(copy, Path(sys.argv[1]))
    assert verdict == "keep" and "lsof is not installed" in reason, (verdict, reason)
finally:
    os.environ["PATH"] = old_path

(fake / "lsof").write_text("#!/bin/sh\nprintf '1\\n'\nexit 1\n", encoding="utf-8")
os.chmod(str(fake / "lsof"), 0o755)
os.environ["PATH"] = str(fake) + os.pathsep + old_path
try:
    verdict, reason, shell_pid = prove_copy_unused(copy, Path(sys.argv[1]))
    assert shell_pid is None, (verdict, reason, shell_pid)
finally:
    os.environ["PATH"] = old_path
PY
  pass "all nine --lines subcommands frame complete output and lsof fails closed on missing or output-bearing exit 1"
}

test_fm_core_primitives_and_project_hooks
test_unified_copy_hygiene_and_landed_proof
test_invalid_inputs_fail_closed
test_framed_outputs_and_lsof_table
echo "PASS: all fm-workspace-custody-unified tests passed"
