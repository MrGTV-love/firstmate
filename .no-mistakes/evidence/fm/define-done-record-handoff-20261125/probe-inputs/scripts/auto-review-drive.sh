#!/usr/bin/env bash
# Drives the real bin/fm-pr-auto-review.py step/state on a sandboxed PR whose brief names two DoD files.
W=$1
. "$W/tests/fm-pr-merge-helpers.sh"
for scenario in conflicting-pointer single-pointer; do
  case_dir=$(auto_case "ev-$scenario")
  printf 'G1 First criteria fixture.\n' > "$case_dir/home/data/first-dod.md"
  printf 'G2 Second criteria fixture.\n' > "$case_dir/home/data/second-dod.md"
  if [ $scenario = conflicting-pointer ]; then
    auto_write_brief "$case_dir" "$(printf 'DoD file: %s\nDoD file: %s' "$case_dir/home/data/first-dod.md" "$case_dir/home/data/second-dod.md")"
  else
    auto_write_brief "$case_dir" "DoD file: $case_dir/home/data/first-dod.md"
  fi
  auto_step "$case_dir"; auto_step "$case_dir"
  echo "## $scenario"
  echo "  readers dispatched: $(auto_calls "$case_dir")"
  echo "  merges: $(auto_merges "$case_dir")"
  echo "  state: $(auto_state "$case_dir" | sed "s#$case_dir#<case>#g")"
done
rm -rf "$TMP_ROOT"
