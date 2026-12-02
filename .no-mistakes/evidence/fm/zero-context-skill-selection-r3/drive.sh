#!/usr/bin/env bash
# Live driver: real bin/fm-claude-skill-hook.sh + bin/fm-skill-turn.mjs against a throwaway
# catalog and a local fake provider. Usage: drive.sh <worktree-root> <fixture-dir>
set -u
ROOT=$1; FX=$2
HOOK="$ROOT/bin/fm-claude-skill-hook.sh"; TURN="$ROOT/bin/fm-skill-turn.mjs"
SENTINEL_TS="sk-SENTINEL-TYPESAFE-do-not-leak-7731"
SENTINEL_OR="sk-SENTINEL-OPENROUTER-do-not-leak-9942"
mkdir -p "$FX/home/config" "$FX/state" "$FX/picker" "$FX/repo" "$FX/bodies" "$FX/overflow"
chmod 700 "$FX/overflow"
printf 'TYPESAFE_API_KEY=%s\nOPENROUTER_API_KEY=%s\n' "$SENTINEL_TS" "$SENTINEL_OR" >"$FX/home/.env"
: >"$FX/hits.jsonl"; echo '{}' >"$FX/scores.json"; echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"

mk_skill() {  # <root> <name> <description> <body> [extra frontmatter line]
  mkdir -p "$1/$2"
  { printf -- '---\nname: %s\ndescription: %s\n' "$2" "$3"; [ -z "${5:-}" ] || printf '%s\n' "$5"; printf -- '---\n\n%s\n' "$4"; } >"$1/$2/SKILL.md"
}
mk_catalog() {  # <root> <synthetic-count>
  local r=$1 n=$2 i
  mk_skill "$r" bake-bread "Bake sourdough bread loaves in a hot oven." "BODY-BREAD: knead, proof, bake."
  mk_skill "$r" fix-bicycle "Repair a bicycle tire puncture and oil the chain." "BODY-BICYCLE: patch tube, oil chain."
  mk_skill "$r" knit-scarf "Knit a wool scarf with needles." "BODY-SCARF: cast on, knit rows." "disable-model-invocation: true"
  mk_skill "$r" lighthouse-ritual "Mandatory lighthouse keeper nightly lamp procedure." "BODY-LIGHTHOUSE: trim wick, light lamp." "user-invocable: false"
  mk_skill "$r" telescope-manual "Operate the giant telescope observatory dome." "BODY-TELESCOPE $(head -c 12000 /dev/zero | tr '\0' 'x')"
  for i in $(seq 1 "$n"); do
    mk_skill "$r" "syn-$(printf '%04d' "$i")" "Handle gadget variant $i for zebra conveyor pipelines." "BODY-SYN-$i"
  done
}
mk_catalog "$FX/cat329" 324
mk_catalog "$FX/cat1000" 995

FX="$FX" K_TS="$SENTINEL_TS" K_OR="$SENTINEL_OR" node -e '
const fs=require("fs"),http=require("http"),fx=process.env.FX;let n=0;
const rd=f=>fs.readFileSync(fx+"/"+f,"utf8").trim();
http.createServer((req,res)=>{let b="";req.on("data",c=>b+=c);req.on("end",()=>{
  const which=req.url==="/ts"?"ts":"or",mode=rd(which+".mode");n++;
  fs.writeFileSync(fx+"/bodies/"+n+".json",b);
  fs.appendFileSync(fx+"/hits.jsonl",JSON.stringify({n,url:req.url,bytes:Buffer.byteLength(b),mode,key_is_sentinel:Object.values(req.headers).some(v=>String(v).includes(which==="ts"?process.env.K_TS:process.env.K_OR))})+"\n");
  if(mode==="hang")return;
  if(mode!=="ok"){res.writeHead(Number(mode),{"Content-Type":"application/json"});return res.end("{}");}
  const sc=JSON.parse(rd("scores.json")),q=JSON.parse(b).questions||{},a={};
  for(const k of Object.keys(q)){const nm=k.replace(/^fits::/,"");a[k]={type:"noul",noul:sc[nm]??0.02};}
  res.writeHead(200,{"Content-Type":"application/json"});
  res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(fx+"/port",String(this.address().port));});' &
MOCK=$!
trap 'kill $MOCK 2>/dev/null' EXIT
for _ in $(seq 1 50); do [ -s "$FX/port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$FX/port")"

CAT=cat329
hits() { wc -l <"$FX/hits.jsonl" | tr -d ' '; }
scores() { printf '%s' "$1" >"$FX/scores.json"; }
hook() {  # <session> <turn-id> <prompt> [extra env...]
  local s=$1 t=$2 p=$3; shift 3
  jq -cn --arg s "$s" --arg t "$t" --arg cwd "$FX/repo" --arg p "$p" '{session_id:$s,turn_id:$t,cwd:$cwd,prompt:$p}' |
    env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$FX/home/config" \
      FM_STATE_OVERRIDE="$FX/state" FM_SKILL_STATE_DIR="$FX/picker" FM_SKILL_CACHE_PATH="$FX/$CAT.index.json" \
      FM_SKILL_OVERFLOW_DIR="$FX/overflow" FM_SKILL_RECEIPT_LOG="$FX/receipts.jsonl" \
      FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$FX/$CAT" FM_TEST_SEAM=1 \
      FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" "$@" \
      bash "$HOOK" --event submit 2>>"$FX/stderr.log"
}
ctx() { jq -r '.hookSpecificOutput.additionalContext // ""'; }
show() {  # <label> <hook-output> <hits-before>
  local c; c=$(ctx <<<"$2")
  printf '\n=== %s ===\nprovider requests this turn: %s | context chars: %s\n' "$1" "$(( $(hits) - $3 ))" "${#c}"
  printf '%s\n' "$c" | sed -E 's/x{50,}/[...x-padding.../g' | cut -c1-400 | head -40
}
turn() { local h; h=$(hits); local o; o=$(hook "$@"); show "$LABEL" "$o" "$h"; }

LABEL="S1 zero skills: chit-chat prompt, provider scores all low"; scores '{}'
turn s1 t1 "bread? no. just say hello to the oven"
LABEL="S2 one skill: bake-bread scored 0.95"; scores '{"bake-bread":0.95}'
turn s2 t1 "please bake sourdough bread loaves"
LABEL="S3 N skills: bread + bicycle + knit-scarf (disable-model-invocation:true stays eligible)"
scores '{"bake-bread":0.95,"fix-bicycle":0.9,"knit-scarf":0.92}'
turn s3 t1 "bake sourdough bread, repair bicycle tire puncture, and knit a wool scarf with needles"
LABEL="S3b same session next turn: bodies already delivered arrive as continue stubs"
turn s3 t2 "keep going: bake bread, repair bicycle tire, knit wool scarf"
LABEL="S3c pivot_away 0.9 while the prior skill fix-bicycle itself scores 0.95 (observe: kept or dropped?)"
scores '{"state::pivot_away":0.9,"fix-bicycle":0.95}'
turn s3 t3 "new topic entirely: repair the bicycle tire puncture"
LABEL="S4 explicit /bake-bread fast path (expect 0 provider requests)"; scores '{}'
turn s4 t1 "/bake-bread now please"
LABEL="S4b explicit /lighthouse-ritual on user-invocable:false (expect refused, not_user_invocable)"
turn s4b t1 "/lighthouse-ritual do it"
LABEL="S4c near miss: mandatory lighthouse-ritual scored 0.3 -> <mandatory-skill-candidate>"
scores '{"lighthouse-ritual":0.3}'
turn s4c t1 "lighthouse keeper nightly lamp procedure maybe"
LABEL="S5 oversized skill on claude: 12k body -> read_required pointer with path"
scores '{"telescope-manual":0.95,"bake-bread":0.95}'
turn s5 t1 "operate the giant telescope observatory dome and bake sourdough bread"

printf '\n=== S5b same turn with --harness omp via CLI: stays inline ===\n'
jq -cn '{prompt:"operate the giant telescope observatory dome and bake sourdough bread",assistant_summary:""}' |
  env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_TEST_SEAM=1 \
    FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" \
    node "$TURN" select --session-id s5omp --turn-id t1 --workspace "$FX/repo" --harness omp --fm-home "$FX/home" \
      --config-dir "$FX/home/config" --state-dir "$FX/picker" --cache "$FX/$CAT.index.json" --only-roots \
      --root "repo_agents=$FX/$CAT" 2>>"$FX/stderr.log" >"$FX/omp.json"
jq -r '"status=\(.status) context_chars=\(.rendered_context|length) injected=\(.injected_skills // .state.injected_skills // "n/a"|tostring)"' "$FX/omp.json"
jq -r '.rendered_context' "$FX/omp.json" | grep -o '<active-skill[^>]*>'

LABEL="S6 privacy: never-send literal in prompt (expect 0 requests, degraded, mandatory kept)"
printf '%s\n' 'PROJECT-ZEBRA-SECRET' >"$FX/home/config/dispatch-never-send"
scores '{"bake-bread":0.95}'
turn s6 t1 "bake sourdough bread for PROJECT-ZEBRA-SECRET"
LABEL="S6b control: same policy, clean prompt (expect 1 request)"
turn s6b t1 "bake sourdough bread for the picnic"
LABEL="S6c privacy: never-send literal inside a candidate SKILL description (expect 0 requests)"
printf '%s\n' 'sourdough' >"$FX/home/config/dispatch-never-send"
turn s6c t1 "bake bread loaves in a hot oven"
LABEL="S6d privacy: unreadable policy file (expect 0 requests, fail closed)"
printf '%s\n' 'PROJECT-ZEBRA-SECRET' >"$FX/home/config/dispatch-never-send"; chmod 000 "$FX/home/config/dispatch-never-send"
turn s6d t1 "bake bread loaves in a hot oven"
chmod 600 "$FX/home/config/dispatch-never-send"; rm -f "$FX/home/config/dispatch-never-send"

for m in 503 429 hang; do
  echo "$m" >"$FX/ts.mode"; h=$(hits)
  LABEL="S7 fallback: TypeSafe $m -> OpenRouter answers"
  o=$(hook "s7-$m" t1 "bake sourdough bread loaves" FM_SKILL_CALL_TIMEOUT_MS=400); show "$LABEL" "$o" "$h"
  printf 'provider order: %s\n' "$(tail -n "$(( $(hits) - h ))" "$FX/hits.jsonl" | jq -r .url | tr '\n' ' ')"
done
echo 503 >"$FX/ts.mode"; echo 503 >"$FX/or.mode"
LABEL="S7d dual outage: both 503 -> local degraded, mandatory kept"
turn s7d t1 "bake sourdough bread loaves"
echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"

LABEL="S8 first send of turn rp1"; scores '{"bake-bread":0.95}'
turn s8 rp1 "bake sourdough bread loaves"
LABEL="S8b replay of rp1 with same prompt (expect 0 requests, same context)"
turn s8 rp1 "bake sourdough bread loaves"
LABEL="S8c rp1 reused with a different prompt (expect conflict notice)"
turn s8 rp1 "repair the bicycle tire puncture"
printf 'direct CLI exit code for the conflict: '
jq -cn '{prompt:"something else again",assistant_summary:""}' | env HOME="$FX/home" FM_HOME="$FX/home" FM_TEST_SEAM=1 \
  FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" node "$TURN" select --session-id s8 --turn-id rp1 \
  --workspace "$FX/repo" --harness claude --fm-home "$FX/home" --config-dir "$FX/home/config" --state-dir "$FX/picker" \
  --cache "$FX/$CAT.index.json" --only-roots --root "repo_agents=$FX/$CAT" >/dev/null 2>&1; echo $?

printf '\n=== S9 compact event clears injected_skills, keeps active_skills ===\n'
SF=$(ls "$FX/picker/skill-picker-sessions"/* | while read -r f; do jq -e '.session_id=="s8"' "$f" >/dev/null 2>&1 && echo "$f"; done | head -1)
[ -n "$SF" ] || SF=$(grep -l '"rp1"' "$FX/picker/skill-picker-sessions"/*.json | head -1)
printf 'before: '; jq -c '{active_skills,injected_skills}' "$SF"
jq -cn '{session_id:"s8",source:"compact",hook_event_name:"SessionStart"}' | env HOME="$FX/home" FM_HOME="$FX/home" \
  FM_SKILL_STATE_DIR="$FX/picker" bash "$HOOK" --event compact >/dev/null 2>>"$FX/stderr.log"
printf 'after:  '; jq -c '{active_skills,injected_skills}' "$SF"
printf 'state file mode: %s  dir entry: %s\n' "$(stat -f '%Lp' "$SF")" "$(basename "$SF")"
LABEL="S9b next turn after compact: body is delivered inline again"
turn s8 rp2 "bake sourdough bread loaves again"

printf '\n=== S10 root boundary: SKILL.md symlink to a file outside the root ===\n'
mkdir -p "$FX/outside" "$FX/cat329/escape-skill"
printf -- '---\nname: escape-skill\ndescription: Outside file that must never load.\n---\nBODY-ESCAPE\n' >"$FX/outside/SKILL.md"
ln -s "$FX/outside/SKILL.md" "$FX/cat329/escape-skill/SKILL.md"
node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$FX/repo" --root "repo_agents=$FX/cat329" --only-roots \
  --cache "$FX/boundary.index.json" --json | jq -c '{skill_count,refused_count,refused:[.refused[]|{entry,reason:(.reason|split(":")[0])}]}'
LABEL="S10b /escape-skill explicit call (expect no BODY-ESCAPE delivered)"; scores '{"escape-skill":0.99}'
turn s10 t1 "/escape-skill run"
rm -rf "$FX/cat329/escape-skill"

printf '\n=== S11 scale: request bytes at 329 vs 1000 skills, and after 25 degraded turns ===\n'
scores '{"bake-bread":0.95}'
for CAT in cat329 cat1000; do
  h=$(hits); hook "s11-$CAT" t0 "handle gadget variant for zebra conveyor pipelines and bake bread" >/dev/null
  printf '%s fresh turn: requests=%s bytes=%s\n' "$CAT" "$(( $(hits) - h ))" "$(tail -1 "$FX/hits.jsonl" | jq .bytes)"
  echo 503 >"$FX/ts.mode"; echo 503 >"$FX/or.mode"
  for i in $(seq 1 25); do hook "s11-$CAT" "d$i" "handle gadget variant $i and $((i+40)) and $((i+90)) for zebra conveyor pipelines" >/dev/null; done
  echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"
  h=$(hits); hook "s11-$CAT" t99 "handle gadget variant for zebra conveyor pipelines and bake bread" >/dev/null
  b="$FX/bodies/$(tail -1 "$FX/hits.jsonl" | jq .n).json"
  printf '%s after 25 degraded turns: requests=%s bytes=%s questions=%s prior_active=%s max_recent_active=%s\n' "$CAT" "$(( $(hits) - h ))" \
    "$(tail -1 "$FX/hits.jsonl" | jq .bytes)" "$(jq '.questions|length' "$b")" \
    "$(jq '[..|objects|.prior_active_skills?|arrays|length]|max // 0' "$b")" \
    "$(jq '[..|objects|.recent_conversation?|arrays|.[]|.active_skills?|arrays|length]|max // 0' "$b")"
done
CAT=cat329

printf '\n=== S12 key hygiene ===\n'
echo hang >"$FX/ts.mode"; echo hang >"$FX/or.mode"
hook s12 t1 "bake sourdough bread loaves" FM_SKILL_CALL_TIMEOUT_MS=3000 >"$FX/s12.out" &
HP=$!; leak=0; samples=0
while kill -0 $HP 2>/dev/null; do
  samples=$((samples+1)); ps -Ao args= | grep -v grep | grep -q 'SENTINEL' && leak=1; sleep 0.2
done
echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"
printf 'process argv samples: %s, sentinel seen on any argv: %s\n' "$samples" "$leak"
printf 'provider requests whose auth header carried the sentinel key from the throwaway .env (shows the key was resolved and used): typesafe %s of %s, openrouter %s of %s\n' \
  "$(jq -s 'map(select(.url=="/ts" and .key_is_sentinel))|length' "$FX/hits.jsonl")" "$(jq -s 'map(select(.url=="/ts"))|length' "$FX/hits.jsonl")" \
  "$(jq -s 'map(select(.url=="/or" and .key_is_sentinel))|length' "$FX/hits.jsonl")" "$(jq -s 'map(select(.url=="/or"))|length' "$FX/hits.jsonl")"
printf 'files under state, picker, overflow, receipts, stderr, cache that hold a sentinel key: %s\n' \
  "$(grep -rl 'SENTINEL' "$FX/state" "$FX/picker" "$FX/overflow" "$FX/receipts.jsonl" "$FX/stderr.log" "$FX"/*.index.json "$FX/s12.out" 2>/dev/null | wc -l | tr -d ' ')"
printf 'captured request bodies that hold a sentinel key: %s\n' "$(grep -rl 'SENTINEL' "$FX/bodies" | wc -l | tr -d ' ')"
printf 'stderr.log bytes: %s\n' "$(wc -c <"$FX/stderr.log" | tr -d ' ')"
