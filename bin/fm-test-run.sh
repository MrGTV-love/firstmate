#!/usr/bin/env bash
# fm-test-run.sh - single owner of Firstmate's behavior-test runner, lane
# composition for portable CI shards, local --jobs for proven-concurrent work,
# timing markers, and the complete-regression coverage guard.
#
# Selection modes (exactly one of: --all, --family, --changed, --lane,
# --proven-isolated, or script paths):
#   fm-test-run.sh --all
#   fm-test-run.sh --family <name>
#   fm-test-run.sh --changed [--base <git-ref>]
#   fm-test-run.sh --lane portable-parallel-1|portable-parallel-2|portable-serial
#   fm-test-run.sh --lane portable-serial-<k>of<n>   (one CI serial shard)
#   fm-test-run.sh --lane portable-family-parallel[-<k>of<n>]   (concurrent-safe families)
#   fm-test-run.sh --lane real-herdr-gated[-<k>of<n>]   (real-Herdr family)
#   fm-test-run.sh --proven-isolated
#   fm-test-run.sh tests/<name>.test.sh [more scripts...]
#
# Inspection (no execution):
#   fm-test-run.sh --list --all
#   fm-test-run.sh --list --family <name>
#   fm-test-run.sh --list --lane portable-parallel-1
#   fm-test-run.sh --list-scheduled --family <name>
#   fm-test-run.sh --list-scheduled --lane portable-parallel-1
#   fm-test-run.sh --modeled-lane-ms --changed --base <git-ref>
#   fm-test-run.sh --list-families
#   fm-test-run.sh --list-concurrent-safe-families
#   fm-test-run.sh --concurrent-safe-family-jobs-max <name>
#   fm-test-run.sh --list-lanes
#   fm-test-run.sh --check-coverage
#
# Aggregation (no suite execution):
#   fm-test-run.sh --aggregate-json <out.json> <lane.json> [more lane.json...]
#
# Leftovers: after each script finishes, the runner invokes the reaper beside it
# in its own checkout, including when running from a scratch copy. The
# bin/fm-test-reap-orphans.sh header owns ended lab/test ownership proof.
# A script killed before cleanup completes can leave stubs behind; the sweep
# logs its reaper output and never changes the script's result.
#
# Options:
#   --json <path>   write a deterministic timing artifact after the run. Each
#                   script record carries its family, expected gate-skip class,
#                   exit, duration, CPU (cpu_ms, null when unmeasured), whether
#                   it gate-skipped, and the reason it gave (empty when it ran),
#                   so a lane can say which harness or tool this host could not
#                   exercise. docs/fm-test-portable-shards.md "Timing artifacts"
#                   owns what cpu_ms does and does not show.
#   --list          print selected script paths (one per line) and exit 0
#   --list-scheduled
#                   print selected paths longest-hint-first and exit 0.
#                   A concurrent run starts its scripts in this order.
#                   --lane portable-parallel-1 or portable-parallel-2 uses
#                   parallel hints, and --lane portable-family-parallel* uses
#                   family-parallel three-abreast hints, each falling back to
#                   serial weights if missing. Every other selection uses serial
#                   weights alone.
#                   Equal weights are ordered by path under LC_ALL=C.
#   --no-inherited  select no inherited-only script (add_inherited_script), so
#                   --family and --changed do not add the real-Treehouse holder
#                   of moved cases; bin/fm-test-isolation-proof.sh uses it to
#                   keep a family pool inside that family
#   --modeled-lane-ms
#                   print the modeled wall clock (ms) of running the selection
#                   with automatic concurrency, and exit 0: the proven-isolated
#                   phase and each concurrent-safe family phase are packed
#                   longest-first into portable_parallel_effective_jobs bins,
#                   and the scripts that cannot run concurrently add their
#                   serial weights one at a time. Isolated scripts weigh their
#                   parallel hint, family scripts their family-parallel hint,
#                   and every script falls back to its serial hint, then the
#                   serial default weight. The PR gate planner in
#                   .github/workflows/ci.yml escalates to the full suite past
#                   its budget.
#   --base <ref>    with --changed, compare against this ref (default: origin/main)
#   --exclude-family <name>
#                   drop scripts whose primary family matches <name> after selection
#                   (repeatable; portable CI lanes exclude real-herdr-gated so the
#                   dedicated required Herdr lane owns that coverage)
#   --fail-on-gate-skip <token>
#                   repeatable; after each script, fail the run if any output line
#                   contains "skip: <token>" (e.g. --fail-on-gate-skip 'herdr not found').
#                   The required Herdr CI lane uses this so a missing pin cannot
#                   silently pass as a gate skip.
#   --jobs N        run the selected scripts with up to N concurrent workers.
#                   Plain --changed and a plain list of script paths use
#                   min(4, cpus) workers when multiple selected scripts are
#                   admissible; --lane, --family, and --all stay serial unless
#                   asked for concurrency explicitly.
#                   N>1 is allowed only when every selected script is proven
#                   safe to run concurrently: individually in the proven-isolated
#                   set (bin/fm-test-isolation-proof.sh --list), or in a family
#                   carrying a recorded concurrent proof
#                   (list_concurrent_safe_families below). A script that
#                   entered only as the holder of moved real-Treehouse cases
#                   (add_inherited_script) is not refused; it
#                   runs in the serial phase. Overall cap is 8;
#                   family proofs may impose a lower cap. Individually proven
#                   scripts share one phase; scripts admitted only by a family
#                   proof run in a separate phase for each family. Concurrent
#                   phases start scripts longest-hint-first in the --list-scheduled
#                   order. Unproven stateful scripts run serially after all
#                   concurrent phases. Default is 1 (serial) except for plain
#                   --changed and a plain list of script paths, which use the
#                   bounded automatic scheduler.
#   --per-script-timeout-secs N
#                   terminate a script that runs longer than N seconds, raised
#                   to its measured test.<script> p99 x 3 from bin/fm-duration.py
#                   when that is larger, and record it as exit 124 (0
#                   disables, the default). Plain --changed instead applies a
#                   progress guard with no fixed duration: a script stops only
#                   after 15 minutes with no output and no process-tree CPU
#                   progress, or at 6 hours, so a healthy but slow suite keeps
#                   running and only a wedged one fails. A native Windows bash
#                   has no POSIX progress runner and runs it unguarded.
#                   --max-wall-ms is checked after the run and so cannot catch
#                   a hang on its own.
#                   HUP, INT and TERM remove this runner's scratch directory
#                   before it exits; configured per-script bounds remain authoritative.
#   --max-wall-ms N fail the run when its measured invocation wall clock exceeds
#                   N milliseconds, including an empty selection. It is
#                   evaluated after selection and suite execution and cannot
#                   interrupt a running script; per-script hangs are
#                   bounded by --per-script-timeout-secs, or by the progress
#                   guard on plain --changed. Pathological output
#                   sinks that block finalization are explicitly out of scope.
#   -h, --help      print this header
#
# Per-script machine-parseable markers (stdout):
#   FM_TEST_BEGIN <iso8601> <script> family=<family> expected_gate_skip=<class>
#   FM_TEST_END <iso8601> <script> exit=<code> duration_ms=<n> gate_skip=<true|false>
#
# After all scripts (stdout):
#   FM_TEST_SUMMARY total=<n> failed=<n> skipped_gate=<n> duration_ms=<n>
#   FM_TEST_SUMMARY_FAMILY family=<name> count=<n> duration_ms=<n> failed=<n>
#   FM_TEST_SLOWEST rank=<k> script=<path> duration_ms=<n>
#   FM_TEST_BUDGET max_wall_ms=<n> duration_ms=<n>   (only with --max-wall-ms)
#
# Placement refusal:
#   A task worker is assigned an isolated worktree, and that placement is
#   checked only when its task starts. When FM_TASK_ID marks such a worker and
#   this runner resolves to the repository's PRIMARY checkout, every executing
#   mode refuses before selecting a suite: the suite creates and switches
#   branches, and the primary is the checkout every linked worktree resolves
#   against. Inspection modes execute nothing and stay available, and a run with
#   no FM_TASK_ID set is unchanged.
#
# Exit status is non-zero if any selected script exits non-zero, a configured
# --fail-on-gate-skip token appears, the measured duration exceeds
# --max-wall-ms, timing-artifact finalization fails, or a concurrent worker
# violates its isolation check. Other gate skips (first meaningful line
# matching ^skip:) remain successful and are counted as skipped_gate; each one
# is logged with its reason and recorded in the timing artifact.
#
# expected_gate_skip classes name why a family is allowed to skip: herdr (the
# pinned real-Herdr lane), optional-binary (a backend or tool whose binary is optional, such as the real treehouse),
# live-capability (a live-harness guard governed by fm_live_gate, which records
# unavailable tools and explicit policy skips; see tests/lib.sh), or none.
#
# Every selected script runs isolated from the host's global and system Git
# configuration, including one that sources no test helper of its own;
# tests/git-config-helpers.sh owns that contract and its limits.
#
# An unnested runner takes one pass per executed script from the host-wide pool
# (bin/fm-cpu-pass.sh; docs/cpu-pass-pool.md owns the protocol), outside its
# per-script bound, so participating test bursts across worktrees take turns.
# An unnested --check-coverage takes one pass for its whole scan.
# A runner already inside a pass (FM_CPU_PASS_HELD set) takes no additional pass
# and runs at most that many concurrent scripts, reporting a reduced --jobs on stderr.
# When the holder's reservation has tokens (FM_CPU_PASS_TOKENS, bin/fm-cpu-pass.py), each
# script leases its share of them (the count divided by --jobs, rounded down; the whole
# count for a script it runs alone) in the same acquisition as its slot (gate --passes N),
# waiting holding neither while sibling runners hold them, so runners that are siblings of
# this one draw on the same reservation and workers alive together never exceed the passes
# held. The script's own tree then has exactly the leased count. A holder that only exports the marker has no tokens: each script
# runs with its share of the count as its marker instead and the marker is trusted.
# The marker must be a nonnegative decimal integer (001 means 1) or every execution mode,
# --check-coverage included, exits 125; 0 denotes degraded work with no CPU-pass
# concurrency limit and is passed on unchanged.
# Without python3 or the pool tool beside it, scripts run without a CPU pass.
#
# Each executed script also takes one slot of its test.<script> key from the
# host-wide per-key gate (python3 bin/fm-duration.py gate), outside the per-script
# bound, so the same heavy suite started in several worktrees runs at most
# FM_TEST_KEY_SLOTS (default 2) copies at a time. An unnested runner has the gate take
# its CPU pass in the same acquisition (gate --cpu-pass), so a waiter holds neither and
# no slot holder waits for a pass. A waiter prints which key it waits on and who holds
# the slots on the CPU-pass log descriptor and waits until a holder ends, never admitted
# by elapsed time; a nested run of a key already held by its own ancestry
# (FM_TEST_SLOT_HELD) takes none, every other key counts all of its holders at any depth,
# FM_CPU_PASS_HELD never skips a slot, and only a wait cycle proven from the gates' own registrations admits a waiter
# early (bin/fm-duration.py's header owns the rule). The time a script queued for its
# slot is left out of its recorded duration and its FM_TEST_END duration_ms; the time it
# queued for a pass or a token lease stays in its FM_TEST_END duration_ms (as it did before
# the gate took the pass) but is left out of its test.<script> sample, which measures the
# script's own execution and records no start load (the load was read before the queue);
# the run's own wall time (--max-wall-ms, FM_TEST_SUMMARY) counts both.
# bin/fm-duration.py's header owns the protocol.
# FM_TEST_KEY_SLOTS=0, no python3 or helper beside this script, or a native
# Windows bash (uname MINGW, MSYS or CYGWIN) runs scripts without a slot.
#
# When the sibling bin/fm-proc-budget.sh is present and executable, every
# executed script runs through it; its header owns the process-budget contract.
# The budget is taken when the script starts, after any pass wait. If the budget
# cannot be set, that script fails with wrapper exit 125 rather than running
# unbudgeted. Without the executable wrapper, scripts run without this budget.
# With a usable pool, --jobs above its size still starts that many workers,
# but only pool-size scripts run at once.
#
# Family labels, the changed-file map, and production portable-shard composition
# live in this script only (one owner). The proven-isolated candidate set remains
# owned by bin/fm-test-isolation-proof.sh; portable parallel shards are a
# duration-balanced partition of that exact set, packed from the measured hints
# in portable_parallel_weight_hints (see docs/fm-test-portable-shards.md).
# --check-coverage reports parallel_max_ms (the larger lane hint sum),
# parallel_imbalance_ms (the absolute difference between the sums), and
# parallel_unhinted (the number of members missing a parallel hint).
# These sums exclude unhinted members and are estimates, not measured job wall
# times. Missing parallel hints are reported without failing this guard.
# It also reports parallel_jobs (PORTABLE_PARALLEL_JOBS, the count CI passes as
# --jobs), parallel_effective_jobs (the bins the model packs: the smaller of
# parallel_jobs and PORTABLE_PARALLEL_EFFECTIVE_JOBS), parallel_makespan_ms (the
# larger lane's longest-first makespan over the parallel hints packed into that
# many bins) and parallel_budget_ms (PORTABLE_PARALLEL_MAX_MSPAN_MS), refusing a
# lane whose modeled makespan is above that budget. These are modeled, not
# observed.
#
# portable-serial stays strictly serial. Its CI shards (portable-serial-<k>of<n>)
# split it across separate runners, so two of its stateful scripts still never
# share a machine. This script owns <n>: a lane whose <n> disagrees with the
# configured shard count is refused, so a CI matrix cannot silently drop a shard.
# --check-coverage also reports serial_max_ms (largest packed hint sum, including
# default weights), serial_budget_ms (the 20-minute packing target) and
# serial_indivisible_ms (the largest single serial script's hint). It refuses a
# shard whose own packed sum is above that target and above that shard's own
# largest script, so only a shard holding one script alone may exceed it.
# None of these figures is an execution timeout or proof of observed headroom:
# refresh growing files from CI measurements.
# portable-family-parallel holds the remaining members of
# list_concurrent_safe_families; its CI shards (portable-family-parallel-<k>of<n>)
# run at PORTABLE_FAMILY_PARALLEL_JOBS, each family in its own concurrent phase.
# real-herdr-gated-<k>of<n> splits the real-Herdr family across serial runners.
# This script owns both <n> values the same way, and --check-coverage reports
# family_parallel, family_parallel_shards, family_parallel_jobs, herdr, and
# herdr_shards (member and shard counts).
# --changed is conservative: it over-selects related families rather than
# under-selecting, and never expands to the complete suite unless --all. One
# place it is deliberately narrow is a bin/ path with no curated family: a test
# that names it is selected as that SCRIPT, because the reference is per-script
# evidence. Consumer bin/ scripts still resolve through the curated map, so
# recorded family-level coupling still expands to the whole family.
# The vendored-skill arm for .agents/skills/hyper-jev/ is another exception: it
# selects no suite except for SKILL.md, which retains its earlier family-selection
# rule, and the starter's src/core/ client, which bin/fm-skill-pick.mjs imports.
# tests/lib.sh, tests/fixtures.sh, tests/*-helpers.sh and tests/*-fixture.sh are
# shared files that map to the suites naming them; a fixture under
# tests/fixtures/<dir>/ is mapped by that directory instead. The flat omp ANSI
# captures select their exact composer consumer. Curated family arms above
# those also name individual tests/ files explicitly.
# Deleted test assets still select remaining suites that reference them; an
# unreferenced retired asset selects nothing. Vendored bin/ten-levels/ files
# select the jev-guard behavior suite, and outside the core client and Level 5
# routers also the offline audit suite and every retirement test in
# docs/guards/retired.json that names bin/ten-levels/; the steering-inbox owner
# and the pure-contract arm holding bin/fm-operational-input.sh likewise add the
# retirement tests that name the changed path. The core client and Level 5 routers
# select the typed dispatch resolver suite, their only dispatch consumer.
set -eu

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

RUN_STARTED_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_STARTED_MS=$(now_ms)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
RUN_STARTED_LOAD=
if [ -r "$ROOT/bin/fm-duration-lib.sh" ]; then
  # shellcheck source=bin/fm-duration-lib.sh
  . "$ROOT/bin/fm-duration-lib.sh"
  RUN_STARTED_LOAD=$(fm_duration_load)
fi

ORIGINAL_ARGS=("$@")
MODE=
LIST_ONLY=0
LIST_SCHEDULED=0
NO_INHERITED=0
PRINT_MODELED_LANE=0
LIST_FAMILIES=0
LIST_CONCURRENT_SAFE_FAMILIES=0
LIST_LANES=0
CHECK_COVERAGE=0
AGGREGATE_OUT=
FAMILY=
LANE=
BASE_REF=origin/main
JSON_PATH=
SCRIPTS=()
INHERITED_SCRIPTS=()
EXCLUDE_FAMILIES=()
FAIL_ON_GATE_SKIP=()
JOBS=1
JOBS_EXPLICIT=0
JOBS_MAX=8
MAX_WALL_MS=
PER_SCRIPT_TIMEOUT_SECS=0
# Plain --changed applies a progress guard instead of a fixed per-script
# duration. bin/fm-duration.py run owns the stop rule, so a slow but working
# suite keeps its time while a genuinely wedged one still fails locally with
# its output.
PROGRESS_GUARD=0

# How many separate-runner shards the true-serial portable remainder splits into.
# One owner: CI lane names carry this count and are refused when they disagree.
PORTABLE_SERIAL_SHARDS=14

# How many separate-runner shards the concurrent-safe family remainder splits
# into, and the --jobs concurrency CI passes on each shard. Every member belongs
# to list_concurrent_safe_families, and the runner isolates distinct families
# into separate concurrent phases automatically.
PORTABLE_FAMILY_PARALLEL_SHARDS=8
PORTABLE_FAMILY_PARALLEL_JOBS=3

# How many separate-runner shards the real-Herdr family splits into.
REAL_HERDR_SHARDS=3

# How many scripts each portable-parallel job is modeled to run at once. The
# lane membership is exactly the proven-isolated set, whose recorded four-way
# proof ran on a macOS host where tests/fm-pi-primary-types.test.sh gate-skipped
# and tests/fm-pr-merge.test.sh failed (docs/fm-test-isolation-proof.md). Three
# leaves a core for the runner itself on the four-vCPU CI image. CI passes this
# count as an explicit --jobs, which the proven-isolation admission accepts or
# refuses like any other count; tests/fm-ci-workflow.test.sh holds the workflow
# to this value, and the coverage guard packs min(this, the effective count
# below) bins.
PORTABLE_PARALLEL_JOBS=3

# How many of those scripts the makespan model packs at once. It now equals the
# job count because the parallel hints hold each script's measured wall under
# the real three-abreast schedule, so the model must not apply a second
# contention factor. Before 2026-10-24 the hints were serial-era samples and
# this value was two, standing in for a four-vCPU runner that saturates: the
# lane that summed 33.5 minutes serially ran 20 minutes three abreast and its
# per-script wall times rose to a 57.9 minute sum. Run 40121241146 measured the
# same effect on today's mix - lane 1's three-abreast work summed 1.85 times
# its serial-era hints (3453612 ms against 1864205 ms; per script 1.28 to
# 2.30) - and the two-bin model under-predicted that lane's 1231 s wall by 24
# percent. Packing the measured wall into the real
# slot count models the memberships that ran at 1209767 ms and 779131 ms, each
# about 1.7 percent under its 1231 s and 793 s wall.
# measured: value=3 date=2026-10-24 host=github-ubuntu-26.04 margin=1.02 (run 40121241146: lanes ran 1231 s and 793 s at three jobs; the model predicts 1209767 ms and 779131 ms for those memberships from their measured per-script wall)
PORTABLE_PARALLEL_EFFECTIVE_JOBS=3

# Modeled makespan budget for one portable-parallel job. The guard compares this
# with the modeled makespan, not with wall time. The hints are each script's
# measured three-abreast wall, so the model tracks a real lane within a few
# percent when the hints match the run: replaying the three 2026-10-26 refresh
# runs' own per-script durations through the membership that ran reads 0.997 to
# 1.030 times each recorded lane wall (run 40308410676: 1175963 ms and 834790 ms
# modeled against 1141598 ms and 836218 ms recorded). A later run of the same
# inventory can still swing one script by a third and a whole lane by more, so
# this bounds balanced packing rather than every future wall; run 40341624397
# measured that spread and docs/fm-test-portable-shards.md records it. So
# 1200000 ms bounds a real lane near 20 minutes, and a new member or a slow
# path fails the coverage guard instead of quietly stretching the workflow.
# The 2026-10-26 refresh measured every parallel hint, including the five the
# fm-lint split had apportioned. Lane 1 is
# fm-test-run, fm-lint, fm-captain-hold-lifecycle, fm-pr-merge, fm-captain-hold-archive,
# fm-backend-herdr, fm-arm-pretool-check, fm-brief, fm-grok-harness,
# fm-send-strict, fm-pi-primary-types, and fm-supervision-instructions;
# fm-pi-primary-types stays in lane 1 because that is the job that installs the
# Pi package and the TypeScript compiler it typechecks with. Lane 2 holds the
# other nineteen. Their three-bin packings model at 1030514 ms and 1023089 ms, so
# the reported parallel_makespan_ms is 1030514 ms, and replaying each run's own
# durations through that membership puts a real lane between 958965 ms and
# 1027567 ms. Like the serial target this is packing arithmetic, not an
# execution timeout.
# measured: value=1200000 date=2026-10-26 host=github-ubuntu-26.04 margin=1.16 (run 40308410676 recorded lane walls of 1141598 ms and 836218 ms; the refreshed three-run model reads 1030749 ms, and that run's own durations replayed through the new membership read 991414 ms)
PORTABLE_PARALLEL_MAX_MSPAN_MS=1200000

# Conservative balance hint for a portable-serial script with no measurement.
# Rounded above the current CI mean, including the capability-skipped scripts.
PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=45000

# Packing target, not an execution timeout: it stays far inside the 60-minute
# normal CI tier so setup and runtime variance on a loaded runner never reach
# the job cap. --check-coverage refuses a modeled serial shard above this
# target when that shard's own sum is also above its own largest script, so the
# excess is packing. A shard holding one indivisible suite alone may exceed it;
# another shard never borrows that suite's size. The guard reports the largest
# single script as serial_indivisible_ms. The former indivisible members,
# tests/fm-watch-triage-waits.test.sh and tests/fm-control-relaunch.test.sh, are
# now split into separately packed groups (docs/fm-test-portable-shards.md,
# "Split watch-triage-waits and control-relaunch").
# The shard count is the fewest that pass and leave lane slack of at least one
# target. The 2026-10-29 hint refresh set twenty-five shards (and #480 briefly
# expanded the unsplit serial lane to twenty-seven); moving the concurrent-safe
# families to the portable family-parallel lane left 216 serial members whose
# hints and defaults sum to 11582904 ms, and twelve shards pack at
# serial_max_ms 965405 ms (docs/fm-test-portable-shards.md, "Portable serial CI
# shards").
PORTABLE_SERIAL_MAX_WEIGHT_MS=1200000

# Largest share of the serial lane allowed to run on the default weight above.
# Hints are what keep the shards balanced, so once too much of the lane is
# unmeasured the balance is guesswork and one shard can reach its CI job cap
# while another sits idle. The coverage guard refuses past this share, which
# leaves room for newly added tests while making a stale hint table fail loudly
# instead of silently. docs/fm-test-portable-shards.md owns the refresh.
PORTABLE_SERIAL_MAX_UNHINTED_PERCENT=15

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-run: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-run: %s\n' "$*" >&2
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Enforce the placement refusal described in this script's header.
#
# The primary checkout is the working tree whose own git dir IS the repository's
# common git dir; every linked worktree has a git dir under it instead. That is
# the same predicate bin/fm-spawn.sh uses to keep a launch out of the primary,
# and unlike comparing top-level paths it still holds when the primary is
# reached through a different path. When git resolves neither directory - a
# non-repository fixture, a detached copy - nothing proves this is the primary,
# so the run proceeds.
refuse_primary_checkout_for_task() {
  local task_id git_dir common_dir top
  task_id=${FM_TASK_ID:-}
  [ -n "$task_id" ] || return 0
  git_dir=$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null) \
    && git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P) || git_dir=
  common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || common_dir=
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 0
  [ "$git_dir" = "$common_dir" ] || return 0
  top=$(cd "$ROOT" && pwd -P)
  die "refusing to run in the repository primary checkout $top while FM_TASK_ID=$task_id is set; run from the assigned task worktree instead"
}

cpu_count() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$n" in
    ''|*[!0-9]*) n=1 ;;
  esac
  [ "$n" -ge 1 ] || n=1
  printf '%s\n' "$n"
}

# Primary family for one tests/*.test.sh basename. Unmapped scripts are
# unclassified so new tests are still runnable and visible in summaries.
#
# `standalone` is the residual family: scripts that belong to no subsystem
# family above but each own their own surface. Its membership is enumerated
# rather than inherited from the `*)` catch-all precisely because the catch-all
# also swallows every test nobody has classified yet. Keeping the two separate
# is what lets `standalone` carry a concurrent proof while a brand-new test
# lands in `unclassified` and stays serial until someone proves it.
family_for_basename() {
  case "$1" in
    fm-arm-pretool-check.test.sh|fm-ask-user-authority.test.sh|\
    fm-bearings-board.test.sh|\
    fm-brief.test.sh|fm-dod-lib.test.sh|fm-dod-contract.test.sh|fm-vendor-auth-probe.test.sh|\
    fm-calm-pi-extension.test.sh|\
    fm-classify-decision-key.test.sh|\
    fm-composer-ghost.test.sh|fm-composer-lib.test.sh|\
    fm-crew-state.test.sh|fm-captain-hold-archive.test.sh|fm-captain-hold-cleanup.test.sh|\
    fm-captain-hold-keyed-answers.test.sh|fm-captain-hold-lifecycle.test.sh|\
    fm-captain-hold-reconcile.test.sh|fm-captain-hold-sweep.test.sh|\
    fm-documentation-audiences.test.sh|fm-ensure-agents-md.test.sh|fm-forge-detect.test.sh|fm-grok-harness.test.sh|\
    fm-fork-free-helpers.test.sh|fm-friction-ledger.test.sh|\
    fm-harness-precedence.test.sh|\
    fm-kimi-harness.test.sh|fm-devin-harness.test.sh|fm-muse-harness.test.sh|fm-rovo-harness.test.sh|fm-agy-harness.test.sh|\
    fm-omp-harness.test.sh|fm-omp-harness-extensions.test.sh|fm-omp-harness-watch.test.sh|\
    fm-herdr-lab.test.sh|fm-lint.test.sh|fm-lint-policy.test.sh|fm-lint-slots.test.sh|fm-lint-report.test.sh|\
    fm-lint-workflows.test.sh|fm-test-size-guard.test.sh|\
    fm-operational-input.test.sh|fm-pi-primary-types.test.sh|\
    fm-calm-claude-mod.test.sh|\
    fm-harness-adapter-references.test.sh|fm-project-mode.test.sh|\
    fm-send-popup-settle.test.sh|fm-send-settle.test.sh|\
    fm-dispatch-capacity.test.sh|\
    fm-supervision-instructions.test.sh|fm-task-delivery.test.sh|fm-task-delivery-dod.test.sh|\
    fm-timeout-lib.test.sh|fm-duration.test.sh|fm-test-wait-until.test.sh|\
    fm-tmux-submit-busy.test.sh|fm-trace-context-lib.test.sh|\
    fm-transition-lib.test.sh|\
    fm-test-run.test.sh|fm-test-run-moved-treehouse.test.sh|fm-test-isolation-proof.test.sh)
      printf '%s\n' pure-contract-unit
      ;;
    fm-daemon.test.sh|fm-guard-stale-banner.test.sh|fm-pi-watch-extension.test.sh|\
    fm-session-lock-ancestry.test.sh|fm-cursor-primary.test.sh|\
    fm-parent-channel-scan-exclusion.test.sh|\
    fm-supervision-events.test.sh|fm-turnend-guard.test.sh|fm-wake-daemon-lifecycle-e2e.test.sh|\
    fm-wake-drain-unread-status.test.sh|\
    fm-tool-update-check.test.sh|\
    fm-mail.test.sh|fm-mail-check.test.sh|\
    fm-turnend-foreign-owner-arm-fix.test.sh|\
    fm-wake-queue.test.sh|fm-watch-arm.test.sh|fm-watch-checkpoint.test.sh|fm-watch-recovery-loop.test.sh|\
    fm-watch-triage.test.sh|fm-watch-triage-waits.test.sh|\
    fm-watch-triage-waits-declared.test.sh|fm-watch-triage-waits-wedge.test.sh|fm-watch-triage-waits-pauses.test.sh|\
    fm-watch-triage-waits-away.test.sh|\
    fm-watch-open-loops.test.sh|fm-watch-idle-reap.test.sh|fm-watch-typesafe-health.test.sh|fm-watch-github-accounting.test.sh|fm-task-inbox.test.sh|fm-task-inbox-dedup.test.sh|\
    fm-watcher-lock.test.sh|fm-inactive-reconcile.test.sh|fm-watchdog-check.test.sh|fm-landing-loop.test.sh|fm-landing-loop-train.test.sh|fm-work-progress.test.sh|\
    fm-status-runaway-guard.test.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    fm-afk-inject-herdr-e2e.test.sh|fm-afk-launch.test.sh|fm-backend-autodetect-smoke.test.sh|\
    fm-backend-herdr-eventwait-smoke.test.sh|fm-backend-herdr-presentation-e2e.test.sh|\
    fm-backend-herdr-recovery-lock-e2e.test.sh|\
    fm-backend-herdr-launcher-workspace-e2e.test.sh|\
    fm-backend-herdr-prune-safety-e2e.test.sh|fm-backend-herdr-respawn-idem-e2e.test.sh|\
    fm-backend-herdr-focus-flash-e2e.test.sh|\
    fm-backend-herdr-stale-active-tab-e2e.test.sh|\
    fm-backend-herdr-agent-exit-shell-e2e.test.sh|\
    fm-herdr-attached-viewer-live-e2e.test.sh|fm-herdr-session-cleanup-e2e.test.sh|\
    fm-backend-herdr-smoke.test.sh|fm-backend-herdr-workspace-per-home-e2e.test.sh|\
    fm-spawn-acquisition-herdr-e2e.test.sh|fm-spawn-acquisition-herdr-on-e2e.test.sh|\
    fm-control-herdr-smoke.test.sh)
      printf '%s\n' real-herdr-gated
      ;;
    fm-backlog-handoff.test.sh|fm-on.test.sh|fm-remote-backlog-handoff.test.sh|\
    fm-remote-doctor.test.sh|fm-remote-herdr-guard.test.sh|fm-remote-job.test.sh|fm-remote-job-orphan-reap.test.sh|\
    fm-remote-transport-lanes.test.sh|\
    fm-remote-reply.test.sh|fm-remote-secondmate-lifecycle-e2e.test.sh|\
    fm-remote-secondmate-trace-context.test.sh|\
    fm-secondmate-harness.test.sh|fm-secondmate-lifecycle-e2e.test.sh|\
    fm-secondmate-liveness.test.sh|fm-secondmate-reconcile.test.sh|\
    fm-secondmate-restart.test.sh|fm-remote-secondmate-relaunch.test.sh|\
    fm-secondmate-safety.test.sh|fm-secondmate-sync.test.sh|\
    fm-startup-memory-budget.test.sh|fm-stow-cascade.test.sh|\
    fm-send-secondmate-marker.test.sh|fm-shared-captain-inheritance.test.sh)
      printf '%s\n' secondmate
      ;;
    fm-backlog-atomicity.test.sh|\
    fm-bootstrap.test.sh|fm-bootstrap-network-parallel.test.sh|fm-fleet-sync.test.sh|fm-gate-refuse.test.sh|fm-gotmp.test.sh|\
    fm-session-start.test.sh|fm-sessionstart-nudge.test.sh|fm-startup-network.test.sh|\
    fm-tangle-guard.test.sh|fm-update.test.sh)
      printf '%s\n' session-bootstrap
      ;;
    fm-afk-pi-herdr-return-e2e.test.sh|\
    fm-bearings-board-lavish-live-e2e.test.sh|\
    fm-claude-stop-autoarm-live-e2e.test.sh|\
    fm-cmux-claude-composer-live-e2e.test.sh|\
    fm-composer-matrix-live-e2e.test.sh|\
    fm-composer-codex-idle-live-e2e.test.sh|\
    fm-codex-continuity-live-e2e.test.sh|fm-codex-hook-layer-live-e2e.test.sh|\
    fm-grok-continuity-live-e2e.test.sh|\
    fm-cursor-primary-live-e2e.test.sh|\
    fm-dsh-live-e2e.test.sh|fm-dsh-primary-live-e2e.test.sh|\
    fm-grok-stop-live-e2e.test.sh|fm-harness-adapter-instructions-live-e2e.test.sh|\
    fm-harness-liveness-drift-live-e2e.test.sh|\
    fm-devin-signals-live-e2e.test.sh|fm-muse-signals-live-e2e.test.sh|fm-rovo-signals-live-e2e.test.sh|fm-agy-signals-live-e2e.test.sh|\
    fm-agy-composer-live-e2e.test.sh|\
    fm-launch-prompt-signals-live-e2e.test.sh|fm-claude-nested-home-live-e2e.test.sh|\
    fm-pi-seeded-home-trust-live-e2e.test.sh|\
    fm-herdr-version-floor-live-e2e.test.sh|\
    fm-herdr-pi-stale-registration-live-e2e.test.sh|\
    fm-worker-account-live-e2e.test.sh|fm-teamclaude-launch-live-e2e.test.sh|\
    fm-opencode-primary-live-e2e.test.sh|fm-pi-branch-live-e2e.test.sh|\
    fm-pi-branch-responsiveness-live-e2e.test.sh|\
    fm-pi-watch-loader-live.test.sh|\
    fm-pi-primary-live-e2e.test.sh|fm-pi-codex-native.test.sh|fm-omp-primary-live-e2e.test.sh|fm-omp-reboot-live-e2e.test.sh|\
    fm-omp-composer-box-live-e2e.test.sh|fm-omp-wake-restore-live-e2e.test.sh|fm-omp-fallback-chain-live-e2e.test.sh|\
    fm-omp-stale-wake-live-e2e.test.sh|\
    fm-jev-guard-omp-live-e2e.test.sh|fm-jev-guard-claude-live-e2e.test.sh|\
    fm-git-hook-carrier-live-e2e.test.sh|\
    fm-claude-titled-composer-live-e2e.test.sh|\
    fm-pr-state-live-e2e.test.sh|\
    fm-sessionstart-hook-live-e2e.test.sh|fm-sessionstart-instruction-refresh-live-e2e.test.sh|\
    fm-supervision-host-live-e2e.test.sh|fm-supervision-host-attended-live-e2e.test.sh|\
    fm-host-mirror-live-e2e.test.sh|\
    fm-quota-array-dispatch-live-e2e.test.sh|fm-model-index-live-e2e.test.sh|fm-send-secondmate-marker-herdr-e2e.test.sh|\
    fm-send-inbox-doorbell-live-e2e.test.sh|\
    fm-secondmate-busy-contract-live-e2e.test.sh|\
    fm-calm-claude-mod-plugin.test.sh|fm-calm-claude-mod-live-e2e.test.sh|\
    fm-calm-pi-queue-retention-live-e2e.test.sh|\
    fm-herdr-submit-confirm-live-e2e.test.sh|fm-remote-secondmate-stay-live-e2e.test.sh|\
    fm-task-docker-live-e2e.test.sh)
      printf '%s\n' live-harness-optin
      ;;
    fm-backend-herdr.test.sh|fm-backend-tmux-smoke.test.sh|fm-backend.test.sh|\
    fm-tmux-agent-liveness.test.sh|\
    fm-control.test.sh|fm-control-relaunch.test.sh|\
    fm-control-relaunch-recovery.test.sh|fm-control-relaunch-backends.test.sh|\
    fm-control-reassociate.test.sh|fm-control-rerecord-slot.test.sh|fm-control-rerecord-slot-hardening.test.sh|fm-control-rerecord-slot-controls.test.sh|\
    fm-launch-proof.test.sh|\
    fm-session-launch-policy.test.sh|\
    fm-herdr-session-cleanup.test.sh|fm-send-resolve-key.test.sh|fm-send-strict.test.sh|\
    fm-send-inbox.test.sh|fm-spawn-batch.test.sh|\
    fm-spawn-dispatch-profile.test.sh|fm-claude-trust.test.sh|\
    fm-worker-account.test.sh|fm-teamclaude-launch.test.sh|\
    fm-git-strip-ai-trailers.test.sh|fm-spawn-git-hook-carrier.test.sh|\
    fm-home-writes.test.sh|fm-trace-context-spawn.test.sh|fm-spawn-worktree-settle.test.sh|\
    fm-spawn-acquisition-cleanup.test.sh|\
    fm-spawn-retained-copy.test.sh|\
    fm-spawn-compact-adviser-disable.test.sh|\
    fm-spawn-compact-adviser-disable-remote.test.sh|\
    fm-spawn-herdr-launch-shell.test.sh|\
    fm-project-capacity.test.sh|\
    fm-disk-floor.test.sh|fm-disk-floor-relaunch.test.sh|\
    fm-teardown-endpoint-safety.test.sh)
      printf '%s\n' backend-dispatch
      ;;
    fm-check-unregister.test.sh|fm-guard-readiness.test.sh|fm-guard-readiness-merge.test.sh|fm-guard-readiness-review.test.sh|fm-pipeline-spend.test.sh|fm-pr-check-security.test.sh|fm-pr-ready-reconcile.test.sh|\
    fm-pr-merge.test.sh|fm-pr-merge-forges.test.sh|fm-pr-merge-checks.test.sh|\
    fm-pr-reviewers.test.sh|fm-pr-state.test.sh|\
    fm-review-diff.test.sh|fm-review-record.test.sh|fm-teardown.test.sh|fm-teardown-pipeline.test.sh|fm-teardown-locks.test.sh|\
    fm-teardown-bundle.test.sh|fm-teardown-bundle-sweep.test.sh|\
    fm-teardown-pool.test.sh|fm-teardown-pool-pending.test.sh|fm-teardown-pool-rerun.test.sh|fm-teardown-pool-nested.test.sh|\
    fm-teardown-cleanup.test.sh|fm-teardown-docker.test.sh|fm-teardown-retained.test.sh|\
    fm-teardown-closeout.test.sh|fm-teardown-kept-helper.test.sh|fm-teardown-kept-e2e.test.sh|\
    fm-teardown-copy-closeout.test.sh|fm-teardown-by-path.test.sh|fm-teardown-by-path-edge.test.sh|fm-teardown-by-path-audit.test.sh|\
    fm-teardown-real-treehouse.test.sh|fm-idle-session-reap.test.sh|fm-open-loops.test.sh|\
    fm-open-loops-silence.test.sh|fm-open-loops-inbox.test.sh|fm-open-loops-drain.test.sh|\
    fm-open-loops-batch.test.sh|fm-open-loops-delivery.test.sh|\
    fm-open-loops-episodes.test.sh|fm-open-loops-nm-activity.test.sh|fm-open-loops-steer-result.test.sh|fm-x-mode.test.sh)
      printf '%s\n' pr-forge
      ;;
    fm-afk-contract.test.sh|fm-afk-inject-e2e.test.sh|fm-afk-return.test.sh|\
    fm-supervision-host.test.sh|fm-supervision-host-hook.test.sh|fm-host-mirror.test.sh)
      printf '%s\n' afk
      ;;
    fm-bearings-board-render.test.sh|fm-bearings-snapshot.test.sh|fm-contributions.test.sh|\
    fm-fleet-snapshot-view.test.sh|fm-fleet-snapshot-tmp-leak.test.sh|fm-home-summary-refresh.test.sh|fm-gh-rest.test.sh)
      printf '%s\n' snapshot-bearings
      ;;
    fm-backend-cmux.test.sh|fm-backend-cmux-smoke.test.sh)
      printf '%s\n' cmux
      ;;
    fm-backend-zellij.test.sh|fm-backend-zellij-smoke.test.sh)
      printf '%s\n' zellij
      ;;
    fm-backend-orca.test.sh)
      printf '%s\n' orca
      ;;
    fm-spawn-real-treehouse.test.sh|fm-spawn-acquisition-real-treehouse.test.sh|\
    fm-control-relaunch-real-treehouse.test.sh|fm-teardown-pool-real-treehouse.test.sh)
      printf '%s\n' real-treehouse
      ;;
    fm-branch-supervision.test.sh|fm-busy-adapter-wiring.test.sh|\
    fm-busy-state.test.sh|fm-classify-corr-token.test.sh|\
    fm-claude-stop-autoarm.test.sh|fm-cursor-harness.test.sh|\
    fm-dispatch-resolve.test.sh|fm-model-index.test.sh|fm-skill-pick.test.sh|fm-typesafe-key-source.test.sh|fm-typesafe-health.test.sh|\
    fm-extension-binding.test.sh|fm-gitignore-config.test.sh|\
    fm-no-mistakes-required.test.sh|fm-peek-remote.test.sh|\
    fm-pending-reply.test.sh|fm-pi-branch-extension.test.sh|\
    fm-procevent-quota.test.sh|fm-procevent-when.test.sh|fm-procevent.test.sh|\
    fm-live-gate.test.sh|\
    fm-project-origin.test.sh|fm-public-followup.test.sh|fm-quota-choose.test.sh|\
    fm-remote-entrypoint.test.sh|fm-remote-secondmate-parent-binding.test.sh|\
    fm-send-remote-delivery.test.sh|fm-spawn-pool-base-freshen.test.sh|\
    fm-test-fixture-cleanup.test.sh|fm-test-fixtures.test.sh|\
    fm-voice-relay.test.sh|fm-wake-drain-open-decisions-cursor.test.sh|\
    fm-wake-drain-open-decisions.test.sh|fm-wake-drain-outcome-backstop.test.sh)
      printf '%s\n' standalone
      ;;
    *)
      printf '%s\n' unclassified
      ;;
  esac
}

expected_gate_skip_for_family() {
  case "$1" in
    real-herdr-gated) printf '%s\n' herdr ;;
    live-harness-optin) printf '%s\n' live-capability ;;
    cmux|zellij|orca) printf '%s\n' optional-binary ;;
    snapshot-bearings) printf '%s\n' optional-binary ;;
    real-treehouse) printf '%s\n' optional-binary ;;
    *) printf '%s\n' none ;;
  esac
}

list_known_families() {
  cat <<'EOF'
pure-contract-unit
watcher-wake-lock
real-herdr-gated
secondmate
session-bootstrap
live-harness-optin
backend-dispatch
pr-forge
afk
snapshot-bearings
cmux
zellij
orca
real-treehouse
standalone
unclassified
EOF
}

list_known_lanes() {
  local i
  printf '%s\n' portable-parallel-1
  printf '%s\n' portable-parallel-2
  printf '%s\n' portable-family-parallel
  i=1
  while [ "$i" -le "$PORTABLE_FAMILY_PARALLEL_SHARDS" ]; do
    printf 'portable-family-parallel-%sof%s\n' "$i" "$PORTABLE_FAMILY_PARALLEL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' portable-serial
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    printf 'portable-serial-%sof%s\n' "$i" "$PORTABLE_SERIAL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' real-herdr-gated
  i=1
  while [ "$i" -le "$REAL_HERDR_SHARDS" ]; do
    printf 'real-herdr-gated-%sof%s\n' "$i" "$REAL_HERDR_SHARDS"
    i=$((i + 1))
  done
}

# Exact proven-isolated candidate set (same paths as
# bin/fm-test-isolation-proof.sh --list). Do not expand without a new concurrent
# isolation proof archive.
list_proven_isolated() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-brief.test.sh
tests/fm-captain-hold-archive.test.sh
tests/fm-captain-hold-cleanup.test.sh
tests/fm-captain-hold-keyed-answers.test.sh
tests/fm-captain-hold-lifecycle.test.sh
tests/fm-captain-hold-reconcile.test.sh
tests/fm-captain-hold-sweep.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-composer-lib.test.sh
tests/fm-crew-state.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-grok-harness.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-lint-policy.test.sh
tests/fm-lint-report.test.sh
tests/fm-lint-slots.test.sh
tests/fm-lint.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-pr-merge.test.sh
tests/fm-review-diff.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-send-settle.test.sh
tests/fm-send-strict.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-supervision-instructions.test.sh
tests/fm-test-run.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-transition-lib.test.sh
tests/fm-x-mode.test.sh
EOF
}

# Per-script three-abreast wall hints, one "<path> <ms>" per line, used to
# pack only the two portable parallel lanes. Measurement provenance and the
# refresh procedure are owned by docs/fm-test-portable-shards.md.
portable_parallel_weight_hints() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh 88033
tests/fm-backend-herdr.test.sh 106404
tests/fm-brief.test.sh 37895
tests/fm-captain-hold-archive.test.sh 316856
tests/fm-captain-hold-cleanup.test.sh 496311
tests/fm-captain-hold-keyed-answers.test.sh 350046
tests/fm-captain-hold-lifecycle.test.sh 509030
tests/fm-captain-hold-reconcile.test.sh 446667
tests/fm-captain-hold-sweep.test.sh 494535
tests/fm-composer-ghost.test.sh 5046
tests/fm-composer-lib.test.sh 373103
tests/fm-crew-state.test.sh 251251
tests/fm-ensure-agents-md.test.sh 2689
tests/fm-grok-harness.test.sh 12280
tests/fm-herdr-lab.test.sh 33927
tests/fm-lint-policy.test.sh 26825
tests/fm-lint-report.test.sh 264177
tests/fm-lint-slots.test.sh 203319
tests/fm-lint.test.sh 673504
tests/fm-pi-primary-types.test.sh 4512
tests/fm-pr-merge.test.sh 401410
tests/fm-review-diff.test.sh 14668
tests/fm-send-popup-settle.test.sh 16150
tests/fm-send-settle.test.sh 4688
tests/fm-send-strict.test.sh 10759
tests/fm-spawn-batch.test.sh 8416
tests/fm-supervision-instructions.test.sh 2911
tests/fm-test-run-moved-treehouse.test.sh 15000
tests/fm-test-run.test.sh 925194
tests/fm-tmux-submit-busy.test.sh 14620
tests/fm-transition-lib.test.sh 1172
tests/fm-x-mode.test.sh 54608
EOF
}

# Sum the hints above for the scripts read on stdin, and report how many of
# them had no hint at all, as "<summed_ms> <unhinted_count>".
portable_parallel_lane_weight() {
  awk '
    NR == FNR { if (NF) { hint[$1] = $2 } ; next }
    NF {
      if ($1 in hint) { total += hint[$1] } else { unhinted++ }
    }
    END { printf "%d %d\n", total + 0, unhinted + 0 }
  ' <(portable_parallel_weight_hints) -
}

# Portable parallel shard 1: LPT balance of the proven-isolated set over the
# hints above. Stored order agrees with this lane's --list-scheduled output.
# tests/fm-pi-primary-types.test.sh belongs to this lane because
# this is the parallel job that installs the Pi package and the TypeScript
# compiler it typechecks with; moving it needs that workflow step moved with it.
list_portable_parallel_1() {
  cat <<'EOF'
tests/fm-test-run.test.sh
tests/fm-lint.test.sh
tests/fm-captain-hold-lifecycle.test.sh
tests/fm-pr-merge.test.sh
tests/fm-captain-hold-archive.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-arm-pretool-check.test.sh
tests/fm-brief.test.sh
tests/fm-grok-harness.test.sh
tests/fm-send-strict.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-supervision-instructions.test.sh
EOF
}

# Portable parallel shard 2: the complementary LPT half of the proven set.
list_portable_parallel_2() {
  cat <<'EOF'
tests/fm-captain-hold-cleanup.test.sh
tests/fm-captain-hold-sweep.test.sh
tests/fm-captain-hold-reconcile.test.sh
tests/fm-composer-lib.test.sh
tests/fm-captain-hold-keyed-answers.test.sh
tests/fm-lint-report.test.sh
tests/fm-crew-state.test.sh
tests/fm-lint-slots.test.sh
tests/fm-x-mode.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-lint-policy.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-review-diff.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-send-settle.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-transition-lib.test.sh
EOF
}

# Families whose scripts are proven safe to run concurrently WITH EACH OTHER
# under the bounded scheduler. Deliberately separate from the proven-isolated
# set, which must stay exactly equal to the portable CI shard union (see the
# coverage guard); these families form the tests-portable-family-parallel CI
# lane, which runs them with --jobs 3, and also gain concurrency locally.
#
# Membership is empirical, never assumed:
# `bin/fm-test-isolation-proof.sh --pool <family> --jobs 4` is the owner of the
# proof, and docs/fm-test-isolation-proof.md records the dated result.
list_concurrent_safe_families() {
  cat <<'EOF'
watcher-wake-lock
pure-contract-unit
pr-forge
secondmate
session-bootstrap
standalone
EOF
}

# Exact whole-line membership of <want> in the newline-separated <list>, with no
# process substitution. macOS /bin/bash 3.2 loses lines from later reads once one
# long-lived shell has run enough per-item "while read ... done < <(cmd)" loops
# (see list_portable_serial), so per-item membership tests must not use them.
list_has_line() {
  local want=$1 list=$2
  case $'\n'"$list"$'\n' in
    *$'\n'"$want"$'\n'*) return 0 ;;
  esac
  return 1
}

family_is_concurrent_safe() {
  list_has_line "$1" "$(list_concurrent_safe_families)"
}

concurrent_safe_family_jobs_max() {
  case "$1" in
    watcher-wake-lock|pure-contract-unit|pr-forge) printf '4\n' ;;
    secondmate|session-bootstrap|standalone) printf '4\n' ;;
    *) printf '1\n' ;;
  esac
}

# A script may run under --jobs when it is individually proven isolated or is
# an exact repository member of a family carrying a recorded concurrent proof.
script_allows_concurrency() {
  local s=$1 family
  is_proven_isolated_script "$s" && return 0
  family=$(family_for_basename "$(basename "$s")")
  family_is_concurrent_safe "$family" || return 1
  list_has_line "$s" "$(all_repo_tests)"
}

is_proven_isolated_script() {
  list_has_line "$1" "$(list_proven_isolated)"
}

# Concurrent-safe family remainder: every tests/*.test.sh that is not in the
# proven-isolated set and not real-herdr-gated, whose family carries a recorded
# concurrent proof (list_concurrent_safe_families).
list_portable_family_parallel_with_family() {
  local s base fam proven_set safe_fams all
  proven_set=$(list_proven_isolated)
  safe_fams=$(list_concurrent_safe_families)
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "real-herdr-gated" ]; then
      continue
    fi
    if list_has_line "$s" "$proven_set"; then
      continue
    fi
    if ! list_has_line "$fam" "$safe_fams"; then
      continue
    fi
    printf '%s\t%s\n' "$fam" "$s" || return 1
  done <<<"$all"
}

list_portable_family_parallel() {
  list_portable_family_parallel_with_family | cut -f2-
}

# The portable serial remainder: every tests/*.test.sh that is neither
# proven-isolated, in a concurrent-safe family, nor real-herdr-gated. Unproven
# stateful suites, live-harness-optin, GUI-backend, and unclassified work stay
# here. Derived rather than enumerated so a newly added test lands here by
# default instead of falling out of every lane.
list_portable_serial() {
  local s base fam proven_set safe_fams all
  proven_set=$(list_proven_isolated)
  safe_fams=$(list_concurrent_safe_families)
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "real-herdr-gated" ]; then
      continue
    fi
    if list_has_line "$s" "$proven_set"; then
      continue
    fi
    if list_has_line "$fam" "$safe_fams"; then
      continue
    fi
    printf '%s\n' "$s" || return 1
  done <<<"$all"
}

# Measured portable-serial script durations in milliseconds, from the CI timing
# artifacts recorded in docs/fm-test-portable-shards.md. Each value is the
# slowest successful sample in the referenced complete/partial runs, with the
# exceptions documented there.
# These are balance hints only: the shard
# partition stays complete and disjoint whatever they say, so a stale hint costs
# balance rather than coverage. That doc owns the refresh procedure.
portable_serial_weight_hints() {
  cat <<'EOF'
tests/fm-afk-contract.test.sh 12493
tests/fm-afk-inject-e2e.test.sh 40902
tests/fm-afk-pi-herdr-return-e2e.test.sh 1027
tests/fm-afk-return.test.sh 65752
tests/fm-agy-composer-live-e2e.test.sh 1036
tests/fm-agy-harness.test.sh 82503
tests/fm-agy-signals-live-e2e.test.sh 911
tests/fm-api-key-guard-lib.test.sh 2938
tests/fm-ask-user-authority.test.sh 1093
tests/fm-backend-cmux-smoke.test.sh 317
tests/fm-backend-cmux.test.sh 5199
tests/fm-backend-orca.test.sh 39712
tests/fm-backend-tmux-smoke.test.sh 746
tests/fm-backend-zellij-smoke.test.sh 308
tests/fm-backend-zellij.test.sh 13403
tests/fm-backend.test.sh 36169
tests/fm-backlog-atomicity.test.sh 348075
tests/fm-backlog-handoff.test.sh 81727
tests/fm-backlog-read-bound.test.sh 80858
tests/fm-bearings-board-lavish-live-e2e.test.sh 921
tests/fm-bearings-board-render.test.sh 27153
tests/fm-bearings-board.test.sh 82828
tests/fm-bearings-snapshot.test.sh 237181
tests/fm-bootstrap-network-parallel.test.sh 39245
tests/fm-bootstrap.test.sh 213430
tests/fm-branch-supervision.test.sh 33731
tests/fm-busy-adapter-wiring.test.sh 120773
tests/fm-busy-state.test.sh 5791
tests/fm-calm-claude-mod-live-e2e.test.sh 917
tests/fm-calm-claude-mod-plugin.test.sh 784
tests/fm-calm-claude-mod.test.sh 5079
tests/fm-calm-pi-extension.test.sh 56965
tests/fm-calm-pi-queue-retention-live-e2e.test.sh 1328
tests/fm-captain-hold-boundary.test.sh 59426
tests/fm-captain-hold-delay.test.sh 32024
tests/fm-captain-hold-owner.test.sh 149394
tests/fm-check-unregister.test.sh 1442
tests/fm-ci-workflow.test.sh 22533
tests/fm-classify-corr-token.test.sh 19063
tests/fm-classify-decision-key.test.sh 13936
tests/fm-claude-nested-home-live-e2e.test.sh 621
tests/fm-claude-stop-autoarm-live-e2e.test.sh 908
tests/fm-claude-stop-autoarm.test.sh 185429
tests/fm-claude-titled-composer-live-e2e.test.sh 1138
tests/fm-claude-trust.test.sh 19878
tests/fm-close-at-merge-helpers.test.sh 1636
tests/fm-cmux-claude-composer-live-e2e.test.sh 1044
tests/fm-codex-continuity-live-e2e.test.sh 914
tests/fm-codex-hook-layer-live-e2e.test.sh 1027
tests/fm-composer-codex-idle-live-e2e.test.sh 781
tests/fm-composer-matrix-live-e2e.test.sh 1111
tests/fm-composer-native-band.test.sh 57054
tests/fm-composer-native-continuation.test.sh 95220
tests/fm-composer-native-idle-hint.test.sh 1393
tests/fm-contributions-read-saved.test.sh 1863
tests/fm-contributions.test.sh 316444
tests/fm-control-reassociate.test.sh 350297
tests/fm-control-relaunch-adopt.test.sh 133944
tests/fm-control-relaunch-backends.test.sh 579552
tests/fm-control-relaunch-provision.test.sh 28323
tests/fm-control-relaunch-real-treehouse.test.sh 5000
tests/fm-control-relaunch-recovery.test.sh 621091
tests/fm-control-relaunch.test.sh 402879
tests/fm-control-rerecord-slot-controls.test.sh 60000
tests/fm-control-rerecord-slot-hardening.test.sh 60000
tests/fm-control-rerecord-slot.test.sh 60000
tests/fm-control.test.sh 141375
tests/fm-copy-sweep-orphan.test.sh 55522
tests/fm-copy-sweep.test.sh 495537
tests/fm-cpu-pass.test.sh 158109
tests/fm-cursor-harness.test.sh 30553
tests/fm-cursor-primary-live-e2e.test.sh 890
tests/fm-cursor-primary.test.sh 81994
tests/fm-daemon.test.sh 56162
tests/fm-devin-harness.test.sh 5494
tests/fm-devin-signals-live-e2e.test.sh 1059
tests/fm-disk-floor-relaunch.test.sh 9953
tests/fm-disk-floor.test.sh 48403
tests/fm-dispatch-capacity.test.sh 5387
tests/fm-dispatch-resolve.test.sh 243463
tests/fm-documentation-audiences.test.sh 4471
tests/fm-dod-lib.test.sh 7700
tests/fm-drift-check.test.sh 1029
tests/fm-dsh-harness.test.sh 34298
tests/fm-dsh-live-e2e.test.sh 619
tests/fm-dsh-primary-live-e2e.test.sh 696
tests/fm-dsh-primary.test.sh 18380
tests/fm-dsh-spawn.test.sh 152186
tests/fm-duration.test.sh 118983
tests/fm-extension-binding.test.sh 18217
tests/fm-fleet-ledger.test.sh 39493
tests/fm-fleet-snapshot-contribution-cleanup.test.sh 1182
tests/fm-fleet-snapshot-fleet-cost.test.sh 29897
tests/fm-fleet-snapshot-rolling-window.test.sh 7262
tests/fm-fleet-snapshot-tmp-leak.test.sh 1845
tests/fm-fleet-snapshot-view.test.sh 43724
tests/fm-fleet-sync.test.sh 92809
tests/fm-forge-detect.test.sh 1167
tests/fm-fork-free-helpers.test.sh 2044
tests/fm-friction-ledger.test.sh 2620
tests/fm-gate-refuse.test.sh 16047
tests/fm-gemini-harness.test.sh 2296
tests/fm-gh-rest.test.sh 20329
tests/fm-git-hook-carrier-live-e2e.test.sh 824
tests/fm-git-secrets.test.sh 12138
tests/fm-git-strip-ai-trailers.test.sh 21157
tests/fm-github-accounting.test.sh 48875
tests/fm-gitignore-config.test.sh 340
tests/fm-gotmp.test.sh 3241
tests/fm-grok-continuity-live-e2e.test.sh 566
tests/fm-grok-stop-live-e2e.test.sh 786
tests/fm-guard-audit.test.sh 2000
tests/fm-guard-audit-closure.test.sh 3000
tests/fm-guard-readiness.test.sh 10000
tests/fm-guard-readiness-merge.test.sh 15000
tests/fm-guard-readiness-review.test.sh 10000
tests/fm-guard-stale-banner.test.sh 26224
tests/fm-guard-telemetry.test.sh 7825
tests/fm-harness-adapter-instructions-live-e2e.test.sh 699
tests/fm-harness-adapter-references.test.sh 1197
tests/fm-harness-liveness-drift-live-e2e.test.sh 1436
tests/fm-harness-precedence.test.sh 8797
tests/fm-herdr-pi-stale-registration-live-e2e.test.sh 560
tests/fm-herdr-session-cleanup.test.sh 8028
tests/fm-herdr-submit-confirm-live-e2e.test.sh 1090
tests/fm-herdr-version-floor-live-e2e.test.sh 963
tests/fm-home-summary-refresh-ownership.test.sh 26814
tests/fm-home-summary-refresh.test.sh 217690
tests/fm-home-write.test.sh 3476
tests/fm-home-writes.test.sh 37893
tests/fm-host-mirror-live-e2e.test.sh 923
tests/fm-host-mirror.test.sh 10398
tests/fm-idle-session-reap.test.sh 39711
tests/fm-inactive-reconcile.test.sh 78920
tests/fm-inbox.test.sh 50103
tests/fm-jev-guard-audit.test.sh 50374
tests/fm-jev-guard-claude-live-e2e.test.sh 1075
tests/fm-jev-guard-omp-live-e2e.test.sh 876
tests/fm-jev-guard.test.sh 331361
tests/fm-keep-ai-trailers-home-local.test.sh 31198
tests/fm-kimi-harness.test.sh 73812
tests/fm-landing-loop-train.test.sh 5000
tests/fm-landing-loop.test.sh 5000
tests/fm-launch-prompt-signals-live-e2e.test.sh 489
tests/fm-launch-proof.test.sh 10218
tests/fm-lint-workflows.test.sh 2282
tests/fm-live-gate.test.sh 26785
tests/fm-live-lab-up-mate.test.sh 18604
tests/fm-live-lab.test.sh 90806
tests/fm-load-report.test.sh 5621
tests/fm-mail-check.test.sh 9947
tests/fm-mail.test.sh 14319
tests/fm-main-checkout-hook.test.sh 1688
tests/fm-mem-guard.test.sh 6058
tests/fm-merge-prune.test.sh 684697
tests/fm-model-freshness.test.sh 46745
tests/fm-model-index-live-e2e.test.sh 1409
tests/fm-model-index.test.sh 154579
tests/fm-model-picker-registry.test.sh 451
tests/fm-model-picker-shadow-spawn.test.sh 32533
tests/fm-model-picker-shadow.test.sh 8995
tests/fm-model-picker.test.sh 9913
tests/fm-muse-harness.test.sh 60385
tests/fm-muse-signals-live-e2e.test.sh 1144
tests/fm-nm-read-cache.test.sh 42455
tests/fm-nm-test-contract.test.sh 985
tests/fm-no-mistakes-required.test.sh 769
tests/fm-omp-composer-box-live-e2e.test.sh 491
tests/fm-omp-fallback-chain-live-e2e.test.sh 885
tests/fm-omp-harness-extensions.test.sh 270000
tests/fm-omp-harness-watch.test.sh 275000
tests/fm-omp-harness.test.sh 270000
tests/fm-omp-primary-live-e2e.test.sh 953
tests/fm-omp-reboot-live-e2e.test.sh 777
tests/fm-omp-stale-wake-live-e2e.test.sh 1061
tests/fm-omp-task-session-live-e2e.test.sh 1042
tests/fm-omp-wake-restore-live-e2e.test.sh 1141
tests/fm-omp-wake-turns.test.sh 213
tests/fm-on.test.sh 31676
tests/fm-open-loops-batch.test.sh 64000
tests/fm-open-loops-delivery.test.sh 99000
tests/fm-open-loops-drain.test.sh 117000
tests/fm-open-loops-inbox.test.sh 105000
tests/fm-open-loops-silence.test.sh 42000
tests/fm-open-loops.test.sh 280000
tests/fm-opencode-primary-live-e2e.test.sh 781
tests/fm-operational-input.test.sh 2999
tests/fm-orphan-safety.test.sh 5006
tests/fm-parent-channel-scan-exclusion.test.sh 4392
tests/fm-peek-remote.test.sh 2399
tests/fm-pending-reply.test.sh 87630
tests/fm-pi-branch-extension.test.sh 127607
tests/fm-pi-branch-live-e2e.test.sh 1157
tests/fm-pi-branch-responsiveness-live-e2e.test.sh 11779
tests/fm-pi-codex-native.test.sh 838
tests/fm-pi-primary-live-e2e.test.sh 949
tests/fm-pi-seeded-home-trust-live-e2e.test.sh 2112
tests/fm-pi-watch-extension.test.sh 118002
tests/fm-pi-watch-loader-live.test.sh 1032
tests/fm-pi-windows-shell-invocation.test.sh 5121
tests/fm-pipeline-spend.test.sh 3091
tests/fm-pr-check-security.test.sh 436331
tests/fm-pr-close-items.test.sh 712024
tests/fm-pr-merge-checks.test.sh 287224
tests/fm-pr-merge-forges.test.sh 211087
tests/fm-pr-ready-reconcile.test.sh 72839
tests/fm-pr-reviewers.test.sh 1625
tests/fm-pr-state-live-e2e.test.sh 926
tests/fm-pr-state.test.sh 1324
tests/fm-proc-budget.test.sh 44937
tests/fm-proc-guard.test.sh 17724
tests/fm-procevent-proc.test.sh 22170
tests/fm-procevent-quota.test.sh 20282
tests/fm-procevent-runner-backlog.test.sh 36824
tests/fm-procevent-runner-custody.test.sh 44857
tests/fm-procevent-when.test.sh 37581
tests/fm-procevent.test.sh 840300
tests/fm-project-capacity.test.sh 311981
tests/fm-project-mode.test.sh 835
tests/fm-project-origin.test.sh 690
tests/fm-public-followup.test.sh 531543
tests/fm-quota-array-dispatch-live-e2e.test.sh 645
tests/fm-quota-choose.test.sh 4494
tests/fm-record-paths-scan.test.sh 57896
tests/fm-remote-backlog-handoff.test.sh 158878
tests/fm-remote-delta-read.test.sh 6310
tests/fm-remote-doctor.test.sh 52399
tests/fm-remote-entrypoint.test.sh 670
tests/fm-remote-herdr-guard.test.sh 34177
tests/fm-remote-job-claim-reap.test.sh 3991
tests/fm-remote-job-claim-retention.test.sh 512
tests/fm-remote-job-launchagent.test.sh 64228
tests/fm-remote-job-orphan-reap.test.sh 4164
tests/fm-remote-job.test.sh 131018
tests/fm-remote-reply.test.sh 291166
tests/fm-remote-secondmate-lifecycle-e2e.test.sh 544475
tests/fm-remote-secondmate-parent-binding.test.sh 129105
tests/fm-remote-secondmate-relaunch.test.sh 73777
tests/fm-remote-secondmate-stay-live-e2e.test.sh 386
tests/fm-remote-secondmate-trace-context.test.sh 969822
tests/fm-remote-transport-lanes.test.sh 84946
tests/fm-retired-jev-belay-stop.test.sh 5359
tests/fm-retired-jev-channel-consistency.test.sh 676
tests/fm-retired-jev-omp-result-screen.test.sh 642
tests/fm-retired-jev-posttool-advisory.test.sh 891
tests/fm-retired-jev-producer-field-exclusion.test.sh 509
tests/fm-retired-jev-result-size-refusal.test.sh 524
tests/fm-retired-jev-shell-model-gate.test.sh 1139
tests/fm-retired-jev-shell-outage-admissions.test.sh 1962
tests/fm-retired-jev-shell-outage-deny.test.sh 2474
tests/fm-retired-jev-trusted-read.test.sh 509
tests/fm-retired-jev-write-credential-noul.test.sh 1558
tests/fm-retired-jev-write-judgment-unavailable.test.sh 1233
tests/fm-retired-jev-write-remainder-shapes.test.sh 1443
tests/fm-retired-jev-write-secrets-kind.test.sh 1108
tests/fm-retired-persistent-cd-guard.test.sh 3705
tests/fm-retired-spawn-brief-out-of-scope.test.sh 10690
tests/fm-review-agent-select.test.sh 7599
tests/fm-review-record.test.sh 7000
tests/fm-rovo-harness.test.sh 22027
tests/fm-rovo-signals-live-e2e.test.sh 1068
tests/fm-scratch-leaks.test.sh 17953
tests/fm-scratch-legacy-reap.test.sh 1289
tests/fm-secondmate-busy-contract-live-e2e.test.sh 6919
tests/fm-secondmate-harness.test.sh 267135
tests/fm-secondmate-lifecycle-e2e.test.sh 17267
tests/fm-secondmate-liveness.test.sh 52002
tests/fm-secondmate-reconcile.test.sh 62362
tests/fm-secondmate-restart.test.sh 118598
tests/fm-secondmate-safety.test.sh 134325
tests/fm-secondmate-sync.test.sh 43407
tests/fm-self-repo-role.test.sh 22708
tests/fm-send-agy-confirm.test.sh 6395
tests/fm-send-inbox-doorbell-live-e2e.test.sh 1029
tests/fm-send-inbox.test.sh 55020
tests/fm-send-remote-delivery.test.sh 43086
tests/fm-send-resolve-key.test.sh 76360
tests/fm-send-secondmate-marker-herdr-e2e.test.sh 1116
tests/fm-send-secondmate-marker.test.sh 11061
tests/fm-session-end-relaunch.test.sh 27616
tests/fm-session-launch-policy-inherit.test.sh 22146
tests/fm-session-launch-policy-receipt.test.sh 3629
tests/fm-session-launch-policy.test.sh 375424
tests/fm-session-lock-ancestry.test.sh 25381
tests/fm-session-start.test.sh 600184
tests/fm-sessionstart-hook-live-e2e.test.sh 941
tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh 954
tests/fm-sessionstart-nudge.test.sh 87368
tests/fm-shared-captain-inheritance.test.sh 14855
tests/fm-skill-pick.test.sh 142156
tests/fm-slack-deadline.test.sh 106312
tests/fm-slack-intake-unchanged.test.sh 3747
tests/fm-slack-reply.test.sh 261246
tests/fm-slack-secret-scan.test.sh 26383
tests/fm-slack-watch-edge.test.sh 1060488
tests/fm-slack-watch-intake.test.sh 277964
tests/fm-slack-watch.test.sh 255647
tests/fm-slot-adopt.test.sh 6973
tests/fm-spawn-acquisition-cleanup.test.sh 663681
tests/fm-spawn-acquisition-real-treehouse.test.sh 15000
tests/fm-spawn-claude-api-key-guard.test.sh 113354
tests/fm-spawn-claude-start-confirm.test.sh 71371
tests/fm-spawn-compact-adviser-disable-remote.test.sh 482668
tests/fm-spawn-compact-adviser-disable.test.sh 254301
tests/fm-spawn-dispatch-profile.test.sh 549466
tests/fm-spawn-git-hook-carrier.test.sh 155192
tests/fm-spawn-herdr-launch-shell.test.sh 24047
tests/fm-spawn-model-pin.test.sh 67970
tests/fm-spawn-orca-worktree.test.sh 9086
tests/fm-spawn-pool-base-freshen.test.sh 57254
tests/fm-spawn-real-treehouse.test.sh 57000
tests/fm-spawn-retained-copy.test.sh 41760
tests/fm-spawn-slot-move.test.sh 76098
tests/fm-spawn-worktree-settle.test.sh 40626
tests/fm-startup-growth-check.test.sh 5890
tests/fm-startup-memory-budget.test.sh 13411
tests/fm-startup-network.test.sh 105223
tests/fm-stat-shadowing.test.sh 645
tests/fm-status-runaway-guard.test.sh 411458
tests/fm-stow-cascade.test.sh 4153
tests/fm-supervision-events.test.sh 24334
tests/fm-supervision-fork-budget.test.sh 15202
tests/fm-supervision-host-attended-live-e2e.test.sh 1054
tests/fm-supervision-host-hook.test.sh 150358
tests/fm-supervision-host-live-e2e.test.sh 657
tests/fm-supervision-host.test.sh 503482
tests/fm-tangle-guard.test.sh 11259
tests/fm-task-delivery.test.sh 136427
tests/fm-task-docker-live-e2e.test.sh 5875
tests/fm-task-inbox-dedup.test.sh 15000
tests/fm-task-inbox.test.sh 94266
tests/fm-tasks-axi.test.sh 115439
tests/fm-teamclaude-launch-live-e2e.test.sh 842
tests/fm-teamclaude-launch.test.sh 13467
tests/fm-teardown-bundle-sweep.test.sh 47000
tests/fm-teardown-bundle.test.sh 61000
tests/fm-teardown-cleanup.test.sh 255000
tests/fm-teardown-closeout.test.sh 75000
tests/fm-teardown-copy-closeout.test.sh 60000
tests/fm-teardown-by-path.test.sh 120000
tests/fm-teardown-by-path-edge.test.sh 120000
tests/fm-teardown-by-path-audit.test.sh 120000
tests/fm-teardown-docker.test.sh 255000
tests/fm-teardown-endpoint-safety.test.sh 73620
tests/fm-teardown-kept-e2e.test.sh 86000
tests/fm-teardown-kept-helper.test.sh 90000
tests/fm-teardown-locks.test.sh 75000
tests/fm-teardown-pipeline.test.sh 76000
tests/fm-teardown-pool-real-treehouse.test.sh 3000
tests/fm-teardown-pool-nested.test.sh 260000
tests/fm-teardown-pool-pending.test.sh 76000
tests/fm-teardown-pool-rerun.test.sh 73000
tests/fm-teardown-pool.test.sh 112000
tests/fm-teardown-retained.test.sh 250000
tests/fm-teardown-scan-bounds.test.sh 229251
tests/fm-teardown.test.sh 65000
tests/fm-test-fixture-cleanup.test.sh 4736
tests/fm-test-fixtures.test.sh 18329
tests/fm-test-isolation-proof.test.sh 4963
tests/fm-test-reap-orphans.test.sh 21473
tests/fm-test-size-guard.test.sh 3000
tests/fm-test-sweep.test.sh 16384
tests/fm-timeout-lib.test.sh 35202
tests/fm-tmux-agent-liveness.test.sh 3587
tests/fm-tool-update-check.test.sh 20060
tests/fm-trace-context-lib.test.sh 1147
tests/fm-trace-context-spawn.test.sh 125678
tests/fm-turnend-ask.test.sh 8500
tests/fm-turnend-foreign-owner-arm-fix.test.sh 6851
tests/fm-turnend-guard.test.sh 61599
tests/fm-typesafe-health.test.sh 6669
tests/fm-typesafe-key-source.test.sh 13381
tests/fm-update.test.sh 17611
tests/fm-vendor-auth-probe.test.sh 44798
tests/fm-voice-relay.test.sh 30282
tests/fm-wake-daemon-lifecycle-e2e.test.sh 10810
tests/fm-wake-drain-open-decisions-cursor.test.sh 160891
tests/fm-wake-drain-open-decisions.test.sh 9973
tests/fm-wake-drain-outcome-backstop.test.sh 50352
tests/fm-wake-drain-unread-status.test.sh 56930
tests/fm-wake-queue.test.sh 309414
tests/fm-watch-arm.test.sh 178107
tests/fm-watch-checkpoint.test.sh 44982
tests/fm-watch-idle-reap.test.sh 148077
tests/fm-watch-open-loops.test.sh 340590
tests/fm-watch-recovery-loop.test.sh 59522
tests/fm-watch-triage-waits-away.test.sh 77766
tests/fm-watch-triage-waits-declared.test.sh 390000
tests/fm-watch-triage-waits-pauses.test.sh 158917
tests/fm-watch-triage-waits-wedge.test.sh 439000
tests/fm-watch-triage-waits.test.sh 419114
tests/fm-watch-triage.test.sh 657468
tests/fm-watch-typesafe-health.test.sh 22535
tests/fm-watchdog-check.test.sh 50170
tests/fm-watcher-lock.test.sh 209816
tests/fm-work-progress.test.sh 177361
tests/fm-worker-account-live-e2e.test.sh 3501
tests/fm-worker-account.test.sh 231490
tests/fm-write-confinement.test.sh 970
EOF
}

# The portable-serial scripts with no measured hint, one per line. These fall
# back to PORTABLE_SERIAL_DEFAULT_WEIGHT_MS, so they are balanced on a guess
# rather than on evidence; the coverage guard bounds how many there may be.
portable_serial_unhinted() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-unhinted.XXXXXX") || return 1
  portable_serial_weight_hints | awk 'NF { print $1 }' | LC_ALL=C sort -u >"$tmp/hinted"
  list_portable_serial | LC_ALL=C sort -u >"$tmp/serial"
  comm -23 "$tmp/serial" "$tmp/hinted"
  rm -rf "$tmp"
}

# Sum serial weights for paths on stdin, including the unmeasured default,
# printing "<sum_ms> <largest_script_ms>".
portable_serial_lane_weight() {
  awk -v fallback="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    NR == FNR { if (NF) { hint[$1] = $2 }; next }
    NF { ms = ($1 in hint) ? hint[$1] : fallback; total += ms; if (ms > max) max = ms }
    END { printf "%d %d\n", total + 0, max + 0 }
  ' <(portable_serial_weight_hints) -
}

# Bins the portable-parallel makespan model packs for <jobs> concurrent
# scripts: min(<jobs>, PORTABLE_PARALLEL_EFFECTIVE_JOBS), at least one. One owner
# for the packing and for the parallel_effective_jobs the guard reports.
portable_parallel_effective_jobs() {  # <jobs>
  local jobs=$1
  [ "$jobs" -ge 1 ] || jobs=1
  [ "$jobs" -le "$PORTABLE_PARALLEL_EFFECTIVE_JOBS" ] || jobs=$PORTABLE_PARALLEL_EFFECTIVE_JOBS
  printf '%s\n' "$jobs"
}

# Longest-processing-time makespan for one portable-parallel lane packed into
# <bins> bins, printing "<makespan_ms> <scripts>". The selection arrives on stdin
# and the hints come from portable_parallel_weight_hints, so the model moves with
# the same weights the lanes are composed from. A lane runs its scripts
# independently, but they share the runner's CPU, which is why the model packs
# the hinted work over <bins> bins rather than adding it up. Callers pass the
# count from portable_parallel_effective_jobs.
portable_parallel_lane_makespan() {  # <bins>
  local jobs=$1
  awk -v jobs="$jobs" -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    NR == FNR { if (NF) { hint[$1] = $2 }; next }
    NF { v[++n] = ($1 in hint) ? hint[$1] : def }
    END {
      if (jobs < 1) jobs = 1
      for (i = 2; i <= n; i++) {
        key = v[i]; j = i - 1
        while (j > 0 && v[j] < key) { v[j + 1] = v[j]; j-- }
        v[j + 1] = key
      }
      for (i = 1; i <= n; i++) {
        target = 1
        for (b = 2; b <= jobs; b++) if (bin[b] < bin[target]) target = b
        bin[target] += v[i]
      }
      makespan = 0
      for (b = 1; b <= jobs; b++) if (bin[b] > makespan) makespan = bin[b]
      printf "%d %d\n", makespan, n
    }
  ' <(portable_parallel_weight_hints) -
}

# The weight a selected script is started by, longest first. One owner for
# --list-scheduled and the concurrent scheduler: portable-parallel lanes use
# parallel hints, portable-family-parallel lanes use family-parallel hints, and
# every other selection uses serial weights.
scheduled_weight_for() {
  case "$MODE:$LANE" in
    lane:portable-parallel-1|lane:portable-parallel-2) portable_parallel_weight_for "$1" ;;
    lane:portable-family-parallel|lane:portable-family-parallel-*) portable_family_parallel_weight_for "$1" ;;
    *) portable_serial_weight_for "$1" ;;
  esac
}

portable_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

portable_serial_weight_for() {
  local want=$1
  portable_serial_weight_hints | awk -v want="$want" -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    $1 == want { print $2; found = 1; exit }
    END { if (!found) print def }
  '
}

# Measured portable-family-parallel three-abreast script durations (ms) from
# green run 46192544400 fm-test-timing-aggregate.json, with the unmeasured
# exceptions documented in docs/fm-test-portable-shards.md. Used to balance and
# schedule portable-family-parallel-<k>of<n> shards at --jobs 3.
portable_family_parallel_weight_hints() {
  cat <<'EOF'
tests/fm-agy-harness.test.sh 90016
tests/fm-ask-user-authority.test.sh 1083
tests/fm-backlog-atomicity.test.sh 346382
tests/fm-backlog-handoff.test.sh 71664
tests/fm-bearings-board.test.sh 68682
tests/fm-bootstrap-network-parallel.test.sh 39816
tests/fm-bootstrap.test.sh 174609
tests/fm-branch-supervision.test.sh 32770
tests/fm-busy-adapter-wiring.test.sh 139605
tests/fm-busy-state.test.sh 6050
tests/fm-calm-claude-mod.test.sh 4193
tests/fm-calm-pi-extension.test.sh 52043
tests/fm-check-unregister.test.sh 1304
tests/fm-classify-corr-token.test.sh 24126
tests/fm-classify-decision-key.test.sh 12171
tests/fm-claude-stop-autoarm.test.sh 133526
tests/fm-cursor-harness.test.sh 1920
tests/fm-cursor-primary.test.sh 89819
tests/fm-daemon.test.sh 68687
tests/fm-devin-harness.test.sh 6412
tests/fm-dispatch-capacity.test.sh 5353
tests/fm-dispatch-resolve.test.sh 182569
tests/fm-documentation-audiences.test.sh 7271
tests/fm-dod-lib.test.sh 29661
tests/fm-duration.test.sh 345804
tests/fm-extension-binding.test.sh 18329
tests/fm-fleet-sync.test.sh 90411
tests/fm-forge-detect.test.sh 703
tests/fm-fork-free-helpers.test.sh 1702
tests/fm-friction-ledger.test.sh 2657
tests/fm-gate-refuse.test.sh 133644
tests/fm-gitignore-config.test.sh 606
tests/fm-gotmp.test.sh 3999
tests/fm-guard-stale-banner.test.sh 41641
tests/fm-harness-adapter-references.test.sh 609
tests/fm-harness-precedence.test.sh 5315
tests/fm-idle-session-reap.test.sh 152797
tests/fm-inactive-reconcile.test.sh 96568
tests/fm-kimi-harness.test.sh 89163
tests/fm-lint-workflows.test.sh 1707
tests/fm-live-gate.test.sh 43016
tests/fm-mail-check.test.sh 64159
tests/fm-mail.test.sh 14846
tests/fm-model-index.test.sh 114524
tests/fm-muse-harness.test.sh 57731
tests/fm-no-mistakes-required.test.sh 951
tests/fm-omp-harness-extensions.test.sh 346322
tests/fm-omp-harness-watch.test.sh 253395
tests/fm-omp-harness.test.sh 306143
tests/fm-on.test.sh 33305
tests/fm-open-loops-batch.test.sh 138000
tests/fm-open-loops-delivery.test.sh 213000
tests/fm-open-loops-drain.test.sh 252000
tests/fm-open-loops-episodes.test.sh 52743
tests/fm-open-loops-inbox.test.sh 226000
tests/fm-open-loops-nm-activity.test.sh 15000
tests/fm-open-loops-silence.test.sh 90000
tests/fm-open-loops-steer-result.test.sh 53980
tests/fm-open-loops.test.sh 605000
tests/fm-operational-input.test.sh 4959
tests/fm-parent-channel-scan-exclusion.test.sh 3639
tests/fm-peek-remote.test.sh 1402
tests/fm-pending-reply.test.sh 107639
tests/fm-pi-branch-extension.test.sh 88669
tests/fm-pi-watch-extension.test.sh 126793
tests/fm-pipeline-spend.test.sh 2366
tests/fm-pr-check-security.test.sh 681933
tests/fm-pr-merge-checks.test.sh 647030
tests/fm-pr-merge-forges.test.sh 288740
tests/fm-pr-ready-reconcile.test.sh 81778
tests/fm-pr-reviewers.test.sh 510
tests/fm-pr-state.test.sh 876
tests/fm-procevent-quota.test.sh 20014
tests/fm-procevent-when.test.sh 28444
tests/fm-procevent.test.sh 839212
tests/fm-project-mode.test.sh 693
tests/fm-project-origin.test.sh 738
tests/fm-public-followup.test.sh 556222
tests/fm-quota-choose.test.sh 4042
tests/fm-remote-backlog-handoff.test.sh 143271
tests/fm-remote-doctor.test.sh 45850
tests/fm-remote-entrypoint.test.sh 659
tests/fm-remote-herdr-guard.test.sh 37888
tests/fm-remote-job-orphan-reap.test.sh 3600
tests/fm-remote-job.test.sh 131883
tests/fm-remote-reply.test.sh 271950
tests/fm-remote-secondmate-lifecycle-e2e.test.sh 420850
tests/fm-remote-secondmate-parent-binding.test.sh 102319
tests/fm-remote-secondmate-relaunch.test.sh 141750
tests/fm-remote-secondmate-trace-context.test.sh 639048
tests/fm-remote-transport-lanes.test.sh 74609
tests/fm-review-record.test.sh 28169
tests/fm-rovo-harness.test.sh 28888
tests/fm-secondmate-harness.test.sh 208690
tests/fm-secondmate-lifecycle-e2e.test.sh 13970
tests/fm-secondmate-liveness.test.sh 71132
tests/fm-secondmate-reconcile.test.sh 55215
tests/fm-secondmate-restart.test.sh 90141
tests/fm-secondmate-safety.test.sh 107791
tests/fm-secondmate-sync.test.sh 77241
tests/fm-send-remote-delivery.test.sh 47679
tests/fm-send-secondmate-marker.test.sh 9717
tests/fm-session-lock-ancestry.test.sh 26189
tests/fm-session-start.test.sh 418507
tests/fm-sessionstart-nudge.test.sh 89989
tests/fm-shared-captain-inheritance.test.sh 12478
tests/fm-skill-pick.test.sh 151292
tests/fm-spawn-pool-base-freshen.test.sh 546702
tests/fm-startup-memory-budget.test.sh 14271
tests/fm-startup-network.test.sh 214743
tests/fm-status-runaway-guard.test.sh 297974
tests/fm-stow-cascade.test.sh 5025
tests/fm-supervision-events.test.sh 23344
tests/fm-tangle-guard.test.sh 11885
tests/fm-task-delivery.test.sh 162129
tests/fm-task-inbox-dedup.test.sh 15000
tests/fm-task-inbox.test.sh 132214
tests/fm-teardown-bundle-sweep.test.sh 210000
tests/fm-teardown-bundle.test.sh 275000
tests/fm-teardown-cleanup.test.sh 218993
tests/fm-teardown-closeout.test.sh 410000
tests/fm-teardown-docker.test.sh 300597
tests/fm-teardown-kept-e2e.test.sh 481000
tests/fm-teardown-kept-helper.test.sh 497000
tests/fm-teardown-locks.test.sh 336000
tests/fm-teardown-pipeline.test.sh 341000
tests/fm-teardown-pool-nested.test.sh 566910
tests/fm-teardown-pool-pending.test.sh 245000
tests/fm-teardown-pool-rerun.test.sh 236000
tests/fm-teardown-pool.test.sh 358000
tests/fm-teardown-real-treehouse.test.sh 708
tests/fm-teardown-retained.test.sh 394731
tests/fm-teardown.test.sh 291000
tests/fm-test-fixture-cleanup.test.sh 9492
tests/fm-test-fixtures.test.sh 33117
tests/fm-test-isolation-proof.test.sh 5234
tests/fm-test-size-guard.test.sh 718
tests/fm-test-wait-until.test.sh 28019
tests/fm-timeout-lib.test.sh 33223
tests/fm-tool-update-check.test.sh 34509
tests/fm-trace-context-lib.test.sh 1123
tests/fm-turnend-foreign-owner-arm-fix.test.sh 8070
tests/fm-turnend-guard.test.sh 96183
tests/fm-typesafe-health.test.sh 7272
tests/fm-typesafe-key-source.test.sh 2189
tests/fm-update.test.sh 13942
tests/fm-vendor-auth-probe.test.sh 45036
tests/fm-voice-relay.test.sh 29850
tests/fm-wake-daemon-lifecycle-e2e.test.sh 10354
tests/fm-wake-drain-open-decisions-cursor.test.sh 127683
tests/fm-wake-drain-open-decisions.test.sh 7157
tests/fm-wake-drain-outcome-backstop.test.sh 27444
tests/fm-wake-drain-unread-status.test.sh 62916
tests/fm-wake-queue.test.sh 360070
tests/fm-watch-arm.test.sh 203266
tests/fm-watch-checkpoint.test.sh 48569
tests/fm-watch-github-accounting.test.sh 56944
tests/fm-watch-idle-reap.test.sh 205827
tests/fm-watch-open-loops.test.sh 1022987
tests/fm-watch-recovery-loop.test.sh 60440
tests/fm-watch-triage-waits-away.test.sh 106147
tests/fm-watch-triage-waits-declared.test.sh 581000
tests/fm-watch-triage-waits-pauses.test.sh 158943
tests/fm-watch-triage-waits-wedge.test.sh 654000
tests/fm-watch-triage-waits.test.sh 377990
tests/fm-watch-triage.test.sh 663463
tests/fm-watch-typesafe-health.test.sh 33015
tests/fm-watchdog-check.test.sh 50335
tests/fm-watcher-lock.test.sh 261153
tests/fm-work-progress.test.sh 178899
EOF
}

portable_family_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_family_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

# Measured real-Herdr suite durations (ms) from green run 46192544400
# fm-test-timing-herdr-{1,2,3}.json.
real_herdr_weight_hints() {
  cat <<'EOF'
tests/fm-spawn-acquisition-herdr-on-e2e.test.sh 655671
tests/fm-spawn-acquisition-herdr-e2e.test.sh 632425
tests/fm-backend-herdr-presentation-e2e.test.sh 518579
tests/fm-backend-herdr-recovery-lock-e2e.test.sh 131486
tests/fm-afk-inject-herdr-e2e.test.sh 59295
tests/fm-backend-herdr-launcher-workspace-e2e.test.sh 54153
tests/fm-afk-launch.test.sh 52033
tests/fm-backend-herdr-workspace-per-home-e2e.test.sh 25512
tests/fm-control-herdr-smoke.test.sh 15078
tests/fm-backend-autodetect-smoke.test.sh 12463
tests/fm-backend-herdr-prune-safety-e2e.test.sh 6581
tests/fm-backend-herdr-smoke.test.sh 4803
tests/fm-herdr-attached-viewer-live-e2e.test.sh 3114
tests/fm-backend-herdr-focus-flash-e2e.test.sh 2876
tests/fm-herdr-session-cleanup-e2e.test.sh 2704
tests/fm-backend-herdr-respawn-idem-e2e.test.sh 2482
tests/fm-backend-herdr-eventwait-smoke.test.sh 1912
tests/fm-backend-herdr-stale-active-tab-e2e.test.sh 1275
tests/fm-backend-herdr-agent-exit-shell-e2e.test.sh 387
EOF
}

# Family-pure slice allocation for portable-family-parallel shards. Because
# run_scripts executes distinct families in separate concurrent phases, mixing
# several families on one shard serializes them behind per-family barriers.
# When PORTABLE_FAMILY_PARALLEL_SHARDS >= number of non-empty families, each
# family gets one or more dedicated shards proportional to its measured
# three-abreast weight, and its scripts are LPT-packed across those shards.
# Falls back to whole-family LPT when fewer shards than families are configured.
portable_family_parallel_assignments() (
  set -o pipefail
  { portable_family_parallel_weight_hints || return 1; printf '%s\n' '--' || return 1; portable_serial_weight_hints || return 1; printf '%s\n' '--' || return 1; list_portable_family_parallel_with_family; } \
    | LC_ALL=C awk -F '\t' -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" -v shards="$PORTABLE_FAMILY_PARALLEL_SHARDS" '
        BEGIN { def = def + 0; shards = shards + 0 }
        $0 == "--" { section++; next }
        section < 2 {
          split($0, a, /[ \t]+/)
          if (a[1] != "" && !(a[1] in w)) w[a[1]] = a[2] + 0
          next
        }
        NF >= 2 {
          fam = $1; path = $2
          wt = (path in w) ? w[path] : def
          n++
          s_fam[n] = fam; s_path[n] = path; s_w[n] = wt
          if (!(fam in f_seen)) {
            f_seen[fam] = 1; nf++; f_name[nf] = fam
          }
          f_sum[fam] += wt
          f_cnt[fam]++
        }
        END {
          if (n == 0) exit 0
          # Sort families by (-f_sum, f_name)
          for (i = 2; i <= nf; i++) {
            kf = f_name[i]; j = i - 1
            while (j > 0 && (f_sum[f_name[j]] < f_sum[kf] || (f_sum[f_name[j]] == f_sum[kf] && f_name[j] > kf))) {
              f_name[j + 1] = f_name[j]; j--
            }
            f_name[j + 1] = kf
          }
          # Sort scripts by (-s_w, s_path)
          for (i = 2; i <= n; i++) {
            kw = s_w[i]; kp = s_path[i]; kf = s_fam[i]; j = i - 1
            while (j > 0 && (s_w[j] < kw || (s_w[j] == kw && s_path[j] > kp))) {
              s_w[j + 1] = s_w[j]; s_path[j + 1] = s_path[j]; s_fam[j + 1] = s_fam[j]; j--
            }
            s_w[j + 1] = kw; s_path[j + 1] = kp; s_fam[j + 1] = kf
          }
          if (shards >= nf) {
            used = nf
            for (f = 1; f <= nf; f++) alloc[f_name[f]] = 1
            while (used < shards) {
              best_f = ""; best_avg = -1
              for (f = 1; f <= nf; f++) {
                fn = f_name[f]
                if (alloc[fn] >= f_cnt[fn]) continue
                avg = f_sum[fn] / alloc[fn]
                if (best_f == "" || avg > best_avg) {
                  best_f = fn; best_avg = avg
                }
              }
              if (best_f == "") break
              alloc[best_f]++
              used++
            }
            offset = 0
            for (f = 1; f <= nf; f++) {
              fn = f_name[f]; k = alloc[fn]
              for (b = 1; b <= k; b++) { loads[b] = 0; counts[b] = 0 }
              for (i = 1; i <= n; i++) {
                if (s_fam[i] != fn) continue
                best = 1
                for (b = 2; b <= k; b++) {
                  if (loads[b] < loads[best] || (loads[b] == loads[best] && counts[b] < counts[best])) best = b
                }
                loads[best] += s_w[i]
                counts[best]++
                printf "%d\t%s\n", offset + best, s_path[i]
              }
              offset += k
            }
          } else {
            for (b = 1; b <= shards; b++) { loads[b] = 0; counts[b] = 0 }
            for (f = 1; f <= nf; f++) {
              fn = f_name[f]; best = 1
              for (b = 2; b <= shards; b++) {
                if (loads[b] < loads[best] || (loads[b] == loads[best] && counts[b] < counts[best])) best = b
              }
              fam_bin[fn] = best
              loads[best] += f_sum[fn]
              counts[best] += f_cnt[fn]
            }
            for (i = 1; i <= n; i++) printf "%d\t%s\n", fam_bin[s_fam[i]], s_path[i]
          }
        }
      '
)

real_herdr_assignments() (
  set -o pipefail
  { real_herdr_weight_hints || return 1; printf '%s\n' '--' || return 1; select_family_list real-herdr-gated; } \
    | awk -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
        $0 == "--" { scripts = 1; next }
        !scripts { if (NF && !($1 in w)) w[$1] = $2; next }
        NF { printf "%s\t%s\n", (($0 in w) ? w[$0] : def), $0 }
      ' \
    | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2 \
    | awk -F '\t' -v shards="$REAL_HERDR_SHARDS" '
        BEGIN { for (i = 1; i <= shards; i++) { loads[i] = 0; counts[i] = 0 } }
        {
          best = 1
          for (i = 2; i <= shards; i++)
            if (loads[i] < loads[best] || (loads[i] == loads[best] && counts[i] < counts[best])) best = i
          loads[best] += $1
          counts[best]++
          printf "%s\t%s\n", best, $2
        }
      '
)

select_family_list() {
  local want=$1 s base fam all
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "$want" ]; then
      printf '%s\n' "$s"
    fi
  done <<<"$all"
}

parse_sharded_lane_index() {  # <lane> <prefix> <configured-shards>
  local lane=$1 prefix=$2 configured=$3 spec index count
  spec=${lane#"$prefix"}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$configured" ]; then
    die "lane '$lane' asks for $count shards but this runner is configured for $configured (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$configured" ]; then
    die "lane '$lane' shard index is outside 1..$configured (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

# Longest-processing-time assignment of the serial remainder to
# PORTABLE_SERIAL_SHARDS bins, printing "<shard>\t<script>" for every script.
# Deterministic: candidates are ordered by hint descending then path, and ties
# between equally loaded bins always take the lowest bin index.
portable_serial_assignments() (
  # Keep pipeline failures visible without changing the caller's shell options.
  # Bash 3.2 builtin writes to an asynchronous pipe can fail with EINTR; let awk
  # own assignment output and require the complete producer to succeed.
  set -o pipefail
  { portable_serial_weight_hints || return 1; printf '%s\n' '--' || return 1; list_portable_serial; } \
    | awk -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
        $0 == "--" { scripts = 1; next }
        !scripts { if (NF && !($1 in w)) w[$1] = $2; next }
        NF { printf "%s\t%s\n", (($0 in w) ? w[$0] : def), $0 }
      ' \
    | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2 \
    | awk -F '\t' -v shards="$PORTABLE_SERIAL_SHARDS" '
        BEGIN { for (i = 1; i <= shards; i++) { loads[i] = 0; counts[i] = 0 } }
        {
          best = 1
          for (i = 2; i <= shards; i++)
            if (loads[i] < loads[best] || (loads[i] == loads[best] && counts[i] < counts[best])) best = i
          loads[best] += $1
          counts[best]++
          printf "%s\t%s\n", best, $2
        }
      '
)

# Parse "<k>of<n>" from a portable-serial shard lane and echo <k>, refusing when
# <n> disagrees with this script's configured count so a CI matrix built for a
# different shard count fails loudly instead of dropping tests.
portable_serial_shard_index() {
  local lane=$1 spec index count
  spec=${lane#portable-serial-}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' asks for $count portable serial shards but this runner is configured for $PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' shard index is outside 1..$PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

select_proven_isolated() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(list_proven_isolated)
}

select_lane() {
  local want=$1 s shard idx assignments found=0
  case "$want" in
    portable-parallel-1)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_1)
      ;;
    portable-parallel-2)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_parallel_2)
      ;;
    portable-family-parallel)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_family_parallel)
      ;;
    portable-family-parallel-*)
      shard=$(parse_sharded_lane_index "$want" "portable-family-parallel-" "$PORTABLE_FAMILY_PARALLEL_SHARDS")
      assignments=$(portable_family_parallel_assignments) \
        || die "could not generate complete portable family-parallel shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    portable-serial)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_serial)
      ;;
    portable-serial-*)
      # One separate-runner shard of the same remainder, still serial in itself.
      shard=$(portable_serial_shard_index "$want")
      assignments=$(portable_serial_assignments) \
        || die "could not generate complete portable serial shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    real-herdr-gated)
      select_family real-herdr-gated
      found=1
      ;;
    real-herdr-gated-*)
      shard=$(parse_sharded_lane_index "$want" "real-herdr-gated-" "$REAL_HERDR_SHARDS")
      assignments=$(real_herdr_assignments) \
        || die "could not generate complete real-herdr-gated shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    *)
      die "unknown lane '$want' (see --list-lanes)"
      ;;
  esac
  [ "$found" -eq 1 ] || die "lane '$want' selected no tests"
}

run_coverage_guard() {
  local tmp missing extra a b shard unhinted serial_total serial_ms serial_max_ms=0
  local serial_largest_ms serial_indivisible_ms=0 serial_over=
  local p1_ms p1_unhinted p2_ms p2_unhinted parallel_max_ms parallel_imbalance_ms
  local p1_makespan_ms p2_makespan_ms parallel_makespan_ms parallel_effective_jobs
  local -a saved_scripts=()
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-coverage.XXXXXX")

  all_repo_tests | LC_ALL=C sort -u >"$tmp/all"
  list_proven_isolated | LC_ALL=C sort -u >"$tmp/proven"
  list_portable_parallel_1 | LC_ALL=C sort -u >"$tmp/s1"
  list_portable_parallel_2 | LC_ALL=C sort -u >"$tmp/s2"

  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort | uniq -d >"$tmp/shard_dups"
  if [ -s "$tmp/shard_dups" ]; then
    log "coverage guard: portable parallel shards share scripts:"
    cat "$tmp/shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  cat "$tmp/s1" "$tmp/s2" | LC_ALL=C sort -u >"$tmp/shards_union"
  missing=$(comm -23 "$tmp/proven" "$tmp/shards_union" || true)
  extra=$(comm -13 "$tmp/proven" "$tmp/shards_union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable shards must equal the proven-isolated set"
    [ -z "$missing" ] || { log "missing from shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond proven:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Family-parallel, serial (whole lane and each CI shard), and Herdr shards
  # without disturbing a caller's selection.
  saved_scripts=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
  SCRIPTS=()
  select_lane portable-family-parallel
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/family_parallel"
  : >"$tmp/family_parallel_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_FAMILY_PARALLEL_SHARDS" ]; do
    SCRIPTS=()
    select_lane "portable-family-parallel-${shard}of${PORTABLE_FAMILY_PARALLEL_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: portable family-parallel shard $shard of $PORTABLE_FAMILY_PARALLEL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/family_parallel_shards_raw"
    shard=$((shard + 1))
  done

  SCRIPTS=()
  select_lane portable-serial
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/serial"
  : >"$tmp/serial_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    SCRIPTS=()
    select_lane "portable-serial-${shard}of${PORTABLE_SERIAL_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: portable serial shard $shard of $PORTABLE_SERIAL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/serial_shards_raw"
    read -r serial_ms serial_largest_ms <<<"$(printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | portable_serial_lane_weight)"
    [ "$serial_ms" -le "$serial_max_ms" ] || serial_max_ms=$serial_ms
    [ "$serial_largest_ms" -le "$serial_indivisible_ms" ] || serial_indivisible_ms=$serial_largest_ms
    # Only this shard's own largest script may carry it past the target.
    if [ -z "$serial_over" ] && [ "$serial_ms" -gt "$PORTABLE_SERIAL_MAX_WEIGHT_MS" ] \
      && [ "$serial_ms" -gt "$serial_largest_ms" ]; then
      serial_over="shard $shard of $PORTABLE_SERIAL_SHARDS packs ${serial_ms}ms above the ${PORTABLE_SERIAL_MAX_WEIGHT_MS}ms target and beyond its own largest script (${serial_largest_ms}ms)"
    fi
    shard=$((shard + 1))
  done
  SCRIPTS=()
  select_family real-herdr-gated
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/herdr"
  : >"$tmp/herdr_shards_raw"
  shard=1
  while [ "$shard" -le "$REAL_HERDR_SHARDS" ]; do
    SCRIPTS=()
    select_lane "real-herdr-gated-${shard}of${REAL_HERDR_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: real-herdr-gated shard $shard of $REAL_HERDR_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/herdr_shards_raw"
    shard=$((shard + 1))
  done
  SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")

  LC_ALL=C sort "$tmp/family_parallel_shards_raw" | uniq -d >"$tmp/family_parallel_shard_dups"
  if [ -s "$tmp/family_parallel_shard_dups" ]; then
    log "coverage guard: portable family-parallel shards share scripts:"
    cat "$tmp/family_parallel_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/family_parallel_shards_raw" >"$tmp/family_parallel_shards"
  missing=$(comm -23 "$tmp/family_parallel" "$tmp/family_parallel_shards" || true)
  extra=$(comm -13 "$tmp/family_parallel" "$tmp/family_parallel_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable family-parallel shards must equal the portable family-parallel lane"
    rm -rf "$tmp"
    return 1
  fi

  LC_ALL=C sort "$tmp/herdr_shards_raw" | uniq -d >"$tmp/herdr_shard_dups"
  if [ -s "$tmp/herdr_shard_dups" ]; then
    log "coverage guard: real-herdr-gated shards share scripts:"
    cat "$tmp/herdr_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/herdr_shards_raw" >"$tmp/herdr_shards"
  missing=$(comm -23 "$tmp/herdr" "$tmp/herdr_shards" || true)
  extra=$(comm -13 "$tmp/herdr" "$tmp/herdr_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: real-herdr-gated shards must equal the real-herdr-gated family"
    rm -rf "$tmp"
    return 1
  fi

  # Every serial script runs in exactly one CI shard: no duplicate work across
  # runners, and no script silently left out of the required lane.
  LC_ALL=C sort "$tmp/serial_shards_raw" | uniq -d >"$tmp/serial_shard_dups"
  if [ -s "$tmp/serial_shard_dups" ]; then
    log "coverage guard: portable serial shards share scripts:"
    cat "$tmp/serial_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/serial_shards_raw" >"$tmp/serial_shards"
  missing=$(comm -23 "$tmp/serial" "$tmp/serial_shards" || true)
  extra=$(comm -13 "$tmp/serial" "$tmp/serial_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable serial shards must equal the portable serial lane"
    [ -z "$missing" ] || { log "missing from serial shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond serial lane:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  for pair in "shards_union:family_parallel" "shards_union:serial" "shards_union:herdr" \
              "family_parallel:serial" "family_parallel:herdr" "serial:herdr"; do
    a=${pair%%:*}
    b=${pair#*:}
    comm -12 "$tmp/$a" "$tmp/$b" >"$tmp/overlap"
    if [ -s "$tmp/overlap" ]; then
      log "coverage guard: overlap between $a and $b:"
      cat "$tmp/overlap" >&2
      rm -rf "$tmp"
      return 1
    fi
  done

  cat "$tmp/shards_union" "$tmp/family_parallel" "$tmp/serial" "$tmp/herdr" | LC_ALL=C sort >"$tmp/union_raw"
  uniq -d "$tmp/union_raw" >"$tmp/union_dups"
  if [ -s "$tmp/union_dups" ]; then
    log "coverage guard: duplicate scripts across lanes:"
    cat "$tmp/union_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/union_raw" >"$tmp/union"
  missing=$(comm -23 "$tmp/all" "$tmp/union" || true)
  extra=$(comm -13 "$tmp/all" "$tmp/union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: union of portable shards + portable serial + Herdr must equal tests/*.test.sh"
    [ -z "$missing" ] || { log "missing from union:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond inventory:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Hint drift is what makes a balanced-looking partition run unbalanced: the
  # shards are packed from hints, so every unmeasured script is balanced on a
  # guess and enough of them let one shard reach its CI job cap while another
  # runner sits idle. Bound the unmeasured share here rather than waiting for a
  # shard to time out.
  portable_serial_unhinted >"$tmp/unhinted"
  unhinted=$(wc -l <"$tmp/unhinted" | tr -d ' ')
  serial_total=$(wc -l <"$tmp/serial" | tr -d ' ')
  if [ "$serial_total" -gt 0 ] &&
    [ "$((unhinted * 100))" -gt "$((serial_total * PORTABLE_SERIAL_MAX_UNHINTED_PERCENT))" ]; then
    log "coverage guard: $unhinted of $serial_total portable serial scripts have no measured duration hint (max ${PORTABLE_SERIAL_MAX_UNHINTED_PERCENT}%)"
    log "refresh the hints from a green run's timing artifacts: docs/fm-test-portable-shards.md"
    cat "$tmp/unhinted" >&2
    rm -rf "$tmp"
    return 1
  fi

  if [ -n "$serial_over" ]; then
    log "coverage guard: portable serial $serial_over, so the excess is packing"
    log "refresh CI hints and rebalance or add shards; do not raise the job timeout: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  if [ -x "$ROOT/bin/fm-test-isolation-proof.sh" ]; then
    "$ROOT/bin/fm-test-isolation-proof.sh" --list | LC_ALL=C sort -u >"$tmp/proof_list"
    if ! cmp -s "$tmp/proven" "$tmp/proof_list"; then
      log "coverage guard: embedded proven-isolated set diverges from bin/fm-test-isolation-proof.sh --list"
      comm -3 "$tmp/proven" "$tmp/proof_list" >&2 || true
      rm -rf "$tmp"
      return 1
    fi
  fi

  # Keep these estimates derived from the membership and hint owners; see the
  # header for the distinction between packed weights and measured job time.
  read -r p1_ms p1_unhinted <<<"$(list_portable_parallel_1 | portable_parallel_lane_weight)"
  read -r p2_ms p2_unhinted <<<"$(list_portable_parallel_2 | portable_parallel_lane_weight)"
  parallel_max_ms=$p1_ms
  [ "$p2_ms" -le "$parallel_max_ms" ] || parallel_max_ms=$p2_ms
  parallel_imbalance_ms=$((p1_ms - p2_ms))
  [ "$parallel_imbalance_ms" -ge 0 ] || parallel_imbalance_ms=$((-parallel_imbalance_ms))

  # The serial target bounds a shard's hinted work. A parallel job runs several
  # scripts beside each other, so its bound is a modeled makespan at the job
  # count CI passes: without this the lanes carrying the proven set had no
  # packing bound, only their job timeouts. The model packs
  # min(PORTABLE_PARALLEL_JOBS, PORTABLE_PARALLEL_EFFECTIVE_JOBS) bins.
  parallel_effective_jobs=$(portable_parallel_effective_jobs "$PORTABLE_PARALLEL_JOBS")
  read -r p1_makespan_ms _ <<<"$(list_portable_parallel_1 | portable_parallel_lane_makespan "$parallel_effective_jobs")"
  read -r p2_makespan_ms _ <<<"$(list_portable_parallel_2 | portable_parallel_lane_makespan "$parallel_effective_jobs")"
  parallel_makespan_ms=$p1_makespan_ms
  [ "$p2_makespan_ms" -le "$parallel_makespan_ms" ] || parallel_makespan_ms=$p2_makespan_ms
  if [ "$parallel_makespan_ms" -gt "$PORTABLE_PARALLEL_MAX_MSPAN_MS" ]; then
    log "coverage guard: portable parallel shard models a ${parallel_makespan_ms}ms makespan packed into ${parallel_effective_jobs} bins, above the ${PORTABLE_PARALLEL_MAX_MSPAN_MS}ms budget"
    log "move the heaviest member to the lighter lane, split the lane, or refresh the hints from CI measurements; a higher --jobs does not change the model: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  printf 'FM_TEST_COVERAGE ok total=%s parallel=%s parallel_max_ms=%s parallel_imbalance_ms=%s parallel_unhinted=%s parallel_jobs=%s parallel_effective_jobs=%s parallel_makespan_ms=%s parallel_budget_ms=%s family_parallel=%s family_parallel_shards=%s family_parallel_jobs=%s serial=%s serial_shards=%s serial_unhinted=%s serial_max_ms=%s serial_budget_ms=%s serial_indivisible_ms=%s herdr=%s herdr_shards=%s\n' \
    "$(wc -l <"$tmp/all" | tr -d ' ')" \
    "$(wc -l <"$tmp/shards_union" | tr -d ' ')" \
    "$parallel_max_ms" \
    "$parallel_imbalance_ms" \
    "$((p1_unhinted + p2_unhinted))" \
    "$PORTABLE_PARALLEL_JOBS" \
    "$parallel_effective_jobs" \
    "$parallel_makespan_ms" \
    "$PORTABLE_PARALLEL_MAX_MSPAN_MS" \
    "$(wc -l <"$tmp/family_parallel" | tr -d ' ')" \
    "$PORTABLE_FAMILY_PARALLEL_SHARDS" \
    "$PORTABLE_FAMILY_PARALLEL_JOBS" \
    "$(wc -l <"$tmp/serial" | tr -d ' ')" \
    "$PORTABLE_SERIAL_SHARDS" \
    "$unhinted" \
    "$serial_max_ms" \
    "$PORTABLE_SERIAL_MAX_WEIGHT_MS" \
    "$serial_indivisible_ms" \
    "$(wc -l <"$tmp/herdr" | tr -d ' ')" \
    "$REAL_HERDR_SHARDS"
  rm -rf "$tmp"
  return 0
}

aggregate_timing_json() {
  local out=$1
  shift
  [ "$#" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  command -v python3 >/dev/null 2>&1 || die "--aggregate-json requires python3"
  python3 - "$out" "$@" <<'PY'
import json, sys
from pathlib import Path

out = Path(sys.argv[1])
inputs = [Path(p) for p in sys.argv[2:]]
lanes = []
all_scripts = []
failed = 0
skipped = 0
total = 0
wall_ms = 0
for path in inputs:
    doc = json.loads(path.read_text(encoding="utf-8"))
    summary = doc.get("summary") or {}
    lane = {
        "path": str(path),
        "run_id": doc.get("run_id"),
        "selection": doc.get("selection"),
        "started_at": doc.get("started_at"),
        "finished_at": doc.get("finished_at"),
        "summary": summary,
    }
    lanes.append(lane)
    total += int(summary.get("total") or 0)
    failed += int(summary.get("failed") or 0)
    skipped += int(summary.get("skipped_gate") or 0)
    wall_ms = max(wall_ms, int(summary.get("duration_ms") or 0))
    for s in doc.get("scripts") or []:
        row = dict(s)
        row["lane_selection"] = doc.get("selection")
        row["lane_run_id"] = doc.get("run_id")
        all_scripts.append(row)

all_scripts.sort(key=lambda s: (-int(s.get("duration_ms") or 0), s.get("path") or ""))
agg = {
    "kind": "aggregate",
    "lanes": lanes,
    "summary": {
        "lanes": len(lanes),
        "total": total,
        "failed": failed,
        "skipped_gate": skipped,
        "critical_path_duration_ms": wall_ms,
    },
    "scripts": all_scripts,
    "slowest": all_scripts[:15],
}
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps(agg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"FM_TEST_AGGREGATE lanes={len(lanes)} total={total} failed={failed} skipped_gate={skipped} critical_path_duration_ms={wall_ms}")
PY
}

all_repo_tests() {
  # Deterministic lexical order (same as bash glob expansion under LC_ALL=C).
  local f
  # shellcheck disable=SC2035
  for f in tests/*.test.sh; do
    [ -f "$f" ] || continue
    printf '%s\n' "$f" || return 1
  done | LC_ALL=C sort
}

normalize_script_path() {
  local p=$1
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    tests/*|./tests/*)
      p=${p#./}
      printf '%s\n' "$p"
      ;;
    *.test.sh)
      if [ -f "tests/$p" ]; then
        printf 'tests/%s\n' "$p"
      else
        printf '%s\n' "$p"
      fi
      ;;
    *)
      printf '%s\n' "$p"
      ;;
  esac
}

# Append unique relative-or-absolute script paths to SCRIPTS. A script added here is named directly, so it is no
# longer inherited-only (INHERITED_SCRIPTS, add_inherited_script below).
add_script() {
  local p existing
  local -a kept=()
  p=$(normalize_script_path "$1")
  for existing in "${INHERITED_SCRIPTS[@]+"${INHERITED_SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] || kept+=("$existing")
  done
  INHERITED_SCRIPTS=("${kept[@]+"${kept[@]}"}")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
}

# script_is_inherited_only <path>: <path> entered the selection only through add_inherited_script.
script_is_inherited_only() {  # <path>
  local existing
  for existing in "${INHERITED_SCRIPTS[@]+"${INHERITED_SCRIPTS[@]}"}"; do
    [ "$existing" = "$1" ] && return 0
  done
  return 1
}

select_all() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(all_repo_tests)
}

# moved_cases_script <basename>: the script that holds cases moved out of <basename> into the real-treehouse family,
# where only an installed Treehouse runs them. The one owner of that pairing: --family and --changed select the moved
# script wherever they select the script its cases came from, so a selection that ran a case before the move still runs
# it. Lanes keep each script in its own family's lane only, so CI still runs every script once.
moved_cases_script() {  # <basename>
  case "$1" in
    fm-spawn-pool-base-freshen.test.sh) printf '%s\n' fm-spawn-real-treehouse.test.sh ;;
    fm-spawn-acquisition-cleanup.test.sh) printf '%s\n' fm-spawn-acquisition-real-treehouse.test.sh ;;
    fm-control-relaunch-backends.test.sh) printf '%s\n' fm-control-relaunch-real-treehouse.test.sh ;;
    fm-teardown-pool.test.sh) printf '%s\n' fm-teardown-pool-real-treehouse.test.sh ;;
  esac
}

# add_inherited_script <path>: add <path> to SCRIPTS as inherited-only (if not already selected), so under an explicit
# --jobs it runs in the serial phase after every concurrent phase instead of being refused. A later add_script call
# promotes it to directly selected. Two routes call it: add_script_with_moved_cases, and select_changed for a
# real-treehouse script that a former owner's changed path selects through its family.
add_inherited_script() {  # <path>
  local p existing
  [ "$NO_INHERITED" -eq 0 ] || return 0
  p=$(normalize_script_path "$1")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
  INHERITED_SCRIPTS+=("$p")
}

# add_script_with_moved_cases <path>: add_script, plus the script holding any cases moved out of <path>. A moved script
# not otherwise selected is recorded in INHERITED_SCRIPTS: under an explicit --jobs it is not refused for lacking a
# concurrency proof, because the caller did not name it; it runs in the serial phase after every concurrent phase.
add_script_with_moved_cases() {  # <path>
  local moved
  add_script "$1"
  moved=$(moved_cases_script "$(basename "$1")")
  [ -n "$moved" ] && [ -f "tests/$moved" ] || return 0
  add_inherited_script "tests/$moved"
}

select_family() {
  local want=$1 s base fam found=0
  [ -n "$want" ] || die "--family requires a name"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=$(basename "$s")
    fam=$(family_for_basename "$base")
    if [ "$fam" = "$want" ]; then
      add_script_with_moved_cases "$s"
      found=1
    fi
  done < <(all_repo_tests)
  [ "$found" -eq 1 ] || die "no tests mapped to family '$want'"
}

# test_source_edges: one "E<TAB><file><TAB>tests/<name>.sh" line for each `.` or `source` line of a tests/*.sh file,
# naming the last <name>.sh on that line.
test_source_edges() {
  # shellcheck disable=SC2035
  grep -HE '^[[:space:]]*(\.|source)[[:space:]]' tests/*.sh 2>/dev/null | awk '{
    file = substr($0, 1, index($0, ":") - 1); rest = substr($0, index($0, ":") + 1)
    name = ""
    while (match(rest, /[A-Za-z0-9._-]+\.sh/)) { name = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH) }
    if (name != "") print "E\t" file "\ttests/" name
  }'
}

# tests_naming <needle>...: the tests/*.test.sh scripts that name a needle, in their own text or through a tests/*.sh
# helper. Two rules follow helpers. Rule 1, by name: a tests/*-helpers.sh file whose text names a needle, comment lines
# included, adds its own basename as a needle, repeated until no helper is added; every test that names any needle
# is selected, so a test whose comment or source line names the helper is reached. Rule 2, by source edge: a sourced
# file (a `.` or `source` line naming <name>.sh) for which tests/<name>.sh exists, whose code lines (comment lines are
# not read) name a needle, selects every test that sources it, followed through helpers that source further helpers.
# Neither rule follows the base library - tests/lib.sh and every helper it sources: every test loads it, so a
# reference there would select the complete suite, which this map never does; a change to a base file itself is
# selected by its own arm below.
tests_naming() {  # <needle>...
  local needle f h edges base_libs seen=' ' grown=1
  local -a needles=() helpers=()
  for needle in "$@"; do needles+=(-e "$needle"); done
  edges=$(test_source_edges)
  base_libs=$(printf '%s\n' "$edges" | awk -F'\t' '
    $1 == "E" { from[++n] = $2; to[n] = $3 }
    END {
      base["tests/lib.sh"] = 1
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= n; i++) if (base[from[i]] && !base[to[i]]) { base[to[i]] = 1; changed = 1 }
      }
      for (f in base) if (base[f]) print f
    }')
  while [ "$grown" -eq 1 ]; do
    grown=0
    for h in tests/*-helpers.sh; do
      [ -f "$h" ] || continue
      case $'\n'"$base_libs"$'\n' in *$'\n'"$h"$'\n'*) continue ;; esac
      case $seen in *" $h "*) continue ;; esac
      if grep -Fq "${needles[@]}" "$h"; then
        needles+=(-e "${h##*/}")
        seen="$seen$h "
        grown=1
      fi
    done
  done
  # shellcheck disable=SC2035
  for f in tests/*.sh; do
    case "$f" in *.test.sh) ;; *) [ -f "$f" ] && helpers+=("$f") ;; esac
  done
  {
    # shellcheck disable=SC2035
    for f in tests/*.sh; do [ -f "$f" ] && printf 'F\t%s\n' "$f"; done
    printf '%s\n' "$base_libs" | awk 'NF { print "B\t" $0 }'
    # shellcheck disable=SC2035
    grep -lF "${needles[@]}" tests/*.test.sh 2>/dev/null | awk '{ print "M\t" $0 }'
    if [ "${#helpers[@]}" -gt 0 ]; then
      FM_TESTS_NAMING_NEEDLES=$(printf '%s\n' "$@") awk '
        BEGIN { count = split(ENVIRON["FM_TESTS_NAMING_NEEDLES"], needle, "\n") }
        /^[[:space:]]*#/ { next }
        { for (i = 1; i <= count; i++) if (needle[i] != "" && index($0, needle[i])) { print "M\t" FILENAME; nextfile } }
      ' "${helpers[@]}" 2>/dev/null
    fi
    printf '%s\n' "$edges"
  } | awk -F'\t' '
    $1 == "F" { exists[$2] = 1; next }
    $1 == "B" { base[$2] = 1; next }
    $1 == "M" { named[$2] = 1; next }
    $1 == "E" { from[++edges] = $2; to[edges] = $3 }
    END {
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= edges; i++) if (exists[to[i]] && !base[to[i]] && named[to[i]] && !named[from[i]]) { named[from[i]] = 1; changed = 1 }
      }
      for (f in named) if (f ~ /\.test\.sh$/) print f
    }' | LC_ALL=C sort
}

families_for_test_reference() {  # <needle>...
  local s
  local found=0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    family_for_basename "$(basename "$s")"
    found=1
  done < <(tests_naming "$@")
  [ "$found" -eq 1 ]
}

# Tests that name <needle>, selected as individual scripts rather than widened
# to each referencing test's whole family. A direct reference is per-script
# evidence, so it selects per script: one real-Herdr E2E sourcing a shared
# helper must not drag in every other script of that expensive family.
scripts_for_test_reference() {
  local needle=$1 s
  local found=0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    printf '__script__:%s\n' "$(basename "$s")"
    found=1
  done < <(tests_naming "$needle")
  [ "$found" -eq 1 ]
}

# Retirement tests listed in docs/guards/retired.json that name <needle>,
# selected per script. Reading the changelog keeps retired guard ids out of
# this file, where bin/fm_guard_audit.py would count them as resurrected.
retirement_tests_for_reference() {
  local needle=$1 t
  local found=0
  [ -f docs/guards/retired.json ] || return 1
  while IFS= read -r t; do
    if [ -f "$t" ] && grep -Fq "$needle" "$t"; then
      printf '__script__:%s\n' "$(basename "$t")"
      found=1
    fi
  done < <(sed -nE 's/.*"retirement_test": *"([^"]+)".*/\1/p' docs/guards/retired.json | LC_ALL=C sort -u)
  [ "$found" -eq 1 ]
}

# bin/ scripts other than <needle> itself that name <needle>.
bin_consumers_of() {
  local needle=$1 b
  for b in bin/*.sh bin/backends/*.sh; do
    [ -f "$b" ] || continue
    [ "$(basename "$b")" = "$needle" ] || ! grep -Fq "$needle" "$b" || printf '%s\n' "$b"
  done
}

# An unmapped bin/ path has no curated family of its own. Its blast radius is
# the tests that name it, plus the curated families of the bin/ scripts that
# consume it. Direct test references resolve per script (above) while consumer
# scripts resolve back through the curated map, so genuine family-level
# coupling a maintainer recorded is preserved while an incidental single-script
# reference no longer selects that script's whole family.
BIN_FALLBACK_DEPTH=0
families_for_unmapped_bin() {
  local path=$1 needle consumer out found=0
  needle=$(basename "$path")
  if out=$(scripts_for_test_reference "$needle"); then
    printf '%s\n' "$out"
    found=1
  fi
  if [ "$BIN_FALLBACK_DEPTH" -lt 2 ]; then
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH + 1))
    while IFS= read -r consumer; do
      [ -n "$consumer" ] || continue
      out=$(families_for_changed_path "$consumer" | grep -v '^__unmapped__:' || true)
      if [ -n "$out" ]; then
        printf '%s\n' "$out"
        found=1
      fi
    done < <(bin_consumers_of "$needle")
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH - 1))
  fi
  [ "$found" -eq 1 ]
}

# Conservative path → family map. Over-selects rather than under-selects.
# Never expands to the complete suite.
families_for_changed_path() {
  local path=$1 fixture_ref
  case "$path" in
    tests/fm-backend-herdr-eventwait.test.py)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    tests/omp_wake_turns.py)
      printf '%s\n' "__script__:fm-omp-wake-turns.test.sh"
      printf '%s\n' "__script__:fm-omp-stale-wake-live-e2e.test.sh"
      ;;
    tests/fm-jev-guard-native-assert.py|tests/fm-jev-guard-native-fixture.py)
      printf '%s\n' "__script__:fm-jev-guard-omp-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-jev-guard-claude-live-e2e.test.sh"
      ;;
    tests/fm-git-hook-carrier-live-provider.py)
      printf '%s\n' "__script__:fm-git-hook-carrier-live-e2e.test.sh"
      ;;
    bin/fm-tier1-reap.sh)
      printf '%s\n' "__script__:fm-tier1-reap.test.sh"
      ;;
    tests/*.test.sh)
      # A single test file change selects only that script via basename family
      # resolution in the caller; emit a marker family of __script__
      printf '%s\n' "__script__:$(basename "$path")"
      ;;
    bin/ten-levels/src/core/*|bin/ten-levels/src/levels/level05/*|bin/ten-levels/tests/level05.test.ts)
      # The vendored core client and Level 5 routers (see SOURCE.md there) back
      # both the jev-guard and the typed dispatch resolver.
      printf '%s\n' "__script__:fm-jev-guard.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/ten-levels/*)
      # Vendored upstream jev-guard (see SOURCE.md there) and its Firstmate
      # report.ts are exercised through the jev-guard behavior suite; report.ts
      # also owns the audit row, which only the offline audit suite asserts.
      # Retirement tests that drive the installed guard through these files
      # prove its retired decision points stay gone.
      printf '%s\n' "__script__:fm-jev-guard.test.sh"
      printf '%s\n' "__script__:fm-jev-guard-audit.test.sh"
      retirement_tests_for_reference 'bin/ten-levels/' || true
      ;;
    tests/fm-pi-watch-loader-live.test.mjs)
      printf '%s\n' __script__:fm-pi-watch-loader-live.test.sh
      ;;
    tests/watch-lifecycle-expiry.mjs)
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      ;;
    bin/fm-open-loops-validate-lib.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    bin/fm-test-size-guard.sh|docs/guards/test-file-line-budget.tsv)
      printf '%s\n' __script__:fm-test-size-guard.test.sh
      ;;
    .omp/*)
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-extensions.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      families_for_test_reference "$path" || true
      ;;
    bin/fm-slack*|bin/fm_slack*.py)
      printf '%s\n' __script__:fm-slack-watch.test.sh
      printf '%s\n' __script__:fm-slack-watch-edge.test.sh
      printf '%s\n' __script__:fm-slack-watch-intake.test.sh
      printf '%s\n' __script__:fm-slack-intake-unchanged.test.sh
      printf '%s\n' __script__:fm-slack-secret-scan.test.sh
      printf '%s\n' __script__:fm-slack-deadline.test.sh
      printf '%s\n' __script__:fm-slack-reply.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      if [ -e "$path" ]; then
        families_for_unmapped_bin "$path" || true
      fi
      ;;
    tests/assets/gh-http-shim.sh)
      # The HTTP-faithful gh double behind fm_gh_http_shim.
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-test-run.sh)
      # Deliberately the WHOLE family, not just the two contract tests. This
      # runner executes every pure-contract-unit script, so a change to it is
      # only proven by running them: its own contract test passing says the
      # runner's logic is right, not that the suite it drives still runs.
      printf '%s\n' pure-contract-unit
      # Only this script wraps each suite in run_script_bounded's fixture Git
      # isolation, and only a standalone-family script proves it.
      printf '%s\n' "__script__:fm-test-fixtures.test.sh"
      ;;
    bin/fm-test-isolation-proof.sh)
      # Same reason as the runner above: the proof drives every
      # pure-contract-unit script. It runs each candidate directly, never
      # through run_script_bounded, so it cannot regress fixture Git isolation.
      printf '%s\n' pure-contract-unit
      ;;
    bin/backends/herdr*|bin/fm-herdr-lab.sh|tests/herdr-test-safety.sh|tests/herdr-client-pair-fixture.sh)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-herdr-session-cleanup.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/zellij*|tests/zellij-test-safety.sh)
      printf '%s\n' zellij
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/cmux*|tests/cmux-test-safety.sh)
      printf '%s\n' cmux
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/orca*|bin/backends/tmux.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' orca
      ;;
    bin/fm-backend.sh|bin/fm-backend-hometag-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-agent-process-lib.sh)
      # The shared harness-process classifier feeds both the tmux and Herdr
      # liveness verdicts, so a change to it is proven by both backends' suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' real-herdr-gated
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-status-record-lib.sh|bin/fm-status-decision-lib.sh|\
    bin/fm-status-event-lib.sh|bin/fm-status-wake-lib.sh|bin/fm-status-io-lib.sh|bin/fm-file-identity-lib.sh|bin/fm-utc-lib.sh|\
    bin/fm-status-cap-lib.sh|bin/fm-status-cap-guard.sh|bin/fm-status-append.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' standalone
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      printf '%s\n' afk
      printf '%s\n' watcher-wake-lock
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pr-forge
      printf '%s\n' snapshot-bearings
      printf '%s\n' "__script__:fm-afk-pi-herdr-return-e2e.test.sh"
      printf '%s\n' "__script__:fm-backend-orca.test.sh"
      printf '%s\n' "__script__:fm-backend-zellij.test.sh"
      printf '%s\n' "__script__:fm-stat-shadowing.test.sh"
      if [ "$path" = bin/fm-utc-lib.sh ]; then
        printf '%s\n' "__script__:fm-afk-launch.test.sh"
      fi
      ;;
    bin/fm-open-loops.sh|bin/fm_open_loops.py)
      printf '%s\n' "__script__:fm-open-loops-nm-activity.test.sh"
      printf '%s\n' "__script__:fm-open-loops-steer-result.test.sh"
      printf '%s\n' "__script__:fm-open-loops-episodes.test.sh"
      printf '%s\n' "__script__:fm-open-loops.test.sh"
      printf '%s\n' "__script__:fm-open-loops-silence.test.sh"
      printf '%s\n' "__script__:fm-open-loops-inbox.test.sh"
      printf '%s\n' "__script__:fm-open-loops-drain.test.sh"
      printf '%s\n' "__script__:fm-open-loops-batch.test.sh"
      printf '%s\n' "__script__:fm-open-loops-delivery.test.sh"
      printf '%s\n' "__script__:fm-watch-open-loops.test.sh"
      ;;
    bin/fm-gh-rest.sh)
      # The conditional-read helper serves every REST reader.
      printf '%s\n' "__script__:fm-gh-rest.test.sh"
      printf '%s\n' "__script__:fm-open-loops.test.sh"
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-watch*|bin/fm-wake*|bin/fm-inactive-reconcile.sh|\
    bin/fm-classify-lib.sh|bin/fm-daemon*|bin/fm-turnend-guard*|bin/fm-guard.sh|bin/fm-supervision-lib.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    bin/fm-afk*)
      printf '%s\n' afk
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-supervision-host.sh|bin/fm-supervision-engine-lib.sh|\
    bin/fm-branch-report.sh|bin/fm-branch-dispatch.mjs)
      # The supervision host and its parts: its own suite and live guard, plus
      # the Claude Stop hook that runs it.
      printf '%s\n' afk
      printf '%s\n' "__script__:fm-claude-stop-autoarm.test.sh"
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-supervisor-target-lib.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' real-herdr-gated
      printf '%s\n' live-harness-optin
      printf '%s\n' afk
      ;;
    bin/fm-startup-memory-budget.sh|bin/fm-startup-memory-budget-lib.sh)
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-config-inherit-lib.sh|bin/fm-remote-inherit-push.sh|bin/fm-config-push.sh)
      printf '%s\n' secondmate
      printf '%s\n' "__script__:fm-model-index.test.sh"
      ;;
    bin/fm-secondmate*|bin/fm-remote*|bin/fm-on.sh|bin/fm-home-seed.sh|\
    bin/fm-backlog-handoff.sh|bin/fm-backlog-receive.sh|bin/fm-procevent-remote-reply.sh|\
    bin/fm-shared*|\
    bin/fm-stow-cascade.sh)
      printf '%s\n' secondmate
      ;;
    bin/fm-session-start.sh|bin/fm-fleet-sync.sh|\
    bin/fm-sessionstart-nudge.sh|bin/fm-startup-network.sh|bin/fm-tangle*|bin/fm-update.sh|\
    bin/fm-gate-refuse*|bin/fm-lock*)
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-bootstrap.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-brief.test.sh"
      ;;
    bin/fm-dispatch-capacity*)
      printf '%s\n' "__script__:fm-dispatch-capacity.test.sh"
      printf '%s\n' "__script__:fm-review-agent-select.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-omp-harness.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-recovery.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-backends.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-real-treehouse.test.sh"
      printf '%s\n' "__script__:fm-session-end-relaunch.test.sh"
      ;;
    bin/fm-quota-axi-lib.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      printf '%s\n' "__script__:fm-review-agent-select.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/fm-procevent-quota.sh)
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-github-accounting.py|tests/fm-github-accounting.behavior.test.py)
      printf '%s\n' "__script__:fm-github-accounting.test.sh"
      printf '%s\n' "__script__:fm-watch-github-accounting.test.sh"
      ;;
    bin/fm-proc-guard.*|bin/fm-procevent-proc.sh|tests/fm-proc-guard.behavior.test.py)
      printf '%s\n' "__script__:fm-proc-guard.test.sh"
      printf '%s\n' "__script__:fm-procevent-proc.test.sh"
      ;;
    bin/fm-quota-choose.sh)
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-review-agent-select.sh)
      printf '%s\n' "__script__:fm-review-agent-select.test.sh"
      ;;
    bin/fm-dispatch-project.py)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-brief.test.sh"
      printf '%s\n' "__script__:fm-bootstrap.test.sh"
      ;;
    bin/fm-dispatch-resolve.sh|bin/fm-dispatch-level5.ts)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/fm-typesafe-lib.sh)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      printf '%s\n' "__script__:fm-typesafe-key-source.test.sh"
      printf '%s\n' "__script__:fm-typesafe-health.test.sh"
      ;;
    bin/fm-typesafe-health.sh)
      printf '%s\n' "__script__:fm-typesafe-health.test.sh"
      printf '%s\n' "__script__:fm-watch-typesafe-health.test.sh"
      ;;
    bin/fm-skill-pick.sh|bin/fm-skill-pick.mjs|\
    .agents/skills/hyper-jev/templates/starter/src/core/*.ts)
      # The picker imports the vendored hyper-jev client unchanged.
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    bin/fm-model-index.sh)
      printf '%s\n' "__script__:fm-model-index.test.sh"
      printf '%s\n' "__script__:fm-model-index-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-spawn-dispatch-profile.test.sh"
      printf '%s\n' "__script__:fm-worker-account.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-recovery.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-backends.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-real-treehouse.test.sh"
      printf '%s\n' "__script__:fm-review-agent-select.test.sh"
      printf '%s\n' session-bootstrap
      ;;
    .dsh/fm-primary.mjs|bin/fm-dsh-primary.sh|bin/fm-dsh.py|bin/fm-dsh-lib.sh)
      printf '%s\n' __script__:fm-dsh-primary.test.sh
      printf '%s\n' __script__:fm-dsh-harness.test.sh
      printf '%s\n' __script__:fm-dsh-spawn.test.sh
      printf '%s\n' __script__:fm-dsh-primary-live-e2e.test.sh
      printf '%s\n' __script__:fm-dsh-live-e2e.test.sh
      ;;
    bin/fm-env-lib.sh)
      # The one .env accessor, sourced by bin/fm-x-lib.sh (Relay token) and
      # bin/fm-typesafe-lib.sh (dispatch and skill-pick TypeSafe and OpenRouter keys).
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    .pi/extensions/fm-branch-supervision.ts|.pi/extensions/lib/fm-async-exec.ts|\
    .pi/extensions/lib/fm-branch-dispatch.ts|.pi/extensions/lib/fm-native-contract.ts)
      # The portable suites that actually load these files, named one by one.
      # Left unmapped, a Pi extension library resolves through the reference
      # scan, which widens to each referencing suite's WHOLE family - and
      # these suites sit in four different families, so that pulls in dozens
      # of suites with nothing to do with Pi.
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' __script__:fm-supervision-host.test.sh
      printf '%s\n' __script__:fm-supervision-host-hook.test.sh
      # Whether an arriving outcome still lets the captain type is a fact only
      # a real Pi TUI can answer, so the live guards are selected too.
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-watch-lifecycle.ts)
      # The primary watcher extensions' shared lifecycle record and instance
      # registry: the suites that load either watcher extension, plus the Pi
      # typecheck and the live guards that load the real harness.
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-operational-input.ts)
      # The same rule for the operational-input library, whose reach is wider:
      # every Pi extension that classifies or encodes operational text.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-turnend-guard.test.sh
      printf '%s\n' __script__:fm-sessionstart-nudge.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .claude/mods/firstmate-calm/*|.pi/extensions/lib/fm-calm-working-ship.ts|\
    .pi/extensions/lib/fm-calm-working-ship-sprite.ts)
      # The Claude Code Calm mod and the sprite core it shares with the Pi Calm
      # extension: the portable Node checks, the Pi suites that draw the shared
      # sprite, the Pi typecheck, and the Claude-dependent guards.
      printf '%s\n' __script__:fm-calm-claude-mod.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-sessionstart-run.sh|.claude/settings.json|.codex/hooks.json|\
    .pi/extensions/fm-primary-turnend-guard.ts)
      # The run tier's two harness-supplied facts (source vocabulary and
      # context-reset stdout injection) only show up against a real harness.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' session-bootstrap
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-extension.mjs|bin/fm-extension.sh|docs/examples/process-event-extension/*)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      ;;
    bin/fm-procevent.sh|bin/fm-procevent-lib.sh|bin/fm-procevent-extension-capture.pl)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent.test.sh
      printf '%s\n' __script__:fm-procevent-when.test.sh
      printf '%s\n' __script__:fm-remote-reply.test.sh
      ;;
    bin/fm-duration.py|bin/fm-duration-lib.sh|bin/fm-duration-existing-limits.tsv)
      printf '%s\n' __script__:fm-cpu-pass.test.sh
      printf '%s\n' __script__:fm-duration.test.sh
      printf '%s\n' __script__:fm-test-wait-until.test.sh
      printf '%s\n' __script__:fm-timeout-lib.test.sh
      printf '%s\n' __script__:fm-lint.test.sh
      printf '%s\n' __script__:fm-lint-policy.test.sh
      printf '%s\n' __script__:fm-lint-slots.test.sh
      printf '%s\n' __script__:fm-lint-report.test.sh
      printf '%s\n' __script__:fm-test-run.test.sh
      printf '%s\n' __script__:fm-test-run-moved-treehouse.test.sh
      ;;
    bin/fm-timeout-lib.sh)
      # The shared hard bound: session start's runtime bound, the fleet/bearings
      # snapshots, the vendor auth probe, the stow cascade's per-home step, and
      # the wedge detector's worktree write probe all depend on it.
      printf '%s\n' session-bootstrap
      printf '%s\n' snapshot-bearings
      printf '%s\n' pure-contract-unit
      printf '%s\n' secondmate
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-merge-prune.sh|bin/fm-merge-prune-lib.sh)
      # The pool-copy prune after a merge, proven against a fake pool.
      printf '%s\n' "__script__:fm-merge-prune.test.sh"
      ;;
    bin/fm-pr-*|bin/fm-guard-readiness.py|bin/fm-merge-local.sh|bin/fm-teardown.sh|bin/fm-teardown-nested-lib.sh|bin/fm-idle-session-reap.sh|bin/fm-review-diff.sh|\
    bin/fm-x-*|bin/fm-check*|bin/fm-pipeline-spend.sh)
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      ;;
    bin/fm-task-docker-lib.sh)
      # The task-owned Docker ownership rules, sourced by bin/fm-teardown.sh
      # (pr-forge) and proven against a real Docker by its live guard.
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-nm-run-lib.sh)
      # Shared no-mistakes run-attribution primitives, sourced by both
      # bin/fm-crew-state.sh (pure-contract-unit) and bin/fm-teardown.sh's
      # pre-teardown run abort (pr-forge).
      printf '%s\n' pure-contract-unit
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      ;;
    bin/fm-task-copy-lib.sh)
      # Which local copy a task record may name: fm-spawn's isolation guard
      # (tangle guard), fm-teardown's record scan, and fm-control reassociate.
      printf '%s\n' backend-dispatch
      printf '%s\n' pr-forge
      printf '%s\n' session-bootstrap
      printf '%s\n' secondmate
      printf '%s\n' real-treehouse
      ;;
    bin/fm-control-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-launch-proof-lib.sh|bin/fm-reboot-recover.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-supervision-events.test.sh"
      printf '%s\n' "__script__:fm-omp-reboot-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-omp-composer-box-live-e2e.test.sh"
      ;;
    bin/fm-composer-lib.sh)
      # The shared shape catalogue is vendor-rendered signal; a change to it
      # re-selects the live guard (fm-composer-matrix-live-e2e) alongside the
      # portable families.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      printf '%s\n' "__script__:fm-composer-native-band.test.sh"
      printf '%s\n' "__script__:fm-composer-native-continuation.test.sh"
      printf '%s\n' "__script__:fm-composer-native-idle-hint.test.sh"
      printf '%s\n' "__script__:fm-task-inbox.test.sh"
      printf '%s\n' "__script__:fm-wake-queue.test.sh"
      ;;
    bin/fm-spawn.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-treehouse
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    bin/fm-send.sh|bin/fm-harness.sh|bin/fm-peek.sh|bin/fm-composer*)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-teamclaude-launch.sh)
      # The TeamClaude launcher reads the installed TeamClaude CLI's exports, so
      # a change re-selects its live guard alongside the launch-path suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-task-inbox-lib.sh)
      # The steering-inbox record/doorbell/ladder owner: fm-send's data plane
      # (backend-dispatch), the watcher's re-ring check (watcher-wake-lock),
      # and the live doorbell guard against real harnesses.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' watcher-wake-lock
      printf '%s\n' live-harness-optin
      retirement_tests_for_reference "$path" || true
      ;;
    bin/fm-bearings-snapshot.sh|bin/fm-fleet-snapshot.sh|bin/fm-fleet-view.sh|bin/fm-contributions.sh|bin/fm-contributions.jq|\
    bin/fm-home-summary-refresh.sh)
      printf '%s\n' snapshot-bearings
      if [ "$path" = bin/fm-fleet-snapshot.sh ]; then
        printf '%s\n' __script__:fm-open-loops.test.sh
        printf '%s\n' __script__:fm-open-loops-silence.test.sh
        printf '%s\n' __script__:fm-open-loops-inbox.test.sh
        printf '%s\n' __script__:fm-open-loops-drain.test.sh
        printf '%s\n' __script__:fm-open-loops-batch.test.sh
        printf '%s\n' __script__:fm-open-loops-delivery.test.sh
      fi
      ;;
    bin/fm-install-herdr.sh|bin/fm-install-treehouse.sh|bin/fm-herdr-ci-cleanup.sh)
      printf '%s\n' pure-contract-unit
      # Pin or cleanup changes also select the real-Herdr family so the required
      # lane's contract coverage re-runs.
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|bin/fm-install-shellcheck.sh|\
    bin/fm-install-actionlint.sh|\
    bin/fm-brief.sh|bin/fm-ensure-agents-md.sh|bin/fm-crew-state.sh|\
    bin/fm-captain-hold.sh|bin/fm-hold-reason-lib.sh|bin/fm-decision-hold.sh|bin/fm-supervision*|bin/fm-transition-lib.sh|\
    bin/fm-tmux-lib.sh|bin/fm-marker-lib.sh|bin/fm-operational-input.sh|bin/fm-tasks-axi-lib.sh|\
    bin/fm-vendor-auth-probe.sh|\
    bin/fm-primary-scope-lib.sh|bin/fm-project-mode.sh|bin/fm-forge-detect.sh|bin/fm-promote.sh|\
    bin/fm-ff-lib.sh|bin/fm-gotmp*|bin/*pretool*)
      printf '%s\n' pure-contract-unit
      retirement_tests_for_reference "$path" || true
      ;;
    .agents/skills/quota-array-dispatch/SKILL.md)
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    .agents/skills/harness-adapters/SKILL.md|.agents/skills/harness-adapters/references/*)
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      ;;
    .agents/skills/*/SKILL.md)
      printf '%s\n' pure-contract-unit
      ;;
    .agents/skills/hyper-jev/*)
      # Other vendored upstream skill files (see SOURCE.md there) have no
      # firstmate test consumer, so they select no suite instead of refusing
      # as unmapped.
      ;;
    .github/workflows/ci.yml|.no-mistakes.yaml)
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-herdr-gated
      ;;
    docs/fm-test-portable-shards.md|docs/fm-test-isolation-proof.md|\
    docs/fm-test-isolation-proof.json)
      printf '%s\n' pure-contract-unit
      ;;
    .github/*|.gitattributes|.tasks.toml|AGENTS.md|CLAUDE.md|CONTRIBUTING.md|\
    docs/configuration.md|docs/supervision-protocols/*)
      printf '%s\n' pure-contract-unit
      ;;
    tests/git-config-helpers.sh)
      # The reference scan does not follow the base library (tests/lib.sh and
      # what it sources), so match the two helpers that source this one as
      # well: most suites inherit it only through them.
      families_for_test_reference git-config-helpers.sh lib.sh herdr-test-safety.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/fixtures/omp-bordered-empty.ansi|tests/fixtures/omp-bordered-pending.ansi)
      printf '%s\n' "__script__:fm-composer-lib.test.sh"
      ;;
    tests/fixtures/omp-native-band-empty.ansi|tests/fixtures/omp-native-band-pending.ansi|\
    tests/fixtures/omp-native-band-18.8.1-empty.ansi|tests/fixtures/omp-native-band-18.8.1-worktree-empty.ansi)
      printf '%s\n' "__script__:fm-composer-native-band.test.sh"
      ;;
    tests/fixtures/*/*)
      # A fixture belongs to whichever suite reads its directory, found by the
      # same reference scan used for shared helpers. Keyed on the directory
      # rather than the file so adding a fixture selects the same suite.
      # A removed fixture directory has no consuming suite left to select.
      fixture_ref=${path#tests/fixtures/}
      fixture_ref=${fixture_ref%%/*}
      if [ -d "tests/fixtures/$fixture_ref" ]; then
        families_for_test_reference "fixtures/$fixture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/wake-helpers.sh)
      # The supervision and triage groups inherit this helper through shared fixtures.
      families_for_test_reference wake-helpers.sh fm-supervision-host-helpers.sh fm-watch-triage-helpers.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/git-lock-helpers.sh)
      # tests/fm-teardown-helpers.sh sources this helper; the reference scan
      # follows that, and naming the module keeps the selection explicit.
      families_for_test_reference git-lock-helpers.sh fm-teardown-helpers.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/fm_guard_audit.py|docs/guards/registry.json|docs/guards/lint-allowlist.json|docs/guards/retired.json)
      printf '%s\n' "__script__:fm-guard-audit.test.sh"
      printf '%s\n' "__script__:fm-guard-audit-closure.test.sh"
      if [ "$path" = docs/guards/registry.json ]; then
        printf '%s\n' "__script__:fm-guard-readiness.test.sh"
        printf '%s\n' "__script__:fm-guard-telemetry.test.sh"
        printf '%s\n' "__script__:fm-jev-guard-audit.test.sh"
        printf '%s\n' "__script__:fm-send-strict.test.sh"
      fi
      ;;
    bin/fm_refuse.py|bin/fm_refuse.mjs|bin/fm_refuse.d.ts|bin/fm_refuse.d.mts)
      printf '%s\n' "__script__:fm-guard-audit.test.sh"
      if [ -e "$path" ]; then
        families_for_unmapped_bin "$path" || true
      fi
      ;;
    tests/lib.sh|tests/*-helpers.sh|tests/fixtures.sh|tests/*-fixture.sh)
      # Shared top-level test files, selected by the suites that name them.
      # Must stay below the tests/fixtures/*/* arm: a case glob's * spans /, so
      # tests/*-fixture.sh would otherwise swallow a nested
      # tests/fixtures/<dir>/<name>-fixture.sh and scan for its basename
      # instead of the fixture directory its readers actually name.
      if [ -e "$path" ]; then
        families_for_test_reference "$(basename "$path")" \
          || printf '%s\n' "__unmapped__:$path"
      else
        families_for_test_reference "$(basename "$path")" || true
      fi
      ;;
    bin/*)
      # A deleted script has no consuming suite left to select, the same rule
      # the fixture case above applies. Refusing on its absent mapping would
      # make every retirement branch unable to select its changed tests.
      if [ -e "$path" ]; then
        families_for_unmapped_bin "$path" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    README.md|LICENSE|assets/*|docs/*|.gitignore)
      ;;
    *)
      if [ -e "$path" ]; then
        families_for_test_reference "$path" \
          || printf '%s\n' "__unmapped__:$path"
      else
        # A retired source path with no remaining test consumer cannot select
        # a runnable suite. Known source paths above retain their mappings,
        # and a still-referenced removal is found by the same reference scan.
        families_for_test_reference "$path" || true
      fi
      ;;
  esac
}

select_changed() {
  local base=$1 path entry fam script_name s
  local -a wanted_families=()
  local -a wanted_scripts=()

  if ! git -C "$ROOT" rev-parse --verify "$base" >/dev/null 2>&1; then
    die "changed-file base ref not found: $base (pass --base <ref>)"
  fi

  while IFS= read -r path; do
    [ -n "$path" ] || continue
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      case "$entry" in
        __script__:*)
          script_name=${entry#__script__:}
          wanted_scripts+=("$script_name")
          ;;
        __unmapped__:*)
          die "no changed-test mapping for source path: ${entry#__unmapped__:}"
          ;;
        *)
          wanted_families+=("$entry")
          ;;
      esac
    done < <(families_for_changed_path "$path")
  done < <(git -C "$ROOT" diff --name-only "${base}...HEAD" 2>/dev/null; \
           git -C "$ROOT" diff --name-only HEAD 2>/dev/null; \
           git -C "$ROOT" ls-files --others --exclude-standard 2>/dev/null)

  # Dedup families
  local f seen_f
  local -a unique_families=()
  for f in "${wanted_families[@]+"${wanted_families[@]}"}"; do
    seen_f=0
    for u in "${unique_families[@]+"${unique_families[@]}"}"; do
      [ "$u" = "$f" ] && { seen_f=1; break; }
    done
    [ "$seen_f" -eq 0 ] && unique_families+=("$f")
  done

  for f in "${unique_families[@]+"${unique_families[@]}"}"; do
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      if [ "$(family_for_basename "$(basename "$s")")" = "$f" ]; then
        if [ "$f" = real-treehouse ]; then
          # Entered only via a former owner's changed-path mapping (moved real-Treehouse cases);
          # if a real-treehouse test script itself changed, wanted_scripts below promotes it via add_script.
          add_inherited_script "$s"
        else
          add_script_with_moved_cases "$s"
        fi
      fi
    done < <(all_repo_tests)
  done

  for script_name in "${wanted_scripts[@]+"${wanted_scripts[@]}"}"; do
    if [ -f "tests/$script_name" ]; then
      add_script_with_moved_cases "tests/$script_name"
    fi
  done

  if [ "${#SCRIPTS[@]}" -eq 0 ]; then
    log "no tests selected for changes vs $base (map is conservative; use --all for the complete suite)"
  fi
}

detect_gate_skip() {
  # True when the first non-empty output line is a skip: gate message.
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) return 0 ;;
    *) return 1 ;;
  esac
}

# Echo the reason a gate skip gave, i.e. the first meaningful output line with
# its leading "skip:" removed. Tabs and stray whitespace are folded so the
# reason stays one field of the tab-separated record the JSON artifact is built
# from. Callers only use this once detect_gate_skip has already said yes.
gate_skip_reason() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  first=${first#skip:}
  printf '%s\n' "$first" | tr '\t' ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

# True when any output line contains "skip: <token>" (token may contain spaces).
detect_gate_skip_token() {
  local file=$1 token=$2
  [ -n "$token" ] || return 1
  grep -F -q "skip: $token" "$file" 2>/dev/null
}

apply_exclude_families() {
  local s fam keep ex
  local -a kept=()
  [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ] || return 0
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    fam=$(family_for_basename "$(basename "$s")")
    keep=1
    for ex in "${EXCLUDE_FAMILIES[@]+"${EXCLUDE_FAMILIES[@]}"}"; do
      if [ "$fam" = "$ex" ]; then
        keep=0
        break
      fi
    done
    [ "$keep" -eq 1 ] && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

write_json_artifact() {
  local out=$1
  local started=$2
  local finished=$3
  local run_id=$4
  local total=$5
  local failed=$6
  local skipped=$7
  local duration=$8
  local selection=$9
  local records_file=${10}
  local families_file=${11}

  if ! command -v python3 >/dev/null 2>&1; then
    die "--json requires python3 to emit a valid timing artifact"
  fi

  python3 - "$out" "$started" "$finished" "$run_id" "$total" "$failed" "$skipped" "$duration" "$selection" "$records_file" "$families_file" <<'PY'
import json, sys

out, started, finished, run_id, total, failed, skipped, duration, selection, records_file, families_file = sys.argv[1:]

scripts = []
with open(records_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        path, family, expected, exit_s, dur_s, gate, reason, cpu_s = line.split("\t")
        scripts.append({
            "path": path,
            "family": family,
            "expected_gate_skip": expected,
            "duration_ms": int(dur_s),
            "cpu_ms": int(cpu_s) if cpu_s else None,
            "exit": int(exit_s),
            "gate_skip": gate == "true",
            "gate_skip_reason": reason,
        })

families = []
with open(families_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        name, count_s, dur_s, failed_s = line.split("\t")
        families.append({
            "name": name,
            "count": int(count_s),
            "duration_ms": int(dur_s),
            "failed": int(failed_s),
        })

doc = {
    "run_id": run_id,
    "started_at": started,
    "finished_at": finished,
    "selection": selection,
    "summary": {
        "total": int(total),
        "failed": int(failed),
        "skipped_gate": int(skipped),
        "duration_ms": int(duration),
    },
    "scripts": scripts,
    "families": families,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=all
      shift
      ;;
    --family)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--family requires a name"
      MODE=family
      FAMILY=$2
      shift 2
      ;;
    --family=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=family
      FAMILY=${1#--family=}
      shift
      ;;
    --lane)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--lane requires a name (see --list-lanes)"
      MODE=lane
      LANE=$2
      shift 2
      ;;
    --lane=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=lane
      LANE=${1#--lane=}
      shift
      ;;
    --proven-isolated)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=proven-isolated
      shift
      ;;
    --changed)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=changed
      shift
      ;;
    --base)
      [ "$#" -gt 1 ] || die "--base requires a git ref"
      BASE_REF=$2
      shift 2
      ;;
    --base=*)
      BASE_REF=${1#--base=}
      shift
      ;;
    --json)
      [ "$#" -gt 1 ] || die "--json requires a path"
      JSON_PATH=$2
      shift 2
      ;;
    --json=*)
      JSON_PATH=${1#--json=}
      shift
      ;;
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      JOBS_EXPLICIT=1
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
      JOBS_EXPLICIT=1
      shift
      ;;
    --max-wall-ms)
      [ "$#" -gt 1 ] || die "--max-wall-ms requires a positive integer"
      MAX_WALL_MS=$2
      shift 2
      ;;
    --max-wall-ms=*)
      MAX_WALL_MS=${1#--max-wall-ms=}
      shift
      ;;
    --per-script-timeout-secs)
      [ "$#" -gt 1 ] || die "--per-script-timeout-secs requires a whole number of seconds"
      PER_SCRIPT_TIMEOUT_SECS=$2
      shift 2
      ;;
    --per-script-timeout-secs=*)
      PER_SCRIPT_TIMEOUT_SECS=${1#--per-script-timeout-secs=}
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-scheduled)
      LIST_SCHEDULED=1
      shift
      ;;
    --no-inherited)
      NO_INHERITED=1
      shift
      ;;
    --modeled-lane-ms)
      PRINT_MODELED_LANE=1
      shift
      ;;
    --list-families)
      LIST_FAMILIES=1
      shift
      ;;
    --list-concurrent-safe-families)
      LIST_CONCURRENT_SAFE_FAMILIES=1
      shift
      ;;
    --concurrent-safe-family-jobs-max)
      [ "$#" -gt 1 ] || die "--concurrent-safe-family-jobs-max requires a family name"
      concurrent_safe_family_jobs_max "$2"
      exit 0
      ;;
    --concurrent-safe-family-jobs-max=*)
      concurrent_safe_family_jobs_max "${1#--concurrent-safe-family-jobs-max=}"
      exit 0
      ;;
    --list-lanes)
      LIST_LANES=1
      shift
      ;;
    --check-coverage)
      CHECK_COVERAGE=1
      shift
      ;;
    --aggregate-json)
      [ "$#" -gt 1 ] || die "--aggregate-json requires an output path"
      AGGREGATE_OUT=$2
      shift 2
      # Remaining args after options will be collected as inputs below via MODE.
      # For aggregation we accept only input JSON paths as free args after this.
      MODE=aggregate
      ;;
    --exclude-family)
      [ "$#" -gt 1 ] || die "--exclude-family requires a name"
      EXCLUDE_FAMILIES+=("$2")
      shift 2
      ;;
    --exclude-family=*)
      EXCLUDE_FAMILIES+=("${1#--exclude-family=}")
      shift
      ;;
    --fail-on-gate-skip)
      [ "$#" -gt 1 ] || die "--fail-on-gate-skip requires a token (e.g. 'herdr not found')"
      FAIL_ON_GATE_SKIP+=("$2")
      shift 2
      ;;
    --fail-on-gate-skip=*)
      FAIL_ON_GATE_SKIP+=("${1#--fail-on-gate-skip=}")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        SCRIPTS+=("$1")
        shift
      done
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [ "${MODE:-}" = "aggregate" ]; then
        SCRIPTS+=("$1")
      elif [ -z "$MODE" ] || [ "$MODE" = scripts ]; then
        MODE=scripts
        SCRIPTS+=("$1")
      else
        die "script paths cannot be combined with --$MODE"
      fi
      shift
      ;;
  esac
done

if [ "$LIST_FAMILIES" -eq 1 ]; then
  list_known_families
  exit 0
fi

if [ "$LIST_CONCURRENT_SAFE_FAMILIES" -eq 1 ]; then
  list_concurrent_safe_families
  exit 0
fi

if [ "$LIST_LANES" -eq 1 ]; then
  list_known_lanes
  exit 0
fi

# Every execution mode, including the coverage scan, refuses a malformed inherited marker.
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  case "$FM_CPU_PASS_HELD" in
    ''|*[!0-9]*)
      log "FM_CPU_PASS_HELD must be a nonnegative decimal integer"
      exit 125 ;;
  esac
fi

if [ "$CHECK_COVERAGE" -eq 1 ]; then
  # The guard is one long sequential scan of the test inventory (measured 20 CPU seconds
  # over 37 s), so an unnested run takes one pass of the host-wide pool like a script does.
  if [ -z "${FM_CPU_PASS_HELD+x}" ] && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] \
    && [ -r "$ROOT/bin/fm-cpu-pass.py" ] && command -v python3 >/dev/null 2>&1; then
    exec "$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run --check-coverage" -- \
      "$ROOT/bin/fm-test-run.sh" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
  fi
  run_coverage_guard
  exit $?
fi

if [ "${MODE:-}" = "aggregate" ]; then
  [ -n "$AGGREGATE_OUT" ] || die "--aggregate-json requires an output path"
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "aggregate input not found: $s"
  done
  aggregate_timing_json "$AGGREGATE_OUT" "${SCRIPTS[@]}"
  exit 0
fi

case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
[ "$JOBS" -ge 1 ] || die "--jobs must be >= 1"
[ "$JOBS" -le "$JOBS_MAX" ] || die "--jobs is capped at $JOBS_MAX (got $JOBS)"

if [ -n "$MAX_WALL_MS" ]; then
  case "$MAX_WALL_MS" in
    ''|*[!0-9]*) die "--max-wall-ms requires a positive integer" ;;
  esac
  [ "$MAX_WALL_MS" -gt 0 ] || die "--max-wall-ms requires a positive integer"
fi

case "$PER_SCRIPT_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--per-script-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac

# Refuse before any suite is selected or run. The inspection modes execute
# nothing: --list-families, --list-concurrent-safe-families, --list-lanes,
# --check-coverage, --concurrent-safe-family-jobs-max and --aggregate-json have
# already exited above, and --list, --list-scheduled and --modeled-lane-ms
# print their selection and exit below. An unset MODE still falls through to the usage error, so a caller
# who named no selection mode is told that rather than this.
if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ] \
  && [ "$PRINT_MODELED_LANE" -eq 0 ]; then
  refuse_primary_checkout_for_task
fi

case "${MODE:-}" in
  all)
    select_all
    SELECTION_DESC="all"
    ;;
  family)
    select_family "$FAMILY"
    SELECTION_DESC="family=$FAMILY"
    ;;
  lane)
    select_lane "$LANE"
    SELECTION_DESC="lane=$LANE"
    ;;
  proven-isolated)
    select_proven_isolated
    SELECTION_DESC="proven-isolated"
    ;;
  changed)
    select_changed "$BASE_REF"
    SELECTION_DESC="changed:base=$BASE_REF"
    ;;
  scripts)
    # Normalize and re-add through add_script for consistent paths.
    raw=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
    SCRIPTS=()
    for s in "${raw[@]}"; do
      add_script "$s"
    done
    SELECTION_DESC="scripts"
    ;;
  *)
    die "select with --all, --family <name>, --lane <name>, --proven-isolated, --changed, or one or more script paths (see --help)"
    ;;
esac

apply_exclude_families
if [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-family=$(IFS=,; printf '%s' "${EXCLUDE_FAMILIES[*]}")"
fi
for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
  SELECTION_DESC="${SELECTION_DESC};fail-on-gate-skip=$token"
done
if [ "$PRINT_MODELED_LANE" -eq 1 ]; then
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    if is_proven_isolated_script "$s"; then
      printf 'isolated\t%s\n' "$(portable_parallel_weight_for "$s")"
    elif script_allows_concurrency "$s"; then
      printf 'family:%s\t%s\n' "$(family_for_basename "$(basename "$s")")" "$(portable_family_parallel_weight_for "$s")"
    else
      printf 'serial\t%s\n' "$(portable_serial_weight_for "$s")"
    fi
  done | LC_ALL=C sort -t"$(printf '\t')" -k1,1 -k2,2nr \
    | awk -F '\t' -v bins="$(portable_parallel_effective_jobs "$JOBS_MAX")" '
        function close_phase(   b, top) {
          top = 0
          for (b = 1; b <= bins; b++) { if (load[b] > top) top = load[b]; load[b] = 0 }
          total += top
        }
        $1 == "serial" { total += $2; next }
        {
          if ($1 != phase) { if (phase != "") close_phase(); phase = $1 }
          target = 1
          for (b = 2; b <= bins; b++) if (load[b] < load[target]) target = b
          load[target] += $2
        }
        END { if (phase != "") close_phase(); printf "%d\n", total }
      '
  exit 0
fi
if [ "$LIST_ONLY" -eq 1 ] || [ "$LIST_SCHEDULED" -eq 1 ]; then
  if [ "$LIST_SCHEDULED" -eq 1 ]; then
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\t%s\n' "$(scheduled_weight_for "$s")" "$s"
    done | LC_ALL=C sort -t"$(printf '\t')" -k1,1nr -k2,2 | cut -f2-
  else
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\n' "$s"
    done
  fi
  exit 0
fi

# An empty selection is a clean result, not a no-op that falls through. Exiting
# here also keeps every array expansion below off the empty-array path: under
# `set -u`, bash 3.2 (the stock macOS shell) treats "${arr[@]}" on an empty
# array as an unbound-variable error, while bash 4.4+ makes it a harmless no-op.
# A contributor on stock macOS who changes only documentation must still get
# total=0 and exit 0 rather than a crash.
if [ "${#SCRIPTS[@]}" -eq 0 ]; then
  log "nothing to run"
  empty_finished_ms=$(now_ms)
  empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
  [ "$empty_duration" -ge 0 ] || empty_duration=0
  empty_rc=0
  printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=%s\n' "$empty_duration"
  # The budget covers the whole invocation, so a selection phase that outran it
  # still fails - reporting zero work is not the same as reporting no time.
  if [ -n "$MAX_WALL_MS" ]; then
    printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$empty_duration"
    if [ "$empty_duration" -gt "$MAX_WALL_MS" ]; then
      log "wall-clock budget exceeded: ${empty_duration}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
      empty_rc=1
    fi
  fi
  if [ -n "$JSON_PATH" ]; then
    empty_rec=$(mktemp)
    empty_fam=$(mktemp)
    : >"$empty_rec"
    : >"$empty_fam"
    empty_finished_iso=$(now_iso)
    mkdir -p "$(dirname "$JSON_PATH")"
    write_json_artifact "$JSON_PATH" "$RUN_STARTED_ISO" "$empty_finished_iso" \
      "fm-test-run-${RUN_STARTED_MS}-$$" 0 0 0 "$empty_duration" \
      "$SELECTION_DESC" "$empty_rec" "$empty_fam"
    rm -f "$empty_rec" "$empty_fam"
  fi
  exit "$empty_rc"
fi

# Verify selected scripts exist before starting.
for s in "${SCRIPTS[@]}"; do
  [ -f "$s" ] || die "test script not found: $s"
  [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
done

# Plain --changed and a plain list of script paths both use the bounded
# representative-suite scheduler; numeric --jobs retains the strict all-script
# admission rule below. Naming scripts is how a local verification round asks
# for exactly those subjects, so it gets bounded concurrency rather than a
# serial chain of separate runs.
# The curated selections stay untouched: --lane composes CI shards whose serial
# lane must stay strictly serial, --family is what the required Herdr lane runs,
# and --all is a deliberate complete regression.
AUTO_CONCURRENCY=0
if { [ "$MODE" = changed ] || [ "$MODE" = scripts ]; } && [ "$JOBS_EXPLICIT" -eq 0 ]; then
  if [ "$MODE" = changed ] && [ "${#SCRIPTS[@]}" -gt 0 ] && [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
    PROGRESS_GUARD=1
  fi
  auto_admissible=0
  for s in "${SCRIPTS[@]}"; do
    script_allows_concurrency "$s" && auto_admissible=$((auto_admissible + 1))
  done
  if [ "$auto_admissible" -gt 1 ]; then
    JOBS=$(cpu_count)
    [ "$JOBS" -le 4 ] || JOBS=4
    [ "$JOBS" -ge 1 ] || JOBS=1
    [ "$JOBS" -eq 1 ] || AUTO_CONCURRENCY=1
  fi
fi

# An explicit --jobs names a concurrency for exactly the selection given, so an
# unproven script in it is a refusal rather than something to schedule around.
# The one exception is an inherited-only script (add_inherited_script): the
# caller never named it, so it runs serially.
if [ "$JOBS" -gt 1 ] && [ "$AUTO_CONCURRENCY" -eq 0 ]; then
  # A single heavy suite can occupy a whole serial shard. Its family may have
  # a separate concurrency proof, but that never changes this lane's contract.
  if [ "$MODE" = lane ]; then
    case "$LANE" in
      portable-serial|portable-serial-*) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
    esac
  fi
  for s in "${SCRIPTS[@]}"; do
    if ! script_allows_concurrency "$s" && script_is_inherited_only "$s"; then
      log "$s entered this selection only as the holder of cases moved out of a selected script and has no concurrency proof, so it runs in the serial phase after every concurrent phase"
      continue
    fi
    if ! script_allows_concurrency "$s"; then
      die "--jobs $JOBS refused: $s is not in the proven-isolated set (see bin/fm-test-isolation-proof.sh --list) and its family has no recorded concurrent proof. Unproven stateful scripts stay serial."
    fi
    if ! is_proven_isolated_script "$s"; then
      family=$(family_for_basename "$(basename "$s")")
      family_jobs_max=$(concurrent_safe_family_jobs_max "$family")
      [ "$JOBS" -le "$family_jobs_max" ] \
        || die "--jobs $JOBS refused: family $family is proven only up to $family_jobs_max concurrent workers"
    fi
  done
fi

CPU_PASS_ACTIVE=1
CPU_PASS_LOG_FD=8
exec 8>&2
# The scripts of a runner inside passes get their share of the inherited count; see run_script_bounded.
RUN_PASS_SHARE=
CONCURRENT_PASS_SHARE=
NESTED_LEASE=0
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  # Validated above, before any execution mode ran; only a positive count is normalized here.
  inherited_passes=$FM_CPU_PASS_HELD
  while [ "${inherited_passes#0}" != "$inherited_passes" ]; do
    inherited_passes=${inherited_passes#0}
  done
  if [ -n "$inherited_passes" ] && [ "${#inherited_passes}" -le "${#JOBS}" ] \
    && [ "$inherited_passes" -lt "$JOBS" ]; then
    printf 'fm-test-run: reducing --jobs %s to inherited FM_CPU_PASS_HELD=%s\n' \
      "$JOBS" "$inherited_passes" >&"$CPU_PASS_LOG_FD"
    JOBS=$inherited_passes
  fi
  if [ -n "$inherited_passes" ]; then
    RUN_PASS_SHARE=$inherited_passes
    CONCURRENT_PASS_SHARE=$inherited_passes
    if [ "${#inherited_passes}" -le 6 ] && [ "${#JOBS}" -le 6 ]; then
      CONCURRENT_PASS_SHARE=$((inherited_passes / JOBS))
      # The holder's reservation has tokens (bin/fm-cpu-pass.py): each script leases its share of them, so runners
      # that are siblings of this one draw on the same reservation and the passes held stay one worker each.
      if [ -n "${FM_CPU_PASS_TOKENS:-}" ] && [ -d "$FM_CPU_PASS_TOKENS" ] \
        && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] && [ -r "$ROOT/bin/fm-cpu-pass.py" ] && command -v python3 >/dev/null 2>&1; then
        NESTED_LEASE=1
      fi
    fi
  fi
  CPU_PASS_ACTIVE=0
elif [ ! -x "$ROOT/bin/fm-cpu-pass.sh" ] || [ ! -r "$ROOT/bin/fm-cpu-pass.py" ]; then
  CPU_PASS_ACTIVE=0
elif ! command -v python3 >/dev/null 2>&1; then
  CPU_PASS_ACTIVE=0
  log "running without CPU passes: python3 not found"
fi
TEST_SLOT_ACTIVE=1
if [ "${FM_TEST_KEY_SLOTS-}" = 0 ] || [ ! -r "$ROOT/bin/fm-duration.py" ] \
  || ! command -v python3 >/dev/null 2>&1; then
  TEST_SLOT_ACTIVE=0
fi
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) TEST_SLOT_ACTIVE=0; PROGRESS_GUARD=0 ;;
esac
PROC_BUDGET_ACTIVE=1
if [ ! -x "$ROOT/bin/fm-proc-budget.sh" ]; then
  PROC_BUDGET_ACTIVE=0
fi
if [ "$JOBS" -gt 1 ] || [ "$MODE" = changed ] || [ "$MODE" = scripts ]; then
  SELECTION_DESC="${SELECTION_DESC};jobs=$JOBS"
fi

# Split the run into proven concurrent phases and an unproven remainder.
# Individually proven scripts share one phase. Scripts admitted only by a family
# proof get a separate phase per family, because that proof establishes safety
# only among members of that family. The serial remainder runs after every
# concurrent phase, never beside another test.
CONCURRENT_SCRIPTS=()
SERIAL_TAIL_SCRIPTS=()
CONCURRENT_PHASE_BREAK=__fm_test_concurrent_phase_break__
if [ "$JOBS" -gt 1 ]; then
  SCHEDULE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-test-sched.XXXXXX")
  : >"$SCHEDULE_TMP"
  for s in "${SCRIPTS[@]}"; do
    if script_allows_concurrency "$s"; then
      if is_proven_isolated_script "$s"; then
        phase=0
      else
        family=$(family_for_basename "$(basename "$s")")
        phase=1
        while IFS= read -r admitted_family; do
          [ "$family" = "$admitted_family" ] && break
          phase=$((phase + 1))
        done < <(list_concurrent_safe_families)
      fi
      # Longest first within each isolation phase: workers are handed scripts
      # in order, so starting the longest last strands it at the tail.
      printf '%s\t%s\t%s\n' "$phase" "$(scheduled_weight_for "$s")" "$s" >>"$SCHEDULE_TMP"
    else
      SERIAL_TAIL_SCRIPTS+=("$s")
    fi
  done
  previous_phase=
  while IFS=$'\t' read -r phase _weight s; do
    [ -n "$s" ] || continue
    if [ -n "$previous_phase" ] && [ "$phase" != "$previous_phase" ]; then
      CONCURRENT_SCRIPTS+=("$CONCURRENT_PHASE_BREAK")
    fi
    CONCURRENT_SCRIPTS+=("$s")
    previous_phase=$phase
  done < <(LC_ALL=C sort -t"$(printf '\t')" -k1,1n -k2,2nr -k3,3 "$SCHEDULE_TMP")
  rm -f "$SCHEDULE_TMP"
fi

if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || die "per-script timeout helper not found: bin/fm-timeout-lib.sh"
fi
if [ "$PROGRESS_GUARD" -eq 1 ]; then
  [ -r "$ROOT/bin/fm-duration.py" ] || die "automatic --changed progress guard helper not found: bin/fm-duration.py"
  command -v python3 >/dev/null 2>&1 || die "automatic --changed progress guard needs python3"
fi

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run.XXXXXX")
RECORDS="$RUN_TMP/records.tsv"
FAMILIES_TSV="$RUN_TMP/families.tsv"
: >"$RECORDS"
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
declare -a WORKER_SCRIPTS=()

# Invoked indirectly by the EXIT trap below.
# shellcheck disable=SC2329
cleanup_run() {
  chmod -R u+w "$RUN_TMP" 2>/dev/null || true
  rm -rf "$RUN_TMP"
}

trap cleanup_run EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# One wide sweep per run: it also removes roots and registries an older layout
# left behind. Each script's own sweep afterwards is the narrow one; the comment
# above fm_test_reap_orphans in tests/lib.sh owns what it reads and what it costs.
FM_TEST_SWEEP_ALL=1 bash -c '. "$1/tests/lib.sh"' _ "$ROOT" >/dev/null 2>&1 || true

RUN_ID="fm-test-run-${RUN_STARTED_MS}-$$"
TOTAL=0
FAILED=0
SKIPPED_GATE=0
AGG_RC=0

# Family accumulators as TSV lines updated in-memory via temp files.
# family -> count, duration_ms, failed
family_bump() {
  local fam=$1 dur=$2 failed_delta=$3
  local line name count duration failed_count rest
  local found=0
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  if [ -s "$FAMILIES_TSV" ]; then
    while IFS= read -r line; do
      name=${line%%$'\t'*}
      rest=${line#*$'\t'}
      count=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      duration=${rest%%$'\t'*}
      failed_count=${rest#*$'\t'}
      if [ "$name" = "$fam" ]; then
        count=$((count + 1))
        duration=$((duration + dur))
        failed_count=$((failed_count + failed_delta))
        found=1
      fi
      printf '%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" >>"$tmp"
    done <"$FAMILIES_TSV"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\n' "$fam" 1 "$dur" "$failed_delta" >>"$tmp"
  fi
  mv "$tmp" "$FAMILIES_TSV"
}

record_script_result() {
  local script=$1 rc=$2 duration=$3 out=$4 end_iso=$5 load_start=${6:-}
  local base family expected gate_skip gate_reason fail_delta token sample timed_out=0 cpu_ms=
  # CPU comes from the slot gate's single process-tree sample, so it is present
  # when that wrapper ran and empty otherwise. See docs "Timing artifacts":
  # this is measurement evidence, not a verdict on why a suite took as long as
  # it did. When the per-script bound fired, its killed process group was
  # reparented before anything waited for it, so that CPU never reached the
  # wrapper and any value would understate exactly the suites profiling targets.
  if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
    :
  elif [ -f "$out.cpu" ]; then
    cpu_ms=$(head -n 1 "$out.cpu" 2>/dev/null || true)
    case "$cpu_ms" in ''|*[!0-9]*) cpu_ms= ;; esac
  fi
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")

  for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
    if detect_gate_skip_token "$out" "$token"; then
      log "required gate skip token seen in $script: skip: $token"
      rc=1
    fi
  done

  gate_skip=false
  gate_reason=
  if [ "$rc" -eq 0 ] && detect_gate_skip "$out"; then
    gate_skip=true
    gate_reason=$(gate_skip_reason "$out")
    SKIPPED_GATE=$((SKIPPED_GATE + 1))
    # A capability skip is the runner's only record of what this host could not
    # exercise, so name it rather than leaving a silent green.
    log "gate skip: $script: ${gate_reason:-<no reason given>}"
  fi

  printf 'FM_TEST_END %s %s exit=%s duration_ms=%s gate_skip=%s\n' \
    "$end_iso" "$script" "$rc" "$duration" "$gate_skip"

  fail_delta=0
  if [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    fail_delta=1
    AGG_RC=1
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$script" "$family" "$expected" "$rc" "$duration" "$gate_skip" "$gate_reason" "$cpu_ms" >>"$RECORDS"
  if [ "$gate_skip" = false ] && declare -F fm_duration_record >/dev/null 2>&1 && [ ! -e "$out.guarded" ]; then
    if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
      timed_out=1
    fi
    # The sample measures the script's own execution: the time it waited for a pass or a lease is left out
    # of it as the slot wait already is (the FM_TEST_END duration above keeps the pass wait).
    sample=$((duration - $(pass_wait_ms "$out")))
    if [ "$sample" -lt 0 ]; then
      sample=0
    fi
    if [ "$(slot_wait_ms "$out")" -gt 0 ] || [ "$(pass_wait_ms "$out")" -gt 0 ]; then
      load_start=
    fi
    fm_duration_record "test.$script" "$sample" "$rc" '' 1 "$load_start" "$timed_out"
  fi
  family_bump "$family" "$duration" "$fail_delta"
  TOTAL=$((TOTAL + 1))
}

# Run the header's leftovers sweep before this worker moves to its next script.
reap_script_leftovers() {  # <script>
  local reaper="$ROOT/bin/fm-test-reap-orphans.sh" line base=${TMPDIR:-/tmp}
  local -a owners=()
  [ -x "$reaper" ] || return 0
  [ ! -e "${base%/}/.git" ] || base=/tmp
  owners=(--owners "${base%/}/fm-test-owners")
  [ "${base%/}" = /tmp ] || owners+=(--owners /tmp/fm-test-owners)
  while IFS= read -r line; do
    [ -z "$line" ] || log "reaped after $1: $line"
  done < <("$reaper" "${owners[@]}" 2>/dev/null || true)
  return 0
}

# Milliseconds the script that wrote <out> queued for its slot, 0 when it did not.
slot_wait_ms() {  # <out>
  local waited=0
  if [ -r "$1.slotwait" ]; then
    read -r waited <"$1.slotwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

# Milliseconds the script that wrote <out> waited for a CPU pass or a token lease, 0 when it did not (the
# gate's --pass-wait-file).
pass_wait_ms() {  # <out>
  local waited=0
  if [ -r "$1.passwait" ]; then
    read -r waited <"$1.passwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

# Runs <script> with its combined output in <out> and on standard output, where
# the progress runner counts it as progress, and, when the script is a clean gate
# skip, marks the runner's sample as not calibration-eligible, as a skipped run
# never was. The progress runner re-declares this function and detect_gate_skip
# in its child shell, so only the script's own output reaches <out> and the
# runner's telemetry stays on its standard error.
# shellcheck disable=SC2329 # Run only from the child shell run_script_bounded builds.
run_guarded_script() {  # <script> <out>
  local rc
  bash "$1" 2>&1 | tee "$2"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ] && [ -n "${FM_DURATION_CALIBRATION_FILE:-}" ] && detect_gate_skip "$2"; then
    printf '0\n' >"$FM_DURATION_CALIBRATION_FILE"
  fi
  return "$rc"
}

# Run <script>, capturing output to <out>. <stream> 1 also echoes it live.
# <id> only has to be unique within this run. When PER_SCRIPT_TIMEOUT_SECS is
# positive, a script that outruns it is terminated and reported as exit 124: a
# hung script must become a bounded failure rather than an unbounded suite,
# because an unbounded suite is what silently outruns its caller's budget.
# When the CPU pass pool is active (see the header) the script's pass is taken
# outside the per-script bound, so waiting for a pass never counts toward it;
# the recorded duration and --max-wall-ms still include the pass wait.
run_script_bounded() {  # <script> <out> <stream> <id>
  local script=$1 out=$2 stream=$3 id=$4
  # Declaring the variables local first keeps the helper's export scoped to this
  # call and its child script, so the runner's own environment is left as the
  # caller had it.
  local GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  # shellcheck source=tests/git-config-helpers.sh
  . "$ROOT/tests/git-config-helpers.sh" || return
  local rc script_seconds=$PER_SCRIPT_TIMEOUT_SECS
  local lease=
  if [ -n "${RUN_PASS_SHARE:-}" ]; then
    if [ "$NESTED_LEASE" -eq 1 ]; then
      # The script leases its share of the holder's tokens below and its tree gets exactly that reservation.
      lease=$RUN_PASS_SHARE
    else
      # No tokens (a holder that only exports the marker): lets this script's own nested runners use only its
      # share of the count, so scripts running together never each spend the whole inherited count. Declared
      # local so the runner's own marker is left as the caller had it.
      local FM_CPU_PASS_HELD
      export FM_CPU_PASS_HELD=$RUN_PASS_SHARE
    fi
  fi
  if [ "$script_seconds" -gt 0 ] && declare -F fm_duration_limit >/dev/null 2>&1; then
    script_seconds=$(fm_duration_limit "test.$script" "$script_seconds" 99) || return $?
  fi
  local -a cmd pass_option
  : "$id"
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    # Expansion is intentionally deferred to the child bash passed to -c.
    # shellcheck disable=SC2016
    cmd=(bash -c "$(declare -f detect_gate_skip run_guarded_script)"'; run_guarded_script "$@"' _ "$script" "$out")
  elif [ "$stream" -eq 1 ]; then
    # Expansion is intentionally deferred to the child bash passed to -c.
    # shellcheck disable=SC2016
    cmd=(bash -c 'bash "$1" 2>&1 | tee "$2"; exit "${PIPESTATUS[0]}"' _ "$script" "$out")
  else
    cmd=(bash "$script")
  fi
  if [ "$PROC_BUDGET_ACTIVE" -eq 1 ]; then
    # Innermost, so the budget is taken when the script starts, not before a
    # pass wait or after another script has already grown the process count.
    cmd=("$ROOT/bin/fm-proc-budget.sh" -- "${cmd[@]}")
  fi
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
    # The bound runs inside the pass holder so the pass wait stays outside it.
    # A script's own exit 124 is not a timeout: <out>.expired marks only a 124
    # after the bound's full span, which record_script_result reports.
    # shellcheck disable=SC2016
    cmd=(bash -c '. "$1" || exit 125; expired=$2; shift 2
      ms() { perl -MTime::HiRes=time -e "printf q(%.0f), time * 1000"; }
      started=$(ms); fm_run_timed "$@"; rc=$?
      [ "$rc" -ne 124 ] || [ $(($(ms) - started)) -lt $(($1 * 1000)) ] || : >"$expired"
      exit "$rc"' _ "$ROOT/bin/fm-timeout-lib.sh" "$out.expired" "$script_seconds" "${cmd[@]}")
  fi
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    # The progress runner owns this script's sample and any no-progress stop, so
    # <out>.guarded tells record_script_result not to record the same run twice.
    : >"$out.guarded"
    cmd=(python3 "$ROOT/bin/fm-duration.py" run "test.$script" -- "${cmd[@]}")
  fi
  if [ "$TEST_SLOT_ACTIVE" -eq 1 ]; then
    # Outermost: a waiter holds neither a CPU pass nor any part of the bound. The gate
    # takes the slot and the pass as one acquisition, so no process waits for a pass
    # while it holds a slot (bin/fm-duration.py's header owns the protocol).
    pass_option=()
    if [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
      pass_option=(--cpu-pass "fm-test-run $script")
    elif [ -n "$lease" ]; then
      # Inside a holder with tokens: the gate leases the script's share together with its slot.
      pass_option=(--cpu-pass "fm-test-run $script" --passes "$lease")
      lease=
    fi
    cmd=(python3 "$ROOT/bin/fm-duration.py" gate --log-fd "$CPU_PASS_LOG_FD" \
      --wait-file "$out.slotwait" --pass-wait-file "$out.passwait" --cpu-file "$out.cpu" ${pass_option[@]+"${pass_option[@]}"} \
      "test.$script" -- "${cmd[@]}")
  elif [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
    # The wait file keeps the pass wait out of the script's sample on this route too (FM_TEST_KEY_SLOTS=0 has no gate).
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  if [ -n "$lease" ]; then
    # No per-key gate to lease through (slots off or no helper): lease the share around the script itself.
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --passes "$lease" --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  set +e
  if [ "$stream" -eq 1 ]; then
    "${cmd[@]}"
  elif [ "$PROGRESS_GUARD" -eq 1 ]; then
    "${cmd[@]}" >/dev/null
  else
    "${cmd[@]}" >"$out" 2>&1
  fi
  rc=$?
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] && [ "$rc" -eq 124 ]; then
    printf 'not ok - %s exceeded the per-script bound of %ss and was terminated\n' \
      "$script" "$script_seconds" >>"$out"
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  reap_script_leftovers "$script"
  return "$rc"
}

run_one_serial() {
  local script=$1
  local base family expected out begin_iso begin_ms end_ms end_iso duration rc load_start=
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")
  out="$RUN_TMP/out.$TOTAL"
  begin_iso=$(now_iso)
  if declare -F fm_duration_load >/dev/null 2>&1; then
    load_start=$(fm_duration_load)
  fi
  begin_ms=$(now_ms)

  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$begin_iso" "$script" "$family" "$expected"

  set +e
  # Stream live output while retaining a copy for gate-skip detection.
  run_script_bounded "$script" "$out" 1 "s$TOTAL"
  rc=$?
  set -e
  : "${rc:=1}"

  end_ms=$(now_ms)
  end_iso=$(now_iso)
  duration=$((end_ms - begin_ms - $(slot_wait_ms "$out")))
  if [ "$duration" -lt 0 ]; then
    duration=0
  fi
  record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$load_start"
}

if [ "$JOBS" -eq 1 ]; then
  for script in "${SCRIPTS[@]}"; do
    run_one_serial "$script"
  done
else
  # Bounded concurrent execution for admitted scripts. Each worker gets a
  # private mode-0700 TMPDIR so mktemp roots cannot collide. Native Windows
  # Bash layers report synthetic POSIX modes, so retain chmod there but enforce
  # its observed mode only where the host reports real POSIX permissions.
  # Retries are never used as a green strategy.
  worker_n=0
  active_workers=0
  # Workers drop the home overrides below, so pin the one duration table that
  # both their limit reads and this parent's records use.
  if [ -z "${FM_DURATION_FILE:-}" ] && [ -r "$ROOT/bin/fm-duration.py" ] && command -v python3 >/dev/null 2>&1; then
    if FM_DURATION_FILE=$(python3 "$ROOT/bin/fm-duration.py" path); then
      export FM_DURATION_FILE
    else
      unset FM_DURATION_FILE
    fi
  fi

  worker_root_mode_is_enforceable() {
    case "$(uname -s)" in
      MINGW*|MSYS*) return 1 ;;
      *) return 0 ;;
    esac
  }

  wait_one_job_worker() {
    local slot=$1 pid idx work script rc duration mode out end_iso
    pid=${WORKER_PIDS[$slot]}
    idx=${WORKER_IDX[$slot]}
    script=${WORKER_SCRIPTS[$slot]}
    set +e
    wait "$pid"
    set -e
    unset 'WORKER_PIDS[slot]'
    unset 'WORKER_IDX[slot]'
    unset 'WORKER_SCRIPTS[slot]'
    active_workers=$((active_workers - 1))
    work="$RUN_TMP/w$idx"
    rc=$(cat "$work/exit" 2>/dev/null || echo 1)
    duration=$(cat "$work/duration_ms" 2>/dev/null || echo 0)
    out="$work/output"
    end_iso=$(now_iso)
    # Replay captured output after the worker finishes so markers stay ordered.
    if [ -s "$out" ]; then
      cat "$out"
    fi
    if worker_root_mode_is_enforceable; then
      mode=$(stat -c %a "$work" 2>/dev/null || /usr/bin/stat -f %Lp "$work" 2>/dev/null || echo unknown)
      case "$mode" in
        700|0700) ;;
        *)
          log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
          rc=1
          ;;
      esac
    fi
    record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$(cat "$work/load_start" 2>/dev/null || true)"
  }

  worker_pid_is_running() {
    local want=$1 running inventory="$RUN_TMP/running-pids"
    # Keep `jobs` in this shell. A process substitution runs it in a subshell
    # without this shell's job table on Bash 3.2/5.x, falsely reporting every
    # worker complete and making the scheduler wait for the oldest PID.
    jobs -r -p >"$inventory"
    while IFS= read -r running; do
      [ "$running" = "$want" ] && return 0
    done <"$inventory"
    return 1
  }

  wait_one_completed_job_worker() {
    local slot work
    while :; do
      for slot in "${!WORKER_PIDS[@]}"; do
        work="$RUN_TMP/w${WORKER_IDX[$slot]}"
        if [ -f "$work/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
          wait_one_job_worker "$slot"
          return
        fi
      done
      sleep 0.01
    done
  }

  for script in "${CONCURRENT_SCRIPTS[@]+"${CONCURRENT_SCRIPTS[@]}"}"; do
    if [ "$script" = "$CONCURRENT_PHASE_BREAK" ]; then
      while [ "$active_workers" -gt 0 ]; do
        wait_one_completed_job_worker
      done
      continue
    fi
    while [ "$active_workers" -ge "$JOBS" ]; do
      wait_one_completed_job_worker
    done
    worker_n=$((worker_n + 1))
    work="$RUN_TMP/w$worker_n"
    mkdir -p "$work/tmp"
    chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 worker root $work"
    base=$(basename "$script")
    family=$(family_for_basename "$base")
    expected=$(expected_gate_skip_for_family "$family")
    printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
      "$(now_iso)" "$script" "$family" "$expected"
    (
      trap - EXIT HUP INT TERM
      set +e
      unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
        FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND FM_TASK_ID 2>/dev/null || true
      cd "$ROOT" || exit 1
      if declare -F fm_duration_load >/dev/null 2>&1; then
        fm_duration_load >"$work/load_start"
      fi
      begin_ms=$(now_ms)
      set +e
      RUN_PASS_SHARE=$CONCURRENT_PASS_SHARE
      TMPDIR="$work/tmp" TMP="$work/tmp" run_script_bounded "$script" "$work/output" 0 "w$worker_n"
      rc=$?
      set -e
      end_ms=$(now_ms)
      duration=$((end_ms - begin_ms - $(slot_wait_ms "$work/output")))
      if [ "$duration" -lt 0 ]; then
        duration=0
      fi
      printf '%s\n' "$duration" >"$work/duration_ms"
      printf '%s\n' "$rc" >"$work/exit"
      exit 0
    ) &
    worker_pid=$!
    WORKER_PIDS[worker_n]=$worker_pid
    WORKER_IDX[worker_n]=$worker_n
    WORKER_SCRIPTS[worker_n]=$script
    active_workers=$((active_workers + 1))
  done
  while [ "$active_workers" -gt 0 ]; do
    wait_one_completed_job_worker
  done
  # Unproven remainder, after every concurrent worker has finished.
  for script in "${SERIAL_TAIL_SCRIPTS[@]+"${SERIAL_TAIL_SCRIPTS[@]}"}"; do
    run_one_serial "$script"
  done
fi

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

printf 'FM_TEST_SUMMARY total=%s failed=%s skipped_gate=%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION"

if [ -s "$FAMILIES_TSV" ]; then
  # Stable family summary order by name.
  sort -t$'\t' -k1,1 "$FAMILIES_TSV" | while IFS=$'\t' read -r name count duration failed_count; do
    printf 'FM_TEST_SUMMARY_FAMILY family=%s count=%s duration_ms=%s failed=%s\n' \
      "$name" "$count" "$duration" "$failed_count"
  done
fi

# Slowest scripts (top 15) from records.
if [ -s "$RECORDS" ]; then
  rank=1
  sort -t$'\t' -k5,5nr "$RECORDS" | head -n 15 | while IFS=$'\t' read -r path _family _expected _rc duration _gate; do
    printf 'FM_TEST_SLOWEST rank=%s script=%s duration_ms=%s\n' \
      "$rank" "$path" "$duration"
    rank=$((rank + 1))
  done
fi

if [ -n "$JSON_PATH" ]; then
  mkdir -p "$(dirname "$JSON_PATH")"
  # Families file may be unsorted; write_json reads as-is (deterministic sort in python).
  if [ -s "$FAMILIES_TSV" ]; then
    sort -t$'\t' -k1,1 "$FAMILIES_TSV" -o "$FAMILIES_TSV"
  else
    : >"$FAMILIES_TSV"
  fi
  set +e
  write_json_artifact "$JSON_PATH" \
    "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" "$RUN_ID" \
    "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION" \
    "$SELECTION_DESC" "$RECORDS" "$FAMILIES_TSV"
  json_rc=$?
  set -e
  if [ "$json_rc" -eq 0 ]; then
    log "wrote timing artifact: $JSON_PATH"
  else
    log "timing artifact finalization failed: $JSON_PATH"
    AGG_RC=1
  fi
fi

if [ -n "$MAX_WALL_MS" ]; then
  printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$RUN_DURATION"
  if [ "$RUN_DURATION" -gt "$MAX_WALL_MS" ]; then
    log "wall-clock budget exceeded: ${RUN_DURATION}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
    AGG_RC=1
  fi
fi

if declare -F fm_duration_record >/dev/null 2>&1; then
  fm_duration_record "test-suite.$SELECTION_DESC" "$RUN_DURATION" "$AGG_RC" '' 1 "$RUN_STARTED_LOAD" 0
fi
exit "$AGG_RC"
