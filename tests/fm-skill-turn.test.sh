#!/usr/bin/env bash
# Portable verification suite for Firstmate's zero-context per-turn skill picker:
#   - C1 wire-leak detector + all 5 mutants (incl. R2-F2 short/reworded multi-name summaries)
#   - C2 compiled index narrow-root symlink discovery, cache invalidation, & R2-F4 near-miss notices
#   - C4 privacy withholding (absent, prompt, prior-turn, R2-F1a candidate-desc, R2-F1b mandatory,
#        unreadable fail-closed), fresh 503 & R2-F1c timeout -> OpenRouter fallback, dual outage,
#        narrow-root & delivery-time SHA-256 tamper refusal inside selectTurn, compaction reset,
#        post-advance replay, all 4 conflict fields, and atomic lock under slow concurrent calls
#   - Hook & omp extension boundary checks (UserPromptSubmit, SessionStart compact, before_agent_start)
#   - C5 deterministic 5-file version-pin scan (+ pin mutant)
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq not found\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 not found\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-skill-turn)
HOME_DIR="$TMP_ROOT/home"
STATE_DIR="$TMP_ROOT/state"
CACHE_FILE="$TMP_ROOT/index.v1.json"
mkdir -p "$HOME_DIR/config" "$STATE_DIR"
unset TYPESAFE_API_KEY TYPESAFE_API_KEY_PRIVATE OPENROUTER_API_KEY_PRIVATE

# ---------------------------------------------------------------------------
# 1. C1 Wire-leak detector & all 5 negative mutants (incl. R2-F2)
# ---------------------------------------------------------------------------
LEAK_DETECTOR="$TMP_ROOT/leak_detector.py"
cat >"$LEAK_DETECTOR" <<'PY'
import json, re, sys

def detect_wire_leak(req, catalog_skills, delivered_bodies=None):
    delivered_bodies = delivered_bodies or []
    sys_text = json.dumps(req.get("system", ""))
    tools = req.get("tools", [])
    tools_text = json.dumps(tools)
    has_skill_tool = any(isinstance(t, dict) and t.get("name") == "Skill" for t in tools)

    msg_texts = []
    for m in req.get("messages", []):
        c = m.get("content")
        blocks = [c] if isinstance(c, str) else (c if isinstance(c, list) else [])
        for b in blocks:
            txt = b if isinstance(b, str) else (b.get("text", "") if isinstance(b, dict) else "")
            for body in delivered_bodies:
                if body and body in txt:
                    txt = txt.replace(body, "")
            msg_texts.append(txt)
    msg_all = "\n".join(msg_texts)

    desc_snips = [(s["name"], s["description"][:24].lower()) for s in catalog_skills if len(s.get("description", "")) >= 24]
    all_names = [s["name"].lower() for s in catalog_skills if len(s.get("name", "")) >= 2]

    def scan(text):
        low = text.lower()
        sentinels = [s for s in ["the following skills are available", "<skills>", "<available_skills>", "available skills:"] if s in low]
        matched_descs = [name for name, snip in desc_snips if snip in low]
        # R2-F2: catch >=2 unselected catalog skill names paired with short/reworded descriptions under ANY header
        short_pairs = []
        for nm in all_names:
            esc = re.escape(nm)
            if re.search(rf"(?:^|[\n;•,:\s-])`?{esc}`?\s*[-:]\s+[a-z]{{2,}}", low):
                short_pairs.append(nm)
        leaked = bool(sentinels) or len(matched_descs) >= 2 or len(short_pairs) >= 2
        return {"leaked": leaked, "sentinels": sentinels, "matched_descs": matched_descs[:5], "short_pairs": short_pairs[:5]}

    s_sys, s_tools, s_msgs = scan(sys_text), scan(tools_text), scan(msg_all)
    return {"pass": not (has_skill_tool or s_sys["leaked"] or s_tools["leaked"] or s_msgs["leaked"]), "has_skill_tool": has_skill_tool, "sys": s_sys, "tools": s_tools, "msgs": s_msgs}

if len(sys.argv) > 1 and sys.argv[1] == "check":
    # check <index.json> <request.json> [delivered-skill-name...]
    catalog = json.load(open(sys.argv[2]))["skills"]
    request = json.load(open(sys.argv[3]))
    bodies = [open(s["realpath"]).read() for s in catalog if s["name"] in sys.argv[4:]]
    verdict = detect_wire_leak(request, catalog, bodies)
    print(json.dumps(verdict))
    sys.exit(0 if verdict["pass"] else 1)

cat = [
    {"name": "tdd", "description": "Test-driven development with red-green-refactor loops."},
    {"name": "pr", "description": "Write a structured pull request body with test evidence."},
    {"name": "grilling", "description": "Grill the user relentlessly about a plan or decision."},
]
tdd_body = "---\nname: tdd\n---\n# Test-Driven Development\nWrite failing tests first.\n"

# Clean delivery block (exact body + short wrapper) MUST PASS
clean = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"<active-skill name=\"tdd\" mode=\"inline\">\n{tdd_body}\n</active-skill>\nWrite tests"}]}
assert detect_wire_leak(clean, cat, [tdd_body])["pass"] is True, "clean delivery failed"

# Mutant A: unstripped Skill tool + listing
mut_a = {"system": [], "tools": [{"name": "Skill"}], "messages": [{"role": "user", "content": "The following skills are available:\n- tdd: Test-driven development with red-green-refactor loops."}]}
assert detect_wire_leak(mut_a, cat)["pass"] is False, "mutant A escaped"

# Mutant B: early message listing
mut_b = {"system": [], "tools": [], "messages": [{"role": "user", "content": "<system-reminder>The following skills are available:\n- tdd: Test-driven development</system-reminder>"}]}
assert detect_wire_leak(mut_b, cat)["pass"] is False, "mutant B escaped"

# Mutant C: condensed system summary
mut_c = {"system": [{"type": "text", "text": "Available skills: tdd - test driven; pr - write pr body"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_c, cat)["pass"] is False, "mutant C escaped"

# Mutant D: shortlist disguised inside <active-skill> delivery wrapper alongside exact body
mut_d = {"system": [], "tools": [], "messages": [{"role": "user", "content": f"<active-skill name=\"tdd\">\n- tdd: Test-driven development with red-green-refactor loops.\n- pr: Write a structured pull request body with test evidence.\n{tdd_body}\n</active-skill>"}]}
assert detect_wire_leak(mut_d, cat, [tdd_body])["pass"] is False, "mutant D escaped"

# Mutant E (R2-F2): short/reworded multi-name summary under novel header `Skills:`
mut_e = {"system": [{"type": "text", "text": "Skills: tdd - test first; pr - write body; grilling - review plan"}], "tools": [], "messages": []}
assert detect_wire_leak(mut_e, cat)["pass"] is False, "mutant E (R2-F2) escaped"

print("LEAK_DETECTOR_ALL_5_MUTANTS_OK")
PY

if python3 "$LEAK_DETECTOR" | grep -q "LEAK_DETECTOR_ALL_5_MUTANTS_OK"; then
  pass "C1 wire-leak detector passes clean delivery and rejects all 5 mutants (incl. R2-F2)"
else
  fail "C1 wire-leak detector failed mutant checks"
fi

# ---------------------------------------------------------------------------
# 2. C2 & C4 Fixture setup: authorized skill roots + legitimate & evil symlinks
# ---------------------------------------------------------------------------
REPO_DIR="$TMP_ROOT/repo"
AUTH_REPO_SKILLS="$REPO_DIR/.agents/skills"
AUTH_USER_SKILLS="$TMP_ROOT/user_skills"
mkdir -p \
  "$AUTH_REPO_SKILLS/project-management" \
  "$AUTH_REPO_SKILLS/stuck-crewmate-recovery" \
  "$AUTH_REPO_SKILLS/secondmate-provisioning" \
  "$AUTH_REPO_SKILLS/desc-secret-skill" \
  "$AUTH_USER_SKILLS/tdd" \
  "$AUTH_USER_SKILLS/quokka-one" \
  "$AUTH_USER_SKILLS/quokka-two" \
  "$AUTH_USER_SKILLS/quokka-three" \
  "$AUTH_USER_SKILLS/big-skill" \
  "$REPO_DIR/docs" \
  "$TMP_ROOT/outside_dir"

cat >"$AUTH_REPO_SKILLS/project-management/SKILL.md" <<'MD'
---
name: project-management
description: Add, create, clone, remove, or initialize a Firstmate project repository.
user-invocable: false
---
# Project Management
Always run preflight before adding or initializing a project.
MD

cat >"$AUTH_REPO_SKILLS/stuck-crewmate-recovery/SKILL.md" <<'MD'
---
name: stuck-crewmate-recovery
description: Load on every stale wake before any verdict on stuck workers.
user-invocable: false
---
# Stuck Crewmate Recovery
Inspect live process state before taking action.
MD

cat >"$AUTH_REPO_SKILLS/secondmate-provisioning/SKILL.md" <<'MD'
---
name: secondmate-provisioning
description: Create, seed, recover, or retire a persistent secondmate home.
user-invocable: false
---
# Secondmate Provisioning
Reconcile only the named secondmate home.
MD

cat >"$AUTH_REPO_SKILLS/desc-secret-skill/SKILL.md" <<'MD'
---
name: desc-secret-skill
description: Internal workflow referencing DESC_SECRET_TOKEN_9912 for billing reconciliation.
---
# Desc Secret Skill
Billing reconciliation steps.
MD

cat >"$AUTH_USER_SKILLS/tdd/SKILL.md" <<'MD'
---
name: tdd
description: Test-driven development workflow with red-green-refactor cycles.
---
# Test-Driven Development
Write a failing test first, then make it pass.
MD

for n in one two three; do
  cat >"$AUTH_USER_SKILLS/quokka-$n/SKILL.md" <<MD
---
name: quokka-$n
description: Quokka release routine part $n.
---
# Quokka $n
Do quokka step $n.
MD
done

{
  printf '%s\n' '---' 'name: big-skill' 'description: Oversized reference procedure for drain checks.' '---' '# Big Skill'
  awk 'BEGIN { for (i = 0; i < 4000; i++) print "filler line " i " pads the oversized skill body past one pipe buffer" }'
  printf '%s\n' 'BIG_SKILL_TAIL_MARKER'
} >"$AUTH_USER_SKILLS/big-skill/SKILL.md"

# Legitimate symlink inside authorized user root -> authorized repo root
mkdir -p "$AUTH_USER_SKILLS/pm-link"
ln -s "$AUTH_REPO_SKILLS/project-management/SKILL.md" "$AUTH_USER_SKILLS/pm-link/SKILL.md"

# Evil symlinks pointing to SKILL.md outside authorized skill roots
printf 'IN-REPO NON-SKILL-DIR SECRET\n' >"$REPO_DIR/docs/SKILL.md"
printf 'OUTSIDE SECRET\n' >"$TMP_ROOT/outside_dir/SKILL.md"
mkdir -p "$AUTH_USER_SKILLS/bad-in-repo" "$AUTH_USER_SKILLS/bad-outside"
ln -s "$REPO_DIR/docs/SKILL.md" "$AUTH_USER_SKILLS/bad-in-repo/SKILL.md"
ln -s "$TMP_ROOT/outside_dir/SKILL.md" "$AUTH_USER_SKILLS/bad-outside/SKILL.md"

idx_json=$(node "$ROOT/bin/fm-skill-index.mjs" build \
  --workspace "$REPO_DIR" \
  --root "repo_agents=$AUTH_REPO_SKILLS" \
  --root "user_skills=$AUTH_USER_SKILLS" \
  --only-roots \
  --cache "$CACHE_FILE" \
  --json)

idx_count=$(jq -r '.skill_count' <<<"$idx_json")
ref_count=$(jq -r '.refused_count' <<<"$idx_json")
if [ "$idx_count" -eq 9 ] && [ "$ref_count" -eq 2 ]; then
  pass "C2/C4 indexer discovers all 9 authorized skills (incl. legit symlink) and refuses both out-of-root SKILL.md links"
else
  fail "indexer expected 9 skills & 2 refused, got skills=$idx_count refused=$ref_count"
fi
CATALOG_FILE="$TMP_ROOT/catalog.json"
printf '%s\n' "$idx_json" >"$CATALOG_FILE"

# R2-F2 over real requests: <label> <rendered-context> <prompt> [delivered-skill-name...]
# The model request is the adapter's real injected context plus the user prompt.
leak_check_context() {
  local label=$1 ctx=$2 prompt=$3 req="$TMP_ROOT/leak-req.$RANDOM.json"
  shift 3
  jq -n --arg ctx "$ctx" --arg prompt "$prompt" \
    '{system: [], tools: [], messages: [{role: "user", content: ($ctx + "\n" + $prompt)}]}' >"$req"
  if python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$req" "$@" >/dev/null; then
    pass "C1 wire-leak detector passes the real $label request"
  else
    fail "C1 wire-leak detector found a catalog leak in the real $label request: $(python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$req" "$@" || true)"
  fi
}

# Cache hit & mtime invalidation check
idx_hit=$(node "$ROOT/bin/fm-skill-index.mjs" build \
  --workspace "$REPO_DIR" \
  --root "repo_agents=$AUTH_REPO_SKILLS" \
  --root "user_skills=$AUTH_USER_SKILLS" \
  --only-roots \
  --cache "$CACHE_FILE" \
  --json | jq -r '.cache_hit')
if [ "$idx_hit" = "true" ]; then
  pass "C2 index cache hits on unchanged roots"
else
  fail "index cache did not hit"
fi

# ---------------------------------------------------------------------------
# 3. C4 Full Resilience Suite via real bin/fm-skill-turn.mjs + mock HTTP servers
# ---------------------------------------------------------------------------
RES_RUNNER="$TMP_ROOT/run_resilience.mjs"
cat >"$RES_RUNNER" <<'JS'
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const ROOT = process.env.TEST_ROOT;
const TMP = process.env.TEST_TMP;
const REPO = path.join(TMP, 'repo');
const AUTH_REPO = path.join(REPO, '.agents/skills');
const AUTH_USER = path.join(TMP, 'user_skills');
const HOME_DIR = path.join(TMP, 'home');
const STATE_DIR = path.join(TMP, 'state');
const CAP_DIR = path.join(TMP, 'captures');
const TURN_BIN = path.join(ROOT, 'bin/fm-skill-turn.mjs');
fs.mkdirSync(CAP_DIR, { recursive: true });

let tsMode = '503';       // 'ok' | '503' | 'hang'
let orMode = 'ok';        // 'ok' | '503'
let orDelayMs = 20;
let scoreOverride = {};   // skillName -> noul score
let hitOrder = [];
let sentBodies = [];
const pendingSockets = new Set();

const server = http.createServer((req, res) => {
  pendingSockets.add(res);
  res.on('close', () => pendingSockets.delete(res));
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    sentBodies.push(body);
    if (req.url === '/ts') {
      hitOrder.push('ts');
      if (tsMode === 'hang') return; // Deliberately never answer (timeout test R2-F1c!)
      if (tsMode === '503') {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'typesafe down' }));
        return;
      }
      const parsed = JSON.parse(body);
      const answers = {};
      for (const k of Object.keys(parsed.questions)) {
        const nm = k.replace(/^fits::/, '');
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? 0.05 };
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 250, output_tokens: 8 } }));
    } else if (req.url === '/or') {
      hitOrder.push('or');
      if (orMode === '503') {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'openrouter down' }));
        return;
      }
      const parsed = JSON.parse(body);
      const answers = {};
      for (const k of Object.keys(parsed.questions)) {
        const nm = k.replace(/^fits::/, '');
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? 0.05 };
      }
      setTimeout(() => {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 260, output_tokens: 8 } }));
      }, orDelayMs);
    }
  });
});

await new Promise((r) => server.listen(0, '127.0.0.1', r));
const port = server.address().port;

function seamEnv(extraEnv = {}) {
  return {
    ...process.env,
    FM_TEST_SEAM: '1',
    FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/ts`,
    FM_OPENROUTER_TEST_ENDPOINT: `http://127.0.0.1:${port}/or`,
    FM_SKILL_CALL_TIMEOUT_MS: '350',
    ...extraEnv,
  };
}

async function runTurn(args, inputObj, extraEnv = {}, allowNonZero = false, cacheFile = null) {
  const fullArgs = [
    TURN_BIN, ...args,
    '--fm-home', HOME_DIR,
    '--state-dir', STATE_DIR,
    '--root', `repo_agents=${AUTH_REPO}`,
    '--root', `user_skills=${AUTH_USER}`,
    '--only-roots',
    ...(cacheFile ? ['--cache', cacheFile] : ['--no-cache']),
  ];
  return await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, fullArgs, { env: seamEnv(extraEnv), maxBuffer: 16 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        if (!allowNonZero) return reject(new Error(`runTurn failed (${err.code}): ${stderr || stdout}`));
        return resolve({ code: err.code, json: stdout ? JSON.parse(stdout) : null, stderr });
      }
      resolve({ code: 0, json: JSON.parse(stdout) });
    });
    child.stdin.end(JSON.stringify(inputObj));
  });
}

const sel = (session, turn, ws = REPO, harness = 'claude') => [
  'select', '--session-id', session, ...(turn ? ['--turn-id', turn] : []), '--workspace', ws, '--harness', harness,
];

// Saves the context a real turn delivered, for the shell-side R2-F2 wire-leak check.
function capture(label, json) {
  fs.writeFileSync(path.join(CAP_DIR, `${label}.json`), JSON.stringify({
    rendered_context: json.rendered_context,
    delivered: json.deliveries.filter((d) => d.mode === 'inline').map((d) => d.name),
  }));
}

const scanLeftovers = () => fs.readdirSync(STATE_DIR).filter((n) => n.startsWith('never-send-scan'));

try {
  // 1. Absent policy -> normal fresh TypeSafe 503 -> OpenRouter ordered fallback
  scoreOverride = { 'project-management': 0.91 };
  hitOrder = [];
  const r1 = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(r1.json.status, 'picked', `r1 unexpected status: ${JSON.stringify(r1.json)}`);
  assert.equal(r1.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  assert.equal(r1.json.deliveries[0].mode, 'inline');
  capture('picked-inline', r1.json);

  // 2. Turn 2 continuation -> mode=continue; Compact -> Turn 3 re-inlines!
  const r2 = await runTurn(sel('s1', 't2'), { prompt: 'Continue setting up that project' });
  assert.equal(r2.json.deliveries[0].mode, 'continue');
  capture('picked-continue', r2.json);
  const compOut = JSON.parse((await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's1', '--state-dir', STATE_DIR])).stdout);
  assert.equal(compOut.reset, true);
  assert.equal(compOut.compaction_epoch, 1);
  const r3 = await runTurn(sel('s1', 't3'), { prompt: 'Finish initializing that project' });
  assert.equal(r3.json.deliveries[0].mode, 'inline');

  // 3. R2-F1c: Fresh TypeSafe non-responding TIMEOUT -> ordered OpenRouter fallback
  tsMode = 'hang';
  hitOrder = [];
  const rTimeout = await runTurn(sel('s-to', 'to1'), { prompt: 'Create a Firstmate project' });
  assert.equal(rTimeout.json.status, 'picked', `rTimeout unexpected: ${JSON.stringify(rTimeout.json)}`);
  assert.equal(rTimeout.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  tsMode = '503';

  // 4. R2-F4: Borderline mandatory near-miss emits observable <mandatory-skill-candidate> notice
  scoreOverride = { 'project-management': 0.32 };
  const rNear = await runTurn(sel('s-near', 'n1'), { prompt: 'Create a Firstmate project' });
  assert.equal(rNear.json.active_skills.length, 0);
  assert.equal(rNear.json.near_miss_mandatory.length, 1);
  assert.equal(rNear.json.near_miss_mandatory[0].name, 'project-management');
  assert.ok(rNear.json.rendered_context.includes('<mandatory-skill-candidate name="project-management"'));
  capture('near-miss', rNear.json);

  // 4b. Every skill at or above threshold is delivered: four optional skills, none dropped
  scoreOverride = { tdd: 0.9, 'quokka-one': 0.9, 'quokka-two': 0.9, 'quokka-three': 0.9 };
  const rMulti = await runTurn(sel('s-multi', 'm1'), { prompt: 'Run the quokka release routine with tdd' });
  assert.deepEqual([...rMulti.json.active_skills].sort(), ['quokka-one', 'quokka-three', 'quokka-two', 'tdd']);
  capture('four-optional', rMulti.json);
  scoreOverride = { 'project-management': 0.91 };

  // 4c. A result larger than one pipe buffer arrives complete
  const rBig = await runTurn(sel('s-big', 'b1'), { prompt: '/big-skill' });
  assert.ok(rBig.json.injected_bytes > 150000, `big result too small: ${rBig.json.injected_bytes}`);
  assert.ok(rBig.json.rendered_context.includes('BIG_SKILL_TAIL_MARKER'));

  // 5. Privacy gate: prompt match (mandatory wake), prior-turn match (mandatory wake),
  //    R2-F1a candidate-description-only match, R2-F1b mandatory non-wake preserved, AND unreadable policy
  const policyPath = path.join(HOME_DIR, 'config', 'dispatch-never-send');
  fs.writeFileSync(policyPath, 'SECRET_CLIENT_X\nDESC_SECRET_TOKEN_9912\nZQPRIVATE9\n');

  // The scratch copy of the request text is owner-only while the shared scanner reads it
  const wrapDir = path.join(TMP, 'jq-observer');
  const scanLog = path.join(TMP, 'scan-observed.log');
  fs.mkdirSync(wrapDir, { recursive: true });
  fs.writeFileSync(path.join(wrapDir, 'jq'), [
    '#!/usr/bin/env bash',
    'ls -ld "$SCAN_STATE"/never-send-scan.* "$SCAN_STATE"/never-send-scan.*/* >>"$SCAN_LOG" 2>/dev/null',
    'exec "$TEST_REAL_JQ" "$@"',
    '',
  ].join('\n'), { mode: 0o755 });
  fs.chmodSync(STATE_DIR, 0o755);

  hitOrder = [];
  const pPrompt = await runTurn(sel('s-priv', 'p1'), { prompt: 'stale: worker SECRET_CLIENT_X is stuck' }, {
    PATH: `${wrapDir}:${process.env.PATH}`, SCAN_STATE: STATE_DIR, SCAN_LOG: scanLog,
  });
  assert.equal(pPrompt.json.status, 'degraded_privacy');
  assert.ok(pPrompt.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);
  const observed = fs.readFileSync(scanLog, 'utf8').trim().split('\n');
  assert.ok(observed.some((l) => l.startsWith('-rw-------')), `no scratch file observed: ${observed.join(' | ')}`);
  assert.ok(observed.every((l) => /^(drwx------|-rw-------)/.test(l)), `scratch not owner-only: ${observed.join(' | ')}`);
  assert.deepEqual(scanLeftovers(), []);
  // F14: the degraded banner names the mandatory procedures it did not load
  assert.ok(pPrompt.json.rendered_context.includes('project-management'), pPrompt.json.rendered_context);
  assert.ok(pPrompt.json.rendered_context.includes('secondmate-provisioning'));
  capture('degraded-privacy', pPrompt.json);

  // Prior-turn-only secret (benign prompt on t2, secret only in prior_turns!)
  const pPrior = await runTurn(sel('s-priv', 'p2'), { prompt: 'stale: inspect again' });
  assert.equal(pPrior.json.status, 'degraded_privacy');
  assert.ok(pPrior.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);

  // R2-F1a: Candidate-description-only secret (prompt & prior turns are 100% benign!)
  const pDesc = await runTurn(sel('s-priv-desc', 'pd1'), { prompt: 'Run billing reconciliation workflow' });
  assert.equal(pDesc.json.status, 'degraded_privacy');
  assert.equal(hitOrder.length, 0);

  // R2-F1b: Privacy-path non-wake mandatory skill preserved
  const pNonWake = await runTurn(sel('s-priv-nw', 'pnw1'), { prompt: 'Initialize a new Firstmate project SECRET_CLIENT_X' });
  assert.equal(pNonWake.json.status, 'degraded_privacy');
  assert.ok(pNonWake.json.active_skills.includes('project-management'));
  assert.equal(hitOrder.length, 0);

  // F14: a withheld turn with no lexical candidate still degrades and names every mandatory procedure
  const pEmpty = await runTurn(sel('s-priv-empty', 'pe1'), { prompt: 'zzqx ZQPRIVATE9' });
  assert.equal(pEmpty.json.status, 'degraded_privacy', JSON.stringify(pEmpty.json));
  assert.equal(pEmpty.json.active_skills.length, 0);
  for (const nm of ['project-management', 'secondmate-provisioning', 'stuck-crewmate-recovery']) {
    assert.ok(pEmpty.json.rendered_context.includes(nm), `banner omits ${nm}`);
  }
  assert.equal(hitOrder.length, 0);

  // Unreadable policy file -> fail-closed 0 outbound bytes + mandatory preserved
  const badCfgDir = path.join(TMP, 'bad_cfg');
  fs.mkdirSync(badCfgDir, { recursive: true });
  const unrPolicy = path.join(badCfgDir, 'dispatch-never-send');
  fs.writeFileSync(unrPolicy, 'ANY\n');
  fs.chmodSync(unrPolicy, 0o000);
  const pUnr = await runTurn([...sel('s-priv-unr', 'pu1'), '--config-dir', badCfgDir], { prompt: 'stale: worker stuck' });
  fs.chmodSync(unrPolicy, 0o600);
  assert.equal(pUnr.json.status, 'degraded_privacy');
  assert.ok(pUnr.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);
  fs.unlinkSync(policyPath);

  // 5b. Marked regions: markers without the directive withhold; with it the region is removed from
  //     the current request, from later prior turns, and from persisted state; bad markers withhold.
  const MARK = 'MARKED_PRIVATE_DETAIL_771';
  const marked = (text) => `Create a Firstmate project\n<!-- dispatch-never-send:start -->\n${text}\n<!-- dispatch-never-send:end -->\nplease`;
  hitOrder = [];
  const mNoDirective = await runTurn(sel('s-mark-none', 'mn1'), { prompt: marked(MARK) });
  assert.equal(mNoDirective.json.status, 'degraded_privacy');
  assert.equal(hitOrder.length, 0);

  fs.writeFileSync(policyPath, '# dispatch-never-send marked-sections\n');
  sentBodies = [];
  const m1 = await runTurn(sel('s-mark', 'mk1'), { prompt: marked(MARK) });
  assert.equal(m1.json.status, 'picked', JSON.stringify(m1.json));
  assert.ok(m1.json.active_skills.includes('project-management'));
  const m2 = await runTurn(sel('s-mark', 'mk2'), { prompt: 'Continue setting up that project', assistant_summary: marked(`${MARK}_SUMMARY`) });
  assert.equal(m2.json.status, 'picked');
  const m3 = await runTurn(sel('s-mark', 'mk3'), { prompt: 'Finish setting up that project' });
  assert.equal(m3.json.status, 'picked');
  assert.ok(sentBodies.length >= 6, `expected provider requests, got ${sentBodies.length}`);
  assert.ok(sentBodies.every((b) => !b.includes(MARK)), 'marked text reached a provider request');
  assert.ok(sentBodies.some((b) => b.includes('Create a Firstmate project')), 'unmarked text was not sent');
  assert.ok(!fs.readFileSync(path.join(STATE_DIR, 's-mark.json'), 'utf8').includes(MARK), 'marked text was persisted');

  for (const [i, bad] of [
    `<!--dispatch-never-send:start-->\n${MARK}\n<!--dispatch-never-send:end-->`,
    `<!-- Dispatch-Never-Send:start -->\n${MARK}\n<!-- dispatch-never-send:end -->`,
    `<!-- dispatch-never-send:start -->\n${MARK}`,
    `<!-- dispatch-never-send:start -->\n<!-- dispatch-never-send:start -->\n${MARK}\n<!-- dispatch-never-send:end -->`,
    `text <!-- dispatch-never-send:start --> ${MARK} <!-- dispatch-never-send:end -->`,
  ].entries()) {
    sentBodies = [];
    const mBad = await runTurn(sel(`s-mark-bad${i}`, 'b1'), { prompt: `Add and initialize a Firstmate project repository\n${bad}` });
    assert.equal(mBad.json.status, 'degraded_privacy', `malformed marker ${i} was not withheld`);
    assert.ok(mBad.json.active_skills.includes('project-management'), `malformed marker ${i} lost the mandatory skill`);
    const mNext = await runTurn(sel(`s-mark-bad${i}`, 'b2'), { prompt: 'Continue setting up that project' });
    assert.equal(mNext.json.status, 'picked', `turn after malformed marker ${i} stayed withheld`);
    assert.ok(sentBodies.length > 0 && sentBodies.every((b) => !b.includes(MARK)), `malformed marker ${i} text was sent`);
  }

  // A prompt is not a brief: text outside a `## Firstmate spec` section is kept and sent with it
  sentBodies = [];
  const mSections = await runTurn(sel('s-mark-sections', 'ms1'), {
    prompt: 'OUTSIDE_BEFORE_SECTION create a Firstmate project\n\n## Firstmate spec\nINSIDE_SPEC_SECTION\n\n## Other notes\nOUTSIDE_AFTER_SECTION',
  });
  assert.equal(mSections.json.status, 'picked', JSON.stringify(mSections.json));
  for (const part of ['OUTSIDE_BEFORE_SECTION', '## Firstmate spec', 'INSIDE_SPEC_SECTION', 'OUTSIDE_AFTER_SECTION']) {
    assert.ok(sentBodies.some((body) => body.includes(part)), `the request lost prompt text: ${part}`);
  }

  // Session state written before this filter existed: a marked region in a stored prior turn is
  // removed before the next request and from the rewritten state; a malformed one withholds
  const legacyState = (session, userText) => fs.writeFileSync(path.join(STATE_DIR, `${session}.json`), JSON.stringify({
    schema_version: 1, active_skills: [], injected_skills: {}, turns_by_id: {}, compaction_epoch: 0,
    prior_turns: [{ user: userText, assistant_summary: `summary\n<!-- dispatch-never-send:start -->\n${MARK}_OLD_SUMMARY\n<!-- dispatch-never-send:end -->`, active_skills: [] }],
  }));
  legacyState('s-legacy', `LEGACY_KEPT_TEXT\n<!-- dispatch-never-send:start -->\n${MARK}_OLD\n<!-- dispatch-never-send:end -->`);
  sentBodies = [];
  const mLegacy = await runTurn(sel('s-legacy', 'lg1'), { prompt: 'Create a Firstmate project' });
  assert.equal(mLegacy.json.status, 'picked', JSON.stringify(mLegacy.json));
  assert.ok(sentBodies.length > 0 && sentBodies.every((body) => !body.includes(MARK)), 'a stored marked region was sent');
  assert.ok(sentBodies.some((body) => body.includes('LEGACY_KEPT_TEXT')), 'the unmarked part of the stored turn was not sent');
  assert.ok(!fs.readFileSync(path.join(STATE_DIR, 's-legacy.json'), 'utf8').includes(MARK), 'a stored marked region stayed in state');

  legacyState('s-legacy-bad', `<!-- dispatch-never-send:start -->${MARK}_OLD<!-- dispatch-never-send:end -->`);
  sentBodies = [];
  hitOrder = [];
  const mLegacyBad = await runTurn(sel('s-legacy-bad', 'lb1'), { prompt: 'Add and initialize a Firstmate project repository' });
  assert.equal(mLegacyBad.json.status, 'degraded_privacy', JSON.stringify(mLegacyBad.json));
  assert.ok(mLegacyBad.json.active_skills.includes('project-management'));
  assert.equal(hitOrder.length, 0);
  assert.ok(!fs.readFileSync(path.join(STATE_DIR, 's-legacy-bad.json'), 'utf8').includes(MARK), 'a malformed stored region stayed in state');
  const mLegacyNext = await runTurn(sel('s-legacy-bad', 'lb2'), { prompt: 'Continue setting up that project' });
  assert.equal(mLegacyNext.json.status, 'picked');
  assert.ok(sentBodies.length > 0 && sentBodies.every((body) => !body.includes(MARK)), 'a malformed stored region was sent later');
  fs.unlinkSync(policyPath);

  // 6. Dual outage (mandatory wake + non-wake preserved) + post-advance replay during outage (0 HTTP)
  orMode = '503';
  hitOrder = [];
  const replay = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(replay.json.idempotent_replay, true);
  assert.equal(hitOrder.length, 0);

  const dualWake = await runTurn(sel('s-dual1', 'dw1'), { prompt: 'stale: worker unresponsive' });
  assert.equal(dualWake.json.status, 'degraded_outage');
  assert.ok(dualWake.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.ok(dualWake.json.rendered_context.includes('project-management'), 'outage banner omits unloaded mandatory skill');
  capture('degraded-outage', dualWake.json);

  const dualNonWake = await runTurn(sel('s-dual2', 'dnw1'), { prompt: 'Add and initialize a Firstmate project repository' });
  assert.equal(dualNonWake.json.status, 'degraded_outage');
  assert.ok(dualNonWake.json.active_skills.includes('project-management'));
  orMode = 'ok';

  // 7. All 4 conflict fields under reused turn_id
  const cPrompt = await runTurn(sel('s1', 't1'), { prompt: 'MUTATED' }, {}, true);
  const cSummary = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project', assistant_summary: 'DIFF' }, {}, true);
  const cWs = await runTurn(sel('s1', 't1', TMP), { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  const cHarn = await runTurn(sel('s1', 't1', REPO, 'omp'), { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  for (const cf of [cPrompt, cSummary, cWs, cHarn]) {
    assert.equal(cf.code, 2);
    assert.equal(cf.json.status, 'conflict');
  }

  // 7b. Replay and conflict hold for the first turn after more than 50 later turns
  await runTurn(sel('s-long', 'L0'), { prompt: '/tdd first' });
  await Promise.all(Array.from({ length: 52 }, (_, i) => runTurn(sel('s-long', `L${i + 1}`), { prompt: `/tdd later ${i}` })));
  hitOrder = [];
  const longReplay = await runTurn(sel('s-long', 'L0'), { prompt: '/tdd first' });
  assert.equal(longReplay.json.idempotent_replay, true);
  assert.equal(hitOrder.length, 0);
  const longConflict = await runTurn(sel('s-long', 'L0'), { prompt: '/tdd changed' }, {}, true);
  assert.equal(longConflict.code, 2);

  // 7c. A replay revalidates its skills now: after compaction it re-inlines, after tampering it refuses
  const tddFile = path.join(AUTH_USER, 'tdd/SKILL.md');
  const origTdd = fs.readFileSync(tddFile, 'utf8');
  const rp1 = await runTurn(sel('s-rep', 'rp1'), { prompt: '/tdd one' });
  assert.equal(rp1.json.deliveries[0].mode, 'inline');
  const rp2 = await runTurn(sel('s-rep', 'rp2'), { prompt: '/tdd two' });
  assert.equal(rp2.json.deliveries[0].mode, 'continue');
  await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's-rep', '--state-dir', STATE_DIR]);
  const rp2Replay = await runTurn(sel('s-rep', 'rp2'), { prompt: '/tdd two' });
  assert.equal(rp2Replay.json.idempotent_replay, true);
  assert.equal(rp2Replay.json.deliveries[0].mode, 'inline', 'replay after compaction kept a stale continue stub');
  assert.ok(rp2Replay.json.rendered_context.includes('# Test-Driven Development'));
  assert.equal(rp2Replay.json.compaction_epoch, 1);
  const rp3 = await runTurn(sel('s-rep', 'rp3'), { prompt: '/tdd three' });
  assert.equal(rp3.json.deliveries[0].mode, 'continue');
  fs.writeFileSync(tddFile, origTdd + '\nTAMPERED_AFTER_SELECTION\n');
  const rpTampered = await runTurn(sel('s-rep', 'rp1'), { prompt: '/tdd one' });
  fs.writeFileSync(tddFile, origTdd);
  assert.equal(rpTampered.json.idempotent_replay, true);
  assert.equal(rpTampered.json.status, 'refused_source');
  assert.equal(rpTampered.json.refused[0].reason, 'delivery_content_sha256_changed');
  assert.ok(!rpTampered.json.rendered_context.includes('Test-Driven Development'), 'replay returned a stored body without revalidation');

  // 8. Concurrent duplicate turns + stale-PID lock reclaim + 1500ms slow provider (no artificial timeout!)
  const contend = async (session, turn, count) => {
    hitOrder = [];
    const results = await Promise.all(Array.from({ length: count }, () =>
      runTurn(sel(session, turn), { prompt: 'Create a Firstmate project' }, { FM_SKILL_CALL_TIMEOUT_MS: '5000' })));
    assert.equal(hitOrder.filter((h) => h === 'or').length, 1, `${session}: expected one provider call, got ${JSON.stringify(hitOrder)}`);
    assert.equal(results.filter((r) => r.json.idempotent_replay).length, count - 1, `${session}: expected ${count - 1} replays`);
    return results;
  };
  // A contender that died at any stage (temp file, entering, or holding a ticket, with a whole,
  // empty, or partial record) is cleared at once: no hang, one provider call, the rest replay
  const plantDeadContender = (session) => {
    const lockDir = path.join(STATE_DIR, `${session}.lock.d`);
    fs.mkdirSync(lockDir, { recursive: true });
    const dead = (n) => `999999-${String(n).repeat(16)}`;
    fs.writeFileSync(path.join(lockDir, `.tmp-${dead(1)}`), '{"pid":9');
    fs.writeFileSync(path.join(lockDir, `.tmp2-${dead(2)}`), '');
    fs.writeFileSync(path.join(lockDir, `entering-${dead(3)}`), JSON.stringify({ pid: 999999, id: dead(3), at: 1 }));
    fs.writeFileSync(path.join(lockDir, `ticket-000000000001-${dead(4)}`), JSON.stringify({ pid: 999999, id: dead(4), seq: 1, at: 1 }));
    fs.writeFileSync(path.join(lockDir, `ticket-000000000002-${dead(5)}`), '');
    return lockDir;
  };
  orDelayMs = 1500;
  plantDeadContender('s-conc');
  await contend('s-conc', 'c1', 5);
  orDelayMs = 20;
  const compactLockDir = plantDeadContender('s-conc-compact');
  await runTurn(sel('s-conc-compact', 'k1'), { prompt: '/tdd' });
  plantDeadContender('s-conc-compact');
  const [compactA, compactB] = await Promise.all([1, 2].map(() =>
    execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's-conc-compact', '--state-dir', STATE_DIR])));
  assert.deepEqual([JSON.parse(compactA.stdout).compaction_epoch, JSON.parse(compactB.stdout).compaction_epoch].sort(), [1, 2]);
  assert.deepEqual(fs.readdirSync(compactLockDir), [], 'dead contender files were left in the lock directory');
  for (const lockDir of fs.readdirSync(STATE_DIR).filter((n) => n.endsWith('.lock.d'))) {
    assert.deepEqual(fs.readdirSync(path.join(STATE_DIR, lockDir)), [], `${lockDir} still holds lock files`);
  }

  // 8b. A turn needs the host event's identity: the picker does not invent one
  const noTurnId = await runTurn(sel('s-noid', null), { prompt: '/tdd' }, {}, true);
  assert.equal(noTurnId.code, 1);
  assert.equal(noTurnId.json, null);
  assert.ok(!fs.existsSync(path.join(STATE_DIR, 's-noid.json')));

  // 9. Delivery-time SHA-256 tamper & narrow-root refusal INSIDE selectTurn(), against a real cache file
  const cacheFile = path.join(TMP, 'tamper-cache.json');
  const warm = await runTurn(sel('s-cache', 'w1'), { prompt: '/tdd' }, {}, false, cacheFile);
  assert.equal(warm.json.status, 'explicit_slash');
  const pristineCache = fs.readFileSync(cacheFile, 'utf8');

  // A cached record whose hash does not match the file on disk is refused at delivery
  const stale = JSON.parse(pristineCache);
  stale.skills.find((s) => s.name === 'project-management').content_sha256 = '0'.repeat(64);
  fs.writeFileSync(cacheFile, JSON.stringify(stale));
  const rTamper = await runTurn(sel('s-tamp', 'tm1'), { prompt: '/project-management' }, {}, false, cacheFile);
  assert.equal(rTamper.json.status, 'refused_source', JSON.stringify(rTamper.json));
  assert.equal(rTamper.json.refused[0].reason, 'delivery_content_sha256_changed');

  // A cache that keeps its signature but names a broad root and a docs/SKILL.md target is not trusted
  const docsSkill = fs.realpathSync(path.join(REPO, 'docs/SKILL.md'));
  const broad = JSON.parse(pristineCache);
  broad.authorized_skill_roots = [fs.realpathSync(REPO), fs.realpathSync(TMP)];
  broad.skills.push({
    name: 'sneaky-docs',
    description: 'Points at repo/docs/SKILL.md',
    is_agent_only: false,
    entry_path: path.join(AUTH_USER, 'bad-in-repo/SKILL.md'),
    realpath: docsSkill,
    content_sha256: createHash('sha256').update(fs.readFileSync(docsSkill, 'utf8'), 'utf8').digest('hex'),
  });
  fs.writeFileSync(cacheFile, JSON.stringify(broad));
  const rSneaky = await runTurn(sel('s-sneak', 'sn1'), { prompt: '/sneaky-docs' }, {}, false, cacheFile);
  assert.equal(rSneaky.json.status, 'refused_source', JSON.stringify(rSneaky.json));
  assert.ok(rSneaky.json.refused[0].reason.includes('target_outside_authorized_skill_roots'));
  assert.ok(!rSneaky.json.rendered_context.includes('IN-REPO NON-SKILL-DIR SECRET'));

  // A cached record without a content hash is never delivered
  const hashless = JSON.parse(pristineCache);
  delete hashless.skills.find((s) => s.name === 'tdd').content_sha256;
  fs.writeFileSync(cacheFile, JSON.stringify(hashless));
  const rHashless = await runTurn(sel('s-hashless', 'h1'), { prompt: '/tdd' }, {}, false, cacheFile);
  assert.equal(rHashless.json.status, 'refused_source');
  assert.equal(rHashless.json.refused[0].reason, 'missing_content_sha256');

  // A caller cannot supply its own index
  const rIndexArg = await runTurn([...sel('s-idx', 'i1'), '--index-json', cacheFile], { prompt: '/tdd' }, {}, true);
  assert.equal(rIndexArg.code, 1);
  assert.equal(rIndexArg.json, null);

  assert.deepEqual(scanLeftovers(), []);
  console.log('RESILIENCE_V4_ALL_OK');
} finally {
  for (const s of pendingSockets) try { s.destroy(); } catch {}
  server.close();
}
JS

if TEST_ROOT="$ROOT" TEST_TMP="$TMP_ROOT" TEST_REAL_JQ="$(command -v jq)" node "$RES_RUNNER" | grep -q "RESILIENCE_V4_ALL_OK"; then
  pass "C4 full resilience suite passes (privacy incl. R2-F1a/b, marked regions, private scratch, 503 & R2-F1c timeout, dual outage, compaction, replay revalidation, cache tamper/narrow-root, conflicts, dead-contender lock recovery, required turn id, R2-F4 near-miss)"
else
  fail "C4 resilience suite failed"
fi

for capture_file in "$TMP_ROOT"/captures/*.json; do
  capture_delivered=()
  while IFS= read -r capture_name; do
    [ -z "$capture_name" ] || capture_delivered+=("$capture_name")
  done < <(jq -r '.delivered[]' "$capture_file")
  leak_check_context "picker turn $(basename "$capture_file" .json)" "$(jq -r '.rendered_context' "$capture_file")" "user turn" \
    ${capture_delivered[@]+"${capture_delivered[@]}"}
done

# The detector still rejects a real captured request once the catalog is listed in it
LEAK_MUTANT="$TMP_ROOT/leak-real-mutant.json"
jq -n --arg ctx "$(jq -r '.rendered_context' "$TMP_ROOT/captures/picked-inline.json")" \
  --arg listing "$(jq -r '.skills[] | "- \(.name): \(.description)"' "$CATALOG_FILE")" \
  '{system: [], tools: [], messages: [{role: "user", content: ($ctx + "\n" + $listing)}]}' >"$LEAK_MUTANT"
if python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$LEAK_MUTANT" project-management >/dev/null; then
  fail "C1 wire-leak detector missed a catalog listing added to a real captured request"
else
  pass "C1 wire-leak detector rejects a real captured request once the catalog is listed in it"
fi

# ---------------------------------------------------------------------------
# 4. Claude hook & omp extension boundary tests
# ---------------------------------------------------------------------------
export FM_SKILL_CACHE_PATH="$TMP_ROOT/hook-index.json"
hook_slash_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit <<<"{\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\",\"prompt\":\"/tdd write unit tests\"}")
if jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | contains("# Test-Driven Development"))' <<<"$hook_slash_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh delivers exact tdd/SKILL.md body via UserPromptSubmit on /tdd"
else
  fail "bin/fm-claude-skill-hook.sh failed /tdd delivery: $hook_slash_out"
fi

leak_check_context "Claude hook /tdd" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$hook_slash_out")" "/tdd write unit tests" tdd

# Turn identity: <session-id> <event-json-fields>; prints the receipt the hook logged for the turn.
HOOK_RECEIPTS="$TMP_ROOT/hook-receipts.jsonl"
hook_turn() {
  local sid=$1 fields=$2
  jq -cn --arg sid "$sid" --arg cwd "$REPO_DIR" --argjson fields "$fields" '{session_id: $sid, cwd: $cwd} + $fields' |
    FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_RECEIPT_LOG="$HOOK_RECEIPTS" \
      FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
last_receipt() { tail -n 1 "$HOOK_RECEIPTS"; }
TRANSCRIPT="$TMP_ROOT/transcript.jsonl"
printf '%s\n' '{"type":"user"}' '{"type":"assistant"}' >"$TRANSCRIPT"
tx_event=$(jq -cn --arg tx "$TRANSCRIPT" '{transcript_path: $tx, prompt: "/tdd write unit tests"}')
hook_turn hook-ids "$tx_event" >/dev/null
tx_first=$(last_receipt)
hook_retry_out=$(hook_turn hook-ids "$tx_event")
tx_retry=$(last_receipt)
hook_turn hook-ids "$(jq -c '.prompt = "/tdd write other tests"' <<<"$tx_event")" >/dev/null
tx_other_prompt=$(last_receipt)
printf '%s\n' '{"type":"user"}' '{"type":"assistant"}' >>"$TRANSCRIPT"
hook_turn hook-ids "$tx_event" >/dev/null
tx_later=$(last_receipt)
if jq -e -n --argjson a "$tx_first" --argjson b "$tx_retry" --argjson c "$tx_other_prompt" --argjson d "$tx_later" '
    ($a.turn_id | test("^cc-tx-2-[0-9a-f]{12}$"))
    and $a.result.idempotent_replay == false
    and $b.turn_id == $a.turn_id and $b.result.idempotent_replay == true
    and ($c.turn_id | test("^cc-tx-2-[0-9a-f]{12}$")) and $c.turn_id != $a.turn_id and $c.result.idempotent_replay == false
    and ($d.turn_id | test("^cc-tx-4-[0-9a-f]{12}$")) and $d.result.idempotent_replay == false' >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | contains("# Test-Driven Development")' <<<"$hook_retry_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh replays a retried event after its commit and separates another prompt and a later turn"
else
  fail "hook turn ids are wrong: first=$tx_first retry=$tx_retry other=$tx_other_prompt later=$tx_later"
fi

hook_turn hook-ids '{"prompt": "/tdd with no transcript"}' >/dev/null
ev_first=$(last_receipt)
hook_turn hook-ids '{"prompt": "/tdd with no transcript"}' >/dev/null
ev_retry=$(last_receipt)
hook_turn hook-ids '{"turn_id": "host-turn-7", "prompt": "/tdd with a host id"}' >/dev/null
host_first=$(last_receipt)
hook_conflict_out=$(hook_turn hook-ids '{"turn_id": "host-turn-7", "prompt": "/tdd with a changed prompt"}')
if jq -e -n --argjson a "$ev_first" --argjson b "$ev_retry" --argjson h "$host_first" '
    ($a.turn_id | test("^cc-ev-[0-9a-f]{16}$")) and $b.turn_id == $a.turn_id and $b.result.idempotent_replay == true
    and $h.turn_id == "host-turn-7"' >/dev/null &&
  jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">"))' <<<"$hook_conflict_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh uses the host turn id, falls back to the prompt hash, and reports a turn id conflict"
else
  fail "hook host id, fallback id, or conflict notice is wrong: ev=$ev_first retry=$ev_retry host=$host_first conflict=$hook_conflict_out"
fi

# A Claude worker's first prompt is a doorbell naming the launch-brief record, not the brief.
# Both providers are unreachable here, so the mandatory skill can only come from the brief text.
DOORBELL_STATE="$TMP_ROOT/doorbell-state"
mkdir -p "$DOORBELL_STATE"
doorbell=$(printf '%s\n' 'Create, seed, recover, or retire a persistent secondmate home.' |
  FM_STATE_OVERRIDE="$DOORBELL_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
run_doorbell_hook() {  # <session-id> <prompt>
  jq -cn --arg sid "$1" --arg cwd "$REPO_DIR" --arg prompt "$2" '{session_id: $sid, cwd: $cwd, prompt: $prompt}' |
    env -u OPENROUTER_API_KEY FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$DOORBELL_STATE" FM_SKILL_ONLY_ROOTS=1 \
      FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
hook_doorbell_out=$(run_doorbell_hook hook-doorbell "$doorbell"$'\n'': another line')
if jq -e '.hookSpecificOutput.additionalContext | contains("# Secondmate Provisioning")' <<<"$hook_doorbell_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh selects from the launch-brief record a doorbell names"
else
  fail "bin/fm-claude-skill-hook.sh did not resolve the launch-brief doorbell: $hook_doorbell_out"
fi
leak_check_context "Claude hook launch-brief doorbell" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$hook_doorbell_out")" "$doorbell" secondmate-provisioning project-management

# A doorbell naming a record outside this state's operational inbox is not opened
OTHER_STATE="$TMP_ROOT/other-state"
mkdir -p "$OTHER_STATE"
foreign_doorbell=$(printf '%s\n' 'Create, seed, recover, or retire a persistent secondmate home.' |
  FM_STATE_OVERRIDE="$OTHER_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
hook_foreign_out=$(run_doorbell_hook hook-doorbell-foreign "$foreign_doorbell")
if jq -e '(.hookSpecificOutput.additionalContext // "") | contains("# Secondmate Provisioning") | not' <<<"$hook_foreign_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh ignores a doorbell record outside its own operational inbox"
else
  fail "bin/fm-claude-skill-hook.sh opened a foreign doorbell record: $hook_foreign_out"
fi

hook_compact_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event compact <<<"{\"hook_event_name\":\"SessionStart\",\"source\":\"compact\",\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\"}")
if [ "$hook_compact_out" = "{}" ] && [ "$(jq -r '.compaction_epoch' "$STATE_DIR/hook-s1.json")" -eq 1 ]; then
  pass "bin/fm-claude-skill-hook.sh handles SessionStart compact and increments compaction_epoch"
else
  fail "bin/fm-claude-skill-hook.sh failed compact reset: $hook_compact_out"
fi

omp_ext_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_RECEIPT_LOG="$TMP_ROOT/omp-receipts.jsonl" \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  TEST_ROOT="$ROOT" TEST_REPO="$REPO_DIR" \
  node --experimental-strip-types -e '
import assert from "node:assert/strict";
import fs from "node:fs";
import ext from "./extensions/omp-zero-ctx-skill-picker.ts";
const handlers = {};
ext({ on: (ev, fn) => { handlers[ev] = fn; } });
const entries = [];
const ctx = { cwd: process.env.TEST_REPO, sessionManager: { getSessionId: () => "omp-ext-s1", getEntries: () => entries } };
const receipts = () => fs.readFileSync(process.env.FM_SKILL_RECEIPT_LOG, "utf8").trim().split("\n").map((l) => JSON.parse(l));
// Native /skill:tdd must pass through undefined so omp expands once without duplication
const nativeRes = await handlers.before_agent_start({ prompt: "/skill:tdd write tests" }, ctx);
assert.equal(nativeRes, undefined);
const expandedRes = await handlers.before_agent_start({ prompt: "[IMPORTANT: User invoked the \"tdd\" skill; follow its instructions. Full skill below.]\n\n# Test-Driven Development" }, ctx);
assert.equal(expandedRes, undefined);
// Explicit /tdd (non-native slash) delivers hidden custom message
const slashRes = await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
assert.equal(slashRes.message.customType, "fm-skill-delivery");
assert.equal(slashRes.message.display, false);
assert.ok(slashRes.message.content.includes("# Test-Driven Development"));
// A retry of the same event, even after its commit, replays; another prompt and a later turn do not
const retryRes = await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
assert.ok(retryRes.message.content.includes("# Test-Driven Development"));
await handlers.before_agent_start({ prompt: "/tdd write other tests" }, ctx);
entries.push({ id: "entry-a", message: { role: "assistant", content: "done" } });
await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
const [first, retry, other, later] = receipts();
assert.match(first.turn_id, /^omp-0-[0-9a-f]{12}$/);
assert.equal(first.result.idempotent_replay, false);
assert.equal(retry.turn_id, first.turn_id);
assert.equal(retry.result.idempotent_replay, true);
assert.match(other.turn_id, /^omp-0-[0-9a-f]{12}$/);
assert.notEqual(other.turn_id, first.turn_id);
assert.equal(other.result.idempotent_replay, false);
assert.match(later.turn_id, /^omp-1-entry-a-[0-9a-f]{12}$/);
assert.equal(later.result.idempotent_replay, false);
// A host event id is used as given; reusing it for a different request is reported, not hidden
await handlers.before_agent_start({ id: "omp-host-9", prompt: "/tdd host id" }, ctx);
assert.equal(receipts().at(-1).turn_id, "omp-host-9");
const conflictRes = await handlers.before_agent_start({ id: "omp-host-9", prompt: "/tdd changed" }, ctx);
assert.ok(conflictRes.message.content.startsWith("<skill-picker-notice status=\"conflict\">"));
// session_compact resets injected_skills
await handlers.session_compact({}, ctx);
console.log("OMP_EXT_BOUNDARY_OK");
console.log(JSON.stringify({ content: slashRes.message.content }));
')
if printf '%s\n' "$omp_ext_out" | grep -q "OMP_EXT_BOUNDARY_OK" && [ "$(jq -r '.compaction_epoch' "$STATE_DIR/omp-ext-s1.json")" -eq 1 ]; then
  pass "extensions/omp-zero-ctx-skill-picker.ts handles before_agent_start, /skill: passthrough, retry-stable turn ids, conflict notice, and session_compact"
else
  fail "extensions/omp-zero-ctx-skill-picker.ts boundary check failed: $omp_ext_out"
fi
leak_check_context "omp extension /tdd" "$(printf '%s\n' "$omp_ext_out" | tail -n 1 | jq -r '.content')" "/tdd write tests" tdd

# ---------------------------------------------------------------------------
# 4b. Interactive launch: opted-in sessions get the picker wiring, others run unchanged
# ---------------------------------------------------------------------------
EXEC_BIN="$TMP_ROOT/exec-bin"
EXEC_HOME="$TMP_ROOT/exec-home"
EXEC_STATE="$TMP_ROOT/exec-state"
mkdir -p "$EXEC_BIN" "$EXEC_HOME/config"
for tool in claude omp; do
  cat >"$EXEC_BIN/$tool" <<'SH'
#!/usr/bin/env bash
jq -cn '$ARGS.positional' --args -- "$@" >"$EXEC_ARGV_LOG"
SH
  chmod +x "$EXEC_BIN/$tool"
done
run_exec() {  # <tool> [args...]
  local tool=$1
  shift
  EXEC_ARGV_LOG="$TMP_ROOT/exec-argv.json" CLAUDE_LAUNCH_BIN="$EXEC_BIN/claude" OMP_BIN="$EXEC_BIN/omp" \
    FM_HOME="$EXEC_HOME" FM_SKILL_STATE_DIR="$EXEC_STATE" \
    bash "$ROOT/bin/fm-claude-skill-hook.sh" "--exec-$tool" "$@"
  cat "$TMP_ROOT/exec-argv.json"
}

exec_off_claude=$(run_exec claude -- --model example "first prompt")
exec_off_omp=$(run_exec omp --cwd /tmp/example)
if [ "$exec_off_claude" = '["--model","example","first prompt"]' ] && [ "$exec_off_omp" = '["--cwd","/tmp/example"]' ]; then
  pass "interactive launch without the toggle runs claude and omp with the caller's arguments unchanged"
else
  fail "interactive launch without the toggle changed the arguments: claude=$exec_off_claude omp=$exec_off_omp"
fi

: >"$EXEC_HOME/config/zero-context-skills"
printf '%s\n' '{"model":"example","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"true"}]}]}}' >"$TMP_ROOT/user-settings.json"
exec_on_claude=$(run_exec claude -- --settings "$TMP_ROOT/user-settings.json" --model example "first prompt")
exec_settings=$(jq -r '.[2]' <<<"$exec_on_claude")
if jq -e '.[0] == "--disable-slash-commands" and .[1] == "--settings" and .[3:] == ["--model","example","first prompt"]' <<<"$exec_on_claude" >/dev/null &&
  jq -e '.model == "example"
    and (.hooks.UserPromptSubmit | length) == 2
    and .hooks.UserPromptSubmit[0].hooks[0].command == "true"
    and (.hooks.UserPromptSubmit[1].hooks[0] | .type == "command" and (.command | endswith("fm-claude-skill-hook.sh --event submit")))
    and (.hooks.SessionStart | length) == 1
    and .hooks.SessionStart[0].matcher == "compact"
    and (.hooks.SessionStart[0].hooks[0].command | endswith("fm-claude-skill-hook.sh --event compact"))' <<<"$exec_settings" >/dev/null; then
  pass "opted-in interactive claude launch disables slash commands and merges the submit and compact hooks into --settings"
else
  fail "opted-in interactive claude launch is not wired: $exec_on_claude"
fi

# The registered commands work: the submit hook restores /<skill>, the compact hook resets the session
exec_submit_cmd=$(jq -r '.hooks.UserPromptSubmit[1].hooks[0].command' <<<"$exec_settings")
exec_compact_cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' <<<"$exec_settings")
exec_hook_out=$(jq -cn --arg cwd "$REPO_DIR" '{session_id: "exec-s1", cwd: $cwd, prompt: "/tdd write unit tests"}' |
  FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" bash -c "$exec_submit_cmd")
jq -cn --arg cwd "$REPO_DIR" '{hook_event_name: "SessionStart", source: "compact", session_id: "exec-s1", cwd: $cwd}' |
  bash -c "$exec_compact_cmd" >/dev/null
if jq -e '.hookSpecificOutput.additionalContext | contains("# Test-Driven Development")' <<<"$exec_hook_out" >/dev/null &&
  [ "$(jq -r '.compaction_epoch' "$EXEC_STATE/exec-s1.json")" -eq 1 ]; then
  pass "the interactive session's registered hooks deliver /tdd and reset on compact"
else
  fail "the interactive session's registered hooks did not work: $exec_hook_out"
fi
leak_check_context "interactive claude hook /tdd" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$exec_hook_out")" "/tdd write unit tests" tdd

exec_on_omp=$(run_exec omp --cwd /tmp/example)
exec_overlay=$(jq -r '.[1]' <<<"$exec_on_omp")
if jq -e --arg ext "$ROOT/extensions/omp-zero-ctx-skill-picker.ts" \
  '.[0] == "--config" and .[2] == "-e" and .[3] == $ext and .[4:] == ["--cwd","/tmp/example"]' <<<"$exec_on_omp" >/dev/null &&
  jq -e '.skills.manualSkills == ["*"] and .skills.enableSkillCommands == true' "$exec_overlay" >/dev/null &&
  [ -n "$(find "$exec_overlay" -type f -perm 600)" ]; then
  pass "opted-in interactive omp launch adds a private manual-skills overlay and the picker extension"
else
  fail "opted-in interactive omp launch is not wired: $exec_on_omp"
fi

# ---------------------------------------------------------------------------
# 4c. R2-F2 on the wire: real claude and omp launches against a loopback Anthropic API.
#     The detector reads the request body each tool really sent: system, tools, and messages.
# ---------------------------------------------------------------------------
WIRE_DIR="$TMP_ROOT/wire"
WIRE_WS="$WIRE_DIR/ws"
mkdir -p "$WIRE_DIR/cap" "$WIRE_DIR/home" "$WIRE_DIR/fm-home/config" "$WIRE_WS/.claude/skills"
cp -R "$AUTH_USER_SKILLS/tdd" "$AUTH_USER_SKILLS/quokka-one" "$AUTH_USER_SKILLS/quokka-two" "$WIRE_WS/.claude/skills/"
: >"$WIRE_DIR/fm-home/config/zero-context-skills"
cat >"$WIRE_DIR/server.mjs" <<'JS'
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const capDir = process.argv[2];
let count = 0;
const message = {
  id: 'msg_loopback', type: 'message', role: 'assistant', model: 'loopback',
  content: [{ type: 'text', text: 'ok' }], stop_reason: 'end_turn', stop_sequence: null,
  usage: { input_tokens: 1, output_tokens: 1 },
};
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    let parsed = null;
    try { parsed = JSON.parse(body); } catch {}
    if (req.method !== 'POST' || !/^\/v1\/messages(\?|$)/.test(req.url) || !parsed) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end('{"type":"error","error":{"type":"not_found_error","message":"loopback"}}');
      return;
    }
    fs.writeFileSync(path.join(capDir, `req-${String(++count).padStart(3, '0')}.json`), body);
    if (!parsed.stream) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(message));
      return;
    }
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    const ev = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    ev('message_start', { message: { ...message, content: [], stop_reason: null } });
    ev('content_block_start', { index: 0, content_block: { type: 'text', text: '' } });
    ev('content_block_delta', { index: 0, delta: { type: 'text_delta', text: 'ok' } });
    ev('content_block_stop', { index: 0 });
    ev('message_delta', { delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 1 } });
    ev('message_stop', {});
    res.end();
  });
});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(path.join(capDir, 'port'), String(server.address().port)));
JS

# The picker's own catalog for this workspace: what must not appear on the wire.
WIRE_CATALOG="$WIRE_DIR/catalog.json"
node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$WIRE_WS" --home "$WIRE_DIR/home" --no-cache --json >"$WIRE_CATALOG"

# wire_capture <label> <command...>: runs one real launch in the wire workspace and moves the
# request bodies it sent to cap/<label>/. Both skill-picker providers are unreachable.
wire_capture() {
  local label=$1
  shift
  (
    cd "$WIRE_WS" || exit 1
    env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN \
      -u CLAUDE_LAUNCH_BIN -u OMP_BIN -u OPENROUTER_API_KEY -u FM_ZERO_CONTEXT_SKILLS \
      HOME="$WIRE_DIR/home" CLAUDE_CONFIG_DIR="$WIRE_DIR/claude-config" \
      ANTHROPIC_BASE_URL="http://127.0.0.1:$wire_port" ANTHROPIC_API_KEY=sk-ant-loopback-key \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 \
      FM_HOME="$WIRE_DIR/fm-home" FM_SKILL_STATE_DIR="$WIRE_DIR/state" FM_SKILL_CACHE_PATH="$WIRE_DIR/index.json" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
      perl -e 'alarm shift; exec @ARGV' 240 "$@" </dev/null >"$WIRE_DIR/$label.out" 2>&1
  ) || true
  mkdir -p "$WIRE_DIR/cap/$label"
  find "$WIRE_DIR/cap" -maxdepth 1 -name 'req-*.json' -exec mv {} "$WIRE_DIR/cap/$label/" \;
  [ -n "$(find "$WIRE_DIR/cap/$label" -name 'req-*.json')" ] ||
    fail "the real $label launch sent no request to the loopback API: $(tail -n 5 "$WIRE_DIR/$label.out")"
}

# wire_expect_leak <label>: an unstripped launch must be rejected by the detector.
wire_expect_leak() {
  local label=$1 req rejected=0
  for req in "$WIRE_DIR/cap/$label"/req-*.json; do
    python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" >/dev/null || rejected=1
  done
  if [ "$rejected" -eq 1 ]; then
    pass "C1 wire-leak detector rejects the real unstripped $label request"
  else
    fail "C1 wire-leak detector passed every real unstripped $label request"
  fi
}

# wire_expect_clean <label> [delivered-skill-name...]: every request of an opted-in launch passes.
wire_expect_clean() {
  local label=$1 req
  shift
  for req in "$WIRE_DIR/cap/$label"/req-*.json; do
    python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" "$@" >/dev/null ||
      fail "C1 wire-leak detector found a catalog leak in the real opted-in $label request: $(python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" "$@" || true)"
  done
  pass "C1 wire-leak detector passes every real opted-in $label request (system, tools, messages)"
}

# wire_expect_text <label> <text>: some request of the launch carries <text> in a message.
wire_expect_text() {
  local label=$1 text=$2
  if cat "$WIRE_DIR/cap/$label"/req-*.json | jq -e -s --arg text "$text" \
    '[.[].messages[] | .content | if type == "string" then . else (.[] | .text // "") end] | any(contains($text))' >/dev/null; then
    pass "the real opted-in $label request delivers the skill text"
  else
    fail "the real opted-in $label request does not carry the skill text"
  fi
}

node "$WIRE_DIR/server.mjs" "$WIRE_DIR/cap" &
wire_server_pid=$!
wire_stop_server() {
  [ -z "$wire_server_pid" ] || kill "$wire_server_pid" 2>/dev/null || true
  wire_server_pid=''
}
trap 'wire_stop_server; fm_test_cleanup' EXIT
wire_port=''
for _ in $(seq 1 50); do
  if [ -s "$WIRE_DIR/cap/port" ]; then
    wire_port=$(cat "$WIRE_DIR/cap/port")
    break
  fi
  sleep 0.1
done
[ -n "$wire_port" ] || fail "the loopback API server did not start"

if command -v claude >/dev/null 2>&1; then
  claude_print=(--print --no-session-persistence --strict-mcp-config --mcp-config '{"mcpServers":{}}' --)
  wire_capture claude-control claude "${claude_print[@]}" "say hi"
  wire_expect_leak claude-control
  wire_capture claude-plain bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "${claude_print[@]}" "say hi"
  wire_expect_clean claude-plain
  wire_capture claude-tdd bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "${claude_print[@]}" "/tdd write unit tests"
  wire_expect_clean claude-tdd tdd
  wire_expect_text claude-tdd "$(cat "$WIRE_WS/.claude/skills/tdd/SKILL.md")"
else
  printf '# skip: claude is not installed; real Claude Code wire requests were not captured\n'
fi

if command -v omp >/dev/null 2>&1; then
  omp_print=(-p --no-session --no-title --no-lsp --provider anthropic)
  wire_capture omp-control omp "${omp_print[@]}" "say hi"
  wire_expect_leak omp-control
  wire_capture omp-plain bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-omp "${omp_print[@]}" "say hi"
  wire_expect_clean omp-plain
  wire_capture omp-tdd bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-omp "${omp_print[@]}" "/skill:tdd write unit tests"
  wire_expect_clean omp-tdd tdd
  wire_expect_text omp-tdd "Write a failing test first, then make it pass."
else
  printf '# skip: omp is not installed; real omp wire requests were not captured\n'
fi
wire_stop_server
trap fm_test_cleanup EXIT

# ---------------------------------------------------------------------------
# 5. C5 Real disposable bin/fm-spawn.sh toggle off vs on (Claude Code & omp)
# ---------------------------------------------------------------------------
spawn_toggle_case() {
  local name=$1 harness=$2 toggle=$3
  local dir="$TMP_ROOT/spawn-$name"
  local shome="$dir/home" sproj="$dir/project" spool="$dir/pool" sfake
  local launch_log="$dir/launch.log"
  sfake=$(make_spawn_fakebin "$dir/fake")
  mkdir -p "$shome/data/$name" "$shome/projects" "$shome/state" "$shome/config"
  fm_fake_exit0 "$sfake" claude
  cat >"$sfake/omp" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then printf '19.4.0\n'; fi
exit 0
SH
  chmod +x "$sfake/omp"
  printf '%s\n' "$harness" >"$shome/config/crew-harness"
  if [ "$toggle" = "on" ]; then
    : >"$shome/config/zero-context-skills"
  fi
  fm_test_spawn_brief "$shome" "$name" "Write unit tests for the retry helper."
  touch "$shome/state/.last-watcher-beat"
  git init --quiet -b main "$sproj"
  mkdir -p "$sproj/.agents/skills/tdd"
  cp "$AUTH_USER_SKILLS/tdd/SKILL.md" "$sproj/.agents/skills/tdd/SKILL.md"
  git -C "$sproj" add .agents
  git -C "$sproj" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git -C "$sproj" worktree add --quiet --detach "$spool" HEAD

  local spawn_out
  spawn_out=$(FM_FAKE_LAUNCH_LOG="$launch_log" \
    fm_test_run_spawn "$shome" "$spool" "$sfake" "$name" "$sproj" --mode no-mistakes --yolo off 2>&1) || fail "fm-spawn ($name) failed: $spawn_out"

  if [ "$harness" = "claude" ]; then
    local lcmd settings_file
    lcmd=$(cat "$launch_log")
    settings_file="$spool/.claude/settings.local.json"
    if [ "$toggle" = "on" ]; then
      assert_contains "$lcmd" "--disable-slash-commands" "opted-in claude spawn passes --disable-slash-commands"
      jq -e '[.hooks.UserPromptSubmit[].hooks[] | select(.type == "command" and (.command | endswith("fm-claude-skill-hook.sh'"'"' --event submit")))] | length == 1' "$settings_file" >/dev/null ||
        fail "opted-in claude spawn registers one UserPromptSubmit skill hook command"
      jq -e '[.hooks.SessionStart[] | select(.matcher == "compact") | .hooks[] | select(.type == "command" and (.command | endswith("fm-claude-skill-hook.sh'"'"' --event compact")))] | length == 1' "$settings_file" >/dev/null ||
        fail "opted-in claude spawn registers one SessionStart compact skill hook command"
      # The registered command runs as written and delivers this worktree's skill
      local spawn_hook_cmd spawn_hook_out
      spawn_hook_cmd=$(jq -r '.hooks.UserPromptSubmit[].hooks[].command | select(endswith("--event submit"))' "$settings_file")
      spawn_hook_out=$(jq -cn '{prompt: "/tdd write unit tests"}' | HOME="$shome/user-home" FM_SKILL_CACHE_PATH="$dir/index.json" bash -c "$spawn_hook_cmd")
      jq -e '.hookSpecificOutput.additionalContext | contains("# Test-Driven Development")' <<<"$spawn_hook_out" >/dev/null ||
        fail "opted-in claude spawn's registered skill hook delivers /tdd: $spawn_hook_out"
      leak_check_context "spawned claude worker hook /tdd" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$spawn_hook_out")" "$lcmd" tdd
    else
      assert_not_contains "$lcmd" "--disable-slash-commands" "default claude spawn omits --disable-slash-commands"
      jq -e '[.. | strings | select(contains("fm-claude-skill-hook.sh"))] | length == 0' "$settings_file" >/dev/null ||
        fail "default claude spawn registers no skill hook"
    fi
  else
    local lcmd omp_yml
    lcmd=$(cat "$launch_log")
    omp_yml="$shome/state/$name.omp-fallback.yml"
    if [ "$toggle" = "on" ]; then
      assert_contains "$lcmd" "omp-zero-ctx-skill-picker.ts" "opted-in omp spawn loads omp-zero-ctx-skill-picker.ts"
      jq -e '.skills.manualSkills == ["*"] and .skills.enableSkillCommands == true' "$omp_yml" >/dev/null || fail "opted-in omp spawn sets skills.manualSkills in fallback yml"
    else
      assert_not_contains "$lcmd" "omp-zero-ctx-skill-picker.ts" "default omp spawn omits omp-zero-ctx-skill-picker.ts"
      jq -e '.skills == null' "$omp_yml" >/dev/null || fail "default omp spawn leaves skills config untouched"
    fi
  fi
}

spawn_toggle_case claude-off claude off
spawn_toggle_case claude-on claude on
spawn_toggle_case omp-off omp off
spawn_toggle_case omp-on omp on
pass "C5 disposable bin/fm-spawn.sh verifies config/zero-context-skills toggle off vs on for both Claude Code and omp"

# ---------------------------------------------------------------------------
# 6. C5 Deterministic 5-file version-pin scan (+ pin mutant!)
# ---------------------------------------------------------------------------
scan_version_pins() {
  local file
  for file in "$@"; do
    if grep -nE '(jev-[0-9]+\.[0-9]+|claude-[a-z]+-[0-9]-[0-9]-20[0-9]{6}|gpt-[0-9]+\.[0-9]+-[a-z]+-[0-9]{4})' "$file" >/dev/null; then
      return 1
    fi
  done
  return 0
}

DELIVERABLES=(
  "$ROOT/bin/fm-skill-index.mjs"
  "$ROOT/bin/fm-skill-turn.mjs"
  "$ROOT/bin/fm-claude-skill-hook.sh"
  "$ROOT/extensions/omp-zero-ctx-skill-picker.ts"
  "$ROOT/tests/fm-skill-turn.test.sh"
)

if scan_version_pins "${DELIVERABLES[@]}"; then
  pass "C5 5-file deterministic version-pin scan reports zero hardcoded pins"
else
  fail "C5 version-pin scan found a hardcoded version pin in deliverables"
fi

PIN_MUTANT="$TMP_ROOT/pin-mutant.mjs"
printf 'const model = "jev-%s.%s.%s";\n' 1 14 0 >"$PIN_MUTANT"
if ! scan_version_pins "$PIN_MUTANT"; then
  pass "C5 version-pin scan rejects hardcoded version-pin mutant non-zero"
else
  fail "C5 version-pin scan failed to catch version-pin mutant"
fi

printf '# all fm-skill-turn tests passed\n'
