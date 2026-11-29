#!/usr/bin/env bash
# Live driver 2: real bin/fm-slack-check.sh check / check-second, poll and mirror on disposable replay homes (hermetic fake Slack).
# Usage: drive-checks.sh <worktree>
set -euo pipefail
WT=${1:?worktree}
# shellcheck source=/dev/null
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1
SDM=D0SECONDDM1
OTHER=U0OTHER00001
step() { printf '\n### %s\n' "$*"; }
show() { printf '$ %s\n' "$*"; }
# Each home gets its own copy of the second-person transcript (so a member can be added without touching the fixture).
fresh() {  # [cap] [setting]
  new_home intake "${1:-20}"
  T="$HOME_DIR/transcript.json"
  python3 - "$FIX/second-person/transcript.json" "$T" "$OTHER" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d['dms'][sys.argv[3]] = 'D0OTHERDM01'; d['users'][sys.argv[3]] = {'is_bot': False}
json.dump(d, open(sys.argv[2], 'w'))
PY
  bind
  env FM_SLACK_SECOND_USER="${2-$SC}" "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
  env FM_SLACK_SECOND_USER="${2-$SC}" "$ROOT/bin/fm-slack-poll.sh" --replay "$T" >/dev/null
  SWEEP=0
}
say_as() { python3 "$HELPER" owner-message "$(replay_file)" "$2" "$1" "$3" ${4:+"$4"}; }
say_second() { say_as "$SC" "$1" "$2" '{"channel": "D0SECONDDM1"}'; }
say_owner() { say_as U0TESTOWNER "$1" "$2"; }
poll_() { env FM_SLACK_SECOND_USER="${1-$SC}" "$ROOT/bin/fm-slack-poll.sh" --replay "$T"; }
chk() {  # <check|check-second> <setting> [extra env...]: one standing check run as the watcher runs it, in sweep $SWEEP
  local action=$1 setting=$2; shift 2
  env FM_SLACK_SECOND_USER="$setting" FM_CHECK_SWEEP="lab.$SWEEP" "$@" "$ROOT/bin/fm-slack-check.sh" "$action" --replay "$T" 2>"$TMP/chk.err" || echo "[rc=$?]"
}
newsweep() { SWEEP=$((SWEEP + 1)); }
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
reply() {  # <setting> <thread> <to> <text>
  local rc=0
  printf '%s' "$4" | env FM_SLACK_SECOND_USER="$1" "$ROOT/bin/fm-slack-reply.sh" --thread "$2" --to "$3" --replay "$T" >"$TMP/r.out" 2>"$TMP/r.err" || rc=$?
  printf 'rc=%s out=[%s] err=[%s]\n' "$rc" "$(tr '\n' ' ' <"$TMP/r.out")" "$(tr '\n' ' ' <"$TMP/r.err")"
}
posts_with() { python3 - "$FM_STATE_OVERRIDE/slack-watch" "$1" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1]); s = json.loads(next(d.glob('replay-state-*.json')).read_text())
att = sum(1 for l in (d / 'attempts.jsonl').read_text().splitlines() if json.loads(l)['method'] == 'chat.postMessage')
print('attempted_posts_total=%d stored=%s' % (att, ['%s:%s' % (m.get('channel', 'D0123456789'), m.get('thread_ts')) for m in s['messages'] if sys.argv[2] in (m.get('text') or '')]))
PY
}
their_calls() {  # calls that name their DM (attempts) plus DM opens for their id (outbound)
  python3 - "$FM_STATE_OVERRIDE/slack-watch" "$SC" "$SDM" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1])
a = [json.loads(l) for l in (d / 'attempts.jsonl').read_text().splitlines()]
o = [json.loads(l) for l in (d / 'outbound.jsonl').read_text().splitlines()]
print('calls_on_their_dm=%d opens_for_them=%d total_attempts=%d' % (sum(1 for r in a if r.get('channel') == sys.argv[3]),
      sum(1 for r in o if r['method'] == 'conversations.open' and r.get('recipient') == sys.argv[2]), len(a)))
PY
}

step "SECOND-4 the owner's wake is the same bytes with Scott configured and not"
fresh 20 "$SC"; say_owner 2000.000100 'the same owner words'; with=$(poll_ "$SC")
fresh 20 ''; say_owner 2000.000100 'the same owner words'; without=$(poll_ '')
printf 'with:    %s\nwithout: %s\n' "$with" "$without"
[ "$with" = "$without" ] && echo "IDENTICAL" || echo "DIFFERENT"

for variant in same-author replaced opted-out; do
  step "S6 [$variant] a queued (never emitted) follow-up of Scott's"
  fresh 20 "$SC"
  say_second 2000.000200 'Scott: what is the public build status?'
  poll_ >/dev/null
  say_as "$SC" 2000.000300 'and the next build?' '{"channel": "D0SECONDDM1", "thread_ts": "2000.000200"}'
  set +e; out=$(env FM_SLACK_SECOND_USER="$SC" FM_SLACK_FAULT=after-cursor "$ROOT/bin/fm-slack-poll.sh" --replay "$T" 2>&1); rc=$?; set -e
  echo "poll stopped after the cursor: rc=$rc; follow-up lines printed: $(printf '%s\n' "$out" | grep -c 'slack follow-up' || true)"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("their outbox:", d.get("outbox")); print("followup rows:", {k:{kk:vv for kk,vv in v.items() if kk!="reply"} for k,v in (d.get("followup_rows") or {}).items()} if isinstance(d.get("followup_rows"),dict) else "")' "$FM_STATE_OVERRIDE/slack-watch/second.json"
  show "answer the queued follow-up before it was emitted"; reply "$SC" "2000.000200@$SC" 2000.000300 'IT-PASSED'
  case $variant in same-author) setting=$SC ;; replaced) setting=$OTHER ;; opted-out) setting='' ;; esac
  newsweep
  show "standing checks (event output) with FM_SLACK_SECOND_USER=[$setting]"
  o1=$(chk check "$setting" FM_CHECK_EVENT_OUTPUT=1); o2=$(chk check-second "$setting" FM_CHECK_EVENT_OUTPUT=1)
  printf '%s\n%s\n' "$o1" "$o2" | sed 's/^/  /'
  echo "follow-up emitted this sweep: $(printf '%s\n%s\n' "$o1" "$o2" | grep -c 'and the next build?' || true)"
  newsweep; show "next sweep with Scott configured again"
  o3=$(chk check "$SC" FM_CHECK_EVENT_OUTPUT=1); o4=$(chk check-second "$SC" FM_CHECK_EVENT_OUTPUT=1)
  echo "follow-up emitted next sweep: $(printf '%s\n%s\n' "$o3" "$o4" | grep -c 'and the next build?' || true)"
  show "answer the follow-up now"; reply "$SC" "2000.000200@$SC" 2000.000300 'IT-PASSED'
  posts_with 'IT-PASSED'
done

step "S7 (R4) the slacksecond check never ends an owner failure episode"
for between in yes control; do
  fresh 20 "$SC"
  edit_replay "s['failures']['conversations.history'] = {'status': 503}"
  newsweep; a=$(chk check "$SC")
  edit_replay "s['failures'].pop('conversations.history', None)"
  if [ $between = yes ]; then b=$(chk check-second "$SC"); else b=''; fi
  edit_replay "s['failures']['conversations.history'] = {'status': 503}"
  newsweep; c=$(chk check "$SC")
  edit_replay "s['failures'].pop('conversations.history', None)"
  echo "[$between slacksecond between] owner check 1: [$a] slacksecond: [$b] owner check 2: [$c]"
  echo "  failure lines across the owner checks: $(printf '%s\n%s\n' "$a" "$c" | grep -c 'slack: transport failure' || true)"
  if [ $between = control ]; then
    show "positive control: a healthy owner check ends the episode; the next failure prints again"
    newsweep; chk check "$SC" >/dev/null
    edit_replay "s['failures']['conversations.history'] = {'status': 503}"
    newsweep; d=$(chk check "$SC"); edit_replay "s['failures'].pop('conversations.history', None)"
    echo "  after a healthy owner check, failure again: [$d]"
  fi
done

step "S8 (R5) owner check and mirror with the owner journal's channel lost make no call of Scott's"
for command in check mirror; do
  fresh 20 "$SC"
  python3 - "$FM_STATE_OVERRIDE/slack-watch/state.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d.pop('channel', None); json.dump(d, open(p, 'w'))
PY
  before=$(their_calls)
  newsweep
  if [ $command = check ]; then chk check "$SC" >/dev/null; else env FM_SLACK_SECOND_USER="$SC" "$ROOT/bin/fm-slack-mirror.sh" --replay "$T" >/dev/null 2>&1 || echo "[mirror rc=$?]"; fi
  after=$(their_calls)
  echo "[$command] before: $before"
  echo "[$command] after:  $after"
  echo "[$command] owner channel restored: $(jq -r '.channel' "$FM_STATE_OVERRIDE/slack-watch/state.json")"
  chk check-second "$SC" >/dev/null
  echo "[$command] positive control, after their own check: $(their_calls)"
done

cap_one() {  # <failing side: owner|second>
  local failing=$1 n
  fresh 1 "$SC"
  for n in 1 2 3 4 5 6 7 8; do
    say_owner "2001.00010$n" "owner request $n"
    say_second "2001.00020$n" "Scott request $n"
  done
  printf 'sweep | owner wakes | Scott wakes | fault\n'
  for k in 0 1 2 3 4 5 6; do
    newsweep
    fault=none
    if [ "$k" -ge 1 ] && [ "$failing" = owner ]; then edit_replay "s['failures']['conversations.history'] = {'status': 503}"; fault='owner history 503'; fi
    o=$(chk check "$SC")
    edit_replay "s['failures'].pop('conversations.history', None)"
    if [ "$k" -ge 1 ] && [ "$failing" = second ]; then edit_replay "s['failures']['conversations.history'] = {'status': 503}"; fault='Scott history 503'; fi
    s=$(chk check-second "$SC")
    edit_replay "s['failures'].pop('conversations.history', None)"
    printf '%s | %s | %s | %s\n' "$k" "$(printf '%s\n' "$o" | grep -o 'request 2001\.[0-9]* from U0TESTOWNER' | sed 's/ from.*//;s/request //' | tr '\n' ' ')" \
      "$(printf '%s\n' "$s" | grep -o "request 2001\.[0-9]* from $SC" | sed 's/ from.*//;s/request //' | tr '\n' ' ')" "$fault"
  done
}
step "S11a cap 1, both sides waiting, the owner's history read fails every sweep after the first"
cap_one owner
step "S11b cap 1, both sides waiting, Scott's history read fails every sweep after the first"
cap_one second

step "S10 secrets: the fixture token never reaches any state, log or post"
grep -rl 'fixture-token-not-a-secret' "$TMP" --include='*.json' --include='*.jsonl' --include='*.out' || echo "no json/jsonl file under $TMP holds the fixture token"
echo DONE
