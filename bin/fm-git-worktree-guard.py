#!/usr/bin/env python3
"""Pre-execution PATH Git wrapper guard blocking nested worktrees, hook bypasses, and unmounted prunes."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

SHIM_MARKER = b"# FIRSTMATE-MANAGED-GIT-SHIM"
GIT_SANE_SPACE = frozenset({" ", "\t", "\n", "\r"})

INFORMATIONAL_GLOBAL_FLAGS = frozenset(
    {"--version", "-v", "--help", "-h", "--html-path", "--man-path", "--info-path"}
)
BOOLEAN_GLOBAL_FLAGS = frozenset({
    "-p", "--paginate", "-P", "--no-pager", "--no-replace-objects", "--bare",
    "--no-optional-locks", "--literal-pathspecs", "--glob-pathspecs",
    "--noglob-pathspecs", "--icase-pathspecs", "--no-lazy-fetch", "--no-advice",
})
VALUE_GLOBAL_LONG_FLAGS = frozenset({
    "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env", "--attr-source",
})

KNOWN_GIT_BUILTINS = frozenset({
    "add", "am", "annotate", "apply", "archive", "bisect", "blame", "branch", "bundle",
    "cat-file", "check-attr", "check-ignore", "check-mailmap", "check-ref-format",
    "checkout", "checkout-index", "cherry", "cherry-pick", "clean", "clone", "column",
    "commit", "commit-graph", "commit-tree", "config", "count-objects", "credential",
    "describe", "diagnose", "diff", "diff-files", "diff-index", "diff-tree",
    "fast-export", "fast-import", "fetch", "fetch-pack", "fmt-merge-msg",
    "for-each-ref", "for-each-repo", "format-patch", "fsck", "gc", "grep",
    "hash-object", "help", "hook", "index-pack", "init", "init-db", "interpret-trailers",
    "log", "ls-files", "ls-remote", "ls-tree", "mailinfo", "mailsplit", "maintenance",
    "merge", "merge-base", "merge-file", "merge-index", "merge-one-file", "merge-tree",
    "mktag", "mktree", "multi-pack-index", "mv", "name-rev", "notes", "pack-objects",
    "pack-redundant", "pack-refs", "patch-id", "prune", "prune-packed", "pull", "push",
    "range-diff", "read-tree", "rebase", "receive-pack", "reflog", "remote", "repack",
    "replace", "replay", "rerere", "reset", "restore", "rev-list", "rev-parse", "revert",
    "rm", "send-pack", "shortlog", "show", "show-branch", "show-index", "show-ref",
    "sparse-checkout", "stash", "status", "stripspace", "switch", "symbolic-ref", "tag",
    "unpack-file", "unpack-objects", "update-index", "update-ref", "update-server-info",
    "upload-archive", "upload-pack", "var", "verify-commit", "verify-pack", "verify-tag",
    "version", "whatchanged", "worktree", "write-tree",
})

HOOK_GUARDED_SUBCOMMANDS = frozenset(
    {"commit", "merge", "pull", "push", "cherry-pick", "am", "rebase", "config"}
)
WORKTREE_ADD_BOOL_FLAGS = frozenset({
    "-f", "--force", "-d", "--detach", "--checkout", "--no-checkout", "--guess-remote",
    "--no-guess-remote", "--track", "--no-track", "--lock", "-q", "--quiet", "--orphan",
})


def _refuse(msg: str) -> None:
    sys.stderr.write(f"fm-git-worktree-guard: refused: {msg}\n")
    raise SystemExit(1)


def _is_managed_shim(candidate: Path) -> bool:
    try:
        with candidate.open("rb") as fh:
            head = fh.read(256)
        return SHIM_MARKER in head
    except OSError:
        return False


def resolve_real_git(invoked_as: str, env_path: str) -> tuple[str, str]:
    """Locate underlying system git binary after skipping upstream wrappers and # FIRSTMATE-MANAGED-GIT-SHIM entries."""
    base_name = os.path.basename(invoked_as)
    if base_name == "git-worktree":
        _refuse("direct git-worktree dashed invocation is forbidden")

    entries = [e for e in env_path.split(os.pathsep) if e]
    start_idx = 0
    if os.path.sep in invoked_as:
        try:
            invoked_dir = os.path.realpath(os.path.dirname(invoked_as))
            for idx, entry in enumerate(entries):
                if os.path.realpath(entry) == invoked_dir:
                    start_idx = idx + 1
                    break
        except OSError:
            start_idx = 0

    real_git: str | None = None
    kept_dirs: list[str] = []
    for idx, entry in enumerate(entries):
        cand = Path(entry) / "git"
        if cand.is_file() and os.access(cand, os.X_OK):
            if _is_managed_shim(cand):
                continue
            if idx >= start_idx and real_git is None:
                real_git = str(cand)
        if idx >= start_idx:
            kept_dirs.append(entry)

    if real_git is None:
        _refuse("no underlying git binary found on PATH after stripping managed shims")
    return real_git, os.pathsep.join(kept_dirs)


def split_cmdline(cmdline: str) -> list[str]:
    """Parse non-! Git alias string with Git alias.c 4-space-byte sane_ctype split_cmdline grammar."""
    tokens: list[str] = []
    buf: list[str] = []
    in_token = False
    quote: str | None = None
    i = 0
    n = len(cmdline)

    while i < n:
        ch = cmdline[i]
        if quote == "'":
            if ch == "'":
                quote = None
            else:
                buf.append(ch)
            i += 1
            continue
        if quote == '"':
            if ch == '"':
                quote = None
                i += 1
                continue
            if ch == "\\":
                if i + 1 >= n:
                    _refuse("trailing backslash in git alias expansion")
                buf.append(cmdline[i + 1])
                i += 2
                continue
            buf.append(ch)
            i += 1
            continue

        if ch in GIT_SANE_SPACE:
            if in_token:
                tokens.append("".join(buf))
                buf = []
                in_token = False
            i += 1
            continue
        if ch in ("'", '"'):
            in_token = True
            quote = ch
            i += 1
            continue
        if ch == "\\":
            if i + 1 >= n:
                _refuse("trailing backslash in git alias expansion")
            in_token = True
            buf.append(cmdline[i + 1])
            i += 2
            continue
        in_token = True
        buf.append(ch)
        i += 1

    if quote is not None:
        _refuse(f"unclosed {quote} quote in git alias expansion")
    if in_token:
        tokens.append("".join(buf))
    if not tokens:
        _refuse("empty git alias expansion")
    return tokens


def _parse_config_kv(spec: str) -> tuple[str, str, bool]:
    if "=" in spec:
        k, v = spec.split("=", 1)
        return k, v, True
    return spec, "", False


def _parse_global_options(
    argv: list[str],
    start_cwd: Path,
) -> tuple[str | None, list[str], list[str], list[tuple[str, str, bool]], Path, list[str]]:
    """Return (mode_or_subcmd, sub_args, global_opts, inline_configs, effective_cwd, fwd_opts)."""
    global_opts: list[str] = []
    fwd_opts: list[str] = []
    inline_configs: list[tuple[str, str, bool]] = []
    effective_cwd = start_cwd
    explicit_work_tree: Path | None = None
    i = 0
    n = len(argv)

    while i < n:
        tok = argv[i]
        if tok == "--":
            i += 1
            break
        if not tok.startswith("-") or tok == "-":
            break
        if tok.startswith("--exec-path="):
            _refuse("--exec-path override is forbidden")
        if tok == "--exec-path":
            if i == n - 1 and not global_opts:
                return ("__PASSTHROUGH__", [], argv[:], inline_configs, effective_cwd, fwd_opts)
            _refuse("--exec-path override or trailing arguments forbidden")
        if tok in INFORMATIONAL_GLOBAL_FLAGS or tok.startswith("--list-cmds="):
            return ("__PASSTHROUGH__", [], argv[:], inline_configs, effective_cwd, fwd_opts)
        if tok in BOOLEAN_GLOBAL_FLAGS:
            global_opts.append(tok)
            i += 1
            continue
        if tok == "-C" or (tok.startswith("-C") and len(tok) > 2):
            if tok == "-C":
                if i + 1 >= n:
                    _refuse("-C requires a directory argument")
                val = argv[i + 1]
                pair = ["-C", val]
                i += 2
            else:
                val = tok[2:]
                pair = [tok]
                i += 1
            global_opts.extend(pair)
            fwd_opts.extend(pair)
            if val:
                effective_cwd = (effective_cwd / val) if not os.path.isabs(val) else Path(val)
            continue
        if tok == "-c" or (tok.startswith("-c") and len(tok) > 2):
            if tok == "-c":
                if i + 1 >= n:
                    _refuse("-c requires a key=value argument")
                val = argv[i + 1]
                pair = ["-c", val]
                i += 2
            else:
                val = tok[2:]
                pair = [tok]
                i += 1
            global_opts.extend(pair)
            fwd_opts.extend(pair)
            inline_configs.append(_parse_config_kv(val))
            continue

        matched_long = False
        for flag in VALUE_GLOBAL_LONG_FLAGS:
            if tok == flag:
                if i + 1 >= n:
                    _refuse(f"{flag} requires a value")
                val = argv[i + 1]
                pair = [flag, val]
                i += 2
                matched_long = True
            elif tok.startswith(flag + "="):
                val = tok[len(flag) + 1 :]
                pair = [tok]
                i += 1
                matched_long = True
            else:
                continue

            global_opts.extend(pair)
            if flag in ("--git-dir", "--work-tree", "--config-env"):
                fwd_opts.extend(pair)
            if flag == "--work-tree":
                explicit_work_tree = (effective_cwd / val) if not os.path.isabs(val) else Path(val)
            elif flag == "--config-env":
                if "=" not in val:
                    _refuse(f"invalid --config-env specification: {val!r}")
                ckey, env_name = val.split("=", 1)
                if not ckey or not env_name or env_name not in os.environ:
                    _refuse(f"--config-env references unset or invalid variable: {val!r}")
                inline_configs.append((ckey, os.environ[env_name], True))
            break

        if matched_long:
            continue
        _refuse(f"unrecognized global git option before subcommand: {tok}")

    target_cwd = explicit_work_tree if explicit_work_tree is not None else effective_cwd
    if i >= n:
        return ("__PASSTHROUGH__", [], argv[:], inline_configs, target_cwd, fwd_opts)
    return (argv[i], argv[i + 1 :], global_opts, inline_configs, target_cwd, fwd_opts)


def _git_exec_path(real_git: str, stripped_path: str) -> str | None:
    env = os.environ.copy()
    env["PATH"] = stripped_path
    env.pop("GIT_EXEC_PATH", None)
    try:
        proc = subprocess.run(
            [real_git, "--exec-path"],
            capture_output=True,
            text=True,
            env=env,
            check=False,
            # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=54x (local /usr/bin/git --exec-path measured 0.0926s)
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.strip()
    return None


def _check_git_exec_path_env(real_git: str, stripped_path: str) -> None:
    raw_ep = os.environ.get("GIT_EXEC_PATH")
    if raw_ep is None:
        return
    if not raw_ep.strip():
        _refuse("empty GIT_EXEC_PATH override is forbidden")
    builtin_ep = _git_exec_path(real_git, stripped_path)
    if not builtin_ep:
        _refuse("cannot verify GIT_EXEC_PATH against underlying git --exec-path")
    try:
        if os.path.realpath(raw_ep.strip()) != os.path.realpath(builtin_ep):
            _refuse(f"GIT_EXEC_PATH override ({raw_ep!r}) is forbidden")
    except OSError:
        _refuse(f"unresolvable GIT_EXEC_PATH override ({raw_ep!r}) is forbidden")


def _has_external_git_helper(subcmd: str, real_git: str, stripped_path: str) -> bool:
    if "/" in subcmd or subcmd in ("worktree", ""):
        return False
    helper_name = f"git-{subcmd}"
    exec_dir = _git_exec_path(real_git, stripped_path)
    if exec_dir:
        core_helper = Path(exec_dir) / helper_name
        if core_helper.is_file() and os.access(core_helper, os.X_OK):
            return True
    return shutil.which(helper_name, path=stripped_path) is not None


def resolve_alias_and_dispatch(
    argv: list[str],
    real_git: str,
    stripped_path: str,
    start_cwd: Path,
) -> tuple[str, list[str], list[str], list[tuple[str, str, bool]], Path, list[str]]:
    """Parse global options, honor external git-<name> precedence, and expand non-! aliases."""
    subcmd, sub_args, global_opts, inline_configs, effective_cwd, fwd_opts = _parse_global_options(
        argv, start_cwd
    )
    if subcmd is None or subcmd == "__PASSTHROUGH__":
        return ("__PASSTHROUGH__", sub_args, global_opts, inline_configs, effective_cwd, fwd_opts)

    seen_aliases: set[str] = set()
    while True:
        if subcmd in KNOWN_GIT_BUILTINS:
            return (subcmd, sub_args, global_opts, inline_configs, effective_cwd, fwd_opts)
        if _has_external_git_helper(subcmd, real_git, stripped_path):
            return ("__EXTERNAL_HELPER__", [subcmd, *sub_args], global_opts, inline_configs, effective_cwd, fwd_opts)
        if subcmd in seen_aliases:
            _refuse(f"git alias cycle detected: alias.{subcmd}")
        seen_aliases.add(subcmd)

        env = os.environ.copy()
        env["PATH"] = stripped_path
        try:
            proc = subprocess.run(
                [real_git, *fwd_opts, "config", "--get", f"alias.{subcmd}"],
                capture_output=True,
                text=True,
                cwd=str(start_cwd) if start_cwd.is_dir() else None,
                env=env,
                check=False,
                # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=192x (local git config --get measured 0.0260s)
                timeout=5,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            _refuse(f"failed querying git alias.{subcmd}: {exc}")

        if proc.returncode != 0:
            _refuse(f"unknown git subcommand or unresolvable alias: {subcmd}")

        raw_alias = proc.stdout.rstrip("\r\n")
        if raw_alias.startswith("!"):
            _refuse(f"shell '!' git alias is forbidden: alias.{subcmd}")

        expanded = split_cmdline(raw_alias)
        if expanded[0].startswith("-"):
            _refuse(f"git alias.{subcmd} expansion cannot begin with option {expanded[0]!r}")

        subcmd = expanded[0]
        sub_args = [*expanded[1:], *sub_args]


def _resolve_target_componentwise(target: str, base_cwd: Path) -> Path:
    if not target:
        return Path(os.path.realpath(str(base_cwd)))
    if target.startswith("/"):
        cur = Path("/")
    else:
        cur = Path(os.path.realpath(str(base_cwd)))
    raw_parts = target.split("/")

    for idx, comp in enumerate(raw_parts):
        if not comp or comp == ".":
            continue
        if comp == "..":
            cur = cur.parent
            continue
        nxt = cur / comp
        if os.path.lexists(nxt):
            cur = Path(os.path.realpath(str(nxt)))
        else:
            cur = nxt
            for tail in raw_parts[idx + 1 :]:
                if not tail or tail == ".":
                    continue
                if tail == "..":
                    cur = cur.parent
                else:
                    cur = cur / tail
            break
    return cur


_SHARED_TEMP_ROOTS = frozenset({"/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"})


def _has_git_ancestor(resolved_target: Path) -> Path | None:
    for anc in [resolved_target, *resolved_target.parents]:
        anc_str = str(anc)
        if anc_str == anc.anchor or anc_str in _SHARED_TEMP_ROOTS:
            continue
        dot_git = anc / ".git"
        if os.path.lexists(dot_git):
            return anc
    return None


def check_worktree_target(sub_args: list[str], effective_cwd: Path) -> None:
    """Refuse git worktree add <target> and git worktree move <src> <dst> inside any .git ancestor."""
    if not sub_args or sub_args[0] in ("-h", "--help"):
        return
    action = sub_args[0]
    wargs = sub_args[1:]

    if action == "add":
        positionals: list[str] = []
        i = 0
        after_dd = False
        while i < len(wargs):
            tok = wargs[i]
            if not after_dd:
                if tok in ("-h", "--help"):
                    return
                if tok == "--":
                    after_dd = True
                    i += 1
                    continue
                if tok in ("-b", "-B"):
                    if i + 1 >= len(wargs):
                        _refuse(f"git worktree add {tok} requires a branch name")
                    i += 2
                    continue
                if tok.startswith(("-b", "-B")) and len(tok) > 2:
                    i += 1
                    continue
                if tok.startswith("--rea") and "=" not in tok and "--reason".startswith(tok):
                    if i + 1 >= len(wargs):
                        _refuse(f"git worktree add {tok} requires a reason argument")
                    i += 2
                    continue
                if tok.startswith("--rea") and "=" in tok and "--reason".startswith(tok.split("=", 1)[0]):
                    i += 1
                    continue
                if tok in WORKTREE_ADD_BOOL_FLAGS:
                    i += 1
                    continue
                if tok.startswith("-") and not tok.startswith("--") and len(tok) > 1:
                    j = 1
                    consumed_next = False
                    valid_cluster = True
                    while j < len(tok):
                        ch = tok[j]
                        if ch in ("f", "d", "q"):
                            j += 1
                            continue
                        if ch in ("b", "B"):
                            if j + 1 >= len(tok):
                                if i + 1 >= len(wargs):
                                    _refuse(f"git worktree add {tok} requires a branch name")
                                consumed_next = True
                            break
                        valid_cluster = False
                        break
                    if valid_cluster:
                        i += 2 if consumed_next else 1
                        continue
                if tok.startswith("-"):
                    _refuse(f"unrecognized git worktree add option: {tok}")
            positionals.append(tok)
            i += 1

        if not positionals:
            _refuse("git worktree add missing target path")
        resolved = _resolve_target_componentwise(positionals[0], effective_cwd)
        anc = _has_git_ancestor(resolved)
        if anc is not None:
            _refuse(
                f"nested worktree target {positionals[0]!r} ({resolved}) resides under git checkout {anc}; "
                "allocate an external slot via bin/fm-slot-lease.sh"
            )
        return

    if action == "move":
        positionals = []
        after_dd = False
        for tok in wargs:
            if not after_dd:
                if tok in ("-h", "--help"):
                    return
                if tok == "--":
                    after_dd = True
                    continue
                if tok in ("-f", "--force"):
                    continue
                if tok.startswith("-"):
                    _refuse(f"unrecognized git worktree move option: {tok}")
            positionals.append(tok)
        if len(positionals) < 2:
            _refuse("git worktree move requires <worktree> and <new-path>")
        resolved_dst = _resolve_target_componentwise(positionals[1], effective_cwd)
        anc = _has_git_ancestor(resolved_dst)
        if anc is not None:
            _refuse(
                f"nested worktree destination {positionals[1]!r} ({resolved_dst}) resides under git checkout {anc}"
            )


def _parse_git_config_parameters(raw: str) -> list[tuple[str, str, bool]]:
    """Parse GIT_CONFIG_PARAMETERS single-quoted items per Git's sq_dequote_step grammar."""
    entries: list[tuple[str, str, bool]] = []
    i = 0
    n = len(raw)
    while i < n:
        while i < n and raw[i] in GIT_SANE_SPACE:
            i += 1
        if i >= n:
            break
        parts: list[str] = []
        while i < n and raw[i] not in GIT_SANE_SPACE:
            if raw[i] == "'":
                i += 1
                while i < n and raw[i] != "'":
                    parts.append(raw[i])
                    i += 1
                if i >= n:
                    _refuse("unterminated single quote in GIT_CONFIG_PARAMETERS")
                i += 1
            elif raw[i] == "\\":
                if i + 1 >= n:
                    _refuse("trailing escape in GIT_CONFIG_PARAMETERS")
                parts.append(raw[i + 1])
                i += 2
            else:
                parts.append(raw[i])
                i += 1
        entries.append(_parse_config_kv("".join(parts)))
    return entries


def _collect_env_configs() -> list[tuple[str, str, bool]]:
    configs: list[tuple[str, str, bool]] = []
    raw_params = os.environ.get("GIT_CONFIG_PARAMETERS", "")
    if raw_params:
        configs.extend(_parse_git_config_parameters(raw_params))
    raw_count = os.environ.get("GIT_CONFIG_COUNT")
    if raw_count is not None and raw_count != "":
        try:
            count = int(raw_count)
            if count < 0:
                raise ValueError
        except ValueError:
            _refuse(f"invalid GIT_CONFIG_COUNT={raw_count!r}")
        for idx in range(count):
            key = os.environ.get(f"GIT_CONFIG_KEY_{idx}")
            if not key:
                _refuse(f"missing GIT_CONFIG_KEY_{idx} for GIT_CONFIG_COUNT={count}")
            has_val = f"GIT_CONFIG_VALUE_{idx}" in os.environ
            val = os.environ.get(f"GIT_CONFIG_VALUE_{idx}", "")
            configs.append((key, val, has_val))
    return configs


def _is_valid_firstmate_hooks_carrier(val: str, effective_cwd: Path) -> bool:
    if not val:
        return False
    raw = Path(val)
    cand = raw if raw.is_absolute() else (effective_cwd / raw)
    if cand.is_symlink():
        return False
    try:
        resolved = cand.resolve(strict=True)
    except OSError:
        return False
    if not resolved.is_dir() or not resolved.name.endswith(".git-hooks"):
        return False
    state_dir = resolved.parent
    if state_dir.name != "state":
        return False
    task_id = resolved.name[: -len(".git-hooks")]
    if not task_id:
        return False
    meta_file = state_dir / f"{task_id}.meta"
    scan_helper = resolved / "fm-scan-commit"
    if meta_file.is_symlink() or not meta_file.is_file():
        return False
    if not scan_helper.is_file() or not os.access(scan_helper, os.X_OK):
        return False
    return True


def _is_protected_hook_key(key: str) -> bool:
    kl = key.strip().lower()
    return kl == "core.hookspath" or (kl.startswith("hook.") and kl.endswith(".enabled"))


def _check_config_subcommand_writes(sub_args: list[str]) -> None:
    read_flags = {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "-l", "--list", "-h", "--help"}
    value_flags = {"-f", "--file", "--blob", "--type", "--default", "--comment"}
    write_flags = {"--add", "--replace-all", "--unset", "--unset-all", "--remove-section", "--rename-section"}

    has_write_flag = False
    section_op = False
    positionals: list[str] = []
    i = 0
    after_dd = False
    while i < len(sub_args):
        tok = sub_args[i]
        if not after_dd:
            if tok == "--":
                after_dd = True
                i += 1
                continue
            if tok in read_flags:
                return
            if tok in ("-e", "--edit"):
                _refuse("git config --edit is forbidden under fm-git-worktree-guard")
            if tok in write_flags:
                has_write_flag = True
                if tok in ("--remove-section", "--rename-section"):
                    section_op = True
                i += 1
                continue
            if tok in value_flags:
                i += 2
                continue
            if any(tok.startswith(vf + "=") for vf in value_flags if vf.startswith("--")):
                i += 1
                continue
            if tok.startswith("-f") and len(tok) > 2:
                i += 1
                continue
            if tok.startswith("-"):
                i += 1
                continue
        positionals.append(tok)
        i += 1

    if not positionals:
        return

    first = positionals[0]
    if not has_write_flag and first in ("get", "list"):
        return
    if not has_write_flag and first == "edit":
        _refuse("git config edit is forbidden under fm-git-worktree-guard")
    if not has_write_flag and first in ("set", "unset"):
        if len(positionals) >= 2 and _is_protected_hook_key(positionals[1]):
            _refuse(f"git config {first} on protected hook setting {positionals[1]!r} is forbidden")
        return
    if not has_write_flag and first in ("remove-section", "rename-section"):
        sec = positionals[1].strip().lower() if len(positionals) >= 2 else ""
        if sec in ("core", "hook") or sec.startswith("hook."):
            _refuse(f"git config {first} on protected section {positionals[1]!r} is forbidden")
        return

    if section_op:
        sec = first.strip().lower()
        if sec in ("core", "hook") or sec.startswith("hook."):
            _refuse(f"git config section mutation on {first!r} is forbidden")
        return

    if not has_write_flag and len(positionals) == 1:
        return
    if _is_protected_hook_key(first):
        _refuse(f"git config write to protected hook setting {first!r} is forbidden")


def _check_short_no_verify(subcmd: str, sub_args: list[str]) -> None:
    if subcmd not in ("commit", "am"):
        return
    val_flags = {"m", "F", "C", "c", "t"} if subcmd == "commit" else {"C", "p"}
    attached_only = {"S", "u"} if subcmd == "commit" else {"S"}
    long_val_flags = (
        {
            "--author",
            "--date",
            "--cleanup",
            "--file",
            "--message",
            "--template",
            "--reuse-message",
            "--reedit-message",
            "--fixup",
            "--squash",
            "--pathspec-from-file",
            "--trailer",
        }
        if subcmd == "commit"
        else {"--whitespace", "--directory", "--exclude", "--include", "--quoted-cr", "--empty"}
    )

    i = 0
    while i < len(sub_args):
        tok = sub_args[i]
        if tok == "--":
            break
        if tok in long_val_flags:
            i += 2
            continue
        if tok.startswith("-") and not tok.startswith("--") and len(tok) > 1:
            j = 1
            while j < len(tok):
                ch = tok[j]
                if ch == "n":
                    _refuse(f"git {subcmd} short -n (--no-verify) is forbidden")
                if ch in val_flags:
                    if j + 1 >= len(tok):
                        i += 1
                    break
                if ch in attached_only:
                    break
                j += 1
        i += 1


def check_hook_bypass(
    subcmd: str,
    sub_args: list[str],
    inline_configs: list[tuple[str, str, bool]],
    effective_cwd: Path,
) -> None:
    """Block --no-verify, short -n on commit/am, and core.hooksPath / hook.*.enabled bypasses."""
    if subcmd not in HOOK_GUARDED_SUBCOMMANDS:
        return

    if subcmd == "config":
        _check_config_subcommand_writes(sub_args)

    ff_mode: str | None = None
    for tok in sub_args:
        if tok == "--":
            break
        if tok.startswith("--no-v") and "--no-verify".startswith(tok):
            _refuse(f"git {subcmd} {tok} hook bypass is forbidden")
        if subcmd == "merge":
            if tok == "--ff-only":
                ff_mode = "ff-only"
            elif tok in ("--ff", "--no-ff"):
                ff_mode = tok

    _check_short_no_verify(subcmd, sub_args)

    if subcmd == "merge" and ff_mode == "ff-only":
        return

    for key, val, has_eq in [*inline_configs, *_collect_env_configs()]:
        kl = key.strip().lower()
        if kl == "core.hookspath":
            if has_eq and _is_valid_firstmate_hooks_carrier(val, effective_cwd):
                continue
            _refuse(f"core.hooksPath override ({key}={val!r}) is forbidden on git {subcmd}")
        if kl.startswith("hook.") and kl.endswith(".enabled"):
            if has_eq and val.strip().lower() in ("", "false", "no", "off", "0"):
                _refuse(f"disabling git hook ({key}={val!r}) is forbidden on git {subcmd}")


def _discover_required_sentinels(real_git: str, fwd_opts: list[str], start_cwd: Path, stripped_path: str) -> list[str]:
    sentinels: list[str] = []
    env_sent = os.environ.get("FM_TREEHOUSE_SENTINEL", "").strip()
    if env_sent:
        sentinels.append(env_sent)

    env = os.environ.copy()
    env["PATH"] = stripped_path
    try:
        proc = subprocess.run(
            [real_git, *fwd_opts, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
            cwd=str(start_cwd) if start_cwd.is_dir() else None,
            env=env,
            check=False,
            # measured: value=5 date=2026-12-12 host=Mac-Studio.local margin=306x (local git rev-parse --git-common-dir measured 0.0163s)
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        proc = None

    if proc is not None and proc.returncode == 0 and proc.stdout.strip():
        common = Path(proc.stdout.strip())
        marker_file = common / "treehouse-sentinel"
        if marker_file.is_file():
            try:
                for line in marker_file.read_text(encoding="utf-8", errors="replace").splitlines():
                    s = line.strip()
                    if s and not s.startswith("#"):
                        sentinels.append(s)
            except OSError:
                pass
        wt_admin = common / "worktrees"
        if wt_admin.is_dir():
            for gitdir_file in wt_admin.glob("*/gitdir"):
                try:
                    gp = gitdir_file.read_text(encoding="utf-8", errors="replace").strip()
                except OSError:
                    continue
                if "/.treehouse/" in gp:
                    pool_root = gp.split("/.treehouse/", 1)[0]
                    if pool_root:
                        sentinels.append(f"{pool_root}/.treehouse")

    deduped: list[str] = []
    for s in sentinels:
        if s not in deduped:
            deduped.append(s)
    return deduped


def check_worktree_prune_sentinel(
    real_git: str,
    fwd_opts: list[str],
    start_cwd: Path,
    stripped_path: str,
    subcmd: str,
    sub_args: list[str],
) -> list[str]:
    """Block worktree prune and disable gc worktree expiry when any required Treehouse sentinel is absent."""
    is_prune = subcmd == "worktree" and bool(sub_args) and sub_args[0] == "prune"
    is_gc = subcmd in ("gc", "maintenance")
    if not is_prune and not is_gc:
        return []

    sentinels = _discover_required_sentinels(real_git, fwd_opts, start_cwd, stripped_path)
    missing = [s for s in sentinels if not os.path.exists(s)]
    if not missing:
        return []

    if is_prune:
        _refuse(f"git worktree prune blocked while Treehouse mount sentinel is absent: {missing[0]}")
    raw_cnt = os.environ.get("GIT_CONFIG_COUNT", "").strip()
    if raw_cnt.isdigit():
        cnt = int(raw_cnt)
        os.environ[f"GIT_CONFIG_KEY_{cnt}"] = "gc.worktreePruneExpire"
        os.environ[f"GIT_CONFIG_VALUE_{cnt}"] = "never"
        os.environ["GIT_CONFIG_COUNT"] = str(cnt + 1)
    return ["-c", "gc.worktreePruneExpire=never"]


def main(cli_argv: list[str] | None = None) -> int:
    raw = sys.argv[1:] if cli_argv is None else cli_argv
    invoked_as = "git"
    git_argv = raw
    if len(raw) >= 3 and raw[0] == "--invoked-as" and raw[2] == "--":
        invoked_as = raw[1]
        git_argv = raw[3:]

    real_git, stripped_path = resolve_real_git(invoked_as, os.environ.get("PATH", ""))
    _check_git_exec_path_env(real_git, stripped_path)
    start_cwd = Path.cwd()

    subcmd, sub_args, global_opts, inline_configs, effective_cwd, fwd_opts = resolve_alias_and_dispatch(
        git_argv, real_git, stripped_path, start_cwd
    )

    if subcmd in ("__PASSTHROUGH__", "__EXTERNAL_HELPER__"):
        os.execv(real_git, [real_git, *git_argv])

    if subcmd == "worktree":
        check_worktree_target(sub_args, effective_cwd)

    check_hook_bypass(subcmd, sub_args, inline_configs, effective_cwd)
    injected_opts = check_worktree_prune_sentinel(
        real_git, fwd_opts, start_cwd, stripped_path, subcmd, sub_args
    )

    exec_argv = [real_git, *global_opts, *injected_opts, subcmd, *sub_args]
    os.execv(real_git, exec_argv)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
