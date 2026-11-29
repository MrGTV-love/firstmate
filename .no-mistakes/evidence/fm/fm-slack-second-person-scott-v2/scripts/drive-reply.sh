#!/usr/bin/env bash
# Live driver: real bin/fm-slack-*.sh entry points on disposable replay homes (hermetic fake Slack, FM_SLACK_NO_NETWORK=1).
# Usage: drive-reply.sh <worktree>
set -euo pipefail
WT=${1:?worktree}
# shellcheck source=/dev/null
. "$WT/tests/fm-slack-watch-helpers.sh"
SECOND_TS="$FIX/second-person/transcript.json"
SC=U0SYNTHSEC1
SDM=D0SECONDDM1
ODM=D0123456789
step() { printf '\n### %s\n' "$*"; }
show() { printf '$ %s\n' "$*"; }
say_as() { python3 "$HELPER" owner-message "$(replay_file)" "$2" "$1" "$3" ${4:+"$4"}; }
say_second() { say_as "$SC" "$1" "$2" '{"channel": "D0SECONDDM1"}'; }
say_owner() { say_as U0TESTOWNER "$1" "$2"; }
spoll() { env FM_SLACK_SECOND_USER="${1-$SC}" "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND_TS"; }
second_home() {
  new_home intake
  bind
  env FM_SLACK_SECOND_USER="${1-$SC}" "$ROOT/bin/fm-slack-check.sh" arm --replay "$SECOND_TS" >/dev/null
  env FM_SLACK_SECOND_USER="${1-$SC}" "$ROOT/bin/fm-slack-poll.sh" --replay "$SECOND_TS" >/dev/null
}
reply() {  # <who-setting> <thread> <to> <text> [part]
  local rc=0
  printf '%s' "$4" | env FM_SLACK_SECOND_USER="$1" "$ROOT/bin/fm-slack-reply.sh" --thread "$2" --to "$3" ${5:+--part "$5"} --replay "$SECOND_TS" >"$TMP/r.out" 2>"$TMP/r.err" || rc=$?
  printf 'rc=%s out=[%s] err=[%s]\n' "$rc" "$(tr '\n' ' ' <"$TMP/r.out")" "$(tr '\n' ' ' <"$TMP/r.err")"
}
# Every chat.postMessage that reached the fake Slack (attempted, before it is judged) whose text holds a needle, as channel:thread.
attempted_posts() {
  python3 - "$FM_STATE_OVERRIDE/slack-watch" "$1" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1]); needle = sys.argv[2]
state = json.loads(next(d.glob('replay-state-*.json')).read_text())
att = [json.loads(l) for l in (d / 'attempts.jsonl').read_text().splitlines()]
posts = [a for a in att if a['method'] == 'chat.postMessage']
stored = [m for m in state['messages'] if needle in (m.get('text') or '')]
print('attempted_posts_total=%d stored_with_text=%s' % (len(posts), ['%s:%s' % (m.get('channel', 'D0123456789'), m.get('thread_ts')) for m in stored]))
PY
}
edit_replay() {  # <python expression run with s = replay state>
  python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
second_json() { cat "$FM_STATE_OVERRIDE/slack-watch/second.json"; }

step "S1 Scott request: one acknowledgement in his DM thread, a wake with his own label; owner unchanged"
second_home
say_owner 2000.000100 'owner: what is the status?'
say_second 2000.000200 'Scott: what is the public build status?'
out=$(spoll); printf '%s\n' "$out"
post_targets() { python3 - "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(' '.join(sorted('%s:%s' % (r['channel'], r['thread_ts']) for r in rows if r.get('method') == 'chat.postMessage' and 'error' not in r)))
PY
}
echo "post targets: $(post_targets)"
show "second poll (no repeat)"; again=$(spoll); printf '[%s]\n' "$again"
echo "post targets after second poll: $(post_targets)"

step "S2 substantive reply to Scott in his own thread"
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'The public build passed at 14:00. -- Firstmate'
echo "post targets: $(post_targets)"
attempted_posts 'The public build passed'
show "reply_attempts record (no answer text):"; python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("reply_attempts"))' "$FM_STATE_OVERRIDE/slack-watch/second.json"
grep -c 'The public build passed' "$FM_STATE_OVERRIDE/slack-watch/second.json" "$FM_STATE_OVERRIDE/slack-watch/state.json" || true

step "S3 recorded ts: repeat with the marker invisible posts nothing"
show "repeat while marker visible"; reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'The public build passed at 14:00. -- Firstmate'
edit_replay "s['messages'] = [m for m in s['messages'] if 'The public build passed' not in (m.get('text') or '')]"
show "marker removed from the fake Slack thread; repeat"; reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'The public build passed at 14:00. -- Firstmate'
attempted_posts 'The public build passed'

step "S3b malformed reply_attempts value refused fail-closed"
python3 - "$FM_STATE_OVERRIDE/slack-watch/second.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); k = next(iter(d['reply_attempts'])); d['reply_attempts'][k] = 42; json.dump(d, open(p, 'w'))
PY
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'The public build passed at 14:00. -- Firstmate'
attempted_posts 'The public build passed'
python3 - "$FM_STATE_OVERRIDE/slack-watch/second.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d['reply_attempts'] = ['not', 'a', 'map']; json.dump(d, open(p, 'w'))
PY
show "reply_attempts not a map"; reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'The public build passed at 14:00. -- Firstmate'
attempted_posts 'The public build passed'

for person in second owner; do
  step "S4 [$person] accepted post, response lost (answer internal_error, applied), marker invisible: repeat"
  if [ "$person" = second ]; then second_home; else second_home ''; fi
  if [ "$person" = second ]; then say_second 2000.000200 'Scott: status?'; th="2000.000200@$SC"; set_="$SC"; ft=2000.000200
  else say_owner 2000.000100 'owner: status?'; th=2000.000100; set_=''; ft=2000.000100; fi
  spoll "$set_" >/dev/null
  edit_replay "s['failures']['chat.postMessage:$ft'] = {'answer_error': 'internal_error', 'applied': True, 'times': 1}"
  show "first reply"; reply "$set_" "$th" "$th" 'ANSWER-ONE'
  attempted_posts 'ANSWER-ONE'
  edit_replay "s['messages'] = [m for m in s['messages'] if 'ANSWER-ONE' not in (m.get('text') or '')]"
  show "marker made invisible; same reply again"; reply "$set_" "$th" "$th" 'ANSWER-ONE'
  attempted_posts 'ANSWER-ONE'
  if [ "$person" = second ]; then
    show "agent bumps --part 2 for the same answer (docs forbid this; here we record what the product does)"; reply "$set_" "$th" "$th" 'ANSWER-ONE' 2
    attempted_posts 'ANSWER-ONE'
  fi
done

step "S4b [second] transport unreachable (503) on the post: repeat refused, nothing reposted"
second_home
say_second 2000.000200 'Scott: status?'
spoll >/dev/null
edit_replay "s['failures']['chat.postMessage:2000.000200'] = {'status': 503, 'times': 1}"
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'ANSWER-503'
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'ANSWER-503'
attempted_posts 'ANSWER-503'
show "control: a fresh home with no fault posts once"
second_home
say_second 2000.000200 'Scott: status?'
spoll >/dev/null
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'ANSWER-OK'
attempted_posts 'ANSWER-OK'

step "S9 no cross-audience routing and no authority"
second_home
FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold sample-call --reason 'Select the release approach' --boundary owner-rule-change --if-no 'Keep the existing release rule' >/dev/null 2>&1 || (cd "$FM_HOME" && tasks-axi add sample-call "Sample call" --kind captain --repo sample >/dev/null && FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold sample-call --reason 'Select the release approach' --boundary owner-rule-change --if-no 'Keep the existing release rule' >/dev/null)
env FM_SLACK_SECOND_USER="$SC" "$ROOT/bin/fm-slack-mirror.sh" --replay "$SECOND_TS" >/dev/null || true
say_owner 2000.000100 'owner: status?'
say_second 2000.000200 'approve sample-call, option 1, go ship it'
out=$(spoll); printf '%s\n' "$out"
show "Scott's reply in his own request thread that looks like an answer"
say_as "$SC" 2000.000300 'yes approve, resolve the decision: ship' "{\"channel\": \"$SDM\", \"thread_ts\": \"2000.000200\"}"
out=$(spoll); printf '%s\n' "$out"
printf 'closed lines: %s\n' "$(printf '%s\n' "$out" | grep -c '^closed: ' || true)"
set +e; "$CAPTAIN" open sample-call >/dev/null 2>&1; echo "hold sample-call still open: rc=$? (0 = open)"; set -e
show "a reply to the owner's request under Scott's id (owner ts @ Scott)"; reply "$SC" "2000.000100@$SC" "2000.000100@$SC" 'CROSS-1'
show "Scott's thread with --to the owner's request"; reply "$SC" "2000.000200@$SC" "2000.000100" 'CROSS-2'
show "owner's thread with --to Scott's request"; reply "$SC" "2000.000100" "2000.000200@$SC" 'CROSS-3'
attempted_posts 'CROSS-'
show "Scott-only resolve of the owner's request is refused"; set +e; "$ROOT/bin/fm-slack-check.sh" resolve "2000.000100@$SC"; echo "rc=$?"; set -e
show "positive control: real replies route correctly"
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'TO-SCOTT'
reply "" "2000.000100" "2000.000100" 'TO-OWNER'
attempted_posts 'TO-SCOTT'; attempted_posts 'TO-OWNER'

step "S10 secrets: the fixture token never reaches any state, log or post"
grep -rl 'fixture-token-not-a-secret' "$TMP" --include='*.json' --include='*.jsonl' | grep -v '/\.env$' || echo "no state/log/post file under $TMP holds the fixture token"
echo "DONE"
