#!/usr/bin/env bash
# Contract tests for sharded docs/guards/registry/ layout, backwards-compatible
# FS/Git loaders (bin/fm_guard_registry.py), monolith->sharded cutover diffs,
# negative fault matrix, moving tools, line ceilings, and --ci dependencies.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/fm-guard-lint-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-guard-lint-helpers.sh"

TMP=$(fm_test_tmproot fm-guard-registry-sharding) || exit 1
trap 'fm_test_cleanup' EXIT
export FM_HOME="$TMP/home"
unset FM_GUARD_EVENT_LOG FM_GUARD_LINT_EVENT_ACTOR FM_TASK_ID

LINT="$ROOT/bin/fm-guard-lint.sh"
SITES="$ROOT/bin/fm-guard-sites.py"
METRICS="$ROOT/bin/fm-guard-metrics.sh"
REFCHECK="$ROOT/bin/fm-guard-refcheck.sh"
GATE="$ROOT/bin/fm-guard-readiness.py"
REG_BIN="$ROOT/bin/fm_guard_registry.py"
PY_BIN=$(fm_shard_py_bin)

fm_shard_seed_guard_repo() {  # <dir> [sharded|monolith]
  local dir=$1 mode=${2:-sharded} strict_json soft_json
  rm -rf "$dir" && mkdir -p "$dir/docs/guards" "$dir/bin" "$dir/tests" "$dir/state"
  : >"$dir/bin/gstrict.sh" && : >"$dir/bin/gsoft.sh" && : >"$dir/tests/gstrict.test.sh" && : >"$dir/tests/gsoft.test.sh"
  printf '# spec\n' >"$dir/docs/guard-spec.md"
  printf '{"schema_version":1,"allowed":[]}\n' >"$dir/docs/guards/lint-allowlist.json"
  printf '[]\n' >"$dir/docs/guards/retired.json"
  strict_json='{"id":"g-strict","owner":"bin/gstrict.sh","invariant":"strict shard invariant","layer":"machine-check","source":"bin/gstrict.sh","trigger":"strict condition","decision":"deny","fail_direction":"closed","remedy":"bin/gstrict.sh --fix","budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gstrict.test.sh","tier":"A","harm":"irreversible","beyond_audit":true,"exemptions":[]}'
  soft_json='{"id":"g-soft","owner":"bin/gsoft.sh","invariant":"soft shard invariant","layer":"runtime-warn","source":"bin/gsoft.sh","trigger":"soft condition","decision":"warn","fail_direction":"closed","remedy":"bin/gsoft.sh --fix","budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gsoft.test.sh","tier":"C","harm":"reversible","exemptions":[]}'
  if [ "$mode" = sharded ]; then
    mkdir -p "$dir/docs/guards/registry"
    printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[]}\n' >"$dir/docs/guards/registry/_meta.json"
    printf '%s\n' "$strict_json" >"$dir/docs/guards/registry/g-strict.json"
    printf '%s\n' "$soft_json" >"$dir/docs/guards/registry/g-soft.json"
  else
    printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[],"beyond_audit_active":["g-strict"],"guards":[%s,%s]}\n' \
      "$soft_json" "$strict_json" | sed 's/,"beyond_audit":true//' >"$dir/docs/guards/registry.json"
  fi
}

test_S1_live_sharded_guard_parity_and_merge_tree() {
  local base_ref work="$TMP/s1-work"
  if [ -n "${FM_SHARD_PARITY_BASE:-}" ]; then
    base_ref="$FM_SHARD_PARITY_BASE"
  elif git -C "$ROOT" rev-parse --verify --quiet 'origin/main^{commit}' >/dev/null 2>&1; then
    base_ref=$(git -C "$ROOT" merge-base origin/main HEAD) || fail "cannot resolve merge-base origin/main HEAD"
  elif git -C "$ROOT" rev-parse --verify --quiet 'HEAD~1^{commit}' >/dev/null 2>&1; then
    base_ref=$(git -C "$ROOT" rev-parse HEAD~1)
  else
    fail "cannot resolve usable baseline commit for guard parity check (refusing silent skip)"
  fi
  git -C "$ROOT" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null 2>&1 \
    || fail "guard parity baseline ref '$base_ref' is not a valid commit"
  [ ! -e "$ROOT/docs/guards/registry.json" ] || fail "monolithic docs/guards/registry.json must be deleted"
  [ -d "$ROOT/docs/guards/registry" ] || fail "sharded docs/guards/registry/ directory missing"
  [ -f "$ROOT/docs/guards/registry/_meta.json" ] || fail "docs/guards/registry/_meta.json missing"

  # Unconditional parity check against resolved base (monolith pre-cutover OR sharded post-cutover; never silently skipped).
  "$PY_BIN" - "$ROOT" "$REG_BIN" "$base_ref" <<'PY' || fail "S1 parity check failed"
import json, re, subprocess, sys
from pathlib import Path
root, reg_bin, base_ref = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
sys.path.insert(0, str(root / "bin"))
import fm_guard_registry as gr

meta = gr.strict_json_loads((root / "docs/guards/registry/_meta.json").read_text(encoding="utf-8"))
assert meta["schema_version"] == 1 and meta["audited"] == 30
assert "guards" not in meta and "beyond_audit_active" not in meta
assert len(meta["excluded"]) == 1 and len(meta["beyond_audit_retired"]) == 19

loaded = gr.load_guard_registry(root)
ids = [g["id"] for g in loaded["guards"]]
assert ids == sorted(ids), "loaded guards must be sorted canonically by id"
for p in sorted((root / "docs/guards/registry").iterdir()):
    if p.name == "_meta.json":
        continue
    assert re.fullmatch(r"^[a-z0-9][a-z0-9._-]*\.json$", p.name), f"bad filename: {p.name}"
    obj = gr.strict_json_loads(p.read_text(encoding="utf-8"))
    assert obj["id"] == p.stem, f"stem mismatch: {p.name} vs {obj.get('id')}"

base_doc = gr.load_guard_registry_git(root, base_ref, allow_monolith_duplicates=True)
assert base_doc is not None and isinstance(base_doc.get("guards"), list) and len(base_doc["guards"]) >= 214
base_baa = set(base_doc.get("beyond_audit_active", []))
base_by_id = {g["id"]: {**g, "beyond_audit": bool(g.get("beyond_audit") is True or g["id"] in base_baa)} for g in base_doc["guards"]}
now_by_id = {g["id"]: {**g, "beyond_audit": bool(g.get("beyond_audit") is True)} for g in loaded["guards"]}
base_has_mono = subprocess.run(["git", "-C", str(root), "cat-file", "-e", f"{base_ref}:docs/guards/registry.json"], capture_output=True).returncode == 0
if base_has_mono:
    assert set(base_by_id).issubset(now_by_id), f"missing baseline guards: {set(base_by_id) - set(now_by_id)}"
    assert len(loaded["guards"]) == len(base_doc["guards"]) + 2, f"expected {len(base_doc['guards']) + 2}, got {len(loaded['guards'])}"
    for gid, bg in base_by_id.items():
        assert json.dumps(bg, sort_keys=True) == json.dumps(now_by_id[gid], sort_keys=True), f"parity mismatch on {gid}"
else:
    assert "guard-registry-shard-integrity" in now_by_id and "trigger-registry-shard-integrity" in now_by_id
PY

  # Broken-baseline negative control: passing an unresolvable baseline must fail the real suite loudly (never silently skip).
  if [ -z "${FM_SHARD_PARITY_BASE:-}" ]; then
    local bad_rc=0
    FM_SHARD_PARITY_BASE=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef \
      bash "$ROOT/tests/fm-guard-registry-sharding.test.sh" >/dev/null 2>&1 || bad_rc=$?
    [ "$bad_rc" -ne 0 ] || fail "broken guard parity baseline must fail loudly"
  fi

  # Unsorted monolith order, unregistered_ids preservation, and dangling beyond_audit_active detection (Note 6).
  "$PY_BIN" - "$ROOT" "$work" <<'PY' || fail "Note 6 edge-case checks failed"
import json, sys
from pathlib import Path
root, work = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(root / "bin"))
import fm_guard_registry as gr

unsorted = work / "unsorted"
(unsorted / "docs/guards/registry").mkdir(parents=True)
meta = {"schema_version": 1, "system": "firstmate", "spec": "docs/guard-spec.md", "audited": 1, "excluded": [], "beyond_audit_retired": [], "unregistered_ids": ["u1"]}
(unsorted / "docs/guards/registry/_meta.json").write_text(json.dumps(meta))
for gid in ("z-guard", "a-guard"):
    (unsorted / f"docs/guards/registry/{gid}.json").write_text(json.dumps({"id": gid, "tier": "C", "harm": "reversible", "beyond_audit": gid == "z-guard"}))
reg = gr.load_guard_registry(unsorted)
assert [g["id"] for g in reg["guards"]] == ["a-guard", "z-guard"], "must sort canonically"
assert reg["unregistered_ids"] == ["u1"] and reg["beyond_audit_active"] == ["z-guard"]

dangling_repo = work / "dangling"
(dangling_repo / "docs/guards").mkdir(parents=True)
(dangling_repo / "docs/guards/registry.json").write_text(json.dumps({
    "schema_version": 1, "system": "firstmate", "spec": "docs/guard-spec.md",
    "audited": 1, "excluded": [], "beyond_audit_retired": [],
    "beyond_audit_active": ["missing-guard"],
    "guards": [{"id": "g1", "tier": "C", "harm": "reversible"}],
}))
import subprocess
subprocess.run(["git", "-C", str(dangling_repo), "init", "-q", "-b", "main"], check=True)
subprocess.run(["git", "-C", str(dangling_repo), "config", "user.name", "t"], check=True)
subprocess.run(["git", "-C", str(dangling_repo), "config", "user.email", "t@example.invalid"], check=True)
subprocess.run(["git", "-C", str(dangling_repo), "add", "."], check=True)
subprocess.run(["git", "-C", str(dangling_repo), "commit", "-qm", "base"], check=True)
(dangling_repo / "docs/guards/registry.json").unlink()
(dangling_repo / "docs/guards/registry").mkdir()
(dangling_repo / "docs/guards/registry/_meta.json").write_text(json.dumps({
    "schema_version": 1, "system": "firstmate", "spec": "docs/guard-spec.md", "audited": 1, "excluded": [], "beyond_audit_retired": [],
}))
(dangling_repo / "docs/guards/registry/g1.json").write_text(json.dumps({"id": "g1", "tier": "C", "harm": "reversible"}))
subprocess.run(["git", "-C", str(dangling_repo), "add", "-A"], check=True)
subprocess.run(["git", "-C", str(dangling_repo), "commit", "-qm", "drop-dangling"], check=True)
strict_diff, _ = gr.registry_has_strict_diff(dangling_repo, "HEAD~1", "HEAD")
assert strict_diff is True, "dropping dangling beyond_audit_active must trigger strict_diff"
PY

  # Concurrent PR merge_tree simulation on sharded layout (exit 0) vs monolith conflict (exit 1).
  local mt="$work/merge-tree" tree_oid
  fm_shard_seed_guard_repo "$mt" sharded
  fm_shard_git_init "$mt" "sharded-base"
  git -C "$mt" checkout -qb pr-a main
  printf '{"id":"conc-a","tier":"C","harm":"reversible"}\n' >"$mt/docs/guards/registry/conc-a.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "pr-a"
  git -C "$mt" checkout -qb pr-b main
  printf '{"id":"conc-b","tier":"C","harm":"reversible"}\n' >"$mt/docs/guards/registry/conc-b.json"
  git -C "$mt" add . && git -C "$mt" commit -qm "pr-b"
  tree_oid=$(git -C "$mt" merge-tree --write-tree pr-a pr-b) || fail "concurrent sharded PRs must merge cleanly"
  "$PY_BIN" - "$ROOT" "$mt" "$tree_oid" <<'PY' || fail "merged tree load failed"
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
reg = gr.load_guard_registry_git(sys.argv[2], sys.argv[3])
assert {"conc-a", "conc-b"}.issubset({g["id"] for g in reg["guards"]})
PY

  local mono="$work/mono-conflict" rc=0
  fm_shard_seed_guard_repo "$mono" monolith
  fm_shard_git_init "$mono" "mono-base"
  git -C "$mono" checkout -qb pr-a main
  jq '.guards += [{"id":"m-a","tier":"C","harm":"reversible"}]' "$mono/docs/guards/registry.json" >"$mono/r.tmp" && mv "$mono/r.tmp" "$mono/docs/guards/registry.json"
  git -C "$mono" commit -qam "mono-a"
  git -C "$mono" checkout -qb pr-b main
  jq '.guards += [{"id":"m-b","tier":"C","harm":"reversible"}]' "$mono/docs/guards/registry.json" >"$mono/r.tmp" && mv "$mono/r.tmp" "$mono/docs/guards/registry.json"
  git -C "$mono" commit -qam "mono-b"
  git -C "$mono" merge-tree --write-tree pr-a pr-b >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "concurrent monolith PRs should conflict"
  pass "S1 lossless guard cutover, canonical parity, dangling detection, and concurrent merge-tree pass"
}

test_S2_cutover_continuity_dyn_inv_and_zero_diff_perf() {
  local repo="$TMP/cutover" base prev_sha head_sha out rc touched calls_file wrap_dir real_git
  fm_shard_seed_guard_repo "$repo" monolith
  fm_shard_git_init "$repo" "monolith-base"
  base=$(git -C "$repo" rev-parse HEAD)

  # Lossless monolith -> sharded conversion preserves canonical identity cleanly.
  rm "$repo/docs/guards/registry.json"
  mkdir -p "$repo/docs/guards/registry"
  printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[]}\n' >"$repo/docs/guards/registry/_meta.json"
  printf '{"id":"g-strict","owner":"bin/gstrict.sh","invariant":"strict shard invariant","layer":"machine-check","source":"bin/gstrict.sh","trigger":"strict condition","decision":"deny","fail_direction":"closed","remedy":"bin/gstrict.sh --fix","budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gstrict.test.sh","tier":"A","harm":"irreversible","beyond_audit":true,"exemptions":[]}\n' >"$repo/docs/guards/registry/g-strict.json"
  printf '{"id":"g-soft","owner":"bin/gsoft.sh","invariant":"soft shard invariant","layer":"runtime-warn","source":"bin/gsoft.sh","trigger":"soft condition","decision":"warn","fail_direction":"closed","remedy":"bin/gsoft.sh --fix","budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gsoft.test.sh","tier":"C","harm":"reversible","exemptions":[]}\n' >"$repo/docs/guards/registry/g-soft.json"
  git -C "$repo" add -A && git -C "$repo" commit -qm "lossless-cutover"

  head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head_sha" --json) \
    || fail "classify-diff across lossless cutover failed: $out"
  jq -e '.ok == true and .strict_registry_diff == false and (.rows | length) == 0' <<<"$out" >/dev/null \
    || fail "lossless cutover must yield strict_registry_diff=false and rows=[]: $out"
  touched=$("$PY_BIN" "$REG_BIN" compare-touched --root "$repo" --base "$base") \
    || fail "compare-touched across lossless cutover failed"
  [ -z "$touched" ] || fail "lossless cutover flagged spurious touched guards: $touched"
  "$LINT" --root "$repo" --mode new-or-touched --base "$base" >/dev/null 2>&1 \
    || fail "new-or-touched lint failed across lossless cutover"

  # Reversible Tier-C shard addition stays non-Strict; Strict/contract/_meta edits trigger Strict & compare-touched.
  printf '{"id":"g-tierc","owner":"bin/gsoft.sh","invariant":"extra tier c","layer":"runtime-warn","source":"bin/gsoft.sh","trigger":"cond","decision":"warn","fail_direction":"closed","remedy":"bin/gsoft.sh --fix","budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gsoft.test.sh","tier":"C","harm":"reversible","exemptions":[]}\n' >"$repo/docs/guards/registry/g-tierc.json"
  git -C "$repo" add -A && git -C "$repo" commit -qm "add-tierc"
  head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head_sha" --json)
  jq -e '.strict_registry_diff == false and (.rows | length) == 0' <<<"$out" >/dev/null \
    || fail "reversible Tier-C shard addition falsely triggered Strict: $out"

  # Tier-A owner edit in sharded tree must enter _dynamic_inventory_at_ref Row 1 (DP-reg-dyn-inv-git).
  printf '# tweak\n' >>"$repo/bin/gstrict.sh"
  git -C "$repo" commit -qam "touch-sharded-strict-owner"
  prev_sha=$(git -C "$repo" rev-parse HEAD~1); head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$prev_sha" --head "$head_sha" --json)
  jq -e '.ok == true and .rows == ["guard"]' <<<"$out" >/dev/null \
    || fail "_dynamic_inventory_at_ref missed sharded Tier-A owner edit: $out"

  # _meta.json edit must trigger strict_registry_diff=true.
  printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":2,"excluded":[],"beyond_audit_retired":[]}\n' >"$repo/docs/guards/registry/_meta.json"
  git -C "$repo" commit -qam "edit-meta"
  head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head_sha" --json)
  jq -e '.strict_registry_diff == true and .rows == ["guard"]' <<<"$out" >/dev/null \
    || fail "_meta.json edit must trigger Strict diff: $out"

  # Beyond_audit flip + touched guard detection.
  git -C "$repo" checkout -q HEAD~2
  jq '.beyond_audit = false' "$repo/docs/guards/registry/g-strict.json" >"$repo/g.tmp" && mv "$repo/g.tmp" "$repo/docs/guards/registry/g-strict.json"
  git -C "$repo" commit -qam "flip-beyond-audit"
  head_sha=$(git -C "$repo" rev-parse HEAD)
  out=$("$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head_sha" --json)
  jq -e '.strict_registry_diff == true and .rows == ["guard"]' <<<"$out" >/dev/null \
    || fail "flipping beyond_audit on strict guard must trigger Strict diff: $out"
  touched=$("$PY_BIN" "$REG_BIN" compare-touched --root "$repo" --base "$base")
  printf '%s\n' "$touched" | grep -qx "g-strict" || fail "compare-touched missed g-strict: $touched"

  # Zero-diff (classify-diff) and non-registry diff (registry_has_strict_diff) execute 0 ls-tree calls; batched cat-file --batch < 0.8s.
  wrap_dir="$TMP/wrap"; mkdir -p "$wrap_dir"; calls_file="$TMP/git.calls"; : >"$calls_file"
  real_git=$(command -v git)
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\nexec "%s" "$@"\n' "$calls_file" "$real_git" >"$wrap_dir/git"
  chmod +x "$wrap_dir/git"
  PATH="$wrap_dir:$PATH" "$PY_BIN" "$GATE" classify-diff --repo-dir "$repo" --base "$head_sha" --head "$head_sha" --json >/dev/null
  printf 'readme note\n' >>"$repo/README.md"
  git -C "$repo" add README.md && git -C "$repo" commit -qm "non-registry-change"
  prev_sha="$head_sha"; head_sha=$(git -C "$repo" rev-parse HEAD)
  PATH="$wrap_dir:$PATH" "$PY_BIN" - "$ROOT" "$repo" "$prev_sha" "$head_sha" <<'PY' || fail "registry_has_strict_diff non-registry check failed"
import sys, time
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
assert gr.registry_has_strict_diff(sys.argv[2], sys.argv[3], sys.argv[4], changed_paths=["README.md"]) == (False, None)
t0 = time.monotonic()
reg = gr.load_guard_registry_git(sys.argv[1], "HEAD")
dt = time.monotonic() - t0
assert len(reg["guards"]) >= 215 and dt < 0.8, f"slow or short git load: n={len(reg['guards'])} dt={dt:.3f}s"
PY
  [ "$(grep -c 'ls-tree' "$calls_file" || true)" -eq 1 ] || fail "expected exactly 1 ls-tree from live HEAD check and 0 from zero/non-registry diff"
  pass "S2 cutover continuity, _meta/strict/beyond_audit diffs, dyn inventory, 0 ls-tree, and batch speed pass"
}

test_S2_negative_guard_fs_and_git_fault_matrix() {
  local case_dir="$TMP/neg" sub cdir out rc
  mkdir -p "$case_dir"

  assert_all_tools_fail() {  # <label> <dir> <allow_refcheck_ok>
    local label=$1 dir=$2
    fm_shard_assert_fail "$label (loader)" "" "$PY_BIN" "$REG_BIN" dump --root "$dir"
    fm_shard_assert_fail "$label (lint)" "" "$LINT" --root "$dir" --mode enforce
    fm_shard_assert_fail "$label (sites)" "" "$PY_BIN" "$SITES" --root "$dir"
    fm_shard_assert_fail "$label (metrics)" "" "$METRICS" --log "$TMP/empty.jsonl" --registry "$dir/docs/guards/registry"
    fm_shard_assert_fail "$label (refcheck)" "" "$REFCHECK" --root "$dir"
  }
  : >"$TMP/empty.jsonl"

  # 1. Duplicate JSON keys & NaN (DP-reg-strict-json).
  for sub in dupkey nan malformed; do
    cdir="$case_dir/$sub"; fm_shard_seed_guard_repo "$cdir" sharded
    case "$sub" in
      dupkey) printf '{"id":"g-soft","id":"g-soft","tier":"C","harm":"reversible"}\n' >"$cdir/docs/guards/registry/g-soft.json" ;;
      nan) printf '{"id":"g-soft","tier":"C","harm":"reversible","budget":NaN}\n' >"$cdir/docs/guards/registry/g-soft.json" ;;
      malformed) printf '{broken\n' >"$cdir/docs/guards/registry/g-soft.json" ;;
    esac
    assert_all_tools_fail "strict-json-$sub" "$cdir"
  done

  # 2. Split-brain (DP-reg-fs-split-brain).
  cdir="$case_dir/split"; fm_shard_seed_guard_repo "$cdir" sharded
  printf '{"schema_version":1,"guards":[]}\n' >"$cdir/docs/guards/registry.json"
  assert_all_tools_fail "fs-split-brain" "$cdir"

  # 3. Symlinks: dir, _meta.json, shard file, ancestor dir (DP-reg-fs-symlink / Note 1).
  local ext="$case_dir/ext.json"; printf '{"id":"g-soft","tier":"C","harm":"reversible"}\n' >"$ext"
  for sub in dir meta shard ancestor; do
    cdir="$case_dir/sym-$sub"; fm_shard_seed_guard_repo "$cdir" sharded
    case "$sub" in
      dir) mv "$cdir/docs/guards/registry" "$case_dir/reg-t-$sub"; ln -s "$case_dir/reg-t-$sub" "$cdir/docs/guards/registry" ;;
      meta) mv "$cdir/docs/guards/registry/_meta.json" "$case_dir/meta-t-$sub"; ln -s "$case_dir/meta-t-$sub" "$cdir/docs/guards/registry/_meta.json" ;;
      shard) rm "$cdir/docs/guards/registry/g-soft.json"; ln -s "$ext" "$cdir/docs/guards/registry/g-soft.json" ;;
      ancestor) mv "$cdir/docs/guards" "$case_dir/gdir-t-$sub"; ln -s "$case_dir/gdir-t-$sub" "$cdir/docs/guards" ;;
    esac
    assert_all_tools_fail "fs-symlink-$sub" "$cdir"
  done

  # 4. Empty dir, missing _meta.json, zero shard files, smuggled _meta keys, schema_version 99 (DP-reg-fs-empty-or-meta / Note 1 & 2).
  for sub in empty-dir no-meta zero-shards meta-guards meta-baa schema-99; do
    cdir="$case_dir/$sub"; fm_shard_seed_guard_repo "$cdir" sharded
    case "$sub" in
      empty-dir) rm -f "$cdir/docs/guards/registry/"*.json ;;
      no-meta) rm -f "$cdir/docs/guards/registry/_meta.json" ;;
      zero-shards) rm -f "$cdir/docs/guards/registry/g-strict.json" "$cdir/docs/guards/registry/g-soft.json" ;;
      meta-guards) printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[],"guards":[]}\n' >"$cdir/docs/guards/registry/_meta.json" ;;
      meta-baa) printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[],"beyond_audit_active":[]}\n' >"$cdir/docs/guards/registry/_meta.json" ;;
      schema-99) printf '{"schema_version":99,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[]}\n' >"$cdir/docs/guards/registry/_meta.json" ;;
    esac
    assert_all_tools_fail "empty-or-meta-$sub" "$cdir"
  done

  # 5. Stem mismatch, leading _, uppercase stem, stray file, nested dir, non-bool beyond_audit, dup id (Note 1 & 2).
  for sub in stem-mismatch leading-us uppercase stray subdir nonbool-ba; do
    cdir="$case_dir/$sub"; fm_shard_seed_guard_repo "$cdir" sharded
    case "$sub" in
      stem-mismatch) printf '{"id":"other","tier":"C","harm":"reversible"}\n' >"$cdir/docs/guards/registry/g-soft.json" ;;
      leading-us) printf '{"id":"_bad","tier":"C","harm":"reversible"}\n' >"$cdir/docs/guards/registry/_bad.json" ;;
      uppercase) printf '{"id":"BadGuard","tier":"C","harm":"reversible"}\n' >"$cdir/docs/guards/registry/BadGuard.json" ;;
      stray) printf 'junk\n' >"$cdir/docs/guards/registry/readme.txt" ;;
      subdir) mkdir -p "$cdir/docs/guards/registry/sub" ;;
      nonbool-ba) printf '{"id":"g-soft","tier":"C","harm":"reversible","beyond_audit":"yes"}\n' >"$cdir/docs/guards/registry/g-soft.json" ;;
    esac
    assert_all_tools_fail "shard-shape-$sub" "$cdir"
  done

  # Control-char filename stem & exact duplicate monolith id (DP-reg-fs-dup-id / Note 2).
  "$PY_BIN" - "$ROOT" "$case_dir/ctrl" <<'PY' || fail "control-char / exact dup checks failed"
import json, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "bin"))
import fm_guard_registry as gr
cdir = Path(sys.argv[2])
(cdir / "docs/guards/registry").mkdir(parents=True)
(cdir / "docs/guards/registry/_meta.json").write_text('{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[]}')
(cdir / "docs/guards/registry/bad\nid.json").write_text('{"id":"bad\\nid","tier":"C","harm":"reversible"}')
for fn in (gr.load_guard_registry,):
    try:
        fn(cdir)
        raise AssertionError("control-char filename should fail")
    except gr.RegistryError as e:
        assert e.code == "INVALID_ID", e.code
mono = Path(sys.argv[2] + "-mono")
(mono / "docs/guards").mkdir(parents=True)
for pair in ([{"id": "d1"}, {"id": "d1"}], [{"id": "Foo"}, {"id": "foo"}]):
    (mono / "docs/guards/registry.json").write_text(json.dumps({"schema_version": 1, "guards": pair}))
    try:
        gr.load_guard_registry(mono, allow_monolith_duplicates=False)
        raise AssertionError(f"monolith duplicate should fail: {pair}")
    except gr.RegistryError as e:
        assert e.code == "DUPLICATE_ID", e.code
PY

  # 6. chmod 000 unreadable shard & _meta.json (DP-reg-fs-unreadable).
  if [ "$(id -u)" -ne 0 ]; then
    for sub in meta shard; do
      cdir="$case_dir/chmod-$sub"; fm_shard_seed_guard_repo "$cdir" sharded
      targ="$cdir/docs/guards/registry/g-soft.json"
      [ "$sub" = meta ] && targ="$cdir/docs/guards/registry/_meta.json"
      chmod 000 "$targ"
      assert_all_tools_fail "chmod-$sub" "$cdir"
      chmod 644 "$targ"
    done
  fi

  # 7. Git-tree faults: 120000 symlink, 160000 gitlink, nested subtree, split-brain, no-meta, meta-guards/baa, stem-mismatch (DP-reg-git-* / Note 1).
  for sub in mode-120000 mode-160000 subtree split-brain no-meta meta-guards meta-baa stem-mismatch; do
    cdir="$case_dir/git-$sub"; fm_shard_seed_guard_repo "$cdir" sharded; fm_shard_git_init "$cdir" "base"
    case "$sub" in
      mode-120000) fm_shard_commit_special "$cdir" 120000 "docs/guards/registry/sym.json" "sym" ;;
      mode-160000) fm_shard_commit_special "$cdir" 160000 "docs/guards/registry/submod" "gitlink" ;;
      subtree) mkdir -p "$cdir/docs/guards/registry/sub"; printf '{"id":"x"}\n' >"$cdir/docs/guards/registry/sub/x.json"; git -C "$cdir" add . && git -C "$cdir" commit -qm "sub" ;;
      split-brain) printf '{"schema_version":1,"guards":[]}\n' >"$cdir/docs/guards/registry.json"; git -C "$cdir" add . && git -C "$cdir" commit -qm "split" ;;
      no-meta) git -C "$cdir" rm -q docs/guards/registry/_meta.json && git -C "$cdir" commit -qm "no-meta" ;;
      meta-guards) printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[],"guards":[]}\n' >"$cdir/docs/guards/registry/_meta.json"; git -C "$cdir" commit -qam "meta" ;;
      meta-baa) printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[],"beyond_audit_active":[]}\n' >"$cdir/docs/guards/registry/_meta.json"; git -C "$cdir" commit -qam "meta-baa" ;;
      stem-mismatch) printf '{"id":"other","tier":"C","harm":"reversible"}\n' >"$cdir/docs/guards/registry/g-soft.json"; git -C "$cdir" commit -qam "stem" ;;
    esac
    local git_prev git_head
    git_prev=$(git -C "$cdir" rev-parse HEAD~1)
    git_head=$(git -C "$cdir" rev-parse HEAD)
    git -C "$cdir" checkout -q "$git_prev"
    rm -rf "$cdir/docs/guards/registry/sub"
    fm_shard_assert_fail "git-$sub-compare-base" "error:" "$PY_BIN" "$REG_BIN" compare-touched --root "$cdir" --base "$git_head"
    fm_shard_assert_fail "git-$sub-lint-touched" "error: touched-registry comparison" "$LINT" --root "$cdir" --mode new-or-touched --base "$git_head"
    fm_shard_assert_fail "git-$sub-readiness" '"ok":false' "$PY_BIN" "$GATE" classify-diff --repo-dir "$cdir" --base "$git_prev" --head "$git_head" --json
  done
  pass "S2 negative FS and Git guard shard fault matrix passes"
}

test_S2_moving_tools_line_ceilings_and_fast_guards_ci() {
  # 1. Moving Python 3.15+ + forward-compatible extra optional field vs schema_version 99.
  local mroot="$TMP/moving"
  fm_shard_seed_guard_repo "$mroot" sharded
  jq '. + {"future_optional_meta": true}' "$mroot/docs/guards/registry/_meta.json" >"$mroot/m.tmp" && mv "$mroot/m.tmp" "$mroot/docs/guards/registry/_meta.json"
  jq '. + {"future_shard_field": {"v": 2}}' "$mroot/docs/guards/registry/g-soft.json" >"$mroot/s.tmp" && mv "$mroot/s.tmp" "$mroot/docs/guards/registry/g-soft.json"
  "$PY_BIN" "$REG_BIN" dump --root "$mroot" | jq -e '.guards | length == 2' >/dev/null || fail "moving python forward-compat dump failed"

  # 2. Line ceilings & Note 2 size-guard sensor verification.
  "$PY_BIN" - "$ROOT" <<'PY' || fail "line ceiling check failed"
import sys
from pathlib import Path
root = Path(sys.argv[1])
def lines(p): return sum(1 for _ in (root / p).open(encoding="utf-8"))
for p, cap in [("bin/fm_guard_registry.py", 800), ("bin/fm-skill-triggers.mjs", 800), ("bin/fm-skill-index.mjs", 779),
               ("bin/fm-guard-readiness.py", 4150), ("tests/fm-guard-registry-sharding.test.sh", 1000), ("tests/fm-trigger-registry-sharding.test.sh", 1000)]:
    n = lines(p)
    assert n <= cap, f"{p}: {n} > {cap}"
PY

  local pad_repo="$TMP/pad-size" pad_out
  mkdir -p "$pad_repo/bin" "$pad_repo/tests"
  cp "$ROOT/bin/fm-test-size-guard.sh" "$pad_repo/bin/" && chmod +x "$pad_repo/bin/fm-test-size-guard.sh"
  "$PY_BIN" -c 'print("#!/usr/bin/env bash\n" + "\n".join(f": # {i}" for i in range(1005)))' >"$pad_repo/tests/fm-pad.test.sh"
  pad_out=$(bash "$pad_repo/bin/fm-test-size-guard.sh" --root "$pad_repo")
  printf '%s\n' "$pad_out" | grep -q 'over=1 ' || fail "padded test >1000L must trip fm-test-size-guard: $pad_out"

  # 3. bin/fm-fast-guards.sh --ci validates executable bin/fm_guard_registry.py (RC-F-fast-guards-ci-deps).
  local fg_repo="$TMP/fg-ci" out rc=0
  mkdir -p "$fg_repo/bin" "$fg_repo/tests"
  cp "$ROOT/bin/fm-fast-guards.sh" "$fg_repo/bin/"
  for dep in bin/fm-pr-guards.sh bin/fm-test-run.sh bin/fm-doc-audience-check.sh bin/fm-test-size-guard.sh \
             bin/fm-size-ratchet.py bin/fm_size_ratchet_baseline.py \
             bin/fm-guard-refcheck.sh bin/fm-sweep-config-lint.py bin/fm-defaults-lint.py bin/fm-correct-lint.py \
             bin/fm-guard-lint.sh bin/fm_guard_registry.py; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$fg_repo/$dep"
    chmod +x "$fg_repo/$dep"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' >"$fg_repo/tests/fm-test-run-splits.test.sh"
  chmod +x "$fg_repo/tests/fm-test-run-splits.test.sh"
  fm_shard_git_init "$fg_repo" "fg-init"
  out=$(bash "$fg_repo/bin/fm-fast-guards.sh" --ci --root "$fg_repo" --base HEAD 2>&1) || fail "fm-fast-guards --ci green check failed: $out"
  chmod 644 "$fg_repo/bin/fm_guard_registry.py"
  out=$(bash "$fg_repo/bin/fm-fast-guards.sh" --ci --root "$fg_repo" --base HEAD 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-fast-guards --ci must fail on non-exec fm_guard_registry.py: $out"
  assert_contains "$out" 'bin/fm_guard_registry.py' "fm-fast-guards --ci non-exec must name fm_guard_registry.py"
  rm "$fg_repo/bin/fm_guard_registry.py"
  rc=0; out=$(bash "$fg_repo/bin/fm-fast-guards.sh" --ci --root "$fg_repo" --base HEAD 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-fast-guards --ci must fail on missing fm_guard_registry.py: $out"
  assert_contains "$out" 'bin/fm_guard_registry.py' "fm-fast-guards --ci missing must name fm_guard_registry.py"
  pass "S2 moving tools, line ceilings, padded size-guard sensor, and fm-fast-guards --ci checks pass"
}

test_S1_live_sharded_guard_parity_and_merge_tree
test_S2_cutover_continuity_dyn_inv_and_zero_diff_perf
test_S2_negative_guard_fs_and_git_fault_matrix
test_S2_moving_tools_line_ceilings_and_fast_guards_ci
printf 'ok - fm-guard-registry-sharding\n'
