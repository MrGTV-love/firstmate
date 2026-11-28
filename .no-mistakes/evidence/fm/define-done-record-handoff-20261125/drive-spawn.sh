#!/usr/bin/env bash
# Drives the real bin/fm-spawn.sh against a disposable lab home.
# tmux is replaced on PATH by a stub that exits 1, so no worker is ever launched:
# every brief check runs in the real script before the launch step. FM_MEMORY_GUARD_BIN=true skips the
# host memory-pressure admission (unrelated to this change; the busy host refused with exit 75), as tests/lib.sh does.
set -u
: "${ROOT:?}" "${FM_HOME:?}" "${FAKEBIN:?}" "${EVENTS:?}"
export FM_HOME
PROJ=$FM_HOME/projects/proj
DOD_ITEM='M1 Source: captain. Expected: the thing works. Verify: run it. Edge/negative: bad input refused. Evidence place: transcript. Authority: grader'
fill() { # <brief> : fill task subsections and the task DoD
  local f=$1 c
  c=$(cat "$f")
  c=${c//'{TASK}'/Have the work done.}
  c=${c//'{FIRSTMATE_SPEC}'/Keep it small.}
  c=${c//'{DOD_CAPABILITY}'/Filled.}
  c=${c//'{DOD_SUPPORTING_ITEMS}'/Filled.}
  c=${c//'{DOD_HARD_GATES}'/Filled.}
  c=${c//'{DOD_HONESTY_RULE}'/Filled.}
  c=${c//'{DOD_MANDATORY_ITEMS}'/$DOD_ITEM}
  printf '%s\n' "$c" | awk '{print} $0=="### Out of scope"{print "None."}' > "$f"
}
spawn() { # <id> <args...>
  local id=$1; shift
  echo "\$ bin/fm-spawn.sh $id $PROJ claude $*"
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS FM_HOME="$FM_HOME" FM_GUARD_EVENT_LOG="$EVENTS" \
    FM_MEMORY_GUARD_BIN=/usr/bin/true FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-spawn.sh" "$id" "$PROJ" claude "$@" 2>&1 \
    | grep -E 'error|warning|refus|Reviewed|DoD' | grep -v '^\s*$' | head -12
  echo "launch-brief written: $(test -e "$FM_HOME/data/$id/launch-brief.md" && echo yes || echo no)"
  echo
}
