#!/usr/bin/env bash
# Drives the real bin/fm-pr-auto-review.py `step`/`state` verbs through the merge-test
# harness (disposable home, local bare origin, gh-axi mock, fake reader runner).
# Usage: bash live-auto-review-drive.sh <worktree>
set -u
WT=$1
# shellcheck source=/dev/null
. "$WT/tests/fm-pr-merge-helpers.sh"
eval "$(sed -n '/^AUTO_URL=/,/^test_auto_review_guard_readiness_gate()/p' "$WT/tests/fm-guard-readiness-merge.test.sh" | sed '$d')"
report() { printf '\n### %s\nmeta scope lines: %s\nreaders dispatched: %s\n$ fm-pr-auto-review.py state task-x1\n%s\n' "$1" \
  "$(grep guard_design_scope "$2/state/task-x1.meta" | tr '\n' ' ')" "$(auto_calls "$2")" "$(auto_state "$2")"; }
c=$(auto_case live-a1); cfg="$c/cfg.md"; echo '# cfg' > "$cfg"
printf 'guard_design_scope=strict\n' >> "$c/state/task-x1.meta"
FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c"; report "A1 Strict task, no readiness files -> step" "$c"
auto_write_strict_readiness "$c" "$cfg" "$(cat "$c/github-base")" "$(auto_sha "$c" h1)" gpt-5.1-codex claude-sonnet-5-5
FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c"; auto_wait "$c"; report "A2 same task after valid readiness written -> step" "$c"
c=$(auto_case live-a3); cfg="$c/cfg.md"; echo '# cfg' > "$cfg"
printf 'guard_design_scope=exempt-p12\n' >> "$c/state/task-x1.meta"; chmod 500 "$c/home/data/task-x1"
FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c"; auto_wait "$c"; chmod 700 "$c/home/data/task-x1"; report "A3 exempt-p12 task, record dir read-only, no readiness -> step" "$c"
c=$(auto_case live-a4); cfg="$c/cfg.md"; echo '# cfg' > "$cfg"
printf 'guard_design_scope=strict\nguard_design_scope=exempt-p12\n' >> "$c/state/task-x1.meta"
FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c"; report "A4 local meta strict then exempt-p12 (last-wins attempt) -> step" "$c"
c=$(auto_case live-a5); cfg="$c/cfg.md"; echo '# cfg' > "$cfg"
FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$c"; auto_wait "$c"; report "A5 ordinary non-guard task -> step" "$c"
