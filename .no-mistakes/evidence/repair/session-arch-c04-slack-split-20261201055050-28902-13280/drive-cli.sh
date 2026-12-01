#!/usr/bin/env bash
# Drive the real Slack decision-plane CLI of one checkout (ROOT) in disposable homes.
# Usage: drive-cli.sh <ROOT> <workdir>
# The Slack network is a checked-in replay transcript (--replay); FM_SLACK_NO_NETWORK closes the real transport.
# Prints one normalised transcript on stdout; writes state snapshots under <workdir>/snap.
set -uo pipefail
ROOT=$1; W=$2
export FM_SLACK_NO_NETWORK=1
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE SLACK_BOT_TOKEN SLACK_APP_TOKEN SLACK_SIGNING_SECRET FM_SLACK_FAULT
FIX="$ROOT/tests/fixtures/slack"
CAPTAIN="$ROOT/bin/fm-captain-hold.sh"
mkdir -p "$W/snap"
norm() { sed -e "s#$ROOT#<ROOT>#g" -e "s#$W#<W>#g" -e 's#home\.[A-Za-z0-9]\{6\}#home.X#g'; }
run() {  # <label> <cmd...>
  local label=$1; shift
  local out rc
  out=$("$@" 2>"$W/stderr"); rc=$?
  printf '## %s\nrc=%s\n--stdout--\n%s\n--stderr--\n%s\n' "$label" "$rc" "$out" "$(cat "$W/stderr")" | norm
}
new_home() {
  HOME_DIR=$(mktemp -d "$W/home.XXXXXX")
  bash "$FIX/make-home.sh" "$1" "$HOME_DIR" >/dev/null
  export FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config"
}
bind() { "$CAPTAIN" bind slack-dm >/dev/null; }
replay_file() { ls "$FM_STATE_OVERRIDE"/slack-watch/replay-state-*.json 2>/dev/null | head -1; }
add_msg() {  # <ts> <text> [thread] [user]
  python3 - "$(replay_file)" "$1" "$2" "${3:-}" "${4:-U0TESTOWNER}" <<'PY'
import json, sys
p, ts, text, thread, user = sys.argv[1:6]
d = json.load(open(p))
m = {"ts": ts, "user": user, "text": text}
if thread: m["thread_ts"] = thread
d.setdefault("messages", []).append(m)
open(p, "w").write(json.dumps(d))
PY
}
snap() {  # <name>: persisted WAL files, verbatim, plus a directory listing with modes
  local d="$W/snap/$1"; mkdir -p "$d"
  ( cd "$FM_STATE_OVERRIDE" && find . -type f ! -name 'replay-state-*' ! -name '*.lock' | sort | while read -r f; do
      printf '%s %s\n' "$(stat -f '%Lp' "$f")" "$f"; done ) | sed -E 's/[0-9a-f]{12,}/<hex>/g' > "$d/listing.txt"
  for f in state.json second.json; do
    [ -f "$FM_STATE_OVERRIDE/slack-watch/$f" ] && python3 -m json.tool --sort-keys "$FM_STATE_OVERRIDE/slack-watch/$f" > "$d/$f"
  done
  [ -f "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" ] && cp "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$d/outbound.jsonl"
  return 0
}

echo "# A. help text and command parsing"
for s in poll mirror check reply read; do run "help $s" "$ROOT/bin/fm-slack-$s.sh" --help; done
new_home typed-reply
run "no command" python3 "$ROOT/bin/fm_slack_watch.py"
run "unknown command" python3 "$ROOT/bin/fm_slack_watch.py" prepare --replay "$FIX/typed-reply/transcript.json"
run "bad option" "$ROOT/bin/fm-slack-poll.sh" --nope

echo "# B. typed reply closes a held call"
new_home typed-reply; bind
run "poll typed-reply" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
run "held call now closed (open rc 1)" "$CAPTAIN" open typed-call
run "poll again is a no-op" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
snap typed-reply

echo "# C. mirror posts one card per held call"
new_home mirror; bind
run "mirror" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
run "mirror again" "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json"
snap mirror

echo "# D. arm, standing check, disarm"
new_home arming
run "arm unbound" "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json"
bind
run "arm" "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json"
run "registered files" bash -c 'cd "$FM_STATE_OVERRIDE" && ls | grep check'
snap armed
run "disarm" "$ROOT/bin/fm-slack-check.sh" disarm
run "registered files after disarm" bash -c 'cd "$FM_STATE_OVERRIDE" && ls | grep -c check'

echo "# E. owner request intake, reply, read"
INTAKE="$FIX/intake/transcript.json"
new_home intake; bind
run "arm intake" "$ROOT/bin/fm-slack-check.sh" arm --replay "$INTAKE"
add_msg 2000.000100 'please check vernant d7'
run "poll takes request" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "reply" bash -c "printf 'd7 is merged.' | '$ROOT/bin/fm-slack-reply.sh' --replay '$INTAKE' --thread 2000.000100 --to 2000.000100"
run "reply dedup" bash -c "printf 'd7 is merged.' | '$ROOT/bin/fm-slack-reply.sh' --replay '$INTAKE' --thread 2000.000100 --to 2000.000100"
run "reply unknown thread" bash -c "printf 'x' | '$ROOT/bin/fm-slack-reply.sh' --replay '$INTAKE' --thread 2000.000200 --to 2000.000200"
add_msg 5000.000100 'valid follow-up' 2000.000100
add_msg 5000.000200 'stranger' 2000.000100 U0STRANGER01
run "poll takes follow-up" "$ROOT/bin/fm-slack-poll.sh" --replay "$INTAKE"
run "read follow-up" "$ROOT/bin/fm-slack-read.sh" --replay "$INTAKE" --thread 2000.000100 --message 5000.000100
run "read stranger refused" "$ROOT/bin/fm-slack-read.sh" --replay "$INTAKE" --thread 2000.000100 --message 5000.000200
snap intake

echo "# F. second person"
ST="$FIX/second-person/transcript.json"
new_home intake; bind
export FM_SLACK_SECOND_USER=U0SYNTHSEC1
run "arm with second" "$ROOT/bin/fm-slack-check.sh" arm --replay "$ST"
run "poll with second" "$ROOT/bin/fm-slack-poll.sh" --replay "$ST"
python3 - "$(replay_file)" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["messages"] += [{"ts": "2000.000100", "user": "U0TESTOWNER", "text": "owner words"},
                  {"ts": "2000.000200", "user": "U0SYNTHSEC1", "text": "second words", "channel": "D0SECONDDM1"}]
open(p, "w").write(json.dumps(d))
PY
run "poll both requests" "$ROOT/bin/fm-slack-poll.sh" --replay "$ST"
snap second
unset FM_SLACK_SECOND_USER

echo "# G. config refusals"
new_home config
E=(SLACK_BOT_TOKEN=fixture FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER)
C="$FIX/config/unset.json"
run "allowlist bad" env "${E[@]}" FM_SLACK_ALLOWED_AUTHORS=oops "$ROOT/bin/fm-slack-poll.sh" --replay "$C"
run "dm user bad" env "${E[@]}" FM_SLACK_DM_USER=bad "$ROOT/bin/fm-slack-poll.sh" --replay "$C"
run "cap 0" env "${E[@]}" FM_SLACK_POLL_MAX_ANSWERS=0 "$ROOT/bin/fm-slack-poll.sh" --replay "$C"
run "cap 201" env "${E[@]}" FM_SLACK_POLL_MAX_ANSWERS=201 "$ROOT/bin/fm-slack-poll.sh" --replay "$C"
run "off check silent" env SLACK_BOT_TOKEN= FM_SLACK_DM_USER=U0TESTOWNER FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER "$ROOT/bin/fm-slack-check.sh" check --replay "$C"
run "retarget unconfigured" "$ROOT/bin/fm-slack-check.sh" retarget

echo "# H. crash fault points: exit 75, then a clean rerun closes the call exactly once"
for point in after-stage after-delivery after-answer after-ack after-cursor before-emit record-write; do
  new_home typed-reply; bind
  run "fault $point" env FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
  snap "fault-$point"
  run "rerun after $point" "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json"
  run "resolutions after $point" bash -c "'$ROOT/bin/fm-tasks-axi.sh' show typed-call --full | grep -o 'Resolution recorded by fm-captain-hold\.' | wc -l | tr -d ' '"
  run "thread posts after $point" bash -c "jq -rs '[.[]|select(.method==\"chat.postMessage\")|.text]|join(\" | \")' \"\$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl\""
  snap "rerun-$point"
done
