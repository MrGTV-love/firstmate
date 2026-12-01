#!/usr/bin/env bash
# fm-captain-hold.sh - CLI delegator to bin/fm_hold_ledger.py.
#
# Preserves the executable bin/fm-captain-hold.sh entrypoint and CLI contract
# while delegating all hold ledger state, locking, queries, and backlog
# projections to bin/fm_hold_ledger.py.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -I "$SCRIPT_DIR/fm_hold_ledger.py" "$@"
