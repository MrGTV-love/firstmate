#!/usr/bin/env bash
# Drive fm-spawn's real launch carrier (fm_launch_git_hooks, taken from bin/fm-spawn.sh)
# in dsh mode, pass the result through the INSTALLED dsh subprocess scrub
# (scrubbedParentEnv from @deepseek-ai/dsh-subprocess), then ask real git what a dsh
# tool would see. Control: the non-dsh carrier through the same scrub.
set -u
ROOT=$1
PKG=/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-subprocess/lib/index.js
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-live-dsh.XXXXXX"); trap 'chmod -R u+w "$T"; rm -rf "$T"' EXIT
export HOME="$T/empty" XDG_CONFIG_HOME="$T/empty" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$T/empty"
git init -q -b main "$T/wt"
"$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$T/hooks" "$T/wt" 0 >/dev/null
ROWS=$("$ROOT/bin/fm-git-strip-ai-trailers.sh" rows "$T/hooks" 0)
FN=$(awk "/GIT_HOOKS_LAUNCH_FUNCTION <<'SH'/{f=1;next} f&&/^SH\$/{exit} f" "$ROOT/bin/fm-spawn.sh")
drive() {  # <label> <dsh-flag: 1 or empty> <carrier>
  local label=$1 dsh=$2 carrier=$3
  echo "=== $label"
  cd "$T/wt" && env -i PATH="$PATH" HOME="$HOME" XDG_CONFIG_HOME="$XDG_CONFIG_HOME" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=pane-numbered \
    GIT_CONFIG_PARAMETERS="'user.name'='pane-param'" \
    bash -c "$FN"'
      # fm-spawn wraps the launch as outer guard (pane shell) around inner guard (filtered launch shell).
      for st in outer inner; do
        d=; [ -z "$4" ] || d=$st
        if fm_launch_git_hooks "$1" "$2" "$3" "$d" "$st"; then echo "carrier $st stage: admitted ($fm_mode)"; else echo "carrier $st stage: REFUSED: $fm_reason"; exit 0; fi
      done
      echo "pre-scrub GIT_CONFIG_COUNT=${GIT_CONFIG_COUNT-<unset>}"
      node --input-type=module -e "import {scrubbedParentEnv} from \"$6\"; const e=scrubbedParentEnv(); for (const [k,v] of Object.entries(e)) process.stdout.write(k+\"=\"+v+\"\\0\")" > "$7"
    ' _ "$T/hooks" "$ROWS" "$carrier" "$dsh" "" "$PKG" "$T/scrubbed.env"
  [ -f "$T/scrubbed.env" ] || return
  echo "after dsh scrub, GIT_CONFIG_* names: $(tr '\0' '\n' < "$T/scrubbed.env" | sed -n 's/^\(GIT_CONFIG_[A-Z_0-9]*\)=.*/\1/p' | sort | tr '\n' ' ')"
  # Run real git inside the scrubbed environment, as a dsh tool would.
  (
    cd "$T/wt"
    args=(); while IFS= read -r -d '' kv; do args+=("$kv"); done < "$T/scrubbed.env"
    echo "git config maintenance.pack-refs.enabled -> $(env -i "${args[@]}" git config --get maintenance.pack-refs.enabled 2>&1 | head -1)"
    echo "git config user.name (pane param must still win) -> $(env -i "${args[@]}" git config --get user.name 2>&1 | head -1)"
    echo "git hook list commit-msg -> $(env -i "${args[@]}" git hook list commit-msg 2>&1 | tr '\n' ' ')"
  )
  rm -f "$T/scrubbed.env"
}
echo "baseline: pane git sees user.name=$(cd "$T/wt" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=pane-numbered GIT_CONFIG_PARAMETERS="'user.name'='pane-param'" git config --get user.name)"
drive "HARNESS=dsh carrier (outer then inner guard), real dsh scrub, real git" 1 config
drive "control: non-dsh config carrier (outer then inner) through the same dsh scrub" "" config
