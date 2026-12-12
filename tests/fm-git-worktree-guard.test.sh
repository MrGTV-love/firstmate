#!/usr/bin/env bash
# Two-sided tests for bin/git-shim/git, bin/fm-git-worktree-guard.py, fm-spawn fresh non-nesting, and fm-prepush-check external .treehouse resolution.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-git-worktree-guard)
SHIM1="$ROOT/bin/git-shim"
SHIM2_ROOT="$TMP_ROOT/second-home/bin"
mkdir -p "$SHIM2_ROOT/git-shim"
cp "$ROOT/bin/git-shim/git" "$SHIM2_ROOT/git-shim/git"
cp "$ROOT/bin/fm-git-worktree-guard.py" "$SHIM2_ROOT/fm-git-worktree-guard.py"
chmod 0755 "$SHIM2_ROOT/git-shim/git" "$SHIM2_ROOT/fm-git-worktree-guard.py"

BASE_PATH="$PATH"
SHIM_PATH="$SHIM1:$SHIM2_ROOT/git-shim:$BASE_PATH"

make_repo() {
  local repo="$TMP_ROOT/$1"
  git init -q -b main "$repo"
  git -C "$repo" config user.name fixture
  git -C "$repo" config user.email fixture@example.invalid
  printf 'seed\n' > "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -q -m "seed"
  printf '%s\n' "$repo"
}

REPO=$(make_repo repo-a)

# --- D1: Multi-shim skipping, absent underlying git, --exec-path, dashed git-worktree ---
NO_GIT_BIN="$TMP_ROOT/no-git-bin"
mkdir -p "$NO_GIT_BIN"
REAL_PY=$(python3 -c 'import sys; print(sys.executable)')
ln -s /bin/bash "$NO_GIT_BIN/bash"
ln -s "$REAL_PY" "$NO_GIT_BIN/python3"
ln -s /usr/bin/dirname "$NO_GIT_BIN/dirname"
out=$(PATH="$SHIM1:$SHIM2_ROOT/git-shim:$NO_GIT_BIN" "$SHIM1/git" status 2>&1)
assert_equals "1" "$?" "D1: two shims with no underlying git binary fail closed without recursion"
assert_contains "$out" "no underlying git binary found" "D1: absent real git message"

out=$(PATH="$SHIM_PATH" git --exec-path=/tmp status 2>&1)
assert_equals "1" "$?" "D1: --exec-path=/tmp refused"
out=$(PATH="$SHIM_PATH" git --exec-path /tmp 2>&1)
assert_equals "1" "$?" "D1: --exec-path <dir> separate override refused"
out=$(PATH="$SHIM_PATH" python3 "$ROOT/bin/fm-git-worktree-guard.py" --invoked-as /usr/local/bin/git-worktree -- list 2>&1)
assert_equals "1" "$?" "D1: dashed git-worktree invocation refused"

PATH="$SHIM_PATH" git --version >/dev/null 2>&1
assert_equals "0" "$?" "C02: git --version passes through"
exec_out=$(PATH="$SHIM_PATH" git --exec-path 2>&1)
assert_equals "0" "$?" "C02: bare git --exec-path query exits 0"
assert_present "$exec_out" "C02: bare git --exec-path returns real directory"

# Upstream non-managed git wrapper preceding SHIM1 on PATH must never loop back into itself!
UPSTREAM_WRAP="$TMP_ROOT/upstream-git-wrap"
mkdir -p "$UPSTREAM_WRAP"
cat > "$UPSTREAM_WRAP/git" <<EOF
#!/usr/bin/env bash
exec "$SHIM1/git" "\$@"
EOF
chmod 0755 "$UPSTREAM_WRAP/git"
PATH="$UPSTREAM_WRAP:$SHIM_PATH" git --no-optional-locks -C "$REPO" rev-parse HEAD >/dev/null 2>&1
assert_equals "0" "$?" "D1: upstream non-managed git wrapper preceding SHIM1 executes without recursion"

# --- C01 & D3: Nested git worktree add and move blocked across options, aliases, symlinks ---
for rel in ".repair-worktrees/n1" ".claude/worktrees/n2" "scratch/n3"; do
  out=$(PATH="$SHIM_PATH" git --no-optional-locks --no-pager -C "$REPO" worktree add -b "fm/${rel//\//-}" "$REPO/$rel" HEAD 2>&1)
  assert_equals "1" "$?" "C01: nested worktree add into $rel refused"
  assert_absent "$REPO/$rel" "C01: nested directory $rel not created"
done

# Abbreviations and attached options on worktree add (--reas, --reason=, -bfoo, -Bfoo, --, relative -C).
out=$(PATH="$SHIM_PATH" git -C "$REPO" worktree add --lock --reas "hold msg" -bfm/abbr "$REPO/.repair-worktrees/abbr" HEAD 2>&1)
assert_equals "1" "$?" "C01: worktree add --reas <msg> -bfm/abbr nested target refused"
assert_absent "$REPO/.repair-worktrees/abbr" "C01: --reas did not shift nested target into commit-ish"

out=$(PATH="$SHIM_PATH" git -C "$REPO" worktree add --lock --reason="eq msg" -Bfm/abbr2 -- ".claude/worktrees/rel-target" HEAD 2>&1)
assert_equals "1" "$?" "C01: relative nested worktree add after -- refused"

# External worktree add (including WorkspaceCustody -c core.hooksPath=/dev/null) succeeds.
EXT_WT="$TMP_ROOT/ext-wt-1"
PATH="$SHIM_PATH" git -C "$REPO" -c core.hooksPath=/dev/null worktree add -q -b fm/ext1 "$EXT_WT" HEAD
assert_equals "0" "$?" "C01: external worktree add with -c core.hooksPath=/dev/null succeeds"

# Nested worktree inside an external linked slot is refused.
out=$(PATH="$SHIM_PATH" git -C "$EXT_WT" worktree add -b fm/slot-child "$EXT_WT/child-wt" HEAD 2>&1)
assert_equals "1" "$?" "C01: nested worktree inside linked slot refused"

# Symlink pointing inside repo is refused on both add and move.
ln -s "$REPO/.repair-worktrees" "$TMP_ROOT/sym-into-repo"
mkdir -p "$REPO/.repair-worktrees"
out=$(PATH="$SHIM_PATH" git -C "$REPO" worktree add -b fm/sym "$TMP_ROOT/sym-into-repo/escaped" HEAD 2>&1)
assert_equals "1" "$?" "C01: symlinked worktree add resolving under .git ancestor refused"

out=$(PATH="$SHIM_PATH" git -C "$REPO" worktree move "$EXT_WT" "$REPO/.repair-worktrees/moved" 2>&1)
assert_equals "1" "$?" "D3: worktree move into nested checkout refused"
out=$(PATH="$SHIM_PATH" git -C "$REPO" worktree move "$EXT_WT" "$TMP_ROOT/sym-into-repo/moved-sym" 2>&1)
assert_equals "1" "$?" "D3: symlinked worktree move resolving under .git ancestor refused"

EXT_MOVED="$TMP_ROOT/ext-wt-1-moved"
PATH="$SHIM_PATH" git -C "$REPO" worktree move "$EXT_WT" "$EXT_MOVED"
assert_equals "0" "$?" "C01: external worktree move succeeds"

# Aliased nested worktree add & move (quoted, escaped, config, ! shell).
out=$(PATH="$SHIM_PATH" git -C "$REPO" -c 'alias.wa=worktree "a\dd"' wa -b fm/ali1 "$REPO/scratch/ali1" HEAD 2>&1)
assert_equals "1" "$?" "C01/D2: double-quoted alias worktree add refused"
out=$(PATH="$SHIM_PATH" git -C "$REPO" -c "alias.wm=worktree 'move'" wm "$EXT_MOVED" "$REPO/scratch/ali-mv" 2>&1)
assert_equals "1" "$?" "C01/D2: single-quoted alias worktree move refused"
git -C "$REPO" config alias.wcfg "worktree add"
out=$(PATH="$SHIM_PATH" git -C "$REPO" wcfg -b fm/ali2 "$REPO/scratch/ali2" HEAD 2>&1)
assert_equals "1" "$?" "C01: .git/config alias worktree add refused"
out=$(PATH="$SHIM_PATH" git -C "$REPO" -c 'alias.sh=!git worktree add' sh "$TMP_ROOT/any" 2>&1)
assert_equals "1" "$?" "C01/D2: ! shell alias unconditionally refused"

# --- C02 & D2/D4: Hook bypasses, differential abbreviations, short -n grammars, config reads/writes, helpers ---
# Install a failing pre-commit hook on EXT_MOVED's repo so any commit WITHOUT hook bypass fails (proving bypasses work without guard!).
mkdir -p "$REPO/.git/hooks"
cat > "$REPO/.git/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
[ "${ALLOW_HOOK_PASS:-0}" = "1" ]
EOF
chmod 0755 "$REPO/.git/hooks/pre-commit"

printf 'c1\n' > "$EXT_MOVED/a.txt"
git -C "$EXT_MOVED" add a.txt
# Differential baseline without shim: real git accepts --no-verif on commit!
PATH="$BASE_PATH" git -C "$EXT_MOVED" commit -q --no-verif -m "unshimmed no-verif"
assert_equals "0" "$?" "C02 differential: real git commit --no-verif bypasses failing hook without guard"
git -C "$EXT_MOVED" reset -q --soft HEAD~1

for bad_commit in \
  "commit --no-verify -m x" \
  "commit --no-verif -m x" \
  "commit --no-v -m x" \
  "commit -n -m x" \
  "commit -nm x" \
  "commit -anm x" \
  "commit -sn -m x" \
  "commit -s -n -m x" \
  "commit -S -n -m x" \
  "commit -u -n -m x"; do
  # shellcheck disable=SC2086
  PATH="$SHIM_PATH" ALLOW_HOOK_PASS=1 git -C "$EXT_MOVED" $bad_commit >/dev/null 2>&1
  assert_equals "1" "$?" "C02: git $bad_commit refused"
done

# Allowed commit -uno -m x and commit -mn (message "n") when hook passes!
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit -q -uno -m "allowed uno"
assert_equals "0" "$?" "C02: commit -uno -m x allowed"
printf 'c2\n' > "$EXT_MOVED/a.txt"
git -C "$EXT_MOVED" add a.txt
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit -q -mn
assert_equals "0" "$?" "C02: commit -mn (message 'n') allowed"

# am short -n / -sn / -mn / --no-v refused; rebase --no-verify refused, rebase -n allowed; merge/pull/push/cherry-pick bypasses refused while -n allowed!
for cmd_args in \
  "am -n" \
  "am -sn" \
  "am -mn" \
  "am --no-v" \
  "merge --no-verify main" \
  "pull --no-verify" \
  "push --no-verify" \
  "cherry-pick --no-verify HEAD" \
  "rebase --no-verify main"; do
  # shellcheck disable=SC2086
  out=$(PATH="$SHIM_PATH" git -C "$EXT_MOVED" $cmd_args 2>&1)
  assert_equals "1" "$?" "C02: git $cmd_args refused by guard"
  assert_contains "$out" "fm-git-worktree-guard: refused:" "C02: refusal comes from guard for $cmd_args"
done

# merge -n, cherry-pick -n, rebase -n, push -n are NOT refused by fm-git-worktree-guard!
for ok_n in "merge -n main" " rebase -n main"; do
  # shellcheck disable=SC2086
  out=$(ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" $ok_n 2>&1)
  assert_equals "0" "$?" "C02: git $ok_n allowed"
done

# Config overrides (case-insensitive core.hooksPath & hook.*.enabled) across -c, --config-env, GIT_CONFIG_COUNT, GIT_CONFIG_PARAMETERS.
printf 'c3\n' > "$EXT_MOVED/a.txt"
git -C "$EXT_MOVED" add a.txt
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c CORE.HooksPath=/tmp/x commit -m x >/dev/null 2>&1
assert_equals "1" "$?" "C02: -c CORE.HooksPath commit refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/tmp/x pull >/dev/null 2>&1
assert_equals "1" "$?" "C02: -c core.hooksPath pull refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/tmp/x cherry-pick HEAD >/dev/null 2>&1
assert_equals "1" "$?" "C02: -c core.hooksPath cherry-pick refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/tmp/x push >/dev/null 2>&1
assert_equals "1" "$?" "C02: -c core.hooksPath push refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/tmp/x rebase main >/dev/null 2>&1
assert_equals "1" "$?" "C02: -c core.hooksPath rebase refused"
MY_HP=/tmp/x PATH="$SHIM_PATH" git -C "$EXT_MOVED" --config-env=core.hookspath=MY_HP commit -m x >/dev/null 2>&1
assert_equals "1" "$?" "C02: --config-env=core.hookspath commit refused"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=Core.HooksPath GIT_CONFIG_VALUE_0=/dev/null PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit -m x >/dev/null 2>&1
assert_equals "1" "$?" "C02: GIT_CONFIG_KEY_0=Core.HooksPath commit refused"
for fv in off no 0 false ""; do
  GIT_CONFIG_PARAMETERS="'HOOK.pre-commit.ENABLED'='$fv'" PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit -m x >/dev/null 2>&1
  assert_equals "1" "$?" "C02: HOOK.pre-commit.ENABLED='$fv' commit refused"
done

# Effective merge --ff-only with -c core.hooksPath=/dev/null allowed, while overridden --ff-only --ff is refused!
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/dev/null merge --ff-only main >/dev/null 2>&1
assert_equals "0" "$?" "C02: effective merge --ff-only with -c core.hooksPath=/dev/null allowed"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c core.hooksPath=/dev/null merge --ff-only --ff main >/dev/null 2>&1
assert_equals "1" "$?" "C02: overridden merge --ff-only --ff with -c core.hooksPath=/dev/null refused"

# Read-only status/diff (and read-only alias) allowed even under Claude bash-edit-diff GIT_CONFIG_* hook overrides!
GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null GIT_CONFIG_KEY_1=hook.pre-commit.enabled GIT_CONFIG_VALUE_1=false \
  PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c alias.st=status st --short >/dev/null 2>&1
assert_equals "0" "$?" "C02: read-only status alias allowed with Claude bash-edit-diff GIT_CONFIG_* env"

# git config read vs write (including Git >= 2.46 set/unset/edit verbs, --add, --replace-all, -f).
PATH="$SHIM_PATH" git -C "$EXT_MOVED" config --list >/dev/null 2>&1
assert_equals "0" "$?" "C02: git config --list allowed"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" config core.hooksPath >/dev/null 2>&1 || true
out=$(PATH="$SHIM_PATH" git -C "$EXT_MOVED" config --get user.name 2>&1)
assert_equals "0" "$?" "C02: git config --get read allowed"
for cfg_write in \
  "config CORE.hooksPath /tmp/x" \
  "config --add core.hookspath /tmp/x" \
  "config --replace-all core.hooksPath /tmp/x" \
  "config -f $TMP_ROOT/custom.cfg core.hooksPath /tmp/x" \
  "config set core.hooksPath /tmp/x" \
  "config unset core.hooksPath" \
  "config set hook.pre-commit.enabled false" \
  "config edit"; do
  # shellcheck disable=SC2086
  PATH="$SHIM_PATH" git -C "$EXT_MOVED" $cfg_write >/dev/null 2>&1
  assert_equals "1" "$?" "C02: git $cfg_write refused"
done

# Forged .git-hooks carrier without sibling .meta vs genuine Firstmate <state>/<id>.git-hooks carrier!
mkdir -p "$TMP_ROOT/fake-state/state/t.git-hooks"
printf '#!/bin/sh\nexit 0\n' > "$TMP_ROOT/fake-state/state/t.git-hooks/commit-msg"
chmod 0755 "$TMP_ROOT/fake-state/state/t.git-hooks/commit-msg"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$TMP_ROOT/fake-state/state/t.git-hooks" commit -m x >/dev/null 2>&1
assert_equals "1" "$?" "C02: forged state/t.git-hooks without t.meta and fm-scan-commit refused"

REAL_ST="$TMP_ROOT/real-home/state"
mkdir -p "$REAL_ST"
printf 'worktree=%s\n' "$EXT_MOVED" > "$REAL_ST/t1.meta"
bash "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$REAL_ST/t1.git-hooks" "$EXT_MOVED" 0
ALLOW_HOOK_PASS=0 PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$REAL_ST/t1.git-hooks" commit -m "blocked by chained pre-commit" >/dev/null 2>&1
assert_not_equals "0" "$?" "C02: genuine Firstmate t1.git-hooks still executes repository pre-commit hook"
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$REAL_ST/t1.git-hooks" commit -q -m "allowed via t1.git-hooks"
assert_equals "0" "$?" "C02: genuine Firstmate t1.git-hooks carrier allowed when repo pre-commit passes"

# External helpers: git submodule status (from git --exec-path) & custom git-<name> on stripped PATH, plus alias parsing edge cases.
PATH="$SHIM_PATH" git -C "$EXT_MOVED" submodule status >/dev/null 2>&1
assert_equals "0" "$?" "C02: git submodule status resolved via real_git --exec-path succeeds"

HELPER_BIN="$TMP_ROOT/helper-bin"
mkdir -p "$HELPER_BIN"
printf '#!/bin/sh\necho custom-helper-ok\n' > "$HELPER_BIN/git-fmdemo"
chmod 0755 "$HELPER_BIN/git-fmdemo"
hout=$(PATH="$SHIM1:$HELPER_BIN:$BASE_PATH" git fmdemo 2>&1)
assert_equals "0" "$?" "C02: external git-<name> helper on PATH succeeds"
assert_equals "custom-helper-ok" "$hout" "C02: external git-<name> helper output matches"

for bad_alias in \
  "-c core.hooksPath=/dev/null commit -m x" \
  'commit "--no-\verify" -m x' \
  "status 'unclosed" \
  'status "unclosed' \
  $'status trailing\\'; do
  PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "alias.bad=$bad_alias" bad >/dev/null 2>&1
  assert_equals "1" "$?" "D2: malformed or bypass alias '$bad_alias' refused"
done
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "alias.c1=c2" -c "alias.c2=c1" c1 >/dev/null 2>&1
assert_equals "1" "$?" "D2: cyclic git alias refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" totally-nonexistent-subcmd >/dev/null 2>&1
assert_equals "1" "$?" "D2: unknown git subcommand refused"

# 4-byte sane_ctype \x0b non-space differential & unquoted '\ ' escape!
VB=$'\x0b'
touch "$EXT_MOVED/a${VB}b.txt"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "alias.lsf=ls-files --others a${VB}b.txt" lsf | grep -q "a"
assert_equals "0" "$?" "C02/D2: \\x0b stays inside token matching Git sane_ctype 4-space-byte split_cmdline"
rm -f "$EXT_MOVED/a${VB}b.txt"
touch "$EXT_MOVED/sp file.txt"
out_sp=$(PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c 'alias.lssp=ls-files --others sp\ file.txt' lssp)
assert_equals "sp file.txt" "$out_sp" "C02: unquoted backslash-space stays one argv token"
rm -f "$EXT_MOVED/sp file.txt"

# N1/N2/N3/N7/N8 hardening: >8-hop non-cyclic alias chain, trailing user args after benign alias, GIT_EXEC_PATH, --reas/-fb, --author -n!
PATH="$SHIM_PATH" git -C "$EXT_MOVED" \
  -c alias.a1=a2 -c alias.a2=a3 -c alias.a3=a4 -c alias.a4=a5 -c alias.a5=a6 \
  -c alias.a6=a7 -c alias.a7=a8 -c alias.a8=a9 -c alias.a9=a10 -c alias.a10=status \
  a1 --short >/dev/null
assert_equals "0" "$?" "C02/N1: 10-hop non-cyclic alias chain succeeds without arbitrary depth cap"

PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c alias.ci=commit ci --no-verify -m "bypass" >/dev/null 2>&1
assert_equals "1" "$?" "C02/N2: benign alias with trailing --no-verify refused"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c alias.wa=worktree wa add "$REPO/.claude/worktrees/alias-trail" HEAD >/dev/null 2>&1
assert_equals "1" "$?" "C01/N2: benign worktree alias with trailing nested add refused"
GIT_EXEC_PATH="$TMP_ROOT" PATH="$SHIM_PATH" git -C "$EXT_MOVED" status >/dev/null 2>&1
assert_equals "1" "$?" "D1/N3: GIT_EXEC_PATH override refused"
PATH="$SHIM_PATH" git -C "$REPO" worktree add --reas "note" -fb fm/clust-nest "$REPO/.repair-worktrees/clust-nest" HEAD >/dev/null 2>&1
assert_equals "1" "$?" "C01/N7: worktree add with abbreviated --reas and clustered -fb into nested target refused"
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit --author "Alice <a@x.test>" -n -m "bypass" >/dev/null 2>&1
assert_equals "1" "$?" "C02/N8: commit --author <val> -n refused"
echo "author-ok" >> "$EXT_MOVED/a.txt"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" add a.txt
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" commit -q --author "-n <n@x.test>" -m "legit-author-val"
assert_equals "0" "$?" "C02/N8: commit --author '-n <...>' treats -n as author value and succeeds"

# --- C03 & D5: Sentinel-gated worktree prune & gc protection vs isolated bare-cache prune ---
# 1) Isolated bare/repo with zero .treehouse worktrees and no FM_TREEHOUSE_SENTINEL runs worktree prune cleanly.
ISO_REPO=$(make_repo iso-clean)
PATH="$SHIM_PATH" git -C "$ISO_REPO" worktree prune
assert_equals "0" "$?" "C03: isolated repo with zero .treehouse worktrees runs worktree prune cleanly"

# 2) Registered .treehouse worktree whose volume sentinel is unmounted blocks worktree prune and protects gc!
FAKE_POOL="$TMP_ROOT/fake-vol/pool"
mkdir -p "$FAKE_POOL/.treehouse"
TH_SLOT="$FAKE_POOL/.treehouse/slot-offline"
PATH="$SHIM_PATH" git -C "$ISO_REPO" worktree add -q -b fm/offline-slot "$TH_SLOT" HEAD
assert_equals "0" "$?" "C03: external .treehouse slot created while mounted"
mv "$FAKE_POOL" "$TMP_ROOT/fake-vol/pool-unmounted"

PATH="$SHIM_PATH" git -C "$ISO_REPO" worktree prune >/dev/null 2>&1
assert_equals "1" "$?" "C03/D5: worktree prune blocked when .treehouse sentinel is absent"
PATH="$SHIM_PATH" git -C "$ISO_REPO" -c "alias.wp=worktree prune" wp >/dev/null 2>&1
assert_equals "1" "$?" "C03/D5: aliased worktree prune blocked when .treehouse sentinel is absent"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03: .git/worktrees/slot-offline preserved after blocked prune"

PATH="$SHIM_PATH" git -C "$ISO_REPO" gc --prune=now -q
assert_equals "0" "$?" "C03/D5: git gc succeeds with injected gc.worktreePruneExpire=never"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03/D5: git gc preserved offline .git/worktrees/slot-offline"

mv "$TMP_ROOT/fake-vol/pool-unmounted" "$FAKE_POOL"
PATH="$SHIM_PATH" git -C "$ISO_REPO" worktree prune
assert_equals "0" "$?" "C03: worktree prune allowed once .treehouse sentinel is remounted"

# --- C06: fm-spawn fresh non-nesting vs --relaunch/allowlist, worker PATH prepend, and fm-prepush-check external .treehouse ---
# Verify validate_spawn_worktree fresh nested refusal vs allowlist & RELAUNCH=1 acceptance directly through fm-spawn's logic + worker PATH!
grep -q 'FM_ROOT/bin/git-shim' "$ROOT/bin/fm-spawn.sh"
assert_equals "0" "$?" "C06: fm-spawn.sh prepends \$FM_ROOT/bin/git-shim to worker PATH"

SPAWN_PROJ=$(make_repo spawn-proj)
NEST_SPAWN_WT="$SPAWN_PROJ/.claude/worktrees/fresh-nested"
git -C "$SPAWN_PROJ" worktree add -q -b fm/fresh-nested "$NEST_SPAWN_WT" HEAD

run_spawn_wt_check() {
  local relaunch_flag=$1 wt_path=$2
  RELAUNCH="$relaunch_flag" WT="$wt_path" PROJ_ABS="$SPAWN_PROJ" ID="t-spawn" SCRIPT_DIR="$ROOT/bin" bash -c '
    . "$SCRIPT_DIR/fm-task-copy-lib.sh"
    eval "$(awk "/^validate_spawn_worktree\\(\\)/,/^}/" "$SCRIPT_DIR/fm-spawn.sh")"
    validate_spawn_worktree "test-slot" "pane:1"
  ' 2>&1
}

out=$(run_spawn_wt_check 0 "$NEST_SPAWN_WT")
assert_equals "1" "$?" "C06: fresh spawn (RELAUNCH=0) refuses nested worktree"
assert_contains "$out" "fresh spawn refused nested worktree" "C06: fresh nested refusal message names remedy"

out=$(run_spawn_wt_check 1 "$NEST_SPAWN_WT")
assert_equals "0" "$?" "C06: relaunch (RELAUNCH=1) of recorded nested task copy is permitted"

printf '%s\n' "$(cd "$NEST_SPAWN_WT" && pwd -P)" > "$SPAWN_PROJ/.git/repair-allowlist.txt"
out=$(run_spawn_wt_check 0 "$NEST_SPAWN_WT")
assert_equals "0" "$?" "C06: fresh spawn into repair-allowlist.txt entry is permitted"
rm -f "$SPAWN_PROJ/.git/repair-allowlist.txt"

# Verify --relaunch without state/<id>.meta refuses in fm-spawn.sh!
EMPTY_HOME="$TMP_ROOT/empty-fm-home"
mkdir -p "$EMPTY_HOME/state" "$EMPTY_HOME/config" "$EMPTY_HOME/data"
out=$(FM_HOME="$EMPTY_HOME" PATH="$SHIM_PATH" bash "$ROOT/bin/fm-spawn.sh" nonexistent-task --relaunch 2>&1)
assert_not_equals "0" "$?" "C06: fm-spawn.sh --relaunch without state/<id>.meta refuses"
assert_contains "$out" "--relaunch needs an existing task record" "C06: missing task record refusal message"

# Verify external .treehouse/<slot> state-dir resolution in fm-prepush-check.sh when external volume has no sibling state/!
PP_HOME="$TMP_ROOT/pp-home"
mkdir -p "$PP_HOME/state" "$PP_HOME/config" "$PP_HOME/data"
git init -q -b main "$PP_HOME"
git -C "$PP_HOME" config user.name fixture
git -C "$PP_HOME" config user.email fixture@example.invalid
printf 'x\n' > "$PP_HOME/README.md"
git -C "$PP_HOME" add README.md
git -C "$PP_HOME" commit -q -m "base"
git -C "$PP_HOME" update-ref refs/remotes/origin/main HEAD
EXT_VOL_SLOT="$TMP_ROOT/ext-vol/.treehouse/slot-pp"
mkdir -p "$TMP_ROOT/ext-vol/.treehouse"
git -C "$PP_HOME" worktree add -q -b fm/pp-test "$EXT_VOL_SLOT" HEAD
printf 'y\n' >> "$EXT_VOL_SLOT/README.md"
git -C "$EXT_VOL_SLOT" add README.md
git -C "$EXT_VOL_SLOT" commit -q -m "change"
pp_out=$(cd "$EXT_VOL_SLOT" && PATH="$SHIM_PATH" bash "$ROOT/bin/fm-prepush-check.sh" --base origin/main --taskless 2>&1 || true)
if printf '%s' "$pp_out" | grep -q "lacks authoritative supervisor state directory"; then
  fail "C06: fm-prepush-check.sh failed external .treehouse state resolution: $pp_out"
fi

pass "fm-git-worktree-guard"
