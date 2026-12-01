#!/usr/bin/env bash
# Driver: lane shards, changed selection, coverage. Run from the worktree root.
BASE=6df9ebb3aa473d92e9bb75afeaa5f63af46626d9
T=$(mktemp -d)
echo "## lane shards: union of portable-serial K/14 equals the whole lane"
bin/fm-test-run.sh --list --lane portable-serial | sort > "$T/all"; echo "whole lane count=$(wc -l < "$T/all")"
: > "$T/u"; for k in $(seq 1 14); do bin/fm-test-run.sh --list --lane portable-serial --shard "$k/14" >> "$T/u" || echo FAIL; done
echo "union total=$(wc -l < "$T/u") unique=$(sort -u "$T/u" | wc -l) duplicates=$(sort "$T/u" | uniq -d | wc -l)"
sort "$T/u" | diff -q - "$T/all" && echo "UNION == LANE (exact)"
bin/fm-test-run.sh --list --lane portable-serial --shard 3/14 > "$T/a"; bin/fm-test-run.sh --list --lane portable-serial-3of14 > "$T/b"
diff -q "$T/a" "$T/b" && echo "--shard 3/14 == lane portable-serial-3of14"
for l in "portable-family-parallel 8" "real-herdr-gated 3" "portable-parallel 2"; do
  set -- $l
  bin/fm-test-run.sh --list --lane "$1" 2>/dev/null | sort > "$T/w"; : > "$T/u"
  for k in $(seq 1 "$2"); do bin/fm-test-run.sh --list --lane "$1" --shard "$k/$2" >> "$T/u"; done
  echo "$1: whole=$(wc -l < "$T/w") union=$(wc -l < "$T/u") dup=$(sort "$T/u" | uniq -d | wc -l)"
done
echo "## bad shard specs are refused"
for s in 1/2 15/14 0/14 x; do echo "\$ --list --lane portable-serial --shard $s"; bin/fm-test-run.sh --list --lane portable-serial --shard "$s"; echo "rc=$?"; done
echo "## other queries"
echo "\$ --modeled-lane-ms --lane portable-parallel-1"; bin/fm-test-run.sh --modeled-lane-ms --lane portable-parallel-1; echo "rc=$?"
echo "\$ --concurrent-safe-family-jobs-max pr-forge"; bin/fm-test-run.sh --concurrent-safe-family-jobs-max pr-forge; echo "rc=$?"
echo "\$ --list --family orca"; bin/fm-test-run.sh --list --family orca; echo "rc=$?"
echo "\$ --list --family nope"; bin/fm-test-run.sh --list --family nope; echo "rc=$?"
echo "\$ --changed --base $BASE --list"; bin/fm-test-run.sh --changed --base "$BASE" --list > "$T/ch"; echo "rc=$? selected=$(wc -l < "$T/ch") of 470"
grep -E "fm-test-run|fm-cpu-pass|isolation-proof|fm-lint\." "$T/ch"
echo "\$ scheduler plan --changed-path docs/cpu-pass-pool.md --query-mode list"
python3 bin/fm_test_scheduler.py plan --repo-root . --changed-path docs/cpu-pass-pool.md --query-mode list --base "$BASE"; echo "rc=$?"
echo "\$ scheduler plan --changed-path bin/fm-cpu-pass.py --query-mode list"
python3 bin/fm_test_scheduler.py plan --repo-root . --changed-path bin/fm-cpu-pass.py --query-mode list --base "$BASE"; echo "rc=$?"
echo "## coverage"
echo "\$ --check-coverage"; bin/fm-test-run.sh --check-coverage; echo "rc=$?"
echo "## adversarial: add an unmapped test file, then check coverage"
printf '#!/usr/bin/env bash\nexit 0\n' > tests/zz-unmapped-probe.test.sh; chmod +x tests/zz-unmapped-probe.test.sh
bin/fm-test-run.sh --check-coverage; echo "rc=$?"
mv tests/zz-unmapped-probe.test.sh "$T/"
echo "## after removal"; bin/fm-test-run.sh --check-coverage >/dev/null; echo "rc=$?"
