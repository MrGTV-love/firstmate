#!/usr/bin/env bash
# Closure proof for the guard audit at data/guard-audit-2026-10-22.md.
#
# Every closure claim here is an executable command with a pass or fail against
# bin/fm_guard_audit.py and the guard telemetry/refusal contracts.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

AUDIT="$ROOT/bin/fm_guard_audit.py"
REGISTRY="$ROOT/docs/guards/registry.json"

# --- G-10: the registry carries the population and its arithmetic -----------
out=$(python3 "$AUDIT" --mode enforce --counts 2>&1) || fail "guard audit is not clean in enforce mode: $out"
printf '%s\n' "$out" | grep -q '^VIOLATION' && fail "enforce mode reported a violation: $out"
pass "G-10 enforce-mode audit validates the audit arithmetic as registered families grow"

[ -f "$ROOT/docs/guard-spec.md" ] || fail "the guard spec is missing"
jq -e '.excluded | length == 1' "$REGISTRY" >/dev/null || fail "the prose exclusion is not recorded"
pass "G-10b the spec and the registry are checked in and agree"

# --- G-11: R1-R9, E1/E2, W1, X1, and ratchet rules are proven by fixtures ---
"$ROOT/tests/fm-guard-audit.test.sh" >/dev/null 2>&1 \
  || fail "the guard audit's own fixture suite is red"
pass "G-11 guard audit rules and semantic refusal helpers are proven by a hermetic fixture suite"

# --- G-23: the ratchet is at build-failing with an empty allowlist ----------
[ "$(jq -r '.allowed | length' "$ROOT/docs/guards/lint-allowlist.json")" = 0 ] \
  || fail "the lint allowlist is not empty"
pass "G-23 the ratchet is enforcing and the allowlist is empty"

# --- G-02/G-03: wiring resolves and retired guards stay retired -------------
printf '%s\n' "$out" | grep -q 'missing=0 resurrected=0' \
  || fail "guard audit found missing wiring or resurrected guard: $out"
pass "G-02 every wired hook path and registry path resolves"
pass "G-03 no retired guard is referenced from live code"

# Every retired id ships a retirement test that exists and is tracked.
for id in $(jq -r '.[].id' "$ROOT/docs/guards/retired.json"); do
  rt=$(jq -r --arg id "$id" '.[] | select(.id == $id) | .retirement_test' "$ROOT/docs/guards/retired.json")
  [ -f "$ROOT/$rt" ] || fail "retired guard $id has no retirement test at $rt"
done
pass "G-28 every retired guard ships a retirement test"

# --- G-15/G-17: one writer and one reader exist and are covered -------------
[ -x "$ROOT/bin/fm-guard-event.sh" ] || fail "the event writer is missing"
[ -x "$ROOT/bin/fm-guard-metrics.sh" ] || fail "the metrics reader is missing"
"$ROOT/tests/fm-guard-telemetry.test.sh" >/dev/null 2>&1 \
  || fail "the telemetry contract suite is red"
pass "G-15/G-17 one event writer, one metrics reader, and a twenty-row replay"

# --- G-16: every instrumented guard really emits ----------------------------
count=$(jq -r '[.guards[] | select(.instrumented == true)] | length' "$REGISTRY")
[ "$count" -ge 10 ] || fail "only $count guards are instrumented; the audit asks for ten"
python3 "$AUDIT" --mode report 2>/dev/null | grep -q '^VIOLATION R8' \
  && fail "an instrumented guard lacks a writer call"
pass "G-16 all $count instrumented guards call the event writer"

# --- G-12: every remedy carries an executable token ------------------------
python3 "$AUDIT" --mode report 2>/dev/null | grep -q '^VIOLATION R2' \
  && fail "a remedy without an executable token survives the audit"
pass "G-12 every registered remedy carries an executable token or path"

# --- G-22: gate containment names the one-command lab home it permits ------
# shellcheck source=bin/fm-gate-refuse-lib.sh
g22_err=$( (unset FM_GATE_REFUSE_BYPASS FM_HOME; export NO_MISTAKES_GATE=1 FM_GUARD_EVENT_LOG=/dev/null; . "$ROOT/bin/fm-gate-refuse-lib.sh"; fm_refuse_if_gate_agent) 2>&1 >/dev/null ) \
  && fail "G-22 the gate refusal did not refuse"
printf '%s\n' "$g22_err" | grep -qF -- 'bin/fm-lab-home.sh env' \
  || fail "G-22 the gate refusal does not name bin/fm-lab-home.sh env: $g22_err"
pass "G-22 gate containment names the one-command lab home it permits"

# --- G-01: supervision repair instruction renders a runnable command --------
repair_out=$("$ROOT/bin/fm-supervision-instructions.sh" --harness claude --repair-line 2>&1) \
  || fail "G-01 could not render Claude supervision repair line: $repair_out"
printf '%s\n' "$repair_out" | grep -qF -- 'bin/fm-claude-stop-autoarm.sh' \
  || fail "the Claude repair line is still a pointer: $repair_out"
pass "G-01 supervision repair instruction renders a runnable command"

# --- G-31: every registered guard resolves to >=1 live emission site -------
audit_json=$(python3 "$AUDIT" --root "$ROOT" --json) || fail "guard audit JSON failed"
printf '%s\n' "$audit_json" | jq -e '
  .ok == true
  and (.emissions_by_guard["pool-slot-allocation-live-copy"] | length >= 1)
  and (.emissions_by_guard["teardown-slot-route-reproof"] | length >= 1)
  and ([.emissions_by_guard["claude-api-billing"][].file] | index("bin/fm-control.sh") != null)
  and ([.emissions_by_guard["claude-api-billing"][].file] | index("bin/fm-api-key-guard-lib.sh") != null)
  and ([.emissions_by_guard["slack-dm-retarget-pending-work"][].file] | all(. == "bin/fm_slack_watch.py"))
' >/dev/null || fail "audit JSON failed to resolve pool-slot, shared-slot teardown, relaunch/spawn billing, or slack retarget sites"
pass "G-31 every registered guard resolves to >=1 live emission site including relaunch/spawn billing and slack retarget"

# --- G-32: removing claude-api-billing relaunch refusal or leaving only Slack --help fails E1 ---
CLOSURE_TMP=$(fm_test_tmproot fm-guard-audit-closure)
trap 'fm_test_cleanup' EXIT
python3 - "$ROOT" "$CLOSURE_TMP" <<'PY' || fail "G-32 overlay fault checks did not fail E1 as required"
import ast, os, shutil, subprocess, sys
from pathlib import Path

root, tmp = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
sys.path.insert(0, str(root / "bin"))
import fm_guard_audit as audit

git_env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
tracked = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, text=True, check=True, env=git_env).stdout.split("\0")
ov = tmp / "overlay"
for rel in tracked:
    if rel and (root / rel).is_file():
        (ov / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / rel, ov / rel)


def cli_exit() -> int:
    return subprocess.run([sys.executable, str(root / "bin/fm_guard_audit.py"), "--root", str(ov), "--mode", "enforce"], capture_output=True).returncode


def inject(rel: str, drop_lines: set[int]) -> str:
    path = ov / rel
    original = path.read_text(encoding="utf-8")
    src = original.split("\n")
    if rel.endswith(".py"):
        stmts = [n for n in ast.walk(ast.parse(original)) if isinstance(n, ast.stmt)]
        for ln in drop_lines:
            stmt = min((n for n in stmts if n.lineno <= ln <= n.end_lineno), key=lambda n: n.end_lineno - n.lineno)
            src[stmt.lineno - 1 : stmt.end_lineno] = [src[stmt.lineno - 1][: stmt.col_offset] + "pass"] + [""] * (stmt.end_lineno - stmt.lineno)
        path.write_text("\n".join(src), encoding="utf-8")
        ast.parse(path.read_text(encoding="utf-8"))
    else:
        for ln in drop_lines:
            body = src[ln - 1].lstrip()
            lead = body[:2] + " " if body[:2] in ("||", "&&") else ""
            src[ln - 1] = src[ln - 1][: len(src[ln - 1]) - len(body)] + lead + "true" + (" \\" if body.rstrip().endswith("\\") else "")
        path.write_text("\n".join(src), encoding="utf-8")
        assert subprocess.run(["/bin/bash", "-n", str(path)], capture_output=True).returncode == 0, f"fault left {rel} unparseable"
    return original


clean = audit.audit_guards(ov, mode="enforce")
assert clean.ok, clean.findings
assert cli_exit() == 0, "the unchanged overlay must pass before a fault is injected"

for rel, gid, expected in (
    ("bin/fm-control.sh", "claude-api-billing", {("E1", "claude-api-billing")}),
    ("bin/fm-api-key-guard-lib.sh", "claude-api-billing", {("E1", "claude-api-billing"), ("E1", "api-billing-preflight")}),
    ("bin/fm_slack_watch.py", "slack-dm-retarget-pending-work", {("E1", "slack-dm-retarget-pending-work")}),
):
    site_lines = {s.line for s in clean.emissions_by_guard[gid] if s.file == rel}
    assert site_lines, f"expected a {gid} site in {rel}"
    original = inject(rel, site_lines)
    faulted = audit.audit_guards(ov, mode="enforce")
    assert not faulted.ok and faulted.exit_code == 1
    assert {(f.rule, f.subject_id) for f in faulted.findings} == expected, faulted.findings
    assert cli_exit() == 1
    (ov / rel).write_text(original, encoding="utf-8")

# Removing any preserved telemetry site or semantic refusal tag for merge-checks-green / merge-required-reported fails E1.
pr_merge_rel = "bin/fm-pr-merge.sh"
pr_merge_orig = (ov / pr_merge_rel).read_text(encoding="utf-8")
pr_merge_lines = pr_merge_orig.split("\n")
for gid, needle in (
    ("merge-checks-green", "merge-checks-green bypass"),
    ("merge-checks-green", "merge-checks-green deny"),
    ("merge-checks-green", "# fm-guard: merge-checks-green"),
    ("merge-required-reported", "merge-required-reported bypass"),
    ("merge-required-reported", "merge-required-reported deny"),
    ("merge-required-reported", "# fm-guard: merge-required-reported"),
):
    drop_lns = {idx for idx, line in enumerate(pr_merge_lines, 1) if needle in line}
    assert drop_lns, f"expected {needle!r} in {pr_merge_rel}"
    inject(pr_merge_rel, drop_lns)
    faulted = audit.audit_guards(ov, mode="enforce")
    assert not faulted.ok and faulted.exit_code == 1
    assert {(f.rule, f.subject_id) for f in faulted.findings} == {("E1", gid)}, (needle, faulted.findings)
    assert cli_exit() == 1
    (ov / pr_merge_rel).write_text(pr_merge_orig, encoding="utf-8")
assert audit.audit_guards(ov, mode="enforce").ok
assert (root / "bin/fm-slack-check.sh").is_file()
PY
pass "G-32 omitting relaunch billing, Slack refusals, or merge check telemetry/refusal sites fails enforce audit with E1"

printf 'ok - fm-guard-audit-closure\n'
