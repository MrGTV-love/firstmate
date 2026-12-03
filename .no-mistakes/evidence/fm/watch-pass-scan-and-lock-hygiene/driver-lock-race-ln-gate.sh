#!/bin/bash
# pause only the contender, before its symlink call and again right after it
[ -n "${FM_GATE_DIR:-}" ] || exec /bin/ln "$@"
hold() { i=0; while [ ! -e "$FM_GATE_DIR/$1" ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i+1)); done; }
: > "$FM_GATE_DIR/arrived"; hold go
/bin/ln "$@"; rc=$?
: > "$FM_GATE_DIR/linked"; hold go2
exit $rc
