#!/usr/bin/env bash
# Contract tests for sharded .agents/skills/agent-skill-trigger-index/triggers.d/,
# parity between Python (bin/fm_guard_registry.py) and JS (bin/fm-skill-triggers.mjs),
# fallback drift checks, cache invalidation, Readiness Row 1 routing, and moving tools.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fm-guard-lint-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-guard-lint-helpers.sh"

command -v node >/dev/null 2>&1 || fail "node is required to verify bin/fm-skill-triggers.mjs (refusing silent skip)"

TMP=$(fm_test_tmproot fm-trigger-registry-sharding) || exit 1
trap 'fm_test_cleanup' EXIT

GATE="$ROOT/bin/fm-guard-readiness.py"
NODE_BIN=$(command -v node)
PY_BIN=$(fm_shard_py_bin)

fm_shard_seed_trigger_repo() {  # <dir> [sharded|monolith]
  local dir=$1 mode=${2:-sharded} g1 g2 g3 g4 g5
  rm -rf "$dir" && mkdir -p "$dir/.agents/skills/agent-skill-trigger-index" "$dir/.agents/skills/check-result-handling" "$dir/.agents/skills/stuck-crewmate-recovery"
  printf -- '---\nname: check-result-handling\n---\n' >"$dir/.agents/skills/check-result-handling/SKILL.md"
  printf -- '---\nname: stuck-crewmate-recovery\n---\n' >"$dir/.agents/skills/stuck-crewmate-recovery/SKILL.md"
  g1='{"schema":"fm-mandatory-triggers.v1","id":"guard-design-gate","pattern":"\\bguard-design\\b|triggers\\.(?:json|d/)","flags":"i","skills":["guard-design"]}'
  g2='{"schema":"fm-mandatory-triggers.v1","id":"eval-design-gate","pattern":"\\beval-design\\b","flags":"i","skills":["eval-design"]}'
  g3='{"schema":"fm-mandatory-triggers.v1","id":"hook-design-gate","pattern":"\\bhook-design\\b","flags":"i","skills":["hook-design"]}'
  g4='{"schema":"fm-mandatory-triggers.v1","id":"guard-hook-audit-scout","pattern":"\\bhook-audit\\b","flags":"i","skills":["guard-design","hook-audit"]}'
  g5='{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"\\bstale:","flags":"i","skills":["stuck-crewmate-recovery"]}'
  if [ "$mode" = sharded ]; then
    mkdir -p "$dir/.agents/skills/agent-skill-trigger-index/triggers.d"
    printf '%s\n' "$g1" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.d/guard-design-gate.json"
    printf '%s\n' "$g2" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.d/eval-design-gate.json"
    printf '%s\n' "$g3" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.d/hook-design-gate.json"
    printf '%s\n' "$g4" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.d/guard-hook-audit-scout.json"
    printf '%s\n' "$g5" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json"
  else
    printf '{"schema":"fm-mandatory-triggers.v1","triggers":[%s,%s,%s,%s,%s]}\n' \
      "$g1" "$g2" "$g3" "$g4" "$g5" >"$dir/.agents/skills/agent-skill-trigger-index/triggers.json"
  fi
}

test_S1_live_trigger_shards_fallback_drift_and_merge_tree() {
  local base_ref work="$TMP/s1-trig"
  if [ -n "${FM_SHARD_PARITY_BASE:-}" ]; then
    base_ref="$FM_SHARD_PARITY_BASE"
  elif git -C "$ROOT" rev-parse --verify --quiet 'origin/main^{commit}' >/dev/null 2>&1; then
    base_ref=$(git -C "$ROOT" merge-base origin/main HEAD) || fail "cannot resolve merge-base origin/main HEAD"
  elif git -C "$ROOT" rev-parse --verify --quiet 'HEAD~1^{commit}' >/dev/null 2>&1; then
    base_ref=$(git -C "$ROOT" rev-parse HEAD~1)
  else
    fail "cannot resolve usable baseline commit for trigger parity check (refusing silent skip)"
  fi
  git -C "$ROOT" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null 2>&1 \
    || fail "trigger parity baseline ref '$base_ref' is not a valid commit"
  [ ! -e "$ROOT/.agents/skills/agent-skill-trigger-index/triggers.json" ] || fail "triggers.json must be deleted"
  [ -d "$ROOT/.agents/skills/agent-skill-trigger-index/triggers.d" ] || fail "triggers.d/ directory missing"

  "$PY_BIN" - "$ROOT" "$base_ref" <<'PY' || fail "S1 live trigger shard parity check failed"
import json, re, subprocess, sys
from pathlib import Path
root, base_ref = Path(sys.argv[1]), sys.argv[2]
sys.path.insert(0, str(root / "bin"))
import fm_guard_registry as gr

loaded = gr.load_triggers_fs(root)
assert loaded is not None and loaded["mode"] == "sharded"
tdir = root / ".agents/skills/agent-skill-trigger-index/triggers.d"
files = sorted(tdir.iterdir())
assert len(files) == 16 and len(loaded["triggers"]) == 16
for p in files:
    obj = gr.strict_json_loads(p.read_text(encoding="utf-8"))
    assert obj["schema"] == "fm-mandatory-triggers.v1" and obj["id"] == p.stem
by_id = {t["id"]: t for t in loaded["triggers"]}
assert "triggers\\.(?:json|d/)" in by_id["guard-design-gate"]["pattern"]
assert re.search(by_id["guard-design-gate"]["pattern"], ".agents/skills/agent-skill-trigger-index/triggers.d/foo.json", re.I)

# Note 3: FALLBACK_DESIGN_TRIGGERS matches shipped triggers.d/ and triggers.d/foo.json prompts.
for tid, row in gr.TRIGGERS_ROW_MAP.items():
    assert gr.FALLBACK_DESIGN_TRIGGERS[row][0] == by_id[tid]["pattern"], f"fallback pattern drift on {row}/{tid}"
    assert gr.FALLBACK_DESIGN_TRIGGERS[row][1] == by_id[tid]["flags"], f"fallback flags drift on {row}/{tid}"
assert re.search(gr.FALLBACK_DESIGN_TRIGGERS["guard"][0], "Edit .agents/skills/agent-skill-trigger-index/triggers.d/foo.json", re.I)

base_doc = gr.load_triggers_git(root, base_ref)
assert base_doc is not None and len(base_doc["triggers"]) == 16
for bt in base_doc["triggers"]:
    nt = by_id[bt["id"]]
    assert nt["flags"] == bt["flags"] and nt["skills"] == bt["skills"]
    if bt["id"] != "guard-design-gate":
        assert nt["pattern"] == bt["pattern"]
PY

  # Note 3 JS fallback drift check + prompt activation check on triggers.d/foo.json.
  "$NODE_BIN" - "$ROOT" <<'JS' || fail "JS fallback drift check failed"
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
(async () => {
  const root = process.argv[2];
  const { FALLBACK_MANDATORY_TRIGGERS, loadMandatoryTriggerTable } = await import(
    pathToFileURL(path.join(root, 'bin/fm-skill-triggers.mjs')).href
  );
  const live = loadMandatoryTriggerTable(root);
  assert.ok(!live.content_sha256.startsWith('fallback:'), `unexpected fallback: ${live.content_sha256}`);
  assert.equal(live.triggers.length, 16);
  const byId = new Map(live.triggers.map((t) => [t.id, t]));
  for (const fb of FALLBACK_MANDATORY_TRIGGERS) {
    if (['guard-design-gate', 'eval-design-gate', 'hook-design-gate', 'guard-hook-audit-scout'].includes(fb.id)) {
      assert.deepEqual(fb, byId.get(fb.id), `FALLBACK_MANDATORY_TRIGGERS drift on ${fb.id}`);
    }
  }
  const gd = FALLBACK_MANDATORY_TRIGGERS.find((t) => t.id === 'guard-design-gate');
  assert.ok(new RegExp(gd.pattern, gd.flags).test('Update .agents/skills/agent-skill-trigger-index/triggers.d/foo.json'));
})();
JS

  # Concurrent disjoint merge-tree (exit 0) AND case-colliding concurrent merge-tree (Note 6 fail-closed!).
  local mt="$work/mt" tree_ok tree_case
  fm_shard_seed_trigger_repo "$mt" sharded
  fm_shard_git_init "$mt" "trig-base"
  git -C "$mt" checkout -qb trig-a main
  printf '{"schema":"fm-mandatory-triggers.v1","id":"conc-t-a","pattern":"\\\\ba\\\\b","flags":"","skills":["check-result-handling"]}\n' \
    >"$mt/.agents/skills/agent-skill-trigger-index/triggers.d/conc-t-a.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "trig-a"
  git -C "$mt" checkout -qb trig-b main
  printf '{"schema":"fm-mandatory-triggers.v1","id":"conc-t-b","pattern":"\\\\bb\\\\b","flags":"","skills":["check-result-handling"]}\n' \
    >"$mt/.agents/skills/agent-skill-trigger-index/triggers.d/conc-t-b.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "trig-b"
  tree_ok=$(git -C "$mt" merge-tree --write-tree trig-a trig-b) || fail "disjoint trigger shards must merge cleanly"

  git -C "$mt" checkout -qb case-a main
  printf '{"schema":"fm-mandatory-triggers.v1","id":"CaseTrig","pattern":"\\\\bc\\\\b","flags":"","skills":["check-result-handling"]}\n' \
    >"$mt/.agents/skills/agent-skill-trigger-index/triggers.d/CaseTrig.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "case-a"
  git -C "$mt" checkout -qb case-b main
  printf '{"schema":"fm-mandatory-triggers.v1","id":"casetrig","pattern":"\\\\bd\\\\b","flags":"","skills":["check-result-handling"]}\n' \
    >"$mt/.agents/skills/agent-skill-trigger-index/triggers.d/casetrig.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "case-b"
  tree_case=$(git -C "$mt" merge-tree --write-tree case-a case-b) || fail "case-distinct filenames merge cleanly in git"

  "$PY_BIN" - "$ROOT" "$mt" "$tree_ok" "$tree_case" <<'PY' || fail "trigger merge-tree loader verification failed"
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
ok_doc = gr.load_triggers_git(sys.argv[2], sys.argv[3])
assert {"conc-t-a", "conc-t-b"}.issubset({t["id"] for t in ok_doc["triggers"]})
try:
    gr.load_triggers_git(sys.argv[2], sys.argv[4])
    raise AssertionError("case-colliding merged tree must fail closed")
except gr.RegistryError as e:
    assert e.code == "DUPLICATE_ID", e.code
PY
  pass "S1 live trigger shards, fallback drift parity, disjoint merge-tree, and case-colliding fail-closed pass"
}

test_S2_shared_py_js_corpus_and_git_modes() {
  local corpus="$TMP/corpus" cdir
  mkdir -p "$corpus"

  run_both_loaders() {  # <case_dir> <want_py_err_or_OK> <want_js_sha_prefix>
    "$PY_BIN" - "$ROOT" "$1" "$2" <<'PY' || fail "Py loader assertion failed for $1 ($2)"
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
cdir, want = Path(sys.argv[2]), sys.argv[3]
if want == "OK":
    res = gr.load_triggers_fs(cdir)
    assert res is not None and len(res["triggers"]) >= 4, res
elif want == "ABSENT":
    assert gr.load_triggers_fs(cdir) is None
else:
    try:
        gr.load_triggers_fs(cdir)
        raise AssertionError(f"expected error {want}, got success")
    except gr.RegistryError as exc:
        assert exc.code == want, f"expected {want}, got {exc.code}: {exc}"
PY
    "$NODE_BIN" - "$ROOT" "$1" "$3" <<'JS' || fail "JS loader assertion failed for $1 ($3)"
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
(async () => {
  const [root, cdir, want] = process.argv.slice(2);
  const { loadMandatoryTriggerTable } = await import(pathToFileURL(path.join(root, 'bin/fm-skill-triggers.mjs')).href);
  const res = loadMandatoryTriggerTable(cdir);
  if (want === 'VALID') {
    assert.ok(!res.content_sha256.startsWith('fallback:'), `unexpected fallback ${res.content_sha256}`);
  } else {
    assert.equal(res.content_sha256, `fallback:${want}`, `expected fallback:${want}, got ${res.content_sha256}`);
  }
})();
JS
  }

  # Positive sharded & positive legacy monolith & absent both.
  cdir="$corpus/ok-sharded"; fm_shard_seed_trigger_repo "$cdir" sharded
  run_both_loaders "$cdir" "OK" "VALID"
  cdir="$corpus/ok-mono"; fm_shard_seed_trigger_repo "$cdir" monolith
  run_both_loaders "$cdir" "OK" "VALID"
  cdir="$corpus/absent"; mkdir -p "$cdir/.agents/skills/agent-skill-trigger-index"
  run_both_loaders "$cdir" "ABSENT" "absent"

  # Shared negative fault matrix across Python & JS (Notes 1, 2, 3).
  local sub ext="$corpus/ext-trig.json"
  printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"x","flags":"","skills":["stuck-crewmate-recovery"]}\n' >"$ext"
  for sub in split-brain empty-dir sym-dir sym-shard sym-ancestor stray-txt dotfile subdir \
             leading-us bad-stem stem-mismatch schema-v99 bad-json dup-key nan case-dup \
             missing-gate bad-flags bad-regex bad-skills unknown-skill; do
    cdir="$corpus/$sub"; fm_shard_seed_trigger_repo "$cdir" sharded
    local tdir="$cdir/.agents/skills/agent-skill-trigger-index/triggers.d"
    local py_err="" js_fb=""
    case "$sub" in
      split-brain) printf '{"schema":"fm-mandatory-triggers.v1","triggers":[]}\n' >"$cdir/.agents/skills/agent-skill-trigger-index/triggers.json"; py_err=SPLIT_BRAIN; js_fb=split_brain ;;
      empty-dir) rm -f "$tdir/"*.json; py_err=EMPTY_DIR; js_fb=empty_dir ;;
      sym-dir) mv "$tdir" "$corpus/tdir-$sub"; ln -s "$corpus/tdir-$sub" "$tdir"; py_err=SYMLINK; js_fb=symlink ;;
      sym-shard) rm "$tdir/stale-wake.json"; ln -s "$ext" "$tdir/stale-wake.json"; py_err=SYMLINK; js_fb=symlink ;;
      sym-ancestor) mv "$cdir/.agents/skills/agent-skill-trigger-index" "$corpus/anc-$sub"; ln -s "$corpus/anc-$sub" "$cdir/.agents/skills/agent-skill-trigger-index"; py_err=SYMLINK; js_fb=symlink ;;
      stray-txt) printf 'hi\n' >"$tdir/notes.txt"; py_err=INVALID_LAYOUT; js_fb=invalid_layout ;;
      dotfile) printf '{}\n' >"$tdir/.hidden.json"; py_err=INVALID_LAYOUT; js_fb=invalid_layout ;;
      subdir) mkdir -p "$tdir/sub"; py_err=INVALID_LAYOUT; js_fb=invalid_layout ;;
      leading-us) printf '{"schema":"fm-mandatory-triggers.v1","id":"_x","pattern":"x","flags":"","skills":["check-result-handling"]}\n' >"$tdir/_x.json"; py_err=INVALID_ID; js_fb=invalid_id ;;
      bad-stem) printf '{"schema":"fm-mandatory-triggers.v1","id":"a b","pattern":"x","flags":"","skills":["check-result-handling"]}\n' >"$tdir/a b.json"; py_err=INVALID_ID; js_fb=invalid_id ;;
      stem-mismatch) printf '{"schema":"fm-mandatory-triggers.v1","id":"other","pattern":"x","flags":"","skills":["check-result-handling"]}\n' >"$tdir/stale-wake.json"; py_err=STEM_MISMATCH; js_fb=stem_mismatch ;;
      schema-v99) printf '{"schema":"fm-mandatory-triggers.v99","id":"stale-wake","pattern":"x","flags":"","skills":["stuck-crewmate-recovery"]}\n' >"$tdir/stale-wake.json"; py_err=INVALID_SCHEMA; js_fb=invalid_schema ;;
      bad-json) printf '{broken\n' >"$tdir/stale-wake.json"; py_err=MALFORMED_JSON; js_fb=parse_error ;;
      dup-key) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","id":"stale-wake","pattern":"x","flags":"","skills":["stuck-crewmate-recovery"]}\n' >"$tdir/stale-wake.json"; py_err=MALFORMED_JSON; js_fb=parse_error ;;
      nan) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"x","flags":"","skills":["stuck-crewmate-recovery"],"extra":NaN}\n' >"$tdir/stale-wake.json"; py_err=MALFORMED_JSON; js_fb=parse_error ;;
      case-dup)
        # Note 6/POSIX & APFS safe: construct second file with uppercase stem only when FS supports case-distinct files, else verify in monolith/git too.
        printf '{"schema":"fm-mandatory-triggers.v1","id":"extra-t","pattern":"x","flags":"","skills":["check-result-handling"]}\n' >"$tdir/ExtraTrig.json"
        printf '{"schema":"fm-mandatory-triggers.v1","id":"ExtraTrig","pattern":"x","flags":"","skills":["check-result-handling"]}\n' >"$tdir/ExtraTrig.json"
        printf '{"schema":"fm-mandatory-triggers.v1","id":"extratrig","pattern":"y","flags":"","skills":["check-result-handling"]}\n' >"$tdir/extratrig.json"
        if [ -f "$tdir/ExtraTrig.json" ] && grep -q '"ExtraTrig"' "$tdir/ExtraTrig.json"; then
          py_err=DUPLICATE_ID; js_fb=duplicate_id
        else
          # APFS case-insensitive FS overwrote ExtraTrig.json with extratrig.json; switch to monolith case-collision test!
          rm -rf "$tdir"
          printf '{"schema":"fm-mandatory-triggers.v1","triggers":[{"id":"guard-design-gate","pattern":"a","flags":"","skills":["guard-design"]},{"id":"eval-design-gate","pattern":"b","flags":"","skills":["eval-design"]},{"id":"hook-design-gate","pattern":"c","flags":"","skills":["hook-design"]},{"id":"guard-hook-audit-scout","pattern":"d","flags":"","skills":["guard-design","hook-audit"]},{"id":"Dup","pattern":"e","flags":"","skills":["check-result-handling"]},{"id":"dup","pattern":"f","flags":"","skills":["check-result-handling"]}]}\n' \
            >"$cdir/.agents/skills/agent-skill-trigger-index/triggers.json"
          py_err=DUPLICATE_ID; js_fb=duplicate_id
        fi ;;
      missing-gate) rm -f "$tdir/eval-design-gate.json"; py_err=MISSING_GATE_TRIGGERS; js_fb=missing_gate_triggers ;;
      bad-flags) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"x","flags":"z","skills":["stuck-crewmate-recovery"]}\n' >"$tdir/stale-wake.json"; py_err=INVALID_FLAGS; js_fb=invalid_flags ;;
      bad-regex) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"[unclosed","flags":"","skills":["stuck-crewmate-recovery"]}\n' >"$tdir/stale-wake.json"; py_err=INVALID_PATTERN; js_fb=invalid_pattern ;;
      bad-skills) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"x","flags":"","skills":["  "]}\n' >"$tdir/stale-wake.json"; py_err=INVALID_SKILLS; js_fb=invalid_skills ;;
      unknown-skill) printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"x","flags":"","skills":["no-such-skill"]}\n' >"$tdir/stale-wake.json"; py_err=UNKNOWN_SKILL; js_fb=unknown_skill ;;
    esac
    run_both_loaders "$cdir" "$py_err" "$js_fb"
  done

  if [ "$(id -u)" -ne 0 ]; then
    cdir="$corpus/chmod0"; fm_shard_seed_trigger_repo "$cdir" sharded
    chmod 000 "$cdir/.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json"
    run_both_loaders "$cdir" "UNREADABLE" "unreadable"
    chmod 644 "$cdir/.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json"
  fi

  # Control-char filename stem & Git tree special modes (120000 symlink, 160000 gitlink, subtree, split-brain).
  "$PY_BIN" - "$ROOT" "$corpus/ctrl-trig" <<'PY' || fail "control-char trigger test failed"
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
c = Path(sys.argv[2])
td = c / ".agents/skills/agent-skill-trigger-index/triggers.d"
td.mkdir(parents=True)
(td / "bad\nst.json").write_text('{"schema":"fm-mandatory-triggers.v1","id":"bad\\nst","pattern":"x","flags":"","skills":["guard-design"]}')
try:
    gr.load_triggers_fs(c)
    raise AssertionError("control char trigger stem must fail")
except gr.RegistryError as e:
    assert e.code == "INVALID_ID", e.code
PY

  for sub in mode-120000 mode-160000 subtree split-brain; do
    cdir="$corpus/git-trig-$sub"; fm_shard_seed_trigger_repo "$cdir" sharded; fm_shard_git_init "$cdir" "base"
    case "$sub" in
      mode-120000) fm_shard_commit_special "$cdir" 120000 ".agents/skills/agent-skill-trigger-index/triggers.d/sym.json" "sym" ;;
      mode-160000) fm_shard_commit_special "$cdir" 160000 ".agents/skills/agent-skill-trigger-index/triggers.d/sub" "gitlink" ;;
      subtree) mkdir -p "$cdir/.agents/skills/agent-skill-trigger-index/triggers.d/sub"; printf '{}\n' >"$cdir/.agents/skills/agent-skill-trigger-index/triggers.d/sub/x.json"; git -C "$cdir" add . && git -C "$cdir" commit -qm "sub" ;;
      split-brain) printf '{"schema":"fm-mandatory-triggers.v1","triggers":[]}\n' >"$cdir/.agents/skills/agent-skill-trigger-index/triggers.json"; git -C "$cdir" add . && git -C "$cdir" commit -qm "split" ;;
    esac
    "$PY_BIN" - "$ROOT" "$cdir" <<'PY' || fail "load_triggers_git must fail on $sub"
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
try:
    gr.load_triggers_git(sys.argv[2], "HEAD")
    raise AssertionError("expected RegistryError")
except gr.RegistryError:
    pass
PY
  done

  # Concurrent O_NOFOLLOW symlink-replacement race & non-regular descriptor boundary test for JS loader.
  local rdir="$corpus/race-nofollow" ext_secret="$corpus/race-outside.json"
  fm_shard_seed_trigger_repo "$rdir" sharded
  printf '{"schema":"fm-mandatory-triggers.v1","id":"stale-wake","pattern":"\\\\boutside-secret-marker:","flags":"i","skills":["stuck-crewmate-recovery"]}\n' >"$ext_secret"
  "$NODE_BIN" - "$ROOT" "$rdir" "$ext_secret" <<'JS' || fail "JS O_NOFOLLOW symlink-replacement race test failed"
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
(async () => {
  const [root, rdir, extSecret] = process.argv.slice(2);
  const { loadMandatoryTriggerTable } = await import(pathToFileURL(path.join(root, 'bin/fm-skill-triggers.mjs')).href);
  const shard = path.join(rdir, '.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json');
  const origBytes = fs.readFileSync(shard, 'utf8');
  const okRes = loadMandatoryTriggerTable(rdir);
  assert.ok(!okRes.content_sha256.startsWith('fallback:'), `expected clean load, got ${okRes.content_sha256}`);
  assert.equal(okRes.triggers.find((t) => t.id === 'stale-wake').pattern, '\\bstale:');
  // Swap regular shard for symlink right after readdirSync (simulating TOCTOU race): O_NOFOLLOW must reject it!
  const realReaddir = fs.readdirSync;
  let swapped = false;
  fs.readdirSync = function wrappedReaddir(p, ...rest) {
    const res = realReaddir.call(fs, p, ...rest);
    if (!swapped && String(p).endsWith('triggers.d')) {
      swapped = true;
      fs.unlinkSync(shard);
      fs.symlinkSync(extSecret, shard);
    }
    return res;
  };
  try {
    const raced = loadMandatoryTriggerTable(rdir);
    assert.equal(raced.content_sha256, 'fallback:symlink', `O_NOFOLLOW must reject swapped shard symlink, got ${raced.content_sha256}`);
    assert.ok(!JSON.stringify(raced.triggers).includes('outside-secret-marker'), 'swapped symlink target content must never be read');
  } finally {
    fs.readdirSync = realReaddir;
    try { fs.unlinkSync(shard); } catch {}
    fs.writeFileSync(shard, origBytes);
  }
  // Same TOCTOU swap on legacy monolith triggers.json between lstatSync and openSync(O_NOFOLLOW).
  const monoRoot = path.join(path.dirname(rdir), 'race-mono');
  const monoDir = path.join(monoRoot, '.agents/skills/agent-skill-trigger-index');
  fs.mkdirSync(monoDir, { recursive: true });
  const monoFile = path.join(monoDir, 'triggers.json');
  const monoExt = path.join(path.dirname(rdir), 'race-mono-outside.json');
  const validMono = JSON.stringify({
    schema: 'fm-mandatory-triggers.v1',
    triggers: [
      { id: 'guard-design-gate', pattern: 'a', flags: '', skills: ['guard-design'] },
      { id: 'eval-design-gate', pattern: 'b', flags: '', skills: ['eval-design'] },
      { id: 'hook-design-gate', pattern: 'c', flags: '', skills: ['hook-design'] },
      { id: 'guard-hook-audit-scout', pattern: 'd', flags: '', skills: ['guard-design', 'hook-audit'] },
      { id: 'stale-wake', pattern: '\\bmono-secret:', flags: 'i', skills: ['stuck-crewmate-recovery'] },
    ],
  });
  fs.writeFileSync(monoFile, validMono);
  fs.writeFileSync(monoExt, validMono);
  const realLstat = fs.lstatSync;
  let monoSwapped = false;
  fs.lstatSync = function wrappedMonoLstat(p, ...rest) {
    const st = realLstat.call(fs, p, ...rest);
    if (!monoSwapped && String(p) === monoFile) {
      monoSwapped = true;
      fs.unlinkSync(monoFile);
      fs.symlinkSync(monoExt, monoFile);
    }
    return st;
  };
  try {
    const monoRaced = loadMandatoryTriggerTable(monoRoot);
    assert.equal(monoRaced.content_sha256, 'fallback:absent', `monolith O_NOFOLLOW must reject swapped symlink, got ${monoRaced.content_sha256}`);
    assert.ok(!JSON.stringify(monoRaced.triggers).includes('mono-secret'), 'swapped monolith symlink target content must never be read');
  } finally {
    fs.lstatSync = realLstat;
  }
})();
JS

  # Negative controls: missing node on PATH and unresolvable FM_SHARD_PARITY_BASE must fail loudly (never silently exit 0).
  local nonode_bin="$corpus/nonode-bin" nonode_rc=0 badbase_rc=0
  mkdir -p "$nonode_bin"
  ln -s "$(command -v bash)" "$nonode_bin/bash"
  ln -s "$(command -v dirname)" "$nonode_bin/dirname"
  ln -s "$(command -v git)" "$nonode_bin/git"
  PATH="$nonode_bin" bash "$ROOT/tests/fm-trigger-registry-sharding.test.sh" >/dev/null 2>&1 || nonode_rc=$?
  [ "$nonode_rc" -ne 0 ] || fail "missing node on PATH must fail fm-trigger-registry-sharding.test.sh loudly"
  if [ -z "${FM_SHARD_PARITY_BASE:-}" ]; then
    FM_SHARD_PARITY_BASE=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef \
      bash "$ROOT/tests/fm-trigger-registry-sharding.test.sh" >/dev/null 2>&1 || badbase_rc=$?
    [ "$badbase_rc" -ne 0 ] || fail "broken FM_SHARD_PARITY_BASE must fail fm-trigger-registry-sharding.test.sh loudly"
  fi
  # DP-js-cache-inval: index.v1.json cache invalidates when a shard inside triggers.d/ is edited.
  cdir="$corpus/cache-inval"; fm_shard_seed_trigger_repo "$cdir" sharded
  "$NODE_BIN" - "$ROOT" "$cdir" "$TMP/idx-cache.json" <<'JS' || fail "JS cache invalidation test failed"
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
(async () => {
  const [root, fmRoot, cachePath] = process.argv.slice(2);
  const { buildSkillIndex } = await import(pathToFileURL(path.join(root, 'bin/fm-skill-index.mjs')).href);
  const home = path.join(path.dirname(cachePath), 'home');
  fs.mkdirSync(home, { recursive: true });
  const r1 = buildSkillIndex({ workspace: fmRoot, fmRoot, fmHome: home, cachePath, useCache: true });
  assert.equal(r1.cache_hit, false);
  const r2 = buildSkillIndex({ workspace: fmRoot, fmRoot, fmHome: home, cachePath, useCache: true });
  assert.equal(r2.cache_hit, true);
  const shard = path.join(fmRoot, '.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json');
  const obj = JSON.parse(fs.readFileSync(shard, 'utf8'));
  obj.pattern = '\\bstale-edited:';
  fs.writeFileSync(shard, JSON.stringify(obj));
  const r3 = buildSkillIndex({ workspace: fmRoot, fmRoot, fmHome: home, cachePath, useCache: true });
  assert.equal(r3.cache_hit, false, 'editing a triggers.d shard must invalidate index.v1.json cache');
  assert.equal(r3.mandatory_triggers.find((t) => t.id === 'stale-wake').pattern, '\\bstale-edited:');
})();
JS
  pass "S2 Python/JS shared trigger parity corpus, Git tree faults, and cache invalidation pass"
}

test_S3_readiness_path_routing_and_intake_fail_closed() {
  local repo="$TMP/s3-routing" prev_sha head_sha out rc=0 brief="$TMP/brief.md" tcopy="$TMP/tcopy"
  fm_shard_seed_trigger_repo "$repo" sharded
  fm_shard_git_init "$repo" "base"

  # 1. Isolated triggers.d/my-trig.json -> Row 1 guard (not empty rows:[]).
  printf '{"schema":"fm-mandatory-triggers.v1","id":"my-trig","pattern":"x","flags":"","skills":["check-result-handling"]}\n' \
    >"$repo/.agents/skills/agent-skill-trigger-index/triggers.d/my-trig.json"
  git -C "$repo" add . && git -C "$repo" commit -qm "add-trig"
  prev_sha=$(git -C "$repo" rev-parse HEAD~1); head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$prev_sha" --head "$head_sha" --json)
  jq -e '.ok == true and .rows == ["guard"]' <<<"$out" >/dev/null || fail "isolated trigger shard missed Row 1 guard: $out"

  # 2. triggers.d/eval-design-gate.json -> Row 1 guard ONLY, exempt from Row 2 eval heuristic!
  printf '{"schema":"fm-mandatory-triggers.v1","id":"eval-design-gate","pattern":"\\\\beval-design\\\\b","flags":"im","skills":["eval-design"]}\n' \
    >"$repo/.agents/skills/agent-skill-trigger-index/triggers.d/eval-design-gate.json"
  git -C "$repo" commit -qam "edit-eval-trig"
  prev_sha=$(git -C "$repo" rev-parse HEAD~1); head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$prev_sha" --head "$head_sha" --json)
  jq -e '.ok == true and .rows == ["guard"]' <<<"$out" >/dev/null || fail "eval-design-gate trigger shard must route to guard only (not eval): $out"

  # 3. classify-intake refuses corrupt triggers.d/ fail-closed (never silently using fallback regexes).
  fm_shard_seed_tool_copy "$ROOT" "$tcopy"
  printf '{broken\n' >"$tcopy/.agents/skills/agent-skill-trigger-index/triggers.d/stale-wake.json"
  cat >"$brief" <<'EOF'
# Task
## Firstmate spec
Update triggers.d/stale-wake.json for shard fix.
EOF
  rc=0; out=$("$PY_BIN" "$tcopy/bin/fm-guard-readiness.py" classify-intake --brief "$brief" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "classify-intake must exit non-zero on corrupt triggers.d/: $out"
  jq -e '.ok == false' <<<"$out" >/dev/null || fail "classify-intake must set ok=false: $out"

  # 4. Valid classify-intake activates Row 1 on prompt naming triggers.d/foo.json.
  cat >"$brief" <<'EOF'
# Task
## Firstmate spec
Update .agents/skills/agent-skill-trigger-index/triggers.d/foo.json cleanly.
EOF
  out=$("$PY_BIN" "$GATE" classify-intake --brief "$brief" --json) || fail "valid classify-intake failed: $out"
  jq -e '.ok == true and (.rows | index("guard") != null)' <<<"$out" >/dev/null \
    || fail "classify-intake missed guard row on triggers.d/foo.json: $out"
  pass "S3 Row 1 trigger routing, Row 2 exemption, and fail-closed classify-intake pass"
}

test_S1_live_trigger_shards_fallback_drift_and_merge_tree
test_S2_shared_py_js_corpus_and_git_modes
test_S3_readiness_path_routing_and_intake_fail_closed
printf 'ok - fm-trigger-registry-sharding\n'
