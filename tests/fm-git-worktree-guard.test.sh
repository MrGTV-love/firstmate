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

# Forged .git-hooks carriers (missing meta/scan, complete forgery omitting pre-commit, non-chaining pre-commit, wrong-worktree carrier) vs genuine Firstmate carrier!
mkdir -p "$TMP_ROOT/fake-state/state/t.git-hooks"
printf '#!/bin/sh\nexit 0\n' > "$TMP_ROOT/fake-state/state/t.git-hooks/commit-msg"
chmod 0755 "$TMP_ROOT/fake-state/state/t.git-hooks/commit-msg"
PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$TMP_ROOT/fake-state/state/t.git-hooks" commit -m x >/dev/null 2>&1
assert_equals "1" "$?" "C02: forged state/t.git-hooks without t.meta and fm-scan-commit refused"

FORGED_HOME="$TMP_ROOT/forged-home"
mkdir -p "$FORGED_HOME/data" "$FORGED_HOME/projects" "$FORGED_HOME/state/fg.git-hooks" "$FORGED_HOME/config"
touch "$FORGED_HOME/state/.last-watcher-beat"
printf 'worktree=%s\n' "$EXT_MOVED" > "$FORGED_HOME/state/fg.meta"
for fhook in fm-scan-commit commit-msg; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FORGED_HOME/state/fg.git-hooks/$fhook"
  chmod 500 "$FORGED_HOME/state/fg.git-hooks/$fhook"
done
chmod 500 "$FORGED_HOME/state/fg.git-hooks"
ALLOW_HOOK_PASS=0 PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$FORGED_HOME/state/fg.git-hooks" commit -m "forged missing pre-commit" >/dev/null 2>&1
assert_equals "1" "$?" "C02/F1: complete forgery with meta + fm-scan-commit but omitting pre-commit refused"

chmod 700 "$FORGED_HOME/state/fg.git-hooks"
for fhook in pre-commit pre-merge-commit; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FORGED_HOME/state/fg.git-hooks/$fhook"
  chmod 500 "$FORGED_HOME/state/fg.git-hooks/$fhook"
done
chmod 500 "$FORGED_HOME/state/fg.git-hooks"
ALLOW_HOOK_PASS=0 PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$FORGED_HOME/state/fg.git-hooks" commit -m "forged non-chaining pre-commit" >/dev/null 2>&1
assert_equals "1" "$?" "C02/F1: forgery with non-chaining pre-commit refused"

REAL_HOME="$TMP_ROOT/real-home"
REAL_ST="$REAL_HOME/state"
mkdir -p "$REAL_HOME/data" "$REAL_HOME/projects" "$REAL_ST" "$REAL_HOME/config"
touch "$REAL_ST/.last-watcher-beat"
printf 'worktree=%s\n' "$REPO" > "$REAL_ST/wrongwt.meta"
bash "$ROOT/bin/fm-git-strip-ai-trailers.sh" install "$REAL_ST/wrongwt.git-hooks" "$REPO" 0
ALLOW_HOOK_PASS=1 PATH="$SHIM_PATH" git -C "$EXT_MOVED" -c "core.hooksPath=$REAL_ST/wrongwt.git-hooks" commit -m "wrong worktree carrier" >/dev/null 2>&1
assert_equals "1" "$?" "C02/F1: carrier bound to different worktree refused"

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

# Relative -C from parent directory: both configured alias lookup and offline sentinel discovery must not double-apply -C!
git -C "$ISO_REPO" config alias.relst "status --short"
rel_alias_out=$(cd "$TMP_ROOT" && PATH="$SHIM_PATH" git -C "$(basename "$ISO_REPO")" relst 2>&1)
assert_equals "0" "$?" "C01/C02: relative -C resolves repository alias cleanly without double-applying -C ($rel_alias_out)"
(cd "$TMP_ROOT" && PATH="$SHIM_PATH" git -C "$(basename "$ISO_REPO")" worktree prune >/dev/null 2>&1)
assert_equals "1" "$?" "C03/D5: relative -C worktree prune still discovers repository sentinel and blocks when absent"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03: .git/worktrees/slot-offline preserved after relative -C prune"

PATH="$SHIM_PATH" git -C "$ISO_REPO" gc --prune=now -q
assert_equals "0" "$?" "C03/D5: git gc succeeds with injected gc.worktreePruneExpire=never"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03/D5: git gc preserved offline .git/worktrees/slot-offline"

# Conflicting caller -c gc.worktreePruneExpire=now AND GIT_CONFIG_COUNT override MUST be defeated by protective never!
PATH="$SHIM_PATH" git -C "$ISO_REPO" -c gc.worktreePruneExpire=now gc --prune=now -q
assert_equals "0" "$?" "C03/D5: git -c gc.worktreePruneExpire=now gc succeeds with effective never override"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03/D5: protective gc.worktreePruneExpire=never defeated caller -c gc.worktreePruneExpire=now"

GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gc.worktreePruneExpire GIT_CONFIG_VALUE_0=now \
  PATH="$SHIM_PATH" git -C "$ISO_REPO" gc --prune=now -q
assert_equals "0" "$?" "C03/D5: GIT_CONFIG_COUNT gc.worktreePruneExpire=now gc succeeds with effective never override"
assert_present "$ISO_REPO/.git/worktrees/slot-offline" "C03/D5: protective gc.worktreePruneExpire=never defeated GIT_CONFIG_COUNT override"

mv "$TMP_ROOT/fake-vol/pool-unmounted" "$FAKE_POOL"
PATH="$SHIM_PATH" git -C "$ISO_REPO" gc --prune=now -q
assert_equals "0" "$?" "C03: normal git gc succeeds when sentinel is mounted"
PATH="$SHIM_PATH" git -C "$ISO_REPO" worktree prune
assert_equals "0" "$?" "C03: worktree prune allowed once .treehouse sentinel is remounted"

# --- C06: Real bin/fm-spawn.sh fresh non-nesting vs --relaunch/allowlist, worker PATH prepend, and exit-0 fm-prepush-check ---
unset CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS \
  ATLASSIAN_AGENT_TYPE ROVODEV_CLI GEMINI_CLI AGENT FM_OMP_HARNESS
# shellcheck source=tests/fm-agy-harness-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-agy-harness-helpers.sh"

NODE_BIN=$(command -v node) || fail "test needs node"
NODE_BIN_DIR=$(dirname "$NODE_BIN")
JQ_BIN=$(command -v jq) || fail "test needs jq"
SPAWN_DEP_BIN=$(fm_fakebin "$TMP_ROOT/spawn-deps")
ln -s "$JQ_BIN" "$SPAWN_DEP_BIN/jq"
SPAWN_BASE_PATH="$SPAWN_DEP_BIN:$NODE_BIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin"

run_real_spawn() {
  local case_dir=$1 home=$2 proj=$3 pane_wt=$4 fakebin=$5 id=$6
  shift 6
  HOME="$home" FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$pane_wt" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" \
    FM_FAKE_TMUX_CALL_LOG="$case_dir/tmux-calls.log" \
    FM_FAKE_AGY_STATE="$case_dir/agy.state" \
    FM_FAKE_AGY_SETTINGS="$home/.gemini/antigravity-cli/settings.json" \
    FM_AGY_READY_POLLS=4 FM_AGY_POLL_INTERVAL=0 FM_AGY_MODELS_TIMEOUT=1 \
    PATH="$fakebin:$SPAWN_BASE_PATH" \
    "$ROOT/bin/fm-spawn.sh" "$@" 2>&1
}

# 1) Real external spawn launches cleanly and prepends $ROOT/bin/git-shim to the launched worker's runtime PATH!
SP_ID="spawn-ext-c06"
rec=$(make_agy_spawn_case spawn-ext "$SP_ID")
read_agy_spawn_record "$rec"
sp_out=$(run_real_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SP_ID" \
  "$SP_ID" "$PROJ_DIR" --harness agy --mode direct-PR --yolo off --model gemini-3.8-flash-low)
assert_equals "0" "$?" "C06: real fm-spawn.sh succeeds on external worktree ($sp_out)"
LAUNCH_SCRIPT=$(cat "$CASE_DIR/launch.log")
assert_contains "$LAUNCH_SCRIPT" "$ROOT/bin/git-shim" "C06: launched worker script prepends \$FM_ROOT/bin/git-shim to PATH"
WORKER_PATH=$(python3 - "$LAUNCH_SCRIPT" <<'PY'
import re, shlex, subprocess, sys
tokens = shlex.split(sys.argv[1])
inner = next((t for t in reversed(tokens) if "export PATH=" in t), sys.argv[1])
m = re.search(r"export PATH=[^;]+;", inner)
stmt = m.group(0) if m else ""
out = subprocess.check_output(["/bin/sh", "-c", f'{stmt} printf "%s" "$PATH"'], text=True)
print(out)
PY
)
assert_equals "$ROOT/bin/git-shim" "${WORKER_PATH%%:*}" "C06: worker runtime PATH first entry is exact \$FM_ROOT/bin/git-shim"
PATH="$WORKER_PATH" git -C "$WT_DIR" worktree add -b fm/worker-nested "$WT_DIR/scratch/nested" HEAD >/dev/null 2>&1
assert_equals "1" "$?" "C06: worker runtime PATH blocks nested git worktree add inside launched slot"

# 2) Real fresh spawn into a non-allowlisted nested worktree is refused by fm-spawn.sh!
SP_NEST_ID="spawn-nested-refused"
rec_n=$(make_agy_spawn_case spawn-nest "$SP_NEST_ID")
read_agy_spawn_record "$rec_n"
NEST_SPAWN_WT="$PROJ_DIR/.claude/worktrees/fresh-nested"
git -C "$PROJ_DIR" worktree add -q -b fm/fresh-nested "$NEST_SPAWN_WT" HEAD
sp_nest_out=$(run_real_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$NEST_SPAWN_WT" "$FAKEBIN_DIR" "$SP_NEST_ID" \
  "$SP_NEST_ID" "$PROJ_DIR" --harness agy --mode direct-PR --yolo off --model gemini-3.8-flash-low)
assert_not_equals "0" "$?" "C06: real fm-spawn.sh refuses fresh non-allowlisted nested worktree"
assert_contains "$sp_nest_out" "fresh spawn refused nested worktree" "C06: fresh nested refusal message names remedy"

# 3) Real --relaunch of an already-recorded nested task copy (with prior_worktree= in state/<id>.meta) succeeds!
SP_REL_ID="spawn-nested-relaunch"
REL_DIR="$TMP_ROOT/relaunch-nested"
REL_HOME="$REL_DIR/home"
REL_PROJ="$REL_DIR/proj"
REL_EXT_WT="$REL_DIR/ext-wt"
REL_NEST_WT="$REL_PROJ/.claude/worktrees/recorded-reassoc"
REL_FAKE="$REL_DIR/fake"
REL_FB="$REL_DIR/fakebin"
mkdir -p "$REL_HOME/state" "$REL_HOME/data/$SP_REL_ID" "$REL_HOME/config" "$REL_HOME/projects" "$REL_FAKE" "$REL_FB" "$REL_DIR/uhome"
touch "$REL_HOME/state/.last-watcher-beat"
fm_git_worktree "$REL_PROJ" "$REL_EXT_WT" "fm/ext-rel"
git -C "$REL_PROJ" worktree add -q -b fm/recorded-reassoc "$REL_NEST_WT" HEAD
fm_test_brief "$REL_HOME/data/$SP_REL_ID/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise recorded nested relaunch.
## Firstmate spec
Verify recorded nested relaunch receives git-shim.
EOF
cat > "$REL_FB/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || payload=$(cat "$staged")
          printf '%s\n' "$payload" > "$D/launch"
          printf 'codex\n' > "$D/command"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) printf 'fm-%s\n' "$FM_FAKE_ID"; exit 0 ;;
esac
exit 0
SH
cat > "$REL_FB/codex" <<'SH'
#!/bin/sh
if [ "${1:-}" = --version ]; then printf '0.99.0\n'; exit 0; fi
exit 0
SH
chmod +x "$REL_FB/tmux" "$REL_FB/codex"
fm_fake_exit0 "$REL_FB" sleep treehouse gh-axi gh
printf 'zsh' > "$REL_FAKE/command"
printf '%s' "$REL_NEST_WT" > "$REL_FAKE/cwd"
: > "$REL_FAKE/launch"
cat > "$REL_HOME/state/$SP_REL_ID.meta" <<EOF
window=fmses:fm-$SP_REL_ID
endpoint_task_id=$SP_REL_ID
worktree=$REL_NEST_WT
prior_worktree=$REL_EXT_WT
project=$REL_PROJ
harness=codex
kind=ship
mode=direct-PR
yolo=off
tasktmp=$REL_DIR/tasktmp
model=default
effort=default
EOF
sp_rel_out=$(env PATH="$REL_FB:$SPAWN_BASE_PATH" FM_HOME="$REL_HOME" FM_FAKE_DIR="$REL_FAKE" FM_FAKE_ID="$SP_REL_ID" \
  HOME="$REL_DIR/uhome" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
  FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
  "$ROOT/bin/fm-spawn.sh" "$SP_REL_ID" --relaunch 2>&1)
assert_equals "0" "$?" "C06: real fm-spawn.sh --relaunch permits recorded nested task copy ($sp_rel_out)"
assert_contains "$(cat "$REL_FAKE/launch")" "$ROOT/bin/git-shim" "C06: relaunched nested worker also receives git-shim on PATH"

# 4) Real external .treehouse/<slot> fm-prepush-check.sh exits 0 (verifying state-dir resolution via common_parent)!
PP_HOME="$TMP_ROOT/pp-home"
PP_FAKEBIN="$TMP_ROOT/pp-fakebin"
mkdir -p "$PP_HOME/state" "$PP_HOME/config" "$PP_HOME/data" "$PP_HOME/bin" "$PP_FAKEBIN"
git init -q -b main "$PP_HOME"
git -C "$PP_HOME" config user.name fixture
git -C "$PP_HOME" config user.email fixture@example.invalid
git -C "$PP_HOME" remote add origin "https://example.com/owner/repo.git"
for guard_script in fm-pr-guards.sh fm-test-run.sh fm-lint.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$PP_HOME/bin/$guard_script"
  chmod +x "$PP_HOME/bin/$guard_script"
done
printf 'repos: []\n' > "$PP_HOME/.pre-commit-config.yaml"
printf '#!/usr/bin/env bash\nexit 0\n' > "$PP_FAKEBIN/pre-commit"
printf '#!/usr/bin/env bash\nexit 1\n' > "$PP_FAKEBIN/uv"
chmod +x "$PP_FAKEBIN/pre-commit" "$PP_FAKEBIN/uv"
git -C "$PP_HOME" add bin .pre-commit-config.yaml
git -C "$PP_HOME" commit -q -m "base"
git -C "$PP_HOME" update-ref refs/remotes/origin/main HEAD
EXT_VOL_SLOT="$TMP_ROOT/ext-vol/.treehouse/slot-pp"
mkdir -p "$TMP_ROOT/ext-vol/.treehouse"
git -C "$PP_HOME" worktree add -q -b fm/pp-test "$EXT_VOL_SLOT" HEAD
printf 'y\n' > "$EXT_VOL_SLOT/change.txt"
git -C "$EXT_VOL_SLOT" add change.txt
git -C "$EXT_VOL_SLOT" commit -q -m "change"
pp_out=$(cd "$EXT_VOL_SLOT" && PATH="$SHIM1:$PP_FAKEBIN:$BASE_PATH" bash "$ROOT/bin/fm-prepush-check.sh" --base origin/main 2>&1)
pp_rc=$?
assert_equals "0" "$pp_rc" "C06: fm-prepush-check.sh exits 0 from external .treehouse slot ($pp_out)"
assert_contains "$pp_out" "merge_tree=" "C06: fm-prepush-check.sh completed merge-tree verification in external .treehouse slot"

# 4b) Direct fm-guard-readiness.py execution against external .treehouse slot lacking volume-local state/ (positive match + task-id mismatch + conflicting .meta)!
EXT_SLOT_REAL=$(cd "$EXT_VOL_SLOT" && pwd -P)
PP_BASE_SHA=$(git -C "$EXT_VOL_SLOT" rev-parse origin/main)
PP_HEAD_SHA=$(git -C "$EXT_VOL_SLOT" rev-parse HEAD)
mkdir -p "$PP_HOME/data/pp-task"
printf 'worktree=%s\n' "$EXT_SLOT_REAL" > "$PP_HOME/state/pp-task.meta"
gr_ok=$(python3 "$ROOT/bin/fm-guard-readiness.py" check --record-dir "$PP_HOME/data/pp-task" --repo-dir "$EXT_VOL_SLOT" --base "$PP_BASE_SHA" --head "$PP_HEAD_SHA" --auto --task-id pp-task --json 2>&1)
assert_equals "0" "$?" "E1: fm-guard-readiness.py resolves rep_states metadata for external .treehouse slot ($gr_ok)"
assert_contains "$gr_ok" '"ok":true' "E1: external .treehouse slot readiness check returns ok=true"
gr_mismatch=$(python3 "$ROOT/bin/fm-guard-readiness.py" check --record-dir "$PP_HOME/data/pp-task" --repo-dir "$EXT_VOL_SLOT" --base "$PP_BASE_SHA" --head "$PP_HEAD_SHA" --auto --task-id wrong-task --json 2>&1)
assert_not_equals "0" "$?" "E1: fm-guard-readiness.py rejects --task-id mismatch against rep_states metadata"
assert_contains "$gr_mismatch" "mismatches authoritative worktree task" "E1: task-id mismatch diagnostic cites derived authoritative task"
printf 'worktree=%s\n' "$EXT_SLOT_REAL" > "$PP_HOME/state/pp-conflict.meta"
gr_conflict=$(python3 "$ROOT/bin/fm-guard-readiness.py" check --record-dir "$PP_HOME/data/pp-task" --repo-dir "$EXT_VOL_SLOT" --base "$PP_BASE_SHA" --head "$PP_HEAD_SHA" --auto --json 2>&1)
assert_not_equals "0" "$?" "E1: fm-guard-readiness.py rejects conflicting rep_states metadata entries for external .treehouse slot"
assert_contains "$gr_conflict" "multiple state/*.meta entries claim worktree" "E1: conflicting rep_states diagnostic printed"
rm -f "$PP_HOME/state/pp-conflict.meta"

# 5) Symlink followed by '..' resolves symlink BEFORE '..' on BOTH worktree add and worktree move (plus external positive control)!
mkdir -p "$REPO/subdir" "$TMP_ROOT/outside-links" "$TMP_ROOT/ext-real/subdir"
ln -s "$REPO/subdir" "$TMP_ROOT/outside-links/repo-link"
ln -s "$TMP_ROOT/ext-real/subdir" "$TMP_ROOT/outside-links/ext-link"
PATH="$SHIM_PATH" git -C "$REPO" worktree add -b fm/sym-dotdot-nest "$TMP_ROOT/outside-links/repo-link/../nested-via-link" HEAD >/dev/null 2>&1
assert_equals "1" "$?" "C01: worktree add via /outside/repo-link/../nested refused"
PATH="$SHIM_PATH" git -C "$REPO" worktree add -q -b fm/sym-dotdot-ext "$TMP_ROOT/outside-links/ext-link/../ext-via-link" HEAD
assert_equals "0" "$?" "C01: worktree add via /outside/ext-link/../ext-via-link allowed"
PATH="$SHIM_PATH" git -C "$REPO" worktree move "$TMP_ROOT/ext-real/ext-via-link" "$TMP_ROOT/outside-links/repo-link/../moved-into-repo" >/dev/null 2>&1
assert_equals "1" "$?" "C01: worktree move via /outside/repo-link/../moved-into-repo refused"
PATH="$SHIM_PATH" git -C "$REPO" worktree move "$TMP_ROOT/ext-real/ext-via-link" "$TMP_ROOT/outside-links/ext-link/../moved-ext"
assert_equals "0" "$?" "C01: worktree move via /outside/ext-link/../moved-ext allowed"
git -C "$REPO" worktree remove -f "$TMP_ROOT/ext-real/moved-ext"

pass "fm-git-worktree-guard"
