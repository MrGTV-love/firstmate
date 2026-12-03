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
    (lambda g: g.update({"proxy": True}), lambda g: g.update({"proxy": True, "proxy_reason": "kernel opaque"}), "R3"),
    (lambda g: g.update({"fail_direction": "maybe"}), lambda g: g.update({"fail_direction": "open"}), "R4"),
    (lambda g: g.update({"budget": 5}), lambda g: g.update({"budget": 5, "budget_reason": "bounded retries"}), "R5"),
    (lambda g: g.update({"layer": "runtime-warn-after-write"}), lambda g: g.update({"layer": "runtime-warn-after-write", "precheck_gap": "post-commit"}), "R6"),
    (lambda g: g.update({"instrumented": True}), lambda g: g.update({"instrumented": True}), "R8"),
    (lambda g: g.update({"exemptions": [{"case": "c1"}]}), lambda g: g.update({"exemptions": [{"case": "c1", "derivation": "d", "demotion": "ISSUE-1"}]}), "R9"),
]:
    d = make_repo()
    edit_reg(d, lambda r, mb=mut_bad: mb(r["guards"][0]))
    assert expected_rule in rules_of(audit.audit_guards(d)), f"expected {expected_rule} to fail"
    if expected_rule == "R8":
        (d / "bin/gguard.sh").write_text('"$DIR/fm-guard-event.sh" gguard deny\n', encoding="utf-8")
    edit_reg(d, lambda r, mg=mut_good: mg(r["guards"][0]))
    assert audit.audit_guards(d).ok, f"expected {expected_rule} fix to pass"

r7 = make_repo()
(r7 / "tests/second.test.sh").write_text("", encoding="utf-8")
edit_reg(r7, lambda r: r["guards"][0].update({"test": " tests/gguard.test.sh , tests/second.test.sh "}))
assert audit.audit_guards(r7).ok
for bad_test in ("", ",", ", ,", "tests/gguard. test.sh", "tests/gguard.\x00test.sh", "tests/gguard.\x01test.sh"):
    edit_reg(r7, lambda r, bt=bad_test: r["guards"][0].update({"test": bt}))
    assert "R7" in rules_of(audit.audit_guards(r7))
edit_reg(r7, lambda r: r["guards"][0].update({"test": "tests/gguard.test.sh", "owner": "bin/gguard.sh\nbin/wired.sh"}))
assert "R7" in rules_of(audit.audit_guards(r7))
(r7 / "docs/guard-spec.md").unlink()
edit_reg(r7, lambda r: r["guards"][0].update({"owner": "bin/gguard.sh"}))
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
assert not rep_e2.ok and any(f.rule == "E2" and f.subject_id == "unknown-js-guard" for f in rep_e2.findings)

# --- (3) Phased legacy sites fallback across split files & tag_legacy_sites codemod ---
leg = make_repo()
(leg / "bin/gguard.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")
edit_reg(leg, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "legacy exact prose refusal", "within": "if [ -n"}]}))
assert audit.audit_guards(leg).ok

(leg / "bin/gguard.sh").write_text("#!/usr/bin/env bash\n. bin/gguard-split.sh\n", encoding="utf-8")
(leg / "bin/gguard-split.sh").write_text("if [ -n \"$bad\" ]; then\n  echo 'legacy exact prose refusal' >&2\nfi\n", encoding="utf-8")
rep_unscoped = audit.audit_guards(leg)
assert not rep_unscoped.ok and any(
    f.rule == "E1" and f.subject_id == "gguard" and "matches no site" in f.message for f in rep_unscoped.findings
), "a marker must not fall back into a file outside the guard's owner and emitters"
edit_reg(leg, lambda r: r["guards"][0].update({"emitters": ["bin/gguard-split.sh"]}))
rep_fb = audit.audit_guards(leg)
assert rep_fb.ok and rep_fb.emissions_by_guard["gguard"][0].file == "bin/gguard-split.sh"

dry = audit.tag_legacy_sites(leg, dry_run=True)
assert dry["guards_migrated"] == 1 and "sites" in json.loads((leg / "docs/guards/registry.json").read_text())["guards"][0]
applied = audit.tag_legacy_sites(leg, dry_run=False)
assert applied == dry and "sites" not in json.loads((leg / "docs/guards/registry.json").read_text())["guards"][0]
assert "# fm-guard: gguard" in (leg / "bin/gguard-split.sh").read_text() and audit.audit_guards(leg).ok

stale = make_repo()
edit_reg(stale, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "deleted refusal prose"}]}))
rep_stale_marker = audit.audit_guards(stale)
assert not rep_stale_marker.ok and any(
    f.rule == "E1" and "site marker 'deleted refusal prose' in bin/gguard.sh matches no site" in f.message for f in rep_stale_marker.findings
), "a stale marker must fail E1 even when the guard emits semantically"

emb = make_repo()
node_host = (
    "#!/usr/bin/env bash\n"
    "node - \"$1\" <<'NODE'\n"
    "const v = process.argv[2];\n"
    "if (v === 'bad') {\n"
    "  throw new Error(\n"
    "    `legacy node refusal ${v}`);\n"
    "}\n"
    "NODE\n"
)
(emb / "bin/gguard.sh").write_text(node_host, encoding="utf-8")
quoted_host = (
    "#!/usr/bin/env bash\n"
    "out=\"$(node - \"$1\" <<'NODE'\n"
    "const q = `say \"hi`;\n"
    "if (process.argv[2] === 'bad') {\n"
    "  throw new Error(\n"
    "    `legacy quoted refusal ${q}`);\n"
    "}\n"
    "NODE\n"
    ")\"\n"
    "printf '%s' \"$out\"\n"
)
(emb / "bin/gquoted.sh").write_text(quoted_host, encoding="utf-8")
(emb / "tests/gquoted.test.sh").write_text("", encoding="utf-8")
(emb / "bin/gjs.mjs").write_text(
    "export const note = `first line\nlegacy template refusal\n`;\n", encoding="utf-8"
)
(emb / "bin/gtop.sh").write_text("#!/usr/bin/env bash\necho 'legacy top refusal' >&2\n", encoding="utf-8")
yaml_host = "prompt: |\n  first line\n  legacy yaml refusal\nenabled: false\n"
(emb / "bin/gyml.yml").write_text(yaml_host, encoding="utf-8")
(emb / "tests/gjs.test.sh").write_text("", encoding="utf-8")
(emb / "tests/gtop.test.sh").write_text("", encoding="utf-8")
(emb / "tests/gyml.test.sh").write_text("", encoding="utf-8")
gjs, gtop, gyml = base_guard("gjs"), base_guard("gtop"), base_guard("gyml")
gjs["owner"] = "bin/gjs.mjs"
gjs["remedy"] = "bin/gjs.mjs"
gyml["owner"] = "bin/gyml.yml"
gyml["remedy"] = "bin/gyml.yml"
for g, f, m in ((None, "bin/gguard.sh", "legacy node refusal"), (gjs, "bin/gjs.mjs", "legacy template refusal"), (gtop, "bin/gtop.sh", "legacy top refusal"), (base_guard("gquoted"), "bin/gquoted.sh", "legacy quoted refusal"), (gyml, "bin/gyml.yml", "legacy yaml refusal")):
    if g is None:
        edit_reg(emb, lambda r, f=f, m=m: r["guards"][0].update({"sites": [{"file": f, "match": m}]}))
    else:
        g["sites"] = [{"file": f, "match": m}]
        edit_reg(emb, lambda r, g=g: r["guards"].append(g))
assert audit.audit_guards(emb).ok
embedded_mjs = (emb / "bin/gjs.mjs").read_text()
assert audit.tag_legacy_sites(emb) == {"guards_migrated": 1, "tags_inserted": 1, "files_modified": 1}
kept = {g["id"]: g for g in json.loads((emb / "docs/guards/registry.json").read_text())["guards"]}
assert "sites" in kept["gguard"] and "sites" in kept["gjs"] and "sites" in kept["gquoted"] and "sites" not in kept["gtop"]
assert "sites" in kept["gyml"] and (emb / "bin/gyml.yml").read_text() == yaml_host, "a tag must never land inside a YAML block scalar"
assert (emb / "bin/gguard.sh").read_text() == node_host and (emb / "bin/gjs.mjs").read_text() == embedded_mjs
assert (emb / "bin/gquoted.sh").read_text() == quoted_host
for host in ("bin/gguard.sh", "bin/gquoted.sh"):
    node_run = subprocess.run(["bash", str(emb / host), "ok"], capture_output=True, text=True)
    assert node_run.returncode == 0, node_run.stderr
assert audit.audit_guards(emb).ok

# --- (4) W1 harness hook wiring & JSON-vs-JS boundary ---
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

# --- (8) Registry schema_version 2 closed friction_category, friction_aliases, and downgrade refusal ---
v2 = make_repo(git_init=True)
edit_reg(v2, lambda r: r.update({"schema_version": 2}))
rep_v2_missing = audit.audit_guards(v2)
assert not rep_v2_missing.ok and any(f.rule == "R1" and f.subject_id == "gguard" and "friction_category" in f.message for f in rep_v2_missing.findings)

for bad_cat in ("unknown", "other", "", 42):
    edit_reg(v2, lambda r, bc=bad_cat: r["guards"][0].update({"friction_category": bc}))
    rep_bad_cat = audit.audit_guards(v2)
    assert not rep_bad_cat.ok and any(f.rule == "R1" and f.subject_id == "gguard" and "friction_category" in f.message for f in rep_bad_cat.findings)

for good_cat in ("teardown_preservation", "pretool_guard", "merge_delivery", "dispatch_control", "lab_harness"):
    edit_reg(v2, lambda r, gc=good_cat: r["guards"][0].update({"friction_category": gc}))
    assert audit.audit_guards(v2).ok, f"expected valid friction_category {good_cat} to pass"

# Upgrading 1 -> 2 passes new-or-touched when all touched guards carry valid friction_category.
assert audit.audit_guards(v2, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False).ok

# Valid friction_aliases passes; invalid alias category fails R1.
edit_reg(v2, lambda r: r.update({"friction_aliases": {"FM-JEV-GUARD": "pretool_guard", "FM-TEARDOWN-PRESERVATION": "teardown_preservation"}}))
assert audit.audit_guards(v2).ok
git(v2, "commit", "-qam", "registry-v2")

edit_reg(v2, lambda r: r.update({"friction_aliases": {"FM-JEV-GUARD": "unknown"}}))
rep_bad_alias = audit.audit_guards(v2)
assert not rep_bad_alias.ok and any(f.rule == "R1" and f.subject_id == "FM-JEV-GUARD" for f in rep_bad_alias.findings)
rep_bad_alias_nt = audit.audit_guards(v2, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_bad_alias_nt.ok and any(f.rule == "R1" and "friction_aliases" in f.message for f in rep_bad_alias_nt.findings)

# Downgrading schema_version 2 -> 1 against --base is refused by new-or-touched.
edit_reg(v2, lambda r: (r.update({"schema_version": 1}), r.pop("friction_aliases", None)))
rep_down = audit.audit_guards(v2, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_down.ok and any(f.rule == "R1" and f.subject_id == "inventory" and "downgraded" in f.message for f in rep_down.findings)

# Adding a null friction_aliases member to a v2 base that had none is a refused change.
v2n = make_repo(git_init=True)
edit_reg(v2n, lambda r: (r.update({"schema_version": 2}), r["guards"][0].update({"friction_category": "pretool_guard"})))
git(v2n, "commit", "-qam", "registry-v2-no-aliases")
edit_reg(v2n, lambda r: r.update({"friction_aliases": None}))
rep_null_alias = audit.audit_guards(v2n, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_null_alias.ok and any(f.rule == "R1" and "friction_aliases" in f.message for f in rep_null_alias.findings)

# Replacing schema_version 1 with a JSON value Python equates to 1 is a refused change.
for bad_sv in (True, 1.0):
    sv_repo = make_repo(git_init=True)
    edit_reg(sv_repo, lambda r, sv=bad_sv: r.update({"schema_version": sv}))
    rep_sv = audit.audit_guards(sv_repo, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
    assert not rep_sv.ok and any(f.rule == "R1" and "registry schema_version" in f.message for f in rep_sv.findings), bad_sv

# --- (9) Guard scanner multiline JS & shell comment tails, auto-tag boundary & unresolved, schema upgrade & emission ratchet ---
sc = make_repo()
(sc / "bin/multi.ts").write_text("fmRefuse(\n  'unregistered-multi',\n  'reason'\n);\n", encoding="utf-8")
rep_multi = audit.audit_guards(sc)
assert not rep_multi.ok and any(f.rule == "E2" and f.subject_id == "unregistered-multi" and "bin/multi.ts:1" in f.message for f in rep_multi.findings)
(sc / "bin/multi.ts").unlink()
(sc / "bin/ansi.sh").write_text("#!/usr/bin/env bash\nprintf '%s\\n' $'it\\'s # literal'; fm_refuse unregistered-ansi 'denied'\n", encoding="utf-8")
rep_ansi = audit.audit_guards(sc)
assert not rep_ansi.ok and any(f.rule == "E2" and f.subject_id == "unregistered-ansi" for f in rep_ansi.findings)
(sc / "bin/ansi.sh").unlink()
(sc / "bin/escaped.sh").write_text("#!/usr/bin/env bash\nprintf '%s\\n' foo\\ #literal; fm_refuse unregistered-escaped 'denied'\n", encoding="utf-8")
rep_escaped = audit.audit_guards(sc)
assert not rep_escaped.ok and any(f.rule == "E2" and f.subject_id == "unregistered-escaped" for f in rep_escaped.findings)
(sc / "bin/escaped.sh").unlink()
(sc / "bin/template.ts").write_text("export const doc = `call fmRefuse(\n  'template-only-guard', 'reason')\n`;\nfmRefuse(`unregistered-after-template`, 'x');\n", encoding="utf-8")
template_ids = {f.subject_id for f in audit.audit_guards(sc).findings if f.rule == "E2"}
assert template_ids == {"unregistered-after-template"}, template_ids
(sc / "bin/template.ts").unlink()

(sc / "bin/gguard.sh").write_text("#!/usr/bin/env bash\necho ok # fm_refuse gguard 'commented'\n", encoding="utf-8")
rep_ctail = audit.audit_guards(sc)
assert not rep_ctail.ok and any(f.rule == "E1" and f.subject_id == "gguard" for f in rep_ctail.findings)
(sc / "bin/gguard.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'live' # fm_refuse bogus-tail 'ignored'\n", encoding="utf-8")
rep_live_ctail = audit.audit_guards(sc)
assert rep_live_ctail.ok, f"trailing comment interfered with live call: {rep_live_ctail.findings}"

unres = make_repo()
edit_reg(unres, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "never-matches"}]}))
assert audit.tag_legacy_sites(unres) == {"guards_migrated": 0, "tags_inserted": 0, "files_modified": 0}
assert "sites" in json.loads((unres / "docs/guards/registry.json").read_text())["guards"][0]
assert not audit.audit_guards(unres).ok

outside_file = tmp / "outside-target.sh"
outside_orig = "#!/usr/bin/env bash\necho 'outside refusal'\n"
outside_file.write_text(outside_orig, encoding="utf-8")
bnd = make_repo()
(bnd / "bin/sym-out.sh").symlink_to(outside_file)
for bad_path in (str(outside_file), f"../{outside_file.name}", "bin/sym-out.sh"):
    edit_reg(bnd, lambda r, bp=bad_path: r["guards"][0].update({"sites": [{"file": bp, "match": "outside refusal"}]}))
    assert audit.tag_legacy_sites(bnd) == {"guards_migrated": 0, "tags_inserted": 0, "files_modified": 0}
    assert outside_file.read_text(encoding="utf-8") == outside_orig

v2_bare = make_repo(git_init=True)
edit_reg(v2_bare, lambda r: r.update({"schema_version": 2}))
rep_bare_nt = audit.audit_guards(v2_bare, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_bare_nt.ok and any(f.rule == "R1" and f.subject_id == "gguard" and "friction_category" in f.message for f in rep_bare_nt.findings)

ratchet = make_repo()
(ratchet / "bin/gguard.sh").write_text("#!/usr/bin/env bash\necho wrapper\n", encoding="utf-8")
(ratchet / "bin/unlisted-helper.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'from helper'\n", encoding="utf-8")
git(ratchet, "init", "-q")
git(ratchet, "add", "-A")
git(ratchet, "commit", "-qm", "base-helper")
assert audit.audit_guards(ratchet).ok
(ratchet / "bin/unlisted-helper.sh").unlink()
rep_ratchet = audit.audit_guards(ratchet, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_ratchet.ok and any(f.rule == "E1" and f.subject_id == "gguard" for f in rep_ratchet.findings)

kept = make_repo()
(kept / "bin/gguard.sh").write_text("#!/usr/bin/env bash\necho wrapper\n", encoding="utf-8")
(kept / "bin/unlisted-helper.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'from helper'\n", encoding="utf-8")
edit_reg(kept, lambda r: r["guards"][0].update({"sites": [{"file": "bin/gguard.sh", "match": "never-matches"}]}))
git(kept, "init", "-q")
git(kept, "add", "-A")
git(kept, "commit", "-qm", "base-stale-marker")
assert any(f.rule == "E1" and f.subject_id == "gguard" for f in audit.audit_guards(kept).findings)
(kept / "bin/unlisted-helper.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'from helper'\necho unrelated\n", encoding="utf-8")
rep_kept = audit.audit_guards(kept, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert rep_kept.ok, f"an unchanged emission in an edited file ratcheted a pre-existing finding: {rep_kept.findings}"

# --- (10) Nested shell substitutions, substitution comments, template interpolations, and renamed emitters ---
sub_c = make_repo()
(sub_c / "bin/gguard.sh").write_text(
    "#!/usr/bin/env bash\n"
    "note=\"$(printf '%s' \"a # b\")\"; fm_refuse gguard \"$note\"\n"
    "note2=$(printf '%s' \"c # d\"); echo \"$note2\"\n"
    "multi=\"$(printf x # fm_refuse unregistered-sub-comment 'ignored'\n"
    "  printf y # REFUSED [unregistered-sub-refused]: ignored\n"
    "  printf z # fm-guard-event.sh unregistered-sub-event deny\n"
    ")\"\n",
    encoding="utf-8",
)
rep_sub_ok = audit.audit_guards(sub_c)
assert rep_sub_ok.ok, f"substitution comments or quoted hashes misparsed: {rep_sub_ok.findings}"
(sub_c / "bin/sub-unreg.sh").write_text(
    "#!/usr/bin/env bash\n"
    "note=\"$(printf '%s' \"a # b\")\"; fm_refuse unregistered-after-sub \"$note\"\n",
    encoding="utf-8",
)
rep_sub_e2 = audit.audit_guards(sub_c)
assert any(f.rule == "E2" and f.subject_id == "unregistered-after-sub" for f in rep_sub_e2.findings), rep_sub_e2.findings
(sub_c / "bin/sub-unreg.sh").unlink()

(sub_c / "bin/interp.ts").write_text(
    "export const msg = `line one\n"
    "${cond ? fmRefuse('unregistered-interp', 'a') : 'ok'}\n"
    "${`nested ${fmRefuse('unregistered-nested-interp', 'b')}`}\n"
    "literal text fmRefuse('ignored-template-text', 'c')\n"
    "`;\n",
    encoding="utf-8",
)
interp_ids = {f.subject_id for f in audit.audit_guards(sub_c).findings if f.rule == "E2"}
assert interp_ids == {"unregistered-interp", "unregistered-nested-interp"}, interp_ids
(sub_c / "bin/interp.ts").unlink()

ren = make_repo()
(ren / "bin/gguard.sh").write_text("#!/usr/bin/env bash\necho wrapper\n", encoding="utf-8")
(ren / "bin/old-emitter.sh").write_text("#!/usr/bin/env bash\nfm_refuse gguard 'from old'\n", encoding="utf-8")
git(ren, "init", "-q")
git(ren, "add", "-A")
git(ren, "commit", "-qm", "base-rename")
assert audit.audit_guards(ren).ok
(ren / "bin/old-emitter.sh").rename(ren / "bin/new-emitter.sh")
assert audit.audit_guards(ren, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False).ok
(ren / "bin/new-emitter.sh").write_text("#!/usr/bin/env bash\necho dropped\n", encoding="utf-8")
rep_ren = audit.audit_guards(ren, mode="new-or-touched", base_ref="HEAD", emit_touched_telemetry=False)
assert not rep_ren.ok and any(f.rule == "E1" and f.subject_id == "gguard" for f in rep_ren.findings), rep_ren.findings
PY
pass "In-process Python fm_refuse.py and fm_guard_audit.py R1-R9, E1/E2, W1, X1, S5, schema_version 2, and telemetry contracts"

printf 'ok - fm-guard-audit\n'
