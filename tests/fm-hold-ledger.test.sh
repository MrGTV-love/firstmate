#!/usr/bin/env bash
# Fast behavioral unit and contract suite for bin/fm_hold_ledger.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

exec python3 "$SCRIPT_DIR/fm_hold_ledger_test.py" -v
