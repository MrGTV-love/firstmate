#!/usr/bin/env bash
# Finishing steps for bin/fm-branch-outcome.sh refusals, sourced by that script.
# Every refusal line itself stays in bin/fm-branch-outcome.sh; this file owns
# only the step text printed after one.
#
# The finishing step printed after a refusal line, one wording per cause so
# callers never guess and the wording cannot drift. It reuses the
# completing-command / human-only-exit labels of bin/fm-refuse-lib.sh without
# its event record. Paths are relative to the firstmate home. No step edits,
# truncates, or deletes the store: its header makes any repair the captain's.
outcome_next_step() { # <cause> [<value>...]
  local aside
  case "$1" in
    store)
      echo "human-only-exit: no command repairs state/branch-outcomes.jsonl (existing lines are never rewritten and truncation is a captain-approved manual act); leave it untouched and bring the captain its line count (wc -l) and the first line that does not parse or whose seq is not its line number (jq -R -r '(fromjson? | .seq) // \"bad\"' state/branch-outcomes.jsonl | awk '\$0 != NR { print NR; exit }'); if that prints nothing, the fault is a missing final newline or a bad field, so bring the last line (tail -n 1); the captain decides the repair" >&2
      ;;
    cursor-unreadable)
      echo "human-only-exit: state/.branch-outcomes-cursor must be a readable regular file; if it is one, restore its read permission (chmod u+r state/.branch-outcomes-cursor) and rerun; otherwise do not delete it and bring the captain ls -ld state/.branch-outcomes-cursor, because a lost cursor can hide or replay outcomes" >&2
      ;;
    cursor-value)
      echo "human-only-exit: the read cursor state/.branch-outcomes-cursor must hold one whole number from the processed marker (state/.branch-outcomes-processed, absent means 0) up to the store's last seq (tail -n 1 state/branch-outcomes.jsonl | jq .seq), and no command sets it; bring the captain its bytes (od -c state/.branch-outcomes-cursor) and both seqs: a lower value presents outcomes again, a higher one hides unread outcomes, so the captain chooses the value" >&2
      ;;
    cursor-ahead)
      echo "human-only-exit: the read cursor names seq $2 but the store ends at seq $3, so either the store lost rows or the cursor came from another home; do not edit either file and bring the captain both numbers; the captain decides whether to restore the missing rows or set the cursor back" >&2
      ;;
    marker)
      # An absent marker reads as 0, the safe direction (see the header).
      aside="state/.branch-outcomes-processed.bad-$(date +%s)"
      echo "completing-command: mv state/.branch-outcomes-processed $aside" >&2
      echo "because: run it from the firstmate home; it keeps the old marker for review, and an absent processed marker reads as 0, so every delivered captain outcome is presented again until main acknowledges it with mark-processed" >&2
      ;;
    marker-unreadable)
      echo "completing-command: chmod u+r state/.branch-outcomes-processed" >&2
      echo "because: run it from the firstmate home; if the marker is not a regular file, move it aside instead (mv state/.branch-outcomes-processed state/.branch-outcomes-processed.bad-$(date +%s)): an absent processed marker reads as 0, so delivered captain outcomes are presented again until acknowledged" >&2
      ;;
    read-beyond)
      echo "completing-command: bin/fm-branch-outcome.sh unread" >&2
      echo "because: the store ends at seq $2; present the rows it prints, then mark-read --through the highest seq you presented, never above $2" >&2
      ;;
    processed-beyond)
      echo "completing-command: bin/fm-branch-outcome.sh unprocessed" >&2
      echo "because: seq $2 is above the read cursor ($3), so it has not been presented yet; acknowledge a seq that command lists, and acknowledge seq $2 only after its presentation advances the read cursor" >&2
      ;;
    already-processed)
      echo "completing-command: bin/fm-branch-outcome.sh unprocessed" >&2
      echo "because: seq $2 is already acknowledged (the processed marker is $3), so nothing is left to do for it and the acknowledgement must not be repeated; that command lists any captain outcome still waiting" >&2
      ;;
    not-captain)
      echo "completing-command: bin/fm-branch-outcome.sh unprocessed" >&2
      echo "because: seq $2 is a routine outcome or not stored, and routine outcomes need no acknowledgement; acknowledge only a captain seq that command lists" >&2
      ;;
    order) # <cursor> <last>: the out-of-order presentation's own cause
      if [ "$2" -gt "$3" ]; then
        outcome_next_step cursor-ahead "$2" "$3"
      else
        outcome_next_step marker
      fi
      ;;
    lookup-missing)
      echo "completing-command: bin/fm-branch-outcome.sh list --recent 1" >&2
      echo "because: it prints the store's last outcome; seqs are gap-free from 1, so request only seqs at or below its seq" >&2
      ;;
  esac
}
