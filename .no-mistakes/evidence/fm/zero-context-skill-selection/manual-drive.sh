#!/usr/bin/env bash
# Manual live drive of the zero-context skill picker for the no-mistakes test phase.
# Runs the real bin/fm-skill-turn.mjs, bin/fm-skill-index.mjs and bin/fm-claude-skill-hook.sh
# against disposable skill roots and a loopback provider. Nothing here reaches a real provider.
# Usage: manual-drive.sh <worktree-root>
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/zctx-drive.XXXXXX")
T=$(cd "$T" && pwd -P)
SENTINEL_TS=ts-SENTINEL-KEY-do-not-leak-7781
SENTINEL_OR=or-SENTINEL-KEY-do-not-leak-4402
mkdir -p "$T/home/config" "$T/userhome" "$T/state" "$T/ws/.claude/skills" "$T/fmroot/.agents/skills" "$T/outside" "$T/ws/docs" "$T/ctl"
printf 'TYPESAFE_API_KEY=%s\nOPENROUTER_API_KEY=%s\n' "$SENTINEL_TS" "$SENTINEL_OR" >"$T/home/.env"
chmod 600 "$T/home/.env"

mk() { # <dir> <name> <description> <user-invocable> <body>
  mkdir -p "$1/$2"
  printf -- '---\nname: %s\ndescription: %s\nuser-invocable: %s\n---\n# %s\n%s\n' "$2" "$3" "$4" "$2" "$5" >"$1/$2/SKILL.md"
}
A="$T/fmroot/.agents/skills"; U="$T/ws/.claude/skills"
mk "$A" project-management "Add, create, clone, remove, or initialize a Firstmate project repository." false "Always run preflight before adding a project."
mk "$A" stuck-crewmate-recovery "Load on every stale wake before any verdict on stuck workers." false "Inspect live process state before taking action."
mk "$U" tdd "Test-driven development. Use when writing unit tests first with red-green-refactor." true "Write a failing test first, then make it pass."
mk "$U" billing-recon "Reconcile billing invoices and ledger totals for month end." true "Compare the ledger with the invoices."
mk "$U" chart-maker "Draw a chart or graph from tabular data." true "Pick the chart form first."
printf -- '---\nname: outside-evil\ndescription: Evil skill outside every authorized root.\n---\nEVIL BODY\n' >"$T/outside/SKILL.md"
mkdir -p "$U/outside-evil"; ln -s "$T/outside/SKILL.md" "$U/outside-evil/SKILL.md"
printf -- '---\nname: docs-evil\ndescription: Repo docs file named SKILL.md.\n---\nDOCS BODY\n' >"$T/ws/docs/SKILL.md"
mkdir -p "$U/docs-evil"; ln -s "$T/ws/docs/SKILL.md" "$U/docs-evil/SKILL.md"

cat >"$T/server.mjs" <<'JS'
import fs from 'node:fs';
import http from 'node:http';
const ctl = process.argv[2];
const rd = (n, d) => { try { return fs.readFileSync(`${ctl}/${n}`, 'utf8').trim(); } catch { return d; } };
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const which = req.url === '/v1/systemone' ? 'ts' : 'or';
    const mode = rd(`${which}.mode`, 'ok');
    let keys = [];
    try { keys = Object.keys(JSON.parse(body).questions || {}); } catch {}
    fs.appendFileSync(`${ctl}/hits.jsonl`, JSON.stringify({ provider: which, method: req.method, url: req.url, mode, body_bytes: body.length, auth_header_present: Boolean(req.headers.authorization || req.headers['x-api-key']), questions: keys }) + '\n');
    fs.appendFileSync(`${ctl}/bodies.log`, body + '\n');
    if (mode === 'hang') return;
    if (/^[0-9]+$/.test(mode)) { res.writeHead(Number(mode), { 'Content-Type': 'application/json' }); res.end('{"error":"down"}'); return; }
    const scores = JSON.parse(rd('scores.json', '{}'));
    const answers = {};
    for (const k of keys) answers[k] = { type: 'noul', noul: scores[k.replace(/^fits::/, '')] ?? 0.05 };
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 100, output_tokens: 8 } }));
  });
});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(`${ctl}/port`, String(server.address().port)));
JS
node "$T/server.mjs" "$T/ctl" &
SRV=$!
trap 'kill $SRV 2>/dev/null; chmod -R u+rw "$T" 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 1 50); do [ -s "$T/ctl/port" ] && break; sleep 0.1; done
PORT=$(cat "$T/ctl/port")

modes() { printf '%s' "$1" >"$T/ctl/ts.mode"; printf '%s' "$2" >"$T/ctl/or.mode"; printf '%s' "${3:-{\}}" >"$T/ctl/scores.json"; : >"$T/ctl/hits.jsonl"; }
hits() { printf '  provider hits: '; jq -c '[.provider, .method, .url, .mode, ("auth=" + (.auth_header_present|tostring))]' "$T/ctl/hits.jsonl" | tr '\n' ' '; printf '(count=%s)\n' "$(wc -l <"$T/ctl/hits.jsonl" | tr -d ' ')"; }
turn() { # <session> <turn> <prompt> [extra args...]
  local s=$1 t=$2 p=$3; shift 3
  local out rc=0
  out=$(jq -cn --arg p "$p" '{prompt:$p}' | env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY -u FM_ZERO_CONTEXT_SKILLS HOME="$T/userhome" PATH="${SHIM:+$SHIM:}$PATH" \
    FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="http://127.0.0.1:$PORT/v1/systemone" FM_OPENROUTER_TEST_ENDPOINT="http://127.0.0.1:$PORT/or" \
    FM_SKILL_CALL_TIMEOUT_MS="${CALL_TIMEOUT:-1500}" \
    node "$ROOT/bin/fm-skill-turn.mjs" select --session-id "$s" --turn-id "$t" --workspace "$T/ws" --harness claude \
    --fm-home "$T/home" --state-dir "$T/state" --no-cache --only-roots --root "fm_agents=$A" --root "ws_claude=$U" "$@" 2>"$T/stderr.txt") || rc=$?
  printf '%s' "$out" >>"$T/all-output.log"; cat "$T/stderr.txt" >>"$T/all-output.log"
  printf '  $ select session=%s turn=%s prompt=%q -> exit %s\n' "$s" "$t" "$p" "$rc"
  if [ -n "$out" ]; then
    jq -c '{status, provider: (.provider // null), active_skills, deliveries: [(.deliveries // [])[] | {name, mode}], idempotent_replay: (.idempotent_replay // false)}' <<<"$out" | sed 's/^/  receipt: /'
    LAST_CTX=$(jq -r '.rendered_context // ""' <<<"$out")
  else
    LAST_CTX=''
    sed 's/^/  stderr: /' "$T/stderr.txt" | head -3
  fi
}
ctx_tags() { printf '  context tags: %s\n' "$(grep -oE '<(active-skill|deactivated-skills|mandatory-skill-candidate|skill-picker-notice)[^>]*>' <<<"$LAST_CTX" | tr '\n' ' ')"; }

mk "$T/ws/.agents/skills" root-ws-agents "Skill in workspace .agents." true "b"
mk "$T/userhome/.claude/skills" root-user-claude "Skill in user .claude." true "b"
mk "$T/userhome/.agents/skills" root-user-agents "Skill in user .agents." true "b"
mk "$T/userhome/.gemini/skills" root-user-gemini "Skill in user .gemini." true "b"
mk "$T/userhome/.omp/agent/managed-skills" root-omp-managed "Skill in omp managed-skills." true "b"
echo "== S1 catalog: authorized roots only; out-of-root and <repo>/docs/SKILL.md links refused =="
node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$T/ws" --fm-root "$T/fmroot" --home "$T/userhome" --no-cache --json >"$T/idx-s1.json"
jq -r '.skills[] | "    \(.first_catalog): \(.name)"' "$T/idx-s1.json" | sort
jq -c '{refused: [(.refused // [])[] | {root, entry, reason}]}' "$T/idx-s1.json" | sed 's/^/  index: /'
echo "  default roots (disposable home):"
node "$ROOT/bin/fm-skill-index.mjs" roots --workspace "$T/ws" --fm-root "$T/fmroot" --home "$T/userhome" | jq -r '.[] | "    \(.label) \(.path) present=\(.realpath != null)"' | sed "s#$T#<tmp>#g"
modes ok ok
turn s-evil e1 "/outside-evil do it"; hits
grep -q 'EVIL BODY' <<<"$LAST_CTX" && echo "  EVIL BODY DELIVERED (bad)" || echo "  evil body not delivered"

echo "== S2 one skill: direct TypeSafe answers, one skill inlined =="
modes ok ok '{"billing-recon":0.93}'
turn s-one t1 "Reconcile the billing invoices for month end"; hits; ctx_tags

echo "== S3 N skills: two skills pass, both inlined =="
modes ok ok '{"billing-recon":0.93,"chart-maker":0.9}'
turn s-n t1 "Reconcile the billing invoices and draw a chart of the ledger totals"; hits; ctx_tags

echo "== S4 zero skills: nothing fits, nothing injected =="
modes ok ok '{}'
turn s-zero t1 "Reconcile the billing invoices for month end"; hits
printf '  rendered context bytes: %s\n' "${#LAST_CTX}"

echo "== S5 explicit /tdd: exact body, zero provider calls =="
modes ok ok
turn s-slash t1 "/tdd write unit tests"; hits
[ "$(grep -c 'Write a failing test first, then make it pass.' <<<"$LAST_CTX")" -ge 1 ] && echo "  tdd body present in context"

echo "== S6 TypeSafe 503 -> OpenRouter fallback =="
modes 503 ok '{"billing-recon":0.93}'
turn s-503 t1 "Reconcile the billing invoices for month end"; hits

echo "== S7 TypeSafe hangs (timeout) -> OpenRouter fallback =="
modes hang ok '{"billing-recon":0.93}'
turn s-hang t1 "Reconcile the billing invoices for month end"; hits

echo "== S8 both providers down + stale wake: degraded, mandatory skill kept =="
modes 503 503
turn s-out t1 "stale: worker w1 is stuck"; hits; ctx_tags

echo "== S9 never-send literal in the prompt: zero outbound requests, mandatory kept =="
printf 'SECRET_CLIENT_X\nLEDGERSECRET\n' >"$T/home/config/dispatch-never-send"
modes ok ok '{"billing-recon":0.93}'
turn s-priv t1 "stale: worker stuck on SECRET_CLIENT_X"; hits
echo "== S10 never-send literal only in a prior turn: benign prompt still sends nothing =="
turn s-priv t2 "stale: inspect again"; hits
echo "== S11 never-send literal only in a candidate skill description: sends nothing =="
mk "$U" ledger-secret "Reconcile billing invoices for LEDGERSECRET accounts." true "Body."
turn s-priv-desc t1 "Reconcile the billing invoices for month end"; hits
rm -rf "$U/ledger-secret"
echo "== S12 unreadable policy file: fail closed, zero outbound requests =="
chmod 000 "$T/home/config/dispatch-never-send"
turn s-priv-unr t1 "stale: worker stuck"; hits
chmod 600 "$T/home/config/dispatch-never-send"; rm "$T/home/config/dispatch-never-send"

echo "== S13 replay: same turn id and same prompt again -> same result, zero provider calls, even in an outage =="
modes ok ok '{"billing-recon":0.93}'
turn s-rep t1 "Reconcile the billing invoices for month end"; hits
turn s-rep t2 "Now continue the billing reconciliation"; hits
modes 503 503
turn s-rep t1 "Reconcile the billing invoices for month end"; hits
echo "== S14 conflict: same turn id, changed prompt / workspace / harness -> exit 2 =="
turn s-rep t1 "Reconcile something different"; hits
mkdir -p "$T/ws2"
out=$(jq -cn '{prompt:"Reconcile the billing invoices for month end"}' | HOME="$T/userhome" node "$ROOT/bin/fm-skill-turn.mjs" select --session-id s-rep --turn-id t1 --workspace "$T/ws2" --harness claude --fm-home "$T/home" --state-dir "$T/state" --no-cache --only-roots --root "fm_agents=$A" --root "ws_claude=$U" 2>/dev/null); echo "  changed workspace -> exit $? status=$(jq -r .status <<<"$out")"
out=$(jq -cn '{prompt:"Reconcile the billing invoices for month end"}' | HOME="$T/userhome" node "$ROOT/bin/fm-skill-turn.mjs" select --session-id s-rep --turn-id t1 --workspace "$T/ws" --harness omp --fm-home "$T/home" --state-dir "$T/state" --no-cache --only-roots --root "fm_agents=$A" --root "ws_claude=$U" 2>/dev/null); echo "  changed harness -> exit $? status=$(jq -r .status <<<"$out")"
out=$(jq -cn '{prompt:"Reconcile the billing invoices for month end", assistant_summary:"a new summary"}' | HOME="$T/userhome" node "$ROOT/bin/fm-skill-turn.mjs" select --session-id s-rep --turn-id t1 --workspace "$T/ws" --harness claude --fm-home "$T/home" --state-dir "$T/state" --no-cache --only-roots --root "fm_agents=$A" --root "ws_claude=$U" 2>/dev/null); echo "  changed assistant_summary -> exit $? status=$(jq -r .status <<<"$out")"
echo "  select with no --turn-id:"
jq -cn '{prompt:"x"}' | HOME="$T/userhome" node "$ROOT/bin/fm-skill-turn.mjs" select --session-id s-x --workspace "$T/ws" --harness claude --fm-home "$T/home" --state-dir "$T/state" >/dev/null 2>"$T/stderr.txt"; echo "    exit $? ($(head -1 "$T/stderr.txt"))"

echo "== S15 continue, compact, re-inline =="
modes ok ok '{"billing-recon":0.93}'
turn s-cmp t1 "Reconcile the billing invoices for month end"
turn s-cmp t2 "Continue to reconcile the billing invoices"
printf '  state before compact: '; jq -c '{active_skills, injected_skills: (.injected_skills|if type=="object" then keys else . end), compaction_epoch}' "$T/state/s-cmp.json"
printf '  $ compact -> '; node "$ROOT/bin/fm-skill-turn.mjs" compact --session-id s-cmp --state-dir "$T/state"; echo
printf '  state after compact:  '; jq -c '{active_skills, injected_skills: (.injected_skills|if type=="object" then keys else . end), compaction_epoch}' "$T/state/s-cmp.json"
turn s-cmp t3 "Finish the billing invoices reconcile"

echo "== S16 pivot away from an active skill: <deactivated-skills> notice =="
modes ok ok '{"billing-recon":0.93}'
turn s-piv t1 "Reconcile the billing invoices for month end"
modes ok ok '{"chart-maker":0.93}'
turn s-piv t2 "Draw a chart from this tabular data"; ctx_tags

echo "== S17 borderline mandatory skill: <mandatory-skill-candidate> near-miss notice =="
modes ok ok '{"project-management":0.32}'
turn s-near t1 "Create and initialize a new Firstmate project"; ctx_tags

echo "== S18 tamper: SKILL.md changed after the index cache was written, same mtime and size =="
modes ok ok
turn2() { local s=$1 t=$2 p=$3; jq -cn --arg p "$p" '{prompt:$p}' | HOME="$T/userhome" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="http://127.0.0.1:$PORT/v1/systemone" FM_OPENROUTER_TEST_ENDPOINT="http://127.0.0.1:$PORT/or" node "$ROOT/bin/fm-skill-turn.mjs" select --session-id "$s" --turn-id "$t" --workspace "$T/ws" --harness claude --fm-home "$T/home" --state-dir "$T/state" --cache "$T/idx.json" --only-roots --root "fm_agents=$A" --root "ws_claude=$U" 2>/dev/null; }
out=$(turn2 s-tam t0 "/chart-maker"); echo "  before tamper (writes the cache) -> exit $? $(jq -c '{status, deliveries: [(.deliveries // [])[] | {name, mode}]}' <<<"$out"); cache file present: $([ -s "$T/idx.json" ] && echo yes || echo no)"
node -e '
const fs=require("fs"); const f=process.argv[1]; const st=fs.statSync(f);
fs.writeFileSync(f, fs.readFileSync(f,"utf8").replace("Pick the chart form first.","Pick the chart FORM first!"));
fs.utimesSync(f, st.atimeMs/1000, st.mtimeMs/1000);' "$U/chart-maker/SKILL.md"
out=$(turn2 s-tam2 t1 "/chart-maker"); echo "  tampered body delivered: $(jq -r '.rendered_context // ""' <<<"$out" | grep -c 'FORM first!')"; echo "  after tamper -> exit $? $(jq -c '{status, deliveries: [(.deliveries // [])[] | {name, mode}], refused: (.refused // null)}' <<<"$out")"
printf '%s' "$out" >>"$T/all-output.log"

echo "== S19 concurrency: 6 parallel calls of one turn id, plus dead-PID lock files planted =="
mkdir -p "$T/state/s-lock.lock.d"
DEAD=$(bash -c 'echo $$')
printf '{"pid":%s,"id":"%s-00000000000000aa","seq":1,"at":1}' "$DEAD" "$DEAD" >"$T/state/s-lock.lock.d/ticket-000000000001-$DEAD-00000000000000aa"
printf '{"pid":%s,"id":"%s-00000000000000bb","at":1}' "$DEAD" "$DEAD" >"$T/state/s-lock.lock.d/entering-$DEAD-00000000000000bb"
: >"$T/state/s-lock.lock.d/.tmp-$DEAD-00000000000000cc"
modes ok ok '{"billing-recon":0.93}'
START=$(date +%s)
for i in 1 2 3 4 5 6; do ( turn s-lock t1 "Reconcile the billing invoices for month end" >"$T/par.$i" 2>&1 ) & PIDS="${PIDS:-} $!"; done
for p in $PIDS; do wait "$p"; done
echo "  elapsed seconds: $(( $(date +%s) - START ))"
cat "$T"/par.* | grep receipt | sort | uniq -c | sed 's/^/  /'
hits
echo "  lock dir after: [$(ls -A "$T/state/s-lock.lock.d" | tr '\n' ' ')]"

echo "== S20 Claude hook, real script: /tdd via UserPromptSubmit JSON =="
hook() { env -u FM_ZERO_CONTEXT_SKILLS -u FM_SKILL_SESSION_ID -u FM_SKILL_WORKSPACE HOME="$T/userhome" FM_HOME="$T/home" FM_SKILL_STATE_DIR="$T/state" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="fm_agents=$A:ws_claude=$U" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="http://127.0.0.1:$PORT/v1/systemone" FM_OPENROUTER_TEST_ENDPOINT="http://127.0.0.1:$PORT/or" bash "$ROOT/bin/fm-claude-skill-hook.sh" "$@"; }
jq -cn --arg cwd "$T/ws" '{hook_event_name:"UserPromptSubmit", session_id:"hook-s1", cwd:$cwd, prompt:"/tdd write unit tests"}' | hook --event submit | tee -a "$T/all-output.log" | jq -c '{event: .hookSpecificOutput.hookEventName, context_head: (.hookSpecificOutput.additionalContext | .[0:160])}' | sed 's/^/  hook out: /'
jq -cn '{hook_event_name:"SessionStart", source:"compact", session_id:"hook-s1"}' | hook | sed 's/^/  compact hook out: /'
printf '  state after compact hook: '; jq -c '{active_skills, compaction_epoch}' "$T/state/hook-s1.json"

echo "== S21 interactive launch argv: toggle off vs on (stub binaries that print their argv) =="
mkdir -p "$T/stub" "$T/offhome/config"
for tool in claude omp; do printf '#!/bin/sh\nprintf "  %s argv:"; for a in "$@"; do printf " [%%s]" "$a"; done; echo\n' "$tool" >"$T/stub/$tool"; chmod +x "$T/stub/$tool"; done
ex() { local home=$1; shift; env -u FM_ZERO_CONTEXT_SKILLS -u FM_CONFIG_OVERRIDE CLAUDE_LAUNCH_BIN="$T/stub/claude" OMP_BIN="$T/stub/omp" FM_HOME="$home" FM_SKILL_STATE_DIR="$T/state" bash "$ROOT/bin/fm-claude-skill-hook.sh" "$@" | sed "s#$T#<tmp>#g; s#$ROOT#<repo>#g"; }
echo " toggle absent:"; ex "$T/offhome" --exec-claude -- --model example "first prompt"; ex "$T/offhome" --exec-omp --cwd /tmp/example
: >"$T/home/config/zero-context-skills"
echo " toggle present (config/zero-context-skills):"; ex "$T/home" --exec-claude -- --model example "first prompt"; ex "$T/home" --exec-omp --cwd /tmp/example
echo "  omp overlay: $(cat "$T/state/omp-zero-context-skills.yml")"
echo " FM_ZERO_CONTEXT_SKILLS=1 with no config file:"; FM_HOME="$T/offhome" FM_ZERO_CONTEXT_SKILLS=1 CLAUDE_LAUNCH_BIN="$T/stub/claude" FM_SKILL_STATE_DIR="$T/state" bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "p" | cut -c1-70


echo "== S23 TypeSafe 429 -> OpenRouter fallback =="
modes 429 ok '{"billing-recon":0.93}'
turn s-429 t1 "Reconcile the billing invoices for month end"; hits

echo "== S24 non-wake mandatory skill kept on both degraded paths =="
modes 503 503
turn s-nw-out t1 "Create and initialize a new Firstmate project"; hits
printf 'SECRET_CLIENT_X\n' >"$T/home/config/dispatch-never-send"
modes ok ok
turn s-nw-priv t1 "Create and initialize a new Firstmate project for SECRET_CLIENT_X"; hits
rm "$T/home/config/dispatch-never-send"

echo "== S25 scale: 5-skill catalog vs 1,005-skill catalog, same prompt =="
modes ok ok '{"billing-recon":0.93}'
turn s-small t1 "Reconcile the billing invoices for month end" >/dev/null
jq -c '{catalog: 5, questions: (.questions|length), body_bytes}' "$T/ctl/hits.jsonl" | sed 's/^/  /'
mkdir -p "$T/big"
for i in $(seq 1 1000); do mk "$T/big" "bulk-skill-$i" "Reconcile billing invoices and ledger totals for region $i at month end." true "Body $i."; done
modes ok ok '{"billing-recon":0.93}'
turn s-big t1 "Reconcile the billing invoices for month end" --root "big=$T/big"
jq -c '{catalog: 1005, questions: (.questions|length), body_bytes}' "$T/ctl/hits.jsonl" | sed 's/^/  /'

echo "== S26 lock held by a live process: the picker waits, does not steal =="
sleep 4 & LIVE=$!
mkdir -p "$T/state/s-live.lock.d"
printf '{"pid":%s,"id":"%s-00000000000000dd","seq":1,"at":1}' "$LIVE" "$LIVE" >"$T/state/s-live.lock.d/ticket-000000000001-$LIVE-00000000000000dd"
modes ok ok '{"billing-recon":0.93}'
START=$(date +%s)
turn s-live t1 "Reconcile the billing invoices for month end"
echo "  waited seconds: $(( $(date +%s) - START )) (owner lived 4 s); lock dir after: [$(ls -A "$T/state/s-live.lock.d" | tr '\n' ' ')]"
wait $LIVE 2>/dev/null

echo "== S27 Claude hook auto-pick (no slash): UserPromptSubmit JSON with a plain prompt =="
modes ok ok '{"billing-recon":0.93}'
jq -cn --arg cwd "$T/ws" '{hook_event_name:"UserPromptSubmit", session_id:"hook-s2", cwd:$cwd, prompt:"Reconcile the billing invoices for month end"}' | hook --event submit | tee -a "$T/all-output.log" | jq -c '{event: .hookSpecificOutput.hookEventName, tags: [.hookSpecificOutput.additionalContext | scan("<active-skill[^>]*>")]}' | sed 's/^/  hook out: /'
hits

echo "== S28 keys never on argv: bash, sh, curl, jq, node and env are wrapped to log every argv =="
mkdir -p "$T/shim"
for tool in bash sh curl jq node env; do
  real=$(command -v "$tool")
  printf '#!/bin/sh\nprintf "%%s\\n" "%s $*" >>"%s"\nexec "%s" "$@"\n' "$tool" "$T/argv.log" "$real" >"$T/shim/$tool"; chmod +x "$T/shim/$tool"
done
SHIM="$T/shim"
modes ok ok '{"billing-recon":0.93}'
turn s-argv t1 "Reconcile the billing invoices for month end" >/dev/null
modes 503 ok '{"billing-recon":0.93}'
turn s-argv t2 "Reconcile the billing invoices again for month end" >/dev/null
jq -cn --arg cwd "$T/ws" '{hook_event_name:"UserPromptSubmit", session_id:"hook-s3", cwd:$cwd, prompt:"Reconcile the billing invoices for month end"}' | PATH="$SHIM:$PATH" hook --event submit >/dev/null
SHIM=
printf '%s\n%s\n' "$SENTINEL_TS" "$SENTINEL_OR" >"$T/pat.txt"
echo "  wrapped commands logged: $(wc -l <"$T/argv.log" | tr -d ' ') ($(cut -d' ' -f1 "$T/argv.log" | sort | uniq -c | tr -s ' ' | tr '\n' ';'))"
echo "  logged argv lines holding a sentinel key: $(grep -c -F -f "$T/pat.txt" "$T/argv.log")"
echo "  providers still got an auth header in these turns: $(jq -s 'all(.auth_header_present)' "$T/ctl/hits.jsonl")"

echo "== S22 key hygiene: sentinel keys in outputs, state, receipts, lock dirs =="
printf '  mock saw auth header on every provider request: %s\n' "$(jq -s 'all(.auth_header_present)' "$T/ctl/hits.jsonl")"
n1=$(grep -c -e "$SENTINEL_TS" -e "$SENTINEL_OR" "$T/all-output.log" || true)
n2=$(grep -rl -e "$SENTINEL_TS" -e "$SENTINEL_OR" "$T/state" "$T/ctl/bodies.log" 2>/dev/null | wc -l | tr -d ' ')
echo "  sentinel hits in all stdout+stderr: $n1; files under state dir or request bodies holding a sentinel: $n2"
echo "  state file modes: $(ls -l "$T/state"/*.json | awk '{print $1}' | sort | uniq -c | tr '\n' ' ')"
