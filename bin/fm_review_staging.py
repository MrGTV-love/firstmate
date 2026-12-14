#!/usr/bin/env python3
"""Isolated TMPDIR review staging, harness execution, and skill-receipt extraction owner."""

from __future__ import annotations

import difflib, hashlib, json, os, re, shutil, signal, subprocess, sys, tarfile, tempfile, uuid
from pathlib import Path

BIN = Path(__file__).resolve().parent
REPO = BIN.parent
SKILL = "assess-done-and-grade"
RUBRIC = REPO / "docs" / "review-rubric.md"
CONSTITUTION = REPO / "docs" / "cold-verifier-constitution.md"
TOOLS = ("Read", "Write", "Edit", "Glob", "Grep", "Skill")
SHELL_TOOLS = frozenset({"bash", "shell", "exec", "pwsh", "run_command"})
KEEP_ENV = (
    "HOME", "PATH", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "TZ",
    "XDG_CONFIG_HOME", "TEAMCLAUDE_CONFIG", "CLAUDE_CONFIG_DIR", "HTTPS_PROXY", "HTTP_PROXY",
    "NO_PROXY", "https_proxy", "http_proxy", "no_proxy", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
)
PROXY_ENV = ("HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy")
HEX_SHA = re.compile(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}")
TASK_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
PLAN_FILES = ("case-plan.json", "design.md", "contract.md", "eval-plan.json")


class Refused(Exception):
    """Refusal raised before launching an isolated harness."""


def read_jsonl(path):
    entries, complete = [], True
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    entry = None
                entries.append(entry) if isinstance(entry, dict) else (complete := False)
    except (OSError, UnicodeError):
        return None, False
    return entries, complete


def served_name(model, provider=None):
    if model == "<synthetic>":
        return ""
    if not isinstance(model, str) or not model.strip() or not (provider is None or isinstance(provider, str) and provider.strip()):
        return None
    return f"{provider}/{model}" if provider else model
def served_models(names):
    vals = list(names)
    return None if None in vals else {n for n in vals if n}
def same_path(a, b, base=None):
    target = os.path.join(base, a) if base is not None and not os.path.isabs(a) else a
    return os.path.realpath(target) == os.path.realpath(b)
def clean_env():
    return {**{k: v for k in KEEP_ENV if (v := os.environ.get(k)) and not (k in PROXY_ENV and "@" in v)}, "TERM": "dumb"}
def scratch_root():
    home = os.path.realpath(Path.home())
    for root in (tempfile.gettempdir(), "/tmp"):
        real = os.path.realpath(root)
        if os.path.isdir(real) and not (real + os.sep).startswith(home + os.sep):
            return real
    raise Refused("no temporary directory outside the home directory holds a clean scratch")
def _texts(content):
    return [content] if isinstance(content, str) else [b.get("text", "") for b in (content or []) if isinstance(b, dict)]


def plan_texts(staging):
    """The text of each staged pre-code plan file; a byte that is not UTF-8 is carried through."""
    return {name: (staging / name).read_bytes().decode("utf-8", "surrogateescape") for name in PLAN_FILES if (staging / name).is_file()}


def prior_seal(seal_path, check_bytes, load):
    """Return the seal of the last round run if it recorded check_bytes, {} when there is no seal, or None when it does not match; load reads a regular JSON file."""
    if not os.path.lexists(str(seal_path)):
        return {}
    try:
        seal = load(seal_path)
    except (OSError, ValueError):
        return None
    recorded = isinstance(seal, dict) and seal.get("pre_code_check_sha256")
    return seal if recorded == hashlib.sha256(check_bytes).hexdigest() else None


def next_round_refusal(round_num, seal, parsed, plan_sha, eval_sha, record_dir):
    """Why pre-code Round round_num (2 or later) may not run, or None. Rounds are not capped (owner rulings 2026-12-06: no cap on work
    still making progress, no owner ask for a review-round cap); Round N runs on the record and seal of Round N-1 once case-plan.json,
    design.md or eval-plan.json differs from the Plan, Design and Eval-Plan digests Round N-1 recorded. One rule for every seal: a
    contract.md change alone is not counted, because no record or older seal holds the contract's digest; the author notes it in
    design.md. seal is prior_seal's answer ({} when the state folder holds none); parsed is parse_pre_code_headers(..., return_meta=True)."""
    why, _, _, prior = parsed
    if seal is None:
        return (f"--round {round_num} needs the pre-code-check.md its Round {round_num - 1} seal recorded; "
                "restore that file, or run Round 1 again if a round was cut off while writing it")
    if not prior.get("digests"):
        return "pre-code-check.md does not read as rounds: " + "; ".join(why)
    if prior["round"] != round_num - 1:
        return f"pre-code-check.md ends at Round {prior['round']}, so the next round is --round {prior['round'] + 1}"
    design = record_dir / "design.md"
    if prior["digests"] == (plan_sha, hashlib.sha256(design.read_bytes()).hexdigest() if design.is_file() else "", eval_sha or ""):
        return (f"no reviewer was started: case-plan.json, design.md and eval-plan.json are unchanged since Round {round_num - 1}. "
                "Answer its findings in case-plan.json or design.md (or say in design.md why a finding does not hold, or what a contract.md "
                f"change answers), then run --round {round_num} again")
    return None


def stage_closure_round(staging, check_bytes, prior_inputs, prev=1):
    """Stage the earlier reviews and return the prompt lines of the round after Round prev, which narrow the review only when the plan lines
    changed since Round prev are staged too (Round prev's FAIL seal keeps its inputs)."""
    (staging / "prior-findings.md").write_bytes(check_bytes)
    prior = f"prior-findings.md holds every earlier round's review. Mark each Round {prev} blocking finding MET or NOT MET."
    if not isinstance(prior_inputs, dict):
        return [f"{prior} The plan lines changed since Round {prev} are unavailable, so review the whole plan."]
    diff, now = [], plan_texts(staging)
    for name in PLAN_FILES:
        before, after = (texts.get(name, "").splitlines(True) for texts in (prior_inputs, now))
        for line in difflib.unified_diff(before, after, f"round{prev}/{name}", f"round{prev + 1}/{name}"):
            diff.append(line if line.endswith("\n") else line + "\n\\ No newline at end of file\n")
    (staging / "plan-changes.diff").write_bytes(("".join(diff) or "no lines changed\n").encode("utf-8", "surrogateescape"))
    return [
        f"This is the closure round. {prior} plan-changes.diff holds every plan line changed since Round {prev}.",
        "Use Verdict: FAIL only when one is NOT MET or a changed line adds a blocking gap. Put anything else under Notes with Verdict: PASS WITH NOTES.",
        "The numbered questions above are about the changed lines only in this round.",
    ]


class Claude:
    load, skill_root, loads_file = f"load the {SKILL} skill with your Skill tool", ".claude/skills", False

    def __init__(self, home, run_dir):
        self.home, self.session = home, str(uuid.uuid4())

    def command(self, scratch, model, effort, prompt_text):
        sel = '. "$1/fm-config-inherit-lib.sh" && . "$1/fm-claude-launcher-lib.sh" && fm_claude_launcher_select "$2"'
        chosen = subprocess.run(["bash", "-c", sel, "fm-review-runner", str(BIN), str(self.home.config)],
                                capture_output=True, text=True, check=False, env=clean_env())
        launcher = chosen.stdout.strip()
        if chosen.returncode != 0 or not launcher:
            raise Refused(f"no Claude launcher: {chosen.stderr.strip()[-300:]}")
        tools = ",".join(TOOLS)
        return ([launcher, "-p", prompt_text, "--model", model, *(["--effort", effort] if effort else []),
                 "--session-id", self.session, "--setting-sources", "project,local", "--tools", tools,
                 "--allowed-tools", tools, "--output-format", "text"], clean_env())

    def record(self, output=""):
        root = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "projects"
        found = sorted(root.glob(f"*/{self.session}.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        calls = {
            b.get("id") for e in entries if e.get("type") == "assistant" and not e.get("isSidechain")
            for b in ((e.get("message") or {}).get("content") or [])
            if isinstance((e.get("message") or {}).get("content"), list) and isinstance(b, dict)
            and b.get("type") == "tool_use" and b.get("name") == "Skill"
            and str((b.get("input") or {}).get("skill", "")).split(":")[-1] == SKILL
        }
        return [t.splitlines()[0].split(": ", 1)[1].strip()
                for e in entries if e.get("type") == "user" and e.get("sourceToolUseID") in calls
                for t in _texts((e.get("message") or {}).get("content"))
                if isinstance(t, str) and t.startswith("Base directory for this skill: ")]

    @staticmethod
    def served(entries):
        return served_models(served_name((e.get("message") or {}).get("model"))
                             for e in entries if e.get("type") == "assistant" and not e.get("isSidechain"))

    @staticmethod
    def shell_calls(entries):
        blocked = {b.get("tool_use_id") for e in entries if e.get("type") == "user"
                   for b in ((e.get("message") or {}).get("content") or [])
                   if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("is_error") and b.get("tool_use_id")
                   and str(b.get("content") or "").strip().startswith("<tool_use_error>")
                   and ("No such tool available:" in str(b.get("content") or "") or "disabled for this session" in str(b.get("content") or ""))}
        return [str(b.get("name")) for e in entries if e.get("type") == "assistant"
                for b in ((e.get("message") or {}).get("content") or [])
                if isinstance(b, dict) and b.get("type") == "tool_use"
                and str(b.get("name", "")).lower() in SHELL_TOOLS and b.get("id") not in blocked]


class Omp:
    load, skill_root, loads_file = f"read skill://{SKILL}", ".claude/skills", True

    def __init__(self, home, run_dir):
        self.sessions = run_dir / "sessions"
        self.sessions.mkdir(mode=0o700)
        self.overlay = run_dir / "omp-fixed-family.yml"

    def command(self, scratch, model, effort, prompt_text):
        chains = {"default": [], model: [], **({f"{model}:{effort}": []} if effort else {})}
        self.overlay.write_text(json.dumps({"retry": {"modelFallback": "/" in model, "fallbackChains": chains}}) + "\n", encoding="utf-8")
        return (["omp", "-p", "--cwd", str(scratch), "--session-dir", str(self.sessions), "--model", model,
                 *(["--thinking", effort] if effort else []), "--config", str(REPO / ".omp" / "fm-no-helpers-overlay.yml"),
                 "--config", str(self.overlay), "--no-extensions", "--no-rules", "--no-context-files", "--no-title",
                 "--auto-approve", "--skills", SKILL, "--tools", "read,write,edit,grep,glob", prompt_text],
                {**clean_env(), "OMP_SKIP_SETUP": "1"})

    def record(self, output=""):
        found = sorted(self.sessions.glob("*.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        calls = {
            b.get("id") for m in (e.get("message") or {} for e in entries)
            if m.get("role") == "assistant" and isinstance(m.get("content"), list)
            for b in m["content"] if isinstance(b, dict) and b.get("type") == "toolCall"
            and b.get("name") == "read" and str((b.get("arguments") or {}).get("path", "")).rstrip("/") == f"skill://{SKILL}"
        }
        return [p for m in (e.get("message") or {} for e in entries)
                if m.get("role") == "toolResult" and m.get("toolCallId") in calls and not m.get("isError")
                if (p := str((m.get("details") or {}).get("resolvedPath", "")))]

    @staticmethod
    def served(entries):
        return served_models(served_name(m.get("model"), m.get("provider"))
                             for e in entries if (m := e.get("message") or {}).get("role") == "assistant")

    @staticmethod
    def shell_calls(entries):
        return [str(b.get("name")) for e in entries if (m := e.get("message") or {}).get("role") == "assistant"
                for b in (m.get("content") if isinstance(m.get("content"), list) else ())
                if isinstance(b, dict) and b.get("type") == "toolCall" and str(b.get("name", "")).lower() in SHELL_TOOLS]


class Agy:
    load, skill_root, loads_file = f"read .agents/skills/{SKILL}/SKILL.md with your read_file tool", ".agents/skills", True

    def __init__(self, home, run_dir):
        self.home = home

    def command(self, scratch, model, effort, prompt_text):
        has_suffix = bool(re.search(r"-(?:low|medium|high|xhigh|max)$", model))
        effort_args = ["--effort", effort] if (not has_suffix and effort in ("low", "medium", "high")) else []
        env = {**clean_env(), **({"AGY_APP_DATA_DIR": os.environ["AGY_APP_DATA_DIR"]} if os.environ.get("AGY_APP_DATA_DIR") else {})}
        return (["agy", "-p", prompt_text, "--model", model, *effort_args,
                 "--output-format", "json", "--dangerously-skip-permissions", "--disable-slash-commands"], env)

    def record(self, output=""):
        conv_id = None
        for line in reversed(output.splitlines()):
            if line.strip().startswith("{"):
                try:
                    cid = json.loads(line).get("conversation_id")
                    if isinstance(cid, str) and re.fullmatch(r"[A-Za-z0-9._-]+", cid):
                        conv_id = cid
                        break
                except (ValueError, AttributeError):
                    pass
        if not conv_id:
            return None
        root = Path(os.environ.get("AGY_APP_DATA_DIR") or (Path.home() / ".gemini" / "antigravity-cli")) / "brain"
        cand = root / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
        return cand if cand.is_file() else None

    @staticmethod
    def loads(entries):
        by_step = {e.get("step_index"): e for e in entries if type(e.get("step_index")) is int}
        paths = []
        for e in entries:
            if e.get("type") != "PLANNER_RESPONSE" or e.get("source") != "MODEL":
                continue
            tcs, base = e.get("tool_calls"), e.get("step_index")
            if not isinstance(tcs, list) or type(base) is not int:
                continue
            for idx, tc in enumerate(tcs):
                if not isinstance(tc, dict) or tc.get("name") != "read_file":
                    continue
                path = (tc.get("args") or {}).get("Path")
                if not isinstance(path, str) or not path.strip():
                    continue
                if path.startswith('"') and path.endswith('"'):
                    try:
                        path = json.loads(path) if isinstance(json.loads(path), str) else path
                    except ValueError:
                        pass
                res = by_step.get(base + 1 + idx)
                if Path(path).name == "SKILL.md" and Path(path).parent.name == SKILL and isinstance(res, dict) and res.get("type") == "GENERIC" and not res.get("error"):
                    paths.append(path)
        return paths

    @staticmethod
    def served(entries):
        return served_models(served_name(e.get("model"))
                             for e in entries if e.get("type") == "PLANNER_RESPONSE" and e.get("source") == "MODEL")

    @staticmethod
    def shell_calls(entries):
        return [str(tc.get("name")) for e in entries if e.get("type") == "PLANNER_RESPONSE" and e.get("source") == "MODEL"
                for tc in (e.get("tool_calls") if isinstance(e.get("tool_calls"), list) else ())
                if isinstance(tc, dict) and str(tc.get("name", "")).lower() in SHELL_TOOLS]


class Dsh:
    load, skill_root, loads_file = f"read .claude/skills/{SKILL}/SKILL.md", ".claude/skills", True

    def __init__(self, home, run_dir):
        self.sessions = run_dir / "sessions"
        self.sessions.mkdir(mode=0o700)
        self.patch = run_dir / "dsh-review-patch.yml"

    def command(self, scratch, model, effort, prompt_text):
        bare = model.split("/", 1)[1] if model.lower().startswith("deepseek/") else model
        patch_doc = [
            {"id": "agent-default-model", "config": {"provider": "deepseek-official", "model": bare}},
            {"id": "session-persistence-jsonl", "config": {"compression": "none", "root": str(self.sessions)}},
            *({"id": tid, "disabled": True} for tid in (
                "tool-subagent", "tool-subagent-control", "tool-subagent-list-agents",
                "tool-bash", "tool-pwsh", "tool-jobs")),
        ]
        self.patch.write_text(json.dumps(patch_doc) + "\n", encoding="utf-8")
        env = {**clean_env(), "DSH_PERMISSION_MODE": "danger-full-access", "DSH_TUI_NO_LAUNCHPAD": "1"}
        for key in ("DEEPSEEK_API_KEY", "DSH_HOME"):
            if os.environ.get(key):
                env[key] = os.environ[key]
        return (["dsh", "--profile", "headless", "--patch", str(self.patch), prompt_text], env)

    def record(self, output=""):
        found = sorted(self.sessions.glob("**/session.v*.jsonl"))
        return found[0] if len(found) == 1 else None

    @staticmethod
    def loads(entries):
        calls, paths = {}, []
        for e in entries:
            if e.get("type") != "tool/call":
                continue
            d = e.get("data") or {}
            cid, name, raw = d.get("callId"), d.get("name"), d.get("arguments")
            try:
                args = json.loads(raw) if isinstance(raw, str) else (raw if isinstance(raw, dict) else {})
            except ValueError:
                args = {}
            if not cid or not isinstance(args, dict):
                continue
            if name == "read" and Path(fp := str(args.get("file_path") or args.get("path") or "")).name == "SKILL.md" and Path(fp).parent.name == SKILL:
                calls[cid] = fp
            elif name == "skill" and str(args.get("skill") or args.get("name") or "").split(":")[-1] == SKILL:
                calls[cid] = ""
        for e in entries:
            if e.get("type") != "tool/result":
                continue
            d, msg = e.get("data") or {}, (e.get("data") or {}).get("message") or {}
            cid = d.get("toolCallId") or msg.get("toolCallId") or (msg.get("source") or {}).get("callId")
            if cid not in calls or d.get("isError") or msg.get("isError"):
                continue
            resolved = calls[cid]
            for text in _texts(msg.get("content")):
                if (m := re.search(r"<path>([^<\n]+)</path>", text)):
                    resolved = m.group(1).strip()
                    break
            if resolved:
                paths.append(resolved)
        return paths

    @staticmethod
    def served(entries):
        return served_models(
            served_name(s.get("model"), "deepseek" if s.get("provider") == "deepseek-official" else s.get("provider"))
            for e in entries if e.get("type") == "assistant/message"
            if (s := ((e.get("data") or {}).get("message") or {}).get("source") or {})
        )

    @staticmethod
    def shell_calls(entries):
        return [n for e in entries if e.get("type") == "tool/call"
                if (n := str((e.get("data") or {}).get("name", ""))).lower() in SHELL_TOOLS]


HARNESSES = {"claude": Claude, "omp": Omp, "agy": Agy, "dsh": Dsh}


def dod_items_lines(criteria_manifest):
    return [f"{c.get('tier', 'mandatory')} {(str(c.get('stage') or 'now').strip().lower() or 'now')} {c['id']}\n"
            for c in (criteria_manifest or []) if isinstance(c, dict) and c.get("id")]


def report_format(head, items):
    listed = [f"- {p[2]} ({p[0]}{', after-merge' if p[1] == 'after-merge' else ''})"
              for p in (line.split(" ", 2) for line in items) if len(p) == 3]
    return "\n".join([
        "# Report format", "", "Write your report to review.md in this directory.",
        "A program reads it, so keep each of these lines exactly as shown.", "",
        f"- Line 1, exactly: `VERDICT: <PASS|FAIL|INCOMPLETE> head={head}`",
        "- For every Definition Of Done item listed below, one line: `DoD <id>: <grade> - <evidence>`.",
        "  The grade is Passed, Failed, Unverified or Blocked, as the assess-done-and-grade skill defines them,",
        "  or Planned for an item the contract marks after-merge (`Stage: after-merge`) whose evidence does not exist yet.",
        "  Grade each id exactly once. A PASS needs every other mandatory item Passed; when one can only be shown",
        "  later and the contract does not mark it after-merge, or when the source or execution evidence needed to",
        "  verify a mandatory item due now is absent from this directory, grade it Unverified, return INCOMPLETE, and",
        "  name the missing item or evidence.",
        "- One line for each of these facts, answered yes or no:",
        "  `loosens a deny or allow list: <yes|no>`", "  `widens what a guard permits: <yes|no>`", "  `touches customer data, billing or spend: <yes|no>`",
        "- One line, exactly: `Protected class: <yes|no> - <why>`; yes when the change is destructive, irreversible, or security-sensitive.",
        "- Your findings, evidence and reasoning go between those lines.",
        "- Last line, exactly: `VERDICT: <the word from line 1>`", "", "Items to grade:",
        *(listed or ["- every Definition Of Done item id in contract.md"]), "",
    ])


def prompt(harness, url, head, digest, closure, has_source=False, has_records=False, has_report=False, has_evidence=False):
    subject = f"the deliverable {url} at target {head}" if str(url).startswith("standalone:") else f"the pull request {url} at head {head}"
    return "\n".join(line for line in (
        f"You are the independent reviewer of {subject}; you did not build it.",
        f"Before anything else, {harness.load} and follow it for the whole review.",
        "Everything you judge is in this directory:",
        "- contract.md is the task's durable record: its brief with the owner's intent, its Definition Of Done, and every ruling sent to the task.",
        f"  The task's dispatch under that brief is its adoption, and the sha256 of contract.md is {digest}; grade against it as the adopted contract.",
        "- pr.diff is the change at that head, and ci-evidence.md lists its check runs.",
        "- closure-diff.patch is the fix since the prior failed head; contract.md opens with the closure-check rules." if closure else "",
        f"- source/ is a clean read-only snapshot of the repository tree at exact head {head}; use it for unchanged source context." if has_source else "",
        "- evidence/ holds every staged task verification artifact from data/<task>/ (logs, screenshots, reports, receipts)." if has_evidence else "",
        "- records.md is the task's execution and verification evidence record." if has_records else "",
        "- report.md is the task's report artifact." if has_report else "",
        "- review-rubric.md says how to weigh findings.",
        "- cold-verifier-constitution.md lists the empirically mined rejection rules (CV-01..CV-12); cite any triggered rule id in your findings.",
        "Never grade a mandatory item Passed when the evidence needed to verify it is absent from this directory: grade that item Unverified, return VERDICT: INCOMPLETE, and name the missing evidence so the lane holds it.",
        "Review only: change nothing but review.md, run no shell commands or test suites (grade strictly from pr.diff, source/, ci-evidence.md, and staged evidence), and do not ask another model or agent to read for you.",
        "Write your report to review.md in exactly the format report-format.md gives.",
    ) if line)


def task_from_review_dir(review_dir):
    parent = review_dir.parent.name
    return parent[:-2] if parent.endswith(".d") and TASK_ID.fullmatch(parent[:-2]) else None


def resolve_source_repo(repo_root, head, worktree=""):
    if not HEX_SHA.fullmatch(head):
        return None
    seen = set()
    for candidate in (repo_root, worktree):
        if candidate and os.path.isdir(candidate):
            real = os.path.realpath(candidate)
            if real not in seen:
                seen.add(real)
                if subprocess.run(["git", "-C", real, "cat-file", "-e", f"{head}^{{tree}}"],
                                  capture_output=True, check=False, env=clean_env()).returncode == 0:
                    return Path(real)
    return None


def stage_source(git_dir, head, scratch, staged):
    source_dir = scratch / "source"
    source_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    proc = subprocess.Popen(["git", "-C", str(git_dir), "archive", "--format=tar", head],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=clean_env())
    try:
        with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
            archive.extractall(source_dir, **({"filter": "data"} if hasattr(tarfile, "data_filter") else {}))
    except (tarfile.TarError, OSError) as exc:
        proc.kill(); proc.wait(); remove(source_dir)
        raise Refused(f"cannot extract source snapshot for {head}: {exc}")
    err = proc.stderr.read().decode("utf-8", errors="replace").strip()
    if proc.wait() != 0:
        remove(source_dir)
        raise Refused(f"git archive failed for {head}: {err[:300]}")
    for root, dirs, files in os.walk(source_dir, topdown=False, followlinks=False):
        for name in files:
            path = os.path.join(root, name)
            rel = os.path.relpath(path, scratch)
            if os.path.islink(path):
                staged[rel] = f"link:{os.readlink(path)}"
            else:
                os.chmod(path, 0o444)
                staged[rel] = hashlib.sha256(Path(path).read_bytes()).hexdigest()
        for name in dirs:
            path = os.path.join(root, name)
            if os.path.islink(path):
                staged[os.path.relpath(path, scratch)] = f"link:{os.readlink(path)}"
            else:
                os.chmod(path, 0o555)
    source_dir.chmod(0o555)


def read_evidence(review_dir, home, task, name):
    for path in ([home.data / task / name] if home is not None and task else []) + [review_dir / name]:
        try:
            if path.is_file() and (data := path.read_bytes()).strip():
                return data
        except OSError:
            continue
    return None


def collect_task_evidence(review_dir, home, task):
    collected, roots = {}, ([home.data / task] if home is not None and task else []) + [review_dir / "evidence"]
    skip = {"brief.md", "contract.md", "pr.diff", "ci-evidence.md", "closure-diff.patch", "dod-items.txt", "review.md", "session-record.jsonl"}
    for base in roots:
        if not base.is_dir():
            continue
        base_real = os.path.realpath(base)
        for root, dirs, filenames in os.walk(base, followlinks=False):
            dirs[:] = sorted(d for d in dirs if not os.path.islink(os.path.join(root, d)))
            for name in sorted(filenames):
                full = Path(root) / name
                if os.path.islink(full):
                    continue
                real = os.path.realpath(full)
                if not (real == base_real or real.startswith(base_real + os.sep)):
                    continue
                rel = full.relative_to(base).as_posix()
                if (home is not None and task and base == home.data / task and rel in skip) or rel in collected:
                    continue
                try:
                    if full.is_file() and (data := full.read_bytes()):
                        collected[rel] = data
                except OSError:
                    continue
    return collected


def skill_files_for(skill_root):
    return {
        f"{skill_root}/{SKILL}/SKILL.md": REPO / "skills" / SKILL / "SKILL.md",
        f"{skill_root}/define-done-and-grading/OPERATIONAL-BOUNDARIES.md":
            REPO / "skills" / "define-done-and-grading" / "OPERATIONAL-BOUNDARIES.md",
    }


def stage(review_dir, diff, head, scratch, repo_root="", home=None, worktree="", skill_root=".claude/skills"):
    for name in ("contract.md", diff, "ci-evidence.md"):
        if not (review_dir / name).is_file():
            raise Refused(f"the review pack has no {name}")
    sfiles = skill_files_for(skill_root)
    for source in [*sfiles.values(), RUBRIC, CONSTITUTION]:
        if not source.is_file():
            raise Refused(f"the tracked {source.relative_to(REPO)} is missing; no review runs without it")
    source_repo = resolve_source_repo(repo_root, head, worktree)
    if source_repo is None:
        raise Refused(f"cannot resolve exact-head source tree for {head} in {repo_root or worktree or '(no repo)'}")
    closure = (review_dir / "closure-diff.patch").is_file()
    sources = {
        **sfiles, "review-rubric.md": RUBRIC, "cold-verifier-constitution.md": CONSTITUTION,
        "contract.md": review_dir / "contract.md", "pr.diff": review_dir / diff, "ci-evidence.md": review_dir / "ci-evidence.md",
        **({"closure-diff.patch": review_dir / "closure-diff.patch"} if closure else {}),
    }
    files = {target: source.read_bytes() for target, source in sources.items()}
    task, extras = task_from_review_dir(review_dir), set()
    for name in ("records.md", "report.md"):
        if (data := read_evidence(review_dir, home, task, name)) is not None:
            files[name] = data; extras.add(name)
    for rel, data in collect_task_evidence(review_dir, home, task).items():
        files[f"evidence/{rel}"] = data; extras.add("evidence")
    try:
        items = (review_dir / "dod-items.txt").read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        items = []
    files["report-format.md"] = report_format(head, items).encode("utf-8")
    staged = {}
    for target, data in files.items():
        path = scratch / target
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data); path.chmod(0o444)
        staged[target] = hashlib.sha256(data).hexdigest()
    for target in list(staged):
        for d in (scratch / target).relative_to(scratch).parents:
            if str(d) != ".":
                (scratch / d).chmod(0o555)
    stage_source(source_repo, head, scratch, staged)
    extras.add("source")
    return closure, staged, extras


def changed(scratch, staged):
    found = []
    for target, digest in staged.items():
        path = scratch / target
        try:
            if digest.startswith("link:"):
                now = f"link:{os.readlink(path)}" if os.path.islink(path) else None
            else:
                now = None if os.path.islink(path) else hashlib.sha256(path.read_bytes()).hexdigest()
        except OSError:
            now = None
        if now != digest:
            found.append(target)
    return found


def remove(run_dir):
    for root, dirs, _ in os.walk(run_dir):
        for name in dirs:
            p = os.path.join(root, name)
            if not os.path.islink(p):
                os.chmod(p, 0o700)
    shutil.rmtree(run_dir, ignore_errors=True)


def launch(argv, env, cwd):
    timeout_s = int(os.environ.get("FM_REVIEW_RUNNER_TIMEOUT", "") or 0)
    try:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
    except OSError as exc:
        raise Refused(f"cannot start {argv[0]}: {exc}")
    try:
        out, _ = proc.communicate(timeout=timeout_s if timeout_s > 0 else None)
        return proc.returncode, out or ""
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        out, _ = proc.communicate()
        return 124, (out or "") + f"\nfm-review-runner: the read ran past {timeout_s}s and was killed\n"


def stage_and_run_isolated_review(review_dir, url, head, diff_name, repo_root, model, harness_name, effort, home, worktree="", criteria_manifest=None):
    review_dir = Path(review_dir)
    for stale_name in ("review.md", "session-record.jsonl"):
        if os.path.lexists(stale_path := review_dir / stale_name):
            stale_path.unlink()
    if criteria_manifest is not None:
        (review_dir / "dod-items.txt").write_text("".join(dod_items_lines(criteria_manifest)), encoding="utf-8")
    if harness_name not in HARNESSES:
        raise Refused(f"harness {harness_name or '(none)'} for {model} has no skill-receipt reader here; supported: {', '.join(sorted(HARNESSES))}")
    run_dir = Path(tempfile.mkdtemp(prefix="fm-review-", dir=scratch_root()))
    try:
        (scratch := run_dir / "review").mkdir(mode=0o700)
        harness = HARNESSES[harness_name](home, run_dir)
        closure, staged, extras = stage(review_dir, diff_name, head, scratch, repo_root=repo_root, home=home, worktree=worktree, skill_root=harness.skill_root)
        command, env = harness.command(scratch, model, str(effort or ""),
                                       prompt(harness, url, head, staged["contract.md"], closure, has_source="source" in extras,
                                              has_records="records.md" in extras, has_report="report.md" in extras, has_evidence="evidence" in extras))
        rc, output = launch(command, env, scratch)
        sys.stderr.write(output[-3000:])
        record = harness.record(output)
        entries, complete = read_jsonl(record) if record else (None, False)
        receipt_dest = review_dir / "session-record.jsonl"
        if entries is not None:
            shutil.copyfile(record, receipt_dest)
        if (altered := changed(scratch, staged)):
            return {"rc": 3, "error": f"fm-review-runner: no skill receipt: the read changed staged {', '.join(altered)}"}
        if entries is None:
            return {"rc": 3, "error": f"fm-review-runner: no skill receipt: no session record for the read by {model}"}
        shell_used = harness.shell_calls(entries)
        if shell_used:
            return {"rc": 3, "error": f"fm-review-runner: no skill receipt: read-only reviewer invoked shell tool(s) ({', '.join(shell_used[:5])}); Stage 2 review must grade diff and CI evidence read-only without running test suites ({record})"}
        paths = harness.loads(entries)
        skill_dir = scratch / harness.skill_root / SKILL
        wanted = skill_dir / "SKILL.md" if harness.loads_file else skill_dir
        foreign = [p for p in paths if not same_path(p, wanted, scratch)]
        if not paths or foreign:
            why = f"the record shows {SKILL} loaded from {foreign[0]}, not the staged copy" if foreign else f"the record shows no {SKILL} load through the harness skill mechanism"
            return {"rc": 3, "error": f"fm-review-runner: no skill receipt: {why} ({record})"}
        receipt_sha = hashlib.sha256(receipt_dest.read_bytes()).hexdigest()
        served = harness.served(entries) if complete else None
        report_dest = None
        if (scratch / "review.md").is_file():
            report_dest = review_dir / "review.md"; shutil.copyfile(scratch / "review.md", report_dest)
        return {"rc": rc, "record": str(record), "receipt_sha": receipt_sha, "receipt_path": str(receipt_dest),
                "served_models": sorted(served) if served else [], "report_path": str(report_dest) if report_dest else ""}
    finally:
        remove(run_dir)
