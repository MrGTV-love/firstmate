#!/usr/bin/env bash
# Live driver, part 6: session lock under parallel hook calls, dead-PID lock cleanup, a live
# lock owner (no wall-clock cutoff), and never-send marked regions.
# Usage: drive4.sh <worktree-root> <fixture-dir>
set -u
ROOT=$1; FX=$2
HOOK="$ROOT/bin/fm-claude-skill-hook.sh"
mkdir -p "$FX/home/config" "$FX/state" "$FX/picker" "$FX/repo" "$FX/bodies" "$FX/cat"
: >"$FX/hits.jsonl"
mk_skill() { mkdir -p "$FX/cat/$1"; printf -- '---\nname: %s\ndescription: %s\n---\n\n%s\n' "$1" "$2" "$3" >"$FX/cat/$1/SKILL.md"; }
mk_skill bake-bread "Bake sourdough bread loaves in a hot oven." "BODY-BREAD"
mk_skill fix-bicycle "Repair a bicycle tire puncture and oil the chain." "BODY-BICYCLE"
mkdir -p "$FX/cat/brew-tea"
printf '%s\n' '---' 'name: brew-tea' 'description: |' '  Brew green tea.' '  <!-- dispatch-never-send:start -->' '  CANARY-IN-SKILL-DESCRIPTION' \
  '  <!-- dispatch-never-send:end -->' '  Serve it warm.' '---' '' 'BODY-TEA' >"$FX/cat/brew-tea/SKILL.md"

FX="$FX" node -e '
const fs=require("fs"),http=require("http"),fx=process.env.FX;let n=0;
http.createServer((req,res)=>{let b="";req.on("data",c=>b+=c);req.on("end",()=>{
  n++;fs.writeFileSync(fx+"/bodies/"+n+".json",b);fs.appendFileSync(fx+"/hits.jsonl",JSON.stringify({n,url:req.url})+"\n");
  const q=JSON.parse(b).questions||{},a={};
  for(const k of Object.keys(q))a[k]={type:"noul",noul:k==="state::pivot_away"?0.02:0.95};
  setTimeout(()=>{res.writeHead(200,{"Content-Type":"application/json"});
  res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));},150);});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(fx+"/port",String(this.address().port));});' &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$FX/port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$FX/port")"
hits() { wc -l <"$FX/hits.jsonl" | tr -d ' '; }
hook() {  # <session> <turn-id> <prompt>
  jq -cn --arg s "$1" --arg t "$2" --arg cwd "$FX/repo" --arg p "$3" '{session_id:$s,turn_id:$t,cwd:$cwd,prompt:$p}' |
    env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$FX/home/config" \
      FM_STATE_OVERRIDE="$FX/state" FM_SKILL_STATE_DIR="$FX/picker" FM_SKILL_CACHE_PATH="$FX/index.json" \
      FM_SKILL_RECEIPT_LOG="$FX/receipts.jsonl" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$FX/cat" FM_TEST_SEAM=1 \
      FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" bash "$HOOK" --event submit
}
sf() { ls "$FX/picker/skill-picker-sessions"/s_*.json 2>/dev/null | while read -r f; do jq -e --arg t "$1" '.turns_by_id|has($t)' "$f" >/dev/null 2>&1 && echo "$f"; done | head -1; }

printf '=== L1 eight parallel hook calls on ONE session, eight different turn ids ===\n'
hook lock warm "bake sourdough bread loaves" >/dev/null
pids=''
for i in 1 2 3 4 5 6 7 8; do hook lock "par$i" "bake sourdough bread loaves number $i" >"$FX/par$i.out" & pids="$pids $!"; done
for p in $pids; do wait "$p"; done
SF=$(sf par1); LD="${SF%.json}.lock.d"
printf 'state file parses as JSON: %s | mode: %s | parallel turns recorded in turns_by_id: %s of 8 | hook outputs that are valid JSON: %s of 8\n' \
  "$(jq -e . "$SF" >/dev/null 2>&1 && echo yes || echo NO)" "$(stat -f '%Lp' "$SF")" "$(jq '[.turns_by_id|keys[]|select(startswith("par"))]|length' "$SF")" \
  "$(for i in 1 2 3 4 5 6 7 8; do jq -e . "$FX/par$i.out" >/dev/null 2>&1 && echo x; done | wc -l | tr -d ' ')"
printf 'lock entries left in %s after all calls ended: %s | lock dir mode: %s\n' "$(basename "$LD" | cut -c1-14)...lock.d" "$(ls -A "$LD" | wc -l | tr -d ' ')" "$(stat -f '%Lp' "$LD")"
printf 'state file name is s_<64 lower-case hex>.json: %s\n' "$(basename "$SF" | grep -cE '^s_[0-9a-f]{64}\.json$')"

printf '\n=== L2 dead owner: a lock ticket and an entering file from a process that has exited ===\n'
sleep 0 & DEAD=$!; wait "$DEAD"
printf '{"pid":%s}' "$DEAD" >"$LD/ticket-000000000000-$DEAD-0123456789abcdef"
printf '{"pid":%s}' "$DEAD" >"$LD/entering-$DEAD-fedcba9876543210"
s=$(date +%s); o=$(hook lock afterdead "bake sourdough bread loaves again"); e=$(date +%s)
printf 'next turn finished in %s s | delivered context: %s | dead-owner entries still in lock dir: %s\n' "$((e-s))" \
  "$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$o" | grep -c 'active-skill')" "$(ls -A "$LD" | wc -l | tr -d ' ')"

printf '\n=== L3 live owner: a lock ticket owned by a running process is held for 12 s, then released ===\n'
sleep 60 & LIVE=$!
T="$LD/ticket-000000000000-$LIVE-0123456789abcdef"; printf '{"pid":%s}' "$LIVE" >"$T"
hook lock afterlive "bake sourdough bread loaves once more" >"$FX/live.out" & W=$!
sleep 12
printf 'after 12 s the waiting turn is still waiting: %s | it did not steal the lock (ticket still present): %s | turn recorded yet: %s\n' \
  "$(kill -0 "$W" 2>/dev/null && echo yes || echo NO)" "$([ -f "$T" ] && echo yes || echo NO)" "$(jq '.turns_by_id|has("afterlive")' "$SF")"
rm -f "$T"; wait "$W"
printf 'after release the waiting turn finished: recorded=%s | delivered context=%s\n' "$(jq '.turns_by_id|has("afterlive")' "$SF")" "$(grep -c 'active-skill' "$FX/live.out")"
kill "$LIVE"; wait "$LIVE" 2>/dev/null

printf '\n=== P never-send MARKED REGIONS in the prompt and in a skill description ===\n'
printf '%s\n' '# dispatch-never-send marked-sections' >"$FX/home/config/dispatch-never-send"
h=$(hits)
o=$(hook priv t1 "$(printf '%s\n%s\n%s\n%s\n%s' 'brew green tea and serve it warm' '<!-- dispatch-never-send:start -->' 'CANARY-IN-PROMPT-REGION launch codes' '<!-- dispatch-never-send:end -->' 'also bake sourdough bread loaves')")
b="$FX/bodies/$(tail -1 "$FX/hits.jsonl" | jq .n).json"
printf 'provider requests: %s | prompt canary in the request: %s | skill-description canary in the request: %s | text outside the regions still sent: %s | brew-tea question present: %s\n' \
  "$(( $(hits) - h ))" "$(grep -o 'CANARY-IN-PROMPT-REGION' "$b" | wc -l | tr -d ' ')" "$(grep -o 'CANARY-IN-SKILL-DESCRIPTION' "$b" | wc -l | tr -d ' ')" \
  "$(grep -o 'also bake sourdough' "$b" | wc -l | tr -d ' ')" "$(jq '.questions|has("fits::brew-tea")' "$b")"
printf 'canary strings in the stored session state: %s\n' "$(grep -o 'CANARY-IN-PROMPT-REGION' "$(sf t1)" | wc -l | tr -d ' ')"
h=$(hits)
o=$(hook priv2 t1 "$(printf '%s\n%s\n%s' 'bake sourdough bread loaves' '<!-- dispatch-never-send:start -->' 'CANARY-UNCLOSED-REGION')")
printf 'unclosed region: provider requests: %s (expect 0, fail closed) | notice: %s\n' "$(( $(hits) - h ))" \
  "$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$o" | grep -o 'degraded_privacy[^)]*' | sed "s#$FX#<FX>#g" | head -1)"
mk_skill wash-dog "Wash the dog. <!-- dispatch-never-send:start -->CANARY-INLINE<!-- dispatch-never-send:end --> Dry it." "BODY-DOG"
h=$(hits); o=$(hook priv3 t1 "wash the dog and dry it")
printf 'marker written inline inside a skill description (not on its own line): provider requests: %s (expect 0, fail closed) | notice: %s\n' "$(( $(hits) - h ))" \
  "$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$o" | grep -o 'degraded_privacy[^)]*' | sed "s#$FX#<FX>#g" | head -1)"
kill "$MOCK"; wait "$MOCK" 2>/dev/null
