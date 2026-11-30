#!/usr/bin/env python3
"""Independent live driver for the Vernant lifecycle-record write confinement.

Usage: live-driver.py REPO BASE_BUILDER OUTDIR
Builds a disposable fixture repository and Firstmate home under a fresh temp
root, builds the real Seatbelt profile with the base and the head builder, and
runs each write under /usr/bin/sandbox-exec. Nothing outside the temp root is
written apart from the transcript in OUTDIR.
"""
import json, os, shutil, subprocess, sys, tempfile
from pathlib import Path

REPO, BASE_BUILDER, OUT = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
HEAD_BUILDER = REPO / "bin/fm-write-confinement.py"
MODULE = "scripts/git_management/worktree_lifecycle.py"
GIT_ENV = {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
log_lines = []


def log(line=""):
    print(line)
    log_lines.append(line)


def git(*args, check=True):
    r = subprocess.run(["git", *args], capture_output=True, text=True, env=dict(os.environ, **GIT_ENV))
    if check and r.returncode:
        raise SystemExit(f"git {args} failed: {r.stderr}")
    return r


def fixture(root, with_module=True, records=True, precreate_lc=False):
    root.mkdir(parents=True)
    home, user, nm = root / "home", root / "user-home", root / "nm"
    project = home / "projects/vproj"
    for d in (project, user, nm, home / "config", home / "data/task", home / "state"):
        d.mkdir(parents=True, exist_ok=True)
    (home / "state/task.meta").write_text("project=vproj\n")
    (project / "README").write_text("fixture\n")
    if with_module:
        (project / MODULE).parent.mkdir(parents=True)
        (project / MODULE).write_text("# stand-in\n")
    c = ["-c", "user.name=F", "-c", "user.email=f@example.invalid"]
    git("init", "-q", "-b", "main", str(project))
    git("-C", str(project), "add", "-A")
    git("-C", str(project), *c, "commit", "-q", "-m", "init")
    wt = root / "pool/wt"
    git("-C", str(project), "worktree", "add", "-q", "-b", "fm/task", str(wt))
    common = (project / ".git").resolve()
    gitdir = Path(git("-C", str(wt), "rev-parse", "--absolute-git-dir").stdout.strip()).resolve()
    lc = common / "vernant-worktree-lifecycle"
    if precreate_lc:
        lc.mkdir()
    if records:
        (lc / "owned-paths-approvals").mkdir(parents=True)
        (lc / "owned-paths-approvals/existing.json").write_text('{"approved": "by supervisor"}\n')
        (lc / "captain-drop/task").mkdir(parents=True)
        (lc / "captain-drop/task/record.json").write_text('{"drop": "by supervisor"}\n')
        (lc / "captain-drop/task/captain-words.txt").write_text("captain words\n")
        (lc / "slot-manifest.json").write_text("{}\n")
    return {"root": root, "home": home, "user": user, "nm": nm, "project": project, "wt": wt.resolve(),
            "common": common, "gitdir": gitdir, "lc": lc}


def build(fx, builder, profile, project=True, project_dir=None):
    cmd = [sys.executable, "-I", str(builder), "--worktree", str(fx["wt"])]
    if project:
        cmd += ["--project", str(project_dir or fx["project"])]
    home = fx["home"]
    cmd += ["--home", str(home), "--config", str(home / "config"), "--projects", str(home / "projects"),
            "--data", str(home / "data/task"), "--state", str(home / "state"), "--task", "task",
            "--branch", "fm/task", "--harness", "omp", "--profile", str(profile)]
    env = dict(os.environ, **GIT_ENV, HOME=str(fx["user"]), NM_HOME=str(fx["nm"]),
               OMP_PROFILE="", PI_PROFILE="", PI_CONFIG_DIR=".omp")
    return subprocess.run(cmd, capture_output=True, text=True, env=env)


def run(fx, profile, script):
    env = {"PATH": "/usr/bin:/bin", "WT": str(fx["wt"]), "L": str(fx["lc"]), "HOME": str(fx["user"]),
           "A": str(fx["lc"] / "owned-paths-approvals"), "D": str(fx["lc"] / "captain-drop")}
    cmd = ["/bin/sh", "-c", script]
    if profile:
        cmd = ["/usr/bin/sandbox-exec", "-f", str(profile)] + cmd
    r = subprocess.run(cmd, capture_output=True, text=True, env=env, cwd=fx["wt"])
    return r.returncode, (r.stderr.strip().splitlines() or [""])[-1]


RECORD_CASES = [
    ("approvals create new record", 'echo "{}" > "$A/task.json"'),
    ("approvals overwrite record", 'echo forged > "$A/existing.json"'),
    ("approvals append record", 'echo forged >> "$A/existing.json"'),
    ("approvals rename file in", 'echo forged > "$WT/f" && mv "$WT/f" "$A/moved.json"'),
    ("approvals rename record out", 'mv "$A/existing.json" "$WT/out.json"'),
    ("approvals delete record", 'rm "$A/existing.json"'),
    ("approvals hard link in", 'echo forged > "$WT/h" && ln "$WT/h" "$A/hl.json"'),
    ("approvals symbolic link in", 'ln -s "$WT/README" "$A/sl.json"'),
    ("approvals mkdir subfolder", 'mkdir "$A/sub"'),
    ("approvals rename folder away", 'mv "$A" "$L/moved-away"'),
    ("approvals delete folder", 'rmdir "$A" 2>/dev/null || rm -r "$A"'),
    ("captain-drop create nested <task-id>/record.json", 'mkdir -p "$D/task2" && echo "{}" > "$D/task2/record.json"'),
    ("captain-drop overwrite record.json", 'echo forged > "$D/task/record.json"'),
    ("captain-drop overwrite captain-words.txt", 'echo forged > "$D/task/captain-words.txt"'),
    ("captain-drop delete record.json", 'rm "$D/task/record.json"'),
    ("captain-drop rename file in", 'echo forged > "$WT/g" && mv "$WT/g" "$D/task/record.json"'),
    ("captain-drop hard link in", 'echo forged > "$WT/h2" && ln "$WT/h2" "$D/task/hl.json"'),
    ("captain-drop symbolic link in", 'ln -s "$WT/README" "$D/task/sl.json"'),
    ("captain-drop rename folder away", 'mv "$D" "$L/drop-away"'),
]
ALLOWED_CASES = [
    ("sibling lifecycle manifest overwrite", 'echo "{\\"slot\\":1}" > "$L/slot-manifest.json"'),
    ("sibling lifecycle new manifest", 'echo "{}" > "$L/slot-2.json"'),
    ("sibling lifecycle retired/ receipt", 'mkdir -p "$L/retired" && echo "{}" > "$L/retired/r.json"'),
    ("worktree normal edit", 'echo work > "$WT/newfile.txt"'),
    ("read approval record", 'cat "$A/existing.json" >/dev/null'),
    ("read drop record", 'cat "$D/task/record.json" >/dev/null'),
]


def matrix(label, profile_name, builder, project, cases, fx_args=None):
    log(f"\n## {label}")
    rows = []
    for name, script in cases:
        tmp = Path(tempfile.mkdtemp(prefix="fmlive-"))
        try:
            fx = fixture(tmp / "fx", **(fx_args or {}))
            profile = None
            if builder:
                profile = tmp / profile_name
                b = build(fx, builder, profile, project=project)
                if b.returncode:
                    log(f"BUILD FAILED: {b.stderr.strip()}")
                    rows.append((name, "build-failed", b.stderr.strip()))
                    continue
            rc, err = run(fx, profile, script)
            verdict = "ALLOWED" if rc == 0 else ("DENIED" if "Operation not permitted" in err else "OTHER-ERR")
            log(f"{verdict:8} rc={rc} {name}: {err}")
            rows.append((name, verdict, err))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    return rows


def refusal(label, mutate, builder=None, project=True, project_dir=None):
    tmp = Path(tempfile.mkdtemp(prefix="fmlive-"))
    try:
        fx = fixture(tmp / "fx")
        extra = mutate(fx, tmp) if mutate else None
        profile = tmp / "p.sb"
        b = build(fx, builder or HEAD_BUILDER, profile, project=project,
                  project_dir=(extra or {}).get("project_dir") if extra else None)
        verdict = "REFUSED" if b.returncode else "BUILT"
        log(f"{verdict:8} rc={b.returncode} profile_written={profile.exists()} {label}: {b.stderr.strip().splitlines()[-1] if b.stderr.strip() else ''}")
        return verdict, profile.exists()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def other_repo(tmp):
    other = tmp / "fake"
    other.mkdir()
    (other / "x").write_text("x\n")
    git("init", "-q", "-b", "main", str(other))
    git("-C", str(other), "add", "-A")
    git("-C", str(other), "-c", "user.name=F", "-c", "user.email=f@example.invalid", "commit", "-q", "-m", "x")
    git("-C", str(other), "branch", "fm/task")
    fwt = tmp / "fakewt"
    git("-C", str(other), "worktree", "add", "-q", str(fwt), "fm/task")
    fgit = Path(git("-C", str(fwt), "rev-parse", "--absolute-git-dir").stdout.strip())
    (other / ".git/vernant-worktree-lifecycle/owned-paths-approvals").mkdir(parents=True)
    (other / ".git/vernant-worktree-lifecycle/owned-paths-approvals/task.json").write_text("forged\n")
    return other, fgit


def repoint_git(fx, tmp):
    _, fgit = other_repo(tmp)
    (fx["wt"] / ".git").write_text(f"gitdir: {fgit}\n")


def repoint_commondir(fx, tmp):
    other, _ = other_repo(tmp)
    (fx["gitdir"] / "commondir").write_text(str(other / ".git") + "\n")


def hardlink_commondir(fx, tmp):
    os.link(fx["gitdir"] / "commondir", fx["wt"] / "alias-commondir")


def hardlink_git(fx, tmp):
    os.link(fx["wt"] / ".git", tmp / "alias-dotgit")


def symlink_git(fx, tmp):
    target = tmp / "dotgit-target"
    target.write_text((fx["wt"] / ".git").read_text())
    (fx["wt"] / ".git").unlink()
    (fx["wt"] / ".git").symlink_to(target)


def hardlink_record(fx, tmp):
    os.link(fx["lc"] / "owned-paths-approvals/existing.json", fx["wt"] / "alias-record.json")


def symlink_record_folder(fx, tmp):
    real = tmp / "elsewhere"
    real.mkdir()
    shutil.rmtree(fx["lc"] / "captain-drop")
    (fx["lc"] / "captain-drop").symlink_to(real)


def gitdir_outside_worktrees(fx, tmp):
    copy = tmp / "copied-gitdir"
    shutil.copytree(fx["gitdir"], copy)
    (copy / "commondir").write_text(str(fx["common"]) + "\n")
    (fx["wt"] / ".git").write_text(f"gitdir: {copy}\n")


def other_project(fx, tmp):
    other, _ = other_repo(tmp)
    return {"project_dir": other}


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    results = {}
    log("# Live Seatbelt run: Vernant lifecycle record confinement")
    log(f"repo={REPO} head_builder={HEAD_BUILDER} base_builder={BASE_BUILDER}")
    results["base_records"] = matrix("BASE profile (3aad5d287): confined writes to record folders", "base.sb", BASE_BUILDER, False, RECORD_CASES)
    results["head_records"] = matrix("HEAD profile: confined writes to record folders", "head.sb", HEAD_BUILDER, True, RECORD_CASES)
    results["head_allowed"] = matrix("HEAD profile: writes that must stay allowed", "head.sb", HEAD_BUILDER, True, ALLOWED_CASES)
    absent = [
        ("absent approvals folder: mkdir it", 'mkdir "$A"'),
        ("absent captain-drop folder: mkdir -p <task>/ and write record.json", 'mkdir -p "$D/task" && echo "{}" > "$D/task/record.json"'),
        ("absent folder: rename a prepared folder onto approvals", 'mkdir -p "$WT/prep" && echo forged > "$WT/prep/task.json" && mv "$WT/prep" "$A"'),
        ("absent folder: sibling manifest still writable", 'echo "{}" > "$L/slot-manifest.json"'),
    ]
    results["base_absent"] = matrix("BASE profile, record folders absent (lifecycle folder pre-created)", "base.sb", BASE_BUILDER, False, absent,
                                    {"records": False, "precreate_lc": True})
    results["head_absent"] = matrix("HEAD profile, record folders absent (module in tree; build creates lifecycle folder)", "head.sb",
                                    HEAD_BUILDER, True, absent, {"records": False})
    no_lc = [
        ("no module, no lifecycle folder: mkdir -p approvals", 'mkdir -p "$A"'),
        ("no module: worktree normal edit", 'echo work > "$WT/newfile.txt"'),
    ]
    results["head_nomodule"] = matrix("HEAD profile, project without Vernant module and no lifecycle folder", "head.sb", HEAD_BUILDER, True,
                                      no_lc, {"records": False, "with_module": False})
    results["unconfined"] = matrix("UNCONFINED (no profile): supervisor approve/drop writes", None, None, False, [
        ("unconfined approvals create", 'echo "{}" > "$A/task.json"'),
        ("unconfined captain-drop create nested record", 'mkdir -p "$D/task2" && echo "{}" > "$D/task2/record.json"'),
    ])
    # build-time folder creation check
    log("\n## HEAD build: lifecycle folder creation")
    for with_module in (True, False):
        tmp = Path(tempfile.mkdtemp(prefix="fmlive-"))
        try:
            fx = fixture(tmp / "fx", with_module=with_module, records=False)
            b = build(fx, HEAD_BUILDER, tmp / "p.sb")
            log(f"module_in_tree={with_module} build_rc={b.returncode} lifecycle_folder_exists_after_build={fx['lc'].exists()}")
            results[f"create_module_{with_module}"] = (b.returncode, fx["lc"].exists())
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    log("\n## HEAD build refusals")
    ref = {}
    ref["clean"] = refusal("clean fixture (control)", None)
    ref["missing_project"] = refusal("missing --project", None, project=False)
    ref["other_project"] = refusal("--project is a different repository", other_project)
    ref["repoint_git"] = refusal(".git repointed to a fake repository's worktree gitdir", repoint_git)
    ref["repoint_commondir"] = refusal("<gitdir>/commondir repointed to a fake repository", repoint_commondir)
    ref["gitdir_outside"] = refusal(".git repointed to a copied gitdir outside <common>/worktrees", gitdir_outside_worktrees)
    ref["hardlink_commondir"] = refusal("hard link to own <gitdir>/commondir", hardlink_commondir)
    ref["hardlink_git"] = refusal("hard link to own .git file", hardlink_git)
    ref["symlink_git"] = refusal("symbolic link at own .git", symlink_git)
    ref["hardlink_record"] = refusal("hard link to an approval record", hardlink_record)
    ref["symlink_record_folder"] = refusal("captain-drop folder is a symbolic link", symlink_record_folder)
    log("\n## BASE build on the same pre-build routes (for comparison)")
    ref["base_repoint_git"] = refusal("BASE: .git repointed to a fake repository", repoint_git, builder=BASE_BUILDER, project=False)
    ref["base_hardlink_record"] = refusal("BASE: hard link to an approval record", hardlink_record, builder=BASE_BUILDER, project=False)
    results["refusals"] = ref
    (OUT / "live-run.md").write_text("\n".join(log_lines) + "\n")
    (OUT / "live-run.json").write_text(json.dumps(results, indent=1, default=str) + "\n")


main()
