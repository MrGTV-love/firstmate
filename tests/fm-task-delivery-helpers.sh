#!/usr/bin/env bash
# Shared fixtures for the delivery-contract test groups:
# tests/fm-task-delivery.test.sh, tests/fm-task-delivery-dod.test.sh, and
# tests/fm-retired-spawn-brief-pr-size-budget.test.sh.
# This file defines no test cases. Each fake home it builds carries a fake
# `tmux` that exits non-zero, so a spawn that clears every brief and delivery
# check still creates no window or worktree.
# The groups that source this file read globals it assigns, so they read as
# "unused" here.
# shellcheck disable=SC2034
set -u


# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
BRIEF="$ROOT/bin/fm-brief.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
PROJECT_MODE="$ROOT/bin/fm-project-mode.sh"
MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-delivery)

# A home with one registered project, one project directory, and a fake tmux that
# refuses, so a spawn that clears the delivery checks still creates nothing.
# Echoes "<home>|<project-dir>|<fakebin>".
make_home() {  # <name> [<registry-line>...]
  local name=$1 home projects fakebin
  shift
  home="$TMP_ROOT/$name/home"
  projects="$TMP_ROOT/$name/projects"
  fakebin="$TMP_ROOT/$name/bin"
  mkdir -p "$home/data" "$home/state" "$home/config" "$projects/proj" "$fakebin"
  git -C "$projects/proj" init -q || fail "could not initialize project fixture"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$home/data/projects.md"
  fi
  printf '%s\n' "$home|$projects/proj|$fakebin"
}

write_brief() {  # <home> <id> [<recorded-mode>]
  local home=$1 id=$2 mode=${3:-}
  mkdir -p "$home/data/$id"
  {
    printf 'You are a crewmate.\n\n# Task\n## Captain'\''s intent\nExercise the delivery contract.\n\n## Firstmate spec\nVerify the selected delivery behavior.\n\n# Definition of done\n'
    [ -z "$mode" ] || printf 'Delivery contract: mode=%s\n' "$mode"
  } > "$home/data/$id/brief.md"
}

fill_task_subsections() {  # <file> <intent> <spec>
  local file=$1 intent=$2 spec=$3 content
  content=$(cat "$file")
  content=${content//'{TASK}'/$intent}
  content=${content//'{FIRSTMATE_SPEC}'/$spec}
  # These fixtures answer the scaffold's exclusion list the way a task with no
  # exclusions does.
  content=$(printf '%s\n' "$content" | awk '
    { print }
    $0 == "### Out of scope" { print "None." }
  ')
  printf '%s\n' "$content" > "$file"
}

# Fills the Task subsections and the task Definition of Done, so a spawn gets
# past every brief-content refusal.
fill_brief_subsections() {  # <file> <intent> <spec>
  fill_task_subsections "$@"
  fill_whole_dod "$1"
}

run_spawn() {  # <home> <fakebin> <spawn-args...>
  local home=$1 fakebin=$2
  shift 2
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/projects-unused" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

fill_dod_placeholder() {  # <file> <token> <text>
  local file=$1 token=$2 text=$3 content
  content=$(cat "$file")
  content=${content//"$token"/$text}
  printf '%s\n' "$content" > "$file"
}

# Inserts a "DoD file:" line directly under the task section title.
add_dod_file_line() {  # <brief> <path>
  awk -v line="DoD file: $2" '{ print } $0 == "## Definition Of Done (task)" { print line }' "$1" > "$1.new"
  mv "$1.new" "$1"
}

fill_whole_dod() {  # <file>
  local token
  for token in '{DOD_CAPABILITY}' '{DOD_SUPPORTING_ITEMS}' '{DOD_HARD_GATES}' '{DOD_HONESTY_RULE}'; do
    fill_dod_placeholder "$1" "$token" "Filled for the test."
  done
  fill_dod_placeholder "$1" '{DOD_MANDATORY_ITEMS}' "$(fm_test_dod_item M1)"
}
