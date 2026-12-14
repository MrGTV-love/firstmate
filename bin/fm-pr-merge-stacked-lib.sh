# shellcheck shell=bash
# Stacked PR discovery, custody hold, journal binding/recovery, and git plumbing
# restack orchestration extracted from bin/fm-pr-merge.sh.
#
# Delegates JSON/GraphQL/git-plumbing steps to bin/fm_pr_merge_stacked.py.
# Callers invoke thin wrappers github_recover_stacked_journal,
# github_prepare_stacked_children, and github_restack_stacked_children in
# bin/fm-pr-merge.sh.

FM_PR_GITHUB_HEAD_REF=
FM_PR_GITHUB_IS_CROSS_REPO=
FM_PR_GITHUB_HEAD_REPO=
FM_STACK_VERIFIED_REMOTE=
FM_STACK_VERIFIED_PUSH_URL=
JOURNAL_PATH=
JOURNAL_META_RECOVERY=false
JOURNAL_PROJECT_REPO=

github_init_stacked_state() {
  JOURNAL_PATH=
  if [ "$PROVIDER" = github ]; then
    JOURNAL_PATH="$STATE/.stacked-restack-${PR_OWNER}-${PR_REPO}-${PR_NUMBER}.json"
  fi
  JOURNAL_META_RECOVERY=false
  # shellcheck disable=SC2034 # Read by bin/fm-pr-merge.sh when JOURNAL_META_RECOVERY=true.
  JOURNAL_PROJECT_REPO=
}

github_bind_existing_stacked_journal() {
  local journal_bind_out journal_task_id journal_pr_url journal_taskless journal_project_repo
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
  # shellcheck disable=SC2034 # Read by bin/fm-pr-merge.sh for landing-home routing.
  JOURNAL_PROJECT_REPO=$journal_project_repo
  # shellcheck disable=SC2153 # META is a caller-owned global.
  if [ "$TASKLESS" = true ]; then
    enforce_taskless_cli_limits "$@"
  elif [ ! -f "$META" ] || [ -L "$META" ]; then
    JOURNAL_META_RECOVERY=true
  fi
}

github_parse_stacked_pr_metadata() {  # <pr-view-json>
  local json=$1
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
}

github_release_control_lock_if_no_journal() {
  if [ ! -f "$JOURNAL_PATH" ]; then
    fm_lock_release "$MERGE_CONTROL_LOCK" || true
    MERGE_CONTROL_LOCK=
  fi
}

github_finish_merged_journal_from_live() {
  local live_json live_head live_base live_mc
  live_json=$(gh pr view "$URL" --json state,mergedAt,headRefOid,baseRefName,mergeCommit 2>/dev/null || true)
  live_head=$(printf '%s' "$live_json" | jq -r '.headRefOid // ""' 2>/dev/null || true)
  live_base=$(printf '%s' "$live_json" | jq -r '.baseRefName // ""' 2>/dev/null || true)
  live_mc=$(printf '%s' "$live_json" | jq -r '.mergeCommit.oid // ""' 2>/dev/null || true)
  [ -n "$live_head" ] || live_head=$FM_PR_MERGE_HEAD
  [ -n "$live_base" ] || live_base=$FM_PR_GITHUB_BASE
  github_finish_merged_journal "$live_head" "$live_base" "$live_mc"
}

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
    if ! python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" verify-rewrite "$repo" "$raw_fetch" "$raw_push"; then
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
  local target_url new_sha meta child_id bound child_lock tmp_meta tmp_prefix
  target_url=$(fm_role_scope_norm "$1")
  new_sha=$2
  [ -n "$target_url" ] && [ -n "$new_sha" ] || return 0
  [ -d "$STATE" ] || return 0
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || [ -L "$meta" ] || continue
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    child_id=$(basename "$meta" .meta)
    [ "$child_id" != "$ID" ] || continue
    bound=$(awk '/^pr=/ { value = substr($0, 4) } END { print value }' "$meta" 2>/dev/null || true)
    [ "$(fm_role_scope_norm "$bound")" = "$target_url" ] || continue
    child_lock=$(fm_meta_lock_path "$meta") || return 1
    fm_lock_acquire_wait "$child_lock" || return 1
    if [ ! -f "$meta" ] || [ -L "$meta" ] || [ -e "$STATE/$child_id.backlog-close" ] || [ -L "$STATE/$child_id.backlog-close" ]; then
      fm_lock_release "$child_lock" || true
      continue
    fi
    if ! fm_backlog_worker_meta_valid "$meta" "" "$STATE"; then
      fm_lock_release "$child_lock" || true
      return 1
    fi
    bound=$(awk '/^pr=/ { value = substr($0, 4) } END { print value }' "$meta" 2>/dev/null || true)
    if [ "$(fm_role_scope_norm "$bound")" = "$target_url" ]; then
      tmp_prefix="${FM_TEST_STACK_META_TMP_PREFIX:-$STATE/.$child_id.meta.restack}"
      tmp_meta=$(umask 077; mktemp "${tmp_prefix}.XXXXXX" 2>/dev/null || true)
      if [ -z "$tmp_meta" ]; then
        fm_lock_release "$child_lock" || true
        printf 'actionable: stacked-child-restack: could not stage pr_head=%s update for %s; retry bin/fm-pr-merge.sh to converge child metadata\n' \
          "$new_sha" "$meta" >&2
        return 1
      fi
      if ! awk -v head="$new_sha" '
        BEGIN { replaced = 0 }
        /^pr_head=/ { print "pr_head=" head; replaced = 1; next }
        { print }
        END { if (!replaced) print "pr_head=" head }
      ' "$meta" > "$tmp_meta" || ! chmod 600 "$tmp_meta" || ! mv -f "$tmp_meta" "$meta"; then
        rm -f -- "$tmp_meta" 2>/dev/null || true
        fm_lock_release "$child_lock" || true
        printf 'actionable: stacked-child-restack: could not persist pr_head=%s update for %s; retry bin/fm-pr-merge.sh to converge child metadata\n' \
          "$new_sha" "$meta" >&2
        return 1
      fi
    fi
    fm_lock_release "$child_lock" || true
  done
  return 0
}

_github_prepare_stacked_children_impl() {
  local head_owner head_repo head_repo_norm base_repo_norm
  local p1 p2 p3 discovered_json discovered_count=0 has_prior_journal=false
  local project_repo hold_task c_num c_sha fetched_sha norm_url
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
    local enum_ok=1
    p1=$(github_list_open_children_for_base "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF") || enum_ok=0
    if [ "$enum_ok" -eq 1 ]; then
      p2=$(github_list_open_children_for_base "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF") || enum_ok=0
    fi
    if [ "$enum_ok" -eq 1 ] && [ "$p1" != "$p2" ]; then
      p3=$(github_list_open_children_for_base "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF") || enum_ok=0
    fi
    if [ "$enum_ok" -ne 1 ]; then
      printf 'error: refusing merge of fork PR %s: could not enumerate open stacked children in %s/%s for base %s\n' \
        "$URL" "$head_owner" "$head_repo" "$FM_PR_GITHUB_HEAD_REF" >&2
      return 1
    fi
    if [ "$p1" != "$p2" ]; then
      if [ "$p2" != "$p3" ]; then
        printf 'error: refusing merge of fork PR %s: open stacked children in %s/%s did not stabilize across quiescence reads\n' \
          "$URL" "$head_owner" "$head_repo" >&2
        return 1
      fi
      p1=$p2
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
  if ! discovered_json=$(python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" discover-bfs \
      "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$FM_PR_GITHUB_HEAD_REF" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE"); then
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
    # calling the forge merge command.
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
  norm_url=$(fm_role_scope_norm "$URL")
  python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" write-journal \
    "$JOURNAL_PATH" "$ID" "$TASKLESS" "$norm_url" "${FM_PR_MERGE_AUTHORITY:-}" \
    "$project_repo" "$FM_STACK_VERIFIED_REMOTE" "$FM_STACK_VERIFIED_PUSH_URL" \
    "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$FM_PR_MERGE_HEAD" "$FM_PR_GITHUB_BASE" "$discovered_json" || return 1
}

_github_restack_stacked_children_impl() {  # <journal-path> <landed-key> <fresh-base-sha> <project-repo> <verified-remote> <verified-push-url>
  local jpath=$1 landed_key=$2 fresh_base_sha=$3 repo=$4 v_remote=$5 v_push_url=$6
  local hold_task="stacked-pr-$PR_NUMBER"
  local ready_file step_out action f_num f_url f_new_sha f_old_sha

  ready_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-restack-ready.XXXXXX") || return 1
  # Pre-wave live probe for both already-"restacked" and "pending" nodes.
  if ! python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" prewave-probe \
      "$jpath" "$landed_key" "$fresh_base_sha" "$repo" "$v_remote" "$v_push_url" \
      "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$SCRIPT_DIR/fm-custody.sh" "$hold_task" "$ready_file"; then
    rm -f -- "$ready_file"
    return 1
  fi

  # Dynamic Kahn's topological wave loop: each Python step processes at most one
  # child up to finalize_restacked_child_meta (so bash executes the locked local
  # metadata finalizer before persisting status="restacked"), repeating waves
  # until convergence.
  while :; do
    step_out=$(python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" restack-step \
      "$jpath" "$landed_key" "$repo" "$v_remote" "$v_push_url" \
      "$PR_OWNER" "$PR_REPO" "$PR_NUMBER" "$SCRIPT_DIR/fm-custody.sh" "$hold_task" "$ready_file") || {
      rm -f -- "$ready_file"
      return 1
    }
    action=${step_out%%$'\t'*}
    case "$action" in
      FINALIZE)
        IFS=$'\t' read -r _ f_num f_url f_new_sha f_old_sha <<EOF
$step_out
EOF
        if ! finalize_restacked_child_meta "$f_url" "$f_new_sha"; then
          rm -f -- "$ready_file"
          return 1
        fi
        python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" finalize-node \
          "$jpath" "$landed_key" "$ready_file" "$f_num" "$f_new_sha" "$f_old_sha" || {
          rm -f -- "$ready_file"
          return 1
        }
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
  local close_mode close_call close_rc=0 prune_ready=true meta_kind meta_pr

  pm_state=$(python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" post-merge-state "$jpath" "$landed_key") || return 1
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
    python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" mark-post-merge "$jpath" outcome_reported "$outcome_rc" || return 1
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
        *)
          printf 'actionable: the merge of %s stands, but its close step failed with status %s, so the backlog items it names may be left open; retry: %s\n' \
            "$URL" "$close_rc" "${close_call[*]+"${close_call[*]}"}" >&2
          return 1
          ;;
      esac
    fi
    python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" mark-post-merge "$jpath" close_items_done || return 1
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
      python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" mark-post-merge "$jpath" prune_armed || return 1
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
    python3 "$SCRIPT_DIR/fm_pr_merge_stacked.py" mark-unmatched-manual "$JOURNAL_PATH" "$live_head" "$live_base" || return 1
  fi
  github_complete_restack_post_merge "$JOURNAL_PATH" "$landed_key" || return 1
}

_github_recover_stacked_journal_impl() {
  [ "$PROVIDER" = github ] || return 0
  local live_json live_fields live_state live_merged_at live_head live_base live_mc meta_pr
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
