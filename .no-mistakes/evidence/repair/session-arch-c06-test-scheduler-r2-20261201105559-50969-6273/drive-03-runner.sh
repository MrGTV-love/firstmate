#!/bin/bash
# Driver: real runs through bin/fm-test-run.sh under macOS /bin/bash 3.2,
# report artifacts, no-Python fallback, and the registered refusal sites.
# Run from the worktree root. Arg 1: evidence dir.
EV=$1
T=$(mktemp -d /tmp/fm-lab-runner.XXXXXX)
export FM_CPU_POOL_DIR="$T/pool"; mkdir -m 700 "$FM_CPU_POOL_DIR"
show() { echo; echo "\$ $*"; }
echo "bash: $(/bin/bash -c 'echo $BASH_VERSION')"

echo "## A. real run of two suites, serial, with JSON and JUnit reports"
show /bin/bash bin/fm-test-run.sh --jobs 1 --json run.json --junit-xml run.xml tests/fm-timeout-lib.test.sh tests/fm-gotmp.test.sh
timeout 600 /bin/bash bin/fm-test-run.sh --jobs 1 --json "$T/run.json" --junit-xml "$T/run.xml" \
  tests/fm-timeout-lib.test.sh tests/fm-gotmp.test.sh 2>&1 | grep -E 'exit=|FM_TEST_SUMMARY|fm-test-run:'
echo "rc=${PIPESTATUS[0]}"
python3 - "$T/run.json" "$T/run.xml" <<'PY'
import json, sys, xml.etree.ElementTree as ET
d = json.load(open(sys.argv[1]))
print("json summary:", d.get("summary"))
r = ET.parse(sys.argv[2]).getroot()
cases = r.findall(".//testcase")
print("junit testcases:", [c.get("name") for c in cases], "failures:", len(r.findall(".//failure")))
PY
cp "$T/run.json" "$EV/03-run.json"; cp "$T/run.xml" "$EV/03-run.xml"

echo "## B. a failing script makes the runner exit nonzero (disposable copy of bin/ and tests/)"
P="$T/primary"; mkdir -p "$P"; cp -R bin tests "$P/"
printf '#!/usr/bin/env bash\necho probe-ok\nexit 0\n' > "$P/tests/zz-probe-ok.test.sh"
printf '#!/usr/bin/env bash\necho probe-bad\nexit 7\n' > "$P/tests/zz-probe-bad.test.sh"
chmod +x "$P/tests/zz-probe-ok.test.sh" "$P/tests/zz-probe-bad.test.sh"
( cd "$P" && git init -q . && git add -A >/dev/null 2>&1 && git -c user.name=t -c user.email=t@example.invalid commit -q -m fixture )
# Hide python3: a PATH of symlinks to system tools, minus python and pip.
N="$T/nopy"; mkdir "$N"
for d in /usr/bin /bin /usr/sbin /sbin; do for c in "$d"/*; do b=${c##*/}
  case "$b" in python*|pip*) continue ;; esac
  [ -e "$N/$b" ] || ln -s "$c" "$N/$b" 2>/dev/null; done; done
echo "python3 on the stripped PATH: $(PATH="$N" /bin/bash -c 'command -v python3 || echo none')"

echo "## C. no-Python explicit-script fallback"
show 'PATH=<no python> bin/fm-test-run.sh --jobs 1 tests/zz-probe-ok.test.sh tests/zz-probe-bad.test.sh'
( cd "$P" && PATH="$N" timeout 120 /bin/bash bin/fm-test-run.sh --jobs 1 tests/zz-probe-ok.test.sh tests/zz-probe-bad.test.sh 2>&1 | grep -E 'exit=|FM_TEST_SUMMARY|fm-test-run:|CPU pass'; echo "rc=${PIPESTATUS[0]}" )
for sel in "--all" "--family orca" "--lane portable-serial" "--changed" "--check-coverage" "--list-families" "--jobs 2 tests/zz-probe-ok.test.sh"; do
  show "PATH=<no python> bin/fm-test-run.sh $sel"
  ( cd "$P" && PATH="$N" timeout 120 /bin/bash bin/fm-test-run.sh $sel 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}" )
done

echo "## D. registered refusal sites"
show 'FM_TASK_ID=task-1 bin/fm-test-run.sh --jobs 1 tests/zz-probe-ok.test.sh   (in a primary checkout)'
( cd "$P" && FM_TASK_ID=task-1 timeout 120 /bin/bash bin/fm-test-run.sh --jobs 1 tests/zz-probe-ok.test.sh 2>&1 | sed "s|$T|<tmp>|g" | tail -3; echo "rc=${PIPESTATUS[0]}" )
show 'control: same checkout, FM_TASK_ID unset, mapped script listing'
( cd "$P" && env -u FM_TASK_ID timeout 120 /bin/bash bin/fm-test-run.sh --list tests/fm-gotmp.test.sh 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}" )
show 'control: this task worktree with FM_TASK_ID=task-1 is not refused (listing)'
FM_TASK_ID=task-1 timeout 120 /bin/bash bin/fm-test-run.sh --list tests/fm-gotmp.test.sh 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"
UNPROVEN=$(bin/fm-test-run.sh --list --lane portable-serial | head -1)
show "bin/fm-test-run.sh --jobs 2 $UNPROVEN   (unproven script)"
timeout 120 /bin/bash bin/fm-test-run.sh --jobs 2 "$UNPROVEN" 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"
show 'bin/fm-test-run.sh --jobs 2 --lane portable-serial'
timeout 120 /bin/bash bin/fm-test-run.sh --jobs 2 --lane portable-serial 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"
show 'bin/fm-test-run.sh --jobs 2 --lane portable-serial-3of14'
timeout 120 /bin/bash bin/fm-test-run.sh --jobs 2 --lane portable-serial-3of14 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"
MAX=$(bin/fm-test-run.sh --concurrent-safe-family-jobs-max pr-forge)
show "bin/fm-test-run.sh --jobs $((MAX+1)) --family pr-forge   (family proven max is $MAX)"
timeout 120 /bin/bash bin/fm-test-run.sh --jobs $((MAX+1)) --family pr-forge 2>&1 | tail -2; echo "rc=${PIPESTATUS[0]}"

echo "## E. bad selections are usage errors"
for sel in "" "--all --family orca" "tests/does-not-exist.test.sh" "--jobs 0 tests/fm-gotmp.test.sh" "--bogus"; do
  show "bin/fm-test-run.sh $sel"
  timeout 120 /bin/bash bin/fm-test-run.sh $sel 2>&1 | tail -1; echo "rc=${PIPESTATUS[0]}"
done
rm -rf "$T"
