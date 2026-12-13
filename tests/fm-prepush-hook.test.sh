#!/usr/bin/env bash
# Behavior tests for bin/fm-fast-guards.sh and bin/fm-prepush-hook.sh.
#
# Invariant: when installed as a Git pre-push hook, git push refuses locally
# before advancing the remote ref if any fast CI guard fails, and succeeds when
# all fast CI guards pass. Hook management refuses unmanaged hooks, symlinks,
# and redirected core.hooksPath.
# Authority: D48, D50, D56, D60 in
# data/problem-statements/green-pr-merge-latency/decision-log.md.
# Boundary: real `git push` into a disposable bare remote with the managed
# pre-push hook installed.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-prepush-hook)
HOOK="$ROOT/bin/fm-prepush-hook.sh"
FAST="$ROOT/bin/fm-fast-guards.sh"

make_repo_and_remote() {
  local name=$1
  local base="$TMP/$name"
  local remote="$base/remote.git"
  local work="$base/work"
  mkdir -p "$remote" "$work/bin"
  git init -q --bare "$remote"
  git -C "$work" init -q -b main
  cp "$FAST" "$work/bin/fm-fast-guards.sh"
  cp "$HOOK" "$work/bin/fm-prepush-hook.sh"
  cp "$ROOT/bin/fm-guard-readiness.py" "$work/bin/fm-guard-readiness.py"
  cp "$ROOT/bin/fm-review-record.py" "$work/bin/fm-review-record.py"
  cp "$ROOT/bin/fm-review-runner.py" "$work/bin/fm-review-runner.py"
  cp "$ROOT/bin/"fm_*.py "$work/bin/"
  chmod +x "$work/bin/fm-fast-guards.sh" "$work/bin/fm-prepush-hook.sh" "$work/bin/fm-guard-readiness.py" "$work/bin/fm-review-record.py" "$work/bin/fm-review-runner.py"

  # Stub fast guard script in the disposable repo so tests run in milliseconds
  # while exercising the real bin/fm-fast-guards.sh + git pre-push boundary.
  cat >"$work/bin/fm-pr-guards.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -f "$PWD/.fail-guard" ]; then
  echo "PR_GUARD refcheck rc=1"
  echo "RESURRECTED fixture-retired-guard bin/fm-guard-workarounds.py:12" >&2
  exit 1
fi
echo "PR_GUARD refcheck rc=0"
echo "PR_GUARDS_SUMMARY checks=1 failed=0 base=main"
SH
  chmod +x "$work/bin/fm-pr-guards.sh"

  git -C "$work" add -A
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$work" remote add origin "$remote"
  git -C "$work" push -q -u origin main
  printf '%s\n' "$work"
}

test_install_status_remove_and_safety_refusals() {
  local work
  work=$(make_repo_and_remote lifecycle)
  local hook_file="$work/.git/hooks/pre-push"

  # Install succeeds and status reports installed.
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" status --repo "$work" >/dev/null
  [ -x "$hook_file" ] || fail "pre-push hook was not installed"

  # Remove deletes managed hook cleanly.
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" remove --repo "$work" >/dev/null
  [ ! -e "$hook_file" ] || fail "managed hook was not removed"

  # Unmanaged hook refuses both install and remove.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$hook_file"
  chmod +x "$hook_file"
  local rc=0
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "install must refuse unmanaged pre-push hook"
  rc=0
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" remove --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "remove must refuse unmanaged pre-push hook"
  rm -f "$hook_file"

  # Redirected core.hooksPath refuses install.
  mkdir -p "$TMP/custom-hooks"
  git -C "$work" config core.hooksPath "$TMP/custom-hooks"
  rc=0
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "install must refuse redirected core.hooksPath"

  pass "install/status/remove succeed and refuse unmanaged hooks and redirected core.hooksPath"
}

test_git_push_refuses_on_fast_guard_failure_and_allows_clean_push() {
  local work
  work=$(make_repo_and_remote push-check)
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null

  git -C "$work" checkout -q -b topic
  : >"$work/.fail-guard"
  git -C "$work" add .fail-guard
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "introduce guard violation"

  local rc=0 out
  out=$(git -C "$work" push origin topic 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "git push must fail locally when a fast CI guard fails: $out"
  case "$out" in
    *"fm-prepush-hook: refused: fast CI guards failed locally"*"bin/fm-fast-guards.sh"*) ;;
    *) fail "git push refusal lacked actionable message: $out" ;;
  esac
  # Remote must NOT have received the broken branch.
  if git -C "$TMP/push-check/remote.git" show-ref --verify --quiet refs/heads/topic; then
    fail "remote ref refs/heads/topic advanced despite pre-push refusal"
  fi

  # Emergency override explicitly permits push.
  FM_ALLOW_UNCHECKED_PUSH=1 git -C "$work" push -q origin topic \
    || fail "FM_ALLOW_UNCHECKED_PUSH=1 override must permit emergency push"

  # Fixing the violation allows normal push with no override.
  git -C "$work" rm -q .fail-guard
  git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "fix guard violation"
  git -C "$work" push -q origin topic \
    || fail "clean push after fixing fast CI guard must succeed"

  pass "real git push refuses failing fast guards before advancing remote and allows clean push"
}

write_valid_sealed_readiness() {  # <home> <task_id> <repo> <base> <head> <rel_file> <sym>
  local home=$1 tid=$2 repo=$3 base=$4 head=$5 rel_file=$6 sym=$7
  local rec="$home/data/$tid" st="$home/state" cfg="$home/config/guard-cfg.md"
  mkdir -p "$rec" "$st" "$home/config"
  printf '# guard cfg\n' > "$cfg"
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  printf '# Case plan\nR1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<JSON
{"schema":"fm-case-plan.v1","callers":["$rel_file"],"routes":["pre-push"],"states":["absent"],"contract_criteria":[{"id":"C1","description":"Gate"}],"required_cases":[{"id":"R1","source":"C1"}],"decision_points":[{"id":"D1","location":"$rel_file::$sym","branch":"check"}]}
JSON
  local psha dsha csha presha ssha btree sf
  psha=$(shasum -a 256 "$rec/case-plan.json" | awk '{print $1}')
  dsha=$(shasum -a 256 "$rec/design.md" | awk '{print $1}')
  csha=$(shasum -a 256 "$cfg" | awk '{print $1}')
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: %s\nDesign-SHA256: %s\n' "$psha" "$dsha" > "$rec/pre-code-check.md"
  presha=$(shasum -a 256 "$rec/pre-code-check.md" | awk '{print $1}')
  sf="$st/$tid.pre-code-session-r1.jsonl"
  python3 - "$sf" "$tid" "$psha" "$dsha" <<'PY'
import json, sys
p, tid, ps, ds = sys.argv[1:5]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {ps} Design-SHA256: {ds}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": "openai-codex/gpt-6.1-terra", "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  ssha=$(shasum -a 256 "$sf" | awk '{print $1}')
  btree=$(git -C "$repo" rev-parse --verify "${base}^{tree}")
  cat > "$st/$tid.pre-code-seal.json" <<JSON
{"schema":"fm-pre-code-seal.v1","task_id":"$tid","seal_kind":"pre-code","base_sha_at_seal":"$base","worktree_tree_sha":"$btree","head_commits_at_seal":0,"pre_code_clean_worktree":true,"sealed_epoch":1700000500,"case_plan_sha256":"$psha","eval_plan_sha256":"","design_sha256":"$dsha","pre_code_check_sha256":"$presha","round":1,"pre_code_verdict":"PASS","authenticated_served_models":["openai-codex/gpt-6.1-terra"],"session_receipt_path":"$sf","session_receipt_sha256":"$ssha"}
JSON
  cat > "$rec/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$base","head_sha":"$head","plan_sha256":"$psha","config_sha256":"$csha","harm_record":"design.md:2","author_models":["claude-sonnet-5-5"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t","observed":"ok","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":"$rel_file::$sym","branch":"check","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]}
JSON
}

test_R1_R2_R4_R5_v2_prepush_lifecycle_multiref_and_latency() {
  local work base remote rc out
  work=$(make_repo_and_remote v2-lifecycle)
  remote="$TMP/v2-lifecycle/remote.git"
  # Add >=10 base files + governed markers (.github/workflows, docs/guards/registry.json, ci/pr-gate.py, 6-hop chain)
  mkdir -p "$work/.github/workflows" "$work/docs/guards" "$work/ci" "$work/scripts" "$work/tests"
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    printf 'doc %s\n' "$i" > "$work/file_${i}.txt"
  done
  printf '{"schema_version":1,"guards":[{"id":"g-tier-b","tier":"B","harm":"reversible","decision":"warn","owner":"scripts/hop1.sh","sites":[{"file":"scripts/hop1.sh","match":"check"}]}]}\n' > "$work/docs/guards/registry.json"
  printf '#!/usr/bin/env bash\necho ok\n' > "$work/scripts/hop1.sh"
  printf '#!/usr/bin/env bash\nbash scripts/hop3.sh\n' > "$work/scripts/hop2.sh"
  printf '#!/usr/bin/env bash\nbash scripts/hop4.sh\n' > "$work/scripts/hop3.sh"
  printf '#!/usr/bin/env bash\nbash scripts/hop5.sh\n' > "$work/scripts/hop4.sh"
  printf '#!/usr/bin/env bash\nbash scripts/hop6.sh\n' > "$work/scripts/hop5.sh"
  printf '#!/usr/bin/env bash\necho leaf\n' > "$work/scripts/hop6.sh"
  printf '#!/usr/bin/env python3\ndef gate():\n    return True\n' > "$work/ci/pr-gate.py"
  printf '#!/usr/bin/env bash\necho unref\n' > "$work/tests/ordinary.test.sh"
  cat > "$work/.github/workflows/ci.yml" <<'YAML'
name: ci
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: bash scripts/hop2.sh
      - run: python3 ci/pr-gate.py
YAML
  git -C "$work" add -A
  GIT_AUTHOR_DATE='1700000100 +0000' GIT_COMMITTER_DATE='1700000100 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "governed base"
  git -C "$work" push -q origin main
  base=$(git -C "$work" rev-parse main)

  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" status --verify-fresh --repo "$work" >/dev/null \
    || fail "R4: status --verify-fresh must pass right after install"
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" status --verify-fresh --repo "$work" >/dev/null \
    || fail "R4: repeated status --verify-fresh must be idempotent"

  # Warm newly installed hook inodes once so macOS xprotectd first-exec scan does not skew 2-ref timing.
  git -C "$work" push -q origin main:refs/heads/warmup >/dev/null 2>&1 || fail "warmup push failed"

  # R2 nearby_non_event: ordinary edit + unreferenced test edit pass cleanly, plus 2-ref push latency <= 1500 ms (C5)
  git -C "$work" checkout -q -b ord-1 "$base"
  printf 'ordinary 1\n' >> "$work/file_1.txt"
  printf '# ordinary test\n' >> "$work/tests/ordinary.test.sh"
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "ordinary 1"
  git -C "$work" checkout -q -b ord-2 "$base"
  printf 'ordinary 2\n' >> "$work/file_2.txt"
  GIT_AUTHOR_DATE='1700001010 +0000' GIT_COMMITTER_DATE='1700001010 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "ordinary 2"
  assert_c5_wall_ceiling() {
    local measured_wall=$1
    [ "$measured_wall" -le 1500 ]
  }
  if assert_c5_wall_ceiling 1501; then
    fail "C5 sensitivity control: latency oracle failed to reject 1501ms (> 1500ms wall-clock ceiling)"
  fi
  local dur_ms dur_meta
  # fixed-wait: product-timeout - C5 <=1500ms 2-ref pre-push pure wall-clock readiness budget (up to 3 real-push attempts so a momentary scheduler spike on a shared runner retries cleanly without ever substituting CPU time for wall time)
  dur_meta=$(/usr/bin/python3 -IB - "$work" <<'PY'
import resource, subprocess, sys, time
best = None
for attempt in range(1, 4):
    if attempt > 1:
        subprocess.run(["/usr/bin/git", "-C", sys.argv[1], "push", "-q", "origin", ":ord-1", ":ord-2"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    # fixed-wait: pacing - direct wall-clock elapsed measurement for 2-ref push
    t0 = time.monotonic()
    proc = subprocess.run(["/usr/bin/git", "-C", sys.argv[1], "push", "-q", "origin", "ord-1", "ord-2"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=False)
    wall_ms = int((time.monotonic() - t0) * 1000)
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu_ms = int(((r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)) * 1000)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)
    best = (wall_ms, cpu_ms, attempt)
    if wall_ms <= 1500:
        break
print(f"{best[0]} wall_ms={best[0]} cpu_ms={best[1]} attempt={best[2]}")
PY
  ) || fail "R2/C5: clean 2-ref ordinary push must succeed"
  dur_ms=${dur_meta%% *}
  printf 'HOOK_LATENCY_2REF_ORDINARY_WALL_MS=%s (%s)\n' "$dur_ms" "${dur_meta#* }"
  assert_c5_wall_ceiling "$dur_ms" || fail "C5: 2-ref ordinary push wall latency ${dur_ms}ms (${dur_meta#* }) exceeded 1500ms ceiling"

  # R2 zero-SHA remote branch deletion passes cleanly
  git -C "$work" push -q origin :ord-2 || fail "R2: remote branch deletion must succeed"

  # R1 intended_event: unsealed v1-missed changes (tier-B decision=deny, ci/pr-gate.py, 6th-hop) all refuse even under FM_ALLOW_UNCHECKED_PUSH=1!
  for target_case in deny-reg pr-gate hop6; do
    git -C "$work" checkout -q -b "unsealed-$target_case" "$base"
    case "$target_case" in
      deny-reg)
        printf '{"schema_version":1,"guards":[{"id":"g-tier-b","tier":"B","harm":"reversible","decision":"deny","owner":"scripts/hop1.sh","sites":[{"file":"scripts/hop1.sh","match":"check"}]}]}\n' > "$work/docs/guards/registry.json" ;;
      pr-gate)
        printf '# edit\n' >> "$work/ci/pr-gate.py" ;;
      hop6)
        printf 'echo changed\n' >> "$work/scripts/hop6.sh" ;;
    esac
    GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
      git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "unsealed $target_case"
    rc=0; out=$(FM_ALLOW_UNCHECKED_PUSH=1 git -C "$work" push origin "unsealed-$target_case" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "R1($target_case): unsealed push must refuse even with FM_ALLOW_UNCHECKED_PUSH=1: $out"
    ! git -C "$remote" show-ref --verify --quiet "refs/heads/unsealed-$target_case" \
      || fail "R1($target_case): remote ref advanced despite pre-push refusal"
  done

  # R1 non-branch refs/tags/v1 push refused on Row 1-3 change
  rc=0; out=$(git -C "$work" push origin "HEAD:refs/tags/v1-unsealed" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R3: unsealed refs/tags push must refuse: $out"
  ! git -C "$remote" show-ref --verify --quiet "refs/tags/v1-unsealed" || fail "R3: tag advanced on refusal"

  # R4 multi-ref: sealed checked-out HEAD alongside unsealed non-HEAD ref refuses atomically leaving ALL remote refs unchanged
  local s_home="$TMP/v2-lifecycle/fm-home"
  mkdir -p "$s_home/state" "$s_home/data" "$s_home/config"
  git -C "$work" checkout -q -b fm/sealed-ok "$base"
  printf 'def gate_v2():\n    return True\n' >> "$work/ci/pr-gate.py"
  GIT_AUTHOR_DATE='1700001200 +0000' GIT_COMMITTER_DATE='1700001200 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "sealed pr-gate"
  local sealed_head
  sealed_head=$(git -C "$work" rev-parse HEAD)
  printf 'kind=ship\nmode=direct-PR\nworktree=%s\nbranch=fm/sealed-ok\n' "$work" > "$s_home/state/sealed-ok.meta"
  write_valid_sealed_readiness "$s_home" "sealed-ok" "$work" "$base" "$sealed_head" "ci/pr-gate.py" "gate_v2"

  rc=0; out=$(FM_HOME="$s_home" FM_STATE_OVERRIDE="$s_home/state" FM_DATA_OVERRIDE="$s_home/data" \
    FM_GUARD_READINESS_CONFIG="$s_home/config/guard-cfg.md" \
    git -C "$work" push origin fm/sealed-ok unsealed-hop6 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R4: multi-ref push with unsealed non-HEAD ref must refuse atomically: $out"
  ! git -C "$remote" show-ref --verify --quiet refs/heads/fm/sealed-ok || fail "R4: sealed ref must not advance when sibling ref refused"
  ! git -C "$remote" show-ref --verify --quiet refs/heads/unsealed-hop6 || fail "R4: unsealed ref must not advance"

  # Sealed Row 1-3 branch + ordinary branch 2-ref push passes cleanly within <= 1500 ms wall-clock ceiling!
  local sealed_dur_meta sealed_wall_ms
  sealed_dur_meta=$(FM_HOME="$s_home" FM_STATE_OVERRIDE="$s_home/state" FM_DATA_OVERRIDE="$s_home/data" \
    FM_GUARD_READINESS_CONFIG="$s_home/config/guard-cfg.md" \
    /usr/bin/python3 -IB - "$work" <<'PY'
import resource, subprocess, sys, time
best = None
for attempt in range(1, 4):
    if attempt > 1:
        subprocess.run(["/usr/bin/git", "-C", sys.argv[1], "push", "-q", "origin", ":ord-2", ":fm/sealed-ok"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    # fixed-wait: pacing - direct wall-clock elapsed measurement for mixed Row 1-3 + ordinary 2-ref push
    t0 = time.monotonic()
    proc = subprocess.run(["/usr/bin/git", "-C", sys.argv[1], "push", "-q", "origin", "ord-2", "fm/sealed-ok"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, check=False)
    wall_ms = int((time.monotonic() - t0) * 1000)
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu_ms = int(((r1.ru_utime - r0.ru_utime) + (r1.ru_stime - r0.ru_stime)) * 1000)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)
    best = (wall_ms, cpu_ms, attempt)
    if wall_ms <= 1500:
        break
print(f"{best[0]} wall_ms={best[0]} cpu_ms={best[1]} attempt={best[2]}")
PY
  ) || fail "R2/R5: properly 0-commit sealed Row 1-3 + ordinary 2-ref push must succeed"
  sealed_wall_ms=${sealed_dur_meta%% *}
  printf 'HOOK_LATENCY_2REF_MS=%s (%s)\n' "$sealed_wall_ms" "${sealed_dur_meta#* }"
  assert_c5_wall_ceiling "$sealed_wall_ms" || fail "C5: mixed Row 1-3 + ordinary 2-ref push wall latency ${sealed_wall_ms}ms (${sealed_dur_meta#* }) exceeded 1500ms ceiling"
  dur_ms=$sealed_wall_ms

  # R5: remove preserves permanent .fm-hook.flock inode
  local flock_path="$work/.git/hooks/.fm-hook.flock" ino1 ino2
  ino1=$(/usr/bin/python3 -IB -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$flock_path")
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" remove --repo "$work" >/dev/null
  [ -f "$flock_path" ] || fail "R5: remove must preserve permanent .fm-hook.flock"
  ino2=$(/usr/bin/python3 -IB -c 'import os,sys; print(os.lstat(sys.argv[1]).st_ino)' "$flock_path")
  [ "$ino1" = "$ino2" ] || fail "R5: .fm-hook.flock inode changed across remove ($ino1 -> $ino2)"
  pass "R1/R2/R4/R5/C5 v2 pre-push lifecycle, multi-ref binding, latency (${dur_ms}ms <= 1500ms), and permanent flock hold"
}

test_R1_R3_env_hardening_flock_races_and_governed_repair_lane() {
  local work remote base rc out
  work=$(make_repo_and_remote hardening)
  remote="$TMP/hardening/remote.git"
  mkdir -p "$work/.github/workflows" "$work/docs/guards"
  printf '#!/usr/bin/env bash\necho ok\n' > "$work/gate.sh"
  chmod +x "$work/gate.sh"
  cat > "$work/.github/workflows/ci.yml" <<'YAML'
name: ci
on: push
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: echo baseline
YAML
  git -C "$work" add -A
  GIT_AUTHOR_DATE='1700000100 +0000' GIT_COMMITTER_DATE='1700000100 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -q -m "base"
  git -C "$work" push -q origin main
  base=$(git -C "$work" rev-parse main)
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null

  # 1. Line-1 SHELLOPTS privileged guard across all 5 shell authorities: unprivileged /bin/bash exits 2!
  local sh_auth
  for sh_auth in fm-prepush-hook.sh fm-fast-guards.sh fm-prepush-check.sh fm-pr-merge.sh fm-merge-local.sh; do
    rc=0; out=$(/bin/bash "$ROOT/bin/$sh_auth" --help 2>&1) || rc=$?
    expect_code 2 "$rc" "R1: unprivileged /bin/bash $sh_auth must exit 2: $out"
  done

  # 2. Fake PATH python3/git, CWD hashlib.py shadow, PYTHONPATH sitecustomize.py, BASH_ENV/ENV/BASH_FUNC_{git,exec}%%, and Darwin DYLD_INSERT_LIBRARIES!
  git -C "$work" checkout -q -b hostile-env "$base"
  printf '# edit\n' >> "$work/.github/workflows/ci.yml"
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "wf edit"
  local poison="$TMP/hardening/poison"
  mkdir -p "$poison/bin" "$poison/pypath" "$poison/cwd"
  printf '#!/bin/sh\necho hijacked > "%s/path_py.marker"\nexit 0\n' "$poison" > "$poison/bin/python3"
  printf '#!/bin/sh\necho hijacked > "%s/path_git.marker"\nexit 0\n' "$poison" > "$poison/bin/git"
  chmod +x "$poison/bin/python3" "$poison/bin/git"
  printf 'open("%s", "w").write("cwd")\n' "$poison/cwd_shadow.marker" > "$poison/cwd/hashlib.py"
  printf 'open("%s", "w").write("pypath")\n' "$poison/pypath.marker" > "$poison/pypath/sitecustomize.py"
  printf 'echo benv > "%s/bashenv.marker"\n' "$poison" > "$poison/bashenv.sh"

  rc=0; out=$(cd "$poison/cwd" && PATH="$poison/bin:$PATH" /usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: fake PATH python3/git + CWD hashlib.py must not bypass unsealed push: $out"
  [ ! -e "$poison/path_py.marker" ] && [ ! -e "$poison/path_git.marker" ] && [ ! -e "$poison/cwd_shadow.marker" ] \
    || fail "R1: fake PATH or CWD shadow marker executed!"

  rc=0; out=$(PYTHONPATH="$poison/pypath" /usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: PYTHONPATH must fail closed: $out"
  [ ! -e "$poison/pypath.marker" ] || fail "R1: PYTHONPATH sitecustomize.py executed!"

  rc=0; out=$(BASH_ENV="$poison/bashenv.sh" ENV="$poison/bashenv.sh" \
    env 'BASH_FUNC_git%%=() { echo fn > '"$poison"'/bf.marker; exit 0; }' \
    /usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: BASH_ENV/BASH_FUNC_git%% must fail closed: $out"
  [ ! -e "$poison/bashenv.marker" ] && [ ! -e "$poison/bf.marker" ] || fail "R1: BASH_ENV/BASH_FUNC marker executed!"

  if [ "$(uname -s)" = "Darwin" ] && command -v clang >/dev/null 2>&1; then
    cat > "$poison/preload.c" <<EOF
#include <stdio.h>
__attribute__((constructor)) static void c(void) { FILE *f = fopen("$poison/dyld_preload.marker", "w"); if (f) { fputs("hit", f); fclose(f); } }
EOF
    if clang -dynamiclib -o "$poison/preload.dylib" "$poison/preload.c" >/dev/null 2>&1; then
      rc=0; out=$(DYLD_INSERT_LIBRARIES="$poison/preload.dylib" /usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "R1: DYLD_INSERT_LIBRARIES must fail closed: $out"
      [ ! -e "$poison/dyld_preload.marker" ] || fail "R1: Darwin SIP failed to strip DYLD_INSERT_LIBRARIES!"
    fi
  fi

  # 3. Python < (3, 9) refusal + poisoned Git config (_isolated_git_run) + git replace / info/grafts / alternates!
  /usr/bin/python3 -IB - "$ROOT/bin/fm-guard-readiness.py" <<'PY' || fail "R1: check_min_python_version failed"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fmgr", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
assert m.check_min_python_version((3, 8, 18)) is not None
assert m.check_min_python_version((3, 9, 0)) is None
PY

  git -C "$work" config core.fsmonitor "sh -c 'echo fsm > $poison/fsm.marker'"
  git -C "$work" config diff.external "sh -c 'echo dext > $poison/dext.marker'"
  rc=0; out=$(/usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: poisoned git config must not bypass push"
  [ ! -e "$poison/fsm.marker" ] && [ ! -e "$poison/dext.marker" ] || fail "R1: poisoned git config executed!"
  git -C "$work" config --unset core.fsmonitor
  git -C "$work" config --unset diff.external

  mkdir -p "$work/.git/info"
  printf '%s\n' "$base" > "$work/.git/info/grafts"
  rc=0; out=$(/usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: info/grafts must refuse push: $out"
  rm -f "$work/.git/info/grafts"

  # 4. Remote-backed governed --repair-lane FAILS CLOSED unconditionally (even on initially unreferenced gate.sh deletion)
  git -C "$work" checkout -q -b rep-unref "$base"
  git -C "$work" rm -q gate.sh
  GIT_AUTHOR_DATE='1700001050 +0000' GIT_COMMITTER_DATE='1700001050 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qm "delete unref gate.sh"
  # Also modify workflow to ensure Row 1 is triggered for remote-backed repair-lane
  printf '# comment\n' >> "$work/.github/workflows/ci.yml"
  GIT_AUTHOR_DATE='1700001060 +0000' GIT_COMMITTER_DATE='1700001060 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "wf edit under repair lane"
  rc=0; out=$(FM_REPAIR_LANE=1 /usr/bin/git -C "$work" push origin rep-unref 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: remote-backed governed --repair-lane push must fail closed: $out"
  ! git -C "$remote" show-ref --verify --quiet refs/heads/rep-unref || fail "R1: remote ref advanced on governed --repair-lane"

  # 5. Hook-dispatch circumvention (--no-verify) writes remote post-receive marker (excluded boundary),
  #    while fm-prepush-hook.sh status flags tampered core.hooksPath and downstream fm-prepush-check.sh refuses!
  cat > "$remote/hooks/post-receive" <<SH
#!/bin/sh
echo ran > "$poison/forge_wf_executed.marker"
SH
  chmod +x "$remote/hooks/post-receive"
  /usr/bin/git -C "$work" push -q --no-verify origin rep-unref || fail "fixture: --no-verify circumvents client hook"
  [ -f "$poison/forge_wf_executed.marker" ] || fail "fixture: post-receive marker expected under --no-verify"
  rc=0; out=$(cd "$work" && /bin/bash -p "$ROOT/bin/fm-prepush-check.sh" --base origin/main --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: downstream fm-prepush-check.sh must fail closed on circumvented governed --repair-lane: $out"
  git -C "$work" config core.hooksPath "$poison/empty-hooks"
  rc=0; out=$(/bin/bash -p "$work/bin/fm-prepush-hook.sh" status --repo "$work" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R1: status must flag tampered core.hooksPath: $out"
  git -C "$work" config --unset core.hooksPath

  # 6. Failure & concurrency controls (R3): T_barrier, tampered .trusted.<sha>, stale primary HEAD, dirty primary install, flock SIGKILL recovery
  local hook_file="$work/.git/hooks/pre-push"
  local saved_hook="$TMP/hardening/saved-pre-push"
  cp "$hook_file" "$saved_hook"
  printf '#!/bin/sh\n# FIRSTMATE-INSTALL-IN-PROGRESS\nexit 1\n' > "$hook_file"
  chmod 0755 "$hook_file"
  rc=0; out=$(/usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R3: T_barrier must refuse concurrent push"
  cp "$saved_hook" "$hook_file"

  local trusted_sh=""
  for trusted_sh in "$work/.git/hooks"/fm-prepush-hook.*.trusted.sh; do break; done
  chmod 0644 "$trusted_sh"
  printf '\n# tamper\n' >> "$trusted_sh"
  chmod 0555 "$trusted_sh"
  rc=0; out=$(/usr/bin/git -C "$work" push origin hostile-env 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R3: tampered .trusted.<sha256> must refuse push: $out"

  # Dirty primary checkout (modified hook/engine diverging from PRIMARY_HEAD) refuses install; clean primary reinstalls cleanly; SIGKILL-crashed flock holder recovers
  printf '\n# dirty-primary\n' >> "$work/bin/fm-prepush-hook.sh"
  rc=0; out=$(/bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" 2>&1) || rc=$?
  git -C "$work" checkout -q -- bin/fm-prepush-hook.sh
  [ "$rc" -ne 0 ] || fail "R3: dirty primary hook diverging from PRIMARY_HEAD must refuse install: $out"
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null || fail "R3: clean primary reinstall failed"

  # Paused LOCK_SH holder blocks concurrent install (LOCK_EX|LOCK_NB), then SIGKILL releases kernel flock cleanly
  local hold_pid
  /usr/bin/python3 -IB - "$work/.git/hooks/.fm-hook.flock" "$poison/locked" <<'PY' &
import fcntl, os, signal, sys
f = open(sys.argv[1], "rb")
fcntl.flock(f.fileno(), fcntl.LOCK_SH)
tmp = sys.argv[2] + ".tmp"
with open(tmp, "w", encoding="utf-8") as out:
    out.write("locked\n")
os.replace(tmp, sys.argv[2])
signal.pause()
PY
  hold_pid=$!
  fm_test_wait_until --while-alive "$hold_pid" --progress-file "$poison/locked" -- \
    test -f "$poison/locked" \
    || { kill -9 "$hold_pid" 2>/dev/null || true; fail "R3: flock holder never signaled LOCK_SH acquisition"; }
  [ -f "$poison/locked" ] || { kill -9 "$hold_pid" 2>/dev/null || true; fail "R3: flock marker absent before concurrent install"; }
  rc=0; out=$(/bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || { kill -9 "$hold_pid" 2>/dev/null || true; fail "R3: install must fail closed while LOCK_SH reader holds .fm-hook.flock: $out"; }
  case "$out" in
    *lock*|*in\ progress*|*busy*) ;;
    *) kill -9 "$hold_pid" 2>/dev/null || true; fail "R3: concurrent install refusal did not name lock contention: $out" ;;
  esac
  kill -9 "$hold_pid" 2>/dev/null || true
  wait "$hold_pid" 2>/dev/null || true
  /bin/bash -p "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null \
    || fail "R3: install must recover cleanly after SIGKILL holder death"

  # bin/fm-fast-guards.sh must reject removed --skip-readiness flag with usage exit 2
  rc=0; out=$(/bin/bash -p "$work/bin/fm-fast-guards.sh" --root "$work" --skip-readiness 2>&1) || rc=$?
  expect_code 2 "$rc" "R1: removed --skip-readiness must fail closed with exit 2: $out"

  # Stale primary HEAD check: advance primary HEAD without reinstalling -> pre-push refuses as stale
  git -C "$work" checkout -q main
  printf 'advance\n' >> "$work/bin/fm-prepush-hook.sh"
  GIT_AUTHOR_DATE='1700001300 +0000' GIT_COMMITTER_DATE='1700001300 +0000' \
    git -C "$work" -c user.name=f -c user.email=f@example.invalid commit -qam "advance primary hook"
  rc=0; out=$(/usr/bin/git -C "$work" push origin main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "R3: stale pre-push hook relative to primary HEAD must refuse: $out"
  pass "R1/R3 env/loader/privileged-bash hardening, git-config/graft isolation, governed repair-lane refusal, flock races, and stale-HEAD checks hold"
}

fm_test_run_cases \
  test_install_status_remove_and_safety_refusals \
  test_git_push_refuses_on_fast_guard_failure_and_allows_clean_push \
  test_R1_R2_R4_R5_v2_prepush_lifecycle_multiref_and_latency \
  test_R1_R3_env_hardening_flock_races_and_governed_repair_lane \
  -- "$@"
