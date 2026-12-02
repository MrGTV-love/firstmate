#!/usr/bin/env bash
# Live driver, part 4: the REAL omp binary in a throwaway HOME with no login. Its "model" is a
# local fake OpenAI-style endpoint that records the exact request omp sends. Compares a default
# omp launch with an opted-in launch through bin/fm-claude-skill-hook.sh --exec-omp.
# Usage: drive-omp.sh <worktree-root> <fixture-dir>
set -u
ROOT=$1; FX=$2
H="$FX/omp-home"; WS="$FX/omp-ws"; SK="$WS/.agents/skills"
rm -rf "$FX/omp-llm"; mkdir -p "$H/.omp/agent" "$FX/omp-cfg-on" "$FX/omp-cfg-off" "$FX/omp-state" "$SK" "$FX/omp-llm"
: >"$FX/omp-cfg-on/zero-context-skills"; : >"$FX/omp-receipts.jsonl"; rm -f "$FX/omp-port"
mk_skill() { mkdir -p "$SK/$1"; printf -- '---\nname: %s\ndescription: %s\n---\n\n%s\n' "$1" "$2" "$3" >"$SK/$1/SKILL.md"; }
mk_skill bake-bread "Bake sourdough bread loaves in a hot oven." "BODY-BREAD: knead, proof, bake."
mk_skill fix-bicycle "Repair a bicycle tire puncture and oil the chain." "BODY-BICYCLE: patch tube, oil chain."
mk_skill knit-scarf "Knit a wool scarf with needles." "BODY-SCARF: cast on, knit rows."
mk_skill feed-quokka "Feed the quokka eucalyptus at dawn." "BODY-QUOKKA: fetch leaves."

FX="$FX" node -e '
const fs=require("fs"),http=require("http"),fx=process.env.FX;let n=0;
http.createServer((req,res)=>{let b="";req.on("data",c=>b+=c);req.on("end",()=>{
  if(req.url==="/ts"||req.url==="/or"){
    const q=JSON.parse(b).questions||{},a={};
    for(const k of Object.keys(q))a[k]={type:"noul",noul:k==="fits::knit-scarf"?0.95:0.02};
    fs.appendFileSync(fx+"/omp-llm/picker-hits.log",req.url+"\n");
    res.writeHead(200,{"Content-Type":"application/json"});
    return res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));
  }
  n++;fs.writeFileSync(fx+"/omp-llm/"+(fs.existsSync(fx+"/omp-llm/label")?fs.readFileSync(fx+"/omp-llm/label","utf8").trim():"x")+"-"+n+".json",JSON.stringify({url:req.url,body:b}));
  if(req.method!=="POST"){res.writeHead(200,{"Content-Type":"application/json"});return res.end(JSON.stringify({object:"list",data:[{id:"mock-model",object:"model"}]}));}
  res.writeHead(200,{"Content-Type":"text/event-stream"});
  const c=(d,f)=>"data: "+JSON.stringify({id:"c1",object:"chat.completion.chunk",created:1,model:"mock-model",choices:[{index:0,delta:d,finish_reason:f}]})+"\n\n";
  res.write(c({role:"assistant",content:"done"},null));res.write(c({},"stop"));res.end("data: [DONE]\n\n");});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(fx+"/omp-port",String(this.address().port));});' &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$FX/omp-port" ] && break; sleep 0.1; done
U="http://127.0.0.1:$(cat "$FX/omp-port")"
cat >"$H/.omp/agent/models.yml" <<EOF
providers:
  fakelocal:
    baseUrl: $U/v1
    apiKey: not-a-real-key
    api: openai-completions
    models:
      - id: mock-model
        name: mock-model
        reasoning: false
        input: [text]
        contextWindow: 200000
        maxTokens: 4096
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }
EOF
squash() { sed -E -e "s#/private$FX#<FX>#g" -e "s#$FX#<FX>#g" -e "s#$ROOT#<ROOT>#g"; }
run_omp() {  # <label> <config-dir> <prompt>
  local label=$1 cfg=$2 prompt=$3
  printf '%s' "$label" >"$FX/omp-llm/label"
  (
    cd "$WS" || exit 1
    env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY -u FM_ZERO_CONTEXT_SKILLS -u ANTHROPIC_API_KEY -u OPENAI_API_KEY \
      HOME="$H" XDG_CONFIG_HOME="$H/.config" XDG_DATA_HOME="$H/.local/share" XDG_CACHE_HOME="$H/.cache" \
      FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$cfg" FM_SKILL_STATE_DIR="$FX/omp-state" \
      FM_SKILL_RECEIPT_LOG="$FX/omp-receipts.jsonl" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$SK" \
      FM_SKILL_WORKSPACE="$WS" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="$U/ts" FM_OPENROUTER_TEST_ENDPOINT="$U/or" \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-omp --model fakelocal/mock-model --no-session -p "$prompt" \
      >"$FX/omp-$label.stdout" 2>"$FX/omp-$label.stderr" </dev/null
    echo "$?" >"$FX/omp-$label.rc"
  ) &
  local pid=$!
  for _ in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; echo "omp still running after 120 s: stopped"; fi
  wait "$pid" 2>/dev/null
  printf '\n=== %s | prompt: %s ===\n' "$label" "$prompt"
  printf 'omp exit code: %s | stdout: %s\n' "$(cat "$FX/omp-$label.rc" 2>/dev/null || echo none)" "$(head -c 200 "$FX/omp-$label.stdout" | tr '\n' ' ')"
  [ ! -s "$FX/omp-$label.stderr" ] || { printf 'stderr: '; head -c 500 "$FX/omp-$label.stderr" | squash; echo; }
  local req; req=$(ls "$FX/omp-llm/$label"-*.json 2>/dev/null | while read -r f; do jq -e '.url|test("chat/completions")' "$f" >/dev/null 2>&1 && echo "$f"; done | head -1)
  if [ -z "$req" ]; then echo "no model request captured from omp"; return; fi
  jq -r '.body' "$req" >"$FX/omp-llm/$label.request.json"
  local r="$FX/omp-llm/$label.request.json"
  jq -r '[.messages[]|select(.role=="system" or .role=="developer")|(.content|if type=="string" then . else map(.text // "")|join("\n") end)]|join("\n")' "$r" >"$FX/omp-llm/$label.system.txt"
  jq -r '[.messages[]|select(.role=="user")|(.content|if type=="string" then . else map(.text // "")|join("\n") end)]|join("\n")' "$r" >"$FX/omp-llm/$label.user.txt"
  jq -c '[.tools[]?]' "$r" >"$FX/omp-llm/$label.tools.txt"
  printf 'request omp sent to its model: %s bytes, system prompt %s chars, %s tool schemas\n' "$(wc -c <"$r" | tr -d ' ')" "$(wc -c <"$FX/omp-llm/$label.system.txt" | tr -d ' ')" "$(jq '.tools|length' "$r" 2>/dev/null)"
  local d
  for d in "Bake sourdough bread loaves" "Repair a bicycle tire puncture" "Knit a wool scarf" "Feed the quokka eucalyptus"; do
    printf '  description "%s": system prompt=%s  tool schemas=%s  user message=%s\n' "$d" \
      "$(grep -o "$d" "$FX/omp-llm/$label.system.txt" | wc -l | tr -d ' ')" "$(grep -o "$d" "$FX/omp-llm/$label.tools.txt" | wc -l | tr -d ' ')" "$(grep -o "$d" "$FX/omp-llm/$label.user.txt" | wc -l | tr -d ' ')"
  done
  printf '  skill bodies in the whole request: BREAD=%s BICYCLE=%s SCARF=%s QUOKKA=%s\n' "$(grep -o 'BODY-BREAD' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-BICYCLE' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-SCARF' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-QUOKKA' "$r" | wc -l | tr -d ' ')"
  printf '  <active-skill> blocks in the request: %s\n' "$(grep -o '<active-skill name=[^>]*>' "$r" | tr -d '\\' | tr '\n' ' ')"
}
printf 'omp version: %s\n' "$(HOME="$H" omp --version 2>&1 | head -1)"
run_omp default-off "$FX/omp-cfg-off" "repair the bicycle tire puncture please"
run_omp optin-explicit "$FX/omp-cfg-on" "/fix-bicycle please"
run_omp optin-auto "$FX/omp-cfg-on" "knit a wool scarf with needles"
run_omp optin-none "$FX/omp-cfg-on" "say hello"
run_omp optin-native "$FX/omp-cfg-on" "/skill:bake-bread now"
kill "$MOCK"; wait "$MOCK" 2>/dev/null
printf '\npicker calls to the fake provider across all runs: %s\n' "$(wc -l <"$FX/omp-llm/picker-hits.log" 2>/dev/null | tr -d ' ')"
printf 'picker receipts written by the extension inside omp:\n'
jq -c '{event, status:.result.status, provider:.result.provider, deliveries:[.result.deliveries[]?|{name,mode}]}' "$FX/omp-receipts.jsonl" 2>/dev/null | squash
printf 'picker session files under the omp state dir: %s\n' "$(find "$FX/omp-state" -name 's_*.json' | wc -l | tr -d ' ')"
