#!/usr/bin/env bash
# Behavior & single-fault tests for bin/fm_pr_enforcement_check.py and narrow CI protection.
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

CHECK="$ROOT/bin/fm_pr_enforcement_check.py"
EP="$ROOT/bin/fm-enforcement-plane.py"
H_SHA="1111111111111111111111111111111111111111"
B_SHA="2222222222222222222222222222222222222222"
B_SHA2="3333333333333333333333333333333333333333"
H_SHA2="4444444444444444444444444444444444444444"
PR_URL="https://github.com/MrGTV-love/firstmate/pull/303"

mk_cli_case() {
  local d="$TMP_ROOT/cli-$1"
  rm -rf "$d"
  mkdir -p "$d/bin" "$d/rulesets" "$d/state/slack-watch" "$d/home/data"
  printf '{\n  "default_branch": "main"\n}\n' >"$d/repo.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '[[{"id":10,"name":"main-prot","target":"branch","enforcement":"active"}]]\n' >"$d/rulesets.json"
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"bypass_actors":[{"actor_id":1,"actor_type":"RepositoryRole","bypass_mode":"always"}],"current_user_can_bypass":"never"}\n' >"$d/rulesets/10.json"
  printf '[[{"filename":"bin/ordinary.sh","status":"modified"}]]\n' >"$d/files.json"
  printf '[[]]\n' >"$d/reviews.json"
  cat >"$d/bin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
ep=""; for a in "$@"; do case "$a" in repos/*) ep=${a%%\?*} ;; esac; done
case "$ep" in
  repos/*/*/rulesets/*) cat "$CASE_DIR/rulesets/${ep##*/}.json" ;;
  repos/*/*/rulesets) cat "$CASE_DIR/rulesets.json" ;;
  repos/*/*/pulls/*/files) cat "$CASE_DIR/files.json" ;;
  repos/*/*/pulls/*/reviews) cat "$CASE_DIR/reviews.json" ;;
  repos/*/*/pulls/*)
    c=$(( $(cat "$CASE_DIR/pr_calls" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$c" >"$CASE_DIR/pr_calls"
    if [ -f "$CASE_DIR/pr_$c.json" ]; then cat "$CASE_DIR/pr_$c.json"; else cat "$CASE_DIR/pr.json"; fi
    ;;
  repos/*/*) cat "$CASE_DIR/repo.json" ;;
  *) echo "unexpected endpoint: $ep" >&2; exit 2 ;;
esac
SH
  chmod +x "$d/bin/gh"
  printf '%s\n' "$d"
}

run_cli() {
  local d=$1
  local owner=${2:-MrGTV-love} repo=${3:-firstmate} base=${4:-main} bsha=${5:-$B_SHA} head=${6:-$H_SHA} url=${7:-$PR_URL} sdir=${8:-$d/state}
  CASE_DIR="$d" PATH="$d/bin:$BASE_PATH" python3 "$CHECK" \
    --host github.com --owner "$owner" --repo "$repo" --number 303 \
    --expected-base "$base" --expected-base-sha "$bsha" --expected-head "$head" \
    --pr-url "$url" --state-dir "$sdir" 2>"$d/err"
}

expect_cli_fail() {
  local d=$1 needle=$2 label=$3 rc=0
  shift 3
  run_cli "$d" "$@" || rc=$?
  [ "$rc" -eq 1 ] || fail "$label: expected rc 1, got $rc (err=$(cat "$d/err"))"
  case "$(cat "$d/err")" in *"$needle"*) ;; *) fail "$label: expected '$needle' in err, got: $(cat "$d/err")" ;; esac
}

test_ci_enforcement_paths_and_protection() {
  python3 - "$EP" "$TMP_ROOT" <<'PY' || fail "is_ci_enforcement_path / FM_PROTECTED_FILES failed"
import importlib.util, json, subprocess, sys
from pathlib import Path
ep_path, tmp = Path(sys.argv[1]), Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("ep", str(ep_path))
ep = importlib.util.module_from_spec(spec); spec.loader.exec_module(ep)
for p in (".github/workflows/pr-gate.yml", ".github/workflows/ci.yml", "ci/pr-gate.py",
          "bin/fm_pr_enforcement_check.py", ".github/rulesets/main.json", "ci/contracts/cc4.py",
          ".GitHub/Workflows/PR-Gate.yml", "CI/Contracts/X.py"):
    assert ep.is_ci_enforcement_path(p) is True, p
for p in ("bin/fm-pr-merge.sh", "bin/fm-enforcement-plane.py", "bin/fm-correct-lint.py",
          "docs/guards/registry.json", "tests/fm-pr-merge.test.sh", "skills/x/SKILL.md", "docs/x.md"):
    assert ep.is_ci_enforcement_path(p) is False, p
for bad in ("", "/etc/passwd", "../secret", "a//b"):
    try: ep.is_ci_enforcement_path(bad); raise AssertionError(f"accepted bad path {bad}")
    except ep.EnforcementPlaneError: pass

repo = tmp / "ep-prot"
(repo / "data/t1").mkdir(parents=True, exist_ok=True); (repo / "state").mkdir(parents=True, exist_ok=True)
(repo / "data/t1/contract.md").write_text("# Contract\nScope: README.md\n", encoding="utf-8")
(repo / "state/t1.meta").write_text(f"contract=data/t1/contract.md\n", encoding="utf-8")
src = ep_path.read_text(encoding="utf-8")
for target in ("bin/fm_correct_policy_lint.py", "bin/fm_pr_enforcement_check.py"):
    assert subprocess.run([sys.executable, str(ep_path), "check-scope", "--meta", str(repo / "state/t1.meta"), "--target", target, "--repo", str(repo)], capture_output=True).returncode == 1
    mut = tmp / ("mut_" + Path(target).name)
    mut.write_text(src.replace(f'    "{target}",\n', ""), encoding="utf-8")
    assert subprocess.run([sys.executable, str(mut), "check-scope", "--meta", str(repo / "state/t1.meta"), "--target", target, "--repo", str(repo)], capture_output=True).returncode == 0
PY
  pass "is_ci_enforcement_path and FM_PROTECTED_FILES single-omission controls pass"
}

test_principal_non_bypass_paginated_and_ruby_fnmatch() {
  local d
  d=$(mk_cli_case "pnb-other")
  run_cli "$d" other repo main || fail "non-firstmate repo must pass"
  d=$(mk_cli_case "pnb-feat")
  printf '{"head":{"sha":"%s"},"base":{"ref":"feature/x","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  run_cli "$d" MrGTV-love firstmate feature/x || fail "non-main/integration branch must pass"

  d=$(mk_cli_case "pnb-main-ok")
  run_cli "$d" || fail "current_user_can_bypass=never with non-empty bypass_actors must pass: $(cat "$d/err")"

  d=$(mk_cli_case "pnb-page2-always")
  printf '[[{"id":10,"target":"branch","enforcement":"active"}],[{"id":11,"target":"branch","enforcement":"active"}]]\n' >"$d/rulesets.json"
  printf '{"id":11,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~ALL"],"exclude":[]}},"current_user_can_bypass":"always"}\n' >"$d/rulesets/11.json"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "page-2 always bypass"

  d=$(mk_cli_case "pnb-pr-only")
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"current_user_can_bypass":"pull_requests_only"}\n' >"$d/rulesets/10.json"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "pull_requests_only bypass"

  d=$(mk_cli_case "pnb-missing-main")
  printf '[[]]\n' >"$d/rulesets.json"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "missing active main protection"

  # Ruby File.fnmatch(..., File::FNM_PATHNAME) on integration/a/b vs integration/foo
  d=$(mk_cli_case "fnm-1")
  printf '{"head":{"sha":"%s"},"base":{"ref":"integration/a/b","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~ALL"],"exclude":["refs/heads/integration/**"]}},"current_user_can_bypass":"always"}\n' >"$d/rulesets/10.json"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "exclude /** must NOT exclude integration/a/b" MrGTV-love firstmate integration/a/b

  d=$(mk_cli_case "fnm-2")
  printf '{"head":{"sha":"%s"},"base":{"ref":"integration/a/b","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["refs/heads/integration/**/*"],"exclude":["refs/heads/integration/*"]}},"current_user_can_bypass":"always"}\n' >"$d/rulesets/10.json"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "include /**/* minus /* applies to integration/a/b" MrGTV-love firstmate integration/a/b

  d=$(mk_cli_case "fnm-3")
  printf '{"head":{"sha":"%s"},"base":{"ref":"integration/a/b","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["refs/heads/integration/**"],"exclude":[]}},"current_user_can_bypass":"always"}\n' >"$d/rulesets/10.json"
  run_cli "$d" MrGTV-love firstmate integration/a/b || fail "terminal /** must NOT match integration/a/b"
  printf '{"head":{"sha":"%s"},"base":{"ref":"integration/foo","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  rm -f "$d/pr_calls"
  expect_cli_fail "$d" "REFUSED: rule=principal-non-bypass" "terminal /** MUST match integration/foo" MrGTV-love firstmate integration/foo
  pass "principal non-bypass handles pagination and Ruby FNM_PATHNAME semantics"
}

test_pr_files_pagination_renames_and_ordinary() {
  local d
  d=$(mk_cli_case "files-ord")
  run_cli "$d" || fail "ordinary 0-CI-file PR must pass with 0 approvals"

  d=$(mk_cli_case "files-p2-ci")
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":2,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '[[{"filename":"bin/a.sh","status":"modified"}],[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "page-2 CI path without approval"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" >"$d/reviews.json"
  rm -f "$d/pr_calls"
  run_cli "$d" || fail "page-2 CI path with human approval must pass"

  d=$(mk_cli_case "files-rename-ok")
  printf '[[{"filename":"docs/old.md","previous_filename":".github/workflows/ci.yml","status":"renamed"}]]\n' >"$d/files.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "renamed CI workflow requires approval"

  d=$(mk_cli_case "files-rename-bad")
  printf '[[{"filename":"docs/old.md","status":"renamed"}]]\n' >"$d/files.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "renamed row missing previous_filename must fail closed"

  d=$(mk_cli_case "files-bad-status")
  printf '[[{"filename":"docs/old.md","status":"bogus"}]]\n' >"$d/files.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "unknown file status must fail closed"

  d=$(mk_cli_case "files-trunc")
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":3,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "truncated file pagination must refuse"

  d=$(mk_cli_case "files-pr2-bsha")
  cp "$d/pr.json" "$d/pr_1.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA2" >"$d/pr_2.json"
  expect_cli_fail "$d" "REFUSED: rule=pr-base-sha-mismatch" "mid-files same-count base SHA advance must refuse"
  pass "PR file pagination, rename validation, ordinary pass, and pr2 base-SHA drift checks pass"
}

test_ci_enforcement_auth_captain_word_and_reviews() {
  local d t0 t1
  # Entry head/base mismatches
  d=$(mk_cli_case "snap-head")
  expect_cli_fail "$d" "REFUSED: rule=pr-head-mismatch" "entry head mismatch" MrGTV-love firstmate main "$B_SHA" "$H_SHA2"

  # pr_final retarget integration/foo -> main & base-SHA advance after /files
  d=$(mk_cli_case "snap-final-retarget")
  printf '{"head":{"sha":"%s"},"base":{"ref":"integration/foo","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr.json"
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" >"$d/reviews.json"
  cp "$d/pr.json" "$d/pr_1.json"; cp "$d/pr.json" "$d/pr_2.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA" >"$d/pr_3.json"
  expect_cli_fail "$d" "REFUSED: rule=pr-base-mismatch" "pr_final base retarget must refuse" MrGTV-love firstmate integration/foo

  # Writerless FIFO review-records.jsonl must refuse in <2s
  d=$(mk_cli_case "fifo")
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" >"$d/reviews.json"
  mkfifo "$d/state/review-records.jsonl"
  t0=$(date +%s)
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "FIFO review-records must fail closed"
  t1=$(date +%s)
  [ $((t1 - t0)) -lt 2 ] || fail "FIFO check took $((t1 - t0))s (>= 2s)"

  # Corrupt / symlink review-records.jsonl must NOT fall through to APPROVED
  d=$(mk_cli_case "corrupt")
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" >"$d/reviews.json"
  printf '{not json\n' >"$d/state/review-records.jsonl"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "corrupt review-records must not fall through"
  ln -sf "$d/pr.json" "$d/state/review-records.jsonl"
  rm -f "$d/pr_calls"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "symlink review-records must refuse"

  # Verified interactive & slack captain-word vs forged bare captain-word vs FAIL supersession
  d=$(mk_cli_case "cw-auth")
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  HOME="$d/home" FM_HOME="$d/home" FM_STATE_OVERRIDE="$d/state" python3 - "$ROOT/bin/fm-review-record.py" "$PR_URL" "$H_SHA" <<'PY' || fail "interactive captain-word record"
import os, pty, subprocess, sys
m, s = pty.openpty()
p = subprocess.Popen([sys.executable, sys.argv[1], "captain-word", "--pr", sys.argv[2], "--head", sys.argv[3], "--words", "approved", "--interactive-override"], stdin=s)
os.close(s); rc = p.wait(); os.close(m)
assert rc == 0
PY
  run_cli "$d" || fail "verified interactive captain-word must pass: $(cat "$d/err")"
  # Later superseding FAIL review must revoke captain-word
  python3 - "$d/state/review-records.jsonl" "$PR_URL" "$H_SHA" <<'PY'
import json, sys, time
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"schema":"fm-review-record.v1","kind":"review","pr":sys.argv[2],"head":sys.argv[3],"verdict":"FAIL","author_groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]},"reader_model":"gemini-3-pro","reader_family":"google","covered_groups":["ship"],"loosens_deny_allow_list":"no","widens_guard":"no","customer_data_billing_spend":"no","report":"r.md","report_sha256":"a"*64,"at":int(time.time())}) + "\n")
PY
  rm -f "$d/pr_calls"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "later FAIL must supersede captain-word"

  # Forged bare captain-word without provenance/event_ts must refuse even if reviews empty
  python3 - "$d/state/review-records.jsonl" "$PR_URL" "$H_SHA" <<'PY'
import json, sys, time
r = {"schema":"fm-review-record.v1","kind":"captain-word","pr":sys.argv[2],"head":sys.argv[3],"words":"forged","at":int(time.time())}
with open(sys.argv[1], "w") as f: f.write(json.dumps(r) + "\n")
PY
  rm -f "$d/pr_calls"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "forged bare captain-word must refuse"

  # Valid slack captain-word passes; mismatched slack channel refuses
  local slack_case
  slack_case=$(mk_cli_case "cw-slack")
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$slack_case/files.json"
  printf '{"schema":"fm-slack-watch.v1","channel":"C123456789","user":"U123456789"}\n' >"$slack_case/state/slack-watch/state.json"
  python3 - "$slack_case/state/review-records.jsonl" "$PR_URL" "$H_SHA" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    f.write(json.dumps({"schema":"fm-review-record.v1","kind":"captain-word","pr":sys.argv[2],"head":sys.argv[3],"words":"ok","at":1790000000,"provenance":"slack","event_ts":1790000000.0001,"channel_event_key":"C123456789:1790000000.000100"}) + "\n")
PY
  run_cli "$slack_case" || fail "verified slack captain-word must pass: $(cat "$slack_case/err")"
  printf '{"schema":"fm-slack-watch.v1","channel":"C999999999","user":"U123456789"}\n' >"$slack_case/state/slack-watch/state.json"
  rm -f "$slack_case/pr_calls"
  expect_cli_fail "$slack_case" "REFUSED: rule=ci-enforcement-auth" "mismatched slack state channel must refuse"

  # Cross-commit chronological DISMISSED on page 2 revokes earlier APPROVED; self/bot APPROVED refused
  d=$(mk_cli_case "rev-supersede")
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"author1","type":"User"}},{"id":2,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:01:00Z","user":{"login":"ci[bot]","type":"Bot"}},{"id":3,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:02:00Z","user":{"login":"rev1","type":"User"}}],[{"id":4,"state":"DISMISSED","commit_id":"other","submitted_at":"2026-12-13T10:05:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" "$H_SHA" "$H_SHA" >"$d/reviews.json"
  expect_cli_fail "$d" "REFUSED: rule=ci-enforcement-auth" "author/bot/superseded approvals must refuse"
  pass "live snapshot binding, FIFO/corrupt ledger, captain-word provenance, and review supersession pass"
}

test_pr_merge_integration() {
  local c m head url rc=0
  url=$PR_URL
  c=$(make_case "merge-norm"); m="$c/wt"; head=$(git -C "$m" rev-parse HEAD)
  add_gh_mocks "$c" "$head"
  landing_home_config "$m" github.com/mrgtv-love/firstmate; main_landing_task "$m" task-x1
  FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" record_review "$c" "$url" "$head" >/dev/null || fail "record_review"

  # 1. Ordinary PR passes through fm-pr-merge.sh cleanly
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" \
    run_pr_merge "$c" task-x1 "$url" >"$c/out" 2>"$c/err" || fail "ordinary merge failed: $(cat "$c/err")"
  assert_logged_gh_merge "$c" 303 MrGTV-love/firstmate --squash

  # 2. CI-file PR without human approval refuses BEFORE gh pr merge
  c=$(make_case "merge-ci-deny"); m="$c/wt"; head=$(git -C "$m" rev-parse HEAD)
  add_gh_mocks "$c" "$head"
  landing_home_config "$m" github.com/mrgtv-love/firstmate; main_landing_task "$m" task-x1
  FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" record_review "$c" "$url" "$head" >/dev/null
  printf '[{"filename":"ci/pr-gate.py","status":"modified"}]\n' >"$c/pr-files.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"pr-author","type":"User"}}\n' "$head" "$(cat "$c/github-base")" >"$c/live-pr.json"
  : >"$c/gh.log"; rc=0
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" \
    run_pr_merge "$c" task-x1 "$url" >"$c/out" 2>"$c/err" || rc=$?
  expect_code 1 "$rc" "unapproved CI PR must refuse"
  grep -q 'REFUSED: rule=ci-enforcement-auth' "$c/err" || fail "expected ci-enforcement-auth refusal, got: $(cat "$c/err")"
  ! grep -q '^pr merge ' "$c/gh.log" || fail "gh pr merge must NOT run when check refuses"

  # 3. Retarget during github_prepare_stacked_children refuses before gh pr merge; post-check head advance fails --match-head-commit; human APPROVED merges
  printf '[{"id":9,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"human1","type":"User"}}]\n' "$head" >"$c/pr-reviews.json"
  cat >"$c/retarget-hook.sh" <<SH
#!/usr/bin/env bash
printf '{"head":{"sha":"$head"},"base":{"ref":"integration/hijack","sha":"$(cat "$c/github-base")"},"changed_files":1,"user":{"login":"pr-author","type":"User"}}\n' >"$c/retargeted-pr.json"
printf '{"data":{"repository":{"pullRequests":{"totalCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}\n'
SH
  chmod +x "$c/retarget-hook.sh"
  : >"$c/gh.log"; rc=0
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PULL_REQUESTS_HANDLER="$c/retarget-hook.sh" FM_TEST_GH_PR_LIVE_JSON="$c/retargeted-pr.json" \
    run_pr_merge "$c" task-x1 "$url" --squash >"$c/out" 2>"$c/err" || rc=$?
  expect_code 1 "$rc" "retarget during stacked prep must refuse"
  ! grep -q '^pr merge ' "$c/gh.log" || fail "gh pr merge ran after stacked retarget"

  printf '1\n' >"$c/github-merge-rc"
  printf 'error: Head branch was modified (--match-head-commit)\n' >"$c/github-merge-output"
  rc=0
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" FM_TEST_GH_PR_REVIEWS_JSON="$c/pr-reviews.json" \
    run_pr_merge "$c" task-x1 "$url" >"$c/out" 2>"$c/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "post-check head advance must fail gh pr merge"
  rm -f "$c/github-merge-rc" "$c/github-merge-output"

  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" FM_TEST_GH_PR_REVIEWS_JSON="$c/pr-reviews.json" \
    run_pr_merge "$c" task-x1 "$url" >"$c/out" 2>"$c/err" || fail "approved CI PR failed: $(cat "$c/err")"

  # 4. --repair-lane path enforces the exact same gate
  c=$(make_case "merge-rl"); m="$c/wt"
  mkdir -p "$m/bin" "$m/.github/workflows"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$m/bin/fm-fast-guards.sh"; chmod +x "$m/bin/fm-fast-guards.sh"
  printf 'jobs:\n  g:\n    steps:\n      - run: date\n      - run: python3 bin/fm-correct-lint.py --root .\n' >"$m/.github/workflows/ci.yml"
  git -C "$m" add -A && git -C "$m" commit -q -m 'base workflow gate'
  git -C "$m" update-ref refs/remotes/origin/main "$(git -C "$m" rev-parse HEAD)"
  git -C "$m" rev-parse refs/remotes/origin/main >"$c/github-base"
  printf 'jobs:\n  g:\n    steps:\n      - run: date\n' >"$m/.github/workflows/ci.yml"
  git -C "$m" commit -q -am 'remove workflow gate'
  head=$(git -C "$m" rev-parse HEAD)
  add_gh_mocks "$c" "$head"
  landing_home_config "$m" github.com/mrgtv-love/firstmate; main_landing_task "$m" task-x1
  mkdir -p "$m/data/task-x1"
  printf '# Contract\nScope: .github/workflows/ci.yml\n' >"$m/data/task-x1/contract.md"
  printf 'contract=%s/data/task-x1/contract.md@%s\n' "$m" "$(shasum -a 256 "$m/data/task-x1/contract.md" | awk '{print $1}')" >>"$m/state/task-x1.meta"
  sed -i.bak 's/^mode=.*/mode=repair-lane/' "$m/state/task-x1.meta"
  printf '[{"filename":".github/workflows/ci.yml","status":"modified"}]\n' >"$c/pr-files.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"pr-author","type":"User"}}\n' "$head" "$(cat "$c/github-base")" >"$c/live-pr.json"
  rc=0
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" \
    run_pr_merge "$c" task-x1 "$url" --repair-lane >"$c/out" 2>"$c/err" || rc=$?
  expect_code 1 "$rc" "--repair-lane must refuse unapproved CI PR"
  grep -q 'REFUSED: rule=ci-enforcement-auth' "$c/err" || fail "--repair-lane expected ci-enforcement-auth refusal, got: $(cat "$c/err")"
  printf '[{"id":9,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"human1","type":"User"}}]\n' "$head" >"$c/pr-reviews.json"
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" FM_TEST_GH_PR_REVIEWS_JSON="$c/pr-reviews.json" \
    run_pr_merge "$c" task-x1 "$url" --repair-lane >"$c/out" 2>"$c/err" || fail "--repair-lane approved CI PR failed: $(cat "$c/err")"
  pass "fm-pr-merge.sh normal and --repair-lane enforcement integration passes"
}

_fault_copy_ws() {
  local w="$TMP_ROOT/fault-$1"
  rm -rf "$w"
  mkdir -p "$w/bin" "$w/tests" "$w/docs/guards"
  cp "$ROOT/bin/"*.py "$ROOT/bin/"*.sh "$ROOT/bin/fm-tools.tsv" "$w/bin/"
  cp "$ROOT/tests/lib.sh" "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-pr-merge-helpers.sh" "$w/tests/"
  cp "$ROOT/docs/guards/registry.json" "$w/docs/guards/registry.json"
  git -C "$w" init -q -b main && git -C "$w" add -A && git -C "$w" -c user.name=f -c user.email=f@e commit -q -m base
  printf '%s\n' "$w"
}

_run_lint_fault() {
  local id=$1 file=$2 old=$3 new=$4 w rc=0
  w=$(_fault_copy_ws "$id")
  mkdir -p "$w/ci" "$w/.github/workflows"
  case "$id" in
    D1|D4) printf 'bash x.py\n' >"$w/bin/t.sh" ;;
    D2) printf 'PROTECTED_PATTERNS = ("bin/fm-*",)\n' >"$w/bin/t.py" ;;
    D3) printf 'on:\n  pull_request:\n    types: [edited]\njobs:\n  g:\n    if: always()\n' >"$w/.github/workflows/pr-gate.yml" ;;
  esac
  python3 "$w/bin/fm-correct-lint.py" --root "$w" --base main >/dev/null 2>&1 && fail "$id intact unexpectedly passed on violation fixture" || true
  python3 - "$w/$file" "$old" "$new" <<'PY'
import sys
p, o, n = sys.argv[1:4]
t = open(p).read()
assert o in t, f"pattern not found in {p}"
open(p, "w").write(t.replace(o, n, 1))
PY
  python3 "$w/bin/fm-correct-lint.py" --root "$w" --base main >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "$id fault did not flip check green->red"
  pass "$id single-fault sensitivity verified"
}

test_single_fault_D1() { _run_lint_fault D1 bin/fm_correct_policy_lint.py 'tok.lower().endswith(".py")' 'False'; }
test_single_fault_D2() { _run_lint_fault D2 bin/fm_correct_policy_lint.py '"bin/fm-" in s.value' 'False'; }
test_single_fault_D3() { _run_lint_fault D3 bin/fm_correct_policy_lint.py 'if not edited: continue' 'return findings'; }
test_single_fault_D4() { _run_lint_fault D4 bin/fm-correct-lint.py 'findings.extend(check_no_bash_invoking_py(root))' 'pass'; }

test_single_fault_D5() {
  local w rc=0
  w=$(_fault_copy_ws D5)
  python3 -c "import importlib.util as u; s=u.spec_from_file_location('e','$w/bin/fm-enforcement-plane.py'); m=u.module_from_spec(s); s.loader.exec_module(m); assert m.is_ci_enforcement_path('ci/pr-gate.py')" || fail "D5 intact failed"
  python3 - "$w/bin/fm-enforcement-plane.py" <<'PY'
import sys; t = open(sys.argv[1]).read(); o = 'return low in CI_ENFORCEMENT_FILES or any(low.startswith(p) for p in CI_ENFORCEMENT_PREFIXES)'; assert o in t
open(sys.argv[1], "w").write(t.replace(o, 'return False', 1))
PY
  python3 -c "import importlib.util as u; s=u.spec_from_file_location('e','$w/bin/fm-enforcement-plane.py'); m=u.module_from_spec(s); s.loader.exec_module(m); assert m.is_ci_enforcement_path('ci/pr-gate.py')" 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || fail "D5 fault passed"
  pass "D5 single-fault sensitivity verified"
}

test_single_fault_D6() {
  local d w rc=0
  d=$(mk_cli_case "fd6"); w=$(_fault_copy_ws D6)
  printf '{"id":10,"target":"branch","enforcement":"active","conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},"current_user_can_bypass":"always"}\n' >"$d/rulesets/10.json"
  CASE_DIR="$d" PATH="$d/bin:$BASE_PATH" python3 "$w/bin/fm_pr_enforcement_check.py" --host github.com --owner MrGTV-love --repo firstmate --number 303 --expected-base main --expected-base-sha "$B_SHA" --expected-head "$H_SHA" --pr-url "$PR_URL" --state-dir "$d/state" 2>/dev/null && fail "D6 intact should refuse" || true
  python3 - "$w/bin/fm_pr_enforcement_check.py" <<'PY'
import sys; t = open(sys.argv[1]).read(); o = 'detail.get("current_user_can_bypass") != "never"'; assert o in t
open(sys.argv[1], "w").write(t.replace(o, 'False', 1))
PY
  CASE_DIR="$d" PATH="$d/bin:$BASE_PATH" python3 "$w/bin/fm_pr_enforcement_check.py" --host github.com --owner MrGTV-love --repo firstmate --number 303 --expected-base main --expected-base-sha "$B_SHA" --expected-head "$H_SHA" --pr-url "$PR_URL" --state-dir "$d/state" 2>/dev/null || rc=$?
  [ "$rc" -eq 0 ] || fail "D6 fault did not pass"
  pass "D6 single-fault sensitivity verified"
}

test_single_fault_D7() {
  local d w rc=0
  d=$(mk_cli_case "fd7"); w=$(_fault_copy_ws D7)
  printf '[[{"filename":"ci/pr-gate.py","status":"modified"}]]\n' >"$d/files.json"
  printf '[[{"id":1,"state":"APPROVED","commit_id":"%s","submitted_at":"2026-12-13T10:00:00Z","user":{"login":"rev1","type":"User"}}]]\n' "$H_SHA" >"$d/reviews.json"
  cp "$d/pr.json" "$d/pr_1.json"; cp "$d/pr.json" "$d/pr_2.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"author1","type":"User"}}\n' "$H_SHA" "$B_SHA2" >"$d/pr_3.json"
  CASE_DIR="$d" PATH="$d/bin:$BASE_PATH" python3 "$w/bin/fm_pr_enforcement_check.py" --host github.com --owner MrGTV-love --repo firstmate --number 303 --expected-base main --expected-base-sha "$B_SHA" --expected-head "$H_SHA" --pr-url "$PR_URL" --state-dir "$d/state" 2>/dev/null && fail "D7 intact should refuse" || true
  python3 - "$w/bin/fm_pr_enforcement_check.py" <<'PY'
import sys; t = open(sys.argv[1]).read(); o = 'pr_final = _read_live_pr'; assert o in t
open(sys.argv[1], "w").write(t.replace(o, 'return #', 1))
PY
  rm -f "$d/pr_calls"
  CASE_DIR="$d" PATH="$d/bin:$BASE_PATH" python3 "$w/bin/fm_pr_enforcement_check.py" --host github.com --owner MrGTV-love --repo firstmate --number 303 --expected-base main --expected-base-sha "$B_SHA" --expected-head "$H_SHA" --pr-url "$PR_URL" --state-dir "$d/state" 2>/dev/null || rc=$?
  [ "$rc" -eq 0 ] || fail "D7 fault did not pass"
  pass "D7 single-fault sensitivity verified"
}

test_single_fault_D8() {
  local c m head w rc=0
  w=$(_fault_copy_ws D8)
  c=$(make_case "fd8"); m="$c/wt"; head=$(git -C "$m" rev-parse HEAD)
  add_gh_mocks "$c" "$head"
  landing_home_config "$m" github.com/mrgtv-love/firstmate; main_landing_task "$m" task-x1
  FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" record_review "$c" "$PR_URL" "$head" >/dev/null
  printf '[{"filename":"ci/pr-gate.py","status":"modified"}]\n' >"$c/pr-files.json"
  printf '{"head":{"sha":"%s"},"base":{"ref":"main","sha":"%s"},"changed_files":1,"user":{"login":"pr-author","type":"User"}}\n' "$head" "$(cat "$c/github-base")" >"$c/live-pr.json"
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" PR_MERGE="$w/bin/fm-pr-merge.sh" run_pr_merge "$c" task-x1 "$PR_URL" 2>/dev/null && fail "D8 intact should refuse" || true
  python3 - "$w/bin/fm-pr-merge.sh" <<'PY'
import sys; t = open(sys.argv[1]).read(); o = 'python3 "$SCRIPT_DIR/fm_pr_enforcement_check.py"'; assert o in t
open(sys.argv[1], "w").write(t.replace(o, 'true "$SCRIPT_DIR/fm_pr_enforcement_check.py"', 1))
PY
  FM_TEST_CODE_ROOT="$m" FM_TEST_HOME="$m" FM_TEST_STATE="$m/state" FM_TEST_GH_PR_FILES_JSON="$c/pr-files.json" FM_TEST_GH_PR_LIVE_JSON="$c/live-pr.json" PR_MERGE="$w/bin/fm-pr-merge.sh" run_pr_merge "$c" task-x1 "$PR_URL" >"$c/out2" 2>"$c/err2" || rc=$?
  [ "$rc" -eq 0 ] || fail "D8 fault did not bypass (rc=$rc err=$(cat "$c/err2"))"
  pass "D8 single-fault sensitivity verified"
}

test_single_fault_D9() {
  local mut="$TMP_ROOT/mut-reg.json" rc=0
  bash "$ROOT/bin/fm-guard-lint.sh" --mode enforce --counts >/dev/null 2>&1 || fail "D9 intact failed"
  python3 - "$ROOT/docs/guards/registry.json" "$mut" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["beyond_audit_active"] = [x for x in d["beyond_audit_active"] if x != "pr-ci-enforcement-auth"]
json.dump(d, open(sys.argv[2], "w"), indent=2)
PY
  bash "$ROOT/bin/fm-guard-lint.sh" --mode enforce --counts --registry "$mut" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "D9 fault unexpectedly passed"
  pass "D9 single-fault sensitivity verified"
}

enforcement_check_cases=(
  test_ci_enforcement_paths_and_protection
  test_principal_non_bypass_paginated_and_ruby_fnmatch
  test_pr_files_pagination_renames_and_ordinary
  test_ci_enforcement_auth_captain_word_and_reviews
  test_pr_merge_integration
  test_single_fault_D1
  test_single_fault_D2
  test_single_fault_D3
  test_single_fault_D4
  test_single_fault_D5
  test_single_fault_D6
  test_single_fault_D7
  test_single_fault_D8
  test_single_fault_D9
)
fm_test_run_cases "${enforcement_check_cases[@]}" -- "$@"
