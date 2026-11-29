#!/usr/bin/env bash
# Drive bin/fm-test-run.sh selection in a disposable snapshot of the checkout.
# Usage: selection.sh <checkout>
set -u
S=$(mktemp -d "${TMPDIR:-/tmp}/fm-sel.XXXXXX")
trap 'rm -rf "$S"' EXIT
git -C "$1" archive HEAD | tar -x -C "$S"
cd "$S" || exit 1
git init -q && git add -A && git -c user.name=t -c user.email=t@t.invalid commit -qm snap
NEW=(fm-teardown-pipeline fm-teardown-locks fm-teardown-bundle fm-teardown-bundle-sweep fm-teardown-pool-pending fm-teardown-pool-rerun fm-teardown-kept-helper fm-teardown-kept-e2e fm-open-loops-silence fm-open-loops-inbox fm-open-loops-drain fm-open-loops-batch fm-open-loops-delivery fm-watch-triage-waits-wedge)
for f in $(bin/fm-test-run.sh --list-families); do
  bin/fm-test-run.sh --list --family "$f" | sed "s|\$| $f|"
done > "$S/.families"
echo "== each new split file: family membership, and selectable alone"
for n in "${NEW[@]}"; do
  alone=$(bin/fm-test-run.sh --list "tests/$n.test.sh")
  printf '  %-34s family=%-28s alone=%s\n' "$n" "$(awk -v s="tests/$n.test.sh" '$1==s{printf "%s%s", c, $2; c=","}' "$S/.families")" "$([ "$alone" = "tests/$n.test.sh" ] && echo ok || echo BAD)"
done
for p in bin/fm-fleet-snapshot.sh bin/fm-open-loops.sh bin/fm-teardown.sh tests/fm-teardown-helpers.sh tests/fm-teardown-bundle-helpers.sh tests/fm-watch-triage-helpers.sh; do
  printf '\n' >> "$p"
  echo; echo "== --changed --base HEAD after touching $p"
  sel=$(bin/fm-test-run.sh --list --changed --base HEAD 2>&1); rc=$?
  echo "  exit=$rc total_selected=$(printf '%s\n' "$sel" | grep -c '^tests/')"
  printf '%s\n' "$sel" | grep -E 'fm-open-loops|fm-teardown|waits-(declared|wedge)' | sed 's/^/  /'
  git checkout -q -- "$p"
done
