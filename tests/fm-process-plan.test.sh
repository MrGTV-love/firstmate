#!/usr/bin/env bash
# A case plan must design its process and its limits before a reviewer is asked to read it:
# bin/fm-process-plan.py judges the two fields, and bin/fm-guard-readiness.py
# run-pre-code-check refuses on any gap before it starts a reviewer.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
PLAN_CHECK="$ROOT/bin/fm-process-plan.py"
JQ_BIN=$(command -v jq) || fail "jq is required"
TMP_ROOT=$(fm_test_tmproot fm-process-plan)

# A throwaway home whose stand-in reviewer passes every plan it is given and logs each start.
pp_home() {  # <name>: sets W, REC
  W="$TMP_ROOT/$1" REC="$TMP_ROOT/$1/home/data/t-pp"
  mkdir -p "$W/home/state" "$W/home/config" "$REC" "$W/cfg/projects/x" "$W/bin"
  git init -q -b main "$W/repo"
  git -C "$W/repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
  printf '%s\n' '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra"}],"fallback":[]}]}' \
    > "$W/home/config/crew-dispatch.json"
  cat > "$W/bin/claude" <<EOF
#!/usr/bin/env bash
set -eu
while [ \$# -gt 0 ]; do
  case "\$1" in -p) prompt=\$2; shift 2 ;; --session-id) sid=\$2; shift 2 ;; --model) model=\$2; shift 2 ;; *) shift ;; esac
done
echo run >> "$W/starts"
printf '%s\n' "\$prompt" > "$W/prompt"
"$JQ_BIN" -nc --arg p "\$prompt" '{type:"user",message:{role:"user",content:\$p}}' > "$W/cfg/projects/x/\$sid.jsonl"
"$JQ_BIN" -nc --arg m "\$model" '{type:"assistant",message:{role:"assistant",model:\$m,content:[{type:"text",text:"ok"}]}}' >> "$W/cfg/projects/x/\$sid.jsonl"
{ printf 'Model: %s\n' "\$model"; grep -m1 '^Round: ' "$W/prompt"; printf 'Verdict: PASS\n'; grep -m1 '^Plan-SHA256: ' "$W/prompt"; grep -m1 '^Design-SHA256: ' "$W/prompt"; } > pre-code-check.md
EOF
  chmod +x "$W/bin/claude"
  : > "$W/starts"
  printf '# design\n' > "$REC/design.md"
  printf '# contract\n' > "$REC/contract.md"
}

pp_gate() {  # <case-plan.json> [run-pre-code-check args...]: sets OUT, RC, STARTS
  local plan=$1
  shift
  [ "$plan" = "$REC/case-plan.json" ] || cp "$plan" "$REC/case-plan.json"
  printf '%s  case-plan.json\n' "$(shasum -a 256 "$REC/case-plan.json" | cut -d ' ' -f 1)" > "$REC/case-plan.sha256"
  RC=0
  OUT=$(CLAUDE_CONFIG_DIR="$W/cfg" FM_HOME="$W/home" PATH="$W/bin:$PATH" python3 "${PP_GATE:-$GATE}" run-pre-code-check \
    --record-dir "$REC" --repo-dir "$W/repo" --base main --task-id t-pp --state-dir "$W/home/state" \
    --config-dir "$W/home/config" --author-models claude-opus-5-5 --json "$@" 2>&1) || RC=$?
  STARTS=$(grep -c . "$W/starts") || true
}

# A stand-in reviewer that fails a plan until design.md answers its finding.
pp_strict_reviewer() {
  sed -i.bak "s/printf 'Verdict: PASS\\\\n'/if grep -q '^Answer:' design.md; then printf 'Verdict: PASS\\\\n'; else printf 'Verdict: FAIL\\\\n'; fi/" "$W/bin/claude"
  grep -q "Verdict: FAIL" "$W/bin/claude" || fail "the strict stand-in was not set up"
}

# The shape every saved plan had before this check: the seven listed fields and nothing else.
pp_old_plan() {
  printf '%s\n' '{"schema":"fm-case-plan.v1","callers":["a"],"routes":["b"],"states":["c"],"contract_criteria":[{"id":"C1","description":"d"}],"required_cases":[{"id":"R1","description":"e"}],"decision_points":[{"id":"D1","location":"bin/x.py::f"}]}'
}

test_undesigned_plan_starts_no_reviewer() {
  local plan command
  pp_home undesigned
  plan="$W/old.json"
  pp_old_plan > "$plan"
  printf 'the round 1 review\n' > "$REC/pre-code-check.md"
  cp "$REC/pre-code-check.md" "$W/round1.md"
  for round in "--round 1" "--round 2" "--allow-late --late-reason disclosed"; do
    # shellcheck disable=SC2086 # Each entry is a list of arguments.
    pp_gate "$plan" $round
    [ "$RC" -ne 0 ] || fail "a plan with no process must be refused ($round): $OUT"
    [ "$STARTS" -eq 0 ] || fail "no reviewer may start for a plan with no process ($round)"
    assert_contains "$OUT" "process is missing" "the refusal must name the missing process ($round)"
    assert_contains "$OUT" "limits is missing" "the same refusal must name the missing limits ($round)"
    cmp -s "$REC/pre-code-check.md" "$W/round1.md" || fail "a refusal must leave the earlier review alone ($round)"
  done
  "$JQ_BIN" '. + {process: [{id: 7}], limits: {}}' "$plan" > "$W/junk.json"
  pp_gate "$W/junk.json" --round 1
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "no reviewer may start for malformed fields: $OUT"
  # Follow the refusal exactly as printed, then run the same command again.
  command=$(printf '%s\n' "$OUT" | "$JQ_BIN" -r .reason | grep -o 'python3 [^ ]*fm-process-plan.py example') || fail "the refusal must print a command: $OUT"
  (cd / && bash -c "$command") > "$W/example.json" || fail "the printed command must run from any folder"
  "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$plan" "$W/example.json" > "$W/fixed.json"
  rm -f "$REC/pre-code-check.md"
  pp_gate "$W/fixed.json" --round 1
  [ "$RC" -eq 0 ] || fail "the plan must pass once the printed example's fields are added: $OUT"
  [ "$STARTS" -eq 1 ] || fail "the reviewer must start for a designed plan"
  [ -f "$W/home/state/t-pp.pre-code-seal.json" ] || fail "the designed plan must be sealed"
  pass "an undesigned plan starts no reviewer in any round, and the printed remedy clears it"
}

test_one_refusal_names_every_gap() {
  local gap
  pp_home every-gap
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  "$JQ_BIN" 'del(.process[0].observed, .process[1].fails[0].remedy, .process[1].fails[1].case)
    | .process += [{id: "E3", end: "never reached"}]
    | .limits += [{name: "wait", value: 10, unit: "s", runaway: "a hung call"}, {name: "file cap", value: 600, unit: "lines", runaway: "long files"}]' \
    "$W/plan.json" > "$W/gaps.json"
  printf 'the round 1 review\n' > "$REC/pre-code-check.md"
  cp "$REC/pre-code-check.md" "$W/round1.md"
  pp_gate "$W/gaps.json" --round 2
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "a plan with gaps must start no reviewer: $OUT"
  for gap in 'S1: run it on a throwaway copy' 'S2 failure 1: remedy is missing' 'S2 failure 2: case is missing' 'E3: nothing leads here' \
    'limit wait: evidence is missing' 'limit wait=10 s: it has no measurement' 'limit file cap: a cap that is not a time limit'; do
    assert_contains "$OUT" "$gap" "one refusal must name every gap"
  done
  cmp -s "$REC/pre-code-check.md" "$W/round1.md" || fail "a refusal must leave the earlier review alone"
  pp_gate "$W/plan.json" --round 2
  [ "$STARTS" -eq 1 ] || fail "the reviewer must start once every gap is fixed: $OUT"
  pass "one refusal names every process gap and every limit gap, and fixing them starts the reviewer"
}

test_bad_id_and_endless_success_path_are_refused_by_the_command() {
  pp_home review
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  # One step has no usable ID, and another step has a gap of its own.
  "$JQ_BIN" '.process[0].id = 7 | del(.process[0].observed) | del(.process[1].fails[0].remedy) | .process[1].fails += ["junk"]' "$W/plan.json" > "$W/bad-id.json"
  pp_gate "$W/bad-id.json" --round 1
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "a step with no usable ID must start no reviewer: $OUT"
  assert_contains "$OUT" "process step 1: it must be an object with an id" "the refusal must place the step"
  assert_contains "$OUT" "process step 1: run it on a throwaway copy" "the step with no ID must still be checked"
  assert_contains "$OUT" "S2 failure 1: remedy is missing" "a bad ID must not hide another step's gap"
  assert_contains "$OUT" "S2 failure 3: it must be an object" "a bad failure must not hide the others"
  assert_not_contains "$OUT" "'S1' is not a step" "a step must not be blamed for naming the one with no ID"
  # A loop that repeats only while everything works has no failure to stop it.
  "$JQ_BIN" '.process[0].next = ["S1", "S2"]' "$W/plan.json" > "$W/self.json"
  "$JQ_BIN" '.process[1].next = ["S3", "E1"] | .process += [.process[0] + {id: "S3", next: "S2"}]' "$W/plan.json" > "$W/pair.json"
  for loop in self pair; do
    pp_gate "$W/$loop.json" --round 1
    [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "an endless success path must start no reviewer ($loop): $OUT"
    assert_contains "$OUT" "it leads back to itself even when every step works" "the refusal must name the loop ($loop)"
  done
  # The example's own retry names its end, so it passes.
  pp_gate "$W/plan.json" --round 1
  [ "$RC" -eq 0 ] && [ "$STARTS" -eq 1 ] || fail "a retry that names its end must pass: $OUT"
  pass "a step with no usable ID hides no other gap, and a loop with no failure in it is refused"
}

test_unrehearsed_step_passes_once_it_is_run() {
  local did
  pp_home rehearse
  pp_old_plan > "$W/old.json"
  # The step runs a real command that nobody has run for this plan.
  # shellcheck disable=SC2016 # jq variable
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s --arg run "git -C '$W/repo' rev-parse --abbrev-ref HEAD" '.[0] + (.[1] | {process, limits})
    | .process[0] = {id: "S1", does: "the branch is read", run: $run, next: "S2"}' "$W/old.json" - > "$W/plan.json"
  pp_gate "$W/plan.json" --round 1
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "a step nobody ran must be refused: $OUT"
  assert_contains "$OUT" "S1: run it on a throwaway copy and record what it did in observed" "the refusal must say what to do"
  did=$(bash -c "$("$JQ_BIN" -r '.process[0].run' "$W/plan.json")") || fail "the step's own command must run"
  [ "$did" = main ] || fail "the rehearsal must report what the command did, got: $did"
  # shellcheck disable=SC2016 # jq variable
  "$JQ_BIN" --arg did "it printed $did" '.process[0].observed = $did' "$W/plan.json" > "$W/rehearsed.json"
  pp_gate "$W/rehearsed.json" --round 1
  [ "$RC" -eq 0 ] && [ "$STARTS" -eq 1 ] || fail "the plan must pass once the step was run and recorded: $OUT"
  pass "a step nobody ran is refused, and running it and recording the result clears the refusal"
}

test_rounds_run_while_findings_are_answered_and_stop_without_progress() {
  local verdict before seal
  pp_home finding
  seal="$W/home/state/t-pp.pre-code-seal.json"
  # This stand-in fails a plan until design.md holds two answers, and keeps a copy of the earlier reviews and plan changes it was shown.
  sed -i.bak "s/printf 'Verdict: PASS\\\\n'/if [ \"\\\$(grep -c '^Answer:' design.md)\" -ge 2 ]; then printf 'Verdict: PASS\\\\n'; else printf 'Verdict: FAIL\\\\n'; fi/" "$W/bin/claude"
  grep -q "Verdict: FAIL" "$W/bin/claude" || fail "the strict stand-in was not set up"
  sed -i.bak "s#^echo run >> #rm -f '$W/seen-findings' '$W/seen-diff'; [ ! -f prior-findings.md ] || cat prior-findings.md > '$W/seen-findings'; [ ! -f plan-changes.diff ] || cat plan-changes.diff > '$W/seen-diff'; echo run >> #" "$W/bin/claude"
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  pp_gate "$W/plan.json" --round 1
  verdict=$("$JQ_BIN" -r '"\(.round) \(.pre_code_verdict)"' "$seal")
  [ "$verdict" = "1 FAIL" ] || fail "the first review must be recorded as a FAIL, got: $verdict"
  grep -qx 'Round: 1' "$REC/pre-code-check.md" || fail "round 1 must carry its Round: 1 header: $(head -3 "$REC/pre-code-check.md")"
  [ ! -f "$W/seen-findings" ] || fail "round 1 has no earlier rounds to show"
  # A record and seal written while review stopped at two rounds: Round: 1/2, and a seal with no copy of the plan.
  sed -i.bak 's/^Round: 1$/Round: 1\/2/' "$REC/pre-code-check.md"
  # shellcheck disable=SC2016 # $s is jq's own variable.
  "$JQ_BIN" --arg s "$(shasum -a 256 "$REC/pre-code-check.md" | cut -d ' ' -f 1)" 'del(.round_inputs) | .pre_code_check_sha256 = $s' "$seal" > "$W/legacy.seal"
  rm -f "$seal"; cp "$W/legacy.seal" "$seal"
  cp "$REC/pre-code-check.md" "$W/round1.md"
  # Left alone, the finding stands and no reviewer starts: there is nothing new to review.
  pp_gate "$W/plan.json" --round 2
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 1 ] || fail "an unchanged plan and design must start no round-2 reviewer: rc=$RC starts=$STARTS $OUT"
  assert_contains "$OUT" "unchanged since Round 1" "the refusal must say nothing changed since the last round"
  assert_contains "$OUT" "then run --round 2 again" "the refusal must say how to continue"
  # One answer: round 2 runs on the legacy record, is shown round 1, reviews the whole plan (the old seal kept no copy), and still fails.
  printf 'Answer: S1 already exists, so it needs its rehearsal and not a list of its failures.\n' >> "$REC/design.md"
  pp_gate "$W/plan.json" --round 2
  verdict=$("$JQ_BIN" -r '"\(.round) \(.pre_code_verdict)"' "$seal")
  [ "$RC" -eq 0 ] && [ "$verdict" = "2 FAIL" ] || fail "round 2 must run on the answered design and record its FAIL, got: $verdict: $OUT"
  cmp -s "$W/seen-findings" "$W/round1.md" || fail "round 2's reviewer must be shown round 1 as prior-findings.md"
  grep -qF 'The plan lines changed since Round 1 are unavailable, so review the whole plan' "$W/prompt" || fail "round 2 on a legacy seal must review the whole plan"
  [ ! -f "$W/seen-diff" ] || fail "no plan diff may be staged without a copy of the round 1 plan"
  # Two FAILs are not a cap: unchanged, round 3 is refused as no progress; out of order, it names the next round.
  pp_gate "$W/plan.json" --round 3
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 2 ] || fail "an unchanged design must start no round-3 reviewer: $OUT"
  assert_contains "$OUT" "unchanged since Round 2" "the refusal must name the last round"
  assert_not_contains "$OUT" "1 or 2" "no round cap may refuse round 3"
  pp_gate "$W/plan.json" --round 5
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 2 ] || fail "a skipped round number must start no reviewer: $OUT"
  assert_contains "$OUT" "the next round is --round 3" "the refusal must name the next round"
  # Round 3 is a closure round on round 2: shown every earlier review and the plan lines changed since round 2.
  before=$(cat "$REC/pre-code-check.md")
  printf 'Answer: the second finding is answered in step S2.\n' >> "$REC/design.md"
  pp_gate "$W/plan.json" --round 3
  verdict=$("$JQ_BIN" -r '"\(.round) \(.pre_code_verdict)"' "$seal")
  [ "$RC" -eq 0 ] && [ "$verdict" = "3 PASS" ] || fail "round 3 must run once the design changed, and pass, got: $verdict: $OUT"
  printf '%s\n' "$before" | cmp -s - "$W/seen-findings" || fail "round 3's reviewer must be shown rounds 1 and 2"
  for part in 'Mark each Round 2 blocking finding MET or NOT MET' 'plan-changes.diff holds every plan line changed since Round 2'; do
    grep -qF "$part" "$W/prompt" || fail "round 3 must be a closure round on round 2: missing '$part'"
  done
  grep -qxF '+Answer: the second finding is answered in step S2.' "$W/seen-diff" || fail "round 3 must be shown the line added since round 2: $(cat "$W/seen-diff" 2>&1)"
  ! grep -q '^+Answer: S1' "$W/seen-diff" || fail "a line from before round 2 must not show as changed"
  python3 - "$GATE" "$REC" <<'PY_EOF' || fail "the three-round record must read with round 3 deciding"
import hashlib, importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("g", sys.argv[1]); g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
rec = pathlib.Path(sys.argv[2])
text = (rec / "pre-code-check.md").read_text()
assert text.startswith((rec.parent.parent.parent / "round1.md").read_text().rstrip()), "round 1 changed"
assert [ln for ln in text.splitlines() if ln.startswith("Round:")] == ["Round: 1/2", "Round: 2", "Round: 3"], text
psha = hashlib.sha256((rec / "case-plan.json").read_bytes()).hexdigest()
reasons, models, _, meta = g.parse_pre_code_headers(rec / "pre-code-check.md", psha, rec / "design.md", return_meta=True)
assert not reasons and models and meta["round"] == 3 and meta["verdict"] == "PASS", (reasons, meta)
PY_EOF
  pass "review rounds run while each answers findings, each closes the round before it, and stop only when nothing changed"
}

test_reviewer_is_asked_what_a_script_cannot_know() {
  local ask scope
  pp_home asks
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  pp_gate "$W/plan.json" --round 1
  [ "$RC" -eq 0 ] || fail "the designed plan must reach the reviewer: $OUT"
  for ask in 'step the work needs' 'alters that is not marked new' 'way a step marked new can fail' 'run through to the next step' \
    'refusal that nothing cleared' 'stops good work' 'remedy would not work' 'number in the design' 'is blocking' 'not a list of its failures'; do
    grep -qF "$ask" "$W/prompt" || fail "the reviewer must be asked about '$ask'"
  done
  # The reviewer asks for the numbers this check accepts, and only those: on 2026-12-13 a reviewer told "a number in
  # the design that stops, caps or delays work" failed a plan three times for leaving out a number the change did not
  # touch, which this check would only accept with an owner ruling on a rule nobody changed.
  scope=$(python3 -c 'import runpy, sys; print(runpy.run_path(sys.argv[1])["LIMITS_SCOPE"])' "$PLAN_CHECK")
  grep -qF "where limits lists $scope;" "$W/prompt" || fail "the reviewer must be asked for the numbers limits holds ($scope): $(grep -m1 '^5\.' "$W/prompt")"
  grep -qF 'a number this change leaves as it was is not a finding' "$W/prompt" \
    || fail "the reviewer must be told an unchanged number is not a finding: $(grep -m1 '^5\.' "$W/prompt")"
  pass "the reviewer is asked for missing steps, missing failures, bad refusals and the numbers limits must list"
}

test_fault_in_the_check_is_not_blamed_on_the_plan() {
  local bin
  pp_home fault
  bin="$W/code/bin"
  mkdir -p "$W/code/tests"
  cp -R "$ROOT/bin" "$bin"
  cp "$ROOT/tests/lib.sh" "$W/code/tests/lib.sh"
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  printf 'def plan_gaps(*_):\n    raise KeyError("boom")\n' > "$bin/fm-process-plan.py"
  PP_GATE="$bin/fm-guard-readiness.py" pp_gate "$W/plan.json" --round 1
  [ "$RC" -ne 0 ] && [ "$STARTS" -eq 0 ] || fail "a broken check must refuse and start no reviewer: $OUT"
  assert_contains "$OUT" "a fault in the check, not in the plan" "the refusal must not blame the plan"
  assert_not_contains "$OUT" "Traceback" "the refusal must be a plain answer"
  cp "$PLAN_CHECK" "$bin/fm-process-plan.py"
  PP_GATE="$bin/fm-guard-readiness.py" pp_gate "$W/plan.json" --round 1
  [ "$RC" -eq 0 ] && [ "$STARTS" -eq 1 ] || fail "the unchanged plan must pass once the check is repaired: $OUT"
  pass "a broken check refuses, says so, and clears when the check is repaired"
}

test_reviewer_without_a_record_seals_nothing() {
  local attempt
  pp_home norecord
  pp_old_plan > "$W/old.json"
  python3 "$PLAN_CHECK" example | "$JQ_BIN" -s '.[0] + (.[1] | {process, limits})' "$W/old.json" - > "$W/plan.json"
  mv "$W/bin/claude" "$W/working-claude"
  printf '#!/usr/bin/env bash\necho run >> "%s/starts"\n' "$W" > "$W/bin/claude"
  chmod +x "$W/bin/claude"
  for attempt in 1 2; do
    pp_gate "$W/plan.json" --round 1
    [ "$RC" -ne 0 ] && [ "$STARTS" -eq "$attempt" ] || fail "a reviewer that leaves no record must refuse (attempt $attempt): $OUT"
    assert_contains "$OUT" "no valid session record" "the refusal must say what is missing (attempt $attempt)"
    [ ! -e "$W/home/state/t-pp.pre-code-seal.json" ] && [ ! -e "$REC/pre-code-check.md" ] || fail "no verdict or seal may be written (attempt $attempt)"
  done
  mv "$W/working-claude" "$W/bin/claude"
  pp_gate "$W/plan.json" --round 1
  [ "$RC" -eq 0 ] && [ -f "$W/home/state/t-pp.pre-code-seal.json" ] || fail "the same round must run once the reviewer works: $OUT"
  pass "a reviewer that leaves no record seals nothing, twice, and the same round then runs"
}

# Runs the check command on edited copies of the passing example, in one process.
pp_cases() {  # <python that calls refused(label, edit, *words) and passes(label, edit)>
  python3 - "$PLAN_CHECK" "$ROOT" "$TMP_ROOT" "$1" <<'PY'
import contextlib, copy, importlib.util, io, json, pathlib, sys
check_path, root, tmp, body = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("process_plan", check_path)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
out = io.StringIO()
with contextlib.redirect_stdout(out):
    assert check.main(["example"]) == 0
EXAMPLE = json.loads(out.getvalue())

def run(edit, command=check):
    plan = copy.deepcopy(EXAMPLE)
    replaced = edit(plan)
    path = pathlib.Path(tmp) / "plan.json"
    path.write_text(json.dumps(plan if replaced is None else replaced))
    said = io.StringIO()
    with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
        code = command.main(["check", str(path), "--today", "2026-12-13"])
    return code, said.getvalue()

def step(plan, sid):
    return next(s for s in plan["process"] if s["id"] == sid)

def refused(label, edit, *words):
    code, said = run(edit)
    assert code == 1, f"{label}: must be refused, got {code}: {said}"
    for word in words:
        assert word in said, f"{label}: the refusal must say {word!r}: {said}"

def passes(label, edit):
    code, said = run(edit)
    assert code == 0, f"{label}: must pass, got {code}: {said}"

exec(compile(body, "cases", "exec"))
PY
}

test_process_rules() {
  pp_cases '
def known(edit=lambda p: None):  # the existing step S1 also lists a failure
    def f(p):
        step(p, "S1")["fails"] = [dict(when="no hook is registered", remedy="start from the home folder", goes_to="S1", if_repeats="E2", case="R1")]
        edit(p)
    return f

passes("the example, whose existing step S1 has a rehearsal and no list of failures", lambda p: None)
passes("an existing step with an empty list of failures", lambda p: step(p, "S1").update(fails=[]))
passes("an existing step that lists a failure", known())
refused("the same step marked new, with no failures", lambda p: step(p, "S1").update(new=True), "S1", "fails is empty")
refused("the same step marked new, with an empty list", lambda p: step(p, "S1").update(new=True, fails=[]), "S1", "fails is empty")
for sid, key, words in (
    ("S1", "observed", "throwaway copy"), ("S1", "does", "does is missing"), ("S1", "run", "run is missing"),
    ("S1", "next", "next is missing"), ("S2", "new", "throwaway copy"), ("S2", "fails", "fails is empty"),
):
    refused(f"{sid} without {key}", lambda p: step(p, sid).pop(key) and None, sid, words)
refused("an empty list of failures", lambda p: step(p, "S2").update(fails=[]), "S2", "fails is empty")
for key in ("when", "remedy", "goes_to", "case"):
    refused(f"a failure without {key}", lambda p: step(p, "S2")["fails"][0].pop(key) and None, "S2 failure 1", f"{key} is missing")
refused("a next that is no step", lambda p: step(p, "S1").update(next="S9"), "S1", "S9", "not a step")
refused("one bad next in a list", lambda p: step(p, "S1").update(next=["S2", "S9"]), "S1", "S9", "not a step")
refused("a goes_to that is no step", lambda p: step(p, "S2")["fails"][0].update(goes_to="S9"), "S2", "S9", "not a step")
refused("an if_repeats that is no end", lambda p: step(p, "S2")["fails"][0].update(if_repeats="S1"), "S2 failure 1", "if_repeats")
refused("a case nobody requires", lambda p: step(p, "S2")["fails"][0].update(case="R9"), "S2 failure 1", "R9", "required_cases")
refused("an existing step whose failure names no case", known(lambda p: step(p, "S1")["fails"][0].pop("case")), "S1 failure 1", "case is missing")
refused("a repeated ID", lambda p: p["process"].append(dict(step(p, "E1"))), "E1", "more than once")
refused("no end", lambda p: p.update(process=[s for s in p["process"] if "end" not in s]), "no step is an end")
refused("a step nothing leads to", lambda p: p["process"].append({"id": "E3", "end": "never reached"}), "E3", "nothing leads here")

# Where a step has no usable ID, a link that may mean that step is not called unknown: by next, goes_to or if_repeats.
for sid, at, link in (("S2", 2, "S1: next"), ("S1", 1, "S2 failure 1: goes_to"), ("E2", 4, "S2 failure 1: if_repeats")):
    code, said = run(lambda p: step(p, sid).update(id=None))
    assert code == 1 and f"process step {at}: it must be an object with an id" in said, f"{sid} without an ID: {said}"
    assert link not in said and "is not a step" not in said, f"{sid} without an ID: a link to it is blamed: {said}"

# S2 and S3 hand the work to each other and never finish.
def endless(p):
    step(p, "S2")["next"] = "S3"
    p["process"].insert(2, {**copy.deepcopy(step(p, "S2")), "id": "S3", "next": "S2"})
    for sid in ("S2", "S3"):
        step(p, sid)["fails"] = [dict(when="w", remedy="r", goes_to="S3", if_repeats="E2", case="R1")]
refused("steps that never reach an end", endless, "S2", "no path from here reaches an end")

# A remedy that leads back to its own step needs a way out, however long the loop.
drop = lambda p, sid: step(p, sid)["fails"][0].pop("if_repeats")
refused("a retry of the same step", lambda p: drop(p, "S2") and step(p, "S2")["fails"][0].update(goes_to="S2"), "S2 failure 1", "if_repeats")
refused("a retry of the same existing step", known(lambda p: drop(p, "S1")), "S1 failure 1", "if_repeats")
refused("a loop through an earlier step", lambda p: drop(p, "S2") and None, "S2 failure 1", "if_repeats")
def bounce(p):
    known()(p)
    step(p, "S1")["next"] = ["E1", "S2"]
    step(p, "S1")["fails"][0]["goes_to"] = "S2"
    drop(p, "S1"), drop(p, "S2")
    step(p, "S2")["fails"][0]["goes_to"] = "S1"
refused("two failures that send work to each other", bounce, "S1 failure 1", "S2 failure 1")
def one_way_out(p):
    bounce(p)
    step(p, "S1")["next"] = "E1"
    step(p, "S2")["fails"][0]["if_repeats"] = "E2"
passes("a loop that cannot repeat without passing a failure that names its end", one_way_out)
def exit_elsewhere(p):  # S2 can stop at E2 for another reason; its first failure can still repeat for ever
    drop(p, "S2")
    assert step(p, "S2")["fails"][1]["goes_to"] == "E2"
refused("an exit that belongs to another failure", exit_elsewhere, "S2 failure 1", "if_repeats")

# Landing as one design stated it, then the same step after a rehearsal.
def landing(p, **more):
    step(p, "S2")["next"] = "S3"
    p["process"].insert(2, {"id": "S3", "does": "independent PASS plus green CI merges automatically, as now", "run": "bin/fm-pr-merge.sh", "next": "E1", **more})
refused("landing in one sentence", landing, "S3", "throwaway copy")
passes("landing once rehearsed", lambda p: landing(p, observed="no readiness record: written; contract in prose: exact paths listed and pinned; then merged"))
refused("landing that this change alters, with no failures listed", lambda p: landing(p, new=True), "S3", "fails is empty")

def everything(p):
    step(p, "S1").pop("observed"); step(p, "S2")["fails"][0].pop("remedy"); p["limits"][0].pop("runaway")
    p["process"].append({"id": "E3", "end": "never reached"})
refused("four gaps at once, an unreached step included", everything, "S1: ", "S2 failure 1: remedy", "E3: nothing leads here", "runaway is missing", "gaps=4")
for label, edit in (("a missing next", lambda p: step(p, "S1").pop("next")), ("an unknown next", lambda p: step(p, "S1").update(next="S9")),
                    ("a missing goes_to", lambda p: step(p, "S2")["fails"][0].pop("goes_to")), ("an unknown goes_to", lambda p: step(p, "S2")["fails"][0].update(goes_to="S9")),
                    ("a bad if_repeats", lambda p: step(p, "S2")["fails"][0].update(if_repeats="S1")), ("no failures", lambda p: step(p, "S2").pop("fails")),
                    ("a repeated ID", lambda p: p["process"].append(dict(step(p, "S1"))))):
    refused(f"{label} says what is still unchecked", lambda p: edit(p) and None, "to have every step\x27s path checked too")
    code, said = run(lambda p: edit(p) and None)
    assert "nothing leads here" not in said and "no path from here" not in said, f"{label}: blames a step the broken link hides: {said}"
' || fail "a process rule does not hold"
  pass "each process rule refuses the plan that breaks it and names the step"
}

# One gap must never hide another. Every pair of single mistakes is tried together, and each must be
# reported, or the refusal must say that a step's path is still unchecked.
test_no_gap_hides_another() {
  pp_cases '
def second(p):  # an extra new step, so two mistakes can sit in different places
    step(p, "S2")["next"] = "S3"
    p["process"].insert(2, {"id": "S3", "does": "the write is logged", "run": "log.py", "new": True, "next": "E1",
        "fails": [dict(when="the log is full", remedy="rotate it", goes_to="S3", if_repeats="E2", case="R1")]})
    p["limits"].append({**copy.deepcopy(p["limits"][0]), "name": "LOG_TIMEOUT"})
passes("the larger plan", second)
own, path = [], []  # own: judged on its own. path: needs every link, so a broken link may defer it.
for sid in ("S2", "S3"):
    for key in ("does", "run", "next", "fails"):
        own.append((f"{sid} {key}", lambda p, sid=sid, key=key: step(p, sid).pop(key), f"{sid}: {key} is "))
    for key in ("when", "remedy", "goes_to", "case"):
        own.append((f"{sid} failure {key}", lambda p, sid=sid, key=key: step(p, sid)["fails"][0].pop(key), f"{sid} failure 1: {key} is missing"))
    own.append((f"{sid} bad failure", lambda p, sid=sid: step(p, sid)["fails"].append(7), f"{sid} failure {dict(S2=3, S3=2)[sid]}: it must be an object"))
    own.append((f"{sid} bad case", lambda p, sid=sid: step(p, sid)["fails"][0].update(case="R9"), f"{sid} failure 1: case"))
    path.append((f"{sid} no end named", lambda p, sid=sid: step(p, sid)["fails"][0].update(if_repeats=None), f"{sid} failure 1: the remedy leads back"))
own.append(("S1 observed", lambda p: step(p, "S1").pop("observed"), "S1: run it on a throwaway copy"))
own.append(("S1 ID", lambda p: step(p, "S1").update(id=7), "process step 1: it must be an object with an id"))
own.append(("not a step", lambda p: p["process"].append("junk"), ": it must be an object with an id"))
path.append(("unreached", lambda p: p["process"].append({"id": "E3", "end": "never"}), "E3: nothing leads here"))
path.append(("self loop", lambda p: step(p, "S3").update(next=["S3", "E1"]), "S3: it leads back to itself"))
for n, name in enumerate(("GUARD_TIMEOUT", "LOG_TIMEOUT")):
    for key in ("value", "unit", "runaway"):
        own.append((f"{name} {key}", lambda p, n=n, key=key: p["limits"][n].pop(key), f"limit {name}: {key} is missing"))
    for key, says in (("evidence", f"limit {name}: evidence is missing"), ("measured", f"limit {name}=15 s: it has no measurement")):
        own.append((f"{name} {key}", lambda p, n=n, key=key: p["limits"][n].pop(key), says))
own.append(("not a limit", lambda p: p["limits"].append(7), "limit 3: must be an object"))
tried = 0
every = own + path
SAME_FIELD = [{"S2 failure case", "S2 bad case"}, {"S3 failure case", "S3 bad case"}, {"S3 next", "self loop"}]  # the later edit undoes the earlier
for i, (one, edit_one, says_one) in enumerate(every):
    refused(one, lambda p: (second(p), edit_one(p)) and None, says_one)
    for other, edit_other, says_other in every[i + 1:]:
        if {one, other} in SAME_FIELD:
            continue
        def both(p):
            second(p)
            edit_one(p)
            try:
                edit_other(p)
            except (KeyError, StopIteration, AttributeError, IndexError):
                raise LookupError
        try:
            code, said = run(both)
        except LookupError:
            continue  # the first mistake removed the place the second one needs
        assert code == 1, f"{one} + {other}: {said}"
        said += said.replace("process step 1:", "S1:")  # with no ID, S1 goes by its position
        for name, says in ((one, says_one), (other, says_other)):
            deferred = any(name == p[0] for p in path) and "to have every step\x27s path checked too" in said
            replaced = name.startswith(("GUARD", "LOG")) and "to have where the number came from checked too" in said
            assert says in said or deferred or replaced, f"{one} + {other}: {name} is hidden: {said}"
        tried += 1
assert tried > 600, tried  # not vacuous: 686 pairs when written
' || fail "one gap hides another"
  pass "no mistake hides another: every pair is reported together, or the refusal says what is still unchecked"
}

# The loop and reach rules against a separately written judge, on thousands of random process maps.
test_random_maps_agree_with_an_independent_judge() {
  pp_cases '
import graphlib, random
def judge(p):  # peel off steps that lead nowhere new: what is left over is a loop
    steps, ends = {s["id"]: s for s in p["process"] if "end" not in s}, {s["id"] for s in p["process"] if "end" in s}
    works = {i: [s["next"]] if isinstance(s["next"], str) else s["next"] for i, s in steps.items()}
    unbounded = {i: set(works[i]) | {f["goes_to"] for f in s["fails"] if "if_repeats" not in f} for i, s in steps.items()}
    try:
        list(graphlib.TopologicalSorter(unbounded).static_order())
    except graphlib.CycleError:
        return False
    finishes = set(ends)
    while True:
        more = {i for i in steps if set(works[i]) & finishes} - finishes
        if not more:
            break
        finishes |= more
    reached, last = {p["process"][0]["id"]}, None
    while reached != last:
        last = set(reached)
        for i in last & set(steps):
            reached |= set(works[i]) | {f[k] for f in steps[i]["fails"] for k in ("goes_to", "if_repeats") if k in f}
    return finishes >= set(steps) and reached == set(steps) | ends
rng, seen = random.Random(20261213), {True: 0, False: 0}
for number in range(6000):
    names = [f"S{n}" for n in range(1, rng.randint(1, 4) + 1)]
    ends = ["E1", "E2"][:rng.randint(1, 2)]
    process = []
    for at, name in enumerate(names):
        ahead = names[at + 1:] + ends
        anywhere = names + ends
        pick = lambda: rng.choice(ahead if rng.random() < 0.8 else anywhere)
        fails = []
        for _ in range(rng.randint(1, 2)):
            fails.append(dict(when="w", remedy="r", goes_to=rng.choice(anywhere), case="R1"))
            if rng.random() < 0.6:
                fails[-1]["if_repeats"] = rng.choice(ends)
        process.append(dict(id=name, does="d", run="r", new=True, next=pick() if rng.random() < 0.6 else sorted({pick(), pick()}), fails=fails))
    process += [{"id": e, "end": "seen"} for e in ends]
    map_ = {"required_cases": [{"id": "R1"}], "process": process, "limits": []}
    want, gaps = judge(map_), check.plan_gaps(map_, "2026-12-13")
    assert want == (not gaps), f"map {number}: the judge says {want}, the checker says {gaps}: {json.dumps(process)}"
    seen[want] += 1
assert min(seen.values()) > 300, seen
' || fail "the checker and an independent judge disagree"
  pass "6000 random process maps get the same answer from the checker and an independent judge"
}

test_limit_rules() {
  pp_cases '
NOTE = "value={v} date=2026-12-13 host=studio margin=3 samples={n} max={m} stopped={s} runaway=hung-guard"
def limit(**fields):
    return lambda p: p.update(limits=[{"name": "hook timeout", "unit": "s", "runaway": "a guard that never answers", "evidence": "durations.txt", **fields}])

# The 60 s a design proposed after its own records showed 128 runs cut off at 15 s.
refused("a limit raised over cut-off runs", limit(value=60, measured=NOTE.format(v=60, n=34819, m=15, s=128)), "hook timeout=60 s", "128 sampled run(s) were cut off", "progress detection")
passes("the same limit once no run is cut off", limit(value=60, measured=NOTE.format(v=60, n=1800, m=18.2, s=0)))
passes("the fewest runs the lint accepts", limit(value=15, measured=NOTE.format(v=15, n=5, m=4.9, s=0)))
refused("one run fewer", limit(value=15, measured=NOTE.format(v=15, n=4, m=4.9, s=0)), "samples must be")
passes("a limit exactly at the stated margin", limit(value=15, measured=NOTE.format(v=15, n=5, m=5, s=0)))
refused("a limit just under the stated margin", limit(value=15, measured=NOTE.format(v=15, n=5, m=5.01, s=0)), "below margin")
passes("the limit dropped for progress detection", lambda p: p.update(limits=[]))
refused("a limit the slowest runs reach", limit(value=15, measured=NOTE.format(v=15, n=1800, m=12, s=0)), "below margin")
refused("a limit with no measurement", limit(value=10), "hook timeout=10 s", "it has no measurement")
refused("a measurement of another value", limit(value=60, measured=NOTE.format(v=15, n=1800, m=4.9, s=0)), "not 60")
refused("a measurement with no source", lambda p: p["limits"][0].pop("evidence") and None, "evidence is missing")
for unit in ("ms", "min", "h"):
    refused(f"an unmeasured limit in {unit}", limit(value=10, unit=unit), "it has no measurement")

cap = dict(name="module line cap", value=600, unit="lines")
refused("a cap nobody ruled on", limit(**cap), "module line cap", "owner")
refused("a cap with only a measurement", limit(**cap, measured=NOTE.format(v=600, n=1800, m=200, s=0)), "owner")
passes("a cap the owner set", limit(**cap, owner_quote="keep files under 600 lines", owner_date="2026-12-13"))
passes("a time limit the owner set", limit(value=900, owner_quote="keep the 15-minute stop", owner_date="2026-12-06"))
for date in (None, "soon", "2026-13-40", 20261213):
    refused(f"a ruling dated {date}", limit(**cap, owner_quote="keep it", owner_date=date), "owner_date")
refused("a blank ruling", limit(**cap, owner_quote=" ", owner_date="2026-12-13"), "owner")
for key in ("name", "value", "unit", "runaway"):
    refused(f"a limit without {key}", lambda p: p["limits"][0].pop(key) and None, f"{key} is missing", *(["checked too"] if key in ("value", "unit") else []))
refused("a limit with neither value nor unit", lambda p: p.update(limits=[{"name": "n", "runaway": "r"}]), "value is missing", "unit is missing", "gaps=2")
refused("no list of limits", lambda p: p.pop("limits") and None, "limits is missing")
refused("a limit that is true", limit(value=True, measured=NOTE.format(v=1, n=9, m=0.1, s=0)), "value is missing")

# The measurement rule belongs to the defaults lint. Without it, a measured limit is refused.
import shutil
alone = pathlib.Path(tmp) / "alone/bin"
alone.mkdir(parents=True)
shutil.copy(check_path, alone)
spec = importlib.util.spec_from_file_location("alone", alone / "fm-process-plan.py")
copy_of = importlib.util.module_from_spec(spec)
spec.loader.exec_module(copy_of)
code, said = run(lambda p: None, copy_of)
assert code == 1 and "fm-defaults-lint.py" in said and "Traceback" not in said, f"a missing rule must refuse and be named: {code} {said}"
assert run(lambda p: p.update(limits=[]), copy_of)[0] == 0, "a plan with no limits needs no measurement rule"
for name in ("fm-defaults-lint.py", "fm-duration.py"):
    shutil.copy(pathlib.Path(root) / "bin" / name, alone)
assert run(lambda p: None, copy_of)[0] == 0, "restoring the rule must clear the refusal"
' || fail "a limit rule does not hold"
  pass "a limit passes only on a measurement the defaults lint accepts or the owner's dated ruling"
}

test_malformed_plans_are_refused_without_a_traceback() {
  pp_cases '
def places(node, path=()):
    if path and path[0] in ("process", "limits", "required_cases"):
        yield path
    for key, child in (node.items() if isinstance(node, dict) else enumerate(node) if isinstance(node, list) else ()):
        yield from places(child, (*path, key))

# Any text is valid in these; description is not read; an empty list of limits means there are none.
FREE_TEXT = {"does", "run", "observed", "when", "remedy", "end", "name", "runaway", "evidence"}
tried = 0
for path in places(EXAMPLE):
    for junk in (None, 7, "junk", [], [7], {}, {"id": 7}, {"id": []}):
        def edit(p):
            node = p
            for key in path[:-1]:
                node = node[key]
            node[path[-1]] = junk
        try:
            code, said = run(edit)
        except Exception as exc:
            raise AssertionError(f"{path} = {junk!r} raised {type(exc).__name__}: {exc}")
        valid = path[-1] == "description" or (path[-1] in FREE_TEXT and junk == "junk") or (path == ("limits",) and junk == [])
        assert code == (0 if valid else 1), f"{path} = {junk!r} gave exit {code}: {said}"
        assert valid or not said.startswith("PROCESS_PLAN"), f"{path} = {junk!r} was refused without a reason"
        tried += 1
assert tried > 250, tried
for junk in (None, [], 7, "junk", [7], {}, {"id": 7}):  # an existing step may leave fails out or empty, and nothing else
    code, said = run(lambda p: step(p, "S1").update(fails=junk))
    assert code == (0 if junk in (None, []) else 1) and "PROCESS_PLAN" in said, f"S1 fails = {junk!r} gave exit {code}: {said}"
for whole in (None, 7, "junk", [], {}):
    path = pathlib.Path(tmp) / "whole.json"
    path.write_text(json.dumps(whole))
    said = io.StringIO()
    with contextlib.redirect_stdout(said):
        assert check.main(["check", str(path)]) == 1, whole
with contextlib.redirect_stderr(io.StringIO()):
    path.write_text("{broken")
    assert check.main(["check", str(path)]) == 2
    assert check.main(["check", str(path) + ".absent"]) == 2
' || fail "a malformed plan is not handled"
  pass "a malformed plan is refused, never a traceback"
}

fm_test_run_cases \
  test_undesigned_plan_starts_no_reviewer \
  test_one_refusal_names_every_gap \
  test_bad_id_and_endless_success_path_are_refused_by_the_command \
  test_unrehearsed_step_passes_once_it_is_run \
  test_rounds_run_while_findings_are_answered_and_stop_without_progress \
  test_reviewer_is_asked_what_a_script_cannot_know \
  test_fault_in_the_check_is_not_blamed_on_the_plan \
  test_reviewer_without_a_record_seals_nothing \
  test_process_rules \
  test_no_gap_hides_another \
  test_random_maps_agree_with_an_independent_judge \
  test_limit_rules \
  test_malformed_plans_are_refused_without_a_traceback \
  -- "$@"
