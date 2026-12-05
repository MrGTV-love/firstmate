#!/usr/bin/env bash
# Usage (from the repository root): seeded-violations.sh <scratch-dir>
# Builds disposable copies of base and head, seeds one violation per run, and
# records the exit status of the CI step command and of the test suite.
set -u
BASE=5d3e554017f649533ab88b5cd6c068585e150959
HEAD_SHA=7b373b67fe20c14bca3303b83ac2e92b9f783802
S=$1
mk() {  # <name> <commit>
  rm -rf "$S/$1"; mkdir -p "$S/$1"
  git archive "$2" | tar -x -C "$S/$1"
  git -C "$S/$1" init -q
  git -C "$S/$1" add -A
  git -C "$S/$1" -c user.name=lab -c user.email=lab@example.invalid -c core.hooksPath=/dev/null commit -qm seed
}
run() {  # <copy> <command...>
  local d=$1 out rc; shift
  out=$(cd "$S/$d" && "$@" 2>&1); rc=$?
  echo "[$d] \$ $* -> exit=$rc"
  printf '%s\n' "$out" | grep -E '^(not ok|VIOLATION|fm-test-size-guard:|FM_TEST_SIZE|LINT_SUMMARY)|G-1[01]' | cut -c1-260 | head -8 | sed 's/^/    /'
}
for side in base:$BASE head:$HEAD_SHA; do
  n=${side%%:*} c=${side#*:}

  echo "== seed A: new 1001-line test file ($n)"
  mk "$n-size" "$c"
  seq 1001 | sed 's/^/# /' > "$S/$n-size/tests/fm-zz-seeded.test.sh"
  run "$n-size" bin/fm-test-size-guard.sh
  run "$n-size" tests/fm-test-size-guard.test.sh

  echo "== seed B: registry R4 violation ($n)"
  mk "$n-r4" "$c"
  f="$S/$n-r4/docs/guards/registry.json"
  jq '.guards[0].fail_direction = "sometimes"' "$f" > "$f.new" && mv "$f.new" "$f"
  run "$n-r4" bin/fm-guard-lint.sh --mode enforce --counts
  run "$n-r4" tests/fm-guard-audit-closure.test.sh
done

echo "== break C: size guard cap raised to 5000 (head); the kept unit cases must fail"
mk head-broken-size "$HEAD_SHA"
sed -i.bak 's/^MAX_LINES=1000$/MAX_LINES=5000/' "$S/head-broken-size/bin/fm-test-size-guard.sh"
run head-broken-size tests/fm-test-size-guard.test.sh

echo "== break D: lint stops flagging an invalid R4 value (head); closure G-11 must fail"
mk head-broken-lint "$HEAD_SHA"
sed -i.bak "s/\*) violation R4 \"\$id\" \"fail_direction '\$fail' is not closed or open\" ;;/*) : ;;/" "$S/head-broken-lint/bin/fm-guard-lint.sh"
(cd "$S/head-broken-lint" && git diff --stat -- bin/fm-guard-lint.sh | tail -1)
run head-broken-lint tests/fm-guard-lint.test.sh
run head-broken-lint tests/fm-guard-audit-closure.test.sh
