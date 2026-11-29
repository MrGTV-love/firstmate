#!/usr/bin/env bash
# Diagnostic (not the PR test): the same two registered checks as test_checks_of_one_sweep_share_one_sweep_token_and_the_next_sweep_gets_a_new_one,
# the real bin/fm-watch-checkpoint.sh, but with SECONDS (default 20) as the bound, and every check run recorded with its time, so a sweep cut by the bound
# can be told from a sweep whose second check never ran. Disposable homes under a temp dir.
set -u
ROOT=${ROOT:?}; SECS=${1:-20}
# The same test environment as the PR test: tests/wake-helpers.sh (which sources tests/lib.sh).
. "$ROOT/tests/wake-helpers.sh"
W=$(fm_test_tmproot fm-diag-sweep)
home="$W/home"; mkdir -p "$home/state" "$home/data" "$home/config"
for id in a-sweep b-sweep; do
  cat > "$home/state/$id.check.sh" <<SH
#!/usr/bin/env bash
complete=\$(grep -c '^b-sweep ' "\$FM_HOME/sweeps.log" 2>/dev/null) || complete=0
[ "\$complete" -ge 2 ] && exit 0
printf '%s %s %s\n' '$id' "\${FM_CHECK_SWEEP:-missing}" "\$(perl -MTime::HiRes=time -e 'printf "%.2f", time')" >> "\$FM_HOME/sweeps.log"
SH
  chmod 0700 "$home/state/$id.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null || { echo "register failed"; exit 1; }
done
start=$(perl -MTime::HiRes=time -e 'printf "%.2f", time'); status=0
FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$ROOT/bin/fm-watch-checkpoint.sh" --seconds "$SECS" >"$W/out" 2>"$W/err" || status=$?
end=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
echo "bound=${SECS}s exit=$status checkpoint_start=$start checkpoint_end=$end out=[$(tr '\n' ' ' < "$W/out")]"
awk -v s="$start" '{printf "  %s %s at +%.2fs\n", $1, $2, $3 - s}' "$home/sweeps.log"
