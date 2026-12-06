#!/usr/bin/env bash
# Contract tests for .github/workflows/ci.yml's runner-spend safeguards.
#
# Origin: the 2026-09-12 GitHub Actions starvation incident. firstmate CI had no
# concurrency deduplication, so every superseded PR head kept its full job
# fan-out, and four jobs carried no timeout at all. These tests hold both
# safeguards: PR runs supersede within one PR, main pushes coalesce into one
# running plus one pending run per branch without ever cancelling the running
# one, and every CI job carries a finite hang tripwire drawn from the
# four-tier timeout policy that docs/fm-test-portable-shards.md "Timeouts"
# owns (fast, normal, heavy, watcher), so no job drifts back to a one-off number.
#
# The workflow is parsed as YAML and its concurrency expressions are resolved
# against simulated pull_request and push contexts, so the assertions describe
# what GitHub would do, not how the file happens to be spelled.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"

assert_present "$CI_WORKFLOW" ".github/workflows/ci.yml is missing"
command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .github/workflows/ci.yml as YAML"

# Resolve the workflow's concurrency contract under one simulated event and
# print "<group><TAB><cancel-in-progress>". Only the two expression constructs
# this workflow uses are resolved: an `a || b` fallback and an `==` comparison.
resolve_concurrency() {
  local event=$1 pr_number=$2 run_id=$3 ref=${4:-refs/heads/main}
  ruby -ryaml -e '
doc = YAML.load_file(ARGV[0])
concurrency = doc.fetch("concurrency")
context = {
  "github.workflow" => doc.fetch("name"),
  "github.event_name" => ARGV[1],
  "github.event.pull_request.number" => ARGV[2],
  "github.run_id" => ARGV[3],
  "github.ref" => ARGV[4],
}

value = lambda do |token|
  token = token.strip
  next token[1..-2] if token.start_with?("\x27") && token.end_with?("\x27")
  raise "unresolvable context reference: #{token}" unless context.key?(token)
  context.fetch(token)
end

evaluate = lambda do |expression|
  expression = expression.strip
  if expression.include?("==")
    left, right = expression.split("==", 2)
    next value.call(left) == value.call(right) ? "true" : "false"
  end
  resolved = expression.split("||").map { |token| value.call(token) }.find { |v| !v.empty? }
  resolved.to_s
end

interpolate = lambda do |raw|
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/) { evaluate.call(Regexp.last_match(1)) }
end

puts [interpolate.call(concurrency.fetch("group")),
      interpolate.call(concurrency.fetch("cancel-in-progress"))].join("\t")
' "$CI_WORKFLOW" "$event" "$pr_number" "$run_id" "$ref"
}

job_timeout() {
  ruby -ryaml -e '
puts YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$1"
}

# Tier membership is the executable inventory of the timeout policy: a new job
# must join a tier, and a job-level value outside these tiers is exactly the
# one-off number the policy removed.
FAST_TIER_JOBS='pr-plan ci-gate test-coverage invariants tests-timing-aggregate'
NORMAL_TIER_JOBS='lint lint-pr tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-parallel-3 tests-portable-family-parallel tests-portable-serial cpu-pass-concurrency macos-stock-bash'
HEAVY_TIER_JOBS='tests-herdr'
# The PR cancel job's own tier: an outer cap above every other job's timeout.
WATCHER_TIER_JOBS='cancel-on-failure'

# Print the one timeout every listed job shares; fail on any disagreement.
tier_timeout() {  # <tier> <job>...
  local tier=$1 job first actual
  shift
  first=
  for job in "$@"; do
    actual=$(job_timeout "$job") || fail "could not read the $job timeout"
    case "$actual" in ''|*[!0-9]*) fail "$job ($tier tier) has no integer timeout, got $actual" ;; esac
    if [ -z "$first" ]; then
      first=$actual
    elif [ "$actual" != "$first" ]; then
      fail "$tier tier jobs must share one timeout, got $first and $actual ($job)"
    fi
  done
  printf '%s\n' "$first"
}

# Print every job id in the workflow, one per line.
workflow_jobs() {
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").keys' "$CI_WORKFLOW"
}

group_of() { printf '%s\n' "$1" | cut -f1; }
cancel_of() { printf '%s\n' "$1" | cut -f2; }

test_pr_pushes_supersede_within_one_pr() {
  local first second
  first=$(resolve_concurrency pull_request 108 900001) || fail "could not resolve PR concurrency"
  second=$(resolve_concurrency pull_request 108 900002) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "two runs of one PR must share a concurrency group, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "PR runs must cancel the in-progress run, got $(cancel_of "$first")"
  pass "a newer push to one PR supersedes that PR's in-flight CI"
}

test_separate_prs_do_not_cancel_each_other() {
  local one two
  one=$(resolve_concurrency pull_request 108 900001) || fail "could not resolve PR concurrency"
  two=$(resolve_concurrency pull_request 109 900003) || fail "could not resolve PR concurrency"
  [ "$(group_of "$one")" != "$(group_of "$two")" ] \
    || fail "distinct PRs must not share a concurrency group ($(group_of "$one"))"
  pass "distinct PRs get distinct concurrency groups"
}

test_main_pushes_coalesce_without_cancelling() {
  local first second pr other_branch
  first=$(resolve_concurrency push '' 900010) || fail "could not resolve push concurrency"
  second=$(resolve_concurrency push '' 900011) || fail "could not resolve push concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "every push to one branch must share a group so a burst keeps one pending run, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = false ] \
    || fail "push runs must never cancel the running run, got $(cancel_of "$first")"
  pr=$(resolve_concurrency pull_request 108 900012) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" != "$(group_of "$pr")" ] \
    || fail "a main push must not share a group with a pull request run ($(group_of "$pr"))"
  other_branch=$(resolve_concurrency push '' 900013 refs/heads/release) || fail "could not resolve push concurrency"
  [ "$(group_of "$first")" != "$(group_of "$other_branch")" ] \
    || fail "pushes to different branches must not share a group ($(group_of "$other_branch"))"
  pass "main pushes share one group per branch and never cancel the running run"
}

test_every_job_has_a_finite_timeout() {
  local reported
  reported=$(ruby -ryaml -e '
YAML.load_file(ARGV[0]).fetch("jobs").each do |name, job|
  timeout = job["timeout-minutes"]
  next if timeout.is_a?(Integer) && timeout > 0
  puts "#{name}: #{timeout.inspect}"
end
' "$CI_WORKFLOW") || fail "could not read job timeouts from ci.yml"
  [ -z "$reported" ] || fail "these CI jobs have no finite hang tripwire:"$'\n'"$reported"
  pass "every ci.yml job carries a finite timeout"
}

# Every job sits in exactly one tier, and the workflow carries exactly four
# distinct job-level timeouts: one per tier, no one-off numbers.
test_every_job_belongs_to_exactly_one_timeout_tier() {
  local expected actual distinct
  # shellcheck disable=SC2086
  expected=$(printf '%s\n' $FAST_TIER_JOBS $NORMAL_TIER_JOBS $HEAVY_TIER_JOBS $WATCHER_TIER_JOBS | LC_ALL=C sort)
  [ "$(printf '%s\n' "$expected" | LC_ALL=C sort -u)" = "$expected" ] \
    || fail "a job is listed in more than one timeout tier:"$'\n'"$expected"
  actual=$(workflow_jobs | LC_ALL=C sort) || fail "could not list ci.yml jobs"
  [ "$actual" = "$expected" ] \
    || fail "ci.yml jobs and the timeout tiers disagree; every job must join one tier"$'\n'"workflow: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"tiers: $(printf '%s' "$expected" | tr '\n' ' ')"
  distinct=$(for job in $expected; do job_timeout "$job"; done | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$distinct" = 4 ] \
    || fail "ci.yml must carry exactly four distinct job timeouts (fast, normal, heavy, watcher), got $distinct"
  pass "every ci.yml job belongs to one of the four timeout tiers"
}

# Fast tier: seconds-long checks share one short tripwire in the 5-10 minute band.
test_fast_tier_shares_one_short_tripwire() {
  local fast
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  [ "$fast" -ge 5 ] && [ "$fast" -le 10 ] \
    || fail "fast tier must be a 5-10 minute hang tripwire, got $fast"
  pass "fast tier jobs share one $fast minute tripwire"
}

# Normal tier: every test or lint lane shares ONE fixed 60-minute budget,
# above the fast tier. That budget is a hang tripwire, not a packing estimate.
test_normal_tier_shares_one_budget() {
  local fast normal
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  [ "$normal" -gt "$fast" ] \
    || fail "normal tier ($normal) must exceed the fast tier ($fast)"
  [ "$normal" = 60 ] \
    || fail "normal tier must be the single 60-minute shared budget, got $normal"
  pass "normal tier jobs share one $normal minute budget"
}

# Heavy tier: Herdr alone carries a job-level last-resort backstop above the
# normal tier, while its family-run step owns a tighter tripwire so the
# always() cleanup and timing upload still run after a hang.
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop() {
  local normal heavy step
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  heavy=$(tier_timeout heavy $HEAVY_TIER_JOBS) || exit 1
  [ "$heavy" -gt "$normal" ] \
    || fail "heavy tier backstop ($heavy) must exceed the normal tier ($normal)"
  [ "$heavy" -ge 90 ] && [ "$heavy" -le 120 ] \
    || fail "heavy tier backstop must stay a 90-120 minute last resort, got $heavy"
  step=$(ruby -ryaml -e '
steps = YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("steps")
index = steps.index { |s| s["id"] == "run-real-herdr-family" }
raise "no run-real-herdr-family step" unless index
teardown = steps.index { |s| s["id"] == "cleanup-herdr-lab-sessions" }
raise "no cleanup-herdr-lab-sessions step" unless teardown
raise "teardown must follow the family-run step" unless teardown > index
raise "teardown must run under always()" unless steps[teardown]["if"].to_s.strip == "always()"
puts steps[index].fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" tests-herdr) || fail "could not read the Herdr family-run step"
  case "$step" in ''|*[!0-9]*) fail "the Herdr family-run step needs its own timeout-minutes, got $step" ;; esac
  [ "$step" = 60 ] \
    || fail "the Herdr family-run step must be the 60-minute tripwire, got $step"
  [ "$step" -lt "$heavy" ] \
    || fail "the Herdr step tripwire ($step) must stay below the job backstop ($heavy)"
  pass "Herdr keeps a $step minute step tripwire under a $heavy minute job backstop"
}

test_ci_matrices_match_executable_partitions() {
  ruby -ryaml -ropen3 - "$CI_WORKFLOW" "$ROOT" <<'RUBY' || fail "CI partition contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
root = ARGV[1]
# Each sharded lane runs exactly the shards pr-plan planned, under the lane
# name pr-plan read from the runner; a filtered matrix's job total is not the
# lane's shard count, so no lane may derive its name from it.
{
  "tests-portable-serial" => "serial",
  "tests-portable-family-parallel" => "family_parallel",
  "tests-herdr" => "herdr",
}.each do |job_name, key|
  job = jobs.fetch(job_name)
  strat = job.fetch("strategy")
  raise "#{job_name} stops its other shards on a failure only on a pull request" \
    unless strat.fetch("fail-fast").to_s.strip == "${{ github.event_name == 'pull_request' }}"
  raise "#{job_name} must run the shard matrix pr-plan planned in #{key}" \
    unless strat.fetch("matrix").to_s.strip == "${{ fromJSON(needs.pr-plan.outputs.#{key}) }}"
  raise "pr-plan must publish its #{key} plan" unless jobs.fetch("pr-plan").fetch("outputs").key?(key)
  lanes = job.fetch("steps").flat_map { |s| s.fetch("env", {}).values }.grep(/matrix\.lane/)
  raise "#{job_name} must run the lane its planned matrix entry names" unless lanes == ["${{ matrix.lane }}"]
  raise "#{job_name} must not name its lane from the planned matrix's job total" if job.to_s.include?("job-total")
end
matrix = jobs.fetch("lint").fetch("strategy").fetch("matrix")
raise "unexpected lint dimensions" unless matrix.keys == ["partition"]
parts = matrix.fetch("partition")
roots = parts.flat_map do |p|
  output, result = Open3.capture2(File.join(root, "bin/fm-lint.sh"), "--partition", "#{p}of#{parts.length}", "--list-files")
  raise "unsupported lint partition" unless result.success?
  output.lines.map(&:strip)
end
canonical, result = Open3.capture2({"CI" => "true"}, File.join(root, "bin/fm-lint.sh"), "--list-files")
raise "lint matrix loses or duplicates canonical roots" unless result.success? && roots.sort == canonical.lines.map(&:strip).sort
RUBY
  pass "CI matrices cover every executable serial lane and canonical lint root exactly once"
}

# Each parallel job's runner invocation is read from its parsed run step and
# split into words, so the check is the --lane and --jobs the runner receives,
# whichever spelling or flag order the step uses.
test_parallel_lanes_pass_the_modeled_job_count() {
  local coverage jobs family_jobs
  coverage=$("$ROOT/bin/fm-test-run.sh" --check-coverage 2>/dev/null)
  jobs=$(printf '%s\n' "$coverage" | sed -n 's/.*parallel_jobs=\([0-9][0-9]*\).*/\1/p')
  family_jobs=$(printf '%s\n' "$coverage" | sed -n 's/.*family_parallel_jobs=\([0-9][0-9]*\).*/\1/p')
  [ -n "$jobs" ] || fail "the runner did not report parallel_jobs, so CI cannot be checked against the model"
  [ -n "$family_jobs" ] || fail "the runner did not report family_parallel_jobs, so CI cannot be checked against the model"
  [ "$jobs" -gt 1 ] || fail "parallel_jobs must be greater than one, got $jobs"
  [ "$family_jobs" -gt 1 ] || fail "family_parallel_jobs must be greater than one, got $family_jobs"
  ruby -ryaml -rshellwords -ropen3 - "$CI_WORKFLOW" "$jobs" "$family_jobs" "$ROOT" <<'RUBY' || fail "portable parallel CI job count"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
want = ARGV[1]
want_family = ARGV[2]
parallel_jobs = jobs.keys.grep(/\Atests-portable-parallel/)
runner = File.join(ARGV[3], "bin/fm-test-run.sh")
out, status = Open3.capture2(runner, "--list-lanes")
expected = out.lines.map(&:strip).grep(/\Aportable-parallel-\d+\z/)
raise "parallel jobs do not match executable lanes" \
  unless status.success? && parallel_jobs.sort == expected.map { |lane| "tests-#{lane}" }.sort
expected.each do |lane|
  job = "tests-#{lane}"
  raise "#{job} must be one independent job, not a matrix" if jobs.fetch(job).key?("strategy")
  raise "timing aggregate must need #{job}" unless Array(jobs.fetch("tests-timing-aggregate")["needs"]).include?(job)
  raise "#{job} must upload its own timing artifact" unless jobs.fetch(job).fetch("steps").any? do |s|
    s.fetch("uses", "").start_with?("actions/upload-artifact@") && s.fetch("with")["name"] == "fm-test-timing-#{lane}"
  end
  commands = jobs.fetch(job).fetch("steps").map { |s| s["run"] }.compact.flat_map do |run|
    run.gsub(/\\\n/, " ").lines.reject { |l| l.strip.start_with?("#") }.map { |l| Shellwords.split(l) }
  end.select { |words| words.first == "bin/fm-test-run.sh" }
  raise "#{job} must invoke bin/fm-test-run.sh exactly once, got #{commands.length}" unless commands.length == 1
  words = commands.first.drop(1)
  options = {}
  index = 0
  while index < words.length
    word = words[index]
    if (match = word.match(/\A--(lane|jobs)=(.*)\z/))
      options[match[1]] = match[2]
    elsif %w[--lane --jobs].include?(word)
      options[word.delete_prefix("--")] = words[index + 1]
      index += 1
    end
    index += 1
  end
  raise "#{job} must run --lane #{lane}, got #{options["lane"].inspect}" unless options["lane"] == lane
  raise "#{job} must pass --jobs #{want}, the count CI runs and the model starts from, got #{options["jobs"].inspect}" \
    unless options["jobs"] == want
  if lane == "portable-parallel-1"
    skip_index = words.index("--fail-on-gate-skip")
    raise "#{job} must fail on a skipped Pi typecheck" \
      unless skip_index && words[skip_index + 1] == "Pi extension typecheck prerequisite not found"
  end
end
pi_lane, pi_status = Open3.capture2(runner, "--list", "--lane", "portable-parallel-1")
raise "Pi typecheck must run on its provisioned shard" \
  unless pi_status.success? && pi_lane.lines.map(&:strip).include?("tests/fm-pi-primary-types.test.sh")
fam_cmds = jobs.fetch("tests-portable-family-parallel").fetch("steps").map { |s| s["run"] }.compact.flat_map do |run|
  run.gsub(/\\\n/, " ").lines.reject { |l| l.strip.start_with?("#") }.map { |l| Shellwords.split(l) }
end.select { |words| words.first == "bin/fm-test-run.sh" }
raise "tests-portable-family-parallel must invoke bin/fm-test-run.sh exactly once" unless fam_cmds.length == 1
fam_words = fam_cmds.first.drop(1)
fam_jobs_idx = fam_words.index("--jobs")
fam_jobs_val = fam_jobs_idx ? fam_words[fam_jobs_idx + 1] : nil
raise "tests-portable-family-parallel must pass --jobs #{want_family}, got #{fam_jobs_val.inspect}" unless fam_jobs_val == want_family
RUBY
  pass "portable parallel and family-parallel jobs pass the modeled concurrency"
}

# Execute each producer's shell on an actual merge checkout, then resolve the
# upload inputs from its outputs. This catches recording the event base rather
# than the merge parent (a rerun may have a newer event base).
test_pull_request_uploads_actual_tested_tree() {
  ruby -ryaml -rtmpdir -ropen3 -rjson - "$ROOT" <<'RUBY' || fail "pull_request tested-tree artifacts"
root = ARGV.fetch(0)
%w[ci no-mistakes-required].each do |workflow|
  doc = YAML.load_file("#{root}/.github/workflows/#{workflow}.yml")
  context = {"github.event_name" => "pull_request", "matrix.partition" => 1,
             "github.run_attempt" => 3}
  expand = lambda do |value|
    value.to_s.gsub(/\$\{\{\s*(.*?)\s*\}\}/) { context.fetch(Regexp.last_match(1)).to_s }
  end
  enabled = lambda do |step|
    next true unless step.key?("if")
    expression = step.fetch("if").gsub(/github\.event_name|matrix\.partition/) { |key| JSON.generate(context.fetch(key)) }
    eval(expression) # The fixture resolves workflow predicates, not shell source.
  end
  uploads = []
  doc.fetch("jobs").each_value do |job|
    steps = job.fetch("steps", [])
    steps.each_with_index do |step, index|
      next unless step.fetch("uses", "").start_with?("actions/upload-artifact@")
      next unless step.fetch("with").fetch("name").start_with?("fm-tested-tree-")
      next unless enabled.call(step)
      raise "tree upload needs a checkout first" unless steps.take(index).any? { |s| s.fetch("uses", "").start_with?("actions/checkout@") }
      producer = steps.take(index).find { |s| s["id"] == "tested-tree" && enabled.call(s) }
      raise "no enabled producer" unless producer
      Dir.mktmpdir("fm-workflow-tree-") do |dir|
        git = lambda do |*args|
          out, status = Open3.capture2e("git", "-C", dir, *args)
          raise out unless status.success?
          out.strip
        end
        git.call("init", "-q")
        git.call("config", "user.name", "fixture")
        git.call("config", "user.email", "fixture@example.invalid")
        File.write("#{dir}/base", "base")
        git.call("add", "."); git.call("commit", "-qm", "base")
        base = git.call("rev-parse", "HEAD")
        git.call("checkout", "-qb", "fixture-pr")
        File.write("#{dir}/head", "head")
        git.call("add", "."); git.call("commit", "-qm", "head")
        head = git.call("rev-parse", "HEAD")
        git.call("checkout", "-q", "--detach", base)
        git.call("merge", "--no-ff", "-qm", "merge", head)
        tree = git.call("rev-parse", "HEAD^{tree}")
        output = "#{dir}/outputs"
        env = {"GITHUB_OUTPUT" => output, "RUNNER_TEMP" => dir}
        result, status = Open3.capture2e(env, "bash", "-eu", "-c", producer.fetch("run"), chdir: dir)
        raise result unless status.success?
        File.readlines(output, chomp: true).each do |line|
          key, value = line.split("=", 2)
          context["steps.tested-tree.outputs.#{key}"] = value
        end
        context["runner.temp"] = dir
        inputs = step.fetch("with")
        name = expand.call(inputs.fetch("name"))
        raise "record does not bind actual checked tree, merge parent and attempt: #{name}" unless name == "fm-tested-tree-#{tree}-base-#{base}-attempt-3"
        raise "upload payload missing" unless File.read(expand.call(inputs.fetch("path"))).split == [tree, base]
        uploads << name
      end
    end
  end
  raise "#{workflow}: no PR run record uploaded" if uploads.empty?
end
RUBY
  pass "both pull_request workflows upload the actual checked merge tree and parent for the run attempt"
}

# Resolve every job-level if: under simulated push, workflow_dispatch, and pull
# request contexts (GitHub's implicit success() included), then run the real
# CI gate step on the simulated needs results, including injected failures.
test_pr_scope_job_predicates_and_ci_gate() {
  ruby -ryaml -rjson -ropen3 - "$CI_WORKFLOW" <<'RUBY' || fail "split PR/main CI predicates and CI gate"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
pr_trigger = doc.fetch(true).fetch("pull_request")
pr_types = pr_trigger.fetch("types", %w[opened synchronize reopened])
raise "pull_request must not run on label edits, got types #{pr_types.inspect}" if pr_types.include?("labeled")
# pr-plan publishes one value per shard lane job: empty when it planned none
# of that job's shards, and non-empty when it planned at least one.
lane_keys = {
  "tests-portable-parallel-1" => "parallel_1", "tests-portable-parallel-2" => "parallel_2",
  "tests-portable-parallel-3" => "parallel_3", "tests-portable-family-parallel" => "family_parallel",
  "tests-portable-serial" => "serial", "tests-herdr" => "herdr",
}
raise "pr-plan outputs must be exactly run_full, run_macos and one plan per shard lane job" \
  unless jobs.fetch("pr-plan").fetch("outputs").keys.sort == (%w[run_full run_macos] + lane_keys.values).sort
raise "pr-plan must plan every event, not only pull requests" if jobs.fetch("pr-plan").key?("if")
gate = jobs.fetch("ci-gate")
lint_uploads = jobs.fetch("lint").fetch("steps").select do |s|
  s.fetch("uses", "").start_with?("actions/upload-artifact@") &&
    s.fetch("with", {}).fetch("name", "").start_with?("fm-tested-tree-")
end
raise "lint must not duplicate the fm-tested-tree upload now owned by pr-plan" unless lint_uploads.empty?
raise "ci-gate must need every other job" unless Array(gate["needs"]).sort == (jobs.keys - ["ci-gate"]).sort
gate_steps = gate.fetch("steps").select { |s| s.key?("run") }
raise "ci-gate must have one run step" unless gate_steps.length == 1
gate_step = gate_steps.first

repository = "MrGTV-love/firstmate"
evaluate = lambda do |job_name, results, ctx|
  job = jobs.fetch(job_name)
  needs = Array(job["needs"])
  expr = job.fetch("if", "").to_s.strip
  expr = expr[3..-3].strip if expr.start_with?("${{") && expr.end_with?("}}")
  expr = "true" if expr.empty?
  expr = "success() && (#{expr})" unless expr.match?(/\b(always|cancelled|failure|success)\(\)/)
  resolved = expr.gsub(/\b(always|cancelled|failure|success)\(\)/) do
    case Regexp.last_match(1)
    when "always" then "true"
    when "cancelled" then "false"
    when "failure" then needs.any? { |n| %w[failure cancelled].include?(results.fetch(n)) }.to_s
    else needs.all? { |n| results.fetch(n) == "success" }.to_s
    end
  end
  resolved = resolved.gsub(/github\.event_name|github\.repository|github\.event\.pull_request\.head\.repo\.full_name|needs\.[\w-]+\.(?:result|outputs\.\w+)/) do |ref|
    case ref
    when "github.event_name" then JSON.generate(ctx.fetch(:event))
    when "github.repository" then JSON.generate(repository)
    when "github.event.pull_request.head.repo.full_name"
      JSON.generate(ctx.fetch(:event) == "pull_request" ? ctx.fetch(:head_repo, repository) : "")
    else
      _, need, kind, key = ref.split(".", 4)
      raise "#{job_name} reads #{need}, which it does not need" unless needs.include?(need)
      JSON.generate(kind == "result" ? results.fetch(need) : ctx.fetch(:outputs).fetch(need, {}).fetch(key, ""))
    end
  end
  leftover = resolved.gsub(/"[^"]*"|'[^']*'|true|false|&&|\|\||==|!=|[!()\s]/, "")
  raise "#{job_name} if: has an unmodeled token #{leftover.inspect} in #{expr.inspect}" unless leftover.empty?
  eval(resolved) # The fixture resolves workflow predicates, not shell source.
end

simulate = lambda do |ctx|
  results = {}
  pending = jobs.keys
  until pending.empty?
    ready = pending.select { |j| Array(jobs.fetch(j)["needs"]).all? { |n| results.key?(n) } }
    raise "ci.yml needs graph has a cycle" if ready.empty?
    ready.each do |j|
      results[j] = evaluate.call(j, results, ctx) ? ctx.fetch(:results, {}).fetch(j, "success") : "skipped"
    end
    pending -= ready
  end
  results
end

run_gate = lambda do |results, ctx|
  needs = Array(gate["needs"]).reject { |n| results.fetch(n) == "missing" }.each_with_object({}) do |n, h|
    h[n] = {"result" => results.fetch(n), "outputs" => ctx.fetch(:outputs).fetch(n, {})}
  end
  _out, status = Open3.capture2e({"NEEDS_JSON" => JSON.generate(needs)}, "bash", "-eu", "-c", gate_step.fetch("run"))
  status.success?
end

lanes = lane_keys.keys
full = %w[lint cpu-pass-concurrency macos-stock-bash tests-timing-aggregate] + lanes
always = %w[pr-plan test-coverage invariants ci-gate]
narrow = %w[lint-pr tests-timing-aggregate]
watch = %w[cancel-on-failure]
# A plan as pr-plan records it; planned lane jobs get a non-empty value.
plan = lambda do |run_full, planned = [], macos = "false"|
  outputs = {"run_full" => run_full, "run_macos" => macos}
  lane_keys.each { |job, key| outputs[key] = planned.include?(job) ? "planned" : "" }
  {"pr-plan" => outputs}
end
full_plan = plan.call("true", lanes)
some = %w[tests-portable-parallel-2 tests-portable-serial]
cases = {
  "push to main" => [{event: "push", outputs: full_plan}, always + full, true],
  "workflow_dispatch" => [{event: "workflow_dispatch", outputs: full_plan}, always + full, true],
  "push whose plan failed" => [{event: "push", outputs: {}, results: {"pr-plan" => "failure"}}, always, false],
  "PR selecting no test" => [{event: "pull_request", outputs: plan.call("false")}, always + narrow + watch, true],
  "narrow PR" => [{event: "pull_request", outputs: plan.call("false", some)}, always + narrow + some + watch, true],
  "narrow PR selecting a Herdr suite" =>
    [{event: "pull_request", outputs: plan.call("false", ["tests-herdr"])}, always + narrow + ["tests-herdr"] + watch, true],
  "narrow PR touching shell" =>
    [{event: "pull_request", outputs: plan.call("false", [], "true")}, always + narrow + ["macos-stock-bash"] + watch, true],
  "ordinary fork PR" =>
    [{event: "pull_request", head_repo: "outsider/firstmate", outputs: plan.call("false")}, always + narrow, true],
  "escalated fork PR" =>
    [{event: "pull_request", head_repo: "outsider/firstmate", outputs: full_plan}, always + full, true],
  "escalated PR" => [{event: "pull_request", outputs: full_plan}, always + full + watch, true],
  "PR whose plan failed" => [{event: "pull_request", outputs: {}, results: {"pr-plan" => "failure"}}, always, false],
  "narrow PR with a failed planned shard" =>
    [{event: "pull_request", outputs: plan.call("false", some), results: {"tests-portable-serial" => "failure"}}, always + narrow + some + watch, false],
  "narrow PR with a planned lane that never ran" =>
    [{event: "pull_request", outputs: plan.call("false", some), results: {"tests-portable-serial" => "skipped"}}, always + narrow + some + watch, false],
  "narrow PR with failed changed lint" =>
    [{event: "pull_request", outputs: plan.call("false", some), results: {"lint-pr" => "failure"}}, always + narrow + some + watch, false],
  "escalated PR with a cancelled serial shard" =>
    [{event: "pull_request", outputs: full_plan, results: {"tests-portable-serial" => "cancelled"}}, always + full + watch, false],
  "escalated PR whose Herdr lane never ran" =>
    [{event: "pull_request", outputs: full_plan, results: {"tests-herdr" => "skipped"}}, always + full + watch, false],
  # A cancelled run never reports green, even when every lane the gate checks
  # by name has already passed and only conditional lanes were cut short.
  "PR touching Herdr and shell, cancelled after its changed lanes passed" =>
    [{event: "pull_request", outputs: plan.call("false", ["tests-herdr"], "true"),
      results: {"tests-herdr" => "cancelled", "macos-stock-bash" => "cancelled", "cancel-on-failure" => "cancelled"}},
     always + narrow + watch + %w[tests-herdr macos-stock-bash], false],
  # A run cancelled from outside (a newer push or a manual cancel) after every
  # required job passed, while the cancel job still polls, ends red too.
  "escalated PR cancelled from outside while the cancel job polled" =>
    [{event: "pull_request", outputs: full_plan, results: {"cancel-on-failure" => "cancelled"}},
     always + full + watch, false],
  # The state the PR cancel job leaves: the first failure, every behavior lane
  # it cut short cancelled, the timing aggregate skipped, the cheap checks passed.
  "escalated PR stopped by the cancel job after a serial failure" =>
    [{event: "pull_request", outputs: full_plan,
      results: (full - %w[lint]).to_h { |job| [job, "cancelled"] }.merge(
        "tests-portable-serial" => "failure", "tests-timing-aggregate" => "skipped", "cancel-on-failure" => "cancelled")},
     always + full + watch, false],
  "push with no lint result" => [{event: "push", outputs: full_plan, results: {"lint" => "skipped"}}, always + full, false],
  "push with a skipped serial lane" => [{event: "push", outputs: full_plan, results: {"tests-portable-serial" => "skipped"}}, always + full, false],
  "push with a skipped coverage guard" => [{event: "push", outputs: full_plan, results: {"test-coverage" => "skipped"}}, always + full, false],
}
full.grep(/\Atests-portable-parallel-/).product(%w[failure cancelled skipped missing]).each do |job, outcome|
  cases["push with #{job} #{outcome}"] =
    [{event: "push", outputs: full_plan, results: {job => outcome}}, always + full, false]
  cases["narrow PR planning #{job} with it #{outcome}"] =
    [{event: "pull_request", outputs: plan.call("false", [job]), results: {job => outcome}}, always + narrow + [job] + watch, false]
end
cases.each do |label, (ctx, expected_ran, gate_passes)|
  results = simulate.call(ctx)
  ran = results.reject { |_, r| r == "skipped" }.keys
  ran |= ctx.fetch(:results, {}).select { |_, r| r == "skipped" }.keys
  raise "#{label}: ran #{ran.sort.inspect}, expected #{expected_ran.sort.inspect}" unless ran.sort == expected_ran.sort
  raise "#{label}: CI gate #{gate_passes ? "refused" : "accepted"} #{results.inspect}" unless run_gate.call(results, ctx) == gate_passes
end
RUBY
  pass "job predicates run the full matrix on main and escalated PRs and only the planned shards on a narrow PR, and CI gate passes only when every planned shard passed"
}

# A pull request run stops spending runners once it is red, without ever cutting
# short the planner or a cheap check, and main pushes keep every result.
# The real cancel step runs against a fake gh that serves API-shaped job pages
# through the step's own --jq filter and records every call it receives.
test_pr_run_cancels_on_first_required_failure() {
  ruby -ryaml -rjson -ropen3 -rtmpdir - "$CI_WORKFLOW" <<'RUBY' || fail "PR cancel-on-first-failure contract"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
cancel = jobs.fetch("cancel-on-failure")

# Only the cancel job may hold actions: write.
raise "workflow permissions must stay read-only, got #{doc["permissions"].inspect}" unless doc.fetch("permissions") == {"contents" => "read"}
raise "the cancel job must hold exactly actions: write, got #{cancel["permissions"].inspect}" \
  unless cancel["permissions"] == {"actions" => "write"}
writers = jobs.select { |name, job| name != "cancel-on-failure" && job["permissions"].to_s.include?("write") }.keys
raise "only the cancel job may hold a write token, also: #{writers.inspect}" unless writers.empty?

# The cancel job can start only after the planner and every cheap check have
# reported, and it waits for no behavior job it is meant to cancel.
waits_for = lambda { |job| Array(jobs.fetch(job)["needs"]).flat_map { |n| [n] + waits_for.call(n) }.uniq }
cheap = %w[pr-plan lint lint-pr test-coverage invariants]
early = cheap - waits_for.call("cancel-on-failure")
raise "a behavior failure could cancel #{early.inspect}: the cancel job can start before they report" unless early.empty?
behavior = Array(jobs.fetch("ci-gate")["needs"]) - cheap - %w[tests-timing-aggregate]
blocked = behavior & waits_for.call("cancel-on-failure")
raise "the cancel job waits for #{blocked.inspect}, so it can never cancel them" unless blocked.empty?

# Behavior matrices stop their other shards on a pull request's first failure;
# main pushes keep every shard, and lint never cancels another partition.
fail_fast = lambda do |job, event|
  value = jobs.fetch(job).fetch("strategy").fetch("fail-fast", true)
  next value if value == true || value == false
  expr = value.to_s.strip
  raise "#{job} fail-fast is not one expression: #{value.inspect}" unless expr.start_with?("${{") && expr.end_with?("}}")
  expr = expr[3..-3].gsub("github.event_name", JSON.generate(event))
  raise "#{job} fail-fast has an unmodeled token: #{value.inspect}" unless expr.gsub(/"[^"]*"|'[^']*'|==|!=|\s/, "").empty?
  eval(expr) # The fixture resolves a workflow expression, not shell source.
end
%w[tests-portable-serial tests-portable-family-parallel tests-herdr].each do |job|
  %w[push workflow_dispatch].each do |event|
    raise "#{job} must report every shard on #{event}" unless fail_fast.call(job, event) == false
  end
  raise "#{job} must stop its other shards on a pull request's first failure" unless fail_fast.call(job, "pull_request") == true
end
%w[push workflow_dispatch pull_request].each do |event|
  raise "a lint failure must never cancel another partition (#{event})" unless fail_fast.call("lint", event) == false
end

steps = cancel.fetch("steps")
raise "the cancel job must be one run step that checks out nothing" unless steps.length == 1 && steps.first.key?("run")
step = steps.first
max_failed_reads = Integer(step.fetch("env").fetch("MAX_FAILED_READS"))
# The job watches until every other job ends, so its timeout is only an outer
# cap: GitHub's hosted maximum, above every other job's own timeout.
others = jobs.reject { |name, _| name == "cancel-on-failure" }.map { |_, j| Integer(j.fetch("timeout-minutes")) }
raise "the cancel job must be capped at the 360-minute hosted maximum" unless cancel.fetch("timeout-minutes") == 360
raise "the cancel job's cap must exceed every other job's timeout" unless others.max < 360
herdr_limit = Integer(jobs.fetch("tests-herdr").fetch("timeout-minutes")) * 60

gate_name = jobs.fetch("ci-gate").fetch("name")
self_name = cancel.fetch("name")
aggregate_name = jobs.fetch("tests-timing-aggregate").fetch("name")
job = lambda { |name, status, conclusion = nil| {"name" => name, "status" => status, "conclusion" => conclusion} }
done = lambda { |name, conclusion = "success"| job.call(name, "completed", conclusion) }
cheap_done = ["Plan PR gate", "Lint 1", "Lint 2", "Lint 3", "Test coverage guard", "Repo invariants"].map { |n| done.call(n) } +
             [done.call("Lint (PR changed)", "skipped"), done.call("Behavior tests (PR changed)", "skipped")]
watching = job.call(self_name, "in_progress")
serial_failed = cheap_done + [watching, done.call("Behavior portable serial 3", "failure"),
                              job.call("Behavior portable serial 1", "in_progress"),
                              job.call("Behavior portable family-parallel 2", "queued")]
all_running = cheap_done + [watching, job.call("Behavior portable serial 3", "in_progress"),
                            job.call("Behavior portable serial 1", "in_progress")]
cancel_call = "api -X POST repos/MrGTV-love/firstmate/actions/runs/4242/cancel"

herdr_running = cheap_done + [watching, job.call("Behavior tests (Herdr 1)", "in_progress"), job.call("Behavior portable serial 1", "in_progress")]
herdr_failed = cheap_done + [watching, done.call("Behavior tests (Herdr 1)", "failure"), job.call("Behavior portable serial 1", "in_progress")]

# label => [job pages served in order (nil = a failed read), seconds already spent watching,
#           cancel exit status, expected cancel calls, expected job-list reads]
cases = {
  "a failed serial shard while other shards run" => [[serial_failed], 0, 0, 1, 1],
  "a timed-out shard while other shards run" =>
    [[cheap_done + [watching, done.call("Behavior tests (Herdr 2)", "timed_out"), job.call("Behavior tests (Herdr 1)", "in_progress")]], 0, 0, 1, 1],
  "shards still running, then one fails" => [[all_running, serial_failed], 0, 0, 1, 2],
  "a failed job-list read, then a failure" => [[nil, serial_failed], 0, 0, 1, 2],
  "a refused cancel leaves the job green" => [[serial_failed], 0, 1, 1, 1],
  "every job finished green" =>
    [[cheap_done + [watching, done.call("Behavior portable serial 3"), job.call(aggregate_name, "in_progress")]], 0, 0, 0, 1],
  "the timing aggregate failing while a lane still runs" =>
    [[cheap_done + [watching, done.call(aggregate_name, "failure"), job.call("Behavior portable serial 1", "in_progress")]], 0, 0, 1, 1],
  "a failure with only the gate left" =>
    [[cheap_done + [watching, done.call("Behavior portable serial 3", "failure"), job.call(gate_name, "queued")]], 0, 0, 0, 1],
  "a hung Herdr job failing past minute 112" => [[herdr_running, herdr_failed], herdr_limit - 480, 0, 1, 2],
  "a Herdr job started 10 minutes late failing near its own limit" =>
    [[herdr_running, herdr_failed], 600 + herdr_limit - 120, 0, 1, 2],
  "job-list reads failing every time" => [[nil], 0, 0, 0, max_failed_reads],
}

fake_gh = <<~'SH'
  #!/usr/bin/env bash
  set -u
  dir=$FAKE_GH_DIR
  printf '%s\n' "$*" >>"$dir/calls"
  method=GET filter=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -X) method=$2; shift 2 ;;
      --jq) filter=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  [ "$method" = GET ] || exit "$(cat "$dir/cancel-status")"
  read=$(($(cat "$dir/reads") + 1))
  echo "$read" >"$dir/reads"
  page=$dir/page.$read
  [ -e "$page" ] || page=$(ls "$dir"/page.* | sort -t. -k2 -n | tail -1)
  [ -s "$page" ] || exit 1
  jq -r "$filter" "$page"
SH

cases.each do |label, (pages, started, cancel_status, want_cancels, want_reads)|
  Dir.mktmpdir("fm-cancel-on-failure") do |dir|
    File.write(File.join(dir, "gh"), fake_gh)
    File.chmod(0o755, File.join(dir, "gh"))
    File.write(File.join(dir, "reads"), "0")
    File.write(File.join(dir, "calls"), "")
    File.write(File.join(dir, "cancel-status"), cancel_status.to_s)
    pages.each_with_index do |page, i|
      File.write(File.join(dir, "page.#{i + 1}"), page ? JSON.generate("total_count" => page.length, "jobs" => page) : "")
    end
    env = step.fetch("env").transform_values(&:to_s).merge(
      "GH_TOKEN" => "fixture", "POLL_SECONDS" => "0", "FAKE_GH_DIR" => dir, "PATH" => "#{dir}:#{ENV.fetch("PATH")}",
      "GITHUB_REPOSITORY" => "MrGTV-love/firstmate", "GITHUB_RUN_ID" => "4242", "GITHUB_RUN_ATTEMPT" => "2"
    )
    # Setting bash's SECONDS starts the real step as if it had already watched that long.
    out, status = Open3.capture2e(env, "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", "SECONDS=#{started}\n#{step.fetch("run")}")
    calls = File.read(File.join(dir, "calls")).lines.map(&:strip)
    reads = calls.reject { |c| c.include?("-X POST") }
    cancels = calls.select { |c| c.include?("-X POST") }
    raise "#{label}: the cancel step failed (#{status.exitstatus}), so the job would show red:\n#{out}" unless status.success?
    raise "#{label}: read the jobs of another run or attempt: #{reads.inspect}" \
      unless reads.all? { |c| c.include?("repos/MrGTV-love/firstmate/actions/runs/4242/attempts/2/jobs") }
    raise "#{label}: expected #{want_cancels} cancel call(s) for this run, got #{cancels.inspect}\n#{out}" \
      unless cancels.length == want_cancels && cancels.all? { |c| c == cancel_call }
    raise "#{label}: expected #{want_reads} job-list read(s), got #{reads.length}\n#{out}" unless reads.length == want_reads
  end
end
RUBY
  pass "a same-repository PR run cancels on its first failure after the cheap checks report, and main keeps every result"
}

# Run the real pr-plan step on fixture merge commits of a copy of this working
# tree and assert the scope and the shard plan it records. A full plan lists
# every CI shard lane; any other plan lists exactly the lanes holding a test
# of the selection it uploads, and each planned lane's --only-file run keeps
# just those tests. A row whose expected outputs are nil asserts a refusal.
test_pr_plan_scope_on_fixture_merges() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-pr-plan.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  mkdir -p "$tmp/repo"
  (cd "$ROOT" && git ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$tmp/repo" \
    || fail "could not copy the working tree into the pr-plan fixture"
  ruby -ryaml -rjson -ropen3 -rfileutils - "$CI_WORKFLOW" "$tmp/repo" "$tmp" <<'RUBY' || fail "pr-plan scope on fixture merges"
plan = YAML.load_file(ARGV[0]).fetch("jobs").fetch("pr-plan")
dir = ARGV[1]
scratch = ARGV[2]
step = plan.fetch("steps").find { |s| s["id"] == "plan" } or raise "pr-plan has no plan step"
raise "the plan step must run on every event" if step.key?("if")
env_spec = step.fetch("env")
raise "the plan step must read the event name" unless env_spec.fetch("EVENT_NAME") == "${{ github.event_name }}"
label_expr = env_spec.fetch("HAS_FULL_CI_LABEL")
match = label_expr.match(/\A\$\{\{\s*contains\(github\.event\.pull_request\.labels\.\*\.name,\s*'([^']+)'\)\s*\}\}\z/)
raise "unmodeled HAS_FULL_CI_LABEL expression #{label_expr.inspect}" unless match
upload = plan.fetch("steps").find { |s| s.fetch("with", {})["name"] == "fm-test-selection" } \
  or raise "pr-plan must upload the selected test list as fm-test-selection"
raise "the selection upload must follow the plan and skip a full plan" \
  unless upload["if"].to_s.strip == "steps.plan.outputs.run_full != 'true'"
raise "the selection upload must replace an earlier attempt's list" unless upload.fetch("with")["overwrite"] == true
git = lambda do |*args|
  out, status = Open3.capture2e("git", "-C", dir, *args)
  raise out unless status.success?
  out.strip
end
runner = lambda do |*args|
  out, status = Open3.capture2e(File.join(dir, "bin/fm-test-run.sh"), *args, chdir: dir)
  raise "fm-test-run.sh #{args.join(" ")} failed:\n#{out}" unless status.success?
  out.lines.map(&:strip).reject(&:empty?)
end
git.call("init", "-q")
git.call("config", "user.name", "fixture")
git.call("config", "user.email", "fixture@example.invalid")
git.call("add", "-A")
git.call("commit", "-qm", "base")
base = git.call("rev-parse", "HEAD")
# The CI shard lanes and the tests each holds, read lane by lane.
shard_lane = /\A(?:portable-parallel-\d+|(?:portable-family-parallel|portable-serial|real-herdr-gated)-\d+of\d+)\z/
all_lanes = runner.call("--list-lanes").grep(shard_lane)
members = all_lanes.map { |lane| Thread.new { [lane, runner.call("--list", "--lane", lane)] } }.map(&:value).to_h
# Joined at run time so this file never names the path, which would map it to
# this suite through the selector's reference scan.
unmapped = File.join("fixture-unmapped-area", "notes.txt")
full = {"run_full" => "true", "run_macos" => "false"}
narrow = {"run_full" => "false", "run_macos" => "false"}
shell = {"run_full" => "false", "run_macos" => "true"}
[
  ["push to main", "README.md", [], "push", full, "event:push"],
  ["two-file docs", ["README.md", "docs/architecture.md"], [], "pull_request", narrow, "changed-gate", "serial"],
  ["shell change", "tests/fm-brief.test.sh", [], "pull_request", shell, "changed-gate"],
  ["full-ci label", "README.md", ["full-ci"], "pull_request", full, "label:full-ci"],
  ["unrelated label", "README.md", ["docs"], "pull_request", narrow, "changed-gate"],
  ["core infra", ".github/workflows/ci.yml", [], "pull_request", full, "core-infra:.github/workflows/ci.yml"],
  ["core runner engine", "bin/fm-test-run.sh", [], "pull_request", full.merge("run_macos" => "true"), "core-infra:bin/fm-test-run.sh"],
  ["weight hints manifest", "tests/manifests/weight-hints.tsv", [], "pull_request", narrow, "changed-gate"],
  ["family tests manifest", "tests/manifests/families/pure-contract-unit.tests", [], "pull_request", narrow, "changed-gate"],
  ["broad selection", "bin/fm-pr-merge.sh", [], "pull_request", shell, "changed-gate"],
  ["Herdr suite", "tests/fm-backend-herdr-smoke.test.sh", [], "pull_request", shell, "changed-gate"],
  ["unmapped path", unmapped, [], "pull_request", full, "unmapped-path:#{unmapped}"],
  ["full-ci label with an unmapped path", unmapped, ["full-ci"], "pull_request", full, "label:full-ci"],
  ["invalid path rule",
   [["tests/manifests/families/pure-contract-unit.paths", "fixture-invalid-area/*\tno-such-family\n"],
    File.join("fixture-invalid-area", "notes.txt")],
   [], "pull_request", nil, "invalid path rule matched source path"],
].each do |label, paths, labels, event, want, reason, unplanned_key|
  git.call("checkout", "-q", "--detach", base)
  Array(paths).each do |entry|
    path, text = Array(entry)
    file = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.open(file, "a") { |f| f.write(text || "\n# pr-plan fixture change\n") }
  end
  git.call("add", "-A")
  git.call("commit", "-qm", "change #{label}")
  head = git.call("rev-parse", "HEAD")
  git.call("checkout", "-q", "--detach", base)
  git.call("merge", "--no-ff", "-qm", "merge", head)
  temp = File.join(scratch, "runner-temp-#{label.tr(" ", "-")}")
  FileUtils.mkdir_p(temp)
  output = File.join(temp, "outputs")
  File.write(output, "")
  env = {"GITHUB_OUTPUT" => output, "RUNNER_TEMP" => temp, "EVENT_NAME" => event,
         "HAS_FULL_CI_LABEL" => labels.include?(match[1]).to_s}
  log, status = Open3.capture2e(env, "bash", "-eu", "-c", step.fetch("run"), chdir: dir)
  if want.nil?
    raise "#{label}: plan step succeeded, expected a refusal:\n#{log}" if status.success?
    raise "#{label}: expected refusal #{reason}, log was #{log}" unless log.include?(reason)
    next
  end
  raise "#{label}: plan step failed:\n#{log}" unless status.success?
  got = File.readlines(output, chomp: true).map { |l| l.split("=", 2) }.to_h
  raise "#{label}: expected reason #{reason}, log was #{log}" unless log.match?(/reason=#{Regexp.escape(reason)}/)
  raise "#{label}: recorded #{got.inspect}, expected #{want.inspect}" \
    unless got.slice("run_full", "run_macos") == want
  planned = []
  (1..3).each do |k|
    value = got.fetch("parallel_#{k}", "")
    raise "#{label}: parallel_#{k} must be true or empty, got #{value.inspect}" unless ["", "true"].include?(value)
    planned << "portable-parallel-#{k}" if value == "true"
  end
  {"family_parallel" => "portable-family-parallel-", "serial" => "portable-serial-", "herdr" => "real-herdr-gated-"}.each do |key, prefix|
    value = got.fetch(key, "")
    next if value.empty?
    entries = JSON.parse(value).fetch("include")
    raise "#{label}: #{key} plans an empty matrix" if entries.empty?
    entries.each do |e|
      raise "#{label}: #{key} entry #{e.inspect} is not a #{prefix} shard named by its index" \
        unless e.keys.sort == %w[lane shard] && e["shard"].is_a?(Integer) && e["lane"].match?(/\A#{prefix}#{e["shard"]}of\d+\z/)
      planned << e.fetch("lane")
    end
  end
  raise "#{label}: lane outside the runner's shard lanes: #{(planned - all_lanes).inspect}" unless (planned - all_lanes).empty?
  if want["run_full"] == "true"
    raise "#{label}: a full plan must list every shard lane, missing #{(all_lanes - planned).inspect}" \
      unless planned.sort == all_lanes.sort
    next
  end
  selection = File.join(temp, "fm-test-selection", "selected.txt")
  raise "#{label}: no selected test list at #{selection}" unless File.file?(selection)
  selected = File.readlines(selection, chomp: true).reject(&:empty?)
  raise "#{label}: uploaded #{selected.inspect}, not the changed-test selection" \
    unless selected == runner.call("--changed", "--base", "HEAD^1", "--list")
  holding = all_lanes.select { |lane| !(members.fetch(lane) & selected).empty? }
  raise "#{label}: planned #{planned.sort.inspect}, the lanes holding a selected test are #{holding.sort.inspect}" \
    unless planned.sort == holding.sort
  raise "#{label}: must plan no #{unplanned_key} shard, got #{got[unplanned_key].inspect}" \
    if unplanned_key && !got.fetch(unplanned_key, "").empty?
  holding.first(2).each do |lane|
    kept = runner.call("--list", "--lane", lane, "--only-file", selection)
    raise "#{label}: #{lane} --only-file kept #{kept.inspect}, expected #{(members.fetch(lane) & selected).inspect}" \
      unless kept == members.fetch(lane) & selected
  end
end
RUBY
  pass "pr-plan plans every shard lane on main, a full-ci label, a core or unmapped path, and otherwise only the lanes holding a selected test, and still refuses an invalid path rule"
}

# A lane's --only-file keeps just the tests the list names, --list-lanes with
# it names only the lanes holding one, a lane holding none runs nothing, and a
# list naming anything but a test script is refused.
test_only_file_filters_lanes_to_the_listed_tests() {
  local tmp runner=$ROOT/bin/fm-test-run.sh serial_lane a b out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-only-file.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  serial_lane=$("$runner" --list-lanes | grep -m1 '^portable-serial-2of') || fail "no second serial shard lane"
  a=$("$runner" --list --lane portable-parallel-1 | sed -n 2p)
  b=$("$runner" --list --lane "$serial_lane" | sed -n 1p)
  [ -n "$a" ] && [ -n "$b" ] || fail "could not read two shard members"
  printf '%s\n%s\n' "$a" "$b" >"$tmp/selected"
  out=$("$runner" --list --lane portable-parallel-1 --only-file "$tmp/selected") || fail "--only-file --list failed"
  [ "$out" = "$a" ] || fail "portable-parallel-1 --only-file kept [$out], expected [$a]"
  out=$("$runner" --list-lanes --only-file "$tmp/selected") || fail "--list-lanes --only-file failed"
  [ "$out" = "$(printf '%s\n' portable-parallel-1 portable-serial "$serial_lane")" ] \
    || fail "--list-lanes --only-file listed [$out], expected portable-parallel-1, portable-serial and $serial_lane"
  printf '%s\n' "$b" >"$tmp/other"
  rc=0
  out=$("$runner" --lane portable-parallel-1 --only-file "$tmp/other" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "a lane holding no listed test must run nothing and pass, exit $rc: $out"
  assert_contains "$out" "FM_TEST_SUMMARY total=0" "a lane holding no listed test ran tests"
  printf 'README.md\n' >"$tmp/bad"
  rc=0
  out=$("$runner" --list --lane portable-parallel-1 --only-file "$tmp/bad" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a list naming a non-test path must be refused with exit 2, got $rc: $out"
  assert_contains "$out" "README.md" "the refusal must name the bad entry"
  rc=0
  out=$("$runner" --list-lanes --only-file "$tmp/missing" 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "a missing --only-file list must be refused with exit 2, got $rc: $out"
  pass "--only-file keeps a lane to its listed tests, --list-lanes names only the lanes holding one, and a bad list is refused"
}

# Run each shard lane job's real run step against a stub runner that records
# its arguments: a narrow plan runs the planned lane filtered to the downloaded
# selection, and a full plan runs the whole lane.
test_lane_jobs_filter_to_the_selection_on_a_narrow_plan() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-lane-steps.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  mkdir -p "$tmp/bin"
  # shellcheck disable=SC2016  # the stub's own unexpanded text
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"$FM_STUB_ARGS"\n' >"$tmp/bin/fm-test-run.sh"
  chmod +x "$tmp/bin/fm-test-run.sh"
  ruby -ryaml -ropen3 - "$CI_WORKFLOW" "$tmp" <<'RUBY' || fail "lane jobs and the selection"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
dir = ARGV[1]
{"tests-portable-parallel-1" => "portable-parallel-1", "tests-portable-parallel-2" => "portable-parallel-2",
 "tests-portable-parallel-3" => "portable-parallel-3", "tests-portable-family-parallel" => "portable-family-parallel-2of8",
 "tests-portable-serial" => "portable-serial-2of19", "tests-herdr" => "real-herdr-gated-2of3"}.each do |job_name, lane|
  steps = jobs.fetch(job_name).fetch("steps")
  run_at = steps.index { |s| s["run"].to_s.include?("bin/fm-test-run.sh") } or raise "#{job_name} runs no lane"
  fetch_at = steps.index { |s| s.fetch("with", {})["name"] == "fm-test-selection" }
  raise "#{job_name} must download the selection before its run step" unless fetch_at && fetch_at < run_at
  fetch = steps[fetch_at]
  raise "#{job_name} must download the selection only on a narrow plan" \
    unless fetch["uses"].start_with?("actions/download-artifact@") && fetch["if"].to_s.strip == "needs.pr-plan.outputs.run_full != 'true'"
  raise "#{job_name} must download into the runner temp selection directory" \
    unless fetch.fetch("with")["path"] == "${{ runner.temp }}/fm-test-selection"
  %w[true false].each do |run_full|
    context = {"matrix.lane" => lane, "matrix.shard" => "2", "needs.pr-plan.outputs.run_full" => run_full}
    expand = ->(v) { v.to_s.gsub(/\$\{\{\s*(.*?)\s*\}\}/) { context.fetch(Regexp.last_match(1)) } }
    env = steps[run_at].fetch("env", {}).to_h { |k, v| [k, expand.call(v)] }
    env.merge!("RUNNER_TEMP" => dir, "FM_STUB_ARGS" => "#{dir}/args")
    out, status = Open3.capture2e(env, "bash", "-eu", "-c", expand.call(steps[run_at]["run"]), chdir: dir)
    raise "#{job_name} run step failed:\n#{out}" unless status.success?
    args = File.readlines("#{dir}/args", chomp: true)
    raise "#{job_name} ran #{args.inspect}, not --lane #{lane}" unless args.each_cons(2).include?(["--lane", lane])
    only = args.each_cons(2).find { |a, _| a == "--only-file" }
    want = run_full == "true" ? nil : ["--only-file", "#{dir}/fm-test-selection/selected.txt"]
    raise "#{job_name} with run_full=#{run_full} passed #{only.inspect}, expected #{want.inspect}" unless only == want
  end
end
RUBY
  pass "each shard lane job runs its planned lane filtered to the downloaded selection on a narrow plan and whole on a full plan"
}

test_family_parallel_shards_are_family_pure() {
  local shards
  shards=$("$ROOT/bin/fm-test-run.sh" --list-lanes | grep -c '^portable-family-parallel-[0-9]*of[0-9]*$')
  [ "$shards" -gt 0 ] || fail "no portable-family-parallel shards listed"
  # Verify family purity directly via the runner's own family classifier.
  python3 - "$ROOT" "$shards" <<'PY' || fail "family-parallel shard purity check"
import subprocess, sys
root, shards = sys.argv[1], int(sys.argv[2])
safe_fams = subprocess.check_output([f"{root}/bin/fm-test-run.sh", "--list-concurrent-safe-families"], text=True).splitlines()
by_fam = {}
for fam in safe_fams:
    if not fam.strip():
        continue
    scripts = subprocess.check_output([f"{root}/bin/fm-test-run.sh", "--family", fam, "--list"], text=True).splitlines()
    for s in scripts:
        if s.strip():
            by_fam[s.strip()] = fam.strip()

seen = set()
for k in range(1, shards + 1):
    scripts = [s.strip() for s in subprocess.check_output(
        [f"{root}/bin/fm-test-run.sh", "--lane", f"portable-family-parallel-{k}of{shards}", "--list"], text=True
    ).splitlines() if s.strip()]
    if not scripts:
        raise SystemExit(f"shard {k}of{shards} is empty")
    fams = {by_fam[s] for s in scripts}
    if len(fams) != 1:
        raise SystemExit(f"shard {k}of{shards} mixed multiple families: {sorted(fams)}")
    overlap = seen.intersection(scripts)
    if overlap:
        raise SystemExit(f"shard {k}of{shards} duplicated scripts: {sorted(overlap)}")
    seen.update(scripts)
PY
  pass "every portable-family-parallel shard is single-family pure with zero cross-family barriers"
}

test_lint_changed_base_overrides_ci_full_inventory() {
  local tmp repo out rc required_sc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint-changed-base.XXXXXX") || fail "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  repo="$tmp/repo"
  mkdir -p "$repo/bin/backends" "$repo/tests" "$tmp/fakebin"
  cp "$ROOT/bin/fm-lint.sh" "$ROOT/bin/fm-lint-cache.pl" "$ROOT/bin/fm-duration.py" "$repo/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-lint-workflows.sh"
  chmod +x "$repo/bin/fm-lint.sh" "$repo/bin/fm-lint-workflows.sh"
  required_sc=$("$repo/bin/fm-lint.sh" --required-version)
  cat > "$tmp/fakebin/shellcheck" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf 'ShellCheck - shell script analysis tool\nversion: %s\n' '$required_sc'
  exit 0
fi
exit 0
SH
  chmod +x "$tmp/fakebin/shellcheck"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/a.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/b.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/backends/stub.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/tests/t.test.sh"
  git -C "$repo" init -q
  git -C "$repo" config user.name fixture
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" add .
  git -C "$repo" commit -qm base
  git -C "$repo" checkout -qb feat
  printf '# changed\n' >> "$repo/bin/a.sh"
  git -C "$repo" add bin/a.sh
  git -C "$repo" commit -qm change

  # Bare CI=true still selects the complete canonical inventory.
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --list-files) || fail "CI full list failed"
  assert_contains "$out" "bin/b.sh" "bare CI=true did not keep full canonical inventory"

  # Explicit --changed-base overrides CI=true to changed roots only.
  out=$(CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --list-files) \
    || fail "--changed-base list failed under CI=true"
  [ "$out" = "bin/a.sh" ] || fail "expected only bin/a.sh, got: $out"

  # Conflicting flags, leading-dash refs, and unresolvable refs fail closed with exit 2.
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base HEAD^1 --partition 1of3 --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "--changed-base + --partition should exit 2, got $rc"
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base --fork-point --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "leading-dash --changed-base should exit 2, got $rc"
  rc=0
  "$repo/bin/fm-lint.sh" --changed-base refs/heads/does-not-exist --list-files >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "unresolvable --changed-base should exit 2, got $rc"

  # Full execution with --changed-base passes --base to fm-duration.py check-literals
  # even when no origin/main or main branch exists.
  git -C "$repo" checkout -q -b trunk
  git -C "$repo" branch -D main master >/dev/null 2>&1 || true
  printf '# doc-only change\n' > "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm doc-only
  out=$(PATH="$tmp/fakebin:$PATH" CI=true GITHUB_ACTIONS=true "$repo/bin/fm-lint.sh" --changed-base HEAD^1 2>&1) \
    || fail "--changed-base zero-target run failed without main branch: $out"
  assert_contains "$out" "no changed lint targets" "zero-target --changed-base run did not report empty targets"
  pass "bin/fm-lint.sh --changed-base scopes CI PR runs while preserving default CI full inventory"
}

test_linux_runner_variables_and_fork_fallback() {
  ruby -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "ci.yml runs-on runner routing contract"
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
pr_fast_linux = %w[lint-pr]
full_linux = %w[
  lint tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-parallel-3
  tests-portable-family-parallel tests-portable-serial tests-herdr
]
pinned_ubuntu = %w[pr-plan test-coverage invariants cpu-pass-concurrency tests-timing-aggregate cancel-on-failure ci-gate]
expected_all = (pr_fast_linux + full_linux + pinned_ubuntu + ["macos-stock-bash"]).sort
raise "unaccounted jobs in runs-on check: #{(jobs.keys.sort - expected_all).inspect}" unless jobs.keys.sort == expected_all

eval_runs_on = lambda do |raw, ctx|
  s = raw.to_s.strip
  return s unless s.start_with?("${{") && s.end_with?("}}")
  expr = s[3..-3].strip
  token_val = lambda do |tok|
    tok = tok.strip
    return tok[1..-2] if (tok.start_with?("'") && tok.end_with?("'")) || (tok.start_with?('"') && tok.end_with?('"'))
    raise "unexpected runs-on context ref: #{tok}" unless ctx.key?(tok)
    ctx[tok]
  end
  truthy = lambda { |v| !(v.nil? || v == false || v == "") }
  eval_cmp = lambda do |part|
    part = part.strip
    if part.include?("!=")
      l, r = part.split("!=", 2)
      token_val.call(l).to_s != token_val.call(r).to_s
    elsif part.include?("==")
      l, r = part.split("==", 2)
      !token_val.call(l).nil? && token_val.call(l).to_s == token_val.call(r).to_s
    else
      token_val.call(part)
    end
  end
  while expr.match?(/\([^()]+\)/)
    expr = expr.sub(/\(([^()]+)\)/) do
      inner = Regexp.last_match(1)
      res = inner.split("||").reduce(false) do |acc, branch|
        truthy.call(acc) ? acc : eval_cmp.call(branch)
      end
      key = "__grp_#{ctx.length}"
      ctx[key] = res
      key
    end
  end
  result = nil
  expr.split("||").each do |and_chain|
    val = nil
    and_chain.split("&&").each_with_index do |atom, idx|
      cur = eval_cmp.call(atom)
      val = idx == 0 ? cur : (truthy.call(val) ? cur : val)
    end
    result = val
    break if truthy.call(val)
  end
  result.to_s
end

mk = lambda do |event, head_repo, pr_var, full_var|
  {
    "github.event_name" => event,
    "github.repository" => "MrGTV-love/firstmate",
    "github.event.pull_request.head.repo.full_name" => head_repo,
    "vars.FM_LINUX_PR_RUNNER" => pr_var,
    "vars.FM_LINUX_FULL_RUNNER" => full_var,
  }
end

scenarios = [
  ["both unset on PR", mk.call("pull_request", "MrGTV-love/firstmate", "", ""), "ubuntu-latest", "ubuntu-latest"],
  ["PR runner set only (default household split)", mk.call("pull_request", "MrGTV-love/firstmate", "fm-linux", ""), "fm-linux", "ubuntu-latest"],
  ["PR runner set on push", mk.call("push", nil, "fm-linux", ""), "ubuntu-latest", "ubuntu-latest"],
  ["Full runner set on push", mk.call("push", nil, "fm-linux", "fm-full"), "ubuntu-latest", "fm-full"],
  ["Full runner set on workflow_dispatch", mk.call("workflow_dispatch", nil, "", "fm-full"), "ubuntu-latest", "fm-full"],
  ["Both set on same-repo PR", mk.call("pull_request", "MrGTV-love/firstmate", "fm-linux", "fm-full"), "fm-linux", "fm-full"],
  ["Both set on fork PR", mk.call("pull_request", "outsider/firstmate", "fm-linux", "fm-full"), "ubuntu-latest", "ubuntu-latest"],
  ["Both set on deleted-fork PR", mk.call("pull_request", nil, "fm-linux", "fm-full"), "ubuntu-latest", "ubuntu-latest"],
]

scenarios.each do |name, base_ctx, want_pr_fast, want_full|
  jobs.each do |job_name, job|
    actual = eval_runs_on.call(job.fetch("runs-on"), base_ctx.dup)
    want =
      if job_name == "macos-stock-bash"
        "macos-latest"
      elsif pinned_ubuntu.include?(job_name)
        "ubuntu-latest"
      elsif pr_fast_linux.include?(job_name)
        want_pr_fast
      else
        want_full
      end
    raise "#{name}: #{job_name} resolved runs-on=#{actual.inspect}, expected #{want.inspect}" unless actual == want
  end
end
RUBY
  pass "fast PR and full-matrix Linux CI lanes honor FM_LINUX_PR_RUNNER and FM_LINUX_FULL_RUNNER while fork PRs, gates, and cpu-pass stay on ubuntu-latest"
}

test_pull_request_uploads_actual_tested_tree
test_ci_matrices_match_executable_partitions
test_pr_scope_job_predicates_and_ci_gate
test_pr_run_cancels_on_first_required_failure
test_pr_plan_scope_on_fixture_merges
test_only_file_filters_lanes_to_the_listed_tests
test_lane_jobs_filter_to_the_selection_on_a_narrow_plan
test_family_parallel_shards_are_family_pure
test_lint_changed_base_overrides_ci_full_inventory
test_pr_pushes_supersede_within_one_pr
test_separate_prs_do_not_cancel_each_other
test_main_pushes_coalesce_without_cancelling
test_every_job_has_a_finite_timeout
test_every_job_belongs_to_exactly_one_timeout_tier
test_fast_tier_shares_one_short_tripwire
test_normal_tier_shares_one_budget
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop
test_parallel_lanes_pass_the_modeled_job_count
test_linux_runner_variables_and_fork_fallback
