#!/usr/bin/env bash
# Live driver, part 5: the REAL Claude Code binary in a throwaway HOME with no login. Its model is
# a local fake Anthropic-style endpoint that records the exact request Claude Code sends. Compares
# a default launch with an opted-in launch through bin/fm-claude-skill-hook.sh --exec-claude.
# Usage: drive-claude.sh <worktree-root> <fixture-dir> <claude-binary>
set -u
ROOT=$1; FX=$2; CLAUDE_BIN=$3
H="$FX/cc-home"; WS="$FX/cc-ws"; SK="$WS/.claude/skills"
rm -rf "$FX/cc-llm"; mkdir -p "$H" "$FX/cc-cfg-on" "$FX/cc-cfg-off" "$FX/cc-state" "$SK" "$FX/cc-llm"
: >"$FX/cc-cfg-on/zero-context-skills"; : >"$FX/cc-receipts.jsonl"; rm -f "$FX/cc-port"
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
    for(const k of Object.keys(q))a[k]={type:"noul",noul:(k==="fits::knit-scarf"||k.startsWith("fits::mand-"))?0.95:0.02};
    fs.appendFileSync(fx+"/cc-llm/picker-hits.log",req.url+"\n");
    res.writeHead(200,{"Content-Type":"application/json"});
    return res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));
  }
  n++;const label=fs.existsSync(fx+"/cc-llm/label")?fs.readFileSync(fx+"/cc-llm/label","utf8").trim():"x";
  fs.writeFileSync(fx+"/cc-llm/"+label+"-"+n+".json",JSON.stringify({url:req.url,method:req.method,body:b}));
  let j={};try{j=JSON.parse(b)}catch{}
  const usage={input_tokens:1,output_tokens:1,cache_creation_input_tokens:0,cache_read_input_tokens:0};
  if(!req.url.includes("/v1/messages")||req.url.includes("count_tokens")){res.writeHead(200,{"Content-Type":"application/json"});return res.end(JSON.stringify({input_tokens:1,data:[]}));}
  const msg={id:"msg_1",type:"message",role:"assistant",model:j.model||"mock",content:[],stop_reason:null,stop_sequence:null,usage};
  const flat=JSON.stringify(j.messages||[]);
  const mp=/<skill-picker-overflow path=\\"([^"\\]+)\\"/.exec(flat);
  const wantRead=mp&&!flat.includes("tool_result")&&(j.tools||[]).some(t=>t.name==="Read");
  if(wantRead&&j.stream){
    res.writeHead(200,{"Content-Type":"text/event-stream"});
    const ev=(t,d)=>res.write("event: "+t+"\ndata: "+JSON.stringify({type:t,...d})+"\n\n");
    ev("message_start",{message:msg});ev("content_block_start",{index:0,content_block:{type:"tool_use",id:"toolu_01",name:"Read",input:{}}});
    ev("content_block_delta",{index:0,delta:{type:"input_json_delta",partial_json:JSON.stringify({file_path:mp[1]})}});ev("content_block_stop",{index:0});
    ev("message_delta",{delta:{stop_reason:"tool_use",stop_sequence:null},usage:{output_tokens:1}});ev("message_stop",{});return res.end();
  }
  if(!j.stream){res.writeHead(200,{"Content-Type":"application/json"});return res.end(JSON.stringify({...msg,content:[{type:"text",text:"done"}],stop_reason:"end_turn"}));}
  res.writeHead(200,{"Content-Type":"text/event-stream"});
  const ev=(t,d)=>res.write("event: "+t+"\ndata: "+JSON.stringify({type:t,...d})+"\n\n");
  ev("message_start",{message:msg});ev("content_block_start",{index:0,content_block:{type:"text",text:""}});
  ev("content_block_delta",{index:0,delta:{type:"text_delta",text:"done"}});ev("content_block_stop",{index:0});
  ev("message_delta",{delta:{stop_reason:"end_turn",stop_sequence:null},usage:{output_tokens:1}});ev("message_stop",{});res.end();});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(fx+"/cc-port",String(this.address().port));});' &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$FX/cc-port" ] && break; sleep 0.1; done
U="http://127.0.0.1:$(cat "$FX/cc-port")"
squash() { sed -E -e "s#/private$FX#<FX>#g" -e "s#$FX#<FX>#g" -e "s#$ROOT#<ROOT>#g"; }
ROOTS="repo_claude=$SK"
run_cc() {  # <label> <config-dir> <prompt>
  local label=$1 cfg=$2 prompt=$3
  printf '%s' "$label" >"$FX/cc-llm/label"
  (
    cd "$WS" || exit 1
    env -i PATH="$PATH" TERM=dumb HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" ANTHROPIC_BASE_URL="$U" ANTHROPIC_API_KEY=not-a-real-key \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 CLAUDE_LAUNCH_BIN="$CLAUDE_BIN" \
      FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$cfg" FM_SKILL_STATE_DIR="$FX/cc-state" \
      FM_SKILL_RECEIPT_LOG="$FX/cc-receipts.jsonl" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="$ROOTS" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="$U/ts" FM_OPENROUTER_TEST_ENDPOINT="$U/or" \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -p "$prompt" >"$FX/cc-$label.stdout" 2>"$FX/cc-$label.stderr" </dev/null
    echo "$?" >"$FX/cc-$label.rc"
  ) &
  local pid=$!
  for _ in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; echo "claude still running after 120 s: stopped"; fi
  wait "$pid" 2>/dev/null
  printf '\n=== %s | prompt: %s ===\n' "$label" "$prompt"
  printf 'claude exit code: %s | stdout: %s\n' "$(cat "$FX/cc-$label.rc" 2>/dev/null || echo none)" "$(head -c 300 "$FX/cc-$label.stdout" | tr '\n' ' ')"
  [ ! -s "$FX/cc-$label.stderr" ] || { printf 'stderr: '; head -c 500 "$FX/cc-$label.stderr" | squash; echo; }
  # The main turn request = the captured /v1/messages request that holds the user's prompt and has tools.
  local req='' f
  for f in "$FX/cc-llm/$label"-*.json; do
    [ -f "$f" ] || continue
    jq -e '(.url|test("/v1/messages")) and ((.body|fromjson|.tools|length) > 0)' "$f" >/dev/null 2>&1 && { req=$f; break; }
  done
  printf 'requests Claude Code sent to the fake model: %s\n' "$(ls "$FX/cc-llm/$label"-*.json 2>/dev/null | wc -l | tr -d ' ')"
  if [ -z "$req" ]; then echo "no main model request captured from claude"; return; fi
  local r="$FX/cc-llm/$label.request.json"; jq -r '.body' "$req" >"$r"
  jq -r '.system|if type=="string" then . else map(.text // "")|join("\n") end' "$r" >"$FX/cc-llm/$label.system.txt"
  jq -c '.tools' "$r" >"$FX/cc-llm/$label.tools.txt"
  jq -r '[.messages[]|(.content|if type=="string" then . else map(.text // (.content|tostring? // ""))|join("\n") end)]|join("\n")' "$r" >"$FX/cc-llm/$label.messages.txt"
  printf 'main request: %s bytes, system prompt %s chars, %s tool schemas, Skill tool present: %s\n' "$(wc -c <"$r" | tr -d ' ')" \
    "$(wc -c <"$FX/cc-llm/$label.system.txt" | tr -d ' ')" "$(jq '.tools|length' "$r")" "$(jq '[.tools[]|select(.name=="Skill")]|length' "$r")"
  local d
  for d in "Bake sourdough bread loaves" "Repair a bicycle tire puncture" "Knit a wool scarf" "Feed the quokka eucalyptus"; do
    printf '  description "%s": system prompt=%s  tool schemas=%s  messages (incl. system-reminders)=%s\n' "$d" \
      "$(grep -o "$d" "$FX/cc-llm/$label.system.txt" | wc -l | tr -d ' ')" "$(grep -o "$d" "$FX/cc-llm/$label.tools.txt" | wc -l | tr -d ' ')" "$(grep -o "$d" "$FX/cc-llm/$label.messages.txt" | wc -l | tr -d ' ')"
  done
  printf '  skill bodies in the whole request: BREAD=%s BICYCLE=%s SCARF=%s QUOKKA=%s\n' "$(grep -o 'BODY-BREAD' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-BICYCLE' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-SCARF' "$r" | wc -l | tr -d ' ')" "$(grep -o 'BODY-QUOKKA' "$r" | wc -l | tr -d ' ')"
  printf '  <active-skill> blocks in the request: %s\n' "$(grep -o '<active-skill name=[^>]*>' "$r" | tr -d '\\' | sort -u | tr '\n' ' ')"
}
printf 'claude version: %s\n' "$(env -i PATH="$PATH" HOME="$H" "$CLAUDE_BIN" --version 2>&1 | head -1)"
run_cc default-off "$FX/cc-cfg-off" "repair the bicycle tire puncture please"
run_cc optin-explicit "$FX/cc-cfg-on" "/fix-bicycle please"
run_cc optin-auto "$FX/cc-cfg-on" "knit a wool scarf with needles"
run_cc optin-none "$FX/cc-cfg-on" "say hello"

# Near-ceiling turn: 18 long-named skills are selected, so the hook output is the bounded summary
# that names a manifest in the per-launch overflow dir. The fake model then asks Claude Code to
# Read that manifest: the tool result shows what the --add-dir grant lets Claude read.
BIG="$FX/cc-big-skills"; PADN=$(printf 'p%.0s' $(seq 1 110)); LD=$(printf 'quokka ledger audit step. %.0s' $(seq 1 24))
for i in $(seq 1 30); do n="mand-$(printf '%03d' "$i")-$PADN"; mkdir -p "$BIG/$n"
  printf -- '---\nname: %s\ndescription: Mandatory quokka procedure number %s. %s\nuser-invocable: false\n---\n\nBODY-MAND-%s\n' "$n" "$i" "$LD" "$i" >"$BIG/$n/SKILL.md"; done
ROOTS="big=$BIG"
run_cc optin-overflow "$FX/cc-cfg-on" "mandatory quokka procedure number 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18"
ROOTS="repo_claude=$SK"
R1="$FX/cc-llm/optin-overflow.request.json"
if [ -f "$R1" ]; then
  HC=$(jq -r '[.messages[]|.content|if type=="string" then . else (map(.text // "")|join("\n")) end]|join("\n")' "$R1")
  printf '  hook context reached the model whole: <skill-picker-overflow>=%s  <active-skills delivery="read_required">=%s  <persisted-output> (Claude Code truncation marker)=%s\n' \
    "$(grep -o '<skill-picker-overflow ' <<<"$HC" | wc -l | tr -d ' ')" "$(grep -o '<active-skills delivery="read_required">' <<<"$HC" | wc -l | tr -d ' ')" "$(grep -o 'persisted-output' "$R1" | wc -l | tr -d ' ')"
  MP=$(grep -o '<skill-picker-overflow path="[^"]*"' <<<"$HC" | head -1 | sed 's/.*path="//; s/"$//')
  printf '  manifest path named to Claude: %s\n' "$(squash <<<"$MP")"
  R2=''
  for f in "$FX/cc-llm/optin-overflow"-*.json; do jq -e '.body|fromjson|[.messages[]|.content|arrays|.[]|select(.type=="tool_result")]|length>0' "$f" >/dev/null 2>&1 && R2=$f; done
  if [ -n "$R2" ]; then
    TR=$(jq -r '.body|fromjson|[.messages[]|.content|arrays|.[]|select(.type=="tool_result")]|last|(.content|if type=="string" then . else (map(.text // "")|join("\n")) end)' "$R2")
    printf '  Claude Code ran Read on that path. tool_result is_error=%s | chars=%s | holds the manifest title=%s | lines with a mand-... SKILL.md path=%s\n' \
      "$(jq -r '.body|fromjson|[.messages[]|.content|arrays|.[]|select(.type=="tool_result")]|last|.is_error // false' "$R2")" "${#TR}" \
      "$(grep -c 'Firstmate skill picker overflow manifest' <<<"$TR")" "$(grep -c 'mand-0.*SKILL.md' <<<"$TR")"
    printf '%s\n' "$TR" | head -8 | squash | sed -E 's/p{50,}/[p]/g' | cut -c1-200 | sed 's/^/    /'
  else echo "  no tool_result request captured: Claude Code did not run the Read"; fi
  printf '  that manifest still exists after Claude Code exited: %s\n' "$([ -e "$MP" ] && echo yes || echo no)"
fi
kill "$MOCK"; wait "$MOCK" 2>/dev/null
printf '\npicker calls to the fake provider across all runs: %s\n' "$(wc -l <"$FX/cc-llm/picker-hits.log" 2>/dev/null | tr -d ' ')"
printf 'picker receipts written by the hook inside Claude Code:\n'
jq -c '{event, status:.result.status, provider:.result.provider, deliveries:[.result.deliveries[]?|{name,mode}]}' "$FX/cc-receipts.jsonl" 2>/dev/null | squash
printf 'per-launch overflow dirs left behind after exit: %s\n' "$(find "$FX/cc-state/skill-picker-overflow" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
printf 'private settings files left behind after exit: %s\n' "$(find "$FX/cc-state" -maxdepth 1 -name 'claude-settings.*' 2>/dev/null | wc -l | tr -d ' ')"
