#!/usr/bin/env bash
# Invariant: every reachable role clears fresh resolution before any stage; only
# the exact bound repository gets defaults, and model-free commands need no quota.
# Authority: docs/configuration.md, Application model roles; Backpass v2 MODEL_ROLES.
# Boundary: the real caller, with the adopted core's launch side replaced by a recorder.
set -euo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
LAB=$(fm_test_tmproot fm-backpass)
FAKEBIN=$(fm_fakebin "$LAB")
export FM_HOME="$LAB/install" FM_CONFIG_OVERRIDE="$LAB/policy/config"
export FM_MODEL_CATALOG_DIR="$LAB/catalogs" PATH="$FAKEBIN:$PATH"
export LAUNCH="$LAB/launch" PROBES="$LAB/probes"
unset FM_ROOT_OVERRIDE
PREFIX="$FM_HOME/data/tools/backpass"
CORE="$PREFIX/node_modules/backpass"
mkdir -p "$CORE/src" "$FM_MODEL_CATALOG_DIR" "$LAB/bound" "$LAB/other" "$FM_CONFIG_OVERRIDE"
printf '%s\n' '{}' > "$PREFIX/package.json"
printf '%s\n' '{"type":"module"}' > "$CORE/package.json"
cat > "$CORE/src/cli.js" <<'JS'
import { appendFileSync, writeFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
export const APPLICATION_ROLE_INPUT_VERSION = Number(process.env.CORE_VERSION ?? 2);
export async function main(args, { roleDefaults, validateRoles }) {
  const options = { help: {type: 'boolean'}, scope: {type: 'string'} };
  for (const role of ['analysis', 'synthesis']) {
    for (const key of ['agent', 'model', 'effort']) options[`${role}-${key}`] = {type: 'string'};
  }
  const { values, positionals: [command = 'run'] } = parseArgs({args, options, allowPositionals: true});
  if (values.help) { console.log('Backpass help'); return 0; }
  if (command === 'status') { console.log('Backpass status'); return 0; }
  const repoRoot = values.scope === 'user' ? null : process.cwd();
  const roles = command === 'analyze' ? ['analysis'] : ['analysis', 'synthesis'];
  const selections = JSON.parse(process.env.BACKPASS_CONFIG || '{}');
  for (const role of roles) {
    const selection = selections[role] ??= {};
    for (const key of ['agent', 'model', 'effort']) {
      if (values[`${role}-${key}`] != null) selection[key] = values[`${role}-${key}`];
    }
  }
  const missing = roles.filter(role => !selections[role].agent && !selections[role].model);
  if (missing.length) {
    const defaults = await roleDefaults({roles: missing, repoRoot});
    for (const role of missing) selections[role] = {...defaults[role], ...selections[role]};
  }
  for (const role of roles) {
    const {effort} = selections[role];
    if (effort != null && !['off', 'auto', 'low', 'high', 'max'].includes(effort)) {
      throw new Error(`unsupported ${role} effort: ${effort}`);
    }
  }
  await validateRoles({roles, repoRoot, selections});
  const stages = {};
  if (command !== 'propose') stages.analysis = selections.analysis;
  if (command !== 'analyze') {
    stages.consolidation = selections.analysis;
    stages.synthesis = selections.synthesis;
  }
  appendFileSync(process.env.PROBES, 'stage\n');
  writeFileSync(process.env.LAUNCH, JSON.stringify(stages));
  return 0;
}
JS
cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'version\n' >> "$PROBES"
  echo 'quota-axi 99.0.0'
  exit
fi
printf 'quota\n' >> "$PROBES"
[ "$#" -eq 0 ] || exit 2
cat <<TOON
bin: quota-axi
generatedAt: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota[1]{provider,accountKey,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  codex,openai-codex,all_models,0,-1,exhausted_now,high,weekly,"2099-01-02T00:00:00Z"
exhaustion[0]:
attention[0]:
TOON
SH
cat > "$FAKEBIN/omp" <<'SH'
#!/usr/bin/env bash
printf 'omp\n' >> "$PROBES"
[ "$1" = usage ] || exit 2
jq -n --argjson sibling "$SIBLING" '
  {reports:([0,$sibling] | map({provider:"openai-codex", fetchedAt:(now*1000|floor),
    limits:[{scope:{shared:true},amount:{unit:"percent",remaining:.}}]}))}'
SH
chmod +x "$FAKEBIN/omp" "$FAKEBIN/quota-axi"
export SIBLING=52 BACKPASS_CONFIG='{}' CORE_VERSION=2
CALLER="$ROOT/bin/fm-backpass.mjs"
SOL=openai-codex/gpt-6.7-sol
OLDER=openai-codex/gpt-6.6-sol
LUNA=openai-codex/gpt-6.8-luna
CATALOG="$FM_MODEL_CATALOG_DIR/omp.json"
explicit=(--analysis-agent omp --analysis-model "$SOL" --analysis-effort max)
run() {
  rm -f "$LAUNCH" "$PROBES"
  node "$CALLER" "$@" > "$LAB/out" 2> "$LAB/err"
}
refuses() {
  local reason=$1
  shift
  if run "$@"; then fail "unexpected launch permitted: $*"; fi
  [ ! -e "$LAUNCH" ] || fail "a stage ran before refusal: $*"
  grep -Eiq "$reason" "$LAB/err" || fail "missing $reason diagnosis: $(cat "$LAB/err")"
}
admits() {
  run "$@" || fail "refused $*: $(cat "$LAB/err")"
  [ -s "$LAUNCH" ] || fail "no stages recorded: $*"
  [ ! -s "$LAB/out" ] || fail 'admission polluted core stdout'
  jq -e '. as $result | (.roles.analysis != null) and
    all(.roles | keys[]; . as $role | $result.evidence.roles[$role] |
      .current == $result.roles[$role].model and .capacity != null and (.candidates | length > 0))' \
    "$LAB/err" >/dev/null || fail 'missing per-role admission evidence'
  awk '/^quota$/ { quota++ } /^stage$/ { if (quota != 1) exit 1 } END { if (quota != 1) exit 1 }' \
    "$PROBES" || fail 'expected one quota snapshot before the first stage'
}
cd "$LAB/other"
run --help || fail 'help requires an installed policy or catalog'
assert_contains "$(cat "$LAB/out")" 'Backpass help' 'help must still reach the core'
[ ! -e "$PROBES" ] && [ ! -e "$LAUNCH" ] || fail 'help contacted a provider'
run status || fail 'status requires an installed policy or catalog'
assert_contains "$(cat "$LAB/out")" 'Backpass status' 'status must still reach the core'
[ ! -e "$PROBES" ] && [ ! -e "$LAUNCH" ] || fail 'status contacted a provider'
pass 'model-free help and status need no admission'

refuses 'catalog|discovery' analyze "${explicit[@]}"
mkdir "$CATALOG"
refuses 'catalog|discovery' analyze "${explicit[@]}"
rmdir "$CATALOG"
printf 'bad\n' > "$CATALOG"
refuses 'catalog|discovery' analyze "${explicit[@]}"
jq -n --arg sol "$SOL" --arg older "$OLDER" --arg luna "$LUNA" \
  '{models:([$sol,$older,$luna] | map({id:.}))}' > "$CATALOG"
admits analyze "${explicit[@]}"
jq -e --arg model "$SOL" '. == {analysis:{agent:"omp",model:$model,effort:"max"}}' "$LAUNCH" >/dev/null || fail 'analysis selection changed'
jq -e '.roles.analysis.effortSource == "explicit" and (.roles | keys == ["analysis"])' "$LAB/err" >/dev/null || fail 'wrong analysis provenance'
SIBLING=0 refuses 'pool|exhaust|capacity' analyze "${explicit[@]}"
admits analyze "${explicit[@]}"
refuses 'effort' analyze --analysis-agent omp --analysis-model "$SOL"
refuses 'unsupported analysis effort' analyze --analysis-agent omp --analysis-model "$SOL" --analysis-effort impossible
[ ! -e "$PROBES" ] || fail 'unsupported effort reached discovery before core validation'
refuses 'tier|unsupported' analyze --analysis-agent omp --analysis-model openai-codex/gpt-sol --analysis-effort max
refuses 'openai-codex' analyze --analysis-agent omp --analysis-model openai/gpt-6.7-sol --analysis-effort max
refuses 'omp' analyze --analysis-agent pi --analysis-model "$SOL" --analysis-effort max
pass 'explicit unbound analysis requires catalog, effort, approved route and current pooled headroom'

CORE_VERSION=1 refuses 'older core' analyze "${explicit[@]}"
mkdir -p "$LAB/isolated/bin"
cp "$CALLER" "$LAB/isolated/bin/"
CALLER="$LAB/isolated/bin/fm-backpass.mjs" refuses 'fm-application-roles|resolver' analyze "${explicit[@]}"
# Drop only the later role's evidence from an otherwise successful resolution.
cat > "$LAB/isolated/bin/fm-application-roles.py" <<'PY'
import json, os, subprocess, sys
result = json.loads(subprocess.check_output([sys.executable, os.environ["RESOLVER"]]))
del result["evidence"]["roles"]["synthesis"]
print(json.dumps(result))
PY
both=("${explicit[@]}" --synthesis-agent omp --synthesis-model "$SOL" --synthesis-effort high)
RESOLVER="$ROOT/bin/fm-application-roles.py" CALLER="$LAB/isolated/bin/fm-backpass.mjs" \
  refuses 'synthesis.*evidence|evidence.*synthesis' run "${both[@]}"
admits run "${both[@]}"
pass 'an old core, missing resolver or partial evidence cannot authorize any stage'

: > "$PROBES"
LAUNCH="$LAB/first" node "$CALLER" analyze "${explicit[@]}" 2> "$LAB/first.err" &
first=$!
LAUNCH="$LAB/second" node "$CALLER" analyze "${explicit[@]}" 2> "$LAB/second.err" &
second=$!
wait "$first" || fail "first concurrent analysis refused: $(cat "$LAB/first.err")"
wait "$second" || fail "second concurrent analysis refused: $(cat "$LAB/second.err")"
[ -s "$LAB/first" ] && [ -s "$LAB/second" ] && [ "$(grep -cx quota "$PROBES")" -eq 2 ] ||
  fail 'concurrent analyses must each resolve and launch with a fresh snapshot'
pass 'concurrent analyses do not share admission'

BACKPASS_CONFIG=$(jq -cn --arg model "$LUNA" '{analysis:{agent:"omp",model:$model,effort:"off"}}')
refuses 'stale|newer|current|superseded|latest' propose --scope user --synthesis-agent omp --synthesis-model "$OLDER" --synthesis-effort high
admits propose --scope user --synthesis-agent omp --synthesis-model "$SOL" --synthesis-effort high
jq -e --arg luna "$LUNA" --arg sol "$SOL" '. == {consolidation:{agent:"omp",model:$luna,effort:"off"},synthesis:{agent:"omp",model:$sol,effort:"high"}}' "$LAUNCH" >/dev/null || fail 'proposal lost configured analysis or explicit synthesis'
jq -e '.roles.analysis.reasoning == "fast" and .roles.synthesis.reasoning == "powerful"' "$LAB/err" >/dev/null || fail 'proposal did not admit both classes independently'
pass 'a stale later role blocks consolidation in user scope until corrected'

BACKPASS_CONFIG='{}'
ln -s "$LAB/bound" "$LAB/alias"
jq -n --arg repo "$LAB/alias" --arg policy "$LAB/policy" \
  '{firstmateBackpassRepository:$repo,firstmateBackpassPolicyHome:$policy}' > "$PREFIX/package.json"
SIBLING=0 refuses 'pool|exhaust|capacity' analyze "${explicit[@]}"
cd "$LAB/bound"
binding="$PREFIX/package.json"
mv "$binding" "$binding.keep"
for state in absent directory malformed; do
  case "$state" in
    directory) mkdir "$binding" ;;
    malformed) rmdir "$binding"; printf 'bad\n' > "$binding" ;;
  esac
  refuses 'firstmateBackpassRepository' analyze
  SIBLING=0 refuses 'pool|exhaust|capacity' analyze "${explicit[@]}"
  admits analyze "${explicit[@]}"
done
mv "$binding.keep" "$binding"
mkdir "$LAB/bound/nested"
cd "$LAB/bound/nested"
refuses 'analysis-agent' analyze
admits analyze --analysis-agent omp --analysis-model "$LUNA" --analysis-effort off
cd "$LAB/bound"
pass 'unreadable bindings and distinct nested repositories receive no defaults or quota exemption'
jq '.models += [{id:"openai-codex/gpt-6.8-sol-preview"},{id:"openai-codex/gpt-6.9-sol"}]' "$CATALOG" > "$LAB/expanded"
mv "$LAB/expanded" "$CATALOG"
printf '%s\n' '{"version":1,"roles":{},"retired":["gpt-6.9-sol"]}' > "$FM_CONFIG_OVERRIDE/model-index.json"
admits analyze --analysis-effort high
jq -e --arg sol "$SOL" '.roles.analysis | .model == $sol and .effortSource == "explicit"' "$LAB/err" >/dev/null || fail 'explicit high was treated as a default or the eligible release was rejected'
refuses 'current eligible Sol' analyze --analysis-agent omp --analysis-model "$LUNA" --analysis-effort high
admits
jq -e --arg sol "$SOL" '{agent:"omp",model:$sol,effort:"high"} as $role | . == {analysis:$role,consolidation:$role,synthesis:$role}' "$LAUNCH" >/dev/null || fail 'full run did not preserve bound Sol/high'
jq -e '(.roles | keys == ["analysis","synthesis"]) and all(.roles[]; .effortSource == "application")' "$LAB/err" >/dev/null || fail 'missing bound default provenance'
SIBLING=0 refuses 'pool|exhaust|capacity'
admits "${explicit[@]}"
jq -e '.analysis.effort == "max" and .analysis == .consolidation and .synthesis.effort == "high"' "$LAUNCH" >/dev/null || fail 'bound defaults replaced final explicit effort'
pass 'a symlink to the bound repository retains the current Sol rule and quota gate'

NEW=openai-codex/gpt-6.10-sol
jq --arg new "$NEW" '.models = [{id:$new}] + .models' "$CATALOG" > "$LAB/expanded"
mv "$LAB/expanded" "$CATALOG"
refuses 'current eligible Sol' analyze "${explicit[@]}"
admits run
jq -e --arg new "$NEW" 'all(.analysis,.consolidation,.synthesis; .model == $new and .effort == "high")' \
  "$LAUNCH" >/dev/null || fail 'bound run did not follow the new eligible Sol release'
cd "$LAB/other"
refuses 'current|stale' analyze "${explicit[@]}"
assert_contains "$(cat "$LAB/err")" "$NEW" 'unbound mismatch must identify the current release'
admits analyze --analysis-agent omp --analysis-model "$NEW" --analysis-effort max
pass 'fresh catalog changes advance defaults and reject stale explicit roles without substitution'
