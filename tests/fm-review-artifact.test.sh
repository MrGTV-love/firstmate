#!/usr/bin/env bash
# D3 non-Git artifact assessment: immutable staged bytes and digest, one isolated launch per unchanged
# candidate even when invocations race, interruption retry, and one-at-a-time invalidation by changed
# bytes, a bad receipt, a standing FAIL or a new contract revision. The external claude fixture counts
# launches and records exactly which inputs were staged. Artifact evidence never satisfies a Git
# carry-over and can never bind a PR.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh" || exit 1

REG="$ROOT/bin/fm-dod-registry.py"
RUNNER="$ROOT/bin/fm-review-runner.py"
CASE=$(fm_test_tmproot fm-review-artifact)
mkdir -p "$CASE/home/state" "$CASE/home/config" "$CASE/home/data" "$CASE/fakebin" "$CASE/repo"

cat > "$CASE/home/config/crew-dispatch.json" <<'JSON'
{
  "rules": [
    {"when": "Isolated independent quality review",
     "use": [{"harness": "claude", "model": "claude-sonnet-5-5[1m]", "effort": "medium"}],
     "fallback": []}
  ]
}
JSON

cat > "$CASE/contract.md" <<'EOF'
# Acceptance Contract

## Request
Assess the durable non-Git report this task delivers.

## Context
The deliverable is plain text with no Git commit, tree or PR. Its bytes are staged once and bound by sha256.

## Definition Of Done

### User Outcome Achieved

- Problem: A plain-text deliverable needs an independent durable grade outside Git.
- Required change: Bind the staged artifact bytes to the assessment ledger.
- Scope: The artifact bytes only.

- **D1** The delivered report is independently assessed *(mandatory)*
  - Basis: Operator request [inferred: A1].
  - Expected: A PASS report grading D1 against the staged bytes.
  - Verify: Read `artifact.txt` and grade it.
  - Edge/negative: Changed or substituted bytes are refused.
  - Evidence: `artifact.txt`
  - Authority: gate

## Assumptions

- **A1** [inferred] The report is plain UTF-8 text. Source: Operator request. Invalidated if: binary content is required.

## How You're Graded

Every mandatory criterion must pass.

## Contract Review

- Revision: r1
- Intake: review - non-Git deliverable with a durable grade
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed independently
- Budget: no budget supplied
EOF

cat > "$CASE/fakebin/claude" <<'PY'
#!/usr/bin/env python3
import hashlib, json, os, sys, time
from pathlib import Path

args = sys.argv[1:]
sid = args[args.index("--session-id") + 1]
prompt_text = args[args.index("-p") + 1] if "-p" in args else ""
cwd = Path.cwd()
case = Path(os.environ["HOME"]).parent
cfg = json.loads((case / "stub.json").read_text(encoding="utf-8"))
count = case / "claude.calls"
calls = int(count.read_text().strip()) if count.exists() else 0
count.write_text(str(calls + 1))
if (case / "sleep.flag").exists():
    time.sleep(5)
contract = (cwd / "contract.md").read_text(encoding="utf-8")
artifact = cwd / "artifact.txt"
data = artifact.read_bytes() if artifact.is_file() else b""
with open(case / "calls.log", "a", encoding="utf-8") as log:
    log.write(json.dumps({
        "n": calls + 1,
        "artifact_staged": artifact.is_file(),
        "artifact_sha": hashlib.sha256(data).hexdigest() if data else "",
        "artifact_has_request": "## Request" in data.decode("utf-8", "replace"),
        "contract_has_request": "## Request" in contract,
        "contract_has_context": "## Context" in contract,
        "git_source_staged": (cwd / "source").exists(),
    }) + "\n")
skill_dir = str((cwd / ".claude/skills/assess-done-and-grade").resolve())
proj = Path(os.environ["HOME"]) / ".claude/projects" / str(cwd).replace("/", "-")
proj.mkdir(parents=True, exist_ok=True)
record = proj / f"{sid}.jsonl"
rows = [
    {"type": "user", "message": {"content": prompt_text}},
    {"type": "assistant", "message": {"model": "claude-sonnet-5-5[1m]",
     "content": [{"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}]}},
    {"type": "user", "sourceToolUseID": "t1", "message": {"content": f"Base directory for this skill: {skill_dir}\n"}},
]
record.write_text("\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8")
target = cfg["target"]
report = [
    f"VERDICT: {cfg['verdict']} head={target}",
    f"DoD D1: {cfg['d1_grade']} - graded the staged artifact bytes",
    "Assumption A1: held - plain UTF-8 text",
    "loosens a deny or allow list: no",
    "widens what a guard permits: no",
    "touches customer data, billing or spend: no",
    "Protected class: no - non-Git durable report",
    f"VERDICT: {cfg['verdict']}",
]
(cwd / "review.md").write_text("\n".join(report) + "\n", encoding="utf-8")
PY
chmod +x "$CASE/fakebin/claude"

stub() {  # <artifact-sha> [verdict] [d1-grade]
  python3 -c 'import json,sys; open(sys.argv[1],"w").write(json.dumps({"target":sys.argv[2],"verdict":sys.argv[3],"d1_grade":sys.argv[4]}))' \
    "$CASE/stub.json" "$1" "${2:-PASS}" "${3:-Passed}"
}
digest() { sha256sum "$1" | cut -d' ' -f1; }
launches() { cat "$CASE/claude.calls"; }
run() {  # <dod-id> <artifact-path> <out> <err> [extra args...]
  local dod=$1 artifact=$2 out=$3 err=$4
  shift 4
  FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
    python3 "$RUNNER" --dod "$dod" --artifact "$artifact" --repo "$CASE/repo" \
      --author-families openai "$@" >"$out" 2>"$err"
}
row_field() {  # <json-path expression over the newest assessed row>
  python3 - "$CASE/home/data/dod/dod-registry.jsonl" "$1" <<'PY'
import json, pathlib, sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
assessed = [r for r in rows if r.get("event") == "assessed" and r.get("verdict") == "PASS"]
print(eval(sys.argv[2], {"rows": rows, "last": assessed[-1]}))
PY
}

FM_HOME="$CASE/home" python3 "$REG" register --dod-id DOD-ART-r1 --contract "$CASE/contract.md" \
  --stage implementation --repo sample --repo-root "$CASE/repo" --approved-by fixture \
  --task-id artifact-task --json >"$CASE/reg.json" || fail "artifact contract registration failed: $(cat "$CASE/reg.json")"

# 1. One clear request reaches one independent assessment and binds the exact staged bytes.
printf 'durable report body\n' > "$CASE/report-one.txt"
D1=$(digest "$CASE/report-one.txt")
stub "$D1"
run DOD-ART-r1 "$CASE/report-one.txt" "$CASE/one.out" "$CASE/one.err" --round 1 --review-dir "$CASE/pass-dir" \
  || fail "first artifact assessment failed: $(cat "$CASE/one.err")"
grep -q '^verdict: PASS$' "$CASE/one.out" || fail "first artifact assessment must pass: $(cat "$CASE/one.out")"
grep -q "^artifact-sha256: $D1$" "$CASE/one.out" || fail "assessment must print the exact artifact digest"
[ "$(launches)" = "1" ] || fail "first assessment must launch exactly one reader"
python3 - "$CASE/home/data/dod/dod-registry.jsonl" "$D1" <<'PY' || fail "artifact target binding is wrong"
import json, pathlib, sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
binding = [r for r in rows if r.get("event") == "assessed"][-1]["target_binding"]
assert binding.get("kind") == "artifact", binding
assert binding.get("artifact_sha256") == sys.argv[2], binding
assert binding.get("surface_tree_sha") == "" and binding.get("commit_sha") == "" and binding.get("base_sha") is None, binding
PY
python3 - "$CASE/calls.log" "$D1" <<'PY' || fail "reader inputs were not isolated"
import json, pathlib, sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
assert len(rows) == 1 and rows[0]["artifact_staged"] and rows[0]["artifact_sha"] == sys.argv[2], rows
assert rows[0]["contract_has_request"] and rows[0]["contract_has_context"], rows
assert not rows[0]["artifact_has_request"], "artifact bytes must stay separate from the adopted Request"
assert rows[0]["git_source_staged"] is False, "an artifact must not stage a Git source tree"
PY
PASS_REPORT=$(row_field 'last["report_path"]')
[ -f "$PASS_REPORT" ] || fail "recorded artifact report is missing"
PASS_REPORT_SHA=$(sha256sum "$PASS_REPORT" | cut -d' ' -f1)

# 2. The unchanged candidate reuses the recorded grade and launches nobody.
run DOD-ART-r1 "$CASE/report-one.txt" "$CASE/two.out" "$CASE/two.err" --round 1 \
  || fail "second artifact assessment failed: $(cat "$CASE/two.err")"
grep -q '^reused: ' "$CASE/two.out" || fail "second assessment must reuse the recorded grade: $(cat "$CASE/two.out")"
[ "$(launches)" = "1" ] || fail "reuse must not launch a second reader"

# 3. Two live invocations of one candidate launch one reader and both succeed.
printf 'a second durable report\n' > "$CASE/report-race.txt"
RACE=$(digest "$CASE/report-race.txt")
stub "$RACE"
FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
  python3 "$RUNNER" --dod DOD-ART-r1 --artifact "$CASE/report-race.txt" --repo "$CASE/repo" \
    --author-families openai --round 1 >"$CASE/race-a.out" 2>"$CASE/race-a.err" &
A=$!
FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
  python3 "$RUNNER" --dod DOD-ART-r1 --artifact "$CASE/report-race.txt" --repo "$CASE/repo" \
    --author-families openai --round 1 >"$CASE/race-b.out" 2>"$CASE/race-b.err" &
B=$!
wait "$A" || fail "racing assessment A failed: $(cat "$CASE/race-a.err")"
wait "$B" || fail "racing assessment B failed: $(cat "$CASE/race-b.err")"
[ "$(launches)" = "2" ] || fail "two candidates must total exactly two launches"
grep -q '^reused: ' "$CASE/race-a.out" "$CASE/race-b.out" || fail "one racing invocation must reuse the other's recorded PASS"

# 4. Substituted bytes are a new candidate, never the old grade.
printf 'durable report body\n' > "$CASE/report-one.txt"
printf 'substituted bytes\n' >> "$CASE/report-one.txt"
SUB=$(digest "$CASE/report-one.txt")
stub "$SUB"
run DOD-ART-r1 "$CASE/report-one.txt" "$CASE/sub.out" "$CASE/sub.err" --round 1 || fail "substituted-byte review failed: $(cat "$CASE/sub.err")"
[ "$(launches)" = "3" ] || fail "changed bytes must launch a new assessment"
[ "$(sha256sum "$PASS_REPORT" | cut -d' ' -f1)" = "$PASS_REPORT_SHA" ] || fail "a retry must not overwrite the earlier PASS report"
printf 'durable report body\n' > "$CASE/report-one.txt"

# 5. A tampered receipt, or a standing FAIL, cannot authorize reuse of an earlier PASS.
python3 - "$CASE/home/data/dod/dod-registry.jsonl" <<'PY'
import json, pathlib, sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
row = [r for r in rows if r.get("event") == "assessed" and r["target_binding"].get("artifact_sha256") and r.get("verdict") == "PASS"][0]
pathlib.Path(row["reviewer_receipt"]["session_record_path"]).write_text("tampered\n")
PY
stub "$D1"
run DOD-ART-r1 "$CASE/report-one.txt" "$CASE/badr.out" "$CASE/badr.err" --round 1 || fail "bad-receipt retry failed: $(cat "$CASE/badr.err")"
[ "$(launches)" = "4" ] || fail "a bad receipt must force a fresh assessment"
FM_HOME="$CASE/home" python3 "$REG" record-outcome --dod-id DOD-ART-r1 --verdict FAIL --repo sample \
  --artifact-sha256 "$D1" --reader-model claude-sonnet-5-5 --author-families openai \
  --skill-receipt-sha256 "$(printf '1%.0s' $(seq 1 64))" --json >/dev/null || fail "standing FAIL record failed"
stub "$D1"
run DOD-ART-r1 "$CASE/report-one.txt" "$CASE/fail.out" "$CASE/fail.err" --round 1 || fail "post-FAIL retry failed: $(cat "$CASE/fail.err")"
[ "$(launches)" = "5" ] || fail "an outstanding FAIL must not yield a stale PASS"

# 6. A new linked contract revision is a new candidate and cannot reuse the old grade.
sed 's/Every mandatory criterion must pass./Every mandatory criterion must pass. The r2 amendment adds no criterion./' \
  "$CASE/contract.md" > "$CASE/contract-r2.md"
FM_HOME="$CASE/home" python3 "$REG" register --dod-id DOD-ART-r2 --contract "$CASE/contract-r2.md" \
  --stage implementation --repo sample --repo-root "$CASE/repo" --approved-by fixture \
  --task-id artifact-task --supersedes-dod-id DOD-ART-r1 --json >"$CASE/reg2.json" || fail "contract revision registration failed: $(cat "$CASE/reg2.json")"
stub "$D1"
run DOD-ART-r2 "$CASE/report-one.txt" "$CASE/r2.out" "$CASE/r2.err" --round 1 || fail "revised-contract assessment failed: $(cat "$CASE/r2.err")"
[ "$(launches)" = "6" ] || fail "a revised contract must be assessed anew"

# 7. An interrupted reader releases its lock; the retry is the one successful assessment.
printf 'interrupted durable report\n' > "$CASE/report-int.txt"
INT=$(digest "$CASE/report-int.txt")
stub "$INT"
: > "$CASE/sleep.flag"
FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
  python3 "$RUNNER" --dod DOD-ART-r2 --artifact "$CASE/report-int.txt" --repo "$CASE/repo" \
    --author-families openai --round 1 >"$CASE/int.out" 2>"$CASE/int.err" &
IPID=$!
waited=0
while [ "$(launches)" = "6" ] && [ "$waited" -lt 100 ]; do sleep 0.05; waited=$((waited + 1)); done
[ "$(launches)" = "7" ] || fail "interrupted assessment never launched"
kill -9 "$IPID" 2>/dev/null || true
wait "$IPID" 2>/dev/null || true
rm -f "$CASE/sleep.flag"
run DOD-ART-r2 "$CASE/report-int.txt" "$CASE/int2.out" "$CASE/int2.err" --round 1 || fail "interruption retry failed: $(cat "$CASE/int2.err")"
grep -q '^verdict: PASS$' "$CASE/int2.out" || fail "interruption retry must pass"
[ "$(launches)" = "8" ] || fail "interruption retry must launch exactly one more reader"

# 8. A symlinked artifact is never read, an artifact cannot bind a PR, and the artifact namespace
#    never satisfies a Git carry-over.
ln -s "$CASE/report-one.txt" "$CASE/link.txt"
if FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
    python3 "$RUNNER" --dod DOD-ART-r2 --artifact "$CASE/link.txt" --repo "$CASE/repo" --author-families openai >/dev/null 2>&1; then
  fail "symlinked artifact must be refused"
fi
if FM_HOME="$CASE/home" HOME="$CASE/home" PATH="$CASE/fakebin:$PATH" \
    python3 "$RUNNER" --dod DOD-ART-r2 --artifact "$CASE/report-one.txt" --pr-url https://github.com/e/r/pull/1 \
      --repo "$CASE/repo" --author-families openai >/dev/null 2>&1; then
  fail "artifact evidence must never bind a PR URL"
fi
[ "$(launches)" = "8" ] || fail "refused artifacts must not launch a reader"
C2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["record"]["contract_sha256"])' "$CASE/reg2.json")
if FM_HOME="$CASE/home" python3 "$REG" verify-carryover --contract-sha256 "$C2" \
    --surface-tree-sha "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" --author-families openai --json >"$CASE/git_cov.json" 2>/dev/null; then
  fail "an artifact PASS must not carry over to a Git tree"
fi
grep -q 'CARRYOVER_NOT_FOUND' "$CASE/git_cov.json" || fail "Git carry-over must not see artifact-only evidence"
FM_HOME="$CASE/home" python3 "$REG" verify-carryover --dod-id DOD-ART-r2 --artifact-sha256 "$D1" \
  --author-families openai --json >"$CASE/art_cov.json" || fail "artifact carry-over failed: $(cat "$CASE/art_cov.json")"
grep -q "\"artifact_sha256\":\"$D1\"" "$CASE/art_cov.json" || fail "artifact carry-over must return the digest"

# 9. A ruling note for the registered task forces a fresh assessment; once cleared, reuse resumes.
mkdir -p "$CASE/home/data/artifact-task"
printf 'Owner: regrade this artifact.\n' > "$CASE/home/data/artifact-task/rulings.md"
stub "$D1"
run DOD-ART-r2 "$CASE/report-one.txt" "$CASE/ruling.out" "$CASE/ruling.err" --round 1 || fail "ruling regrade failed: $(cat "$CASE/ruling.err")"
[ "$(launches)" = "9" ] || fail "a ruling note must force a fresh assessment"
rm -f "$CASE/home/data/artifact-task/rulings.md"
run DOD-ART-r2 "$CASE/report-one.txt" "$CASE/clear.out" "$CASE/clear.err" --round 1 || fail "post-ruling reuse failed: $(cat "$CASE/clear.err")"
grep -q '^reused: ' "$CASE/clear.out" || fail "cleared ruling must allow reuse of the fresh grade"
[ "$(launches)" = "9" ] || fail "cleared ruling must not relaunch"

# 10. Single-pack review preflight verifies all required pack inputs atomically and deduplicates identical (head, contract_sha256) sessions.
python3 - "$ROOT/bin/fm_review_artifact.py" "$CASE/pack-check" <<'PY' || fail "single-pack review preflight check failed"
import importlib.util, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("fm_review_artifact", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

pack = Path(sys.argv[2])
pack.mkdir(parents=True, exist_ok=True)
err = mod.verify_pack_inputs_atomic(pack)
assert err and "pr.diff" in err and "contract.md" in err, f"expected missing pack inputs error, got {err!r}"
for name in mod.PACK_REQUIRED_FILES:
    (pack / name).write_text("non-empty content\n", encoding="utf-8")
assert mod.verify_pack_inputs_atomic(pack) is None, "complete pack should pass atomic preflight"
(pack / "pr.diff").write_text("   \n", encoding="utf-8")
err2 = mod.verify_pack_inputs_atomic(pack)
assert err2 and "pr.diff" in err2, f"whitespace-only pr.diff should fail preflight, got {err2!r}"

class FakeSide:
    def __init__(self, attempts):
        self._head = {"attempts": attempts}
    def head(self, sha):
        return self._head

sha = "a" * 40
csha = "b" * 64
assert mod.has_identical_session_or_verdict(FakeSide({}), sha, csha, "m1", "") is None
assert mod.has_identical_session_or_verdict(
    FakeSide({"m1": {"state": "requested", "contract_sha256": csha}}), sha, csha, "m2", ""
) is not None, "in-flight review must suppress duplicate launch"
assert mod.has_identical_session_or_verdict(
    FakeSide({"m1": {"state": "recorded", "contract_sha256": csha}}), sha, csha, "m1", ""
) is not None, "identical (head, contract_sha256) recorded verdict must suppress duplicate launch"
assert mod.has_identical_session_or_verdict(
    FakeSide({"m1": {"state": "recorded", "contract_sha256": csha}}), sha, csha, "m1", "missing protected class"
) is None, "explicit protected-class reask must still be allowed"
assert mod.has_identical_session_or_verdict(
    FakeSide({"m1": {"state": "recorded", "contract_sha256": "c" * 64}}), sha, csha, "m1", ""
) is None, "changed contract_sha256 must not be suppressed"
PY

pass "D3 artifact staging, single-flight reuse, invalidation and interruption recovery verified"
