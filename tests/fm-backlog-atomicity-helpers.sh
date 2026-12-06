# shellcheck shell=bash
# Shared fixtures for tests/fm-backlog-atomicity.test.sh and
# tests/fm-backlog-atomicity-phase.test.sh: a home with a real backlog and
# project clone, backlog row helpers, task records, and the spawn entry point.
: "${ROOT:?}" "${TMP_ROOT:?}" "${SPAWN:?}"

# A home with a real backlog, a real project clone with an origin, a pooled
# worktree, and stubs for every tool the spawn path shells out to.
make_home() {  # <name> [task-id...]
  local name=$1 case_dir home fakebin id
  shift
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  fakebin=$(fm_fakebin "$case_dir")
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' claude > "$home/config/crew-harness"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
    > "$home/data/backlog.md"
  # Pin the adapter per case: without it fm_tasks_axi_backend would fall through
  # to the developer's ambient tasks-axi config and silently exercise a
  # different transition path.
  cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  for id in "$@"; do
    mkdir -p "$home/data/$id"
    cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise backlog dispatch for $id.

## Firstmate spec
Verify the atomic backlog transition.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
  done

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;; esac
case "${1:-}" in display-message) printf 'firstmate\n'; exit 0 ;; esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh gh-axi no-mistakes

  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  git -C "$case_dir/project" worktree add --quiet -b pooled "$case_dir/wt"

  printf '%s\n' "$case_dir"
}

home_of() { printf '%s/home\n' "$1"; }
backlog_of() { printf '%s/home/data/backlog.md\n' "$1"; }

add_item() {  # <case-dir> <id> [kind]
  tasks-axi add "$2" "item for $2" --kind "${3:-ship}" --file "$(backlog_of "$1")" >/dev/null
}

start_item() {  # <case-dir> <id>
  tasks-axi start "$2" --file "$(backlog_of "$1")" >/dev/null
}

row_state() {  # <case-dir> <id>
  tasks-axi show "$2" --file "$(backlog_of "$1")" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

write_task_meta() {  # <case-dir> <id> <kind> <mode> [extra-line...]
  local case_dir=$1 id=$2 kind=$3 mode=$4
  shift 4
  fm_write_meta "$(home_of "$case_dir")/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "harness=claude" \
    "kind=$kind" \
    "mode=$mode" \
    "yolo=off" \
    "$@"
}

run_spawn() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  # A claude spawn pre-registers workspace trust in the launching user's own
  # store (bin/fm-claude-trust.sh), so it runs against a throwaway HOME;
  # without it this suite would write the developer's real ~/.claude.json.
  mkdir -p "$case_dir/user-home"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$(home_of "$case_dir")" HOME="$case_dir/user-home" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$case_dir/wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

run_ship_spawn() {  # <case-dir> <id>
  local case_dir=$1 id=$2
  run_spawn "$case_dir" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}
