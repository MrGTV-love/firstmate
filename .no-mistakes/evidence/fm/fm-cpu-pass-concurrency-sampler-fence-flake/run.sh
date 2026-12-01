#!/bin/bash
# usage: run.sh <test-file> <out-file> <cases...>
S="$(cd "$(dirname "$0")" && pwd)"; f="$1"; out="$2"; shift 2
{ echo "### file: $f"; echo "### commit: $(git rev-parse HEAD)"; echo "### cases: $*"; echo "### load at start: $(uptime)"; } > "$out"
FM_CPU_POOL_DIR="$S/pool" FM_CONC_N=2 FM_CONC_LANES=4 FM_CONC_ROUNDS=5 FM_CONC_WORK=0.15 FM_CONC_BURNERS=1 \
  bin/fm-cpu-pass.sh run --passes 3 --label nm-test-conc -- \
  bin/fm-proc-budget.sh -- python3 "$f" "$PWD" "$S/run" "$(command -v python3)" "$@" >> "$out" 2>&1
code=$?
{ echo "### exit code: $code"; echo "### load at end: $(uptime)"; } >> "$out"
exit $code
