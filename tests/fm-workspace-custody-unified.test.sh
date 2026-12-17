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
from fm_core.task_meta import parse_strict_meta_int
meta_int_file = tmp / "ints.meta"
meta_int_file.write_text("attempt_gen=3\nbad_bool=true\nbad_float=1.5\n", encoding="utf-8")
tm_ints = read_task_meta(meta_int_file)
assert tm_ints.get_int("attempt_gen") == 3
assert tm_ints.get_int("missing_key", 0) == 0
for bad_val in (True, False, "true", "false", "1.5"):
    try:
        parse_strict_meta_int(bad_val)
        raise AssertionError(f"expected ValueError for {bad_val!r}")
    except ValueError:
        pass
for bad_key in ("bad_bool", "bad_float"):
    try:
        tm_ints.get_int(bad_key)
        raise AssertionError(f"expected ValueError for {bad_key}")
    except ValueError:
        pass
try:
    tm_ints.get_int("missing_key", True)  # type: ignore[arg-type]
    raise AssertionError("boolean default must fail")
except ValueError:
    pass

# Exercise fm-voice-relay.py Credentials lazy asyncio.Lock() init outside an active event loop (Python 3.9.6 + 3.11+)
import asyncio
import importlib.util
vr_spec = importlib.util.spec_from_file_location("fm_voice_relay_mod", str(Path(sys.argv[1]) / "fm-voice-relay.py"))
assert vr_spec and vr_spec.loader
vr_mod = importlib.util.module_from_spec(vr_spec)
vr_spec.loader.exec_module(vr_mod)
creds_inst = vr_mod.Credentials(profile=None)
assert creds_inst._lock is None
creds_inst._creds = {"token": "stub"}
creds_inst._expires = 9999999999.0
async def _probe_voice_lock():
    got = await creds_inst.get()
    assert got == {"token": "stub"}
    assert isinstance(creds_inst._lock, asyncio.Lock)
asyncio.run(_probe_voice_lock())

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

# Symlinked staging destination itself whose target already has .claude/bug-evidence
ext_target = tmp / "external_real"
(ext_target / ".claude" / "bug-evidence").mkdir(parents=True)
(ext_target / ".claude" / "bug-evidence" / "proof.txt").write_text("external-untouched\n", encoding="utf-8")
sym_dest = tmp / "symlinked_dest"
os.symlink(str(ext_target), str(sym_dest))
ok, err = archive_preserved_entries(src, [".claude/bug-evidence"], sym_dest)
assert not ok and "symlink" in err, (ok, err)
assert (ext_target / ".claude" / "bug-evidence" / "proof.txt").read_text(encoding="utf-8") == "external-untouched\n"
assert not (ext_target / "SHA256SUMS").exists()

# Symlinked ancestor above a non-existent child dest_dir
ok, err = archive_preserved_entries(src, [".claude/bug-evidence"], sym_dest / "nested" / "stamp")
assert not ok and "symlink" in err, (ok, err)
assert (ext_target / ".claude" / "bug-evidence" / "proof.txt").read_text(encoding="utf-8") == "external-untouched\n"

# Finding 1: newline-bearing nested copy pathname fails closed without substituting space-named sibling
import shutil
from fm_workspace_custody_hygiene import audit_copy_hygiene, find_nested_copies
nl_root = tmp / "nl_outer"
subprocess.run(["git", "init", "-q", str(nl_root)], check=True)
(nl_root / ".gitignore").write_text(".tac/\n", encoding="utf-8")
space_clone = nl_root / ".tac" / "tmp" / "a b"
nl_clone = nl_root / ".tac" / "tmp" / "a\nb"
subprocess.run(["git", "init", "-q", str(space_clone)], check=True)
subprocess.run(["git", "init", "-q", str(nl_clone)], check=True)
(nl_clone / "unlanded.txt").write_text("precious\n", encoding="utf-8")
nv, nreason, nlist = find_nested_copies(nl_root)
assert nv == "keep" and "newline" in nreason and nlist == [], (nv, nreason, nlist)
# Legitimate nested copy without newline succeeds and preserves exact path identity
shutil.rmtree(nl_clone)
nv_ok, nreason_ok, nlist_ok = find_nested_copies(nl_root)
assert nv_ok == "ok" and nreason_ok == "" and len(nlist_ok) == 1 and nlist_ok[0].endswith("/.tac/tmp/a b"), (nv_ok, nlist_ok)

# Finding 3: symlink inside a scratch directory under .claude/.opencode/data/state keeps the copy,
# while a symlink at .claude/commit-intent.json remains allowed disposable scratch
scr_sym_repo = tmp / "scr_sym_repo"
subprocess.run(["git", "init", "-q", str(scr_sym_repo)], check=True)
(scr_sym_repo / ".gitignore").write_text(".claude/\n", encoding="utf-8")
(scr_sym_repo / ".claude" / "node_modules").mkdir(parents=True)
(scr_sym_repo / "target.txt").write_text("t\n", encoding="utf-8")
os.symlink(str(scr_sym_repo / "target.txt"), str(scr_sym_repo / ".claude" / "node_modules" / "link"))
hy_bad = audit_copy_hygiene(scr_sym_repo)
assert hy_bad.verdict == "keep" and ".claude/node_modules/link" in hy_bad.reason, hy_bad
os.unlink(str(scr_sym_repo / ".claude" / "node_modules" / "link"))
os.symlink(str(scr_sym_repo / "target.txt"), str(scr_sym_repo / ".claude" / "commit-intent.json"))
hy_ok = audit_copy_hygiene(scr_sym_repo)
assert hy_ok.verdict == "ok", hy_ok

# Nested symlink inside tooling scratch directory (state/extensions/omp-primary-watch/sub/link)
tool_sym_repo = tmp / "tool_sym_repo"
subprocess.run(["git", "init", "-q", str(tool_sym_repo)], check=True)
(tool_sym_repo / ".gitignore").write_text("state/\n", encoding="utf-8")
(tool_sym_repo / "state" / "extensions" / "omp-primary-watch" / "sub").mkdir(parents=True)
(tool_sym_repo / "target.txt").write_text("t\n", encoding="utf-8")
os.symlink(
    str(tool_sym_repo / "target.txt"),
    str(tool_sym_repo / "state" / "extensions" / "omp-primary-watch" / "sub" / "link"),
)
hy_tool_bad = audit_copy_hygiene(tool_sym_repo)
assert hy_tool_bad.verdict == "keep" and "state/extensions/omp-primary-watch/sub/link" in hy_tool_bad.reason, hy_tool_bad
os.unlink(str(tool_sym_repo / "state" / "extensions" / "omp-primary-watch" / "sub" / "link"))
(tool_sym_repo / "state" / "extensions" / "omp-primary-watch" / "sub" / "index.js").write_text("// ok\n", encoding="utf-8")
hy_tool_ok = audit_copy_hygiene(tool_sym_repo)
assert hy_tool_ok.verdict == "ok", hy_tool_ok

# Wrong destination content vs expected source SHA-256 fails closed
from fm_workspace_custody_hygiene import _write_regular_nofollow
bad_dst = tmp / "checksum_bad" / "file.txt"
try:
    _write_regular_nofollow(bad_dst, b"actual-bytes\n", "0" * 64)
    raise AssertionError("wrong SHA-256 must fail closed")
except SafeIOError as exc:
    assert exc.code == "checksum_mismatch", exc

# atomic_write_bytes opens temp file with O_NONBLOCK and verifies S_ISREG via fstat
import fm_core.safe_io as sio
seen_open_flags = []
real_open = sio.os.open
real_fstat = sio.os.fstat
def spy_open(p, flags, *a):
    seen_open_flags.append(flags)
    return real_open(p, flags, *a)
sio.os.open = spy_open
try:
    sio.atomic_write_bytes(tmp / "atomic_ok.txt", b"hello\n")
finally:
    sio.os.open = real_open
assert seen_open_flags and (seen_open_flags[-1] & os.O_NONBLOCK) != 0, seen_open_flags
assert (tmp / "atomic_ok.txt").read_bytes() == b"hello\n"

class FakeFifoStat:
    st_mode = stat.S_IFIFO | 0o600
sio.os.fstat = lambda _fd: FakeFifoStat()
try:
    try:
        sio.atomic_write_bytes(tmp / "atomic_ok.txt", b"overwrite-blocked\n")
        raise AssertionError("non-regular fstat on temp file must fail closed")
    except SafeIOError as exc:
        assert exc.code == "not_regular_temp", exc
finally:
    sio.os.fstat = real_fstat
assert (tmp / "atomic_ok.txt").read_bytes() == b"hello\n"
assert not list(tmp.glob(".atomic_ok.txt.tmp.*"))
PY
  pass "malformed manifests, non-regular atomic targets, symlinked destination roots/ancestors, and checksum mismatches fail closed"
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

# 1. Output-bearing lsof exit 1 (non-exempt PID 1) must refuse with verdict == "keep"
(fake / "lsof").write_text("#!/bin/sh\nprintf '1\\n'\nexit 1\n", encoding="utf-8")
os.chmod(str(fake / "lsof"), 0o755)
os.environ["PATH"] = str(fake) + os.pathsep + old_path
try:
    verdict, reason, shell_pid = prove_copy_unused(copy, Path(sys.argv[1]))
    assert verdict == "keep" and "process(es) inside" in reason and "1" in reason and shell_pid is None, (verdict, reason, shell_pid)
finally:
    os.environ["PATH"] = old_path

# 2. lsof exit 1 with empty stdout but leading-newline or CR-only stderr must fail closed
for err_payload in ("\\nlsof: warning: incomplete scan\\n", "\\r"):
    (fake / "lsof").write_text(f"#!/bin/sh\nprintf '{err_payload}' >&2\nexit 1\n", encoding="utf-8")
    os.chmod(str(fake / "lsof"), 0o755)
    os.environ["PATH"] = str(fake) + os.pathsep + old_path
    try:
        verdict, reason, shell_pid = prove_copy_unused(copy, Path(sys.argv[1]))
        assert verdict != "ok" and "failed" in reason and shell_pid is None, (err_payload, verdict, reason, shell_pid)
    finally:
        os.environ["PATH"] = old_path

# 3. Silent lsof exit 1 (empty stdout and empty stderr) means zero holders -> verdict == "ok"
(fake / "lsof").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
os.chmod(str(fake / "lsof"), 0o755)
os.environ["PATH"] = str(fake) + os.pathsep + old_path
try:
    verdict, reason, shell_pid = prove_copy_unused(copy, Path(sys.argv[1]))
    assert verdict == "ok" and reason == "" and shell_pid is None, (verdict, reason, shell_pid)
finally:
    os.environ["PATH"] = old_path
PY
  pass "all nine --lines subcommands frame complete output and lsof distinguishes silent exit 1 from PID-bearing or newline-stderr exit 1"
}

test_shell_callers_fail_closed_on_truncated_or_broken_helpers() {
  local cdir="$TMP_ROOT/caller-faults" copy="$TMP_ROOT/caller-faults/copy" state="$TMP_ROOT/caller-faults/state"
  local data="$TMP_ROOT/caller-faults/data" stub_bin="$TMP_ROOT/caller-faults/bin"
  mkdir -p "$copy/.claude/bug-evidence" "$state" "$data/t1" "$stub_bin"
  git -C "$copy" init -q
  printf 'evidence\n' > "$copy/.claude/bug-evidence/note.txt"
  printf 'kind=ship\nbackend=tmux\nwindow=firstmate:fm-t1\nworktree=%s\n' "$copy" > "$state/t1.meta"
  printf 'gen=-\n' > "$state/t1.control-exit"

  # Spawn a real sleep child so we can prove zero SIGHUP/termination signals are sent on any fault
  sleep 120 &
  local live_pid=$!
  # shellcheck disable=SC2064
  trap "kill '$live_pid' 2>/dev/null || true" RETURN

  cp -R "$ROOT/bin/"* "$stub_bin/"
  cat > "$stub_bin/treehouse" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$cdir/destroy.log"
exit 0
SH
  chmod +x "$stub_bin/treehouse"

  # Load real caller wrappers from bin/fm-merge-prune.sh inside stub_bin so BASH_SOURCE resolves sibling libs cleanly
  local mp_funcs="$stub_bin/mp_funcs.sh"
  sed '/^case "\${1:-}" in/,$d' "$stub_bin/fm-merge-prune.sh" > "$mp_funcs"

  # Positive control: with intact fm_workspace_custody.py, fm_mp_find_nested succeeds
  (
    set -u
    # shellcheck disable=SC1090
    source "$mp_funcs"
    fm_mp_find_nested "$copy"
  ) || fail "healthy fm_mp_find_nested control failed"

  local mode subcmd
  for mode in truncated broken; do
    for subcmd in audit-hygiene preserve-entries check-commit-intent find-nested prove-git pane-agent-gone prove-pane-idle prove-unused end-pane-shell; do
      if [ "$mode" = truncated ]; then
        cat > "$stub_bin/fm_workspace_custody.py" <<'PY'
import sys
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "check-commit-intent":
    sys.stdout.write('{"spent": true')  # truncated JSON / missing END_FRAME
elif cmd == "pane-agent-gone":
    sys.stdout.write("gone\n\n")  # missing END_FRAME:2
elif cmd == "prove-git":
    sys.stdout.write("ok\n\nabc\nmain\n")  # missing END_FRAME:4
elif cmd == "prove-unused":
    sys.stdout.write("ok\n\n\n")  # missing END_FRAME:3
else:
    sys.stdout.write("ok\n\n")  # missing END_FRAME:2
sys.exit(0)
PY
      else
        cat > "$stub_bin/fm_workspace_custody.py" <<'PY'
import sys
sys.stderr.write("simulated helper crash\n")
sys.exit(1)
PY
      fi
      chmod +x "$stub_bin/fm_workspace_custody.py"

      (
        set -u
        export CUSTODY_PY="$stub_bin/fm_workspace_custody.py"
        export FM_IDLE_REAP_LIB_DIR="$stub_bin"
        export FM_IDLE_REAP_MERGE_PRUNE=1
        # shellcheck disable=SC1090
        source "$mp_funcs"
        export CUSTODY_PY="$stub_bin/fm_workspace_custody.py"
        # shellcheck disable=SC1091
        source "$stub_bin/fm-idle-reap-lib.sh"
        export FM_IDLE_REAP_LIB_DIR="$stub_bin"
        case "$subcmd" in
          audit-hygiene) ! fm_mp_prove_ignored "$copy" ;;
          preserve-entries) ! fm_mp_preserve_one "$copy" ".claude/bug-evidence/note.txt" "$data/t1/preserved" ;;
          check-commit-intent)
            out=$(python3 "$CUSTODY_PY" check-commit-intent --lines --path "$copy/intent.json" 2>/dev/null || true)
            ! fm_mp_read_frame "$out"
            ;;
          find-nested) ! fm_mp_find_nested "$copy" ;;
          prove-git) ! fm_mp_prove_git "$copy" "" nofetch all ;;
          pane-agent-gone)
            ! fm_mp_pane_agent_gone "$state/t1.meta" "$live_pid" \
              && ! fm_idle_reap_exited_by_control "$state" t1
            ;;
          prove-pane-idle) ! fm_mp_prove_pane_idle "$copy" "$live_pid" "$state/t1.meta" require-agent-gone ;;
          prove-unused) ! fm_mp_prove_unused "$copy" "$live_pid" ;;
          end-pane-shell) ! fm_mp_end_pane_shell "$live_pid" "$live_pid" "$copy" 1 ;;
        esac
      ) || fail "caller for $subcmd did not fail closed on $mode output"

      [ -d "$copy" ] || fail "copy was removed during $mode fault on $subcmd"
      [ ! -s "$cdir/destroy.log" ] || fail "treehouse destroy was called on $mode $subcmd: $(cat "$cdir/destroy.log")"
      kill -0 "$live_pid" 2>/dev/null || fail "live process received unexpected signal during $mode fault on $subcmd"
    done
  done
  # Finding 2: preserve_all maps colliding nested relative paths a/b vs a__b injectively
  local inj_root="$cdir/inj_root" inj_dest="$cdir/inj_dest"
  mkdir -p "$inj_root/a/b/.claude/bug-evidence" "$inj_root/a__b/.claude/bug-evidence"
  git -C "$inj_root" init -q
  printf '.claude/\n' > "$inj_root/.gitignore"
  git -C "$inj_root/a/b" init -q
  git -C "$inj_root/a__b" init -q
  printf '.claude/\n' > "$inj_root/a/b/.gitignore"
  printf '.claude/\n' > "$inj_root/a__b/.gitignore"
  printf 'payload-slash\n' > "$inj_root/a/b/.claude/bug-evidence/proof.txt"
  printf 'payload-dunder\n' > "$inj_root/a__b/.claude/bug-evidence/proof.txt"
  cp "$ROOT/bin/fm_workspace_custody.py" "$stub_bin/fm_workspace_custody.py"
  chmod +x "$stub_bin/fm_workspace_custody.py"
  local real_inj
  real_inj=$(cd "$inj_root" && pwd -P)
  (
    set -u
    export CUSTODY_PY="$stub_bin/fm_workspace_custody.py"
    # shellcheck disable=SC1090
    source "$mp_funcs"
    export CUSTODY_PY="$stub_bin/fm_workspace_custody.py"
    # shellcheck disable=SC2034
    FM_MP_NESTED=("$real_inj/a/b" "$real_inj/a__b")
    preserve_all "$real_inj" "$inj_dest"
  ) || fail "preserve_all failed on sibling a/b and a__b nested copies"
  [ "$(cat "$inj_dest/nested-a__b/.claude/bug-evidence/proof.txt")" = "payload-slash" ] \
    || fail "a/b preserved payload missing or overwritten"
  [ "$(cat "$inj_dest/nested-a_u_ub/.claude/bug-evidence/proof.txt")" = "payload-dunder" ] \
    || fail "a__b preserved payload missing or overwritten"
  grep -q "  .claude/bug-evidence/proof.txt$" "$inj_dest/nested-a__b/SHA256SUMS" \
    || fail "SHA256SUMS manifest missing for nested-a__b"
  grep -q "  .claude/bug-evidence/proof.txt$" "$inj_dest/nested-a_u_ub/SHA256SUMS" \
    || fail "SHA256SUMS manifest missing for nested-a_u_ub"

  # Janitor (fm_janitor_pane_agent_gone & fm_janitor_tmux_pane_runs_launch) must reject
  # zero-exit empty/truncated output, while a red-witness unframed check falsely accepts
  cat > "$stub_bin/fm_workspace_custody.py" <<'PY'
import sys
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "pane-agent-gone":
    # Truncated exit 0 without END_FRAME:2
    sys.stdout.write("gone\n")
    sys.exit(0)
if cmd == "pane-tree":
    # Truncated exit 0 without END_FRAME
    sys.stdout.write("123 1\n")
    sys.exit(0)
sys.exit(1)
PY
  chmod +x "$stub_bin/fm_workspace_custody.py"
  (
    set -u
    # shellcheck disable=SC1091
    source "$stub_bin/fm-session-janitor-lib.sh"
    export FM_SESSION_JANITOR_LIB_DIR="$stub_bin"
    ! fm_janitor_pane_agent_gone "$state/t1.meta" \
      && ! fm_janitor_tmux_pane_runs_launch "$live_pid" "gen1" "$state/t1.meta"
  ) || fail "session janitor failed to reject zero-exit truncated pane-agent-gone / pane-tree output"

  # Red witness: an unframed caller trusting exit 0 alone falsely accepts the same stub
  if ! python3 "$stub_bin/fm_workspace_custody.py" pane-agent-gone --meta "$state/t1.meta" >/dev/null 2>&1; then
    fail "red witness stub did not exit 0"
  fi

  # End-to-end reclamation orchestration through real bin/fm-merge-prune.sh run:
  #   (a) legitimate symlink-free state/extensions/omp-primary-watch/sub/file.js -> reaps copy (destroy_calls == 1)
  #   (b) nested symlink state/extensions/omp-primary-watch/sub/link -> keeps copy (destroy_calls == 0)
  #   (c) truncated helper on prove-git / audit-hygiene / prove-unused -> keeps copy (destroy_calls == 0, live process unsignaled)
  (
    set -eu
    export FM_MERGE_PRUNE=1
    # shellcheck disable=SC2034
    NOW=$(date +%s)
    # shellcheck disable=SC2034
    OLD=$((NOW - 7200))
    # shellcheck disable=SC2034
    PR=https://github.com/acme/widget/pull/7
    BIN_DIR="$ROOT/bin"
    # shellcheck disable=SC2034
    WN=0
    # shellcheck disable=SC2034
    SCN_WHY=
    WORKER_PIDS=()
    cleanup_workers() {
      local pid kids
      for pid in ${WORKER_PIDS[@]+"${WORKER_PIDS[@]}"}; do
        kids=$(pgrep -P "$pid" 2>/dev/null || true)
        kill "$pid" 2>/dev/null || true
        # shellcheck disable=SC2086
        [ -z "$kids" ] || kill $kids 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
      done
      WORKER_PIDS=()
    }
    trap cleanup_workers EXIT
    # shellcheck disable=SC1091
    . "$ROOT/tests/fm-merge-prune-helpers.sh"
    # (a) Healthy tooling scratch directory reaps cleanly end-to-end
    make_world
    printf '%s\n' '/data/' '/state/' >> "$(git -C "$COPY" rev-parse --git-path info/exclude)"
    mkdir -p "$COPY/state/extensions/omp-primary-watch/sub"
    printf '// clean\n' > "$COPY/state/extensions/omp-primary-watch/sub/ext.js"
    printf 'task=t1\nhome=%s\n' "$HOME_DIR" > "$POOL/pool1/1/.fm-slot-owner"
    EXIT_WAIT=1 go || exit 11
    [ ! -e "$COPY" ] && [ "$(destroy_calls)" = 1 ] || exit 12

    # (b) Nested symlink inside state/extensions/omp-primary-watch/sub/link refuses destroy end-to-end
    make_world
    printf '%s\n' '/data/' '/state/' >> "$(git -C "$COPY" rev-parse --git-path info/exclude)"
    mkdir -p "$COPY/state/extensions/omp-primary-watch/sub"
    ln -s /nonexistent "$COPY/state/extensions/omp-primary-watch/sub/link"
    printf 'task=t1\nhome=%s\n' "$HOME_DIR" > "$POOL/pool1/1/.fm-slot-owner"
    EXIT_WAIT=1 go || true
    [ -e "$COPY" ] && [ "$(destroy_calls)" = 0 ] || exit 13

    # (c) End-to-end fm-merge-prune.sh run against truncated zero-exit helper keeps copy and sends zero SIGHUPs
    for fault_cmd in find-nested prove-git audit-hygiene prove-unused; do
      make_world
      use_pane_backend tmux
      start_pane "$COPY" bash "$W/bin/pane-idle" "$W/hold"
      printf 'task=t1\nhome=%s\n' "$HOME_DIR" > "$POOL/pool1/1/.fm-slot-owner"
      local_bin="$W/fault-bin-$fault_cmd"
      cp -R "$ROOT/bin" "$local_bin"
      cat > "$local_bin/fm_workspace_custody.py" <<PY
#!/usr/bin/env python3
import os, subprocess, sys
if len(sys.argv) > 1 and sys.argv[1] == "$fault_cmd":
    sys.stdout.write("ok\\n\\n")
    sys.exit(0)
real = os.path.join("$ROOT/bin", "fm_workspace_custody.py")
sys.exit(subprocess.call([sys.executable, real] + sys.argv[1:]))
PY
      chmod +x "$local_bin/fm_workspace_custody.py"
      BIN_DIR="$local_bin"
      EXIT_WAIT=1 go || true
      BIN_DIR="$ROOT/bin"
      [ -e "$COPY" ] && [ "$(destroy_calls)" = 0 ] || exit 14
      kill -0 "$PANE_CHILD" 2>/dev/null || exit 15
      cleanup_workers
    done

    # (d) Red witness: breaking fm_mp_read_frame's END_FRAME gate in fm-merge-prune.sh allows truncated output to destroy
    make_world
    printf 'task=t1\nhome=%s\n' "$HOME_DIR" > "$POOL/pool1/1/.fm-slot-owner"
    red_bin="$W/red-witness-bin"
    cp -R "$ROOT/bin" "$red_bin"
    python3 - "$red_bin/fm-merge-prune.sh" <<'PYRED'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = '[ "${FM_MP_FRAME[$((n - 1))]}" = "END_FRAME:$((n - 1))" ]'
assert s.count(old) == 1
p.write_text(s.replace(old, "true"), encoding="utf-8")
PYRED
    cat > "$red_bin/fm_workspace_custody.py" <<PYRED2
#!/usr/bin/env python3
import os, subprocess, sys
if len(sys.argv) > 1 and sys.argv[1] == "audit-hygiene":
    sys.stdout.write("ok\\n\\n\\nTRUNCATED_NO_END_FRAME\\n")
    sys.exit(0)
real = os.path.join("$ROOT/bin", "fm_workspace_custody.py")
sys.exit(subprocess.call([sys.executable, real] + sys.argv[1:]))
PYRED2
    chmod +x "$red_bin/fm_workspace_custody.py"
    BIN_DIR="$red_bin"
    EXIT_WAIT=1 go || true
    BIN_DIR="$ROOT/bin"
    [ "$(destroy_calls)" = 1 ] || exit 16
  ) || fail "end-to-end fm-merge-prune.sh reclamation tooling-symlink / caller-truncation checks failed (rc=$?)"

  kill "$live_pid" 2>/dev/null || true
  wait "$live_pid" 2>/dev/null || true
  pass "all nine gating subcommands, session-janitor framing, and end-to-end fm-merge-prune.sh reclamation fail closed on faults"
}

test_fm_core_primitives_and_project_hooks
test_unified_copy_hygiene_and_landed_proof
test_invalid_inputs_fail_closed
test_framed_outputs_and_lsof_table
test_shell_callers_fail_closed_on_truncated_or_broken_helpers
echo "PASS: all fm-workspace-custody-unified tests passed"
