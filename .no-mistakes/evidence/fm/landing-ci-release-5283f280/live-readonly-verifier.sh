#!/usr/bin/env bash
# Read-only drive of bin/fm-tested-tree.py against real GitHub Actions data. No merge, reopen or write call.
set -u
ROOT=$PWD; REPO=MrGTV-love/firstmate
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REAL_GH=$(command -v gh); mkdir "$T/bin"
cat > "$T/bin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/gh.log"
[ "\$1" = api ] || [ "\$1 \$2" = "auth git-credential" ] || { echo "refused non-read gh call" >&2; exit 97; }
case " \$* " in *" -X "*|*" --method "*|*" -f "*|*" -F "*) exit 97;; esac
exec "$REAL_GH" "\$@"
SH
chmod +x "$T/bin/gh"; export PATH="$T/bin:$PATH"
git show 49337c4ea:bin/fm-tested-tree.py > "$T/base-tested-tree.py"
head=ca08aa8f76a669c59e75749666a4cee3f0649092   # open PR 463: three same-workflow runs on one head
recbase=3aad5d28756782570b308feabda60cb8ffa96fa2 # base named by its artifacts
main=$(gh api repos/$REPO/commits/main --jq .sha)
run() { # label cmd...
  local label=$1; shift; : > "$T/gh.log"; "$@" > "$T/out" 2> "$T/err"; local rc=$?
  echo "== $label"; echo "exit=$rc stdout=$(cat "$T/out")"; sed 's/^/stderr: /' "$T/err"
  echo "artifact reads for runs: $(grep -o 'actions/runs/[0-9]*/artifacts' "$T/gh.log" | cut -d/ -f3 | sort | tr '\n' ' ')"
  echo "gh calls: $(wc -l < "$T/gh.log" | tr -d ' ')"
}
run "new verifier, PR 463, tip=recorded base" python3 bin/fm-tested-tree.py $REPO $head $recbase "$T/s" "" 463 main
run "offline reuse, same PR/base (expect exit 0, no gh calls)" python3 bin/fm-tested-tree.py $REPO $head $recbase "$T/s" "" 463 main --offline
run "offline reuse by another PR (expect exit 1)" python3 bin/fm-tested-tree.py $REPO $head $recbase "$T/s" "" 464 main --offline
run "offline reuse for another base (expect exit 1)" python3 bin/fm-tested-tree.py $REPO $head $recbase "$T/s" "" 463 release --offline
run "new verifier, PR 463, tip=live main $main" python3 bin/fm-tested-tree.py $REPO $head $main "$T/s" "" 463 main
run "new verifier, same head claimed for wrong PR 464 (no supersession: all runs must be read)" python3 bin/fm-tested-tree.py $REPO $head $recbase "$T/s2" "" 464 main
run "base-commit verifier, same inputs, for comparison" python3 "$T/base-tested-tree.py" $REPO $head $recbase "$T/s3" ""
h562=5283f28068624043495b21a6581a8f8538a83287
run "new verifier, PR 562 published head against live main" python3 bin/fm-tested-tree.py $REPO $h562 $main "$T/s4" "" 562 main
