# Executes the run: blocks of .github/workflows/refresh-test-hints.yml, as parsed, in a disposable checkout.
require "yaml"
repo, rt = ARGV
wf = YAML.load_file(File.join(repo, ".github/workflows/refresh-test-hints.yml"))
puts "permissions: #{wf['permissions']}"
failed = false
wf["jobs"]["refresh-hints"]["steps"].each do |s|
  next unless s["run"]
  script = s["run"].gsub("${{ github.repository }}", "MrGTV-love/firstmate")
  puts "=== step: #{s['name']}"
  $stdout.flush
  ok = system({"RUNNER_TEMP" => rt, "HINT_RUNS" => "3"}, "bash", "-eo", "pipefail", "-c", script, chdir: repo)
  puts "=== step exit: #{$?.exitstatus}"
  failed ||= !ok
end
puts "artifact dir: #{Dir.children(File.join(rt, 'fm-hints')).sort}"
exit(failed ? 1 : 0)
