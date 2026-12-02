#!/usr/bin/env bash
# Live driver, part 3: on the fixtures drive2.sh left, (1) pivot away from 74 active long-named
# skills through the real hook, (2) check every overflow manifest the real picker wrote.
# Usage: drive3.sh <worktree-root> <fixture-dir from drive2.sh>
set -u
ROOT=$1; FX=$2
HOOK="$ROOT/bin/fm-claude-skill-hook.sh"
OVF=$(find "$FX/o" -type d | awk '{ if (length($0) > n) { n = length($0); p = $0 } } END { print p }')
rm -f "$FX/port3"
FX="$FX" node -e '
const fs=require("fs"),http=require("http");
http.createServer((req,res)=>{let b="";req.on("data",c=>b+=c);req.on("end",()=>{
  const q=JSON.parse(b).questions||{},a={};
  for(const k of Object.keys(q))a[k]={type:"noul",noul:(k==="state::pivot_away"||k==="fits::telescope-manual"||k==="fits::fix-bicycle")?0.95:0.02};
  res.writeHead(200,{"Content-Type":"application/json"});
  res.end(JSON.stringify({model:"mock",answers:a,usage:{input_tokens:1,output_tokens:1}}));});
}).listen(0,"127.0.0.1",function(){fs.writeFileSync(process.env.FX+"/port3",String(this.address().port));});' &
MOCK=$!
for _ in $(seq 1 50); do [ -s "$FX/port3" ] && break; sleep 0.1; done
U="http://127.0.0.1:$(cat "$FX/port3")"
squash() { sed -E -e "s#/private$FX#<FX>#g" -e "s#$FX#<FX>#g" -e 's/p{50,}/[p]/g' -e 's/(\/d{200}){3}/\/[603-char-dir]/g'; }

printf '=== E2 pivot away from 74 active skills (about 8,900 chars of names) plus 2 newly selected skills ===\n'
BEFORE=$(jq -rs '[.[]|select(.session_id=="d-cat1000")]|last|.result.active_skills[]' "$FX/receipts.jsonl" | sort)
OUT=$(jq -cn --arg cwd "$FX/repo" '{session_id:"d-cat1000",turn_id:"pivot",cwd:$cwd,prompt:"new topic: operate the giant telescope observatory dome, repair bicycle tire puncture"}' |
  env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$FX/home/config" \
    FM_STATE_OVERRIDE="$FX/state" FM_SKILL_STATE_DIR="$FX/picker" FM_SKILL_CACHE_PATH="$FX/cat1000.index.json" \
    FM_SKILL_OVERFLOW_DIR="$OVF" FM_SKILL_RECEIPT_LOG="$FX/receipts.jsonl" FM_SKILL_ONLY_ROOTS=1 \
    FM_SKILL_EXTRA_ROOTS="repo_agents=$FX/cat1000" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="$U/ts" FM_OPENROUTER_TEST_ENDPOINT="$U/or" \
    bash "$HOOK" --event submit)
CTX=$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$OUT")
printf 'context chars: %s (limit 9500)\n' "${#CTX}"
printf '%s\n' "$CTX" | squash | cut -c1-700
MAN=$(jq -rs '[.[]|select(.session_id=="d-cat1000" and .turn_id=="pivot")]|last|.result.overflow_manifest_path // ""' "$FX/receipts.jsonl")
if [ -n "$MAN" ] && [ -f "$MAN" ]; then
  miss=0; total=0; while read -r n; do total=$((total+1)); grep -qF -- "- $n" "$MAN" || miss=$((miss+1)); done <<<"$BEFORE"
  printf 'manifest mode: %s | named in the context: %s | deactivated names missing from manifest: %s of %s\n' \
    "$(stat -f '%Lp' "$MAN")" "$(grep -cF "$MAN" <<<"$CTX")" "$miss" "$total"
  printf 'manifest lines with a selected SKILL.md path: telescope=%s bicycle=%s\n' "$(grep -c 'telescope-manual/SKILL.md' "$MAN")" "$(grep -c 'fix-bicycle/SKILL.md' "$MAN")"
  inl=0; while read -r n; do grep -qF "$n" <<<"$CTX" && inl=$((inl+1)); done <<<"$BEFORE"
  printf 'deactivated names still spelled in full inside the context: %s of %s (the rest are only in the manifest)\n' "$inl" "$total"
else
  printf 'NO MANIFEST for the pivot turn (overflow_manifest_path=%s)\n' "$MAN"
fi

printf '\n=== R all three sections at once: fix-bicycle SKILL.md changed on disk, then the same pivot turn is replayed ===\n'
printf -- '---\nname: fix-bicycle\ndescription: Repair a bicycle tire puncture and oil the chain.\n---\n\nBODY-BICYCLE-TAMPERED\n' >"$FX/cat1000/fix-bicycle/SKILL.md"
OUT=$(jq -cn --arg cwd "$FX/repo" '{session_id:"d-cat1000",turn_id:"pivot",cwd:$cwd,prompt:"new topic: operate the giant telescope observatory dome, repair bicycle tire puncture"}' |
  env -u TYPESAFE_API_KEY -u OPENROUTER_API_KEY HOME="$FX/home" FM_HOME="$FX/home" FM_CONFIG_OVERRIDE="$FX/home/config" \
    FM_STATE_OVERRIDE="$FX/state" FM_SKILL_STATE_DIR="$FX/picker" FM_SKILL_CACHE_PATH="$FX/cat1000.index.json" \
    FM_SKILL_OVERFLOW_DIR="$OVF" FM_SKILL_RECEIPT_LOG="$FX/receipts.jsonl" FM_SKILL_ONLY_ROOTS=1 \
    FM_SKILL_EXTRA_ROOTS="repo_agents=$FX/cat1000" FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT="$U/ts" FM_OPENROUTER_TEST_ENDPOINT="$U/or" \
    bash "$HOOK" --event submit)
CTX=$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$OUT")
REC=$(jq -cs '[.[]|select(.session_id=="d-cat1000" and .turn_id=="pivot")]|last' "$FX/receipts.jsonl")
MAN=$(jq -r '.result.overflow_manifest_path // ""' <<<"$REC")
printf 'context chars: %s (limit 9500) | status: %s | replay: %s\n' "${#CTX}" "$(jq -r .result.status <<<"$REC")" "$(jq -r .result.idempotent_replay <<<"$REC")"
printf 'sections in the context: overflow=%s deactivated=%s selected=%s refused=%s | times the manifest path appears: %s\n' \
  "$(grep -c '<skill-picker-overflow ' <<<"$CTX")" "$(grep -c '<deactivated-skills>' <<<"$CTX")" "$(grep -c '<active-skills delivery="read_required">' <<<"$CTX")" \
  "$(grep -c '<skill-picker-notice status="refused">' <<<"$CTX")" "$(grep -oF "$MAN" <<<"$CTX" | wc -l | tr -d ' ')"
printf '%s\n' "$CTX" | squash | grep -v '^<deactivated-skills>' | cut -c1-500
if [ -n "$MAN" ] && [ -f "$MAN" ]; then
  miss=0; while read -r n; do grep -qF -- "- $n" "$MAN" || miss=$((miss+1)); done <<<"$BEFORE"
  printf 'manifest mode: %s | deactivated names missing: %s of %s | telescope SKILL.md path lines: %s | BODY-BICYCLE-TAMPERED delivered anywhere: %s\n' \
    "$(stat -f '%Lp' "$MAN")" "$miss" "$(wc -l <<<"$BEFORE" | tr -d ' ')" "$(grep -c 'telescope-manual/SKILL.md' "$MAN")" "$(grep -c TAMPERED <<<"$CTX$(cat "$MAN")")"
  printf 'manifest refused section:\n'; sed -n '/^## Refused/,$p' "$MAN" | squash | head -5
else printf 'NO MANIFEST on the replay (overflow_manifest_path=%s)\n' "$MAN"; fi
kill "$MOCK"; wait "$MOCK" 2>/dev/null

printf '\n=== H every turn where the real picker wrote an overflow manifest ===\n'
n=0; bad=0
while IFS= read -r rec; do
  n=$((n+1))
  man=$(jq -r '.result.overflow_manifest_path' <<<"$rec"); ctx=$(jq -r '.result.rendered_context' <<<"$rec")
  ok=1; [ -f "$man" ] || ok=0
  [ "$(stat -f '%Lp' "$man" 2>/dev/null)" = 600 ] || ok=0
  [ "${#ctx}" -le 9500 ] || ok=0
  grep -qF "$man" <<<"$ctx" || ok=0
  [ "$(jq '[.result.deliveries[]|select(.mode=="inline")]|length' <<<"$rec")" -eq 0 ] || ok=0
  missing=0
  while IFS=$'\t' read -r name path; do
    [ -n "$name" ] || continue
    grep -qF -- "- $name: $path" "$man" || missing=$((missing+1))
  done < <(jq -r '.result.deliveries[]|[.name,(.realpath // .path // "")]|@tsv' <<<"$rec")
  [ "$missing" -eq 0 ] || ok=0
  [ "$ok" -eq 1 ] || bad=$((bad+1))
  printf '%s %s: context=%s chars, selected=%s, selected missing from manifest (name + SKILL.md path)=%s, mode=%s, ok=%s\n' \
    "$(jq -r .session_id <<<"$rec")" "$(jq -r .turn_id <<<"$rec")" "${#ctx}" "$(jq '.result.deliveries|length' <<<"$rec")" "$missing" "$(stat -f '%Lp' "$man" 2>/dev/null)" "$ok"
done < <(jq -cs 'group_by([.session_id,.turn_id])|map(last)|.[]|select((.result.overflow_manifest_path // "") != "")' "$FX/receipts.jsonl")
printf '(a replayed turn rewrites its own manifest, so each turn is checked against its latest answer)\n'
printf 'turns with a manifest: %s | turns that broke a rule: %s\n' "$n" "$bad"
printf 'overflow dir mode: %s | files in it that are not 0600: %s\n' "$(stat -f '%Lp' "$OVF")" "$(find "$OVF" -type f ! -perm 600 | wc -l | tr -d ' ')"
printf 'max context chars over all %s hook turns in this run: %s\n' "$(wc -l <"$FX/receipts.jsonl" | tr -d ' ')" "$(jq -s '[.[].result.rendered_context // ""|length]|max' "$FX/receipts.jsonl")"
