#!/usr/bin/env bash
# Behavior specification: bin/fm-defaults-lint.py reads a number written with digit
# separators (10_000) as the number it is, and reads nothing else differently.
# Boundary: the check run against disposable git repositories; every expectation is
# the report of the same line written without separators, or no report at all.
# shellcheck disable=SC2016 # Fixtures write literal ${VAR:-default} text into files.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-defaults-digits)
LINT="$ROOT/bin/fm-defaults-lint.py"
REPO="$TMP/repo"

commit_all() {
  git -C "$REPO" add -A
  git -C "$REPO" -c user.name=f -c user.email=f@example.invalid commit -q --allow-empty -m "$1"
}

registry() {  # [<name> <value>]: the owner's one ruling, for bin/sample.py
  python3 - "$REPO/docs/defaults/registry.json" "$@" <<'PY'
import json, sys
rows = [dict(id="r", file="bin/sample.py", name=sys.argv[2], value=sys.argv[3], provenance="owner-approved",
             owner_quote="owner words", owner_date="2026-12-06")] if len(sys.argv) > 2 else []
json.dump(dict(schema_version=1, system="fixture", defaults=rows), open(sys.argv[1], "w"))
PY
}

# The report for one added line: "<exit code> <name>=<value>:<kind>...", with the line
# above it as <note>. The message is left out because it repeats the value.
report() {  # <file> <line> [<note>]
  local rc=0 out
  printf '%s\n%s\n' "${3:-#}" "$2" > "$REPO/$1"
  out=$(python3 "${LINT_UNDER_TEST:-$LINT}" --root "$REPO" --base main --today 2026-12-12 --json 2> "$TMP/stderr") || rc=$?
  rm -f "${REPO:?}/$1"
  printf '%s ' "$rc"
  printf '%s' "$out" | python3 -c '
import json, sys
print(" ".join("%s=%s:%s" % (v.get("name"), v.get("value"), v["kind"]) for v in json.load(sys.stdin)["violations"]))'
}

same_as_plain() {  # <file> <grouped line> <plain line> <what the plain report must contain>
  local grouped plain
  grouped=$(report "$1" "$2")
  plain=$(report "$1" "$3")
  case "$plain" in *"$4"*) ;; *) fail "fixture: '$3' must be judged as $4, got: $plain" ;; esac
  [ "$grouped" = "$plain" ] || fail "'$2' is judged as '$grouped', but '$3' as '$plain'"
}

mkdir -p "$REPO/bin" "$REPO/docs/defaults"
registry
git -C "$REPO" init -q -b main
commit_all base
git -C "$REPO" checkout -q -b topic

test_grouped_constants_are_judged_as_the_plain_number() {
  local grouped plain value
  while IFS='|' read -r grouped plain value; do
    same_as_plain bin/sample.py "RETRY_LIMIT = $grouped" "RETRY_LIMIT = $plain" "RETRY_LIMIT=$value:unratified_default"
    same_as_plain bin/sample.py "RETRY_LIMIT = $grouped  # why" "RETRY_LIMIT = $plain" "RETRY_LIMIT=$value:"
  done <<'ROWS'
10_000|10000|10000
5_0|50|50
60 * 1_000|60 * 1000|60000
1_000 + 2_0 - 1|1000 + 20 - 1|1019
1_000*6_0|1000*60|60000
1_000.5|1000.5|1000.5
0.000_5|0.0005|0.0005
1_0.2_5|10.25|10.25
ROWS
  same_as_plain bin/sample.py "CALL_TIMEOUT_SECS = 10_000" "CALL_TIMEOUT_SECS = 10000" "CALL_TIMEOUT_SECS=10000:unmeasured_time_limit"
  pass "a grouped constant gets the plain number's name, value and refusal"
}

test_grouped_environment_defaults_are_judged_as_the_plain_number() {
  local grouped plain value
  while IFS='|' read -r grouped plain value; do
    same_as_plain bin/sample.py "x = os.environ.get('FM_RETRY_LIMIT', $grouped)" "x = os.environ.get('FM_RETRY_LIMIT', $plain)" "FM_RETRY_LIMIT=$value:"
    same_as_plain bin/sample.py "x = int(os.getenv('FM_RETRY_LIMIT', \"$grouped\"))" "x = int(os.getenv('FM_RETRY_LIMIT', \"$plain\"))" "FM_RETRY_LIMIT=$value:"
  done <<'ROWS'
1_000|1000|1000
60 * 1_000|60 * 1000|60000
1_000.5|1000.5|1000.5
1_000.|1000.|1000.
.1_000|.1000|.1000
1_0e1_0|10e10|10e10
1_0.5E-1_0|10.5E-10|10.5E-10
ROWS
  pass "a grouped environment default, bare or quoted, gets the plain number's report"
}

test_one_ruling_covers_every_spelling_of_its_number() {
  local spelling got
  for spelling in 10000 10_000 1_0000; do
    registry RETRY_LIMIT 10000
    got=$(report bin/sample.py "RETRY_LIMIT = $spelling")
    [ "$got" = "0 " ] || fail "$spelling must pass under the owner's ruling for 10000: $got"
    registry RETRY_LIMIT 1000
    got=$(report bin/sample.py "RETRY_LIMIT = $spelling")
    [ "$got" = "1 RETRY_LIMIT=10000:unratified_default" ] || fail "$spelling must be refused under the ruling for 1000: $got"
  done
  for spelling in 1000. 1_000.; do
    registry FM_RETRY_LIMIT 1000.
    got=$(report bin/sample.py "x = os.environ.get('FM_RETRY_LIMIT', $spelling)")
    [ "$got" = "0 " ] || fail "the environment default $spelling must pass under the ruling for 1000.: $got"
  done
  registry
  pass "a ruling accepts every spelling of its number and no spelling of another"
}

test_a_measurement_covers_every_spelling_of_its_number() {
  local rest='date=2026-12-12 host=Mac-Studio margin=3 samples=1800 max=200 stopped=0 runaway=stalled-read' spelling got
  for spelling in 10000 10_000; do
    got=$(report bin/sample.py "CALL_TIMEOUT_SECS = $spelling" "# measured: value=10000 $rest")
    [ "$got" = "0 " ] || fail "$spelling must pass on a measurement of 10000: $got"
    for value in 1000 10_000; do
      got=$(report bin/sample.py "CALL_TIMEOUT_SECS = $spelling" "# measured: value=$value $rest")
      [ "$got" = "1 CALL_TIMEOUT_SECS=10000:unmeasured_time_limit" ] || fail "$spelling must be refused on a note for value=$value: $got"
    done
  done
  pass "a measurement covers its number however the code spells it, and a note keeps its own plain format"
}

test_every_other_text_is_left_alone() {
  local value got
  # None of these is a number in full, so none is rewritten, even where a part looks like one.
  while IFS= read -r value; do
    got=$(report bin/sample.py "RETRY_LIMIT = $value")
    [ "$got" = "0 " ] || fail "the constant '$value' is not a number and must not be judged: $got"
    case "$value" in *[\"\(]*) continue ;; esac
    got=$(report bin/sample.py "x = os.environ.get('FM_RETRY_LIMIT', $value)")
    [ "$got" = "1 FM_RETRY_LIMIT=$value:unratified_default" ] || fail "the environment default '$value' must be reported as written: $got"
  done <<'ROWS'
_1_0
1_0_
1__0
1__0_0
1_0 * _2_0
1_000 + RETRY_1_0
RETRY_1_0
v1_0
0x1_0
1_0.0.1
1_0._5
1_0_.5
._1_0
1_0e_5
1_0e
"1_000"
int(1_000)
ROWS
  got=$(report bin/sample.sh 'V=${FM_RETRY_LIMIT:-1_000}')
  [ "$got" = "1 FM_RETRY_LIMIT=1_000:unratified_default" ] || fail "1_000 is text in a shell default: $got"
  got=$(report bin/sample.sh 'RETRY_LIMIT=1_000')
  [ "$got" = "0 " ] || fail "1_000 is text in a shell assignment: $got"
  got=$(report bin/sample.py 'PAGE_WIDTH = 1_000')
  [ "$got" = "0 " ] || fail "a name that is no default stays ignored: $got"
  pass "malformed numbers, mixed expressions, names, strings, calls and shell text keep their result"
}

test_only_added_lines_are_judged() {
  local rc=0 out
  git -C "$REPO" checkout -q main
  printf 'RETRY_LIMIT = 5_0\n' > "$REPO/bin/old.py"
  commit_all "a default from before this check"
  git -C "$REPO" checkout -q -B topic
  printf 'CALL_TIMEOUT_SECS = 10_000\n' >> "$REPO/bin/old.py"
  commit_all "add one line"
  out=$(python3 "${LINT_UNDER_TEST:-$LINT}" --root "$REPO" --base main --today 2026-12-12 --json 2> "$TMP/stderr") || rc=$?
  printf '%s' "$out" | python3 -c '
import json, sys
got = [(v["file"], v["line"], v["name"], v["value"]) for v in json.load(sys.stdin)["violations"]]
assert got == [("bin/old.py", 2, "CALL_TIMEOUT_SECS", "10000")], got' || fail "only the added line may be reported (rc=$rc): $out"
  pass "a grouped default already on the base is not reported"
}

test_grouped_constants_are_judged_as_the_plain_number
test_grouped_environment_defaults_are_judged_as_the_plain_number
test_one_ruling_covers_every_spelling_of_its_number
test_a_measurement_covers_every_spelling_of_its_number
test_every_other_text_is_left_alone
test_only_added_lines_are_judged
