#!/usr/bin/env bash
# Pre-code Round 2 is a closure round: `bin/fm-guard-readiness.py run-pre-code-check --round 2`
# hands its reviewer the Round 1 review, the plan lines changed since, and the rule
# that only those can FAIL it, and refuses a record its Round 1 seal does not match.
# When the changed lines are not available, Round 2 stays a full review.
# A DeepSeek or Gemini review is recorded only when its transcript holds the prompt it was sent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
JQ_BIN=$(command -v jq) || fail "jq is required"
TMP_ROOT=$(fm_test_tmproot fm-pre-code-closure)

# A one-line plan with the process and limits of the checker's own passing example. usage: plan <task id> <note>
plan() {
  # shellcheck disable=SC2016 # $t and $n are jq's own variables.
  python3 "$ROOT/bin/fm-process-plan.py" example | "$JQ_BIN" -c --arg t "$1" --arg n "$2" '. + {schema: "fm-case-plan.v1", task_id: $t, note: $n}'
}

test_round2_is_a_closure_round() {
  local cdir="$TMP_ROOT/closure" home rec repo base cfg bin seal kind part
  home="$cdir/home"; rec="$home/data/t-closure"; repo="$cdir/repo"; cfg="$cdir/claude-cfg"; bin="$cdir/claude-bin"
  seal="$home/state/t-closure.pre-code-seal.json"
  mkdir -p "$home/state" "$home/config" "$rec" "$cfg" "$bin"
  git init -q -b main "$repo"
  git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
  base=$(git -C "$repo" rev-parse main)
  printf '%s\n' '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra"}],"fallback":[]}]}' \
    > "$home/config/crew-dispatch.json"
  # The fake reviewer keeps what it was given, then writes the review its mode names.
  cat > "$bin/claude" <<SH
#!/usr/bin/env bash
set -eu
prompt="" sid="" model=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -p) prompt=\$2; shift 2 ;;
    --session-id) sid=\$2; shift 2 ;;
    --model) model=\$2; shift 2 ;;
    *) shift ;;
  esac
done
rm -rf "$cdir/seen"
mkdir -p "$cdir/seen" "$cfg/projects/fake"
cp ./* "$cdir/seen/"
echo run >> "$cdir/calls"
printf '%s\n' "\$prompt" > "$cdir/prompt"
"$JQ_BIN" -nc --arg p "\$prompt" '{type:"user",message:{role:"user",content:\$p}}' > "$cfg/projects/fake/\$sid.jsonl"
"$JQ_BIN" -nc --arg m "\$model" '{type:"assistant",message:{role:"assistant",model:\$m,content:[{type:"text",text:"reviewed"}]}}' >> "$cfg/projects/fake/\$sid.jsonl"
{
  printf 'Model: %s\n' "\$model"
  grep -m1 '^Round: ' "$cdir/prompt"
  printf 'Verdict: %s\n' "\$(cat "$cfg/mode")"
  grep -m1 '^Plan-SHA256: ' "$cdir/prompt"
  grep -m1 '^Design-SHA256: ' "$cdir/prompt"
  printf '\nFINDING-MARK: line two is unsafe\n'
} > pre-code-check.md
SH
  chmod +x "$bin/claude"

  cl_round() {  # <round> <mode> [state dir]: sets OUT and RC
    RC=0
    printf '%s\n' "$2" > "$cfg/mode"
    printf '%s  case-plan.json\n' "$(shasum -a 256 "$rec/case-plan.json" | cut -d ' ' -f 1)" > "$rec/case-plan.sha256"
    OUT=$(CLAUDE_CONFIG_DIR="$cfg" FM_HOME="$home" PATH="$bin:$PATH" python3 "$GATE" run-pre-code-check \
      --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-closure --state-dir "${3:-$home/state}" \
      --config-dir "$home/config" --author-models claude-opus-5-5 --round "$1" --json 2>&1) || RC=$?
  }
  cl_fresh() {  # the plan files back to their first text, then a Round 1 FAIL
    plan t-closure first > "$rec/case-plan.json"
    printf '# D\nline one\nline two\n' > "$rec/design.md"
    printf -- '- C1: first\n' > "$rec/contract.md"
    rm -f "$seal" "$rec/pre-code-check.md"
    cl_round 1 FAIL
    [ "$RC" -eq 0 ] || fail "Round 1 must run: $OUT"
    cp "$rec/pre-code-check.md" "$cdir/round1.md"
  }
  cl_refused() {  # <what> [<refusal text>]: Round 2 must refuse and start no reviewer
    local before
    before=$(grep -c . "$cdir/calls")
    cl_round 2 PASS
    [ "$(grep -c . "$cdir/calls")" -eq "$before" ] || fail "no reviewer may start for $1"
    [ "$RC" -ne 0 ] || fail "Round 2 must refuse $1, got: $OUT"
    assert_contains "$OUT" "${2:-Round 1 seal}" "the refusal of $1 must say why"
  }
  cl_full() {  # <label>: Round 2 gets the findings but is not narrowed, because it cannot see what changed
    [ "$RC" -eq 0 ] || fail "Round 2 must run without a Round 1 copy ($1): $OUT"
    for part in 'Mark each Round 1 blocking finding MET or NOT MET' \
      'The plan lines changed since Round 1 are unavailable, so review the whole plan'; do
      assert_contains "$(cat "$cdir/prompt")" "$part" "the Round 2 prompt must ask for a full review ($1)"
    done
    ! grep -q "FAIL only\|closure round\|changed lines only" "$cdir/prompt" || fail "Round 2 must not be narrowed when the changed lines are unavailable ($1)"
    cmp -s "$cdir/seen/prior-findings.md" "$cdir/round1.md" || fail "Round 2 must get the Round 1 review byte for byte ($1)"
    [ ! -e "$cdir/seen/plan-changes.diff" ] || fail "no diff may be staged without a Round 1 copy ($1)"
  }
  cl_rule() {  # <label>: every part of the closure rule
    for part in 'Mark each Round 1 blocking finding MET or NOT MET' \
      'Use Verdict: FAIL only when one is NOT MET or a changed line adds a blocking gap' \
      'Put anything else under Notes with Verdict: PASS WITH NOTES' \
      'The numbered questions above are about the changed lines only in this round'; do
      assert_contains "$(cat "$cdir/prompt")" "$part" "the Round 2 prompt must hold the closure rule ($1)"
    done
    cmp -s "$cdir/seen/prior-findings.md" "$cdir/round1.md" || fail "Round 2 must get the Round 1 review byte for byte ($1)"
  }
  cl_diff() {  # <line>: plan-changes.diff holds exactly this line
    grep -qxF -- "$1" "$cdir/seen/plan-changes.diff" 2>/dev/null \
      || fail "plan-changes.diff must hold '$1' on its own line: $(cat "$cdir/seen/plan-changes.diff" 2>&1)"
  }

  # Round 1: the same files and prompt as before, and only a FAIL seal keeps the reviewed text.
  cl_fresh
  [ "$(cd "$cdir/seen" && echo ./*)" = "./case-plan.json ./case-plan.sha256 ./contract.md ./design.md" ] \
    || fail "Round 1 must get only the plan files, got: $(ls "$cdir/seen")"
  ! grep -q "MET\|prior-findings\|changed lines only" "$cdir/prompt" || fail "Round 1 must not get the closure rule"
  cp "$seal" "$cdir/seal.ok"

  # Round 2 gets the findings, only the changed lines, and the rule; a later Round 2 refuses.
  printf '# D\nline one\nline two, now safe\n' > "$rec/design.md"
  cl_round 2 'PASS WITH NOTES'
  [ "$RC" -eq 0 ] || fail "Round 2 must run on the sealed Round 1 record: $OUT"
  cl_rule "with changed lines"
  assert_contains "$(cat "$cdir/prompt")" "plan-changes.diff holds every plan line changed since Round 1" "the prompt must name the changed lines"
  cl_diff '-line two'
  cl_diff '+line two, now safe'
  ! grep -q '^[-+]line one' "$cdir/seen/plan-changes.diff" || fail "an unedited line must not show as changed"
  "$JQ_BIN" -e '.round_inputs["design.md"] == "# D\nline one\nline two\n"' "$cdir/seal.ok" >/dev/null || fail "a Round 1 FAIL seal must keep the reviewed text"
  "$JQ_BIN" -e 'has("round_inputs") | not' "$seal" >/dev/null || fail "a PASS WITH NOTES seal must not keep the reviewed text"
  cl_refused "a Round 2 that already ran" "ends at Round 2, so the next round is --round 3"

  # Refusals: each starts no reviewer, and the original record then lets Round 2 run.
  cl_fresh
  rm -f "$cdir/seal.ok"; cp "$seal" "$cdir/seal.ok"
  grep -v FINDING-MARK "$cdir/round1.md" > "$rec/pre-code-check.md"
  cl_refused "findings trimmed after Round 1"
  cp "$cdir/round1.md" "$rec/pre-code-check.md"
  for part in '{broken' '[]'; do
    rm -f "$seal"; printf '%s\n' "$part" > "$seal"
    cl_refused "a seal holding $part"
  done
  rm -f "$seal"; ln -s "$cdir/seal.ok" "$seal"; cl_refused "a symlinked seal"
  rm -f "$seal"; ln -s "$cdir/absent" "$seal"; cl_refused "a dangling seal symlink"
  rm -f "$seal"; cp "$cdir/seal.ok" "$seal"; chmod 000 "$seal"; cl_refused "an unreadable seal"
  rm -f "$seal"; cp "$cdir/seal.ok" "$seal"
  cl_round 2 PASS
  [ "$RC" -ne 0 ] && assert_contains "$OUT" "unchanged since Round 1" "an unchanged plan must start no Round 2 reviewer"
  printf '# D\nline one\nline two, answered\n' > "$rec/design.md"
  cl_round 2 PASS
  [ "$RC" -eq 0 ] || fail "the restored Round 1 record must let Round 2 run: $OUT"
  "$JQ_BIN" -e 'has("round_inputs") | not' "$seal" >/dev/null || fail "a PASS seal must not keep the reviewed text"

  # A Round 2 stopped between its two writes leaves a record the seal does not match; a new Round 1 clears it.
  cl_fresh
  printf '\nRound: 2/2\nVerdict: PASS\n' >> "$rec/pre-code-check.md"
  cl_refused "a half-written Round 2"
  for part in '1 FAIL' '2 PASS'; do
    [ "${part% *}" = 1 ] || printf '# D\nline one\nline two, answered\n' > "$rec/design.md"  # a round runs only on a changed plan
    cl_round "${part% *}" "${part#* }"
    [ "$RC" -eq 0 ] || fail "a new Round 1 must clear a half-written Round 2 (round ${part% *}): $OUT"
  done

  # No Round 1 copy of the files: an older seal, a state folder that holds no seal, then an
  # accepted Round 1 whose plan was replaced afterwards.
  cl_fresh
  "$JQ_BIN" 'del(.round_inputs)' "$seal" > "$cdir/seal.old"
  rm -f "$seal"; cp "$cdir/seal.old" "$seal"
  printf '# D\nline one\nline two, answered\n' > "$rec/design.md"  # a round runs only on a changed plan
  cl_round 2 PASS; cl_full "older seal"
  cl_fresh
  mkdir -p "$cdir/staged/state"
  printf '# D\nline one\nline two, answered\n' > "$rec/design.md"
  cl_round 2 PASS "$cdir/staged/state"; cl_full "no seal"
  # A caller that gives each round a new state folder and carries the Round 1 seal into it gets the closure round.
  cl_fresh
  mkdir -p "$cdir/carried/state"; cp "$seal" "$cdir/carried/state/"
  printf '# D\nline one\nline two, now safe\n' > "$rec/design.md"
  cl_round 2 PASS "$cdir/carried/state"
  [ "$RC" -eq 0 ] || fail "Round 2 must run on a Round 1 seal carried into a new state folder: $OUT"
  cl_rule "seal carried into a new state folder"; cl_diff '+line two, now safe'
  for kind in PASS 'PASS WITH NOTES'; do
    cl_fresh; rm -f "$rec/pre-code-check.md" "$seal"; cl_round 1 "$kind"
    cp "$rec/pre-code-check.md" "$cdir/round1.md"
    printf '# D\na different design nobody has read\n' > "$rec/design.md"
    cl_round 2 PASS; cl_full "plan replaced after a Round 1 $kind"
  done

  # Diff file sets: added, removed, several files with no final newline, and nothing changed.
  cl_fresh; rm -f "$rec/contract.md" "$rec/pre-code-check.md" "$seal"; cl_round 1 FAIL
  # A contract change is noted in design.md (a contract change alone does not count as progress; see below).
  printf -- '- C1: added\n' > "$rec/contract.md"; printf 'C1 added.\n' >> "$rec/design.md"; cl_round 2 PASS
  cl_diff '+- C1: added'
  cl_fresh; rm -f "$rec/contract.md"; printf 'C1 removed.\n' >> "$rec/design.md"; cl_round 2 PASS
  cl_diff '-- C1: first'
  cl_fresh
  printf '# D\nline one\nno final newline' > "$rec/design.md"
  printf -- '- C1: second\n' > "$rec/contract.md"
  plan t-closure second > "$rec/case-plan.json"
  cl_round 2 PASS
  cl_diff '+no final newline'
  cl_diff '\ No newline at end of file'
  cl_diff '+- C1: second'
  cl_diff "+$(cat "$rec/case-plan.json")"
  # Nothing changed: no reviewer starts. A contract.md change alone is not counted, with or without kept texts (no record or older
  # seal holds the contract's digest); the refusal says to note it in design.md, which then lets the round run and shows both lines.
  cl_fresh; cl_refused "an unchanged plan" "unchanged since Round 1"
  printf -- '- C1: first, answered\n' > "$rec/contract.md"; cl_refused "a contract.md change alone" "what a contract.md change answers"
  "$JQ_BIN" 'del(.round_inputs)' "$seal" > "$cdir/seal.notexts"; rm -f "$seal"; cp "$cdir/seal.notexts" "$seal"
  cl_refused "a contract.md change alone on a seal that kept no texts" "what a contract.md change answers"
  printf '# D\nline one\nline two\nC1 is answered in contract.md.\n' > "$rec/design.md"; cl_round 2 PASS
  [ "$RC" -eq 0 ] || fail "a design note on a contract change must let Round 2 run: $OUT"
  cl_full "seal without texts after a noted contract change"
  # A byte that is not UTF-8 must not stop either round, and the diff must carry it unchanged.
  cl_fresh; rm -f "$rec/pre-code-check.md" "$seal"; printf '# D\ncaf\351 one\n' > "$rec/design.md"; cl_round 1 FAIL
  [ "$RC" -eq 0 ] || fail "Round 1 must run on a plan file that is not UTF-8: $OUT"
  printf '# D\ncaf\351 two\n' > "$rec/design.md"; cl_round 2 PASS
  [ "$RC" -eq 0 ] || fail "Round 2 must run on a plan file that is not UTF-8: $OUT"
  for part in $'-caf\351 one' $'+caf\351 two'; do
    LC_ALL=C grep -qxF -- "$part" "$cdir/seen/plan-changes.diff" || fail "plan-changes.diff must hold the changed line byte for byte: $part"
  done
  python3 - "$GATE" "$cdir" <<'PY' || fail "eval-plan.json must show as added and as removed"
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(sys.argv[1]).parent))
sys.dont_write_bytecode = True
import fm_review_staging
text = '{"e": 1}\n'
for before, after, want in (({}, text, "+" + text), ({"eval-plan.json": text}, None, "-" + text)):
    d = pathlib.Path(tempfile.mkdtemp(dir=sys.argv[2]))
    if after is not None:
        (d / "eval-plan.json").write_text(after)
    fm_review_staging.stage_closure_round(d, b"findings\n", before)
    assert want in (d / "plan-changes.diff").read_text(), want
PY
  pass "pre-code Round 2 gets the Round 1 findings, the changed lines, and the closure rule, and refuses a record its seal does not match"
}

test_transcript_must_hold_the_prompt() {
  local cdir="$TMP_ROOT/transcripts" home rec repo bin kind model
  home="$cdir/home"; rec="$home/data/t-read"; repo="$cdir/repo"; bin="$cdir/bin"
  mkdir -p "$home/state" "$home/config" "$rec" "$bin"
  git init -q -b main "$repo"
  git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
  printf '%s\n' '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"dsh","model":"deepseek/deepseek-v4-flash"},{"harness":"agy","model":"gemini-4-neon-xhigh"}],"fallback":[]}]}' \
    > "$home/config/crew-dispatch.json"
  plan t-read only > "$rec/case-plan.json"
  printf '%s  case-plan.json\n' "$(shasum -a 256 "$rec/case-plan.json" | cut -d ' ' -f 1)" > "$rec/case-plan.sha256"
  printf '# D\n' > "$rec/design.md"
  # Each fake writes the record types its real command line writes, with the prompt it was sent or the text in $cdir/recorded.
  # (A file, because the tool gives its reviewer a cleaned environment.)
  cat > "$bin/review" <<SH
#!/usr/bin/env bash
set -eu
{ printf 'Model: %s\n' "\$2"; printf '%s\n' "\$1" | grep -m1 '^Round: '; printf 'Verdict: %s\n' "\$(cat "$cdir/verdict")"
  printf '%s\n' "\$1" | grep -E '^(Plan|Design)-SHA256: ' | sort -u -r; } > pre-code-check.md
SH
  cat > "$bin/dsh" <<SH
#!/usr/bin/env bash
set -eu
sent=\$5; [ ! -e "$cdir/recorded" ] || sent=\$(cat "$cdir/recorded")
root=\$("$JQ_BIN" -r '.[] | select(.id == "session-persistence-jsonl").config.root' "\$4")
mkdir -p "\$root/work/session-1"
"$JQ_BIN" -nc --arg p "\$sent" '{type:"user/message",data:{role:"user",source:{kind:"user"},content:[{type:"text",text:\$p}]}},
  {type:"assistant/message",data:{message:{role:"assistant",source:{provider:"deepseek-official",model:"deepseek-v4-flash"}}}}' > "\$root/work/session-1/session.v4.jsonl"
review "\$5" deepseek/deepseek-v4-flash
SH
  cat > "$bin/agy" <<SH
#!/usr/bin/env bash
set -eu
sent=\$2; [ ! -e "$cdir/recorded" ] || sent=\$(cat "$cdir/recorded")
logs="\$AGY_APP_DATA_DIR/brain/conv-1/.system_generated/logs"; mkdir -p "\$logs"
"$JQ_BIN" -nc --arg p "\$sent" '{step_index:0,type:"USER_INPUT",source:"USER_EXPLICIT",content:\$p},
  {step_index:1,type:"PLANNER_RESPONSE",source:"MODEL",model:"gemini-4-neon-xhigh",content:"reviewed"}' > "\$logs/transcript.jsonl"
review "\$2" gemini-4-neon-xhigh
echo '{"conversation_id":"conv-1"}'
SH
  chmod +x "$bin"/*
  tr_round() {  # <model> <round> <verdict>: sets OUT and RC
    RC=0; printf '%s' "$3" > "$cdir/verdict"
    OUT=$(AGY_APP_DATA_DIR="$cdir/agy" PATH="$bin:$PATH" python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" \
      --base main --task-id t-read --state-dir "$home/state" --config-dir "$home/config" --author-models claude-opus-5-5 --model "$1" --round "$2" --json 2>&1) || RC=$?
  }
  tr_run() {  # <model>: a first Round 1 that passes
    rm -f "$home/state/t-read.pre-code-seal.json" "$rec/pre-code-check.md"
    tr_round "$1" 1 PASS
  }
  for model in deepseek/deepseek-v4-flash gemini-4-neon-xhigh; do
    tr_run "$model"
    [ "$RC" -eq 0 ] || fail "a $model review whose transcript holds its prompt must be recorded: $OUT"
    # shellcheck disable=SC2016 # $m is jq's own variable.
    "$JQ_BIN" -e --arg m "$model" '.pre_code_verdict == "PASS" and .authenticated_served_models == [$m]' "$home/state/t-read.pre-code-seal.json" >/dev/null \
      || fail "the seal must name the model that served the $model review"
    for kind in "" "Pre-code review for task_id: t-read with no digests"; do
      printf '%s' "$kind" > "$cdir/recorded"; tr_run "$model"; rm "$cdir/recorded"
      [ "$RC" -ne 0 ] && [ ! -e "$home/state/t-read.pre-code-seal.json" ] || fail "a $model transcript without the prompt that was sent must be refused, got: $OUT"
      assert_contains "$OUT" "missing prompt-digest binding" "the $model refusal must name the missing prompt"
    done
    tr_run "$model"
    [ "$RC" -eq 0 ] || fail "a refused $model review must be recorded when it is run again: $OUT"
    # The same in Round 2: the failed Round 1 stays as it was, so Round 2 can be run again.
    rm -f "$home/state/t-read.pre-code-seal.json" "$rec/pre-code-check.md"
    tr_round "$model" 1 FAIL
    rm -f "$cdir/seal.r1"; cp "$home/state/t-read.pre-code-seal.json" "$cdir/seal.r1"; cp "$rec/pre-code-check.md" "$cdir/check.r1"
    printf 'Answer for %s: the Round 1 finding is answered.\n' "$model" >> "$rec/design.md"  # a round runs only on a changed plan
    : > "$cdir/recorded"; tr_round "$model" 2 PASS; rm "$cdir/recorded"
    [ "$RC" -ne 0 ] || fail "a $model Round 2 without the prompt that was sent must be refused, got: $OUT"
    assert_contains "$OUT" "missing prompt-digest binding" "the $model Round 2 refusal must name the missing prompt"
    cmp -s "$home/state/t-read.pre-code-seal.json" "$cdir/seal.r1" || fail "a refused $model Round 2 must leave the Round 1 seal as it was"
    cmp -s "$rec/pre-code-check.md" "$cdir/check.r1" || fail "a refused $model Round 2 must leave the Round 1 record as it was"
    tr_round "$model" 2 PASS
    [ "$RC" -eq 0 ] || fail "a refused $model Round 2 must be recorded when it is run again: $OUT"
  done
  pass "a DeepSeek or Gemini pre-code review is recorded only when its transcript holds the prompt it was sent"
}

test_round2_is_a_closure_round
test_transcript_must_hold_the_prompt
