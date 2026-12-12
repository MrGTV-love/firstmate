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
# per-session marker under the state directory holds it. The next turn end
# removes the marker, and is checked again only when the transcript shows the
# harness's Stop hook feedback carrying the nonce and, after it, new input - a
# captain message, or a hook-driven wake after an interrupted continuation. In
# every other case - the forced continuation's own turn end, or a marker or
# transcript that is damaged, incomplete or unreadable - the check declines, so
# a correction alone never leads to another one. A payload without a readable
# transcript cannot bound a continuation, so the check stands down for it.
# Exit status is always 0. Any missing tool, unreadable input or unwritable
# marker prints nothing: the check declines to force a continuation, and the
# calling guard's own decisions run unchanged. A check stopped by its time limit
# declines the same way and leaves no marker, so a stalled file read never holds
# up those decisions and the next turn end is checked normally.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CHECK="$SCRIPT_DIR/fm-captain-ask-check.py"

MODE=${1:-}
case "$MODE" in --claude|--agy) ;; *) cat >/dev/null 2>&1; exit 0 ;; esac
HARNESS=${MODE#--}
BOUNDED=${2:-}

if [ "$BOUNDED" != --bounded ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh" 2>/dev/null || exit 0
  # 1,800 whole-hook runs at 180 at once, over the largest real transcripts.
  # measured: value=30 date=2026-12-12 host=Mac-Studio margin=4 samples=5400 max=6.79 stopped=0 runaway=stalled-read-holding-up-the-guard
  ASK_CHECK_TIMEOUT_SECS=30
  # The payload travels on descriptor 3: the runner's timeout(1) mechanism
  # starts its command in the background, where a shell replaces stdin.
  FOUND=$(fm_run_timed "$ASK_CHECK_TIMEOUT_SECS" "$SCRIPT_DIR/fm-captain-ask-hook.sh" "$MODE" --bounded 3<&0 2>/dev/null) || exit 0
  [ -n "$FOUND" ] || exit 0
  # The check answers with its session and then the reason. Only an answer that
  # arrived in time puts the marker in place, so a check stopped at any point
  # leaves none.
  MARKER="$STATE/.captain-ask-continuation-${FOUND%%$'\n'*}"
  mv -f "$MARKER.new" "$MARKER" 2>/dev/null || exit 0
  printf '%s\n' "${FOUND#*$'\n'}"
  exit 0
fi

PAYLOAD=$(cat <&3 2>/dev/null || true)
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
[ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] && [ -r "$TRANSCRIPT" ] || exit 0
[ -d "$STATE" ] || exit 0
MARKER="$STATE/.captain-ask-continuation-$SESSION"

if [ -e "$MARKER" ]; then
  # It leaves its place before it is read, so a stalled read cannot meet it again.
  mv -f "$MARKER" "$MARKER.new" 2>/dev/null || exit 0
  MARKED=$(cat "$MARKER.new" 2>/dev/null) || MARKED=
  rm -f "$MARKER.new" 2>/dev/null
  # A marker other than the 16 lowercase hex characters this hook writes names
  # no feedback, so the check declines.
  case "$MARKED" in ''|*[!0-9a-f]*) exit 0 ;; esac
  [ "${#MARKED}" -eq 16 ] || exit 0
  # Only "no" - this marker's own feedback is there and new input follows it -
  # shows a later turn. "yes", "unknown" and no answer each decline.
  [ "$(python3 -I "$CHECK" --continuation "$HARNESS" "$TRANSCRIPT" "$MARKED" 2>/dev/null)" = no ] || exit 0
  # The marker is stale, so this turn is checked normally below.
fi

NONCE=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
case "$NONCE" in ''|*[!0-9a-f]*) exit 0 ;; esac
[ "${#NONCE}" -eq 16 ] || exit 0
if [ "$HARNESS" = claude ]; then
  REASON=$(printf '%s' "$PAYLOAD" | jq -r '.last_assistant_message // empty | strings' 2>/dev/null \
    | python3 -I "$CHECK" --text --nonce "$NONCE" 2>/dev/null || true)
else
  REASON=$(python3 -I "$CHECK" --agy-transcript "$TRANSCRIPT" --nonce "$NONCE" 2>/dev/null || true)
fi
[ -n "$REASON" ] || exit 0

# Without a marker the continuation's own turn end would be checked again, so an
# unwritable marker proves no loop bound and the check stands down.
rm -f "$MARKER.new" 2>/dev/null
printf '%s\n' "$NONCE" > "$MARKER.new" 2>/dev/null || exit 0
"$SCRIPT_DIR/fm-guard-event.sh" captain-ask-check deny --rule captain-ask-continuation \
  --session "$SESSION" >/dev/null 2>&1 || true
printf '%s\n%s\n' "$SESSION" "$REASON"
exit 0
