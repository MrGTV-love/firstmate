#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh --shard and --modeled-shards, which
# split a selection into the parts the PR changed-file gate runs as separate
# CI jobs. Inspection modes only: nothing here executes a suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
assert_present "$RUNNER" "bin/fm-test-run.sh is missing"

# A fixed mix of serial, proven-isolated and family-concurrent scripts.
SAMPLE=()
while IFS= read -r s; do
  [ -n "$s" ] && SAMPLE+=("$s")
done < <(cd "$ROOT" && "$RUNNER" --list --all | awk 'NR % 23 == 1' | head -n 18)
[ "${#SAMPLE[@]}" -ge 12 ] || fail "too few sample scripts: ${#SAMPLE[@]}"

run() { (cd "$ROOT" && FM_CPU_PASS_HELD=0 "$RUNNER" "$@"); }

test_parts_partition_the_selection_in_order() {
  local whole n k part union
  whole=$(run --list "${SAMPLE[@]}") || fail "unsharded --list failed"
  for n in 1 2 3 5; do
    union=
    for k in $(seq 1 "$n"); do
      part=$(run --list --shard "${k}of${n}" "${SAMPLE[@]}") || fail "--shard ${k}of${n} failed"
      # Each part keeps the selection's own order.
      [ "$(printf '%s\n' "$whole" | grep -Fx -f <(printf '%s\n' "$part"))" = "$part" ] \
        || fail "--shard ${k}of${n} reordered the selection: $part"
      union=$(printf '%s\n%s\n' "$union" "$part")
    done
    [ "$(printf '%s\n' "$union" | sed '/^$/d' | LC_ALL=C sort)" = "$(printf '%s\n' "$whole" | LC_ALL=C sort)" ] \
      || fail "the $n parts must hold every selected script exactly once"
  done
  [ "$(run --list --shard 2of3 "${SAMPLE[@]}")" = "$(run --list --shard 2of3 "${SAMPLE[@]}")" ] \
    || fail "--shard must be deterministic"
  pass "--shard parts partition the selection exactly, keep its order, and are deterministic"
}

test_modeled_shards_matches_each_part() {
  local table n k ms top want
  table=$(run --modeled-shards 4 "${SAMPLE[@]}") || fail "--modeled-shards failed"
  [ "$(printf '%s\n' "$table" | awk -F '\t' 'NF == 2' | wc -l | tr -d ' ')" = 4 ] \
    || fail "--modeled-shards 4 must print four <n><tab><ms> rows: $table"
  want=$(run --modeled-lane-ms "${SAMPLE[@]}")
  [ "$(printf '%s\n' "$table" | awk -F '\t' '$1 == 1 { print $2 }')" = "$want" ] \
    || fail "one part must model the same as --modeled-lane-ms ($want): $table"
  for n in 2 4; do
    top=0
    for k in $(seq 1 "$n"); do
      ms=$(run --modeled-lane-ms --shard "${k}of${n}" "${SAMPLE[@]}")
      [ "$ms" -gt "$top" ] && top=$ms
    done
    [ "$(printf '%s\n' "$table" | awk -F '\t' -v n="$n" '$1 == n { print $2 }')" = "$top" ] \
      || fail "--modeled-shards row $n must be the largest part's --modeled-lane-ms ($top): $table"
  done
  pass "--modeled-shards reports the largest part's modeled wall clock for each part count"
}

test_invalid_shard_specs_refuse() {
  local spec out
  for spec in 0of2 3of2 1of0 abc 1of 2; do
    if out=$(run --list --shard "$spec" "${SAMPLE[@]}" 2>&1); then
      fail "--shard $spec must refuse: $out"
    fi
    assert_contains "$out" "--shard" "--shard $spec refusal must name the option"
  done
  if out=$(run --modeled-shards 0 "${SAMPLE[@]}" 2>&1); then
    fail "--modeled-shards 0 must refuse: $out"
  fi
  pass "malformed or out-of-range --shard and --modeled-shards values refuse"
}

test_parts_partition_the_selection_in_order
test_modeled_shards_matches_each_part
test_invalid_shard_specs_refuse
