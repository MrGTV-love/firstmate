#!/usr/bin/python3 -IB
"""Caller authorization and gate-removal diff inspection for bin/fm-pr-merge.sh --repair-lane."""
from __future__ import annotations

import fcntl
import fnmatch
import os
import re
import stat
import subprocess
import sys


def deny(msg: str) -> int:
    print(msg)
    return 1


def main(argv: list[str]) -> int:
    ppid_raw, state_dir, task_id, taskless, meta_path, repo_root, base_sha, head_sha = argv[1:9]

    def detect_auto_review_caller() -> bool:
        cur = int(ppid_raw) if ppid_raw.isdigit() else 0
        seen = set()
        for _ in range(4):
            if cur <= 1 or cur in seen:
                break
            seen.add(cur)
            try:
                proc = subprocess.run(
                    ["ps", "-o", "ppid=,args=", "-p", str(cur)],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    check=False,
                )
            except OSError:
                break
            if proc.returncode != 0:
                break
            line = proc.stdout.strip()
            if not line:
                break
            parts = line.split(None, 1)
            cmd_line = parts[1] if len(parts) > 1 else parts[0]
            if "fm-pr-auto-review.py" in cmd_line:
                return True
            cur = int(parts[0]) if parts[0].isdigit() else 0

        if state_dir and task_id:
            lock_path = os.path.join(state_dir, ".pr-auto-review", f"{task_id}.lock")
            if os.path.lexists(lock_path):
                nofollow = getattr(os, "O_NOFOLLOW", 0)
                fd = -1
                try:
                    fd = os.open(lock_path, os.O_RDONLY | nofollow)
                    if stat.S_ISREG(os.fstat(fd).st_mode):
                        try:
                            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            fcntl.flock(fd, fcntl.LOCK_UN)
                        except BlockingIOError:
                            return True
                except OSError:
                    return True
                finally:
                    if fd >= 0:
                        os.close(fd)
        return False

    def meta_authorizes_repair_lane() -> bool:
        if taskless == "true" or not meta_path or not os.path.lexists(meta_path):
            return False
        nofollow = getattr(os, "O_NOFOLLOW", 0)
        fd = -1
        try:
            fd = os.open(meta_path, os.O_RDONLY | nofollow)
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            chunks = []
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                chunks.append(chunk)
            text = b"".join(chunks).decode("utf-8", errors="strict")
        except (OSError, UnicodeDecodeError):
            return False
        finally:
            if fd >= 0:
                os.close(fd)
        mode = ""
        repair_flag = ""
        for line in text.replace("\r\n", "\n").splitlines():
            if line.startswith("mode="):
                mode = line.split("=", 1)[1].strip()
            elif line.startswith("repair_lane="):
                repair_flag = line.split("=", 1)[1].strip()
        return mode == "repair-lane" or repair_flag.lower() in ("1", "true", "yes")

    if detect_auto_review_caller() and not meta_authorizes_repair_lane():
        return deny("automated bin/fm-pr-auto-review.py invocation requires explicit task metadata mode=repair-lane")

    def clean_git_env() -> dict[str, str]:
        strip_exact = {
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
            "GIT_OBJECT_DIRECTORY",
            "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            "GIT_CONFIG",
            "GIT_CONFIG_PARAMETERS",
            "GIT_CONFIG_COUNT",
            "GIT_GRAFT_FILE",
        }
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in strip_exact
            and not k.startswith("GIT_CONFIG_KEY_")
            and not k.startswith("GIT_CONFIG_VALUE_")
        }
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["GIT_GRAFT_FILE"] = os.devnull
        env["GIT_TERMINAL_PROMPT"] = "0"
        return env

    def run_git(*args: str, decode: bool = True) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["git", "-C", repo_root, "-c", "diff.renames=false", "-c", "core.quotepath=false", *args],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=decode,
            check=False,
            env=clean_git_env(),
        )

    gate_owner_bin_patterns = (
        "bin/fm-*guard*",
        "bin/fm-*lint*",
        "bin/fm-*prepush*",
        "bin/fm-*defaults*",
        "bin/fm-*test-run*",
        "bin/fm-*pr-merge*",
        "bin/fm-*pr-auto-review*",
        "bin/fm-*landing-loop*",
        "bin/fm-*duration*",
        "bin/fm-*cpu-pass*",
        "bin/fm-*tested-tree*",
        "bin/fm-*dod*",
        "bin/fm-*premise-redesign*",
    )
    gate_owner_exact = {".no-mistakes.yaml", "AGENTS.md", "bin/fm-review-record.py"}
    gate_owner_prefixes = ("docs/guards/", "docs/defaults/", ".github/workflows/")

    explicit_delete_bin_patterns = (
        "bin/fm-*guard*",
        "bin/fm-*lint*",
        "bin/fm-*defaults*",
        "bin/fm-*correct*",
        "bin/fm-*sweep*",
        "bin/fm-*prepush*",
        "bin/fm-*pr-check*",
    )
    explicit_delete_exact = {
        "bin/fm-enforcement-plane.py",
        "bin/fm-pr-merge.sh",
        "bin/fm-pr-auto-review.py",
        "bin/fm-review-record.py",
        ".github/workflows/ci.yml",
        ".github/workflows/pr-gate.yml",
    }

    def is_gate_owner(rel: str) -> bool:
        if rel in gate_owner_exact or rel.startswith(gate_owner_prefixes):
            return True
        if rel.startswith("bin/") and "/" not in rel[4:]:
            return any(fnmatch.fnmatchcase(rel, pat) for pat in gate_owner_bin_patterns)
        return False

    def is_explicit_gate_delete_target(rel: str) -> bool:
        if rel in explicit_delete_exact:
            return True
        if rel.startswith("bin/") and "/" not in rel[4:]:
            return any(fnmatch.fnmatchcase(rel, pat) for pat in explicit_delete_bin_patterns)
        return False

    def is_doc_only_gate_owner(rel: str) -> bool:
        if rel == "AGENTS.md":
            return True
        return rel.startswith(("docs/guards/", "docs/defaults/")) and rel.lower().endswith(".md")

    name_proc = run_git("diff", "--name-only", "--no-renames", "-z", base_sha, head_sha, decode=False)
    if name_proc.returncode != 0:
        return deny("git diff failed while inspecting PR changes for repair-lane")
    changed_files = [chunk.decode("utf-8", errors="strict") for chunk in (name_proc.stdout or b"").split(b"\x00") if chunk]
    if not changed_files:
        return deny("PR diff is empty; repair-lane requires an actual gate removal diff")

    owner_hits = [f for f in changed_files if is_gate_owner(f)]
    if not owner_hits:
        return deny("PR touches no gate/guard/lint/workflow/defaults owner; use the normal review-gated bin/fm-pr-merge.sh path")

    non_owners = [f for f in changed_files if not is_gate_owner(f)]
    if non_owners:
        return deny(f"PR touches non-gate file(s) {', '.join(non_owners[:5])}; mixed diffs require the normal review-gated bin/fm-pr-merge.sh path")

    non_doc_owners = [f for f in changed_files if not is_doc_only_gate_owner(f)]
    if not non_doc_owners:
        return deny("PR edits only documentation under gate-owner scope and removes no executable gate")

    patch_proc = run_git("diff", "-U0", "--no-renames", "--no-color", base_sha, head_sha)
    if patch_proc.returncode != 0:
        return deny("git diff patch inspection failed for repair-lane")

    files_diff: dict[str, dict[str, object]] = {}
    cur_rel: str | None = None
    cur_hunk: tuple[list[str], list[str]] | None = None

    def flush_hunk() -> None:
        nonlocal cur_hunk
        if cur_rel is not None and cur_hunk is not None:
            files_diff[cur_rel]["hunks"].append(cur_hunk)  # type: ignore[index]
        cur_hunk = None

    for raw_line in patch_proc.stdout.splitlines():
        if raw_line.startswith("diff --git "):
            flush_hunk()
            m_hdr = re.match(r"^diff --git a/(.+?) b/(.+)$", raw_line)
            cur_rel = m_hdr.group(2) if m_hdr else None
            if cur_rel is not None:
                files_diff.setdefault(cur_rel, {"deleted": False, "new": False, "hunks": []})
        elif cur_rel is not None and raw_line.startswith("deleted file mode "):
            files_diff[cur_rel]["deleted"] = True
        elif cur_rel is not None and raw_line.startswith("new file mode "):
            files_diff[cur_rel]["new"] = True
        elif cur_rel is not None and raw_line.startswith("--- "):
            if raw_line != "--- /dev/null" and raw_line.startswith("--- a/"):
                old_rel = raw_line[6:]
                if files_diff[cur_rel]["deleted"]:
                    cur_rel = old_rel
        elif cur_rel is not None and raw_line.startswith("+++ "):
            if raw_line != "+++ /dev/null" and raw_line.startswith("+++ b/"):
                new_rel = raw_line[6:]
                if new_rel not in files_diff:
                    files_diff[new_rel] = files_diff.pop(cur_rel)
                cur_rel = new_rel
        elif cur_rel is not None and raw_line.startswith("@@ "):
            flush_hunk()
            cur_hunk = ([], [])
        elif cur_rel is not None and cur_hunk is not None:
            if raw_line.startswith("-") and not raw_line.startswith("---"):
                cur_hunk[0].append(raw_line[1:])
            elif raw_line.startswith("+") and not raw_line.startswith("+++"):
                cur_hunk[1].append(raw_line[1:])

    flush_hunk()

    literal_sentinel_re = re.compile(r"^(?:return\s+0|exit\s+0|true|pass|:|if:\s*false)\s*(?:#.*)?$")
    nonzero_exit_re = re.compile(
        r"\b(?:exit|return)\s+(?:[1-9]\d*|__FM_VAR__|\$)|sys\.exit\(\s*(?!0\s*\))[^)]+\)"
    )
    gate_keyword_re = re.compile(r"\b(?:raise|assert|die|fail|deny|block|enforce|require_[A-Za-z0-9_]+|refu" + r"s(?:e|ed|es))\b")
    gate_call_re = re.compile(
        r"(?<![A-Za-z0-9_])(?:bin/fm-[A-Za-z0-9_-]*(?:guard|lint|gate|verify)[A-Za-z0-9_.-]*|"
        r"[a-z0-9_]*(?:guard|lint|gate|verify|audit)[a-z0-9_]*(?:\s*\(|\s+[^=]|\s*$)|"
        r"check_[a-z0-9_]+(?:\s*\(|\s+[^=]|\s*$))"
    )
    explicit_gate_script_re = re.compile(
        r"(?:(?:bin|\$SCRIPT_DIR|scripts/ci|tools)/"
        r"(?:fm-(?:fast-guards|pr-guards|guard-[A-Za-z0-9_-]+|test-size-guard|status-cap-guard|stow-guard|"
        r"mem-guard|proc-guard|turnend-guard(?:-[A-Za-z0-9_-]+)?|jev-guard(?:-hook)?|"
        r"defaults-lint|correct-lint|sweep-config-lint|lint(?:-workflows)?|"
        r"doc-audience-check|prepush-check|pr-check|startup-growth-check|premise-redesign-check|"
        r"arm-pretool-check|procevent-posttool-check|"
        r"enforcement-plane|pr-merge|pr-auto-review|review-record|review-runner|"
        r"test-fixed-waits|git-secrets|main-checkout-hook|write-confinement)|"
        r"[A-Za-z0-9_.-]*(?:guard|guards|lint|gate|verify)[A-Za-z0-9_.-]*)\.(?:sh|py)\b|"
        r"(?:bin|\$SCRIPT_DIR)/fm-duration\.py\s+[^\n]*\bcheck-literals\b|"
        r"ci/pr-gate\.py\b|"
        r"(?:^|\s)(?:bash|sh|zsh)\s+[^\n]*(?:tests/|\./tests/)[A-Za-z0-9_./-]*\.test\.sh\b|"
        r"(?:^|\s)python(?:\d+(?:\.\d+)*)?\s+-m\s+(?:unittest|pytest)\b)"
    )
    test_runner_re = re.compile(r"(?:^|[/\s\"'])fm-test-run\.sh\b")
    test_runner_info_re = re.compile(
        r"(?:^|\s)(?:--list(?:-(?:scheduled|families|concurrent-safe-families|lanes))?|"
        r"--concurrent-safe-family-jobs-max|--aggregate-json|--help|-h|--version)(?:\s|=|$)"
    )
    test_runner_exec_re = re.compile(
        r"(?:--check-coverage|--all|--family|--changed|--lane|--proven-isolated)\b|"
        r"(?:tests/|\./tests/)?[A-Za-z0-9_./-]+\.test\.sh\b"
    )
    nonterm_log_re = re.compile(
        r"^(?:(?:then|else|elif|do|!)\s+)*"
        r"(?:"
        r"(?:echo|printf|log(?:_(?:info|warn(?:ing)?|debug|err(?:or)?|msg|note|trace))?|warn(?:ing)?|info|debug|trace|err|error|note|msg)(?:\s|\(|$)|"
        r"(?:print|logger\.[A-Za-z0-9_]+|logging\.[A-Za-z0-9_]+|sys\.(?:stderr|stdout)\.write|console\.[A-Za-z0-9_]+)\s*\("
        r")"
    )
    workflow_gate_cmd_re = re.compile(
        r"bin/fm-(?:fast-guards|pr-guards|guard-lint|guard-refcheck|guard-readiness|"
        r"defaults-lint|correct-lint|sweep-config-lint|lint-workflows|lint|"
        r"doc-audience-check|test-run|test-fixed-waits|enforcement-plane|"
        r"pr-merge|pr-auto-review|pr-check|review-record|test-size-guard)\b|"
        r"ci/pr-gate\.py\b|skills/define-done-and-grading/scripts/check_contract\.py\b|"
        r"\b(?:actionlint|shellcheck)\b|\bexit\s+(?:[1-9]\d*|__FM_VAR__|\$)"
    )
    workflow_gate_needs_re = re.compile(r"^\s*(?:needs|if)\s*:.*\b(?:plan-policy|full-matrix|ci-gate|lint|fast-guards)\b")
    registry_removal_re = re.compile(
        r'"(?:id|rules|sites|guards|defaults|max_|value)"\s*:|'
        r'\b(?:protected_paths|max_rounds|rerun_transient|ci_timeout|max_changed_lines|timeout|block|deny|refu' + r'se)\b'
    )

    def is_non_comment_line(rel: str, line: str) -> bool:
        s = line.strip()
        if not s:
            return False
        if rel.endswith(".json"):
            return True
        return not s.startswith("#")

    def strip_unquoted_comment(line: str) -> str:
        in_sq = False
        in_dq = False
        i = 0
        n = len(line)
        while i < n:
            ch = line[i]
            if ch == "\\" and in_dq and i + 1 < n:
                i += 2
                continue
            if ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "#" and not in_sq and not in_dq and (i == 0 or line[i - 1].isspace()):
                return line[:i]
            i += 1
        return line

    def split_outside_quotes(line: str) -> list[str]:
        segs: list[str] = []
        buf: list[str] = []
        in_sq = False
        in_dq = False
        i = 0
        n = len(line)
        while i < n:
            ch = line[i]
            if ch == "\\" and in_dq and i + 1 < n:
                buf.append(line[i : i + 2])
                i += 2
                continue
            if ch == "'" and not in_dq:
                in_sq = not in_sq
                buf.append(ch)
                i += 1
                continue
            if ch == '"' and not in_sq:
                in_dq = not in_dq
                buf.append(ch)
                i += 1
                continue
            if not in_sq and not in_dq:
                if line[i : i + 2] in ("&&", "||"):
                    segs.append("".join(buf))
                    buf = []
                    i += 2
                    continue
                if ch == ";":
                    segs.append("".join(buf))
                    buf = []
                    i += 1
                    continue
            buf.append(ch)
            i += 1
        segs.append("".join(buf))
        return segs

    def mask_quoted_strings(seg: str) -> str:
        out: list[str] = []
        i = 0
        n = len(seg)
        while i < n:
            ch = seg[i]
            if ch == "'":
                j = i + 1
                while j < n and seg[j] != "'":
                    j += 1
                out.append('""')
                i = j + 1 if j < n else n
                continue
            if ch == '"':
                j = i + 1
                while j < n:
                    if seg[j] == "\\" and j + 1 < n:
                        j += 2
                        continue
                    if seg[j] == '"':
                        break
                    j += 1
                inner = seg[i + 1 : j]
                if re.fullmatch(r"\$\{?[A-Za-z0-9_@*#?-]+\}?", inner):
                    out.append("__FM_VAR__")
                else:
                    out.append('""')
                i = j + 1 if j < n else n
                continue
            out.append(ch)
            i += 1
        return "".join(out)

    def strip_echo_printf(line: str) -> str:
        def scrub_stmt(seg: str) -> str:
            s = seg.lstrip()
            prefix = ""
            if s.startswith("run:"):
                prefix = "run: "
                s = s[4:].lstrip()
            if nonterm_log_re.match(s):
                return prefix + mask_quoted_strings(s)
            return seg

        return ";".join(scrub_stmt(part) for part in split_outside_quotes(line))

    def hunk_removed_removes_gate(rel: str, removed: list[str]) -> bool:
        code_lines = [l for l in removed if is_non_comment_line(rel, l)]
        if not code_lines:
            return False
        low = rel.lower()
        if low in ("docs/guards/registry.json", "docs/defaults/registry.json", ".no-mistakes.yaml"):
            return any(registry_removal_re.search(l) for l in code_lines)
        if low.startswith(".github/workflows/") and low.endswith((".yml", ".yaml")):
            for line in code_lines:
                cleaned = strip_echo_printf(line)
                if workflow_gate_cmd_re.search(cleaned) or workflow_gate_needs_re.search(cleaned):
                    return True
            return False
        if is_doc_only_gate_owner(rel) or low.endswith(".md"):
            return False
        for line in code_lines:
            no_comment = strip_unquoted_comment(line)
            for seg in split_outside_quotes(no_comment):
                stripped = seg.strip()
                if not stripped or nonterm_log_re.match(stripped):
                    continue
                masked = mask_quoted_strings(stripped)
                if nonzero_exit_re.search(masked) or gate_keyword_re.search(masked):
                    return True
                if not re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", stripped):
                    if test_runner_re.search(stripped):
                        if not test_runner_info_re.search(stripped) and test_runner_exec_re.search(stripped):
                            return True
                    elif (
                        not re.search(r"(?:^|\s)(?:--help|-h|--version)(?:\s|=|$)", stripped)
                        and (gate_call_re.search(masked) or explicit_gate_script_re.search(stripped))
                    ):
                        return True
        return False

    def is_isolated_c10_stub_removal(rel: str) -> bool:
        if not (rel.startswith("bin/") or rel.endswith((".sh", ".bash", ".py"))):
            return False
        base_blob = run_git("show", f"{base_sha}:{rel}")
        head_blob = run_git("show", f"{head_sha}:{rel}")
        if base_blob.returncode != 0 or head_blob.returncode != 0:
            return False
        base_exec = [l.strip() for l in base_blob.stdout.splitlines() if is_non_comment_line(rel, l)]
        head_exec = [l.strip() for l in head_blob.stdout.splitlines() if is_non_comment_line(rel, l)]
        return base_exec == ["exit 0"] and head_exec == []

    for f in changed_files:
        if f == "docs/guards/retired.json":
            continue
        info = files_diff.get(f)
        if info is None:
            return deny(f"failed to parse unified diff hunks for {f}")
        for removed, added in info["hunks"]:  # type: ignore[misc]
            added_exec = [l for l in added if is_non_comment_line(f, l)]
            if not added_exec:
                continue
            for aline in added_exec:
                if not literal_sentinel_re.fullmatch(aline.strip()):
                    return deny(f"PR adds non-sentinel executable line in {f}; repair-lane permits only gate removal")
            if not hunk_removed_removes_gate(f, removed):
                return deny(f"PR adds sentinel line in {f} without removing a gate in the same hunk")

    found_gate_removal = False
    for f in non_doc_owners:
        info = files_diff.get(f)
        if info is None:
            continue
        if info["deleted"] and is_explicit_gate_delete_target(f):
            found_gate_removal = True
            break
        if any(hunk_removed_removes_gate(f, rem) for rem, _ in info["hunks"]):  # type: ignore[misc]
            found_gate_removal = True
            break
        if is_isolated_c10_stub_removal(f):
            found_gate_removal = True
            break

    if not found_gate_removal:
        return deny("PR removes no check, gate, guard, lint, workflow job, or policy ceiling")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
