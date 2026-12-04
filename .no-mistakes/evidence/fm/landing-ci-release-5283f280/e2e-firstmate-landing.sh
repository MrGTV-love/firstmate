#!/usr/bin/env bash
# Drives the real bin/fm-pr-merge.sh as Main landing Firstmate: real git histories, simulated GitHub (shared gh mock).
# Run from the repo root. Optional: PR_MERGE_UNDER_TEST=<other tree's bin/fm-pr-merge.sh> for comparison.
R=$PWD
H=$(mktemp -d)
# Load the shared fixtures and fixture builders without running any registered test.
sed -n '1,/^pr_merge_test_cases=(/p' tests/fm-pr-merge-tested-tree.test.sh | sed '$d' \
  | sed "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$R/tests#" > "$H/fx.sh"
awk '/^landing_home_config\(\)/,/^}/' tests/fm-pr-merge.test.sh > "$H/home.sh"
awk '/^main_landing_task\(\)/,/^}/' tests/fm-pr-merge.test.sh >> "$H/home.sh"
. "$H/fx.sh"; . "$H/home.sh"
[ -z "${PR_MERGE_UNDER_TEST:-}" ] || PR_MERGE=$PR_MERGE_UNDER_TEST
URL=https://github.com/example/repo/pull/188

setup() { # name -> sets c repo head base tip tree
  c=$(make_case "$1"); make_tested_train "$c"; repo=$c/wt
  head=$(cat "$c/github-head"); base=$(git -C "$repo" rev-parse "$head~2")
  tip=$(jq -r .base_commit.sha "$c/compare-responses/final")
  git -C "$repo" checkout -q --detach "$tip"; echo x > "$repo/unrelated"; git -C "$repo" add unrelated; git -C "$repo" commit -qm 'advance base'
  tip=$(git -C "$repo" rev-parse HEAD); git -C "$repo" checkout -q --detach "$head"
  tree=$(git -C "$repo" merge-tree --write-tree "$tip" "$head")
  write_github_compare "$c" "$tip" "$base" 2
  printf '{"id":12,"run_attempt":1,"event":"pull_request","head_sha":"%s","workflow_id":345,"run_number":1,"pull_requests":[{"number":188,"base":{"ref":"main"}}]}\n' "$head" > "$c/run.json"
  git -C "$repo" remote add origin https://github.com/example/repo.git
  landing_home_config "$repo" github.com/example/repo
  main_landing_task "$repo" task-x1
}
fresh() { # conclusion of the new same-named job
  jq --arg k "$1" '.total_count = 2 | .check_runs[0] += {status:"completed",conclusion:"success"}
    | .check_runs += [(.check_runs[0] | .id = 8 | .conclusion=$k | .details_url = "https://github.com/example/repo/actions/runs/13/job/8")]' "$c/github-runs.json" > "$c/t" && mv "$c/t" "$c/github-runs.json"
  printf '{"id":8,"run_id":13,"run_attempt":1,"name":"ci","check_run_url":"https://api.github.com/repos/example/repo/check-runs/8"}\n' > "$c/job-8.json"
  jq '.id = 13 | .run_number = 2' "$c/run.json" > "$c/run-13.json"
  printf '{"total_count":1,"artifacts":[{"name":"fm-tested-tree-%s-base-%s-attempt-1","expired":false,"workflow_run":{"id":13,"head_sha":"%s"}}]}\n' "$tree" "$tip" "$head" > "$c/artifacts-13.json"
}
merge() { # label
  : > "$c/gh.log"; rm -f "$c/compare-calls"
  RC=0; FM_TEST_CODE_ROOT="$repo" FM_TEST_HOME="$repo" FM_TEST_STATE="$repo/state" run_pr_merge "$c" task-x1 "$URL" > "$c/stdout" 2> "$c/stderr" || RC=$?
  echo "--- $1"; echo "\$ bin/fm-pr-merge.sh task-x1 $URL   -> exit $RC"
  sed "s#$R#<repo>#g; s#$c#<case>#g" "$c/stderr" | sed 's/^/  stderr: /'
  echo "  forge merge calls: $(grep -c '^pr merge' "$c/gh.log")"; grep '^pr merge' "$c/gh.log" | sed 's/^/    gh /'
  echo "  head before=$head after=$(git -C "$repo" rev-parse HEAD)"
}

echo "=== 1. same-head recovery"; setup fm-recover
merge "old CI only, base moved on a disjoint file (expect refusal + reopen-once guidance)"
fresh success; merge "after fresh same-head CI succeeds on the new base (expect exactly one merge of original head)"
for k in skipped neutral failure; do
  echo "=== 2. fresh same job concluded $k"; setup "fm-$k"; fresh "$k"; merge "new job $k, rollup still green (expect refusal, no merge)"
done
echo "=== 3. base moves again before the final read"; setup fm-moves; fresh success
cp "$c/compare-responses/final" "$c/compare-responses/1"
git -C "$repo" checkout -q --detach "$tip"; echo y >> "$repo/unrelated"; git -C "$repo" commit -qam again
write_github_compare "$c" "$(git -C "$repo" rev-parse HEAD)" "$base" 3; cp "$c/compare-responses/1" "$c/compare-responses/1.keep" 2>/dev/null; git -C "$repo" checkout -q --detach "$head"
merge "tip advances between verify and final read (expect refusal, no merge)"
echo "=== 4. fresh run has no tested-tree artifact (unavailable proof)"; setup fm-noart; fresh success
echo '{"total_count":0,"artifacts":[]}' > "$c/artifacts-13.json"; write_tested_artifact "$c" "$tree" "$tip"
merge "older run's matching receipt must not substitute (expect refusal, no merge)"
rm -rf "$H"
