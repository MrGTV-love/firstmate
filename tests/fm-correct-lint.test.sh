#!/usr/bin/env bash
# Behavior tests for bin/fm-correct-lint.py.
#
# Invariant: new/modified lines in bin/*.sh cannot add unguarded "${ARR[@]}" or
# ${#ARR[@]} on empty-initialized arrays under set -u; new/modified lines in
# JSON-parsing bin/*.py or ci/*.py cannot use isinstance(..., int) without
# excluding bool; and bin/fm-pr-auto-review.py CLASSES stays aligned with
# bin/fm-review-runner.py protected-class prompt wording.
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
  # Red case: a NUL byte fails closed as a finding on every Python (ValueError before 3.12, SyntaxError after).
  printf '# \0\n' >>"$repo/bin/fm-review-runner.py"
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on a NUL byte in fm-review-runner.py, got $rc: $out"
  case "$out" in
    *Traceback*) fail "traceback instead of a finding for a NUL byte in fm-review-runner.py: $out" ;;
    *'fm-review-runner.py: cannot parse Python AST'*) ;;
    *) fail "expected a parse finding for a NUL byte in fm-review-runner.py, got: $out" ;;
  esac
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

test_direct_gh_pr_merge_shell_bypasses_refused() {
  local repo out rc snippet target
  repo=$(make_repo direct-merge-shell)
  mkdir -p "$repo/bin/backends"

  for target in "$repo/bin/helper.sh" "$repo/bin/backends/helper.sh"; do
    for snippet in \
      'gh pr merge 123 --squash' \
      'gh -R owner/repo pr merge 1' \
      'command gh-axi pr merge 1' \
      'env FOO=1 gh pr merge 1'; do
      cat >"$target" <<SH
#!/usr/bin/env bash
$snippet
SH
      rc=0
      out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
      [ "$rc" -eq 1 ] || fail "expected exit 1 on shell '$snippet' in $target, got $rc: $out"
      case "$out" in
        *'bin/fm-pr-merge.sh'*) ;;
        *) fail "expected error naming bin/fm-pr-merge.sh for '$snippet' in $target, got: $out" ;;
      esac
    done
    rm -f "$target"
  done

  # Green cases: comments mentioning gh pr merge pass, and bin/fm-pr-merge.sh itself may invoke gh pr merge.
  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
out="$(gh pr merge 123 --squash)"
echo "$out"
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on double-quoted command substitution \"\$(gh pr merge ...)\""

  # Shell-executed, piped-shell, Python-executed, and unquoted-$(...) heredocs must all fail closed (exit 1).
  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
bash <<'EOF'
gh pr merge 123 --squash
EOF
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on bash <<'EOF' executable heredoc"

  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
cat <<'EOF' | env sh
gh-axi pr merge 123 --squash
EOF
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on cat <<'EOF' | env sh executable heredoc"

  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
python3 - <<'PY'
import subprocess
subprocess.run(["gh", "pr", "merge", "123"])
PY
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on python3 - <<'PY' executable heredoc"

  # A NUL byte on a later line of an embedded program fails closed; ast.parse reports no line for it.
  printf '%s\n' '#!/usr/bin/env bash' "python3 - <<'PY'" 'x = 1' 'y = 2' PY >"$repo/bin/helper.sh"
  git -C "$repo" add -A
  git -C "$repo" -c user.name=f -c user.email=f@example.invalid commit -q -m embedded
  printf '%s\n' '#!/usr/bin/env bash' "python3 - <<'PY'" 'x = 1' >"$repo/bin/helper.sh"
  printf 'y = 2 # \0\nPY\n' >>"$repo/bin/helper.sh"
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base HEAD 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on a NUL byte in an embedded Python program, got $rc: $out"
  case "$out" in
    *Traceback*) fail "traceback instead of a finding for a NUL byte in an embedded Python program: $out" ;;
    *'bin/helper.sh:'*'cannot parse Python AST'*) ;;
    *) fail "expected a parse finding for a NUL byte in an embedded Python program, got: $out" ;;
  esac

  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
cat <<EOF
$(gh pr merge 123 --squash)
EOF
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on unquoted heredoc command substitution"

  # Multiline bash -c '...' and multiline double-quoted "$(...)" must fail closed (exit 1).
  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
bash -c '
echo before
gh pr merge 123 --squash
'
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on multiline bash -c '... gh pr merge ...'"

  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
msg="line 1
$(gh-axi pr merge 123 --squash)
line 3"
echo "$msg"
SH
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on multiline double-quoted command substitution"

  cat >"$repo/bin/helper.sh" <<'SH'
#!/usr/bin/env bash
# gh pr merge 123 --squash
msg='multiline literal prose:
gh pr merge 123 --squash
is never executed'
printf '%s\n' "$msg"
# command gh-axi pr merge 1
cat <<'EOF'
Never run:
gh pr merge 123
EOF
gh --help pr merge
echo ok
SH
  cat >"$repo/bin/fm-pr-merge.sh" <<'SH'
#!/usr/bin/env bash
gh pr merge 123 --squash
SH
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 for shell comments, heredoc prose, --help, and bin/fm-pr-merge.sh"
  pass "direct gh pr merge lint rejects shell bypasses (including flag-interposed and wrappers) while allowing comments and bin/fm-pr-merge.sh"
}

test_direct_gh_pr_merge_python_bypasses_refused() {
  local repo out rc
  repo=$(make_repo direct-merge-py)
  mkdir -p "$repo/ci"

  cat >"$repo/ci/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
subprocess.run(["gh", "pr", "merge", "1"], check=True)
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python subprocess [\"gh\", \"pr\", \"merge\", \"1\"], got $rc: $out"
  case "$out" in
    *'bin/fm-pr-merge.sh'*) ;;
    *) fail "expected error naming bin/fm-pr-merge.sh for Python gh list form, got: $out" ;;
  esac

  cat >"$repo/ci/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
subprocess.run(["gh-axi", "--repo", "x/y", "pr", "merge", "1"], check=True)
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python subprocess [\"gh-axi\", \"--repo\", \"x/y\", \"pr\", \"merge\"], got $rc: $out"
  case "$out" in
    *'bin/fm-pr-merge.sh'*) ;;
    *) fail "expected error naming bin/fm-pr-merge.sh for Python gh-axi --repo list form, got: $out" ;;
  esac

  rm -f "$repo/ci/helper.py"
  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
subprocess.run("gh pr merge 1 --squash", shell=True, check=True)
PY
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python subprocess string 'gh pr merge 1 --squash', got $rc: $out"
  case "$out" in
    *'bin/fm-pr-merge.sh'*) ;;
    *) fail "expected error naming bin/fm-pr-merge.sh for Python string form, got: $out" ;;
  esac

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import os, subprocess
def bad():
    cmd: list[str] = ["gh", "pr", "merge", "1"]
    subprocess.run(cmd)
def unrelated():
    cmd = ["echo", "ok"]
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on scoped AnnAssign cmd bypass even when later function rebinds cmd"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import os
os.execvp("gh", ["gh", "pr", "merge", "1"])
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on os.execvp gh pr merge"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
extra_args = sys.argv[1:]
subprocess.run(["gh", "pr", "merge"] + extra_args, check=True)
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on dynamically extended ['gh', 'pr', 'merge'] + extra_args"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
subprocess.run(["gh-axi", "pr", "merge", *sys.argv[1:]], check=True)
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on starred ['gh-axi', 'pr', 'merge', *extra]"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
args = ["gh", "pr"]
args.append("merge")
subprocess.run(args, check=True)
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python list .append('merge')"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
base = ["gh"]
args = base.copy()
args.extend(["pr", "merge", "1"])
subprocess.run(args, check=True)
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python list .copy() + .extend(['pr', 'merge'])"

  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess
args = ["gh-axi", "merge"]
args.insert(1, "pr")
args += ["123", "--squash"]
subprocess.run(args, check=True)
PY
  rc=0
  python3 "$LINT" --root "$repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on Python list .insert(1, 'pr') and +="

  # Green case: Python comments, non-merge mutated/extended subprocess calls, and non-executing functions pass.
  cat >"$repo/bin/helper.py" <<'PY'
#!/usr/bin/env python3
import subprocess, sys
# subprocess.run(["gh", "pr", "merge", "1"])
def run_safe(extra_args):
    cmd = ["git"]
    cmd.append("status")
    cmd += extra_args
    subprocess.run(cmd, check=True)
def build_doc_tokens():
    cmd = ["gh", "pr"]
    cmd.append("merge")
    return len(cmd)
PY
  cat >"$repo/ci/helper.py" <<'PY'
#!/usr/bin/env python3
# gh-axi pr merge 123 --squash
print("ok")
PY
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "expected exit 0 when gh pr merge appears only in Python comments"

  # Diff-ratchet witnesses with UNCHANGED subprocess.run(args) call line:
  # commit an existing multiline list + subprocess.run(args) onto main, then touch ONLY an interior element or mutation line.
  local ratchet_repo
  ratchet_repo=$(make_repo direct-merge-py-ratchet)
  mkdir -p "$ratchet_repo/bin"
  cat >"$ratchet_repo/bin/existing.py" <<'PY'
#!/usr/bin/env python3
import subprocess
args = [
    "gh",
    "pr",
    "view",
]
# placeholder
subprocess.run(args, check=True)
PY
  git -C "$ratchet_repo" add bin/existing.py
  git -C "$ratchet_repo" -c user.name=Test -c user.email=test@example.invalid commit -qm "baseline multiline subprocess args"
  git -C "$ratchet_repo" checkout -qb feat/ratchet-edit

  # 1. Changing only interior element "view" -> "merge" (first line of args=[ and subprocess.run line both unchanged) MUST fail!
  sed 's/"view"/"merge"/' "$ratchet_repo/bin/existing.py" > "$ratchet_repo/bin/existing.py.tmp"
  mv "$ratchet_repo/bin/existing.py.tmp" "$ratchet_repo/bin/existing.py"
  rc=0
  python3 "$LINT" --root "$ratchet_repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when interior multiline list element changes 'view' -> 'merge' with unchanged subprocess.run(args)"

  # 2. Replacing only '# placeholder' with mutation 'args.pop(); args.append("merge")' or 'args[-1] = "merge"' with unchanged args=[ and subprocess.run(args) MUST fail!
  git -C "$ratchet_repo" checkout -- bin/existing.py
  sed 's/# placeholder/args.pop(); args.append("merge")/' "$ratchet_repo/bin/existing.py" > "$ratchet_repo/bin/existing.py.tmp"
  mv "$ratchet_repo/bin/existing.py.tmp" "$ratchet_repo/bin/existing.py"
  rc=0
  python3 "$LINT" --root "$ratchet_repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when only mutation line args.append('merge') is added before unchanged subprocess.run(args)"

  git -C "$ratchet_repo" checkout -- bin/existing.py
  sed 's/# placeholder/args[-1] = "merge"/' "$ratchet_repo/bin/existing.py" > "$ratchet_repo/bin/existing.py.tmp"
  mv "$ratchet_repo/bin/existing.py.tmp" "$ratchet_repo/bin/existing.py"
  rc=0
  python3 "$LINT" --root "$ratchet_repo" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when only subscript mutation args[-1] = 'merge' is added before unchanged subprocess.run(args)"

  # 3. Compliant non-merge interior edit ("view" -> "status") with unchanged subprocess.run(args) MUST pass (exit 0)!
  git -C "$ratchet_repo" checkout -- bin/existing.py
  sed 's/"view"/"status"/' "$ratchet_repo/bin/existing.py" > "$ratchet_repo/bin/existing.py.tmp"
  mv "$ratchet_repo/bin/existing.py.tmp" "$ratchet_repo/bin/existing.py"
  python3 "$LINT" --root "$ratchet_repo" --base main >/dev/null \
    || fail "expected exit 0 on compliant non-merge interior list edit ('view' -> 'status') with unchanged subprocess.run(args)"
  pass "direct gh pr merge lint rejects Python subprocess list and shell-string bypasses while allowing comments"
}

fm_test_run_cases \
  test_bash32_empty_array_ratchet \
  test_strict_int_json_ratchet \
  test_protected_classes_drift \
  test_review_runner_no_shell_tools \
  test_heavy_pr_matrix_workflow_guard \
  test_direct_gh_pr_merge_shell_bypasses_refused \
  test_direct_gh_pr_merge_python_bypasses_refused \
  -- "$@"
