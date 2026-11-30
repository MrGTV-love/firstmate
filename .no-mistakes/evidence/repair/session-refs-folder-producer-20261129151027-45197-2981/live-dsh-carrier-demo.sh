#!/usr/bin/env bash
# Live check: the dsh launch carrier from bin/fm-spawn.sh, then dsh's own installed scrub
# (scrubbedParentEnv from @deepseek-ai/dsh-subprocess), then real git reads the config.
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-dshdemo.XXXXXX"); trap 'rm -rf "$T"' EXIT
export HOME="$T" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_CONFIG_PARAMETERS FM_GIT_HOOK_ROWS
git init -q "$T/repo"; cd "$T/repo"  # a disposable repo (no user.name in its config), like the task worktree
PKG=/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-subprocess
awk '/^IFS= read -r -d .. GIT_HOOKS_LAUNCH_FUNCTION/{f=1;next} f&&/^SH$/{exit} f' "$ROOT/bin/fm-spawn.sh" > "$T/fn.sh"
ROWS="'hook.fm-scan-commit.event'='commit-msg' 'hook.fm-scan-commit.command'='true' 'hook.fm-scan-push.event'='pre-push' 'hook.fm-scan-push.command'='true'"
show() {  # print what git sees after dsh's scrub
  env -0 | node --input-type=module -e "
import {scrubbedParentEnv} from '$PKG/lib/index.js';
import {execFileSync} from 'node:child_process';
const env = scrubbedParentEnv();
const keys = Object.keys(env).filter(k=>/^GIT_CONFIG/.test(k)).sort();
console.log('  env after dsh scrub:', keys.map(k=>k+'='+JSON.stringify(env[k])).join(' '));
for (const k of ['maintenance.pack-refs.enabled','user.name','core.pager']) {
  let v; try { v = execFileSync('git',['config','--get-all',k],{env,encoding:'utf8'}).trim().replace(/\n/g,','); } catch(e) { v = '(unset, rc='+e.status+(e.stderr?'; '+String(e.stderr).trim():'')+')'; }
  console.log('  git config', k, '=>', v);
}
let h; try { h = execFileSync('git',['hook','list','commit-msg'],{env,encoding:'utf8'}).trim(); } catch(e){ h='(error) '+String(e.stderr).trim(); }
console.log('  git hook list commit-msg =>', h);
"
}
pane_env() {
  export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=numbered-pane GIT_CONFIG_KEY_1=core.pager GIT_CONFIG_VALUE_1=numbered-pager
  export GIT_CONFIG_PARAMETERS="'user.name'='gcp-pane'"
}
echo "### Control: pane env passed through dsh scrub with NO carrier (what dsh would do to numbered entries)"
( pane_env; show )
echo "### Baseline: effective user.name in the raw pane (no carrier, no scrub)"
( pane_env; echo "  git config --get user.name => $(git config --get user.name)" )
echo "### dsh carrier as fm-spawn runs it: outer selection, then inner selection in the launch shell"
( pane_env; . "$T/fn.sh"
  for stage in outer inner; do
    if fm_launch_git_hooks /tmp/fm-hooks "$ROWS" config "$stage" "$stage"; then echo "  $stage admitted mode=$fm_mode"; else echo "  $stage REFUSED: $fm_reason"; fi
  done
  echo "  GIT_CONFIG_PARAMETERS=$GIT_CONFIG_PARAMETERS"
  echo "  GIT_CONFIG_COUNT=${GIT_CONFIG_COUNT-(unset)}"
  echo "  (pane precedence before: numbered user.name, then GCP user.name => git picked gcp-pane; must stay gcp-pane)"
  show
  echo "  effective after carrier (no scrub): git config --get user.name => $(git config --get user.name)" )
echo "### Non-dsh (claude-style) carrier for comparison: key travels as a numbered entry"
( pane_env; . "$T/fn.sh"; fm_launch_git_hooks /tmp/fm-hooks "$ROWS" config "" inner && echo "  admitted mode=$fm_mode"
  env | grep '^GIT_CONFIG_\(COUNT\|KEY\|VALUE\)' | sort | sed 's/^/  /'
  echo "  git config maintenance.pack-refs.enabled => $(git config --get-all maintenance.pack-refs.enabled)" )
echo "### Adversarial: incomplete numbered pair (KEY_1 missing) on outer stage"
( pane_env; unset GIT_CONFIG_KEY_1; . "$T/fn.sh"; fm_launch_git_hooks /tmp/fm-hooks "$ROWS" config 1 outer && echo "  admitted" || echo "  REFUSED: $fm_reason" )
echo "### Adversarial: dsh with a git that has no config hooks -> refuse (simulated by rows naming no fm hook)"
( pane_env; . "$T/fn.sh"; fm_launch_git_hooks /tmp/fm-hooks "'x.y'='z'" config 1 outer && echo "  admitted" || echo "  REFUSED: $fm_reason" )
