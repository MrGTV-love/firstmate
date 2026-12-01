#!/usr/bin/env bash
# Claude Code hook adapter for Firstmate's zero-context per-turn skill picker.
# Usage:
#   bin/fm-claude-skill-hook.sh [--event submit|compact] [--help] < hook-event.json
#   bin/fm-claude-skill-hook.sh --exec-claude [--] [claude args...]
#   bin/fm-claude-skill-hook.sh --exec-omp [--] [omp args...]
#
# Handles:
#   - --exec-claude / --exec-omp: start an interactive session. With
#     <config>/zero-context-skills present or FM_ZERO_CONTEXT_SKILLS=1, claude gets
#     --disable-slash-commands plus a --settings value that adds this script's
#     UserPromptSubmit and SessionStart(compact) hooks to any --settings the caller
#     passed, and omp gets a private --config overlay (skills.manualSkills ["*"],
#     skills.enableSkillCommands) plus -e extensions/omp-zero-ctx-skill-picker.ts.
#     Otherwise the tool is exec'd with the caller's arguments unchanged.
#     CLAUDE_LAUNCH_BIN and OMP_BIN name the executables (default claude, omp).
#   - A UserPromptSubmit prompt that is a Firstmate doorbell naming a record in
#     FM_SKILL_STATE_DIR/operational-inbox is replaced by that record's body
#     (the launch brief) before selection.
#   - UserPromptSubmit (default / --event submit): runs bin/fm-skill-turn.mjs select
#     and returns hookSpecificOutput.additionalContext carrying delivered <active-skill>
#     blocks and any <mandatory-skill-candidate> near-miss notices.
#   - SessionStart with source=="compact" (or --event compact): runs
#     bin/fm-skill-turn.mjs compact to clear inline dedup state while keeping active_skills.
#
# Environment overrides (all optional):
#   FM_HOME                  Firstmate home for .env key lookup and default config dir.
#   FM_CONFIG_OVERRIDE       Explicit config dir (overrides FM_HOME/config).
#   FM_SKILL_STATE_DIR       Directory holding per-session skill state and lockfiles.
#   FM_SKILL_SESSION_ID      Override session_id (defaults to hook JSON .session_id).
#   FM_SKILL_WORKSPACE       Override workspace path (defaults to hook JSON .cwd or PWD).
#   FM_SKILL_CACHE_PATH      Override compiled index cache path.
#   FM_SKILL_EXTRA_ROOTS     Colon-separated label=path entries passed to --root.
#   FM_SKILL_ONLY_ROOTS=1    Restrict discovery strictly to FM_SKILL_EXTRA_ROOTS.
#   FM_SKILL_PROFILE         Optional profile override (recall|precision).
#   FM_SKILL_RECEIPT_LOG     Optional JSONL file to append full picker receipts for grading.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)

fm_home=${FM_HOME:-$FM_ROOT}
config_dir=${FM_CONFIG_OVERRIDE:-$fm_home/config}
state_dir=${FM_SKILL_STATE_DIR:-${HOME}/.cache/fm-skills/sessions}

exec_interactive() {  # <claude|omp> [--] [args...]
  local tool=$1 hook_cmd hooks base='{}' settings overlay
  local -a args=()
  shift
  [ "${1:-}" != -- ] || shift
  if [ ! -f "$config_dir/zero-context-skills" ] && [ "${FM_ZERO_CONTEXT_SKILLS:-0}" != 1 ]; then
    case "$tool" in
      claude) exec "${CLAUDE_LAUNCH_BIN:-claude}" "$@" ;;
      omp) exec "${OMP_BIN:-omp}" "$@" ;;
    esac
  fi
  if [ "$tool" = omp ]; then
    (umask 077 && mkdir -p "$state_dir") || exit 1
    overlay="$state_dir/omp-zero-context-skills.yml"
    (umask 077 && printf '%s\n' '{"skills":{"manualSkills":["*"],"enableSkillCommands":true}}' >"$overlay") || exit 1
    exec env FM_HOME="$fm_home" FM_CONFIG_OVERRIDE="$config_dir" FM_SKILL_STATE_DIR="$state_dir" \
      "${OMP_BIN:-omp}" --config "$overlay" -e "$FM_ROOT/extensions/omp-zero-ctx-skill-picker.ts" "$@"
  fi
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --settings)
        [ "$#" -ge 2 ] || { echo "error: --settings requires a value" >&2; exit 1; }
        base=$2
        shift 2
        ;;
      --settings=*)
        base=${1#--settings=}
        shift
        ;;
      *)
        args+=("$1")
        shift
        ;;
    esac
  done
  case "$base" in
    '{'*) ;;
    *) base=$(cat -- "$base") || { echo "error: could not read the --settings file" >&2; exit 1; } ;;
  esac
  hook_cmd=$(printf 'FM_HOME=%q FM_CONFIG_OVERRIDE=%q FM_SKILL_STATE_DIR=%q %q' "$fm_home" "$config_dir" "$state_dir" "$SCRIPT_DIR/fm-claude-skill-hook.sh")
  hooks=$(jq -cn --arg cmd "$hook_cmd" '{
    UserPromptSubmit: [{hooks: [{type: "command", command: ($cmd + " --event submit")}]}],
    SessionStart: [{matcher: "compact", hooks: [{type: "command", command: ($cmd + " --event compact")}]}]
  }') || exit 1
  settings=$(jq -c --argjson add "$hooks" '
    .hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + $add.UserPromptSubmit) |
    .hooks.SessionStart = ((.hooks.SessionStart // []) + $add.SessionStart)
  ' <<<"$base") || { echo "error: --settings is not a JSON object" >&2; exit 1; }
  exec "${CLAUDE_LAUNCH_BIN:-claude}" --disable-slash-commands --settings "$settings" ${args[@]+"${args[@]}"}
}

EVENT_MODE="auto"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --exec-claude)
      shift
      exec_interactive claude "$@"
      ;;
    --exec-omp)
      shift
      exec_interactive omp "$@"
      ;;
    --event)
      [ "$#" -ge 2 ] || { echo "error: --event requires a value" >&2; exit 1; }
      EVENT_MODE=$2
      shift 2
      ;;
    --help | -h)
      sed -n '2,38p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

payload=$(cat || true)
if [ -z "$payload" ]; then
  printf '{}\n'
  exit 0
fi

hook_event=$(jq -r '.hook_event_name // ""' <<<"$payload" 2>/dev/null || true)
session_source=$(jq -r '.source // ""' <<<"$payload" 2>/dev/null || true)
session_id=${FM_SKILL_SESSION_ID:-$(jq -r '.session_id // "default"' <<<"$payload" 2>/dev/null || printf 'default')}
workspace=${FM_SKILL_WORKSPACE:-$(jq -r '.cwd // ""' <<<"$payload" 2>/dev/null || true)}
[ -n "$workspace" ] || workspace=$PWD

if [ "$EVENT_MODE" = "compact" ] || { [ "$EVENT_MODE" = "auto" ] && [ "$hook_event" = "SessionStart" ] && [ "$session_source" = "compact" ]; }; then
  compact_out=$(node "$SCRIPT_DIR/fm-skill-turn.mjs" compact \
    --session-id "$session_id" \
    --state-dir "$state_dir" 2>/dev/null) || compact_out='{"reset":false}'
  if [ -n "${FM_SKILL_RECEIPT_LOG:-}" ]; then
    jq -cn --arg event "compact" --arg session "$session_id" --argjson result "$compact_out" \
      '{event: $event, session_id: $session, result: $result}' >>"$FM_SKILL_RECEIPT_LOG" 2>/dev/null || true
  fi
  printf '{}\n'
  exit 0
fi

if [ "$EVENT_MODE" = "auto" ] && [ "$hook_event" = "SessionStart" ]; then
  printf '{}\n'
  exit 0
fi

prompt=$(jq -r '.prompt // ""' <<<"$payload" 2>/dev/null || true)
if [ -z "$prompt" ]; then
  printf '{}\n'
  exit 0
fi

# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"
record_path=''
while IFS= read -r prompt_line; do
  if fm_operational_doorbell_path "$prompt_line" record_path &&
    record_body=$(FM_STATE_OVERRIDE="$state_dir" fm_operational_main open "$record_path" && printf x); then
    prompt=${record_body%x}
    break
  fi
done <<<"$prompt"

assistant_summary=$(jq -r '.assistant_summary // ""' <<<"$payload" 2>/dev/null || true)
turn_id=$(jq -r '.turn_id // .message_id // ""' <<<"$payload" 2>/dev/null || true)

turn_args=(
  select
  --session-id "$session_id"
  --workspace "$workspace"
  --harness claude
  --fm-home "$fm_home"
  --fm-root "$FM_ROOT"
  --config-dir "$config_dir"
  --state-dir "$state_dir"
)

if [ -n "$turn_id" ]; then
  turn_args+=(--turn-id "$turn_id")
fi
if [ -n "${FM_SKILL_CACHE_PATH:-}" ]; then
  turn_args+=(--cache "$FM_SKILL_CACHE_PATH")
fi
if [ -n "${FM_SKILL_PROFILE:-}" ]; then
  turn_args+=(--profile "$FM_SKILL_PROFILE")
fi
if [ "${FM_SKILL_ONLY_ROOTS:-0}" = "1" ]; then
  turn_args+=(--only-roots)
fi
if [ -n "${FM_SKILL_EXTRA_ROOTS:-}" ]; then
  IFS=':' read -r -a extra_roots <<<"$FM_SKILL_EXTRA_ROOTS"
  for spec in "${extra_roots[@]}"; do
    [ -n "$spec" ] || continue
    turn_args+=(--root "$spec")
  done
fi

turn_input=$(jq -cn --arg prompt "$prompt" --arg summary "$assistant_summary" \
  '{prompt: $prompt, assistant_summary: $summary}')

result_json=$(node "$SCRIPT_DIR/fm-skill-turn.mjs" "${turn_args[@]}" <<<"$turn_input" 2>/dev/null) || {
  printf '{}\n'
  exit 0
}

if [ -n "${FM_SKILL_RECEIPT_LOG:-}" ]; then
  jq -cn --arg event "submit" --arg session "$session_id" --argjson result "$result_json" \
    '{event: $event, session_id: $session, turn_id: $result.turn_id, result: $result}' >>"$FM_SKILL_RECEIPT_LOG" 2>/dev/null || true
fi

rendered=$(jq -r '.rendered_context // ""' <<<"$result_json" 2>/dev/null || true)
if [ -z "$rendered" ]; then
  printf '{}\n'
  exit 0
fi

jq -cn --arg ctx "$rendered" \
  '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $ctx}}'
