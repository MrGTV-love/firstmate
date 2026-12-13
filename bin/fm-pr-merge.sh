#!/usr/bin/env bash
# Merge a task's PR or MR after recording pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# Main's landing home also lands its own Firstmate repair PR with no task
# record, which records no pr= (the taskless landing below).
# The full canonical URL is parsed by bin/fm-pr-lib.sh. A GitHub pull request is
# addressed through gh by the derived owner and repository; a GitLab merge
# request is addressed through glab by the project URL rebuilt from the parsed
# host and path, so any instance works and no host is hardcoded; a Forgejo
# pull request is addressed through tea by the derived owner and repository
# plus a "tea login" resolved fresh from the parsed host on every run. A Gerrit
# change is refused outright: that adapter is read-only, and the refusal at the
# parse below owns why.
#
# A PR can be a Firstmate landing when its task copy shares Firstmate's Git
# history or its repository is any remote of this code root. Such a landing runs
# only in an unseeded primary Git worktree whose config/firstmate-role records
# a local maintainer scope for the PR's repository (resolved by fm-role-lib.sh).
# Remotes identify candidate self-repository landings but never their owner.
# Unknown task lineage without a matching code-root remote refuses before any
# merge action; fetch full history with git fetch --unshallow in that task copy
# before retrying. Only proven-unrelated copies keep the home-local merge path.
# Other homes refuse before bookkeeping and hand the PR to Main: a landing-record
# task spawned there lands it under its own task id and is torn down normally;
# .agents/skills/ship-landing/SKILL.md owns reuse of the PR's review evidence and
# author attribution. The refusal names a home only when that home's own role
# record proves the grant; otherwise it names the grant to find, never a path or a remote. A remote or
# unreadable parent uses the parent channel, and an unreadable primary-worktree
# record names its repair. One-task --upstream-consent authorizes a contribution
# (push and PR), not a landing; the repository's maintainer lands it.
# Main's state/.firstmate-landing.lock serializes all such landings from
# verification through the confirmed outcome and notification. Every other
# project keeps its existing merge path, with no lock.
# .agents/skills/ship-landing/SKILL.md owns the train planning procedure.
# This is installation-local coordination, not a lock against external forge
# users or independent installations with their own explicit maintainer grants;
# the live head checks still apply.
# A repair PR opened by a direct session has no state/<id>.meta. The merge gates
# guard against landing unproven code, and a task record proves nothing they
# judge, so that landing home lands such a GitHub PR taskless when no record
# exists for the given id and the PR repository is a remote of this code root.
# The given id must be the PR's own identity, pr-github.com-<owner>-<repo>-<number> in
# lowercase, so the captain hold checked is never the caller's choice. With no
# merge poll to record a queued outcome, it refuses any --auto argument and any
# base whose rules do not prove there is no merge queue. It also refuses
# --allow-red and --allow-missing, because a waived check needs a landing-record
# task. Every gate
# below still runs, keyed on the PR URL and its live head; bin/fm-review-record.py
# owns the --taskless review subject, whose builder is unknown. Skipped is only
# bookkeeping with no subject without a task: spawn generation, the pr=/pr_head=
# record and its merge poll, the PR binding, worktree lineage from the record,
# the merge-authority record, backlog close and the pool-copy prune. The outcome
# is recorded under the given id and marked taskless, with no per-id merge marker. Without a task record any
# other forge, home or repository refuses with the unchanged missing-metadata error.
# A PR that a task record in this home binds as its pr= is that task's, never
# taskless, and is refused by name, at selection and again under the landing lock
# immediately before the merge call.
# A task record that cannot be read also refuses the taskless landing.
# A merge command that fails on a PR then read back merged records the outcome
# as external, because this invocation cannot prove it landed the PR, and still
# exits with that failure.
# A successful merge command whose outcome cannot be recorded exits nonzero,
# because no merge poll would report it later, and so does one whose PR then
# reads back queued rather than merged.
#
# Every supported forge verifies recorded review evidence inside the away-record
# hold immediately before its merge command. bin/fm-review-record.py's header owns
# the review/captain-word rule and recording CLI; neither --attended-override nor
# away authority substitutes for this evidence, and captain words waive no guard.
# An accepted verify's 'pipeline author family not recorded' and 'reviewed by an
# authoring family (<families>)' facts are written into the existing
# merge-authority record; bin/fm-merge-authority-lib.sh owns its
# backward-compatible optional-line format, reader and short record lifetime.
#
# Merge method on GitHub defaults to --squash when the caller passes none of
# --squash, --merge, --rebase, or --method after the optional -- separator.
# On Forgejo the merge style defaults to the repository's own
# default_merge_style, read live, and a merge is refused when it cannot be read.
# A GitHub merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the pull request
# is open, not a draft, not REVIEW_REQUIRED, mergeable, free of conflicts, every unwaived check
# is green at the exact current head commit, where github_checks_not_green below
# owns what makes a check green and judges each one by its current run, and
# every unwaived check the forge requires for the base branch has reported at
# that head. The rollup is read with pagination at that exact commit, validating
# page boundaries, total count, and unique context ids before classifying checks.
# Producer reads likewise validate the paginated total. Unreadable or incomplete
# sources, isolated missing-check visibility, and mergeable UNKNOWN use the same
# five-attempt bounded wait, re-reading every condition on each attempt.
# Only the final attempt is reported: incomplete sources remain unreadable,
# never evidence that a required check is missing, and exhausted UNKNOWN alone
# reports mergeability still pending rather than unmergeable.
# The head need not contain the base tip: a behind-base head that GitHub
# reports MERGEABLE merges, and main's own CI after the merge owns the
# combined tree. Off a proven merge queue (github_merge_enters_queue below),
# an attended --auto merge also needs a live mergeStateStatus at the last read
# where GitHub merges at once (CLEAN, HAS_HOOKS or UNSTABLE), because in any
# other state GitHub arms auto-merge, which lands later, outside this run's
# hold, away-authority and outcome checks; and when such a request, whether or
# not gh succeeded, does not read back merged or queued,
# github_disarm_auto_merge below disarms it and confirms that with a fresh read.
# A required check that never reported is absent from the checks
# list rather than red, so github_read_required_contexts below reads the
# required set from classic branch protection and active rulesets. Check-run
# requirements retain their producer app binding: a same-named check run from another app cannot
# satisfy them, and a duplicate name-only entry cannot weaken that binding.
# Unbound requirements match by name. A bound requirement reported as a check
# run also needs a matching producer in the check-runs read at the verified
# head, while one reported as a commit status matches by name, because the
# status carries no app id to compare. Status-creator app binding is not verified
# here, so an attended --attended-override -- --admin merge can bypass that
# protection without a missing-check waiver when a same-named status reported.
# An unreadable producer read still refuses.
# Successfully read requirements remain checked even if another
# source fails, so known missing checks and all read errors are reported together.
# github_branch_rules_unavailable_on_plan owns the narrow plan-unavailable
# exception; every other unreadable required source refuses.
# Every failing condition is reported, not just the first.
# A refused check names each failing check, whether the base branch requires
# it, whether it is still running or has failed, and whether a named waiver is
# available in this posture; an away record never offers one.
# The refusal then prints the exact re-run that waits for the check, and each
# attended waiver command by name.
# The verified head is then passed to gh as
# --match-head-commit, so a push that lands between that read and the merge
# fails the merge instead of landing commits nothing verified. Reading that
# state needs gh and jq, and either one absent stops the merge before any
# state is recorded. An attended --allow-red <check-name> may be passed once,
# with the name as a separate argument; it waives only checks with that exact
# name, still requires every other check green, and still binds the head. Its
# twin, an attended --allow-missing <check-name>, follows the same rules for one
# required check that has not reported: it waives only that exact name, still
# requires every other required check to have reported and every check to be
# green unless separately waived by --allow-red. It matches the required
# context name even for an app-bound requirement, and never waives an unreadable
# required source or producer read. Both are
# refused while the away-posture record exists, and neither
# applies on GitLab, where a merge already requires the head pipeline to have
# succeeded, or on Forgejo, where a merge already requires the head's combined
# commit status to have succeeded. After gh returns success, GitHub's live
# state is read back and
# accepted only when the pull request is merged or in the merge queue. gh's
# GraphQL API supplies that queue-aware read; when that read fails, gh-axi's
# own view still proves a landed merge, and every outcome it cannot prove
# refuses, reporting the failed gh read and naming both failed reads when the
# gh-axi view could not prove the outcome either.
# If the pull request remains open and the base branch has an effective
# merge_queue rule, an attended refusal names the queue's configured merge
# method and exact --attended-override -- --auto --<method> retry flags. While
# the away-posture record exists, asynchronous merge requests are refused and
# queue retry flags are not offered because they would outlive away authority.
# An attended caller that already passed the configured method with --auto is
# told instead that the accepted request has not entered the queue and its queue
# state has to be re-checked.
# No method is selected for the caller in any case. A rules response that names
# no queue rule, one that could not be read, rules that disagree, and a method
# this script does not recognise are four distinct outcomes and are reported
# apart, because each one leaves the operator somewhere different.
# A caller-requested --auto that leaves the pull request neither merged nor
# queued is refused the same way and says auto-merge was armed with nothing
# landed or queued yet, or, when the merge command itself failed, that auto-merge
# was requested with nothing proven merged or queued; both are read from the
# caller's own arguments rather than from the forge's prose.
# Every refusal that follows a merge command which returned success quotes that
# command's own output, marked as the forge's text and kept apart from this
# script's verdict, including the refusal for an outcome that cannot be read;
# a merge command that failed keeps its original error surfaced raw and first.
# GitLab adds no method flag at all: its merge method is the project's own
# setting, which the merge API applies, and imposing squash there would override
# that convention rather than mirror the GitHub default.
#
# A GitLab merge is refused unless every pre-merge condition holds, each read
# live at merge time rather than taken from recorded metadata: the merge request
# is open, detailed_merge_status is mergeable, has_conflicts is false,
# blocking_discussions_resolved is true, and the head pipeline succeeded at the
# exact current head commit. Every failing condition is reported, not just the
# first. The verified head is then passed to glab as --sha, so a push that lands
# between that read and the merge fails the merge instead of landing commits
# nothing verified. A recorded pr_head that disagrees with the live head is
# reported rather than trusted, because a rebase moves the head and leaves the
# recorded value stale. Reading that state needs glab and jq, and either one
# absent stops the merge before any state is recorded.
#
# A Forgejo merge is refused unless every pre-merge condition holds, each read
# live at merge time: the pull request is open, not a draft, mergeable is
# true, and the combined commit status at the exact current head, read across
# every status page, is success (an unconfigured status, reported as "none",
# refuses rather than being treated as nothing to check, the same reading
# GitLab's null head_pipeline gets above). Every
# failing condition is reported, not just the first. tea exposes no head-
# binding flag on its own merge subcommand, so the verified head is instead
# passed as head_commit_id to a direct call against Forgejo/Gitea's REST API
# (through "tea api"), which rejects a mismatched value with "head out of
# date" - verified against a real instance, along with every claim below about
# tea's and the API's exact behavior. Also unlike gh and glab, that API call
# reports an HTTP-level failure with exit status 0, so the merge is never
# judged by its own exit status: only a follow-up read confirming merged=true
# counts as landed. tea addresses a repository by owner/repository slug only;
# the host comes from a named "tea login" rather than the URL the way gh and
# glab take one, so the login registered for the parsed host is re-resolved
# fresh at merge time (bin/fm-pr-check.sh already required one at arm time,
# but a login can be renamed or removed afterwards). Reading and merging both
# need tea and jq, and either one absent stops the merge before any state is
# recorded. Forgejo has no merge-queue or scheduled-merge concept, so unlike
# GitHub and GitLab there is no away-mode async/queued case to detect: every
# accepted Forgejo merge here is immediate, and any caller-passed extra
# argument beyond a merge method is refused rather than silently dropped,
# because there is no established translation from a gh/glab-style flag into
# a Forgejo API field yet.
#
# Before either forge merge, the task's existing per-task control lock
# serializes the captain-hold check through the forge command. A still-held or
# unreadable row refuses before that command, so a captain approval must be
# recorded as an `answer --release` before this entrypoint is invoked.
# A refused hold prints that exact release command with the task's own id.
# While an away record exists (a quiet-mode record is a present captain, so its
# merges stay attended: bin/fm-afk-contract.sh mode) a green merge satisfying
# the recorded-review preconditions may proceed under away authority:
# the record's presence is the whole mechanical fact, and which merge the
# captain's away words meant is the supervision session's reading
# (bin/fm-branch-prompt.sh "Postures"). An unreadable record refuses rather
# than being skipped, neither posture releases a captain hold, and away
# authority lapses when the record is archived.
# The authority read and synchronous forge command share the away record's
# cross-subsystem lock, which bin/fm-afk-contract.sh owns, closing the common
# live-owner TOCTOU; failure to take it refuses before the forge call. Async and
# queued paths are refused while away. Two confused-agent-grade limitations are
# accepted rather than hidden: queue or base changes after GitHub's preflight can
# still enqueue, and killing this shell can orphan a forge child after stale-lock
# recovery. docs/architecture.md owns those away-merge limits, while
# docs/captain-hold-lifecycle.md owns the separate merge-to-cleanup residual.
# A failed forge command releases the lock after it returns. A successful one
# retains the lock until the accepted merge authority is persisted against the
# still-matching task metadata.
# Each merge rule and the captain-hold decision emit one event per decision
# through bin/fm-guard-event.sh, whose writer always exits 0 and never decides
# a merge.
#
# Extra args must not include --repo or -R in any form, including a bundled
# short-option cluster such as -yR, because the repository comes only from the
# URL, nor --sha or --match-head-commit because the head comes only from the
# live read. An existing task-meta pr= must equal the requested canonical URL,
# unless that bound PR has already merged - proven by its recorded merge
# notification - in which case the task's next PR is accepted so several PRs
# from one task can each merge in turn; while the bound PR is still unmerged a
# different URL is refused. Auto-merge (--auto), a protection bypass
# (--admin), and branch
# deletion (--delete-branch, -d and short-flag clusters, and GitLab's
# --remove-source-branch) are refused by default; --attended-override, parsed
# before the optional -- separator, re-enables those forge flags for an
# explicit captain instruction and never skips the live green check, the
# away-record read, or a captain hold.
#
# Usage: fm-pr-merge.sh <task-id> <pr-url> [--attended-override] [--repair-lane] [--allow-red <check-name>] [--allow-missing <check-name>] [-- <extra forge merge args>]
#
# On GitLab, this script confirms the MR is actually merged before reporting it;
# an auto-merge-queued or unconfirmed request leaves the poll armed and records
# no landed outcome. bin/fm-merge-outcome-lib.sh owns a confirmed merge's
# destination, normal-case deduplication, and at-least-once recovery.
# A landed merge whose outcome cannot be written is reported loudly rather than
# misreported as a failed merge.
# Once the outcome is recorded, bin/fm-pr-close-items.sh closes every backlog item the
# merged pull request names with a `Closes-backlog-item: <item-id>` line in its closes block, and
# the items of each pull request a merge train lists there with a `Train-member: <url>` line
# (bin/fm-pr-closes-lib.sh owns the block); an item it cannot close is
# reported by id with its reason and never changes this script's exit status.
# A taskless landing runs none of these closes.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
PROVIDER=$FM_PR_PROVIDER
PR_HOST=$FM_PR_HOST
PR_PATH=$FM_PR_PATH
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
# glab resolves the instance from the project URL passed to -R, so the host is
# rebuilt from the parsed identity rather than read from any ambient default.
PROJECT_URL="https://$FM_PR_HOST/$FM_PR_PATH"
# Firstmate never submits a Gerrit change, even though gerrit-axi can, so the
# refusal is stated rather than left as a silently absent provider branch.
# Submitting a Gerrit change means first recording a Code-Review+2, which is a
# positive attributed claim that a named human approved the change, read by
# colleagues and by any audit of the repository. Firstmate must not manufacture
# one. The server permitting self-approval is what makes this a policy boundary
# rather than a capability limit, so it is enforced here rather than assumed.
if [ "$PROVIDER" = gerrit ]; then
  echo "error: firstmate does not submit a Gerrit change: submitting requires an attributed human approval it must not manufacture, so a human submits the change on the server" >&2
  exit 2
fi
shift 2
ATTENDED_OVERRIDE=false
ALLOW_CAPTAIN_WORD=false
REPAIR_LANE=false
ALLOW_RED=()
ALLOW_MISSING=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --attended-override)
      ATTENDED_OVERRIDE=true
      shift
      ;;
    --attended-override=*)
      echo "error: --attended-override takes no value" >&2
      exit 2
      ;;
    --allow-captain-word)
      ALLOW_CAPTAIN_WORD=true
      shift
      ;;
    --allow-captain-word=*)
      echo "error: --allow-captain-word takes no value" >&2
      exit 2
      ;;
    --repair-lane)
      REPAIR_LANE=true
      shift
      ;;
    --repair-lane=*)
      echo "error: --repair-lane takes no value" >&2
      exit 2
      ;;
    --allow-red)
      [ -n "${2:-}" ] || { echo "error: --allow-red requires a check name" >&2; exit 2; }
      [ "${#ALLOW_RED[@]}" -eq 0 ] || { echo "error: --allow-red may be specified only once" >&2; exit 2; }
      ALLOW_RED+=("$2")
      shift 2
      ;;
    --allow-red=*)
      echo "error: --allow-red requires a separate check name argument" >&2
      exit 2
      ;;
    --allow-missing)
      [ -n "${2:-}" ] || { echo "error: --allow-missing requires a check name" >&2; exit 2; }
      [ "${#ALLOW_MISSING[@]}" -eq 0 ] || { echo "error: --allow-missing may be specified only once" >&2; exit 2; }
      ALLOW_MISSING+=("$2")
      shift 2
      ;;
    --allow-missing=*)
      echo "error: --allow-missing requires a separate check name argument" >&2
      exit 2
      ;;
    --) shift; break ;;
    *) break ;;
  esac
done
# --allow-red names one check run to waive, which only GitHub's per-check
# reading can match. GitLab and Forgejo each collapse their checks into a
# single head verdict - a head pipeline status and a combined commit status -
# so there is no per-check name to waive there and the green requirement stays
# absolute. Refuse the combination rather than accept a flag that would be
# silently dropped into a refusal the caller cannot explain.
if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-red does not apply to GitLab, where a merge already requires the head pipeline to have succeeded" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-red does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi
if [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
  case "$PROVIDER" in
    gitlab)
      echo "error: --allow-missing does not apply to GitLab, where a merge already requires the head pipeline to have succeeded" >&2
      exit 2
      ;;
    forgejo)
      echo "error: --allow-missing does not apply to Forgejo, where a merge already requires the head's combined commit status to have succeeded" >&2
      exit 2
      ;;
  esac
fi
if [ "$REPAIR_LANE" = true ] && [ "$PROVIDER" != github ]; then
  echo "error: --repair-lane is supported only for GitHub gate-removal PRs" >&2
  exit 2
fi

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

# The merge method the caller's own extra arguments named, in the --flag,
# --method <value> and --method=<value> forms caller_has_merge_method accepts.
caller_merge_method() {
  local arg method='' pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      method=$arg
      pending=false
      continue
    fi
    case "$arg" in
      --squash) method=squash ;;
      --merge) method=merge ;;
      --rebase) method=rebase ;;
      --method) pending=true ;;
      --method=*) method=${arg#--method=} ;;
    esac
  done
  printf '%s' "$method"
}

# Whether the caller's own extra arguments asked for auto-merge, including the
# --flag=value spelling the forge's flag parser accepts. --disable-auto cancels
# the request, and gh exposes no short option that could bundle either flag.
caller_requested_auto_merge() {
  local arg requested=1
  for arg in "$@"; do
    case "$arg" in
      --auto) requested=0 ;;
      --auto=*)
        case "${arg#--auto=}" in
          [tT]|[tT][rR][uU][eE]|1) requested=0 ;;
          *) requested=1 ;;
        esac
        ;;
      --disable-auto) requested=1 ;;
    esac
  done
  return "$requested"
}

reject_repo_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster, which both CLIs expand
      # one character at a time, so -yR carries --repo exactly as a bare -R does.
      -*R*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
    esac
  done
}

reject_head_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --sha|--sha=*|--match-head-commit|--match-head-commit=*)
        echo "error: extra merge arguments must not override the head commit" >&2
        return 1
        ;;
    esac
  done
}

reject_protected_forge_args() {
  local arg
  [ "$ATTENDED_OVERRIDE" = true ] && return 0
  for arg in "$@"; do
    case "$arg" in
      --auto|--auto=*|--admin|--admin=*|--delete-branch|--delete-branch=*|--remove-source-branch|--remove-source-branch=*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster. -d is gh's
      # --delete-branch, and -yd carries it the same way -yR carries --repo.
      -*d*)
        echo "error: extra merge arguments must not request auto-merge, a protection bypass, or branch deletion; pass --attended-override only for an explicit captain instruction" >&2
        return 1
        ;;
    esac
  done
}

reject_repo_overrides "$@" || exit 1
reject_head_overrides "$@" || exit 1
reject_protected_forge_args "$@" || exit 1

FM_PR_GITHUB_AUTO_REQUESTED=false
if [ "$PROVIDER" = github ] && caller_requested_auto_merge "$@"; then
  FM_PR_GITHUB_AUTO_REQUESTED=true
fi
FM_PR_GITLAB_ASYNC_REQUESTED=false
if [ "$PROVIDER" = gitlab ]; then
  for arg in "$@"; do
    case "$arg" in
      --auto-merge|--when-pipeline-succeeds) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
      --auto-merge=*|--when-pipeline-succeeds=*)
        case "${arg#*=}" in
          [tT]|[tT][rR][uU][eE]|1) FM_PR_GITLAB_ASYNC_REQUESTED=true ;;
          [fF]|[fF][aA][lL][sS][eE]|0) FM_PR_GITLAB_ASYNC_REQUESTED=false ;;
        esac
        ;;
    esac
  done
fi
FM_PR_AWAY_POSTURE=false

fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# Role partition: merging is MAIN-owned while attended; the Pi supervision
# branch reports the green PR and never merges (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). While the away-posture record exists
# main is parked and this one action relocates to the branch, which then meets
# exactly the same gates below as main would: green at its live head with
# the recorded review, synchronous, under the record lock. This precedes
# reading the task record, because the wrong actor is refused for its role
# whatever that record says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "PR merge (fm-pr-merge)" --away-relocated

# Firstmate's own repository has one landing owner. A PR can be that landing when
# its task copy shares Firstmate's history or its repository is any remote of this
# code root. Which remote a home publishes to by default does not decide this: a
# repair clone defaults to its upstream while its PRs land on its origin.
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
LANDING_REPO=$(fm_role_scope_norm "$PR_HOST/$PR_PATH")
firstmate_landing_possible() {  # <task-worktree>
  local remote url lineage=1
  if [ -n "$1" ]; then
    lineage=0
    fm_role_self_repo "$1" "$FM_ROOT" || lineage=$?
    [ "$lineage" -ne 0 ] || return 0
  fi
  while IFS= read -r remote; do
    url=$(git -C "$FM_ROOT" remote get-url "$remote" 2>/dev/null) || continue
    [ "$(fm_role_remote_identity "$url" "$FM_ROOT")" != "$LANDING_REPO" ] || return 0
  done < <(git -C "$FM_ROOT" remote 2>/dev/null)
  if [ "$lineage" -eq 2 ]; then
    "$SCRIPT_DIR/fm-guard-event.sh" merge-single-owner deny --rule single-owner --task "$ID" --source-ok false --elapsed-ms 0 2>/dev/null || true
    printf 'error: refusing merge: task copy %s lineage cannot be determined; fetch full history in that copy: git -C %q fetch --unshallow; then retry this merge\n' "$1" "$1" >&2
    exit 1
  fi
  return 1
}

# The landing home is an unseeded primary worktree whose local maintainer scope
# records the PR's publication target. Remotes never select that authority.
# Every merge gate below still applies; other homes hand the PR to Main.
# firstmate_landing_home answers quietly whether this caller is that home and
# leaves landing_home, landing_parent and landing_owner for the refusal below.
landing_home='' landing_parent=false landing_owner='(unreadable)'
firstmate_landing_home() {
  local landing_root=$FM_ROOT landing_line caller_home
  landing_home='' landing_parent=false landing_owner='(unreadable)'
  if [ -e "$FM_HOME/.fm-secondmate-parent" ] || [ -L "$FM_HOME/.fm-secondmate-parent" ]; then
    landing_parent=true
    landing_root=$(fm_firstmate_root_home "$FM_HOME") || landing_root=
    # A remote parent has no local lockable Main home. Its existing parent
    # channel carries the handoff; this machine must not become a second owner.
    if [ -n "$landing_root" ] \
      && { [ -e "$landing_root/.fm-secondmate-parent" ] || [ -L "$landing_root/.fm-secondmate-parent" ]; }; then
      landing_root=
    fi
  fi
  if [ -n "$landing_root" ]; then
    while IFS= read -r landing_line; do
      case "$landing_line" in
        'worktree '*) landing_home=${landing_line#worktree }; break ;;
      esac
    done < <(git -C "$landing_root" worktree list --porcelain 2>/dev/null)
  fi
  if [ -n "$landing_home" ]; then
    landing_home=$(CDPATH='' cd -- "$landing_home" 2>/dev/null && pwd -P) || landing_home=
  fi
  caller_home=$(CDPATH='' cd -- "$FM_HOME" 2>/dev/null && pwd -P) || caller_home=
  if [ -n "$landing_home" ]; then
    fm_role_resolve "$landing_home" "$landing_home/config"
    if [ "$FM_ROLE" = maintainer ] && [ "$FM_ROLE_SOURCE" = local ] \
      && [ "$FM_ROLE_SCOPE" = "$LANDING_REPO" ]; then
      [ "$caller_home" != "$landing_home" ] || return 0
      landing_owner=$(printf '%q' "$landing_home")
    else
      landing_owner="the home whose config/firstmate-role grants maintainer $LANDING_REPO"
    fi
  fi
  return 1
}
firstmate_landing_route() {
  firstmate_landing_home && return 0
  "$SCRIPT_DIR/fm-guard-event.sh" merge-single-owner deny --rule single-owner --task "$ID" --source-ok "$([ -n "$landing_home" ] && echo true || echo false)" --elapsed-ms 0 2>/dev/null || true
  printf 'error: refusing a firstmate landing outside its Main home, %s; ' "$landing_owner" >&2
  if [ -z "$landing_home" ] && [ "$landing_parent" = true ]; then
    printf 'hand the ready PR and review to Main through the existing secondmate parent channel; if that channel cannot resolve Main, repair .fm-secondmate-parent before retrying\n' >&2
  elif [ -z "$landing_home" ]; then
    printf 'restore the primary worktree registration, confirm it with git -C %q worktree list --porcelain, then re-run this merge\n' "$FM_ROOT" >&2
  else
    printf 'in that home, spawn a landing-record task, follow the Firstmate train landing order in .agents/skills/ship-landing/SKILL.md for review evidence and order, merge with bin/fm-pr-merge.sh <landing-task> %q, then tear the task down normally\n' "$URL" >&2
  fi
  printf 'one-task --upstream-consent authorizes a contribution (push and PR), not a landing; the repository\047s maintainer lands it\n' >&2
  exit 1
}

refuse_taskless_bound_pr() {
  local meta bound owner
  if [ -d "$STATE" ] && [ ! -r "$STATE" ]; then
    printf 'error: task record directory %s cannot be read, so whether it binds %s is unknown; refusing the taskless landing\n' "$STATE" "$URL" >&2
    exit 1
  fi
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    if ! bound=$(awk '/^pr=/ { value = substr($0, 4) } END { print value }' "$meta" 2>/dev/null); then
      printf 'error: task record %s cannot be read, so whether it binds %s is unknown; refusing the taskless landing\n' "$meta" "$URL" >&2
      exit 1
    fi
    [ "$(fm_role_scope_norm "$bound")" = "$(fm_role_scope_norm "$URL")" ] || continue
    owner=${meta##*/}
    owner=${owner%.meta}
    printf 'error: %s is bound to task %s; merge the PR through that task\n' "$URL" "$owner" >&2
    exit 1
  done
}

JOURNAL_PATH=
if [ "$PROVIDER" = github ]; then
  JOURNAL_PATH="$STATE/.stacked-restack-${PR_OWNER}-${PR_REPO}-${PR_NUMBER}.json"
fi
JOURNAL_META_RECOVERY=false
JOURNAL_PROJECT_REPO=

# Journal-first binding ahead of the taskless heuristic: when a stacked restack
# journal already exists for this PR, validate its ownership (task_id + pr_url)
# and bind TASKLESS directly from the journal so a taskless caller can never
# hijack a task journal (or vice versa), and recovery after --force teardown
# still resolves the persistent project clone for landing-home authorization.
enforce_taskless_cli_limits() {
  local arg
  if [ -n "${ALLOW_RED[0]+x}" ]; then
    echo "error: a taskless landing refuses --allow-red, because a waived check needs a landing-record task; nothing was handed to the forge" >&2
    exit 1
  fi
  if [ -n "${ALLOW_MISSING[0]+x}" ]; then
    echo "error: a taskless landing refuses --allow-missing, because a waived check needs a landing-record task; nothing was handed to the forge" >&2
    exit 1
  fi
  for arg in "$@"; do
    case "$arg" in
      --auto|--auto=*)
        echo "error: a taskless landing needs a direct merge, with no --auto argument, because nothing would record a queued outcome; nothing was handed to the forge" >&2
        exit 1
        ;;
    esac
  done
}

TASKLESS=false
if [ "$PROVIDER" = github ] && { [ -e "$JOURNAL_PATH" ] || [ -L "$JOURNAL_PATH" ]; }; then
  if [ -L "$JOURNAL_PATH" ] || [ ! -f "$JOURNAL_PATH" ] || [ ! -r "$JOURNAL_PATH" ]; then
    printf 'error: stacked restack journal at %s is unsafe or unreadable; refusing merge\n' "$JOURNAL_PATH" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "error: merging a GitHub pull request with an open restack journal requires jq on PATH" >&2
    exit 1
  fi
  if ! journal_bind_out=$(jq -er '
      if type == "object"
         and (.task_id | type) == "string" and .task_id != ""
         and (.pr_url | type) == "string" and .pr_url != ""
         and (.taskless | type) == "boolean"
         and ((.project_repo // "") | type) == "string"
      then
        (.task_id) + "\t" + (.pr_url) + "\t" + (if .taskless then "true" else "false" end) + "\t" + (.project_repo // "")
      else
        error("malformed journal")
      end' "$JOURNAL_PATH" 2>/dev/null); then
    printf 'error: stacked restack journal at %s is malformed; refusing merge\n' "$JOURNAL_PATH" >&2
    exit 1
  fi
  IFS=$'\t' read -r journal_task_id journal_pr_url journal_taskless journal_project_repo <<EOF
$journal_bind_out
EOF
  if [ "$journal_task_id" != "$ID" ] \
    || [ "$(fm_role_scope_norm "$journal_pr_url")" != "$(fm_role_scope_norm "$URL")" ]; then
    printf 'error: stacked restack journal %s is bound to task=%s pr=%s, not task=%s pr=%s; refusing merge\n' \
      "$JOURNAL_PATH" "$journal_task_id" "$journal_pr_url" "$ID" "$URL" >&2
    exit 1
  fi
  TASKLESS=$journal_taskless
  JOURNAL_PROJECT_REPO=$journal_project_repo
  if [ "$TASKLESS" = true ]; then
    enforce_taskless_cli_limits "$@"
  elif [ ! -f "$META" ] || [ -L "$META" ]; then
    JOURNAL_META_RECOVERY=true
  fi
# The taskless landing (header) is selected quietly, so every other caller
# without a task record keeps the refusal below word for word.
elif [ "$PROVIDER" = github ] && [ ! -e "$META" ] && [ ! -L "$META" ] \
  && firstmate_landing_possible '' && firstmate_landing_home; then
  refuse_taskless_bound_pr
  taskless_id=$(fm_role_scope_norm "pr-$PR_HOST-$PR_OWNER-$PR_REPO-$PR_NUMBER")
  if [ "$ID" != "$taskless_id" ]; then
    printf 'error: refusing a taskless landing under an id its PR does not name, so its captain hold cannot be sidestepped: for %s use %s, not %s\n' "$URL" "$taskless_id" "$ID" >&2
    exit 1
  fi
  enforce_taskless_cli_limits "$@"
  TASKLESS=true
elif [ ! -f "$META" ] || [ -L "$META" ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi
if [ "$TASKLESS" = false ] && [ "$JOURNAL_META_RECOVERY" = false ] && ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: PR merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=${FM_BACKLOG_META_SPAWN_GEN-}

MERGE_LANDING_LOCK=
MERGE_WORKTREE=
if [ "$TASKLESS" = false ]; then
  if [ "$JOURNAL_META_RECOVERY" = true ]; then
    MERGE_WORKTREE=$JOURNAL_PROJECT_REPO
  else
    MERGE_WORKTREE=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
  fi
fi
if firstmate_landing_possible "$MERGE_WORKTREE"; then
  firstmate_landing_route
  MERGE_LANDING_LOCK="$STATE/.firstmate-landing.lock"
  "$SCRIPT_DIR/fm-guard-event.sh" merge-single-owner allow --rule single-owner --task "$ID" \
    --cleared-by "$([ "$TASKLESS" = true ] && echo taskless || echo route-to-main)" 2>/dev/null || true
fi

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_VERIFY_LOG=
merge_control_cleanup() {
  [ -z "$MERGE_VERIFY_LOG" ] || rm -f "$MERGE_VERIFY_LOG"
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  fm_afk_contract_lock_release || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
  [ -z "$MERGE_LANDING_LOCK" ] || fm_lock_release "$MERGE_LANDING_LOCK" || true
}
trap merge_control_cleanup EXIT
# One Main-wide lock precedes the per-task lock and remains held through the
# forge outcome read and its durable notification, not just the merge request.
[ -z "$MERGE_LANDING_LOCK" ] || fm_lock_acquire_wait "$MERGE_LANDING_LOCK"
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
# A task record created for the id while a taskless merge waited makes the id a
# task's, so the taskless selection is stale.
merge_record_current=true
if [ "$TASKLESS" = true ]; then
  if [ -e "$META" ] || [ -L "$META" ]; then
    FM_BACKLOG_TRANSITION_ERROR="a task record now exists for this taskless landing's id"
    merge_record_current=false
  fi
elif [ "$JOURNAL_META_RECOVERY" = false ] && ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  merge_record_current=false
fi
if [ "$merge_record_current" = false ]; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$JOURNAL_META_RECOVERY" = false ] && [ "${FM_BACKLOG_META_SPAWN_GEN-}" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi

# Reading the merge request state needs both tools. Report them together and
# before anything is recorded, so a missing tool is a named prerequisite rather
# than a merge that is armed and then refused for an unexplained reason.
GITLAB_MISSING=
if [ "$PROVIDER" = gitlab ]; then
  command -v glab >/dev/null 2>&1 || GITLAB_MISSING="glab"
  if ! command -v jq >/dev/null 2>&1; then
    GITLAB_MISSING="${GITLAB_MISSING:+$GITLAB_MISSING and }jq"
  fi
  if [ -n "$GITLAB_MISSING" ]; then
    echo "error: merging a GitLab merge request requires $GITLAB_MISSING on PATH" >&2
    exit 1
  fi
fi
GITHUB_MISSING=
if [ "$PROVIDER" = github ]; then
  command -v gh >/dev/null 2>&1 || GITHUB_MISSING="gh"
  if ! command -v jq >/dev/null 2>&1; then
    GITHUB_MISSING="${GITHUB_MISSING:+$GITHUB_MISSING and }jq"
  fi
  if [ -n "$GITHUB_MISSING" ]; then
    echo "error: merging a GitHub pull request requires $GITHUB_MISSING on PATH" >&2
    exit 1
  fi
fi
# tea addresses a repo by slug only; the host comes from a named "tea login"
# rather than the URL, so the login registered for this exact host is
# resolved here too (bin/fm-pr-check.sh already refused arming without one,
# but a login can be removed or renamed after arming, so this is re-derived
# fresh rather than trusted from that earlier check).
FORGEJO_MISSING=
FORGEJO_LOGIN=
if [ "$PROVIDER" = forgejo ]; then
  command -v tea >/dev/null 2>&1 || FORGEJO_MISSING="tea"
  if ! command -v jq >/dev/null 2>&1; then
    FORGEJO_MISSING="${FORGEJO_MISSING:+$FORGEJO_MISSING and }jq"
  fi
  if [ -n "$FORGEJO_MISSING" ]; then
    echo "error: merging a Forgejo pull request requires $FORGEJO_MISSING on PATH" >&2
    exit 1
  fi
  FORGEJO_LOGIN=$(fm_pr_forgejo_login "$PR_HOST") || {
    echo "error: merging a Forgejo pull request at $PR_HOST requires exactly one 'tea login' registered for that host (see 'tea login list')" >&2
    exit 1
  }
fi

# The recorded head is read before bin/fm-pr-check.sh rewrites the metadata,
# because that script re-records pr= and drops a pr_head= it cannot resolve.
RECORDED_HEAD=
if [ "$PROVIDER" = gitlab ] || [ "$PROVIDER" = forgejo ]; then
  RECORDED_HEAD=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
fi

FM_PR_REVIEW_FACTS=()
require_attended_override_context() {
  local mode=''
  [ "$ATTENDED_OVERRIDE" = true ] || [ "$ALLOW_CAPTAIN_WORD" = true ] || return 0
  if [ "$FM_PR_AWAY_POSTURE" = true ] || fm_afk_contract_away_present "$STATE" \
    || [ -n "${FM_WAKE_ACK_AWAY_DAEMON:-}" ]; then
    echo "error: attended override refused while away posture or away daemon is active" >&2
    return 2
  fi
  mode=$(fm_afk_contract_mode "$STATE" 2>/dev/null || true)
  if [ "$mode" = quiet ]; then
    echo "error: attended override refused while quiet mode is active" >&2
    return 2
  fi
  if [ -n "${FM_AUTONOMOUS_LOOP:-}" ] || [ -n "${FM_PR_AUTO_REVIEW_ACTIVE:-}" ] || [ -n "${FM_YOLO_LOOP:-}" ]; then
    echo "error: attended override refused in an autonomous or yolo loop" >&2
    return 2
  fi
  if [ -n "${FM_TASK_ID:-}" ]; then
    echo "error: attended override refused from worker context (FM_TASK_ID=$FM_TASK_ID)" >&2
    return 2
  fi
  if [ -n "${FM_SUPERVISION_ACTOR:-}" ] && [ "$FM_SUPERVISION_ACTOR" != main ]; then
    echo "error: attended override refused from non-main actor ($FM_SUPERVISION_ACTOR)" >&2
    return 2
  fi
  case "${FM_WRITE_CONFINEMENT:-}:${FM_SANDBOX_MODE:-}" in
    seatbelt*|*:seatbelt*)
      echo "error: attended override refused inside confined seatbelt sandbox" >&2
      return 2
      ;;
  esac
  if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" python3 "$SCRIPT_DIR/fm-review-record.py" \
      check-slack-provenance --pr "$URL" --head "$FM_PR_MERGE_HEAD" </dev/null >/dev/null 2>&1; then
    return 0
  fi
  if [ -t 0 ]; then
    return 0
  fi
  echo "error: attended override requires verified Slack channel provenance or an interactive host TTY" >&2
  return 2
}

require_recorded_review() {
  local verification line status=0 subject=(--task "$ID") rev_flags=()
  [ "$TASKLESS" = false ] || subject+=(--taskless)
  require_attended_override_context || return "$?"
  if [ "$ATTENDED_OVERRIDE" = false ] && [ "$ALLOW_CAPTAIN_WORD" = false ]; then
    rev_flags=(--review-only --standing-merge)
  fi
  FM_PR_REVIEW_FACTS=()
  verification=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    python3 "$SCRIPT_DIR/fm-review-record.py" verify --pr "$URL" --head "$FM_PR_MERGE_HEAD" \
      "${subject[@]}" --base "$FM_PR_MERGE_BASE" ${rev_flags[@]+"${rev_flags[@]}"} </dev/null) || status=$?
  printf '%s\n' "$verification" >&2
  [ "$status" -eq 0 ] || return "$status"
  while IFS= read -r line; do
    case "$line" in
      'review: pipeline author family not recorded'|'review: reviewed by an authoring family ('*')')
        FM_PR_REVIEW_FACTS+=("${line#review: }") ;;
    esac
  done <<VERIFICATION
$verification
VERIFICATION
}

require_v3_evidence_receipt() {
  local meta_contract="" meta_v3_required="" brief_contract="" pinned_path="" pinned_sha="" default_contract contract_path=""
  local brief_file cc_out="" cc_status=0 receipt_file sig_file receipt_repo="" verify_out verify_status=0
  local locked_tests_sha="" pubkey_file
  local cc_args=() verify_args=()
  default_contract="$FM_HOME/data/$ID/contract.md"
  if [ "$TASKLESS" = false ] && [ -f "$META" ]; then
    meta_contract=$(grep '^contract=' "$META" | tail -1 | cut -d= -f2- || true)
    meta_v3_required=$(grep '^v3_evidence_receipt=' "$META" | tail -1 | cut -d= -f2- || true)
  fi
  if [ -z "$meta_contract" ] && [ "$TASKLESS" = false ]; then
    for brief_file in "$FM_HOME/data/$ID/brief.md" "$FM_HOME/data/$ID/launch-brief.md"; do
      [ -f "$brief_file" ] || continue
      brief_contract=$(awk '
        /^[[:space:]]*```|^[[:space:]]*~~~/ { in_fence = !in_fence; next }
        in_fence { next }
        /^## Definition Of Done \(task\)[[:space:]]*$/ { in_dod = 1; next }
        /^## / { in_dod = 0; next }
        in_dod && /^contract=/ { val = substr($0, 10) }
        END { print val }
      ' "$brief_file")
      [ -z "$brief_contract" ] || break
    done
  fi
  if [ -n "$meta_contract" ]; then
    case "$meta_contract" in
      *@*)
        pinned_path="${meta_contract%@*}"
        pinned_sha="${meta_contract##*@}"
        ;;
      *)
        pinned_path="$meta_contract"
        pinned_sha=""
        ;;
    esac
    contract_path="$pinned_path"
    cc_args=(check-contract --contract "$contract_path")
    [ -z "$pinned_sha" ] || cc_args+=(--expected-sha256 "$pinned_sha")
  elif [ -n "$brief_contract" ]; then
    contract_path="$brief_contract"
    cc_args=(check-contract --contract "$contract_path")
  else
    contract_path="$default_contract"
    cc_args=(check-contract --contract "$contract_path")
  fi
  if [ "$meta_v3_required" = "required" ]; then
    cc_args+=(--require-v3 --require-exists)
  fi
  cc_out=$(python3 "$SCRIPT_DIR/fm-evidence-receipt.py" ${cc_args[@]+"${cc_args[@]}"}) || cc_status=$?
  if [ "$cc_status" -eq 3 ]; then
    return 0
  fi
  if [ "$cc_status" -ne 0 ]; then
    return 1
  fi
  receipt_file="$FM_HOME/data/$ID/evidence-receipt.json"
  sig_file="$FM_HOME/data/$ID/evidence-receipt.sig"
  if [ "$TASKLESS" = false ] && [ -n "${MERGE_WORKTREE:-}" ]; then
    if [ -d "$MERGE_WORKTREE" ]; then
      if ! git -C "$MERGE_WORKTREE" --no-replace-objects rev-parse --verify "${FM_PR_MERGE_HEAD}^{tree}" >/dev/null 2>&1; then
        git -C "$MERGE_WORKTREE" fetch -q --no-tags origin "$FM_PR_MERGE_HEAD" >/dev/null 2>&1 || true
      fi
      if git -C "$MERGE_WORKTREE" --no-replace-objects rev-parse --verify "${FM_PR_MERGE_HEAD}^{tree}" >/dev/null 2>&1; then
        receipt_repo="$MERGE_WORKTREE"
      fi
    fi
  else
    if [ -n "$FM_HOME" ] && [ -d "$FM_HOME" ] && git -C "$FM_HOME" --no-replace-objects rev-parse --verify "${FM_PR_MERGE_HEAD}^{tree}" >/dev/null 2>&1; then
      receipt_repo="$FM_HOME"
    fi
  fi
  if [ -z "$receipt_repo" ]; then
    printf 'error: v3-evidence-receipt is required, but the task repository does not hold exact head %s\n' "$FM_PR_MERGE_HEAD" >&2
    return 1
  fi
  locked_tests_sha="$cc_out"
  if [ -z "$locked_tests_sha" ]; then
    printf 'error: v3-evidence-receipt is required, but contract pins no authoritative v3-locked-tests-sha\n' >&2
    return 1
  fi
  verify_args=(
    verify
    --pr "$URL"
    --head "$FM_PR_MERGE_HEAD"
    --task "$ID"
    --repo "$receipt_repo"
    --receipt "$receipt_file"
    --sig "$sig_file"
    --locked-tests-sha "$locked_tests_sha"
    --locked-tests-path tests
  )
  if [ -f "$FM_HOME/config/v3-principal-pubkey.pem" ] && [ ! -L "$FM_HOME/config/v3-principal-pubkey.pem" ]; then
    verify_args+=(--principal-pubkey "$FM_HOME/config/v3-principal-pubkey.pem")
  fi
  if [ -d "$FM_HOME/config/v3-principal-pubkeys" ]; then
    for pubkey_file in "$FM_HOME/config/v3-principal-pubkeys"/*.pem; do
      [ -f "$pubkey_file" ] && [ ! -L "$pubkey_file" ] || continue
      verify_args+=(--principal-pubkey "$pubkey_file")
    done
  fi
  verify_out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    python3 "$SCRIPT_DIR/fm-evidence-receipt.py" ${verify_args[@]+"${verify_args[@]}"} 2>&1) || verify_status=$?
  printf '%s\n' "$verify_out" >&2
  [ "$verify_status" -eq 0 ] || return "$verify_status"
  return 0
}

repair_lane_path_is_gate_owner() {
  case "$1" in
    docs/guards/*|docs/defaults/*|.github/workflows/*|.no-mistakes.yaml|AGENTS.md|\
    bin/fm-*guard*|bin/fm-*lint*|bin/fm-*prepush*|\
    bin/fm-*defaults*|bin/fm-*test-run*|bin/fm-*pr-merge*|bin/fm-*pr-auto-review*|\
    bin/fm-*landing-loop*|bin/fm-*duration*|bin/fm-*cpu-pass*|bin/fm-*tested-tree*|\
    bin/fm-*dod*|bin/fm-*premise-redesign*|bin/fm-review-record.py)
      return 0
      ;;
  esac
  return 1
}

require_enforcement_plane_scope() {
  local repo_dir='' project='' data_dir=''
  local -a args=()
  if [ "$TASKLESS" = false ] && [ -n "${MERGE_WORKTREE:-}" ] && git -C "$MERGE_WORKTREE" rev-parse --git-dir >/dev/null 2>&1; then
    repo_dir=$MERGE_WORKTREE
  elif [ "$TASKLESS" = false ] && [ -f "$META" ]; then
    project=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
    if [ -n "$project" ] && git -C "$project" rev-parse --git-dir >/dev/null 2>&1; then
      repo_dir=$project
    fi
  fi
  if [ -z "$repo_dir" ] && git -C "$FM_HOME" rev-parse --git-dir >/dev/null 2>&1; then
    repo_dir=$FM_HOME
  elif [ -z "$repo_dir" ] && git -C "$FM_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    repo_dir=$FM_ROOT
  fi
  if [ -z "$repo_dir" ]; then
    printf 'error: enforcement-plane refused (GIT_REPO_UNAVAILABLE): no local git checkout found to inspect PR diff %s..%s\n' \
      "${FM_PR_MERGE_BASE:-unknown}" "${FM_PR_MERGE_HEAD:-unknown}" >&2
    return 1
  fi
  data_dir=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  args=(
    check-diff
    --repo "$repo_dir"
    --base "$FM_PR_MERGE_BASE"
    --head "$FM_PR_MERGE_HEAD"
    --task-id "$ID"
    --data-dir "$data_dir"
  )
  if [ "$TASKLESS" = true ]; then
    args+=(--taskless)
  else
    args+=(--meta "$META")
  fi
  python3 "$SCRIPT_DIR/fm-enforcement-plane.py" "${args[@]+"${args[@]}"}"
}

repair_lane_verify_caller_and_diff() {
  local check_root=$1
  python3 - "${PPID:-0}" "$STATE" "$ID" "$TASKLESS" "${META:-}" "$check_root" "$FM_PR_MERGE_BASE" "$FM_PR_MERGE_HEAD" <<'PY'
from __future__ import annotations

import fcntl
import fnmatch
import os
import re
import stat
import subprocess
import sys

ppid_raw, state_dir, task_id, taskless, meta_path, repo_root, base_sha, head_sha = sys.argv[1:9]


def deny(msg: str) -> int:
    print(msg)
    return 1


def detect_auto_review_caller() -> bool:
    cur = int(ppid_raw) if ppid_raw.isdigit() else 0
    seen = set()
    for _ in range(4):
        if cur <= 1 or cur in seen:
            break
        seen.add(cur)
        try:
            proc = subprocess.run(
                ["ps", "-o", "ppid=,args=", "-p", str(cur)],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
        except OSError:
            break
        if proc.returncode != 0:
            break
        line = proc.stdout.strip()
        if not line:
            break
        parts = line.split(None, 1)
        cmd_line = parts[1] if len(parts) > 1 else parts[0]
        if "fm-pr-auto-review.py" in cmd_line:
            return True
        cur = int(parts[0]) if parts[0].isdigit() else 0

    if state_dir and task_id:
        lock_path = os.path.join(state_dir, ".pr-auto-review", f"{task_id}.lock")
        if os.path.lexists(lock_path):
            nofollow = getattr(os, "O_NOFOLLOW", 0)
            fd = -1
            try:
                fd = os.open(lock_path, os.O_RDONLY | nofollow)
                if stat.S_ISREG(os.fstat(fd).st_mode):
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        fcntl.flock(fd, fcntl.LOCK_UN)
                    except BlockingIOError:
                        return True
            except OSError:
                return True
            finally:
                if fd >= 0:
                    os.close(fd)
    return False


def meta_authorizes_repair_lane() -> bool:
    if taskless == "true" or not meta_path or not os.path.lexists(meta_path):
        return False
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    fd = -1
    try:
        fd = os.open(meta_path, os.O_RDONLY | nofollow)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return False
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        text = b"".join(chunks).decode("utf-8", errors="strict")
    except (OSError, UnicodeDecodeError):
        return False
    finally:
        if fd >= 0:
            os.close(fd)
    mode = ""
    repair_flag = ""
    for line in text.replace("\r\n", "\n").splitlines():
        if line.startswith("mode="):
            mode = line.split("=", 1)[1].strip()
        elif line.startswith("repair_lane="):
            repair_flag = line.split("=", 1)[1].strip()
    return mode == "repair-lane" or repair_flag.lower() in ("1", "true", "yes")


if detect_auto_review_caller() and not meta_authorizes_repair_lane():
    sys.exit(deny("automated bin/fm-pr-auto-review.py invocation requires explicit task metadata mode=repair-lane"))


def clean_git_env() -> dict[str, str]:
    strip_exact = {
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_GRAFT_FILE",
    }
    env = {
        k: v
        for k, v in os.environ.items()
        if k not in strip_exact
        and not k.startswith("GIT_CONFIG_KEY_")
        and not k.startswith("GIT_CONFIG_VALUE_")
    }
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def run_git(*args: str, decode: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", repo_root, "-c", "diff.renames=false", "-c", "core.quotepath=false", *args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=decode,
        check=False,
        env=clean_git_env(),
    )


GATE_OWNER_BIN_PATTERNS = (
    "bin/fm-*guard*",
    "bin/fm-*lint*",
    "bin/fm-*prepush*",
    "bin/fm-*defaults*",
    "bin/fm-*test-run*",
    "bin/fm-*pr-merge*",
    "bin/fm-*pr-auto-review*",
    "bin/fm-*landing-loop*",
    "bin/fm-*duration*",
    "bin/fm-*cpu-pass*",
    "bin/fm-*tested-tree*",
    "bin/fm-*dod*",
    "bin/fm-*premise-redesign*",
)
GATE_OWNER_EXACT = {".no-mistakes.yaml", "AGENTS.md", "bin/fm-review-record.py"}
GATE_OWNER_PREFIXES = ("docs/guards/", "docs/defaults/", ".github/workflows/")

EXPLICIT_DELETE_BIN_PATTERNS = (
    "bin/fm-*guard*",
    "bin/fm-*lint*",
    "bin/fm-*defaults*",
    "bin/fm-*correct*",
    "bin/fm-*sweep*",
    "bin/fm-*prepush*",
    "bin/fm-*pr-check*",
)
EXPLICIT_DELETE_EXACT = {
    "bin/fm-enforcement-plane.py",
    "bin/fm-pr-merge.sh",
    "bin/fm-pr-auto-review.py",
    "bin/fm-review-record.py",
    ".github/workflows/ci.yml",
    ".github/workflows/pr-gate.yml",
}


def is_gate_owner(rel: str) -> bool:
    if rel in GATE_OWNER_EXACT or rel.startswith(GATE_OWNER_PREFIXES):
        return True
    if rel.startswith("bin/") and "/" not in rel[4:]:
        return any(fnmatch.fnmatchcase(rel, pat) for pat in GATE_OWNER_BIN_PATTERNS)
    return False


def is_explicit_gate_delete_target(rel: str) -> bool:
    if rel in EXPLICIT_DELETE_EXACT:
        return True
    if rel.startswith("bin/") and "/" not in rel[4:]:
        return any(fnmatch.fnmatchcase(rel, pat) for pat in EXPLICIT_DELETE_BIN_PATTERNS)
    return False


def is_doc_only_gate_owner(rel: str) -> bool:
    if rel == "AGENTS.md":
        return True
    return rel.startswith(("docs/guards/", "docs/defaults/")) and rel.lower().endswith(".md")


name_proc = run_git("diff", "--name-only", "--no-renames", "-z", base_sha, head_sha, decode=False)
if name_proc.returncode != 0:
    sys.exit(deny("git diff failed while inspecting PR changes for repair-lane"))
changed_files = [chunk.decode("utf-8", errors="strict") for chunk in (name_proc.stdout or b"").split(b"\x00") if chunk]
if not changed_files:
    sys.exit(deny("PR diff is empty; repair-lane requires an actual gate removal diff"))

owner_hits = [f for f in changed_files if is_gate_owner(f)]
if not owner_hits:
    sys.exit(deny("PR touches no gate/guard/lint/workflow/defaults owner; use the normal review-gated bin/fm-pr-merge.sh path"))

non_owners = [f for f in changed_files if not is_gate_owner(f)]
if non_owners:
    sys.exit(deny(f"PR touches non-gate file(s) {', '.join(non_owners[:5])}; mixed diffs require the normal review-gated bin/fm-pr-merge.sh path"))

non_doc_owners = [f for f in changed_files if not is_doc_only_gate_owner(f)]
if not non_doc_owners:
    sys.exit(deny("PR edits only documentation under gate-owner scope and removes no executable gate"))

patch_proc = run_git("diff", "-U0", "--no-renames", "--no-color", base_sha, head_sha)
if patch_proc.returncode != 0:
    sys.exit(deny("git diff patch inspection failed for repair-lane"))

files_diff: dict[str, dict[str, object]] = {}
cur_rel: str | None = None
cur_hunk: tuple[list[str], list[str]] | None = None


def flush_hunk() -> None:
    global cur_hunk
    if cur_rel is not None and cur_hunk is not None:
        files_diff[cur_rel]["hunks"].append(cur_hunk)  # type: ignore[index]
    cur_hunk = None


for raw_line in patch_proc.stdout.splitlines():
    if raw_line.startswith("diff --git "):
        flush_hunk()
        m_hdr = re.match(r"^diff --git a/(.+?) b/(.+)$", raw_line)
        cur_rel = m_hdr.group(2) if m_hdr else None
        if cur_rel is not None:
            files_diff.setdefault(cur_rel, {"deleted": False, "new": False, "hunks": []})
    elif cur_rel is not None and raw_line.startswith("deleted file mode "):
        files_diff[cur_rel]["deleted"] = True
    elif cur_rel is not None and raw_line.startswith("new file mode "):
        files_diff[cur_rel]["new"] = True
    elif cur_rel is not None and raw_line.startswith("--- "):
        if raw_line != "--- /dev/null" and raw_line.startswith("--- a/"):
            old_rel = raw_line[6:]
            if files_diff[cur_rel]["deleted"]:
                cur_rel = old_rel
    elif cur_rel is not None and raw_line.startswith("+++ "):
        if raw_line != "+++ /dev/null" and raw_line.startswith("+++ b/"):
            new_rel = raw_line[6:]
            if new_rel not in files_diff:
                files_diff[new_rel] = files_diff.pop(cur_rel)
            cur_rel = new_rel
    elif cur_rel is not None and raw_line.startswith("@@ "):
        flush_hunk()
        cur_hunk = ([], [])
    elif cur_rel is not None and cur_hunk is not None:
        if raw_line.startswith("-") and not raw_line.startswith("---"):
            cur_hunk[0].append(raw_line[1:])
        elif raw_line.startswith("+") and not raw_line.startswith("+++"):
            cur_hunk[1].append(raw_line[1:])

flush_hunk()

LITERAL_SENTINEL_RE = re.compile(r"^(?:return\s+0|exit\s+0|true|pass|:|if:\s*false)\s*(?:#.*)?$")
NONZERO_EXIT_RE = re.compile(
    r"\b(?:exit|return)\s+(?:[1-9]\d*|__FM_VAR__|\$)|sys\.exit\(\s*(?!0\s*\))[^)]+\)"
)
GATE_KEYWORD_RE = re.compile(r"\b(?:raise|assert|die|fail|deny|block|enforce|require_[A-Za-z0-9_]+|refu" + r"s(?:e|ed|es))\b")
GATE_CALL_RE = re.compile(
    r"(?<![A-Za-z0-9_])(?:bin/fm-[A-Za-z0-9_-]*(?:guard|lint|gate|verify)[A-Za-z0-9_.-]*|"
    r"[a-z0-9_]*(?:guard|lint|gate|verify|audit)[a-z0-9_]*(?:\s*\(|\s+[^=]|\s*$)|"
    r"check_[a-z0-9_]+(?:\s*\(|\s+[^=]|\s*$))"
)
EXPLICIT_GATE_SCRIPT_RE = re.compile(
    r"(?:(?:bin|\$SCRIPT_DIR|scripts/ci|tools)/"
    r"(?:fm-(?:fast-guards|pr-guards|guard-[A-Za-z0-9_-]+|test-size-guard|status-cap-guard|stow-guard|"
    r"mem-guard|proc-guard|turnend-guard(?:-[A-Za-z0-9_-]+)?|jev-guard(?:-hook)?|"
    r"defaults-lint|correct-lint|sweep-config-lint|lint(?:-workflows)?|"
    r"doc-audience-check|prepush-check|pr-check|startup-growth-check|premise-redesign-check|"
    r"arm-pretool-check|procevent-posttool-check|"
    r"enforcement-plane|pr-merge|pr-auto-review|review-record|review-runner|"
    r"test-fixed-waits|git-secrets|main-checkout-hook|write-confinement)|"
    r"[A-Za-z0-9_.-]*(?:guard|guards|lint|gate|verify)[A-Za-z0-9_.-]*)\.(?:sh|py)\b|"
    r"(?:bin|\$SCRIPT_DIR)/fm-duration\.py\s+[^\n]*\bcheck-literals\b|"
    r"ci/pr-gate\.py\b|"
    r"(?:^|\s)(?:bash|sh|zsh)\s+[^\n]*(?:tests/|\./tests/)[A-Za-z0-9_./-]*\.test\.sh\b|"
    r"(?:^|\s)python(?:\d+(?:\.\d+)*)?\s+-m\s+(?:unittest|pytest)\b)"
)
TEST_RUNNER_RE = re.compile(r"(?:^|[/\s\"'])fm-test-run\.sh\b")
TEST_RUNNER_INFO_RE = re.compile(
    r"(?:^|\s)(?:--list(?:-(?:scheduled|families|concurrent-safe-families|lanes))?|"
    r"--concurrent-safe-family-jobs-max|--aggregate-json|--help|-h|--version)(?:\s|=|$)"
)
TEST_RUNNER_EXEC_RE = re.compile(
    r"(?:--check-coverage|--all|--family|--changed|--lane|--proven-isolated)\b|"
    r"(?:tests/|\./tests/)?[A-Za-z0-9_./-]+\.test\.sh\b"
)
NONTERM_LOG_RE = re.compile(
    r"^(?:(?:then|else|elif|do|!)\s+)*"
    r"(?:"
    r"(?:echo|printf|log(?:_(?:info|warn(?:ing)?|debug|err(?:or)?|msg|note|trace))?|warn(?:ing)?|info|debug|trace|err|error|note|msg)(?:\s|\(|$)|"
    r"(?:print|logger\.[A-Za-z0-9_]+|logging\.[A-Za-z0-9_]+|sys\.(?:stderr|stdout)\.write|console\.[A-Za-z0-9_]+)\s*\("
    r")"
)
WORKFLOW_GATE_CMD_RE = re.compile(
    r"bin/fm-(?:fast-guards|pr-guards|guard-lint|guard-refcheck|guard-readiness|"
    r"defaults-lint|correct-lint|sweep-config-lint|lint-workflows|lint|"
    r"doc-audience-check|test-run|test-fixed-waits|enforcement-plane|"
    r"pr-merge|pr-auto-review|pr-check|review-record|test-size-guard)\b|"
    r"ci/pr-gate\.py\b|skills/define-done-and-grading/scripts/check_contract\.py\b|"
    r"\b(?:actionlint|shellcheck)\b|\bexit\s+(?:[1-9]\d*|__FM_VAR__|\$)"
)
WORKFLOW_GATE_NEEDS_RE = re.compile(r"^\s*(?:needs|if)\s*:.*\b(?:plan-policy|full-matrix|ci-gate|lint|fast-guards)\b")
REGISTRY_REMOVAL_RE = re.compile(
    r'"(?:id|rules|sites|guards|defaults|max_|value)"\s*:|'
    r'\b(?:protected_paths|max_rounds|rerun_transient|ci_timeout|max_changed_lines|timeout|block|deny|refu' + r'se)\b'
)


def is_non_comment_line(rel: str, line: str) -> bool:
    s = line.strip()
    if not s:
        return False
    if rel.endswith(".json"):
        return True
    return not s.startswith("#")


def strip_unquoted_comment(line: str) -> str:
    in_sq = False
    in_dq = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if ch == "\\" and in_dq and i + 1 < n:
            i += 2
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
        elif ch == '"' and not in_sq:
            in_dq = not in_dq
        elif ch == "#" and not in_sq and not in_dq and (i == 0 or line[i - 1].isspace()):
            return line[:i]
        i += 1
    return line


def split_outside_quotes(line: str) -> list[str]:
    segs: list[str] = []
    buf: list[str] = []
    in_sq = False
    in_dq = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if ch == "\\" and in_dq and i + 1 < n:
            buf.append(line[i : i + 2])
            i += 2
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            buf.append(ch)
            i += 1
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            buf.append(ch)
            i += 1
            continue
        if not in_sq and not in_dq:
            if line[i : i + 2] in ("&&", "||"):
                segs.append("".join(buf))
                buf = []
                i += 2
                continue
            if ch == ";":
                segs.append("".join(buf))
                buf = []
                i += 1
                continue
        buf.append(ch)
        i += 1
    segs.append("".join(buf))
    return segs


def mask_quoted_strings(seg: str) -> str:
    out: list[str] = []
    i = 0
    n = len(seg)
    while i < n:
        ch = seg[i]
        if ch == "'":
            j = i + 1
            while j < n and seg[j] != "'":
                j += 1
            out.append('""')
            i = j + 1 if j < n else n
            continue
        if ch == '"':
            j = i + 1
            while j < n:
                if seg[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if seg[j] == '"':
                    break
                j += 1
            inner = seg[i + 1 : j]
            if re.fullmatch(r"\$\{?[A-Za-z0-9_@*#?-]+\}?", inner):
                out.append("__FM_VAR__")
            else:
                out.append('""')
            i = j + 1 if j < n else n
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def strip_echo_printf(line: str) -> str:
    # Neutralize quoted arguments passed to non-terminating logging commands without hiding real gate commands inside run: "...".
    def scrub_stmt(seg: str) -> str:
        s = seg.lstrip()
        prefix = ""
        if s.startswith("run:"):
            prefix = "run: "
            s = s[4:].lstrip()
        if NONTERM_LOG_RE.match(s):
            return prefix + mask_quoted_strings(s)
        return seg

    return ";".join(scrub_stmt(part) for part in split_outside_quotes(line))


def hunk_removed_removes_gate(rel: str, removed: list[str]) -> bool:
    code_lines = [l for l in removed if is_non_comment_line(rel, l)]
    if not code_lines:
        return False
    low = rel.lower()
    if low in ("docs/guards/registry.json", "docs/defaults/registry.json", ".no-mistakes.yaml"):
        return any(REGISTRY_REMOVAL_RE.search(l) for l in code_lines)
    if low.startswith(".github/workflows/") and low.endswith((".yml", ".yaml")):
        for line in code_lines:
            cleaned = strip_echo_printf(line)
            if WORKFLOW_GATE_CMD_RE.search(cleaned) or WORKFLOW_GATE_NEEDS_RE.search(cleaned):
                return True
        return False
    if is_doc_only_gate_owner(rel) or low.endswith(".md"):
        return False
    for line in code_lines:
        no_comment = strip_unquoted_comment(line)
        for seg in split_outside_quotes(no_comment):
            stripped = seg.strip()
            if not stripped or NONTERM_LOG_RE.match(stripped):
                continue
            masked = mask_quoted_strings(stripped)
            if NONZERO_EXIT_RE.search(masked) or GATE_KEYWORD_RE.search(masked):
                return True
            if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", stripped):
                if TEST_RUNNER_RE.search(stripped):
                    if not TEST_RUNNER_INFO_RE.search(stripped) and TEST_RUNNER_EXEC_RE.search(stripped):
                        return True
                elif (
                    not re.search(r"(?:^|\s)(?:--help|-h|--version)(?:\s|=|$)", stripped)
                    and (GATE_CALL_RE.search(masked) or EXPLICIT_GATE_SCRIPT_RE.search(stripped))
                ):
                    return True
    return False


def is_isolated_c10_stub_removal(rel: str) -> bool:
    if not (rel.startswith("bin/") or rel.endswith((".sh", ".bash", ".py"))):
        return False
    base_blob = run_git("show", f"{base_sha}:{rel}")
    head_blob = run_git("show", f"{head_sha}:{rel}")
    if base_blob.returncode != 0 or head_blob.returncode != 0:
        return False
    base_exec = [l.strip() for l in base_blob.stdout.splitlines() if is_non_comment_line(rel, l)]
    head_exec = [l.strip() for l in head_blob.stdout.splitlines() if is_non_comment_line(rel, l)]
    return base_exec == ["exit 0"] and head_exec == []


# Global zero-unrelated-additions invariant across ALL added and modified non-retirement files.
for f in changed_files:
    if f == "docs/guards/retired.json":
        continue
    info = files_diff.get(f)
    if info is None:
        sys.exit(deny(f"failed to parse unified diff hunks for {f}"))
    for removed, added in info["hunks"]:  # type: ignore[misc]
        added_exec = [l for l in added if is_non_comment_line(f, l)]
        if not added_exec:
            continue
        for aline in added_exec:
            if not LITERAL_SENTINEL_RE.fullmatch(aline.strip()):
                sys.exit(deny(f"PR adds non-sentinel executable line in {f}; repair-lane permits only gate removal"))
        if not hunk_removed_removes_gate(f, removed):
            sys.exit(deny(f"PR adds sentinel line in {f} without removing a gate in the same hunk"))

# At least one non-doc gate-owner file must genuinely delete/remove/disable a gate.
found_gate_removal = False
for f in non_doc_owners:
    info = files_diff.get(f)
    if info is None:
        continue
    if info["deleted"] and is_explicit_gate_delete_target(f):
        found_gate_removal = True
        break
    if any(hunk_removed_removes_gate(f, rem) for rem, _ in info["hunks"]):  # type: ignore[misc]
        found_gate_removal = True
        break
    if is_isolated_c10_stub_removal(f):
        found_gate_removal = True
        break

if not found_gate_removal:
    sys.exit(deny("PR removes no check, gate, guard, lint, workflow job, or policy ceiling"))
PY
}

verify_repair_lane_ready() {
  local check_root='' cand head_sha repair_reason='' fast_runner='' meta_wt=''
  if [ "$FM_PR_AWAY_POSTURE" = true ]; then
    echo "error: refusing --repair-lane for $URL while the away-posture record exists; repair-lane merges are attended-only" >&2
    return 1
  fi
  if [ "$TASKLESS" = false ] && [ -r "${META:-}" ]; then
    meta_wt=$(grep '^worktree=' "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  fi
  for cand in "${FM_REPAIR_LANE_FAST_GUARDS_ROOT:-}" "$meta_wt" "$FM_ROOT"; do
    [ -n "$cand" ] && [ -d "$cand" ] || continue
    head_sha=$(git -C "$cand" rev-parse HEAD 2>/dev/null || true)
    if [ "$head_sha" = "$FM_PR_MERGE_HEAD" ]; then
      check_root=$cand
      break
    fi
  done
  if [ -z "$check_root" ]; then
    echo "error: refusing --repair-lane for $URL: no local checkout is at exact head $FM_PR_MERGE_HEAD to run fast local guards; check out $FM_PR_MERGE_HEAD (or set FM_REPAIR_LANE_FAST_GUARDS_ROOT) and retry" >&2
    return 1
  fi
  if ! repair_reason=$(repair_lane_verify_caller_and_diff "$check_root" 2>&1); then
    echo "error: refusing --repair-lane for $URL: ${repair_reason:-PR touches no gate/guard/lint/workflow/defaults owner; use the normal review-gated bin/fm-pr-merge.sh path}" >&2
    return 1
  fi
  fast_runner="$check_root/bin/fm-fast-guards.sh"
  [ -x "$fast_runner" ] || fast_runner="$SCRIPT_DIR/fm-fast-guards.sh"
  if [ ! -x "$fast_runner" ]; then
    echo "error: refusing --repair-lane for $URL: fast-guards entrypoint bin/fm-fast-guards.sh is missing or not executable" >&2
    return 1
  fi
  if ! bash "$fast_runner" --root "$check_root" --base "$FM_PR_MERGE_BASE" --ci >&2; then
    echo "error: refusing --repair-lane for $URL: fast local guards failed at exact head $FM_PR_MERGE_HEAD; fix the violations and retry" >&2
    return 1
  fi
  printf 'repair-lane: fast local guards passed at %s; skipping review loop\n' "$FM_PR_MERGE_HEAD" >&2
}

# Pre-merge conditions for a GitLab merge request, read from one live view of
# the merge request. Sets FM_PR_MERGE_HEAD to the verified head on success and
# returns non-zero after reporting every condition that failed.
FM_PR_MERGE_HEAD=
FM_PR_MERGE_BASE=
FM_PR_GITLAB_ASYNC_CONFIGURED=false
gitlab_verify_mergeable() {
  local json fields line
  local total=0 named=0 refusals=''
  local state='' detail='' conflicts='' discussions=''
  local live_head='' pipeline_sha='' pipeline_status='' async_configured=''

  # GITLAB_HOST is set to the same host the project URL already carries, so the
  # instance is taken from the parsed URL by both signals and never from the
  # operator's configured default.
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" -R "$PROJECT_URL" -F json 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  # One named field per line. The names keep a trailing empty value readable
  # after command substitution strips blank lines, and an absent or null field
  # becomes an empty string or the literal "null", neither of which satisfies any
  # check below, so an unreadable field refuses the merge instead of passing it.
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "detail=" + ((.detailed_merge_status // "") | tostring),
        "conflicts=" + (.has_conflicts | tostring),
        "discussions=" + (.blocking_discussions_resolved | tostring),
        "head=" + ((.sha // "") | tostring),
        "pipeline_sha=" + ((.head_pipeline.sha // "") | tostring),
        "pipeline_status=" + ((.head_pipeline.status // "") | tostring),
        "async_configured=" + (if .merge_when_pipeline_succeeds == true or (.merge_after != null) then "true" else "false" end)
      else
        error("merge request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      detail=*) detail=${line#detail=} ;;
      conflicts=*) conflicts=${line#conflicts=} ;;
      discussions=*) discussions=${line#discussions=} ;;
      head=*) live_head=${line#head=} ;;
      pipeline_sha=*) pipeline_sha=${line#pipeline_sha=} ;;
      pipeline_status=*) pipeline_status=${line#pipeline_status=} ;;
      async_configured=*) async_configured=${line#async_configured=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  # Every field named exactly once and no unnamed line: a value carrying a
  # newline would split into a line no name matches, so it is refused here
  # rather than silently truncated into a value a check could accept.
  if [ "$named" -ne 8 ] || [ "$total" -ne 8 ]; then
    echo "error: could not read the GitLab merge request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitLab merge request head commit before merging" >&2
    return 1
  fi
  # A rebase moves the head and leaves the recorded value behind, so the
  # disagreement is reported and the live head is what gets verified and merged.
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  [ "$state" = opened ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$detail" = mergeable ] \
    || refusals="$refusals  - detailed_merge_status is \"${detail:-unreadable}\", not mergeable
"
  [ "$conflicts" = false ] \
    || refusals="$refusals  - has_conflicts is \"${conflicts:-unreadable}\", not false
"
  [ "$discussions" = true ] \
    || refusals="$refusals  - blocking_discussions_resolved is \"${discussions:-unreadable}\", not true
"
  [ "$pipeline_status" = success ] \
    || refusals="$refusals  - the head pipeline status is \"${pipeline_status:-none}\", not success
"
  [ "$pipeline_sha" = "$live_head" ] \
    || refusals="$refusals  - the head pipeline ran at \"${pipeline_sha:-none}\", not at the current head $live_head
"

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi
  printf 'verified: %s is open and mergeable, with a successful pipeline at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_MERGE_BASE=$(printf '%s' "$json" | jq -er 'select(.diff_refs.head_sha == .sha) | .diff_refs.base_sha') || FM_PR_MERGE_BASE=
  fm_pr_head_valid "$FM_PR_MERGE_BASE" || { echo 'error: could not read the GitLab PR base commit for author evidence' >&2; return 1; }
  FM_PR_GITLAB_ASYNC_CONFIGURED=$async_configured
}

# Pre-merge conditions for a Forgejo pull request, read from one live view of
# it. tea's single-PR view ignores field selection entirely (verified against
# a real instance), so the raw API is read directly through "tea api" instead
# of any tea subcommand, exactly like glab's JSON view above but through
# Forgejo/Gitea's REST API. Sets FM_PR_MERGE_HEAD to the verified head on
# success and returns non-zero after reporting every condition that failed.
#
# Forgejo has no merge-queue or scheduled-merge concept to detect, so unlike
# GitHub and GitLab this never sets an async/queued signal: every accepted
# Forgejo merge here is immediate. Shares FM_PR_MERGE_HEAD, declared above.
forgejo_verify_mergeable() {
  local pr_json status_json fields line
  local total=0 named=0 refusals=''
  local state='' mergeable='' draft='' live_head='' ci_state='' page_state='' page_count='' page=1

  if ! pr_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$pr_json" ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  if ! fields=$(printf '%s' "$pr_json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "mergeable=" + (.mergeable | tostring),
        "draft=" + (.draft | tostring),
        "head=" + ((.head.sha // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      draft=*) draft=${line#draft=} ;;
      head=*) live_head=${line#head=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ]; then
    echo "error: could not read the Forgejo pull request state before merging" >&2
    return 1
  fi

  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the Forgejo pull request head commit before merging" >&2
    return 1
  fi
  if [ -n "$RECORDED_HEAD" ] && [ "$RECORDED_HEAD" != "$live_head" ]; then
    printf 'notice: recorded head %s disagrees with the live head %s; verifying the live head\n' \
      "$RECORDED_HEAD" "$live_head" >&2
  fi

  # An absent combined status (no statuses on any page, as a repo with no
  # configured Actions reports) is a real "none" here rather than nothing to
  # check, the same reading GitLab's null head_pipeline gets above. The
  # endpoint computes its combined state from one page of the latest status
  # per context, so every page is read until an empty one and the head is
  # green only when each non-empty page is; the first page that is not
  # success, or that cannot be read, decides the refusal.
  ci_state=none
  while :; do
    if ! status_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
        "/repos/{owner}/{repo}/commits/$live_head/status?limit=50&page=$page" 2>/dev/null) \
      || ! fields=$(printf '%s' "$status_json" | jq -r '
          if type == "object" and ((.statuses // []) | type) == "array" then
            "count=" + ((.statuses // []) | length | tostring),
            "state=" + ((.state // "") | tostring)
          else
            error("status payload is not a combined status")
          end' 2>/dev/null); then
      ci_state=unreadable
      break
    fi
    page_count='' page_state=''
    while IFS= read -r line; do
      case "$line" in
        count=*) page_count=${line#count=} ;;
        state=*) page_state=${line#state=} ;;
      esac
    done <<FIELDS
$fields
FIELDS
    [ "$page_count" != 0 ] || break
    if [ "$page_state" != success ]; then
      ci_state=${page_state:-unreadable}
      break
    fi
    ci_state=success
    page=$((page + 1))
    # A server that ignores the page parameter would repeat a non-empty page
    # forever, so an implausible page count is unreadable rather than green.
    if [ "$page" -gt 100 ]; then
      ci_state=unreadable
      break
    fi
  done

  [ "$state" = open ] \
    || refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
  [ "$mergeable" = true ] \
    || refusals="$refusals  - mergeable is \"${mergeable:-unreadable}\", not true
"
  # Only a positive draft reading refuses: an instance too old to report the
  # field still refuses a work-in-progress merge server side.
  [ "$draft" != true ] \
    || refusals="$refusals  - the pull request is a draft
"
  [ "$ci_state" = success ] \
    || refusals="$refusals  - the combined commit status is \"$ci_state\", not success
"

  if [ -n "$refusals" ]; then
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    return 1
  fi
  printf 'verified: %s is open and mergeable, with a successful combined status at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_MERGE_BASE=$(printf '%s' "$pr_json" | jq -er '.base.sha') || FM_PR_MERGE_BASE=
  fm_pr_head_valid "$FM_PR_MERGE_BASE" || { echo 'error: could not read the Forgejo PR base commit for author evidence' >&2; return 1; }
}

# The caller's own extra arguments may only name a merge method, in the same
# forms caller_merge_method reads. There is no translation from a gh/glab-style
# flag such as --auto, --admin, or --delete-branch into a Forgejo API field
# yet (reject_protected_forge_args above already forbids those exact spellings
# outright), so anything else is refused rather than silently dropped.
forgejo_reject_unsupported_args() {
  local arg pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      pending=false
      continue
    fi
    case "$arg" in
      --squash|--merge|--rebase) ;;
      --method) pending=true ;;
      --method=*) ;;
      *)
        echo "error: extra merge arguments are not yet supported for Forgejo merges" >&2
        return 1
        ;;
    esac
  done
}

# The merge style a Forgejo merge uses when the caller names none: the
# repository's own default_merge_style, read live through the same tea login,
# so a repository that allows only squash or rebase merges is not sent a merge
# commit it refuses. An unreadable or unrecognized value is refused rather than
# replaced by a style chosen here.
forgejo_default_merge_style() {
  local repo_json style
  repo_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}" 2>/dev/null) || repo_json=
  style=$(printf '%s' "$repo_json" | jq -r '
    if type == "object" and (.default_merge_style | type) == "string"
    then .default_merge_style else "" end' 2>/dev/null) || style=
  case "$style" in
    merge|rebase|rebase-merge|squash|fast-forward-only) printf '%s' "$style" ;;
    *)
      echo "error: refusing to merge $URL: the repository's default merge style could not be read; name one with --merge, --rebase, --squash, or --method <style>" >&2
      return 1
      ;;
  esac
}

# Read all rollup pages at the verified commit, retaining the count and page
# boundary information gh pr view's flattened statusCheckRollup omits. A partial
# response, changing count, duplicate page, or GraphQL error is unreadable, never
# an authoritative empty or smaller check set. A commit with no rollup is empty.
github_read_check_rollup() {
  local head=$1 pages
  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  pages=$(gh api graphql --paginate \
    -f query='query($owner:String!,$repo:String!,$head:GitObjectID!,$endCursor:String){repository(owner:$owner,name:$repo){object(oid:$head){... on Commit{oid statusCheckRollup{contexts(first:100,after:$endCursor){totalCount pageInfo{hasNextPage endCursor} nodes{__typename ... on CheckRun{id name status conclusion startedAt} ... on StatusContext{id context state}}}}}}}}' \
    -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "head=$head" 2>/dev/null) || return 1
  printf '%s' "$pages" | jq -sce --arg head "$head" '
    if length == 0 or any(.[]; (.errors // [] | length) != 0
        or .data.repository.object.oid != $head
        or (.data.repository.object | has("statusCheckRollup") | not))
      then error("unreadable rollup") else . end
    | map(.data.repository.object)
    | if length == 1 and .[0].statusCheckRollup == null then [] else
        map(.statusCheckRollup.contexts) as $pages
        | if any($pages[]; (.nodes | type) != "array"
            or (.totalCount | type) != "number" or .totalCount < 0
            or .totalCount != (.totalCount | floor)
            or (.pageInfo.hasNextPage | type) != "boolean")
            or ($pages | map(.totalCount) | unique | length) != 1
            or $pages[-1].pageInfo.hasNextPage != false
            or any($pages[0:-1][]; .pageInfo.hasNextPage != true
                or (.pageInfo.endCursor | type) != "string" or .pageInfo.endCursor == "")
          then error("incomplete rollup pages") else . end
        | [$pages[].nodes[]] as $nodes
        | if ($nodes | length) != $pages[0].totalCount
            or ($nodes | unique_by(.id) | length) != ($nodes | length)
            or any($nodes[]; (.id | type) != "string" or .id == ""
              or (if .__typename == "CheckRun" then
                    (.name | type) != "string" or (.status | type) != "string"
                  elif .__typename == "StatusContext" then
                    (.context | type) != "string" or (.state | type) != "string"
                  else true end))
          then error("incomplete rollup nodes") else $nodes end
      end' 2>/dev/null
}

# Every GitHub check that is not green in the given live pull-request JSON, one
# "<state><tab><name>" entry per line, where state is "pending" or "failed". An
# entry is green when it is a status context whose state is SUCCESS, or a check
# run that completed with SUCCESS, NEUTRAL, or SKIPPED (so a pending check is
# not green either). The state is what the refusal's next-action line needs: a
# still-running check is waited out, while a completed failure needs a later
# passing run or a named waiver. Exits nonzero when the rollup cannot be read,
# so a malformed answer is a failed read and never an empty red set. The state
# is a reporting detail only: the decision below still turns on the same set of
# non-green names it always did.
#
# The rollup can hold several runs of one check name at the same head, because
# GitHub cancels a pull request's in-flight run when the base branch advances
# and re-triggers it; the cancelled run stays in the rollup beside the passing
# re-run. A check is therefore judged by its current run rather than by any run
# that a later one superseded, which is what makes this agree with GitHub's own
# CLEAN mergeStateStatus instead of refusing a pull request GitHub considers
# mergeable.
#
# Supersession applies only among check runs with the same reported name. A
# name is dropped from the red set only when every non-green run is COMPLETED,
# has a whole-second UTC startedAt, and started strictly before a green run.
# Status contexts are never grouped or superseded, and every non-green one is
# reported independently. A still-running, queued, undated, or tied check run
# stays red. A name whose runs are all green needs no timestamp, while a name
# with no green run stays red.
#
# The reported name is also what --allow-red matches. An unnamed check run is
# grouped alone and can neither supersede nor be superseded, because unrelated
# unnamed checks must not be treated as one.
github_checks_not_green() {
  local json=$1
  printf '%s' "$json" | jq -r '
    def settled_at:
      if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
      then . else null end;
    if (.statusCheckRollup | type) != "array" then error("no check rollup") else . end
    | [ .statusCheckRollup
        | to_entries[]
        | .key as $i
        | .value
        | if .__typename == "CheckRun" then
            {
              kind: "check_run",
              name: (.name // ""),
              completed: (.status == "COMPLETED"),
              ok: (.status == "COMPLETED" and (.conclusion == "SUCCESS" or .conclusion == "NEUTRAL" or .conclusion == "SKIPPED")),
              at: (.startedAt | settled_at)
            }
            | . + {group: (if .name == "" then ["", $i] else [.name, -1] end)}
          else
            {
              kind: "status_context",
              name: (.context // ""),
              ok: (.state == "SUCCESS"),
              pending: (.state == "PENDING" or .state == "EXPECTED")
            }
          end
      ]
    | . as $entries
    | (
        ($entries[]
          | select(.kind == "status_context" and (.ok | not))
          | {name: .name, pending: .pending}
        ),
        ($entries
          | [.[] | select(.kind == "check_run")]
          | group_by(.group)[]
          | {
              name: .[0].name,
              reds: [.[] | select(.ok | not)],
              newest_green: ([.[] | select(.ok) | .at | select(. != null)] | max)
            }
          | select(
              (.reds | length) > 0
              and (
                .newest_green == null
                or any(.reds[]; (.completed | not) or .at == null)
                or ([.reds[] | .at] | max) >= .newest_green
              )
            )
          | {name: .name, pending: any(.reds[]; (.completed | not))}
        )
      )
    | if .name == "" then .name = "(unnamed check)" else . end
    | (if .pending then "pending" else "failed" end) + "\t" + .name
  ' 2>/dev/null || return 1
}

FM_PR_GITHUB_REQUIRED=
FM_PR_GITHUB_REQUIRED_ERROR=
github_read_required_contexts() {
  local base=$1 branch_path branch_json rules_json classic='' ruleset='' api_err api_err_text
  FM_PR_GITHUB_REQUIRED='[]'
  FM_PR_GITHUB_REQUIRED_ERROR=
  branch_path=$(github_urlencode_path_segment "$base")

  if ! branch_json=$(gh api "repos/$PR_OWNER/$PR_REPO/branches/$branch_path" 2>/dev/null) \
    || [ -z "$branch_json" ] \
    || ! classic=$(printf '%s' "$branch_json" | jq -c '
      if type != "object" or (.protected | type) != "boolean" then
        error("branch payload is unreadable")
      elif .protected == false then
        empty
      elif (.protection.required_status_checks | type) != "object" then
        error("branch protection summary is unreadable")
      else
        .protection.required_status_checks
        | ((.checks // []) | if type == "array" then .[] else error("invalid checks") end
           | {context, app_id}),
          ((.contexts // []) | if type == "array" then .[] else error("invalid contexts") end
           | {context: ., app_id: null})
        | if (.context | type) == "string" and (.context | length) > 0
             and (.app_id == null or (.app_id | type) == "number")
          then . else error("invalid required check") end
        | if .app_id == -1 then .app_id = null else . end
      end' 2>/dev/null); then
    classic=''
    FM_PR_GITHUB_REQUIRED_ERROR="the branch protection summary for base branch $base could not be read"
  fi

  if ! api_err=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-required-rules.XXXXXX"); then
    FM_PR_GITHUB_REQUIRED_ERROR="${FM_PR_GITHUB_REQUIRED_ERROR:+$FM_PR_GITHUB_REQUIRED_ERROR
}the branch rules for base branch $base could not be read"
  else
    if ! rules_json=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path" 2>"$api_err"); then
      api_err_text=$(cat "$api_err" 2>/dev/null)
      if ! github_branch_rules_unavailable_on_plan "$api_err_text"; then
        FM_PR_GITHUB_REQUIRED_ERROR="${FM_PR_GITHUB_REQUIRED_ERROR:+$FM_PR_GITHUB_REQUIRED_ERROR
}the branch rules for base branch $base could not be read"
      fi
    elif [ -z "$rules_json" ] || ! ruleset=$(printf '%s' "$rules_json" | jq -c '
        if type != "array" then error("rules payload is unreadable") else .[] end
        | select(type != "object" or .type == "required_status_checks")
        | if type == "object" and (.parameters.required_status_checks | type) == "array"
          then .parameters.required_status_checks[] else error("invalid required check rule") end
        | if type == "object" and (.context | type) == "string" and (.context | length) > 0
             and (.integration_id == null or (.integration_id | type) == "number")
          then {context, app_id: .integration_id} else error("invalid required check rule") end
        | if .app_id == -1 then .app_id = null else . end' 2>/dev/null); then
      ruleset=''
      FM_PR_GITHUB_REQUIRED_ERROR="${FM_PR_GITHUB_REQUIRED_ERROR:+$FM_PR_GITHUB_REQUIRED_ERROR
}the branch rules for base branch $base could not be read"
    fi
    rm -f "$api_err"
  fi

  FM_PR_GITHUB_REQUIRED=$(printf '%s\n%s\n' "$classic" "$ruleset" | jq -sc '
    unique_by([.context, .app_id]) | group_by(.context)
    | map(if any(.[]; .app_id != null) then map(select(.app_id != null)) else . end) | add // []')
  [ -z "$FM_PR_GITHUB_REQUIRED_ERROR" ]
}

github_required_checks_missing() {
  local json=$1 required=$2 producers=$3
  printf '%s' "$json" | jq -r --argjson required "$required" --argjson producers "$producers" '
    if (.statusCheckRollup | type) != "array" then error("no check rollup") else . end
    | .statusCheckRollup as $reported
    | $required
    | map(. as $requirement
      | select(any($reported[];
          if $requirement.app_id == null then
            (if .__typename == "CheckRun" then .name else .context end) == $requirement.context
          elif .__typename == "CheckRun" then
            .name == $requirement.context
            and any($producers[]; .name == $requirement.context and .app.id == $requirement.app_id)
          else
            .context == $requirement.context
          end) | not)
      | .context) | unique[]
  ' 2>/dev/null || return 1
}

# Pre-merge conditions from a live PR view, complete head rollup, base
# requirements, and head producers. Sets FM_PR_MERGE_HEAD on success. Returns 3
# for UNKNOWN alone, or 4 for an unreadable source or missing-check visibility
# alone, so the caller can retry all live conditions within the same bound.
github_verify_mergeable() {
  local json fields line red name covered missing unreported producers runs rollup required
  local total=0 named=0 refusals='' mergeable_refusal='' source_unreadable=false
  local other_refusals=''
  local state='' draft='' review_decision='' mergeable='' merge_state='' live_head='' base=''
  local kind action req_text required_known=true
  local any_pending=false any_failed=false
  local -a unwaived_red=() unwaived_missing=()
  FM_PR_WAIVED_RED=false
  FM_PR_WAIVED_MISSING=false
  FM_PR_GUARD_HEAD=
  FM_PR_GUARD_BASE=
  FM_PR_CHECKS_BLOCKED=false
  FM_PR_REQUIRED_BLOCKED=false

  FM_PR_GITHUB_HEAD_REF=
  FM_PR_GITHUB_IS_CROSS_REPO=
  FM_PR_GITHUB_HEAD_REPO=
  if ! json=$(gh pr view "$URL" --json state,isDraft,reviewDecision,mergeable,mergeStateStatus,headRefOid,baseRefName,baseRefOid,headRefName,isCrossRepository,headRepositoryOwner,headRepository 2>/dev/null) \
    || [ -z "$json" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 4
  fi
  FM_PR_GITHUB_HEAD_REF=$(printf '%s' "$json" | jq -r 'if (.headRefName | type) == "string" then .headRefName else "" end' 2>/dev/null || true)
  FM_PR_GITHUB_IS_CROSS_REPO=$(printf '%s' "$json" | jq -r 'if (.isCrossRepository | type) == "boolean" then (if .isCrossRepository then "true" else "false" end) else "" end' 2>/dev/null || true)
  FM_PR_GITHUB_HEAD_REPO=$(printf '%s' "$json" | jq -r '
    if (.headRepositoryOwner | type) == "object"
       and (.headRepositoryOwner.login | type) == "string" and .headRepositoryOwner.login != ""
       and (.headRepository | type) == "object"
       and (.headRepository.name | type) == "string" and .headRepository.name != ""
    then .headRepositoryOwner.login + "/" + .headRepository.name
    else ""
    end' 2>/dev/null || true)
  if ! fields=$(printf '%s' "$json" | jq -r '
      if type == "object" then
        "state=" + ((.state // "") | tostring),
        "review_decision=" + ((.reviewDecision // "") | tostring),
        "mergeable=" + ((.mergeable // "") | tostring),
        "merge_state=" + ((.mergeStateStatus // "") | tostring),
        "head=" + ((.headRefOid // "") | tostring),
        "base=" + ((.baseRefName // "") | tostring)
      else
        error("pull request payload is not an object")
      end' 2>/dev/null); then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 4
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      review_decision=*) review_decision=${line#review_decision=} ;;
      mergeable=*) mergeable=${line#mergeable=} ;;
      merge_state=*) merge_state=${line#merge_state=} ;;
      head=*) live_head=${line#head=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 6 ] || [ "$total" -ne 6 ] || [ -z "$base" ]; then
    echo "error: could not read the GitHub pull request state before merging" >&2
    return 4
  fi

  draft=$(fm_pr_json_draft_state "$json")
  if ! fm_pr_head_valid "$live_head"; then
    echo "error: could not read the GitHub pull request head commit before merging" >&2
    return 4
  fi
  if ! rollup=$(github_read_check_rollup "$live_head") \
    || ! json=$(printf '%s' "$json" | jq -c --argjson rollup "$rollup" '.statusCheckRollup = $rollup') \
    || ! red=$(github_checks_not_green "$json"); then
    echo "error: the GitHub pull request check rollup at head $live_head could not be read completely" >&2
    return 4
  fi

  # Read the required set before judging individual checks, so each refusal
  # line can say whether the base branch requires that check. The refusals this
  # source produces are appended below, in the same order as before.
  required_known=true
  if ! github_read_required_contexts "$base"; then
    required_known=false
    source_unreadable=true
  fi
  required=$FM_PR_GITHUB_REQUIRED
  FM_PR_GUARD_HEAD=$live_head
  FM_PR_GUARD_BASE=$base

  case "$state" in
    [oO][pP][eE][nN]) ;;
    *)
      refusals="$refusals  - state is \"${state:-unreadable}\", not open
"
      ;;
  esac
  [ "$draft" = false ] \
    || refusals="$refusals  - the pull request is a draft
"
  [ "$review_decision" != REVIEW_REQUIRED ] \
    || refusals="$refusals  - reviewDecision is REVIEW_REQUIRED (a review is required at this head)
"
  [ "$mergeable" = MERGEABLE ] \
    || mergeable_refusal="  - mergeable is \"${mergeable:-unreadable}\", not MERGEABLE
"
  [ "$merge_state" != DIRTY ] \
    || refusals="$refusals  - mergeStateStatus is DIRTY (conflicts)
"

  uncovered=''
  while IFS=$'\t' read -r kind name; do
    [ -n "$name" ] || continue
    covered=0
    if [ "${#ALLOW_RED[@]}" -gt 0 ]; then
      for check in "${ALLOW_RED[@]}"; do
        [ "$check" = "$name" ] && covered=1
      done
    fi
    if [ "$covered" -eq 1 ]; then
      FM_PR_WAIVED_RED=true
      continue
    fi
    if [ "$required_known" = true ] \
      && printf '%s' "$required" | jq -e --arg name "$name" 'any(.[]; .context == $name)' >/dev/null 2>&1; then
      req_text="required by base branch $base"
    elif [ "$required_known" = true ]; then
      req_text="not required by base branch $base"
    else
      req_text="of unknown requirement, because the base branch's required set could not be read"
    fi
    case "$kind" in
      pending)
        action='it is still running'
        any_pending=true
        ;;
      *)
        action='it failed'
        any_failed=true
        ;;
    esac
    refusals="$refusals  - check '$name' is not green: $action, and it is $req_text
"
    unwaived_red+=("$name")
    uncovered="${uncovered:+$uncovered, }$name"
  done <<EOF
$red
EOF

  other_refusals=$refusals
  unreported=''
  if [ "$required_known" = false ]; then
    while IFS= read -r line; do
      refusals="$refusals  - $line, so a required check that has not reported cannot be ruled out
"
    done <<EOF
$FM_PR_GITHUB_REQUIRED_ERROR
EOF
  fi
  producers='[]'
  if printf '%s' "$required" | jq -e 'any(.[]; .app_id != null)' >/dev/null; then
    if ! runs=$(gh api --paginate "repos/$PR_OWNER/$PR_REPO/commits/$live_head/check-runs" 2>/dev/null) \
      || [ -z "$runs" ] \
      || ! producers=$(printf '%s' "$runs" | jq -sc --arg head "$live_head" '
        if length == 0 or any(.[]; (.check_runs | type) != "array"
            or (.total_count | type) != "number" or .total_count < 0
            or .total_count != (.total_count | floor))
            or (map(.total_count) | unique | length) != 1
          then error("invalid check run pages") else . end
        | .[0].total_count as $count
        | [ .[].check_runs[]
          | if (.name | type) == "string" and (.app.id | type) == "number" and .head_sha == $head
            then . else error("invalid check producer") end ]
        | if length == $count then . else error("incomplete check producers") end' 2>/dev/null); then
      source_unreadable=true
      producers='[]'
      # No producer evidence means bound contexts cannot be called absent.
      # Name-only requirements from readable sources remain enforceable.
      required=$(printf '%s' "$required" | jq -c 'map(select(.app_id == null))')
      refusals="$refusals  - required check producers at head $live_head could not be read completely
"
    fi
  fi
  if ! missing=$(github_required_checks_missing "$json" "$required" "$producers"); then
    source_unreadable=true
    refusals="$refusals  - the GitHub pull request check rollup could not be read
"
  else
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      if [ "${#ALLOW_MISSING[@]}" -gt 0 ] && [ "${ALLOW_MISSING[0]}" = "$name" ]; then
        FM_PR_WAIVED_MISSING=true
        continue
      fi
      refusals="$refusals  - required check '$name' has not reported at head $live_head
"
      unwaived_missing+=("$name")
      unreported="${unreported:+$unreported, }$name"
      any_pending=true
    done <<EOF
$missing
EOF
  fi

  if [ -n "$mergeable_refusal" ]; then
    if [ -z "$refusals" ] && [ "$mergeable" = UNKNOWN ]; then
      return 3
    fi
    refusals="$refusals$mergeable_refusal"
  fi

  if [ -n "$refusals" ]; then
    # One event per merge rule that refused: a denial needs a definite source
    # it read, while a refusal whose source could not be read carries no verdict
    # to report.
    [ -z "$uncovered" ] || FM_PR_CHECKS_BLOCKED=true
    [ -z "$unreported" ] || FM_PR_REQUIRED_BLOCKED=true
    printf 'error: refusing to merge %s\n' "$URL" >&2
    printf '%s' "$refusals" >&2
    [ -z "$uncovered" ] || printf 'error: these checks are not green: %s\n' "$uncovered" >&2
    [ -z "$unreported" ] || printf 'error: these required checks have not reported: %s\n' "$unreported" >&2
    if [ -n "$uncovered" ] || [ -n "$unreported" ]; then
      if [ "$any_pending" = true ]; then
        printf 'Wait for the pending or unreported check to report, then re-run this merge: %s %s %s\n' \
          "$0" "$ID" "$URL" >&2
      fi
      if [ "$any_failed" = true ]; then
        printf 'A failed check clears only when the same check passes on a later run, then re-run this merge: %s %s %s\n' \
          "$0" "$ID" "$URL" >&2
      fi
      if [ "$TASKLESS" = true ]; then
        printf 'No waiver is available to a taskless landing: a waived check needs a landing-record task.\n' >&2
      elif [ "$FM_PR_AWAY_POSTURE" = true ]; then
        printf 'No waiver is available in this away posture: the away record owns supervision now, so every check must pass, or the captain clears the named one when attended.\n' >&2
      else
        for check in "${unwaived_red[@]+"${unwaived_red[@]}"}"; do
          printf 'Attended only, waive one named check with: %s %s %s --allow-red %s\n' \
            "$0" "$ID" "$URL" "$check" >&2
        done
        for check in "${unwaived_missing[@]+"${unwaived_missing[@]}"}"; do
          printf 'Attended only, waive one named unreported required check with: %s %s %s --allow-missing %s\n' \
            "$0" "$ID" "$URL" "$check" >&2
        done
      fi
    fi
    [ "$source_unreadable" = false ] || return 4
    if [ -z "$other_refusals" ] && [ -n "$unreported" ] \
      && { [ "$mergeable" = MERGEABLE ] || [ "$mergeable" = UNKNOWN ]; }; then
      return 4
    fi
    return 1
  fi
  printf 'verified: %s is open and mergeable, with every unwaived required check reported and every unwaived check green at head %s\n' \
    "$URL" "$live_head" >&2
  FM_PR_MERGE_HEAD=$live_head
  FM_PR_MERGE_BASE=$(printf '%s' "$json" | jq -er '.baseRefOid') || FM_PR_MERGE_BASE=
  fm_pr_head_valid "$FM_PR_MERGE_BASE" || { echo 'error: could not read the GitHub PR base commit for author evidence' >&2; return 4; }
  FM_PR_GITHUB_BASE=$base
}

# Read one live GitHub pull request view after gh returns. The selected
# fields distinguish a landed pull request from a merge-queue entry and retain
# the concrete state needed for a refusal. gh supplies the complete queue-aware
# view; if that post-merge read becomes unavailable, gh-axi is the degradation
# path that can prove only a landed merge. gh remains a pre-merge prerequisite.
FM_PR_GITHUB_STATE=
FM_PR_GITHUB_MERGED=
FM_PR_GITHUB_QUEUED=
FM_PR_GITHUB_BASE=
FM_PR_GITHUB_HEAD_REF=
FM_PR_GITHUB_IS_CROSS_REPO=
FM_PR_GITHUB_HEAD_REPO=
FM_PR_GITHUB_QUEUE_OBSERVED=false
FM_STACK_VERIFIED_REMOTE=
FM_STACK_VERIFIED_PUSH_URL=
github_read_outcome_with_gh() {
  local fields line
  local total=0 named=0
  local state='' merged='' queued='' base=''

  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  if ! fields=$(gh api graphql \
    -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}}' \
    -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "number=$PR_NUMBER" \
    --jq '.data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")' \
    2>/dev/null) || [ -z "$fields" ]; then
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      merged=*) merged=${line#merged=} ;;
      queued=*) queued=${line#queued=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ] || [ -z "$state" ] \
    || { [ "$merged" != true ] && [ "$merged" != false ]; } \
    || { [ "$queued" != true ] && [ "$queued" != false ]; } \
    || [ -z "$base" ]; then
    return 1
  fi

  FM_PR_GITHUB_STATE=$state
  FM_PR_GITHUB_MERGED=$merged
  FM_PR_GITHUB_QUEUED=$queued
  FM_PR_GITHUB_BASE=$base
  FM_PR_GITHUB_QUEUE_OBSERVED=true
}

github_read_outcome_with_gh_axi() {
  local output state
  if ! output=$(gh-axi pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>/dev/null); then
    return 1
  fi
  if ! state=$(printf '%s\n' "$output" | awk '
    $1 == "state:" { count++; value=$2 }
    END { if (count == 1 && value != "") print value; else exit 1 }
  '); then
    return 1
  fi
  case "$state" in
    merged)
      FM_PR_GITHUB_STATE=MERGED
      FM_PR_GITHUB_MERGED=true
      FM_PR_GITHUB_QUEUED=false
      ;;
    *)
      FM_PR_GITHUB_STATE=$state
      FM_PR_GITHUB_MERGED=false
      FM_PR_GITHUB_QUEUED=unknown
      ;;
  esac
  FM_PR_GITHUB_BASE=
  FM_PR_GITHUB_QUEUE_OBSERVED=false
}

github_read_outcome() {
  local retained='; PR metadata and merge poll remain recorded'
  [ "$TASKLESS" = false ] || retained=''
  if ! command -v gh >/dev/null 2>&1; then
    if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
      return 0
    fi
    echo "error: could not read the GitHub pull request outcome after the merge attempt$retained" >&2
    return 1
  fi
  # Only a failed gh read falls back. A gh read that completes and reports the
  # pull request as neither merged nor queued is a concrete outcome, not a
  # missing one, so it keeps its own refusal. The gh-axi view cannot observe the
  # merge queue, so it can only turn this into a proved merge or into a refusal.
  github_read_outcome_with_gh && return 0
  if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
    return 0
  fi
  echo "error: could not read the GitHub pull request outcome after the merge attempt: the gh read failed and the gh-axi view could not prove the outcome either$retained" >&2
  return 1
}

github_urlencode_path_segment() {
  local LC_ALL=C input=$1 encoded='' char octet hex
  while [ -n "$input" ]; do
    char=${input%"${input#?}"}
    input=${input#?}
    case "$char" in
      [-._~a-zA-Z0-9]) encoded=$encoded$char ;;
      *)
        printf -v octet '%d' "'$char"
        [ "$octet" -ge 0 ] || octet=$((octet + 256))
        printf -v hex '%02X' "$octet"
        encoded=$encoded%$hex
        ;;
    esac
  done
  printf '%s' "$encoded"
}

# Whether a failed branch-rules read (the gh stderr given) is GitHub's
# plan-gated 403 ("Upgrade to GitHub Pro or make this repository public"),
# which means the repository's plan cannot expose branch rules at all, on
# GitHub or GitHub Enterprise Server - not that this script failed to read
# them, and not that the token lacks a permission. Such a repository has no
# active ruleset rule of any kind. Any other failure (auth, rate limit,
# network, a 404, an unrelated 403) is not this and stays unreadable.
github_branch_rules_unavailable_on_plan() {
  case "$1" in
    *"Upgrade to GitHub Pro or make this repository public"*) return 0 ;;
  esac
  return 1
}

# Whether this merge enters the given base branch's merge queue: the caller
# asked for --auto, the only path this script sends into a queue, and the
# base's rules, read live, name exactly one recognised merge_queue rule.
# Returns 0 then. Anything else, an unreadable rule included, returns 1, so
# the --auto merge-state check applies. Sets FM_PR_GITHUB_BASE to the base it
# read.
github_merge_enters_queue() {
  [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] || return 1
  FM_PR_GITHUB_BASE=$1
  github_read_queue_method
  [ "$FM_PR_GITHUB_QUEUE_STATUS" = single ]
}

# Read the effective merge-queue method for the observed base branch. The four
# situations the refusal has to keep apart - no queue rule, a rules response
# that could not be read, several rules that disagree, and a rule whose method
# this script does not recognise - are reported as a status rather than folded
# into one failure, because each one means something different to the operator.
FM_PR_GITHUB_QUEUE_METHOD=
FM_PR_GITHUB_QUEUE_METHODS=
FM_PR_GITHUB_QUEUE_STATUS=unreadable
github_read_queue_method() {
  local methods line candidate method='' count=0 branch_path
  local unrecognised=false conflicting=false api_err api_err_text
  FM_PR_GITHUB_QUEUE_METHOD=
  FM_PR_GITHUB_QUEUE_METHODS=
  FM_PR_GITHUB_QUEUE_STATUS=unreadable
  command -v gh >/dev/null 2>&1 || return 0
  [ -n "$FM_PR_GITHUB_BASE" ] || return 0
  branch_path=$(github_urlencode_path_segment "$FM_PR_GITHUB_BASE")
  api_err=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-queue-rules.XXXXXX") || return 0
  if ! methods=$(gh api \
    --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path" \
    --jq '.[] | select(.type == "merge_queue") | "merge_method=" + (.parameters.merge_method // "")' \
    2>"$api_err"); then
    api_err_text=$(cat "$api_err" 2>/dev/null)
    rm -f "$api_err"
    # A repository that cannot have branch rules cannot have a merge_queue
    # rule either, so that specific refusal resolves to no queue rather than
    # the generic unreadable status.
    if github_branch_rules_unavailable_on_plan "$api_err_text"; then
      FM_PR_GITHUB_QUEUE_STATUS=none
    fi
    return 0
  fi
  rm -f "$api_err"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      merge_method=*) candidate=${line#merge_method=} ;;
      *) return 0 ;;
    esac
    count=$((count + 1))
    case "$candidate" in
      MERGE|SQUASH|REBASE) ;;
      *) unrecognised=true ;;
    esac
    if [ -z "$FM_PR_GITHUB_QUEUE_METHODS" ] && [ "$count" -eq 1 ]; then
      FM_PR_GITHUB_QUEUE_METHODS=$candidate
    else
      case ",$FM_PR_GITHUB_QUEUE_METHODS," in
        *",$candidate,"*) ;;
        *)
          FM_PR_GITHUB_QUEUE_METHODS="$FM_PR_GITHUB_QUEUE_METHODS,$candidate"
          conflicting=true
          ;;
      esac
    fi
    method=$candidate
  done <<METHODS
$methods
METHODS
  if [ "$count" -eq 0 ]; then
    FM_PR_GITHUB_QUEUE_STATUS=none
  elif [ "$conflicting" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=conflicting
  elif [ "$unrecognised" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=unrecognised
  else
    FM_PR_GITHUB_QUEUE_STATUS=single
    FM_PR_GITHUB_QUEUE_METHOD=$method
  fi
}

record_pr_metadata() {
  if ! FM_PR_CHECK_MERGE=1 "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL" </dev/null; then
    return 1
  fi
  grep -qxF "pr=$URL" "$META" || {
    echo "error: PR metadata recording failed" >&2
    return 1
  }
}

require_released_captain_hold() {
  local hold_status=0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent </dev/null || hold_status=$?
  case "$hold_status" in
    0)
      printf 'error: task %s is still held for the captain; nothing was merged\n' "$ID" >&2
      printf "Release it with the captain's own words, then re-run this merge: %s answer %s --decision-file <captain-answer-file> --release\n" \
        "$SCRIPT_DIR/fm-captain-hold.sh" "$ID" >&2
      printf 'If a recorded captain ruling made the question moot, release it honestly instead: %s withdraw %s --evidence-file <file> --ruling <captain-ruling-task>\n' \
        "$SCRIPT_DIR/fm-captain-hold.sh" "$ID" >&2
      "$SCRIPT_DIR/fm-guard-event.sh" merge-held-task deny --rule captain-hold --task "$ID" --source-ok true --elapsed-ms 0 2>/dev/null || true
      return 1
      ;;
    1|3)
      "$SCRIPT_DIR/fm-guard-event.sh" merge-held-task allow --rule captain-hold --task "$ID" --cleared-by retry 2>/dev/null || true
      return 0
      ;;
    *)
      printf 'error: could not determine whether task %s is still held for the captain; refusing to merge, and nothing was merged\n' \
        "$ID" >&2
      printf 'Re-read the hold and release it if it is open, then re-run this merge: %s open %s\n' \
        "$SCRIPT_DIR/fm-captain-hold.sh" "$ID" >&2
      return 1
      ;;
  esac
}

FM_PR_MERGE_AUTHORITY=
# The authority read. bin/fm-merge-authority-lib.sh owns what the away-posture
# record's presence means; this function owns what a merge run may do about it,
# so the answer the merge poll later tags its ledger row with is the same answer
# resolved here. An unreadable record refuses rather than being skipped.
resolve_merge_authority() {
  FM_PR_MERGE_AUTHORITY=
  if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$META" "$ID"; then
    FM_PR_MERGE_AUTHORITY=$FM_MERGE_AUTHORITY
    return 0
  fi
  echo "error: PR merge refused - the away-posture record could not be read; nothing was merged" >&2
  return 1
}

# Take the away record's own lock (bin/fm-afk-contract.sh owns it) so that
# record cannot be published, replaced, or archived between the authority read
# below and the forge command that acts on it. Refuses without the lock: a merge
# on authority nothing is holding still is exactly what this closes. This is the
# only path that holds both the per-task control lock and the away-record lock,
# and it always takes them in that order; the away-record side takes only its own
# lock, so the pair cannot deadlock.
hold_away_record_for_merge() {
  fm_afk_contract_lock_hold "$STATE" && return 0
  echo "error: PR merge refused - the away-posture record could not be locked for the merge; nothing was merged" >&2
  return 1
}

require_current_away_authority() {
  FM_PR_AWAY_POSTURE=false
  if fm_afk_contract_away_present "$STATE"; then
    FM_PR_AWAY_POSTURE=true
    if [ "$PROVIDER" = github ] && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
      printf 'error: --auto is attended-only; the away posture owns supervision now, so no asynchronous merge may be queued while the away record exists\n' >&2
      printf 'When the captain is attended, re-run the same request with --attended-override before the -- separator.\n' >&2
      return 2
    fi
    if [ "$PROVIDER" = gitlab ] \
      && { [ "$FM_PR_GITLAB_ASYNC_REQUESTED" = true ] || [ "$FM_PR_GITLAB_ASYNC_CONFIGURED" = true ]; }; then
      printf 'error: GitLab auto-merge is attended-only; the away posture owns supervision now, so no merge may be queued while the away record exists\n' >&2
      printf 'When the captain is attended, re-run the same merge request and it may merge once the pipeline succeeds.\n' >&2
      return 2
    fi
  fi
  fm_lease_forbid_branch "PR merge (fm-pr-merge)" --away-relocated
  resolve_merge_authority || return 1
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_RED[@]}" -gt 0 ]; then
    printf 'error: --allow-red is attended-only; the away posture owns supervision now, so no check can be waived while the away record exists\n' >&2
    printf 'When the captain is attended, re-run this merge and waive that one check by name: %s %s %s --allow-red %s\n' \
      "$0" "$ID" "$URL" "${ALLOW_RED[0]}" >&2
    return 2
  fi
  if [ "$FM_PR_AWAY_POSTURE" = true ] && [ "${#ALLOW_MISSING[@]}" -gt 0 ]; then
    printf 'error: --allow-missing is attended-only; the away posture owns supervision now, so a required check that has not reported cannot be waived while the away record exists\n' >&2
    printf 'When the captain is attended, re-run this merge and waive that one unreported check by name: %s %s %s --allow-missing %s\n' \
      "$0" "$ID" "$URL" "${ALLOW_MISSING[0]}" >&2
    return 2
  fi
}

# A taskless landing has no merge poll to hand its authority to: its outcome
# is recorded directly below with the authority resolved here.
persist_accepted_merge_authority() {
  local status=0
  [ "$TASKLESS" = false ] || return 0
  MERGE_META_LOCK=$(fm_meta_lock_path "$META") || return 1
  fm_lock_acquire_wait "$MERGE_META_LOCK" || return 1
  fm_merge_authority_persist "$STATE" "$ID" "$META" \
    "$PROVIDER" "$PR_HOST" "$PR_PATH" "$PR_NUMBER" "$FM_PR_MERGE_AUTHORITY" ${FM_PR_REVIEW_FACTS[@]+"${FM_PR_REVIEW_FACTS[@]}"} \
    || status=1
  fm_lock_release "$MERGE_META_LOCK" || status=1
  MERGE_META_LOCK=
  if [ "$status" -eq 0 ]; then
    return 0
  fi
  printf 'actionable: the forge accepted the merge request for %s but its merge authority could not be persisted; the merge poll remains armed\n' \
    "$URL" >&2
  return 1
}

# While away, a merge proceeds only when the base branch's rules prove no
# merge queue, because a queued merge can land after its away authority
# lapses with the record's archive. A repository whose
# plan does not expose branch rules at all (GitHub's "Upgrade to GitHub Pro or
# make this repository public" 403) proves that on its own, since such a
# repository cannot have a merge_queue rule either; see
# github_read_queue_method, which resolves that specific 403 to status=none.
# Every other failure to read the queue state (auth, rate limit, network, a
# 404, or an unrelated 403) stays unreadable and refuses the merge. The merge
# stays synchronous (--auto is refused earlier) and every other gate still
# applies.
refuse_github_queue_while_away() {
  [ "$FM_PR_AWAY_POSTURE" = true ] || return 0
  # Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
  # oversight: a queue rule or PR base change after this preflight can still
  # enqueue the merge, which can land after its away authority lapses.
  github_read_queue_method
  [ "$FM_PR_GITHUB_QUEUE_STATUS" = none ] && return 0
  echo "error: GitHub merge refused while away because the base branch's merge-queue state does not prove an immediate merge; nothing was handed to the forge" >&2
  return 2
}

refuse_taskless_async_merge() {
  [ "$TASKLESS" = true ] || return 0
  github_read_queue_method
  [ "$FM_PR_GITHUB_QUEUE_STATUS" != none ] || return 0
  echo "error: a taskless landing needs a direct merge, with a base branch proven to have no merge queue, because nothing would record a queued outcome; nothing was handed to the forge" >&2
  return 1
}

report_taskless_outcome_unrecorded() {
  [ "$TASKLESS" = true ] || return 0
  printf 'actionable: no outcome will be recorded for taskless landing %s; check the pull request and report its result yourself\n' "$URL" >&2
}

report_merge_outcome() {
  local outcome_subject=()
  outcome_rc=0
  [ "$TASKLESS" = false ] || outcome_subject=(taskless)
  fm_merge_outcome_report "$FM_HOME" "$STATE" "$ID" "$URL" self \
    "${FM_PR_MERGE_AUTHORITY:-}" "${outcome_subject[@]+"${outcome_subject[@]}"}" || outcome_rc=$?
  case "$outcome_rc" in
    0) ;;
    3)
      printf 'actionable: merged %s but could not report it upward: this home has no readable secondmate identity or parent binding (.fm-secondmate-home, .fm-secondmate-parent)\n' \
        "$URL" >&2
      ;;
    *)
      printf 'actionable: merged %s but could not record the outcome for supervision\n' "$URL" >&2
      ;;
  esac
}

require_recorded_pr_identity() {
  local existing
  existing=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
  [ -n "$existing" ] || return 0
  [ "$existing" = "$URL" ] && return 0
  # Parsed in a subshell so FM_PR_* stays the new URL's identity for every
  # caller after this gate; only the already-notified verdict escapes.
  if ( fm_pr_url_parse "$existing" \
    && fm_pr_poll_merge_already_notified "$STATE" "$ID" \
      "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER" ); then
    return 0
  fi
  echo "error: task $ID is bound to $existing, not $URL" >&2
  return 1
}

FM_PR_GITHUB_MERGE_ACCEPTED=false
FM_PR_GITHUB_CALLER_METHOD=

# The single gate every statement about what the forge accepted, armed, or
# reported has to pass. A merge command that failed proves nothing accepted,
# so no such statement may be made on its path, and routing them all through
# one predicate keeps a later one from being written without the gate.
github_merge_command_succeeded() {
  [ "$FM_PR_GITHUB_MERGE_ACCEPTED" = true ]
}

github_report_forge_output() {
  local output=$1 line
  github_merge_command_succeeded || return 0
  [ -n "$output" ] || return 0
  echo "error: the merge command's own output follows, quoted; it is the forge CLI's report, not this script's verdict:" >&2
  while IFS= read -r line; do
    printf 'error: > %s\n' "$line" >&2
  done <<OUTPUT
$output
OUTPUT
}

github_state_is_open() {
  case "$FM_PR_GITHUB_STATE" in
    [oO][pP][eE][nN]) return 0 ;;
    *) return 1 ;;
  esac
}

# Whether the caller's own named method is the one the queue is configured for,
# compared without regard to the spelling either side happens to use.
github_caller_method_is() {
  case "$FM_PR_GITHUB_CALLER_METHOD" in
    [mM][eE][rR][gG][eE]) [ "$1" = merge ] ;;
    [sS][qQ][uU][aA][sS][hH]) [ "$1" = squash ] ;;
    [rR][eE][bB][aA][sS][eE]) [ "$1" = rebase ] ;;
    *) return 1 ;;
  esac
}

github_report_queue_rules() {
  local queue_method methods_display
  if [ "$FM_PR_AWAY_POSTURE" = true ]; then
    printf 'error: the direct merge did not land while the away-posture record exists; merge-queue retry flags are unavailable because a queued merge would outlive its authority\n' >&2
    return 0
  fi
  github_read_queue_method
  case "$FM_PR_GITHUB_QUEUE_STATUS" in
    single)
      case "$FM_PR_GITHUB_QUEUE_METHOD" in
        MERGE) queue_method=merge ;;
        SQUASH) queue_method=squash ;;
        REBASE) queue_method=rebase ;;
      esac
      if github_merge_command_succeeded \
        && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] \
        && github_caller_method_is "$queue_method"; then
        printf 'error: this run refuses even though the request for %s was accepted with the exact flags base branch %s requires (--auto --%s): the pull request has still not entered the merge queue, so no landed or queued outcome is proven; re-check the pull request'"'"'s merge queue state before retrying\n' \
          "$URL" "$FM_PR_GITHUB_BASE" "$queue_method" >&2
      else
        printf 'error: base branch %s requires the merge queue; retry with: %s %s %s --attended-override -- --auto --%s\n' \
          "$FM_PR_GITHUB_BASE" "$0" "$ID" "$URL" "$queue_method" >&2
      fi
      ;;
    conflicting)
      printf 'error: base branch %s has conflicting merge queue methods (%s); exact retry flags are ambiguous\n' \
        "$FM_PR_GITHUB_BASE" "${FM_PR_GITHUB_QUEUE_METHODS//,/, }" >&2
      ;;
    unrecognised)
      methods_display=${FM_PR_GITHUB_QUEUE_METHODS//,/, }
      [ -n "$methods_display" ] || methods_display='<none reported>'
      printf 'error: base branch %s requires the merge queue, but its configured merge method (%s) is not one this script recognises, so exact retry flags cannot be named\n' \
        "$FM_PR_GITHUB_BASE" "$methods_display" >&2
      ;;
    unreadable)
      printf 'error: the branch rules for base branch %s could not be read, so a merge queue requirement can be neither confirmed nor ruled out here\n' \
        "${FM_PR_GITHUB_BASE:-<unknown>}" >&2
      ;;
  esac
}

github_report_unmerged_outcome() {
  printf 'error: GitHub merge outcome was not successful: state=%s, merged=%s, isInMergeQueue=%s\n' \
    "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
  if ! github_state_is_open || [ "$FM_PR_GITHUB_MERGED" != false ] \
    || [ "$FM_PR_GITHUB_QUEUED" = true ]; then
    return 0
  fi
  if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
    if github_merge_command_succeeded; then
      printf 'error: auto-merge was requested and armed for %s, but nothing is merged or in the merge queue yet, so this run refuses instead of reporting an unproved merge\n' \
        "$URL" >&2
    else
      printf 'error: auto-merge was requested for %s, but the merge command itself failed, so nothing is proven merged or queued\n' \
        "$URL" >&2
    fi
  fi
  if [ "$FM_PR_GITHUB_QUEUE_OBSERVED" != true ]; then
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      printf 'error: the synchronous merge did not land while the away-posture record exists; no asynchronous merge or queue retry is available under away authority\n' >&2
    else
      printf 'error: the merge queue could not be observed for %s because the queue-aware read was unavailable, so a pull request already in the merge queue cannot be told apart from one that never entered it; re-check the pull request'"'"'s merge queue state before retrying\n' \
        "$URL" >&2
    fi
    return 0
  fi
  github_report_queue_rules
}

# Disarm any auto-merge an off-queue --auto request may have left armed with
# nothing proven merged or queued, then confirm with a fresh read that none is
# armed, because an armed auto-merge lands later, outside this run's hold,
# away-authority and outcome checks. The fresh read is the proof, not the
# disarm command's own exit status, and a disarm it cannot confirm is reported
# loudly.
github_disarm_auto_merge() {
  local armed=''
  gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --disable-auto >/dev/null 2>&1 || true
  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  if armed=$(gh api graphql \
      -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){autoMergeRequest{enabledAt}}}}' \
      -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "number=$PR_NUMBER" \
      --jq '.data.repository.pullRequest | if . == null then "unknown" elif .autoMergeRequest == null then "disarmed" else "armed" end' \
      2>/dev/null) \
    && [ "$armed" = disarmed ]; then
    printf 'error: auto-merge is off for %s: gh pr merge --disable-auto ran and a fresh read shows it off, so nothing can land later outside this run'"'"'s checks\n' \
      "$URL" >&2
  else
    printf 'error: AUTO-MERGE MAY STILL BE ARMED for %s: disarming it could not be confirmed (the fresh read shows %s), so the pull request may still merge later outside this run'"'"'s checks; disarm it now with: gh pr merge %s --repo %s/%s --disable-auto\n' \
      "$URL" "${armed:-nothing readable}" "$PR_NUMBER" "$PR_OWNER" "$PR_REPO" >&2
  fi
}

gitlab_confirm_merged() {
  local json state
  if ! json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$PR_NUMBER" \
    -R "$PROJECT_URL" -F json 2>/dev/null) || [ -z "$json" ]; then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  if ! state=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.state | type == "string") then .state else error("invalid state") end' \
    2>/dev/null); then
    printf 'actionable: GitLab accepted the merge request for %s but its landed state could not be confirmed; the merge poll remains armed\n' \
      "$URL" >&2
    return 2
  fi
  [ "$state" = merged ]
}

# Unlike gh and glab, "tea api" reports an HTTP-level failure (a rejected or
# malformed merge request included) with exit status 0 and the error only in
# the response body, verified empirically against a real Forgejo instance. So
# this confirmation is not a bonus corroboration of an already-trusted exit
# code the way gitlab_confirm_merged's is: it is the only reliable signal that
# a Forgejo merge landed at all.
forgejo_confirm_merged() {
  local json merged
  if ! json=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
    "/repos/{owner}/{repo}/pulls/$PR_NUMBER" 2>/dev/null) || [ -z "$json" ]; then
    return 2
  fi
  if ! merged=$(printf '%s' "$json" | jq -r \
    'if type == "object" and (.merged | type == "boolean") then .merged else error("invalid merged field") end' \
    2>/dev/null); then
    return 2
  fi
  [ "$merged" = true ]
}

# record_attended_override <forge-args...>: immediately before a forge merge,
# record --attended-override once when it admitted an argument that would
# otherwise refuse. Telemetry never changes the merge.
record_attended_override() {
  [ "$ATTENDED_OVERRIDE" = true ] || return 0
  ATTENDED_OVERRIDE=false reject_protected_forge_args "$@" 2>/dev/null && return 0
  "$SCRIPT_DIR/fm-guard-event.sh" merge-away-waiver bypass --rule attended-override --task "$ID" --override 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Stacked PR discovery, custody hold, journal recovery, and plumbing restack
# ---------------------------------------------------------------------------

github_verify_stack_remote() {  # <project-repo>
  local repo=$1 target_ident remote fetch_urls push_urls eff_urls u_fetch u_push u_eff
  local id_fetch id_push id_eff ls_push
  FM_STACK_VERIFIED_REMOTE=
  FM_STACK_VERIFIED_PUSH_URL=
  if [ -z "$repo" ] || ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
    printf 'error: stacked PR restack requires a valid local git checkout (got %s)\n' "${repo:-<empty>}" >&2
    return 1
  fi
  if [ -n "${FM_TEST_ORIGIN_GIT:-}" ]; then
    target_ident=$(fm_role_remote_identity "$FM_TEST_ORIGIN_GIT" "$repo")
  else
    target_ident=$(fm_role_scope_norm "github.com/$PR_OWNER/$PR_REPO")
  fi
  local raw_fetch_urls raw_push_urls raw_fetch raw_push push_rc
  while IFS= read -r remote; do
    [ -n "$remote" ] || continue
    raw_fetch_urls=$(git -C "$repo" config --local --get-all "remote.$remote.url" 2>/dev/null) || continue
    [ "$(printf '%s\n' "$raw_fetch_urls" | awk 'NF{c++} END{print c+0}')" -eq 1 ] || continue
    raw_fetch=$(printf '%s\n' "$raw_fetch_urls" | awk 'NF{print; exit}')

    push_rc=0
    raw_push_urls=$(git -C "$repo" config --local --get-all "remote.$remote.pushurl" 2>/dev/null) || push_rc=$?
    if [ "$push_rc" -ge 2 ]; then
      continue
    elif [ "$push_rc" -eq 0 ]; then
      [ "$(printf '%s\n' "$raw_push_urls" | awk 'NF{c++} END{print c+0}')" -eq 1 ] || continue
      raw_push=$(printf '%s\n' "$raw_push_urls" | awk 'NF{print; exit}')
    else
      raw_push=$raw_fetch
    fi

    fetch_urls=$(git -C "$repo" remote get-url --all "$remote" 2>/dev/null) || continue
    [ "$(printf '%s\n' "$fetch_urls" | awk 'NF{c++} END{print c+0}')" -eq 1 ] || continue
    u_fetch=$(printf '%s\n' "$fetch_urls" | awk 'NF{print; exit}')
    [ "$u_fetch" = "$raw_fetch" ] || continue
    id_fetch=$(fm_role_remote_identity "$u_fetch" "$repo")
    [ "$id_fetch" = "$target_ident" ] || continue

    push_urls=$(git -C "$repo" remote get-url --push --all "$remote" 2>/dev/null) || continue
    [ "$(printf '%s\n' "$push_urls" | awk 'NF{c++} END{print c+0}')" -eq 1 ] || continue
    u_push=$(printf '%s\n' "$push_urls" | awk 'NF{print; exit}')
    [ "$u_push" = "$raw_push" ] || continue
    id_push=$(fm_role_remote_identity "$u_push" "$repo")
    [ "$id_push" = "$target_ident" ] || continue

    eff_urls=$(git -C "$repo" ls-remote --get-url "$remote" 2>/dev/null) || continue
    [ "$(printf '%s\n' "$eff_urls" | awk 'NF{c++} END{print c+0}')" -eq 1 ] || continue
    u_eff=$(printf '%s\n' "$eff_urls" | awk 'NF{print; exit}')
    [ "$u_eff" = "$raw_fetch" ] || continue
    id_eff=$(fm_role_remote_identity "$u_eff" "$repo")
    [ "$id_eff" = "$target_ident" ] || continue

    # Chained URL-rewrite proof: raw_push and raw_fetch must survive ls-remote --get-url
    # literally AND no configured url.*.(insteadOf|pushInsteadOf) across all git config
    # scopes (system/global/local/worktree) may be a string prefix of raw_fetch or raw_push.
    ls_push=$(git -C "$repo" ls-remote --get-url "$raw_push" 2>/dev/null) || continue
    [ "$ls_push" = "$raw_push" ] || continue
    if ! python3 - "$repo" "$raw_fetch" "$raw_push" <<'PY'
import subprocess, sys
repo, raw_fetch, raw_push = sys.argv[1], sys.argv[2], sys.argv[3]
p = subprocess.run(
    ["git", "-C", repo, "config", "--null", "--get-regexp", r"^url\..*\.(insteadof|pushinsteadof)$"],
    capture_output=True,
)
if p.returncode >= 2:
    sys.exit(1)
if p.returncode == 0:
    for rec in p.stdout.split(b"\x00"):
        if not rec or b"\n" not in rec:
            continue
        _, val_b = rec.split(b"\n", 1)
        val = val_b.decode("utf-8", errors="surrogateescape")
        if val and (raw_fetch.startswith(val) or raw_push.startswith(val)):
            sys.exit(1)
sys.exit(0)
PY
    then
      continue
    fi

    FM_STACK_VERIFIED_REMOTE=$remote
    FM_STACK_VERIFIED_PUSH_URL=$raw_push
    return 0
  done < <(git -C "$repo" remote 2>/dev/null)
  printf 'error: no remote in %s has single matching fetch/push URLs free of insteadOf/pushInsteadOf rewrites for %s\n' \
    "$repo" "$target_ident" >&2
  return 1
}

github_list_open_children_for_base() {  # <owner> <repo> <base-branch>
  local q_owner=$1 q_repo=$2 q_base=$3 pages
  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  pages=$(gh api graphql --paginate \
    -f query='query($owner:String!,$repo:String!,$base:String!,$endCursor:String){repository(owner:$owner,name:$repo){pullRequests(states:[OPEN],baseRefName:$base,first:100,after:$endCursor,orderBy:{field:CREATED_AT,direction:ASC}){totalCount pageInfo{hasNextPage endCursor} nodes{id number url headRefName headRefOid baseRefName isCrossRepository headRepositoryOwner{login} headRepository{name}}}}}' \
    -F "owner=$q_owner" -F "repo=$q_repo" -F "base=$q_base" 2>/dev/null) || return 1
  printf '%s' "$pages" | jq -sce '
    if length == 0 or any(.[]; (.errors // [] | length) != 0
        or (.data.repository.pullRequests | type) != "object")
      then error("unreadable pullRequests pages") else . end
    | map(.data.repository.pullRequests) as $pages
    | if any($pages[]; (.nodes | type) != "array"
        or (.totalCount | type) != "number" or .totalCount < 0
        or .totalCount != (.totalCount | floor)
        or (.pageInfo.hasNextPage | type) != "boolean")
        or ($pages | map(.totalCount) | unique | length) != 1
        or $pages[-1].pageInfo.hasNextPage != false
        or any($pages[0:-1][]; .pageInfo.hasNextPage != true
            or (.pageInfo.endCursor | type) != "string" or .pageInfo.endCursor == "")
      then error("incomplete pullRequests pages") else . end
    | [$pages[].nodes[]] as $nodes
    | if ($nodes | length) != $pages[0].totalCount
        or ($nodes | unique_by(.id) | length) != ($nodes | length)
        or any($nodes[];
          (.id | type) != "string" or .id == ""
          or (.number | type) != "number" or .number <= 0 or .number != (.number | floor)
          or (.url | type) != "string" or .url == ""
          or (.headRefName | type) != "string" or .headRefName == ""
          or (.headRefOid | type) != "string" or .headRefOid == ""
          or (.baseRefName | type) != "string" or .baseRefName == ""
          or (.isCrossRepository | type) != "boolean")
      then error("invalid pullRequests nodes") else $nodes end' 2>/dev/null
}

finalize_restacked_child_meta() {  # <child-pr-url> <new-sha>
  local target_url new_sha meta child_id bound child_lock tmp_meta
  target_url=$(fm_role_scope_norm "$1")
  new_sha=$2
  [ -n "$target_url" ] && [ -n "$new_sha" ] || return 0
  [ -d "$STATE" ] || return 0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    child_id=$(basename "$meta" .meta)
    [ "$child_id" != "$ID" ] || continue
    bound=$(awk '/^pr=/ { value = substr($0, 4) } END { print value }' "$meta" 2>/dev/null || true)
    [ "$(fm_role_scope_norm "$bound")" = "$target_url" ] || continue
    child_lock=$(fm_meta_lock_path "$meta") || continue
    fm_lock_acquire_wait "$child_lock" || continue
    if [ ! -e "$STATE/$child_id.backlog-close" ] && [ ! -L "$STATE/$child_id.backlog-close" ] \
      && fm_backlog_worker_meta_valid "$meta" "" "$STATE"; then
      bound=$(awk '/^pr=/ { value = substr($0, 4) } END { print value }' "$meta" 2>/dev/null || true)
      if [ "$(fm_role_scope_norm "$bound")" = "$target_url" ]; then
        tmp_meta=$(umask 077; mktemp "$STATE/.$child_id.meta.restack.XXXXXX" 2>/dev/null || true)
        if [ -n "$tmp_meta" ]; then
          if awk -v head="$new_sha" '
            BEGIN { replaced = 0 }
            /^pr_head=/ { print "pr_head=" head; replaced = 1; next }
            { print }
            END { if (!replaced) print "pr_head=" head }
          ' "$meta" > "$tmp_meta" && chmod 600 "$tmp_meta" && mv -f "$tmp_meta" "$meta"; then
            :
          else
            rm -f -- "$tmp_meta"
          fi
        fi
      fi
    fi
    fm_lock_release "$child_lock" || true
  done
}

github_prepare_stacked_children() {
  local head_owner head_repo head_repo_norm base_repo_norm
  local p1 p2 discovered_json discovered_count=0 has_prior_journal=false
  local project_repo hold_task
  if [ "${merge_enters_queue:-false}" != true ] \
    && ! github_caller_method_is squash \
    && ! github_caller_method_is rebase; then
    return 0
  fi
  if [ -z "${FM_PR_GITHUB_HEAD_REF:-}" ] || [ -z "${FM_PR_GITHUB_HEAD_REPO:-}" ] \
    || { [ "${FM_PR_GITHUB_IS_CROSS_REPO:-}" != true ] && [ "${FM_PR_GITHUB_IS_CROSS_REPO:-}" != false ]; }; then
    echo "error: refusing merge: GitHub PR metadata is missing headRefName, isCrossRepository, or headRepository needed for stacked child discovery" >&2
    return 1
  fi
  head_repo_norm=$(fm_role_scope_norm "$FM_PR_GITHUB_HEAD_REPO")
  base_repo_norm=$(fm_role_scope_norm "$PR_OWNER/$PR_REPO")

  # Fork-parent PR: bind child discovery strictly to the parent PR's head repo
  # via unconditional two-pass GraphQL keyset reads; never query the base repo.
  if [ "$FM_PR_GITHUB_IS_CROSS_REPO" = true ] || [ "$head_repo_norm" != "$base_repo_norm" ]; then
    head_owner=${FM_PR_GITHUB_HEAD_REPO%%/*}
    head_repo=${FM_PR_GITHUB_HEAD_REPO#*/}
    if ! p1=$(github_list_open_children_for_base "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF") \
      || ! p2=$(github_list_open_children_for_base "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF"); then
      printf 'error: refusing merge of fork PR %s: could not enumerate open stacked children in %s/%s for base %s\n' \
        "$URL" "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF" >&2
      return 1
    fi
    if [ "$p1" != "$p2" ]; then
      printf 'error: refusing merge of fork PR %s: open stacked children in %s/%s did not stabilize across quiescence reads\n' \
        "$URL" "$head_owner" "$head_repo" >&2
      return 1
    fi
    if [ "$(printf '%s' "$p1" | jq 'length' 2>/dev/null || echo 1)" -ne 0 ]; then
      printf 'error: refusing merge of fork PR %s: open stacked child PR(s) exist in fork %s/%s targeting %s\n' \
        "$URL" "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF" >&2
      return 1
    fi
    return 0
  fi

  # Same-repository parent PR: unconditional two-pass BFS quiescence proof
  # (including 0-child paths) with at most one third confirmation pass.
  if ! discovered_json=$(python3 - "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" \
      "$FM_PR_GITHUB_HEAD_REF" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" <<'PY'
import json, subprocess, sys

owner, repo, pr_num_s, parent_head_ref, parent_head_sha, parent_base_ref = sys.argv[1:7]
pr_num = int(pr_num_s)
base_repo_lc = f"{owner}/{repo}".lower()

GQL = (
    "query($owner:String!,$repo:String!,$base:String!,$endCursor:String){"
    "repository(owner:$owner,name:$repo){"
    "pullRequests(states:[OPEN],baseRefName:$base,first:100,after:$endCursor,"
    "orderBy:{field:CREATED_AT,direction:ASC}){"
    "totalCount pageInfo{hasNextPage endCursor} "
    "nodes{id number url headRefName headRefOid baseRefName isCrossRepository "
    "headRepositoryOwner{login} headRepository{name}}}}}"
)

def list_open_children(q_base: str) -> list[dict]:
    p = subprocess.run(
        ["gh", "api", "graphql", "--paginate", "-f", f"query={GQL}",
         "-F", f"owner={owner}", "-F", f"repo={repo}", "-F", f"base={q_base}"],
        capture_output=True, text=True,
    )
    if p.returncode != 0:
        raise RuntimeError(f"GraphQL query failed for base {q_base}: {p.stderr.strip()}")
    dec = json.JSONDecoder()
    raw = p.stdout.strip()
    idx = 0
    pages = []
    while idx < len(raw):
        while idx < len(raw) and raw[idx].isspace():
            idx += 1
        if idx >= len(raw):
            break
        obj, end = dec.raw_decode(raw, idx)
        pages.append(obj)
        idx = end
    if not pages:
        raise RuntimeError(f"empty GraphQL response for base {q_base}")
    pr_pages = []
    for pg in pages:
        if not isinstance(pg, dict):
            raise RuntimeError("non-object GraphQL page")
        errs = pg.get("errors")
        if errs:
            raise RuntimeError(f"GraphQL errors: {errs}")
        pr_conn = (((pg.get("data") or {}).get("repository") or {}).get("pullRequests"))
        if not isinstance(pr_conn, dict):
            raise RuntimeError("missing data.repository.pullRequests")
        tc = pr_conn.get("totalCount")
        if not (isinstance(tc, int) and not isinstance(tc, bool) and tc >= 0):
            raise RuntimeError("invalid totalCount")
        pi = pr_conn.get("pageInfo")
        nodes = pr_conn.get("nodes")
        if not isinstance(pi, dict) or not isinstance(pi.get("hasNextPage"), bool) or not isinstance(nodes, list):
            raise RuntimeError("invalid pageInfo or nodes")
        pr_pages.append(pr_conn)
    if len({c["totalCount"] for c in pr_pages}) != 1:
        raise RuntimeError("totalCount shifted mid-pagination")
    if pr_pages[-1]["pageInfo"]["hasNextPage"] is not False:
        raise RuntimeError("final GraphQL page still has hasNextPage=true")
    for c in pr_pages[:-1]:
        if c["pageInfo"]["hasNextPage"] is not True:
            raise RuntimeError("non-final page has hasNextPage=false")
        cur = c["pageInfo"].get("endCursor")
        if not isinstance(cur, str) or not cur:
            raise RuntimeError("non-final page missing endCursor")
    nodes = [n for c in pr_pages for n in c["nodes"]]
    if len(nodes) != pr_pages[0]["totalCount"]:
        raise RuntimeError(f"node count {len(nodes)} != totalCount {pr_pages[0]['totalCount']}")
    seen_ids = set()
    for n in nodes:
        if not isinstance(n, dict):
            raise RuntimeError("non-object PR node")
        nid = n.get("id")
        num = n.get("number")
        if not isinstance(nid, str) or not nid or nid in seen_ids:
            raise RuntimeError("invalid or duplicate PR id")
        seen_ids.add(nid)
        if not (isinstance(num, int) and not isinstance(num, bool) and num > 0):
            raise RuntimeError("invalid PR number")
        for k in ("url", "headRefName", "headRefOid", "baseRefName"):
            if not isinstance(n.get(k), str) or not n[k]:
                raise RuntimeError(f"missing {k} on PR #{num}")
        if not isinstance(n.get("isCrossRepository"), bool):
            raise RuntimeError(f"invalid isCrossRepository on PR #{num}")
    return nodes

def discover_bfs() -> list[dict]:
    queue = [(pr_num, parent_head_ref, parent_head_sha)]
    visited_prs = {pr_num}
    visited_bases = set()
    snaps = []
    while queue:
        p_pr, p_branch, p_sha = queue.pop(0)
        if p_branch in visited_bases:
            continue
        visited_bases.add(p_branch)
        children = list_open_children(p_branch)
        for n in children:
            c_num = n["number"]
            if c_num in visited_prs:
                continue
            visited_prs.add(c_num)
            h_own = (n.get("headRepositoryOwner") or {}).get("login") or ""
            h_rep = (n.get("headRepository") or {}).get("name") or ""
            h_slug = f"{h_own}/{h_rep}".lower() if h_own and h_rep else ""
            cross_repo = bool(n["isCrossRepository"]) or (bool(h_slug) and h_slug != base_repo_lc)
            intended_base = parent_base_ref if p_pr == pr_num else p_branch
            snaps.append({
                "number": c_num,
                "url": n["url"],
                "branch": n["headRefName"],
                "old_sha": n["headRefOid"],
                "parent_pr": p_pr,
                "parent_old_sha": p_sha,
                "expected_old_base": p_branch,
                "intended_base": intended_base,
                "cross_repo": cross_repo,
            })
            if not cross_repo:
                queue.append((c_num, n["headRefName"], n["headRefOid"]))
    snaps.sort(key=lambda s: (s["number"], s["parent_pr"], s["old_sha"], s["expected_old_base"]))
    return snaps

def canonical(snaps: list[dict]) -> list[tuple]:
    return [
        (s["number"], s["branch"], s["old_sha"], s["parent_pr"],
         s["parent_old_sha"], s["expected_old_base"], s["intended_base"], s["cross_repo"])
        for s in snaps
    ]

try:
    p1 = discover_bfs()
    p2 = discover_bfs()
    if canonical(p1) != canonical(p2):
        p3 = discover_bfs()
        if canonical(p2) != canonical(p3):
            print("error: open stacked child PR set did not stabilize across quiescence reads", file=sys.stderr)
            sys.exit(1)
        final = p3
    else:
        final = p2
except Exception as exc:
    print(f"error: failed to enumerate open stacked children: {exc}", file=sys.stderr)
    sys.exit(1)
print(json.dumps(final))
PY
  ); then
    return 1
  fi
  discovered_count=$(printf '%s' "$discovered_json" | jq 'length' 2>/dev/null) || return 1
  if [ -e "$JOURNAL_PATH" ] || [ -L "$JOURNAL_PATH" ]; then
    has_prior_journal=true
  fi

  if [ "${merge_enters_queue:-false}" = true ]; then
    if [ "$discovered_count" -gt 0 ] || [ "$has_prior_journal" = true ]; then
      echo "error: cannot enqueue a parent PR with open stacked children into an asynchronous merge queue" >&2
      return 1
    fi
    return 0
  fi

  if [ "$discovered_count" -eq 0 ] && [ "$has_prior_journal" = false ]; then
    return 0
  fi

  # Resolve persistent primary project clone (never only the ephemeral worktree).
  project_repo=
  if [ "$TASKLESS" = false ] && [ -f "$META" ] && [ ! -L "$META" ]; then
    project_repo=$(awk -F= '$1=="project"{v=substr($0,9)} END{print v}' "$META" 2>/dev/null || true)
  fi
  if [ -z "$project_repo" ] || ! git -C "$project_repo" rev-parse --git-dir >/dev/null 2>&1; then
    project_repo=$FM_ROOT
  fi
  github_verify_stack_remote "$project_repo" || return 1

  hold_task="stacked-pr-$PR_NUMBER"
  if [ "$discovered_count" -gt 0 ]; then
    # Fetch parent head and every discovered descendant head from the verified
    # remote, confirm fetched tips match snapshotted SHAs, probe observed
    # `git merge-tree --write-tree --merge-base`, and pin custody holds BEFORE
    # calling gh pr merge.
    if ! git -C "$project_repo" fetch --no-tags "$FM_STACK_VERIFIED_REMOTE" "refs/pull/$PR_NUMBER/head" >/dev/null 2>&1 \
      || [ "$(git -C "$project_repo" rev-parse FETCH_HEAD 2>/dev/null || true)" != "$FM_PR_MERGE_HEAD" ]; then
      printf 'error: pre-merge custody fetch of parent PR #%s did not match expected head %s\n' \
        "$PR_NUMBER" "$FM_PR_MERGE_HEAD" >&2
      return 1
    fi
    if ! git -C "$project_repo" merge-tree --write-tree --merge-base="$FM_PR_MERGE_HEAD" "$FM_PR_MERGE_HEAD" "$FM_PR_MERGE_HEAD" >/dev/null 2>&1; then
      echo "error: refusing merge with stacked children: git merge-tree --write-tree --merge-base is unavailable on this host's git binary" >&2
      return 1
    fi
    if ! "$SCRIPT_DIR/fm-custody.sh" hold "$project_repo" "$hold_task" "$FM_PR_MERGE_HEAD" >/dev/null 2>&1; then
      printf 'error: failed to pin pre-merge custody hold for parent head %s\n' "$FM_PR_MERGE_HEAD" >&2
      return 1
    fi
    local c_num c_sha fetched_sha
    while IFS=$'\t' read -r c_num c_sha; do
      [ -n "$c_num" ] && [ -n "$c_sha" ] || continue
      if ! git -C "$project_repo" fetch --no-tags "$FM_STACK_VERIFIED_REMOTE" "refs/pull/$c_num/head" >/dev/null 2>&1; then
        printf 'error: pre-merge custody fetch failed for child PR #%s\n' "$c_num" >&2
        return 1
      fi
      fetched_sha=$(git -C "$project_repo" rev-parse FETCH_HEAD 2>/dev/null || true)
      if [ "$fetched_sha" != "$c_sha" ]; then
        printf 'error: child PR #%s fetched tip %s does not match snapshotted head %s; refusing merge\n' \
          "$c_num" "${fetched_sha:-none}" "$c_sha" >&2
        return 1
      fi
      if ! "$SCRIPT_DIR/fm-custody.sh" hold "$project_repo" "$hold_task" "$c_sha" >/dev/null 2>&1; then
        printf 'error: failed to pin pre-merge custody hold for child PR #%s (%s)\n' "$c_num" "$c_sha" >&2
        return 1
      fi
    done < <(printf '%s' "$discovered_json" | jq -r '.[] | "\(.number)\t\(.old_sha)"')
  fi

  # Atomically write/update the append-only restack journal (0600).
  local norm_url
  norm_url=$(fm_role_scope_norm "$URL")
  python3 - "$JOURNAL_PATH" "$ID" "$TASKLESS" "$norm_url" "${FM_PR_MERGE_AUTHORITY:-}" \
    "$project_repo" "$FM_STACK_VERIFIED_REMOTE" "$FM_STACK_VERIFIED_PUSH_URL" \
    "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" "$discovered_json" <<'PY' || return 1
import json, os, sys, tempfile

(jpath, task_id, taskless_s, pr_url, merge_auth, project_repo, v_remote,
 v_push_url, pr_owner, pr_repo, pr_num_s, parent_head, parent_base, disc_s) = sys.argv[1:15]
taskless = (taskless_s == "true")
pr_num = int(pr_num_s)
discovered = json.loads(disc_s)
attempt_key = f"{parent_head}:{parent_base}"

journal = {}
if os.path.isfile(jpath) and not os.path.islink(jpath):
    with open(jpath, "r", encoding="utf-8") as fh:
        journal = json.load(fh)
    if not isinstance(journal, dict):
        raise SystemExit("error: existing stacked restack journal is not a JSON object")

attempts = journal.get("attempts")
if not isinstance(attempts, dict):
    attempts = {}
attempt = attempts.get(attempt_key)
if not isinstance(attempt, dict):
    attempt = {
        "parent_head": parent_head,
        "parent_head_sha": parent_head,
        "target_base": parent_base,
        "descendants": {},
    }
descendants = attempt.get("descendants")
if not isinstance(descendants, dict):
    descendants = {}

for item in discovered:
    key = str(item["number"])
    node = descendants.get(key)
    snap = {
        "old_sha": item["old_sha"],
        "parent_pr": item["parent_pr"],
        "parent_old_sha": item["parent_old_sha"],
        "expected_old_base": item["expected_old_base"],
        "intended_base": item["intended_base"],
        "cross_repo": bool(item["cross_repo"]),
    }
    if not isinstance(node, dict):
        node = {
            "number": item["number"],
            "url": item["url"],
            "branch": item["branch"],
            "status": "pending",
            "known_snapshots": [snap],
            "intended_new_sha": "",
            "restack_base_sha": "",
            "replayed_old_sha": "",
            "active_parent_pr": None,
            "active_expected_old_base": "",
            "active_intended_base": "",
            "new_sha": "",
            "manual_reason": "",
        }
    else:
        node["url"] = item["url"]
        node["branch"] = item["branch"]
        snaps = node.get("known_snapshots")
        if not isinstance(snaps, list):
            snaps = []
        if snap not in snaps:
            snaps.append(snap)
        node["known_snapshots"] = snaps
    descendants[key] = node

attempt["descendants"] = descendants
attempts[attempt_key] = attempt

prev_pm = journal.get("post_merge") if isinstance(journal.get("post_merge"), dict) else {}
post_merge = {
    "outcome_reported": bool(prev_pm.get("outcome_reported", False)),
    "outcome_rc": prev_pm.get("outcome_rc", 0) if (isinstance(prev_pm.get("outcome_rc"), int) and not isinstance(prev_pm.get("outcome_rc"), bool)) else 0,
    "close_items_done": bool(prev_pm.get("close_items_done", taskless)),
    "prune_armed": bool(prev_pm.get("prune_armed", taskless)),
}

out = {
    "schema": "fm-stacked-restack.v1",
    "task_id": task_id,
    "taskless": taskless,
    "pr_url": pr_url,
    "pr_owner": pr_owner,
    "pr_repo": pr_repo,
    "pr_number": pr_num,
    "merge_authority": merge_auth or journal.get("merge_authority", ""),
    "project_repo": project_repo,
    "verified_remote": v_remote,
    "verified_push_url": v_push_url,
    "attempts": attempts,
    "post_merge": post_merge,
}

parent_dir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=parent_dir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(out, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

github_restack_stacked_children() {  # <journal-path> <landed-key> <fresh-base-sha> <project-repo> <verified-remote> <verified-push-url>
  local jpath=$1 landed_key=$2 fresh_base_sha=$3 repo=$4 v_remote=$5 v_push_url=$6
  local hold_task="stacked-pr-$PR_NUMBER"
  local ready_file step_out action f_num f_url f_new_sha f_old_sha

  ready_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-restack-ready.XXXXXX") || return 1
  # Pre-wave live probe for both already-"restacked" and "pending" nodes.
  if ! python3 - "$jpath" "$landed_key" "$fresh_base_sha" "$repo" "$v_remote" "$v_push_url" \
      "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$SCRIPT_DIR/fm-custody.sh" "$hold_task" "$ready_file" <<'PY'
import json, os, subprocess, sys, tempfile

(jpath, landed_key, fresh_base_sha, repo, v_remote, v_push_url,
 pr_owner, pr_repo, pr_num_s, custody_sh, hold_task, ready_file) = sys.argv[1:13]
pr_num = int(pr_num_s)

def atomic_save(path: str, data: dict) -> None:
    pdir = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

def probe_pr(pr_url: str) -> dict | None:
    p = subprocess.run(
        ["gh", "pr", "view", pr_url, "--json", "state,headRefOid,baseRefName,isCrossRepository"],
        capture_output=True, text=True,
    )
    if p.returncode != 0 or not p.stdout.strip():
        return None
    try:
        obj = json.loads(p.stdout)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None

def probe_remote_branch(branch: str) -> str:
    p = subprocess.run(
        ["git", "-C", repo, "ls-remote", "--heads", v_push_url, f"refs/heads/{branch}"],
        capture_output=True, text=True,
    )
    if p.returncode != 0:
        return ""
    for line in p.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1] == f"refs/heads/{branch}":
            return parts[0]
    return ""

def ensure_commit_held(sha: str, branch: str) -> bool:
    if not sha:
        return False
    chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
    if chk.returncode != 0:
        subprocess.run(["git", "-C", repo, "fetch", "--no-tags", v_remote, f"refs/heads/{branch}"], capture_output=True)
        chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
        if chk.returncode != 0:
            subprocess.run(["git", "-C", repo, "fetch", "--no-tags", v_remote, sha], capture_output=True)
            chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
            if chk.returncode != 0:
                return False
    h = subprocess.run([custody_sh, "hold", repo, hold_task, sha], capture_output=True)
    return h.returncode == 0

with open(jpath, "r", encoding="utf-8") as fh:
    journal = json.load(fh)
attempt = journal["attempts"][landed_key]
descendants = attempt["descendants"]
landed_head = attempt.get("parent_head") or attempt.get("parent_head_sha") or landed_key.split(":", 1)[0]

ready_parents = {
    str(pr_num): {"old_sha": landed_head, "new_sha": fresh_base_sha}
}
live_cache = {}
dirty = False

for key in sorted(descendants.keys(), key=lambda k: int(k)):
    node = descendants[key]
    st = node.get("status", "pending")
    if st not in ("restacked", "pending"):
        continue
    pr_info = probe_pr(node["url"])
    live_sha = probe_remote_branch(node["branch"])
    live_state = (pr_info.get("state") or "").upper() if pr_info else ""
    live_base = (pr_info.get("baseRefName") or "") if pr_info else ""
    live_cross = bool(pr_info.get("isCrossRepository")) if pr_info and isinstance(pr_info.get("isCrossRepository"), bool) else False
    live_cache[key] = {
        "state": live_state,
        "base": live_base,
        "cross": live_cross,
        "sha": live_sha,
        "pr_ok": pr_info is not None,
    }
    if st == "restacked":
        new_sha = node.get("new_sha") or ""
        replayed_old = node.get("replayed_old_sha") or ""
        exp_base = node.get("active_intended_base") or ""
        if (pr_info is not None and live_state == "OPEN"
                and live_base == exp_base and live_sha == new_sha
                and new_sha and replayed_old
                and ensure_commit_held(new_sha, node["branch"])):
            ready_parents[key] = {"old_sha": replayed_old, "new_sha": new_sha}
    elif st == "pending":
        if pr_info is not None and live_state != "OPEN":
            node["status"] = "closed"
            dirty = True

if dirty:
    atomic_save(jpath, journal)

with open(ready_file, "w", encoding="utf-8") as fh:
    json.dump({"ready_parents": ready_parents, "live_cache": live_cache}, fh)
PY
  then
    rm -f -- "$ready_file"
    return 1
  fi

  # Dynamic Kahn's topological wave loop: each Python step processes at most one
  # child up to finalize_restacked_child_meta (so bash executes the locked local
  # metadata finalizer before persisting status="restacked"), repeating waves
  # until convergence.
  while :; do
    step_out=$(python3 - "$jpath" "$landed_key" "$repo" "$v_remote" "$v_push_url" \
      "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$SCRIPT_DIR/fm-custody.sh" "$hold_task" "$ready_file" <<'PY'
import json, os, subprocess, sys, tempfile

(jpath, landed_key, repo, v_remote, v_push_url,
 pr_owner, pr_repo, pr_num_s, custody_sh, hold_task, ready_file) = sys.argv[1:12]
pr_num = int(pr_num_s)

def atomic_save(path: str, data: dict) -> None:
    pdir = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

def probe_pr(pr_url: str) -> dict | None:
    p = subprocess.run(
        ["gh", "pr", "view", pr_url, "--json", "state,headRefOid,baseRefName,isCrossRepository"],
        capture_output=True, text=True,
    )
    if p.returncode != 0 or not p.stdout.strip():
        return None
    try:
        obj = json.loads(p.stdout)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None

def ensure_commit_local(sha: str, branch: str, num: int) -> bool:
    if not sha:
        return False
    chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
    if chk.returncode == 0:
        return True
    for ref in (f"refs/pull/{num}/head", f"refs/heads/{branch}", sha):
        subprocess.run(["git", "-C", repo, "fetch", "--no-tags", v_remote, ref], capture_output=True)
        chk = subprocess.run(["git", "-C", repo, "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True)
        if chk.returncode == 0:
            return True
    return False

def hold_commits(*shas: str) -> bool:
    valid = [s for s in shas if s]
    if not valid:
        return True
    p = subprocess.run([custody_sh, "hold", repo, hold_task, *valid], capture_output=True)
    return p.returncode == 0

def checkpoint2_retarget(node: dict, parent_pr: int, expected_old_base: str, intended_base: str) -> tuple[str, str]:
    if parent_pr != pr_num:
        return "ok", ""
    p2 = probe_pr(node["url"])
    if p2 is None:
        return "retry", "Checkpoint 2 gh pr view failed after branch push; retry to complete base retarget"
    live_base2 = p2.get("baseRefName") or ""
    if live_base2 == expected_old_base:
        ed = subprocess.run(
            ["gh", "pr", "edit", str(node["number"]), "--repo", f"{pr_owner}/{pr_repo}", "--base", intended_base],
            capture_output=True, text=True,
        )
        if ed.returncode != 0:
            return "retry", f"gh pr edit --base {intended_base} failed after branch push: {ed.stderr.strip()}"
        return "ok", ""
    if live_base2 == intended_base:
        return "ok", ""
    return "manual", f"Checkpoint 2 detected concurrent base retarget to '{live_base2}' (expected '{expected_old_base}' or '{intended_base}')"

with open(jpath, "r", encoding="utf-8") as fh:
    journal = json.load(fh)
with open(ready_file, "r", encoding="utf-8") as fh:
    rstate = json.load(fh)

attempt = journal["attempts"][landed_key]
descendants = attempt["descendants"]
ready_parents = rstate["ready_parents"]
live_cache = rstate["live_cache"]

def mark_manual(node: dict, reason: str) -> None:
    node["status"] = "manual"
    node["manual_reason"] = reason
    atomic_save(jpath, journal)
    print(f"actionable: stacked-child-restack: {node['url']} ({reason})", file=sys.stderr)

progress = False
for key in sorted(descendants.keys(), key=lambda k: int(k)):
    node = descendants[key]
    if node.get("status") != "pending":
        continue
    lc = live_cache.get(key) or {}
    if not lc.get("pr_ok"):
        mark_manual(node, "live PR metadata unreadable during restack")
        progress = True
        continue
    if lc.get("state") != "OPEN":
        node["status"] = "closed"
        atomic_save(jpath, journal)
        progress = True
        continue
    live_sha = lc.get("sha") or ""
    live_base = lc.get("base") or ""
    live_cross = bool(lc.get("cross"))

    # 1) Crash-after-push completion path.
    intended_sha = node.get("intended_new_sha") or ""
    active_parent = node.get("active_parent_pr")
    if intended_sha and live_sha == intended_sha and active_parent is not None and str(active_parent) in ready_parents:
        if not ensure_commit_local(intended_sha, node["branch"], node["number"]) or not hold_commits(intended_sha):
            mark_manual(node, f"could not fetch or hold already-pushed commit {intended_sha}")
            progress = True
            continue
        st2, err2 = checkpoint2_retarget(
            node, int(active_parent), node.get("active_expected_old_base") or "", node.get("active_intended_base") or ""
        )
        if st2 == "retry":
            print(f"error: {node['url']}: {err2}", file=sys.stderr)
            sys.exit(1)
        if st2 != "ok":
            mark_manual(node, err2)
            progress = True
            continue
        print(f"FINALIZE\t{key}\t{node['url']}\t{intended_sha}\t{node.get('replayed_old_sha') or ''}")
        sys.exit(0)

    # 2) Compatible snapshot matching against ready_parents.
    matches = []
    for snap in node.get("known_snapshots") or []:
        p_key = str(snap.get("parent_pr"))
        if p_key not in ready_parents:
            continue
        if snap.get("old_sha") != live_sha:
            continue
        if live_base not in (snap.get("expected_old_base"), snap.get("intended_base")):
            continue
        if snap.get("parent_old_sha") != ready_parents[p_key]["old_sha"]:
            continue
        matches.append(snap)

    if not matches:
        continue

    distinct_deps = {(m["parent_pr"], m["intended_base"]) for m in matches}
    if len(distinct_deps) > 1:
        mark_manual(node, "ambiguous ready parent snapshots across retries")
        progress = True
        continue

    snap = matches[0]
    p_key = str(snap["parent_pr"])

    # Cross-repository fork child: retarget depth-1 base if needed, never push.
    if snap.get("cross_repo") or live_cross:
        if int(snap["parent_pr"]) == pr_num:
            checkpoint2_retarget(node, int(snap["parent_pr"]), snap["expected_old_base"], snap["intended_base"])
        mark_manual(node, "cross-repository fork child PR requires manual restack")
        progress = True
        continue

    # Same-repository child: pure git plumbing replay.
    if node.get("restack_base_sha") and node.get("replayed_old_sha") == snap["old_sha"]:
        base_for_child = node["restack_base_sha"]
    else:
        base_for_child = ready_parents[p_key]["new_sha"]

    if not ensure_commit_local(snap["parent_old_sha"], snap["expected_old_base"], int(snap["parent_pr"])) \
            or not ensure_commit_local(snap["old_sha"], node["branch"], node["number"]) \
            or not ensure_commit_local(base_for_child, snap["intended_base"], int(snap["parent_pr"])):
        mark_manual(node, "required ancestor or base commit missing locally")
        progress = True
        continue

    anc = subprocess.run(
        ["git", "-C", repo, "merge-base", "--is-ancestor", snap["parent_old_sha"], snap["old_sha"]],
        capture_output=True,
    )
    if anc.returncode != 0:
        mark_manual(node, f"parent tip {snap['parent_old_sha']} is not an ancestor of child tip {snap['old_sha']}")
        progress = True
        continue

    rev = subprocess.run(
        ["git", "-C", repo, "rev-list", "--reverse", f"{snap['parent_old_sha']}..{snap['old_sha']}"],
        capture_output=True, text=True,
    )
    delta = [ln.strip() for ln in rev.stdout.splitlines() if ln.strip()]
    if rev.returncode != 0 or not delta:
        mark_manual(node, "no linear delta commits found beyond parent tip")
        progress = True
        continue

    cfg_un = subprocess.run(["git", "-C", repo, "config", "user.name"], capture_output=True, text=True).stdout.strip()
    cfg_ue = subprocess.run(["git", "-C", repo, "config", "user.email"], capture_output=True, text=True).stdout.strip()
    cur = base_for_child
    replay_err = ""
    for c in delta:
        pp = subprocess.run(["git", "-C", repo, "rev-list", "--parents", "-n", "1", c], capture_output=True, text=True)
        toks = pp.stdout.strip().split()
        if pp.returncode != 0 or len(toks) != 2:
            replay_err = f"non-linear or merge commit {c} cannot be auto-replayed"
            break
        p1 = toks[1]
        mt = subprocess.run(
            ["git", "-C", repo, "merge-tree", "--write-tree", f"--merge-base={p1}", cur, c],
            capture_output=True, text=True,
        )
        if mt.returncode != 0:
            replay_err = f"semantic conflict replaying commit {c}"
            break
        new_tree = mt.stdout.splitlines()[0].strip() if mt.stdout.splitlines() else ""
        if not new_tree:
            replay_err = f"merge-tree returned empty tree for commit {c}"
            break
        meta_p = subprocess.run(
            ["git", "-C", repo, "log", "-1", "--format=%an%x00%ae%x00%aI", c],
            capture_output=True, text=True,
        )
        msg_p = subprocess.run(["git", "-C", repo, "log", "-1", "--format=%B", c], capture_output=True)
        if meta_p.returncode != 0 or msg_p.returncode != 0:
            replay_err = f"could not read commit metadata for {c}"
            break
        an, ae, ad = (meta_p.stdout.split("\x00") + ["", "", ""])[:3]
        cenv = os.environ.copy()
        cenv["GIT_AUTHOR_NAME"] = an
        cenv["GIT_AUTHOR_EMAIL"] = ae
        cenv["GIT_AUTHOR_DATE"] = ad
        cenv["GIT_COMMITTER_NAME"] = cfg_un or an or "Firstmate Restack"
        cenv["GIT_COMMITTER_EMAIL"] = cfg_ue or ae or "restack@firstmate.invalid"
        ct = subprocess.run(
            ["git", "-C", repo, "commit-tree", new_tree, "-p", cur],
            input=msg_p.stdout, capture_output=True, env=cenv,
        )
        if ct.returncode != 0 or not ct.stdout.strip():
            replay_err = f"git commit-tree failed for {c}"
            break
        cur = ct.stdout.decode("utf-8").strip()

    if replay_err:
        mark_manual(node, replay_err)
        progress = True
        continue

    if not hold_commits(cur, base_for_child):
        mark_manual(node, f"failed to pin custody hold for restacked tip {cur}")
        progress = True
        continue

    # Write-ahead persist intended_new_sha and restack_base_sha BEFORE push.
    node["intended_new_sha"] = cur
    node["restack_base_sha"] = base_for_child
    node["replayed_old_sha"] = snap["old_sha"]
    node["active_parent_pr"] = int(snap["parent_pr"])
    node["active_expected_old_base"] = snap["expected_old_base"]
    node["active_intended_base"] = snap["intended_base"]
    atomic_save(jpath, journal)

    # Checkpoint 1: re-verify live PR state & base immediately before push.
    p1 = probe_pr(node["url"])
    if (p1 is None or (p1.get("state") or "").upper() != "OPEN"
            or bool(p1.get("isCrossRepository"))
            or (p1.get("baseRefName") or "") not in (snap["expected_old_base"], snap["intended_base"])):
        mark_manual(node, "Checkpoint 1 detected concurrent PR state or base change before push")
        progress = True
        continue

    push = subprocess.run(
        ["git", "-C", repo, "push", v_push_url,
         f"{cur}:refs/heads/{node['branch']}",
         f"--force-with-lease=refs/heads/{node['branch']}:{snap['old_sha']}"],
        capture_output=True, text=True,
    )
    if push.returncode != 0:
        mark_manual(node, f"git push --force-with-lease failed: {push.stderr.strip()}")
        progress = True
        continue

    # Checkpoint 2: re-verify base immediately before depth-1 gh pr edit.
    st2, err2 = checkpoint2_retarget(node, int(snap["parent_pr"]), snap["expected_old_base"], snap["intended_base"])
    if st2 == "retry":
        print(f"error: {node['url']}: {err2}", file=sys.stderr)
        sys.exit(1)
    if st2 != "ok":
        mark_manual(node, err2)
        progress = True
        continue

    print(f"FINALIZE\t{key}\t{node['url']}\t{cur}\t{snap['old_sha']}")
    sys.exit(0)

if progress:
    print("CONTINUE")
    sys.exit(0)

# Zero progress in a full wave: every remaining pending node settles to manual.
for key in sorted(descendants.keys(), key=lambda k: int(k)):
    node = descendants[key]
    if node.get("status") == "pending":
        mark_manual(node, "no ready parent snapshot matched live child state (concurrent push, moved parent, retarget, or cycle)")
print("DONE")
PY
    ) || {
      rm -f -- "$ready_file"
      return 1
    }
    action=${step_out%%$'\t'*}
    case "$action" in
      FINALIZE)
        IFS=$'\t' read -r _ f_num f_url f_new_sha f_old_sha <<EOF
$step_out
EOF
        finalize_restacked_child_meta "$f_url" "$f_new_sha"
        python3 - "$jpath" "$landed_key" "$ready_file" "$f_num" "$f_new_sha" "$f_old_sha" <<'PY' || { rm -f -- "$ready_file"; return 1; }
import json, os, sys, tempfile
jpath, landed_key, ready_file, key, new_sha, old_sha = sys.argv[1:7]
with open(jpath, "r", encoding="utf-8") as fh:
    journal = json.load(fh)
node = journal["attempts"][landed_key]["descendants"][key]
node["status"] = "restacked"
node["new_sha"] = new_sha
pdir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(journal, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
with open(ready_file, "r", encoding="utf-8") as fh:
    rstate = json.load(fh)
rstate["ready_parents"][key] = {"old_sha": old_sha, "new_sha": new_sha}
with open(ready_file, "w", encoding="utf-8") as fh:
    json.dump(rstate, fh)
PY
        ;;
      CONTINUE)
        continue
        ;;
      DONE)
        break
        ;;
      *)
        rm -f -- "$ready_file"
        return 1
        ;;
    esac
  done
  rm -f -- "$ready_file"
  return 0
}

github_complete_restack_post_merge() {  # <journal-path> <landed-key>
  local jpath=$1 landed_key=$2 pm_state outcome_reported close_done pending_count saved_outcome_rc
  local close_mode=() close_call=() close_rc=0 prune_ready=true meta_kind meta_pr

  pm_state=$(python3 - "$jpath" "$landed_key" <<'PY'
import json, sys
jpath, landed_key = sys.argv[1:3]
with open(jpath, "r", encoding="utf-8") as fh:
    j = json.load(fh)
pm = j.get("post_merge") or {}
attempts = j.get("attempts") or {}
if landed_key and landed_key in attempts:
    desc = (attempts[landed_key] or {}).get("descendants") or {}
    pending = sum(1 for n in desc.values() if isinstance(n, dict) and n.get("status") == "pending")
else:
    pending = sum(
        1
        for a in attempts.values() if isinstance(a, dict)
        for n in ((a.get("descendants") or {}).values())
        if isinstance(n, dict) and n.get("status") == "pending"
    )
orc = pm.get("outcome_rc", 0)
if not (isinstance(orc, int) and not isinstance(orc, bool)):
    orc = 0
print(f"{'true' if pm.get('outcome_reported') else 'false'}\t{'true' if pm.get('close_items_done') else 'false'}\t{pending}\t{orc}")
PY
  ) || return 1
  IFS=$'\t' read -r outcome_reported close_done pending_count saved_outcome_rc <<EOF
$pm_state
EOF
  outcome_rc=$saved_outcome_rc

  if [ "$outcome_reported" != true ]; then
    if fm_pr_poll_merge_already_notified "$STATE" "$ID" "$PROVIDER" "$PR_HOST" "$PR_PATH" "$PR_NUMBER"; then
      outcome_rc=0
    else
      report_merge_outcome
    fi
    python3 - "$jpath" "$outcome_rc" <<'PY' || return 1
import json, os, sys, tempfile
jpath, orc = sys.argv[1], int(sys.argv[2])
with open(jpath, "r", encoding="utf-8") as fh:
    j = json.load(fh)
j.setdefault("post_merge", {})["outcome_reported"] = True
j["post_merge"]["outcome_rc"] = orc
pdir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(j, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
    outcome_reported=true
  fi

  if [ "$close_done" != true ]; then
    if [ "$TASKLESS" = false ]; then
      close_mode=()
      [ "$outcome_rc" -eq 0 ] || close_mode=(--not-recorded)
      close_call=("$SCRIPT_DIR/fm-pr-close-items.sh" ${close_mode[@]+"${close_mode[@]}"} "$ID" "$URL")
      close_rc=0
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" ${close_call[@]+"${close_call[@]}"} </dev/null || close_rc=$?

      case "$close_rc" in
        0|3) ;;
        *) printf 'actionable: the merge of %s stands, but its close step failed with status %s, so the backlog items it names may be left open; retry: %s\n' \
             "$URL" "$close_rc" "${close_call[*]}" >&2 ;;
      esac
    fi
    python3 - "$jpath" <<'PY' || return 1
import json, os, sys, tempfile
jpath = sys.argv[1]
with open(jpath, "r", encoding="utf-8") as fh:
    j = json.load(fh)
j.setdefault("post_merge", {})["close_items_done"] = True
pdir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(j, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
    close_done=true
  fi

  if [ "$pending_count" -eq 0 ] && [ "$outcome_reported" = true ] && [ "$close_done" = true ]; then
    # Two-phase durable prune arming: arm WITHOUT --run while journal is still
    # open, verify .merge-prune when eligible, unlink journal, release control
    # lock, then launch detached fm-merge-prune.sh run --now.
    if [ "$TASKLESS" = false ] && [ "${FM_MERGE_PRUNE:-1}" != 0 ]; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
        "$SCRIPT_DIR/fm-merge-prune.sh" arm "$ID" </dev/null >/dev/null 2>&1 || true
      if [ -f "$META" ] && [ ! -L "$META" ]; then
        meta_kind=$(awk -F= '$1=="kind"{v=$2} END{print v}' "$META" 2>/dev/null || true)
        meta_pr=$(awk '/^pr=/{v=substr($0,4)} END{print v}' "$META" 2>/dev/null || true)
        if [ "${meta_kind:-ship}" = ship ] \
          && [ "$(fm_role_scope_norm "$meta_pr")" = "$(fm_role_scope_norm "$URL")" ]; then
          if [ ! -f "$STATE/$ID.merge-prune" ] || [ -L "$STATE/$ID.merge-prune" ]; then
            prune_ready=false
          fi
        fi
      fi
    fi
    if [ "$prune_ready" = true ]; then
      python3 - "$jpath" <<'PY' || return 1
import json, os, sys, tempfile
jpath = sys.argv[1]
with open(jpath, "r", encoding="utf-8") as fh:
    j = json.load(fh)
j.setdefault("post_merge", {})["prune_armed"] = True
pdir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(j, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
      rm -f -- "$jpath"
      if [ -n "$MERGE_CONTROL_LOCK" ]; then
        fm_lock_release "$MERGE_CONTROL_LOCK" || true
        MERGE_CONTROL_LOCK=
      fi
      if [ "$TASKLESS" = false ] && [ "${FM_MERGE_PRUNE:-1}" != 0 ] \
        && [ -f "$STATE/$ID.merge-prune" ] && [ ! -L "$STATE/$ID.merge-prune" ]; then
        FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
          "$SCRIPT_DIR/fm-merge-prune.sh" run "$ID" --now </dev/null >/dev/null 2>&1 &
      fi
    fi
  fi
}

github_finish_merged_journal() {  # <live-head> <live-base> [<merge-commit-oid>]
  local live_head=$1 live_base=$2 merge_commit=${3:-} landed_key
  local j_repo j_auth fresh_base has_attempt=false
  landed_key="${live_head}:${live_base}"
  j_repo=$(jq -r '.project_repo // ""' "$JOURNAL_PATH" 2>/dev/null || true)
  j_auth=$(jq -r '.merge_authority // ""' "$JOURNAL_PATH" 2>/dev/null || true)
  [ -z "$j_auth" ] || FM_PR_MERGE_AUTHORITY=${FM_PR_MERGE_AUTHORITY:-$j_auth}
  if [ -z "$j_repo" ] || ! git -C "$j_repo" rev-parse --git-dir >/dev/null 2>&1; then
    j_repo=$FM_ROOT
  fi
  github_verify_stack_remote "$j_repo" || return 1
  if jq -e --arg k "$landed_key" '(.attempts | type) == "object" and (.attempts | has($k))' "$JOURNAL_PATH" >/dev/null 2>&1; then
    has_attempt=true
  fi
  if [ "$has_attempt" = true ]; then
    if ! git -C "$j_repo" fetch --no-tags "$FM_STACK_VERIFIED_REMOTE" "refs/heads/$live_base" >/dev/null 2>&1; then
      printf 'error: failed to fetch landed target base refs/heads/%s from %s during restack\n' "$live_base" "$FM_STACK_VERIFIED_REMOTE" >&2
      return 1
    fi
    fresh_base=$(git -C "$j_repo" rev-parse FETCH_HEAD 2>/dev/null || true)
    [ -n "$fresh_base" ] || return 1
    if [ -n "$merge_commit" ] && [ "$merge_commit" != null ]; then
      if ! git -C "$j_repo" merge-base --is-ancestor "$merge_commit" "$fresh_base" 2>/dev/null; then
        printf 'error: fetched base %s (%s) does not contain landed merge commit %s\n' "$live_base" "$fresh_base" "$merge_commit" >&2
        return 1
      fi
    fi
    github_restack_stacked_children "$JOURNAL_PATH" "$landed_key" "$fresh_base" \
      "$j_repo" "$FM_STACK_VERIFIED_REMOTE" "$FM_STACK_VERIFIED_PUSH_URL" || return 1
  else
    # Out-of-band parent retarget landed against an unrecorded (head, base):
    # mark all pending descendants across all recorded attempts manual without
    # retargeting or pushing any child; retain all refs/fm/custody/ holds.
    python3 - "$JOURNAL_PATH" "$live_head" "$live_base" <<'PY' || return 1
import json, os, sys, tempfile
jpath, lhead, lbase = sys.argv[1:4]
reason = f"parent PR merged into {lbase} without a matching ({lhead}, {lbase}) snapshot"
with open(jpath, "r", encoding="utf-8") as fh:
    j = json.load(fh)
for att in (j.get("attempts") or {}).values():
    if not isinstance(att, dict):
        continue
    for node in (att.get("descendants") or {}).values():
        if isinstance(node, dict) and node.get("status") == "pending":
            node["status"] = "manual"
            node["manual_reason"] = reason
            print(f"actionable: stacked-child-restack: {node.get('url', '')} ({reason})", file=sys.stderr)
pdir = os.path.dirname(os.path.abspath(jpath))
fd, tmp = tempfile.mkstemp(prefix=".stacked-restack.tmp.", dir=pdir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(j, fh, indent=2, sort_keys=True)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, jpath)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
  fi
  github_complete_restack_post_merge "$JOURNAL_PATH" "$landed_key" || return 1
}

github_recover_stacked_journal() {
  [ "$PROVIDER" = github ] || return 0
  local live_json live_state live_merged_at live_head live_base live_mc meta_pr
  if [ ! -e "$JOURNAL_PATH" ] && [ ! -L "$JOURNAL_PATH" ]; then
    # Pending-prune replay when journal was already unlinked after completion.
    if [ "$TASKLESS" = false ] && [ -f "$STATE/$ID.merge-prune" ] && [ ! -L "$STATE/$ID.merge-prune" ] \
      && [ -f "$META" ] && [ ! -L "$META" ]; then
      meta_pr=$(awk '/^pr=/{v=substr($0,4)} END{print v}' "$META" 2>/dev/null || true)
      if [ "$(fm_role_scope_norm "$meta_pr")" = "$(fm_role_scope_norm "$URL")" ]; then
        if live_json=$(gh pr view "$URL" --json state,mergedAt 2>/dev/null) \
          && printf '%s' "$live_json" | jq -e 'type == "object" and ((.state // "" | ascii_upcase) == "MERGED") and (.mergedAt != null and .mergedAt != "")' >/dev/null 2>&1; then
          if [ -n "$MERGE_CONTROL_LOCK" ]; then
            fm_lock_release "$MERGE_CONTROL_LOCK" || true
            MERGE_CONTROL_LOCK=
          fi
          FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
            "$SCRIPT_DIR/fm-merge-prune.sh" run "$ID" --now </dev/null >/dev/null 2>&1 &
          exit 0
        fi
      fi
    fi
    return 0
  fi

  if [ -L "$JOURNAL_PATH" ] || [ ! -f "$JOURNAL_PATH" ] || [ ! -r "$JOURNAL_PATH" ]; then
    printf 'error: stacked restack journal at %s is unsafe or unreadable\n' "$JOURNAL_PATH" >&2
    exit 1
  fi
  if ! live_json=$(gh pr view "$URL" --json state,mergedAt,headRefOid,baseRefName,mergeCommit 2>/dev/null) \
    || [ -z "$live_json" ]; then
    printf 'error: could not read live GitHub state for %s while recovering stacked restack journal %s\n' "$URL" "$JOURNAL_PATH" >&2
    exit 1
  fi
  if ! live_fields=$(printf '%s' "$live_json" | jq -er '
      if type == "object" and (.state | type) == "string" then
        ((.state | ascii_upcase) + "\t"
         + (if .mergedAt != null then (.mergedAt | tostring) else "" end) + "\t"
         + ((.headRefOid // "") | tostring) + "\t"
         + ((.baseRefName // "") | tostring) + "\t"
         + ((.mergeCommit.oid // "") | tostring))
      else
        error("invalid live PR state")
      end' 2>/dev/null); then
    printf 'error: unreadable live GitHub state for %s while recovering stacked restack journal\n' "$URL" >&2
    exit 1
  fi
  IFS=$'\t' read -r live_state live_merged_at live_head live_base live_mc <<EOF
$live_fields
EOF
  if [ "$live_state" = MERGED ] && [ -n "$live_merged_at" ]; then
    if [ -z "$live_head" ] || [ -z "$live_base" ]; then
      printf 'error: merged PR %s missing headRefOid or baseRefName during journal recovery\n' "$URL" >&2
      exit 1
    fi
    github_finish_merged_journal "$live_head" "$live_base" "$live_mc" || exit 1
    exit "${outcome_rc:-0}"
  elif [ "$live_state" = CLOSED ] && [ -z "$live_merged_at" ]; then
    rm -f -- "$JOURNAL_PATH"
    return 0
  elif [ "$live_state" = OPEN ]; then
    if [ "$JOURNAL_META_RECOVERY" = true ]; then
      echo "error: task metadata is unavailable" >&2
      exit 1
    fi
    return 0
  else
    printf 'error: unexpected live state "%s" for %s during journal recovery\n' "$live_state" "$URL" >&2
    exit 1
  fi
}

github_recover_stacked_journal

# Record before either forge call. This arms the merge poll without claiming a
# landed outcome, so even a provider read failure after a real merge cannot
# leave teardown without the PR identity it needs to verify the result. A
# taskless landing has no task record to bind or poll, so it records neither.
away_status=0
require_current_away_authority || away_status=$?
[ "$away_status" -eq 0 ] || exit "$away_status"
if [ "$TASKLESS" = false ]; then
  require_recorded_pr_identity || exit 1
  record_pr_metadata || exit 1
fi
require_released_captain_hold || exit 1

# Accepted confused-agent-grade limitation, as in bin/fm-lease-lib.sh, not an
# oversight: if this lock-owning shell dies while its gh or glab child lives,
# stale-owner recovery can release the record for archive or replacement and
# the orphaned forge child can still merge on the lapsed away authority.
case "$PROVIDER" in
  github)
    merge_output=
    merge_args=()
    if ! caller_has_merge_method "$@"; then
      merge_args=(--squash)
    fi
    FM_PR_GITHUB_CALLER_METHOD=$(caller_merge_method "$@")
    # Retry UNKNOWN, unreadable sources, and isolated missing-check visibility
    # within the same bounded wait, re-reading every condition on each attempt.
    # Only the final attempt's diagnostics are authoritative: an incomplete
    # source or a context that appears on retry must not be reported as missing.
    # The delay is capped at 0-10 seconds so the wait stays short under the lock.
    MERGE_VERIFY_LOG=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-verify.XXXXXX") || {
      echo "error: could not prepare GitHub pre-merge verification diagnostics" >&2
      exit 1
    }
    mergeable_retry_delay=${FM_PR_GITHUB_MERGEABLE_RETRY_DELAY:-3}
    case "$mergeable_retry_delay" in
      [0-9] | 10) ;;
      *) mergeable_retry_delay=3 ;;
    esac
    mergeable_attempt=1
    while :; do
      mergeable_status=0
      github_verify_mergeable 2>"$MERGE_VERIFY_LOG" || mergeable_status=$?
      if [ "$mergeable_status" -eq 0 ]; then
        break
      fi
      if { [ "$mergeable_status" -ne 3 ] && [ "$mergeable_status" -ne 4 ]; } \
        || [ "$mergeable_attempt" -ge 5 ]; then
        break
      fi
      sleep "$mergeable_retry_delay"
      mergeable_attempt=$((mergeable_attempt + 1))
    done
    # One deny event per merge rule that refused, after the retries settle it;
    # allow events wait for the last reads immediately before the merge. The
    # writer always exits 0 and never sits in a condition, so telemetry cannot
    # change what this merge does.
    if [ "$FM_PR_CHECKS_BLOCKED" = true ]; then
      "$SCRIPT_DIR/fm-guard-event.sh" merge-checks-green deny --rule checks-green --task "$ID" --head "$FM_PR_GUARD_HEAD" --base "$FM_PR_GUARD_BASE" --source-ok true --elapsed-ms 0 2>/dev/null || true
    fi
    if [ "$FM_PR_REQUIRED_BLOCKED" = true ]; then
      "$SCRIPT_DIR/fm-guard-event.sh" merge-required-reported deny --rule required-reported --task "$ID" --head "$FM_PR_GUARD_HEAD" --base "$FM_PR_GUARD_BASE" --source-ok true --elapsed-ms 0 2>/dev/null || true
    fi
    cat "$MERGE_VERIFY_LOG" >&2
    rm -f "$MERGE_VERIFY_LOG"
    MERGE_VERIFY_LOG=
    if [ "$mergeable_status" -ne 0 ]; then
      if [ "$mergeable_status" -eq 3 ]; then
        printf 'error: mergeability for %s is still being computed by GitHub; retry shortly\n' "$URL" >&2
      fi
      exit 1
    fi
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    refuse_github_queue_while_away || exit 2
    refuse_taskless_async_merge || exit 1
    merge_status=0
    if [ "$REPAIR_LANE" = true ]; then
      require_enforcement_plane_scope || exit 1
      verify_repair_lane_ready || exit 1
    else
      rev_status=0
      require_recorded_review || rev_status=$?
      [ "$rev_status" -eq 0 ] || exit "$rev_status"
      require_enforcement_plane_scope || exit 1
    fi
    require_v3_evidence_receipt || exit 1
    # Off a merge queue, --auto lands now only in a state where gh merges at
    # once; in any other state GitHub arms auto-merge, which lands later,
    # outside this run's hold, away-authority and outcome checks.
    merge_enters_queue=false
    ! github_merge_enters_queue "$FM_PR_GITHUB_BASE" || merge_enters_queue=true
    if [ "$merge_enters_queue" = false ] && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
      merge_state=$(gh pr view "$URL" --json mergeStateStatus 2>/dev/null \
        | jq -er '.mergeStateStatus | select(type == "string" and . != "")' 2>/dev/null) || merge_state=
      case "$merge_state" in
        CLEAN|HAS_HOOKS|UNSTABLE)
          "$SCRIPT_DIR/fm-guard-event.sh" merge-auto-not-armed allow --rule auto-not-armed --task "$ID" --head "${FM_PR_MERGE_HEAD:-}" --base "${FM_PR_GITHUB_BASE:-}" --cleared-by retry 2>/dev/null || true
          ;;
        *)
          "$SCRIPT_DIR/fm-guard-event.sh" merge-auto-not-armed deny --rule auto-not-armed --task "$ID" --head "${FM_PR_MERGE_HEAD:-}" --base "${FM_PR_GITHUB_BASE:-}" --source-ok "$([ -n "$merge_state" ] && echo true || echo false)" --elapsed-ms 0 2>/dev/null || true
          printf 'error: refusing to merge %s: --auto on base branch %s, which has no proven merge queue, needs mergeStateStatus CLEAN, HAS_HOOKS or UNSTABLE, where GitHub merges at once, but it is %s, so GitHub would arm auto-merge instead, and that lands later outside this run'"'"'s checks; clear what holds the pull request, then re-run this merge: %s %s %s\n' \
            "$URL" "$FM_PR_GITHUB_BASE" "${merge_state:-unreadable}" "$0" "$ID" "$URL" >&2
          exit 1
          ;;
      esac
    fi
    if [ "$FM_PR_WAIVED_RED" = true ]; then
      "$SCRIPT_DIR/fm-guard-event.sh" merge-checks-green bypass --rule checks-green --task "$ID" --override --cleared-by allow-red 2>/dev/null || true
    else
      "$SCRIPT_DIR/fm-guard-event.sh" merge-checks-green allow --rule checks-green --task "$ID" --head "${FM_PR_MERGE_HEAD:-}" --base "${FM_PR_GITHUB_BASE:-}" --cleared-by retry 2>/dev/null || true
    fi
    if [ "$FM_PR_WAIVED_MISSING" = true ]; then
      "$SCRIPT_DIR/fm-guard-event.sh" merge-required-reported bypass --rule required-reported --task "$ID" --override --cleared-by allow-missing 2>/dev/null || true
    else
      "$SCRIPT_DIR/fm-guard-event.sh" merge-required-reported allow --rule required-reported --task "$ID" --head "${FM_PR_MERGE_HEAD:-}" --base "${FM_PR_GITHUB_BASE:-}" --cleared-by retry 2>/dev/null || true
    fi
    record_attended_override "$@"
    [ "$TASKLESS" = false ] || refuse_taskless_bound_pr
    github_prepare_stacked_children || exit 1
    merge_output=$(gh pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" \
      --match-head-commit "$FM_PR_MERGE_HEAD" \
      "${merge_args[@]+"${merge_args[@]}"}" "$@" 2>&1) || merge_status=$?
    if [ "$merge_status" -eq 0 ]; then
      FM_PR_GITHUB_MERGE_ACCEPTED=true
      persist_accepted_merge_authority || exit 1
      fm_afk_contract_lock_release || true
      if [ ! -f "$JOURNAL_PATH" ]; then
        fm_lock_release "$MERGE_CONTROL_LOCK" || true
        MERGE_CONTROL_LOCK=
      fi
    else
      fm_afk_contract_lock_release || true
      if [ ! -f "$JOURNAL_PATH" ]; then
        fm_lock_release "$MERGE_CONTROL_LOCK" || true
        MERGE_CONTROL_LOCK=
      fi
      [ -z "$merge_output" ] || printf '%s\n' "$merge_output" >&2
      outcome_landed=false
      if github_read_outcome; then
        if [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ]; then
          github_report_unmerged_outcome
        else
          outcome_landed=true
          printf 'actionable: the merge command for %s failed, but the pull request reads back as state=%s, merged=%s, isInMergeQueue=%s\n' \
            "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
          if [ "$FM_PR_GITHUB_MERGED" = true ] && [ -f "$JOURNAL_PATH" ]; then
            FM_PR_MERGE_AUTHORITY=external
            delayed_json=$(gh pr view "$URL" --json state,mergedAt,headRefOid,baseRefName,mergeCommit 2>/dev/null || true)
            delayed_head=$(printf '%s' "$delayed_json" | jq -r '.headRefOid // ""' 2>/dev/null || true)
            delayed_base=$(printf '%s' "$delayed_json" | jq -r '.baseRefName // ""' 2>/dev/null || true)
            delayed_mc=$(printf '%s' "$delayed_json" | jq -r '.mergeCommit.oid // ""' 2>/dev/null || true)
            [ -n "$delayed_head" ] || delayed_head=$FM_PR_MERGE_HEAD
            [ -n "$delayed_base" ] || delayed_base=$FM_PR_GITHUB_BASE
            github_finish_merged_journal "$delayed_head" "$delayed_base" "$delayed_mc" || exit 1
            exit "$merge_status"
          elif [ "$TASKLESS" = true ] && [ "$FM_PR_GITHUB_MERGED" = true ]; then
            FM_PR_MERGE_AUTHORITY=external
            report_merge_outcome
          else
            report_taskless_outcome_unrecorded
          fi
        fi
      else
        report_taskless_outcome_unrecorded
      fi
      if [ "$outcome_landed" = false ] && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] \
        && [ "$merge_enters_queue" = false ]; then
        github_disarm_auto_merge
      fi
      exit "$merge_status"
    fi
    if ! github_read_outcome; then
      github_report_forge_output "$merge_output"
      report_taskless_outcome_unrecorded
      if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] && [ "$merge_enters_queue" = false ]; then
        github_disarm_auto_merge
      fi
      exit 1
    fi
    if [ "$FM_PR_GITHUB_MERGED" = true ]; then
      printf 'verified: %s is merged (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
      if [ -f "$JOURNAL_PATH" ]; then
        post_json=$(gh pr view "$URL" --json state,mergedAt,headRefOid,baseRefName,mergeCommit 2>/dev/null || true)
        post_head=$(printf '%s' "$post_json" | jq -r '.headRefOid // ""' 2>/dev/null || true)
        post_base=$(printf '%s' "$post_json" | jq -r '.baseRefName // ""' 2>/dev/null || true)
        post_mc=$(printf '%s' "$post_json" | jq -r '.mergeCommit.oid // ""' 2>/dev/null || true)
        [ -n "$post_head" ] || post_head=$FM_PR_MERGE_HEAD
        [ -n "$post_base" ] || post_base=$FM_PR_GITHUB_BASE
        github_finish_merged_journal "$post_head" "$post_base" "$post_mc" || exit 1
        exit "${outcome_rc:-0}"
      fi
    elif [ "$FM_PR_GITHUB_QUEUED" = true ]; then
      printf 'verified: %s is queued (state=%s, merged=%s, isInMergeQueue=%s)\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
      report_taskless_outcome_unrecorded
      [ "$TASKLESS" = false ] || exit 1
      exit 0
    else
      github_report_forge_output "$merge_output"
      github_report_unmerged_outcome
      if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] && [ "$merge_enters_queue" = false ]; then
        github_disarm_auto_merge
      fi
      exit 1
    fi
    ;;
  gitlab)
    gitlab_verify_mergeable || exit 1
    # --sha binds the merge to the head this run verified, so a push that lands
    # in between is refused by GitLab instead of merged unverified. --yes only
    # skips the interactive confirmation, which no supervised run can answer;
    # the conditions above are what authorize the merge.
    # The away record is locked first, so this last presence and authority read
    # and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    merge_status=0
    gitlab_merge_args=()
    if [ "$FM_PR_AWAY_POSTURE" = true ]; then
      gitlab_merge_args=(--auto-merge=false)
    fi
    rev_status=0
    require_recorded_review || rev_status=$?
    [ "$rev_status" -eq 0 ] || exit "$rev_status"
    require_enforcement_plane_scope || exit 1
    require_v3_evidence_receipt || exit 1
    record_attended_override "$@"
    GITLAB_HOST="$FM_PR_HOST" glab mr merge "$PR_NUMBER" -R "$PROJECT_URL" \
      --sha "$FM_PR_MERGE_HEAD" --yes "$@" "${gitlab_merge_args[@]+"${gitlab_merge_args[@]}"}" || merge_status=$?
    if [ "$merge_status" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      exit "$merge_status"
    fi
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    gitlab_confirm_rc=0
    gitlab_confirm_merged || gitlab_confirm_rc=$?
    [ "$gitlab_confirm_rc" -eq 0 ] || exit 0
    ;;
  forgejo)
    forgejo_reject_unsupported_args "$@" || exit 1
    forgejo_method=$(caller_merge_method "$@")
    [ -n "$forgejo_method" ] || forgejo_method=$(forgejo_default_merge_style) || exit 1
    forgejo_verify_mergeable || exit 1
    # The away record is locked first, so this last presence and authority
    # read and the forge command below share one live-owner critical section.
    hold_away_record_for_merge || exit 1
    away_status=0
    require_current_away_authority || away_status=$?
    [ "$away_status" -eq 0 ] || exit "$away_status"
    # head_commit_id binds the merge to the head this run verified: Forgejo's
    # REST API rejects a mismatched value with "head out of date" (verified
    # against a real instance), matching --match-head-commit/--sha above. tea
    # exposes no such flag on its own merge subcommand, so the API is called
    # directly through "tea api" instead.
    rev_status=0
    require_recorded_review || rev_status=$?
    [ "$rev_status" -eq 0 ] || exit "$rev_status"
    require_enforcement_plane_scope || exit 1
    require_v3_evidence_receipt || exit 1
    merge_output=$(tea api --login "$FORGEJO_LOGIN" --repo "$PR_OWNER/$PR_REPO" \
      -X POST "/repos/{owner}/{repo}/pulls/$PR_NUMBER/merge" \
      -f "Do=$forgejo_method" -f "head_commit_id=$FM_PR_MERGE_HEAD" 2>&1) || true
    # "tea api" reports an HTTP-level failure with exit status 0 (also
    # verified against a real instance), so that output is kept only for the
    # failure report below; the merge is judged solely by reading the pull
    # request back through forgejo_confirm_merged. Only an unreadable read-back
    # (status 2) is retried, a bounded number of times, so a transient read
    # failure after a landed merge is not reported as unmerged; a definite
    # merged=false stops at once.
    forgejo_confirm_attempt=1
    while :; do
      forgejo_confirm_rc=0
      forgejo_confirm_merged || forgejo_confirm_rc=$?
      [ "$forgejo_confirm_rc" -eq 2 ] && [ "$forgejo_confirm_attempt" -lt 5 ] || break
      sleep 1
      forgejo_confirm_attempt=$((forgejo_confirm_attempt + 1))
    done
    if [ "$forgejo_confirm_rc" -ne 0 ]; then
      fm_afk_contract_lock_release || true
      fm_lock_release "$MERGE_CONTROL_LOCK" || true
      MERGE_CONTROL_LOCK=
      [ -z "$merge_output" ] || printf 'error: > %s\n' "$merge_output" >&2
      echo "error: Forgejo did not confirm $URL as merged" >&2
      exit 1
    fi
    persist_accepted_merge_authority || exit 1
    fm_afk_contract_lock_release || true
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
    ;;
  *)
    echo "error: invalid PR merge request" >&2
    exit 2
    ;;
esac

# Reached only after the forge confirmed the merge landed: set -e exits on a
# refused or failed merge above, and a queued forge merge exits without an
# outcome while its existing poll remains armed.
report_merge_outcome
# A taskless landing skips the task bookkeeping below: backlog close and prune.
[ "$TASKLESS" = false ] || exit "$outcome_rc"

# The merge is verified: close the backlog items its body's closes block names with
# `Closes-backlog-item: <item-id>` lines, and a merge train's members' items too, but only when its
# outcome was recorded above. A merge that could not be recorded runs no close and lists
# the items it names as not closed. A failure here never changes the merge result: the
# close step reports each item it left open, and its exit status is checked only to report a
# failure (Main 1851 F2): 0 is all closed, 3 is items left open and already reported, and any
# other status gets one actionable line with the retry command
# (bin/fm-pr-close-items.sh header owns the contract). The explicit home and state keep
# it on this merge's own backlog.
close_mode=()
[ "$outcome_rc" -eq 0 ] || close_mode=(--not-recorded)
close_call=("$SCRIPT_DIR/fm-pr-close-items.sh" ${close_mode[@]+"${close_mode[@]}"} "$ID" "$URL")
close_rc=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "${close_call[@]}" </dev/null || close_rc=$?
case "$close_rc" in
  0|3) ;;
  *) printf 'actionable: the merge of %s stands, but its close step failed with status %s, so the backlog items it names may be left open; retry: %s\n' \
       "$URL" "$close_rc" "${close_call[*]}" >&2 ;;
esac

# The merge is verified and its outcome recorded: arm the prune of the task's
# pool copy and start one detached attempt. Teardown stays the authority and the
# watcher's sweep retries; a failure here never changes the merge result
# (bin/fm-merge-prune.sh header owns the contract).
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-merge-prune.sh" arm "$ID" --run </dev/null >/dev/null 2>&1 || true
