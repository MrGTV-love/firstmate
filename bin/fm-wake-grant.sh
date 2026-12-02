#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
STORE_BIN="$SCRIPT_DIR/fm_supervision_store.py"

case "${1:-}" in
  activate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    case "$pid" in ''|*[!0-9]*|1) exit 2 ;; esac
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    "$STORE_BIN" grant activate --state "$STATE" "$pid" "$generation"
    ;;
  publish)
    generation=${2:-}
    [ "$#" -gt 2 ] || exit 2
    case "$generation" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
    shift 2
    for seq in "$@"; do
      case "$seq" in ''|*[!0-9]*) exit 2 ;; esac
    done
    "$STORE_BIN" grant publish --state "$STATE" "$generation" "$@"
    ;;
  release)
    generation=${2:-}
    [ "$#" -eq 2 ] || exit 2
    "$STORE_BIN" grant release --state "$STATE" "$generation"
    ;;
  deactivate)
    pid=${2:-}
    generation=${3:-}
    [ "$#" -eq 3 ] || exit 2
    "$STORE_BIN" grant deactivate --state "$STATE" "$pid" "$generation"
    ;;
  *)
    echo "usage: fm-wake-grant.sh activate PID GENERATION | publish GENERATION SEQUENCE... | release GENERATION | deactivate PID GENERATION" >&2
    exit 2
    ;;
esac
