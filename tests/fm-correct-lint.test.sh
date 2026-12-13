#!/usr/bin/env bash
# Behavior tests for bin/fm-correct-lint.py.
#
# Invariant: new/modified lines in bin/*.sh cannot add unguarded "${ARR[@]}" or
# ${#ARR[@]} on empty-initialized arrays under set -u; new/modified lines in
# JSON-parsing bin/*.py or ci/*.py cannot use isinstance(..., int) without
# excluding bool; bin/fm-pr-auto-review.py CLASSES stays aligned with
# bin/fm-review-runner.py protected-class prompt wording; and new/modified lines
# cannot add regex parsing of JSON/YAML/TOML, HTML, or Python syntax without a
# reasoned allow-regex-parse comment.
# Authority: AGENTS.md Process-correction rules and PRs #606, #628, #659.
# Boundary: bin/fm-correct-lint.py run against disposable git repositories.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-correct-lint)
LINT="$ROOT/bin/fm-correct-lint.py"

make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/bin"
  cat >"$dir/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
set -u
ITEMS=()
SH
  cat >"$dir/bin/parser.py" <<'PY'
#!/usr/bin/env python3
import json
PY
  cat >"$dir/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible", "security-sensitive")
PY
  cat >"$dir/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
OMP_CMD = ["--tools", "read,write,edit,grep,glob"]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$dir" checkout -q -b topic
  printf '%s\n' "$dir"
}

# commit_all <repo> [legacy]: commit the working tree on topic; "legacy" also moves main there so
# its lines count as untouched base lines.
commit_all() {
  git -C "$1" add -A
  git -C "$1" -c user.name=f -c user.email=f@example.invalid commit -q -m "${2:-topic}"
  if [ "${2:-}" = legacy ]; then git -C "$1" branch -f main HEAD; fi
}

# expect_lint <label> <repo> <rc> [needle...]: run the lint against ${LINT_BASE:-main} and require
# exit <rc>, no traceback, each needle in the output, and each !needle absent from it.
expect_lint() {
  local label=$1 repo=$2 want=$3 out rc=0 needle
  shift 3
  out=$(python3 "$LINT" --root "$repo" --base "${LINT_BASE:-main}" 2>&1) || rc=$?
  [ "$rc" -eq "$want" ] || fail "$label: expected exit $want, got $rc: $out"
  case "$out" in *Traceback*) fail "$label: traceback instead of a finding: $out" ;; esac
  for needle in "$@"; do
    case "$needle" in
      '!'*) case "$out" in *"${needle#!}"*) fail "$label: unexpected '${needle#!}' in: $out" ;; esac ;;
      *) case "$out" in *"$needle"*) ;; *) fail "$label: expected '$needle' in: $out" ;; esac ;;
    esac
  done
}

shell_red_c01() {
  cat <<'SH'
#!/usr/bin/env bash
v=$(grep -o '"version": *"[^"]*"' package.json)
SH
}

shell_red_c02() {
  cat <<'SH'
#!/usr/bin/env bash
sed -n 's/.*"name": *"\(.*\)".*/\1/p' "$f"
awk '/"id":/ {print $4}' "$f"
grep '"id" :' "$f"
grep -E 'prefix ? text "id":' "$f"
awk '/prefix ? text "id":/ {print}' "$f"
awk -F'"' '/"name":/ {print $4}' "$f"
awk 'BEGIN { pre = "\"payload\":{" }'
awk '{ n = $1 / 2; if (match($0, /"id" *: *[0-9]+/)) print }' "$f"
awk '{ print /"id":/ }' "$f"
awk 'function f(x) { return /"id":/ }' "$f"
awk 'NR == 1
/"id":/ {print $2}' "$f"
awk '{ n++ / 2; if (match($0, /"id":/)) print }' "$f"
awk '{ if (NR) /"id":/ && n++ }' "$f"
SH
}

shell_red_c03() {
  cat <<'SH'
#!/usr/bin/env bash
sed -n 's/a/b/p' a.json
awk '{print}' b.yaml
grep -c x c.yml
grep x < cfg.toml
sed -n 1p "$ROOT/c.json"
awk 'END{print NR}' d.TOML
SH
}

# Lines 2-11: the gap between a key and its colon is whitespace however the regex spells it.
shell_red_gaps() {
  cat <<'SH'
#!/usr/bin/env bash
grep -P '"id"[ \t\r\n]*:' "$cfg"
grep -E '"id"[[:space:][:blank:]]*:' "$cfg"
grep -E '"id"[\s]{0,4}:' "$cfg"
grep -o '"id"[[:space:]]\{0,\}:' "$cfg"
sed -n 's/"id"[ ]\+: *//p' "$cfg"
grep -P '"id"\r?\n?:' "$cfg"
grep -P '"id"(?:\s|\n)*:' "$cfg"
grep -P '"id"\h*:' "$cfg"
grep -E '("id")[ \t]*:' "$cfg"
awk '/"id"[ \t\r]*:/ {print $2}' "$cfg"
SH
}

# Lines 3-11 are JSON keys in the same spellings; lines 12-25 are tag markup.
py_red_gaps_and_tags() {
  cat <<'PY'
import re
TEXT = ""
re.search(r'"id"[ \t\r\n]*:', TEXT)
re.search(r'"id"[\s]*:', TEXT)
re.search(r'"id"[\n\r\t ]{0,8}:', TEXT)
re.search(r'"id"\r?\n?\s*:', TEXT)
re.search(r'"id"(?:\s|\n)*:', TEXT)
re.search(r'"id"( |\t)*:', TEXT)
re.search(r'("id")\s*:', TEXT)
re.search(r'"id"[\f\v]?:', TEXT)
re.search('"id"[ \t]*:', TEXT)
re.search(r'<limit>', TEXT)
re.search(r'<[a-zA-Z]+>', TEXT)
re.search(r'<\w+[^>]*', TEXT)
re.search(r'<[a-z]+\s+class="x"', TEXT)
re.search(r'Total<b>(\d+)', TEXT)
re.search(r'x</td', TEXT)
re.search(r'\b<script', TEXT)
re.search(r'<a\s', TEXT)
re.search(r'<my-tag id="1">', TEXT)
re.search(r'<td[^<]*>', TEXT)
re.search(r'<[a-zA-Z]', TEXT)
re.search(r'[^<]*<[a-z]+', TEXT)
re.search(r'<time\s+datetime="', TEXT)
re.search(r'<item \[(?P<n>\d+)\]>', TEXT)
PY
}

py_red_c10() {
  cat <<'PY'
import re
TEXT = ""
re.compile(r'"version"\s*:\s*"([^"]+)"')
re.search(r'<a\s+href="([^"]+)"', TEXT)
re.match(r'</?[a-zA-Z]+[^>]*>', TEXT)
re.findall(r'^def\s+(\w+)', TEXT)
re.fullmatch(r'class (\w+):', TEXT)
re.finditer(r'isinstance\(', TEXT)
re.sub(r'^import ', '', TEXT)
re.compile(r'(?:def|class)\s+')
re.search(r'"first name":', TEXT)
re.compile(rb'"id"\s*:')
re.compile(pattern=r'<div')
PY
}

test_bash32_empty_array_ratchet() {
  local repo out rc
  repo=$(make_repo bash32)

  # Red case: unguarded ${#ITEMS[@]} and "${ITEMS[@]}" on new lines must fail.
  cat >>"$repo/bin/sample.sh" <<'SH'
if [ "${#ITEMS[@]}" -gt 0 ]; then
  printf '%s\n' "${ITEMS[@]}"
fi
SH
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unguarded Bash 3.2 empty-array expansion, got $rc: $out"
  # shellcheck disable=SC2016
  case "$out" in
    *'${ITEMS[@]+"${ITEMS[@]}"}'*) ;;
    *) fail "expected error naming Bash 3.2 safe idiom, got: $out" ;;
  esac

  # Green case: Bash 3.2-safe expansion passes.
  cat >"$repo/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
set -u
ITEMS=()
for item in ${ITEMS[@]+"${ITEMS[@]}"}; do
  printf '%s\n' "$item"
done
SH
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 on Bash 3.2-safe empty-array loop"
  pass "bash32 empty-array ratchet rejects unguarded expansions and accepts safe idiom"
}

test_strict_int_json_ratchet() {
  local repo out rc
  repo=$(make_repo strictint)

  # Red case: isinstance(v, int) without bool exclusion in JSON parser fails.
  cat >>"$repo/bin/parser.py" <<'PY'
def parse(raw: str) -> int:
    val = json.loads(raw).get("exit")
    if not isinstance(val, int):
        raise ValueError("bad")
    return val
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on isinstance(..., int) without bool check, got $rc: $out"
  case "$out" in
    *'not isinstance(v, bool)'*) ;;
    *) fail "expected error naming bool exclusion, got: $out" ;;
  esac

  # Green case: excluding bool passes.
  cat >"$repo/bin/parser.py" <<'PY'
#!/usr/bin/env python3
import json

def parse(raw: str) -> int:
    val = json.loads(raw).get("exit")
    if isinstance(val, bool) or not isinstance(val, int):
        raise ValueError("bad")
    return val
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when bool is excluded from int check"
  pass "strict-int JSON ratchet rejects bool-accepting isinstance and accepts bool-excluded check"
}

test_protected_classes_drift() {
  local repo out rc
  repo=$(make_repo drift)

  # Red case: removing security-sensitive from auto-review while runner still prompts it fails.
  cat >"$repo/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible")
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on protected-class drift, got $rc: $out"
  case "$out" in
    *'protected-class drift'*) ;;
    *) fail "expected protected-class drift error, got: $out" ;;
  esac

  # Green case: aligned classes pass.
  cat >"$repo/bin/fm-pr-auto-review.py" <<'PY'
CLASSES = ("destructive", "irreversible", "security-sensitive")
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when protected classes match"
  pass "protected-class check rejects drift and passes when aligned"
}

test_review_runner_no_shell_tools() {
  local repo out rc
  repo=$(make_repo runner-noshell)

  # Red case (firstmate#720): granting Bash to Claude (tuple or list) or bash to Omp (double or single quotes) must fail.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ["Read", "Write", "Edit", "Glob", "Grep", "Bash", "Skill"]
OMP_CMD = ['--tools', 'read,bash,write,edit,grep,glob']
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when fm-review-runner grants Bash/bash, got $rc: $out"
  case "$out" in
    *'TOOLS grants shell tool(s) (Bash)'*'Omp --tools grants shell tool(s) (bash)'*) ;;
    *) fail "expected errors for both Claude TOOLS and Omp --tools, got: $out" ;;
  esac

  # Red case: augmented TOOLS += ("Bash",) must also fail.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
TOOLS += ("Bash",)
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on TOOLS += (\"Bash\",), got $rc: $out"

  # Red case: non-literal Omp --tools (even named `tools`) must fail closed outside class Claude.
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
class Omp:
    def command(self):
        tools = "read,bash"
        return ["omp", "--tools", tools]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on non-literal Omp --tools variable, got $rc: $out"

  # Green case: read-only tools without Bash/bash pass (including Claude's tools variable).
  cat >"$repo/bin/fm-review-runner.py" <<'PY'
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
OMP_CMD = ["--tools", "read,write,edit,grep,glob"]
PROMPT = "Protected classes are destructive, irreversible, and security-sensitive."
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when fm-review-runner omits Bash/bash"
  pass "review-runner check rejects Bash/bash tool grants and passes read-only tools"
}

test_heavy_pr_matrix_workflow_guard() {
  local repo out rc
  repo=$(make_repo pr-matrix)
  mkdir -p "$repo/.github/workflows"
  cat >"$repo/.github/workflows/pr-gate.yml" <<'YAML'
name: PR Gate
on:
  pull_request:
    branches: [main]
YAML

  # Red case (firstmate#722): re-enabling pull_request on ci.yml without an exception fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unapproved ci.yml pull_request trigger, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:5: heavy rolling-main workflow defines pull_request'*'pr-gate.yml'*) ;;
    *) fail "expected error naming ci.yml line and pr-gate.yml, got: $out" ;;
  esac

  # Red case: expired inline exception fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=old-rollback expires=2026-12-10 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on expired allow-pr-matrix exception, got $rc: $out"
  case "$out" in
    *'allow-pr-matrix exception expired on 2026-12-10'*) ;;
    *) fail "expected expired exception error, got: $out" ;;
  esac

  # Red case: excepted pull_request followed by unapproved pull_request_target fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  pull_request_target:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unapproved pull_request_target after excepted pull_request, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:8: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 8 for unapproved pull_request_target, got: $out" ;;
  esac

  # Red case: inline exception on pull_request must NOT bleed onto pull_request_target on the next line.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  pull_request: # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request_target:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when pull_request_target follows inline-excepted pull_request, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:6: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 6 for unapproved pull_request_target, got: $out" ;;
  esac

  # Red case: inline on: [push, pull_request] fails.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on: [push, pull_request]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on inline on: [push, pull_request], got $rc: $out"

  # Red case: multiline flow sequence with unrelated exception on line 1 must still fail on the trigger line.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
# correct-lint: allow-pr-matrix reason=unrelated expires=2026-12-18 approved-by=MrGTV-love
name: CI
on: [push,
  pull_request]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on multiline flow on: [push, pull_request] with unrelated line-1 comment, got $rc: $out"
  case "$out" in
    *'.github/workflows/ci.yml:4: heavy rolling-main workflow defines pull_request'*) ;;
    *) fail "expected error on line 4 for multiline flow pull_request, got: $out" ;;
  esac

  # Red case: bot-attributed approved-by=github-actions[bot] must fail.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=bot-try expires=2026-12-18 approved-by=github-actions[bot]
  pull_request:
    branches: [main]
YAML
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main --today 2026-12-11 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on bot-attributed approved-by=github-actions[bot], got $rc: $out"

  # Green case 1: non-expired dated human-approved exception passes.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  # correct-lint: allow-pr-matrix reason=stage2-u5-rollback expires=2026-12-18 approved-by=MrGTV-love
  pull_request:
    branches: [main]
  workflow_dispatch:
YAML
  python3 "$LINT" --root "$repo" --base main --today 2026-12-11 >/dev/null \
    || fail "expected exit 0 on non-expired dated allow-pr-matrix exception"

  # Green case 2: ci.yml without pull_request passes.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
on:
  push:
    branches: [main]
  workflow_dispatch:
YAML
  python3 "$LINT" --root "$repo" --base main --today 2026-12-11 >/dev/null \
    || fail "expected exit 0 when ci.yml retires pull_request"
  pass "heavy PR matrix workflow check rejects unapproved/expired pull_request triggers and accepts retired or validly excepted ci.yml"
}

test_shell_regex_parse_rejects_structured_extraction() {
  local repo n
  repo=$(make_repo shell-red)
  mkdir -p "$repo/bin/backends"
  shell_red_c01 >"$repo/bin/x.sh"
  shell_red_c02 >"$repo/bin/backends/y.sh"
  shell_red_c03 >"$repo/bin/z.sh"
  commit_all "$repo"
  # C01-C03: every line names its file:line and class; line 12 opens the multi-line awk program without a key.
  set -- 'bin/x.sh:2: shell-json-key: "version":' 'bin/x.sh:2: shell-data-file: package.json' \
    "jq or python3 -c 'import json'" 'read JSON/YAML/TOML with jq or python3' '!bin/backends/y.sh:12:'
  for n in 2 3 4 5 6 7 8 9 10 11 13 14 15; do set -- "$@" "bin/backends/y.sh:$n: shell-json-key"; done
  for n in 2 3 4 5 6 7; do set -- "$@" "bin/z.sh:$n: shell-data-file"; done
  expect_lint "C01-C03 shell structured extraction" "$repo" 1 "$@"
  repo=$(make_repo shell-gaps)
  shell_red_gaps >"$repo/bin/g.sh"
  commit_all "$repo"
  set --
  for n in 2 3 4 5 6 7 8 9 10 11; do set -- "$@" "bin/g.sh:$n: shell-json-key"; done
  expect_lint "C02 whitespace spellings before the colon" "$repo" 1 "$@"
  pass "shell regex-parse check rejects JSON key extraction and literal JSON/YAML/TOML operands with a parser remedy"
}

test_shell_regex_parse_accepts_parsers_text_and_legacy() {
  local repo
  repo=$(make_repo shell-green)
  { shell_red_c01; shell_red_c02; shell_red_c03; } >"$repo/bin/legacy.sh"
  commit_all "$repo" legacy
  printf 'echo touched\n' >>"$repo/bin/legacy.sh"
  # C04 untouched legacy lines; C05 parsers, plain text, variable paths, awk ternaries, and output targets.
  cat >"$repo/bin/ok.sh" <<'SH'
#!/usr/bin/env bash
jq -r '.version' package.json
python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' < data.json
grep -c ERROR build.log
sed -n 's/x/y/p' "$cfg"
awk '{ print (a == "" ? "<none>" : a) }' "$f"
awk '{ print (a != "" ? a "/" : "") }' "$f"
awk '{ c = x ?"k": v }' "$f"
awk '{ c = x++ / 2 ? "k" : v / 3 }' "$f"
awk '{ c = (x) / 2 ? "k" : v / 3 }' "$f"
awk '{print "cksum:" $1 ":" $2}' "$f"
printf '{"id": %s}\n' "$n"
grep -c x "$f" > out.json
grep -E '"GET"[ ,]*:' "$log"
grep -E '"id"[^ \t]:' "$log"
sed -e 's/x/"y"/
:again' "$f"
SH
  expect_lint "C04-C05 legacy and compliant shell" "$repo" 0
  pass "shell regex-parse check accepts untouched legacy lines, real parsers, plain text, and awk ternaries"
}

test_shell_regex_parse_allow_annotation() {
  local repo
  repo=$(make_repo shell-allow)
  cat >"$repo/bin/a.sh" <<'SH'
#!/usr/bin/env bash
v=$(grep -o '"version": *"[^"]*"' package.json) # correct-lint: allow-regex-parse reason=fixture reads a vendored manifest
# correct-lint: allow-regex-parse reason=plain text count over a data file
grep -c x c.yml
SH
  expect_lint "C06 reasoned annotations" "$repo" 0

  cat >"$repo/bin/a.sh" <<'SH'
#!/usr/bin/env bash
v=$(grep -o '"version": *"[^"]*"' package.json) # correct-lint: allow-regex-parse
v=$(grep -o '"version": *"[^"]*"' package.json) # correct-lint: allow-regex-parse reason=
SH
  printf '%s%s\n' "$(sed -n 2p "$repo/bin/a.sh")" ' reason=   ' >>"$repo/bin/a.sh"
  expect_lint "C07 missing, empty, and blank reasons" "$repo" 1 'reason=<why>' \
    'bin/a.sh:2: allow-regex-parse' 'bin/a.sh:3: allow-regex-parse' 'bin/a.sh:4: allow-regex-parse' \
    'bin/a.sh:2: shell-json-key' 'bin/a.sh:3: shell-json-key' 'bin/a.sh:4: shell-json-key'

  cat >"$repo/bin/a.sh" <<'SH'
#!/usr/bin/env bash
grep '"id":' "$f"; echo "# correct-lint: allow-regex-parse reason=a string, not a comment"
SH
  expect_lint "C08 marker inside a string" "$repo" 1 'bin/a.sh:2: shell-json-key'
  pass "allow-regex-parse needs a real comment with a non-empty reason"
}

test_shell_regex_parse_lexer_shapes() {
  local repo
  repo=$(make_repo shell-lexer)
  # C09: substitutions, continuations, multi-line awk, ${#A[@]}, heredoc bodies, and arithmetic shifts.
  cat >"$repo/bin/x.sh" <<'SH'
#!/usr/bin/env bash
x="$(grep -o "\"id\": *[0-9]*" f)"
y=`grep '"id":' f`
grep -o \
  '"id":' f
awk '
  /"id":/ { print $2 }
' f
n=${#A[@]}; awk 'END{print NR}' d.yml
cat <<'EOF'
grep '"id":' x.json
EOF
m=$(( 1 << 2 ))
grep '"id":' after-heredoc.txt
SH
  printf 'cat <<-EOF\n\tgrep %s y.json\n\tEOF\ngrep %s after-dash-heredoc.txt\n' "'\"id\":'" "'\"id\":'" >>"$repo/bin/x.sh"
  expect_lint "C09 lexer shapes" "$repo" 1 'bin/x.sh:2: shell-json-key' 'bin/x.sh:3: shell-json-key' \
    'bin/x.sh:5: shell-json-key' 'bin/x.sh:7: shell-json-key' 'bin/x.sh:9: shell-data-file: d.yml' \
    '!bin/x.sh:11:' 'bin/x.sh:14: shell-json-key' '!bin/x.sh:16:' 'bin/x.sh:18: shell-json-key'

  repo=$(make_repo shell-interior)
  cat >"$repo/bin/lg.sh" <<'SH'
#!/usr/bin/env bash
awk '
  /start/ { print $2 }
  END { print NR }
' "$f"
SH
  sed 's#/start/#/"id":/#' "$repo/bin/lg.sh" >"$repo/bin/lh.sh"
  cat >"$repo/bin/li.sh" <<'SH'
#!/usr/bin/env bash
grep '"id"'\
'' "$f"
SH
  commit_all "$repo" legacy
  sed -i.bak 's/NR }/NR + 0 }/' "$repo/bin/lh.sh"
  expect_lint "C09 unrelated interior edit of a legacy awk program" "$repo" 0
  sed -i.bak 's#/start/#/"id":/#' "$repo/bin/lg.sh"
  sed -i.bak "3s/^''/':'/" "$repo/bin/li.sh"
  expect_lint "C09 interior key and continuation-completed key" "$repo" 1 \
    'bin/lg.sh:3: shell-json-key' 'bin/li.sh:2: shell-json-key' '!bin/lh.sh:'
  pass "shell lexer attributes keys inside substitutions, continuations, and multi-line programs, and skips heredocs"
}

test_python_regex_parse_ratchet() {
  local repo n
  repo=$(make_repo py-red)
  mkdir -p "$repo/ci"
  py_red_c10 >"$repo/bin/x.py"
  printf '%s\n' 'import re' "re.compile(r'\"id\":')" >"$repo/ci/y.py"
  commit_all "$repo"
  # C10: one finding per call with its class and the real-parser remedy; </?[a-zA-Z]+[^>]*> is line 5.
  expect_lint "C10 Python structured regexes" "$repo" 1 'bin/x.py:3: python-json-key' \
    'bin/x.py:4: python-html-tag' 'bin/x.py:5: python-html-tag' 'bin/x.py:6: python-syntax' \
    'bin/x.py:7: python-syntax' 'bin/x.py:8: python-syntax' 'bin/x.py:9: python-syntax' \
    'bin/x.py:10: python-syntax' 'bin/x.py:11: python-json-key' 'bin/x.py:12: python-json-key' \
    'bin/x.py:13: python-html-tag' 'ci/y.py:2: python-json-key' 'parse with json (yaml.safe_load or tomllib' \
    'parse markup with html.parser' 'parse Python with ast.parse'

  repo=$(make_repo py-gaps)
  py_red_gaps_and_tags >"$repo/bin/g.py"
  commit_all "$repo"
  set --
  for n in 3 4 5 6 7 8 9 10 11; do set -- "$@" "bin/g.py:$n: python-json-key"; done
  for n in 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do set -- "$@" "bin/g.py:$n: python-html-tag"; done
  expect_lint "C10 whitespace spellings and tag markup" "$repo" 1 "$@"

  repo=$(make_repo py-green)
  mkdir -p "$repo/ci"
  py_red_c10 >"$repo/bin/legacy.py"
  py_red_c10 >"$repo/ci/legacy.py"
  commit_all "$repo" legacy
  printf 'X = 1\n' | tee -a "$repo/bin/legacy.py" >>"$repo/ci/legacy.py"
  cat >"$repo/bin/ok.py" <<'PY'
import ast
import json
import re
from re import search
TEXT = ""
KEY = "id"
ast.parse(TEXT)
json.loads("{}")
re.compile(r'[A-Z]+-\d+')
re.compile(r'v?(\d+)\.(\d+)\.(\d+)')
re.compile(r'(?P<id>\w+)')
re.compile(r'(?<=x)y')
re.compile(r'level=(\w+) msg=(\S+)')
re.compile(f'"{KEY}":')
search(r'"id":', TEXT)
re.search(r'cpu<limit', TEXT)
re.search(r'cpu\s*<limit', TEXT)
re.search(r'\w+<\w+', TEXT)
re.search(r'cpu<limit (?P<unit>\w+)', TEXT)
re.search(r'cpu<limit.*mem>floor', TEXT)
re.search(r'cpu<limit -> (\w+)', TEXT)
re.search(r'i<b', TEXT)
re.search(r'[a-z]+<[a-z]+', TEXT)
re.search(r'(\d+)<[a-z]+', TEXT)
re.search(r'<<EOF', TEXT)
re.search(r'"GET"[ ,]*:', TEXT)
PY
  expect_lint "C11-C12 legacy and lexical Python regexes" "$repo" 0

  # C12 newer syntax: dynamic where the interpreter parses it, a fail-closed parse finding where it does not.
  printf '%s\n' 'import re' "re.compile(f\"{\"id\"}:\")" >"$repo/bin/newer.py"
  if python3 -c 'import sys; sys.exit(sys.version_info < (3, 12))'; then
    expect_lint "C12 PEP 701 f-string is dynamic" "$repo" 0
  else
    expect_lint "C12 PEP 701 f-string fails closed" "$repo" 1 'bin/newer.py:' 'cannot parse Python'
  fi
  printf '%s\n' 'import re' 'KEY = "id"' "re.compile(t'\"{KEY}\":')" >"$repo/bin/newer.py"
  if python3 -c 'import sys; sys.exit(sys.version_info < (3, 14))'; then
    expect_lint "C12 t-string is dynamic on Python >= 3.14" "$repo" 0
  else
    expect_lint "C12 t-string fails closed before Python 3.14" "$repo" 1 'bin/newer.py:' 'cannot parse Python'
  fi
  pass "Python regex-parse check rejects structured patterns and accepts legacy, lexical, and dynamic patterns"
}

test_python_regex_parse_allow_and_span() {
  local repo
  repo=$(make_repo py-allow)
  printf '%s\n' 'import re' 'PAT = re.compile(' "    r'\"id\"\\s*:'," '    re.M,' ')' >"$repo/bin/multi.py"
  commit_all "$repo" legacy
  cat >"$repo/bin/a.py" <<'PY'
import re
re.compile(r'"id"\s*:')  # correct-lint: allow-regex-parse reason=fixture tokenizer for a log line
# correct-lint: allow-regex-parse reason=fixture multi-line call
PAT = re.compile(
    r'<a\s+href=',
)
PY
  expect_lint "C13 reasoned annotations" "$repo" 0
  # C14: only the pattern line of a legacy multi-line call changes.
  sed -i.bak 's/"id"/"key"/' "$repo/bin/multi.py"
  expect_lint "C14 touched call span" "$repo" 1 'bin/multi.py:3: python-json-key' '!bin/a.py:'
  git -C "$repo" checkout -q -- bin/multi.py

  cat >"$repo/bin/a.py" <<'PY'
import re
re.compile(r'"id"\s*:')  # correct-lint: allow-regex-parse
re.compile(r'"id"\s*:')  # correct-lint: allow-regex-parse reason=
PY
  printf '%s%s\n' "$(sed -n 2p "$repo/bin/a.py")" ' reason=   ' >>"$repo/bin/a.py"
  expect_lint "C13 missing, empty, and blank reasons" "$repo" 1 'reason=<why>' \
    'bin/a.py:2: allow-regex-parse' 'bin/a.py:3: allow-regex-parse' 'bin/a.py:4: allow-regex-parse' \
    'bin/a.py:2: python-json-key' 'bin/a.py:3: python-json-key' 'bin/a.py:4: python-json-key'
  pass "Python allow-regex-parse needs a non-empty reason, and an edit anywhere in a call span re-checks it"
}

test_regex_parse_fails_closed() {
  local repo out rc
  # C15 deleted: a touched file removed from the working tree has nothing to check.
  repo=$(make_repo fc-deleted)
  shell_red_c01 >"$repo/bin/gone.sh"
  py_red_c10 >"$repo/bin/gone.py"
  commit_all "$repo"
  rm "$repo/bin/gone.sh" "$repo/bin/gone.py"
  expect_lint "C15 deleted touched files" "$repo" 0

  # C15 stale base: an older --base counts a violation that main already holds.
  repo=$(make_repo fc-stale)
  shell_red_c01 >"$repo/bin/st.sh"
  commit_all "$repo" legacy
  expect_lint "C15 current base" "$repo" 0
  LINT_BASE=main~1 expect_lint "C15 stale base" "$repo" 1 'bin/st.sh:2: shell-json-key'

  # C15 malformed Python: a SyntaxError and a NUL byte in a committed file fail closed.
  repo=$(make_repo fc-parse)
  printf 'x = 1\n' >"$repo/bin/nul.py"
  commit_all "$repo" legacy
  printf 'def (:\n' >"$repo/bin/bad.py"
  printf 'y = 1\0\n' >>"$repo/bin/nul.py"
  expect_lint "C15 unparseable Python" "$repo" 1 'bin/bad.py:1: cannot parse Python' 'bin/nul.py:' \
    'fix the file so ast.parse accepts it'

  # C15 git failure: a failing git exits 2 with a lint message.
  mkdir -p "$TMP/git-shim"
  printf '#!/bin/sh\nexit 1\n' >"$TMP/git-shim/git"
  chmod +x "$TMP/git-shim/git"
  rc=0
  out=$(PATH="$TMP/git-shim:$PATH" python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "C15 git failure: expected exit 2, got $rc: $out"
  case "$out" in *'fm-correct-lint: '*) ;; *) fail "C15 git failure: expected a lint message, got: $out" ;; esac

  # C15 unreadable: a modified tracked .sh and an untracked .py fail closed (root reads through chmod 000).
  if [ "$(id -u)" -eq 0 ]; then
    pass "C15 unreadable touched files skipped: running as root, chmod 000 does not deny reads"
  else
    repo=$(make_repo fc-unreadable)
    printf 'echo ok\n' >"$repo/bin/u.sh"
    commit_all "$repo" legacy
    printf 'echo more\n' >>"$repo/bin/u.sh"
    printf 'x = 1\n' >"$repo/bin/u.py"
    chmod 000 "$repo/bin/u.sh" "$repo/bin/u.py"
    rc=0
    out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
    chmod 644 "$repo/bin/u.sh" "$repo/bin/u.py"
    [ "$rc" -eq 1 ] || fail "C15 unreadable: expected exit 1, got $rc: $out"
    case "$out" in *Traceback*) fail "C15 unreadable: traceback: $out" ;; esac
    case "$out" in *'bin/u.sh:1: cannot read'*'bin/u.py:1: cannot read'*|*'bin/u.py:1: cannot read'*'bin/u.sh:1: cannot read'*) ;;
      *) fail "C15 unreadable: expected fail-closed findings for both files, got: $out" ;; esac
  fi
  pass "regex-parse checks fail closed on unreadable or unparseable touched files and on git failure"
}

test_regex_parse_git_states() {
  local repo
  # C16: user diff config, a C-quoted path, an untracked file, CRLF lines, and a held index lock.
  repo=$(make_repo git-states)
  shell_red_c01 >"$repo/bin/x.sh"
  shell_red_c01 >"$repo/bin/odd\"q.sh"
  printf '%s\r\n' '#!/usr/bin/env bash' "grep '\"id\":' f" >"$repo/bin/crlf.sh"
  printf '%s\r\n' 'import re' "re.compile(r'\"id\":')" >"$repo/bin/crlf.py"
  commit_all "$repo"
  printf '%s\n' 'import re' "re.compile(r'\"id\":')" >"$repo/bin/new.py"
  touch "$repo/.git/index.lock"
  set -- 'bin/x.sh:2: shell-json-key' 'bin/odd"q.sh:2: shell-json-key' 'bin/crlf.sh:2: shell-json-key' \
    'bin/crlf.py:2: python-json-key' 'bin/new.py:2: python-json-key'
  git -C "$repo" config diff.noprefix true
  expect_lint "C16 diff.noprefix" "$repo" 1 "$@"
  git -C "$repo" config --unset diff.noprefix
  git -C "$repo" config diff.mnemonicPrefix true
  expect_lint "C16 diff.mnemonicPrefix" "$repo" 1 "$@"
  rm -f "$repo/.git/index.lock"
  pass "regex-parse ratchet survives diff prefix config, quoted paths, untracked files, CRLF, and a held index lock"
}

fm_test_run_cases \
  test_bash32_empty_array_ratchet \
  test_strict_int_json_ratchet \
  test_protected_classes_drift \
  test_review_runner_no_shell_tools \
  test_heavy_pr_matrix_workflow_guard \
  test_shell_regex_parse_rejects_structured_extraction \
  test_shell_regex_parse_accepts_parsers_text_and_legacy \
  test_shell_regex_parse_allow_annotation \
  test_shell_regex_parse_lexer_shapes \
  test_python_regex_parse_ratchet \
  test_python_regex_parse_allow_and_span \
  test_regex_parse_fails_closed \
  test_regex_parse_git_states \
  -- "$@"
