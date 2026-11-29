#!/usr/bin/env bash
# Usage: probe.sh <tree-root> <label> <brief>...
root=$1; label=$2; shift 2
for b in "$@"; do
  name=$(basename "$b" .md)
  out=$(cd /tmp && bash "$root/bin/fm-dod-lib.sh" --verification-plan "$b" 2>&1); rc=$?
  chk=$(bash -c '. "$1/bin/fm-dod-lib.sh"; fm_brief_task_dod_problem "$2"; echo "[task_dod_problem rc=$?]"' _ "$root" "$b" 2>&1)
  verdict=$([ $rc -eq 0 ] && echo PLAN-BUILT || echo PLAN-REFUSED)
  printf '=== %-6s %-34s %s (rc=%s)\n' "$label" "$name" "$verdict" "$rc"
  if [ $rc -ne 0 ]; then printf '%s\n' "$out" | head -3 | sed 's/^/    plan: /'; fi
  printf '%s\n' "$chk" | head -3 | sed 's/^/    check: /'
done
