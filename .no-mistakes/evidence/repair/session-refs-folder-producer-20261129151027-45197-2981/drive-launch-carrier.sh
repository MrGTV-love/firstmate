#!/usr/bin/env bash
# Live drive of the real fm_launch_git_hooks text that bin/fm-spawn.sh sends to a
# worker pane, with real installed hooks and real git. Usage: drive-launch-carrier.sh <checkout-root>
set -u
ROOT=$1
T=$(mktemp -d /tmp/fm-live-carrier.XXXXXX)
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/h"
export HOME="$T/h" XDG_CONFIG_HOME="$T/h" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS FM_GIT_HOOK_ROWS
git init -q -b main "$T/repo"; git -C "$T/repo" commit -q --allow-empty -m a
# The clone's own config says true, so only the carrier can make it false.
git -C "$T/repo" config maintenance.pack-refs.enabled true
"$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$T/hooks" "$T/repo" 0 >/dev/null
ROWS=$("$ROOT/bin/fm-git-strip-ai-trailers.sh" rows "$T/hooks" 0)
# The exact launch function text from bin/fm-spawn.sh.
n=$(grep -n "GIT_HOOKS_LAUNCH_FUNCTION <<'SH'" "$ROOT/bin/fm-spawn.sh" | cut -d: -f1)
sed -n "$((n+1)),\$p" "$ROOT/bin/fm-spawn.sh" | sed '/^SH$/q' | sed '$d' > "$T/fn.sh"
export T ROWS

show() {  # print the git config environment and what git resolves
  env | grep -E '^GIT_CONFIG_(COUNT|KEY_|VALUE_)' | sort | sed 's/^/    env /'
  if printf '%s' "${GIT_CONFIG_PARAMETERS-}" | grep -qF "'maintenance.pack-refs.enabled'='false'"; then r=yes; else r=no; fi
  printf '    GIT_CONFIG_PARAMETERS has maintenance row: %s\n' "$r"
  printf '    git resolves maintenance.pack-refs.enabled=%s user.name=%s\n' "$(git -C "$T/repo" config --get maintenance.pack-refs.enabled)" "$(git -C "$T/repo" config --get user.name)"
  printf '    numbered maintenance entries=%s\n' "$(env | grep -c '^GIT_CONFIG_VALUE_.*' | tr -d ' ') total, $(for v in $(env | sed -n 's/^\(GIT_CONFIG_KEY_[0-9]*\)=maintenance.pack-refs.enabled$/\1/p'); do echo "$v"; done | wc -l | tr -d ' ') maintenance"
}
export -f show

echo "### C1 non-dsh config carrier, pane holds a numbered entry and an operator parameter row; launched twice (relaunch)"
bash -c '
  . "$T/fn.sh"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pane GIT_CONFIG_VALUE_0=x GIT_CONFIG_PARAMETERS="'"'"'user.name'"'"'='"'"'Operator'"'"'"
  fm_launch_git_hooks "$T/hooks" "$ROWS" config "" outer || { echo "    REFUSED: $fm_reason"; exit 1; }
  echo "  first launch mode=$fm_mode"
  fm_launch_git_hooks "$T/hooks" "$ROWS" config "" inner || { echo "    REFUSED: $fm_reason"; exit 1; }
  echo "  second launch mode=$fm_mode"; show
  git -C "$T/repo" commit -q --allow-empty -m "probe" && echo "    worker commit ok; hooks listed: $(git -C "$T/repo" hook list commit-msg | tr "\n" " ")"
'

echo
echo "### C2 non-dsh legacy carrier (unlisted harness)"
bash -c '
  . "$T/fn.sh"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pane GIT_CONFIG_VALUE_0=x
  fm_launch_git_hooks "$T/hooks" "$ROWS" legacy "" outer || { echo "    REFUSED: $fm_reason"; exit 1; }
  echo "  mode=$fm_mode"; show
  echo "    core.hooksPath=$(git -C "$T/repo" config --get core.hooksPath)"
'

echo
echo "### C3 dsh: outer then inner selection, then the dsh subprocess scrub (drops every *KEY*|*PASSWORD*|*SECRET*|*TOKEN*|DSH_* name)"
bash -c '
  . "$T/fn.sh"
  export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=Numbered GIT_CONFIG_KEY_1=core.pane GIT_CONFIG_VALUE_1="it'"'"'s" GIT_CONFIG_PARAMETERS="'"'"'user.name'"'"'='"'"'Operator'"'"'"
  echo "  before launch, git resolves user.name=$(git -C "$T/repo" config --get user.name) (parameter row outranks the numbered entry)"
  fm_launch_git_hooks "$T/hooks" "$ROWS" config outer outer || { echo "    REFUSED: $fm_reason"; exit 1; }
  fm_launch_git_hooks "$T/hooks" "$ROWS" config inner inner || { echo "    REFUSED: $fm_reason"; exit 1; }
  echo "  after launch mode=$fm_mode"; show
  echo "    core.pane via parameters=$(git -C "$T/repo" config --get core.pane)"
  for v in $(env | sed -n "s/^\([A-Za-z_0-9]*\)=.*/\1/p"); do
    case "$(printf %s "$v" | tr a-z A-Z)" in *KEY*|*PASSWORD*|*SECRET*|*TOKEN*|DSH_*) unset "$v" ;; esac
  done
  echo "  after the dsh scrub:"; show
  out=$(git -C "$T/repo" commit -q --allow-empty -m probe 2>&1) && echo "    worker commit ok under the scrub; commit-msg hooks: $(git -C "$T/repo" hook list commit-msg | tr "\n" " ")" || echo "    worker commit FAILED: $out"
'

echo
echo "### C4 adversarial: the same scrub applied to a non-dsh numbered carrier breaks git (why dsh must not use numbered entries)"
bash -c '
  . "$T/fn.sh"
  fm_launch_git_hooks "$T/hooks" "$ROWS" config "" outer >/dev/null || exit 1
  for v in $(env | sed -n "s/^\([A-Za-z_0-9]*\)=.*/\1/p"); do
    case "$(printf %s "$v" | tr a-z A-Z)" in *KEY*|*PASSWORD*|*SECRET*|*TOKEN*|DSH_*) unset "$v" ;; esac
  done
  out=$(git -C "$T/repo" status --short 2>&1); echo "    git status rc=$? output: $out"
'

echo
echo "### C5 dsh with a pane git lacking config hooks refuses (no legacy fallback)"
bash -c '
  . "$T/fn.sh"
  fm_launch_git_hooks "$T/hooks" "'"'"'hook.none.command'"'"'='"'"'true'"'"'" config inner inner && echo "    ADMITTED (unexpected)" || echo "    refused: $fm_reason"
'
