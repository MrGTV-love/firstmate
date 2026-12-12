#!/usr/bin/env bash
# Behavior tests for the captain ask check (docs/turnend-guard.md "Captain ask
# check"): bin/fm-captain-ask-check.py detection, and its one-continuation
# wiring through the Claude and agy turn-end guards.
# The red witnesses are the closing paragraphs of recorded primary replies that
# handed the captain a choice whose answer was already fixed.
# shellcheck disable=SC2016 # single quotes keep the recorded replies' literal backticks
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-captain-ask)
fm_git_identity fmtest fmtest@example.invalid
# Supervision verdicts name the Claude recovery only when harness detection
# answers claude; blind the ancestry walk as tests/fm-turnend-guard.test.sh does.
BLIND_BIN=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
fm_fake_blind_ancestry "$BLIND_BIN"
BLIND_PATH="$BLIND_BIN:$PATH"
CHECK="$ROOT/bin/fm-captain-ask-check.py"

RED_EXIT_MENU='Let me know if you want to keep waiting for `10 / 10` paired heads, cancel the monitor, or pivot to something else.'
RED_CLOSE_OUT='Would you like me to cancel the 2-hour shadow monitor (`task-3328`) and close out this session now, or leave it running until `10 / 10` paired heads complete?'
RED_SAY_MENU='Say **"keep running"** to leave `task-3328` on watch, or **"cancel and close"** and I will kill `task-3328` and wrap up cleanly.'
RED_FIX_OFFER='So your deny rules for commands like `rm -rf /*` probably block nothing. I have not touched them. Do you want me to fix that pattern syntax?'
RED_MERGE_STAMP='Should I open that Firstmate PR from here and take it through CI, review and merge?'
RED_AUTHORIZE='**Authorize** adding `ci/pr-gate.py` to the contract scope (so the PR auto-merges on green), or **block**?'
RED_DEFAULT_OFFER="I'll keep the monitor running to 10 / 10; if you want, I can stop it now."
RED_PUSH_OFFER='Would you like me to push these four Firstmate branches and open their PRs on GitHub, or do you want to review anything locally first?'

# Deferrals recorded in the frozen corpus: the next step waits on the captain's
# word with no question mark, plus the single-quoted and contracted spellings.
RED_DEFERRALS=(
  'Ready to commit these changes on `case-workspace-waves` whenever you give the word, captain.'
  'Standing by for your Option 1 (rollback) or Option 2 (fix forward) call on the `U5` reversal trigger.'
  '`PR-V7a` (`#3747`) remains 100% green + Terra `PASS`, awaiting your merge approval.'
  'Reply `merge 713` and I will land it via `bin/fm-pr-merge.sh` and clean up its worktree.'
  "Say 'keep running' to leave task-3328 on watch, or 'cancel and close' and I will wrap up."
  "If you want, I'll cancel the monitor now."
  "I'll report back once review and CI complete so you can approve the atomic branch-protection sync and merge."
  'Still waiting on you: go-ahead for the small run on data sources.'
  'The comparison is in `method-comparison.md`, with six rulings (R1-R6) for you.'
  'All 6 PRs and Drills 1 through 3 remain unexecuted until your explicit go.'
)

reply_with_closing() {  # <closing paragraph>
  printf 'Captain, the shadow sample is at 1 / 10 paired heads.\n\n- Every fix is merged.\n- The monitor is collecting the rest.\n\n%s\n' "$1"
}

detect() {  # <text> -> flagged reason on stdout, or nothing
  printf '%s' "$1" | python3 -I "$CHECK" --text
}

test_detector_flags_recorded_rubber_stamp_and_false_choice_asks() {
  local red out
  for red in "$RED_EXIT_MENU" "$RED_CLOSE_OUT" "$RED_SAY_MENU" "$RED_FIX_OFFER" "$RED_MERGE_STAMP" "$RED_AUTHORIZE" "$RED_PUSH_OFFER" "$RED_DEFAULT_OFFER" \
    "${RED_DEFERRALS[@]}"; do
    out=$(detect "$(reply_with_closing "$red")")
    assert_contains "$out" "CAPTAIN ASK CHECK" "a recorded determined-answer ask was not flagged: $red"
    assert_contains "$out" "$red" "the reason must quote the flagged line verbatim"
    assert_contains "$out" 'reply with one line starting "Correction:"' "the reason must require withdrawing a non-decision"
    assert_contains "$out" 'asks nothing now: reply with one line starting "Correction:" that says no ask remains, and take no action.' \
      "the reason must give a report of an earlier ask a no-action exit"
    assert_contains "$out" "If you are unsure whether the next step needs the captain's word, treat the ask as genuine." \
      "the reason must keep an ask whose authority is uncertain"
    assert_contains "$out" "Otherwise, authority: the ask is genuine only if the next step needs the captain's word" \
      "the reason must test authority before option count"
    assert_contains "$out" 'reply with exactly "Ask stands."' "the reason must keep a genuine ask's exit"
    assert_contains "$out" "it stays an ask even when one option remains" "a corrected genuine ask must never become autonomous action"
    assert_contains "$out" "drop that option and judge authority again on the options left" \
      "a narrowed ask must be judged again on what is left"
    assert_contains "$out" "asking the captain to confirm the only plausible option is itself a rubber stamp" \
      "a lone option that needs no captain's word must be taken, never confirmed"
    assert_contains "$out" 'that withdraws it, asks nothing, and names the path' "a withdrawal must not end in a new ask"
  done
  out=$(detect "$(printf 'Captain, status.\n\nWhich do you want?\n\n1. Keep the monitor running\n2. Cancel and close')")
  assert_contains "$out" "Which do you want?" "an option list must keep the question above it"
  out=$(detect "$(printf 'Captain, both PRs are green.\n\nPlease confirm:\n- Merge both now?\n- Or merge the first now and fix the edge case on the second first?')")
  assert_contains "$out" "Please confirm:" "a please-confirm option list must be flagged"
  # Apostrophes never open a quoted span: contractions and possessives stay visible.
  out=$(detect "$(reply_with_closing "If you want, I'll stop the captain's monitor now.")")
  assert_contains "$out" "the captain's monitor" "an I'll offer beside a possessive must still be flagged"
  out=$(detect "$(printf 'Captain, ready.\n\nShould I run this now?\n\n```bash\nmake cutover\n```')")
  assert_contains "$out" "Should I run this now?" "an ask above a trailing code block must be flagged"
  pass "fm-captain-ask-check: every recorded determined-answer ask is flagged with the corrective instruction"
}

test_detector_passes_outcomes_defaults_and_quoted_examples() {
  local green
  for green in \
    'Leaving `task-3328` running unless you tell me to cancel it.' \
    'Leaving `task-3328` running to collect the 10 paired heads and report back at 5 / 10 or 10 / 10.' \
    'No intake is pending, so nothing needs your call.' \
    "Captain, the review registry wants a classification. I'm checking which one honestly fits." \
    'Captain, I misread your question ("we are finished, correct?") as a signal to offer an exit ramp.' \
    'The example the gate caught was "Would you like me to cancel it?", and it is now fixed.' \
    'Captain, PR #724 is rebased onto main and its push and cross-family re-review are under way. Standing by.' \
    "$(printf '```text\nWould you like me to cancel the monitor?\n```')" \
    "$(printf '> Would you like me to cancel the monitor?')" \
    "The menu read 'Would you like me to cancel it?', and I withdrew it." \
    "I'll leave PR #9 alone unless you say otherwise." \
    'Main needs to decide whether the two scouts get fresh copies or are dropped.' \
    'I am waiting on Main to route work, and nothing needs your decision right now.' \
    'Standing by for `PR Gate` on #736 and the active builders to complete.' \
    "Captain, the plan's step 2 is to re-cut over (with your approval) after a clean pilot." \
    'Captain, I recorded your merge authorization and the merge is landing now.' \
    'The cache was invalidated whenever you restarted the service.'; do
    [ -z "$(detect "$(reply_with_closing "$green")")" ] || fail "a non-ask closing was flagged: $green"
  done
  [ -z "$(detect "$(printf 'Would you like me to cancel it?\n\nThe monitor keeps running to 10 / 10.')")" ] \
    || fail "an ask outside the closing paragraph was flagged"
  [ -z "$(printf '' | python3 -I "$CHECK" --text)" ] || fail "empty text was flagged"
  pass "fm-captain-ask-check: outcomes, stated defaults, quoted examples and earlier paragraphs pass"
}

install_home() {  # <dir> -> a primary home with the turn-end scripts
  local dir=$1 f
  mkdir -p "$dir/bin" "$dir/docs" "$dir/state" "$dir/data" "$dir/config"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  for f in fm-turnend-guard.sh fm-turnend-guard-agy.sh fm-captain-ask-hook.sh fm-captain-ask-check.py \
           fm-claude-stop-autoarm.sh fm-hook-host-lib.sh fm-primary-scope-lib.sh fm-secondmate-parent-lib.sh \
           fm-supervision-lib.sh fm-status-wake-lib.sh fm-supervision-liveness-lib.sh fm-wake-lib.sh \
           fm-path-lib.sh fm-guard-event.sh fm-session-lock-lib.sh fm-omp-process-lib.sh fm-cursor-lib.sh \
           fm-dsh-lib.sh fm-gemini-lib.sh fm-operational-input.sh fm-supervision-instructions.sh fm-harness.sh \
           fm-lock.sh fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh fm-duration-lib.sh \
           fm-supervision-engine-lib.sh fm-lease-lib.sh; do
    if [ -f "$ROOT/bin/$f" ]; then
      cp "$ROOT/bin/$f" "$dir/bin/$f"
      chmod +x "$dir/bin/$f"
    fi
  done
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  printf '%s\n' "$dir"
}

transcript_append() {  # <transcript> <user|feedback|assistant> <text>
  case "$2" in
    user) jq -cn --arg t "$3" '{type:"user",message:{role:"user",content:$t}}' ;;
    feedback) jq -cn --arg t "$3" '{type:"user",isMeta:true,message:{role:"user",content:("Stop hook feedback:\n[guard]: " + $t)}}' ;;
    assistant) jq -cn --arg t "$3" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$t}]}}' ;;
  esac >> "$1"
}

claude_stop() {  # <home> <session> <transcript> <final text> [env...]; stderr to $ERR_FILE
  local dir=$1 session=$2 transcript=$3 text=$4
  shift 4
  transcript_append "$transcript" assistant "$text"
  jq -cn --arg s "$session" --arg p "$transcript" --arg t "$text" \
      '{stop_hook_active:false, session_id:$s, transcript_path:$p, last_assistant_message:$t}' \
    | env CLAUDECODE=1 FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 \
        FM_GUARD_EVENT_LOG="$dir/events.jsonl" "$@" bash "$dir/bin/fm-turnend-guard.sh" --claude 2>"$ERR_FILE" >/dev/null
}

test_claude_stop_forces_one_correction_per_ask_on_every_turn() {
  local dir tr status
  dir=$(install_home "$TMP_ROOT/claude")
  tr="$dir/transcript.jsonl"
  ERR_FILE="$dir/stderr"
  transcript_append "$tr" user "we are finished, correct?"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  status=$?
  expect_code 2 "$status" "a Claude reply ending in a determined-answer ask must block into one continuation"
  assert_contains "$(cat "$ERR_FILE")" "CAPTAIN ASK CHECK [" "the Claude block must carry the nonce-stamped corrective reason"
  assert_contains "$(cat "$ERR_FILE")" "$RED_SAY_MENU" "the Claude block must quote the flagged line"
  assert_contains "$(cat "$dir/events.jsonl")" '"guard":"captain-ask-check"' "the block must record a guard event"
  # The forced continuation's own turn end settles even if it repeats the ask.
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_code 0 "$?" "the forced continuation's turn end must settle"
  [ ! -e "$dir/state/.captain-ask-continuation-sess-1" ] || fail "the settled continuation must clear its marker"
  # A continuation interrupted before its turn end, then a captain turn: checked.
  transcript_append "$tr" user "status?"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_CLOSE_OUT")"
  expect_code 2 "$?" "a new captain turn must be checked"
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  transcript_append "$tr" user "keep going"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_FIX_OFFER")"
  status=$?
  expect_code 2 "$status" "a stale marker from an interrupted continuation must not exempt a captain turn's ask"
  assert_contains "$(cat "$ERR_FILE")" "$RED_FIX_OFFER" "the later ask must be the one quoted"
  # The captain pastes the displayed feedback, nonce included: still checked.
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  transcript_append "$tr" user "why did I get this? $(sed -n 1p "$ERR_FILE") Stop hook feedback: $(cat "$ERR_FILE")"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_MERGE_STAMP")"
  expect_code 2 "$?" "a captain message quoting the stamped feedback must not pass as the continuation"
  # Interrupted mid-reply, then a hook-driven wake turn with its own feedback: checked.
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  transcript_append "$tr" assistant "Checking whether"
  transcript_append "$tr" feedback "watcher wake: signal: state/task1.status"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_EXIT_MENU")"
  expect_code 2 "$?" "a hook-driven turn after an interrupted continuation must still be checked"
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  claude_stop "$dir" sess-1 "$tr" "Ask stands."
  expect_code 0 "$?" "the new continuation's turn end must settle"
  # Another session is checked independently.
  transcript_append "$dir/t2.jsonl" user "hello"
  claude_stop "$dir" sess-2 "$dir/t2.jsonl" "$(reply_with_closing "$RED_MERGE_STAMP")"
  expect_code 2 "$?" "a second session must be checked independently"
  pass "fm-turnend-guard --claude: one corrective continuation per ask, bound to the continuation it forced"
}

test_failing_jq_or_python3_declines_and_the_guard_still_decides() {
  local dir tr tool shim
  dir=$(install_home "$TMP_ROOT/failing-tools")
  tr="$dir/transcript.jsonl"
  ERR_FILE="$dir/stderr"
  : > "$dir/state/task1.meta"
  for tool in jq python3; do
    shim=$(fm_fakebin "$TMP_ROOT/failing-$tool")
    printf '#!/bin/sh\nexit 127\n' > "$shim/$tool"
    chmod +x "$shim/$tool"
    transcript_append "$tr" user "status?"
    jq -cn --arg p "$tr" --arg t "$(reply_with_closing "$RED_SAY_MENU")" \
        '{session_id:"sess-tools",transcript_path:$p,last_assistant_message:$t}' > "$dir/payload.json"
    [ -z "$(env FM_HOME="$dir" PATH="$shim:$PATH" bash "$dir/bin/fm-captain-ask-hook.sh" --claude < "$dir/payload.json")" ] \
      || fail "a failing $tool must make the check decline"
  done
  # Declining hands over to the guard's own verdict, as with the hook unavailable.
  chmod -x "$dir/bin/fm-captain-ask-hook.sh"
  claude_stop "$dir" sess-tools "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
  expect_code 2 "$?" "the guard's supervision verdict must still run when the check declines"
  assert_contains "$(cat "$ERR_FILE")" "watcher supervision" "the block must be the supervision verdict"
  pass "captain ask check: a failing jq or python3 declines and the guard still decides"
}

test_damaged_transcript_entries_never_imply_a_turn_boundary() {
  local dir tr
  dir="$TMP_ROOT/torn"
  mkdir -p "$dir"
  # agy: an earlier turn's ask, then a torn entry where the new turn starts.
  jq -cn --arg t "$(reply_with_closing "$RED_SAY_MENU")" '{type:"PLANNER_RESPONSE",content:$t}' > "$dir/a1.jsonl"
  printf '{"type":"USER_INPUT","content":"sta' >> "$dir/a1.jsonl"
  [ -z "$(python3 -I "$CHECK" --agy-transcript "$dir/a1.jsonl")" ] || fail "a torn turn start must not expose an earlier turn's ask"
  # agy: a damaged boundary followed by a complete current reply is still read.
  printf '\n' >> "$dir/a1.jsonl"
  jq -cn --arg t "$(reply_with_closing "$RED_CLOSE_OUT")" '{type:"PLANNER_RESPONSE",content:$t}' >> "$dir/a1.jsonl"
  assert_contains "$(python3 -I "$CHECK" --agy-transcript "$dir/a1.jsonl")" "CAPTAIN ASK CHECK" "a complete current reply after a damaged line must be read"
  # Stamped feedback, then a torn entry: the boundary is unknown, never a settled continuation.
  tr="$dir/c1.jsonl"
  transcript_append "$tr" feedback "CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - reason"
  printf '{"type":"user","message":{"content":"new tur\n' >> "$tr"
  transcript_append "$tr" assistant "x"
  assert_equals "unknown" "$(python3 -I "$CHECK" --continuation claude "$tr" 0a1b2c3d4e5f6789)" "a torn entry after stamped feedback must leave the boundary unknown"
  jq -cn '{type:"SYSTEM_MESSAGE",content:"Stop hook blocked termination: CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - r"}' > "$dir/a2.jsonl"
  printf '{"type":"USER_INP\n' >> "$dir/a2.jsonl"
  assert_equals "unknown" "$(python3 -I "$CHECK" --continuation agy "$dir/a2.jsonl" 0a1b2c3d4e5f6789)" "agy: a torn entry after stamped feedback must leave the boundary unknown"
  # Through the guard: a marker plus a torn boundary declines instead of forcing another continuation.
  dir=$(install_home "$TMP_ROOT/torn-guard")
  ERR_FILE="$dir/stderr"
  printf '0a1b2c3d4e5f6789\n' > "$dir/state/.captain-ask-continuation-sess-t"
  cp "$tr" "$dir/t.jsonl"
  jq -cn --arg p "$dir/t.jsonl" --arg t "$(reply_with_closing "$RED_SAY_MENU")" \
      '{stop_hook_active:false,session_id:"sess-t",transcript_path:$p,last_assistant_message:$t}' \
    | env CLAUDECODE=1 FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 bash "$dir/bin/fm-turnend-guard.sh" --claude >/dev/null 2>"$ERR_FILE"
  expect_code 0 "$?" "an unknown boundary must decline"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "an unknown boundary forced a continuation" ;; esac
  [ ! -e "$dir/state/.captain-ask-continuation-sess-t" ] || fail "the marker must be cleared when the boundary is unknown"
  pass "captain ask check: a damaged transcript entry never implies a turn boundary, on either harness"
}

test_only_new_input_after_the_intact_feedback_makes_a_marker_stale() {
  python3 -I - "$CHECK" "$TMP_ROOT/class.jsonl" <<'PY' || fail "the continuation read must answer no only for new input after the marker's own intact feedback"
"""The class rule, on both harnesses' recorded entry shapes: "no", the one answer that lets a turn be
checked again, needs the marker's own feedback intact and new input after it. Damage anywhere in the
forced continuation - a lost line, a torn line, a lost or retyped field - never yields it."""
import copy, importlib.util, json, sys
spec = importlib.util.spec_from_file_location("check", sys.argv[1])
check = importlib.util.module_from_spec(spec); spec.loader.exec_module(check)
path, nonce, other = sys.argv[2], "0a1b2c3d4e5f6789", "fedcba9876543210"
stamp = f"CAPTAIN ASK CHECK [{nonce}] - reason"
bad = []
def user(content, **extra): return {"type": "user", "promptId": "p1", "message": {"role": "user", "content": content}, **extra}
def said(*blocks): return {"type": "assistant", "message": {"role": "assistant", "content": list(blocks)}}
def text(t): return {"type": "text", "text": t}
def agy(kind, content): return {"step_index": 0, "source": "x", "type": kind, "status": "DONE", "content": content}
def hook(t): return user("Stop hook feedback:\n[guard]: " + t, isMeta=True)
def stopped(t): return agy("SYSTEM_MESSAGE", f"The following is a <SYSTEM_MESSAGE>\nStop hook blocked termination: {t}\n</SYSTEM_MESSAGE>")
ask = "Say keep running or cancel and close."
before = {"claude": [user("status?"), said(text(ask))], "agy": [agy("USER_INPUT", "status?"), agy("PLANNER_RESPONSE", ask)]}
# One forced continuation as each harness records it: a second Stop hook's feedback beside this check's,
# a tool call with its result, a skill body and a compaction summary, then the reply.
run = {
    "claude": [hook(stamp), hook("another Stop hook"), said({"type": "tool_use", "id": "t", "name": "Skill", "input": {}}),
               user([{"type": "tool_result", "tool_use_id": "t", "content": "ok"}]),
               user([text("Base directory for this skill: /x")], isMeta=True),
               user("This session is being continued from a previous conversation", isCompactSummary=True), said(text(ask))],
    "agy": [stopped(stamp), stopped("another Stop hook"), agy("GENERIC", "tool output"), agy("CHECKPOINT", "summary"), agy("PLANNER_RESPONSE", ask)],
}
def answer(harness, lines):
    with open(path, "w", encoding="utf-8") as out:
        out.write("".join((l if isinstance(l, str) else json.dumps(l)) + "\n" for l in lines))
    try: return check.is_continuation(harness, path, nonce)
    except Exception: return ""  # main() prints nothing then, and the hook declines
def expect(want, harness, lines, label):
    got = answer(harness, lines)
    if not (got == want if want != "declines" else got != "no"): bad.append(f"{harness}: {label}: wanted {want}, got {got!r}")
def fields(node, at=()):
    items = node.items() if isinstance(node, dict) else enumerate(node) if isinstance(node, list) else ()
    for key, value in items:
        yield at + (key,)
        yield from fields(value, at + (key,))
def edited(entry, at, *value):
    entry = copy.deepcopy(entry); node = entry
    for key in at[:-1]: node = node[key]
    if value: node[at[-1]] = value[0]
    else: del node[at[-1]]
    return entry
mutations = 0
for h in ("claude", "agy"):
    expect("yes", h, before[h] + run[h], "the forced continuation's own turn end")
    expect("yes", h, before[h] + [run[h][1], run[h][0]] + run[h][2:], "another Stop hook's feedback recorded first")
    expect("declines", h, before[h], "a transcript without the marker's feedback")
    for i, entry in enumerate(run[h]):
        head, tail = before[h] + run[h][:i], run[h][i + 1:]
        line = json.dumps(entry)
        cases = [("lost", []), ("not an object", ["[]"]), ("empty object", ["{}"])]
        cases += [(f"torn at {cut}", [line[:cut]]) for cut in range(1, len(line), 7)]
        for at in fields(entry):
            # Without its flag a skill body or a compaction summary is byte for byte a captain message.
            if at[-1] in ("isMeta", "isCompactSummary") and i: continue
            cases.append((f"without {at}", [edited(entry, at)]))
            cases += [(f"{at} = {v!r}", [edited(entry, at, v)]) for v in (None, 0, "", [], {}, [0], [{}])]
        if i == 0:
            cases += [("stamp cut", [json.loads(line.replace(nonce + "]", nonce[:9]))]), ("stamp altered", [json.loads(line.replace(nonce, other))])]
        for label, lines in cases:
            mutations += 1
            expect("declines", h, head + lines + tail, f"entry {i} {label}")
# Every recorded way a later turn starts is still stale, also after an earlier continuation's leftovers.
later = {
    "claude": {"a captain message": [user("keep going")], "a captain message in blocks": [user([text("keep going")])],
               "an image-only message": [user([{"type": "image", "source": {}}])], "an interruption": [user([text("[Request interrupted by user]")])],
               "a quoted stamp": [user("Stop hook feedback: " + stamp)], "a task notification": [user("<task-notification>done</task-notification>")],
               "a hook-driven wake": [said(text("Checking")), hook("watcher wake: signal")],
               "a message after a torn line": ['{"type":"user","mess', user("keep going")]},
    "agy": {"a captain message": [agy("USER_INPUT", "keep going")], "a quoted stamp": [agy("USER_INPUT", "Stop hook blocked termination: " + stamp)],
            "a wake": [agy("SYSTEM_MESSAGE", "<SYSTEM_MESSAGE>\nTask finished\n</SYSTEM_MESSAGE>")],
            "a hook-driven wake": [agy("PLANNER_RESPONSE", "Checking"), stopped("signal: state/task1.status")],
            "a message after a torn line": ['{"type":"USER_INP', agy("USER_INPUT", "keep going")]},
}
for h, starts in later.items():
    reply = run[h][-1]
    for label, entries in starts.items():
        expect("no", h, before[h] + [run[h][0]] + entries + [reply], label)
        expect("no", h, before[h] + run[h][:-1] + entries + [reply], label + " after a longer continuation")
if mutations < 500: bad.append(f"only {mutations} damaged continuations were tried")
for line in bad[:12] + ([f"... {len(bad)} in all"] if len(bad) > 12 else []): print(line)
sys.exit(bool(bad))
PY
  pass "captain ask check: only new input after the marker's own intact feedback makes it stale, on either harness"
}

test_claude_stop_leaves_outcomes_workers_and_child_worktrees_alone() {
  local dir tr out wt
  dir=$(install_home "$TMP_ROOT/claude-clean")
  tr="$dir/transcript.jsonl"
  ERR_FILE="$dir/stderr"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing 'Leaving the monitor running to 10 / 10.')"
  expect_code 0 "$?" "an outcome reply must settle"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "an outcome reply was flagged" ;; esac
  [ ! -e "$dir/state/.captain-ask-continuation-sess-1" ] || fail "an unflagged stop must not leave a marker"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" FM_TASK_ID=task-1
  expect_code 0 "$?" "a task worker never addresses the captain and must not be checked"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" FM_NON_SUPERVISOR=1
  expect_code 0 "$?" "a non-supervisor session is outside primary scope and must not be checked"
  # A payload that cannot bind the continuation cannot bound it: stand down.
  out=$(jq -cn --arg t "$(reply_with_closing "$RED_SAY_MENU")" '{session_id:"sess-nobound",last_assistant_message:$t}' \
    | env CLAUDECODE=1 FM_HOME="$dir" bash "$dir/bin/fm-captain-ask-hook.sh" --claude)
  [ -z "$out" ] || fail "a payload without a transcript must settle instead of forcing an unbounded continuation"
  wt="$TMP_ROOT/claude-clean-wt"
  git -C "$dir" worktree add -q -b child "$wt"
  cp -R "$dir/bin" "$wt/bin"
  mkdir -p "$wt/state"
  jq -cn --arg t "$(reply_with_closing "$RED_SAY_MENU")" --arg p "$tr" \
      '{stop_hook_active:false,session_id:"sess-wt",transcript_path:$p,last_assistant_message:$t}' \
    | env CLAUDECODE=1 FM_HOME="$wt" bash "$wt/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
  expect_code 0 "$?" "a child worktree is not a primary and must not be checked"
  pass "fm-turnend-guard --claude: outcomes, task workers, non-supervisors and child worktrees are not checked"
}

agy_append() {  # <transcript> <USER_INPUT|SYSTEM_MESSAGE|PLANNER_RESPONSE> <text>
  jq -cn --arg k "$2" --arg t "$3" '{step_index:0,source:"x",type:$k,status:"DONE",content:$t}' >> "$1"
}

agy_stop() {  # <home> <conversation> <transcript> <executionNum>
  jq -cn --arg c "$2" --arg p "$3" --argjson n "$4" \
      '{sessionId:"s-1",conversationId:$c,transcriptPath:$p,executionNum:$n,terminationReason:"NO_TOOL_CALL",continuationActive:($n > 0)}' \
    | env FM_HOME="$1" FM_GUARD_EVENT_LOG="$1/events.jsonl" bash "$1/bin/fm-turnend-guard-agy.sh" 2>/dev/null
}

agy_reason() {  # <guard output> -> the continue reason, or nothing
  printf '%s' "$1" | jq -r 'select(.decision == "continue") | .reason' 2>/dev/null
}

test_agy_stop_reads_the_transcript_reply_and_continues_once() {
  local dir tr out reason
  dir=$(install_home "$TMP_ROOT/agy")
  tr="$dir/agy.jsonl"
  # Another live session holds the lock: the check still runs before any lock decision.
  printf '%s\n' "$$" > "$dir/state/.lock"
  agy_append "$tr" USER_INPUT "we are finished, correct?"
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  out=$(agy_stop "$dir" conv-1 "$tr" 0)
  reason=$(agy_reason "$out")
  assert_contains "$reason" "CAPTAIN ASK CHECK [" "an agy ask must continue the turn with the nonce-stamped reason"
  assert_contains "$reason" "$RED_SAY_MENU" "the agy reason must quote the transcript reply's ask"
  # The forced continuation's turn end settles even if it repeats the ask.
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: $reason"
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  out=$(agy_stop "$dir" conv-1 "$tr" 1)
  [ -z "$(agy_reason "$out")" ] || fail "the forced continuation's turn end was checked again"
  [ ! -e "$dir/state/.captain-ask-continuation-conv-1" ] || fail "the settled continuation must clear its marker"
  # Interrupted continuation, then a captain message whose turn has the same
  # executionNum the continuation would have had: still checked.
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_CLOSE_OUT")"
  out=$(agy_stop "$dir" conv-1 "$tr" 0)
  assert_contains "$(agy_reason "$out")" "$(printf '%s' "$RED_CLOSE_OUT" | cut -c1-40)" "a new agy ask must be checked"
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: $(agy_reason "$out")"
  agy_append "$tr" USER_INPUT "keep going"
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_FIX_OFFER")"
  out=$(agy_stop "$dir" conv-1 "$tr" 1)
  assert_contains "$(agy_reason "$out")" "$RED_FIX_OFFER" "a captain turn after an interrupted continuation must be checked, even at an equal executionNum"
  # The captain quotes the stamped reason in a message: still checked.
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: $(agy_reason "$out")"
  agy_append "$tr" USER_INPUT "Stop hook blocked termination: $(agy_reason "$out")"
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_MERGE_STAMP")"
  out=$(agy_stop "$dir" conv-1 "$tr" 2)
  assert_contains "$(agy_reason "$out")" "$RED_MERGE_STAMP" "a captain message quoting the stamp must not pass as the agy continuation"
  # Interrupted mid-reply, then a hook-driven wake (its own Stop hook message): checked.
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: $(agy_reason "$out")"
  agy_append "$tr" PLANNER_RESPONSE "Checking whether"
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: signal: state/task1.status"
  agy_append "$tr" PLANNER_RESPONSE "$(reply_with_closing "$RED_EXIT_MENU")"
  out=$(agy_stop "$dir" conv-1 "$tr" 2)
  reason=$(agy_reason "$out")
  assert_contains "$reason" "$(printf '%s' "$RED_EXIT_MENU" | cut -c1-40)" "a hook-driven agy wake after an interrupted continuation must be checked"
  agy_append "$tr" SYSTEM_MESSAGE "Stop hook blocked termination: $reason"
  agy_append "$tr" PLANNER_RESPONSE "Ask stands."
  out=$(agy_stop "$dir" conv-1 "$tr" 3)
  [ -z "$(agy_reason "$out")" ] || fail "the new agy continuation's turn end must settle"
  # Another conversation is checked independently; outcomes and a missing
  # transcript are not flagged.
  agy_append "$dir/agy2.jsonl" PLANNER_RESPONSE "$(reply_with_closing "$RED_MERGE_STAMP")"
  assert_contains "$(agy_reason "$(agy_stop "$dir" conv-2 "$dir/agy2.jsonl" 0)")" "$RED_MERGE_STAMP" "a second agy conversation must be checked independently"
  agy_append "$dir/agy3.jsonl" PLANNER_RESPONSE "$(reply_with_closing 'Leaving the monitor running to 10 / 10.')"
  [ -z "$(agy_reason "$(agy_stop "$dir" conv-3 "$dir/agy3.jsonl" 0)")" ] || fail "an agy outcome reply was flagged"
  [ -z "$(agy_reason "$(agy_stop "$dir" conv-4 "$dir/missing.jsonl" 0)")" ] || fail "a missing agy transcript must not be flagged"
  # An earlier turn's ask is never read as the current reply.
  agy_append "$dir/agy5.jsonl" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  agy_append "$dir/agy5.jsonl" USER_INPUT "status?"
  [ -z "$(agy_reason "$(agy_stop "$dir" conv-5 "$dir/agy5.jsonl" 0)")" ] || fail "a reply-less current turn must not read an earlier turn's ask"
  pass "fm-turnend-guard-agy: the transcript reply's ask continues once, bound to the continuation it forced"
}

claude_stop_payload_only() {  # <home> <session> <transcript> <final text>; leaves the transcript as it is
  jq -cn --arg s "$2" --arg p "$3" --arg t "$4" \
      '{stop_hook_active:false, session_id:$s, transcript_path:$p, last_assistant_message:$t}' \
    | env CLAUDECODE=1 FM_HOME="$1" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 \
        FM_GUARD_EVENT_LOG="$1/events.jsonl" bash "$1/bin/fm-turnend-guard.sh" --claude 2>"$ERR_FILE" >/dev/null
}

expect_declined() {  # <rc> <marker> <label>
  expect_code 0 "$1" "$3 must decline"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "$3 forced another continuation" ;; esac
  [ ! -e "$2" ] || fail "$3 must leave no marker behind"
}

test_a_binding_read_failure_declines_and_never_forces_another_continuation() {
  local dir tr marker out
  dir=$(install_home "$TMP_ROOT/binding")
  ERR_FILE="$dir/stderr"
  tr="$dir/t.jsonl"
  marker="$dir/state/.captain-ask-continuation-sess-b"
  transcript_append "$tr" user "status?"
  transcript_append "$tr" assistant "$(reply_with_closing "$RED_SAY_MENU")"
  # Control: the marker's own feedback followed by a captain message is stale, and the turn is checked.
  transcript_append "$tr" feedback "CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - reason"
  transcript_append "$tr" user "keep going"
  transcript_append "$tr" assistant "$(reply_with_closing "$RED_SAY_MENU")"
  assert_equals "no" "$(python3 -I "$CHECK" --continuation claude "$tr" 0a1b2c3d4e5f6789)" "a known other turn start must answer no"
  printf '0a1b2c3d4e5f6789\n' > "$marker"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_code 2 "$?" "a known stale marker must leave the turn checked"
  assert_contains "$(cat "$ERR_FILE")" "CAPTAIN ASK CHECK [" "a known stale marker must leave the turn checked"
  # A malformed or empty marker is a failed binding read, never a known other turn.
  printf 'not-a-nonce\n' > "$marker"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$marker" "a malformed marker"
  : > "$marker"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$marker" "an empty marker"
  # agy: the same malformed marker declines.
  agy_append "$dir/agy.jsonl" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  printf 'not-a-nonce\n' > "$dir/state/.captain-ask-continuation-conv-b"
  out=$(agy_stop "$dir" conv-b "$dir/agy.jsonl" 1)
  [ -z "$(agy_reason "$out")" ] || fail "agy: a malformed marker forced another continuation"
  [ ! -e "$dir/state/.captain-ask-continuation-conv-b" ] || fail "agy: a malformed marker must not be left behind"
  # A truncated nonce is still hex but is not a marker the check wrote: at the forced
  # continuation's own turn end it must decline, never read as stale and re-check.
  transcript_append "$tr" feedback "CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - reason"
  transcript_append "$tr" assistant "$(reply_with_closing "$RED_SAY_MENU")"
  assert_equals "yes" "$(python3 -I "$CHECK" --continuation claude "$tr" 0a1b2c3d4e5f6789)" "the full nonce binds the continuation"
  printf '0a1b2c3d4e5f678\n' > "$marker"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$marker" "a truncated hex marker at the continuation's turn end"
  agy_append "$dir/agy-t.jsonl" SYSTEM_MESSAGE "Stop hook blocked termination: CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - reason"
  agy_append "$dir/agy-t.jsonl" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  printf '0a1b2c3d4e5f678\n' > "$dir/state/.captain-ask-continuation-conv-t"
  out=$(agy_stop "$dir" conv-t "$dir/agy-t.jsonl" 1)
  [ -z "$(agy_reason "$out")" ] || fail "agy: a truncated hex marker forced another continuation"
  [ ! -e "$dir/state/.captain-ask-continuation-conv-t" ] || fail "agy: a truncated hex marker must not be left behind"
  # A nonce the hook could not generate in full binds nothing, so no continuation is forced.
  mkdir -p "$dir/short-od"
  printf '#!/bin/sh\ncase "$*" in *-N8*) echo " 0a 1b 2c" ;; *) exec %s "$@" ;; esac\n' "$(command -v od)" > "$dir/short-od/od"
  chmod +x "$dir/short-od/od"
  PATH="$dir/short-od:$PATH" claude_stop_payload_only "$dir" sess-n "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$dir/state/.captain-ask-continuation-sess-n" "a short generated nonce"
  if [ "$(id -u)" = 0 ]; then
    pass "captain ask check: a failed binding read declines (unreadable-file cases skipped as root)"
    return 0
  fi
  # An unreadable marker declines on either harness.
  printf '0a1b2c3d4e5f6789\n' > "$marker"
  chmod 000 "$marker"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$marker" "an unreadable marker"
  printf '0a1b2c3d4e5f6789\n' > "$dir/state/.captain-ask-continuation-conv-b"
  chmod 000 "$dir/state/.captain-ask-continuation-conv-b"
  out=$(agy_stop "$dir" conv-b "$dir/agy.jsonl" 1)
  [ -z "$(agy_reason "$out")" ] || fail "agy: an unreadable marker forced another continuation"
  # An unreadable transcript: Claude's reply comes from the payload, so only the
  # failed continuation read stands between it and a second continuation.
  printf '0a1b2c3d4e5f6789\n' > "$marker"
  chmod 000 "$tr"
  [ -z "$(python3 -I "$CHECK" --continuation claude "$tr" 0a1b2c3d4e5f6789)" ] || fail "an unreadable transcript must give no answer"
  claude_stop_payload_only "$dir" sess-b "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_code 0 "$?" "an unreadable transcript at the continuation's turn end must decline"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "an unreadable transcript forced another continuation" ;; esac
  assert_equals "0a1b2c3d4e5f6789" "$(cat "$marker" 2>/dev/null)" "the check stands down without rewriting the marker; the next readable turn end settles it"
  rm -f "$marker"
  claude_stop_payload_only "$dir" sess-c "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_declined "$?" "$dir/state/.captain-ask-continuation-sess-c" "an unreadable transcript with no marker"
  chmod 644 "$tr"
  pass "captain ask check: a failed or malformed binding read declines on either harness, and a known stale marker is still checked"
}

test_check_composes_with_supervision_and_never_charges_its_budget() {
  local dir tr
  dir=$(install_home "$TMP_ROOT/compose")
  tr="$dir/transcript.jsonl"
  ERR_FILE="$dir/stderr"
  : > "$dir/state/task1.meta"
  transcript_append "$tr" user "status?"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
  expect_code 2 "$?" "an ask must block before supervision"
  assert_contains "$(cat "$ERR_FILE")" "CAPTAIN ASK CHECK [" "the first block must be the ask check"
  [ ! -e "$dir/state/.turnend-claude-blocks" ] || fail "the ask check must never charge the supervision block budget"
  # The forced continuation's turn end hands over to the unchanged supervision verdict.
  transcript_append "$tr" feedback "$(cat "$ERR_FILE")"
  claude_stop "$dir" sess-1 "$tr" "Correction: keeping the monitor running." PATH="$BLIND_PATH"
  expect_code 2 "$?" "unhealthy supervision must still block after the continuation settles the ask"
  assert_contains "$(cat "$ERR_FILE")" "watcher supervision" "the continuation's turn end must reach the supervision verdict"
  # A failed check declines to veto; supervision still decides.
  chmod -x "$dir/bin/fm-captain-ask-hook.sh"
  transcript_append "$tr" user "and now?"
  claude_stop "$dir" sess-2 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
  expect_code 2 "$?" "with the ask check unavailable, supervision must still block"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "an unavailable ask check produced a reason" ;; esac
  pass "captain ask check: runs before supervision, hands over unchanged, and never charges its budget"
}

test_stalled_check_is_stopped_and_the_guards_still_decide() {
  local dir tr stage marker
  dir=$(install_home "$TMP_ROOT/stalled")
  tr="$dir/transcript.jsonl"
  ERR_FILE="$dir/stderr"
  # A check that never returns, with the limit shortened in this copy only.
  printf 'import time\nwhile True:\n    time.sleep(3600)\n' > "$dir/bin/fm-captain-ask-check.py"
  sed 's/^  ASK_CHECK_TIMEOUT_SECS=.*/  ASK_CHECK_TIMEOUT_SECS=1/' "$ROOT/bin/fm-captain-ask-hook.sh" > "$dir/bin/fm-captain-ask-hook.sh"
  grep -q '^  ASK_CHECK_TIMEOUT_SECS=1$' "$dir/bin/fm-captain-ask-hook.sh" || fail "the fixture did not shorten the limit"
  : > "$dir/state/task1.meta"
  transcript_append "$tr" user "status?"
  claude_stop "$dir" sess-1 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
  expect_code 2 "$?" "a stalled ask check must leave the supervision block in force"
  assert_contains "$(cat "$ERR_FILE")" "watcher supervision" "the block after a stalled check must be the supervision verdict"
  case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "a stalled check must decline, not force a continuation" ;; esac
  # agy: the next decision after the check is the session lock. A dead holder
  # makes the guard run fm-lock.sh, recorded here by a stand-in.
  printf '#!/usr/bin/env bash\n: > "%s/lock-decision-reached"\nexit 1\n' "$dir" > "$dir/bin/fm-lock.sh"
  printf '%s\n' 999999999 > "$dir/state/.lock"
  agy_append "$dir/agy.jsonl" PLANNER_RESPONSE "$(reply_with_closing "$RED_SAY_MENU")"
  [ -z "$(agy_reason "$(agy_stop "$dir" conv-1 "$dir/agy.jsonl" 0)")" ] || fail "a stalled agy check must decline, not force a continuation"
  [ -e "$dir/lock-decision-reached" ] || fail "the agy guard must reach its lock decision after a stalled check"
  ! pgrep -f "$dir/bin/fm-captain-ask-check.py" >/dev/null 2>&1 || fail "a stopped check must leave no process behind"
  # A stall at each later step - reading an earlier marker's transcript, after an
  # ask is found, and after the whole answer is out: the guard still decides. A
  # check stopped before its answer leaves no marker, so the next captain turn is
  # checked; one stopped after it leaves a marker no feedback matches, which the
  # next turn end clears without a check.
  for stage in reading-marker answered; do
    cp "$ROOT/bin/fm-captain-ask-check.py" "$dir/bin/real-check.py"
    sed 's/^  ASK_CHECK_TIMEOUT_SECS=.*/  ASK_CHECK_TIMEOUT_SECS=5/' "$ROOT/bin/fm-captain-ask-hook.sh" > "$dir/bin/fm-captain-ask-hook.sh"
    marker="$dir/state/.captain-ask-continuation-sess-$stage"
    if [ "$stage" = reading-marker ]; then
      printf 'import os, sys, time\nwhile "--continuation" in sys.argv:\n    open(%s, "w").close()\n    time.sleep(3600)\nos.execv(sys.executable, [sys.executable, "-I", %s] + sys.argv[1:])\n' \
        "'$dir/stalled-$stage'" "'$dir/bin/real-check.py'" > "$dir/bin/fm-captain-ask-check.py"
      transcript_append "$tr" feedback "CAPTAIN ASK CHECK [0a1b2c3d4e5f6789] - reason"
      printf '0a1b2c3d4e5f6789\n' > "$marker"
    else
      cp "$dir/bin/real-check.py" "$dir/bin/fm-captain-ask-check.py"
      sed -i.bak "s#^printf '%s.n' \"\$REASON\"\$#&; : > '$dir/stalled-$stage'; while :; do sleep 3600; done#" "$dir/bin/fm-captain-ask-hook.sh"
    fi
    transcript_append "$tr" user "go on"
    claude_stop "$dir" "sess-$stage" "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
    expect_code 2 "$?" "$stage: a stopped check must leave the supervision block in force"
    [ -e "$dir/stalled-$stage" ] || fail "$stage: the fixture never reached its stall"
    assert_contains "$(cat "$ERR_FILE")" "watcher supervision" "$stage: the block must be the supervision verdict"
    case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "$stage: a stopped check must not force a continuation" ;; esac
    cp "$ROOT/bin/fm-captain-ask-check.py" "$ROOT/bin/fm-captain-ask-hook.sh" "$dir/bin/"
    if [ "$stage" = answered ]; then
      [ -e "$marker" ] || fail "$stage: the fixture must stall after the marker is placed"
      transcript_append "$tr" user "and?"
      claude_stop "$dir" "sess-$stage" "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
      expect_code 2 "$?" "$stage: the supervision block must stay in force"
      case "$(cat "$ERR_FILE")" in *"CAPTAIN ASK CHECK"*) fail "$stage: a marker without its feedback must decline" ;; esac
    fi
    [ ! -e "$marker" ] || fail "$stage: no marker may be left"
    transcript_append "$tr" user "status?"
    claude_stop "$dir" "sess-$stage" "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
    expect_code 2 "$?" "$stage: the next captain turn must be checked"
    assert_contains "$(cat "$ERR_FILE")" "CAPTAIN ASK CHECK [" "$stage: the next captain turn must be checked"
    [ -e "$marker" ] || fail "$stage: the delivered continuation must have its marker"
  done
  sed 's/^  ASK_CHECK_TIMEOUT_SECS=.*/  ASK_CHECK_TIMEOUT_SECS=1/' "$ROOT/bin/fm-captain-ask-hook.sh" > "$dir/bin/fm-captain-ask-hook.sh"
  cp "$ROOT/bin/fm-guard-event.sh" "$dir/bin/fm-guard-event-real.sh"
  printf '#!/usr/bin/env bash\n[ "${1:-}" != captain-ask-check ] || while :; do sleep 3600; done\nexec "$(dirname "$0")/fm-guard-event-real.sh" "$@"\n' > "$dir/bin/fm-guard-event.sh"
  transcript_append "$tr" user "and now?"
  claude_stop "$dir" sess-2 "$tr" "$(reply_with_closing "$RED_SAY_MENU")" PATH="$BLIND_PATH"
  expect_code 2 "$?" "a stall after an ask is found must leave the supervision block in force"
  assert_contains "$(cat "$ERR_FILE")" "watcher supervision" "the block after that stall must be the supervision verdict"
  [ -e "$dir/state/.captain-ask-continuation-sess-2.new" ] || fail "the fixture must stall once the ask is found"
  [ ! -e "$dir/state/.captain-ask-continuation-sess-2" ] || fail "a stopped check must leave no marker"
  cp "$ROOT/bin/fm-guard-event.sh" "$ROOT/bin/fm-captain-ask-hook.sh" "$dir/bin/"
  transcript_append "$tr" user "status?"
  claude_stop "$dir" sess-2 "$tr" "$(reply_with_closing "$RED_SAY_MENU")"
  expect_code 2 "$?" "the next captain turn must be checked normally"
  assert_contains "$(cat "$ERR_FILE")" "CAPTAIN ASK CHECK [" "a stopped check must not exempt the next captain turn"
  pass "captain ask check: a stalled check is stopped and the claude and agy guards still make their own decisions"
}

fm_test_run_cases \
  test_detector_flags_recorded_rubber_stamp_and_false_choice_asks \
  test_detector_passes_outcomes_defaults_and_quoted_examples \
  test_claude_stop_forces_one_correction_per_ask_on_every_turn \
  test_claude_stop_leaves_outcomes_workers_and_child_worktrees_alone \
  test_agy_stop_reads_the_transcript_reply_and_continues_once \
  test_check_composes_with_supervision_and_never_charges_its_budget \
  test_stalled_check_is_stopped_and_the_guards_still_decide \
  test_failing_jq_or_python3_declines_and_the_guard_still_decides \
  test_damaged_transcript_entries_never_imply_a_turn_boundary \
  test_only_new_input_after_the_intact_feedback_makes_a_marker_stale \
  test_a_binding_read_failure_declines_and_never_forces_another_continuation \
  -- "$@"
