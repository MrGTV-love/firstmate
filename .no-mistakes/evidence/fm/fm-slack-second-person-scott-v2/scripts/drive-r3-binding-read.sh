#!/usr/bin/env bash
# Live driver (this round): real bin/fm-slack-*.sh entry points on disposable replay homes (hermetic fake Slack, FM_SLACK_NO_NETWORK=1).
# B1: no fresh opt-in binding yet -> Scott's request gets no post, no wake; after bind, it is posted once.
# B2: after reply_outcome_unknown, fm-slack-read.sh reads Scott's own thread (the documented recovery step) and writes/posts nothing.
# Usage: drive-r3-binding-read.sh <worktree>
set -uo pipefail
WT=${1:?worktree}
# shellcheck source=/dev/null
. "$WT/tests/fm-slack-watch-helpers.sh"
set +e
SC=U0SYNTHSEC1
T_SRC="$FIX/second-person/transcript.json"
step() { printf '\n### %s\n' "$*"; }
show() { printf '$ %s\n' "$*"; }
say_as() { python3 "$HELPER" owner-message "$(replay_file)" "$2" "$1" "$3" ${4:+"$4"}; }
edit_replay() { python3 - "$(replay_file)" "$1" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, 'w'))
PY
}
counts() { python3 - "$FM_STATE_OVERRIDE/slack-watch" "$1" <<'PY'
import json, sys, pathlib
d = pathlib.Path(sys.argv[1]); needle = sys.argv[2]
att = [json.loads(l) for l in (d / 'attempts.jsonl').read_text().splitlines()] if (d / 'attempts.jsonl').exists() else []
posts = [a for a in att if a['method'] == 'chat.postMessage']
dm_posts = [a for a in posts if a.get('channel') == 'D0SECONDDM1']
f = list(d.glob('replay-state-*.json'))
stored = [m for m in json.loads(f[0].read_text())['messages'] if needle in (m.get('text') or '')] if f else []
print('posts_total=%d posts_on_scott_dm=%d methods=%s stored_with=%d' % (len(posts), len(dm_posts), sorted({a['method'] for a in att}), len(stored)))
PY
}
reply() {
  local rc=0
  printf '%s' "$4" | env FM_SLACK_SECOND_USER="$1" "$ROOT/bin/fm-slack-reply.sh" --thread "$2" --to "$3" --replay "$T_SRC" >"$TMP/r.out" 2>"$TMP/r.err" || rc=$?
  printf 'rc=%s out=[%s] err=[%s]\n' "$rc" "$(tr '\n' ' ' <"$TMP/r.out")" "$(tr '\n' ' ' <"$TMP/r.err")"
}

step "B1 opt-in binding removed: Scott's request gets no post and no wake until a fresh bind; then exactly once"
new_home intake
show "arm and first poll while bound (fixture home is bound)"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T_SRC" >/dev/null 2>&1; echo "arm rc=$?"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >/dev/null 2>&1; echo "poll rc=$?"
counts 'question'
show "unbind slack-dm"
"$CAPTAIN" unbind slack-dm >"$TMP/u.out" 2>&1; echo "unbind rc=$? out=[$(tr '\n' ' ' <"$TMP/u.out")]"
"$CAPTAIN" binding slack-dm; echo "binding lookup rc=$?"
say_as "$SC" 2000.000200 'Scott: unbound question?' '{"channel": "D0SECONDDM1"}'
show "poll, check-second and owner check while unbound, after Scott's request"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >"$TMP/p.out" 2>"$TMP/p.err"; echo "poll rc=$? out=[$(tr '\n' ' ' <"$TMP/p.out")] err=[$(tr '\n' ' ' <"$TMP/p.err")]"
env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP=b.1 "$ROOT/bin/fm-slack-check.sh" check --replay "$T_SRC" >"$TMP/c.out" 2>"$TMP/c.err"; echo "check rc=$? out=[$(tr '\n' ' ' <"$TMP/c.out")] err=[$(tr '\n' ' ' <"$TMP/c.err")]"
env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP=b.1 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T_SRC" >"$TMP/c.out" 2>"$TMP/c.err"; echo "check-second rc=$? out=[$(tr '\n' ' ' <"$TMP/c.out")] err=[$(tr '\n' ' ' <"$TMP/c.err")]"
counts 'unbound question'
show "reply attempt while unbound"
reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'UNBOUND-ANSWER'
counts 'UNBOUND-ANSWER'
show "fresh bind, then check-second and poll"
bind; echo "bind rc=$?"
env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP=b.2 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T_SRC" >"$TMP/c.out" 2>"$TMP/c.err"; echo "check-second rc=$? out=[$(tr '\n' ' ' <"$TMP/c.out")] err=[$(tr '\n' ' ' <"$TMP/c.err")]"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >"$TMP/p.out" 2>"$TMP/p.err"; echo "poll rc=$? out=[$(tr '\n' ' ' <"$TMP/p.out")] err=[$(tr '\n' ' ' <"$TMP/p.err")]"
counts 'unbound question'
show "again (no repeat)"
env FM_SLACK_SECOND_USER=$SC FM_CHECK_SWEEP=b.3 "$ROOT/bin/fm-slack-check.sh" check-second --replay "$T_SRC" >"$TMP/c.out" 2>"$TMP/c.err"; echo "check-second rc=$? out=[$(tr '\n' ' ' <"$TMP/c.out")]"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >"$TMP/p.out" 2>"$TMP/p.err"; echo "poll rc=$? out=[$(tr '\n' ' ' <"$TMP/p.out")]"
counts 'unbound question'
python3 - "$FM_STATE_OVERRIDE/slack-watch/attempts.jsonl" <<'PY2'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print('acks posted in thread 2000.000200 on Scott DM:', sum(1 for r in rows if r['method'] == 'chat.postMessage' and r.get('channel') == 'D0SECONDDM1' and r.get('thread_ts') == '2000.000200'))
PY2

step "B2 after reply_outcome_unknown, fm-slack-read.sh reads Scott's own thread and posts nothing"
new_home intake
bind
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-check.sh" arm --replay "$T_SRC" >/dev/null
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >/dev/null
say_as U0TESTOWNER 2000.000100 'OWNER-PRIVATE owner status?'
say_as "$SC" 2000.000200 'Scott: what is the build?' '{"channel": "D0SECONDDM1"}'
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-poll.sh" --replay "$T_SRC" >/dev/null
edit_replay "s['failures']['chat.postMessage:2000.000200'] = {'answer_error': 'internal_error', 'applied': True, 'times': 1}"
show "first reply (response lost)"; reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'ANSWER-ONE'
edit_replay "s['messages'] = [m for m in s['messages'] if 'ANSWER-ONE' not in (m.get('text') or '')]"
show "same reply again"; reply "$SC" "2000.000200@$SC" "2000.000200@$SC" 'ANSWER-ONE'
before=$(counts ANSWER-ONE)
show "fm-slack-read.sh --thread 2000.000200@$SC"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-read.sh" --thread "2000.000200@$SC" --replay "$T_SRC" >"$TMP/rd.out" 2>"$TMP/rd.err"; echo "read rc=$?"; sed 's/^/  | /' "$TMP/rd.out"; echo "  err=[$(tr '\n' ' ' <"$TMP/rd.err")]"
grep -c OWNER-PRIVATE "$TMP/rd.out" | sed 's/^/owner text lines in read output: /'
echo "before read: $before"; echo "after read:  $(counts ANSWER-ONE)"
show "adversarial: Scott's id on the owner's thread"
env FM_SLACK_SECOND_USER=$SC "$ROOT/bin/fm-slack-read.sh" --thread "2000.000100@$SC" --replay "$T_SRC" >"$TMP/rd.out" 2>"$TMP/rd.err"; echo "read rc=$? out=[$(tr '\n' ' ' <"$TMP/rd.out")] err=[$(tr '\n' ' ' <"$TMP/rd.err")]"
echo DONE
