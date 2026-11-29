#!/usr/bin/env bash
# Time N calls of the real make_case from the given checkout.
set -u
. "$1/tests/fm-teardown-helpers.sh"
n=${2:-20}
start=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
for i in $(seq 1 "$n"); do make_case "bench-$i" >/dev/null; done
end=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
perl -e 'printf "make_case x%d: %.2fs total, %.0f ms/case\n", $ARGV[0], $ARGV[2]-$ARGV[1], 1000*($ARGV[2]-$ARGV[1])/$ARGV[0]' "$n" "$start" "$end"
