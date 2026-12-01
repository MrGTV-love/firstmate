#!/usr/bin/env bash
# Live: fm-spawn's real dsh launch selector -> installed dsh scrubbedParentEnv -> real git.
set -u
ROOT=$1
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-dshlab.XXXXXX")
PKG=/opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-subprocess/lib/index.js
awk '/GIT_HOOKS_LAUNCH_FUNCTION <<.SH./{f=1;next} f&&/^SH$/{exit} f' "$ROOT/bin/fm-spawn.sh" > "$W/fn.sh"
git init -q "$W/repo"; "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$W/hooks" "$W/repo" 0 >/dev/null; ROWS=$("$ROOT/bin/fm-git-strip-ai-trailers.sh" rows "$W/hooks" 0)
:
unset GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
cat > "$W/scrub-run.mjs" <<JS
import {scrubbedParentEnv} from '$PKG';
import {execFileSync} from 'node:child_process';
const env = scrubbedParentEnv();
const keys = Object.keys(env).filter(k=>/^GIT_CONFIG_/.test(k)).sort();
console.log('env after dsh scrub:', keys.join(' ') || '(none)');
const g = (...a) => { try { return execFileSync('git', ['-C', process.argv[2], ...a], {env, encoding:'utf8'}).trim(); } catch (e) { return 'ERROR: ' + (e.stderr||e.message).toString().trim().split('\n')[0]; } };
console.log('git config maintenance.pack-refs.enabled =', g('config','--get','maintenance.pack-refs.enabled'));
console.log('git config fetch.prune (numbered pane entry) =', g('config','--get','fetch.prune'));
console.log('git config user.name (pane KEY_1=Numbered, pane GCP row=GcpWins) =', g('config','--get','user.name'));
console.log('git hook list commit-msg =', g('hook','list','commit-msg').replace(/\n/g,','));
console.log('git hook list pre-push =', g('hook','list','pre-push').replace(/\n/g,','));
JS
run_case() { # label dshmode harness-note
  echo "### $1"
  env -i PATH="$PATH" HOME="$HOME" \
    GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=fetch.prune GIT_CONFIG_VALUE_0=false \
    GIT_CONFIG_KEY_1=user.name GIT_CONFIG_VALUE_1=Numbered \
    GIT_CONFIG_PARAMETERS="'user.name'='GcpWins'" \
    bash -c '. "$1"; for st in $4; do if fm_launch_git_hooks "$2" "$3" config "$st" "$st"; then echo "selector ($st): admitted mode=$fm_mode"; else echo "selector ($st): REFUSED: $fm_reason"; exit 1; fi; done
      echo "pane env after selector: GIT_CONFIG_COUNT=${GIT_CONFIG_COUNT-<unset>} KEY_0=${GIT_CONFIG_KEY_0-<unset>}"
      exec node "$5" "$6"' _ "$W/fn.sh" "$W/hooks" "$ROWS" "$2" "$W/scrub-run.mjs" "$W/repo"
}
run_case "dsh launch: outer selection in the pane, then inner selection in the launch shell, as fm-spawn stages it" "outer inner"
echo; run_case "dsh relaunch: a pane that already went through both selections is selected again" "outer inner outer inner"
echo; echo "### control: non-dsh numbered carrier through the same dsh scrub (what dsh would see without this fix)"
env -i PATH="$PATH" HOME="$HOME" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=fetch.prune GIT_CONFIG_VALUE_0=false \
  bash -c '. "$1"; fm_launch_git_hooks "$2" "$3" legacy "" "" || { echo "REFUSED: $fm_reason"; exit 1; }; echo "selector: mode=$fm_mode COUNT=$GIT_CONFIG_COUNT"; exec node "$4" "$5"' _ "$W/fn.sh" "$W/hooks" "$ROWS" "$W/scrub-run.mjs" "$W/repo"
chmod -R u+w "$W"; rm -rf "$W"
