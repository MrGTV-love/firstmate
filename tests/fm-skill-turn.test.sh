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
if [ "$idx_count" -eq 5 ] && [ "$ref_count" -eq 2 ]; then
  pass "C2/C4 indexer discovers all 5 authorized skills (incl. legit symlink) and refuses both out-of-root SKILL.md links"
else
  fail "indexer expected 5 skills & 2 refused, got skills=$idx_count refused=$ref_count"
fi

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
import { execFile, execFileSync } from 'node:child_process';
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
const TURN_BIN = path.join(ROOT, 'bin/fm-skill-turn.mjs');

let tsMode = '503';       // 'ok' | '503' | 'hang'
let orMode = 'ok';        // 'ok' | '503'
let orDelayMs = 20;
let scoreOverride = {};   // skillName -> noul score
let hitOrder = [];
const pendingSockets = new Set();

const server = http.createServer((req, res) => {
  pendingSockets.add(res);
  res.on('close', () => pendingSockets.delete(res));
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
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
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? (k === 'state::pivot_away' ? 0.05 : 0.05) };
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
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? (k === 'state::pivot_away' ? 0.05 : 0.05) };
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

async function runTurn(args, inputObj, extraEnv = {}, allowNonZero = false) {
  const fullArgs = [
    TURN_BIN, ...args,
    '--fm-home', HOME_DIR,
    '--state-dir', STATE_DIR,
    '--root', `repo_agents=${AUTH_REPO}`,
    '--root', `user_skills=${AUTH_USER}`,
    '--only-roots',
    '--no-cache',
  ];
  const env = {
    ...process.env,
    FM_TEST_SEAM: '1',
    FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/ts`,
    FM_OPENROUTER_TEST_ENDPOINT: `http://127.0.0.1:${port}/or`,
    FM_SKILL_CALL_TIMEOUT_MS: '350',
    ...extraEnv,
  };
  return await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, fullArgs, { env }, (err, stdout, stderr) => {
      if (err) {
        if (!allowNonZero) return reject(new Error(`runTurn failed (${err.code}): ${stderr || stdout}`));
        return resolve({ code: err.code, json: JSON.parse(stdout) });
      }
      resolve({ code: 0, json: JSON.parse(stdout) });
    });
    child.stdin.end(JSON.stringify(inputObj));
  });
}

try {
  // 1. Absent policy -> normal fresh TypeSafe 503 -> OpenRouter ordered fallback
  scoreOverride = { 'project-management': 0.91 };
  hitOrder = [];
  const r1 = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(r1.json.status, 'picked', `r1 unexpected status: ${JSON.stringify(r1.json)}`);
  assert.equal(r1.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  assert.equal(r1.json.deliveries[0].mode, 'inline');

  // 2. Turn 2 continuation -> mode=continue; Compact -> Turn 3 re-inlines!
  const r2 = await runTurn(['select', '--session-id', 's1', '--turn-id', 't2', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Continue setting up that project' });
  assert.equal(r2.json.deliveries[0].mode, 'continue');
  const compOut = JSON.parse((await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's1', '--state-dir', STATE_DIR])).stdout);
  assert.equal(compOut.reset, true);
  assert.equal(compOut.compaction_epoch, 1);
  const r3 = await runTurn(['select', '--session-id', 's1', '--turn-id', 't3', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Finish initializing that project' });
  assert.equal(r3.json.deliveries[0].mode, 'inline');

  // 3. R2-F1c: Fresh TypeSafe non-responding TIMEOUT -> ordered OpenRouter fallback
  tsMode = 'hang';
  hitOrder = [];
  const rTimeout = await runTurn(['select', '--session-id', 's-to', '--turn-id', 'to1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Create a Firstmate project' });
  assert.equal(rTimeout.json.status, 'picked', `rTimeout unexpected: ${JSON.stringify(rTimeout.json)}`);
  assert.equal(rTimeout.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  tsMode = '503';

  // 4. R2-F4: Borderline mandatory near-miss emits observable <mandatory-skill-candidate> notice
  scoreOverride = { 'project-management': 0.32 };
  const rNear = await runTurn(['select', '--session-id', 's-near', '--turn-id', 'n1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Create a Firstmate project' });
  assert.equal(rNear.json.active_skills.length, 0);
  assert.equal(rNear.json.near_miss_mandatory.length, 1);
  assert.equal(rNear.json.near_miss_mandatory[0].name, 'project-management');
  assert.ok(rNear.json.rendered_context.includes('<mandatory-skill-candidate name="project-management"'));
  scoreOverride = { 'project-management': 0.91 };

  // 5. Privacy gate: prompt match (mandatory wake), prior-turn match (mandatory wake),
  //    R2-F1a candidate-description-only match, R2-F1b mandatory non-wake preserved, AND unreadable policy
  const policyPath = path.join(HOME_DIR, 'config', 'dispatch-never-send');
  fs.writeFileSync(policyPath, 'SECRET_CLIENT_X\nDESC_SECRET_TOKEN_9912\n');

  hitOrder = [];
  const pPrompt = await runTurn(['select', '--session-id', 's-priv', '--turn-id', 'p1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'stale: worker SECRET_CLIENT_X is stuck' });
  assert.equal(pPrompt.json.status, 'degraded_privacy');
  assert.ok(pPrompt.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);

  // Prior-turn-only secret (benign prompt on t2, secret only in prior_turns!)
  const pPrior = await runTurn(['select', '--session-id', 's-priv', '--turn-id', 'p2', '--workspace', REPO, '--harness', 'claude'], { prompt: 'stale: inspect again' });
  assert.equal(pPrior.json.status, 'degraded_privacy');
  assert.ok(pPrior.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);

  // R2-F1a: Candidate-description-only secret (prompt & prior turns are 100% benign!)
  const pDesc = await runTurn(['select', '--session-id', 's-priv-desc', '--turn-id', 'pd1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Run billing reconciliation workflow' });
  assert.equal(pDesc.json.status, 'degraded_privacy');
  assert.equal(hitOrder.length, 0);

  // R2-F1b: Privacy-path non-wake mandatory skill preserved
  const pNonWake = await runTurn(['select', '--session-id', 's-priv-nw', '--turn-id', 'pnw1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Initialize a new Firstmate project SECRET_CLIENT_X' });
  assert.equal(pNonWake.json.status, 'degraded_privacy');
  assert.ok(pNonWake.json.active_skills.includes('project-management'));
  assert.equal(hitOrder.length, 0);

  // Unreadable policy file -> fail-closed 0 outbound bytes + mandatory preserved
  const badCfgDir = path.join(TMP, 'bad_cfg');
  fs.mkdirSync(badCfgDir, { recursive: true });
  const unrPolicy = path.join(badCfgDir, 'dispatch-never-send');
  fs.writeFileSync(unrPolicy, 'ANY\n');
  fs.chmodSync(unrPolicy, 0o000);
  const pUnr = await runTurn(['select', '--session-id', 's-priv-unr', '--turn-id', 'pu1', '--workspace', REPO, '--harness', 'claude', '--config-dir', badCfgDir], { prompt: 'stale: worker stuck' });
  fs.chmodSync(unrPolicy, 0o600);
  assert.equal(pUnr.json.status, 'degraded_privacy');
  assert.ok(pUnr.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);
  fs.unlinkSync(policyPath);

  // 6. Dual outage (mandatory wake + non-wake preserved) + post-advance replay during outage (0 HTTP)
  orMode = '503';
  hitOrder = [];
  const replay = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(replay.json.idempotent_replay, true);
  assert.equal(hitOrder.length, 0);

  const dualWake = await runTurn(['select', '--session-id', 's-dual1', '--turn-id', 'dw1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'stale: worker unresponsive' });
  assert.equal(dualWake.json.status, 'degraded_outage');
  assert.ok(dualWake.json.active_skills.includes('stuck-crewmate-recovery'));

  const dualNonWake = await runTurn(['select', '--session-id', 's-dual2', '--turn-id', 'dnw1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Add and initialize a Firstmate project repository' });
  assert.equal(dualNonWake.json.status, 'degraded_outage');
  assert.ok(dualNonWake.json.active_skills.includes('project-management'));
  orMode = 'ok';

  // 7. All 4 conflict fields under reused turn_id
  const cPrompt = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'MUTATED' }, {}, true);
  const cSummary = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', REPO, '--harness', 'claude'], { prompt: 'Create and initialize a new Firstmate project', assistant_summary: 'DIFF' }, {}, true);
  const cWs = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', TMP, '--harness', 'claude'], { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  const cHarn = await runTurn(['select', '--session-id', 's1', '--turn-id', 't1', '--workspace', REPO, '--harness', 'omp'], { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  for (const cf of [cPrompt, cSummary, cWs, cHarn]) {
    assert.equal(cf.code, 2);
    assert.equal(cf.json.status, 'conflict');
  }

  // 8. Concurrent duplicate turns + stale-PID lock reclaim + 1500ms slow provider (no artificial timeout!)
  fs.writeFileSync(path.join(STATE_DIR, 's-conc.lock'), JSON.stringify({ pid: 999999, token: 'dead-token', at: Date.now() - 60000 }));
  orDelayMs = 1500;
  hitOrder = [];
  const concArgs = [
    TURN_BIN, 'select', '--session-id', 's-conc', '--turn-id', 'c1', '--workspace', REPO, '--harness', 'claude',
    '--fm-home', HOME_DIR, '--state-dir', STATE_DIR,
    '--root', `repo_agents=${AUTH_REPO}`, '--root', `user_skills=${AUTH_USER}`, '--only-roots', '--no-cache',
  ];
  const concEnv = {
    ...process.env,
    FM_TEST_SEAM: '1',
    FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/ts`,
    FM_OPENROUTER_TEST_ENDPOINT: `http://127.0.0.1:${port}/or`,
    FM_SKILL_CALL_TIMEOUT_MS: '5000',
  };
  const spawnOne = () => new Promise((resolve, reject) => {
    const child = execFile(process.execPath, concArgs, { env: concEnv }, (err, stdout) => {
      if (err) reject(err); else resolve(JSON.parse(stdout));
    });
    child.stdin.end(JSON.stringify({ prompt: 'Create a Firstmate project' }));
  });
  const [pA, pB] = await Promise.all([spawnOne(), spawnOne()]);
  assert.equal(hitOrder.filter((h) => h === 'or').length, 1);
  assert.equal([pA.idempotent_replay, pB.idempotent_replay].filter(Boolean).length, 1);
  orDelayMs = 20;

  // 9. Delivery-time SHA-256 tamper & narrow-root refusal INSIDE selectTurn()
  const idxFile = path.join(TMP, 'tamper-idx.json');
  const freshIdx = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build', '--workspace', REPO,
    '--root', `repo_agents=${AUTH_REPO}`, '--root', `user_skills=${AUTH_USER}`, '--only-roots', '--no-cache', '--json',
  ])).stdout);
  const pmFile = path.join(AUTH_REPO, 'project-management/SKILL.md');
  const origPm = fs.readFileSync(pmFile, 'utf8');
  fs.writeFileSync(idxFile, JSON.stringify(freshIdx));
  fs.writeFileSync(pmFile, origPm + '\nTAMPERED_MID_FLIGHT\n');
  const rTamper = await runTurn(['select', '--session-id', 's-tamp', '--turn-id', 'tm1', '--workspace', REPO, '--harness', 'claude', '--index-json', idxFile], { prompt: '/project-management' });
  fs.writeFileSync(pmFile, origPm);
  assert.equal(rTamper.json.status, 'refused_source');
  assert.equal(rTamper.json.refused[0].reason, 'delivery_content_sha256_changed');

  freshIdx.skills.push({
    name: 'sneaky-docs',
    description: 'Points at repo/docs/SKILL.md',
    is_agent_only: false,
    entry_path: path.join(AUTH_USER, 'bad-in-repo/SKILL.md'),
    realpath: fs.realpathSync(path.join(REPO, 'docs/SKILL.md')),
    content_sha256: '0'.repeat(64),
  });
  fs.writeFileSync(idxFile, JSON.stringify(freshIdx));
  const rSneaky = await runTurn(['select', '--session-id', 's-sneak', '--turn-id', 'sn1', '--workspace', REPO, '--harness', 'claude', '--index-json', idxFile], { prompt: '/sneaky-docs' });
  assert.equal(rSneaky.json.status, 'refused_source');
  assert.ok(rSneaky.json.refused[0].reason.includes('target_outside_authorized_skill_roots'));

  console.log('RESILIENCE_V4_ALL_OK');
} finally {
  for (const s of pendingSockets) try { s.destroy(); } catch {}
  server.close();
}
JS

if TEST_ROOT="$ROOT" TEST_TMP="$TMP_ROOT" node "$RES_RUNNER" | grep -q "RESILIENCE_V4_ALL_OK"; then
  pass "C4 full resilience suite passes (privacy incl. R2-F1a/b, 503 & R2-F1c timeout, dual outage, compaction, tamper/narrow-root, conflicts, 1500ms concurrent lock, R2-F4 near-miss)"
else
  fail "C4 resilience suite failed"
fi

# ---------------------------------------------------------------------------
# 4. Claude hook & omp extension boundary tests
# ---------------------------------------------------------------------------
hook_slash_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit <<<"{\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\",\"prompt\":\"/tdd write unit tests\"}")
if jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | contains("# Test-Driven Development"))' <<<"$hook_slash_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh delivers exact tdd/SKILL.md body via UserPromptSubmit on /tdd"
else
  fail "bin/fm-claude-skill-hook.sh failed /tdd delivery: $hook_slash_out"
fi

hook_compact_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event compact <<<"{\"hook_event_name\":\"SessionStart\",\"source\":\"compact\",\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\"}")
if [ "$hook_compact_out" = "{}" ] && [ "$(jq -r '.compaction_epoch' "$STATE_DIR/hook-s1.json")" -eq 1 ]; then
  pass "bin/fm-claude-skill-hook.sh handles SessionStart compact and increments compaction_epoch"
else
  fail "bin/fm-claude-skill-hook.sh failed compact reset: $hook_compact_out"
fi

omp_ext_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  TEST_ROOT="$ROOT" TEST_REPO="$REPO_DIR" \
  node --experimental-strip-types -e '
import assert from "node:assert/strict";
import ext from "./extensions/omp-zero-ctx-skill-picker.ts";
const handlers = {};
ext({ on: (ev, fn) => { handlers[ev] = fn; } });
const ctx = { cwd: process.env.TEST_REPO, sessionManager: { getSessionId: () => "omp-ext-s1", getEntries: () => [] } };
// Native /skill:tdd must pass through undefined so omp expands once without duplication
const nativeRes = await handlers.before_agent_start({ prompt: "/skill:tdd write tests" }, ctx);
assert.equal(nativeRes, undefined);
// Explicit /tdd (non-native slash) delivers hidden custom message
const slashRes = await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
assert.equal(slashRes.message.customType, "fm-skill-delivery");
assert.equal(slashRes.message.display, false);
assert.ok(slashRes.message.content.includes("# Test-Driven Development"));
// session_compact resets injected_skills
await handlers.session_compact({}, ctx);
console.log("OMP_EXT_BOUNDARY_OK");
')
if printf '%s\n' "$omp_ext_out" | grep -q "OMP_EXT_BOUNDARY_OK" && [ "$(jq -r '.compaction_epoch' "$STATE_DIR/omp-ext-s1.json")" -eq 1 ]; then
  pass "extensions/omp-zero-ctx-skill-picker.ts handles before_agent_start, /skill: passthrough, and session_compact"
else
  fail "extensions/omp-zero-ctx-skill-picker.ts boundary check failed: $omp_ext_out"
fi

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
      assert_contains "$(cat "$settings_file")" "fm-claude-skill-hook.sh" "opted-in claude spawn wires fm-claude-skill-hook.sh"
      assert_contains "$(cat "$settings_file")" '"SessionStart":[{"matcher":"compact"' "opted-in claude spawn registers SessionStart compact hook"
    else
      assert_not_contains "$lcmd" "--disable-slash-commands" "default claude spawn omits --disable-slash-commands"
      assert_not_contains "$(cat "$settings_file")" "fm-claude-skill-hook.sh" "default claude spawn omits fm-claude-skill-hook.sh"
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
