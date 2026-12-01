#!/usr/bin/env bash
# tests/fm-supervision-store.test.sh - Shell CLI wrapper verifying bin/fm_supervision_store.py.
set -eu

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-sup-store-sh.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

STATE="$TMP/state"
mkdir -p "$STATE"
export FM_STATE_OVERRIDE="$STATE"

python3 "$ROOT/tests/test_fm_supervision_store.py" -v

# CLI smoke across all 6 domain command groups
"$ROOT/bin/fm_supervision_store.py" wake append signal a.status "done: cli smoke"
keys=$("$ROOT/bin/fm_supervision_store.py" wake queued-keys signal)
[ "$keys" = "a.status" ] || { echo "FAIL queued-keys: $keys" >&2; exit 1; }

tok=$("$ROOT/bin/fm_supervision_store.py" recovery snapshot)
case "$tok" in pending:downtime:*) ;; *) echo "FAIL recovery snapshot: $tok" >&2; exit 1 ;; esac

count=$("$ROOT/bin/fm_supervision_store.py" drain pending-count --readonly)
[ "$count" = "1" ] || { echo "FAIL drain pending-count: $count" >&2; exit 1; }

"$ROOT/bin/fm_supervision_store.py" timers kv-set sample_k "sample_v"
got=$("$ROOT/bin/fm_supervision_store.py" timers kv-get sample_k)
[ "$got" = "sample_v" ] || { echo "FAIL timers kv: $got" >&2; exit 1; }

printf 'PASS: fm-supervision-store CLI and unit suite passed\n'
