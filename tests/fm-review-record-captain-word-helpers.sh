#!/usr/bin/env bash
# Shared fixtures and test helpers for tests/fm-review-record-captain-word.test.sh.

write_cw_contract() {  # <dest>
  cat > "$1" <<'EOF'
# Acceptance Contract
## Definition Of Done
### User Outcome Achieved
- Problem: Sample deliverable requires verifiable behavior.
- Required change: Update README and test.
- Scope: Limited to README.md.
- **C1** Deliverable passes verification *(mandatory)*
  - Basis: Request [inferred: A1].
  - Expected: `README.md` passes verification.
  - Verify: `test -s README.md`
  - Edge/negative: Empty file fails exit 1.
  - Evidence: `README.md`
  - Authority: gate
## Assumptions
- **A1** [inferred] README.md is non-empty. Source: Request. Invalidated if: File empty.
## How You're Graded
Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.
## Contract Review
- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: pass - reviewed by openai-codex/gpt-6.1-terra
- Budget: 1 round
EOF
}

make_cw_case() {  # <name>
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state" "$case_dir/home/data/task-x1" "$case_dir/fakebin"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=gpt-5.1" "branch=fm/fixture" "mode=direct-PR" "pr=$URL"
  write_cw_contract "$case_dir/home/data/task-x1/contract.md"
  ln -sf "$JQ_BIN" "$case_dir/fakebin/jq"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "$1:$2" in
  pr:view)
    state_val="OPEN"
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || [ ! -e "$FM_TEST_GH_MERGED_FILE" ] || state_val="MERGED"
    cat <<JSON
{"state":"$state_val","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$FM_TEST_GH_HEAD_VAL","baseRefName":"main","baseRefOid":"$FM_TEST_GH_BASE_VAL","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
    exit 0 ;;
  pr:merge)
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || : > "$FM_TEST_GH_MERGED_FILE"
    echo "merged"
    exit 0 ;;
  api:*)
    if printf '%s' "$*" | grep -q 'pullRequest('; then
      if [ -n "${FM_TEST_GH_MERGED_FILE:-}" ] && [ -e "$FM_TEST_GH_MERGED_FILE" ]; then
        printf 'state=MERGED\nmerged=true\nqueued=false\nbase=main\n'
      else
        printf 'state=OPEN\nmerged=false\nqueued=false\nbase=main\n'
      fi
      exit 0
    fi
    if printf '%s' "$*" | grep -q 'graphql'; then
      printf '{"data":{"repository":{"object":{"oid":"%s","statusCheckRollup":{"contexts":{"totalCount":1,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS","id":"chk-1"}]}}}}}}\n' "$FM_TEST_GH_HEAD_VAL"
      exit 0
    fi
    if printf '%s' "$*" | grep -q '/rules/branches/'; then
      printf '[]\n'
      exit 0
    fi
    if printf '%s' "$*" | grep -q '/branches/[^/]*/protection\|/branches/main'; then
      printf '{"name":"main","protected":false,"protection":{"enabled":false,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}\n'
      exit 0
    fi
    ;;
esac
echo "unexpected gh call: $*" >&2
exit 99
SH
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  pr:view)
    if printf '%s' "$*" | grep -q -- '--json'; then
      shift
      exec gh pr "$@"
    fi
    st="open"
    [ -z "${FM_TEST_GH_MERGED_FILE:-}" ] || [ ! -e "$FM_TEST_GH_MERGED_FILE" ] || st="merged"
    printf 'pull_request:\n  number: %s\n  state: %s\n' "${3:-42}" "$st"
    exit 0 ;;
  pr:*)
    shift
    exec gh pr "$@" ;;
  *)
    exec gh "$@" ;;
esac
SH
  chmod +x "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-axi"
  printf '%s\n' "$case_dir"
}

record_review() {
  local case_dir=$1 head=$2 verdict=$3 reader=${4:-claude-sonnet-5-5} authors=${5:-'{"ship":["gpt-5.1"]}'}
  shift $(( $# < 5 ? $# : 5 ))
  printf 'VERDICT: %s head=%s\nReader findings.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 \
    --report "$case_dir/report.md" "$@"
}

run_cw_pty() {
  local case_dir=$1 head=$2 words=$3
  shift 3
  python3 - "$RECORD" "$case_dir/home" "$URL" "$head" "$words" "$@" <<'PY'
import os, pty, subprocess, sys
rec_bin, home, pr, head, words, *extra = sys.argv[1:]
master, slave = pty.openpty()
env = {**os.environ, "FM_HOME": home, "FM_STATE_OVERRIDE": os.path.join(home, "state")}
try:
    proc = subprocess.Popen(["/usr/bin/python3", "-I", "-B", rec_bin, "captain-word", "--pr", pr, "--head", head, "--words", words, "--interactive-override", *extra], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    os.close(slave); slave = -1
    out, err = proc.communicate()
finally:
    if slave >= 0: os.close(slave)
    os.close(master)
sys.stdout.write(out); sys.stderr.write(err)
raise SystemExit(proc.returncode)
PY
}

run_merge_case() {
  local mode=$1 case_dir=$2
  shift 2
  rm -f "$case_dir/gh.merged"
  python3 - "$mode" "$PR_MERGE" "$case_dir" "$URL" "$HEAD1" "$BASE" "$@" <<'PY'
import os, pty, subprocess, sys
mode, merge_bin, case_dir, pr, head, base, *extra = sys.argv[1:]
home = os.path.join(case_dir, "home")
env = {
    **os.environ,
    "FM_HOME": home,
    "FM_STATE_OVERRIDE": os.path.join(home, "state"),
    "FM_TEST_GH_LOG": os.path.join(case_dir, "gh.log"),
    "FM_TEST_GH_MERGED_FILE": os.path.join(case_dir, "gh.merged"),
    "FM_TEST_GH_HEAD_VAL": head,
    "FM_TEST_GH_BASE_VAL": base,
    "FM_PR_GITHUB_MERGEABLE_RETRY_DELAY": "0",
    "PATH": f"{os.path.join(case_dir, 'fakebin')}:{os.environ.get('PATH', '')}",
}
if mode == "pty":
    master, slave = pty.openpty()
    try:
        proc = subprocess.Popen(["/bin/bash", "-p", merge_bin, "task-x1", pr, *extra], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        os.close(slave); slave = -1
        out, err = proc.communicate()
    finally:
        if slave >= 0: os.close(slave)
        os.close(master)
    rc = proc.returncode
else:
    r = subprocess.run(["/bin/bash", "-p", merge_bin, "task-x1", pr, *extra], stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env)
    out, err, rc = r.stdout, r.stderr, r.returncode
sys.stdout.write(out); sys.stderr.write(err)
raise SystemExit(rc)
PY
}
