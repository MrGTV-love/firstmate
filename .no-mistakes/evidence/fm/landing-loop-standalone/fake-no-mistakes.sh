#!/usr/bin/env bash
# Disposable `no-mistakes` stand-in for the lab: `rerun` really merges origin/<base>
# into the checked-out branch and pushes it (what a passing rerun does for a stale base).
set -u
br=$(git rev-parse --abbrev-ref HEAD)
runs="$FORGE_DIR/nm-runs"
mkdir -p "$runs"
if [ "${1:-}" = axi ] && [ "${2:-}" = status ]; then
  if [ "${3:-}" = --run ]; then
    printf 'id: "%s"\nstatus: %s\nbranch: %s\n' "$4" "$(cat "$runs/$4" 2>/dev/null || echo running)" "$br"
  else
    printf 'id: "01PRIORRUN%s"\nstatus: completed\nbranch: %s\n' "$(printf %s "$br" | cksum | cut -c1-6)" "$br"
  fi
  exit 0
fi
printf '%s :: no-mistakes %s\n' "$PWD" "$*" >> "$FORGE_DIR/nm-calls.log"
if [ "${1:-}" = rerun ]; then
  if [ "${NM_FAIL_BRANCH:-}" = "$br" ]; then
    printf 'simulated rerun failure on %s\n' "$br" >&2
    exit 1
  fi
  if [ "${NM_NOPUSH_BRANCH:-}" = "$br" ]; then
    id="01LABNOPUSH$(git rev-parse --short=8 HEAD | tr a-f A-F)"
    printf 'completed\n' > "$runs/$id"
    printf '  ✓ Rerun started for %s %s\n' "$br" "$id"
    exit 0
  fi
  git fetch -q origin main && git merge -q --no-edit origin/main && git push -q origin "$br" || exit 1
  id="01LAB$(git rev-parse --short=10 HEAD | tr a-f A-F)"
  printf 'completed\n' > "$runs/$id"
  printf '  ✓ Rerun started for %s %s\n' "$br" "$id"
  exit 0
fi
exit 1
