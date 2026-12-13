"""TreehouseAdapter and terminal-pane / process quiescence probes for WorkspaceCustody."""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import time

from fm_core.safe_io import SafeIOError
from fm_core.task_meta import read_task_meta

_SHELL_NAMES = frozenset({"zsh", "bash", "sh", "dash", "ash", "ksh", "mksh", "tcsh", "csh", "fish"})
_EXACT_AGENT_NAMES = frozenset({
    "muse",
    "pi",
    "pi-signed",
    "pi-launcher",
    "Pi",
    "omp",
    "dsh",
    "dsh-tui",
    "agy",
    "antigravity",
    "devin",
})
_SUBSTR_AGENT_TOKENS = ("claude", "codex", "opencode", "grok", "kimi", "rovo")
_SPOTLIGHT_INDEXERS = frozenset({"mdworker", "mdworker_shared", "mds", "mds_stores", "mdsync"})


def _duration_limit(bin_dir: Path, key: str, fallback_secs: int) -> int:
    dur_home = os.environ.get("FM_DURATION_HOME") or os.environ.get("FM_HOME") or ""
    if dur_home and not (Path(dur_home) / "data" / "command-durations.jsonl").is_file():
        return fallback_secs
    if not dur_home and not (bin_dir.parent / "data" / "command-durations.jsonl").is_file():
        return fallback_secs
    dur = bin_dir / "fm-duration.py"
    if dur.is_file():
        res = subprocess.run(
            ["python3", str(dur), "limit", key, "--fallback", str(fallback_secs), "--percentile", "99", "--margin", "3"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip().isdigit():
            return max(1, int(res.stdout.strip()))
    return fallback_secs


def classify_process_name(path_or_name: str, argv0: str = "") -> str:
    """Classify a single executable/process name as 'agent', 'shell', or 'other'."""
    base = path_or_name.rsplit("/", 1)[-1].lstrip("-")
    if base in _EXACT_AGENT_NAMES or base.startswith("muse-bin-"):
        return "agent"
    if any(tok in base for tok in _SUBSTR_AGENT_TOKENS):
        return "agent"
    if base in _SHELL_NAMES:
        return "shell"
    for candidate in (path_or_name, argv0):
        if not candidate:
            continue
        parts = [p for p in candidate.replace("\\", "/").split("/") if p]
        if any(p in ("cursor-agent", ".cursor-agent") or "cursor-agent" in p for p in parts):
            return "agent"
        if any(p in ("claude", "codex", "opencode", "omp", "pi", "dsh", "agy", "devin") for p in parts[:-1]):
            return "agent"
    return "other"


def classify_process(comm: str, argv0: str, args: str) -> str:
    """Classify an OS process from comm, argv0, and flattened command line into agent|shell|other."""
    by_comm = classify_process_name(comm, argv0)
    if by_comm == "agent":
        return "agent"
    by_argv0 = classify_process_name(argv0, argv0) if argv0 else by_comm
    if by_argv0 == "agent":
        return "agent"
    if args:
        tokens = args.split()
        if any("dsh" in t and ("dsh-tui" in t or "/dsh" in t or t == "dsh") for t in tokens[:4]):
            return "agent"
        if any("@google/gemini-cli" in t or t.endswith("/gemini") or t.endswith("/gemini.js") for t in tokens[:4]):
            return "agent"
    if by_comm == "shell" and by_argv0 == "shell":
        return "shell"
    return "other"


def read_pane_process_tree(pane_pid: int) -> list[tuple[int, int]] | None:
    """Return [(pid, ppid), ...] rooted at pane_pid from one full ps table read, or None on ps failure."""
    proc = subprocess.run(
        ["ps", "-axo", "pid=,ppid="],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    parent: dict[int, int] = {}
    kids: dict[int, list[int]] = {}
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        pid_i, ppid_i = int(parts[0]), int(parts[1])
        parent[pid_i] = ppid_i
        kids.setdefault(ppid_i, []).append(pid_i)
    if pane_pid not in parent:
        return []
    queue = [pane_pid]
    idx = 0
    out: list[tuple[int, int]] = []
    while idx < len(queue):
        cur = queue[idx]
        idx += 1
        out.append((cur, parent[cur]))
        queue.extend(kids.get(cur, ()))
    return out


def pane_pid_for_meta(meta_path: str | Path, bin_dir: Path) -> int | None:
    """Resolve the outer shell PID of a task's tmux or Herdr terminal pane, or None when unreadable."""
    try:
        meta = read_task_meta(meta_path)
    except SafeIOError:
        return None
    target = meta.target
    if not target or ":" not in target:
        return None
    sess, rest = target.split(":", 1)
    backend = meta.backend
    raw_pid = ""
    if backend == "tmux":
        bound = _duration_limit(bin_dir, "merge-prune.pane-pid", 15)
        try:
            lw = subprocess.run(
                ["tmux", "list-windows", "-t", f"={sess}", "-F", "#{window_id}|#{window_name}"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=bound,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if lw.returncode != 0:
            return None
        matches: list[str] = []
        for row in lw.stdout.splitlines():
            if "|" not in row:
                continue
            wid, wname = row.split("|", 1)
            if wname == rest or wid == rest:
                matches.append(wid)
        if len(matches) != 1:
            return None
        try:
            dm = subprocess.run(
                ["tmux", "display-message", "-p", "-t", matches[0], "#{pane_pid}"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=bound,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if dm.returncode == 0:
            raw_pid = dm.stdout.strip()
    elif backend == "herdr":
        bound = _duration_limit(bin_dir, "merge-prune.pane-process-info", 30)
        backend_sh = bin_dir / "fm-backend.sh"
        if not backend_sh.is_file():
            return None
        try:
            hp = subprocess.run(
                [
                    "bash",
                    "-c",
                    '. "$1" && fm_backend_source herdr && fm_backend_herdr_cli "$2" pane process-info --pane "$3"',
                    "_",
                    str(backend_sh),
                    sess,
                    rest,
                ],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=bound,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if hp.returncode == 0 and hp.stdout.strip():
            for line in hp.stdout.splitlines():
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    doc = json.loads(line)
                except ValueError:
                    continue
                pinfo = ((doc.get("result") or {}).get("process_info") or {}) if isinstance(doc, dict) else {}
                if isinstance(pinfo, dict) and pinfo.get("pane_id") == rest:
                    sp = pinfo.get("shell_pid")
                    if sp is not None:
                        raw_pid = str(sp).strip()
                        break
    if not raw_pid.isdigit():
        return None
    val = int(raw_pid)
    return val if val > 1 else None


def _ps_comm_and_args(pid: int) -> tuple[str, str] | None:
    c_proc = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if c_proc.returncode != 0:
        return None
    a_proc = subprocess.run(["ps", "-o", "args=", "-p", str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if a_proc.returncode != 0:
        return None
    return c_proc.stdout.strip(), a_proc.stdout.strip()


def pane_agent_gone(meta_path: str | Path, bin_dir: Path, *, pane_pid_override: int | None = None) -> bool:
    """True only when the task's terminal pane is readable and every process in its tree is a shell."""
    pane_pid = pane_pid_override if pane_pid_override is not None else pane_pid_for_meta(meta_path, bin_dir)
    if pane_pid is None or pane_pid <= 1:
        return False
    tree = read_pane_process_tree(pane_pid)
    if not tree:
        return False
    for pid, _ppid in tree:
        info = _ps_comm_and_args(pid)
        if info is None:
            return False
        comm, args = info
        argv0 = args.split()[0] if args.split() else ""
        if classify_process(comm, argv0, args) != "shell":
            return False
    return True


def _pid_cwd(pid: int) -> str:
    res = subprocess.run(
        ["lsof", "-a", "-d", "cwd", "-p", str(pid), "-Fn"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    for line in res.stdout.splitlines():
        if line.startswith("n"):
            return line[1:]
    return ""


def _cwd_inside(cwd: str, copy_real: str) -> bool:
    return bool(cwd) and (cwd == copy_real or cwd.startswith(copy_real + "/"))


def prove_pane_idle(
    copy_path: str | Path,
    pane_pid: int | None,
    *,
    meta_path: str | Path | None = None,
    bin_dir: Path | None = None,
    require_agent_gone: bool = False,
) -> tuple[str, str]:
    """Verify no non-agent, non-shell job in pane_pid's process tree has its cwd inside copy_path."""
    if not pane_pid:
        return "ok", ""
    if require_agent_gone:
        if meta_path is None or bin_dir is None:
            return "keep", "cannot prove no live agent remains in the task's terminal pane"
        if not pane_agent_gone(meta_path, bin_dir, pane_pid_override=pane_pid):
            return "keep", "a live agent or non-shell process still runs in the task's terminal pane"
    copy_real = os.path.realpath(str(copy_path))
    tree = read_pane_process_tree(pane_pid)
    if tree is None:
        return "transient", "process check of the task's terminal pane failed"
    if not tree:
        return "ok", ""
    parent_map = {pid: ppid for pid, ppid in tree}
    agents: set[int] = set()
    worker_chain: set[int] = set()
    for pid, _ppid in tree:
        info = _ps_comm_and_args(pid)
        if info is None:
            continue
        comm, args = info
        argv0 = args.split()[0] if args.split() else ""
        if classify_process(comm, argv0, args) != "agent":
            continue
        agents.add(pid)
        cur: int | None = pid
        while cur is not None and cur in parent_map:
            worker_chain.add(cur)
            if cur == pane_pid:
                break
            cur = parent_map.get(cur)

    kept: list[str] = []
    for pid, _ppid in tree:
        if pid in worker_chain:
            continue
        cur = parent_map.get(pid)
        under_agent = False
        while cur is not None and cur in parent_map:
            if cur in agents:
                under_agent = True
                break
            if cur == pane_pid:
                break
            cur = parent_map.get(cur)
        if under_agent:
            continue
        c_proc = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
        if c_proc.returncode != 0:
            continue
        comm = "".join(c_proc.stdout.split())
        if classify_process_name(comm) == "shell":
            continue
        if _cwd_inside(_pid_cwd(pid), copy_real):
            kept.append(str(pid))
    if kept:
        return "keep", f"process(es) inside {copy_real} running in the task's terminal pane: {' '.join(kept)}"
    return "ok", ""


def is_idle_pane_shell(pid: int, pane_pid: int | None, copy_real: str) -> bool:
    """True when pid is a childless shell inside copy_real and a strict descendant of pane_pid."""
    if not pane_pid or pid <= 1:
        return False
    c_proc = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if c_proc.returncode != 0:
        return False
    comm = "".join(c_proc.stdout.split())
    if classify_process_name(comm) != "shell":
        return False
    if not _cwd_inside(_pid_cwd(pid), copy_real):
        return False
    table = subprocess.run(["ps", "-axo", "pid=,ppid="], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if table.returncode != 0 or not table.stdout.strip():
        return False
    parent: dict[int, int] = {}
    for line in table.stdout.splitlines():
        parts = line.split()
        if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        p_i, pp_i = int(parts[0]), int(parts[1])
        if pp_i == pid:
            return False
        parent[p_i] = pp_i
    cur = parent.get(pid, 0)
    hops = 0
    while cur > 1 and hops < 64:
        if cur == pane_pid:
            return True
        cur = parent.get(cur, 0)
        hops += 1
    return False


def _is_spotlight_indexer(pid: int) -> bool:
    res = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        return False
    base = res.stdout.strip().rsplit("/", 1)[-1]
    return base in _SPOTLIGHT_INDEXERS


def prove_copy_unused(
    copy_path: str | Path,
    bin_dir: Path,
    *,
    pane_pid: int | None = None,
) -> tuple[str, str, int | None]:
    """Verify via lsof +D that no process holds files in copy_path except Spotlight or 1 idle pane shell."""
    copy_real = os.path.realpath(str(copy_path))
    if shutil.which("lsof") is None:
        return "keep", f"cannot prove no process uses {copy_real}: lsof is not installed", None
    bound = _duration_limit(bin_dir, "merge-prune.lsof", 90)
    try:
        proc = subprocess.run(
            ["lsof", "+D", copy_real, "-t"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=bound,
            check=False,
        )
    except FileNotFoundError:
        return "keep", f"cannot prove no process uses {copy_real}: lsof is not installed", None
    except subprocess.TimeoutExpired:
        return "keep", f"process check of {copy_real} timed out", None
    err_first = (proc.stderr.splitlines()[0].replace("\r", "")[:120]) if proc.stderr.splitlines() else ""
    if proc.returncode in (124, 137):
        return "keep", f"process check of {copy_real} timed out", None
    if proc.returncode < 0:
        return "keep", f"process check of {copy_real} failed (killed by signal {-proc.returncode})", None
    if proc.returncode == 1 and err_first:
        return "transient", f"process check of {copy_real} failed (exit 1: {err_first})", None
    if proc.returncode > 1 or err_first:
        detail = f": {err_first}" if err_first else ""
        return "transient", f"process check of {copy_real} failed (exit {proc.returncode}{detail})", None

    pids = sorted({int(tok) for tok in proc.stdout.split() if tok.isdigit()})
    pane_shell: int | None = None
    kept: list[str] = []
    for pid in pids:
        if _is_spotlight_indexer(pid):
            continue
        if pane_shell is None and is_idle_pane_shell(pid, pane_pid, copy_real):
            pane_shell = pid
        else:
            kept.append(str(pid))
    if kept:
        return "keep", f"process(es) inside {copy_real}: {' '.join(kept)}", None
    if proc.returncode == 1 and proc.stdout.strip():
        if pane_shell is not None:
            return "keep", f"process check of {copy_real} failed (exit 1 with a pane shell)", None
        return "ok", "", None
    return "ok", "", pane_shell


def end_idle_pane_shell(shell_pid: int, pane_pid: int | None, copy_path: str | Path, wait_secs: int) -> bool:
    """Re-verify shell_pid is the task's idle pane shell, send SIGHUP only, and wait up to wait_secs."""
    copy_real = os.path.realpath(str(copy_path))
    try:
        os.kill(shell_pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    if not is_idle_pane_shell(shell_pid, pane_pid, copy_real):
        return False
    try:
        os.kill(shell_pid, signal.SIGHUP)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    waited = 0
    while True:
        try:
            os.kill(shell_pid, 0)
        except ProcessLookupError:
            return True
        except OSError:
            pass
        if waited >= wait_secs:
            return False
        time.sleep(1)
        waited += 1


def remove_unignored_nested(copy_path: str | Path, nested_copies: list[str] | tuple[str, ...]) -> tuple[str, str]:
    """Remove already-proved nested copies that show up as untracked directories in copy_path."""
    copy_root = Path(os.path.realpath(str(copy_path)))
    st = subprocess.run(
        ["git", "-C", str(copy_root), "status", "--porcelain", "--untracked-files=all"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode != 0:
        return "keep", f"git status failed in {copy_root}"
    status_lines = set(st.stdout.splitlines())
    prefix = str(copy_root) + "/"
    for n_raw in nested_copies:
        n_real = os.path.realpath(n_raw)
        if not n_real.startswith(prefix):
            continue
        rel = n_real[len(prefix) :]
        if f"?? {rel}/" not in status_lines:
            continue
        n_path = Path(n_real)
        if not os.path.lexists(str(n_path)):
            continue
        if (n_path / ".git").is_dir() and not (n_path / ".git").is_symlink():
            shutil.rmtree(n_path, ignore_errors=True)
        else:
            cm = subprocess.run(
                ["git", "-C", str(n_path), "rev-parse", "--path-format=absolute", "--git-common-dir"],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                check=False,
            )
            if cm.returncode == 0 and cm.stdout.strip():
                subprocess.run(
                    ["git", f"--git-dir={cm.stdout.strip()}", "worktree", "remove", str(n_path)],
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    check=False,
                )
        if os.path.lexists(str(n_path)):
            return (
                "keep",
                f"could not remove the nested copy {n_path}, which the status of {copy_root} shows as an untracked directory",
            )
    return "ok", ""
