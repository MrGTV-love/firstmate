// Manual live drive of bin/fm-skill-turn.mjs against a disposable fixture and loopback providers.
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const ROOT = process.argv[2];
const BIN = path.join(ROOT, 'bin/fm-skill-turn.mjs');
const T = fs.mkdtempSync(path.join(os.tmpdir(), 'fm-skill-manual-'));
const mk = (root, name, desc, extra = '', body = `# ${name}\nDo ${name}.\n`) => {
  fs.mkdirSync(path.join(T, root, name), { recursive: true });
  fs.writeFileSync(path.join(T, root, name, 'SKILL.md'), `---\nname: ${name}\ndescription: ${desc}\n${extra}---\n${body}`);
};
fs.mkdirSync(path.join(T, 'repo/.agents/skills'), { recursive: true });
fs.mkdirSync(path.join(T, 'home/config'), { recursive: true });
mk('repo/.agents/skills', 'project-management', 'Add, create, clone, remove, or initialize a Firstmate project repository.', 'user-invocable: false\n');
mk('user', 'tdd', 'Test-driven development workflow with red-green-refactor cycles.', '', '# Test-Driven Development\nWrite a failing test first, then make it pass.\n');
mk('user', 'big-skill', 'Oversized reference procedure for drain checks.', '', '# Big\n' + 'filler line pads the oversized body\n'.repeat(2000) + 'BIG_TAIL\n');
for (let i = 0; i < 1000; i++) { if (i < 100) mk('few', `synth-${String(i).padStart(4, '0')}`, `Synthetic procedure ${i} for widget retry deploy pipeline variant ${i}.`); mk('many', `synth-${String(i).padStart(4, '0')}`, `Synthetic procedure ${i} for widget retry deploy pipeline variant ${i}.`); }

let tsMode = 'ok', orMode = 'ok', scores = {}, hits = [], bodies = [];
const server = http.createServer((req, res) => {
  let b = ''; req.on('data', (c) => (b += c)); req.on('end', () => {
    const who = req.url === '/ts' ? 'ts' : 'or'; hits.push(who); bodies.push(b);
    if ((who === 'ts' ? tsMode : orMode) === '503') { res.writeHead(503); return res.end('{"error":"down"}'); }
    const q = JSON.parse(b).questions, answers = {};
    for (const k of Object.keys(q)) answers[k] = { type: 'noul', noul: scores[k] ?? scores[k.replace(/^fits::/, '')] ?? 0.05 };
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ model: 'loopback', answers, usage: { input_tokens: 1, output_tokens: 1 } }));
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const port = server.address().port;
const env = { ...process.env, FM_TEST_SEAM: '1', FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/ts`, FM_OPENROUTER_TEST_ENDPOINT: `http://127.0.0.1:${port}/or`, FM_SKILL_CALL_TIMEOUT_MS: '500' };
for (const k of ['TYPESAFE_API_KEY', 'OPENROUTER_API_KEY', 'FM_HOME', 'FM_CONFIG_OVERRIDE', 'FM_STATE_OVERRIDE']) delete env[k];

const run = (args, input, roots = ['repo', 'user']) => new Promise((resolve) => {
  const rootArgs = roots.flatMap((r) => ['--root', `${r}=${r === 'repo' ? path.join(T, 'repo/.agents/skills') : path.join(T, r)}`]);
  const full = [BIN, ...args, '--fm-home', path.join(T, 'home'), '--home', path.join(T, 'home'), '--state-dir', path.join(T, 'state'), ...rootArgs, '--only-roots', '--no-cache'];
  import('node:child_process').then(({ execFile }) => {
    const c = execFile(process.execPath, full, { env, maxBuffer: 64 << 20 }, (err, stdout, stderr) =>
      resolve({ code: err ? err.code : 0, json: stdout ? JSON.parse(stdout) : null, stdout, stderr }));
    c.stdin.end(JSON.stringify(input));
  });
});
const sel = (s, t, h = 'claude') => ['select', '--session-id', s, '--turn-id', t, '--workspace', path.join(T, 'repo'), '--harness', h];
const sfile = (s) => path.join(T, 'state/skill-picker-sessions', `s_${createHash('sha256').update(s).digest('hex')}.json`);
const results = [];
const check = (name, ok, detail) => { results.push(ok); console.log(`${ok ? 'PASS' : 'FAIL'} | ${name}\n       ${detail}`); };
const brief = (j) => `status=${j.status} provider=${j.provider} active=${JSON.stringify(j.active_skills)} deliveries=${JSON.stringify((j.deliveries || []).map((d) => `${d.name}:${d.mode}`))}`;

// 1. Degraded turn keeps active skills (target-commit fix)
let r1 = await run(sel('m1', 't1'), { prompt: '/tdd write tests for the retry helper' });
check('1a explicit /tdd delivers the exact SKILL.md body inline', r1.json.rendered_context.includes('Write a failing test first, then make it pass.') && r1.json.deliveries[0].mode === 'inline', brief(r1.json));
tsMode = orMode = '503'; hits = [];
let r2 = await run(sel('m1', 't2'), { prompt: 'Continue implementing the retry helper with tests covering the timeout path described earlier' });
check('1b dual outage on a >8-word continuation keeps tdd active and emits no <deactivated-skills>',
  r2.json.active_skills.includes('tdd') && !r2.json.rendered_context.includes('<deactivated-skills') && (r2.json.deactivated_skills || []).length === 0 && r2.json.rendered_context.includes('status="degraded"') && hits[0] === 'ts' && hits.includes('or'),
  `${brief(r2.json)} deactivated=${JSON.stringify(r2.json.deactivated_skills)} provider_hits=${JSON.stringify(hits)} notice=${(r2.json.rendered_context.match(/<skill-picker-notice[^>]*>/) || [''])[0]}`);
tsMode = orMode = 'ok';

// 2. Compact replay record, identical replay, 0600
const st = JSON.parse(fs.readFileSync(sfile('m1'), 'utf8'));
const rec = st.turns_by_id.t1;
const flat = JSON.stringify(rec);
hits = [];
const r1b = await run(sel('m1', 't1'), { prompt: '/tdd write tests for the retry helper' });
const mode = (fs.statSync(sfile('m1')).mode & 0o777).toString(8);
check('2 stored turn record has no rendered_context/deliveries/degraded_banner/refused; replay after state advanced is byte-equal context with 0 provider calls; state file is 0600',
  !/rendered_context|"deliveries"|degraded_banner|"refused"/.test(flat) && r1b.json.rendered_context === r1.json.rendered_context && hits.length === 0 && mode === '600',
  `record_result_keys=${JSON.stringify(Object.keys(rec.result || rec))} record_bytes=${flat.length} replay_equal=${r1b.json.rendered_context === r1.json.rendered_context} provider_hits=${hits.length} mode=${mode}`);

// 3. Help
const help = spawnSync(process.execPath, [BIN, '--help'], { encoding: 'utf8', env });
const hl = (help.stdout + help.stderr).split('\n').find((l) => l.includes('--harness')) || '';
check('3 --help advertises only claude|omp', hl.includes('<claude|omp>') && !/dsh|agy/.test(help.stdout + help.stderr), hl.trim());

// 4. user-invocable: false refused
const r4 = await run(sel('m4', 't1'), { prompt: '/project-management add a repo' });
check('4 explicit /project-management (user-invocable: false) is refused with not_user_invocable and no body',
  JSON.stringify(r4.json.refused || r4.json).includes('not_user_invocable') && !r4.json.rendered_context.includes('# project-management'),
  `status=${r4.json.status} refused=${JSON.stringify(r4.json.refused)} exit=${r4.code}`);

// 5. Claude 9,500 ceiling vs omp inline
const r5c = await run(sel('m5c', 't1', 'claude'), { prompt: '/big-skill' });
const r5o = await run(sel('m5o', 't1', 'omp'), { prompt: '/big-skill' });
check('5 /big-skill: claude gets a read_required pointer within 9,500 chars and it is not recorded as injected; omp gets the full body inline',
  r5c.json.rendered_context.length <= 9500 && r5c.json.deliveries[0].mode === 'read_required' && !r5c.json.rendered_context.includes('BIG_TAIL') && r5c.json.rendered_context.includes('big-skill/SKILL.md') && !JSON.stringify(JSON.parse(fs.readFileSync(sfile('m5c'), 'utf8')).injected_skills || {}).includes('big-skill') && r5o.json.deliveries[0].mode === 'inline' && r5o.json.rendered_context.includes('BIG_TAIL'),
  `claude_len=${r5c.json.rendered_context.length} claude_mode=${r5c.json.deliveries[0].mode} claude_injected=${JSON.stringify(JSON.parse(fs.readFileSync(sfile('m5c'), 'utf8')).injected_skills)} omp_len=${r5o.json.rendered_context.length} omp_mode=${r5o.json.deliveries[0].mode}`);
console.log('       claude context:\n' + r5c.json.rendered_context.split('\n').map((l) => '         ' + l).join('\n'));

// 6. turn_id conflict
const r6 = await run(sel('m1', 't1'), { prompt: '/tdd a DIFFERENT request' });
check('6 reused turn_id with a changed prompt exits 2', r6.code === 2, `exit=${r6.code} stderr=${(r6.stderr || '').trim().slice(0, 160)} stdout=${(r6.stdout || '').slice(0, 160)}`);

// 7. compact
const before = JSON.parse(fs.readFileSync(sfile('m1'), 'utf8'));
const comp = JSON.parse(execFileSync(process.execPath, [BIN, 'compact', '--session-id', 'm1', '--state-dir', path.join(T, 'state')], { env, encoding: 'utf8' }));
const after = JSON.parse(fs.readFileSync(sfile('m1'), 'utf8'));
scores = { tdd: 0.9 }; // the loopback classifier says tdd still fits
const r7 = await run(sel('m1', 't3'), { prompt: 'Keep going on that' });
check('7 compact clears injected_skills, keeps active_skills, and the next turn re-inlines tdd',
  Object.keys(before.injected_skills).length > 0 && Object.keys(after.injected_skills).length === 0 && JSON.stringify(after.active_skills) === JSON.stringify(before.active_skills) && r7.json.deliveries.some((d) => d.name === 'tdd' && d.mode === 'inline'),
  `before_injected=${JSON.stringify(Object.keys(before.injected_skills))} after_injected=${JSON.stringify(Object.keys(after.injected_skills))} active=${JSON.stringify(after.active_skills)} compact=${JSON.stringify(comp)} next=${brief(r7.json)}`);

// 8. Healthy pivot -> deactivated notice; near miss
scores = { 'big-skill': 0.9, tdd: 0.9, 'state::pivot_away': 0.9 }; // tdd still scores high; only the pivot answer drops it
const r8 = await run(sel('m8', 't1', 'omp'), { prompt: '/tdd write tests' });
const r8b = await run(sel('m8', 't2', 'omp'), { prompt: 'Now run the oversized reference procedure for drain checks instead please ok' });
check('8 healthy pivot (pivot_score >= 0.65) away from a still-high-scoring tdd emits <deactivated-skills> naming tdd', r8b.json.rendered_context.includes('<deactivated-skills') && (r8b.json.deactivated_skills || []).includes('tdd'),
  `${brief(r8b.json).slice(0, 200)} deactivated=${JSON.stringify(r8b.json.deactivated_skills)} pivot_score=${r8b.json.pivot_score}`);
scores = { 'project-management': 0.32 };
const r9 = await run(sel('m9', 't1'), { prompt: 'Create a Firstmate project' });
check('9 borderline mandatory skill yields <mandatory-skill-candidate> and is not activated', r9.json.rendered_context.includes('<mandatory-skill-candidate name="project-management"') && r9.json.active_skills.length === 0, `${brief(r9.json)} near_miss=${JSON.stringify(r9.json.near_miss_mandatory)}`);

// 10. Scale: 1,000-skill catalog, outbound payload stays capped
scores = {}; bodies = [];
const r10 = await run(sel('m10', 't1', 'omp'), { prompt: 'Fix the widget retry deploy pipeline' }, ['repo', 'user', 'many']);
const count = (roots) => JSON.parse(execFileSync(process.execPath, [path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build', '--workspace', path.join(T, 'repo'), ...roots.flatMap((r) => ['--root', `${r}=${r === 'repo' ? path.join(T, 'repo/.agents/skills') : path.join(T, r)}`]), '--only-roots', '--no-cache', '--json'], { env, encoding: 'utf8', maxBuffer: 64 << 20 })).skills.length;
const bigCount = count(['repo', 'user', 'many']), smallCount = count(['repo', 'user', 'few']);
const nqOf = (b) => Object.keys(JSON.parse(b || '{"questions":{}}').questions).length;
const bigBody = bodies[0] || '';
bodies = [];
await run(sel('m10b', 't1', 'omp'), { prompt: 'Fix the widget retry deploy pipeline' }, ['repo', 'user', 'few']);
const smallBody = bodies[0] || '';
check('10 a 1,003-skill catalog sends one provider request with 18 candidates, the same as a 103-skill catalog (payload does not grow with the catalog)',
  bigCount === 1003 && smallCount === 103 && nqOf(bigBody) === 18 && nqOf(smallBody) === 18 && Math.abs(bigBody.length - smallBody.length) < 200 && new Set(bigBody.match(/synth-\d{4}/g) || []).size <= 18,
  `indexed_skills=${bigCount} questions=${nqOf(bigBody)} request_bytes=${bigBody.length} | indexed_skills=${smallCount} questions=${nqOf(smallBody)} request_bytes=${smallBody.length}`);

// 12. Privacy: never-send literal in the prompt -> zero outbound requests, no OpenRouter fallback
fs.writeFileSync(path.join(T, 'home/config/dispatch-never-send'), 'ZQPRIVATE9\n');
scores = { 'project-management': 0.9 }; hits = []; bodies = [];
const r12 = await run(sel('m12', 't1'), { prompt: 'Create a Firstmate project for client ZQPRIVATE9' });
check('12 a never-send literal in the prompt makes 0 provider requests (no OpenRouter fallback) and returns degraded_privacy',
  r12.json.status === 'degraded_privacy' && hits.length === 0 && r12.json.rendered_context.includes('status="degraded"'),
  `${brief(r12.json)} reason=${r12.json.reason} provider_hits=${hits.length}`);
hits = [];
const r12b = await run(sel('m12b', 't1'), { prompt: 'Create a Firstmate project for client ACME' });
check('12b the same turn without the literal does reach the provider (the withholding is caused by the literal)', hits.length >= 1 && r12b.json.status === 'picked', `${brief(r12b.json)} provider_hits=${JSON.stringify(hits)}`);
fs.rmSync(path.join(T, 'home/config/dispatch-never-send'));

// 11. Zero-skill turn
scores = {};
const r11 = await run(sel('m11', 't1'), { prompt: 'What time is it in Paris?' });
check('11 unrelated prompt selects 0 skills and injects nothing', r11.json.active_skills.length === 0 && !r11.json.rendered_context.includes('<active-skill'), `${brief(r11.json)} context_len=${r11.json.rendered_context.length}`);

server.close();
fs.rmSync(T, { recursive: true, force: true });
console.log(`\n${results.filter(Boolean).length}/${results.length} manual checks passed; fixture removed`);
process.exit(results.every(Boolean) ? 0 : 1);
