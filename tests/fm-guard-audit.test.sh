#!/usr/bin/env bash
# Hermetic behavioral contract suite for bin/fm_guard_audit.py and the
# cross-language semantic refusal helpers (bin/fm-refuse-lib.sh, bin/fm_refuse.py,
# bin/fm_refuse.mjs).
#
# Invariant: guard validation proves R1-R9, >=1 live emission site per guard (E1),
# zero unregistered semantic IDs (E2), hook wiring (W1), retired-guard
# non-resurrection (X1), and shrink-only allowlist/touched telemetry without
# brittle per-file count pins or source-text scraping.
# Authority: docs/guard-spec.md and C05 specification.
# Boundary: public Python API (audit_guards, tag_legacy_sites, main), CLI, and
# runtime fm_refuse functions under /bin/bash, Python, and Node ESM.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-guard-audit)
trap 'fm_test_cleanup' EXIT

export TEST_ROOT="$ROOT" TEST_TMP="$TMP" PYTHONDONTWRITEBYTECODE=1
export FM_HOME="$TMP/absent-home"
unset FM_GUARD_EVENT_LOG FM_GUARD_LINT_EVENT_ACTOR FM_TASK_ID
unset FM_FRICTION_EVENT_ID FM_FRICTION_ATTEMPT_ID FM_FRICTION_OPERATION_ID FM_FRICTION_EPISODE_ID

# 1. Stock macOS /bin/bash 3.2 compatibility, zero-fork formatting, exit preservation, and 7/8-arg friction-ledger envelope.
bash_check() {
  /bin/bash -n "$ROOT/bin/fm-refuse-lib.sh" || fail "bin/fm-refuse-lib.sh failed /bin/bash -n"
  local rc=0 err out fhome="$TMP/friction-home"
  err=$(/bin/bash -u -c '
    . "$1"
    fm_refuse sample-guard "bad"$'\''\n'\''"line"$'\''\r\x1b'\''"end" "run"$'\''\t'\''"bin/fix.sh"
    exit 17
  ' bash "$ROOT/bin/fm-refuse-lib.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 17 ] || fail "fm_refuse 3-arg changed caller exit code to $rc"
  [ "$err" = "$(printf 'REFUSED [sample-guard]: bad?line??end\nremedy: run?bin/fix.sh')" ] \
    || fail "unexpected 3-arg stderr: $err"

  out=$(/bin/bash -u -c '. "$1"; fm_refuse_format sample-guard "plain message"' bash "$ROOT/bin/fm-refuse-lib.sh")
  [ "$out" = "REFUSED [sample-guard]: plain message" ] || fail "unexpected fm_refuse_format stdout: $out"

  mkdir -p "$fhome"
  rc=0
  err=$(FM_HOME="$fhome" FM_FRICTION_EXECUTION_KIND=test /bin/bash -u -c '
    . "$1"
    fm_refuse FM-TEARDOWN-PRESERVATION unlanded-copy "commit missing" machine "git push" nested-copy /tmp/c task-1
    fm_refuse FM-JEV-GUARD ask-human "needs approval" human-only "Approve action?" nested-copy /tmp/c task-1
    exit 9
  ' bash "$ROOT/bin/fm-refuse-lib.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 9 ] || fail "7/8-arg fm_refuse changed caller exit code to $rc"
  printf '%s\n' "$err" | grep -q '^REFUSED: guard=FM-TEARDOWN-PRESERVATION rule=unlanded-copy missing=commit missing$' \
    || fail "missing machine REFUSED line: $err"
  printf '%s\n' "$err" | grep -q '^completing-command: FM_FRICTION_OPERATION_ID=' \
    || fail "missing completing-command line: $err"
  printf '%s\n' "$err" | grep -q '^human-only-exit: Approve action?$' \
    || fail "missing human-only-exit line: $err"
  [ "$(wc -l < "$fhome/state/friction.jsonl" | tr -d ' ')" -eq 2 ] \
    || fail "expected 2 friction.jsonl rows"
  pass "Bash 3.2 fm_refuse lightweight 2/3-arg, fm_refuse_format, sanitization, exit code, and 7/8-arg friction envelope"
}
bash_check

# 2. Node ESM fmRefuse / fm_refuse behavioral checks.
node --input-type=module - "$ROOT/bin/fm_refuse.mjs" <<'NODE' || fail "Node fm_refuse.mjs checks failed"
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.argv[2]).href);
assert.equal(mod.fmRefuse, mod.fm_refuse);
assert.equal(mod.fmRefuseText("a\nb\rc\x1bd"), "a?b?c?d");

let captured = "";
const origWrite = process.stderr.write.bind(process.stderr);
process.stderr.write = (chunk) => { captured += String(chunk); return true; };
try {
  const res = mod.fmRefuse("js-guard", "blocked\nhere", { remedy: "node\tfix.mjs" });
  assert.equal(res, "REFUSED [js-guard]: blocked?here\nremedy: node?fix.mjs");
  assert.equal(captured, `${res}\n`);
  captured = "";
  const quiet = mod.fm_refuse("FM-JEV-GUARD", "pilot id ok", { write: false });
  assert.equal(quiet, "REFUSED [FM-JEV-GUARD]: pilot id ok");
  assert.equal(captured, "");
  assert.throws(() => mod.fmRefuse("Bad_ID", "nope", { write: false }), RangeError);
} finally {
  process.stderr.write = origWrite;
}
NODE
pass "Node ESM fmRefuse / fm_refuse formatting, stderr toggle, sanitization, and guardId validation"

# 2b. A TypeScript consumer importing ./bin/fm_refuse.mjs resolves the shipped declarations.
ts_check() {
  if ! command -v tsc >/dev/null 2>&1; then
    printf 'skip - TypeScript declaration check: tsc not found\n'
    return 0
  fi
  local d="$TMP/ts-consumer" out
  mkdir -p "$d/bin"
  cp "$ROOT"/bin/fm_refuse.mjs "$ROOT"/bin/fm_refuse.d.ts "$ROOT"/bin/fm_refuse.d.mts "$d/bin/"
  printf '{"type":"module"}\n' > "$d/package.json"
  cat > "$d/ok.ts" <<'TS'
import { fmRefuse, fm_refuse, fmRefuseText } from "./bin/fm_refuse.mjs";
const a: string = fmRefuse("ts-guard", "blocked", { remedy: "fix", write: false });
const b: string = fm_refuse("ts-guard", "blocked");
const c: string = fmRefuseText("text");
export { a, b, c };
TS
  cat > "$d/bad.ts" <<'TS'
import { fmRefuse } from "./bin/fm_refuse.mjs";
export const n: number = fmRefuse("ts-guard", 3);
TS
  local res
  for res in NodeNext bundler; do
    local mod=NodeNext
    [ "$res" = bundler ] && mod=ESNext
    printf '{"compilerOptions":{"module":"%s","moduleResolution":"%s","noEmit":true,"strict":true,"target":"ES2022","skipLibCheck":true},"files":["%s"]}\n' \
      "$mod" "$res" ok.ts > "$d/tsconfig.json"
    out=$(cd "$d" && tsc -p tsconfig.json 2>&1) || fail "tsc ($res) rejected a correct fm_refuse.mjs consumer: $out"
    printf '{"compilerOptions":{"module":"%s","moduleResolution":"%s","noEmit":true,"strict":true,"target":"ES2022","skipLibCheck":true},"files":["%s"]}\n' \
      "$mod" "$res" bad.ts > "$d/tsconfig.json"
    if out=$(cd "$d" && tsc -p tsconfig.json 2>&1); then
      fail "tsc ($res) accepted a wrong fm_refuse.mjs consumer"
    fi
    case "$out" in
      *TS2322*) ;;
      *) fail "tsc ($res) did not type-check fm_refuse.mjs from its declarations: $out" ;;
    esac
  done
  pass "TypeScript consumers of bin/fm_refuse.mjs get types from the shipped declarations (NodeNext and bundler)"
}
ts_check

# 3. In-process Python suite covering fm_refuse.py and all audit_guards / CLI / tag_legacy_sites contracts.
python3 - <<'PY' || fail "Python fm_guard_audit behavioral suite failed"
from __future__ import annotations
import copy, io, json, os, subprocess, sys
from pathlib import Path

root, tmp = Path(os.environ["TEST_ROOT"]), Path(os.environ["TEST_TMP"])
sys.path.insert(0, str(root / "bin"))
import fm_guard_audit as audit
import fm_refuse

buf = io.StringIO()
formatted = fm_refuse.fm_refuse("py-guard", "bad\nmsg\x00", remedy="run\rfix", file=buf)
assert formatted == "REFUSED [py-guard]: bad?msg?\nremedy: run?fix" and buf.getvalue() == formatted + "\n"
assert fm_refuse.fm_refuse("FM-TEARDOWN-PRESERVATION", "ok", file=None) == "REFUSED [FM-TEARDOWN-PRESERVATION]: ok"
for bad_id in ("", "-bad", "Bad_Case", "guard\nid"):
    try:
        fm_refuse.fm_refuse(bad_id, "msg", file=None)
    except ValueError:
        pass
    else:
        raise AssertionError(f"expected ValueError for {bad_id!r}")

GIT_ENV = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
        capture_output=True, text=True, check=True, env=GIT_ENV,
    ).stdout.strip()


def base_guard(gid: str = "gguard") -> dict:
    return {
        "id": gid, "owner": f"bin/{gid}.sh", "invariant": f"invariant for {gid}", "layer": "runtime-block",
        "source": "state/source", "trigger": "state missing", "decision": "deny", "fail_direction": "closed",
        "remedy": f"bin/{gid}.sh --repair", "budget": 1, "telemetry": "state/guard-events.jsonl",
        "test": f"tests/{gid}.test.sh", "tier": "C", "harm": "reversible",
        "proxy": False, "proxy_reason": "", "precheck_gap": "", "exemptions": [], "instrumented": False,
    }


case_seq = 0


def make_repo(git_init: bool = False) -> Path:
    global case_seq
    case_seq += 1
    d = tmp / f"fx-{case_seq}"
    for sub in ("bin", "tests", "docs/guards", ".claude"):
        (d / sub).mkdir(parents=True)
    (d / "docs/guard-spec.md").write_text("# spec\n", encoding="utf-8")
    (d / "bin/gguard.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'denied'\n", encoding="utf-8")
    (d / "bin/wired.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    (d / "tests/gguard.test.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    (d / ".claude/settings.json").write_text(
        json.dumps({"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": 'exec "$CLAUDE_PROJECT_DIR"/bin/wired.sh'}]}]}}),
        encoding="utf-8",
    )
    reg = {"schema_version": 1, "system": "firstmate", "spec": "docs/guard-spec.md", "audited": 1, "excluded": [], "guards": [base_guard("gguard")]}
    (d / "docs/guards/registry.json").write_text(json.dumps(reg, indent=2) + "\n", encoding="utf-8")
    (d / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,"allowed":[]}\n', encoding="utf-8")
    (d / "docs/guards/retired.json").write_text("[]\n", encoding="utf-8")
    if git_init:
        git(d, "init", "-q")
        git(d, "add", "-A")
        git(d, "commit", "-qm", "base")
    return d


def edit_reg(d: Path, fn) -> None:
    p = d / "docs/guards/registry.json"
    data = json.loads(p.read_text(encoding="utf-8"))
    fn(data)
    p.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def rules_of(rep: audit.AuditReport) -> set[str]:
    return {f.rule for f in rep.findings}


# --- (1) R1..R9 positive/negative pairs & --counts ---
clean = make_repo()
rep = audit.audit_guards(clean, counts=True)
assert rep.ok and rep.exit_code == 0 and rep.inventory["audited"] == 1

r1_dup = make_repo()
edit_reg(r1_dup, lambda r: r["guards"].append(copy.deepcopy(r["guards"][0])))
assert "R1" in rules_of(audit.audit_guards(r1_dup))

r1_inv = make_repo()
(r1_inv / "bin/g2.sh").write_text("fm_refuse g2 'no'\n", encoding="utf-8")
(r1_inv / "tests/g2.test.sh").write_text("", encoding="utf-8")
g2 = base_guard("g2")
g2["invariant"] = "  INVARIANT, for -- gguard!! "
edit_reg(r1_inv, lambda r: r["guards"].append(g2))
rep_inv = audit.audit_guards(r1_inv)
assert not rep_inv.ok and any(f.rule == "R1" and f.subject_id == "g2" and "gguard" in f.message for f in rep_inv.findings)

cnt = make_repo()
(cnt / "bin/late.sh").write_text("# fm-guard: late\n", encoding="utf-8")
(cnt / "tests/late.test.sh").write_text("", encoding="utf-8")
edit_reg(cnt, lambda r: r["guards"].append(base_guard("late")))
(cnt / "docs/guards/retired.json").write_text(
    json.dumps([{"id": "ret-late", "why": "obsolete", "retirement_test": "tests/gguard.test.sh"}]), encoding="utf-8"
)
assert "R1" in rules_of(audit.audit_guards(cnt, counts=True))
edit_reg(cnt, lambda r: r.update({"beyond_audit_active": ["unknown-id"]}))
assert any(f.subject_id == "unknown-id" for f in audit.audit_guards(cnt, counts=True).findings)
edit_reg(cnt, lambda r: r.update({"beyond_audit_active": ["late"], "beyond_audit_retired": [{"point": "D1 fixture point"}]}))
assert audit.audit_guards(cnt, counts=True).ok

for mut_bad, mut_good, expected_rule in [
    (lambda g: g.update({"remedy": "ask an operator nicely"}), lambda g: g.update({"remedy": "config/flag or `git status`"}), "R2"),
    (lambda g: g.update({"remedy": "bin/missing-tool.sh"}), lambda g: g.update({"remedy": "bin/gguard.sh"}), "R2"),
    (lambda g: g.update({"remedy": "bin"}), lambda g: g.update({"remedy": "bin/gguard.sh"}), "R2"),
    (lambda g: g.update({"proxy": True}), lambda g: g.update({"proxy": True, "proxy_reason": "kernel opaque"}), "R3"),
    (lambda g: g.update({"fail_direction": "maybe"}), lambda g: g.update({"fail_direction": "open"}), "R4"),
    (lambda g: g.update({"layer": ["runtime-block"]}), lambda g: g.update({"layer": "runtime-block"}), "R4"),
    (lambda g: g.update({"layer": {"bad": 1}}), lambda g: g.update({"layer": "runtime-block"}), "R4"),
    (lambda g: g.update({"decision": ["deny"]}), lambda g: g.update({"decision": "deny"}), "R4"),
    (lambda g: g.update({"fail_direction": ["closed"]}), lambda g: g.update({"fail_direction": "closed"}), "R4"),
    (lambda g: g.update({"budget": 5}), lambda g: g.update({"budget": 5, "budget_reason": "bounded retries"}), "R5"),
    (lambda g: g.update({"layer": "runtime-warn-after-write"}), lambda g: g.update({"layer": "runtime-warn-after-write", "precheck_gap": "post-commit"}), "R6"),
    (lambda g: g.update({"instrumented": True}), lambda g: g.update({"instrumented": True}), "R8"),
    (lambda g: g.update({"exemptions": [{"case": "c1"}]}), lambda g: g.update({"exemptions": [{"case": "c1", "derivation": "d", "demotion": "ISSUE-1"}]}), "R9"),
]:
    d = make_repo()
    edit_reg(d, lambda r, mb=mut_bad: mb(r["guards"][0]))
    rep_mut = audit.audit_guards(d)
    assert not rep_mut.ok and rep_mut.exit_code == 1 and expected_rule in rules_of(rep_mut), f"expected {expected_rule} to fail"
    if expected_rule == "R8":
        (d / "bin/gguard.sh").write_text('fm_refuse gguard denied\n"$DIR/fm-guard-event.sh" gguard deny\n', encoding="utf-8")
    edit_reg(d, lambda r, mg=mut_good: mg(r["guards"][0]))
    assert audit.audit_guards(d).ok, f"expected {expected_rule} fix to pass"

# Malformed non-string types across registry, retired, and counts fields return findings without TypeError.
for bad_field, bad_val, exp_r in [
    ("id", ["gguard"], "R1"),
    ("invariant", ["inv"], "R1"),
    ("source", ["src"], "R3"),
    ("trigger", ["trig"], "R3"),
    ("proxy", "yes", "R3"),
    ("remedy", ["bin/gguard.sh"], "R2"),
    ("owner", ["bin/gguard.sh"], "R7"),
    ("test", ["tests/gguard.test.sh"], "R7"),
    ("telemetry", ["state/guard-events.jsonl"], "R8"),
    ("instrumented", "yes", "R8"),
    ("exemptions", "not-a-list", "R9"),
]:
    dt = make_repo()
    edit_reg(dt, lambda r, bf=bad_field, bv=bad_val: r["guards"][0].update({bf: bv}))
    rep_dt = audit.audit_guards(dt, counts=True)
    assert not rep_dt.ok and rep_dt.exit_code == 1 and exp_r in rules_of(rep_dt)
    assert audit.main(["--root", str(dt), "--counts"]) == 1

dt_ret = make_repo()
(dt_ret / "docs/guards/retired.json").write_text(
    json.dumps([{"id": "ret-bad", "why": ["list"], "retirement_test": ["tests/gguard.test.sh"]}]), encoding="utf-8"
)
rep_dt_ret = audit.audit_guards(dt_ret, counts=True)
assert not rep_dt_ret.ok and rep_dt_ret.exit_code == 1 and "R1" in rules_of(rep_dt_ret)

# R8 rejects writer names that appear only in comments, docstrings, or non-call text across sh, py, and js/ts.
r8c = make_repo()
edit_reg(r8c, lambda r: r["guards"][0].update({"instrumented": True}))
for sh_noncall in (
    "#!/usr/bin/env bash\n# fm-guard-event.sh gguard deny\nfm_refuse gguard 'denied'\n",
    "#!/usr/bin/env bash\necho 'see fm-guard-event.sh for details'\nfm_refuse gguard 'denied'\n",
    "#!/usr/bin/env bash\n[ -x \"$DIR/fm-guard-event.sh\" ] || true\nfm_refuse gguard 'denied'\n",
    "#!/usr/bin/env bash\ncat \"$DIR/fm-guard-event.sh\" >/dev/null\nfm_refuse gguard 'denied'\n",
    "#!/usr/bin/env bash\ngrep -q gguard \"$DIR/fm-guard-event.sh\" && fm_refuse gguard 'denied'\n",
):
    (r8c / "bin/gguard.sh").write_text(sh_noncall, encoding="utf-8")
    rep_r8_sh = audit.audit_guards(r8c)
    assert not rep_r8_sh.ok and rep_r8_sh.exit_code == 1 and "R8" in rules_of(rep_r8_sh)

(r8c / "bin/gguard.py").write_text('"""fm-guard-event.sh"""\n# fm_guard_event("gguard", "deny")\nW = "fm-guard-event.sh"\nfrom fm_refuse import fm_refuse\nfm_refuse("gguard", "denied")\n', encoding="utf-8")
edit_reg(r8c, lambda r: r["guards"][0].update({"owner": "bin/gguard.py", "remedy": "bin/gguard.py"}))
assert "R8" in rules_of(audit.audit_guards(r8c))
(r8c / "bin/gguard.py").write_text('import subprocess\nfrom fm_refuse import fm_refuse\nW = "bin/fm-guard-event.sh"\nsubprocess.run([W, "gguard", "deny"])\nfm_refuse("gguard", "denied")\n', encoding="utf-8")
assert audit.audit_guards(r8c).ok

(r8c / "bin/gguard.ts").write_text('// fm-guard-event.sh\n/* fm_guard_event("gguard", "deny") */\nconst W = "fm-guard-event.sh";\nexport const m = "REFUSED [gguard]: denied";\n', encoding="utf-8")
edit_reg(r8c, lambda r: r["guards"][0].update({"owner": "bin/gguard.ts", "remedy": "bin/gguard.ts"}))
assert "R8" in rules_of(audit.audit_guards(r8c))
(r8c / "bin/gguard.ts").write_text('import { execFile } from "node:child_process";\nimport { promisify } from "node:util";\nconst W = resolve(here, "fm-guard-event.sh");\nconst run = promisify(execFile);\nrun("python3", [resolve(here, "other.py")]);\nexport const m = "REFUSED [gguard]: denied";\n', encoding="utf-8")
assert "R8" in rules_of(audit.audit_guards(r8c)), "a writer constant plus an unrelated process call satisfied R8"
(r8c / "bin/gguard.ts").write_text('import { execFile } from "node:child_process";\nimport { promisify } from "node:util";\nconst W = resolve(here, "fm-guard-event.sh");\nconst run = promisify(execFile);\nrun("bash", [W, "gguard", "deny"]);\nexport const m = "REFUSED [gguard]: denied";\n', encoding="utf-8")
assert audit.audit_guards(r8c).ok
(r8c / "bin/gguard.ts").write_text('import { execFile } from "node:child_process";\nconst W = "fm-guard-event.sh";\nexecFile(W, ["gguard", "deny"]);\nexport const m = "REFUSED [gguard]: denied";\n', encoding="utf-8")
assert audit.audit_guards(r8c).ok

for js_writer_call in ('execFile(W, ["unknown-id", "deny"]);', 'execFile("bash", [W, "unknown-id", "deny"]);', 'execFile("bash", ["bin/fm-guard-event.sh", "unknown-id", "deny"]);'):
    (r8c / "bin/gguard.ts").write_text(f'import {{ execFile }} from "node:child_process";\nconst W = "fm-guard-event.sh";\n{js_writer_call}\nexport const m = "REFUSED [gguard]: denied";\n', encoding="utf-8")
    assert rules_of(audit.audit_guards(r8c)) == {"E2"}, f"E2 missed the literal ID in {js_writer_call}"
(r8c / "bin/gguard.ts").write_text('import { execFile } from "node:child_process";\nconst W = "fm-guard-event.sh";\nexecFile(W, ["gguard", "deny"]);\n', encoding="utf-8")
rep_js_direct = audit.audit_guards(r8c)
assert rep_js_direct.ok and not any(s.file == "bin/gguard.ts" for s in rep_js_direct.emissions_by_guard["gguard"]), "a direct writer call counted as a refusal site"

r7 = make_repo()
(r7 / "tests/second.test.sh").write_text("", encoding="utf-8")
edit_reg(r7, lambda r: r["guards"][0].update({"test": " tests/gguard.test.sh , tests/second.test.sh "}))
assert audit.audit_guards(r7).ok
for bad_test in ("", ",", ", ,", "tests", "bin", ".", "tests/gguard. test.sh", "tests/gguard.\x00test.sh", "tests/gguard.\x01test.sh"):
    edit_reg(r7, lambda r, bt=bad_test: r["guards"][0].update({"test": bt}))
    rep_r7_t = audit.audit_guards(r7)
    assert not rep_r7_t.ok and rep_r7_t.exit_code == 1 and "R7" in rules_of(rep_r7_t), f"expected R7 failure for test={bad_test!r}"
edit_reg(r7, lambda r: r["guards"][0].update({"test": "tests/gguard.test.sh", "owner": "bin"}))
assert "R7" in rules_of(audit.audit_guards(r7))
edit_reg(r7, lambda r: r["guards"][0].update({"test": "tests/gguard.test.sh", "owner": "bin/gguard.sh\nbin/wired.sh"}))
assert "R7" in rules_of(audit.audit_guards(r7))
edit_reg(r7, lambda r: r.update({"spec": "docs"}) or r["guards"][0].update({"owner": "bin/gguard.sh"}))
assert any(f.rule == "R7" and f.kind == "missing" for f in audit.audit_guards(r7).findings)
edit_reg(r7, lambda r: r.update({"spec": "docs/guard-spec.md"}))
(r7 / "docs/guard-spec.md").unlink()
rep_spec = audit.audit_guards(r7)
assert not rep_spec.ok and rep_spec.registry_missing_count == 1 and any(f.kind == "missing" for f in rep_spec.findings)

# --- (2) E1/E2 semantic emission across refactors, languages, and unknown IDs ---
sem = make_repo()
(sem / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n# wrapper only\n", encoding="utf-8")
assert "E1" in rules_of(audit.audit_guards(sem))

(sem / "bin/helper.py").write_text(
    'from fm_refuse import fm_refuse\ndef check(x):\n'
    '    if x == 1: fm_refuse("gguard", "one")\n'
    '    if x == 2: fm_refuse("gguard", "two")\n'
    '    if x == 3: fm_refuse("gguard", "three")\n',
    encoding="utf-8",
)
rep_py3 = audit.audit_guards(sem)
assert rep_py3.ok and len(rep_py3.emissions_by_guard["gguard"]) == 3

(sem / "bin/helper.py").unlink()
(sem / ".pi/extensions").mkdir(parents=True)
(sem / ".pi/extensions/ext.ts").write_text(
    'export const msg = "REFUSED [gguard]: consolidated";\n'
    'export const pilot = "REFUSED [FM-JEV-GUARD]: ignored uppercase pilot";\n',
    encoding="utf-8",
)
assert audit.audit_guards(sem).ok

(sem / "bin/unreg.mjs").write_text('import { fmRefuse } from "./fm_refuse.mjs";\nfmRefuse("unknown-js-guard", "x");\n', encoding="utf-8")
rep_e2 = audit.audit_guards(sem)
assert not rep_e2.ok and rep_e2.exit_code == 1 and any(f.rule == "E2" and f.subject_id == "unknown-js-guard" for f in rep_e2.findings)

# Multiline JS/TS and Bash calls: reject unregistered IDs (E2) and accept registered IDs (E1).
(sem / "bin/unreg.mjs").write_text(
    'import { fmRefuse } from "./fm_refuse.mjs";\n'
    'fmRefuse(\n'
    '  "unknown-js-multiline",\n'
    '  "split after paren",\n'
    ');\n',
    encoding="utf-8",
)
rep_e2_ml = audit.audit_guards(sem)
assert not rep_e2_ml.ok and rep_e2_ml.exit_code == 1 and any(f.rule == "E2" and f.subject_id == "unknown-js-multiline" for f in rep_e2_ml.findings)

(sem / ".pi/extensions/ext.ts").unlink()
(sem / "bin/unreg.mjs").write_text(
    'import { fmRefuse } from "./fm_refuse.mjs";\n'
    'fmRefuse(\n'
    '  /* comment after paren */\n'
    '  "gguard",\n'
    '  "registered multiline call",\n'
    ');\n',
    encoding="utf-8",
)
rep_e1_ml = audit.audit_guards(sem)
assert rep_e1_ml.ok and len(rep_e1_ml.emissions_by_guard["gguard"]) == 1 and rep_e1_ml.emissions_by_guard["gguard"][0].file == "bin/unreg.mjs"

(sem / "bin/gguard.sh").write_text("#!/usr/bin/env bash\nfm_refuse \\\n  unknown-sh-multiline \\\n  'msg'\n", encoding="utf-8")
rep_e2_sh_ml = audit.audit_guards(sem)
assert not rep_e2_sh_ml.ok and any(f.rule == "E2" and f.subject_id == "unknown-sh-multiline" for f in rep_e2_sh_ml.findings)

# Telemetry never satisfies E1: writer calls, event helpers, GUARDS maps, and legacy selectors on them are not refusal sites.
tel = make_repo()
edit_reg(tel, lambda r: r["guards"][0].update({"owner": "bin/gguard.sh, bin/gguard.py, bin/gguard.ts"}))
(tel / "bin/gguard.py").write_text("", encoding="utf-8")
(tel / "bin/gguard.ts").write_text("", encoding="utf-8")
for tel_file, tel_src in (
    ("bin/gguard.sh", '#!/usr/bin/env bash\n"$DIR/fm-guard-event.sh" gguard deny --task "$ID" || true\n'),
    ("bin/gguard.sh", "#!/usr/bin/env bash\ncase \"$1\" in\n  bad) fm_guard_event gguard deny ;;\nesac\n"),
    ("bin/gguard.py", 'import subprocess\nGUARDS = {"pre": "gguard"}\nW = "bin/fm-guard-event.sh"\nsubprocess.run([W, "gguard", "deny"])\nfm_guard_event("gguard", "deny")\n'),
    ("bin/gguard.ts", 'import { execFile } from "node:child_process";\nconst W = "fm-guard-event.sh";\nexecFile("bash", [W, "gguard", "deny"]);\nfm_guard_event("gguard", "deny");\n'),
):
    (tel / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
    (tel / tel_file).write_text(tel_src, encoding="utf-8")
    rep_tel = audit.audit_guards(tel)
    assert not rep_tel.ok and any(f.rule == "E1" and f.subject_id == "gguard" for f in rep_tel.findings), f"telemetry alone satisfied E1 in {tel_file}"
    assert not rep_tel.emissions_by_guard["gguard"], "telemetry was reported as an emission site"
    (tel / tel_file).write_text("" if tel_file != "bin/gguard.sh" else "#!/usr/bin/env bash\n", encoding="utf-8")
(tel / "bin/gguard.sh").write_text('#!/usr/bin/env bash\n"$DIR/fm-guard-event.sh" gguard deny \\\n  --rule only-telemetry || true\n', encoding="utf-8")
for tel_match in ("gguard deny", "--rule only-telemetry"):
    edit_reg(tel, lambda r, tm=tel_match: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": tm}]}))
    assert "E1" in rules_of(audit.audit_guards(tel)), "a legacy selector on a telemetry call satisfied E1"
    assert audit.tag_legacy_sites(tel, dry_run=True)["guards_migrated"] == 0, "the codemod would tag a telemetry call"
tel_pair_src = '#!/usr/bin/env bash\n# fm-guard: gguard\n"$DIR/fm-guard-event.sh" gguard bypass || true\n"$DIR/fm-guard-event.sh" gguard deny || true\n'
(tel / "bin/gguard.sh").write_text(tel_pair_src, encoding="utf-8")
edit_reg(tel, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "gguard bypass"}, {"file": "bin/gguard.sh", "match": "gguard deny"}]}))
rep_tp = audit.audit_guards(tel)
assert rep_tp.ok and len(rep_tp.emissions_by_guard["gguard"]) == 1 and audit.tag_legacy_sites(tel, dry_run=True)["guards_migrated"] == 0
for drop_tok in ("gguard bypass", "gguard deny", "# fm-guard: gguard"):
    (tel / "bin/gguard.sh").write_text("\n".join(ln for ln in tel_pair_src.splitlines() if drop_tok not in ln) + "\n", encoding="utf-8")
    assert "E1" in rules_of(audit.audit_guards(tel)), f"dropping {drop_tok} still passed E1"
edit_reg(tel, lambda r: r["guards"][0].pop("sites"))
(tel / "bin/gguard.sh").write_text('#!/usr/bin/env bash\nfm_refuse gguard denied\n"$DIR/fm-guard-event.sh" unknown-telemetry deny || true\n', encoding="utf-8")
rep_tel_e2 = audit.audit_guards(tel)
assert not rep_tel_e2.ok and any(f.rule == "E2" and f.subject_id == "unknown-telemetry" for f in rep_tel_e2.findings)

# Every supported refusal-call form reports its real ID (E2); data heredocs and their look-alike text do not.
forms = make_repo()
for form_src, form_id in (
    ('from fm_refuse import fm_refuse\nfm_refuse(guard_id="unknown-kw", message="blocked")\n', "unknown-kw"),
    ('from fm_refuse import fm_refuse\nfm_refuse(message="blocked", guard_id="unknown-kw-last")\n', "unknown-kw-last"),
):
    (forms / "bin/form.py").write_text(form_src, encoding="utf-8")
    assert any(f.rule == "E2" and f.subject_id == form_id for f in audit.audit_guards(forms).findings), f"missed {form_id}"
(forms / "bin/form.py").unlink()
for form_src, form_id in (
    ('case "$1" in\n  bad) fm_refuse unknown-arm blocked ;;\nesac\n', "unknown-arm"),
    ("FM_QUIET=1 OTHER='a b' fm_refuse unknown-env blocked\n", "unknown-env"),
    ("fm_refuse unknown-\\\nsplit 'msg'\n", "unknown-split"),
    ('msg="$(fm_refuse_format unknown-subst blocked)"\n', "unknown-subst"),
    ("python3 - \"$1\" <<'PY'\nfrom fm_refuse import fm_refuse\nfm_refuse(guard_id=\"unknown-heredoc-py\", message=\"blocked\")\nPY\n", "unknown-heredoc-py"),
    ("node --input-type=module - <<'JS'\nfmRefuse(\n  'unknown-heredoc-js',\n  'blocked');\nJS\n", "unknown-heredoc-js"),
    ("python3 - \"$(dirname \"$0\")\" <<'PY'\nfm_refuse(\"unknown-heredoc-arg\", \"blocked\")\nPY\n", "unknown-heredoc-arg"),
    ("out=\"$(cd \"$(dirname \"$0\")\" && python3 - <<'PY'\nfm_refuse(\"unknown-heredoc-nested\", \"blocked\")\nPY\n)\"\n", "unknown-heredoc-nested"),
    ("echo \"$(node - <<'JS'\nfmRefuse('unknown-heredoc-echo', 'blocked');\nJS\n)\"\n", "unknown-heredoc-echo"),
):
    (forms / "bin/form.sh").write_text("#!/usr/bin/env bash\n" + form_src, encoding="utf-8")
    rep_form = audit.audit_guards(forms)
    assert not rep_form.ok and any(f.rule == "E2" and f.subject_id == form_id for f in rep_form.findings), f"missed {form_id}"
(forms / "bin/form.sh").unlink()
(forms / "bin/gguard.sh").write_text(
    "#!/usr/bin/env bash\ncat <<'DOC'\nfm_refuse gguard example\nfm_refuse unknown-data example\n# fm-guard: gguard\nDOC\n", encoding="utf-8"
)
rep_data = audit.audit_guards(forms)
assert {(f.rule, f.subject_id) for f in rep_data.findings} == {("E1", "gguard")}, rep_data.findings
(forms / "bin/gguard.sh").write_text("#!/usr/bin/env bash\ncat >&2 <<EOF\nREFUSED [gguard]: $1\nEOF\n", encoding="utf-8")
assert audit.audit_guards(forms).ok, "a heredoc that prints the canonical refusal line is a live site"

# Help-only text (--help case arm including heredocs, usage() function, argparse help) never satisfies E1.
hlp = make_repo()
(hlp / "bin/gguard.sh").write_text(
    "#!/usr/bin/env bash\n"
    "usage() { echo 'REFUSED [gguard]: usage example'; }\n"
    "case \"${1:-}\" in\n"
    "  -h|--help)\n"
    "    cat <<'HELP'\n"
    "    example: case x in y) echo ok ;; esac\n"
    "HELP\n"
    "    echo 'gguard refuses pending work in help text'\n"
    "    exit 0\n"
    "    ;;\n"
    "esac\n",
    encoding="utf-8",
)
edit_reg(hlp, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "gguard refuses pending work in help text"}]}))
rep_hlp = audit.audit_guards(hlp)
assert not rep_hlp.ok and rep_hlp.exit_code == 1 and "E1" in rules_of(rep_hlp), "help-only text must not satisfy E1"
edit_reg(hlp, lambda r: r["guards"][0].pop("sites", None))
rep_hlp_sem = audit.audit_guards(hlp)
assert not rep_hlp_sem.ok and rep_hlp_sem.exit_code == 1 and "E1" in rules_of(rep_hlp_sem), "usage() REFUSED example must not satisfy E1"

hlp_py = make_repo()
(hlp_py / "bin/gguard.sh").unlink()
(hlp_py / "bin/gguard.py").write_text(
    "import argparse\n"
    "p = argparse.ArgumentParser(description='REFUSED [gguard]: description example')\n"
    "p.add_argument('--x', help='gguard refuses pending work in argparse help')\n",
    encoding="utf-8",
)
edit_reg(hlp_py, lambda r: r["guards"][0].update({
    "owner": "bin/gguard.py",
    "remedy": "bin/gguard.py",
    "sites": [{"file": "bin/gguard.py", "match": "gguard refuses pending work in argparse help"}],
}))
rep_hlp_py = audit.audit_guards(hlp_py)
assert not rep_hlp_py.ok and rep_hlp_py.exit_code == 1 and "E1" in rules_of(rep_hlp_py), "argparse help text must not satisfy E1"
edit_reg(hlp_py, lambda r: r["guards"][0].pop("sites", None))
rep_hlp_py_sem = audit.audit_guards(hlp_py)
assert not rep_hlp_py_sem.ok and rep_hlp_py_sem.exit_code == 1 and "E1" in rules_of(rep_hlp_py_sem), "argparse description REFUSED must not satisfy E1"

# --- (3) Phased legacy sites fallback across the guard's owner and emitters & tag_legacy_sites codemod ---

# A refusal call on a help-only line is not a site in any language.
hlp_call = make_repo()
for hc_file, hc_src in (
    ("bin/gguard.sh", "#!/usr/bin/env bash\nusage() {\n  fm_refuse gguard 'usage example'\n}\n"),
    ("bin/gguard.py", 'from fm_refuse import fm_refuse\ndef usage():\n    fm_refuse("gguard", "usage example")\n'),
    ("bin/gguard.mjs", 'export function usage() {\n  fmRefuse("gguard", "usage example");\n}\n'),
):
    (hlp_call / "bin/gguard.sh").unlink(missing_ok=True)
    (hlp_call / hc_file).write_text(hc_src, encoding="utf-8")
    edit_reg(hlp_call, lambda r, hf=hc_file: r["guards"][0].update({"owner": hf, "remedy": hf}))
    rep_hc = audit.audit_guards(hlp_call)
    assert "E1" in rules_of(rep_hc) and not rep_hc.emissions_by_guard["gguard"], f"a help-only refusal call satisfied E1 in {hc_file}"
    (hlp_call / hc_file).unlink()

# Quoted braces, heredocs, and case terminators never hide executable emissions (E2) or cut help ranges early (E1).
for hb_file, hb_src, exp_pairs in (
    ("bin/gguard.sh", '#!/usr/bin/env bash\nusage() { echo "{"; }\nfm_refuse unknown-id blocked\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.sh", '#!/usr/bin/env bash\nusage() {\n  echo "}"\n  fm_refuse gguard blocked\n}\n', {("E1", "gguard")}),
    ("bin/gguard.sh", '#!/usr/bin/env bash\nusage() { echo "}"; fm_refuse gguard blocked; }; fm_refuse unknown-id blocked\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.sh", "#!/usr/bin/env bash\nusage() {\n  x=$(cat <<'EOF'\n)\n}\nEOF\n  )\n  fm_refuse gguard blocked\n}\nfm_refuse unknown-id blocked\n", {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.sh", '#!/usr/bin/env bash\ncase "$1" in\n  -h|--help) echo ";; esac"; fm_refuse gguard blocked ;;\n  *) fm_refuse unknown-id blocked ;;\nesac\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.ts", 'function usage<T extends { a: string }>(x: T): { b: string } | null { console.log("}"); fmRefuse("gguard", "x"); }\nfmRefuse("unknown-id", "x");\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.mjs", 'function usage() { console.log("{"); }\nfmRefuse("unknown-id", "x");\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.sh", '#!/usr/bin/env bash\ncase "$1" in\n  -h) x=$(\n    echo hi\n    case "$2" in (a) echo esac ;; (b) echo ")" ;; esac\n  ); fm_refuse gguard blocked ;;\nesac\nfm_refuse unknown-id blocked\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.sh", '#!/usr/bin/env bash\nusage() {\n  time -p { echo hi; }\n  coproc worker { echo hi; }\n  echo &>/dev/null }\n  fm_refuse gguard blocked\n}\nfm_refuse unknown-id blocked\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.mjs", 'function usage() { if (a) /}/; fmRefuse("gguard", "x"); }\nfunction showUsage() { if (a) /{/g.test(s); }\nfmRefuse("unknown-id", "x");\nfunction other() { return 1; }\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.ts", 'export const printUsage: (x: string) => void = async (x: string): Promise<{ a: string }> => { console.log("}"); fmRefuse("gguard", "x"); }; fmRefuse("unknown-id", "x");\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.ts", 'const showHelp = function() { console.log("}"); fmRefuse("gguard", "x"); };\nconst usage = { msg: fmRefuse("unknown-id", "x") };\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.mjs", 'const usage = () => fmRefuse("gguard", "example");\nfmRefuse("unknown-id", "x");\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.ts", 'export const showUsage = async (x: boolean): Promise<void> =>\n  x\n    ? fmRefuse("gguard", "a")\n    : fmRefuse("gguard", "b")\nfmRefuse("unknown-id", "x")\n', {("E1", "gguard"), ("E2", "unknown-id")}),
    ("bin/gguard.mjs", 'const usage = x => fmRefuse("gguard", "x"), live = fmRefuse("unknown-id", "x");\n', {("E1", "gguard"), ("E2", "unknown-id")}),
):
    (hlp_call / hb_file).write_text(hb_src, encoding="utf-8")
    edit_reg(hlp_call, lambda r, hf=hb_file: r["guards"][0].update({"owner": hf, "remedy": hf}))
    rep_hb = audit.audit_guards(hlp_call)
    assert {(f.rule, f.subject_id) for f in rep_hb.findings} == exp_pairs, f"{hb_file} got {rep_hb.findings}"
    (hlp_call / hb_file).unlink()

# An f-string literal fragment that ends in a placeholder is not a complete ID; a call inside the placeholder still is.
fstr = make_repo()
(fstr / "bin/helper.py").write_text('kind = "a"\nprint(f"REFUSED: guard=release-{kind} blocked")\n', encoding="utf-8")
assert audit.audit_guards(fstr).ok, "an incomplete f-string ID fragment was reported"
(fstr / "bin/helper.py").write_text('from fm_refuse import fm_refuse\nprint(f"{fm_refuse(\'unknown-id\', \'x\')}")\n', encoding="utf-8")
assert "E2" in rules_of(audit.audit_guards(fstr)), "a call inside an f-string placeholder was missed"

leg = make_repo()
(leg / "bin/gguard.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")
edit_reg(leg, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "legacy exact prose refusal", "within": "if [ -n"}]}))
assert audit.audit_guards(leg).ok

(leg / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n. bin/gguard-split.sh\n", encoding="utf-8")
(leg / "bin/gguard-split.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")
edit_reg(leg, lambda r: r["guards"][0].update({"emitters": ["bin/gguard-split.sh"]}))
rep_fb = audit.audit_guards(leg)
assert rep_fb.ok and rep_fb.emissions_by_guard["gguard"][0].file == "bin/gguard-split.sh", "phased fallback covers the guard's emitters"

(leg / "bin/gguard-split.sh").unlink()
(leg / "tests/gguard.test.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")
rep_nonrt = audit.audit_guards(leg)
assert not rep_nonrt.ok and "E1" in rules_of(rep_nonrt), "fallback must not match non-runtime test files"
(leg / "bin/gguard-split.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")

dry = audit.tag_legacy_sites(leg, dry_run=True)
assert dry["guards_migrated"] == 1 and "sites" in json.loads((leg / "docs/guards/registry.json").read_text())["guards"][0]
applied = audit.tag_legacy_sites(leg, dry_run=False)
assert applied == dry and "sites" not in json.loads((leg / "docs/guards/registry.json").read_text())["guards"][0]
assert "# fm-guard: gguard" in (leg / "bin/gguard-split.sh").read_text() and audit.audit_guards(leg).ok

# Every selector is its own required location: a guard with several, or with a semantic site beside its selector, keeps them through migration.
no_tags = {"guards_migrated": 0, "tags_inserted": 0, "files_modified": 0}
multi = make_repo()
multi_src = "#!/usr/bin/env bash\necho 'first required refusal' >&2\necho 'second required refusal' >&2\n"
(multi / "bin/gguard.sh").write_text(multi_src, encoding="utf-8")
edit_reg(multi, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "first required refusal"}, {"file": "bin/gguard.sh", "match": "second required refusal"}]}))
assert audit.audit_guards(multi).ok and audit.tag_legacy_sites(multi) == no_tags and (multi / "bin/gguard.sh").read_text() == multi_src
(multi / "bin/gguard.sh").write_text(multi_src.replace("echo 'second required refusal' >&2\n", ""), encoding="utf-8")
assert any(f.rule == "E1" and "second required refusal" in f.message for f in audit.audit_guards(multi).findings), "migration dropped a required location"
edit_reg(multi, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "first required refusal"}]}))
(multi / "bin/gguard.sh").write_text(multi_src + "# fm-guard: gguard\ntrue\n", encoding="utf-8")
assert audit.audit_guards(multi).ok and audit.tag_legacy_sites(multi) == no_tags
(multi / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n# fm-guard: gguard\ntrue\n", encoding="utf-8")
assert "E1" in rules_of(audit.audit_guards(multi)), "migration dropped a selector beside a semantic site"

# A selector never falls back to a file another selector of the guard declares: each declared location needs its own match.
indep = make_repo()
(indep / "bin/gguard.sh").write_text("#!/usr/bin/env bash\ngguard_refuse() { echo 'shared refusal' >&2; }\n", encoding="utf-8")
(indep / "bin/gguard-caller.sh").write_text("#!/usr/bin/env bash\ngguard_refuse\n", encoding="utf-8")
edit_reg(indep, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "gguard_refuse"}, {"file": "bin/gguard-caller.sh", "match": "gguard_refuse"}]}))
assert audit.audit_guards(indep).ok
(indep / "bin/gguard-caller.sh").write_text("#!/usr/bin/env bash\ntrue\n", encoding="utf-8")
assert any(f.rule == "E1" and "'gguard_refuse' in bin/gguard-caller.sh matches no site" in f.message for f in audit.audit_guards(indep).findings), "another selector's declared file satisfied a deleted location"

# Quoted shell text and JavaScript string contents are data: a tag or call inside them is not a site.
strd = make_repo()
edit_reg(strd, lambda r: r["guards"][0].update({"owner": "bin/gguard.sh, bin/gguard.mjs"}))
(strd / "bin/gguard.sh").write_text("#!/usr/bin/env bash\nnote='\n# fm-guard: gguard\n# fm-guard: unknown-id\nfm_refuse unknown-id blocked\n'\n", encoding="utf-8")
(strd / "bin/gguard.mjs").write_text("const a = 'call fmRefuse(\"unknown-id\", \"x\") guardEvent(\"unknown-id\")';\nconst b = `fmRefuse(\"gguard\", \"x\")`;\n", encoding="utf-8")
rep_strd = audit.audit_guards(strd)
assert rules_of(rep_strd) == {"E1"} and not rep_strd.emissions_by_guard["gguard"], f"string data counted as a site: {rep_strd.findings}"
(strd / "bin/gguard.mjs").write_text("const b = `${fmRefuse(\"gguard\", \"x\")}`;\n", encoding="utf-8")
assert audit.audit_guards(strd).ok, "a call inside a template expression is executable"
(strd / "bin/gguard.mjs").write_text("export {};\n", encoding="utf-8")
(strd / "bin/gguard.sh").write_text("#!/usr/bin/env bash\nout=$(\n  # fm-guard: gguard\n  true\n)\n", encoding="utf-8")
assert audit.audit_guards(strd).ok, "a comment inside a command substitution is a real tag"

stale = make_repo()
edit_reg(stale, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "deleted refusal prose"}]}))
rep_stale_marker = audit.audit_guards(stale)
assert not rep_stale_marker.ok and any(
    f.rule == "E1" and "site marker 'deleted refusal prose' in bin/gguard.sh matches no site" in f.message for f in rep_stale_marker.findings
), "a stale marker must fail E1 even when the guard emits semantically"

# The fallback stays inside the guard's owner and emitters: an unrelated runtime file is not evidence, and is never tagged.
scope = make_repo()
unrelated_src = "#!/usr/bin/env bash\necho 'legacy exact prose refusal' >&2\n"
(scope / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
(scope / "bin/unrelated.sh").write_text(unrelated_src, encoding="utf-8")
edit_reg(scope, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "legacy exact prose refusal"}]}))
rep_scope = audit.audit_guards(scope)
assert not rep_scope.ok and any(f.rule == "E1" and "matches no site" in f.message for f in rep_scope.findings), "an unrelated runtime file satisfied the selector"
assert audit.tag_legacy_sites(scope)["tags_inserted"] == 0 and (scope / "bin/unrelated.sh").read_text() == unrelated_src

# A selector, owner, or emitter path outside the repository is never evidence, and is never tagged.
esc = make_repo()
esc_out = tmp / "escape-outside.sh"
esc_src = "#!/usr/bin/env bash\necho 'outside prose refusal' >&2\n"
esc_out.write_text(esc_src, encoding="utf-8")
(esc / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
for esc_file in (str(esc_out), "../escape-outside.sh"):
    edit_reg(esc, lambda r, ef=esc_file: r["guards"][0].update({"sites": [{"file": ef, "match": "outside prose refusal"}]}))
    rep_esc = audit.audit_guards(esc)
    assert not rep_esc.ok and any(f.rule == "E1" and "outside the repository" in f.message for f in rep_esc.findings), f"{esc_file} satisfied the selector"
    assert audit.tag_legacy_sites(esc) == no_tags and esc_out.read_text() == esc_src, f"the codemod tagged {esc_file}"
    assert "sites" in json.loads((esc / "docs/guards/registry.json").read_text())["guards"][0]
edit_reg(esc, lambda r: r["guards"][0].update({"emitters": [str(esc_out)], "sites": [{"file": "bin/gguard.sh", "match": "outside prose refusal"}]}))
rep_esc_fb = audit.audit_guards(esc)
assert not rep_esc_fb.ok and any(f.rule == "E1" and "matches no site" in f.message for f in rep_esc_fb.findings), "an out-of-repository emitter satisfied the selector"
assert audit.tag_legacy_sites(esc) == no_tags and esc_out.read_text() == esc_src, "the codemod tagged an out-of-repository emitter"

# The codemod refuses every selector the audit refuses, even when the owner holds the match text.
bad_sel = make_repo()
bad_sel_src = "#!/usr/bin/env bash\nif true; then\n  echo 'outside prose refusal' >&2\nfi\n"
(bad_sel / "bin/gguard.sh").write_text(bad_sel_src, encoding="utf-8")
for bad_marker in (
    {"file": str(esc_out), "match": "outside prose refusal"},
    {"file": "../escape-outside.sh", "match": "outside prose refusal"},
    {"file": "bin/gguard.sh", "match": "outside prose refusal", "within": None},
    {"file": "bin/gguard.sh", "match": "outside prose refusal", "within": ""},
    {"file": "bin/gguard.sh", "match": "outside prose refusal", "within": 5},
):
    edit_reg(bad_sel, lambda r, bm=bad_marker: r["guards"][0].update({"sites": [bm]}))
    assert "E1" in rules_of(audit.audit_guards(bad_sel))
    assert audit.tag_legacy_sites(bad_sel) == no_tags and (bad_sel / "bin/gguard.sh").read_text() == bad_sel_src, f"the codemod migrated the invalid selector {bad_marker}"
    assert "sites" in json.loads((bad_sel / "docs/guards/registry.json").read_text())["guards"][0]

# Two selectors that reach one file through its real path and a symlink both keep their tags.
two = make_repo()
(two / "bin/gguard.sh").write_text("#!/usr/bin/env bash\necho 'first legacy refusal' >&2\necho 'second legacy refusal' >&2\n", encoding="utf-8")
(two / "bin/alias.sh").symlink_to("gguard.sh")
(two / "tests/hguard.test.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
edit_reg(two, lambda r: (
    r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "first legacy refusal"}]}),
    r["guards"].append({**base_guard("hguard"), "owner": "bin/alias.sh", "remedy": "bin/alias.sh --repair", "sites": [{"file": "bin/alias.sh", "match": "second legacy refusal"}]}),
    r.update({"audited": 2}),
))
assert audit.audit_guards(two).ok
assert audit.tag_legacy_sites(two) == {"guards_migrated": 2, "tags_inserted": 2, "files_modified": 1}
assert (two / "bin/gguard.sh").read_text() == "#!/usr/bin/env bash\n# fm-guard: gguard\necho 'first legacy refusal' >&2\n# fm-guard: hguard\necho 'second legacy refusal' >&2\n"
assert (two / "bin/alias.sh").is_symlink() and audit.audit_guards(two).ok

# The codemod adds only its tag line: every other byte of a non-UTF-8 source file stays the same.
enc = make_repo()
(enc / "bin/gguard.sh").unlink()
enc_head = b"# -*- coding: latin-1 -*-\nNAME = '\xe9'\ndef check():\n"
enc_tail = b"    print('legacy exact prose refusal')\n"
(enc / "bin/gguard.py").write_bytes(enc_head + enc_tail)
edit_reg(enc, lambda r: r["guards"][0].update({"owner": "bin/gguard.py", "remedy": "bin/gguard.py", "sites": [{"file": "bin/gguard.py", "match": "legacy exact prose refusal"}]}))
assert audit.tag_legacy_sites(enc)["tags_inserted"] == 1
assert (enc / "bin/gguard.py").read_bytes() == enc_head + b"    # fm-guard: gguard\n" + enc_tail, "the codemod changed bytes outside its tag line"

# A runtime file that is a symlink to a file outside the repository is never evidence.
lnk = make_repo()
lnk_out = tmp / "linked-outside.sh"
lnk_out.write_text("#!/usr/bin/env bash\n# fm-guard: gguard\nfm_refuse unknown-id blocked\n", encoding="utf-8")
(lnk / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
(lnk / "bin/linked.sh").symlink_to(lnk_out)
rep_lnk = audit.audit_guards(lnk)
assert rules_of(rep_lnk) == {"E1"} and not rep_lnk.emissions_by_guard["gguard"], f"an out-of-repository symlink target was read: {rep_lnk.findings}"
(lnk / "bin/linked.sh").unlink()
(lnk / "bin/linked.sh").symlink_to("gguard.sh")
(lnk / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n# fm-guard: gguard\n", encoding="utf-8")
assert audit.audit_guards(lnk).ok, "a symlink to a file inside the repository stays readable"

# A selector matches executable text only: trailing comments, docstrings, and block comments are not sites.
cmt = make_repo()
edit_reg(cmt, lambda r: r["guards"][0].update({"owner": "bin/gguard.sh, bin/gguard.py, bin/gguard.mjs", "sites": [{"file": "bin/gguard.sh", "match": "legacy exact prose refusal"}]}))
for cmt_file, cmt_src in (
    ("bin/gguard.sh", "#!/usr/bin/env bash\ntrue # echo 'legacy exact prose refusal' >&2\n"),
    ("bin/gguard.py", 'def check():\n    """Explain.\n\n    legacy exact prose refusal\n    """\n    return 0  # legacy exact prose refusal\n'),
    ("bin/gguard.mjs", "/*\n * legacy exact prose refusal\n */\nexport const ok = 1; // legacy exact prose refusal\n"),
):
    for other in ("bin/gguard.sh", "bin/gguard.py", "bin/gguard.mjs"):
        (cmt / other).write_text("", encoding="utf-8")
    (cmt / cmt_file).write_text(cmt_src, encoding="utf-8")
    edit_reg(cmt, lambda r, cf=cmt_file: r["guards"][0]["sites"][0].update({"file": cf}))
    assert "E1" in rules_of(audit.audit_guards(cmt)), f"comment or documentation text satisfied E1 in {cmt_file}"
    assert audit.tag_legacy_sites(cmt, dry_run=True)["guards_migrated"] == 0, f"the codemod would tag comment text in {cmt_file}"
(cmt / "bin/gguard.py").write_text('def check():\n    raise SystemExit("legacy exact prose refusal")\n', encoding="utf-8")
edit_reg(cmt, lambda r: r["guards"][0]["sites"][0].update({"file": "bin/gguard.py"}))
assert audit.audit_guards(cmt).ok

# The codemod never writes into shell payload: a backslash-joined heredoc line or an ANSI-C string keeps its bytes.
for ctx_name, ctx_src in (
    ("joined", "#!/usr/bin/env bash\ncat <<EOF\nfirst \\\nEOF\n  legacy shell payload refusal\nEOF\n"),
    ("ansi", "#!/usr/bin/env bash\nmsg=$'it\\'s\n  legacy shell payload refusal\nend'\nprintf '%s\\n' \"$msg\"\n"),
):
    ctxr = make_repo()
    (ctxr / "bin/gguard.sh").write_text(ctx_src, encoding="utf-8")
    edit_reg(ctxr, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "legacy shell payload refusal"}]}))
    before_run = subprocess.run(["/bin/bash", str(ctxr / "bin/gguard.sh")], capture_output=True, text=True)
    assert before_run.returncode == 0 and "legacy shell payload refusal" in before_run.stdout, before_run
    assert audit.tag_legacy_sites(ctxr) == {"guards_migrated": 0, "tags_inserted": 0, "files_modified": 0}, f"{ctx_name} payload was tagged"
    after_run = subprocess.run(["/bin/bash", str(ctxr / "bin/gguard.sh")], capture_output=True, text=True)
    assert after_run.stdout == before_run.stdout and "sites" in json.loads((ctxr / "docs/guards/registry.json").read_text())["guards"][0]

emb = make_repo()
node_host = (
    "#!/usr/bin/env bash\n"
    "node - \"$1\" <<'NODE-SCRIPT'\n"
    "const v = process.argv[2];\n"
    "if (v === 'bad') {\n"
    "  throw new Error(\n"
    "    `legacy node refusal ${v}`);\n"
    "}\n"
    "NODE-SCRIPT\n"
)
(emb / "bin/gguard.sh").write_text(node_host, encoding="utf-8")
quoted_host = (
    "#!/usr/bin/env bash\n"
    "out=\"$(node - \"$1\" <<\"NODE-QUOTED\"\n"
    "const q = `say \"hi`;\n"
    "if (process.argv[2] === 'bad') {\n"
    "  throw new Error(\n"
    "    `legacy quoted refusal ${q}`);\n"
    "}\n"
    "NODE-QUOTED\n"
    ")\"\n"
    "printf '%s' \"$out\"\n"
)
(emb / "bin/gquoted.sh").write_text(quoted_host, encoding="utf-8")
(emb / "tests/gquoted.test.sh").write_text("", encoding="utf-8")
unquoted_hd_host = (
    "#!/usr/bin/env bash\n"
    "node - \"$1\" <<-NODE-TAB\n"
    "\tif (process.argv[2] === 'bad') {\n"
    "\t  throw new Error('legacy hyphen-tab refusal');\n"
    "\t}\n"
    "\tNODE-TAB\n"
)
(emb / "bin/gtab.sh").write_text(unquoted_hd_host, encoding="utf-8")
(emb / "tests/gtab.test.sh").write_text("", encoding="utf-8")
(emb / "bin/gjs.mjs").write_text(
    "export const note = `first line\nlegacy template refusal\n`;\n", encoding="utf-8"
)
(emb / "bin/gtop.sh").write_text("#!/usr/bin/env bash\necho 'legacy top refusal' >&2\n", encoding="utf-8")
yaml_host = "prompt: |\n  first line\n  legacy yaml refusal\nenabled: false\n"
(emb / "bin/gyml.yml").write_text(yaml_host, encoding="utf-8")
(emb / "tests/gjs.test.sh").write_text("", encoding="utf-8")
(emb / "tests/gtop.test.sh").write_text("", encoding="utf-8")
(emb / "tests/gyml.test.sh").write_text("", encoding="utf-8")
gjs, gtop, gyml, gtab = base_guard("gjs"), base_guard("gtop"), base_guard("gyml"), base_guard("gtab")
gjs["owner"] = "bin/gjs.mjs"
gjs["remedy"] = "bin/gjs.mjs"
gyml["owner"] = "bin/gyml.yml"
gyml["remedy"] = "bin/gyml.yml"
gtab["owner"] = "bin/gtab.sh"
gtab["remedy"] = "bin/gtab.sh"
for g, f, m in (
    (None, "bin/gguard.sh", "legacy node refusal"),
    (gjs, "bin/gjs.mjs", "legacy template refusal"),
    (gtop, "bin/gtop.sh", "legacy top refusal"),
    (base_guard("gquoted"), "bin/gquoted.sh", "legacy quoted refusal"),
    (gtab, "bin/gtab.sh", "legacy hyphen-tab refusal"),
    (gyml, "bin/gyml.yml", "legacy yaml refusal"),
):
    if g is None:
        edit_reg(emb, lambda r, f=f, m=m: r["guards"][0].update({"sites": [{"file": f, "match": m}]}))
    else:
        g["sites"] = [{"file": f, "match": m}]
        edit_reg(emb, lambda r, g=g: r["guards"].append(g))
assert audit.audit_guards(emb).ok
embedded_mjs = (emb / "bin/gjs.mjs").read_text()
assert audit.tag_legacy_sites(emb) == {"guards_migrated": 1, "tags_inserted": 1, "files_modified": 1}
kept = {g["id"]: g for g in json.loads((emb / "docs/guards/registry.json").read_text())["guards"]}
assert "sites" in kept["gguard"] and "sites" in kept["gjs"] and "sites" in kept["gquoted"] and "sites" in kept["gtab"] and "sites" not in kept["gtop"]
assert "sites" in kept["gyml"] and (emb / "bin/gyml.yml").read_text() == yaml_host, "a tag must never land inside a YAML block scalar"
assert (emb / "bin/gguard.sh").read_text() == node_host and (emb / "bin/gjs.mjs").read_text() == embedded_mjs
assert (emb / "bin/gquoted.sh").read_text() == quoted_host and (emb / "bin/gtab.sh").read_text() == unquoted_hd_host
for host, delim in (("bin/gguard.sh", "NODE-SCRIPT"), ("bin/gquoted.sh", "NODE-QUOTED"), ("bin/gtab.sh", "NODE-TAB")):
    body_lines = (emb / host).read_text().splitlines()
    start_i = next(i for i, ln in enumerate(body_lines) if delim in ln) + 1
    end_i = next(i for i in range(start_i, len(body_lines)) if body_lines[i].lstrip("\t") == delim)
    js_body = tmp / f"check-{delim}.js"
    js_body.write_text("\n".join(body_lines[start_i:end_i]) + "\n", encoding="utf-8")
    chk = subprocess.run(["node", "--check", str(js_body)], capture_output=True, text=True)
    assert chk.returncode == 0, f"node --check failed for {host}: {chk.stderr}"
    node_run = subprocess.run(["bash", str(emb / host), "ok"], capture_output=True, text=True)
    assert node_run.returncode == 0, node_run.stderr
assert subprocess.run(["/bin/bash", "-n", str(emb / "bin/gtop.sh")], capture_output=True, text=True).returncode == 0
assert audit.audit_guards(emb).ok

shb = make_repo()
shb_src = "#!/usr/bin/env bash \\\necho 'shebang-continued refusal' >&2\n"
(shb / "bin/gguard.sh").write_text(shb_src, encoding="utf-8")
edit_reg(shb, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "shebang-continued refusal"}]}))
assert audit.tag_legacy_sites(shb) == {"guards_migrated": 0, "tags_inserted": 0, "files_modified": 0}
assert (shb / "bin/gguard.sh").read_text() == shb_src and "sites" in json.loads((shb / "docs/guards/registry.json").read_text())["guards"][0]

# --- (4) W1 harness hook wiring, tracked-vs-untracked scope, & JSON-vs-JS boundary ---
w1 = make_repo()
(w1 / ".claude/settings.json").write_text(
    '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"test -f \\"$CLAUDE_PROJECT_DIR\\"/.claude/settings.json && \\"$CLAUDE_PROJECT_DIR\\"/bin/wired.sh"}]}]}}',
    encoding="utf-8",
)
assert audit.audit_guards(w1).ok
(w1 / "bin/wired.sh").unlink()
rep_w1 = audit.audit_guards(w1)
assert not rep_w1.ok and rep_w1.wiring_missing_count == 1
assert any(f.rule == "W1" and f.subject_id == "bin/wired.sh" and "registration=.claude/settings.json" in f.message for f in rep_w1.findings)

w1_scope = make_repo(git_init=True)
(w1_scope / ".codex").mkdir(parents=True)
(w1_scope / ".codex/draft-hooks.json").write_text('{"command":"$FM_ROOT/bin/missing-draft-hook.sh"}\n', encoding="utf-8")
assert ".codex/draft-hooks.json" in git(w1_scope, "ls-files", "--others", "--exclude-standard").splitlines()
rep_w1_untracked = audit.audit_guards(w1_scope)
assert rep_w1_untracked.ok and rep_w1_untracked.exit_code == 0 and rep_w1_untracked.wiring_missing_count == 0
assert audit.main(["--root", str(w1_scope)]) == 0
rep_w1_explicit = audit.audit_guards(w1_scope, extra_registrations=(".codex/draft-hooks.json",))
assert not rep_w1_explicit.ok and rep_w1_explicit.exit_code == 1 and rep_w1_explicit.wiring_missing_count == 1
assert any(f.rule == "W1" and f.subject_id == "bin/missing-draft-hook.sh" and f.message == "registration=.codex/draft-hooks.json" for f in rep_w1_explicit.findings)
assert audit.main(["--root", str(w1_scope), "--registrations", ".codex/draft-hooks.json"]) == 1
git(w1_scope, "add", ".codex/draft-hooks.json")
rep_w1_tracked = audit.audit_guards(w1_scope)
assert not rep_w1_tracked.ok and rep_w1_tracked.wiring_missing_count == 1

w1_json = make_repo()
(w1_json / ".claude/settings.json").write_text(
    '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"test -f \\"$CLAUDE_PROJECT_DIR\\"/bin/absent-config.json"}]}]}}',
    encoding="utf-8",
)
rep_w1_json = audit.audit_guards(w1_json)
assert rep_w1_json.ok and rep_w1_json.wiring_missing_count == 0 and rep_w1_json.wired_paths_count == 0

# --- (5) X1 retired-guard resurrection and retirement_test path masking ---
x1 = make_repo(git_init=True)
(x1 / "tests/fm-retired-gone-guard.test.sh").write_text("# gone-guard stays retired\n", encoding="utf-8")
(x1 / "bin/hints.sh").write_text("#!/usr/bin/env bash\n# tests/fm-retired-gone-guard.test.sh 1200\n", encoding="utf-8")
(x1 / "docs/guards/retired.json").write_text(
    json.dumps([{"id": "gone-guard", "why": "cut", "retirement_test": "tests/fm-retired-gone-guard.test.sh"}]), encoding="utf-8"
)
git(x1, "add", "-A")
git(x1, "commit", "-qm", "retire")
assert audit.audit_guards(x1).ok
with (x1 / "bin/hints.sh").open("a", encoding="utf-8") as fh:
    fh.write("tests/fm-retired-gone-guard.test.sh resurrects gone-guard\n")
rep_x1 = audit.audit_guards(x1)
assert not rep_x1.ok and rep_x1.resurrected_count == 1
assert any(f.rule == "X1" and f.subject_id == "gone-guard" and f.message == "bin/hints.sh:3" for f in rep_x1.findings)

# Paths from Git arrive exact: a colon or a non-ASCII character in a path hides neither a retired ID nor a runtime change.
(x1 / "bin/hints.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
(x1 / "bin/legacy:adapter.sh").write_text("#!/usr/bin/env bash\necho gone-guard\n", encoding="utf-8")
assert any(f.rule == "X1" and f.message == "bin/legacy:adapter.sh:2" for f in audit.audit_guards(x1).findings), "X1 missed a retired ID in a path that contains a colon"

uni = make_repo(git_init=True)
(uni / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n. bin/café.sh\n", encoding="utf-8")
(uni / "bin/café.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'denied'\n", encoding="utf-8")
git(uni, "add", "-A")
git(uni, "commit", "-qm", "split")
assert audit.audit_guards(uni, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False).ok
(uni / "bin/café.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
assert "E1" in rules_of(audit.audit_guards(uni, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)), "new-or-touched missed a runtime change in a non-ASCII path"

# --- (6) Shrink-only allowlist STALE/S5 ratchet & new-or-touched telemetry ---
rat = make_repo(git_init=True)
(rat / "bin/gguard.sh").unlink()
for num in ("01", "1"):
    (rat / f"bin/{num}.sh").write_text(f"# fm-guard: {num}\n", encoding="utf-8")
    (rat / f"tests/{num}.test.sh").write_text("", encoding="utf-8")
g01, g1 = base_guard("01"), base_guard("1")
g01["fail_direction"] = "unspecified"
edit_reg(rat, lambda r: r.update({"guards": [g01, g1]}))
(rat / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,"allowed":[{"id":"01","rule":"R4"}]}\n', encoding="utf-8")
git(rat, "add", "-A")
git(rat, "commit", "-qm", "sealed-base")

assert audit.audit_guards(rat, mode="enforce").ok
edit_reg(rat, lambda r: r["guards"][0].update({"fail_direction": "closed"}))
rep_stale = audit.audit_guards(rat, mode="enforce")
assert not rep_stale.ok and len(rep_stale.stale_entries) == 1 and rep_stale.stale_entries[0].subject_id == "01"
assert audit.audit_guards(rat, mode="report").exit_code == 0

edit_reg(rat, lambda r: r["guards"][0].update({"fail_direction": "unspecified"}))
(rat / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,"allowed":[]}\n', encoding="utf-8")
git(rat, "commit", "-qam", "unallowlisted-legacy-01")

ev_log = tmp / "touched-events.jsonl"
os.environ["FM_GUARD_EVENT_LOG"] = str(ev_log)
os.environ["FM_GUARD_LINT_EVENT_ACTOR"] = "gate"
edit_reg(rat, lambda r: r["guards"][1].update({"source": "updated source"}))
assert audit.main(["--root", str(rat), "--mode", "new-or-touched", "--base", "HEAD", "--json"]) == 0

edit_reg(rat, lambda r: r["guards"][0].update({"source": "touched 01"}))
assert audit.main(["--root", str(rat), "--mode", "new-or-touched", "--base", "HEAD"]) == 1

edit_reg(rat, lambda r: r["guards"][0].update({"fail_direction": "closed"}))
(rat / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,"allowed":[{"id":"01","rule":"R4"}]}\n', encoding="utf-8")
rep_s5 = audit.audit_guards(rat, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_s5.ok and "S5" in rules_of(rep_s5)

bad_base = make_repo()
valid_reg_bytes = (bad_base / "docs/guards/registry.json").read_bytes()
(bad_base / "docs/guards/registry.json").write_text('{"guards":["corrupt"]}\n', encoding="utf-8")
git(bad_base, "init", "-q")
git(bad_base, "add", "-A")
git(bad_base, "commit", "-qm", "corrupt-base")
(bad_base / "docs/guards/registry.json").write_bytes(valid_reg_bytes)
assert audit.main(["--root", str(bad_base), "--mode", "new-or-touched", "--base", "HEAD"]) == 1

events = [json.loads(line) for line in ev_log.read_text(encoding="utf-8").splitlines()]
assert [(e["guard"], e["decision"], e["source_ok"], e["actor"]) for e in events] == [
    ("guard-lint-touched-registry", "allow", True, "gate"),
    ("guard-lint-touched-registry", "deny", True, "gate"),
    ("guard-lint-touched-registry", "error", False, "gate"),
]

unavailable = tmp / "not-a-directory"
unavailable.write_text("", encoding="utf-8")
os.environ["FM_GUARD_EVENT_LOG"] = str(unavailable / "events.jsonl")
edit_reg(rat, lambda r: r["guards"][0].update({"fail_direction": "unspecified"}))
(rat / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,"allowed":[]}\n', encoding="utf-8")
assert audit.main(["--root", str(rat), "--mode", "new-or-touched", "--base", "HEAD"]) == 1, "an unavailable event log changed the touched refusal"
edit_reg(rat, lambda r: r["guards"][0].update({"fail_direction": "closed"}))
assert audit.main(["--root", str(rat), "--mode", "new-or-touched", "--base", "HEAD"]) == 0, "an unavailable event log changed the clean verdict"
os.environ.pop("FM_GUARD_EVENT_LOG")
os.environ.pop("FM_GUARD_LINT_EVENT_ACTOR")
assert not Path(os.environ["FM_HOME"]).exists(), "missing FM_HOME must never be created"

# --- (7) Registry load failures, sealed schema, touched duplicates/invariants, and usage errors ---
no_reg = make_repo()
(no_reg / "docs/guards/registry.json").unlink()
assert audit.main(["--root", str(no_reg)]) == 1 and audit.audit_guards(no_reg).exit_code == 1
(no_reg / "docs/guards/registry.json").write_text("{not json\n", encoding="utf-8")
assert audit.main(["--root", str(no_reg)]) == 1 and audit.audit_guards(no_reg).exit_code == 1
(no_reg / "docs/guards/registry.json").write_text('{"guards": {}}\n', encoding="utf-8")
assert audit.main(["--root", str(no_reg)]) == 1

sealed = make_repo(git_init=True)
(sealed / "docs/guards/lint-allowlist.json").write_text('{"schema_version":1,"allowed":[]}\n', encoding="utf-8")
rep_unseal = audit.audit_guards(sealed, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_unseal.ok and any(f.rule == "S5" and f.subject_id == "allowlist" for f in rep_unseal.findings)
for bad_allow in ('"allowed":[null]', '"unused":[]', '"allowed":null', '"allowed":[null,{"id":"allowlist","rule":"S5"}]'):
    (sealed / "docs/guards/lint-allowlist.json").write_text('{"schema_version":2,' + bad_allow + '}\n', encoding="utf-8")
    for bad_mode in ("enforce", "new-or-touched"):
        rep_bad_row = audit.audit_guards(sealed, mode=bad_mode, base_ref="HEAD", emit_touched_telemetry=False)
        assert not rep_bad_row.ok and any(f.rule == "S5" and f.subject_id == "allowlist" for f in rep_bad_row.findings), f"malformed allowlist {bad_allow} passed {bad_mode}"

touched_dup = make_repo(git_init=True)
edit_reg(touched_dup, lambda r: r["guards"].append(copy.deepcopy(r["guards"][0])))
rep_tdup = audit.audit_guards(touched_dup, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_tdup.ok and any(f.rule == "R1" and f.subject_id == "gguard" and f.message == "duplicate guard id" for f in rep_tdup.findings)

touched_inv = make_repo(git_init=True)
(touched_inv / "bin/g2.sh").write_text("fm_refuse g2 'no'\n", encoding="utf-8")
(touched_inv / "tests/g2.test.sh").write_text("", encoding="utf-8")
g2_shared = base_guard("g2")
g2_shared["invariant"] = "invariant for gguard"
edit_reg(touched_inv, lambda r: r["guards"].append(g2_shared))
rep_tinv = audit.audit_guards(touched_inv, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_tinv.ok
assert {(f.rule, f.subject_id, f.message) for f in rep_tinv.findings} == {("R1", "g2", "invariant shared with: gguard")}

assert audit.audit_guards(clean, mode="bogus").exit_code == 2
assert audit.main(["--root", str(clean), "--mode", "bogus"]) == 2
assert audit.main(["--root", str(clean), "--no-such-flag"]) == 2
assert audit.main(["--root", str(clean), "--dry-run"]) == 2
assert audit.main(["--root", str(tmp / "no-such-root")]) == 2
PY
pass "In-process Python fm_refuse.py and fm_guard_audit.py R1-R9, E1/E2, W1, X1, S5, and telemetry contracts"

printf 'ok - fm-guard-audit\n'
