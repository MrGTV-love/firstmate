#!/usr/bin/env bash
# Single owner of a ship task's mode-specific "Definition of done" block and of
# the named-head reachability gate that accepts a ship `done:` claim.
# Sourced by bin/fm-brief.sh, which renders it into a generated ship brief, and by
# bin/fm-promote.sh, which renders it into the ship instructions a promoted scout
# receives. Both paths must hand the worker the same contract: a promoted
# no-mistakes worker that never received the ask-user escalation rule or the
# `--yes` ban is the exact delivery hole this single owner exists to close.
# fm_dod_block <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>] [<consent>] [<brief>] [<reconciled-source-sha256>]
# prints the block on stdout with no trailing blank line. The caller validates the
# mode; an unknown mode is refused rather than silently rendered as the pipeline
# contract.
# The optional third argument is the task's full ship-branch name (a project's
# registered prefix may replace the legacy `fm/` one); it defaults to `fm/<task-id>`
# and is the immutable task branch rendered in every delivery contract.
# The optional fifth argument is the task's base branch from bin/fm-brief.sh
# --base-branch; empty means the repository default. A named base is the branch
# the worker starts from, never pushes to, and targets with its pull request, and
# fm_base_branch_valid refuses it where no pull request carries the work.
# The optional sixth argument is the task's recorded upstream consent for a
# firstmate-repository contribution (bin/fm-role-lib.sh owns the boundary): a
# captain-approved <host>/<owner>/<repo> publication scope for this one task,
# rendered as an `upstream-consent=<scope>` suffix token on the Delivery
# contract line so brief, spawn record, and worker instructions agree.
# The seventh argument is the durable task brief used to build the separate
# verification plan; it is required for mode=no-mistakes, which refuses to
# render without it, and unused by the other modes.
# Callers of the gate are bin/fm-crew-state.sh (current-state done),
# bin/fm-pr-check.sh (PR registration), and bin/fm-inactive-reconcile.sh
# (secondmate ledger-first publish of a child done). A ship `done:` is not
# accepted while the named head exists only in the worker's disposable copy.
# Only PR registration, including the merge-time re-record bin/fm-pr-merge.sh
# makes through it, refreshes remote-tracking refs before it refuses
# (fm_dod_named_head_reachable_outside_worktree); the other callers read the
# refs as that refresh left them.
# The check tests that head, not whether some branch moved. In no-mistakes
# mode the pre-validation `done: {summary}` is the pipeline handoff and is
# not gated; only the later CI-ready `done: PR <url> checks green` is, or on a
# Gerrit project the later `done: PR <change url> published for review`. The
# named head is the worker copy's HEAD, except that a done naming the task's
# recorded pr= passes when the forge holds that head: a forge-reported
# pr_head= in no-mistakes mode, or a recorded merge
# (state/<id>.pr-poll-merge-notified). A push to Gerrit's refs/for/ leaves no
# ref a fetch can see, so a done naming a Gerrit change skips the remote-tracking
# reachability test entirely: it passes when that change is already the task's
# recorded pr=, which bin/fm-pr-check.sh writes only after this gate accepted it
# at arming, and otherwise only when forge reads are enabled and a live read shows
# the change's current patch set carrying the worker copy's HEAD tree.
# FM_CREW_STATE_NO_FORGE=1 keeps locally recorded proof and refuses an unrecorded
# Gerrit publication before any live completion query: a recorded Gerrit pr= lets a
# direct-PR done pass without a forge read, while a no-mistakes done still owes the
# task-bound verification-plan evidence below because publication alone never
# certifies validation. Callers must not treat that refusal as working or completed.
# Ordinary forge-backed proof is unchanged when unset.
# A published-for-review report whose URL is not a canonical Gerrit change is refused outright. A squash is a new commit on the
# server's base, so the tree rather than the commit is what names the published
# content. In no-mistakes mode that live read is preceded by
# fm_dod_nm_custody_returned: a copy that publishes before recovering the
# pipeline's fix commits agrees with its own unfixed patch set, so the copy must
# also hold the result of a passed run. These live reads are the one check at the ready
# decision; a later rebase or patch set on the server does not revoke an armed
# task's done. Teardown's landed-work test remains the complete discard gate.
# At merge time bin/fm-pr-check.sh asks fm_dod_task_owns_several_prs first: a
# task that owns several PRs is judged on the head the forge reports for the PR
# the merge call names, not on the worker copy's HEAD, which rests on another
# PR or a local tip there; a single-PR task and a ready claim are not.
# The block opens with the fixed machine-readable "Delivery contract: mode=<mode>"
# line that bin/fm-spawn.sh checks a ship brief against; a forge=gerrit block
# appends " forge=gerrit shape=squash" to that line and a forge=forgejo block
# appends " forge=forgejo". The "Ship branch: <branch>"
# line under it is machine-readable the same way: bin/fm-spawn.sh refuses a ship
# whose spawn-selected branch disagrees with it.
# forge is none|gerrit|forgejo and defaults to none; bin/fm-project-mode.sh's
# header owns what the registry binding means, and this file owns what each
# forge changes for a WORKER (docs/gerrit-forge-integration.md is the gerrit
# design). In the Definition of done, forgejo changes only the CLI a direct-PR
# worker opens its pull request with: tea instead of gh-axi. A forge composes with
# the two modes that publish and is refused on local-only, which publishes
# nothing. On gerrit the worker publishes one squashed change with
# `gerrit-axi publish --squash` instead of opening a pull request: direct-PR does
# that straight away, and no-mistakes first runs the pipeline with its three
# forge-facing steps skipped and recovers the pipeline's own fix commits into its
# branch, because a passed run whose fixes stayed in the gate looks exactly like
# one whose fixes arrived and publishing it ships the unfixed code. Either mode's
# ready report is `done: PR <change url> published for review`; under
# no-mistakes a `note:` line listing each pipeline finding and its fix comes
# first, because the squash's description never shows the fix commits. A stack of
# changes is refused until it can be watched by its membership pinned when its
# watch is armed, because the merge poll watches one change. No contract here
# lets a worker submit, vote on, or abandon a change.
# The two PR-based blocks require a non-draft pull request before the done
# report, read back from the forge; a lane that deliberately holds a draft
# declares a paused wait instead. bin/fm-pr-check.sh refuses to arm merge
# monitoring on a draft through the same reading bin/fm-pr-merge.sh uses.
# This file is the one owner of the no-mistakes `--intent` contract: only the
# brief's `## Captain's intent` subsection plus later captain words, never
# `## Firstmate spec` and never the worker's own tradeoffs.
# Author the subsection body and later relays as the actual words, without
# adding speaker labels or direct address: the heading supplies provenance and
# is not part of --intent. A legacy mixed Task instead marks each captain line
# with `[captain] `; the selector returns its words, not that metadata prefix.
# That selector skips fenced blocks and indented examples like the heading
# reader, so a quoted `Captain:` sample is never authorized intent.
# Previously stored speaker labels remain readable for compatibility only.
# Never scrub literal examples or other content the captain actually supplied.
# The string passed must be self-sufficient - it plus the codebase reconstructs
# roughly the same specification - so a report, decision, or PR the intent
# refers to is written into it as substance, never left as a pointer.
# bin/fm-brief.sh scaffolds those two `# Task` subsections; bin/fm-spawn.sh and
# bin/fm-promote.sh refuse leftover `{TASK}` / `{FIRSTMATE_SPEC}` placeholders
# and a `## Captain's intent` line opening with a Captain label or address
# through the helpers below. Other mentions of `--intent` point here rather than
# restating the rule.
# Executable interface: bash bin/fm-dod-lib.sh --verification-plan <brief>
# prints a verification plan for no-mistakes' --verification-plan FILE input.
# It keeps task criteria, grading, source references and scope evidence separate
# from --intent and renders docs/review-rubric.md for independent readers.
# Task DoD content includes nested headings up to ## How You're Graded; an
# unfenced DoD file directive selects that file's contents instead of the inline
# scaffold, matching the criteria check, and never passes only its path.
# Distinct directives refuse rather than guessing. The separately labeled brief
# grading is retained; a source or snapshot is not proof of adoption or currency.
# Exclusions are gathered from the unfenced lines of every ### Out of scope
# subsection and every legacy column-0 Out of scope: paragraph in # Task
# (including its following list until a blank line), each printed once in order.
# Other spellings, such as a `- Out of scope:` list item, are not extracted.
# A promoted brief, marked by its # Current ship Firstmate spec heading, labels
# that DoD, brief grading and those exclusions as scout-time context; the promoted
# ship intent governs where they conflict, and such a brief is planned even
# without a task Definition Of Done. Any other brief without one is refused
# rather than planned: nothing would grade the task. An unrecognized exclusion
# list never claims none exist and sends the reviewer to the Firstmate spec.
# Unreadable briefs, criteria files or the shared rubric refuse construction
# rather than silently dropping evidence.
# CRLF briefs and criteria are accepted; NUL-bearing input is refused by path.
# Every heredoc here stays outside a command substitution: `VAR=$(cat <<EOF ...)`
# breaks parsing of the whole file on Bash 3.2 (tests/fm-brief.test.sh).
# fm_brief_worker_role owns the ship/scout role scope. bin/fm-spawn.sh is its one
# emitter, supplying it first in every ship/scout launch brief and never to a
# secondmate charter. It names the one task-owned steering inbox without
# relaxing isolation from every other home's endpoint namespace. Like
# fm_brief_intent_overlay it is a distinctly titled launch section that states
# its own precedence, so a brief or project instruction that authors a
# conflicting role is superseded rather than duplicated.
# The code root argument is the Firstmate checkout that holds
# .agents/skills/firstmate-coding-guidelines/SKILL.md. A worker in a Firstmate
# worktree loads that skill by name from its own checkout. A worker whose
# session does not register the skill, such as one in another project's
# worktree, cannot, so the role also names the file as the fallback to read;
# the Claude launch grants the skills directory that holds it.
# It renders docs/review-rubric.md for independent review readers rather than
# pointing at it, because that file is outside the Claude and Rovo read grants;
# a missing rubric fails the role render instead of dropping the criteria.
# For an independent review the role names the reviewed task's durable brief
# (data/<task-id>/brief.md under the home) as the official record of its adopted
# Definition Of Done and grading, with a promoted task's scout-time sections as
# context under its ship spec, which governs where they conflict; it sends the
# reader to the record the assignment names (the assignment's own criteria
# sections for work with no task record) and has it report a missing record
# path, a record that does not open or holds none of those sections, or
# candidate records that disagree to firstmate instead of grading against a
# guess. A differing copy is not such a conflict: the record governs.
# A task id without the path is that gap: in a cold trial a reviewer given only
# the id graded its own brief's sections and a generic code read, never the task's
# record, so the role also states that the work has no criteria to grade against
# until the record is open. "No task record" must be stated by the assignment,
# never inferred from silence, and nothing outside the record is a requirement:
# in a later cold trial a reviewer handed neither treated its own brief as the
# record and blocked the work on something it read in the code.
# The task-specific Definition of Done is the second half of a ship or scout
# brief's completion contract: fm_task_dod_block prints the two sections
# bin/fm-brief.sh scaffolds after the delivery contract above ("## Definition Of
# Done (task)" with five placeholders Firstmate fills from the captain's intent,
# and the fixed "## How You're Graded"), and fm_brief_task_dod_problem is the
# check bin/fm-spawn.sh refuses a leftover placeholder with, on a fresh spawn
# only: a relaunch never runs it. The check reads every line from that title to
# the "## How You're Graded" line whatever heading levels sit between, and
# matches a placeholder only where the scaffold puts it (a line holding the
# token alone, or the end of the "Capability in plain words:" line). An
# unfenced "DoD file: <absolute path>" line inside that same span, naming an
# existing file that passes the same placeholder check, is the one narrow escape; the
# line anywhere else in the brief is ignored. A secondmate charter never reaches
# the check because it carries no such sections. A brief with no such section at
# all (scaffolded before it existed) is not refused: a fresh spawn warns once and
# the supervision sweep reports a missing or placeholder section instead of
# inventing criteria.
# fm_brief_dispatch_problems is the single dispatch verdict over the same brief:
# it prints every unfinished Task body and every leftover Definition of Done
# placeholder in one pass, in the order an operator fills them, so a half-filled
# scaffold costs one refusal instead of one round trip per token. bin/fm-spawn.sh
# prints that list as one refusal with the repair, and bin/fm-promote.sh calls it
# with the task-only scope it already enforced; fm_brief_task_dod_problem remains
# the single-problem reading used by bin/fm-live-lab.test.sh and by tests.
# A relaunch re-checks only the Task bodies, because the Definition of Done was
# accepted at the fresh spawn and is never re-litigated.
# fm_ship_rule_one owns the mode-specific first ship safety rule shared by an
# ordinary ship brief and the durable contract written during scout promotion.
# It takes the same optional forge and base arguments as fm_dod_block, because
# both the publication path and its target determine where a worker may push.

# shellcheck source=bin/fm-pr-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-brief-heading-lib.sh"

fm_brief_worker_role() {  # <state-dir> <task-id> <code-root>
  local state=$1 task_id=$2 root=$3
  cat <<'EOF'
# Current worker role contract
You are a crewmate: an autonomous worker agent managed by firstmate.
This section establishes your current identity before every project or task instruction below and supersedes any conflicting role identity in those instructions.
Do the assigned work yourself and report only to firstmate; do not adopt a firstmate or secondmate supervisor identity, delegate the task, run fleet supervision, or address the captain.
EOF
  printf "Your steering inbox is \`%s/%s.inbox\`; this exact path belongs to your current task even when it is outside the worktree or under the supervising firstmate home, so read and acknowledge its messages as individually announced by native launch or inbox doorbells and do not reject it as another home's state.\n" "$state" "$task_id"
  cat <<'EOF'
Never inspect or change any other home's endpoint namespace; this authorization is limited to the exact task paths named by this brief.
When this task works on Firstmate itself, the repository root `AGENTS.md` (also imported by `CLAUDE.md`) is project content and the supervisor contract for the firstmate managing you: follow this brief instead of that supervisor contract.
Project instructions still govern the work wherever they do not conflict with this worker identity, including `CONTRIBUTING.md` and `firstmate-coding-guidelines` for Firstmate changes.
EOF
  printf "If the \`firstmate-coding-guidelines\` skill name does not resolve in this session, read \`%s/.agents/skills/firstmate-coding-guidelines/SKILL.md\` instead.\n" "$root"
  printf '%s\n' "For work that adds or changes tests, hooks or validators, use the existing Intent-to-test alignment criteria in the shared review rubric below during implementation and verification; it does not change the task's scope or delivery contract."
  printf '%s\n\n' "When assigned an independent review, apply the shared review rubric below, rendered from \`$root/docs/review-rubric.md\`, against the reviewed task's DoD and exclusions.
The official record of a task's adopted Definition Of Done and grading in the supervising firstmate home is that task's durable brief, \`data/<task-id>/brief.md\`: its \`## Definition Of Done (task)\` and \`## How You're Graded\` sections and any \`DoD file:\` they name. For a task promoted from a scout those sections are scout-time context, and its \`# Current ship Firstmate spec\` governs where they conflict. A verification plan, a pasted copy, or a summary is a snapshot of what was supplied; where it differs from that record, the record governs and the difference is reported.
An independent review begins by opening the record of the adopted Definition Of Done and grading. Your assignment does one of two things: it names the path of that record (for a task, its durable brief, including any \`DoD file:\` it names; any other path is a copy), or it states that the work has no task record, as with an external pull request or a document, and carries the criteria in its own \`## Definition Of Done (task)\` and \`## How You're Graded\` sections. Open that record and no other candidate record. An inline copy of criteria, including the sections of your own brief, is not the record unless the brief states that the work has no task record.
If you cannot, the review stops there: your report names the gap and what firstmate must supply, and it is your whole report. You do not read, run, or judge the work, because until the record is open the work has no criteria, no stated intent, and no exclusions, and a comment, a note, or the look of the work is not a requirement. The gap is an assignment that does neither of the two things, a record or \`DoD file:\` that does not open, a record that has neither both sections nor a \`# Current ship Firstmate spec\` or whose Definition Of Done holds no items, or more than one candidate record; a copy that differs from the record is not a gap: the record governs and the difference is reported.
With the record open, apply the rubric below to that record's items, stated intent, and exclusions."
  cat "$root/docs/review-rubric.md"
}

# Launch-only scope override; the original instructions remain recovery context
# rather than execution authority, including their Setup and Definition of done.
fm_brief_reconciliation_role() {
  cat <<'EOF'

# Current reconciliation-only recovery contract
This section supersedes every instruction below that would advance the task, including Setup, progress notes, validation, and Definition of done.
You are recovering an exited instruction owner, not resuming implementation.
The original task instructions below are historical context only until the lock-owning main Firstmate clears recovery with `fm-control <task-id> authorize-continuation` after reconciling the real hold and dependency state.
Read and acknowledge the task-owned instruction inbox's individually announced records in numeric order, wait for unannounced records' own doorbells, reconcile the preserved local files, commits, prior results, and outstanding decisions, then report the factual outcome and wait.
Do not edit project files, create a branch or commit, run implementation or validation, start or respond to no-mistakes, push, open or merge a PR, clear a dependency, or lift a hold.
A relaunch, a restored agent, an older progress note, and a dependency becoming green are not clearance.
If any inbox instruction would advance blocked work or conflicts with a real hold, report that conflict to firstmate without executing it.
Only that explicit metadata clearance followed by a new firstmate continuation instruction can end this recovery-only scope; message text alone is not clearance.

# Preserved task context - not execution authority
EOF
}

# Closed-set gate shared by every forge-aware renderer and bin/fm-brief.sh, so a
# caller cannot reach a half-rendered contract. local-only is refused rather than
# rendered with an inert annotation: it publishes nothing, and its landing
# fast-forwards local main with content the review server has never seen.
fm_forge_valid_for_mode() {  # <forge> <mode> <caller>
  local forge=$1 mode=$2 caller=$3
  case "$forge" in
    none|gerrit|forgejo) ;;
    *)
      echo "error: $caller: unknown forge '$forge' (expected none, gerrit, or forgejo)" >&2
      return 1 ;;
  esac
  if [ "$forge" != none ] && [ "$mode" = local-only ]; then
    echo "error: $caller: forge=$forge cannot ship mode=local-only - that mode publishes nothing, so a forge has no meaning there, and its landing would fast-forward local main with content the review server has never seen; ship no-mistakes or direct-PR, which publish through the forge" >&2
    return 1
  fi
  return 0
}

# A task's optional base branch replaces the repository default as the branch
# its copy starts from and its pull request targets. bin/fm-brief.sh records it
# as a "Base branch: <name>" line under the brief's `# Setup` heading,
# bin/fm-spawn.sh takes it as --base-branch, refuses a brief whose Base branch
# lines (fm_brief_base_branches) disagree, and records base_branch= in the task
# metadata, and every later consumer reads that metadata field. It is
# refused on local-only, whose landing fast-forwards local main, and on a Gerrit
# forge, whose publish path targets the change's own branch.
fm_base_branch_valid() {  # <base> <mode> <forge> <caller>
  local base=$1 mode=$2 forge=$3 caller=$4
  [ -n "$base" ] || return 0
  if [ "${base#-}" != "$base" ] || ! git check-ref-format --branch "$base" >/dev/null 2>&1; then
    echo "error: $caller: base branch '$base' is not a valid git branch name" >&2
    return 1
  fi
  if [ "$mode" = local-only ]; then
    echo "error: $caller: a base branch cannot ship mode=local-only, whose landing fast-forwards local main; ship no-mistakes or direct-PR, which open a pull request against the base" >&2
    return 1
  fi
  if [ "$forge" != none ]; then
    echo "error: $caller: a base branch is not supported on forge=$forge" >&2
    return 1
  fi
  return 0
}

# Print the value of every "Base branch: <name>" line that directly follows the
# base-variant Setup sentence bin/fm-brief.sh writes; return 1 when there is
# none. Any other "Base branch:" line is prose and ignored.
fm_brief_base_branches() {  # <brief>
  awk '
    { sub(/\r$/, "") }
    setup && sub(/^Base branch: /, "") { print; n++ }
    { setup = /^You are in a disposable git worktree of .*, at a detached HEAD on a clean copy of its base branch\.$/ }
    END { exit !n }
  ' "$1"
}

fm_ship_rule_one() {  # <no-mistakes|direct-PR|local-only> <task-id> [branch] [<forge>] [<base>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-}
  local branch=${3:-fm/$id} target='the default branch'
  fm_forge_valid_for_mode "$forge" "$mode" fm_ship_rule_one || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_ship_rule_one || return 1
  [ -z "$base" ] || target="the base branch \`$base\` or the default branch"
  if [ "$forge" = gerrit ]; then
    printf '%s\n' "1. Never push with git and never create a change except through the one \`gerrit-axi publish --squash\` your Definition of done names. Never run \`gerrit-axi submit\`, never vote or review a change by any path, including \`gerrit review\` or a label option on a push, and never abandon one: a human reviewer approves and submits it on the server."
    return 0
  fi
  case "$mode" in
    direct-PR)
      printf '%s\n' "1. Never push to $target (push only your \`$branch\` branch). Never merge a PR."
      ;;
    local-only)
      printf '%s\n' "1. Never push to any remote and never open a PR. Work only on your \`$branch\` branch; firstmate handles the merge into local \`main\`."
      ;;
    no-mistakes)
      printf '%s\n' "1. Never push to $target. Never merge a PR."
      ;;
    *)
      echo "error: fm_ship_rule_one: unknown delivery mode '$mode'" >&2
      return 1
      ;;
  esac
}

# The task Definition of Done placeholders, in scaffold order, as
# "<token>|<section it sits in>" pairs.
FM_TASK_DOD_SECTION_TITLE='## Definition Of Done (task)'
FM_TASK_DOD_GRADED_TITLE="## How You're Graded"
FM_TASK_DOD_PLACEHOLDERS=(
  "{DOD_CAPABILITY}|$FM_TASK_DOD_SECTION_TITLE"
  "{DOD_MANDATORY_ITEMS}|### Mandatory items"
  "{DOD_SUPPORTING_ITEMS}|### Supporting items"
  "{DOD_HARD_GATES}|### Hard gates"
  "{DOD_HONESTY_RULE}|### Honesty rule"
)

# A ship PR's size budget: changed lines (added plus deleted) against its base.
# A ship brief's task Definition Of Done declares it on one unfenced column-0
# line, `PR size budget: <N> changed lines`, with 1 <= N <= FM_PR_SIZE_CEILING.
# Work larger than the ceiling ships as stacked slices: one ship brief per slice,
# each adding `Stacked slice: <k>/<n>` (2 <= n, 1 <= k <= n) beside its own
# budget line, which the same ceiling bounds, and carrying its own Definition Of
# Done. bin/fm-brief.sh scaffolds the line with {PR_SIZE_BUDGET}; a fresh ship
# spawn refuses a brief with a Definition Of Done section whose declaration is
# missing, a placeholder, malformed, conflicting or above the ceiling
# (fm_brief_dispatch_problems' ship scope); scouts, charters, promotions and
# relaunches are not checked. bin/fm-prepush-check.sh --brief enforces the
# declared budget, or the ceiling for a brief that declares none, on the diff.
FM_PR_SIZE_CEILING=3000
FM_PR_SIZE_SPLIT_HINT="split the work into stacked slices: one ship brief per slice, each with \`Stacked slice: <k>/<n>\`, its own \`PR size budget: <N> changed lines\` of at most $FM_PR_SIZE_CEILING, and its own Definition Of Done"

# Print the declared budget and return 0; print nothing and return 1 when the
# task Definition Of Done section declares none; print one problem line, which
# always starts "PR size budget", and return 2 otherwise.
fm_brief_pr_size_budget() {  # <brief>
  local lines out rc=0
  lines=$(fm_brief_heading_parse "$1" "$FM_TASK_DOD_SECTION_TITLE" unfenced-body "$FM_TASK_DOD_GRADED_TITLE") || {
    printf 'PR size budget: unable to read %s\n' "$1"
    return 2
  }
  out=$(printf '%s\n' "$lines" | awk -v ceiling="$FM_PR_SIZE_CEILING" -v hint="$FM_PR_SIZE_SPLIT_HINT" '
    { sub(/\r$/, ""); sub(/[ \t]+$/, "") }
    /^PR size budget:/ { if (nb++ && $0 != b) bconf = 1; b = $0; next }
    /^Stacked slice:/ { if (ns++ && $0 != s) sconf = 1; s = $0; next }
    END {
      if (bconf) { print "PR size budget: conflicting `PR size budget:` lines; declare one"; exit 2 }
      if (sconf) { print "PR size budget: conflicting `Stacked slice:` lines; declare one"; exit 2 }
      if (ns) {
        if (s !~ /^Stacked slice: [1-9][0-9]*\/[1-9][0-9]*$/ || length(s) > 24) { printf "PR size budget: invalid %s; write `Stacked slice: <k>/<n>`\n", s; exit 2 }
        split(substr(s, 16), kn, "/")
        if (kn[2] + 0 < 2 || kn[1] + 0 > kn[2] + 0) { printf "PR size budget: invalid %s; a stack has n >= 2 slices and 1 <= k <= n\n", s; exit 2 }
      }
      if (!nb) {
        if (ns) { printf "PR size budget: %s declares no per-slice budget; add `PR size budget: <N> changed lines` with N at most %d\n", s, ceiling; exit 2 }
        exit 1
      }
      if (b ~ /\{PR_SIZE_BUDGET\}/) { print "PR size budget still holds {PR_SIZE_BUDGET}"; exit 2 }
      if (b !~ /^PR size budget: [1-9][0-9]* changed lines$/ || length(b) > 40) { printf "PR size budget: invalid %s; write `PR size budget: <N> changed lines`\n", b; exit 2 }
      n = substr(b, 17) + 0
      if (n > ceiling) {
        if (ns) printf "PR size budget: %d changed lines for %s exceeds the %d-line ceiling for one PR; split this slice further\n", n, s, ceiling
        else printf "PR size budget: %d changed lines exceeds the %d-line ceiling for one PR; %s\n", n, ceiling, hint
        exit 2
      }
      print n
    }') || rc=$?
  case "$rc" in
    0) printf '%s\n' "$out"; return 0 ;;
    1) return 1 ;;
    2) printf '%s\n' "$out"; return 2 ;;
    *) printf 'PR size budget: unable to inspect %s (exit %s)\n' "$1" "$rc"; return 2 ;;
  esac
}

# Print why a ship brief's size budget cannot be dispatched and return 0;
# return 1 and print nothing when it declares a sound one.
fm_brief_pr_size_budget_problem() {  # <brief>
  local out rc=0
  out=$(fm_brief_pr_size_budget "$1") || rc=$?
  case "$rc" in
    0) return 1 ;;
    1)
      # shellcheck disable=SC2016 # Backticks are literal Markdown in the printed problem.
      printf 'PR size budget: none declared in %s; add the unfenced line `PR size budget: <N> changed lines` with N at most %s, or %s\n' "$FM_TASK_DOD_SECTION_TITLE" "$FM_PR_SIZE_CEILING" "$FM_PR_SIZE_SPLIT_HINT" ;;
    *) printf '%s\n' "$out" ;;
  esac
  return 0
}

# The one definition of a mandatory item's shape. An item starts its own line
# with an id matching FM_DOD_ITEM_ID_PATTERN followed by the lead field, then
# carries every trailing field as a labeled nonempty value; the Authority field
# holds one of FM_DOD_AUTHORITIES. The one optional field, Stage, marks an item
# whose evidence can exist only after merge, install or release; its only value
# is FM_DOD_STAGES, and an item without it is due now. The scaffold, the
# criteria parser, the verification-plan builder and `--shape` all render or
# read it from here, and the tiered parser reads its Stage field and values
# from here too.
FM_DOD_ITEM_ID_PATTERN='[A-Za-z][A-Za-z0-9_.-]*'
FM_DOD_ITEM_LEAD='Source'
FM_DOD_AUTHORITY_FIELD='Authority'
FM_DOD_ITEM_FIELDS="Expected|Verify|Edge/negative|Evidence place|$FM_DOD_AUTHORITY_FIELD"
FM_DOD_AUTHORITIES='agent|gate|grader'
FM_DOD_STAGE_FIELD='Stage'
FM_DOD_STAGES='after-merge'
# Both criteria parses, and the section and mandatory-items reads that feed
# them, print this as their last line when they read the whole text, so a parse
# or read that failed or stopped short is a problem, never fewer items.
FM_DOD_PARSE_DONE='fm-dod-parse: complete'

# Render the item shape: `template` is the one-line item form, `authorities`
# the allowed Authority values in prose, `rule` the sentence the scaffold and
# plan refusals print, and `shape` (the `--shape` interface) every part as
# key=value lines.
fm_dod_item_shape() {  # <template|authorities|rule|shape>
  local -a fields values
  local field template words count i
  IFS='|' read -ra fields <<<"$FM_DOD_ITEM_FIELDS"
  IFS='|' read -ra values <<<"$FM_DOD_AUTHORITIES"
  template="<ID> $FM_DOD_ITEM_LEAD: ..."
  for field in "${fields[@]}"; do
    template+=" $field: ..."
  done
  count=${#values[@]}
  words=${values[0]}
  for ((i = 1; i < count; i++)); do
    if [ "$i" -lt $((count - 1)) ]; then
      words+=", ${values[i]}"
    elif [ "$count" -eq 2 ]; then
      words+=" or ${values[i]}"
    else
      words+=", or ${values[i]}"
    fi
  done
  case "$1" in
    template) printf '%s\n' "$template" ;;
    authorities) printf '%s\n' "$words" ;;
    rule)
      # shellcheck disable=SC2016 # Backticks are literal Markdown in the printed rule.
      printf 'Each mandatory item starts its own line as `%s`, with an id matching `%s` that is unique within the section and every field nonempty; %s is exactly %s; an item whose evidence can exist only after merge, install or release adds `%s: %s`.\n' \
        "$template" "$FM_DOD_ITEM_ID_PATTERN" "$FM_DOD_AUTHORITY_FIELD" "$words" "$FM_DOD_STAGE_FIELD" "$FM_DOD_STAGES" ;;
    shape)
      printf 'id=%s\nlead=%s\nfields=%s\nauthority_field=%s\nauthorities=%s\nstage_field=%s\nstages=%s\nitem=%s\nrule=%s\n' \
        "$FM_DOD_ITEM_ID_PATTERN" "$FM_DOD_ITEM_LEAD" "$FM_DOD_ITEM_FIELDS" "$FM_DOD_AUTHORITY_FIELD" \
        "$FM_DOD_AUTHORITIES" "$FM_DOD_STAGE_FIELD" "$FM_DOD_STAGES" "$template" "$(fm_dod_item_shape rule)" ;;
    *) echo "error: fm_dod_item_shape: unknown rendering '$1'" >&2; return 2 ;;
  esac
}

fm_task_dod_block() {  # [ship]
  cat <<'EOF'
## Definition Of Done (task)
These are the criteria this task is graded against.
Firstmate fills each placeholder from the Captain's intent above, as observable outcomes with exact literals copied from their sources.
If the criteria live in a finished file instead, an unfenced line `DoD file: <absolute path>` inside this section points to it; a fresh spawn checks that file once, and you read it before you start.
EOF
  if [ "${1:-}" = ship ]; then
    printf '\nPR size budget: {PR_SIZE_BUDGET} changed lines\n'
    printf "Firstmate replaces {PR_SIZE_BUDGET} with this PR's budget of added plus deleted lines against its base, at most %s; a fresh spawn checks the line, and the pre-push preflight measures the diff against it.\n" "$FM_PR_SIZE_CEILING"
    printf 'Larger work does not fit one brief: %s.\n' "$FM_PR_SIZE_SPLIT_HINT"
  fi
  cat <<'EOF'

Capability in plain words: {DOD_CAPABILITY}

### Mandatory items
Write at least one item.
EOF
  fm_dod_item_shape rule
  cat <<'EOF'
A fresh spawn checks this shape and refuses an empty item list, a missing or duplicate id, or a missing, empty, or invalid field.
The shape check is mechanical: the independent grader still decides whether each item is true and complete.
{DOD_MANDATORY_ITEMS}

### Supporting items
{DOD_SUPPORTING_ITEMS}

### Hard gates
{DOD_HARD_GATES}

### Honesty rule
{DOD_HONESTY_RULE}

## How You're Graded
- A session that did not build this work grades it, against the items above and the evidence places they name.
- Each mandatory item is graded Passed, Failed, Unverified, or Blocked, the grades of the `assess-done-and-grade` skill. A Failed mandatory item is release-blocking and fails the task; an item marked `Stage: after-merge` is graded Planned until a downstream step produces its evidence and does not by itself block proceeding, while any other item not Passed blocks until its evidence or the owner's decision is obtained.
- Supporting items earn partial credit and never offset a failed mandatory item.
- A crossed hard gate fails the task. Stop and report it.
- Your `done:` status line is a signal to start checking, not a pass. Credit comes from the evidence, never from a claim.
EOF
}

# Print the first leftover placeholder as "<section> still holds <token>" in
# text and return 0 when the text carries one; return 1 when it carries none. A
# token counts only where the scaffold puts it: a line holding it alone, or the
# end of the "Capability in plain words:" line.
fm_dod_text_placeholder() {  # <text>
  local pair token section
  for pair in "${FM_TASK_DOD_PLACEHOLDERS[@]}"; do
    token=${pair%%|*}
    section=${pair#*|}
    if printf '%s\n' "$1" | awk -v token="$token" '
      {
        line = $0
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      }
      line == token { found = 1; exit }
      token == "{DOD_CAPABILITY}" && index(line, "Capability in plain words:") == 1 && substr(line, length(line) - length(token) + 1) == token { found = 1; exit }
      END { exit !found }
    '; then
      printf '%s still holds %s\n' "$section" "$token"
      return 0
    fi
  done
  return 1
}

# Print one "<section> still holds <token>" line for every task Definition of
# Done placeholder still standing in <text>, in scaffold order, and return 0
# when at least one remains; return 1 when none does. The match rules are
# fm_dod_text_placeholder's, so a token counts only where the scaffold puts it.
fm_dod_text_problem_list() {  # <text>
  local pair token section remaining=1
  for pair in "${FM_TASK_DOD_PLACEHOLDERS[@]}"; do
    token=${pair%%|*}
    section=${pair#*|}
    if printf '%s\n' "$1" | awk -v token="$token" '
      {
        line = $0
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      }
      line == token { found = 1; exit }
      token == "{DOD_CAPABILITY}" && index(line, "Capability in plain words:") == 1 && substr(line, length(line) - length(token) + 1) == token { found = 1; exit }
      END { exit !found }
    '; then
      printf '%s still holds %s\n' "$section" "$token"
      remaining=0
    fi
  done
  return "$remaining"
}

# The body of the `### Mandatory items` subsection in <text>, or the whole
# <text> when that heading is absent. The caller decides whether the heading is
# required: an inline Definition of Done requires it, while a separate DoD file
# may hold only the item list. Its last line is FM_DOD_PARSE_DONE, printed only
# once the read has finished.
fm_dod_mandatory_body() {  # <text> <inline|file>
  local text=$1 scope=$2 end='### Supporting items'
  if [ "$scope" = inline ] \
    || printf '%s\n' "$text" | fm_brief_heading_parse - "### Mandatory items" present >/dev/null; then
    end=''
    if printf '%s\n' "$text" | fm_brief_heading_parse - "### Supporting items" present >/dev/null; then
      end='### Supporting items'
    elif printf '%s\n' "$text" | fm_brief_heading_parse - "### Hard gates" present >/dev/null; then
      end='### Hard gates'
    elif printf '%s\n' "$text" | fm_brief_heading_parse - "### Honesty rule" present >/dev/null; then
      end='### Honesty rule'
    fi
    printf '%s\n' "$text" | fm_brief_heading_parse - "### Mandatory items" body "$end" "$FM_DOD_PARSE_DONE"
    return 0
  fi
  printf '%s\n%s\n' "$text" "$FM_DOD_PARSE_DONE"
}

# Print every structural problem in one mandatory-items body and return 0 when
# at least one exists; return 1 and print nothing when the body has at least one
# well-formed item. This is an objective shape check, not a judgment that the
# criteria are semantically adequate: a reviewer still grades whether each item
# is true and complete.
#
# The shape is fm_dod_item_shape's: an item starts its own line with its id
# and the lead field (an optional `-`, `*`, or `+` list marker is allowed; a
# heading line is never an item), and the trailing fields follow as labels with
# nonempty values, either on the item line or on continuation lines up to the
# next label, item, or heading. The optional Stage field holds only a value of
# FM_DOD_STAGES. The Authority and Stage values take no continuation, so prose
# after them is not part of the item. Ids are unique. Text outside an item,
# such as the scaffold's own instruction line, is not itself a criterion and is
# ignored; a label-led line with no item id, or an item header whose id is
# followed by a closed annotation such as `*(mandatory)*` or a tier/item-header
# annotation such as `mandatory` before the lead field, is reported instead of
# silently dropped, and so is a parse that does not finish.
# With emit-ids 1 it also prints each item as a tab-led `mandatory`, stage
# (now or the Stage value) and id line for fm_dod_item_ids, whatever its problems.
fm_dod_criteria_problem() {  # <mandatory-items-body> [emit-ids]
  local body=$1 out
  out=$(printf '%s\n' "$body" | awk -v idre="^($FM_DOD_ITEM_ID_PATTERN)\$" -v lead="$FM_DOD_ITEM_LEAD" \
    -v emit_ids="${2:-0}" -v fields="$FM_DOD_ITEM_FIELDS" -v authority_field="$FM_DOD_AUTHORITY_FIELD" \
    -v authorities="$FM_DOD_AUTHORITIES" -v authority_words="$(fm_dod_item_shape authorities)" \
    -v stage_field="$FM_DOD_STAGE_FIELD" -v stages="$FM_DOD_STAGES" \
    -v template="$(fm_dod_item_shape template)" -v done_marker="$FM_DOD_PARSE_DONE" '
    BEGIN {
      labelre = lead "|" fields "|" stage_field
      gsub(/ /, "[ \t]+", labelre)
      labelre = "^(" labelre "):"
      n_auth = split(authorities, allowed, "|")
      for (i = 1; i <= n_auth; i++) allowed_set[allowed[i]] = 1
      n_stage = split(stages, stage_list, "|")
      for (i = 1; i <= n_stage; i++) stage_set[stage_list[i]] = 1
    }
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    function clear() {
      for (k in seen) delete seen[k]
      for (k in value) delete value[k]
    }
    # Split inline `Label: value` fields out of <text>, appending the untagged
    # leading segment to the current field. The field labels are fixed, so a
    # newline inserted after each recognized label is an unambiguous separator.
    function consume(text,   work, parts, m, j, part, q, label, val, n) {
      n = split(fields "|" stage_field, fn, "|")
      work = text
      for (j = 1; j <= n; j++) gsub("([ \t])" fn[j] ":", "\n&", work)
      m = split(work, parts, "\n")
      if (field != "") value[field] = trim(value[field] " " parts[1])
      for (j = 2; j <= m; j++) {
        part = trim(parts[j])
        q = index(part, ":")
        if (q < 2) continue
        label = trim(substr(part, 1, q - 1))
        val = trim(substr(part, q + 1))
        if (label in seen) {
          print "mandatory item " id " repeats " label
          bad = 1
        }
        seen[label] = 1
        value[label] = val
        field = label
      }
    }
    function finish(   stage) {
      if (id == "") return
      count++
      # Stage is optional; when present its one value is required, and an item without it is due now.
      stage = "now"
      if (stage_field in seen) {
        stage = trim(value[stage_field])
        gsub(/[.;,]+$/, "", stage)
        if (stage == "") {
          print "mandatory item " id " has an empty " stage_field
          bad = 1
        } else if (!(tolower(stage) in stage_set)) {
          print "mandatory item " id " has " stage_field " " stage ", not " stages
          bad = 1
        }
        stage = tolower(stage) in stage_set ? tolower(stage) : "now"
      }
      if (emit_ids) print "\tmandatory\t" stage "\t" id
      if (id in seen_id) {
        print "mandatory item id " id " is duplicated"
        bad = 1
      } else {
        seen_id[id] = 1
      }
      n = split(lead "|" fields, req, "|")
      for (i = 1; i <= n; i++) {
        f = req[i]
        if (!(f in seen)) {
          print "mandatory item " id " is missing " f
          bad = 1
        } else if (trim(value[f]) == "") {
          print "mandatory item " id " has an empty " f
          bad = 1
        }
      }
      auth = trim(value[authority_field])
      gsub(/[.;,]+$/, "", auth)
      if (auth != "" && !(tolower(auth) in allowed_set)) {
        print "mandatory item " id " has " authority_field " " auth ", not " authority_words
        bad = 1
      }
      id = ""
      field = ""
      clear()
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[ \t]*$/) next
      s = trim(line)

      # A fenced example is never parsed as an item, a field label, or a
      # heading. Its nonblank content still belongs to the current field, so a
      # legitimate command fence under Verify is not discarded.
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      if (marker_len >= 3) {
        rest = substr(scan, marker_len + 1)
        if (!in_fence) {
          in_fence = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          in_fence = 0
        }
        next
      }
      if (in_fence) {
        if (id != "" && field != "" && field != authority_field && field != stage_field) value[field] = value[field] " " s
        next
      }

      if (s ~ /^#{1,6}([ \t]|$)/) { finish(); next }
      # An item header carries its id and the lead field on one line.
      p = index(s, lead ":")
      if (p > 1 && substr(s, p - 1, 1) ~ /[ \t]/) {
        prefix = trim(substr(s, 1, p - 1))
        sub(/^[-*+][ \t]+/, "", prefix)
        candidate = trim(prefix)
        sub(/[.:)]+$/, "", candidate)
        # The scaffold instruction line mentions the lead field too; only a
        # lone id token starts an item, and other prose is ignored. A header
        # whose id is followed by a closed annotation such as `*(mandatory)*`,
        # by a tier/stage word, or by an annotation after an item-like id
        # before `Source:` is an item this shape cannot read, so it is named
        # rather than dropped; colon-labeled bullets and prose whose label sits
        # inside an unclosed bracket or paren (such as a Markdown link) stay ignored.
        if (candidate !~ idre) {
          raw_word = prefix
          sub(/[ \t].*$/, "", raw_word)
          rest = trim(substr(prefix, length(raw_word) + 1))
          word = raw_word
          sub(/[.:),]+$/, "", word)
          is_id_like = (word ~ idre && (word ~ /[0-9_.-]/ || word ~ /^[A-Z][A-Z]+$/))
          is_tier_word = (word ~ idre && tolower(rest) ~ /^[*_]*(mandatory|supporting|after-merge)[*_]*$/)
          is_closed_ann = (word ~ idre && (rest ~ /^[*_]*\([^()]*\)[*_]*$/ || rest ~ /^[*_]*\[[^]]*\][*_]*$/))
          if (raw_word !~ /:$/ && rest !~ /`/ && rest !~ /^[*_]*\[[^]]*$/ && rest !~ /^[*_]*\([^)]*$/ \
              && (is_closed_ann || (rest != "" && (is_id_like || is_tier_word)))) {
            finish()
            print "mandatory item " word " has " rest " between its id and " lead ":, so it cannot be read"
            bad = 1
          }
          next
        }
        finish()
        id = candidate
        field = lead
        seen[field] = 1
        value[field] = ""
        consume(substr(s, p + length(lead) + 1))
        next
      }
      if (s ~ labelre) {
        if (id == "") {
          print "mandatory item has no id: " s
          bad = 1
          next
        }
        q = index(s, ":")
        label = trim(substr(s, 1, q - 1))
        gsub(/[ \t]+/, " ", label)
        if (label in seen) {
          print "mandatory item " id " repeats " label
          bad = 1
        }
        seen[label] = 1
        value[label] = ""
        field = label
        consume(substr(s, q + 1))
        next
      }
      if (id != "" && field != "" && field != authority_field && field != stage_field) value[field] = value[field] " " s
    }
    END {
      finish()
      if (count == 0) {
        print "no mandatory item in the shape " template
        bad = 1
      }
      print done_marker
      exit !bad
    }
  ')
  if [ "${out##*$'\n'}" != "$FM_DOD_PARSE_DONE" ]; then
    printf 'legacy criteria parser did not finish\n'
    return 0
  fi
  out=${out%"$FM_DOD_PARSE_DONE"}
  out=${out%$'\n'}
  [ -z "$out" ] && return 1
  printf '%s\n' "$out"
  return 0
}

# Print the first structural criteria problem; return 1 when none exists.
fm_dod_criteria_text_problem() {  # <text> <inline|file>
  local problems
  problems=$(fm_dod_criteria_text_problem_list "$1" "$2") || return 1
  printf '%s\n' "${problems%%$'\n'*}"
}

# Validate the defining skill's tiered criteria or the existing Firstmate shape.
# Canonical groups are checked together, including supporting items; legacy
# supporting prose remains outside the legacy mandatory-item check.
# With emit-ids 1 the parse also prints each item it reads as a tab-led tier,
# stage and id line; fm_dod_item_ids is the only caller that sets it.
fm_dod_criteria_text_problem_list() {  # <text> <inline|file> [emit-ids]
  local text=$1 scope=$2 emit=${3:-0} body parser out rc legacy_mode=0 legacy_prose_start=0 mandatory_heading=0
  parser="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-dod-canonical.awk"
  if [ ! -f "$parser" ] || [ ! -r "$parser" ]; then
    printf 'canonical criteria parser is not a readable file: %s\n' "$parser"
    return 0
  fi
  if printf '%s\n' "$text" | fm_brief_heading_parse - '## Definition Of Done' present >/dev/null; then
    text=$(printf '%s\n' "$text" | fm_brief_heading_parse - '## Definition Of Done' body "$FM_TASK_DOD_GRADED_TITLE" \
      "$FM_DOD_PARSE_DONE")
    if [ "${text##*$'\n'}" != "$FM_DOD_PARSE_DONE" ]; then
      printf 'Definition Of Done section reader did not finish\n'
      return 0
    fi
    text=$(printf '%s' "${text%"$FM_DOD_PARSE_DONE"}")
  fi
  if printf '%s\n' "$text" | fm_brief_heading_parse - '### Mandatory items' present >/dev/null; then
    mandatory_heading=1
  fi
  body=$(fm_dod_mandatory_body "$text" "$scope")
  if [ "${body##*$'\n'}" != "$FM_DOD_PARSE_DONE" ]; then
    printf 'mandatory items reader did not finish\n'
    return 0
  fi
  body=$(printf '%s' "${body%"$FM_DOD_PARSE_DONE"}")
  if [ "$mandatory_heading" -eq 1 ] || [ "$scope" = file ]; then
    rc=0
    printf '%s\n' "$body" | awk -v action=legacy -v legacy_id_pattern="$FM_DOD_ITEM_ID_PATTERN" \
      -v legacy_lead="$FM_DOD_ITEM_LEAD" -f "$parser" || rc=$?
    case "$rc" in
      0) legacy_mode=1; [ "$mandatory_heading" -eq 0 ] || legacy_prose_start=1 ;;
      1) ;;
      *) printf 'legacy criteria detection failed with exit %s\n' "$rc"; return 0 ;;
    esac
  fi
  rc=0
  printf '%s\n' "$text" | awk -v action=detect -v legacy_id_pattern="$FM_DOD_ITEM_ID_PATTERN" \
    -v legacy_lead="$FM_DOD_ITEM_LEAD" -v legacy_mode="$legacy_mode" \
    -v legacy_prose_start="$legacy_prose_start" -v stage_field="$FM_DOD_STAGE_FIELD" -f "$parser" || rc=$?
  case "$rc" in
    0)
      rc=0
      out=$(printf '%s\n' "$text" | awk -v action=check -v legacy_id_pattern="$FM_DOD_ITEM_ID_PATTERN" \
        -v legacy_lead="$FM_DOD_ITEM_LEAD" -v authorities="$FM_DOD_AUTHORITIES" -v emit_ids="$emit" \
        -v stage_field="$FM_DOD_STAGE_FIELD" -v stages="$FM_DOD_STAGES" -v done_marker="$FM_DOD_PARSE_DONE" \
        -f "$parser") || rc=$?
      if [ "$rc" -gt 1 ]; then
        printf 'canonical criteria parser failed with exit %s\n' "$rc"
        return 0
      fi
      if [ "${out##*$'\n'}" != "$FM_DOD_PARSE_DONE" ]; then
        printf 'canonical criteria parser did not finish\n'
        return 0
      fi
      out=${out%"$FM_DOD_PARSE_DONE"}
      out=${out%$'\n'}
      if [ "$rc" -ne 0 ]; then
        [ "$emit" != 1 ] || printf '%s\n' "$out"
        return 1
      fi
      printf '%s\n' "$out"
      return 0
      ;;
    1) ;;
    *) printf 'canonical criteria detection failed with exit %s\n' "$rc"; return 0 ;;
  esac
  if [ "$scope" = inline ] && [ "$mandatory_heading" -eq 0 ]; then
    printf '### Mandatory items is missing\n'
    return 0
  fi
  fm_dod_criteria_problem "$body" "$emit"
}

# Print every criterion the parse above reads in <text> as `<tier> <stage> <id>`,
# tier mandatory or supporting and stage now or a valid Stage value, one line
# each in contract order, and each problem that parse reports on stderr. Return
# 2 whenever the parse reports a problem, such as an item malformed past reading,
# whether or not it read any item: what it printed is then not the whole text, so
# a caller must treat it as unreadable rather than grade a subset, even when
# another source supplies the ids. Otherwise return 0 when it reads at least one
# item and 1 when it reads none.
# The id grammar, tier and stage come from that one parse, so an independent
# reader grades exactly the ids a spawn checked.
fm_dod_item_ids() {  # <text> <inline|file>
  local line tier stage id found=1 problem=0
  while IFS= read -r line; do
    case $line in
      $'\t'*)
        IFS=$'\t' read -r tier stage id <<<"${line#$'\t'}"
        printf '%s %s %s\n' "$tier" "$stage" "$id"
        found=0
        ;;
      ?*)
        printf '%s\n' "$line" >&2
        problem=1
        ;;
    esac
  done < <(fm_dod_criteria_text_problem_list "$1" "$2" 1)
  [ "$problem" -eq 0 ] || return 2
  return "$found"
}

# Print every reason a ship or scout brief cannot be dispatched, one line per
# problem, and return 0 when at least one exists; return 1 when none does.
# Covers, in the order an operator fills them, unfenced standalone {TASK} and
# {FIRSTMATE_SPEC} lines in their respective Task subsections,
# a `Reviewed task record:` line that is not an absolute path or `none`, that
# disagrees with a second such line, or that names a missing, unreadable, or
# empty file (fm_brief_review_record_problem owns what a sound line is),
# every DoD token from FM_TASK_DOD_PLACEHOLDERS still standing in its section,
# and an unfenced `DoD file:` line naming a missing, unreadable, or empty file,
# or one that still holds a token. Each file problem names the path to edit.
# A DoD file line replaces the section-body check exactly as it does in
# fm_brief_task_dod_problem. A brief with no Definition Of Done section reports
# nothing here: bin/fm-spawn.sh warns once for a legacy brief and still
# dispatches it.
# The optional second argument `task-only` stops after the two Task bodies,
# which is the scope a relaunch and scout promotion re-check: the Definition of
# Done was accepted at the fresh spawn. `ship` adds the PR size budget check
# (fm_brief_pr_size_budget) for a brief that has a Definition Of Done section.
fm_brief_dispatch_problems() {  # <brief> [task-only|ship]
  local brief=$1 scope=${2:-all} intent spec span dod_file more line problems=1
  [ -f "$brief" ] || return 1
  if more=$(fm_brief_file_problem "$brief"); then
    printf '%s\n' "$more"
    return 0
  fi
  intent=$(fm_brief_heading_parse - "## Captain's intent" unfenced-body <<<"## Captain's intent
$(fm_brief_task_heading_body "$brief" "## Captain's intent")")
  spec=$(fm_brief_heading_parse - "## Firstmate spec" unfenced-body <<<"## Firstmate spec
$(fm_brief_task_heading_body "$brief" "## Firstmate spec")")
  if printf '%s\n' "$intent" | grep -Eq '^[[:space:]]*\{TASK\}[[:space:]]*$'; then
    printf '%s\n' "## Captain's intent still holds {TASK}"
    problems=0
  fi
  if printf '%s\n' "$spec" | grep -Eq '^[[:space:]]*\{FIRSTMATE_SPEC\}[[:space:]]*$'; then
    printf '%s\n' "## Firstmate spec still holds {FIRSTMATE_SPEC}"
    problems=0
  fi
  [ "$scope" != task-only ] || return "$problems"
  if more=$(fm_brief_review_record_problem "$brief"); then
    printf '%s\n' "$more"
    problems=0
  fi
  fm_brief_heading_present "$brief" "$FM_TASK_DOD_SECTION_TITLE" || return "$problems"
  if [ "$scope" = ship ] && more=$(fm_brief_pr_size_budget_problem "$brief"); then
    printf '%s\n' "$more"
    problems=0
  fi
  span=$(fm_brief_heading_span "$brief" "$FM_TASK_DOD_SECTION_TITLE" "$FM_TASK_DOD_GRADED_TITLE")
  # Keep examples in span for criteria checks, but never activate a fenced
  # DoD-file directive. The heading reader owns the fence boundaries.
  if more=$(fm_brief_task_dod_file_problem "$brief"); then
    printf '%s\n' "$more"
    return 0
  fi
  dod_file=$(fm_brief_task_dod_file "$brief")
  if [ -n "$dod_file" ]; then
    if [ ! -f "$dod_file" ] || [ ! -r "$dod_file" ]; then
      printf 'DoD file %s is not a readable file\n' "$dod_file"
      return 0
    fi
    if more=$(fm_brief_file_problem "$dod_file"); then
      printf '%s\n' "$more"
      return 0
    fi
    if [ -z "$(tr -d '[:space:]' < "$dod_file")" ]; then
      printf 'DoD file %s is empty\n' "$dod_file"
      return 0
    fi
    if more=$(fm_dod_text_problem_list "$(cat "$dod_file")"); then
      while IFS= read -r line; do
        printf 'DoD file %s: %s\n' "$dod_file" "$line"
      done <<EOF
$more
EOF
      return 0
    fi
    if more=$(fm_dod_criteria_text_problem_list "$(cat "$dod_file")" file); then
      while IFS= read -r line; do
        printf 'DoD file %s: %s\n' "$dod_file" "$line"
      done <<EOF
$more
EOF
      problems=0
    fi
    return "$problems"
  fi
  if more=$(fm_dod_text_problem_list "$span"); then
    printf '%s\n' "$more"
    problems=0
  elif more=$(fm_dod_criteria_text_problem_list "$span" inline); then
    printf '%s\n' "$more"
    problems=0
  fi
  return "$problems"
}

# Distinct unfenced references do not establish which contract was adopted.
fm_brief_task_dod_file_problem() {  # <brief>
  local lines report rc=0
  lines=$(fm_brief_heading_parse "$1" "$FM_TASK_DOD_SECTION_TITLE" unfenced-body "$FM_TASK_DOD_GRADED_TITLE") || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'unable to inspect DoD file references in %s (exit %s)\n' "$1" "$rc"
    return 0
  fi
  rc=0
  report=$(printf '%s\n' "$lines" | awk '/^DoD file:/ {
        if ($0 !~ /^DoD file: \//) {
          printf "invalid %s; a DoD file requires an absolute path\n", $0
          bad = 1
          next
        }
        path = $0
        sub(/^DoD file: /, "", path)
        if (!(path in seen)) {
          seen[path] = 1
          files[++count] = path
        }
      }
      END {
        if (count > 1) {
          printf "conflicting DoD files:"
          for (i = 1; i <= count; i++) printf " %s%s", files[i], (i < count ? ";" : "")
          printf "; resolve the adopted source\n"
          bad = 1
        }
        exit !bad
      }') || rc=$?
  case "$rc" in
    0) printf '%s\n' "$report"; return 0 ;;
    1) return 1 ;;
    *) printf 'unable to inspect DoD file references in %s (exit %s)\n' "$1" "$rc"; return 0 ;;
  esac
}

# The selector is shared by launch validation and plan construction.
fm_brief_task_dod_file() {  # <brief>
  if fm_brief_task_dod_file_problem "$1" >/dev/null; then return 1; fi
  fm_brief_heading_parse "$1" "$FM_TASK_DOD_SECTION_TITLE" unfenced-body "$FM_TASK_DOD_GRADED_TITLE" \
    | awk '/^DoD file: \// { sub(/^DoD file: /, ""); print; exit }'
}

# A brief that assigns an independent review names the record of the reviewed
# work's adopted Definition Of Done and grading on one unfenced
# `Reviewed task record:` line inside # Task, where bin/fm-brief.sh --review-of
# writes it: an absolute path that opens to a nonempty file, or `none` when the
# reviewed work has no task record and the brief carries the criteria itself.
# A reviewer handed no such line stops and reports the gap (fm_brief_worker_role),
# so this check turns the common case, a record Firstmate meant to name, into a
# refusal at dispatch instead of a review that cannot begin. It does not detect
# a review brief written without the line: only the scaffolded line is checked.
# Print every reason the line cannot be trusted and return 0 when one exists;
# return 1 and print nothing when the line is sound or absent.
fm_brief_review_record_problem() {  # <brief>
  local value rc=0
  value=$(fm_brief_heading_parse - "# Task" unfenced-body <<<"# Task
$(fm_brief_heading_body "$1" "# Task")" | awk '
    /^[ \t]*Reviewed task record:/ {
      n++
      v = $0
      sub(/^[ \t]*Reviewed task record:[ \t]*/, "", v)
      sub(/[ \t]+$/, "", v)
      if (n == 1) first = v
      else if (v != first) conflict = 1
      next
    }
    END {
      if (conflict) { print "conflicting Reviewed task record lines; name one adopted record or none"; exit 0 }
      if (!n || first == "none") exit 1
      if (first !~ /^\//) { printf "invalid Reviewed task record: %s; it requires an absolute path or none\n", first; exit 0 }
      print first
      exit 2
    }') || rc=$?
  case "$rc" in
    0) printf '%s\n' "$value"; return 0 ;;
    1) return 1 ;;
    2)
      if [ ! -f "$value" ] || [ ! -r "$value" ]; then
        printf 'Reviewed task record %s is not a readable file\n' "$value"
        return 0
      fi
      if [ -z "$(tr -d '[:space:]' < "$value")" ]; then
        printf 'Reviewed task record %s is empty\n' "$value"
        return 0
      fi
      return 1
      ;;
    *) printf 'unable to inspect the reviewed task record in %s (exit %s)\n' "$1" "$rc"; return 0 ;;
  esac
}

# The value of a sound `Reviewed task record:` line: a path, or `none`. Prints
# nothing for a brief that carries no such line; returns 1 while the line has a
# problem, so a caller never reads a value the dispatch verdict would refuse.
fm_brief_review_record() {  # <brief>
  if fm_brief_review_record_problem "$1" >/dev/null; then return 1; fi
  fm_brief_heading_parse - "# Task" unfenced-body <<<"# Task
$(fm_brief_heading_body "$1" "# Task")" \
    | awk '/^[ \t]*Reviewed task record:/ { sub(/^[ \t]*Reviewed task record:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; exit }'
}

fm_brief_out_of_scope() {  # <brief>
  local task
  task=$(fm_brief_heading_body "$1" "# Task")
  # Unfenced mode ignores quoted examples of either exclusion marker.
  fm_brief_heading_parse - "# Task" unfenced-body <<<"# Task
$task" | awk '
      /^(   |  | )?#+([[:space:]]|$)/ {
        scan = $0
        sub(/^ +/, "", scan)
        level = match(scan, /[^#]/) - 1
        if (level < 0) level = length(scan)
        emit = 0
        if ($0 == "### Out of scope") { in_scope = 1; next }
        if (level <= 3) in_scope = 0
        if (!in_scope) next
      }
      in_scope { print; next }
      /^Out of scope:/ { emit = 1 }
      /^[[:space:]]*$/ { emit = 0 }
      emit { print }
    '
}

fm_brief_verification_plan() {  # <brief>
  local brief=$1 brief_locator rubric dod grading scope dod_file problem context='' promoted=0
  rubric="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}/.." && pwd)/docs/review-rubric.md"
  [ -f "$brief" ] && [ -r "$brief" ] || {
    printf 'error: verification-plan brief is not a readable file: %s\n' "$brief" >&2
    return 1
  }
  [ -f "$rubric" ] && [ -r "$rubric" ] || {
    printf 'error: shared review rubric is not a readable file: %s; restore it before building the verification plan\n' "$rubric" >&2
    return 1
  }
  if problem=$(fm_brief_file_problem "$brief"); then
    printf 'error: %s\n' "$problem" >&2
    return 1
  fi
  case "$brief" in
    /*) brief_locator=$brief ;;
    *)
      if ! brief_locator=$(pwd -P); then
        printf 'error: cannot resolve the directory containing brief %s\n' "$brief" >&2
        return 1
      fi
      brief_locator="${brief_locator%/}/$brief"
      ;;
  esac
  dod=$(fm_brief_heading_span "$brief" "$FM_TASK_DOD_SECTION_TITLE" "$FM_TASK_DOD_GRADED_TITLE")
  grading=$(fm_brief_heading_body "$brief" "$FM_TASK_DOD_GRADED_TITLE")
  if problem=$(fm_brief_task_dod_file_problem "$brief"); then
    printf 'error: verification plan refuses %s\n' "$problem" >&2
    return 1
  fi
  dod_file=$(fm_brief_task_dod_file "$brief")
  # A promoted scout's Definition Of Done is scout-time context, not current
  # ship acceptance criteria. Its shape is owned by the scout brief/promotion,
  # and the plan labels it as context, so do not re-read it as ship criteria.
  fm_brief_heading_present "$brief" "# Current ship Firstmate spec" && promoted=1
  # A plan with no criteria would let a run finish with nothing graded, and the
  # reader who needs the rule most, a worker validating its own legacy brief,
  # is bound by no worker-role paragraph. So a brief with no task Definition Of
  # Done is refused rather than planned, unless the task was promoted from a
  # scout, whose criteria are its ship spec.
  if [ "$promoted" = 0 ] && ! fm_brief_heading_present "$brief" "$FM_TASK_DOD_SECTION_TITLE"; then
    printf 'error: verification plan refuses %s: it has no %s section, so nothing grades this task; add the section with at least one mandatory item and its grading\n' "$brief" "$FM_TASK_DOD_SECTION_TITLE" >&2
    return 1
  fi
  if [ -n "$dod_file" ]; then
    [ -f "$dod_file" ] && [ -r "$dod_file" ] || {
      printf 'error: verification-plan DoD file is not a readable file: %s\n' "$dod_file" >&2
      return 1
    }
    if problem=$(fm_brief_file_problem "$dod_file"); then
      printf 'error: %s\n' "$problem" >&2
      return 1
    fi
    dod=$(awk '{ sub(/\r$/, ""); print }' "$dod_file")
    if [ "$promoted" = 0 ] && problem=$(fm_dod_criteria_text_problem "$dod" file); then
      printf 'error: verification plan refuses %s: %s\nUse the defining skill tiered schema or the Firstmate shape below.\n%s\n' "$dod_file" "$problem" "$(fm_dod_item_shape rule)" >&2
      return 1
    fi
  elif [ "$promoted" = 0 ] && fm_brief_heading_present "$brief" "$FM_TASK_DOD_SECTION_TITLE"; then
    # A present but empty section is not the intentional legacy absence: it is
    # an unfinished DoD and must refuse rather than emit a plan with no items.
    if problem=$(fm_dod_criteria_text_problem "$dod" inline); then
      printf 'error: verification plan refuses the task Definition Of Done: %s\nUse the defining skill tiered schema or the Firstmate shape below.\n%s\n' "$problem" "$(fm_dod_item_shape rule)" >&2
      return 1
    fi
  fi
  scope=$(fm_brief_out_of_scope "$brief")
  printf '# Verification plan\nAuthor-supplied verification evidence, not captain intent or authorization to broaden scope.\n'
  printf 'Source task brief: %s\n' "$brief_locator"
  [ -z "$dod_file" ] || printf 'Source DoD file: %s\n' "$dod_file"
  printf 'This plan is a snapshot of what was supplied. The record of what this home adopted for the task is its durable brief, data/<task-id>/brief.md, with any DoD file it names; the source task brief above is that record only when it is that file, and otherwise a copy. Where this plan or a copy differs from that record, the record governs. A source or snapshot alone does not establish adoption or currency; resolve conflicting sources or grading with the task owner; a crewmate reports it to firstmate. A record that does not hold both a Definition Of Done and grading sections, and no # Current ship Firstmate spec, leaves the dependent outcome ungraded until the task owner supplies them or names the adopted record.\n\n'
  if fm_brief_heading_present "$brief" "# Current ship Firstmate spec"; then
    context=' (scout-time context)'
    printf 'This task was promoted from a scout: the Task Definition Of Done, brief grading, and Out-of-scope list below are scout-time context from the original scout brief, not ship criteria.\n'
    printf 'Where they conflict with the promoted ship intent, the promoted ship intent governs.\n\n'
  fi
  printf '## Task Definition Of Done%s\n' "$context"
  # Only a promoted task reaches the absent line: an unpromoted brief with no
  # section was refused above, and its criteria are the ship spec instead.
  if [ -n "$(printf '%s' "$dod" | tr -d '[:space:]')" ]; then
    printf '%s\n' "$dod"
  else
    printf 'Task Definition Of Done: absent from this brief.\n'
  fi
  printf '\n## Task brief grading%s\n' "$context"
  if [ -n "$(printf '%s' "$grading" | tr -d '[:space:]')" ]; then
    printf '%s\n' "$grading"
  else
    printf 'Task brief grading: absent from this brief.\n'
  fi
  printf '\n## Out-of-scope list%s\n' "$context"
  if [ -n "$(printf '%s' "$scope" | tr -d '[:space:]')" ]; then
    printf '%s\n' "$scope"
  elif fm_brief_heading_parse - "### Out of scope" present <<<"$(fm_brief_heading_body "$brief" "# Task")"; then
    # A blank exclusion heading states no exclusions, the same as None.
    printf "Out-of-scope list: stated: none (the \`### Out of scope\` subsection is blank).\n"
  else
    printf "Out-of-scope list: no recognized \`### Out of scope\` subsection or column-0 \`Out of scope:\` paragraph was found in this brief; check the Firstmate spec for inline exclusions.\n"
  fi
  printf '\n'
  cat "$rubric"
}

# Print what keeps a ship or scout brief's task Definition of Done from being
# usable and return 0; return 1 and print nothing when it is usable or absent.
fm_brief_task_dod_problem() {  # <brief>
  local brief=$1 span dod_file found
  [ -f "$brief" ] || return 1
  if found=$(fm_brief_file_problem "$brief"); then
    printf '%s\n' "$found"
    return 0
  fi
  fm_brief_heading_present "$brief" "$FM_TASK_DOD_SECTION_TITLE" || return 1
  span=$(fm_brief_heading_span "$brief" "$FM_TASK_DOD_SECTION_TITLE" "$FM_TASK_DOD_GRADED_TITLE")
  # Keep examples in span for criteria checks, but never activate a fenced
  # DoD-file directive. The heading reader owns the fence boundaries.
  if found=$(fm_brief_task_dod_file_problem "$brief"); then
    printf '%s\n' "$found"
    return 0
  fi
  dod_file=$(fm_brief_task_dod_file "$brief")
  if [ -n "$dod_file" ]; then
    if [ ! -f "$dod_file" ] || [ ! -r "$dod_file" ]; then
      printf 'DoD file %s is not a readable file\n' "$dod_file"
      return 0
    fi
    if found=$(fm_brief_file_problem "$dod_file"); then
      printf '%s\n' "$found"
      return 0
    fi
    if [ -z "$(tr -d '[:space:]' < "$dod_file")" ]; then
      printf 'DoD file %s is empty\n' "$dod_file"
      return 0
    fi
    if found=$(fm_dod_text_placeholder "$(cat "$dod_file")"); then
      printf 'DoD file %s: %s\n' "$dod_file" "$found"
      return 0
    fi
    if found=$(fm_dod_criteria_text_problem "$(cat "$dod_file")" file); then
      printf 'DoD file %s: %s\n' "$dod_file" "$found"
      return 0
    fi
    return 1
  fi
  if found=$(fm_dod_text_placeholder "$span"); then
    printf '%s\n' "$found"
    return 0
  fi
  fm_dod_criteria_text_problem "$span" inline
}

fm_brief_intent_overlay() {  # <captain-intent> <brief> [base-branch]
  cat <<'EOF'

# Current no-mistakes intent contract
This section supersedes every earlier brief instruction about constructing `--intent`, but not later clarifications actually supplied by the captain.
Use everything under `## Captain intent authorized for --intent` through the end of this brief, including any nested subheadings but excluding that heading, plus any later words the captain actually supplied as `--intent`; never include Firstmate specification or other mixed Task content.
Preserve those words without adding speaker labels or direct address.
Firstmate-authored constraints, acceptance criteria, implementation details, decisions, and tradeoffs are specification, not captain intent.
The Definition of done's rule that `--intent` must be self-sufficient still governs the string you pass: resolve any report, decision, or PR the intent below refers to into its substance rather than passing the pointer.

EOF
  fm_verification_plan_block "$2" "${3:-}"
  printf '## Captain intent authorized for --intent\n'
  printf '%s\n' "$1"
}

# Succeed when text has a line other than blank lines and ATX headings, so a
# scaffolded subheading alone never counts as content.
fm_brief_text_has_content() {  # <text>
  printf '%s\n' "$1" | grep -Evq '^ {0,3}#{1,6}([[:space:]]|$)|^[[:space:]]*$'
}

# The `## Firstmate spec` build instructions, excluding unfenced Egress needs
# metadata and its nested `### Out of scope` subsection. Neither authorization
# nor a stated `None.` substitutes for missing build instructions.
fm_brief_spec_instructions() {  # <file>
  fm_brief_task_heading_body "$1" "## Firstmate spec" | awk '
    {
      scan = $0
      sub(/^(   |  | )?/, "", scan)
      was_fenced = fenced
      if (scan ~ /^(```|~~~)/) {
        marker = substr(scan, 1, 1)
        rest = scan
        sub(marker == "`" ? "^`+" : "^~+", "", rest)
        len = length(scan) - length(rest)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = len
        } else if (marker == fence_marker && len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }
      if (!was_fenced && !fenced && $0 ~ /^Egress needs:/) next
      if (!was_fenced && !fenced && scan ~ /^#+([[:space:]]|$)/) {
        if ($0 == "### Out of scope") { skip = 1; next }
        if (match(scan, /^#+/) && RLENGTH <= 3) skip = 0
      }
    }
    !skip { print }
  '
}

# Accept the current two-subsection contract only when both bodies have content;
# briefs predating that contract remain valid when their # Task body has content.
fm_brief_task_content_valid() {  # <file>
  local file=$1 intent spec task has_intent=0 has_spec=0
  [ -f "$file" ] && [ -r "$file" ] || return 1
  fm_brief_task_heading_present "$file" "## Captain's intent" && has_intent=1
  fm_brief_task_heading_present "$file" "## Firstmate spec" && has_spec=1
  if [ "$has_intent" -eq 1 ] || [ "$has_spec" -eq 1 ]; then
    [ "$has_intent" -eq 1 ] && [ "$has_spec" -eq 1 ] || return 1
    intent=$(fm_brief_task_heading_body "$file" "## Captain's intent")
    spec=$(fm_brief_spec_instructions "$file")
    fm_brief_text_has_content "$intent" || return 1
    fm_brief_text_has_content "$spec" || return 1
    return 0
  fi
  task=$(fm_brief_heading_body "$file" "# Task")
  fm_brief_text_has_content "$task"
}

# Print the first `## Captain's intent` body line that opens with an operator
# address spelling; fail when there is none. The body is never rewritten.
fm_brief_intent_address_line() {  # <file>
  fm_brief_task_heading_body "$1" "## Captain's intent" | awk '
    /^[[:space:]]*(Captain('\''s (words|ask|intent))?:|Captain,)/ { print; found = 1; exit }
    END { exit !found }
  '
}

# This is a mechanical minimum, not a natural-language judgment of the ask:
# refuse no substantive lines, or only standalone path/URL/Markdown-link lines
# (optionally introduced by See, Read, or Refer to). Path-shaped tokens contain
# a slash or a filename extension. Ignore blank lines, ATX headings, fence
# delimiters and standalone HTML comments. Other prose remains the author's ask.
fm_brief_intent_ask_problem() {  # <brief>
  local intent
  if fm_brief_task_heading_present "$1" "## Captain's intent"; then
    intent=$(fm_brief_task_heading_body "$1" "## Captain's intent")
  else
    intent=$(fm_brief_marked_captain_words "$(fm_brief_heading_body "$1" '# Task')")
    # Legacy direct-PR/scout briefs may predate provenance markers.
    [ -n "$intent" ] || intent=$(fm_brief_heading_body "$1" '# Task')
  fi
  printf '%s\n' "$intent" | awk '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (comment) {
        if (!match(line, /-->/)) next
        line = substr(line, RSTART + RLENGTH)
        comment = 0
      }
      while (match(line, /<!--/)) {
        before = substr(line, 1, RSTART - 1)
        rest = substr(line, RSTART + RLENGTH)
        if (match(rest, /-->/)) line = before substr(rest, RSTART + RLENGTH)
        else { line = before; comment = 1; break }
      }
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "" || line ~ /^#+([[:space:]]|$)/) next
      if (line ~ /^(```+|~~~+)/) next
      lines++
      sub(/^[-*+] +/, "", line)
      sub(/[.!]$/, "", line)
      sub(/^([Ss]ee|[Rr]ead|[Rr]efer to)[[:space:]]+/, "", line)
      if (line ~ /^\[[^]]+\]\([^[:space:]]+\)$/) next
      gsub(/`/, "", line)
      if (line ~ /^[^[:space:]]*\/[^[:space:]]*$/ || line ~ /^[^[:space:]]+\.[[:alnum:]_-]+$/) next
      substantive = 1
    }
    END {
      if (substantive) exit 1
      if (!lines) print "no substantive ask after blank lines, headings, fence delimiters and standalone comments"
      else print "only file or report pointers, with no ask written in"
    }
  '
}

# The `nm-<run>-<step>` decision key this block mandates is load-bearing beyond
# the brief itself: the watcher binds an open `needs-decision` to the run a
# crew's current state reports by matching exactly that shape
# (wedge_wait_evidence in bin/fm-watch.sh, through
# status_has_open_needs_decision in bin/fm-classify-lib.sh), which is what buys
# a lane parked at a human-owed gate the long recheck cadence instead of a
# wedge escalation. A gate escalated under any other key still reads as a
# suspected wedge.
fm_ask_user_escalation_block() {  # <data-dir> <task-id>
  local data=$1 id=$2
  cat <<EOF
   For a no-mistakes ask-user gate specifically, escalate all ask-user findings as one event plus one snapshot file, using that same shape even when the gate holds only a single ask-user finding: write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority), to \`$data/$id/nm-<run>-findings.txt\`, then report the gate with
   \`needs-decision [at=<epoch>] [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file=$data/$id/nm-<run>-findings.txt\`
   naming every ask-user finding id from that gate. The status line only points at the file; it never restates or summarizes a finding's content.
EOF
}

fm_verification_plan_block() {  # <brief> [base-branch]
  local root brief_q output_q builder_q memory_q home_q prepush_q base_fetch="" base_flag="" base_q=""
  root=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}/.." && pwd)
  printf -v builder_q '%q' "$root/bin/fm-dod-lib.sh"
  printf -v prepush_q '%q' "$root/bin/fm-prepush-check.sh"
  printf -v brief_q '%q' "$1"
  printf -v output_q '%q' "${1%/*}/verification-plan.md"
  printf -v memory_q '%q' "$root/bin/fm-mem-guard.sh"
  printf -v home_q '%q' "${FM_HOME:-$root}"
  # The base is fetched fresh into FETCH_HEAD, never into a shared tracking ref,
  # so the size and merge checks judge the branch against current base.
  base_q=HEAD
  [ -z "${2:-}" ] || printf -v base_q '%q' "refs/heads/$2"
  base_fetch="git fetch --quiet --refmap= origin $base_q && "
  base_flag=" --base FETCH_HEAD --brief $brief_q"
  cat <<EOF
Before starting a new no-mistakes run, complete two fast local preflights so push-gate parks and unwired seams do not burn full pipeline rounds:
1. Run \`${base_fetch}bash $prepush_q$base_flag\` in this worktree. It checks your diff against this brief's PR size budget, checks that your branch merges cleanly with the freshly fetched base, then runs any configured local \`pre-push\` hooks against \`merge-base..HEAD\`; fix any failure locally before starting the run, and if the diff exceeds the budget, report it to firstmate rather than raising the budget yourself.
2. If your implementation spanned multiple layers or parallel subagent tracks, run a caller-wiring and boundary seam audit: verify every new writer, RPC or handler, schema field, and scope filter has a live production caller and an end-to-end boundary test exercising the seam, not just per-track unit tests.
Then build the separate verification plan from the current durable task brief:
\`bash $builder_q --verification-plan $brief_q > $output_q\`
If plan construction fails, stop and report the error to firstmate; do not start a run with a partial plan.
Pass BOTH \`--intent "<captain-intent>"\` and \`--verification-plan $output_q\` when starting the run.
The installed no-mistakes input reads a nonempty UTF-8 file as separate run evidence, not user intent; omit both flags when reattaching to an existing run.
Start each NEW run through \`FM_HOME=$home_q $memory_q run --pipeline-priority <class> -- no-mistakes axi run --intent "<captain-intent>" --verification-plan $output_q\`, using the task class that this brief's \`Choose class\` line names and keeping any unchanged base-branch or profile flags, not the bare run command.
That path records a fresh host memory reading immediately before exec and refuses the new run with exit 75 while native memory pressure is high or its readings are unavailable; it never stops existing work.
If it exits 75, do not retry it on your own: keep your branch and commits, append one \`paused:\` status line that quotes the printed reading's \`pressure_level\`, \`available_bytes\`, \`unused_bytes\`, \`compressor_bytes\`, \`swap_used_bytes\` and \`reasons\` as an external host-memory wait for firstmate to re-admit, then end your turn and start the run again only when firstmate tells you to.
After a healthy memory reading, a new run joins the host pipeline-start queue: it may wait there (\`fm-cpu-pass: pipeline-start waiting\`) or refuse with exit 125 when the run database cannot be read, and a call that ends before it prints \`fm-cpu-pass: pipeline-start admitted\` created no run, so issue the same fresh start again the same way rather than a flagless reattach.
Reattach to existing runs and answer gates directly with no-mistakes; those calls must remain usable under pressure.

EOF
}

# The forge-independent middle of the no-mistakes contract: how a worker drives
# the pipeline, what `--intent` may carry, and the two firstmate-specific rules.
# Written once; only the two sentences about a green PR depend on the forge,
# because on gerrit the ci step is skipped and there is no PR to report.
fm_nm_driving_block() {  # <forge>
  local pr_return_line='' pr_reattach_clause=';' drive_block wait_cfg admission_runner
  admission_runner=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)/fm-duration.py
  printf -v admission_runner '%q' "$admission_runner"
  if [ "$1" != gerrit ]; then
    pr_return_line="Only a drive call's return reports the green PR: \`no-mistakes axi status\` shows progress but never reports \`checks-passed\` while the ci step is still monitoring the PR for merge, so never wait on a status poll for the next gate or outcome.
"
    pr_reattach_clause="; once checks are green it returns \`checks-passed\` immediately, and"
  fi
  # config/wait-no-turns selects the foreground drive. Absent, the text matches
  # the backgrounded drive a home had before that flag.
  wait_cfg=${CONFIG:-${FM_CONFIG_OVERRIDE:-${FM_HOME:-}/config}}
  if [ -e "$wait_cfg/wait-no-turns" ]; then
    drive_block="Drive the run with ONE foreground \`no-mistakes axi run\` and let it block.
It bounds its own hold for you: \`--wait\` (default 8m) exists precisely so a harness with a ten-minute command cap gets a structured return instead of being killed mid-hold.
Declare that wait using the brief's status-reporting rule before the foreground drive call.
Never background a wait, and never arm a timer to stand in for one: a backgrounded call returns in milliseconds, so it does not wait at all, and every timer left behind fires later as a paid wake for nothing.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - that is not a failure: unless the admission rule above re-issues a fresh start that never printed its admitted line, reattach at once by re-running \`no-mistakes axi run\` without flags, and issue the same foreground call again, one at a time, until a gate or outcome comes back${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`, unless that call was a fresh start and status shows no run created since it began, which the admission rule above re-issues."
  else
    drive_block="One drive call blocks until the next gate or outcome, which routinely outlives what your harness lets a single command run: Claude Code kills a command at ten minutes maximum, while one fix round is capped around thirty minutes and up to three rounds chain.
So background the drive call instead of sitting in one blocking hold your harness will kill, and read its return when it finishes.
Declare that wait using the brief's status-reporting rule before waiting on the backgrounded drive call.
Where a harness's own command limit is not established, assume it bounds commands and use that same backgrounded shape.
${pr_return_line}Whenever a drive call returns without a gate or an outcome - its own wait elapsed, or it was killed or timed out - unless the admission rule above re-issues a fresh start that never printed its admitted line, reattach at once by re-running \`no-mistakes axi run\` without flags, backgrounded the same way${pr_reattach_clause} if it refuses because no run is active, read the finished outcome from \`no-mistakes axi status\`, unless that call was a fresh start and status shows no run created since it began, which the admission rule above re-issues."
  fi
  drive_block="$drive_block
A drive call's own wait ending, or your harness's command bound passing, never kills the run, proves failure, or permits a final timeout blocker: the measured-command instructions above own long-command limits and progress checks, so judge continued work by output growth and cumulative process-tree CPU time.
The helper never stops a wrapped drive call for silence, because the client waits quietly on the shared daemon; only the 6 hour wall clock limit stops one. Its measured p99 x 3 for the wrapped call's own key is only a slower_than_usual report line, not a stop and not a guessed tool wait.
The per-step durations the helper imports from completed pipeline runs are record-only under \`no-mistakes-step.<step>\` and never set a drive call's ceiling."
  cat <<EOF
You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, pass \`--intent\` as only this brief's \`## Captain's intent\` subsection body, not its heading, plus any later words the captain actually said.
Preserve the actual words without adding speaker labels or direct address; the subsection heading supplies provenance outside the pipeline input.
For a legacy brief with no such subsection, include only words on lines marked \`[captain] \`, excluding that metadata prefix; never copy its mixed \`# Task\` wholesale.
If it has no provenance-marked captain words, stop and ask firstmate instead of starting no-mistakes.
Do not include \`## Firstmate spec\`, later Firstmate build constraints, or your own decisions and tradeoffs.
The \`--intent\` string you pass must be self-sufficient: that string plus the codebase must let a reader reconstruct roughly the same specification, without depending on a separate report, a PR, or context that lives only in this conversation.
When the captain's intent refers to a report, decision, or PR ("do items 1, 2, 3, and 7 of the report"), write the substance of the referenced items into \`--intent\` in the captain's terms, not only the pointer; that substance is the captain's ask by reference, while Firstmate's build instructions and your own decisions still stay out.
This replaces the no-mistakes skill's advice to enrich \`--intent\` with decisions and tradeoffs; that advice does not apply to Firstmate-dispatched work.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.

Start every fresh/new run through \`python3 $admission_runner run --pipeline-priority <class> no-mistakes.run -- no-mistakes axi run --intent "<captain-intent>" --verification-plan <output> [<other new-run inputs>]\`; when a rerun is expressly authorized, issue it through the same runner as \`python3 $admission_runner run --pipeline-priority <class> no-mistakes.run -- no-mistakes rerun\`, never as \`axi run\`. The measured runner automatically queues either through \`fm-cpu-pass.sh pipeline-start\` before any execution clock.
Choose class \`merge-train\` for merge-train work, \`machinery\` for Firstmate machinery, \`vernant-build\` for Vernant builds, and \`other\` otherwise; the pool owner enforces that priority order.
When the memory guard wraps the measured runner, pass the same task class with \`--pipeline-priority\` on both commands.
When the measured runner wraps the memory guard, put the class on the measured runner and use the guard's classless \`run --\` form.
Keep the original intent, verification-plan, base and profile arguments unchanged; admission never authorizes a start, resolves a finding or skips a step.
Reattach and respond to the existing run normally, without new-run inputs or another admission; \`docs/cpu-pass-pool.md\` owns the start-policy and descriptor-lifetime limits.
A fresh-start call that ends - killed, timed out, or by its harness bound - before it prints \`fm-cpu-pass: pipeline-start admitted\` was still queued and created no run, so there is nothing to reattach to: issue the same fresh start again through the admission runner, the same way, rather than a flagless reattach or a status read.
The admitted line proves only that the client was launched, not that a run exists: after it, reattach as the rules below say.
If that reattach refuses because no run is active and \`no-mistakes axi status\` shows no run created since the fresh-start call began, that start created no run, so issue it again through the admission runner the same way; when status shows such a run, read its outcome and never start another.

$drive_block
A killed or timed-out call is never evidence the daemon died: the daemon accepts your response immediately and runs the round in the background, so the call was only ever waiting for a read while the run kept working.
Reattach and keep going rather than reporting the pipeline blocked; rule 7 owns the checks that decide when a pipeline block is real.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate using rule 6's ask-user format and stop.
  Firstmate applies \`ask-user-authority\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide.
  It auto-resolves every gate including ask-user findings with no escalation, and answering your own ask-user finding is a hard rule violation.
EOF
}

# How a worker on a forge=gerrit project publishes, shared by both publishing
# modes so the one push, the Change-Id rule, and the ready report are written
# once. gerrit-axi owns the squash mechanics; this names the one call and what
# to read back from it.
fm_gerrit_publish_block() {
  cat <<EOF
Publish from this copy with \`gerrit-axi\`, never with \`git push\`:
1. Run \`git fetch origin\` so the server's branch tip is in this repository; \`gerrit-axi\` reads its base off the server and refuses when that tip is not here.
2. Run \`gerrit-axi publish --squash --json\`, adding \`--branch <b>\` only when the task names a target branch other than the server's default.
   It is one push to \`refs/for/<branch>\` that turns every commit since your branch left the server's branch into ONE change carrying the oldest commit's message, so that message is the review description: make it the one you want reviewed.
   It keeps any \`Change-Id\` a commit already carries and stamps one into the oldest commit when it has none, rewriting your local branch's messages only.
   Never edit, remove, or regenerate a \`Change-Id\`: a different one creates a different change and orphans the first one's review, while the same one adds a patch set to it.
   Never pass \`--stack\`: a stack of changes is not published from this fleet until it can be watched by its membership pinned when its watch is armed, and the watch follows exactly one change.
3. Read the record it prints: \`ok\` must be \`true\`, and the one row of its \`changes\` table is your change. Its \`url\` is the change URL; when \`url\` is null, write \`https://<host>/c/<project>/+/<change>\` from your \`origin\` remote's host and that row's \`project\` and \`change\`.
   A failure prints a typed error record instead; fix what it names and publish again, which updates the same change rather than creating another.
Then append \`done [at=<epoch>]: PR {change url} published for review\` to the status file and stop. You are finished.
That \`done:\` is accepted only when the change's current patch set on the server carries this copy's HEAD tree, so commit nothing after publishing; if you must change the work, commit it and publish again before reporting done.
A \`done:\` whose URL is not the canonical \`https://<host>/c/<project>/+/<number>\` change URL is refused.
There is no pull request, no \`gh-axi\` call, and no forge CI result to report: a human reviewer approves and submits the change on the server, and firstmate relays that outcome.
EOF
}

fm_dod_block() {  # <mode> <task-id> [branch] [<forge>] [<base>] [<consent>] [<brief>] [<reconciled-source-sha256>]
  local mode=$1 id=$2 forge=${4:-none} base=${5:-} consent=${6:-} brief=${7:-} reconciled=${8:-} contract_reconciled=''
  # The eighth argument binds a local-only task to the exact reconciled-successor
  # declaration bin/fm-spawn.sh --reconciled-source judges; it exists only there.
  if [ -n "$reconciled" ]; then
    if [ "$mode" != local-only ] || [ -n "$base" ]; then
      echo "error: fm_dod_block: a reconciled-source declaration applies only to local-only without a base branch" >&2
      return 1
    fi
    contract_reconciled=" reconciled-source=$reconciled"
  fi
  if [ "$mode" = no-mistakes ] && [ -z "$brief" ]; then
    echo "error: fm_dod_block: mode=no-mistakes needs the durable task brief to build its verification plan" >&2
    return 1
  fi
  local branch=${3:-fm/$id} pr_base='' nm_base='' base_q contract_forge='' contract_consent='' forge_cli=gh-axi draft_check closes_note closes_note_nm closes_check_nm closes_verify closes_read closes_edit
  fm_forge_valid_for_mode "$forge" "$mode" fm_dod_block || return 1
  fm_base_branch_valid "$base" "$mode" "$forge" fm_dod_block || return 1
  if [ -n "$consent" ]; then
    if [ "$mode" = local-only ]; then
      echo "error: fm_dod_block: upstream consent authorizes a publication that local-only never performs; drop it" >&2
      return 1
    fi
    contract_consent=" upstream-consent=$consent"
  fi
  # A merge through bin/fm-pr-merge.sh closes the items the merged PR body names in its one
  # closes block (bin/fm-pr-close-items.sh; bin/fm-pr-closes-lib.sh owns the block),
  # on every forge with a PR. The pipeline can rewrite the PR body after the worker's
  # commit, so the instruction names a route that re-checks the body at the end.
  closes_read="\`gh-axi pr view <number> --full\`"
  closes_edit="write the whole body, with the missing lines added, to a file and run \`gh-axi pr edit <number> --body-file <file>\`"
  draft_check="(\`gh-axi pr view <number>\` must print \`draft: no\`, where <number> is the PR number from your PR URL); if it is a draft, mark it ready with \`gh-axi pr ready <number>\`."
  if [ "$forge" = forgejo ]; then
    contract_forge=' forge=forgejo'
    closes_read="\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` (the \`body\` field)"
    closes_edit="run \`tea pulls edit <number> --repo <owner>/<repo> --description '<whole body with the missing lines added>'\`"
    forge_cli=tea
    draft_check="(\`tea api --repo <owner>/<repo> /repos/{owner}/{repo}/pulls/<number>\` must show \`draft\` as false, where <owner>/<repo> and <number> come from your PR URL); Forgejo marks a draft by a work-in-progress title prefix such as \`WIP:\`, so if it is a draft, remove that prefix with \`tea pulls edit <number> --repo <owner>/<repo> --title '<title without the prefix>'\`."
  fi
  closes_verify="Read the PR body back with $closes_read. It must open with exactly one closes block: its first non-empty line must be the line \`<!-- firstmate-backlog-closes:begin -->\`, then only exact \`Closes-backlog-item: <item-id>\` lines, exact \`Train-member: <PR URL>\` lines (a GitHub, GitLab or Forgejo pull request URL, any repository) and empty lines, each with one space after the colon, nothing after the value and only plain printable ASCII (no tabs), then the line \`<!-- firstmate-backlog-closes:end -->\`, with the marker text \`firstmate-backlog-closes:\` on no other line of the body. If the block is missing, if it is not the first thing in the body, if any \`Closes-backlog-item:\` line is missing from it, or (for a merge train) any \`Train-member:\` line for a component that landed, or if the body holds a second block (for example one copied from your commit message), $closes_edit, then read the body again and confirm each of those lines is there, inside exactly one closes block, because a line outside the block closes nothing, and any text above the block, a quoted copy of the block, a missing end line, any other line inside the block or the marker text anywhere else makes the merge refuse the whole body: it closes nothing from it and reports every item id and pull request link it names."
  closes_note="Name the backlog items your change finishes in one closes block: the line \`<!-- firstmate-backlog-closes:begin -->\`, then \`Closes-backlog-item: $id\` and one such line for each other queued backlog item the change fixes, each exactly that form with nothing else on the line, then the line \`<!-- firstmate-backlog-closes:end -->\`. Put that block in your commit message and in the PR body, and keep exactly one closes block in the PR body. Put the block at the very top of the PR body: its begin line must be the body's first non-empty line, and each line inside it must be exactly one of those forms, one space after the colon, nothing after the value, plain printable ASCII, a \`Train-member:\` URL being a GitHub, GitLab or Forgejo pull request URL. Only the lines inside that block close anything: prose, a table or a line outside the block closes nothing. Any text above the block, a second or quoted copy of the block (even as an example in a code span, a fence or an element), or the marker text anywhere else makes the merge refuse the whole body and close nothing from it, so never write the marker text anywhere else in the body. If your PR is a merge train, add one \`Train-member: <PR URL>\` line inside the block for each component pull request that landed in it, and keep every one of them through the pipeline's body rewrite: a train body that loses its member lines closes no member item. A merge that bin/fm-pr-merge.sh confirms and records itself closes each named item (a queued, --auto or externally seen merge does not; backlog item fm-pr-close-items-queued-and-polled-merges owns that gap). The pipeline can rewrite the PR body after your commit, so as the last step before your final done, $closes_verify
"
  closes_note_nm="Name the backlog items your change finishes in one closes block: the line \`<!-- firstmate-backlog-closes:begin -->\`, then \`Closes-backlog-item: $id\` and one such line for each other queued backlog item the change fixes, each exactly that form with nothing else on the line, then the line \`<!-- firstmate-backlog-closes:end -->\`. Put that block in your commit message; the PR body must end up with exactly one closes block. Put the block at the very top of the PR body: its begin line must be the body's first non-empty line, and each line inside it must be exactly one of those forms, one space after the colon, nothing after the value, plain printable ASCII, a \`Train-member:\` URL being a GitHub, GitLab or Forgejo pull request URL. Only the lines inside that block close anything: prose, a table or a line outside the block closes nothing. Any text above the block, a second or quoted copy of the block (even as an example in a code span, a fence or an element), or the marker text anywhere else makes the merge refuse the whole body and close nothing from it, so never write the marker text anywhere else in the body. If your PR is a merge train, add one \`Train-member: <PR URL>\` line inside the block for each component pull request that landed in it, and keep every one of them through the pipeline's body rewrite: a train body that loses its member lines closes no member item. A merge that bin/fm-pr-merge.sh confirms and records itself closes each named item from the PR body (a queued, --auto or externally seen merge does not; backlog item fm-pr-close-items-queued-and-polled-merges owns that gap). The pipeline writes the PR body after this handoff, so you check the body only after /no-mistakes reports CI green, as described below.
"
  closes_check_nm="Before that done, check the PR body for the lines that close backlog items (at least \`Closes-backlog-item: $id\`) and, for a merge train, for one \`Train-member:\` line per component that landed, because the pipeline wrote the body after your commit. $closes_verify This edits only the PR body: commit nothing.
"
  [ "$forge" != gerrit ] || { closes_note=; closes_note_nm=; closes_check_nm=; }
  if [ -n "$base" ]; then
    printf -v base_q '%q' "$base"
    pr_base=", against the base branch \`$base\` (\`--base $base_q\`), not the repository default"
    nm_base="This task's base branch is \`$base\`, not the repository default: pass \`--base-branch $base_q\` on every \`no-mistakes axi run\` that starts a run, so the pipeline integrates newer commits from, opens its PR against, and watches CI for that branch.
"
  fi
  case "$mode:$forge" in
    direct-PR:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This task ships **direct-PR** to a Gerrit review server: you publish the change yourself, without the no-mistakes pipeline.
Gerrit has no pull requests, so there is nothing to open; publishing creates the change.
The task is complete only when committed on your branch.
When it is implemented and committed, publish it.
EOF
      fm_gerrit_publish_block
      cat <<EOF
Do NOT run /no-mistakes.
EOF
      ;;
    no-mistakes:gerrit)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes forge=gerrit shape=squash$contract_consent
Ship branch: $branch
This project's review server is Gerrit: it has no pull requests and no forge CI the pipeline can watch, so **no-mistakes runs here as a review pass that ends at a ready branch**, and you then publish that branch as one change.
Pass \`--skip push,pr,ci\` on every \`no-mistakes axi run\` for this task, and skip nothing else: \`review\`, \`test\`, \`document\`, and \`lint\` are the whole point of the run.
Those three are the only steps that reach a forge, and skipping them is a supported outcome, not a degraded one.
The task is complete only when committed on your branch.
When you believe it is complete, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate.
That first \`done:\` is the handoff that starts the pipeline; it is not a request to publish.

EOF
      fm_verification_plan_block "$brief" "${base:-}"
      fm_nm_driving_block "$forge"
      cat <<EOF

Because \`push\` is skipped, the pipeline's fixes DO NOT arrive in your checkout: each fix round commits onto a branch inside no-mistakes' own local gate repository, and with no push nothing carries those commits back to you.
Your tree never goes dirty and nothing interrupts you, so a passed run whose fixes are still in the gate looks exactly like a passed run whose fixes you already have.
You may not publish until you have closed that gap:
1. After the run reaches its outcome, read \`branch_sync.next_action\` from \`no-mistakes axi status\`.
2. When its code is \`recover_custody\`, run the exact command that status prints - \`no-mistakes axi sync --recover\` - and confirm \`branch_sync.state\` comes back \`custody_returned\` on a clean tree. The printed command is authoritative if it differs. The \`run_pipeline\` next action status reports after recovery is not an instruction to run again: the recovered head is the one the passed run validated, so publish it.
   When its code is \`inspect_and_reconcile_manually\` instead, the pipeline head diverged from your submitted head and status offers no recovery yet.
   Append \`blocked [at=<epoch>]: inspect_and_reconcile_manually\` and stop.
   Firstmate returns custody through its bind-archive route (the \`validation-supervision\` skill) and sends you the exact steps; never reset, merge, cherry-pick, or start another run yourself. After a passing outcome, that route adopts the validated pipeline head and returns you to step 3 to publish without another run.
3. Confirm with \`git log\` that \`$branch\` now carries every fix commit the run made, whether or not step 2 was needed.
An unrecovered fix round is an unfinished task, never housekeeping: publishing without it is how the UNFIXED code reaches review.
Your ready report is refused while the run still holds your branch, while its outcome is missing or not passing, or while your HEAD's tree differs from the run's result.

When the run's outcome is passed, passed-with-skips, or passed-with-override and step 3 holds, publish.
The squashed change carries only the oldest commit's message, so the pipeline's own fix commits never reach the reviewer's description; your report is how they reach the captain.
After publishing and immediately before your ready report, append one line \`note [at=<epoch>]: pipeline changes: {finding} - {fix it made}; {finding} - {fix it made}\` to the status file, one short clause per finding the run fixed, taken from the run's \`fixes\` table and the gate findings its drive calls returned (\`no-mistakes axi logs --step <step> --full\` has the detail); write \`note [at=<epoch>]: pipeline changes: none\` when it fixed nothing.
EOF
      fm_gerrit_publish_block
      ;;
    direct-PR:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=direct-PR$contract_forge$contract_consent
Ship branch: $branch
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
When it is implemented and committed, push your branch and open a PR with \`$forge_cli\` that is ready for review, not a draft$pr_base.
Before you report done, read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
${closes_note}Then append \`done [at=<epoch>]: PR {url}\` to the status file and stop.
That \`done:\` is accepted only when this copy's HEAD - your latest commit - is pushed to your PR branch; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      ;;
    local-only:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only$contract_reconciled
Ship branch: $branch
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`$branch\`. Do NOT push, do NOT open a PR, do NOT merge.
A \`done:\` is accepted when the named head is on this project's shared local branch, not only on a detached copy; the check tests that head, not merely that a branch moved.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append \`done [at=<epoch>]: ready in branch $branch\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
      ;;
    no-mistakes:*)
      cat <<EOF
# Definition of done
Delivery contract: mode=no-mistakes$contract_forge$contract_consent
Ship branch: $branch
The task is complete only when committed on your branch.
When you believe it is complete, append \`done [at=<epoch>]: {summary}\` to the status file and stop.
Firstmate will then instruct you to run /no-mistakes to validate and ship a PR.
That first \`done:\` is the handoff that starts the pipeline, which owns the push; it is not a request to push from this copy.
${closes_note_nm}${nm_base}
EOF
      fm_verification_plan_block "$brief" "${base:-}"
      fm_nm_driving_block "$forge"
      cat <<EOF

After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back from the forge and confirm it is not a draft $draft_check
A draft cannot be merged, so a done report on one leaves the merge unasked.
${closes_check_nm}Then append \`done [at=<epoch>]: PR {url} checks green\` and stop. You are finished.
That CI-ready \`done:\` is accepted only when this copy's HEAD - your latest commit - is one the /no-mistakes run pushed, so commit nothing after the run; the check tests that commit, not merely that a branch moved.
If you deliberately keep the PR a draft, append \`paused [at=<epoch>]: {why the draft is held}\` instead of done.
EOF
      ;;
    *)
      echo "error: fm_dod_block: unknown delivery mode '$mode'" >&2
      return 1 ;;
  esac
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>, ignoring
# refs that match the optional <excluded-ref-glob>.
# --contains tests that exact commit, so a branch that moved to a different
# tip does not count.
fm_dod_ref_contains() {  # <repo> <ref-namespace> <sha> [<excluded-ref-glob>]
  local repo=$1 ns=$2 sha=$3 exclude=${4:-} refs ref
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  [ -n "$sha" ] || return 1
  refs=$(git -C "$repo" for-each-ref --format='%(refname)' --contains="$sha" "$ns" 2>/dev/null) || return 1
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    # shellcheck disable=SC2254 # the exclusion is a glob by contract
    [ -n "$exclude" ] && case "$ref" in $exclude) continue ;; esac
    return 0
  done <<EOF
$refs
EOF
  return 1
}

# 0 when a done: note reports the no-mistakes CI-ready PR (`PR <url> checks
# green`, with any surrounding text). bin/fm-crew-state.sh takes its CI-ready
# path on this same test, so every CI-ready line it acts on is gated.
fm_dod_note_reports_ci_ready() {  # <note>
  # A note is CI-ready only when it names a checks-green result and an actual
  # pull request reference. "PR checks green" and "PROD ... checks green" name
  # no reference, and a substring match made "PROD" read as one.
  local note=$1
  [[ $note == *"checks green"* ]] || return 1
  [[ $note =~ (^|[^[:alnum:]])PR[[:space:]]*#[0-9]+ ]] && return 0
  [[ $note =~ /pull/[0-9]+ ]] && return 0
  [[ $note =~ /merge_requests/[0-9]+ ]] && return 0
  [[ $note =~ /pulls/[0-9]+ ]] && return 0
  [[ $note =~ /c/[^[:space:]]+/\+/[0-9]+ ]] && return 0
  return 1
}

# 0 when a done: note reports a change published to a Gerrit review server
# (`PR <change url> published for review`), which is the ready report of both
# publishing modes on that forge.
fm_dod_note_reports_published_change() {  # <note>
  case "$1" in
    *PR*"published for review"*) return 0 ;;
  esac
  return 1
}

# 0 when this ship done: is one the named-head gate must accept or refuse.
# no-mistakes pre-validation done: is the pipeline handoff and is not gated.
# Empty mode is treated as no-mistakes, the unregistered-project default.
fm_dod_should_gate_ship_done() {  # <kind> <mode> <line>
  local note
  [ "$1" = ship ] || return 1
  [ "$(status_line_verb "$3")" = "done" ] || return 1
  note=$(status_line_note "$3")
  case "$2" in
    direct-PR|local-only) return 0 ;;
    no-mistakes|'')
      fm_dod_note_reports_ci_ready "$note" || fm_dod_note_reports_published_change "$note" ;;
    *) return 1 ;;
  esac
}

# The PR/MR URL from a `done: PR <url>...` note, or empty.
fm_dod_pr_url_from_done_note() {  # <note>
  local note=$1 url
  case "$note" in
    PR\ https://*|PR\ http://*) ;;
    *) return 1 ;;
  esac
  url=${note#PR }
  url=${url%% *}
  printf '%s\n' "$url"
}

# The last recorded <key>= value in <meta>, or empty.
fm_dod_meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# 0 when the forge's head for a PR is the head the done names. In no-mistakes
# mode the pipeline pushes it, possibly with commits the worker clone never
# fetched. A direct-PR worker pushes from its own copy, so its named head stays
# that copy's HEAD and a later unpushed commit is refused.
fm_dod_forge_head_is_named_head() {  # <mode>
  case "$1" in
    no-mistakes|'') return 0 ;;
  esac
  return 1
}

# 0 when <url> is the task's recorded pr= and the forge holds its head:
# bin/fm-pr-check.sh recorded the forge's pr_head= for it in no-mistakes mode,
# or the merge poll recorded it merged (<state>/<id>.pr-poll-merge-notified,
# bin/fm-pr-lib.sh). That head is stored outside the worker copy even when
# this clone never fetched it or the forge deleted its branch after a squash
# merge. A recorded Gerrit change needs neither: its pr= is written only after
# the live published-tree check accepted it.
fm_dod_recorded_pr_on_forge() {  # <state> <id> <meta> <mode> <url>
  local state=$1 id=$2 meta=$3 mode=$4 url=$5
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  [ "$(fm_dod_meta_value "$meta" pr)" = "$url" ] || return 1
  if fm_dod_forge_head_is_named_head "$mode" && [ -n "$(fm_dod_meta_value "$meta" pr_head)" ]; then
    return 0
  fi
  ( fm_pr_url_parse "$url" \
    && { [ "$FM_PR_PROVIDER" = gerrit ] \
      || fm_pr_poll_merge_already_notified "$state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; } )
}

# 0 when the task's own durable records name a pull request of <url>'s project
# other than <url> itself, so the task owns several PRs: its recorded pr= is
# another PR, a merge it already landed (state/<id>.pr-poll-merge-notified) is
# another PR, or a `done: PR <url>` ready report in state/<id>.status names
# another PR. The worker copy of such a task rests on one PR's head, on a local
# tip that carries several PRs' content, or on a PR already merged whose branch
# is gone, so its HEAD is not the head of the PR a merge call names;
# bin/fm-pr-check.sh judges that PR's forge head instead at merge time. Only
# positive evidence counts: absent, unreadable, or malformed records answer 1,
# and a single-PR task is judged on its copy's HEAD exactly as before.
fm_dod_task_owns_several_prs() {  # <state> <id> <meta> <url>
  # A subshell, because parsing a URL overwrites the caller's FM_PR_* identity.
  (
    state=$1 id=$2 meta=$3
    fm_pr_url_parse "$4" || exit 1
    provider=$FM_PR_PROVIDER host=$FM_PR_HOST path=$FM_PR_PATH number=$FM_PR_NUMBER
    url=$FM_PR_URL
    if [ -n "$meta" ] && [ -f "$meta" ]; then
      recorded=$(fm_dod_meta_value "$meta" pr)
      [ -z "$recorded" ] || [ "$recorded" = "$url" ] || exit 0
    fi
    fm_pr_poll_merge_marker_names_other "$state" "$id" "$provider" "$host" "$path" "$number" \
      && exit 0
    status="$state/$id.status"
    [ -f "$status" ] && [ ! -L "$status" ] || exit 1
    while IFS= read -r candidate; do
      [ -n "$candidate" ] || continue
      if fm_pr_url_parse "$candidate" \
        && [ "$FM_PR_PROVIDER" = "$provider" ] && [ "$FM_PR_HOST" = "$host" ] \
        && [ "$FM_PR_PATH" = "$path" ] && [ "$FM_PR_NUMBER" != "$number" ]; then
        exit 0
      fi
    done <<EOF
$(grep -E '^done([[:space:]]|\[|:)' "$status" 2>/dev/null \
      | grep -oE 'PR[[:space:]]+https?://[^[:space:]]+' \
      | sed -E 's/^PR[[:space:]]+//; s/[.,;:)]+$//')
EOF
    exit 1
  )
}

# 0 when <url> names a Gerrit change whose current patch set carries the tree of
# the worktree's HEAD. The revision is read live and bounded, because the server
# is the only place a refs/for/ push leaves it, and it must already be an object
# in the worktree - the publish that made it ran there - so a patch set pushed
# from elsewhere matches only once this copy holds it.
fm_dod_gerrit_change_carries_head() {  # <worktree> <url>
  local wt=$1 url=$2 revision head_tree revision_tree lib
  fm_pr_url_parse "$url" || return 1
  [ "$FM_PR_PROVIDER" = gerrit ] || return 1
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-pr-lib.sh"
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  revision=$(fm_run_timed 10 bash -c '
    . "$1"
    fm_pr_gerrit_read_revision "$2" "$3" || exit 1
    printf "%s\n" "$FM_PR_RECORD_REVISION"
  ' _ "$lib" "$FM_PR_HOST" "$FM_PR_NUMBER" 2>/dev/null) || return 1
  fm_pr_head_valid "$revision" || return 1
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || return 1
  revision_tree=$(git -C "$wt" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) || return 1
  [ -n "$head_tree" ] && [ "$head_tree" = "$revision_tree" ]
}

# The task's durable verification-plan source, as the no-mistakes plan block
# writes it beside the brief: <data>/<task-id>/verification-plan.md.
fm_dod_nm_expected_plan() {  # <state> <task-id>
  local data=${FM_DATA_OVERRIDE:-}
  [ -n "$data" ] || data=$(cd "$(dirname "$1")" 2>/dev/null && pwd)/data
  printf '%s/%s/verification-plan.md\n' "$data" "$2"
}

# Single owner of the `axi status` read used by the custody and
# completion-evidence checks. It is a read-only query to a shared daemon that can
# sit quiet while the host is busy, so it is stopped by silence (no output and no
# process-tree CPU progress for FM_DOD_NM_STALL_SECS, default the repo-wide quiet
# interval), never by a wall clock. Returns 0 with the status on stdout; 2 when
# the read went silent, which is unknown rather than a failed run (the caller
# says so, sets FM_NM_READ_STALLED so later reads in its process are unknown at
# once, and the read is tried again later); 1 when the status is unreadable.
fm_dod_nm_status_out() {  # <worktree>
  local wt=$1 out rc=0 stall=${FM_DOD_NM_STALL_SECS:-}
  case "$stall" in ''|*[!0-9]*|0*) stall=$(fm_progress_quiet_secs) ;; esac
  out=$(FM_NM_READ_PROGRESS=1 fm_nm_run_checked "$wt" "$stall" axi status) || rc=$?
  [ "$rc" -ne 124 ] || return 2
  if [ "$rc" -ne 0 ] || ! printf '%s\n' "$out" | grep -q '^run:'; then
    return 1
  fi
  printf '%s\n' "$out"
}

# Reason line for a status read that went silent: unknown, not a verdict.
fm_dod_nm_unanswered() {  # <what the read was for>
  printf '%s\n' "the no-mistakes run for this copy did not answer (no output or CPU progress), so $1 is unknown, not a verdict; read it again"
}

# 0 when the run for this copy exposes usable revision-bound verification-plan
# evidence bound to this task's own plan source and validated revision (the
# recorded pr_head in <meta>, or the copy's HEAD); 1 with a reason otherwise.
# This proves the plan and revision were accounted for, never that the reviewer
# graded every item correctly.
fm_dod_nm_evidence_required() {  # <worktree> <state> <task-id> [meta]
  local wt=$1 state=$2 id=$3 meta=${4:-} out expected reason recorded='' rc
  if [ -z "$state" ] || [ -z "$id" ]; then
    printf '%s\n' "the task data path is unavailable, so its verification-plan evidence cannot be bound"
    return 1
  fi
  expected=$(fm_dod_nm_expected_plan "$state" "$id")
  rc=0
  out=$(fm_dod_nm_status_out "$wt") || rc=$?
  if [ "$rc" -eq 2 ]; then
    FM_NM_READ_STALLED=1
    fm_dod_nm_unanswered "its verification-plan evidence"
    return 2
  elif [ "$rc" -ne 0 ]; then
    printf '%s\n' "the no-mistakes run for this copy could not be read, so its verification-plan evidence is unavailable"
    return 1
  fi
  [ -z "$meta" ] || recorded=$(fm_dod_meta_value "$meta" pr_head)
  if reason=$(fm_nm_evidence_problem "$wt" "$out" "$expected" "$recorded"); then
    printf '%s\n' "$reason"
    return 1
  fi
  return 0
}

# 0 when the worker copy holds the result of its own passed no-mistakes run:
# the run's outcome is passed, passed-with-skips or passed-with-override (the
# passing set bin/fm-crew-state.sh reads), that pipeline owns no unreturned work (branch_sync.next_action.code is neither
# recover_custody nor continue_active_run) and HEAD's tree equals the tree of the
# pipeline's current head resolved in this copy. On a Gerrit project push is
# skipped, so a fix round's commits stay in the gate until custody is recovered,
# and a copy that publishes before recovering has a server patch set that agrees
# with its own unfixed HEAD - the published-tree check alone accepts it. Trees
# are compared rather than ancestry because the publish stamps a Change-Id and
# rewrites the branch's messages. An unreadable status refuses, as an unreadable
# change does. 1 when refused; stdout then holds a one-line reason.
fm_dod_nm_custody_returned() {  # <worktree>
  local wt=$1 out outcome code pipeline_head head_tree pipeline_tree rc=0
  out=$(fm_dod_nm_status_out "$wt") || rc=$?
  if [ "$rc" -eq 2 ]; then
    FM_NM_READ_STALLED=1
    fm_dod_nm_unanswered "whether its fixes are recovered"
    return 2
  elif [ "$rc" -ne 0 ]; then
    printf '%s\n' "the no-mistakes run for this copy could not be read, so its fixes cannot be proven recovered"
    return 1
  fi
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    passed|passed-with-skips|passed-with-override) ;;
    *)
      printf '%s\n' "the no-mistakes run for this copy has outcome ${outcome:-(none)}, not a pass, so the published work is not validated"
      return 1 ;;
  esac
  code=$(fm_nm_branch_sync_nested "$out" next_action code)
  case "$code" in
    recover_custody|continue_active_run)
      printf '%s\n' "the no-mistakes run still holds this copy's branch (next action $code), so its fixes are not recovered into the published work"
      return 1 ;;
  esac
  pipeline_head=$(fm_nm_branch_sync_nested "$out" pipeline current_head)
  [ -n "$pipeline_head" ] || pipeline_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head_sha)")
  head_tree=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null) || head_tree=
  pipeline_tree=
  if fm_pr_head_valid "$pipeline_head"; then
    pipeline_tree=$(git -C "$wt" rev-parse --verify --quiet "$pipeline_head^{tree}" 2>/dev/null) || pipeline_tree=
  fi
  if [ -z "$head_tree" ] || [ -z "$pipeline_tree" ] || [ "$head_tree" != "$pipeline_tree" ]; then
    printf '%s\n' "this copy's HEAD does not carry the no-mistakes run's result ${pipeline_head:-(unknown head)}, so the pipeline's fixes are not in the published work"
    return 1
  fi
  return 0
}

# Refreshes <repo>'s remote-tracking refs from every remote except the local
# no-mistakes gate, which is a validation copy on this machine: fetching it
# would count work that no real remote holds. When <project> is given, its
# remotes are refreshed the same way after <repo>'s. In each repository origin,
# when there is one, is fetched first, then the other remotes. Each fetch is
# bounded to <seconds> (default 30) and is non-interactive. When <deadline>
# (epoch seconds) is given, each fetch is also bounded to an even share of the
# time left before it among the remotes still to fetch in both repositories,
# so one remote that hangs cannot take the time of the ones after it, <project>'s
# included; a remote whose turn comes after <deadline> is not fetched.
# --no-prune keeps a branch a remote has dropped visible whatever fetch.prune
# says, and the explicit refspec covers every branch even when a clone tracks
# only some of them.
# A fetch that fails, times out, or is not made only leaves the last-known refs
# in place; its remote is appended to FM_DOD_REFRESH_FAILED (", "-separated),
# with " (project clone)" after a <project> remote, so a refusal can say its
# verdict used those refs. Always returns 0.
# The named-head gate below owns this refresh.
FM_DOD_REFRESH_FAILED=
fm_dod_refresh_remote_refs() {  # <repo> [<seconds>] [<deadline>] [<project>]
  # measured: value=30 date=2026-12-04 host=Mac-Studio margin=23x (a non-interactive git fetch of origin from this worktree took 1.31 s)
  local repo=$1 seconds=${2:-30} deadline=${3:-} project=${4:-} where dir label remote first rest remotes='' pending=0 bound left
  [ -n "$repo" ] && [ -d "$repo" ] || return 0
  for where in repo project; do
    dir=$repo
    [ "$where" = repo ] || dir=$project
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    first='' rest=''
    while IFS= read -r remote; do
      case "$remote" in
        ''|no-mistakes) continue ;;
        origin) first="$where origin"$'\n' ;;
        *) rest="$rest$where $remote"$'\n' ;;
      esac
      pending=$((pending + 1))
    done <<EOF
$(git -C "$dir" remote 2>/dev/null)
EOF
    remotes="$remotes$first$rest"
  done
  while read -r where remote; do
    [ -n "$remote" ] || continue
    dir=$repo label=''
    [ "$where" = repo ] || { dir=$project; label=' (project clone)'; }
    bound=$seconds
    if [ -n "$deadline" ]; then
      left=$((deadline - $(date +%s)))
      [ "$left" -le 0 ] || left=$(((left + pending - 1) / pending))
      [ "$left" -ge "$bound" ] || bound=$left
    fi
    pending=$((pending - 1))
    [ "$bound" -gt 0 ] \
      && GIT_TERMINAL_PROMPT=0 fm_run_timed "$bound" git -C "$dir" fetch --quiet --no-prune --no-tags --no-recurse-submodules \
        "$remote" "+refs/heads/*:refs/remotes/$remote/*" </dev/null >/dev/null 2>&1 \
      || FM_DOD_REFRESH_FAILED="$FM_DOD_REFRESH_FAILED${FM_DOD_REFRESH_FAILED:+, }$remote$label"
  done <<EOF
$remotes
EOF
  return 0
}

# 0 when <sha> is on a ref that survives the disposable worktree, read from the
# refs as they are now.
fm_dod_named_head_on_surviving_ref() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 mode=$3 sha=$4 gate_mirror='refs/remotes/no-mistakes/*'
  fm_dod_ref_contains "$wt" refs/remotes "$sha" "$gate_mirror" && return 0
  fm_dod_ref_contains "$project" refs/remotes "$sha" "$gate_mirror" && return 0
  [ "$mode" = local-only ] && fm_dod_ref_contains "$project" refs/heads "$sha"
}

# 0 when <sha> is reachable from a ref that survives the disposable worktree:
# any remote-tracking ref except the local no-mistakes gate mirror
# (refs/remotes/no-mistakes/*, which never leaves this machine), or - for
# local-only - heads in the project clone. The gate mirror does not count even
# after a refresh.
# In no-mistakes mode the pipeline pushes from its own gate clone, so origin
# can hold a head that neither this copy nor the project clone has fetched.
# When the caller sets FM_DOD_REFRESH_REMOTES=1, a head those refs do not show
# triggers one fm_dod_refresh_remote_refs of the copy, and of the project clone
# when its git directory differs, bounded at 30 seconds per fetch, and is then
# checked again. When FM_DOD_REFRESH_DEADLINE (epoch seconds) is also set, the
# whole refresh, every fetch in both repositories together, ends by then, and
# none is made once it has passed. Without FM_DOD_REFRESH_REMOTES the check
# reads the refs as they are and makes no network call. FM_DOD_REFRESH_FAILED
# names any remote that could not be refreshed, including one left unfetched
# because the deadline had passed.
fm_dod_named_head_reachable_outside_worktree() {  # <worktree> <project> <mode> <sha>
  local wt=$1 project=$2 deadline=${FM_DOD_REFRESH_DEADLINE:-} wt_common project_common separate=''
  FM_DOD_REFRESH_FAILED=
  fm_dod_named_head_on_surviving_ref "$@" && return 0
  [ "${FM_DOD_REFRESH_REMOTES:-0}" = 1 ] || return 1
  case "$deadline" in
    0*|*[!0-9]*) return 1 ;;
  esac
  if [ -n "$project" ] && [ -d "$project" ]; then
    wt_common=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || wt_common=
    project_common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || project_common=
    if [ -n "$project_common" ] && [ "$project_common" != "$wt_common" ]; then
      separate=$project
    fi
  fi
  fm_dod_refresh_remote_refs "$wt" 30 "$deadline" "$separate"
  fm_dod_named_head_on_surviving_ref "$@"
}

# 0 only for an actually merged PR this task recorded, never for a merely
# recorded open PR head. Used by the narrow already-landed cleanup path when a
# review re-read is impossible because the worker copy is gone.
fm_dod_pr_merged_on_forge() {  # <state> <id> <url>
  [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] || return 1
  ( fm_pr_url_parse "$3" \
    && fm_pr_poll_merge_already_notified "$1" "$2" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" )
}

# Completion eligibility, including local-only reconciliation, is owned by this file's header.
# There is no free-text SHA scan: a SHA that happens to appear in the note is
# not the named head. A final mode=no-mistakes ready report requires the run's
# task-bound verification-plan snapshot even when a recorded PR/head exists;
# only an actually merged PR whose worker copy is gone skips that re-read. A
# merge-time registration call (scope=registration) is not a ready report: the
# merge's own live checks authorize it, so it does not re-read completion.
# Returns 0 for an accepted or ungated claim, 1 when refused, or 2 when the
# no-mistakes run did not answer in time (unknown: nothing was refused and the
# claim is judged again on a later read); only a nonzero return prints a one-line
# reason. <state> <id> <meta> supply pr=,
# pr_head=, and the merge-notified marker; <meta> may be a captured copy
# (bin/fm-fleet-snapshot.sh), so the marker is read from <state>.
fm_dod_accept_ship_done() {  # <kind> <mode> <worktree> <project> <line> [<state> <id> <meta> [<scope>]]
  local kind=$1 mode=$2 wt=$3 project=$4 line=$5 state=${6:-} id=${7:-} meta=${8:-} scope=${9:-} url sha gerrit recorded
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 0
  url=$(fm_dod_pr_url_from_done_note "$(status_line_note "$line")") || url=''
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    # The one evidence-free final acceptance: the PR is actually merged and
    # this copy is gone, so no review re-read is possible. A recorded open PR
    # head never qualifies.
    if fm_dod_pr_merged_on_forge "$state" "$id" "$url"; then
      return 0
    fi
    printf '%s\n' "named head cannot be verified: worktree missing"
    return 1
  fi
  if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
    printf '%s\n' "named head cannot be verified: worktree is not a git copy"
    return 1
  fi
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) || {
    printf '%s\n' "named head could not be resolved"
    return 1
  }
  gerrit=0
  [ -n "$url" ] && fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = gerrit ] && gerrit=1
  # Gerrit can publish before the pipeline's fix commits are recovered. The
  # actionable custody refusal must come first: the run result it names is not
  # in this copy yet, so plan/head evidence cannot be validated until recovery.
  if [ "$gerrit" = 1 ]; then
    recorded=0
    if [ -n "$url" ] && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
      recorded=1
    fi
    # A recorded Gerrit pr= is written only after the live published-tree check
    # accepted it, so it can avoid a later forge read; it never skips the local
    # custody and task-bound validation evidence below. An unrecorded change
    # still refuses while the forge read is skipped.
    if [ "${FM_CREW_STATE_NO_FORGE:-0}" = 1 ] && [ "$recorded" != 1 ]; then
      printf '%s\n' "named head $sha cannot be verified locally: forge read skipped"
      return 1
    fi
    case "$mode" in
      no-mistakes|'')
        fm_dod_nm_custody_returned "$wt" || return $? ;;
    esac
  fi
  # A final no-mistakes ready report always needs the run's task-bound plan
  # evidence, even when a recorded PR head exists: publication is not
  # validation of this task's plan. On Gerrit the custody check above runs
  # first so recovery remains the prerequisite, never an evidence-path error.
  if [ "$mode" = no-mistakes ] && [ -n "$state" ] && [ -n "$id" ] && [ "$scope" != registration ]; then
    fm_dod_nm_evidence_required "$wt" "$state" "$id" "$meta" || return $?
  fi
  if [ -n "$url" ] && fm_dod_recorded_pr_on_forge "$state" "$id" "$meta" "$mode" "$url"; then
    return 0
  fi
  if [ "$gerrit" = 0 ] && fm_dod_note_reports_published_change "$(status_line_note "$line")"; then
    printf '%s\n' "the published-for-review report does not name a Gerrit change in the canonical https://<host>/c/<project>/+/<number> form"
    return 1
  fi
  if [ "$gerrit" = 1 ]; then
    if fm_dod_gerrit_change_carries_head "$wt" "$url"; then
      return 0
    fi
    printf '%s\n' "named head $sha is not the published content of $url: the change's current patch set does not carry this copy's HEAD tree, or it could not be read"
    return 1
  fi
  if fm_dod_named_head_reachable_outside_worktree "$wt" "$project" "$mode" "$sha"; then
    return 0
  fi
  if [ -n "$FM_DOD_REFRESH_FAILED" ]; then
    printf '%s\n' "named head $sha is unreachable outside the worker copy; could not refresh remote: $FM_DOD_REFRESH_FAILED, so this verdict used the last-known refs and the work may be there; retry once the remote is reachable"
    return 1
  fi
  printf '%s\n' "named head $sha is unreachable outside the worker copy"
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --verification-plan)
      [ "$#" -eq 2 ] || { echo 'error: use bash bin/fm-dod-lib.sh --verification-plan <brief>' >&2; exit 2; }
      fm_brief_verification_plan "$2"
      ;;
    --shape)
      [ "$#" -eq 1 ] || { echo 'error: use bash bin/fm-dod-lib.sh --shape' >&2; exit 2; }
      fm_dod_item_shape shape
      ;;
    --pr-size-budget)
      [ "$#" -le 2 ] || { echo 'error: use bash bin/fm-dod-lib.sh --pr-size-budget [<brief>]' >&2; exit 2; }
      if [ "$#" -eq 1 ]; then printf '%s\n' "$FM_PR_SIZE_CEILING"; exit 0; fi
      [ -f "$2" ] && [ -r "$2" ] || { printf 'error: PR size budget brief is not a readable file: %s\n' "$2" >&2; exit 1; }
      rc=0
      out=$(fm_brief_pr_size_budget "$2") || rc=$?
      case "$rc" in
        0) printf '%s\n' "$out" ;;
        1) printf '%s\n' "$FM_PR_SIZE_CEILING" ;;
        *) printf 'error: %s\n' "$out" >&2; exit 1 ;;
      esac
      ;;
    -h|--help)
      printf '%s\n' 'Usage: bash bin/fm-dod-lib.sh --verification-plan <brief>' \
        '       bash bin/fm-dod-lib.sh --shape' \
        '       bash bin/fm-dod-lib.sh --pr-size-budget [<brief>]' \
        'Render task DoD, grading, sources, exclusions and the shared review rubric for no-mistakes --verification-plan FILE.' \
        'CRLF input is accepted; unreadable or NUL-bearing input stops construction with an error; a present DoD must carry complete mandatory items in the tiered defining-skill format or the --shape format; a brief with no task DoD is not planned unless the task was promoted from a scout, whose plan states absent criteria and unrecognized exclusions.' \
        '--shape prints the mandatory item shape as key=value lines: id, lead, fields, authority_field, authorities, item, rule.' \
        '--pr-size-budget [<brief>] prints the brief'"'"'s declared PR size budget in changed lines, or the ceiling when it declares none or no brief is given; a malformed, conflicting or over-ceiling declaration exits 1.'
      ;;
    *) echo 'error: use bash bin/fm-dod-lib.sh --verification-plan <brief>, --shape, --pr-size-budget [<brief>] (or --help)' >&2; exit 2 ;;
  esac
fi
