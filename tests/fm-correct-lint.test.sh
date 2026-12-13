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

test_pr_gate_no_full_runner_var_guard() {
  command -v python3 >/dev/null 2>&1 || fail "python3 is mandatory for pr-gate runner lint tests"
  command -v ruby >/dev/null 2>&1 || fail "ruby is mandatory for pr-gate runner lint tests"
  ruby -rpsych -rjson -e 'exit 0' >/dev/null 2>&1 || fail "ruby psych and json stdlibs are mandatory"
  python3 "$LINT" --root "$ROOT" --base HEAD >/dev/null || fail "expected live repo pr-gate.yml to pass"
  grep -q 'check_pr_gate_no_full_runner_var' "$ROOT/AGENTS.md" || fail "missing AGENTS.md rule entry"
  bash "$ROOT/bin/fm-doc-audience-check.sh" >/dev/null || fail "expected AGENTS.md to pass fm-doc-audience-check.sh"

  python3 - "$LINT" "$ROOT" "$TMP" <<'PY'
from __future__ import annotations
import errno, importlib.util, os, pathlib, shutil, signal, stat, subprocess, sys, time
from unittest import mock

lint_path, root_dir, tmp_root = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
spec = importlib.util.spec_from_file_location("fm_correct_lint_mod", str(lint_path))
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

pr778_wf = "name: PR Gate\non:\n  pull_request:\njobs:\n  contracts-linux:\n    runs-on: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) && vars.FM_LINUX_FULL_RUNNER || 'ubuntu-latest' }}\n    steps:\n      - run: echo ok\n"
clean_wf = "name: PR Gate\n# Comment mentioning vars.FM_LINUX_FULL_RUNNER is allowed.\non:\n  pull_request:\njobs:\n  contracts-linux:\n    runs-on: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) && 'fm-linux' || 'ubuntu-latest' }}\n    steps:\n      - run: echo ok\n"

def run_cli(repo: pathlib.Path, env: dict[str, str] | None = None, bound_sec: float = 5.0, lint_bin: pathlib.Path = lint_path) -> tuple[int, str]:
    t0 = time.monotonic()
    # fixed-wait: product-timeout - verifies check_pr_gate_no_full_runner_var completes within bounded 3.0s parser timeout
    p = subprocess.run([sys.executable, str(lint_bin), "--root", str(repo), "--base", "main"], capture_output=True, text=True, env=env, timeout=bound_sec)
    assert time.monotonic() - t0 < bound_sec
    combined = (p.stdout or "") + (p.stderr or "")
    assert "Traceback" not in combined, combined
    return p.returncode, combined

def init_repo(path: pathlib.Path, make_wf_dir: bool = True) -> pathlib.Path:
    path.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "-C", str(path), "init", "-q", "-b", "main"], check=True)
    (path / "README.md").write_text("seed\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(path), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(path), "-c", "user.name=T", "-c", "user.email=t@e.invalid", "commit", "-qm", "init"], check=True)
    if make_wf_dir:
        (path / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
    return path

repo = init_repo(tmp_root / "matrix-repo", make_wf_dir=False)
assert run_cli(repo)[0] == 0
(repo / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
assert run_cli(repo)[0] == 0
wf_yml, wf_yaml = repo / ".github" / "workflows" / "pr-gate.yml", repo / ".github" / "workflows" / "pr-gate.yaml"

no_yaml_dir = tmp_root / "no-pyyaml"
no_yaml_dir.mkdir(parents=True, exist_ok=True)
(no_yaml_dir / "yaml.py").write_text("raise ImportError('PyYAML blocked')\n", encoding="utf-8")
no_yaml_env = dict(os.environ, PYTHONPATH=f"{no_yaml_dir}:{os.environ.get('PYTHONPATH', '')}".rstrip(":"))

wf_yml.write_text(pr778_wf, encoding="utf-8")
for env_cand in (None, no_yaml_env):
    rc, out = run_cli(repo, env=env_cand)
    assert rc == 1 and ".github/workflows/pr-gate.yml:6: references FM_LINUX_FULL_RUNNER" in out and "literal 'fm-linux'" in out, out
wf_yml.unlink()
wf_yaml.write_text(pr778_wf, encoding="utf-8")
rc, out = run_cli(repo)
assert rc == 1 and ".github/workflows/pr-gate.yaml:6: references FM_LINUX_FULL_RUNNER" in out, out
wf_yml.write_text(clean_wf, encoding="utf-8")
rc, out = run_cli(repo)
assert rc == 1 and ".github/workflows/pr-gate.yaml:6:" in out and ".github/workflows/pr-gate.yml:" not in out, out
wf_yml.write_text(pr778_wf, encoding="utf-8")
wf_yaml.write_text(clean_wf, encoding="utf-8")
rc, out = run_cli(repo)
assert rc == 1 and ".github/workflows/pr-gate.yml:6:" in out and ".github/workflows/pr-gate.yaml:" not in out, out

wf_yml.write_text(clean_wf, encoding="utf-8")
assert run_cli(repo, env=no_yaml_env)[0] == 0
wf_yml.unlink()
assert run_cli(repo)[0] == 0
wf_yaml.unlink()
wf_yml.write_text(clean_wf, encoding="utf-8")
assert run_cli(repo)[0] == 0

d1_dir = tmp_root / "d1-bin"
d1_dir.mkdir(parents=True, exist_ok=True)
shutil.copy2(root_dir / "bin" / "fm-correct-lint.py", d1_dir / "fm-correct-lint.py")
shutil.copy2(root_dir / "bin" / "fm_correct_merge_lint.py", d1_dir / "fm_correct_merge_lint.py")
d1_driver = d1_dir / "d1-driver.py"
d1_driver.write_text(
    "import importlib.util, pathlib, sys\n"
    "p = pathlib.Path(__file__).with_name('fm-correct-lint.py')\n"
    "sp = importlib.util.spec_from_file_location('d1_lint', p)\n"
    "m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m)\n"
    "m.check_pr_gate_no_full_runner_var = lambda _root: []\n"
    "raise SystemExit(m.main())\n",
    encoding="utf-8",
)
wf_yml.write_text(pr778_wf, encoding="utf-8")
assert run_cli(repo, lint_bin=d1_dir / "fm-correct-lint.py")[0] == 1
assert run_cli(repo, lint_bin=d1_driver)[0] == 0

diamond_bad = "\n".join(["m0: &m0 ['${{ vars.FM_LINUX_FULL_RUNNER }}']"] + [f"m{i}: &m{i} [*m{i-1}, *m{i-1}]" for i in range(1, 36)]) + "\n"
r2_cases = [
    ("mapping-key", "jobs:\n  FM_LINUX_FULL_RUNNER:\n    runs-on: ubuntu-latest\n", ":2:"),
    ("dup-overwritten", "jobs:\n  a:\n    runs-on: ${{ vars.FM_LINUX_FULL_RUNNER }}\n    runs-on: ubuntu-latest\n", ":3:"),
    ("quoted-hash", "jobs:\n  a:\n    name: '# vars.FM_LINUX_FULL_RUNNER'\n", ":3:"),
    ("hex-escape", 'jobs:\n  a:\n    name: "vars.FM_LINUX_\\x46ULL_RUNNER"\n', ":3:"),
    ("literal-block", "jobs:\n  a:\n    steps:\n      - run: |\n          echo one\n          echo FM_LINUX_FULL_RUNNER\n", ":4:"),
    ("folded-block", "jobs:\n  a:\n    steps:\n      - run: >\n          echo one\n          FM_LINUX_FULL_RUNNER\n", ":4:"),
    ("anchored-job", ".tmpl: &bad_job\n  runs-on: ${{ vars.FM_LINUX_FULL_RUNNER }}\njobs:\n  a: *bad_job\n", ":2:"),
    ("anchored-scalar", ".runner: &bad_runner ${{ vars.FM_LINUX_FULL_RUNNER }}\njobs:\n  a:\n    runs-on: *bad_runner\n", ":1:"),
    ("diamond-35-bad", diamond_bad, ":1:"),
    ("multidoc-2", "name: clean\n---\nname: ${{ vars.FM_LINUX_FULL_RUNNER }}\n", ":3:"),
]
for label, content, expected_loc in r2_cases:
    wf_yml.write_text(content, encoding="utf-8")
    findings = mod.check_pr_gate_no_full_runner_var(repo)
    assert any(expected_loc in x for x in findings), f"R2 {label}: {findings}"

diamond_clean = "\n".join(["m0: &m0 [ubuntu-latest]"] + [f"m{i}: &m{i} [*m{i-1}, *m{i-1}]" for i in range(1, 36)]) + "\n"
exact_4mib_prefix = "name: PR Gate\n# "
exact_4mib = exact_4mib_prefix + ("a" * (4 * 1024 * 1024 - len(exact_4mib_prefix) - 1)) + "\n"
assert len(exact_4mib.encode("utf-8")) == 4 * 1024 * 1024
r4_cases = [
    ("clean-anchors", ".runner: &linux ubuntu-latest\n.tmpl: &job\n  runs-on: *linux\n  steps:\n    - run: echo ok\njobs:\n  a: *job\n  b: *job\n"),
    ("diamond-35-clean", diamond_clean), ("multidoc-clean", "name: doc1\n---\nname: doc2\n"),
    ("exact-50000-events", "- 1\n" * 49994), ("exact-128-seq-depth", ("[" * 128) + ("]" * 128) + "\n"),
    ("exact-128-map-depth", ("{a: " * 128) + "1" + ("}" * 128) + "\n"), ("exact-4mib", exact_4mib),
]
for label, content in r4_cases:
    wf_yml.write_text(content, encoding="utf-8")
    t0 = time.monotonic()
    findings = mod.check_pr_gate_no_full_runner_var(repo)
    assert time.monotonic() - t0 < 5.0 and findings == [], f"R4 {label}: {findings}"

r3_raw_cases: list[tuple[str, bytes]] = [
    ("over-4mib", exact_4mib.encode("utf-8") + b"x"), ("nul-byte", b"name: ok\x00bad\n"), ("bad-utf8", b"name: \xff\xfe\n"),
    ("malformed-yaml", b"jobs: [unclosed\n"), ("over-50001-events", b"- 1\n" * 49995),
    ("over-129-seq-depth", (b"[" * 129) + (b"]" * 129) + b"\n"), ("over-129-map-depth", (b"{a: " * 129) + b"1" + (b"}" * 129) + b"\n"),
    ("undef-alias", b"a: *missing\n"), ("cross-doc-alias", b"a: &a 1\n---\nb: *a\n"),
    ("cycle-alias-1", b"a: &a [*a]\n"), ("cycle-alias-2", b"a: &x ok\nb: &x [*x]\n"), ("open-anchor-redef", b"a: &a\n  b: &a 1\n"),
    ("tag-str", b"a: !!str foo\n"), ("tag-bang", b"a: ! foo\n"), ("tag-custom", b"a: !custom foo\n"),
    ("tag-ruby-obj", b"a: !ruby/object:Gem::Installer {}\n"), ("tag-directive", b"%TAG !e! tag:example.com,2000:\n---\na: !e!x y\n"),
]
for label, raw in r3_raw_cases:
    wf_yml.write_bytes(raw)
    t0 = time.monotonic()
    findings = mod.check_pr_gate_no_full_runner_var(repo)
    assert time.monotonic() - t0 < 5.0 and any(".github/workflows/pr-gate.yml:" in x for x in findings), f"R3 {label}: {findings}"

# R3 filesystem shapes: symlink pr-gate.yml, directory pr-gate.yml, writerless FIFO, chmod 000 + mock EACCES, symlinked workflows/.github
ext_clean = tmp_root / "ext-clean.yml"
ext_clean.write_text(clean_wf, encoding="utf-8")
wf_yml.unlink()
wf_yml.symlink_to(ext_clean)
assert run_cli(repo)[0] == 1
wf_yml.unlink()
wf_yml.mkdir()
assert run_cli(repo)[0] == 1
wf_yml.rmdir()
os.mkfifo(str(wf_yml))
rc, out = run_cli(repo)
assert rc == 1 and "not a regular file" in out, out
wf_yml.unlink()
wf_yml.write_text(clean_wf, encoding="utf-8")
if os.geteuid() != 0:
    wf_yml.chmod(0)
    try:
        assert run_cli(repo)[0] == 1
    finally:
        wf_yml.chmod(0o644)

real_open = os.open
with mock.patch("os.open", side_effect=lambda p, *a, **kw: (_ for _ in ()).throw(PermissionError(errno.EACCES, "denied")) if p == "pr-gate.yml" else real_open(p, *a, **kw)):
    assert any("pr-gate.yml: cannot open" in x for x in mod.check_pr_gate_no_full_runner_var(repo))

ext_wf_dir = tmp_root / "ext-workflows"
ext_wf_dir.mkdir(parents=True, exist_ok=True)
(ext_wf_dir / "pr-gate.yml").write_text(clean_wf, encoding="utf-8")
shutil.rmtree(repo / ".github" / "workflows")
(repo / ".github" / "workflows").symlink_to(ext_wf_dir)
assert run_cli(repo)[0] == 1
(repo / ".github" / "workflows").unlink()
shutil.rmtree(repo / ".github")
(repo / ".github").symlink_to(ext_wf_dir)
assert run_cli(repo)[0] == 1
(repo / ".github").unlink()
(repo / ".github" / "workflows").mkdir(parents=True, exist_ok=True)

# R3 direct unittest.mock call-site faults on os.fstat (EIO and post-open ENOENT) and chunk-1 / chunk-2 os.read (EIO) + sibling continuation
big_clean = "name: PR Gate\n# " + ("c" * 70000) + "\n"
wf_yml.write_text(big_clean, encoding="utf-8")
wf_yaml.write_text(pr778_wf, encoding="utf-8")
real_fstat, real_read, real_close = os.fstat, os.read, os.close

for label, err in [("fstat-eio", OSError(errno.EIO, "disk eio")), ("fstat-post-open-enoent", OSError(errno.ENOENT, "vanished fd"))]:
    calls = {"n": 0}
    def bad_fstat(fd: int, exc: OSError = err, c: dict[str, int] = calls):
        st = real_fstat(fd)
        if stat.S_ISREG(st.st_mode) and st.st_size == len(big_clean):
            c["n"] += 1
            raise exc
        return st
    with mock.patch("os.fstat", side_effect=bad_fstat):
        findings = mod.check_pr_gate_no_full_runner_var(repo)
    assert calls["n"] == 1 and any("pr-gate.yml: cannot read" in x for x in findings) and any("pr-gate.yaml:6:" in x for x in findings), findings

for chunk_target in (1, 2):
    state = {"yml_fd": None, "reads": 0}
    def track_fstat(fd: int, st_box: dict = state):
        st = real_fstat(fd)
        if stat.S_ISREG(st.st_mode) and st.st_size == len(big_clean):
            st_box["yml_fd"] = fd
        return st
    def faulty_read(fd: int, n: int, target_chunk: int = chunk_target, st_box: dict = state) -> bytes:
        if fd == st_box["yml_fd"]:
            st_box["reads"] += 1
            if st_box["reads"] == target_chunk:
                st_box["yml_fd"] = None
                raise OSError(errno.EIO, f"chunk {target_chunk} read error")
        return real_read(fd, n)
    with mock.patch("os.fstat", side_effect=track_fstat), mock.patch("os.read", side_effect=faulty_read):
        findings = mod.check_pr_gate_no_full_runner_var(repo)
    assert state["reads"] == chunk_target and any("pr-gate.yml: cannot read" in x for x in findings) and any("pr-gate.yaml:6:" in x for x in findings), findings

# R3 & R4 post-capture snapshot custody proofs in BOTH directions
wf_yml.write_text(clean_wf, encoding="utf-8")
wf_yaml.write_text(pr778_wf, encoding="utf-8")
wf_dir_ino = os.stat(repo / ".github" / "workflows").st_ino
swapped = {"done": False}
def swap_dir_on_wf_close(fd: int) -> None:
    is_wf = not swapped["done"] and (lambda: (real_fstat(fd).st_ino == wf_dir_ino))()
    real_close(fd)
    if is_wf:
        swapped["done"] = True
        shutil.rmtree(repo / ".github" / "workflows")
        (repo / ".github" / "workflows").symlink_to(ext_wf_dir)

def safe_swap_dir(fd: int) -> None:
    try:
        swap_dir_on_wf_close(fd)
    except OSError:
        real_close(fd)

with mock.patch("os.close", side_effect=safe_swap_dir):
    findings = mod.check_pr_gate_no_full_runner_var(repo)
assert swapped["done"] and any("pr-gate.yaml:6:" in x for x in findings), findings
(repo / ".github" / "workflows").unlink()
(repo / ".github" / "workflows").mkdir(parents=True, exist_ok=True)

wf_yml.write_text(clean_wf, encoding="utf-8")
wf_dir_ino2 = os.stat(repo / ".github" / "workflows").st_ino
swapped2 = {"done": False}
def overwrite_bad_on_wf_close(fd: int) -> None:
    is_wf = False
    if not swapped2["done"]:
        try:
            is_wf = real_fstat(fd).st_ino == wf_dir_ino2
        except OSError:
            pass
    real_close(fd)
    if is_wf and not swapped2["done"]:
        swapped2["done"] = True
        wf_yml.write_text(pr778_wf, encoding="utf-8")

with mock.patch("os.close", side_effect=overwrite_bad_on_wf_close):
    findings = mod.check_pr_gate_no_full_runner_var(repo)
assert swapped2["done"] and findings == [], findings

# R3 PATH-shimmed ruby faults (missing via PATH directory without ruby, exit-1, invalid-JSON, hanging non-exec sleep-30 subshell) + real kernel ESRCH race
wf_yml.write_text(clean_wf, encoding="utf-8")
wf_yaml.write_text(clean_wf, encoding="utf-8")
no_ruby_dir = tmp_root / "no-ruby-path"
no_ruby_dir.mkdir(parents=True, exist_ok=True)
git_exe = shutil.which("git")
if git_exe:
    (no_ruby_dir / "git").symlink_to(git_exe)
rc, out = run_cli(repo, env=dict(os.environ, PATH=str(no_ruby_dir)))
assert rc == 1 and "ruby executable not found" in out and "pr-gate.yml:" in out and "pr-gate.yaml:" in out, f"missing-ruby PATH: {rc} {out}"
with mock.patch("shutil.which", return_value=None):
    findings = mod.check_pr_gate_no_full_runner_var(repo)
assert len(findings) == 2 and all("ruby executable not found" in x for x in findings), findings

shim_dir = tmp_root / "ruby-shims"
shim_dir.mkdir(parents=True, exist_ok=True)
shim_ruby = shim_dir / "ruby"
shim_env = dict(os.environ, PATH=f"{shim_dir}:{os.environ.get('PATH', '')}")
for label, body in [("exit-1", "#!/bin/sh\necho 'boom' >&2\nexit 1\n"), ("bad-json", "#!/bin/sh\nprintf 'not-json\\n'\nexit 0\n")]:
    shim_ruby.write_text(body, encoding="utf-8")
    shim_ruby.chmod(0o755)
    rc, out = run_cli(repo, env=shim_env)
    assert rc == 1 and "pr-gate.yml:" in out and "pr-gate.yaml:" in out, f"{label}: {rc} {out}"

pid_file = tmp_root / "sleep-child.pid"
shim_ruby.write_text(f"#!/bin/sh\nsleep 30 &\necho $! > '{pid_file}'\nwait\n", encoding="utf-8")
shim_ruby.chmod(0o755)
rc, out = run_cli(repo, env=shim_env, bound_sec=5.0)
assert rc == 1 and "timed out" in out and "pr-gate.yml:" in out and "pr-gate.yaml:" in out, out
child_pid = int(pid_file.read_text(encoding="utf-8").strip())
try:
    os.kill(child_pid, 0)
    raise AssertionError(f"surviving grandchild sleep PID {child_pid}")
except ProcessLookupError:
    pass

esrch_box, real_killpg = {"seen": False}, os.killpg
def vanish_then_timeout(self, input=None, timeout=None):
    real_killpg(self.pid, signal.SIGKILL)
    self.wait()
    raise subprocess.TimeoutExpired(self.args, timeout or 3.0)
def spy_killpg(pgid: int, sig: int) -> None:
    try:
        real_killpg(pgid, sig)
    except ProcessLookupError:
        esrch_box["seen"] = True
        raise

shim_ruby.write_text("#!/bin/sh\nexec sleep 30\n", encoding="utf-8")
with mock.patch("shutil.which", return_value=str(shim_ruby)), mock.patch.object(subprocess.Popen, "communicate", vanish_then_timeout), mock.patch("os.killpg", side_effect=spy_killpg):
    findings = mod.check_pr_gate_no_full_runner_var(repo)
assert esrch_box["seen"] and len(findings) == 2 and all("timed out" in x for x in findings), findings

# R4 odd directory paths containing spaces and newlines
odd_repo = init_repo(tmp_root / "odd dir\nwith newline")
(odd_repo / ".github" / "workflows" / "pr-gate.yml").write_text(clean_wf, encoding="utf-8")
assert run_cli(odd_repo)[0] == 0
(odd_repo / ".github" / "workflows" / "pr-gate.yml").write_text(pr778_wf, encoding="utf-8")
assert run_cli(odd_repo)[0] == 1
PY

  pass "pr-gate runner lint blocks FM_LINUX_FULL_RUNNER and fails closed across streaming, custody, and fault boundaries"
}

fm_test_run_cases \
  test_bash32_empty_array_ratchet \
  test_strict_int_json_ratchet \
  test_protected_classes_drift \
  test_review_runner_no_shell_tools \
  test_heavy_pr_matrix_workflow_guard \
  test_direct_gh_pr_merge_shell_bypasses_refused \
  test_direct_gh_pr_merge_python_bypasses_refused \
  test_pr_gate_no_full_runner_var_guard \
  -- "$@"
