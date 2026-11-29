# Live driver 3: authority on a live card, R4 with a visible Scott wake between, reply with no token, reply --help.
set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1; SDM=D0SECONDDM1
step() { printf '\n### %s\n' "$*"; }
copy_t() {  # <fixture>
  T="$HOME_DIR/transcript.json"
  python3 - "$FIX/$1/transcript.json" "$T" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d.setdefault('dms', {})['U0SYNTHSEC1'] = 'D0SECONDDM1'; d['dms'].setdefault('U0TESTOWNER', d.get('channel', 'D0123456789'))
d.setdefault('users', {})['U0SYNTHSEC1'] = {'is_bot': False}; d.setdefault('users', {}).setdefault('U0TESTOWNER', {'is_bot': False})
json.dump(d, open(sys.argv[2], 'w'))
PY
}
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
step "S9b authority on a live decision card: Scott's 'go' closes nothing, the owner's 'go' closes it"
new_home card-payload
copy_t card-payload
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-mirror.sh" --replay "$T" >/dev/null
(cd "$FM_HOME" && tasks-axi add scott-test-call "Release choice" --kind captain --repo sample >/dev/null)
FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold scott-test-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason 'Select the release approach' >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-mirror.sh" --replay "$T" >/dev/null
ts=$(thread_field scott-test-call ts); echo "card thread for scott-test-call in state.json: ts=$ts channel=$(jq -r '.channel' "$(state_file)")"
set +e; "$CAPTAIN" open scott-test-call >/dev/null 2>&1; echo "hold open before: rc=$? (0 = open)"; set -e
python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000501 "$SC" go
out=$(env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" 2>&1 || true)
echo "poll after Scott's 'go' in the card thread: closed lines=$(printf '%s\n' "$out" | grep -c '^closed: ' || true)"
printf '%s\n' "$out" | sed 's/^/  /'
set +e; "$CAPTAIN" open scott-test-call >/dev/null 2>&1; echo "hold open after Scott's go: rc=$? (0 = open)"; set -e
python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000502 U0TESTOWNER go
out=$(env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" 2>&1 || true)
echo "positive control, poll after the owner's 'go': closed lines=$(printf '%s\n' "$out" | grep -c '^closed: ' || true)"
printf '%s\n' "$out" | grep '^closed: ' | sed 's/^/  /' || true
set +e; "$CAPTAIN" open scott-test-call >/dev/null 2>&1; echo "hold open after owner's go: rc=$? (1 = closed)"; set -e

step "S7b (R4) with a Scott request woken by the slacksecond check between two failing owner checks"
new_home intake 20
copy_t second-person
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
chk() { env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP="lab.$1" "$ROOT/bin/fm-slack-check.sh" "$2" --replay "$T" 2>/dev/null || echo "[rc=$?]"; }
edit_replay "s['failures']['conversations.history'] = {'status': 503}"
a=$(chk 1 check)
edit_replay "s['failures'].pop('conversations.history', None)"
python3 "$HELPER" owner-message "$(replay_file)" 2000.000200 "$SC" 'Scott: build status?' '{"channel": "D0SECONDDM1"}'
b=$(chk 1 check-second)
edit_replay "s['failures']['conversations.history'] = {'status': 503}"
c=$(chk 2 check)
edit_replay "s['failures'].pop('conversations.history', None)"
printf 'owner check sweep 1: [%s]\nslacksecond sweep 1: [%s]\nowner check sweep 2: [%s]\n' "$a" "$b" "$c"
echo "owner state.failure now: $(jq -r '.failure' "$(state_file)")"
echo "failure lines across both owner checks: $(printf '%s\n%s\n' "$a" "$c" | grep -c 'slack: transport failure' || true)"

step "S5 proven non-send attempt: a second-person reply with the token removed"
new_home intake 20
copy_t second-person
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
python3 "$HELPER" owner-message "$(replay_file)" 2000.000200 "$SC" 'Scott: status?' '{"channel": "D0SECONDDM1"}'
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
n0=$(grep -c '"chat.postMessage"' "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl")
sed -i '' 's/^SLACK_BOT_TOKEN=.*/SLACK_BOT_TOKEN=/' "$FM_HOME/.env"
set +e; printf 'NO-TOKEN-ANSWER' | env FM_SLACK_SECOND_USER=$SC SLACK_BOT_TOKEN= "$ROOT/bin/fm-slack-reply.sh" --thread "2000.000200@$SC" --to "2000.000200@$SC" --replay "$T"; echo "rc=$?"; set -e
n1=$(grep -c '"chat.postMessage"' "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl")
echo "chat.postMessage attempts before=$n0 after=$n1; last attempts:"; tail -2 "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl" | sed 's/^/  /'
echo "reply_attempts after: $(jq -c '.reply_attempts // {}' "$FM_STATE_OVERRIDE/slack-watch/second.json")"

step "S4c reply --help text (the only guard against a --part bump for the same answer)"
"$ROOT/bin/fm-slack-reply.sh" --help 2>&1 | grep -n -i 'reply_outcome_unknown\|--part\|resend' || true
