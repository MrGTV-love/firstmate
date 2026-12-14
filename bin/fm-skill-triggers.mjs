// Authoritative JS loader for sharded (.agents/skills/agent-skill-trigger-index/triggers.d/<id>.json)
// and backwards-compatible monolithic (.agents/skills/agent-skill-trigger-index/triggers.json) mandatory trigger tables.
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_FM_ROOT = path.resolve(__dirname, '..');

const TRIGGER_SCHEMA = 'fm-mandatory-triggers.v1';
const TRIGGER_STEM_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const ALLOWED_FLAGS = new Set(['g', 'i', 'm', 's', 'u', 'v', 'y']);

export const EXTERNAL_TRIGGER_SKILLS = Object.freeze([
  'no-mistakes',
  'quota-axi',
  'guard-design',
  'eval-design',
  'hook-design',
  'hook-audit',
]);

const EXTERNAL_TRIGGER_SKILL_SET = new Set(EXTERNAL_TRIGGER_SKILLS);
export const REQUIRED_DESIGN_GATE_TRIGGER_IDS = Object.freeze([
  'guard-design-gate',
  'eval-design-gate',
  'hook-design-gate',
  'guard-hook-audit-scout',
]);

export const FALLBACK_MANDATORY_TRIGGERS = [
  { id: 'stale-wake', pattern: '\\bstale:', flags: 'i', skills: ['stuck-crewmate-recovery'] },
  { id: 'check-wake', pattern: '\\bcheck:', flags: 'i', skills: ['check-result-handling'] },
  { id: 'procevent-wake', pattern: '\\bprocevent\\b', flags: 'i', skills: ['process-event-sources'] },
  { id: 'ask-user-finding', pattern: '\\bask-user\\b', flags: 'i', skills: ['ask-user-authority'] },
  { id: 'secondmate', pattern: '\\bsecondmate\\b', flags: 'i', skills: ['secondmate-provisioning'] },
  {
    id: 'bootstrap-diagnostics',
    pattern: '\\b(MISSING|MISSING_MANUAL|NEEDS_GH_AUTH|FLEET_SYNC|SECONDMATE_SYNC|STARTUP_MEMORY_BUDGET)\\b',
    flags: '',
    skills: ['bootstrap-diagnostics'],
  },
  { id: 'quota-array-dispatch', pattern: '\\b(quota-axi|spendPriority)\\b', flags: 'i', skills: ['quota-axi', 'quota-array-dispatch'] },
  {
    id: 'guard-design-gate',
    pattern: '\\bguard-design\\b|--guard-design\\b|docs/guards/|\\.github/(workflows|v3)/|scripts/ci/|bin/fm-(?:pr-merge|pr-auto-review|guard-readiness|prepush-check|dod-registry|dod-lib|review-record|review-runner|role-lib|write-confinement|slot-provision-lib|arm-pretool-check|arm-command-policy)|bin/fm_guard_registry\\.py|bin/fm-skill-triggers\\.mjs|triggers\\.(?:json|d/)|\\b(guard|guards|ratchet|ratchets|enforcement[- ]plane|enforcement[- ]gate|merge[- ]gate|pre-?push(?:\\s+check)?|allowlist|deny[- ]?list|blocklist|confinement|pre-code\\s+seal)\\b[^\\n]{0,80}\\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|loosen|bypass|enforce|protect|gate|ship|implement|build|write)\\b|\\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|loosen|enforce|implement|ship|build|write)\\b[^\\n]{0,80}\\b(guards?|ratchets?|enforcement[- ]gates?|merge[- ]gates?|pre-?push|allowlists?|deny[- ]?lists?|baseline)\\b',
    flags: 'i',
    skills: ['guard-design'],
  },
  {
    id: 'eval-design-gate',
    pattern: '\\beval-design\\b|--eval-design\\b|check_evidence\\.py|eval-plan\\.json|eval-custody|review-rubric\\.md|cold-verifier-constitution\\.md|\\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration\\s+witness(?:es)?|min_itt_pass_rate|held[-_ ]out\\s+(corpus|cases|dataset))\\b|\\b(benchmarks?|scorers?|rubrics?)\\b[^\\n]{0,80}\\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|promot(?:e|ion)|gate|regression|ship|tune|write|implement)\\b|\\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|write|implement|ship|tune|wire)\\b[^\\n]{0,80}\\b(eval(?:uation)?s?\\b|benchmarks?|scorers?|rubrics?|evals?/)',
    flags: 'i',
    skills: ['eval-design'],
  },
  {
    id: 'hook-design-gate',
    pattern: '\\bhook-design\\b|--hook-design\\b|\\.pre-commit-(?:config|hooks)\\.ya?ml|\\.githooks/|\\.(?:claude|codex|cursor|gemini|grok|agents)/hooks(?:\\.json|/)|\\.claude/(?:settings(?:\\.local)?\\.json|mods/[^\\s]+/hooks/)|\\.(?:omp|pi)/extensions/|\\.opencode/plugins/|bin/fm-agy-rewake\\.sh|\\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\\b[^\\n]{0,80}\\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|rewake|autoarm|hold-release)\\b|\\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit)\\b[^\\n]{0,80}\\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\\b',
    flags: 'i',
    skills: ['hook-design'],
  },
  {
    id: 'guard-hook-audit-scout',
    pattern: '\\bhook-audit\\b|\\b(audit|assess|usefulness|false[- ]?trips?|missed\\s+trips?|rarely\\s+trips?|never\\s+trips?|keep,?\\s+change,?\\s+or\\s+remove)\\b[^\\n]{0,80}\\b(existing\\s+)?(hooks?|guards?)\\b|\\b(hooks?|guards?)\\b[^\\n]{0,80}\\b(audit|usefulness|false[- ]?trips?|missed\\s+trips?|noise|rarely\\s+trips?|never\\s+trips?|keep,?\\s+change,?\\s+or\\s+remove)\\b|\\b(read-only|scout)\\b[^\\n]{0,80}\\b(review|inspect|check|audit)\\b[^\\n]{0,60}\\b(hooks?|guards?)\\b|\\b(review|inspect)\\b[^\\n]{0,40}\\bexisting\\s+(hooks?|guards?)\\b',
    flags: 'i',
    skills: ['guard-design', 'hook-audit'],
  },
];

function sha256Text(text) {
  return createHash('sha256').update(text).digest('hex');
}

export function strictJsonParse(rawText) {
  const parsed = JSON.parse(rawText);
  const src = rawText;
  let pos = 0;
  const skipWs = () => {
    while (pos < src.length && (src[pos] === ' ' || src[pos] === '\t' || src[pos] === '\n' || src[pos] === '\r')) pos += 1;
  };
  const readStr = () => {
    const start = pos;
    pos += 1;
    while (pos < src.length) {
      const ch = src[pos];
      if (ch === '\\') { pos += 2; continue; }
      if (ch === '"') { pos += 1; return JSON.parse(src.slice(start, pos)); }
      pos += 1;
    }
    throw new Error('unterminated string');
  };
  const scanVal = () => {
    skipWs();
    const ch = src[pos];
    if (ch === '"') { readStr(); return; }
    if (ch === '{') {
      pos += 1;
      skipWs();
      const keys = new Set();
      if (src[pos] === '}') { pos += 1; return; }
      while (pos < src.length) {
        skipWs();
        const key = readStr();
        if (keys.has(key)) throw new Error(`duplicate_json_key:${key}`);
        keys.add(key);
        skipWs();
        pos += 1; // ':'
        scanVal();
        skipWs();
        if (src[pos] === ',') { pos += 1; continue; }
        if (src[pos] === '}') { pos += 1; return; }
        break;
      }
      return;
    }
    if (ch === '[') {
      pos += 1;
      skipWs();
      if (src[pos] === ']') { pos += 1; return; }
      while (pos < src.length) {
        scanVal();
        skipWs();
        if (src[pos] === ',') { pos += 1; continue; }
        if (src[pos] === ']') { pos += 1; return; }
        break;
      }
      return;
    }
    while (pos < src.length && !',}] \t\n\r'.includes(src[pos])) pos += 1;
  };
  scanVal();
  return parsed;
}

function lstatOrNull(p) {
  try {
    return fs.lstatSync(p);
  } catch (err) {
    if (err && err.code === 'ENOENT') return null;
    throw err;
  }
}

function checkAncestorSymlinks(resolvedFmRoot, relComps) {
  let cur = resolvedFmRoot;
  for (const comp of relComps) {
    cur = path.join(cur, comp);
    const st = lstatOrNull(cur);
    if (!st) return false;
    if (st.isSymbolicLink() || !st.isDirectory()) return 'invalid';
  }
  return true;
}

function validateFlags(flags) {
  if (typeof flags !== 'string') return false;
  const seen = new Set();
  for (const ch of flags) {
    if (!ALLOWED_FLAGS.has(ch) || seen.has(ch)) return false;
    seen.add(ch);
  }
  return true;
}

function validateTriggerObject(entry, { stem = null, hasCatalog = false, internalSkillsRoot = '', seenIds, seenLower }) {
  if (!entry || typeof entry !== 'object' || Array.isArray(entry)) return { error: 'invalid_entry' };
  if (stem !== null && entry.schema !== TRIGGER_SCHEMA) return { error: 'invalid_schema' };
  if (typeof entry.id !== 'string' || !entry.id.trim()) return { error: 'invalid_entry' };
  const id = entry.id.trim();
  if (entry.id !== id || !TRIGGER_STEM_RE.test(id)) return { error: 'invalid_id' };
  if (stem !== null && id !== stem) return { error: 'stem_mismatch' };
  if (typeof entry.pattern !== 'string' || !entry.pattern.trim()) return { error: 'invalid_entry' };
  if (entry.flags !== undefined && typeof entry.flags !== 'string') return { error: 'invalid_flags' };
  const flags = entry.flags ?? '';
  if (!validateFlags(flags)) return { error: 'invalid_flags' };
  try {
    new RegExp(entry.pattern, flags);
  } catch {
    return { error: 'invalid_pattern' };
  }
  if (!Array.isArray(entry.skills) || entry.skills.length === 0) return { error: 'invalid_entry' };
  if (entry.skills.some((s) => typeof s !== 'string' || !s.trim() || s !== s.trim())) return { error: 'invalid_skills' };
  const skills = [...entry.skills];
  if (hasCatalog) {
    for (const sk of skills) {
      if (!EXTERNAL_TRIGGER_SKILL_SET.has(sk) && !fs.existsSync(path.join(internalSkillsRoot, sk, 'SKILL.md'))) {
        return { error: 'unknown_skill' };
      }
    }
  }
  if (seenIds.has(id) || seenLower.has(id.toLowerCase())) return { error: 'duplicate_id' };
  seenIds.add(id);
  seenLower.add(id.toLowerCase());
  return { compiled: { id, pattern: entry.pattern, flags, skills }, rawEntry: entry };
}

const NOFOLLOW_FLAG = fs.constants.O_NOFOLLOW ?? 0;
const DIR_FLAG = fs.constants.O_DIRECTORY ?? 0;

function statDirectoryNoFollow(dirPath) {
  let fd;
  try {
    fd = fs.openSync(dirPath, fs.constants.O_RDONLY | DIR_FLAG | NOFOLLOW_FLAG);
    const st = fs.fstatSync(fd);
    if (!st.isDirectory()) return { error: 'invalid_layout' };
    return { stat: st };
  } catch (err) {
    if (err && (err.code === 'ELOOP' || err.code === 'EMLINK')) return { error: 'symlink' };
    if (err && err.code === 'ENOTDIR') {
      const lst = lstatOrNull(dirPath);
      return { error: lst && lst.isSymbolicLink() ? 'symlink' : 'invalid_layout' };
    }
    return { error: 'unreadable' };
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

function readRegularFileNoFollow(filePath, resolvedFmRoot, ancestorParts, expectedDirPath, expectedDirStat) {
  let fd;
  try {
    // Open atomically with O_NOFOLLOW and validate the opened descriptor (no lstat->open TOCTOU race).
    fd = fs.openSync(filePath, fs.constants.O_RDONLY | NOFOLLOW_FLAG);
    const fst = fs.fstatSync(fd);
    if (!fst.isFile()) return { error: 'invalid_layout' };
    if (checkAncestorSymlinks(resolvedFmRoot, ancestorParts) === 'invalid') return { error: 'symlink' };
    const dirCheck = statDirectoryNoFollow(expectedDirPath);
    if (dirCheck.error) return { error: dirCheck.error };
    if (dirCheck.stat.dev !== expectedDirStat.dev || dirCheck.stat.ino !== expectedDirStat.ino) {
      return { error: 'symlink' };
    }
    const raw = fs.readFileSync(fd, 'utf8');
    return { raw };
  } catch (err) {
    if (err && (err.code === 'ELOOP' || err.code === 'EMLINK')) return { error: 'symlink' };
    if (err && err.code === 'EISDIR') return { error: 'invalid_layout' };
    return { error: 'unreadable' };
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

export function loadMandatoryTriggerTable(fmRoot = DEFAULT_FM_ROOT) {
  const resolvedFmRoot = path.resolve(fmRoot);
  const ancestorParts = ['.agents', 'skills', 'agent-skill-trigger-index'];
  const baseDir = path.join(resolvedFmRoot, ...ancestorParts);
  const monoPath = path.join(baseDir, 'triggers.json');
  const shardDirPath = path.join(baseDir, 'triggers.d');
  const fallback = (reason, usedPath = shardDirPath) => ({
    path: usedPath,
    content_sha256: `fallback:${reason}`,
    triggers: FALLBACK_MANDATORY_TRIGGERS.map((t) => ({ ...t, skills: [...t.skills] })),
  });

  try {
    const ancestorOk = checkAncestorSymlinks(resolvedFmRoot, ancestorParts);
    if (ancestorOk === 'invalid') return fallback('symlink');
    const stMono = lstatOrNull(monoPath);
    const stDir = lstatOrNull(shardDirPath);
    if (!stMono && !stDir) return fallback('absent');
    if (stMono && stDir) return fallback('split_brain');

    const internalSkillsRoot = path.join(resolvedFmRoot, '.agents', 'skills');
    const hasCatalog = fs.existsSync(path.join(internalSkillsRoot, 'check-result-handling', 'SKILL.md'));
    const seenIds = new Set();
    const seenLower = new Set();

    if (stDir) {
      const dirCheck = statDirectoryNoFollow(shardDirPath);
      if (dirCheck.error) return fallback(dirCheck.error, shardDirPath);
      let names;
      try {
        names = fs.readdirSync(shardDirPath).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      } catch {
        return fallback('unreadable', shardDirPath);
      }
      if (names.length === 0) return fallback('empty_dir', shardDirPath);
      const compiled = [];
      const canonicalEntries = [];
      for (const name of names) {
        if (/[\x00-\x1f\x7f]/.test(name)) return fallback('invalid_id', shardDirPath);
        if (name.startsWith('.') || !name.endsWith('.json')) return fallback('invalid_layout', shardDirPath);
        const stem = name.slice(0, -5);
        if (!TRIGGER_STEM_RE.test(stem)) return fallback('invalid_id', shardDirPath);
        const filePath = path.join(shardDirPath, name);
        const readRes = readRegularFileNoFollow(filePath, resolvedFmRoot, ancestorParts, shardDirPath, dirCheck.stat);
        if (readRes.error) return fallback(readRes.error, shardDirPath);
        let parsed;
        try {
          parsed = strictJsonParse(readRes.raw);
        } catch {
          return fallback('parse_error', shardDirPath);
        }
        const checked = validateTriggerObject(parsed, {
          stem, hasCatalog, internalSkillsRoot, seenIds, seenLower,
        });
        if (checked.error) return fallback(checked.error, shardDirPath);
        compiled.push(checked.compiled);
        canonicalEntries.push(checked.rawEntry);
      }
      compiled.sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
      canonicalEntries.sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
      if (REQUIRED_DESIGN_GATE_TRIGGER_IDS.some((reqId) => !seenIds.has(reqId))) {
        return fallback('missing_gate_triggers', shardDirPath);
      }
      const digestPayload = JSON.stringify({ schema: TRIGGER_SCHEMA, mode: 'sharded', entries: canonicalEntries });
      return { path: shardDirPath, content_sha256: sha256Text(digestPayload), triggers: compiled };
    }

    const baseDirCheck = statDirectoryNoFollow(baseDir);
    if (baseDirCheck.error) return fallback(baseDirCheck.error, monoPath);
    const monoRes = readRegularFileNoFollow(monoPath, resolvedFmRoot, ancestorParts, baseDir, baseDirCheck.stat);
    if (monoRes.error) {
      return fallback(monoRes.error === 'unreadable' ? 'unreadable' : 'absent', monoPath);
    }
    const raw = monoRes.raw;
    let parsed;
    try {
      parsed = strictJsonParse(raw);
    } catch {
      return fallback('parse_error', monoPath);
    }
    if (!parsed || parsed.schema !== TRIGGER_SCHEMA || !Array.isArray(parsed.triggers) || parsed.triggers.length === 0) {
      return fallback('invalid_schema', monoPath);
    }
    const compiled = [];
    for (const entry of parsed.triggers) {
      const checked = validateTriggerObject(entry, {
        stem: null, hasCatalog, internalSkillsRoot, seenIds, seenLower,
      });
      if (checked.error) return fallback(checked.error, monoPath);
      compiled.push(checked.compiled);
    }
    if (REQUIRED_DESIGN_GATE_TRIGGER_IDS.some((reqId) => !seenIds.has(reqId))) {
      return fallback('missing_gate_triggers', monoPath);
    }
    return { path: monoPath, content_sha256: sha256Text(raw), triggers: compiled };
  } catch {
    return fallback('parse_error');
  }
}
