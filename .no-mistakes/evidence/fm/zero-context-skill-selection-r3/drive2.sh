#!/usr/bin/env bash
# Live driver, part 2: adversarial cases. Usage: drive2.sh <worktree-root> <fixture-dir>
set -u
ROOT=$1; FX=$2
HOOK="$ROOT/bin/fm-claude-skill-hook.sh"
mkdir -p "$FX/home/config" "$FX/state" "$FX/picker" "$FX/repo" "$FX/bodies" "$FX/inbox"
printf 'TYPESAFE_API_KEY=%s\nOPENROUTER_API_KEY=%s\n' sk-SENTINEL-a sk-SENTINEL-b >"$FX/home/.env"
: >"$FX/hits.jsonl"; echo '{}' >"$FX/scores.json"; echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"
# An overflow directory with a long path (macOS PATH_MAX is 1024, so 1,600 chars cannot exist here).
LONG="$FX/o"; for _ in 1 2 3; do LONG="$LONG/$(printf 'd%.0s' $(seq 1 200))"; done
mkdir -p "$LONG"; chmod 700 "$LONG"

mk_skill() {  # <root> <name> <description> <body> [extra frontmatter line]
  mkdir -p "$1/$2"
  { printf -- '---\nname: %s\ndescription: %s\n' "$2" "$3"; [ -z "${5:-}" ] || printf '%s\n' "$5"; printf -- '---\n\n%s\n' "$4"; } >"$1/$2/SKILL.md"
}
PAD=$(printf 'p%.0s' $(seq 1 110))
LONGDESC=$(printf 'quokka ledger audit step. %.0s' $(seq 1 24))
mk_cat() {  # <root> <filler-count>
  local r=$1 i
  mk_skill "$r" bake-bread "Bake sourdough bread loaves in a hot oven." "BODY-BREAD-V1"
  mk_skill "$r" fix-bicycle "Repair a bicycle tire puncture and oil the chain." "BODY-BICYCLE"
  mk_skill "$r" telescope-manual "Operate the giant telescope observatory dome." "BODY-TELESCOPE $(head -c 12000 /dev/zero | tr '\0' 'x')"
  for i in $(seq 1 90); do
    mk_skill "$r" "mand-$(printf '%03d' "$i")-$PAD" "Mandatory quokka procedure number $i. $LONGDESC" "BODY-MAND-$i" "user-invocable: false"
  done
  for i in $(seq 1 "$2"); do mk_skill "$r" "syn-$(printf '%04d' "$i")" "Handle gadget variant $i for zebra conveyor pipelines." "BODY-SYN-$i"; done
}
mk_cat "$FX/cat329" 236; mk_cat "$FX/cat1000" 907

FX="$FX" node -e '
const fs=require("fs"),http=require("http"),fx=process.env.FX;let n=0;
const rd=f=>fs.readFileSync(fx+"/"+f,"utf8").trim();
http.createServer((req,res)=>{let b="";req.on("data",c=>b+=c);req.on("end",()=>{
  const which=req.url==="/ts"?"ts":"or",mode=rd(which+".mode");n++;
  fs.writeFileSync(fx+"/bodies/"+n+".json",b);
  fs.appendFileSync(fx+"/hits.jsonl",JSON.stringify({n,url:req.url,bytes:Buffer.byteLength(b)})+"\n");
  if(mode!=="ok"){res.writeHead(Number(mode),{"Content-Type":"application/json"});return res.end("{}");}
  const sc=JSON.parse(rd("scores.json")),q=JSON.parse(b).questions||{},a={};
  for(const k of Object.keys(q)){const nm=k.replace(/^fits::/,"");
    a[k]={type:"noul",noul:sc[nm]??(nm.startsWith("mand-")?sc["mand*"]:undefined)??0.02};}
  res.writeHead(200,{"Content-Type":"application/json"});
  res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(fx+"/port",String(this.address().port));});' &
MOCK=$!; trap 'kill $MOCK 2>/dev/null' EXIT
for _ in $(seq 1 50); do [ -s "$FX/port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$FX/port")"

CAT=cat329; OVF="$LONG"
hits() { wc -l <"$FX/hits.jsonl" | tr -d ' '; }
scores() { printf '%s' "$1" >"$FX/scores.json"; }
hook() {  # <session> <turn-id> <prompt> [extra env...]
  local s=$1 t=$2 p=$3; shift 3
  jq -cn --arg s "$s" --arg t "$t" --arg cwd "$FX/repo" --arg p "$p" '{session_id:$s,turn_id:$t,cwd:$cwd,prompt:$p}' |
    env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$FX/home/config" \
      FM_STATE_OVERRIDE="$FX/state" FM_SKILL_STATE_DIR="$FX/picker" FM_SKILL_CACHE_PATH="$FX/$CAT.index.json" \
      FM_SKILL_OVERFLOW_DIR="$OVF" FM_SKILL_RECEIPT_LOG="$FX/receipts.jsonl" FM_TASK_INBOX="$FX/inbox" \
      FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$FX/$CAT" FM_TEST_SEAM=1 \
      FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" "$@" \
      bash "$HOOK" --event submit 2>>"$FX/stderr.log"
}
ctx() { jq -r '.hookSpecificOutput.additionalContext // ""'; }
squash() { sed -E -e 's/x{50,}/[x-padding]/g' -e 's/p{50,}/[p]/g' -e 's/(\/d{200}){3}/\/[603-char-dir]/g'; }
show() { local c; c=$(ctx <<<"$2"); printf '\n=== %s ===\nprovider requests this turn: %s | context chars: %s\n' "$1" "$(( $(hits) - $3 ))" "${#c}"
  printf '%s\n' "$c" | squash | cut -c1-600 | head -30; }
turn() { local h o; h=$(hits); o=$(hook "$@"); show "$LABEL" "$o" "$h"; }

LABEL="A1 bake-bread becomes active"; scores '{"bake-bread":0.95}'
turn a t1 "bake sourdough bread loaves"
LABEL="A2 pivot to bicycle: old skill deactivated AND new skill delivered"; scores '{"state::pivot_away":0.9,"fix-bicycle":0.95}'
turn a t2 "new topic: repair the bicycle tire puncture and oil the chain"

LABEL="B1 first delivery of bake-bread (turn rp1)"; scores '{"bake-bread":0.95}'
turn b rp1 "bake sourdough bread loaves"
printf -- '---\nname: bake-bread\ndescription: Bake sourdough bread loaves in a hot oven.\n---\n\nBODY-BREAD-TAMPERED-AFTER-SELECTION\n' >"$FX/cat329/bake-bread/SKILL.md"
LABEL="B2 SKILL.md changed on disk, then the same turn is replayed (stale body must not be trusted blindly)"
turn b rp1 "bake sourdough bread loaves"
tail -1 "$FX/receipts.jsonl" | jq -c '{status:.result.status, deliveries:[.result.deliveries[]?|{name,mode}], refused:.result.refused}' | squash

printf '\n=== C root boundary: symlinks that leave the authorized root ===\n'
mkdir -p "$FX/outside/whole-dir" "$FX/cat329/escape-file"
printf -- '---\nname: escape-file\ndescription: Outside file.\n---\nBODY-ESCAPE\n' >"$FX/outside/SKILL.md"
printf -- '---\nname: escape-dir\ndescription: Outside dir.\n---\nBODY-ESCAPE\n' >"$FX/outside/whole-dir/SKILL.md"
ln -s "$FX/outside/SKILL.md" "$FX/cat329/escape-file/SKILL.md"; ln -s "$FX/outside/whole-dir" "$FX/cat329/escape-dir"
node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$FX/repo" --root "repo_agents=$FX/cat329" --only-roots \
  --cache "$FX/boundary.index.json" --json | jq -c '{skill_count,refused_count,refused:[.refused[]|{entry,reason}]}'
LABEL="C2 provider is told escape-file fits at 0.99; hook must deliver no outside body"; scores '{"escape-file":0.99,"escape-dir":0.99}'
h=$(hits); o=$(hook c t1 "outside file escape-file escape-dir"); show "$LABEL" "$o" "$h"
printf 'BODY-ESCAPE in context: %s\n' "$(ctx <<<"$o" | grep -c BODY-ESCAPE)"
rm -rf "$FX/cat329/escape-file" "$FX/cat329/escape-dir"

printf '\n=== D outbound cap after many active skills (329 vs 1000 skill catalogs) ===\n'
scores '{"mand*":0.95}'
for CAT in cat329 cat1000; do
  for t in 1 2 3 4 5 6 7 8; do
    lo=$(( (t-1)*10+1 )); nums=$(seq -s ' ' "$lo" $((lo+9)))
    hook "d-$CAT" "t$t" "mandatory quokka procedure number $nums" >/dev/null
    b="$FX/bodies/$(tail -1 "$FX/hits.jsonl" | jq .n).json"
    printf '%s turn %s: bytes=%s questions=%s prior_active_sent=%s max_desc_chars=%s\n' "$CAT" "$t" "$(tail -1 "$FX/hits.jsonl" | jq .bytes)" \
      "$(jq '.questions|length' "$b")" "$(jq '[..|objects|.prior_active_skills?|arrays|length]|max // 0' "$b")" \
      "$(jq '[..|objects|.prior_active_skills?|arrays|.[]|(.description? // "")|length]|max // 0' "$b")"
  done
  printf '%s active skills held after 8 turns: %s | turns answered: %s of 8\n' "$CAT" "$(jq -s --arg s "d-$CAT" '[.[]|select(.session_id==$s)]|last|.result.active_skills|length' "$FX/receipts.jsonl")" "$(jq -s --arg s "d-$CAT" '[.[]|select(.session_id==$s)]|length' "$FX/receipts.jsonl")"
done

printf '\n=== E extreme overflow: pivot away from all active skills, long overflow dir ===\n'
CAT=cat329; scores '{"state::pivot_away":0.95,"telescope-manual":0.95,"fix-bicycle":0.95}'
ACTIVE_BEFORE=$(jq -rs '[.[]|select(.session_id=="d-cat329")]|last|.result.active_skills[]' "$FX/receipts.jsonl" | sort)
printf 'active before pivot: %s names, %s chars of names; overflow dir path chars: %s\n' "$(wc -l <<<"$ACTIVE_BEFORE" | tr -d ' ')" "$(wc -c <<<"$ACTIVE_BEFORE" | tr -d ' ')" "${#OVF}"
h=$(hits); o=$(hook d-cat329 pivot "new topic: operate the giant telescope observatory dome, repair bicycle tire puncture"); show "E pivot turn output" "$o" "$h"
MAN=$(jq -rs '[.[]|select(.session_id=="d-cat329" and .turn_id=="pivot")]|last|.result.overflow_manifest_path // ""' "$FX/receipts.jsonl")
C=$(ctx <<<"$o")
if [ -z "$MAN" ]; then
  inl=0; while read -r n; do grep -qF "$n" <<<"$C" && inl=$((inl+1)); done <<<"$ACTIVE_BEFORE"
  printf 'this turn fit without a manifest: deactivated names spelled in full in the context = %s of %s\n' "$inl" "$(wc -l <<<"$ACTIVE_BEFORE" | tr -d ' ')"
else printf 'manifest for this turn: %s\n' "$(basename "$MAN")"; fi
BIKE_INLINE=$(printf '<active-skill name="fix-bicycle" mode="inline">\n%s\n</active-skill>' "$(cat "$FX/cat329/fix-bicycle/SKILL.md")")
BIKE_NOW=$(grep -o '<active-skill name="fix-bicycle".*</active-skill>' <<<"$C")
printf 'fix-bicycle arrived as: %s | its pointer is %s chars | its full inline block would be %s chars | context with it inline would be about %s chars (limit 9500)\n' \
  "$(grep -o '<active-skill name="fix-bicycle" [a-z]*="[a-z_]*"' <<<"$C" | sed 's/.*name="fix-bicycle" //')" "${#BIKE_NOW}" "${#BIKE_INLINE}" "$(( ${#C} - ${#BIKE_NOW} + ${#BIKE_INLINE} ))"

printf '\n=== Dg outbound cap after repeated DEGRADED turns (provider outage), then one recovery turn ===\n'
scores '{"mand*":0.95}'
for t in 2 3 4 5; do lo=$(( (t-1)*10 )); hook dg "p$t" "mandatory quokka procedure number $(seq -s ' ' "$lo" $((lo+9)))" >/dev/null; done
printf 'active skills after 4 picked turns: %s\n' "$(jq -rs '[.[]|select(.session_id=="dg")]|last|.result.active_skills|length' "$FX/receipts.jsonl")"
echo 503 >"$FX/ts.mode"; echo 503 >"$FX/or.mode"
for t in 5 6 7 8 9 10 11 12; do lo=$(( (t % 4 + 5)*10 )); hook dg "g$t" "mandatory quokka procedure number $(seq -s ' ' "$lo" $((lo+9)))" >/dev/null; done
printf 'after 8 outage turns: last status=%s | active skills=%s | skills deactivated during outage turns=%s\n' \
  "$(jq -rs '[.[]|select(.session_id=="dg")]|last|.result.status' "$FX/receipts.jsonl")" "$(jq -rs '[.[]|select(.session_id=="dg")]|last|.result.active_skills|length' "$FX/receipts.jsonl")" \
  "$(jq -rs '[.[]|select(.session_id=="dg" and (.result.status|test("degraded")))|.result.deactivated_skills|length]|add' "$FX/receipts.jsonl")"
echo ok >"$FX/ts.mode"; echo ok >"$FX/or.mode"
hook dg recover "mandatory quokka procedure number 60 61 62 63 64 65 66 67 68 69" >/dev/null
b="$FX/bodies/$(tail -1 "$FX/hits.jsonl" | jq .n).json"
printf 'recovery turn request: bytes=%s questions=%s prior_active_sent=%s largest recent_conversation active_skills list=%s recent turns sent=%s max_desc_chars=%s | active skills kept after recovery=%s\n' \
  "$(tail -1 "$FX/hits.jsonl" | jq .bytes)" "$(jq '.questions|length' "$b")" "$(jq '.state.prior_active_skills|length' "$b")" \
  "$(jq '[.state.recent_conversation[]?.active_skills|length]|max // 0' "$b")" "$(jq '.state.recent_conversation|length' "$b")" \
  "$(jq '[..|objects|.description?|strings|length]|max // 0' "$b")" "$(jq -rs '[.[]|select(.session_id=="dg")]|last|.result.active_skills|length' "$FX/receipts.jsonl")"

printf '\n=== M overflow manifest needed but the overflow directory is missing (direct CLI, stderr shown) ===\n'
jq -cn '{prompt:"mandatory quokka procedure number 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27",assistant_summary:""}' |
  env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="$URL/ts" FM_OPENROUTER_TEST_ENDPOINT="$URL/or" \
  node "$ROOT/bin/fm-skill-turn.mjs" select --session-id m1 --turn-id t1 --workspace "$FX/repo" --harness claude --fm-home "$FX/home" \
    --config-dir "$FX/home/config" --state-dir "$FX/picker" --cache "$FX/cat329.index.json" --only-roots --root "repo_agents=$FX/cat329" \
    --overflow-dir "$FX/ovf-does-not-exist" >"$FX/m.out" 2>"$FX/m.err"
printf 'picker exit code: %s | stdout bytes: %s\nstderr: %s\n' "$?" "$(wc -c <"$FX/m.out" | tr -d ' ')" "$(head -c 400 "$FX/m.err" | sed "s#$FX#<FX>#g" | squash)"
OVF="$FX/ovf-does-not-exist"; o=$(hook m2 t1 "mandatory quokka procedure number 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27"); OVF="$LONG"
printf 'same case through the hook: raw hook output = %s\n' "$(cut -c1-200 <<<"$o")"

printf '\n=== F task-inbox doorbell line is replaced in place; other prompt lines stay ===\n'
printf '%s\n' 'schema=fm-task-inbox.v1' 'at=2026-01-01T00:00:00Z' '--' 'repair the bicycle tire puncture and oil the chain' >"$FX/inbox/0001.msg"
scores '{"bake-bread":0.95,"fix-bicycle":0.95}'
h=$(hits); o=$(hook f t1 "$(printf '%s\n%s' ": Firstmate instruction waiting: '$FX/inbox/0001.msg' in \"\$FM_TASK_INBOX\"" "also bake sourdough bread loaves")"); show "F output" "$o" "$h"
b="$FX/bodies/$(tail -1 "$FX/hits.jsonl" | jq .n).json"
printf 'request sent to provider holds record body: %s | holds the other line: %s | holds the raw doorbell text: %s\n' \
  "$(grep -c 'oil the chain' "$b")" "$(grep -c 'also bake sourdough' "$b")" "$(grep -c 'Firstmate instruction waiting' "$b")"

printf '\n=== G launcher: bin/fm-claude-skill-hook.sh --exec-claude / --exec-omp with a recording stand-in binary ===\n'
mkdir -p "$FX/stub"; cat >"$FX/stub/rec" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$REC_OUT"
for a in "$@"; do case "$a" in /*skill-picker-overflow/run.*) stat -f 'overflow dir mode while running: %Lp' "$a" >>"$REC_OUT.meta"; echo "$a" >"$REC_OUT.ovf";; esac; done
EOS
chmod +x "$FX/stub/rec"
launch() {  # <tool> <config-dir> args...
  local tool=$1 cfg=$2; shift 2
  env -u FM_ZERO_CONTEXT_SKILLS HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$cfg" FM_SKILL_STATE_DIR="$FX/launch-state" \
    CLAUDE_LAUNCH_BIN="$FX/stub/rec" OMP_BIN="$FX/stub/rec" REC_OUT="$FX/rec.out" bash "$HOOK" "--exec-$tool" "$@"
}
mkdir -p "$FX/cfg-off" "$FX/cfg-on"; : >"$FX/cfg-on/zero-context-skills"
launch claude "$FX/cfg-off" --model x "hello prompt"; printf 'toggle absent, claude argv: %s\n' "$(tr '\n' '|' <"$FX/rec.out")"
launch omp "$FX/cfg-off" -p "hello prompt"; printf 'toggle absent, omp argv:    %s\n' "$(tr '\n' '|' <"$FX/rec.out")"
rm -f "$FX/rec.out.meta"; launch claude "$FX/cfg-on" --model x "hello prompt"
printf 'toggle present, claude argv (settings JSON shortened):\n'; sed -E 's/^\{.*$/[inline settings JSON]/' "$FX/rec.out" | sed "s#$FX#<FX>#g" | sed 's/^/  /'
cat "$FX/rec.out.meta"; printf 'overflow dir still exists after exit: %s\n' "$([ -d "$(cat "$FX/rec.out.ovf")" ] && echo yes || echo no)"
SET=$(grep -A1 -x -e '--settings' "$FX/rec.out" | tail -1)
{ [ -f "$SET" ] && cat "$SET" || printf '%s' "$SET"; } 2>/dev/null | jq -c '{events:(.hooks|keys), compact_matcher:[.hooks.SessionStart[]?.matcher]}' 2>/dev/null || echo "settings value: $(printf '%s' "$SET" | cut -c1-200)"
launch omp "$FX/cfg-on" -p "hello prompt"; printf 'toggle present, omp argv:\n'; sed "s#$FX#<FX>#g; s#$ROOT#<ROOT>#g" "$FX/rec.out" | sed 's/^/  /'
printf 'omp overlay file: %s\n' "$(cat "$FX/launch-state/omp-zero-context-skills.yml" 2>/dev/null)"
