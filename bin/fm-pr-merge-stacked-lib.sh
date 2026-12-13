#!/usr/bin/env bash
# Pre-merge stacked-child snapshot and post-merge restack wake helper for bin/fm-pr-merge.sh.
# Sourced by bin/fm-pr-merge.sh so stacked-PR child discovery runs before GitHub deletes the
# merged parent branch and auto-retargets open child PRs onto the base branch.

FM_PR_GITHUB_STACKED_CHILDREN=
FM_PR_GITHUB_STACKED_SNAPSHOT_OK=true

fm_pr_github_snapshot_stacked_children() {
  local json rows base_ref
  FM_PR_GITHUB_STACKED_CHILDREN=
  FM_PR_GITHUB_STACKED_SNAPSHOT_OK=true
  [ -n "${FM_PR_GITHUB_HEAD_REF:-}" ] || return 0
  base_ref=${FM_PR_GITHUB_BASE:-${FM_PR_GITHUB_VERIFIED_BASE:-}}
  [ -n "$base_ref" ] || return 0
  [ "$FM_PR_GITHUB_HEAD_REF" != "$base_ref" ] || return 0
  if ! json=$(gh pr list --repo "$PR_OWNER/$PR_REPO" --state open --base "$FM_PR_GITHUB_HEAD_REF" \
    --limit 100 --json url,headRefName 2>/dev/null) || [ -z "$json" ]; then
    FM_PR_GITHUB_STACKED_SNAPSHOT_OK=false
    return 0
  fi
  if ! rows=$(printf '%s' "$json" | jq -sr '
    if (length == 1) and (.[0] | type == "array" and (length < 100) and all(.[];
          type == "object"
          and ((.url | type) == "string") and ((.url | length) > 0)
          and ((.headRefName | type) == "string") and ((.headRefName | length) > 0))) then
      .[0][] | (.url + "\t" + .headRefName)
    else
      error("invalid or truncated")
    end' 2>/dev/null); then
    FM_PR_GITHUB_STACKED_SNAPSHOT_OK=false
    return 0
  fi
  FM_PR_GITHUB_STACKED_CHILDREN=$rows
}

fm_pr_github_append_stacked_wake() {
  local key=$1 payload=$2 status=0
  [ "${wake_ready:-0}" -eq 1 ] || return 1
  [ -w "$STATE" ] || return 1
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" 2 || return 1
  fm_wake_append_locked check "$key" "$payload" || status=$?
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

fm_pr_github_notify_stacked_children() {
  local child_url child_head base_ref parent_tip
  # shellcheck disable=SC2034 # Sourced wake helpers consume these scoped globals.
  local STATE=${STATE:-} FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK wake_ready=0
  [ "$FM_PR_GITHUB_MERGED" = true ] || return 0
  [ -n "${FM_PR_GITHUB_HEAD_REF:-}" ] || return 0
  base_ref=${FM_PR_GITHUB_BASE:-${FM_PR_GITHUB_VERIFIED_BASE:-}}
  [ -n "$base_ref" ] || return 0
  [ "$FM_PR_GITHUB_HEAD_REF" != "$base_ref" ] || return 0
  parent_tip=${FM_PR_MERGE_HEAD:-}
  if [ -n "$STATE" ] && [ -d "$STATE" ] && [ ! -L "$STATE" ] && [ -w "$STATE" ]; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    wake_ready=1
  fi
  if [ "$FM_PR_GITHUB_STACKED_SNAPSHOT_OK" != true ]; then
    printf 'actionable: merged %s (branch=%s tip=%s) after pre-merge stacked-child lookup failed; inspect open PRs manually for auto-retargeted children\n' \
      "$URL" "$FM_PR_GITHUB_HEAD_REF" "$parent_tip" >&2
    if [ -n "$STATE" ]; then
      fm_pr_github_append_stacked_wake "stacked-lookup-failed-$URL" \
        "check: stacked-pr-lookup-failed $URL parent_branch=$FM_PR_GITHUB_HEAD_REF parent_tip=$parent_tip base=$base_ref" \
        || printf 'actionable: could not append stacked-pr-lookup-failed wake for %s\n' "$URL" >&2
    fi
    return 0
  fi
  [ -n "$FM_PR_GITHUB_STACKED_CHILDREN" ] || return 0
  while IFS=$'\t' read -r child_url child_head; do
    [ -n "$child_url" ] || continue
    printf 'actionable: stacked PR %s (head=%s) was based on merged branch %s (%s); restack onto %s with: git rebase --onto origin/%s %s\n' \
      "$child_url" "$child_head" "$FM_PR_GITHUB_HEAD_REF" "$parent_tip" "$base_ref" "$base_ref" "$parent_tip"
    if [ -n "$STATE" ]; then
      fm_pr_github_append_stacked_wake "stacked-restack-$child_url" \
        "check: stacked-pr-needs-restack $child_url parent=#$PR_NUMBER parent_branch=$FM_PR_GITHUB_HEAD_REF parent_tip=$parent_tip base=$base_ref" \
        || printf 'actionable: could not append stacked-pr-needs-restack wake for %s\n' "$child_url" >&2
    fi
  done <<STACKED_CHILDREN
$FM_PR_GITHUB_STACKED_CHILDREN
STACKED_CHILDREN
}
