#!/usr/bin/env bash
# Live driver: build a disposable task brief and run the real
# bin/fm-dod-lib.sh --verification-plan against it.
# Usage: (from repo root) verification-plan-driver.sh
set -u
ROOT=$PWD
T=$(mktemp -d /tmp/fm-plan.XXXX)
trap 'rm -rf "$T"' EXIT
# shellcheck source=/dev/null
. "$ROOT/tests/lib.sh" >/dev/null 2>&1
item=$(fm_test_dod_item M1 "Expected=Badge check passes.")
mkdir -p "$T/data/t1"
cat > "$T/data/t1/brief.md" <<EOF
# Task
## Captain's intent
Keep the badge green without weakening guards.
## Firstmate spec
### Out of scope
- Do not redesign billing.
### Implementation
Update badge check.
# Definition of done
## Definition Of Done (task)
### Mandatory items
$item
## How You're Graded
Mandatory items pass or fail.
EOF
echo "\$ bash bin/fm-dod-lib.sh --verification-plan <disposable brief.md>"
bash "$ROOT/bin/fm-dod-lib.sh" --verification-plan "$T/data/t1/brief.md"
echo "exit=$?"
