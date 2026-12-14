#!/usr/bin/env bash
# Behavior and fault-discrimination tests for bin/fm-preflight.sh,
# bin/fm-lint.sh + bin/fm-lint-cache.pl transitive blob caching and fallback,
# Rule S3 fragile site-marker rejection, single-scan bin/fm-pr-guards.sh,
# and bin/fm-prepush-check.sh lint-closure receipt reuse.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset CI GITHUB_ACTIONS FM_LINT_CACHE_DIR FM_LINT_ALLOW_CI_CACHE FM_LINT_READONLY_CACHE_DIR
unset FM_LINT_SHELLCHECK_SHA256 FM_PREPUSH_NO_CLOSURE_CACHE FM_TASK_ID
unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-preflight)
PREFLIGHT="$ROOT/bin/fm-preflight.sh"

gitc() {
  local dir=$1
  shift
  git -C "$dir" -c user.name=fixture -c user.email=fixture@example.invalid "$@"
}

# Build a disposable git repo seeded with the required scripts and minimal clean guard registry.
make_preflight_repo() {
  local dir=$1
  mkdir -p "$dir/bin/backends" "$dir/tests" "$dir/docs/guards" "$dir/docs/defaults" "$dir/.github/workflows"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/backends/stub.sh"
  chmod +x "$dir/bin/backends/stub.sh"
  printf 'name: CI\non: push\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo ok\n' > "$dir/.github/workflows/ci.yml"
  local f
  for f in \
    fm-preflight.sh \
    fm-lint.sh \
    fm-lint-cache.pl \
    fm-lint-workflows.sh \
    fm-tools-lib.sh \
    fm-tool.sh \
    fm-tools.tsv \
    fm-timeout-lib.sh \
    fm-test-fixed-waits.py \
    fm-guard-sites.py \
    fm-guard-lint.sh \
    fm-guard-registry-lib.sh fm-guard-refcheck.sh fm-guard-event.sh fm-pr-guards.sh fm-fast-guards.sh fm-prepush-check.sh \
    fm-test-size-guard.sh fm-size-ratchet.py fm-sweep-config-lint.py fm-defaults-lint.py fm-correct-lint.py
  do [ -e "$ROOT/bin/$f" ] && cp -p "$ROOT/bin/$f" "$dir/bin/$f"; done
  fm_test_copy_py_modules "$dir/bin"
  cat > "$dir/bin/sample-guard.sh" <<'SH'
#!/usr/bin/env bash
sample_check() {
  if [ "${1:-}" = "bad" ]; then
    echo "REFUSED: sample-guard-blocked-input" >&2
    return 1
  fi
  return 0
}
SH
  chmod +x "$dir/bin/sample-guard.sh"
  cat > "$dir/tests/sample-guard.test.sh" <<'SH'
#!/usr/bin/env bash
# sample-guard
. "$(dirname "${BASH_SOURCE[0]}")/../bin/sample-guard.sh"
sample_check ok
SH
  chmod +x "$dir/tests/sample-guard.test.sh"
  cat > "$dir/docs/guards/registry.json" <<'JSON'
{"audited":1,"beyond_audit_active":[],"beyond_audit_retired":[],"excluded":[],"guards":[{
  "id":"sample-guard","layer":"runtime-block","owner":"bin/sample-guard.sh",
  "invariant":"sample guard rejects bad input deterministically","source":"CLI argument $1","trigger":"$1 equals bad",
  "decision":"deny","fail_direction":"closed","remedy":"Run `bin/sample-guard.sh ok` with valid input",
  "budget":1,"test":"tests/sample-guard.test.sh","telemetry":"stderr","instrumented":false,
  "sites":[{"file":"bin/sample-guard.sh","match":"REFUSED: sample-guard-blocked-input"}]
}]}
JSON
  python3 - "$dir" <<'PY'
import json, subprocess, sys
d = sys.argv[1]
s = json.loads(subprocess.check_output([sys.executable, f"{d}/bin/fm-guard-sites.py", "--root", d]))
allow = [{"id": r["key"], "rule": "S1"} for r in s.get("sites", []) if r.get("entry") is None]
json.dump({"schema_version": 2, "allowed": allow}, open(f"{d}/docs/guards/lint-allowlist.json", "w"), indent=2)
PY
  cat > "$dir/bin/fm-cpu-pass.sh" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  if [ "$1" = "--" ]; then shift; exec "$@"; fi
  shift
done
exit 2
SH
  chmod +x "$dir/bin/fm-cpu-pass.sh"
  printf '[]\n' > "$dir/docs/guards/retired.json"
  printf '{"schema_version":1,"defaults":[]}\n' > "$dir/docs/defaults/registry.json"
  printf '# Fixture\n' > "$dir/README.md"
  printf '# Agents\n' > "$dir/AGENTS.md"
  printf '__pycache__/\n' > "$dir/.gitignore"
  gitc "$dir" init -q -b main
  gitc "$dir" add -A
  python3 "$dir/bin/fm-size-ratchet.py" refresh-baseline --root "$dir" >/dev/null 2>&1 || true
  gitc "$dir" remote add origin "https://example.invalid/owner/repo.git"
  gitc "$dir" add -A
  gitc "$dir" commit -qm "base"
  gitc "$dir" update-ref refs/remotes/origin/main HEAD
  gitc "$dir" checkout -q -b topic
}

make_stub_tools() {
  local stub_dir=$1 sc_log=$2 al_log=$3
  mkdir -p "$stub_dir"
  cat > "$stub_dir/shellcheck" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--version" ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: 0.12.0\n'
  exit 0
fi
last=""
for arg in "\$@"; do last=\$arg; done
printf '%s\n' "\$last" >> "$sc_log"
if [ -f "\$last" ] && grep -q 'PLANT_SC_DEFECT' "\$last" 2>/dev/null; then
  printf 'In %s line 1:\nSC2086: planted defect\n' "\$last"
  exit 1
fi
exit 0
EOF
  cat > "$stub_dir/actionlint" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-version" ] || [ "\${1:-}" = "--version" ]; then
  printf '1.7.12\n'
  exit 0
fi
printf 'actionlint\n' >> "$al_log"
exit 0
EOF
  chmod +x "$stub_dir/shellcheck" "$stub_dir/actionlint"
}

wire_stub_tools_into_repo() {
  local dir=$1 stub_dir=$2 sha_counter=$3
  cat > "$dir/bin/fm-tools-lib.sh" <<EOF
#!/usr/bin/env bash
fm_tools_file() { printf '%s/bin/fm-tools.tsv\n' "$dir"; }
fm_tool_retired() { :; }
fm_tool_path() {
  case "\$1" in
    shellcheck) printf '%s/shellcheck\n' "$stub_dir" ;;
    actionlint) printf '%s/actionlint\n' "$stub_dir" ;;
    *) return 1 ;;
  esac
}
fm_tool_path_version() {
  case "\$1" in
    *shellcheck) printf '0.12.0\n' ;;
    *actionlint) printf '1.7.12\n' ;;
    *) printf '0.0.0\n' ;;
  esac
}
fm_lint_compute_tool_sha256() {
  printf '1\n' >> "$sha_counter"
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "\$1"
}
EOF
}

# R1 (C1, D1, D2, D3): Transitive blob cache, single tool-hash per run, ~500 KB nested-$(...) parity,
# --bounded-static heredoc-aware parity, corrupt .deps/.passed recovery, read-only XDG fallback chain,
# linked-worktree read-only graceful degradation, CI gating, hermetic FM_LINT_CACHE_DIR, and runtime-unknown refusal.
test_lint_blob_cache_and_git_fallback() {
  local sub="$TMP_ROOT/r1" repo="$TMP_ROOT/r1/repo" stubs="$TMP_ROOT/r1/stubs"
  local sc_log="$TMP_ROOT/r1/sc.log" al_log="$TMP_ROOT/r1/al.log" sha_cnt="$TMP_ROOT/r1/sha.cnt"
  local out rc calls
  mkdir -p "$sub"
  make_preflight_repo "$repo"
  make_stub_tools "$stubs" "$sc_log" "$al_log"
  wire_stub_tools_into_repo "$repo" "$stubs" "$sha_cnt"

  cat > "$repo/bin/lib-leaf.sh" <<'SH'
#!/usr/bin/env bash
leaf_val() { printf 'v1\n'; }
SH
  cat > "$repo/bin/lib-mid.sh" <<'SH'
#!/usr/bin/env bash
# shellcheck source=bin/lib-leaf.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-leaf.sh"
mid_val() { leaf_val; }
SH
  cat > "$repo/bin/caller-one.sh" <<'SH'
#!/usr/bin/env bash
# shellcheck source=bin/lib-mid.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-mid.sh"
cat <<'INERT_HEREDOC'
# shellcheck source=bin/should-never-match.sh
INERT_HEREDOC
mid_val
SH
  cat > "$repo/bin/should-never-match.sh" <<'SH'
#!/usr/bin/env bash
printf 'inert\n'
SH
  chmod +x "$repo/bin/lib-leaf.sh" "$repo/bin/lib-mid.sh" "$repo/bin/caller-one.sh" "$repo/bin/should-never-match.sh"
  gitc "$repo" add -A
  gitc "$repo" commit -qm "seed chain"

  # 1. Differential parity for --bounded-static heredoc-aware, quote-aware, and mid-word-# $(...) directive scan:
  cat > "$repo/bin/caller-quoted-hd.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '<<EOF'
printf "%s\n" "<<EOF2"
value="$(printf '%s' abc#def)"
commented="$(printf '%s' ok # real comment with ) inside
)"
printf '%s%s\n' "$value" "$commented"
# shellcheck source=bin/lib-mid.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-mid.sh"
SH
  chmod +x "$repo/bin/caller-quoted-hd.sh"; gitc "$repo" add bin/caller-quoted-hd.sh; gitc "$repo" commit -qm "add caller-quoted-hd"
  local sel
  sel=$(printf 'bin/should-never-match.sh\0' | perl "$repo/bin/fm-lint-cache.pl" select "$repo" --bounded-static | tr '\0' '\n')
  assert_equals "bin/should-never-match.sh" "$sel" "heredoc # shellcheck source= must not match --bounded-static"
  sel=$(printf 'bin/lib-mid.sh\0' | perl "$repo/bin/fm-lint-cache.pl" select "$repo" --bounded-static | tr '\0' '\n' | paste -sd ',' -)
  assert_equals "bin/caller-one.sh,bin/caller-quoted-hd.sh,bin/lib-mid.sh" "$sel" "--bounded-static must preserve directives after quoted <<EOF and abc#def in \"\$(...)\""
  gitc "$repo" rm -q bin/caller-quoted-hd.sh; gitc "$repo" commit -qm "remove caller-quoted-hd"

  # 2. ~500 KB script with nested $(...) command substitutions parses dependencies identically and cleanly.
  python3 - "$repo/bin/heavy-nested.sh" <<'PY'
import sys
p = sys.argv[1]
lines = ["#!/usr/bin/env bash", "# shellcheck source=bin/lib-leaf.sh", '. "$(dirname "${BASH_SOURCE[0]}")/lib-leaf.sh"']
chunk = 'x=$(printf "%s" "$(printf "%s" "$(printf "%s" "nested-word-token-alpha-beta-gamma-delta")")")'
while sum(len(x) + 1 for x in lines) < 500_000:
    lines.append(chunk)
open(p, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
  chmod +x "$repo/bin/heavy-nested.sh"
  sel=$(printf 'bin/lib-leaf.sh\0' | perl "$repo/bin/fm-lint-cache.pl" select "$repo" | tr '\0' '\n')
  assert_contains "$sel" "bin/heavy-nested.sh" "500 KB nested-\$(...) script must preserve transitive source discovery"
  rm -f "$repo/bin/heavy-nested.sh"

  # 3. Cold vs warm --changed-base with writable XDG_CACHE_HOME: tool binary hashed once per run, 0 ShellChecks on warm rerun.
  local xdg="$sub/xdg-rw"
  mkdir -p "$xdg"
  : > "$sc_log"; : > "$sha_cnt"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 --changed-base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "cold --changed-base must pass: $out"
  calls=$(wc -l < "$sc_log" | tr -d ' ')
  [ "$calls" -ge 4 ] || fail "cold run expected >=4 ShellCheck calls, got $calls"
  assert_equals "1" "$(wc -l < "$sha_cnt" | tr -d ' ')" "ShellCheck binary must be hashed once per fm-lint.sh invocation"

  : > "$sc_log"; : > "$sha_cnt"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 --changed-base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "warm --changed-base must pass: $out"
  assert_equals "0" "$(wc -l < "$sc_log" | tr -d ' ')" "warm --changed-base must invoke ShellCheck 0 times"
  assert_contains "$out" "cache hit bin/caller-one.sh" "warm run must report cache hit"

  # 4. Transitive sourced blob invalidation (D1): mutating bin/lib-leaf.sh invalidates bin/caller-one.sh (2 hops away).
  printf '# leaf comment edit\n' >> "$repo/bin/lib-leaf.sh"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "caller recheck after transitive leaf edit must pass: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "mutating transitive leaf library must invalidate caller cache (D1)"
  assert_not_contains "$out" "cache hit bin/caller-one.sh" "mutated transitive closure must not hit stale cache"

  # 5. Corrupt .deps (both truncated AND structurally intact 5-line damaged edge payload!) and .passed files (D3) fail-safe to cold analysis!
  local f
  for f in "$xdg"/firstmate/lint/deps-v1/*.deps; do
    [ -f "$f" ] && python3 -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.write_bytes(p.read_bytes().replace(b"bin/lib-mid.sh", b"bin/lib-mid.s"))' "$f"
  done
  rm -f "$xdg"/firstmate/lint/*.passed
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "5-line damaged-payload .deps must recover via cold run: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "damaged .deps cold run must invoke ShellCheck"
  printf '# mid edit after damaged deps recovery\n' >> "$repo/bin/lib-mid.sh"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "caller recheck after damaged-deps healing must pass: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "damaged .deps payload must not poison transitive invalidation (D3)"
  # Append trailing corrupt bytes AFTER a valid first line "$key\n" in .passed (F1): must reject and run cold!
  for f in "$xdg"/firstmate/lint/*.passed; do
    [ -f "$f" ] && printf 'TRAILING_DAMAGED_BYTES\n' >> "$f"
  done
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "trailing-garbage .passed on writable path must recover via cold run: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "trailing-garbage writable .passed must never hit cache (F1)"
  assert_not_contains "$out" "cache hit bin/caller-one.sh" "trailing-garbage writable .passed must run cold"
  for f in "$xdg"/firstmate/lint/deps-v1/*.deps "$xdg"/firstmate/lint/*.passed; do
    [ -f "$f" ] && printf 'CORRUPT_TRUNCATED\n' > "$f"
  done
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "truncated .deps/.passed must recover cleanly via cold run: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "corrupt .passed record must never be accepted as cache hit (D3)"
  assert_not_contains "$out" "cache hit bin/caller-one.sh" "corrupt .passed record must run cold"

  # Concurrent deps-v1 writers must succeed without corrupting cache.
  rm -rf "$xdg/firstmate/lint/deps-v1"
  (XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh >/dev/null 2>&1) &
  local p1=$!
  (XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh >/dev/null 2>&1) &
  local p2=$!
  wait "$p1" || fail "concurrent writer 1 failed"
  wait "$p2" || fail "concurrent writer 2 failed"

  # 6. Read-only XDG_CACHE_HOME (Seatbelt worker simulation, D2):
  # (a) With empty read-only XDG, falls back to <git-common-dir>/fm-cache/shellcheck and hits cache on pass 2!
  local xdg_ro="$sub/xdg-ro"
  mkdir -p "$xdg_ro"
  chmod 500 "$xdg_ro"
  rm -rf "$repo/.git/fm-cache"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg_ro" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/lib-mid.sh 2>&1); rc=$?
  expect_code 0 "$rc" "pass 1 under read-only XDG_CACHE_HOME must pass: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "pass 1 under read-only XDG must run cold"
  [ -d "$repo/.git/fm-cache/shellcheck" ] || fail "expected fallback cache at .git/fm-cache/shellcheck (D2)"

  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg_ro" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/lib-mid.sh 2>&1); rc=$?
  expect_code 0 "$rc" "pass 2 under read-only XDG_CACHE_HOME must pass: $out"
  assert_equals "0" "$(wc -l < "$sc_log" | tr -d ' ')" "pass 2 under read-only XDG must hit .git/fm-cache/shellcheck (D2)"
  assert_contains "$out" "cache hit bin/lib-mid.sh" "pass 2 must report cache hit from .git/fm-cache/shellcheck"

  # (b) Warm read-only XDG host cache is reused read-only when valid, and rejected cold if trailing bytes corrupt .passed (F1)!
  rm -rf "$repo/.git/fm-cache"
  chmod 500 "$xdg/firstmate/lint"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  chmod 700 "$xdg/firstmate/lint"
  expect_code 0 "$rc" "read-only warm host cache lookup must pass: $out"
  assert_equals "0" "$(wc -l < "$sc_log" | tr -d ' ')" "read-only warm host cache must satisfy hit via FM_LINT_READONLY_CACHE_DIR"
  for f in "$xdg"/firstmate/lint/*.passed; do
    [ -f "$f" ] && printf 'RO_TRAILING_CORRUPT\n' >> "$f"
  done
  rm -rf "$repo/.git/fm-cache"
  chmod 500 "$xdg/firstmate/lint"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  chmod 700 "$xdg/firstmate/lint"
  expect_code 0 "$rc" "trailing-garbage read-only .passed must recover via cold fallback: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "trailing-garbage read-only .passed must never hit cache (F1)"

  # 7. Linked worktree with BOTH XDG_CACHE_HOME and <git-common-dir>/<git-dir> read-only degrades gracefully to cold run.
  local linked="$sub/linked-wt"
  gitc "$repo" worktree add -q -b linked-topic "$linked" HEAD
  wire_stub_tools_into_repo "$linked" "$stubs" "$sha_cnt"
  rm -rf "$repo/.git/fm-cache"
  chmod 500 "$repo/.git" "$repo/.git/worktrees" "$repo/.git/worktrees/linked-wt"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg_ro" FM_LINT_SLOT_DIR=off "$linked/bin/fm-lint.sh" --jobs 1 bin/lib-leaf.sh 2>&1); rc=$?
  chmod 700 "$repo/.git/worktrees/linked-wt" "$repo/.git/worktrees" "$repo/.git"
  expect_code 0 "$rc" "linked worktree with read-only git-common-dir and git-dir must degrade gracefully to cold lint: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "unwritable fallback chain must run cold analysis"

  # 8. Hermetic explicit FM_LINT_CACHE_DIR and CI=true cache gating + unresolved runtime source refusal.
  rm -rf "$repo/.git/fm-cache"
  local custom_cache="$sub/custom-cache"
  : > "$sc_log"
  out=$(XDG_CACHE_HOME="$xdg" FM_LINT_CACHE_DIR="$custom_cache" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "custom FM_LINT_CACHE_DIR run must pass: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "explicit FM_LINT_CACHE_DIR must not leak hits from XDG host cache"
  [ ! -d "$repo/.git/fm-cache" ] || fail "explicit FM_LINT_CACHE_DIR must not touch .git/fm-cache"

  : > "$sc_log"
  out=$(CI=true FM_LINT_CACHE_DIR="$custom_cache" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "CI=true run must pass: $out"
  assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "CI=true without FM_LINT_ALLOW_CI_CACHE=1 must bypass cache"

  : > "$sc_log"
  out=$(CI=true FM_LINT_ALLOW_CI_CACHE=1 FM_LINT_CACHE_DIR="$custom_cache" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/caller-one.sh 2>&1); rc=$?
  expect_code 0 "$rc" "CI=true with FM_LINT_ALLOW_CI_CACHE=1 must pass: $out"
  assert_equals "0" "$(wc -l < "$sc_log" | tr -d ' ')" "CI=true with FM_LINT_ALLOW_CI_CACHE=1 must reuse FM_LINT_CACHE_DIR"

  cat > "$repo/bin/runtime-dyn.sh" <<'SH'
#!/usr/bin/env bash
dyn_target=${1:-bin/lib-leaf.sh}
# shellcheck source=bin/lib-leaf.sh
. "$dyn_target"
SH
  chmod +x "$repo/bin/runtime-dyn.sh"
  for attempt in 1 2; do
    : > "$sc_log"
    out=$(FM_LINT_CACHE_DIR="$custom_cache" FM_LINT_SLOT_DIR=off "$repo/bin/fm-lint.sh" --jobs 1 bin/runtime-dyn.sh 2>&1); rc=$?
    expect_code 0 "$rc" "runtime-dyn attempt $attempt must pass: $out"
    assert_equals "1" "$(wc -l < "$sc_log" | tr -d ' ')" "unresolved runtime source must never hit cache (attempt $attempt)"
  done
  chmod 700 "$xdg_ro"
  pass "fm-lint.sh transitive blob cache, single binary hash, 500KB nested parser, .git fallback chain, CI gating, and corruption recovery hold"
}

# R2 (C2, C3, D4, D5): Sub-second working-tree static preflight & Rule S3 fragile site-marker guard.
test_preflight_fast_static_catches() {
  local repo="$TMP_ROOT/r2/repo" out rc prefix
  make_preflight_repo "$repo"

  # 1. Clean baseline passes preflight in both text and --json modes.
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "clean fixture must pass fm-preflight.sh: $out"
  assert_contains "$out" "PREFLIGHT_OK " "clean preflight must emit PREFLIGHT_OK"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main --json 2>&1); rc=$?
  expect_code 0 "$rc" "clean fixture --json must pass: $out"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] is True and len(d["code_closure_sha256"])==64' "$out" \
    || fail "invalid --json output: $out"

  # 2. Uncommitted unmapped refusal site in working tree (S1, D5) is caught before commit!
  cat > "$repo/bin/uncommitted-new.sh" <<'SH'
#!/usr/bin/env bash
echo "REFUSED: unmapped-working-tree-site" >&2
exit 1
SH
  chmod +x "$repo/bin/uncommitted-new.sh"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "uncommitted unmapped refusal site must fail fm-preflight.sh (D5): $out"
  assert_contains "$out" "S1" "preflight must report S1 on unmapped site"
  rm -f "$repo/bin/uncommitted-new.sh"

  # 3. Uncommitted marker cardinality collision (S2) is caught before commit!
  cat >> "$repo/bin/sample-guard.sh" <<'SH'
echo "REFUSED: sample-guard-blocked-input-second" >&2
SH
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "marker count collision must fail fm-preflight.sh: $out"
  assert_contains "$out" "S2" "preflight must report S2 on count mismatch"
  gitc "$repo" checkout -q -- bin/sample-guard.sh

  # 4. Rule S3 fragile site-marker checks across ALL bare prefixes + unkeyed exit 2,
  # plus positive controls (deny("broad-watcher-kill"), keyed exit 2, within-scoped exit 2, untouched legacy in enforce).
  cat > "$repo/bin/legacy-fragile.mjs" <<'JS'
function deny(code) { return { decision: "deny", code }; }
export function check(x) { if (!x) return deny("legacy-code"); return { decision: "allow" }; }
JS
  python3 - "$repo/docs/guards/registry.json" <<'PY'
import json, sys
p = sys.argv[1]
reg = json.load(open(p))
g = dict(reg["guards"][0])
g["id"] = "legacy-fragile-guard"
g["owner"] = "bin/legacy-fragile.mjs"
g["invariant"] = "legacy untouched fragile guard fixture"
g["sites"] = [
    {"file": "bin/legacy-fragile.mjs", "match": 'decision: "deny"'},
    {"file": "bin/legacy-fragile.mjs", "match": 'deny("'}
]
reg["guards"].append(g)
reg["audited"] = 2
json.dump(reg, open(p, "w"), indent=2)
PY
  gitc "$repo" add -A
  gitc "$repo" commit -qm "add legacy guard on base"
  gitc "$repo" update-ref refs/remotes/origin/main HEAD

  # Untouched legacy fragile guard MUST pass enforce mode AND new-or-touched mode!
  out=$("$repo/bin/fm-guard-lint.sh" --root "$repo" --mode enforce --counts 2>&1); rc=$?
  expect_code 0 "$rc" "untouched legacy fragile guard must pass enforce mode: $out"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "untouched legacy fragile guard must pass preflight against base: $out"

  # Touching a guard with EVERY S3 bare prefix or unkeyed exit 2 MUST fail with S3 (D4)!
  cat > "$repo/bin/touched-policy-hook.sh" <<'SH'
#!/usr/bin/env bash
deny() { echo "REFUSED: $1" >&2; }
refuse() { echo "REFUSED: $1" >&2; }
fail() { echo "REFUSED: $1" >&2; }
die() { echo "REFUSED: $1" >&2; }
block_stop() { echo "REFUSED: $1" >&2; }
error() { echo "REFUSED: $1" >&2; }
record() { "$DIR/fm-guard-event.sh" g1 "$1"; }
if [ "${1:-}" = "hook" ]; then
  exit 2
fi
SH
  chmod +x "$repo/bin/touched-policy-hook.sh"
  for prefix in 'deny(' 'deny("' 'refuse(' 'refuse("' 'fail(' 'die(' 'block_stop(' 'error(' 'record(' 'exit 2'; do
    cat > "$repo/bin/s3-probe-hook.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "x" ]; then
  ${prefix}
fi
SH
    if [ "$prefix" != "exit 2" ]; then
      cat > "$repo/bin/s3-probe-hook.mjs" <<JS
function deny(c){return c;} function refuse(c){return c;} function fail(c){return c;}
function die(c){return c;} function block_stop(c){return c;} function error(c){return c;} function record(c){return c;}
export function run() { return ${prefix}${prefix: -1}" == '"' ? 'rule")' : '"rule")'}; }
JS
    fi
    python3 - "$repo/docs/guards/registry.json" "$prefix" <<'PY'
import json, sys
p, pref = sys.argv[1], sys.argv[2]
reg = json.load(open(p))
reg["guards"] = [g for g in reg["guards"] if g["id"] != "touched-s3-guard"]
g = dict(reg["guards"][0])
g["id"] = "touched-s3-guard"
g["invariant"] = "touched fragile s3 test invariant"
if pref == "exit 2":
    g["owner"] = "bin/touched-policy-hook.sh"
    g["sites"] = [{"file": "bin/touched-policy-hook.sh", "match": "exit 2"},
                  {"file": "bin/touched-policy-hook.sh", "match": 'echo "REFUSED: $1"', "count": 6},
                  {"file": "bin/touched-policy-hook.sh", "match": 'fm-guard-event.sh" g1'}]
else:
    fn = pref.split("(")[0]
    q = '"' if pref.endswith('"') else ""
    open(p + ".mjs_tmp", "w").write(
        f'function {fn}(c) {{ return {{ decision: "deny", c }}; }}\nexport const r = () => {fn}("semantic-rule");\n'
    )
    g["owner"] = "bin/s3-probe.mjs"
    g["sites"] = [
        {"file": "bin/s3-probe.mjs", "match": 'decision: "deny"'},
        {"file": "bin/s3-probe.mjs", "match": pref}
    ]
reg["guards"].append(g)
reg["beyond_audit_active"] = ["touched-s3-guard"]
json.dump(reg, open(p, "w"), indent=2)
PY
    if [ -f "$repo/docs/guards/registry.json.mjs_tmp" ]; then
      mv "$repo/docs/guards/registry.json.mjs_tmp" "$repo/bin/s3-probe.mjs"
    fi
    rm -f "$repo/bin/s3-probe-hook.sh" "$repo/bin/s3-probe-hook.mjs"
    out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
    expect_code 1 "$rc" "fragile marker '$prefix' must fail fm-preflight.sh with S3 (D4): $out"
    assert_contains "$out" "S3" "fragile marker '$prefix' must emit S3 in preflight"
    out=$("$repo/bin/fm-guard-lint.sh" --root "$repo" --mode new-or-touched --base origin/main 2>&1); rc=$?
    expect_code 1 "$rc" "fragile marker '$prefix' must fail fm-guard-lint.sh new-or-touched: $out"
    assert_contains "$out" "VIOLATION S3 touched-s3-guard" "fragile marker '$prefix' must emit VIOLATION S3"
    rm -f "$repo/bin/s3-probe.mjs"
  done

  # Positive controls for S3: semantic anchor deny("semantic-rule"), within-scoped exit 2, and key-anchored exit 2 all PASS!
  cat > "$repo/bin/s3-good.mjs" <<'JS'
function deny(c) { return { decision: "deny", c }; }
export function checkRule() {
  return deny("broad-watcher-kill");
}
JS
  local hook_key
  hook_key=$(python3 "$repo/bin/fm-guard-sites.py" --root "$repo" | python3 -c 'import json,sys; d=json.load(sys.stdin); print([s["key"] for s in d["sites"] if s["file"]=="bin/touched-policy-hook.sh" and s["text"]=="exit 2"][0])')
  python3 - "$repo/docs/guards/registry.json" "$hook_key" <<'PY'
import json, sys
p, hkey = sys.argv[1], sys.argv[2]
reg = json.load(open(p))
reg["guards"] = [g for g in reg["guards"] if g["id"] != "touched-s3-guard"]
g = dict(reg["guards"][0])
g["id"] = "touched-s3-guard"
g["invariant"] = "touched semantic anchor positive control"
g["owner"] = "bin/s3-good.mjs, bin/touched-policy-hook.sh"
g["sites"] = [
    {"file": "bin/s3-good.mjs", "match": 'decision: "deny"'},
    {"file": "bin/s3-good.mjs", "match": 'deny("broad-watcher-kill")'},
    {"file": "bin/touched-policy-hook.sh", "match": "exit 2", "within": '"hook"'},
    {"file": "bin/touched-policy-hook.sh", "match": 'echo "REFUSED: $1"', "count": 6},
    {"file": "bin/touched-policy-hook.sh", "match": 'fm-guard-event.sh" g1'}
]
reg["guards"].append(g)
reg["beyond_audit_active"] = ["touched-s3-guard"]
json.dump(reg, open(p, "w"), indent=2)
PY
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "semantic rule-ID anchor and within-scoped exit 2 must pass preflight: $out"

  local deny_key
  deny_key=$(python3 "$repo/bin/fm-guard-sites.py" --root "$repo" | python3 -c 'import json,sys; d=json.load(sys.stdin); print([s["key"] for s in d["sites"] if s["file"]=="bin/s3-good.mjs" and "broad-watcher-kill" in s["text"]][0])')
  python3 - "$repo/docs/guards/registry.json" "$hook_key" "$deny_key" <<'PY'
import json, sys
p, hkey, dkey = sys.argv[1:4]
reg = json.load(open(p))
for g in reg["guards"]:
    if g["id"] == "touched-s3-guard":
        g["sites"][1] = {"file": "bin/s3-good.mjs", "match": 'deny("', "within": "checkRule"}
        g["sites"][2] = {"file": "bin/touched-policy-hook.sh", "match": "exit 2", "key": hkey}
json.dump(reg, open(p, "w"), indent=2)
PY
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "within-scoped call-prefix deny(\" and key-anchored exit 2 must pass preflight (F3): $out"
  python3 - "$repo/docs/guards/registry.json" "$deny_key" <<'PY'
import json, sys
p, dkey = sys.argv[1:3]
reg = json.load(open(p))
for g in reg["guards"]:
    if g["id"] == "touched-s3-guard":
        g["sites"][1] = {"file": "bin/s3-good.mjs", "match": 'deny("', "key": dkey}
json.dump(reg, open(p, "w"), indent=2)
PY
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "key-anchored call-prefix deny(\" must pass preflight (F3): $out"

  # F2: All 6 authoritative guard layers pass preflight, while duplicate ID and shared normalized invariant fail with R1!
  for lyr in prose machine-check runtime-warn impossible-by-construction runtime-block runtime-warn-after-write; do
    python3 - "$repo/docs/guards/registry.json" "$lyr" <<'PY'
import json, sys
p, lyr = sys.argv[1:3]
reg = json.load(open(p))
for g in reg["guards"]:
    if g["id"] == "touched-s3-guard":
        g["layer"] = lyr
        g["instrumented"] = False
        if lyr == "runtime-warn-after-write":
            g["precheck_gap"] = "post-write check gap documented"
json.dump(reg, open(p, "w"), indent=2)
PY
    out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
    expect_code 0 "$rc" "valid authoritative guard layer '$lyr' must pass preflight (F2): $out"
  done
  python3 - "$repo/docs/guards/registry.json" <<'PY'
import json, sys
p = sys.argv[1]
reg = json.load(open(p))
base_inv = reg["guards"][0]["invariant"]
for g in reg["guards"]:
    if g["id"] == "touched-s3-guard":
        g["invariant"] = base_inv.upper() + "!!!"
json.dump(reg, open(p, "w"), indent=2)
PY
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "duplicate normalized invariant must fail preflight with R1 (F2): $out"
  assert_contains "$out" "VIOLATION R1 touched-s3-guard: invariant shared with:" "must report R1 shared invariant"
  python3 - "$repo/docs/guards/registry.json" <<'PY'
import json, sys
p = sys.argv[1]
reg = json.load(open(p))
dup = dict(reg["guards"][0])
dup["invariant"] = "distinct duplicate-id test invariant"
reg["guards"] = [reg["guards"][0], dup]
json.dump(reg, open(p, "w"), indent=2)
PY
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "duplicate guard id must fail preflight with R1 (F2): $out"
  assert_contains "$out" "duplicate guard id" "must report R1 duplicate guard id"
  # Registry-only guard removal or marker removal on an unchanged owner file MUST scan former site files and fail preflight with S1!
  gitc "$repo" reset -q --hard origin/main; gitc "$repo" clean -q -fd
  python3 -c 'import json,sys; p=sys.argv[1]; r=json.load(open(p)); r["guards"][0]["sites"]=r["guards"][0]["sites"][1:]; json.dump(r,open(p,"w"),indent=2)' "$repo/docs/guards/registry.json"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "registry-only marker removal on unchanged owner file must fail preflight with S1: $out"
  assert_contains "$out" "VIOLATION S1" "marker removal must report S1 on former site file"
  gitc "$repo" checkout -q -- docs/guards/registry.json
  python3 -c 'import json,sys; p=sys.argv[1]; r=json.load(open(p)); r["guards"]=[]; json.dump(r,open(p,"w"),indent=2)' "$repo/docs/guards/registry.json"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "registry-only guard deletion on unchanged owner file must fail preflight with S1: $out"
  assert_contains "$out" "VIOLATION S1" "guard deletion must report S1 on former owner file"
  gitc "$repo" reset -q --hard origin/main; gitc "$repo" clean -q -fd

  # 5. Multi-file bash -n syntax check (alphabetically first valid + second malformed must STILL catch second!) and >800-line size-ratchet!
  printf '#!/usr/bin/env bash\necho ok\n' > "$repo/bin/a-valid.sh"
  printf '#!/usr/bin/env bash\nif [ ; then\n' > "$repo/bin/z-broken-syntax.sh"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "alphabetically second malformed shell file must fail preflight bash -n: $out"
  assert_contains "$out" "z-broken-syntax.sh" "preflight bash -n must report the malformed second file"
  rm -f "$repo/bin/a-valid.sh" "$repo/bin/z-broken-syntax.sh"

  awk 'BEGIN { print "#!/usr/bin/env bash"; for (i = 1; i <= 805; i++) print "# line " i }' > "$repo/bin/oversized-new.sh"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  expect_code 1 "$rc" "806-line new bin/*.sh must fail preflight size-ratchet: $out"
  assert_contains "$out" "SIZE_RATCHET" "preflight must report SIZE_RATCHET on 806-line new bin/*.sh"
  rm -f "$repo/bin/oversized-new.sh"

  # 6. Behavioral check via fm-guard-sites.py that live watcher-arm-pretool emits 0 unmapped sites and 0 S2/S3 errors.
  local wap_frag="$TMP_ROOT/r2/wap.frag" wap_only="$TMP_ROOT/r2/wap.only"
  printf 'watcher-arm-pretool\n' > "$wap_frag"
  printf 'bin/fm-arm-command-policy.mjs\nbin/fm-arm-pretool-check.sh\n' > "$wap_only"
  python3 "$ROOT/bin/fm-guard-sites.py" --root "$ROOT" --only-files "$wap_only" --check-fragile-guards "$wap_frag" \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert not d["errors"], d["errors"]; assert all(s["entry"]=="watcher-arm-pretool" for s in d["sites"]), d["sites"]'
  pass "fm-preflight.sh catches S1/S2/S3, bash -n, and size-ratchet defects pre-commit while passing positive controls and live watcher-arm-pretool"
}

# R3 (C2, D6, D7, D8): closure-hash, record-receipt TOCTOU, record-dir confinement, O_NOFOLLOW/FIFO, and verify-head.
test_closure_hash_receipts_and_verify_head() {
  local repo="$TMP_ROOT/r3/repo" rec_out="$TMP_ROOT/r3/rec-outside" out rc
  make_preflight_repo "$repo"
  printf '.ignored-records/\n' >> "$repo/.gitignore"
  mkdir -p "$repo/docs/supervision-protocols"
  printf 'protocol v1\n' > "$repo/docs/supervision-protocols/omp.md"
  printf '# Scripts\n' > "$repo/docs/scripts.md"
  gitc "$repo" add -A
  gitc "$repo" commit -qm "add gitignore and docs"
  gitc "$repo" update-ref refs/remotes/origin/main HEAD

  # 1. Unignored in-tree --record-dir is refused with exit 2; gitignored in-tree and outside-tree work!
  out=$("$PREFLIGHT" record-receipt --root "$repo" --base origin/main --record-dir "$repo/unignored-rec" --name unit -- true 2>&1); rc=$?
  expect_code 2 "$rc" "unignored in-tree --record-dir must exit 2: $out"

  out=$("$PREFLIGHT" record-receipt --root "$repo" --base origin/main --record-dir "$repo/.ignored-records" --name unit -- true 2>&1); rc=$?
  expect_code 0 "$rc" "gitignored in-tree --record-dir must succeed without self-invalidation: $out"
  [ -f "$repo/.ignored-records/closure-receipts/unit.json" ] || fail "missing in-tree ignored closure receipt"
  rm -rf "$repo/.ignored-records"

  # 2. Symlinks hash by readlink target (even dangling symlinks), while FIFOs fail closed without hanging (D6)!
  ln -s "dangling-target-v1" "$repo/bin/dangling-link"
  local h1 h2
  h1=$("$PREFLIGHT" closure-hash --root "$repo" --base origin/main --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["code_closure_sha256"])')
  rm -f "$repo/bin/dangling-link"
  ln -s "dangling-target-v2" "$repo/bin/dangling-link"
  h2=$("$PREFLIGHT" closure-hash --root "$repo" --base origin/main --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["code_closure_sha256"])')
  [ "$h1" != "$h2" ] || fail "changing symlink target must change code_closure_sha256"
  rm -f "$repo/bin/dangling-link"

  mkfifo "$repo/bin/planted.fifo"
  out=$("$PREFLIGHT" closure-hash --root "$repo" --base origin/main 2>&1); rc=$?
  rm -f "$repo/bin/planted.fifo"
  [ "$rc" -ne 0 ] || fail "FIFO inside bin/ must fail closure-hash under O_NOFOLLOW/O_NONBLOCK (D6)"

  mkfifo "$repo/root-level.fifo"
  out=$("$PREFLIGHT" check --root "$repo" --base origin/main 2>&1); rc=$?
  rm -f "$repo/root-level.fifo"
  [ "$rc" -ne 0 ] || fail "FIFO at worktree root must fail preflight check closed (D6): $out"

  mkdir -p "$repo/ordinary-dir"
  mkfifo "$repo/ordinary-dir/nested.fifo"
  out=$("$PREFLIGHT" closure-hash --root "$repo" --base origin/main 2>&1); rc=$?
  rm -rf "$repo/ordinary-dir"
  [ "$rc" -ne 0 ] || fail "FIFO inside ordinary unignored directory must fail closure-hash closed (D6): $out"

  # 3. record-receipt TOCTOU guard (D7) and non-zero command handling:
  printf '# feature edit\n' >> "$repo/bin/sample-guard.sh"
  gitc "$repo" add bin/sample-guard.sh
  gitc "$repo" commit -qm "feature runtime change"

  out=$("$PREFLIGHT" record-receipt --root "$repo" --base origin/main --record-dir "$rec_out" --name failing -- false 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "failing command must fail record-receipt"
  [ ! -e "$rec_out/closure-receipts/failing.json" ] || fail "failing command must write no receipt"

  out=$("$PREFLIGHT" record-receipt --root "$repo" --base origin/main --record-dir "$rec_out" --name toctou -- \
    bash -c 'printf "# mid-run mutation\n" >> "$1/bin/sample-guard.sh"' _ "$repo" 2>&1); rc=$?
  gitc "$repo" checkout -q -- bin/sample-guard.sh
  [ "$rc" -ne 0 ] || fail "mid-run TOCTOU file edit must fail record-receipt (D7)"
  [ ! -e "$rec_out/closure-receipts/toctou.json" ] || fail "TOCTOU failure must write no receipt (D7)"

  # Record valid suite receipt on clean feature commit:
  out=$("$PREFLIGHT" record-receipt --root "$repo" --base origin/main --record-dir "$rec_out" --name unit -- \
    bash "$repo/tests/sample-guard.test.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "valid record-receipt must pass: $out"
  python3 - "$rec_out/closure-receipts/unit.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["exit_code"] == 0 and isinstance(d["command"], list) and len(d["command"]) >= 2
assert len(d["code_closure_sha256"]) == 64
PY

  # 4. Committing valid docs/scripts.md AND a separate valid docs/guards/registry.json-only commit both preserve code_closure_sha256 and pass verify-head (E1)!
  printf '# updated docs\n' >> "$repo/docs/scripts.md"
  gitc "$repo" add docs/scripts.md
  gitc "$repo" commit -qm "docs update only"
  python3 - "$repo/docs/guards/registry.json" <<'PY'
import json, sys
p = sys.argv[1]
reg = json.load(open(p))
reg["guards"][0]["trigger"] = "updated valid trigger description on registry-only commit"
json.dump(reg, open(p, "w"), indent=2)
PY
  gitc "$repo" add docs/guards/registry.json
  gitc "$repo" commit -qm "valid registry-only commit"
  local doc_head
  doc_head=$(gitc "$repo" rev-parse HEAD)
  out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
  expect_code 0 "$rc" "verify-head must pass after valid registry-only commit without re-running suite (E1): $out"
  python3 - "$rec_out/exact-head-receipt.json" "$doc_head" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["exit_code"] == 0 and d["head_sha"] == sys.argv[2]
assert "unit" in d["verified_receipts"]
PY

  # 5. Registry commits producing S1, S2, and S3 each fail verify-head AND unlink stale exact-head-receipt.json (E1)!
  for break_kind in S1 S2 S3; do
    "$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit >/dev/null || fail "pre-$break_kind seal failed"
    [ -f "$rec_out/exact-head-receipt.json" ] || fail "expected pre-$break_kind exact-head-receipt.json"
    python3 - "$repo/docs/guards/registry.json" "$break_kind" <<'PY'
import json, sys
p, kind = sys.argv[1:3]
reg = json.load(open(p))
if kind == "S1":
    reg["guards"][0]["sites"] = reg["guards"][0]["sites"][1:]
elif kind == "S2":
    reg["guards"][0]["sites"][0]["count"] = 99
elif kind == "S3":
    reg["guards"][0]["sites"].append({"file": "bin/sample-guard.sh", "match": "exit 2"})
json.dump(reg, open(p, "w"), indent=2)
PY
    gitc "$repo" add docs/guards/registry.json
    gitc "$repo" commit -qm "break registry $break_kind"
    out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
    [ "$rc" -ne 0 ] || fail "registry.json $break_kind commit must fail verify-head (E1): $out"
    assert_contains "$out" "$break_kind" "verify-head failure on $break_kind registry commit must report $break_kind"
    [ ! -e "$rec_out/exact-head-receipt.json" ] || fail "failed verify-head on $break_kind must unlink stale exact-head-receipt.json (E1)!"
    gitc "$repo" reset -q --hard "$doc_head"
  done

  # Re-seal exact-head-receipt.json so we can verify every subsequent failure mode also unlinks it:
  "$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit >/dev/null || fail "re-seal failed"
  [ -f "$rec_out/exact-head-receipt.json" ] || fail "expected exact-head-receipt.json"

  # 6. Dirty working tree fails verify-head and unlinks stale exact-head-receipt.json:
  printf 'dirty\n' > "$repo/bin/untracked.txt"
  out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
  rm -f "$repo/bin/untracked.txt"
  [ "$rc" -ne 0 ] || fail "dirty working tree must fail verify-head"
  [ ! -e "$rec_out/exact-head-receipt.json" ] || fail "dirty-tree failure must unlink stale exact-head-receipt.json"

  # 7. Committed AGENTS.md or runtime bin/*.sh edit changes code_closure_sha256 and fails verify-head (D8):
  "$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit >/dev/null || fail "re-seal 2 failed"
  printf '# agents edit\n' >> "$repo/AGENTS.md"
  gitc "$repo" add AGENTS.md
  gitc "$repo" commit -qm "edit AGENTS.md"
  out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "AGENTS.md edit must invalidate code_closure_sha256 in verify-head (D8)"
  [ ! -e "$rec_out/exact-head-receipt.json" ] || fail "closure mismatch must unlink stale exact-head-receipt.json"
  gitc "$repo" reset -q --hard "$doc_head"

  printf '# runtime edit\n' >> "$repo/bin/sample-guard.sh"
  gitc "$repo" add bin/sample-guard.sh
  gitc "$repo" commit -qm "edit runtime script"
  out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "committed runtime edit must fail verify-head on closure mismatch (D8)"
  gitc "$repo" reset -q --hard "$doc_head"

  # 8. Corrupt closure-receipt JSON fails verify-head closed:
  printf '{corrupt\n' > "$rec_out/closure-receipts/unit.json"
  out=$("$PREFLIGHT" verify-head --root "$repo" --base origin/main --record-dir "$rec_out" --require unit 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "corrupt closure receipt JSON must fail verify-head"
  pass "closure-hash, O_NOFOLLOW/FIFO refusal, record-dir confinement, TOCTOU guard, and verify-head stale-receipt unlinking hold"
}

# R4 (C3, D9): Single-scan fm-pr-guards.sh (--sites-json) & fm-prepush-check.sh lint-closure receipt reuse.
test_prepush_lint_closure_and_pr_guards_single_scan() {
  local sub="$TMP_ROOT/r4" repo="$TMP_ROOT/r4/repo" out rc
  mkdir -p "$sub"
  make_preflight_repo "$repo"

  # 1. Verify fm-pr-guards.sh invokes fm-guard-sites.py ONCE while running all 9 PR_GUARD checks!
  local sites_log="$sub/sites.calls"
  mv "$repo/bin/fm-guard-sites.py" "$repo/bin/fm-guard-sites.real.py"
  cat > "$repo/bin/fm-guard-sites.py" <<EOF
#!/usr/bin/env python3
import runpy
open("$sites_log", "a", encoding="utf-8").write("1\n")
runpy.run_path("$repo/bin/fm-guard-sites.real.py", run_name="__main__")
EOF
  chmod +x "$repo/bin/fm-guard-sites.py"
  out=$("$repo/bin/fm-pr-guards.sh" --base origin/main 2>&1); rc=$?
  expect_code 0 "$rc" "fm-pr-guards.sh must pass on clean fixture: $out"
  assert_contains "$out" "PR_GUARDS_SUMMARY checks=9 failed=0" "fm-pr-guards.sh must report all 9 checks"
  assert_equals "1" "$(wc -l < "$sites_log" | tr -d ' ')" "fm-pr-guards.sh must invoke fm-guard-sites.py once via --sites-json"
  mv "$repo/bin/fm-guard-sites.real.py" "$repo/bin/fm-guard-sites.py"

  # 2. Verify fm-prepush-check.sh lint_closure_sha256 receipt (<hash>.ok) reuse and invalidation (D9):
  local lint_calls="$sub/lint.calls" fast_calls="$sub/fast.calls" stubs="$sub/stubs"
  make_stub_tools "$stubs" "$sub/sc.log" "$sub/al.log"
  wire_stub_tools_into_repo "$repo" "$stubs" "$sub/sha.cnt"
  cat > "$repo/bin/fm-fast-guards.sh" <<EOF
#!/usr/bin/env bash
printf 'fast %s\n' "\$*" >> "$fast_calls"
[ "\${FAIL_FAST_GUARD:-0}" != "1" ] || { echo "fast guard failed"; exit 1; }
exit 0
EOF
  chmod +x "$repo/bin/fm-fast-guards.sh"
  gitc "$repo" add -A; gitc "$repo" commit -qm "wire stub tools and fast-guards"; gitc "$repo" update-ref refs/remotes/origin/main HEAD
  cat > "$repo/bin/fm-lint.sh" <<EOF
#!/usr/bin/env bash
printf 'lint %s\n' "\$*" >> "$lint_calls"
if grep -q 'PLANT_LINT_FAIL' "$repo/bin/sample-guard.sh" 2>/dev/null; then echo "lint failure planted" >&2; exit 1; fi
exit 0
EOF
  chmod +x "$repo/bin/fm-lint.sh"
  gitc "$repo" add bin/fm-lint.sh; gitc "$repo" commit -qm "install lint call counter"

  # Pass 1 (initial shell commit): runs fm-lint.sh once, writes <lint_closure_sha256>.ok, prints PREPUSH_RECEIPT.
  : > "$lint_calls"; : > "$fast_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "initial fm-prepush-check.sh must pass: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "initial prepush must run fm-lint.sh"
  assert_contains "$out" "PREPUSH_RECEIPT head=" "fm-prepush-check.sh must emit PREPUSH_RECEIPT"
  local ok_files
  ok_files=$(find "$repo/.git/fm-cache/lint-closures" -name '*.ok' 2>/dev/null | wc -l | tr -d ' ')
  assert_equals "1" "$ok_files" "expected one <lint_closure_sha256>.ok receipt file"

  # Pass 2 (docs/scripts.md-only commit): lint_closure_sha256 is unchanged -> 0 fm-lint.sh invocations, fast-guards still runs!
  mkdir -p "$repo/docs"; printf '# doc amendment\n' > "$repo/docs/scripts.md"
  gitc "$repo" add docs/scripts.md; gitc "$repo" commit -qm "docs-only amendment"
  : > "$lint_calls"; : > "$fast_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "docs-only commit prepush must pass: $out"
  assert_equals "0" "$(wc -l < "$lint_calls" | tr -d ' ')" "docs-only commit must reuse <lint_closure_sha256>.ok receipt"
  assert_equals "1" "$(wc -l < "$fast_calls" | tr -d ' ')" "docs-only commit must still run fm-fast-guards.sh"

  # Pass 2b (non-shell bin/example.py with prohibited pinned ShellCheck version against REAL fm-lint.sh):
  local saved_head; saved_head=$(gitc "$repo" rev-parse HEAD)
  gitc "$repo" checkout -q origin/main -- bin/fm-lint.sh; gitc "$repo" commit -qm "restore real fm-lint.sh"
  out=$(cd "$repo" && env -u CI -u GITHUB_ACTIONS bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "clean real fm-lint.sh prepush must mint lint-closure receipt: $out"
  printf 'PIN = "shellcheck 0.12.0"\n' > "$repo/bin/example.py"
  gitc "$repo" add bin/example.py; gitc "$repo" commit -qm "add non-shell file with forbidden pin"
  out=$(cd "$repo" && env -u CI -u GITHUB_ACTIONS bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 1 "$rc" "non-shell bin/example.py with forbidden pin must invalidate lint receipt and fail prepush: $out"
  assert_contains "$out" "pinned tool version is written outside bin/fm-tools.tsv" "must fail real fm_lint_pin_literals check"
  gitc "$repo" reset -q --hard "$saved_head"
  : > "$lint_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "restoring clean docs commit must still reuse original lint-closure receipt: $out"
  assert_equals "0" "$(wc -l < "$lint_calls" | tr -d ' ')" "restored docs commit must hit cached lint-closure receipt"

  # Pass 3 (FM_PREPUSH_NO_CLOSURE_CACHE=1): forces cold fm-lint.sh run.
  : > "$lint_calls"
  out=$(cd "$repo" && FM_PREPUSH_NO_CLOSURE_CACHE=1 bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "FM_PREPUSH_NO_CLOSURE_CACHE=1 prepush must pass: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "FM_PREPUSH_NO_CLOSURE_CACHE=1 must bypass closure receipt"

  # Pass 4 (dirty working tree): forces cold fm-lint.sh run.
  printf 'dirty\n' > "$repo/docs/untracked.md"
  : > "$lint_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  rm -f "$repo/docs/untracked.md"
  expect_code 0 "$rc" "dirty tree prepush must pass via cold lint: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "dirty working tree must never reuse lint-closure receipt"

  # Pass 5 (corrupt .ok receipt): falls back to cold fm-lint.sh run.
  for f in "$repo"/.git/fm-cache/lint-closures/*.ok; do
    [ -f "$f" ] && printf '{bad-json\n' > "$f"
  done
  : > "$lint_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "corrupt .ok receipt must fall back to cold fm-lint.sh: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "corrupt .ok receipt must trigger cold fm-lint.sh"

  # Pass 6 (fm-tools.tsv lint-policy edit): changes lint_closure_sha256 -> runs cold fm-lint.sh!
  printf '# tool comment\n' >> "$repo/bin/fm-tools.tsv"
  gitc "$repo" add bin/fm-tools.tsv
  gitc "$repo" commit -qm "touch fm-tools.tsv"
  : > "$lint_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 0 "$rc" "fm-tools.tsv edit prepush must pass: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "editing fm-tools.tsv must invalidate lint_closure_sha256 (D9)"

  # Pass 7 (shell defect commit + simultaneous earlier guard failure, D9 + F4): executes all 3 CI_GUARD entries before hooks and mints NO .ok receipt!
  local hook_sentinel="$sub/prepush-hook.ran"
  cat > "$repo/.pre-commit-config.yaml" <<'YAML'
repos: []
YAML
  mkdir -p "$sub/fake-precommit"
  cat > "$sub/fake-precommit/pre-commit" <<EOF
#!/usr/bin/env bash
touch "$hook_sentinel"
EOF
  chmod +x "$sub/fake-precommit/pre-commit"
  printf '# PLANT_LINT_FAIL\n' >> "$repo/bin/sample-guard.sh"
  gitc "$repo" add bin/sample-guard.sh .pre-commit-config.yaml
  gitc "$repo" commit -qm "plant shell defect"
  rm -rf "$repo/.git/fm-cache/lint-closures" "$hook_sentinel"
  : > "$lint_calls"; : > "$fast_calls"
  out=$(cd "$repo" && PATH="$sub/fake-precommit:$PATH" FAIL_FAST_GUARD=1 bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 1 "$rc" "shell defect + failing fast guard must fail prepush (D9): $out"
  assert_equals "3" "$(printf '%s\n' "$out" | grep -c '^CI_GUARD ' | tr -d ' ')" "all 3 CI_GUARD entries must execute even when earlier guards fail (F4): $out"
  [ ! -e "$hook_sentinel" ] || fail "pre-commit hooks must not run after a CI_GUARD failure (F4)"
  assert_equals "1" "$(wc -l < "$fast_calls" | tr -d ' ')" "fast-guards must run"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "shell edit must invalidate lint_closure_sha256 and run fm-lint.sh (D9)"
  [ ! -d "$repo/.git/fm-cache/lint-closures" ] || [ -z "$(ls -A "$repo/.git/fm-cache/lint-closures" 2>/dev/null)" ] \
    || fail "failed lint after earlier guard failure must never mint a .ok lint-closure receipt"
  # Subsequent retry after transient fast-guard recovery MUST re-run fm-lint.sh and still fail!
  : > "$lint_calls"; : > "$fast_calls"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  expect_code 1 "$rc" "retry after fast-guard recovery must not skip failed lint: $out"
  assert_equals "1" "$(wc -l < "$lint_calls" | tr -d ' ')" "retry after failed lint must re-run fm-lint.sh cold"

  # Pass 8 (unwritable .git/fm-cache): degrades gracefully without failing prepush.
  gitc "$repo" reset -q --hard HEAD~1
  rm -rf "$repo/.git/fm-cache"
  mkdir -p "$repo/.git/fm-cache"
  chmod 500 "$repo/.git/fm-cache"
  out=$(cd "$repo" && bash bin/fm-prepush-check.sh --base origin/main --repair-lane 2>&1); rc=$?
  chmod 700 "$repo/.git/fm-cache"
  expect_code 0 "$rc" "unwritable .git/fm-cache must degrade gracefully: $out"
  pass "fm-pr-guards.sh single-scan --sites-json and fm-prepush-check.sh <lint_closure_sha256>.ok receipt reuse/invalidation hold"
}

# R5 (C4): Workflow-level manifest coverage, doc-audience, sharded registry preflight, and live-repo verification.
test_docs_manifests_and_coverage() {
  local out rc sub="$TMP_ROOT/sharded-preflight" repo
  out=$(cd "$ROOT" && bash bin/fm-test-run.sh --check-coverage 2>&1); rc=$?
  expect_code 0 "$rc" "fm-test-run.sh --check-coverage must exit 0: $out"
  out=$(cd "$ROOT" && bash bin/fm-doc-audience-check.sh --root "$ROOT" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-doc-audience-check.sh must exit 0: $out"
  out=$("$PREFLIGHT" check --root "$ROOT" --base HEAD 2>&1); rc=$?
  expect_code 0 "$rc" "fm-preflight.sh check must exit 0 on live checkout: $out"
  repo="$sub/repo"; make_preflight_repo "$repo"; mkdir -p "$repo/docs/guards/registry"
  printf '{"schema_version":1,"system":"firstmate","spec":"docs/guard-spec.md","audited":1,"excluded":[],"beyond_audit_retired":[]}\n' >"$repo/docs/guards/registry/_meta.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); open(sys.argv[2],"w").write(json.dumps(d["guards"][0],indent=2)+"\n")' "$repo/docs/guards/registry.json" "$repo/docs/guards/registry/sample-guard.json" && rm -f "$repo/docs/guards/registry.json" && gitc "$repo" add -A && gitc "$repo" commit -qm "sharded-base"
  out=$("$repo/bin/fm-preflight.sh" check --root "$repo" --base HEAD 2>&1); rc=$?; expect_code 0 "$rc" "sharded preflight clean pass failed: $out"
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["remedy"]="prose only"; open(p,"w").write(json.dumps(d))' "$repo/docs/guards/registry/sample-guard.json"
  out=$("$repo/bin/fm-preflight.sh" check --root "$repo" --base HEAD 2>&1); rc=$?; expect_code 1 "$rc" "sharded preflight must reject invalid touched shard R2: $out"; assert_contains "$out" "VIOLATION R2" "sharded R2"
  gitc "$repo" checkout -q -- docs/guards/registry/sample-guard.json
  printf '\necho "REFUSED: unmapped-sharded-site" >&2\n' >>"$repo/bin/sample-guard.sh"
  out=$("$repo/bin/fm-preflight.sh" check --root "$repo" --base HEAD 2>&1); rc=$?; expect_code 1 "$rc" "sharded preflight must reject unmapped S1 site: $out"; assert_contains "$out" "VIOLATION S1" "sharded S1"
  gitc "$repo" checkout -q -- bin/sample-guard.sh
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["sites"].append({"file":"bin/sample-guard.sh","match":"deny("}); open(p,"w").write(json.dumps(d))' "$repo/docs/guards/registry/sample-guard.json"
  out=$("$repo/bin/fm-preflight.sh" check --root "$repo" --base HEAD 2>&1); rc=$?; expect_code 1 "$rc" "sharded preflight must reject fragile S3 site marker: $out"; assert_contains "$out" "VIOLATION S3" "sharded S3"
  pass "manifest coverage, doc-audience, sharded preflight (pass/R2/S1/S3), and live preflight checks pass"
}

fm_test_run_cases \
  test_lint_blob_cache_and_git_fallback \
  test_preflight_fast_static_catches \
  test_closure_hash_receipts_and_verify_head \
  test_prepush_lint_closure_and_pr_guards_single_scan \
  test_docs_manifests_and_coverage \
  -- "$@"
