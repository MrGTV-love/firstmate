#!/usr/bin/env bash
# Behavior tests for the parser-over-regex checks in bin/fm-correct-lint.py.
#
# Invariant: new/modified lines in bin/*.sh, bin/backends/*.sh, bin/*.py, and
# ci/*.py cannot add regex parsing of JSON/YAML/TOML, HTML, or Python syntax
# without a reasoned allow-regex-parse comment.
# Authority: AGENTS.md Process-correction rules and PR #775.
# Boundary: bin/fm-correct-lint.py run against disposable git repositories.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-correct-regex-lint)
LINT="$ROOT/bin/fm-correct-lint.py"

make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/bin"
  printf '#!/usr/bin/env bash\n' >"$dir/bin/sample.sh"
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

# Lines 2-15: the gap between a key and its colon is whitespace however the regex spells it.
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
grep -P '"id"[^\S\n]*:' "$cfg"
grep -P '"id"(?:(?:\s|\t)*):' "$cfg"
grep -P '"id"\s*(:)' "$cfg"
grep -P '("id"\s*):' "$cfg"
SH
}

# Lines 3-11 and 26-27 are JSON keys in the same spellings; lines 12-25 and 28-32 are tag markup. Lines 30-32 follow a
# word: a `>` or an attribute still makes a tag there, so a line that really compares twice (32) needs the annotation.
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
re.search(r'"id"[^\S\r\n]*:', TEXT)
re.search(r'"id"(?P<ws>\s*)[:]', TEXT)
re.search(r'<(\w+)>', TEXT)
re.search(r'<(?:p|div)\b[^>]*>', TEXT)
re.search(r'\w+<custom disabled>', TEXT)
re.search(r'Total<a\s+href="', TEXT)
re.search(r'cpu<limit.*mem>floor', TEXT)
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
  for n in 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do set -- "$@" "bin/g.sh:$n: shell-json-key"; done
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
  for n in 3 4 5 6 7 8 9 10 11 26 27; do set -- "$@" "bin/g.py:$n: python-json-key"; done
  for n in 12 13 14 15 16 17 18 19 20 21 22 23 24 25 28 29 30 31 32; do set -- "$@" "bin/g.py:$n: python-html-tag"; done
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
re.search(r'cpu<limit -> (\w+)', TEXT)
re.search(r'i<b', TEXT)
re.search(r'[a-z]+<[a-z]+', TEXT)
re.search(r'(\d+)<[a-z]+', TEXT)
re.search(r'<<EOF', TEXT)
re.search(r'"GET"[ ,]*:', TEXT)
re.search(r'"a"(?:\s|,)*:', TEXT)
re.search(r'("a")|(:)', TEXT)
re.search(r'cpu<(limit|max)', TEXT)
re.search(r'<(https?://[^>]+)>', TEXT)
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
  test_shell_regex_parse_rejects_structured_extraction \
  test_shell_regex_parse_accepts_parsers_text_and_legacy \
  test_shell_regex_parse_allow_annotation \
  test_shell_regex_parse_lexer_shapes \
  test_python_regex_parse_ratchet \
  test_python_regex_parse_allow_and_span \
  test_regex_parse_fails_closed \
  test_regex_parse_git_states \
  -- "$@"
