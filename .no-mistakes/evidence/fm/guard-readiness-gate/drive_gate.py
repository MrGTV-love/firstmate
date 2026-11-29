#!/usr/bin/env python3
"""Manual live drive of bin/fm-guard-readiness.py (the real CLI) against disposable git repos.

Usage: python3 drive_gate.py <worktree-root> <transcript-path>
Every fixture lives under a fresh temp dir; HOME is pointed at a temp dir so the
operator's real ~/.agents config is never read. --config-file is always passed.
"""
import copy
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = sys.argv[1]
OUT = open(sys.argv[2], "w")
GATE = os.path.join(ROOT, "bin", "fm-guard-readiness.py")
TMP = tempfile.mkdtemp(prefix="fm-gate-drive-")
FAKE_HOME = os.path.join(TMP, "home")
os.makedirs(FAKE_HOME)
ENV = {k: v for k, v in os.environ.items() if not k.startswith(("FM_", "NO_MISTAKES"))}
ENV["HOME"] = FAKE_HOME
RESULTS = []

BASE_PLAN = {
    "schema": "fm-case-plan.v1",
    "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
    "contract_criteria": [{"id": "C1", "description": "check_a rejects empty"}],
    "required_cases": [{"id": "R1", "source": "C1", "description": "check_a empty vs non-empty"}],
    "decision_points": [{"id": "D1", "location": "bin/demo.py::check_a", "branch": "Rejects empty input"}],
}
EMPTY_REG = '{"schema_version":1,"guards":[]}\n'
STRICT_GUARD = {"id": "demo-guard", "harm": "irreversible", "tier": "A", "rule": "deny x"}


def sha(b):
    return hashlib.sha256(b).hexdigest()


def git(repo, *a, date=None):
    env = dict(ENV)
    if date:
        env["GIT_AUTHOR_DATE"] = env["GIT_COMMITTER_DATE"] = f"{date} +0000"
    return subprocess.run(["git", "-C", repo, "-c", "user.name=T", "-c", "user.email=t@example.invalid", *a],
                          capture_output=True, text=True, check=True, env=env).stdout.strip()


def build(name, plan=None, plan_raw=None, check_body="Independent pre-code check passed.\n",
          readiness_over=None, reg_base=EMPTY_REG, reg_head=EMPTY_REG, write_readiness=True,
          sha_mtime=1700000500, check_mtime=1700000600, case_plan_md=True):
    d = os.path.join(TMP, name)
    repo, rec = os.path.join(d, "repo"), os.path.join(d, "record")
    os.makedirs(os.path.join(repo, "bin")); os.makedirs(os.path.join(repo, "docs", "guards")); os.makedirs(rec)
    cfg = os.path.join(d, "guard-design-skill.md")
    open(cfg, "w").write("# guard-design fixture skill\n")
    git(repo, "init", "-q", "-b", "main")
    open(os.path.join(repo, "README.md"), "w").write("# baseline\n")
    open(os.path.join(repo, "docs/guards/registry.json"), "w").write(reg_base)
    git(repo, "add", "-A"); git(repo, "commit", "-q", "-m", "base", date=1700000000)
    base = git(repo, "rev-parse", "HEAD")
    open(os.path.join(repo, "bin/demo.py"), "w").write("def check_a(x):\n    return bool(x)\n")
    if reg_head is None:
        os.remove(os.path.join(repo, "docs/guards/registry.json"))
    else:
        open(os.path.join(repo, "docs/guards/registry.json"), "w").write(reg_head)
    git(repo, "add", "-A"); git(repo, "commit", "-q", "-m", "implement", date=1700001000)
    head = git(repo, "rev-parse", "HEAD")

    design = b"# Demo guard design\nHarm: irreversible data loss if bypassed.\n"
    open(os.path.join(rec, "design.md"), "wb").write(design)
    if case_plan_md:
        open(os.path.join(rec, "case-plan.md"), "w").write("# Case plan (human view)\n")
    plan_bytes = (plan_raw if plan_raw is not None else json.dumps(plan if plan is not None else BASE_PLAN, indent=1)).encode()
    open(os.path.join(rec, "case-plan.json"), "wb").write(plan_bytes)
    ps = sha(plan_bytes)
    open(os.path.join(rec, "case-plan.sha256"), "w").write(f"{ps}  case-plan.json\n")
    open(os.path.join(rec, "pre-code-check.md"), "w").write(
        f"Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: {ps}\nDesign-SHA256: {sha(design)}\n\n{check_body}")
    readiness = {
        "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": base, "head_sha": head,
        "plan_sha256": ps, "config_sha256": sha(open(cfg, "rb").read()), "harm_record": "design.md:2",
        "author_models": ["claude-opus-5-5"], "late_plan": False, "late_reason": "",
        "pre_code_probe": {"command": "python3 bin/demo.py", "observed": "probe ok"},
        "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "bash t.sh a", "observed": "ok", "result": "pass"}],
        "decision_point_faults": [{"decision_id": "D1", "location": "bin/demo.py::check_a", "branch": "Empty refusal",
                                   "fault_kind": "absent", "test_command": "bash t.sh f", "observed": "refused",
                                   "result": "pass", "control_command": "bash t.sh c", "control_observed": "bypass caught"}],
    }
    for k, v in (readiness_over or {}).items():
        readiness[k] = v(readiness, base, head) if callable(v) else v
    if write_readiness:
        open(os.path.join(rec, "readiness.json"), "w").write(json.dumps(readiness, indent=1))
    for f in ("case-plan.json", "design.md"):
        os.utime(os.path.join(rec, f), (1700000500, 1700000500))
    os.utime(os.path.join(rec, "case-plan.sha256"), (sha_mtime, sha_mtime))
    os.utime(os.path.join(rec, "pre-code-check.md"), (check_mtime, check_mtime))
    return dict(repo=repo, rec=rec, cfg=cfg, base=base, head=head)


def gate(fx, scope="", prefix=None):
    cmd = [sys.executable, GATE, "check", "--auto", "--json", "--record-dir", fx["rec"], "--repo-dir", fx["repo"],
           "--base", fx["base"], "--head", fx["head"], "--config-file", fx["cfg"]]
    if scope:
        cmd += ["--scope", scope]
    if prefix:
        cmd = prefix + cmd[1:]
    p = subprocess.run(cmd, capture_output=True, text=True, env=ENV, timeout=60)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def scenario(name, fx, want_ok, want_scope, needle=None, scope="strict", absent=None):
    code, out, err = gate(fx, scope)
    try:
        res = json.loads(out)
    except ValueError:
        res = {}
    ok = (res.get("ok") is want_ok and res.get("in_scope") is want_scope
          and (needle is None or needle in json.dumps(res.get("reasons")))
          and (absent is None or absent not in json.dumps(res.get("reasons")))
          and code == (0 if want_ok else 1))
    RESULTS.append((name, ok))
    OUT.write(f"=== {'PASS' if ok else 'FAIL'}: {name}\n$ fm-guard-readiness.py check --auto --json --scope {scope or '<none>'} ...\n"
              f"exit={code} ok={res.get('ok')} in_scope={res.get('in_scope')}\nreasons={json.dumps(res.get('reasons'))}\n")
    if err:
        OUT.write(f"stderr={err[:400]}\n")
    OUT.write("\n")
    return res


def plan_with(**kw):
    p = copy.deepcopy(BASE_PLAN)
    p.update(kw)
    return p


# ---- Happy path ----
r = scenario("S1 ready Strict fixture passes (scope=strict)", build("ready"), True, True)
OUT.write(f"    input_digests keys: {sorted(r.get('input_digests', {}))}\n\n")

# ---- Freshness binding: case-plan.md is in the digest vector ----
fx = build("fresh")
_, o1, _ = gate(fx, "strict")
open(os.path.join(fx["rec"], "case-plan.md"), "a").write("edited\n")
_, o2, _ = gate(fx, "strict")
j1, j2 = json.loads(o1), json.loads(o2)
ok = (j1["input_digests"]["case_plan_md"] != j2["input_digests"]["case_plan_md"]
      and j1["inputs_sha256"] != j2["inputs_sha256"])
RESULTS.append(("S2 editing case-plan.md changes input_digests.case_plan_md and inputs_sha256", ok))
OUT.write(f"=== {'PASS' if ok else 'FAIL'}: S2 editing case-plan.md changes input_digests.case_plan_md and inputs_sha256\n"
          f"before inputs_sha256={j1['inputs_sha256']}\nafter  inputs_sha256={j2['inputs_sha256']}\n\n")

# ---- Target binding ----
scenario("S3 stale head_sha refused", build("stalehead", readiness_over={"head_sha": lambda r, b, h: b}), False, True,
         needle="does not match target head")
scenario("S4 stale base_sha refused", build("stalebase", readiness_over={"base_sha": lambda r, b, h: h}), False, True,
         needle="does not match merge-base", absent="does not match target head")

# ---- Strict JSON case plan ----
scenario("S5 case-plan.json with trailing comma (non-RFC-8259) refused",
         build("badjson", plan_raw=json.dumps(BASE_PLAN)[:-1] + ",}"), False, True, needle="case-plan.json")
scenario("S6 case-plan.json with NaN constant refused",
         build("nan", plan_raw=json.dumps(plan_with(extra=1)).replace('"extra": 1', '"extra": NaN')), False, True,
         needle="case-plan.json")
scenario("S7 empty callers refused", build("nocallers", plan=plan_with(callers=[])), False, True,
         needle="callers must be a non-empty list")
scenario("S8 whitespace-only states entry refused", build("wsstate", plan=plan_with(states=["   "])), False, True,
         needle="states must be a non-empty list")
scenario("S9 dict routes entry with only blank values refused", build("blankdict", plan=plan_with(routes=[{"name": " "}])),
         False, True, needle="routes must be a non-empty list")
scenario("S10 dict routes entry with one real value passes", build("okdict", plan=plan_with(routes=[{"name": "demo CLI", "x": ""}])),
         True, True)
scenario("S11 decision fault result != pass refused",
         build("dpfail", readiness_over={"decision_point_faults": lambda r, b, h: [dict(r["decision_point_faults"][0], result="fail")]}),
         False, True, needle="D1")
scenario("S12 decision point at a symbol absent from head refused",
         build("dpsym", plan=plan_with(decision_points=[{"id": "D1", "location": "bin/demo.py::nope", "branch": "x"}]),
               readiness_over={"decision_point_faults": lambda r, b, h: [dict(r["decision_point_faults"][0], location="bin/demo.py::nope")]}),
         False, True, needle="nope")

# ---- pre-code-check.md strict standalone-verdict scan ----
scenario("S13 'Verdict: FAIL' inside a code fence is refused (no fence exemption)",
         build("fence", check_body="Notes:\n```\nVerdict: FAIL\n```\n"), False, True, needle="conflicting Verdict")
scenario("S14 uppercase 'VERDICT: BLOCKED' body line refused",
         build("upper", check_body="VERDICT: BLOCKED\n"), False, True, needle="conflicting Verdict")
scenario("S15 indented '    Verdict: FAIL' body line refused",
         build("indent", check_body="List:\n    Verdict: FAIL\n"), False, True, needle="conflicting Verdict")
scenario("S16 inline prose mention `Verdict: FAIL` passes",
         build("inline", check_body="The old check said `Verdict: FAIL` before the fix.\n"), True, True)
fx = build("hdrfail2")
p = os.path.join(fx["rec"], "pre-code-check.md")
t = open(p).read().replace("Verdict: PASS", "Verdict: FAIL", 1)
open(p, "w").write(t); os.utime(p, (1700000600, 1700000600))
scenario("S17 header 'Verdict: FAIL' refused", fx, False, True, needle="conflicting Verdict")
fx = build("samefam")
p = os.path.join(fx["rec"], "pre-code-check.md")
t = open(p).read().replace("openai-codex/gpt-6.1-terra", "claude-sonnet-5-5", 1)
open(p, "w").write(t); os.utime(p, (1700000600, 1700000600))
scenario("S18 pre-code reviewer from the author's family refused", fx, False, True, needle="outside all known author families")

# ---- Timing / late plan ----
scenario("S19 case-plan.sha256 written after first commit, undisclosed, refused",
         build("late", sha_mtime=1700002000, check_mtime=1700002100), False, True, needle="set late_plan=true")
scenario("S20 late plan fully disclosed passes",
         build("latedisc", plan=plan_with(late_plan_disclosed=True), sha_mtime=1700002000, check_mtime=1700002100,
               readiness_over={"late_plan": True, "late_reason": "P0 hotfix, plan written after"}), True, True)
scenario("S21 late plan with late_plan=true but no case-plan disclosure refused",
         build("latehalf", sha_mtime=1700002000, check_mtime=1700002100,
               readiness_over={"late_plan": True, "late_reason": "hotfix"}), False, True, needle="late_plan_disclosed")

# ---- Symlinks ----
fx = build("symlink")
real = os.path.join(TMP, "elsewhere-readiness.json")
shutil.move(os.path.join(fx["rec"], "readiness.json"), real)
os.symlink(real, os.path.join(fx["rec"], "readiness.json"))
scenario("S22 symlinked readiness.json refused", fx, False, True, needle="readiness.json")
fx = build("symplan")
real = os.path.join(TMP, "elsewhere-plan.json")
shutil.move(os.path.join(fx["rec"], "case-plan.json"), real)
os.symlink(real, os.path.join(fx["rec"], "case-plan.json"))
scenario("S23 symlinked case-plan.json refused", fx, False, True, needle="case-plan.json")

# ---- Scope resolution under --auto ----
strict_reg = json.dumps({"schema_version": 1, "guards": [STRICT_GUARD]}) + "\n"
scenario("S24 no scope, no readiness, no registry change: out of scope, passes",
         build("oos", write_readiness=False), True, False, scope="")
scenario("S25 no scope, no readiness, registry ADDS tier-A guard: in scope, refused",
         build("regadd", write_readiness=False, reg_head=strict_reg), False, True, needle="readiness.json", scope="")
scenario("S26 registry file deleted while base held a Strict guard: in scope, refused",
         build("regdel", write_readiness=False, reg_base=strict_reg, reg_head=None), False, True, needle="readiness.json", scope="")
down = json.dumps({"schema_version": 1, "guards": [dict(STRICT_GUARD, harm="reversible", tier="B")]}) + "\n"
scenario("S27 registry downgrade irreversible/A -> reversible/B: in scope, refused",
         build("regdown", write_readiness=False, reg_base=strict_reg, reg_head=down), False, True, needle="readiness.json", scope="")
scenario("S28 unparseable base registry: fail closed",
         build("regbadbase", write_readiness=False, reg_base='{"guards": [,]}\n', reg_head=EMPTY_REG), False, True,
         needle="could not be parsed", scope="")
bump = json.dumps({"schema_version": 1, "guards": [dict(STRICT_GUARD, sites=["bin/x.sh:1"])]}) + "\n"
scenario("S29 routine bookkeeping-only edit (sites) on a Strict guard: not a trigger, passes out of scope",
         build("regbump", write_readiness=False, reg_base=strict_reg, reg_head=bump), True, False, scope="")
scenario("S30 scope=standard with a Strict registry diff: conflicting scope refused",
         build("conflict", write_readiness=False, reg_head=strict_reg), False, True, needle="conflicting scope", scope="standard")
scenario("S31 unrecognized scope token refused", build("badscope"), False, True, needle="unrecognized value", scope="stricter")
scenario("S32 readiness.json present with no scope: in scope and validated (passes)", build("presence"), True, True, scope="")
scenario("S33 scope=strict with no readiness.json refused", build("strictnone", write_readiness=False), False, True,
         needle="readiness.json")

# ---- Hash / config / schema binding (one fault each, no rehash) ----
fx = build("planedit")
pp = os.path.join(fx["rec"], "case-plan.json")
txt = open(pp).read().replace("demo CLI", "demo CLI v2"); open(pp, "w").write(txt); os.utime(pp, (1700000500, 1700000500))
scenario("S35 case-plan.json edited after case-plan.sha256 was written refused", fx, False, True, needle="case-plan")
fx = build("cfgedit")
open(fx["cfg"], "a").write("changed rule\n")
scenario("S36 guard-design config changed after readiness.json was written refused", fx, False, True, needle="config_sha256")
scenario("S37 readiness.json wrong schema refused", build("rschema", readiness_over={"schema": "fm-guard-readiness.v0"}),
         False, True, needle="schema must be 'fm-guard-readiness.v1'")
scenario("S38 case-plan.json wrong schema refused", build("pschema", plan=plan_with(schema="fm-case-plan.v0")),
         False, True, needle="schema")
scenario("S39 empty contract_criteria refused", build("nocrit", plan=plan_with(contract_criteria=[])), False, True,
         needle="contract_criteria must be a non-empty list")
scenario("S40 empty required_cases refused", build("nocases", plan=plan_with(required_cases=[])), False, True,
         needle="required_cases")
scenario("S41 empty decision_points refused", build("nodp", plan=plan_with(decision_points=[])), False, True,
         needle="decision_points")
scenario("S42 OBSERVATION: blank branch in a case-plan decision_points entry is ACCEPTED (only the fault-row branch is enforced, see S43)",
         build("blankbranch", plan=plan_with(decision_points=[{"id": "D1", "location": "bin/demo.py::check_a", "branch": "  "}])),
         True, True)
scenario("S43 blank branch in a readiness decision_point_faults entry refused",
         build("blankfbranch", readiness_over={"decision_point_faults": lambda r, b, h: [dict(r["decision_point_faults"][0], branch=" ")]}),
         False, True, needle="branch")

# ---- exempt-p12 zero-read probe (real CLI under a Python audit hook) ----
PROBE = os.path.join(TMP, "probe.py")
open(PROBE, "w").write(
    "import sys, runpy\n"
    "rec = sys.argv[1]; log = []\n"
    "def hook(ev, args):\n"
    "    if ev == 'open' and isinstance(args[0], (str, bytes)) and str(args[0]).startswith(rec): log.append(('open', str(args[0])))\n"
    "    if ev == 'os.listdir' and str(args[0]).startswith(rec): log.append(('listdir', str(args[0])))\n"
    "    if ev == 'subprocess.Popen': log.append(('popen', ' '.join(map(str, args[1] or []))[:80]))\n"
    "sys.addaudithook(hook)\n"
    "sys.argv = sys.argv[2:]\n"
    "try:\n    runpy.run_path(sys.argv[0], run_name='__main__')\n"
    "except SystemExit as e:\n    code = e.code\n"
    "else:\n    code = 0\n"
    "sys.stderr.write('AUDIT ' + repr(log) + '\\n'); sys.exit(code)\n")
for scope_val, label in (("exempt-p12", "S34 exempt-p12: zero readiness-file opens and zero git subprocesses"),
                         ("strict", "S34-control scope=strict: the same probe does see readiness opens")):
    fx = build("p12-" + scope_val)
    # Replace readiness.json with a FIFO: any read attempt would block or error.
    os.remove(os.path.join(fx["rec"], "readiness.json"))
    os.mkfifo(os.path.join(fx["rec"], "readiness.json"))
    code, out, err = gate(fx, scope_val, prefix=[sys.executable, PROBE, fx["rec"]])
    audit = [l for l in err.splitlines() if l.startswith("AUDIT ")]
    events = eval(audit[0][6:]) if audit else None
    res = json.loads(out) if out else {}
    if scope_val == "exempt-p12":
        ok = events == [] and res.get("ok") is True and res.get("in_scope") is False and code == 0
    else:
        ok = bool(events) and any(e[0] == "open" for e in events) and res.get("ok") is False
    RESULTS.append((label, ok))
    OUT.write(f"=== {'PASS' if ok else 'FAIL'}: {label}\nexit={code} ok={res.get('ok')} in_scope={res.get('in_scope')}\n"
              f"audited events under record dir / subprocesses: {events}\n\n")

OUT.write("SUMMARY\n")
for n, ok in RESULTS:
    OUT.write(f"  {'PASS' if ok else 'FAIL'}  {n}\n")
OUT.close()
shutil.rmtree(TMP)
print(f"{sum(ok for _, ok in RESULTS)}/{len(RESULTS)} scenarios passed")
sys.exit(0 if all(ok for _, ok in RESULTS) else 1)
