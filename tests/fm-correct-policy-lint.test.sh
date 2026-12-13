#!/usr/bin/env bash
# Behavior tests for bin/fm_correct_policy_lint.py (Rules A, B, and C).
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-correct-policy-lint)
LINT="$ROOT/bin/fm-correct-lint.py"

make_repo() {
  local dir="$TMP/$1"
  rm -rf "$dir"
  mkdir -p "$dir/bin" "$dir/ci" "$dir/tests" "$dir/.github/workflows"
  cat >"$dir/bin/base.sh" <<'SH'
#!/usr/bin/env bash
set -u
echo ok
SH
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$dir" checkout -q -b topic
  printf '%s\n' "$dir"
}

expect_lint_fail() {
  local repo=$1 needle=$2 label=$3 out rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "$label: expected exit 1, got $rc: $out"
  case "$out" in
    *"$needle"*) ;;
    *) fail "$label: expected '$needle' in output, got: $out" ;;
  esac
}

expect_lint_pass() {
  local repo=$1 label=$2 out rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "$label: expected exit 0, got $rc: $out"
}

test_rule_a_bash_invoking_py() {
  local repo i

  # Red shell cases (all must name python3).
  local -a sh_bad=(
    'bash foo.py'
    'bash -x tests/bar.py'
    'env bash a.py'
    "bash -c 'bash b.py'"
    $'bash <<\'EOF\'\nbash c.py\nEOF'
  )
  for ((i = 0; i < ${#sh_bad[@]}; i++)); do
    repo=$(make_repo "ra-sh-$i")
    printf '%s\n' "${sh_bad[$i]}" >"$repo/bin/bad.sh"
    expect_lint_fail "$repo" "python3" "rule-a shell bad #$i"
  done

  # Red Python cases (subprocess + vector/positional exec/spawn).
  local -a py_bad=(
    "import subprocess\nsubprocess.run(['bash', 'x.py'])"
    "import subprocess\nsubprocess.run('bash x.py', shell=True)"
    "import os\nos.system('bash x.py')"
    "import os\nos.execv('/bin/bash', ['bash', 'bin/foo.py'])"
    "import os\nos.execve('/bin/bash', ['bash', 'bin/foo.py'], {})"
    "import os\nos.spawnv(os.P_WAIT, '/bin/bash', ['bash', 'bin/foo.py'])"
    "import os\nos.spawnvpe(os.P_WAIT, 'bash', ['bash', 'bin/foo.py'], {})"
    "import os\nos.execl('/bin/bash', 'custom0', 'bin/foo.py')"
    "import os\nos.execle('/bin/bash', 'bash', 'bin/foo.py', {})"
    "import os\nos.spawnl(os.P_WAIT, '/bin/bash', 'bash', 'bin/foo.py')"
    "import os\nos.spawnle(os.P_WAIT, '/bin/bash', 'bash', 'bin/foo.py', {})"
  )
  for ((i = 0; i < ${#py_bad[@]}; i++)); do
    repo=$(make_repo "ra-py-$i")
    printf '%s\n' "${py_bad[$i]}" >"$repo/bin/bad.py"
    expect_lint_fail "$repo" "python3" "rule-a py bad #$i"
  done

  # Green shell & Python cases.
  repo=$(make_repo "ra-good")
  cat >"$repo/bin/good.sh" <<'SH'
#!/usr/bin/env bash
# bash foo.py
bash -x bin/helper.sh
bash -c 'echo ok' _ arg.py
bash foo.py # correct-lint: allow-bash-py
cat > /dev/null <<'SH_DOC'
bash data.py
SH_DOC
python3 - <<'PY_DOC'
import os
os.system("echo ok")
PY_DOC
SH
  cat >"$repo/bin/good.py" <<'PY'
import os, subprocess
os.execl('/usr/bin/python3', 'bash', 'bin/foo.py')
os.execv('/usr/bin/python3', ['bash', 'bin/foo.py'])
subprocess.run(['bash', 'bin/foo.py'], executable='/usr/bin/python3', check=False)
os.spawnl(os.P_WAIT, '/bin/bash', 'bash', 'bin/foo.sh')
subprocess.run(['bash', 'foo.py'], check=False)  # correct-lint: allow-bash-py
class X:
    def bash(self, arg: str) -> bool:
        return arg.endswith('.py')
X().bash('x.py')
PY
  expect_lint_pass "$repo" "rule-a green controls"
  pass "Rule A rejects bash->.py across shell/subprocess/exec/spawn and accepts safe controls"
}

test_rule_b_patterns_and_global_bypass() {
  local repo i
  local -a rb_bad=(
    'bin/dup.py|PROTECTED_PATTERNS = ("bin/fm-*", ".github/**")'
    'ci/dup.py|TRUSTED_PROTECTED_PATTERNS = ("bin/fm-pr-merge.sh",)'
    'bin/dup.sh|PROTECTED_PATTERNS="bin/fm-*"'
    'bin/bypass.py|if ruleset.get("bypass_actors"): raise SystemExit(1)'
    'ci/bypass.sh|jq -e ".bypass_actors | length == 0" rs.json'
  )
  for ((i = 0; i < ${#rb_bad[@]}; i++)); do
    local rel=${rb_bad[$i]%%|*} body=${rb_bad[$i]#*|}
    repo=$(make_repo "rb-bad-$i")
    printf '%s\n' "$body" >"$repo/$rel"
    expect_lint_fail "$repo" "$rel" "rule-b bad #$i"
  done

  repo=$(make_repo "rb-good")
  cat >"$repo/bin/good.py" <<'PY'
"""Check current_user_can_bypass instead of bypass_actors."""
# PROTECTED_PATTERNS comment only
def ok(detail: dict) -> bool:
    return detail.get("current_user_can_bypass") == "never"
PY
  cat >"$repo/tests/fixture.py" <<'PY'
PROTECTED_PATTERNS = ("bin/fm-*", ".github/**")
FIXTURE = {"bypass_actors": [{"actor_id": 1}]}
PY
  expect_lint_pass "$repo" "rule-b green controls"
  pass "Rule B rejects parallel protected globs and global bypass_actors checks"
}

test_rule_c_unguarded_pr_edited() {
  local repo i

  # Verify clean repo passes with zero PyYAML import (blocked sys.modules["yaml"] = None).
  PYTHONPATH="$ROOT/bin" python3 - <<'PY' "$ROOT" || fail "rule-c failed without PyYAML"
import sys
from pathlib import Path
sys.modules["yaml"] = None
import fm_correct_policy_lint as pl
assert pl.check_no_unguarded_pr_edited_trigger(Path(sys.argv[1])) == []
PY

  # Live .github/workflows/pr-gate.yml passes.
  repo=$(make_repo "rc-live")
  cp "$ROOT/.github/workflows/pr-gate.yml" "$repo/.github/workflows/pr-gate.yml"
  expect_lint_pass "$repo" "rule-c live pr-gate.yml"

  # Green synthetic variants: flow & block lists, pull_request + pull_request_target, preconditions.
  repo=$(make_repo "rc-green")
  cat >"$repo/.github/workflows/pr-gate.yml" <<'YAML'
name: PR Gate
on:
  pull_request:
    types: [opened, synchronize, reopened, edited]
  pull_request_target:
    types:
      - opened
      - synchronize
      - reopened
      - edited
jobs:
  plan:
    if: github.event.action != 'edited' || github.event.changes.base.ref.from != ''
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
  work:
    if: needs.plan.outputs.shards != '' && (github.event_name != 'pull_request' || github.event.action != 'edited' || github.event.changes.base.ref.from != '') && (github.event_name != 'pull_request_target' || github.event.action != 'edited' || github.event.changes.base.ref.from != '')
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
  always_job:
    if: always() && (github.event.action != 'edited' || github.event.changes.base.ref.from != '')
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
  vars_job:
    if: vars.ENABLE != '0' && (github.event.action != 'edited' || github.event.changes.base.ref.from != '')
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
YAML
  expect_lint_pass "$repo" "rule-c green variants"

  # Red cases.
  local -a wf_bad=(
    $'on:\n  pull_request:\n    types: [edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, reopened, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\' || always()\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\' || true\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: (github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\') && github.event.changes.base.ref.from != \'main\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: (github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\') && github.event.changes.base.ref.from != vars.BLOCKED\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: (github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\') && github.event.changes.base.ref.from == \'refs/heads/old\'\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: (github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\') && failure()\n    runs-on: ubuntu-latest\n'
    $'on:\n  pull_request_target:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event_name != \'pull_request\' || github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n    runs-on: ubuntu-latest\n'
    $'on:\n\tpull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: github.event.action != \'edited\' || github.event.changes.base.ref.from != \'\'\n'
    $'on:\n  pull_request: &base\n    types: [opened, synchronize, reopened, edited]\n  pull_request_target: *base\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\n'
    $'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs:\n  g:\n    if: (((\n'
  )
  for ((i = 0; i < ${#wf_bad[@]}; i++)); do
    repo=$(make_repo "rc-bad-$i")
    printf '%s' "${wf_bad[$i]}" >"$repo/.github/workflows/pr-gate.yml"
    expect_lint_fail "$repo" "pr-gate.yml" "rule-c bad #$i"
  done
  pass "Rule C enforces pure-stdlib YAML + edited guard and ordinary PR trigger invariants"
}

main() {
  test_rule_a_bash_invoking_py
  test_rule_b_patterns_and_global_bypass
  test_rule_c_unguarded_pr_edited
}

main "$@"
