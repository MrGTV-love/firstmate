#!/usr/bin/env bash
# Role confinement tests for --role {ship,spec,builder} across fm-write-confinement.py,
# fm-brief.sh, and fm-spawn.sh. Runs CLI/profile/symlink checks on all platforms and
# live macOS Seatbelt kernel probes on Darwin.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-write-confinement-role)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/config" "$HOME_DIR/projects" "$HOME_DIR/data/task" "$HOME_DIR/state"

# 1. fm-brief.sh --role validation and scaffold output
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" bad-role proj --mode direct-PR --role invalid >/dev/null 2>&1; then
  fail "fm-brief.sh accepted invalid --role"
fi
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" scout-role proj --scout --role builder >/dev/null 2>&1; then
  fail "fm-brief.sh accepted --role on --scout"
fi

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-ship proj --mode direct-PR --role ship >/dev/null
if grep -q '^Worker role:' "$HOME_DIR/data/role-ship/brief.md"; then
  fail "fm-brief.sh --role ship should preserve default brief without Worker role banner"
fi

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-builder proj --mode direct-PR --role builder >/dev/null
grep -q '^Worker role: builder$' "$HOME_DIR/data/role-builder/brief.md" || fail "builder brief missing Worker role: builder"

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-spec proj --mode direct-PR --role spec >/dev/null
grep -q '^Worker role: spec$' "$HOME_DIR/data/role-spec/brief.md" || fail "spec brief missing Worker role: spec"

# 2. fm-spawn.sh --role flag validation
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-spawn.sh" bad-role "$HOME_DIR/projects/proj" --mode direct-PR --yolo off --role bogus >/dev/null 2>&1; then
  fail "fm-spawn.sh accepted invalid --role"
fi
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-spawn.sh" scout-role "$HOME_DIR/projects/proj" --scout --role builder >/dev/null 2>&1; then
  fail "fm-spawn.sh accepted --role on --scout"
fi

# 3. fm-write-confinement.py profile generation, symlink/hard-link refusal, and Darwin kernel probes
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

repo = Path(sys.argv[1])
tmp = Path(sys.argv[2]).resolve()
home = tmp / "wc-home"
for sub in ("config", "projects", "data/task", "state"):
    (home / sub).mkdir(parents=True, exist_ok=True)

primary = home / "projects/demo"
wt = tmp / "wt-demo"
git_env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")

def git(*args):
    res = subprocess.run(["git", *args], capture_output=True, text=True, env=git_env)
    assert res.returncode == 0, f"git {args} failed: {res.stderr}"

git("init", "-q", "-b", "main", str(primary))
(primary / "README.md").write_text("demo\n")
git("-C", str(primary), "add", "README.md")
git("-C", str(primary), "-c", "user.name=Test", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "init")
git("-C", str(primary), "worktree", "add", "-q", "-b", "fm/task", str(wt))

for rel, content in (
    ("tests/existing.py", "assert True\n"),
    ("vernant_engine/tests/existing.py", "assert True\n"),
    ("vernant_engine/domain/core.py", "X = 1\n"),
    ("src/app.py", "Y = 2\n"),
    ("specs/existing.md", "# spec\n"),
    (".github/workflows/ci.yml", "name: ci\n"),
    ("scripts/ci/gate.py", "Z = 3\n"),
):
    p = wt / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content)

def build(role, profile_name):
    profile = tmp / profile_name
    cmd = [
        sys.executable, str(repo / "bin/fm-write-confinement.py"),
        "--worktree", str(wt), "--home", str(home),
        "--config", str(home / "config"), "--projects", str(home / "projects"),
        "--data", str(home / "data/task"), "--state", str(home / "state"),
        "--task", "task", "--branch", "fm/task", "--harness", "claude",
        "--claude-session", "11111111-2222-4333-8444-555555555555",
        "--role", role, "--profile", str(profile),
    ]
    return subprocess.run(cmd, capture_output=True, text=True, env=git_env), profile

for role in ("ship", "builder", "spec"):
    res, prof = build(role, f"{role}.sb")
    assert res.returncode == 0, f"build {role} failed: {res.stderr}"
    text = prof.read_text()
    if role == "builder":
        assert f'(deny file-write* (subpath "{wt}/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/vernant_engine/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/specs"))' in text
        assert f'(deny file-write* (subpath "{wt}/.github"))' in text
        assert f'(deny file-write* (subpath "{wt}/scripts/ci"))' in text
    elif role == "spec":
        assert f'(deny file-write* (subpath "{wt}/src"))' in text
        assert f'(deny file-write* (subpath "{wt}/vernant_engine"))' in text
        assert f'(allow file-write* (subpath "{wt}/vernant_engine/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/.github"))' in text
        assert f'(deny file-write* (subpath "{wt}/scripts/ci"))' in text

# Symlink escape refusals
shutil.rmtree(wt / "specs")
(wt / "specs").symlink_to(wt / "vernant_engine/domain")
try:
    res, _ = build("builder", "bad-builder.sb")
    assert res.returncode != 0 and "symlink" in res.stderr, (res.returncode, res.stderr)
finally:
    (wt / "specs").unlink()
    (wt / "specs").mkdir()
    (wt / "specs/existing.md").write_text("# spec\n")

shutil.rmtree(wt / "vernant_engine/tests")
(wt / "vernant_engine/tests").symlink_to(wt / "vernant_engine/domain")
try:
    res, _ = build("spec", "bad-spec.sb")
    assert res.returncode != 0 and "symlink" in res.stderr, (res.returncode, res.stderr)
finally:
    (wt / "vernant_engine/tests").unlink()
    (wt / "vernant_engine/tests").mkdir()
    (wt / "vernant_engine/tests/existing.py").write_text("assert True\n")

if sys.platform == "darwin":
    probe = r'''
import json, sys
from pathlib import Path
wt = Path(sys.argv[1])
def can_write(rel):
    p = wt / rel
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("a") as f:
            f.write("# ok\n")
        return True
    except PermissionError:
        return False
def can_rename(rel):
    p = wt / rel
    moved = p.with_name(p.name + ".renamed")
    try:
        p.rename(moved)
        moved.rename(p)
        return True
    except PermissionError:
        return False
print(json.dumps({
    "read_tests": (wt / "tests/existing.py").read_text() == "assert True\n",
    "read_specs": (wt / "specs/existing.md").read_text() == "# spec\n",
    "write_tests": can_write("tests/probe.py"),
    "write_ve_tests": can_write("vernant_engine/tests/probe.py"),
    "write_specs": can_write("specs/probe.md"),
    "write_github": can_write(".github/probe.yml"),
    "write_scripts_ci": can_write("scripts/ci/probe.py"),
    "write_ve_domain": can_write("vernant_engine/domain/probe.py"),
    "write_src": can_write("src/probe.py"),
    "rename_tests": can_rename("tests"),
    "rename_specs": can_rename("specs"),
}))
'''
    def run_probe(prof):
        res = subprocess.run(
            ["/usr/bin/sandbox-exec", "-f", str(prof), sys.executable, "-c", probe, str(wt)],
            capture_output=True, text=True, env=git_env,
        )
        assert res.returncode == 0, f"sandbox-exec failed: {res.stderr}\n{res.stdout}"
        return json.loads(res.stdout)

    ship_res = run_probe(tmp / "ship.sb")
    assert all(ship_res.values()), ("role=ship", ship_res)

    builder_res = run_probe(tmp / "builder.sb")
    assert builder_res == {
        "read_tests": True,
        "read_specs": True,
        "write_tests": False,
        "write_ve_tests": False,
        "write_specs": False,
        "write_github": False,
        "write_scripts_ci": False,
        "write_ve_domain": True,
        "write_src": True,
        "rename_tests": False,
        "rename_specs": False,
    }, ("role=builder", builder_res)

    spec_res = run_probe(tmp / "spec.sb")
    assert spec_res == {
        "read_tests": True,
        "read_specs": True,
        "write_tests": True,
        "write_ve_tests": True,
        "write_specs": True,
        "write_github": False,
        "write_scripts_ci": False,
        "write_ve_domain": False,
        "write_src": False,
        "rename_tests": True,
        "rename_specs": True,
    }, ("role=spec", spec_res)
PY

pass "role confinement (--role ship/builder/spec), symlink-escape refusals, and CLI validation"
