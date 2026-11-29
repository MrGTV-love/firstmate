#!/usr/bin/env bash
# Compare registered case inventories at base vs head for each split suite.
set -u
B=2ab8b502835ab07fc07863f1391b960be71e1d1d
t=$(mktemp -d)
cases() { awk '/^teardown_test_cases=\(/{f=1;next} f&&/^\)/{f=0} f{gsub(/[ \t]/,""); if($0!="" && $0!~/^#/) print}'; }
echo "== teardown case registrations (base monolith vs head split files)"
for grp in "fm-teardown:fm-teardown fm-teardown-pipeline fm-teardown-locks fm-teardown-bundle fm-teardown-bundle-sweep" "fm-teardown-closeout:fm-teardown-closeout fm-teardown-kept-helper fm-teardown-kept-e2e" "fm-teardown-pool:fm-teardown-pool fm-teardown-pool-pending fm-teardown-pool-rerun"; do
  base=${grp%%:*}; heads=${grp#*:}
  git show "$B:tests/$base.test.sh" | cases | sort > "$t/base"
  for h in $heads; do cases < "tests/$h.test.sh"; done | sort > "$t/head"
  echo "$base: base=$(wc -l <"$t/base"|tr -d ' ') head=$(wc -l <"$t/head"|tr -d ' ') head_unique=$(sort -u "$t/head"|wc -l|tr -d ' ') missing=$(comm -23 "$t/base" "$t/head"|wc -l|tr -d ' ') added=$(comm -13 "$t/base" "$t/head"|wc -l|tr -d ' ')"
  for h in $heads; do printf '   %-28s %s cases\n' "$h" "$(cases < "tests/$h.test.sh" | wc -l | tr -d ' ')"; done
done
echo
echo "== open-loops PASS lines (base monolith vs head core + 5 siblings)"
echo "base: $(git show "$B:tests/fm-open-loops.test.sh" | grep -c PASS)"
n=0; for f in tests/fm-open-loops{,-silence,-inbox,-drain,-batch,-delivery}.test.sh; do c=$(grep -c PASS "$f"); printf '   %-40s %s\n' "$f" "$c"; n=$((n+c)); done; echo "head total: $n"
git show "$B:tests/fm-open-loops.test.sh" | grep -o 'PASS[^"]*' | sort > "$t/olb"
cat tests/fm-open-loops{,-silence,-inbox,-drain,-batch,-delivery}.test.sh | grep -o 'PASS[^"]*' | sort > "$t/olh"
echo "PASS messages in base but not head: $(comm -23 "$t/olb" "$t/olh" | wc -l | tr -d ' ')"
comm -23 "$t/olb" "$t/olh" | sed 's/^/   - /'
echo
echo "== watch-triage waits-declared case calls"
git show "$B:tests/fm-watch-triage-waits-declared.test.sh" | grep -E '^[[:space:]]*test_' | sed 's/^[[:space:]]*//' | sort > "$t/wb"
cat tests/fm-watch-triage-waits-declared.test.sh tests/fm-watch-triage-waits-wedge.test.sh | grep -E '^[[:space:]]*test_' | sed 's/^[[:space:]]*//' | sort > "$t/wh"
echo "base=$(wc -l <"$t/wb"|tr -d ' ') declared=$(grep -cE '^[[:space:]]*test_' tests/fm-watch-triage-waits-declared.test.sh) wedge=$(grep -cE '^[[:space:]]*test_' tests/fm-watch-triage-waits-wedge.test.sh) same_set=$(cmp -s "$t/wb" "$t/wh" && echo yes || echo no)"
rm -rf "$t"
