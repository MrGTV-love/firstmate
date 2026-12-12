# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-guard-lint.test.sh.

fixture() {
  local dir="$TMP/$1"
  mkdir -p "$dir/docs/guards" "$dir/bin" "$dir/tests"
  : >"$dir/bin/gguard.sh"
  : >"$dir/tests/gguard.test.sh"
  printf 'fm_guard_event() { :; }\n' >"$dir/bin/gguard-instrumented.sh"
  cat >"$dir/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"system":"firstmate","audited":1,"excluded":[],
 "guards":[{"id":"gguard","owner":"bin/gguard.sh","invariant":"a fixture invariant",
   "layer":"runtime-block","source":"a fixture source","trigger":"a fixture trigger",
   "decision":"deny","fail_direction":"closed","remedy":"bin/gguard.sh --clear <id>",
   "budget":1,"telemetry":"state/guard-events.jsonl","test":"tests/gguard.test.sh",
   "tier":"C","harm":"reversible","exemptions":[]}]}
JSON
  printf '{"schema_version":1,"allowed":[]}\n' >"$dir/docs/guards/lint-allowlist.json"
  printf '[]\n' >"$dir/docs/guards/retired.json"
  printf '%s\n' "$dir"
}

# mutate <root> <jq-filter> -> rewrites the registry through the filter.
mutate() {
  local dir=$1 filter=$2 tmp
  tmp="$dir/reg.tmp"
  jq "$filter" "$dir/docs/guards/registry.json" >"$tmp" || fail "jq filter failed: $filter"
  mv "$tmp" "$dir/docs/guards/registry.json"
}

run_lint() {  # <root> [extra args...]
  local dir=$1; shift
  "$LINT" --root "$dir" --mode enforce "$@" 2>&1
}

assert_fails_with() {  # <label> <root> <rule>
  local label=$1 dir=$2 rule=$3 out
  out=$(run_lint "$dir") && fail "$label: expected failure"
  printf '%s\n' "$out" | grep -q "^VIOLATION $rule " \
    || fail "$label: expected VIOLATION $rule, got: $out"
  pass "$label"
}

assert_clean() {  # <label> <root>
  local label=$1 dir=$2 out
  out=$(run_lint "$dir") || fail "$label: expected clean exit, got: $out"
  printf '%s\n' "$out" | grep -q '^VIOLATION ' && fail "$label: unexpected violation: $out"
  pass "$label"
}

fm_shard_py_bin() { if [ -x /opt/homebrew/bin/python3 ]; then printf '/opt/homebrew/bin/python3\n'; else command -v python3; fi; }
fm_shard_git_init() {
  local dir=$1 msg=${2:-init}
  git -C "$dir" init -q -b main && git -C "$dir" config user.name test && git -C "$dir" config user.email t@example.invalid
  git -C "$dir" add -A && git -C "$dir" commit -q -m "$msg"
}
fm_shard_assert_fail() {
  local label=$1 needle=$2 rc=0 out; shift 2
  out=$("$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "$label: expected non-zero exit, got rc=0: $out"
  [ -z "$needle" ] || printf '%s\n' "$out" | grep -qF -- "$needle" || fail "$label: expected '$needle', got: $out"
}
fm_shard_commit_special() {
  local repo=$1 mode=$2 rel=$3 msg=$4 oid
  if [ "$mode" = 120000 ]; then oid=$(printf '/tmp/ext' | git -C "$repo" hash-object -w --stdin); else oid=$(git -C "$repo" rev-parse HEAD); fi
  git -C "$repo" update-index --add --cacheinfo "$mode,$oid,$rel"
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m "$msg"
}
fm_shard_seed_tool_copy() {
  local src=$1 dst=$2
  mkdir -p "$dst/bin" "$dst/docs" "$dst/.agents/skills"
  cp -R "$src/bin/"* "$dst/bin/" && cp -R "$src/docs/guards" "$src/docs/defaults" "$dst/docs/"
  cp -R "$src/.agents/skills/agent-skill-trigger-index" "$dst/.agents/skills/"
  cp "$src/AGENTS.md" "$src/CLAUDE.md" "$dst/" && { [ ! -f "$src/.no-mistakes.yaml" ] || cp "$src/.no-mistakes.yaml" "$dst/"; }
}
