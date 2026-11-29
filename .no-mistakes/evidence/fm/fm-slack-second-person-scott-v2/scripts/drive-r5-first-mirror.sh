# Live R5: a first mirror before arm (no owner journal, so no 'channel') makes no call of the second person's; arm then opens both windows.
set -euo pipefail
WT=$1
. "$WT/tests/fm-slack-watch-helpers.sh"
SC=U0SYNTHSEC1; SDM=D0SECONDDM1
calls() { python3 - "$FM_STATE_OVERRIDE/slack-watch" "$SC" "$SDM" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1])
a = [json.loads(l) for l in (d / 'attempts.jsonl').read_text().splitlines()] if (d / 'attempts.jsonl').exists() else []
o = [json.loads(l) for l in (d / 'outbound.jsonl').read_text().splitlines()] if (d / 'outbound.jsonl').exists() else []
print('total_attempts=%d calls_on_their_dm=%d opens_for_them=%d opens_for_owner=%d methods=%s' % (len(a), sum(1 for r in a if r.get('channel') == sys.argv[3]),
      sum(1 for r in o if r['method'] == 'conversations.open' and r.get('recipient') == sys.argv[2]),
      sum(1 for r in o if r['method'] == 'conversations.open' and r.get('recipient') == 'U0TESTOWNER'), sorted({r['method'] for r in a})))
PY
}
for fixture in mirror second-person; do
  new_home "$( [ $fixture = mirror ] && echo mirror || echo intake )" 20
  T="$HOME_DIR/transcript.json"
  python3 - "$FIX/$fixture/transcript.json" "$T" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d.setdefault('dms', {})['U0SYNTHSEC1'] = 'D0SECONDDM1'; d.setdefault('dms', {}).setdefault('U0TESTOWNER', d.get('channel', 'D0123456789')); d.setdefault('users', {})['U0SYNTHSEC1'] = {'is_bot': False}
json.dump(d, open(sys.argv[2], 'w'))
PY
  bind
  echo "== fixture $fixture: first mirror before arm, FM_SLACK_SECOND_USER=$SC (no owner journal yet)"
  set +e; env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-mirror.sh" --replay "$T" >"$TMP/m.out" 2>"$TMP/m.err"; echo "mirror rc=$?"; set -e
  echo "mirror stdout lines=$(wc -l <"$TMP/m.out" | tr -d ' ') stderr=[$(tr '\n' ' ' <"$TMP/m.err")]"
  echo "owner journal channel now: $(jq -r '.channel // "none"' "$FM_STATE_OVERRIDE/slack-watch/state.json" 2>/dev/null || echo no-journal)"
  echo "after mirror: $(calls)"
  env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T" >/dev/null
  echo "positive control, after arm: $(calls)"
done
