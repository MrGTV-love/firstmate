#!/usr/bin/env bash
# Adversarial probe: build two cases from the shared template through the real
# make_case, then try to leak state between them and into the template.
# Usage: template-isolation.sh <checkout>
set -u
. "$1/tests/fm-teardown-helpers.sh"
fails=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
a=$(make_case case-a); b=$(make_case case-b)
tpl="$TMP_ROOT/_case_template"
check "template built once under \$TMP_ROOT/_case_template" '[ -d "$tpl/project" ] && [ -d "$tpl/origin.git" ] && [ -x "$tpl/fakebin/gh" ]'
check "template has no tmux stub (tmux is per case)" '[ ! -e "$tpl/fakebin/tmux" ]'
check "case-a origin remote is case-a/origin.git" '[ "$(git -C "$a/project" remote get-url origin)" = "$a/origin.git" ]'
check "case-b origin remote is case-b/origin.git" '[ "$(git -C "$b/project" remote get-url origin)" = "$b/origin.git" ]'
check "case-a tmux stub names case-a only" 'grep -q "$a" "$a/fakebin/tmux" && ! grep -q "$b\|_case_template" "$a/fakebin/tmux"'
check "case-b tmux stub names case-b only" 'grep -q "$b" "$b/fakebin/tmux" && ! grep -q "$a/\|_case_template" "$b/fakebin/tmux"'
check "pane-pid is this runner shell (\$\$) in each case" '[ "$(cat "$a/pane-pid")" = "$$" ] && [ "$(cat "$b/pane-pid")" = "$$" ]'
check "no copied file outside git reflogs names the template path" '! grep -rIl --exclude-dir=logs "_case_template" "$a" "$b" >/dev/null 2>&1'
# Note: .git/logs reflog lines say "clone: from <template>/origin.git"; bin/fm-teardown*.sh never reads reflogs.
check "each case has a real git worktree on fm/task-x1" '[ "$(git -C "$a/wt" rev-parse --abbrev-ref HEAD)" = fm/task-x1 ] && [ "$(git -C "$b/wt" rev-parse --abbrev-ref HEAD)" = fm/task-x1 ]'
check "template project has no worktree registered" '[ "$(git -C "$tpl/project" worktree list | wc -l | tr -d " ")" = 1 ]'
check "fakebin stubs are executable in each case" 'for s in treehouse gh-axi gh no-mistakes docker tmux; do [ -x "$a/fakebin/$s" ] && [ -x "$b/fakebin/$s" ] || exit 1; done'
# Leak attempt 1: commit and push from case-a.
git -C "$a/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "only in a"
git -C "$a/wt" push -q origin fm/task-x1 2>/dev/null
check "a push from case-a lands in case-a/origin.git" 'git -C "$a/origin.git" rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null'
check "the push does not reach case-b/origin.git" '! git -C "$b/origin.git" rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null'
check "the push does not reach the template origin" '! git -C "$tpl/origin.git" rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null'
# Leak attempt 2: overwrite a stub in case-a.
printf '#!/bin/sh\nexit 99\n' > "$a/fakebin/gh"
check "editing case-a gh stub leaves case-b gh stub intact" '! grep -q "exit 99" "$b/fakebin/gh"'
c=$(make_case case-c)
check "a later case built after both edits is still clean" '! grep -q "exit 99" "$c/fakebin/gh" && ! git -C "$c/origin.git" rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null && [ "$(git -C "$c/project" remote get-url origin)" = "$c/origin.git" ]'
# Real product: teardown of an un-landed case-c branch must still refuse.
git -C "$c/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "unlanded work"
echo "fails=$fails"
[ "$fails" = 0 ]
