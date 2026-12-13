#!/usr/bin/env bash
# Opt-in Git pre-commit and pre-merge-commit guard blocking direct commits or
# merges in a repository's primary checkout, submodules, or unallowlisted nested
# worktrees while permitting external linked worktrees (<git-common-dir>/worktrees/<id>).
#
# Usage:
#   fm-main-checkout-hook.sh check [--repo DIR]
#   fm-main-checkout-hook.sh install [--chain] [--repo DIR]
#   fm-main-checkout-hook.sh remove [--repo DIR]
#   fm-main-checkout-hook.sh status [--repo DIR]
#
# Environment:
#   FM_ALLOW_MAIN_COMMIT=1  Emergency override allowing a primary-checkout commit
#                           or merge (recorded as an override guard event).
#
# Safety:
#   - `check` fails closed if Git worktree identity cannot be resolved.
#   - `install` and `remove` only manage files carrying the Firstmate marker and
#     never overwrite or delete unmanaged hooks (unless `--chain` preserves them
#     at `<hook>.fm-chained`) or symbolic links.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
MARKER="# FIRSTMATE-MANAGED-MAIN-CHECKOUT-HOOK"
HOOK_NAMES="pre-commit pre-merge-commit"

usage() {
  sed -n '2,20{s/^# \{0,1\}//;p;}' "$0"
}

emit_event() {
  [ -x "$SCRIPT_DIR/fm-guard-event.sh" ] || return 0
  "$SCRIPT_DIR/fm-guard-event.sh" main-checkout-commit "$@" >/dev/null 2>&1 || true
}

ACTION=${1:-}
case "$ACTION" in
  check|install|remove|status)
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    printf 'usage: %s check|install [--chain]|remove|status [--repo DIR]\n' "${0##*/}" >&2
    exit 2
    ;;
esac

REPO_ARG=""
CHAIN_ARG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      if [ $# -lt 2 ]; then
        printf 'usage: %s check|install [--chain]|remove|status [--repo DIR]\n' "${0##*/}" >&2
        exit 2
      fi
      REPO_ARG=$2
      shift 2
      ;;
    --chain)
      if [ "$ACTION" != "install" ]; then
        printf 'usage: %s check|install [--chain]|remove|status [--repo DIR]\n' "${0##*/}" >&2
        exit 2
      fi
      CHAIN_ARG=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'usage: %s check|install [--chain]|remove|status [--repo DIR]\n' "${0##*/}" >&2
      exit 2
      ;;
  esac
done

git_in_target() {
  if [ -n "$REPO_ARG" ]; then
    env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
      git -C "$REPO_ARG" "$@"
  else
    git "$@"
  fi
}

resolve_git_dirs() {
  if [ -n "$REPO_ARG" ] && [ ! -d "$REPO_ARG" ]; then
    return 1
  fi
  local raw_gd raw_cd
  raw_gd=$(git_in_target rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  raw_cd=$(git_in_target rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ -n "$raw_gd" ] && [ -d "$raw_gd" ] || return 1
  [ -n "$raw_cd" ] && [ -d "$raw_cd" ] || return 1
  RESOLVED_GD=$(cd "$raw_gd" && pwd -P) || return 1
  RESOLVED_CD=$(cd "$raw_cd" && pwd -P) || return 1
  return 0
}

nested_worktree_decision() {
  python3 - "$1" "$2" <<'PY'
import errno
import os
import stat
import sys
from pathlib import Path

top = Path(sys.argv[1])
common = Path(sys.argv[2])

enclosing_git = None
for anc in top.parents:
    if str(anc) == anc.anchor:
        continue
    dot_git = anc / ".git"
    if os.path.lexists(dot_git):
        enclosing_git = anc
        break

if enclosing_git is None:
    print("OK")
    raise SystemExit(0)

allowlist = common / "repair-allowlist.txt"
if os.path.lexists(allowlist):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(allowlist), flags)
    except OSError as exc:
        print(f"DENY_ALLOWLIST_INVALID:{exc.strerror or exc}")
        raise SystemExit(1)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            print("DENY_ALLOWLIST_INVALID:not a regular file")
            raise SystemExit(1)
        with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                entry = raw.strip()
                if not entry or entry.startswith("#"):
                    continue
                try:
                    if os.path.realpath(entry) == str(top):
                        print("OK_ALLOWLIST")
                        raise SystemExit(0)
                except OSError:
                    continue
    except OSError as exc:
        print(f"DENY_ALLOWLIST_INVALID:{exc.strerror or exc}")
        raise SystemExit(1)

for anc in top.parents:
    if str(anc) == anc.anchor:
        continue
    state_dir = anc / "state"
    agents_md = anc / "AGENTS.md"
    bin_spawn = anc / "bin" / "fm-spawn.sh"
    try:
        if not stat.S_ISDIR(os.lstat(state_dir).st_mode):
            continue
    except OSError:
        continue
    if not ((not agents_md.is_symlink() and agents_md.is_file()) or (not bin_spawn.is_symlink() and bin_spawn.is_file())):
        continue
    try:
        entries = sorted(os.listdir(state_dir))
    except OSError:
        continue
    for name in entries:
        if not name.endswith(".meta"):
            continue
        meta_path = state_dir / name
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        try:
            mfd = os.open(str(meta_path), flags)
        except OSError:
            continue
        try:
            if not stat.S_ISREG(os.fstat(mfd).st_mode):
                os.close(mfd)
                continue
            with os.fdopen(mfd, "r", encoding="utf-8", errors="replace") as mfh:
                lines = mfh.read().splitlines()
        except OSError:
            continue
        kv = {}
        for line in lines:
            if "=" in line:
                k, v = line.split("=", 1)
                kv[k.strip()] = v.strip()
        wt_val = kv.get("worktree", "")
        prior_val = kv.get("prior_worktree", "")
        if wt_val and prior_val:
            try:
                if os.path.realpath(wt_val) == str(top):
                    print("OK_REASSOCIATED")
                    raise SystemExit(0)
            except OSError:
                continue

print(f"DENY_NESTED:{enclosing_git}")
raise SystemExit(1)
PY
}

do_check() {
  if ! resolve_git_dirs; then
    emit_event deny --source-ok false
    printf 'fm-main-checkout-hook: refused: cannot resolve git worktree identity; commit from an isolated worktree created by bin/fm-spawn.sh or treehouse get --base main -b fm/<topic>.\n' >&2
    exit 1
  fi

  case "$RESOLVED_GD/" in
    */.git/modules/*)
      emit_event deny
      printf 'fm-main-checkout-hook: refused: git-dir (%s) is a submodule under .git/modules (submodules are refused even with FM_ALLOW_MAIN_COMMIT=1).\n' "$RESOLVED_GD" >&2
      exit 1
      ;;
  esac

  if [ "$RESOLVED_GD" != "$RESOLVED_CD" ]; then
    local gd_parent raw_top resolved_top verdict
    gd_parent=$(dirname "$RESOLVED_GD")
    if [ "$gd_parent" != "$RESOLVED_CD/worktrees" ]; then
      emit_event deny
      printf 'fm-main-checkout-hook: refused: git-dir (%s) is not a linked worktree under %s/worktrees (submodules and detached gitdirs are refused).\n' "$RESOLVED_GD" "$RESOLVED_CD" >&2
      exit 1
    fi
    raw_top=$(git_in_target rev-parse --show-toplevel 2>/dev/null) || raw_top=""
    if [ -z "$raw_top" ] || [ ! -d "$raw_top" ]; then
      emit_event deny --source-ok false
      printf 'fm-main-checkout-hook: refused: cannot resolve linked worktree top-level directory for %s.\n' "$RESOLVED_GD" >&2
      exit 1
    fi
    resolved_top=$(cd "$raw_top" 2>/dev/null && pwd -P) || {
      emit_event deny --source-ok false
      printf 'fm-main-checkout-hook: refused: cannot canonicalize linked worktree top-level directory (%s).\n' "$raw_top" >&2
      exit 1
    }
    if verdict=$(nested_worktree_decision "$resolved_top" "$RESOLVED_CD"); then
      emit_event allow
      exit 0
    fi
    emit_event deny
    case "$verdict" in
      DENY_ALLOWLIST_INVALID:*)
        printf 'fm-main-checkout-hook: refused: invalid or symlinked %s/repair-allowlist.txt (%s).\n' "$RESOLVED_CD" "${verdict#DENY_ALLOWLIST_INVALID:}" >&2
        ;;
      *)
        printf 'fm-main-checkout-hook: refused: commit or merge in nested linked worktree (%s) inside enclosing checkout (%s); use an external slot via bin/fm-slot-lease.sh.\n' "$resolved_top" "${verdict#DENY_NESTED:}" >&2
        ;;
    esac
    exit 1
  fi

  if [ "${FM_ALLOW_MAIN_COMMIT:-0}" = "1" ]; then
    emit_event allow --override --cleared-by env
    exit 0
  fi

  local top
  top=$(git_in_target rev-parse --show-toplevel 2>/dev/null || pwd -P)
  emit_event deny
  printf 'fm-main-checkout-hook: refused: direct commit or merge in primary checkout (%s); use treehouse get --base main -b fm/<topic> or bin/fm-spawn.sh (emergency override: FM_ALLOW_MAIN_COMMIT=1).\n' "$top" >&2
  exit 1
}

resolve_hooks_dir() {
  HOOKS_DIR="$RESOLVED_CD/hooks"
  local raw_eff eff_parent
  raw_eff=$(unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS
    git_in_target rev-parse --path-format=absolute --git-path hooks 2>/dev/null) || {
    EFFECTIVE_HOOKS_DIR="(unresolvable core.hooksPath)"
    return 1
  }
  EFFECTIVE_HOOKS_DIR=$raw_eff
  eff_parent=$(cd "$(dirname "$raw_eff")" 2>/dev/null && pwd -P) || return 1
  EFFECTIVE_HOOKS_DIR="$eff_parent/$(basename "$raw_eff")"
  [ "$EFFECTIVE_HOOKS_DIR" = "$HOOKS_DIR" ]
}

git_at() {
  local dir=$1
  shift
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    git -C "$dir" "$@"
}

resolve_stable_self() {
  STABLE_SELF=$SELF
  local self_gd self_cd prefix primary first_block
  self_gd=$(git_at "$SCRIPT_DIR" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 0
  self_cd=$(git_at "$SCRIPT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  self_gd=$(cd "$self_gd" && pwd -P) || return 1
  self_cd=$(cd "$self_cd" && pwd -P) || return 1
  [ "$self_gd" != "$self_cd" ] || return 0
  prefix=$(git_at "$SCRIPT_DIR" rev-parse --show-prefix 2>/dev/null) || return 1
  first_block=$(git_at "$SCRIPT_DIR" worktree list --porcelain 2>/dev/null | sed '/^$/q') || return 1
  case $'\n'"$first_block"$'\n' in
    *$'\n'bare$'\n'*) return 1 ;;
  esac
  primary=$(printf '%s\n' "$first_block" | sed -n 's/^worktree //p')
  [ -n "$primary" ] || return 1
  STABLE_SELF="$primary/$prefix$(basename "$SELF")"
  [ -f "$STABLE_SELF" ] && [ -x "$STABLE_SELF" ]
}

classify_hook() {
  local path=$1
  if [ -L "$path" ]; then
    printf 'symlink'
  elif [ ! -e "$path" ]; then
    printf 'absent'
  elif [ ! -f "$path" ]; then
    printf 'unmanaged'
  elif grep -qxF "$MARKER" "$path" 2>/dev/null; then
    printf 'installed'
  else
    printf 'unmanaged'
  fi
}

shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

do_install() {
  if ! resolve_git_dirs; then
    printf 'fm-main-checkout-hook: refused: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'fm-main-checkout-hook: refused: core.hooksPath makes Git run hooks from %s, not %s; unset core.hooksPath or integrate the guard there manually.\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR" >&2
    exit 1
  fi
  if ! resolve_stable_self; then
    printf 'fm-main-checkout-hook: refused: %s is in a linked worktree and the primary checkout has no executable copy; run bin/fm-main-checkout-hook.sh install from the primary checkout.\n' "$SELF" >&2
    exit 1
  fi
  local hooks_dir="$HOOKS_DIR"
  if [ -L "$hooks_dir" ]; then
    printf 'fm-main-checkout-hook: refused: hooks directory is a symbolic link (%s).\n' "$hooks_dir" >&2
    exit 1
  fi
  if [ -e "$hooks_dir" ] && [ ! -d "$hooks_dir" ]; then
    printf 'fm-main-checkout-hook: refused: hooks path is not a directory (%s).\n' "$hooks_dir" >&2
    exit 1
  fi

  local name path chained state
  for name in $HOOK_NAMES; do
    path="$hooks_dir/$name"
    chained="$path.fm-chained"
    state=$(classify_hook "$path")
    if [ -L "$chained" ]; then
      printf 'fm-main-checkout-hook: refused: chained hook backup %s is a symbolic link.\n' "$chained" >&2
      exit 1
    fi
    case "$state" in
      absent|installed) ;;
      unmanaged)
        if [ "$CHAIN_ARG" -ne 1 ] || [ ! -f "$path" ]; then
          printf 'fm-main-checkout-hook: refused: existing %s hook at %s is %s; pass --chain or remove it manually before running bin/fm-main-checkout-hook.sh install.\n' "$name" "$path" "$state" >&2
          exit 1
        fi
        if [ -e "$chained" ]; then
          printf 'fm-main-checkout-hook: refused: existing %s hook is unmanaged and backup %s already exists.\n' "$name" "$chained" >&2
          exit 1
        fi
        ;;
      *)
        printf 'fm-main-checkout-hook: refused: existing %s hook at %s is %s; remove or integrate it manually before running bin/fm-main-checkout-hook.sh install.\n' "$name" "$path" "$state" >&2
        exit 1
        ;;
    esac
  done

  mkdir -p "$hooks_dir" || {
    printf 'fm-main-checkout-hook: refused: could not create hooks directory (%s).\n' "$hooks_dir" >&2
    exit 1
  }

  local quoted_self tmp
  quoted_self=$(shell_quote "$STABLE_SELF")
  for name in $HOOK_NAMES; do
    path="$hooks_dir/$name"
    chained="$path.fm-chained"
    if [ "$CHAIN_ARG" -eq 1 ] && [ "$(classify_hook "$path")" = "unmanaged" ]; then
      if ! mv "$path" "$chained"; then
        printf 'fm-main-checkout-hook: refused: could not move existing %s hook to %s.\n' "$name" "$chained" >&2
        exit 1
      fi
    fi
    tmp=$(mktemp "$hooks_dir/.fm-main-checkout-hook.XXXXXX") || {
      printf 'fm-main-checkout-hook: refused: could not create temp file in %s.\n' "$hooks_dir" >&2
      exit 1
    }
    cat > "$tmp" <<EOF
#!/usr/bin/env bash
$MARKER
guard=$quoted_self
if [ ! -x "\$guard" ]; then
  printf 'fm-main-checkout-hook: refused: guard script %s is missing or not executable; reinstall with bin/fm-main-checkout-hook.sh install or remove with bin/fm-main-checkout-hook.sh remove.\\n' "\$guard" >&2
  exit 1
fi
"\$guard" check || exit \$?
chained="\${0}.fm-chained"
if [ -L "\$chained" ]; then
  printf 'fm-main-checkout-hook: refused: chained hook %s is a symbolic link.\\n' "\$chained" >&2
  exit 1
fi
if [ -f "\$chained" ] && [ -x "\$chained" ]; then
  exec "\$chained" "\$@"
fi
exit 0
EOF
    if ! chmod 0755 "$tmp" || ! mv -f "$tmp" "$path"; then
      rm -f "$tmp"
      printf 'fm-main-checkout-hook: refused: could not write hook %s.\n' "$path" >&2
      exit 1
    fi
  done
  printf 'fm-main-checkout-hook: installed pre-commit and pre-merge-commit hooks in %s\n' "$hooks_dir"
}

do_remove() {
  if ! resolve_git_dirs; then
    printf 'fm-main-checkout-hook: refused: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'fm-main-checkout-hook: refused: core.hooksPath makes Git run hooks from %s, not %s; unset core.hooksPath before running bin/fm-main-checkout-hook.sh remove.\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR" >&2
    exit 1
  fi
  local hooks_dir="$HOOKS_DIR"
  if [ -L "$hooks_dir" ]; then
    printf 'fm-main-checkout-hook: refused: hooks directory is a symbolic link (%s).\n' "$hooks_dir" >&2
    exit 1
  fi
  if [ ! -e "$hooks_dir" ]; then
    printf 'fm-main-checkout-hook: hooks already absent in %s\n' "$hooks_dir"
    exit 0
  fi

  local name path chained state
  for name in $HOOK_NAMES; do
    path="$hooks_dir/$name"
    chained="$path.fm-chained"
    state=$(classify_hook "$path")
    if [ -L "$chained" ]; then
      printf 'fm-main-checkout-hook: refused: chained hook backup %s is a symbolic link.\n' "$chained" >&2
      exit 1
    fi
    case "$state" in
      absent|installed) ;;
      *)
        printf 'fm-main-checkout-hook: refused: hook at %s is %s and not managed by Firstmate.\n' "$path" "$state" >&2
        exit 1
        ;;
    esac
  done

  for name in $HOOK_NAMES; do
    path="$hooks_dir/$name"
    chained="$path.fm-chained"
    if [ "$(classify_hook "$path")" = "installed" ]; then
      if [ -f "$chained" ]; then
        mv -f "$chained" "$path"
      else
        rm -f "$path"
      fi
    fi
  done
  printf 'fm-main-checkout-hook: removed managed hooks in %s\n' "$hooks_dir"
}

do_status() {
  if ! resolve_git_dirs; then
    printf 'fm-main-checkout-hook: error: cannot resolve target git repository.\n' >&2
    exit 1
  fi
  if ! resolve_hooks_dir; then
    printf 'hooks: inactive (core.hooksPath makes Git run hooks from %s, not %s)\n' "$EFFECTIVE_HOOKS_DIR" "$HOOKS_DIR"
    exit 1
  fi
  local hooks_dir="$HOOKS_DIR"
  local name path state all_installed=1
  for name in $HOOK_NAMES; do
    path="$hooks_dir/$name"
    if [ -L "$hooks_dir" ]; then
      state="symlink-dir"
    else
      state=$(classify_hook "$path")
    fi
    printf '%s: %s (%s)\n' "$name" "$state" "$path"
    [ "$state" = "installed" ] || all_installed=0
  done
  [ "$all_installed" -eq 1 ] && exit 0
  exit 1
}

case "$ACTION" in
  check) do_check ;;
  install) do_install ;;
  remove) do_remove ;;
  status) do_status ;;
esac
