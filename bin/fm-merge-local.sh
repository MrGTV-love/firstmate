#!/bin/bash -p
case ":${SHELLOPTS-}:" in *:privileged:*) ;; *) printf '%s: refused: invoke directly or via /bin/bash -p (privileged mode required)\n' "$0" >&2; exit 2 ;; esac
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's default branch to the crewmate's immutable ship branch recorded in
# state/<task-id>.meta ("fm/<id>" for records created before that field existed).
#
# Usage: fm-merge-local.sh <task-id>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd -P)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
if [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN

MERGE_CONTROL_LOCK=
merge_control_cleanup() {
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT
MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi

PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge PR tasks with bin/fm-pr-merge.sh <id> <PR url> (AGENTS.md section 7 owns who may merge without asking)" >&2; exit 1; }
REPAIR_META=$(grep '^repair_lane=' "$META" | cut -d= -f2- || true)

BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
if ! /usr/bin/git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
  exit 1
fi

default_branch() {
  local ref branch
  ref=$(/usr/bin/git --no-replace-objects -c core.useReplaceRefs=false -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if /usr/bin/git --no-replace-objects -c core.useReplaceRefs=false -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

DEFAULT=$(default_branch) || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }

local_git_ro() {
  GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    /usr/bin/git --no-replace-objects \
      -c core.useReplaceRefs=false \
      -c core.fsmonitor=false \
      -c core.untrackedCache=false \
      -c core.hooksPath=/dev/null \
      -c diff.external=false \
      -C "$PROJ" "$@"
}
local_git_ro rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null || { echo "error: branch $BRANCH does not exist in $PROJ" >&2; exit 1; }
cur=$(local_git_ro symbolic-ref --short HEAD 2>/dev/null || echo "")
[ "$cur" = "$DEFAULT" ] || { echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2; exit 1; }
if [ -n "$(local_git_ro status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi
if ! local_git_ro merge-base --is-ancestor "$DEFAULT" "$BRANCH"; then
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT, then retry." >&2
  exit 1
fi

hold_status=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
case "$hold_status" in
  0)
    echo "error: task $ID is still held for the captain; release it before merging" >&2
    exit 1
    ;;
  1|3) ;;
  *)
    echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
    exit 1
    ;;
esac

require_local_merge_readiness() {
  local helper="$SCRIPT_DIR/fm-guard-readiness.py"
  [ -f "$helper" ] || helper="$FM_ROOT/bin/fm-guard-readiness.py"
  if [ ! -f "$helper" ]; then
    echo "error: local merge refused: fm-guard-readiness.py is missing" >&2
    return 1
  fi
  local engine_py=""
  local -a resolve_args=(resolve-engine --repo-dir "$PROJ")
  if [ -d "$FM_HOME/.git" ] && [ -f "$FM_HOME/bin/fm-guard-readiness.py" ]; then
    resolve_args+=(--primary-top "$FM_HOME")
  fi
  engine_py=$(/usr/bin/python3 -IB "$helper" "${resolve_args[@]}" 2>&1) || {
    echo "error: local merge refused: cannot resolve trusted readiness engine: $engine_py" >&2
    return 1
  }
  local -a land_args=(
    local-merge-land
    --repo-dir "$PROJ"
    --home "$FM_HOME"
    --state-dir "$STATE"
    --task-id "$ID"
    --branch "$BRANCH"
    --default-branch "$DEFAULT"
    --json
  )
  if [ "${FM_REPAIR_LANE:-0}" = "1" ] || [ "$REPAIR_META" = "1" ] || [ "$REPAIR_META" = "true" ]; then
    land_args+=(--repair-lane)
  fi
  local land_out="" land_rc=0 reason=""
  land_out=$(/usr/bin/python3 -IB - "$engine_py" "${land_args[@]}" <<'PY'
import json, subprocess, sys
proc = subprocess.run(["/usr/bin/python3", "-I", "-B", *sys.argv[1:]], capture_output=True, text=True, check=False)
raw = proc.stdout
err_txt = proc.stderr.strip()
try:
    d = json.loads(raw)
except ValueError:
    print(err_txt or raw.strip() or f"exit {proc.returncode}")
    sys.exit(1)
if proc.returncode != 0 or not isinstance(d, dict) or d.get("ok") is not True:
    reason = d.get("reason") if isinstance(d, dict) else ""
    print(reason or err_txt or raw.strip() or f"exit {proc.returncode}")
    sys.exit(1)
if not d.get("base_oid") or not d.get("src_oid"):
    print("malformed local-merge-land output: missing base_oid or src_oid")
    sys.exit(1)
print(f"{d['base_oid'][:7]} {d['src_oid'][:7]}")
PY
  ) || land_rc=$?
  if [ "$land_rc" -ne 0 ]; then
    reason=""
    echo "error: local merge refused: ${reason:-$land_out}" >&2
    return 1
  fi
  BEFORE_SHORT=${land_out%% *}
  AFTER_SHORT=${land_out#* }
  return 0
}

BEFORE_SHORT=""
AFTER_SHORT=""
merge_status=0
require_local_merge_readiness || merge_status=$?
fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
echo "merged $BRANCH into local $DEFAULT ($BEFORE_SHORT -> $AFTER_SHORT) in $PROJ"
