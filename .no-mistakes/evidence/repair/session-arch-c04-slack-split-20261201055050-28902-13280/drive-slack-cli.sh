#!/usr/bin/env bash
# Drives the real bin/fm-slack-*.sh entry points of a checkout (arg 1) against disposable replay homes.
# Usage: drive-slack-cli.sh <checkout-root> <scratch-dir>. Prints a normalized transcript on stdout.
set -uo pipefail
ROOT=$1; TMP=$2
export FM_SLACK_NO_NETWORK=1
unset SLACK_BOT_TOKEN SLACK_SIGNING_SECRET SLACK_APP_TOKEN FM_SLACK_DM_USER FM_SLACK_ALLOWED_AUTHORS FM_SLACK_FAULT
FIX="$ROOT/tests/fixtures/slack"; CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
norm() { sed -e "s#$HOME_DIR#<HOME>#g" -e "s#$ROOT#<ROOT>#g" -e "s#$TMP#<TMP>#g"; }
new_home() {
  HOME_DIR=$(mktemp -d "$TMP/home.XXXXXX")
  bash "$FIX/make-home.sh" "$@" >/dev/null || echo "MAKE-HOME FAILED $*"
  export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config"
}
mkhome() { local s=$1; shift; HOME_DIR=$(mktemp -d "$TMP/home.XXXXXX"); bash "$FIX/make-home.sh" "$s" "$HOME_DIR" "$@" >/dev/null || echo "MAKE-HOME FAILED"; 
  export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config"; }
run() {  # <label> <cmd...>
  local label=$1; shift
  printf '\n$ %s\n' "$label"
  "$@" > "$TMP/o" 2> "$TMP/e"; local rc=$?
  sed 's/^/  out| /' "$TMP/o" | norm; sed 's/^/  err| /' "$TMP/e" | norm
  printf '  rc=%s\n' "$rc"
}
bind() { "$CAPTAIN" bind slack-dm >/dev/null; }
sf() { printf '%s/slack-watch/state.json' "$FM_STATE_OVERRIDE"; }
rf() { ls "$FM_STATE_OVERRIDE"/slack-watch/replay-state-*.json 2>/dev/null | head -1; }
msg() {  # <ts> <text> [user] [extra-json] [thread]
  python3 - "$(rf)" "$1" "${3:-U0TESTOWNER}" "$2" "${4:-}" "${5:-}" <<'PY'
import json, sys
p, ts, user, text, extra, thread = sys.argv[1:7]
d = json.load(open(p)); m = {"ts": ts, "user": user, "text": text}
if thread: m["thread_ts"] = thread
if extra: m.update(json.loads(extra))
d.setdefault("messages", []).append(m); open(p, "w").write(json.dumps(d))
PY
}
failcall() { python3 - "$(rf)" "$1" "$2" <<'PY'
import json, sys
p, m, s = sys.argv[1:4]; d = json.load(open(p)); d.setdefault("failures", {})[m] = {"status": int(s)}; open(p, "w").write(json.dumps(d))
PY
}
note() { printf '  note| %s\n' "$*"; }
threads() { jq -r '[(.threads // {}) | .[]] | length' "$(sf)"; }
posts() { local f="$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl"; [ -f "$f" ] || { echo 0; return; }; jq -rs --arg m "$1" '[.[]|select(.method==$m)]|length' "$f"; }
pending() { jq -r '(.pending // []) | length' "$(sf)"; }
resolutions() { "$ROOT/bin/fm-tasks-axi.sh" show "$1" --full | grep -o 'Resolution recorded by fm-captain-hold\.' | wc -l | tr -d ' '; }
schema() {  # key paths and JSON types of the on-disk custody files (dynamic ids folded)
  local d="$FM_STATE_OVERRIDE/slack-watch" f
  for f in state.json second.json; do
    [ -f "$d/$f" ] || { printf '  schema| %s absent\n' "$f"; continue; }
    jq -r '[paths(true) as $p | ($p | map(if type=="number" then "[]" else . end) | join(".")) + " : " + (getpath($p)|type)] | unique | .[]' "$d/$f" \
      | sed -E -e 's/[0-9]{3,}\.[0-9]{6}(@[A-Z0-9]+)?/<ts>/g' -e 's/\b[0-9a-f]{16,64}\b/<hash>/g' | sort -u | sed "s/^/  schema| $f: /"
  done
  [ -f "$d/outbound.jsonl" ] && jq -rs '[.[] | (.method + " : " + (keys|join(",")))] | unique | .[]' "$d/outbound.jsonl" | sed 's/^/  schema| outbound.jsonl: /'
  ls -1 "$d" | sed -E 's/replay-state-.*\.json/replay-state-<id>.json/' | sort | sed 's/^/  files| /'
  stat -f '%Sp %N' "$d" "$d/state.json" 2>/dev/null | norm | sed 's/^/  mode| /'
}

echo "== S1 mirror twice keeps one thread per open call (DOD-01)"
mkhome mirror; bind
run "mirror #1" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"; note "threads=$(threads) cards_posted=$(posts chat.postMessage)"
printf 'terminal fixture answer\n' > "$FM_HOME/decision.txt"; "$CAPTAIN" answer between --decision-file "$FM_HOME/decision.txt" >/dev/null
run "mirror #2 after closing 'between'" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"; note "threads=$(threads) cards_posted=$(posts chat.postMessage)"
schema

echo; echo "== S2 typed reply closes the held call once (DOD-03)"
mkhome typed-reply; bind
run "captain-hold open typed-call (0 = open)" "$CAPTAIN" open typed-call
run "poll" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
run "captain-hold open typed-call (1 = closed)" "$CAPTAIN" open typed-call
run "poll again" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
note "resolutions=$(resolutions typed-call)"; schema

echo; echo "== S3 arm / check / disarm (DOD-17, X3)"
mkhome arming
run "arm while unbound" "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json"
bind
run "arm" "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json"
note "shim files: $(cd "$FM_STATE_OVERRIDE" && ls -1 | grep -c 'check')"
printf '  shim| %s\n' "$(sed -n '2,4p' "$FM_STATE_OVERRIDE/slack.check.sh" | norm | tr '\n' ';')"
run "check with empty token" env SLACK_BOT_TOKEN= "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/arming/arm.json"
run "disarm with broken allowlist" env FM_SLACK_ALLOWED_AUTHORS=oops "$ROOT/bin/fm-slack-check.sh" disarm
note "shim left: $([ -e "$FM_STATE_OVERRIDE/slack.check.sh" ] && echo yes || echo no)"
"$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
rm -f "$FM_STATE_OVERRIDE/slack.check.sh"; ln -s "$FM_HOME/data" "$FM_STATE_OVERRIDE/slack.check.sh"
run "disarm with symlinked shim" "$ROOT/bin/fm-slack-check.sh" disarm
rm -f "$FM_STATE_OVERRIDE/slack.check.sh"

echo; echo "== S4 config refusals (S2) and numeric edge values"
mkhome config
B=(SLACK_BOT_TOKEN=fixture FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER)
P=("$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/config/unset.json")
run "bad allowlist" env "${B[@]}" FM_SLACK_ALLOWED_AUTHORS=oops "${P[@]}"
run "bad DM user" env "${B[@]}" FM_SLACK_DM_USER=bad "${P[@]}"
run "cap 0" env "${B[@]}" FM_SLACK_POLL_MAX_ANSWERS=0 "${P[@]}"
run "cap 201" env "${B[@]}" FM_SLACK_POLL_MAX_ANSWERS=201 "${P[@]}"
run "cap full-width 3" env "${B[@]}" FM_SLACK_POLL_MAX_ANSWERS=３ "${P[@]}"
BIG=$(python3 -c 'print("9"*5000)')
run "plane off, 5000-digit cap" env SLACK_BOT_TOKEN= FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER FM_SLACK_POLL_MAX_ANSWERS="$BIG" "${P[@]}"
run "plane off, 5000-digit interval" env SLACK_BOT_TOKEN= FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER FM_CHECK_INTERVAL="$BIG" "${P[@]}"
run "plane on, 5000-digit cap" env "${B[@]}" FM_SLACK_POLL_MAX_ANSWERS="$BIG" "${P[@]}"
run "plane off check" env SLACK_BOT_TOKEN= FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/config/unset.json"
run "retarget unconfigured" "$ROOT/bin/fm-slack-check.sh" retarget

echo; echo "== S5 owner request intake, failed request, resolve guards (INTAKE-1/3)"
IN="$FIX/intake/transcript.json"
mkhome intake; bind; "$ROOT/bin/fm-slack-check.sh" arm --replay "$IN" >/dev/null
run "idle poll" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
msg 2000.000100 'please check vernant d7'
run "mirror ignores request" "$ROOT/bin/fm-slack-mirror.sh" --replay "$IN"; note "posts=$(posts chat.postMessage)"
run "check wakes" "$ROOT/bin/fm-slack-check.sh" check --replay "$IN"; note "posts=$(posts chat.postMessage)"
run "check repeat" "$ROOT/bin/fm-slack-check.sh" check --replay "$IN"; note "posts=$(posts chat.postMessage)"
schema
mkhome intake; bind; "$ROOT/bin/fm-slack-check.sh" arm --replay "$IN" >/dev/null
msg 2000.000100 'fails permanently'; msg 2000.000200 'waiting behind head'; failcall 'chat.postMessage:2000.000100' 400
run "poll fail 1" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
run "poll fail 2" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
run "poll fail 3 (lists failed, releases tail)" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
h=$(shasum -a 256 < "$(sf)")
for bad in 2000.000999 2000.000200 not-a-ts; do run "resolve $bad" "$ROOT/bin/fm-slack-check.sh" resolve "$bad"; done
run "resolve two args" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100 2000.000200
run "resolve no arg" "$ROOT/bin/fm-slack-check.sh" resolve
note "state untouched by refused resolves: $([ "$h" = "$(shasum -a 256 < "$(sf)")" ] && echo yes || echo NO)"
run "resolve 2000.000100" "$ROOT/bin/fm-slack-check.sh" resolve 2000.000100; note "pending=$(pending)"
schema

echo; echo "== S6 reply and read (REPLY-1/2/9)"
mkhome intake; bind; "$ROOT/bin/fm-slack-check.sh" arm --replay "$IN" >/dev/null
msg 2000.000100 'please check vernant d7'
run "poll wake" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
R=("$ROOT/bin/fm-slack-reply.sh" --replay "$IN")
rep() { local a=$1; shift; printf '%s' "$a" | "${R[@]}" "$@"; }
run "reply" rep 'd7 is merged.' --thread 2000.000100 --to 2000.000100
run "reply again (dedup)" rep 'd7 is merged.' --thread 2000.000100 --to 2000.000100; note "posts=$(posts chat.postMessage)"
run "reply unknown thread" rep x --thread 2000.000200 --to 2000.000200
run "reply unknown target" rep x --thread 2000.000100 --to 5000.000100
run "reply bad ts" rep x --thread 2000.000100 --to nope
run "reply part 0" rep x --thread 2000.000100 --to 2000.000100 --part 0
run "reply blank" rep '   ' --thread 2000.000100 --to 2000.000100; note "posts=$(posts chat.postMessage)"
msg 5000.000100 'valid follow-up' U0TESTOWNER '' 2000.000100
msg 5000.000200 'stranger' U0STRANGER01 '' 2000.000100
msg 5000.000300 'bot msg' U0TESTOWNER '{"bot_id":"B1"}' 2000.000100
run "poll follow-up" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
run "read stranger" "$ROOT/bin/fm-slack-read.sh" --replay "$IN" --thread 2000.000100 --message 5000.000200
run "read bot" "$ROOT/bin/fm-slack-read.sh" --replay "$IN" --thread 2000.000100 --message 5000.000300
run "read follow-up" "$ROOT/bin/fm-slack-read.sh" --replay "$IN" --thread 2000.000100 --message 5000.000100
run "read thread" "$ROOT/bin/fm-slack-read.sh" --replay "$IN" --thread 2000.000100
jq '.messages=[{"ts":"100.000100","user":"U0TESTOWNER","text":"old"}] | .owner_dm="D0OTHEROWNER1"' "$IN" > "$TMP/other-dm.json"
run "reply to foreign DM" bash -c "printf x | '$ROOT/bin/fm-slack-reply.sh' --replay '$TMP/other-dm.json' --thread 2000.000100 --to 2000.000100"
schema
"$CAPTAIN" unbind slack-dm >/dev/null
run "read while unbound" "$ROOT/bin/fm-slack-read.sh" --replay "$IN" --thread 2000.000100
run "reply while unbound" rep x --thread 2000.000100 --to 2000.000100

echo; echo "== S7 second person routing (SECOND-1)"
ST="$FIX/second-person/transcript.json"; export FM_SLACK_SECOND_USER=U0SYNTHSEC1
mkhome intake; bind
"$ROOT/bin/fm-slack-check.sh" arm --replay "$ST" >/dev/null; "$ROOT/bin/fm-slack-poll.sh" --replay "$ST" >/dev/null
msg 2000.000100 'owner words'; msg 2000.000200 'second words' U0SYNTHSEC1 '{"channel": "D0SECONDDM1"}'
run "poll with second person" "$ROOT/bin/fm-slack-poll.sh" --replay "$ST"
note "post targets: $(jq -rs '[.[]|select(.method=="chat.postMessage")|"\(.owner // "")@\(.channel // "")"]|unique|join(" ")' "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl")"
schema
unset FM_SLACK_SECOND_USER

echo; echo "== S8 hidden command and retarget guards (X16, X26)"
mkhome typed-reply
run "prepare is not a command" python3 "$ROOT/bin/fm_slack_watch.py" prepare --replay "$FIX/typed-reply/transcript.json"
run "no command" python3 "$ROOT/bin/fm_slack_watch.py"
run "poll stray argument" "$ROOT/bin/fm-slack-poll.sh" stray
run "poll --replay without path" "$ROOT/bin/fm-slack-poll.sh" --replay
mkhome mirror; bind; "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json" >/dev/null
jq '.owner_dm="D0NEWOWNER01"' "$FIX/mirror/transcript.json" > "$TMP/moved.json"
run "poll with changed DM user" env FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/moved.json"
run "retarget" env FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json"
run "retarget again" env FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json"

echo; echo "== S9 crash fault points recover to exactly one delivery (X8)"
TR="$FIX/typed-reply/transcript.json"
for point in after-stage after-delivery after-answer after-ack after-cursor; do
  mkhome typed-reply; bind
  run "poll FM_SLACK_FAULT=$point" env FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$TR"
  note "pending after crash=$(pending 2>/dev/null)"
  run "poll after crash at $point" "$ROOT/bin/fm-slack-poll.sh" --replay "$TR"
  run "poll once more" "$ROOT/bin/fm-slack-poll.sh" --replay "$TR"
  "$CAPTAIN" open typed-call >/dev/null; note "open rc=$? resolutions=$(resolutions typed-call) pending=$(pending)"
done
for point in after-stage record-write after-post after-ack after-cursor; do
  mkhome intake; bind; "$ROOT/bin/fm-slack-check.sh" arm --replay "$IN" >/dev/null
  msg 2000.000100 'request under fault'
  run "request poll FM_SLACK_FAULT=$point" env FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
  run "request poll after crash at $point" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
  run "request poll once more" "$ROOT/bin/fm-slack-poll.sh" --replay "$IN"
  note "acks=$(posts chat.postMessage) pending=$(pending)"
done
mkhome typed-reply; bind; printf 'FM_SLACK_FAULT=after-delivery\n' >> "$FM_HOME/.env"
run "poll with fault only in .env" "$ROOT/bin/fm-slack-poll.sh" --replay "$TR"

echo; echo "== S10 help"
mkhome config
run "poll --help" "$ROOT/bin/fm-slack-poll.sh" --help
run "mirror --help" "$ROOT/bin/fm-slack-mirror.sh" --help
run "check --help" "$ROOT/bin/fm-slack-check.sh" check --help
run "reply --help" "$ROOT/bin/fm-slack-reply.sh" --help
run "read --help" "$ROOT/bin/fm-slack-read.sh" --help
