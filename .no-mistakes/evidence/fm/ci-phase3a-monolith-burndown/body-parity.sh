#!/usr/bin/env bash
# For every top-level shell function in the base monoliths, compare its body
# with the same-named function in the head split files.
set +u
B=2ab8b502835ab07fc07863f1391b960be71e1d1d
t=$(mktemp -d)
funcs() { awk '/^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/{n=$0; sub(/\(.*/,"",n); f=1; out=ENVIRON["T"]"/"ENVIRON["S"]"/"n; print "" > out} f{print >> out} f&&/^\}/{f=0; close(out)}'; }
export T=$t
for grp in "fm-teardown:fm-teardown fm-teardown-pipeline fm-teardown-locks fm-teardown-bundle fm-teardown-bundle-sweep fm-teardown-bundle-helpers:sh fm-teardown-helpers:sh" \
           "fm-teardown-closeout:fm-teardown-closeout fm-teardown-kept-helper fm-teardown-kept-e2e fm-teardown-helpers:sh" \
           "fm-teardown-pool:fm-teardown-pool fm-teardown-pool-pending fm-teardown-pool-rerun fm-teardown-helpers:sh" \
           "fm-open-loops:fm-open-loops fm-open-loops-silence fm-open-loops-inbox fm-open-loops-drain fm-open-loops-batch fm-open-loops-delivery"; do
  base=${grp%%:*}; heads=${grp#*:}
  rm -rf "$t/b" "$t/h"; mkdir -p "$t/b" "$t/h"
  S=b; export S; git show "$B:tests/$base.test.sh" | funcs
  S=h; export S
  for h in $heads; do case $h in *:sh) f="tests/${h%:sh}.sh";; *) f="tests/$h.test.sh";; esac; funcs < "$f"; done
  total=0 same=0 changed=() gone=()
  for f in "$t/b"/*; do n=${f##*/}; total=$((total+1))
    if [ ! -f "$t/h/$n" ]; then gone+=("$n")
    elif cmp -s "$f" "$t/h/$n"; then same=$((same+1))
    else changed+=("$n"); fi
  done
  echo "$base: base_functions=$total identical_in_head=$same changed=${#changed[@]} not_found=${#gone[@]}"
  for n in "${changed[@]}"; do echo "   changed: $n"; diff "$t/b/$n" "$t/h/$n" | sed 's/^/      /' | head -20; done
  for n in "${gone[@]}"; do echo "   not found: $n"; done
done
rm -rf "$t"
