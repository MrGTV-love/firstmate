#!/usr/bin/env bash
# Diagnostic: time the sweeps of the real watcher checkpoint (8 s, FM_POLL=1, FM_CHECK_INTERVAL=1) with two plain registered checks.
# Usage: r2-sweep-timing.sh <repo root> ; prints each check run with seconds since checkpoint start and its sweep token (if any).
set -u
ROOT=${1:?root}
home=$(mktemp -d "${TMPDIR:-/tmp}/fm-r2-sweep.XXXXXX")
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/state" "$home/data" "$home/config" "$home/root"
# As tests/wake-helpers.sh does: a private FM_ROOT_OVERRIDE so no repo-root state is read.
export FM_ROOT_OVERRIDE="$home/root"
for id in a-sweep b-sweep; do
  cat > "$home/state/$id.check.sh" <<C
#!/usr/bin/env bash
printf '%s %s %s\n' '$id' "\$(perl -MTime::HiRes=time -e 'printf q(%.2f), time')" "\${FM_CHECK_SWEEP:-none}" >> "\$FM_HOME/sweeps.log"
C
  chmod 0700 "$home/state/$id.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null || { echo "register failed"; exit 1; }
done
t0=$(python3 -c 'import time;print("%.2f"%time.time())')
status=0
FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8 >"$home/out" 2>"$home/err" || status=$?
echo "checkpoint rc=$status out=[$(head -c 300 "$home/out")]"
awk -v t0="$t0" '{printf "  %s +%.2fs token=%s\n", $1, $2 - t0, $3}' "$home/sweeps.log" 2>/dev/null
echo "  complete sweeps: $(grep -c '^b-sweep ' "$home/sweeps.log" 2>/dev/null || echo 0)"
