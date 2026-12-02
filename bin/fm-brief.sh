#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Ship and scout `# Task` sections have two subsections Firstmate
# fills before dispatch: `{TASK}` under `## Captain's intent` (the captain's
# own ask plus the context needed to read it, including the substance of any
# report, decision, or PR the ask refers to, without added speaker labels or
# direct address) and `{FIRSTMATE_SPEC}`
# under `## Firstmate spec` (build instructions, which are never the captain's
# intent). Its nested `### Out of scope` heading is scaffolded empty for Firstmate
# to fill with the task's exclusion list, which independent review reads as the
# task's stated boundary.
# bin/fm-dod-lib.sh owns the separate verification plan and unchanged --intent
# contract those subsections feed; bin/fm-spawn.sh refuses leftover placeholders and a
# `## Captain's intent` line opening with a Captain label or address. Secondmate
# charters still use a single `{TASK}` charter fill. Ship and scout briefs also
# end with the task-specific `## Definition Of Done (task)` placeholders and the
# fixed `## How You're Graded` section that bin/fm-dod-lib.sh owns and
# bin/fm-spawn.sh refuses to leave unfilled. Firstmate may adjust other
# sections when the task genuinely deviates (e.g. working an existing external
# PR instead of shipping a new one).
# Jev privacy markers: to keep project- or customer-sensitive brief text out of
# bin/fm-dispatch-resolve.sh requests, wrap it in these exact standalone lines:
#   <!-- dispatch-never-send:start -->
#   <!-- dispatch-never-send:end -->
# They need the exact opt-in line `# dispatch-never-send marked-sections` in
# config/dispatch-never-send. Missing opt-in or malformed markers with the
# reserved `dispatch-never-send` prefix stop the request; arbitrary spelling
# mistakes are not detected. The local brief and the worker's instructions
# keep the marked text; docs/configuration.md "Never-send list" owns the full
# contract.
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--branch-prefix <prefix>] [--base-branch <branch>] [--forge <none|gerrit|forgejo> [--shape squash]] [--herdr-lab]
#        fm-brief.sh <task-id> <repo-name> --scout [--base-branch <branch>] [--herdr-lab]
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#        fm-brief.sh --render-launch <brief-path>
#   Ship and scout scaffolds keep data/<task-id>/brief.md compact (< 4 KB) with
#   only task-specific sections; bin/fm-spawn.sh and `--render-launch` expand the
#   fixed worker rules and mode Definition of done from bin/fm-brief-contract-lib.sh.
#   The `Brief format: compact-v1` line under `# Setup` is what marks a brief as
#   compact; a brief without it is a legacy pre-split brief and renders unchanged.
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   It offers the Lavish review loop only when `fm-bootstrap.sh lavish-compatible`
#   confirms the legacy board-compatibility floor; otherwise it asks for a text report.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} and {FIRSTMATE_SPEC} are filled
#   after scaffolding and the caller-supplied repo string cannot reliably
#   identify this repo. Briefs made without it carry a loud declaration so an
#   omitted contract cannot be silent.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads it:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, firstmate merges to local main
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# --branch-prefix <prefix> optionally overrides the ship branch's "fm/" prefix, so
# the resolved branch is "<prefix><task-id>" instead of the default "fm/<task-id>".
# Pass an empty prefix ("--branch-prefix ''") for a bare "<task-id>" branch, or a
# conventional prefix such as "fix/" - useful for a third-party project that does
# not use this tooling and should not see an "fm/"-branded branch or PR. Defaults
# to "fm/" when omitted, so every existing installation's branch names are
# unchanged. Like --mode, this script never reads data/projects.md for it: the
# registry's optional "branch=<prefix>" annotation (bin/fm-project-mode.sh's
# header owns that format and its --branch-prefix query) is the captain's
# standing per-project preference, and firstmate resolves it per task at intake
# and passes the explicit flag. Refused on --scout and --secondmate: a scout
# makes no branch and a charter is not a delivery contract.
# --base-branch <branch> starts the task from origin's <branch> instead of the
# repository default, for work that belongs on a named integration, feature, or
# release branch. It writes a "Base branch: <branch>" line under `# Setup`, which
# bin/fm-spawn.sh requires to agree with the same --base-branch it is passed to
# choose the copy's starting point, and a ship's
# Definition of done then targets that branch with its pull request.
# bin/fm-dod-lib.sh's fm_base_branch_valid owns which deliveries accept one.
# Refused on --secondmate.
# --review-of <task-id> scaffolds a scout brief that assigns an independent
# review of another task's delivered work. It writes "Reviewed task record:
# <absolute path>" as the first line under `## Firstmate spec`, naming that
# task's durable brief, which is the record of its adopted Definition Of Done
# and grading; the reviewed task's brief must exist when this runs.
# `--review-of none` writes "Reviewed task record: none" for work that has no
# task record, in which case the review's criteria are this brief's own task
# Definition Of Done sections. bin/fm-spawn.sh refuses a dispatch while the line
# names a file that cannot be read. Refused on ship and secondmate briefs: an
# independent review delivers a report, not a PR, so it is not a ship task, and
# a charter is not a review assignment.
# --forge names the project's forge, defaults to none, and is orthogonal to --mode
# exactly as the registry's `forge=` token is. It is the captain's confirmed
# registry binding, read from data/projects.md at intake and passed here; this
# script never infers a forge and never looks the binding up, and bin/fm-spawn.sh
# refuses a brief whose forge disagrees with the registry. bin/fm-project-mode.sh's
# header owns what the binding means, and bin/fm-dod-lib.sh owns what `gerrit`
# and `forgejo` change in the Definition of done. On `forgejo` this script also
# names tea instead of gh-axi in the ship brief's forge-CLI rule. A forge on
# --mode local-only is refused, because that mode publishes nothing.
# --shape names how a forge=gerrit task is published, and only `squash` - one
# change - is accepted: `stack` is refused until a stack can be watched by its
# membership pinned when its watch is armed, because the merge watch follows one
# change.
# It defaults to squash on gerrit and is refused without it.
# --upstream-consent <host>/<owner>/<repo> records the captain's one-off
# approval for this one task to publish to that repository when it is
# firstmate's own upstream. It renders as an `upstream-consent=` token on the
# Delivery contract line, bin/fm-spawn.sh checks it against this home's role
# authority and records it in the task record, and bin/fm-promote.sh honors it
# the same way. Ship-only: a scout publishes nothing and a charter is not a
# delivery contract.
# --reconciled-source <declaration> records, for a local-only ship with no
# --base-branch, the sha256 of the exact reconciled-successor declaration the
# task starts from, as a `reconciled-source=` token on the Delivery contract line.
# bin/fm-spawn.sh --reconciled-source judges the declaration and its approval
# evidence (bin/fm-reconciled-source-lib.sh) and refuses unless the brief names
# the same bytes. This scaffold only binds the identity; it approves nothing.
# --project <dir> is the task's project directory, used to detect when a ship
# brief would publish to firstmate's own repository: for such a task this
# scaffold refuses a publishing mode that the home's role or recorded consent
# does not authorize, before the contract exists. Pass it on every ship
# scaffold so detection does not depend on the caller recognizing the repo;
# bin/fm-spawn.sh repeats the check at launch regardless.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line, followed by " forge=gerrit shape=squash"
# on Gerrit or " forge=forgejo" on Forgejo. bin/fm-spawn.sh reads that line and
# refuses to launch a ship task whose explicit --mode or registered forge
# disagrees, so an adjusted brief and the recorded task metadata cannot drift
# apart.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# The branch step also forbids a second tree inside the pool slot: Vernant's
# scripts/git-stability/start_task_worktree.py would nest a locked copy under
# the slot that no one owns the release of (bin/fm-teardown-nested-lib.sh and
# bin/fm-copy-sweep.sh only clean up after it). A Vernant rule or guard that
# demands a manifest or a second worktree becomes one blocked status line that
# names the single firstmate route question and slot-manifest key, not a tree
# the lane creates.
# Both crewmate scaffolds carry one shared rule against administering the
# infrastructure every lane shares - the no-mistakes daemon and the worktree pool
# their own slot came from - so ship and scout cannot drift apart. A secondmate
# charter omits it: that home allocates and returns slots for its own crewmates.
# --mode, --forge, and --shape are refused on scout and secondmate scaffolds: a
# scout's deliverable is a report rather than a merge, and a charter is not a
# delivery contract.
# There is no --yolo flag here. The worker never owns merge decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known wait expected to clear on its own, including
# the worker's own background work, pipeline or long command; blocked when
# firstmate must act. The first-sight alert remains; repeats use the long cadence.
# Emission-time syntax and legacy unknown-time handling are owned by
# bin/fm-status-record-lib.sh; each scaffold renders the stamp as a literal <epoch>
# placeholder the worker replaces with a numeric Unix time as it appends, so a
# scaffold never emits a substitution a file-write tool would copy through.
# Every scaffold also carries the steering-inbox receive-and-ack section:
# process state/<id>.inbox/*.msg in order and acknowledge each by moving it to
# handled/ (record, doorbell, and ladder owned by bin/fm-task-inbox-lib.sh).
# Ship tasks include a project-memory section bounding crewmate edits to a
# project's AGENTS.md/CLAUDE.md: only corrections of factually wrong
# information, including wrong information the task itself introduced - never
# additions of missing knowledge. A correction edits only the wrong text and
# never runs fm-ensure-agents-md.sh, whose inserted sections and created
# pointer file are themselves additions.
# Scaffolds carry no role scope: fm-spawn.sh supplies fm_brief_worker_role from
# fm-dod-lib.sh to every ship/scout launch brief, so this file never becomes a
# second owner of a contract that must stay current across relaunches.
# A home may carry standing worker instructions without editing this tracked
# script: when config/brief-include.md exists under the active home, ship and
# scout scaffolds append its text verbatim as their last section, "# Home brief
# additions", which defers to every other section of the brief. It goes last
# because the machine-read `# Task` heading resolves to its first match, so
# appended text can never shadow it; a later scout promotion appends its ship
# contract below it, which that position-free deference already covers. An
# absent or blank file changes nothing; a present path that is not a readable
# regular file, or text carrying its own "Delivery contract: mode=" line (which
# a later scout promotion could not outrank), stops the scaffold before
# anything is written. Secondmate charters never take it.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-brief-contract-lib.sh
. "$SCRIPT_DIR/fm-brief-contract-lib.sh"

if [ "${1:-}" = "--render-launch" ]; then
  [ "$#" -eq 2 ] && [ -n "${2:-}" ] || {
    echo "usage: fm-brief.sh --render-launch <brief-path>" >&2
    exit 1
  }
  [ -f "$2" ] && [ -r "$2" ] || {
    echo "error: --render-launch brief is not readable: $2" >&2
    exit 1
  }
  FM_BRIEF_SCRIPT_DIR="$SCRIPT_DIR" fm_brief_render_worker_contract "$2"
  exit $?
fi
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
case "$CONFIG" in /*) ;; *) CONFIG="$PWD/$CONFIG" ;; esac
KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
MODE=
MODE_SET=0
BRANCH_PREFIX=fm/
BRANCH_PREFIX_SET=0
BASE_BRANCH=
BASE_BRANCH_SET=0
REVIEW_OF=
REVIEW_OF_SET=0
REVIEW_RECORD=
FORGE=none
FORGE_SET=0
SHAPE=
SHAPE_SET=0
UPSTREAM_CONSENT=
UPSTREAM_CONSENT_SET=0
RECONCILED_SOURCE=
RECONCILED_SOURCE_COUNT=0
PROJECT_DIR=
PROJECT_DIR_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      branch-prefix) BRANCH_PREFIX=$a; BRANCH_PREFIX_SET=1 ;;
      base-branch) BASE_BRANCH=$a; BASE_BRANCH_SET=1 ;;
      review-of) REVIEW_OF=$a; REVIEW_OF_SET=1 ;;
      forge) FORGE=$a; FORGE_SET=1 ;;
      shape) SHAPE=$a; SHAPE_SET=1 ;;
      upstream-consent) UPSTREAM_CONSENT=$a; UPSTREAM_CONSENT_SET=1 ;;
      reconciled-source) RECONCILED_SOURCE=$a; RECONCILED_SOURCE_COUNT=$((RECONCILED_SOURCE_COUNT + 1)) ;;
      project) PROJECT_DIR=$a; PROJECT_DIR_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*) BRANCH_PREFIX=${a#--branch-prefix=}; BRANCH_PREFIX_SET=1 ;;
    --base-branch) want_value="base-branch" ;;
    --base-branch=*) BASE_BRANCH=${a#--base-branch=}; BASE_BRANCH_SET=1 ;;
    --review-of) want_value=review-of ;;
    --review-of=*) REVIEW_OF=${a#--review-of=}; REVIEW_OF_SET=1 ;;
    --forge) want_value=forge ;;
    --forge=*) FORGE=${a#--forge=}; FORGE_SET=1 ;;
    --shape) want_value=shape ;;
    --shape=*) SHAPE=${a#--shape=}; SHAPE_SET=1 ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*) UPSTREAM_CONSENT=${a#--upstream-consent=}; UPSTREAM_CONSENT_SET=1 ;;
    --reconciled-source) want_value="reconciled-source" ;;
    --reconciled-source=*) RECONCILED_SOURCE=${a#--reconciled-source=}; RECONCILED_SOURCE_COUNT=$((RECONCILED_SOURCE_COUNT + 1)) ;;
    --project) want_value="project" ;;
    --project=*) PROJECT_DIR=${a#--project=}; PROJECT_DIR_SET=1 ;;
    # yolo never reaches the worker: it is firstmate's merge authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's merge posture" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi

# A ship branch's prefix is optional per-project cosmetics, not a delivery
# decision, but it still only makes sense where a branch is actually created.
if [ "$KIND" != ship ] && [ "$BRANCH_PREFIX_SET" -eq 1 ]; then
  echo "error: --branch-prefix applies only to ship briefs; a scout makes no branch and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
case "$BRANCH_PREFIX" in
  *' '*) echo "error: --branch-prefix must not contain a space (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
  -*) echo "error: --branch-prefix must not start with '-' (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
esac
# The forge is validated against the same closed set the renderers enforce, so a
# typo or an impossible mode/forge pair stops here rather than reaching a worker.
if [ "$KIND" = ship ]; then
  fm_forge_valid_for_mode "$FORGE" "$MODE" "fm-brief.sh --forge" || exit 1
  if [ "$FORGE" = gerrit ]; then
    [ "$SHAPE_SET" -eq 1 ] || SHAPE=squash
    case "$SHAPE" in
      squash) ;;
      stack)
        echo "error: --shape stack is refused: a stack is several changes, and it must be watched by its membership pinned when its watch is armed, which this fleet does not yet do - the merge watch follows exactly one change, so a stack's wake could report one change as the whole stack; publish --shape squash" >&2
        exit 1 ;;
      *) echo "error: --shape must be squash (got '$SHAPE')" >&2; exit 1 ;;
    esac
  elif [ "$SHAPE_SET" -eq 1 ]; then
    echo "error: --shape applies only with --forge gerrit, where the worker publishes the change itself" >&2
    exit 1
  fi
elif [ "$FORGE_SET" -eq 1 ] || [ "$SHAPE_SET" -eq 1 ]; then
  echo "error: --forge and --shape apply only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
if [ "$BASE_BRANCH_SET" -eq 1 ]; then
  if [ "$KIND" = secondmate ] || [ -z "$BASE_BRANCH" ]; then
    echo "error: --base-branch takes a branch name and applies only to ship and scout briefs" >&2
    exit 1
  fi
  fm_base_branch_valid "$BASE_BRANCH" "$MODE" "$FORGE" "fm-brief.sh --base-branch" || exit 1
fi
if [ "$KIND" != ship ]; then
  [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || {
    echo "error: --upstream-consent applies only to ship briefs; a scout publishes nothing and a charter is not a delivery contract" >&2
    exit 1
  }
  [ "$PROJECT_DIR_SET" -eq 0 ] || {
    echo "error: --project applies only to ship briefs" >&2
    exit 1
  }
fi
if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
  [ -n "$UPSTREAM_CONSENT" ] || {
    echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2
    exit 1
  }
  if [ "$MODE" = local-only ]; then
    echo "error: --upstream-consent authorizes a publication that local-only never performs; drop it" >&2
    exit 1
  fi
  fm_role_scope_valid "$UPSTREAM_CONSENT" || {
    echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
    exit 1
  }
  UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT")
fi
RECONCILED_SOURCE_SHA256=
if [ "$RECONCILED_SOURCE_COUNT" -gt 0 ]; then
  [ "$RECONCILED_SOURCE_COUNT" -eq 1 ] || {
    echo "error: --reconciled-source was given $RECONCILED_SOURCE_COUNT times; pass exactly one declaration" >&2
    exit 1
  }
  [ "$KIND" = ship ] && [ "$MODE" = local-only ] && [ "$BASE_BRANCH_SET" -eq 0 ] || {
    echo "error: --reconciled-source applies only to a local-only ship brief without --base-branch" >&2
    exit 1
  }
  [ -f "$RECONCILED_SOURCE" ] || {
    echo "error: --reconciled-source declaration $RECONCILED_SOURCE is not a readable file" >&2
    exit 1
  }
  RECONCILED_SOURCE_SHA256=$(shasum -a 256 <"$RECONCILED_SOURCE" | awk '{print $1}')
  case $RECONCILED_SOURCE_SHA256 in
  [0-9a-f]*) [ "${#RECONCILED_SOURCE_SHA256}" -eq 64 ] || { echo "error: could not hash $RECONCILED_SOURCE" >&2; exit 1; } ;;
  *) echo "error: could not hash $RECONCILED_SOURCE" >&2; exit 1 ;;
  esac
fi
ID=${POS[0]}
# Self-repository pre-gate for a publishing ship brief: detectable only when
# --project was passed, so the check runs here only then. bin/fm-spawn.sh
# repeats it at launch with the resolved project path.
if [ "$KIND" = ship ] && [ "$MODE" != local-only ] && [ "$PROJECT_DIR_SET" -eq 1 ]; then
  [ -n "$PROJECT_DIR" ] || {
    echo "error: --project requires a non-empty directory" >&2
    exit 1
  }
  gate_rc=0
  fm_role_gate_self_publish "$FM_HOME" "$CONFIG" "$PROJECT_DIR" "$FM_ROOT" "$UPSTREAM_CONSENT" "$MODE" || gate_rc=$?
  case $gate_rc in
    0 | 2) ;;
    *)
      echo "error: $FM_ROLE_PUB_DENIAL" >&2
      [ "$FM_ROLE_PUB_NEEDS_GRANT" != 1 ] || echo "error: to let this home publish to $FM_ROLE_PUB_TARGET, write 'maintainer $FM_ROLE_PUB_TARGET' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent $FM_ROLE_PUB_TARGET for this one task with the captain's explicit approval" >&2
      exit 1
      ;;
  esac
fi
BRANCH="$BRANCH_PREFIX$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
  exit 1
fi

# A review brief names the record of the reviewed work by the absolute path of
# that task's durable brief, so the reviewer never has to locate or guess it.
# The record is checked here, before anything is written, and again by the
# dispatch verdict in bin/fm-dod-lib.sh, which owns what a sound line is.
if [ "$REVIEW_OF_SET" -eq 1 ]; then
  if [ "$KIND" != scout ]; then
    echo "error: --review-of applies only to scout briefs; an independent review delivers a report, not a PR, so scaffold it with --scout" >&2
    exit 1
  fi
  if [ "$REVIEW_OF" != none ]; then
    if [ -z "$REVIEW_OF" ] || ! git check-ref-format --branch "fm/$REVIEW_OF" >/dev/null 2>&1; then
      echo "error: --review-of takes a task id of this home or none (got '$REVIEW_OF')" >&2
      exit 1
    fi
    REVIEW_RECORD="$DATA/$REVIEW_OF/brief.md"
    if [ ! -f "$REVIEW_RECORD" ] || [ ! -r "$REVIEW_RECORD" ]; then
      echo "error: --review-of: no brief for task $REVIEW_OF at $REVIEW_RECORD; pass the id of a task whose brief exists in this home, or none when the reviewed work has no task record" >&2
      exit 1
    fi
    if [ -z "$(tr -d '[:space:]' < "$REVIEW_RECORD")" ]; then
      echo "error: --review-of: the brief for task $REVIEW_OF is empty: $REVIEW_RECORD; a review grades against that record, so it cannot be blank" >&2
      exit 1
    fi
  fi
fi

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

# The optional home-local include is read before anything is written, so an
# unusable file never leaves a partial scaffold behind.
BRIEF_INCLUDE_FILE="$CONFIG/brief-include.md"
BRIEF_INCLUDE_BODY=
if [ "$KIND" != secondmate ] && { [ -e "$BRIEF_INCLUDE_FILE" ] || [ -L "$BRIEF_INCLUDE_FILE" ]; }; then
  { [ -f "$BRIEF_INCLUDE_FILE" ] && BRIEF_INCLUDE_BODY=$(cat "$BRIEF_INCLUDE_FILE" 2>/dev/null); } || {
    echo "error: $BRIEF_INCLUDE_FILE must be a readable regular file" >&2
    exit 1
  }
  if printf '%s\n' "$BRIEF_INCLUDE_BODY" | grep -q '^Delivery contract: mode='; then
    echo "error: $BRIEF_INCLUDE_FILE must not carry a 'Delivery contract: mode=' line; the delivery mode is a per-task --mode decision" >&2
    exit 1
  fi
  [ -n "$(printf '%s' "$BRIEF_INCLUDE_BODY" | tr -d '[:space:]')" ] || BRIEF_INCLUDE_BODY=
fi

# Append the include as the last section of a ship or scout scaffold.
append_brief_include() {
  [ -n "$BRIEF_INCLUDE_BODY" ] || return 0
  printf '\n%s\n%s\n%s\n' \
    '# Home brief additions' \
    "These are this home's standing additions; every other section of this brief takes precedence over anything here that conflicts." \
    "$BRIEF_INCLUDE_BODY" >> "$BRIEF"
}

BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")
STATUS_APPEND="$(shell_quote "$FM_ROOT/bin/fm-status-append.sh") $STATUS_FILE \"{state} [at=<epoch>]: {one short line}\" && { [ ! -e $(shell_quote "$CONFIG/fleet-ledger") ] || $(shell_quote "$FM_ROOT/bin/fm-fleet-ledger.sh") appended $(shell_quote "$CONFIG") $STATUS_FILE >/dev/null 2>&1 || true; }"
INBOX_DIR=$(shell_quote "$STATE/$ID.inbox")

IFS= read -r -d '' INBOX_SECTION <<EOF || true
# Firstmate instruction inbox
Firstmate steers you through durable message files in $INBOX_DIR.
When a terminal message names a record waiting there, list $INBOX_DIR/*.msg and read and act only on that announced record after earlier records have been handled, then acknowledge it by moving it: \`mv $INBOX_DIR/NNN.msg $INBOX_DIR/handled/\`. Wait for each earlier record's own doorbell before reading it. At any natural checkpoint when you are unsure, list the inbox and handle already announced records in numeric order; report any unannounced survivors to Firstmate for re-delivery rather than reading them without their doorbells.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
EOF
if [ -e "$CONFIG/wait-no-turns" ]; then
  INBOX_SECTION+="Do not poll or list the inbox while waiting; a waiting instruction rings."$'\n'
fi
INBOX_SECTION=${INBOX_SECTION%$'\n'}

if [ "$KIND" = secondmate ]; then
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# The captain and the parent channel
Nobody reads this chat: the captain and the main firstmate see only what is appended to $STATUS_FILE, and a captain-facing sentence that is not appended there has not been sent.
That file is your parent channel, and in this home it IS the captain: every sentence you would say to the captain, and every outcome the local AGENTS.md tells a firstmate to bring to the captain, is one appended line there, never chat.
Your own machinery publishes the durable facts about your crew's work for you (\`bin/fm-parent-channel-lib.sh\`): a child's terminal done or failed line with its note and PR on every supervision poll, a PR-ready line when you register a PR, a task you hold for the captain and its answer, a merge, and a child's final line at cleanup all reach the parent channel from the scripts that record them, whether or not you append anything.
What only you can append is judgement: the answer to a marked request below, a recommendation or caveat on a delivered outcome, a blocker or failure of your own, and anything else you would otherwise say to the captain.
A call the main firstmate owns is never held: append it as a \`needs-decision\` line for the main firstmate and keep working where you can, and the work continues on its answer.
\`bin/fm-captain-hold.sh hold\` is only for a real boundary that needs the captain's own words; use its \`--help\` for the required boundary and if-no fields, and here also say \`--owner captain\`; only the captain's words release it.
When the card carries a \`Recommendation:\`, also pass \`--recommendation <exact-answer-text>\`: the exact answer value that choosing that option sends (typed words, or for a keyed or Slack answer the option's answer value, never its number and never its display label: \`1. Approve the charge (approve)\` gives \`approve\`); an answer equal to it after trimming surrounding whitespace records the wait as a delay mistake.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh <verb> <corr_id> <note>\` appends that correlated line to the parent channel itself - do not pass a status path, and do not write a hand path under this home.
If the helper is missing, append the same correlated line with \`$FM_ROOT/bin/fm-status-append.sh\`; never hand-write a \`printf\` or a loop into a status file, because an unbounded append can fill the disk.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`captain-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.
A request arriving through the instruction inbox below follows the same marker and reply rules.

$INBOX_SECTION

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`$STATUS_APPEND\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own, naming when it clears with \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) when you know; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, work ready for review, or work you landed.
Work you landed includes a merge you performed yourself under standing merge authority and one the captain merged on the forge: under that authority nothing is ever \"ready for review\", so a landed merge that goes unreported reaches the captain as silence.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>] [at=<epoch>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked [at=<epoch>]: {why}\` or \`failed [at=<epoch>]: {why}\` to the main status file and stop.
EOF
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

REPO=${POS[1]}
# Store one location fact, never a second caller-supplied project id. The
# resolver validates this location against the registry before routing.
DISPATCH_PROJECT=$(python3 "$SCRIPT_DIR/fm-dispatch-project.py" scaffold "$FM_HOME" "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}" "$REPO") || exit 1

if [ "$HERDR_LAB" -eq 0 ]; then
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

DOD_TASK=$(fm_task_dod_block)

REVIEW_RECORD_LINE=
if [ "$REVIEW_OF_SET" -eq 1 ]; then
  if [ "$REVIEW_OF" = none ]; then REVIEW_RECORD_LINE="Reviewed task record: none"
  else REVIEW_RECORD_LINE="Reviewed task record: $REVIEW_RECORD"; fi
  REVIEW_RECORD_LINE=$REVIEW_RECORD_LINE$'\n'
fi

IFS= read -r -d '' TASK_SECTION <<EOF || true
# Task
## Captain's intent
{TASK}

## Firstmate spec
${REVIEW_RECORD_LINE}{FIRSTMATE_SPEC}

Egress needs: []

### Out of scope
EOF
TASK_SECTION=${TASK_SECTION%$'\n'}

if [ -n "$BASE_BRANCH" ]; then
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean copy of its base branch.
Base branch: $BASE_BRANCH"
else
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch."
fi

if [ "$KIND" = scout ]; then
if [ "$HERDR_LAB" -eq 1 ]; then
  HERDR_BRIEF_BLOCK=
  HERDR_LIFECYCLE_LINE='Herdr lifecycle: enabled'
else
  HERDR_BRIEF_BLOCK=$'\n'"$HERDR_SECTION"$'\n'
  HERDR_LIFECYCLE_LINE='Herdr lifecycle: disabled'
fi
cat > "$BRIEF" <<EOF
$DISPATCH_PROJECT

$TASK_SECTION
$HERDR_BRIEF_BLOCK
# Setup
$SETUP_BASE
This is a SCOUT task: the deliverable is a written report, not a PR.
Scout deliverable: $DATA/$ID/report.md
$FM_BRIEF_COMPACT_FORMAT_LINE
$HERDR_LIFECYCLE_LINE

$DOD_TASK
EOF
append_brief_include
echo "scaffolded: $BRIEF (scout; replace {TASK}, {FIRSTMATE_SPEC}, and the task Definition of Done placeholders {DOD_CAPABILITY}, {DOD_MANDATORY_ITEMS}, {DOD_SUPPORTING_ITEMS}, {DOD_HARD_GATES}, {DOD_HONESTY_RULE})"
exit 0
fi

# Ship task: record the machine-checked delivery contract, ship branch, and
# Herdr lifecycle setting in the compact brief (< 4 KB); bin/fm-spawn.sh and
# `bin/fm-brief.sh --render-launch` render the full worker rules and mode-specific
# Definition of done from bin/fm-brief-contract-lib.sh and bin/fm-dod-lib.sh.
if [ "$HERDR_LAB" -eq 1 ]; then
  HERDR_BRIEF_BLOCK=
  HERDR_LIFECYCLE_LINE='Herdr lifecycle: enabled'
else
  HERDR_BRIEF_BLOCK=$'\n'"$HERDR_SECTION"$'\n'
  HERDR_LIFECYCLE_LINE='Herdr lifecycle: disabled'
fi
CONTRACT_FORGE_WORDS=
if [ "$FORGE" = gerrit ]; then
  CONTRACT_FORGE_WORDS=' forge=gerrit shape=squash'
elif [ "$FORGE" = forgejo ]; then
  CONTRACT_FORGE_WORDS=' forge=forgejo'
fi
CONTRACT_CONSENT_WORDS=
[ -z "$UPSTREAM_CONSENT" ] || CONTRACT_CONSENT_WORDS=" upstream-consent=$UPSTREAM_CONSENT"
CONTRACT_RECONCILED_WORDS=
[ -z "$RECONCILED_SOURCE_SHA256" ] || CONTRACT_RECONCILED_WORDS=" reconciled-source=$RECONCILED_SOURCE_SHA256"
if [ "$MODE" = local-only ]; then
  DELIVERY_CONTRACT_LINE="Delivery contract: mode=local-only$CONTRACT_RECONCILED_WORDS"
else
  DELIVERY_CONTRACT_LINE="Delivery contract: mode=$MODE$CONTRACT_FORGE_WORDS$CONTRACT_CONSENT_WORDS"
fi

cat > "$BRIEF" <<EOF
$DISPATCH_PROJECT

$TASK_SECTION
$HERDR_BRIEF_BLOCK
# Setup
$SETUP_BASE
$DELIVERY_CONTRACT_LINE
Ship branch: $BRANCH
$FM_BRIEF_COMPACT_FORMAT_LINE
$HERDR_LIFECYCLE_LINE

$DOD_TASK
EOF
append_brief_include
if [ "$FORGE" = none ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK}, {FIRSTMATE_SPEC}, and the task Definition of Done placeholders {DOD_CAPABILITY}, {DOD_MANDATORY_ITEMS}, {DOD_SUPPORTING_ITEMS}, {DOD_HARD_GATES}, {DOD_HONESTY_RULE})"
elif [ "$FORGE" = gerrit ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE forge=$FORGE shape=$SHAPE; replace {TASK}, {FIRSTMATE_SPEC}, and the task Definition of Done placeholders {DOD_CAPABILITY}, {DOD_MANDATORY_ITEMS}, {DOD_SUPPORTING_ITEMS}, {DOD_HARD_GATES}, {DOD_HONESTY_RULE})"
else
  echo "scaffolded: $BRIEF (ship, mode=$MODE forge=$FORGE; replace {TASK}, {FIRSTMATE_SPEC}, and the task Definition of Done placeholders {DOD_CAPABILITY}, {DOD_MANDATORY_ITEMS}, {DOD_SUPPORTING_ITEMS}, {DOD_HARD_GATES}, {DOD_HONESTY_RULE})"
fi
