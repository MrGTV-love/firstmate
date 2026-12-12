#!/usr/bin/env bash
# Captain ask check for a primary session's turn end.
# docs/turnend-guard.md "Captain ask check" owns the contract.
#
# Usage: <turn-end payload> | fm-captain-ask-hook.sh --claude|--agy
#
# Prints the corrective continuation reason on stdout when the final reply's
# closing paragraph asks the captain to choose or confirm, and prints nothing
# otherwise; each turn-end adapter renders the reason in its native form.
# bin/fm-captain-ask-check.py owns detection, the reason text, and transcript
# reading.
#   --claude  text is the Stop payload's last_assistant_message
#             (bin/fm-turnend-guard.sh --claude blocks with exit 2).
#   --agy     text is the newest PLANNER_RESPONSE in the payload's
#             transcriptPath (bin/fm-turnend-guard-agy.sh continues the turn).
#
# One continuation per ask: the reason carries a fresh nonce, and a
# per-session marker under the state directory holds it. Only the turn end of
# the continuation that reason forced consumes the marker: there the newest
# turn-starting transcript entry is the harness's Stop hook feedback carrying
# the nonce. Any other turn end - a captain message, or a hook-driven wake after
# an interrupted continuation - finds the marker stale, removes it, and is
# checked normally. A payload without a readable transcript cannot bound a
# continuation, so the check stands down for it.
# Exit status is always 0. Any missing tool, unreadable input or unwritable
# marker prints nothing: the check declines to force a continuation, and the
# calling guard's own decisions run unchanged.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CHECK="$SCRIPT_DIR/fm-captain-ask-check.py"

MODE=${1:-}
case "$MODE" in --claude|--agy) ;; *) cat >/dev/null 2>&1; exit 0 ;; esac
HARNESS=${MODE#--}
PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

if [ "$HARNESS" = claude ]; then
  SESSION=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // empty | strings' 2>/dev/null || true)
  TRANSCRIPT=$(printf '%s' "$PAYLOAD" | jq -r '.transcript_path // empty | strings' 2>/dev/null || true)
else
  SESSION=$(printf '%s' "$PAYLOAD" | jq -r '.conversationId // empty | strings' 2>/dev/null || true)
  TRANSCRIPT=$(printf '%s' "$PAYLOAD" | jq -r '.transcriptPath // empty | strings' 2>/dev/null || true)
fi
case "$SESSION" in ''|*[!A-Za-z0-9_-]*) exit 0 ;; esac
[ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] || exit 0
[ -d "$STATE" ] || exit 0
MARKER="$STATE/.captain-ask-continuation-$SESSION"

if [ -e "$MARKER" ]; then
  MARKED=$(cat "$MARKER" 2>/dev/null || true)
  rm -f "$MARKER" 2>/dev/null || exit 0
  case "$MARKED" in ''|*[!0-9a-f]*) ;; *)
    [ -n "$(python3 -I "$CHECK" --continuation "$HARNESS" "$TRANSCRIPT" "$MARKED" 2>/dev/null)" ] && exit 0 ;;
  esac
  # Otherwise the marker is stale, so this turn is checked normally below.
fi

NONCE=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
case "$NONCE" in ''|*[!0-9a-f]*) exit 0 ;; esac
if [ "$HARNESS" = claude ]; then
  REASON=$(printf '%s' "$PAYLOAD" | jq -r '.last_assistant_message // empty | strings' 2>/dev/null \
    | python3 -I "$CHECK" --text --nonce "$NONCE" 2>/dev/null || true)
else
  REASON=$(python3 -I "$CHECK" --agy-transcript "$TRANSCRIPT" --nonce "$NONCE" 2>/dev/null || true)
fi
[ -n "$REASON" ] || exit 0

# Without a marker the continuation's own turn end would be checked again, so an
# unwritable marker proves no loop bound and the check stands down.
printf '%s\n' "$NONCE" > "$MARKER" 2>/dev/null || exit 0
"$SCRIPT_DIR/fm-guard-event.sh" captain-ask-check deny --rule captain-ask-continuation \
  --session "$SESSION" >/dev/null 2>&1 || true
printf '%s\n' "$REASON"
exit 0
