#!/usr/bin/env python3
"""Record independent review evidence and explicit captain merge words.

Usage (FM_HOME must name the absolute home holding the PR task record):
  fm-review-record.py review --pr URL --head SHA --verdict PASS|FAIL
    --reader-model MODEL --author-groups '{"commit-group":["model",...]}'
    --loosens-deny-allow-list yes|no --widens-guard yes|no
    --customer-data-billing-spend yes|no --report PATH [--covered-groups '["ship"]']
  fm-review-record.py captain-word --pr URL --head SHA --words 'Words'
    (--channel-evidence STATE_JSON [--channel-ts TS] [--channel-thread-ts TTS] | --interactive-override)
    [--override-reason TEXT] [--dod-id ID] [--surface-tree-sha SHA] [--worktree DIR]
  fm-review-record.py latest --pr URL
  fm-review-record.py verify --pr URL --head SHA --task TASK --base BASE_SHA
    [--taskless] [--review-only] [--standing-merge] [--json]
  fm-review-record.py plan --pr URL --head SHA --task TASK --base BASE_SHA
  fm-review-record.py check-slack-provenance --pr URL --head SHA [--json]

Owner of state/review-records.jsonl (locked O_APPEND JSONL under Lock 1 -> Lock 2
custody via bin/fm_dod_store.py): derived commit/launch-model author groups,
mixed-family & two-reader unknown-family coverage, clean base carry-over proof,
Slack/TTY captain-word provenance, causal replay/timestamp locks, and Strict
guard-readiness verification on both independent reviews and captain-word approvals.
Exit status: 0 qualified/recorded, 1 not-qualified or unavailable, 2 invalid input.
"""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

BIN = Path(__file__).resolve().parent
if str(BIN) not in sys.path:
    sys.path.insert(0, str(BIN))
import fm_dod_store as dod_store
import fm_review_policy as review_policy
from fm_slack import Slack, SlackError

TRIGGERS = review_policy.TRIGGERS
FAMILIES = review_policy.FAMILIES
PROVIDER_FAMILIES = review_policy.PROVIDER_FAMILIES
RECORDED_FAMILIES = review_policy.RECORDED_FAMILIES
rejected_id = review_policy.rejected_id


class RecordError(Exception):
    """An actionable invalid field or unavailable record."""


class VerificationError(RecordError):
    """No qualifying recorded evidence satisfies the verification request."""

    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code


class UnavailableError(RecordError):
    """The record store or a required evidence field cannot be read."""


def nonempty(value, field):
    if not isinstance(value, str) or not value.strip() or "\x00" in value:
        raise RecordError(f"{field} must be non-empty")
    return value


def model(value, field):
    try:
        return review_policy.derive_model_family(value, field)
    except review_policy.PolicyError as exc:
        raise RecordError(str(exc)) from exc


def modelled(value, field):
    return {"model": value, "family": model(value, field)}


def head_sha(value):
    if not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", value):
        raise RecordError("head must be an exact full commit sha")
    return value


def canonical_pr(url):
    # Reuse the forge parser rather than introduce a second URL grammar.
    result = subprocess.run(["bash", "-c", '. "$1/fm-pr-lib.sh"; fm_pr_url_parse "$2" || exit 1; printf "%s" "$FM_PR_URL"',
                             "fm-review-record", str(BIN), url], capture_output=True, text=True, check=False)
    if result.returncode or not result.stdout:
        raise RecordError("pr must be a parseable canonical PR URL; supply --pr URL")
    return result.stdout


def validate(row):
    if not isinstance(row, dict) or row.get("schema") != "fm-review-record.v1":
        raise RecordError("review record schema is invalid")
    nonempty(row.get("pr"), "pr")
    if type(row.get("at")) is not int or row["at"] < 0: raise RecordError("at must be an epoch integer")
    if row.get("kind") not in ("review", "captain-word"): raise RecordError("review record kind is invalid")
    head_sha(row.get("head"))
    if row["kind"] == "captain-word": nonempty(row.get("words"), "words"); return
    if row.get("verdict") not in ("PASS", "FAIL"): raise RecordError("verdict must be PASS or FAIL")
    model(row.get("reader_model"), "reader_model")
    if row.get("reader_family") not in RECORDED_FAMILIES: raise RecordError("reader_family must be a known family or unknown")
    groups = row.get("author_groups")
    if not isinstance(groups, dict) or not groups: raise RecordError("author_groups must map each commit group to non-empty author models")
    for group, authors in groups.items():
        nonempty(group, "author_groups commit group")
        if not isinstance(authors, list) or not authors: raise RecordError("author_groups must contain non-empty author models for every commit group")
        for author in authors:
            if not isinstance(author, dict): raise RecordError("author_groups must list author model records")
            model(author.get("model"), "author_groups model")
            if author.get("family") not in RECORDED_FAMILIES: raise RecordError("author_groups family must be a known family or unknown")
    if "covered_groups" in row and (not isinstance(row["covered_groups"], list) or not row["covered_groups"] or any(not isinstance(g, str) or not g.strip() for g in row["covered_groups"])):
        raise RecordError("covered_groups must be a non-empty list of commit groups read")
    for trigger in TRIGGERS:
        if row.get(trigger) not in ("yes", "no"): raise RecordError(f"{trigger} must be yes or no")
    nonempty(row.get("report"), "report")


def report_digest(path, verdict, head):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise RecordError("report must be a regular, non-symlink, readable file on the recording host")
            first = stream.readline()
            if first.removesuffix(b"\n") != f"VERDICT: {verdict} head={head}".encode("ascii"):
                raise RecordError("report first line must be exactly VERDICT: <PASS|FAIL> head=<head> matching --verdict and --head")
            digest = hashlib.sha256(first)
            for block in iter(lambda: stream.read(65536), b""):
                digest.update(block)
            return digest.hexdigest()
    except OSError as exc:
        raise RecordError("report must be a regular, non-symlink, readable file on the recording host; stage it locally before recording") from exc


def task_home():
    home = os.environ.get("FM_HOME", "")
    if not home or not Path(home).is_absolute():
        raise RecordError("FM_HOME must explicitly name the absolute home holding the PR task record")
    if not Path(home).is_dir():
        raise RecordError(f"FM_HOME {home} does not exist; name the existing home holding the PR task record")
    return Path(home)


def state_dir(home):
    state = Path(os.environ.get("FM_STATE_OVERRIDE") or home / "state")
    if not state.is_absolute() or state.is_symlink():
        raise RecordError("state directory must be absolute and not a symlink")
    return state


RETURN_HINT_SCALAR_VARS = frozenset({"FM_SUPERVISION_ACTOR", "FM_WAKE_ACK_AWAY_DAEMON", "FM_GUARD_GRACE",
                                   "FM_AFK_MODE", "FM_OPEN_LOOPS_NOW", "FM_TEST_HARNESS"})
RETURN_HINT_SCRUB_FM = 'for _v in "${!FM_@}"; do unset "$_v"; done; exec "$@"'
RETURN_HINT_MAIN_GUARD = '[ "${FM_SUPERVISION_ACTOR:-main}" = main ] && [ -z "${FM_WAKE_ACK_AWAY_DAEMON:-}" ]'


def logical_cwd():
    pwd_env = os.environ.get("PWD", "")
    if os.path.isabs(pwd_env):
        with contextlib.suppress(OSError):
            if os.path.samefile(pwd_env, "."): return pwd_env
    with contextlib.suppress(OSError): return os.getcwd()
    return pwd_env or "."


def return_hint(state):
    raw_home = os.environ.get("FM_HOME")
    home = raw_home if raw_home else str(state.parent)
    need_cwd = not os.path.isabs(home)
    parts = ["env", "-u", "SHELLOPTS", "-u", "BASHOPTS", "-u", "CDPATH", "bash", "-c", shlex.quote(RETURN_HINT_SCRUB_FM), "fm-afk-return", "env"]
    if "physical" in os.environ.get("SHELLOPTS", "").split(":"): parts.append("SHELLOPTS=physical")
    parts.append(f"FM_HOME={shlex.quote(home)}")
    for var in sorted(os.environ):
        if not var.startswith("FM_") or var == "FM_HOME": continue
        val = os.environ[var]
        if (var == "FM_SUPERVISION_ACTOR" and val not in ("", "main")) or (var == "FM_WAKE_ACK_AWAY_DAEMON" and val != ""): continue
        if var not in RETURN_HINT_SCALAR_VARS and val and not os.path.isabs(val): need_cwd = True
        parts.append(f"{var}={shlex.quote(val)}")
    parts.append(shlex.quote(str(BIN / "fm-afk-return.sh")))
    cmd = " ".join(parts)
    return f"{RETURN_HINT_MAIN_GUARD} && (cd -L -- {shlex.quote(logical_cwd())} && {cmd})" if need_cwd else f"{RETURN_HINT_MAIN_GUARD} && {cmd}"


def refuse_away(state):
    result = subprocess.run(["bash", "-c", '. "$1/fm-afk-contract.sh" || exit 2; fm_afk_contract_away_present "$2" || exit 1',
                             "fm-review-record", str(BIN), str(state)], capture_output=True, text=True, check=False)
    if result.returncode == 0:
        raise RecordError(f"captain-word refused: the away-posture record {state / '.afk-contract'} exists, so the captain is away and away words are never captain words; the captain must give the merge word after return; if already back on deck, run {return_hint(state)} first")
    if result.returncode != 1:
        raise RecordError(f"captain-word refused: the away-posture record under {state} could not be read")
    if os.environ.get("FM_WAKE_ACK_AWAY_DAEMON", "").strip():
        raise RecordError("captain-word rejected: away daemon environment (FM_WAKE_ACK_AWAY_DAEMON) cannot record captain words")


def verify_unattended_quiet(state):
    result = subprocess.run(["bash", "-c", '. "$1/fm-afk-contract.sh" || exit 2; fm_afk_contract_mode "$2"',
                             "fm-review-record", str(BIN), str(state)], capture_output=True, text=True, check=False)
    if result.returncode == 0 and result.stdout.strip() == "quiet":
        raise RecordError("captain-word rejected: quiet mode is active; record captain words only while attended without quiet mode")


def reject_worker_task_env():
    if (task_id := os.environ.get("FM_TASK_ID", "").strip()):
        raise RecordError(f"captain-word rejected: worker task context FM_TASK_ID={task_id} cannot record captain words")


def reject_non_main_actor():
    if (actor := os.environ.get("FM_SUPERVISION_ACTOR", "").strip()) and actor != "main":
        raise RecordError(f"captain-word rejected: non-main supervision actor ({actor}) cannot record captain words")


def reject_seatbelt_sandbox():
    conf, sb = os.environ.get("FM_WRITE_CONFINEMENT", "").strip(), os.environ.get("FM_SANDBOX_MODE", "").strip()
    if conf == "seatbelt-v1" or conf.startswith("seatbelt") or sb.startswith("seatbelt"):
        raise RecordError("captain-word rejected: confined seatbelt sandbox cannot record captain words")


def reject_review_override_reason(override_reason):
    if isinstance(override_reason, str) and override_reason.strip():
        raise RecordError("review --override-reason is forbidden; explicit overrides belong only on captain-word")


def verify_interactive_tty_host(interactive_override, channel_evidence):
    if interactive_override and channel_evidence:
        raise RecordError("captain-word cannot combine --interactive-override and --channel-evidence")
    if not interactive_override and not channel_evidence:
        raise RecordError("captain-word requires either --channel-evidence <path> or --interactive-override on an interactive host TTY")
    if interactive_override and not sys.stdin.isatty():
        raise RecordError("captain-word --interactive-override rejected: interactive host TTY is required")


def _read_canonical_slack_state(state, channel_evidence):
    expected, ev_path = state / "slack-watch" / "state.json", Path(channel_evidence)
    if not ev_path.is_absolute():
        raise RecordError("captain-word --channel-evidence must be an absolute canonical slack-watch state.json path")
    if expected.parent.is_symlink() or expected.is_symlink() or ev_path.is_symlink():
        raise RecordError("captain-word --channel-evidence must not be or traverse a symlink")
    if os.path.realpath(ev_path) != os.path.realpath(expected):
        raise RecordError(f"captain-word --channel-evidence must match canonical {expected}")
    try:
        fd = os.open(str(expected), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except PermissionError as exc:
        raise UnavailableError(f"slack-watch state file is unreadable: {expected} ({exc})") from exc
    except OSError as exc:
        raise RecordError(f"captain-word --channel-evidence unavailable: {expected} ({exc})") from exc
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise RecordError("captain-word --channel-evidence must name a regular file")
        with os.fdopen(fd, "rb", closefd=True) as stream:
            fd = -1
            doc = json.loads(stream.read().decode("utf-8"))
    except (UnicodeError, ValueError) as exc:
        raise RecordError(f"captain-word --channel-evidence JSON is invalid: {exc}") from exc
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError):
                os.close(fd)
    if not isinstance(doc, dict) or doc.get("schema") != "fm-slack-watch.v1":
        raise RecordError("captain-word --channel-evidence schema must be fm-slack-watch.v1")
    return doc


def verify_slack_channel_evidence(state, channel_evidence, channel_ts="", thread_ts=""):
    doc = _read_canonical_slack_state(state, channel_evidence)
    channel, owner_user = str(doc.get("channel") or "").strip(), str(doc.get("user") or "").strip()
    if not re.fullmatch(r"[CDG][A-Z0-9]{8,}", channel) or not re.fullmatch(r"[UW][A-Z0-9]{8,}", owner_user):
        raise RecordError("captain-word --channel-evidence has invalid Slack channel or owner user id")
    env_dm_user = os.environ.get("FM_SLACK_DM_USER", "").strip()
    if env_dm_user and owner_user != env_dm_user:
        raise RecordError(f"captain-word --channel-evidence user {owner_user} does not match FM_SLACK_DM_USER")
    allowed = [a for a in re.split(r"[\s,]+", os.environ.get("FM_SLACK_ALLOWED_AUTHORS", "").strip()) if a]
    if allowed and owner_user not in allowed:
        raise RecordError(f"captain-word --channel-evidence user {owner_user} is not in FM_SLACK_ALLOWED_AUTHORS")
    ts = (channel_ts or str(doc.get("latest_override_ts") or doc.get("override_ts") or doc.get("ts") or "")).strip()
    if not re.fullmatch(r"[0-9]{1,12}\.[0-9]{1,9}", ts):
        raise RecordError("captain-word --channel-evidence missing valid Slack message ts (pass --channel-ts)")
    th_ts = (thread_ts or str(doc.get("thread_ts") or "")).strip()
    if os.environ.get("SLACK_API_BASE", "").strip() or os.environ.get("FM_SLACK_API_BASE", "").strip():
        raise RecordError("captain-word rejected: non-production Slack API base override is forbidden")
    token = os.environ.get("SLACK_BOT_TOKEN", "").strip()
    if not token:
        raise UnavailableError("captain-word --channel-evidence requires SLACK_BOT_TOKEN for remote Slack verification")
    api = Slack(token)
    try:
        data = (api.call("conversations.replies", channel=channel, ts=th_ts, limit=100) if th_ts
                else api.call("conversations.history", channel=channel, latest=ts, oldest=ts, inclusive=True, limit=20))
    except (SlackError, OSError) as exc:
        raise RecordError(f"captain-word Slack API readback failed ({exc})") from exc
    msg = next((m for m in (data.get("messages") or []) if isinstance(m, dict) and str(m.get("ts") or "") == ts), None)
    if msg is None:
        raise RecordError(f"captain-word rejected: Slack message ts={ts} was not found in channel {channel}")
    if msg.get("bot_id") or str(msg.get("subtype") or "") in ("bot_message", "slackbot_response"):
        raise RecordError("captain-word rejected: Slack bot messages never authorize captain words")
    msg_user = str(msg.get("user") or "").strip()
    if msg_user != owner_user or (allowed and msg_user not in allowed):
        raise RecordError(f"captain-word rejected: remote Slack author {msg_user or '(missing)'} does not match owner {owner_user}")
    if msg.get("channel") and str(msg.get("channel")) != channel:
        raise RecordError("captain-word rejected: remote Slack channel disagrees with canonical state.json")
    return {"channel_id": channel, "owner_user_id": owner_user, "ts": ts, "thread_ts": th_ts or ts,
            "event_epoch": float(ts), "channel_event_key": f"{channel}:{ts}", "message": msg}


def verify_slack_message_binding(remote_info, pr, head, override_reason):
    norm_text = re.sub(r"<(https?://[^<>|\s]+)(?:\|[^<>]*)?>", r"\1", str((remote_info.get("message") or {}).get("text") or ""))
    if not re.search(re.escape(pr) + r"(?![0-9])", norm_text):
        raise RecordError(f"captain-word rejected: remote Slack message does not bind PR {pr}")
    stripped_url = re.sub(r"https?://\S+", " ", norm_text)
    explicit_heads = [h.lower() for h in re.findall(r"(?i)\bhead\s*[:=]\s*([0-9a-f]{7,64})\b", stripped_url)]
    all_heads = explicit_heads or [h.lower() for h in re.findall(r"(?<![0-9.])([0-9a-f]{7,64})(?![0-9.])", stripped_url.lower())]
    if not all_heads or not any(head.lower().startswith(t) for t in all_heads) or any(not head.lower().startswith(t) for t in explicit_heads):
        raise RecordError(f"captain-word rejected: remote Slack message does not bind head {head[:12]}")
    ops = [op.lower() for op in re.findall(r"(?i)\b(?:op|operation|action)\s*[:=]\s*([A-Za-z0-9_-]+)\b", norm_text)]
    if any(op in ("hold", "reject", "cancel") for op in ops) or re.search(r"(?i)\b(?:do not merge|hold pr|cancel merge)\b", norm_text):
        raise RecordError("captain-word rejected: remote Slack message requests hold/cancel rather than approval")
    norm_ws = lambda s: " ".join(str(s).split())
    reasons = [norm_ws(r) for r in re.findall(r"(?im)^\s*(?:override[_ ]?reason|reason)\s*[:=]\s*(.+?)\s*$", norm_text)]
    if override_reason:
        if (ops and "override" not in ops) or (not ops and "override" not in norm_text.lower()):
            raise RecordError("captain-word rejected: remote Slack message does not authorize an override")
        wanted = norm_ws(override_reason)
        if (reasons and (wanted not in reasons or any(r != wanted for r in reasons))) or wanted not in norm_ws(norm_text):
            raise RecordError("captain-word rejected: remote Slack override_reason disagrees with CLI --override-reason")
    elif (ops and not all(op in ("merge", "override") for op in ops)) or reasons:
        raise RecordError("captain-word rejected: remote Slack operation/override_reason disagrees with merge approval")


def validate_override_reason_for_word(pr_rows, pr, head, dod_id, override_reason):
    if dod_id and not override_reason:
        raise RecordError("captain-word with --dod-id requires a non-empty --override-reason")
    last_cw_idx = max((i for i, r in enumerate(pr_rows) if r.get("kind") == "captain-word" and r.get("head") == head), default=-1)
    standing_fail = next((r for r in reversed(pr_rows[last_cw_idx + 1:])
                          if r.get("kind") == "review" and r.get("head") == head and r.get("verdict") == "FAIL"), None)
    if standing_fail is not None and not override_reason:
        raise RecordError(f"captain-word rejected: exact-head FAIL exists for {head[:12]}; supply non-empty --override-reason")
    any_fail = standing_fail or next((r for r in reversed(pr_rows)
                                      if r.get("kind") == "review" and r.get("head") == head and r.get("verdict") == "FAIL"), None)
    if override_reason and any_fail is None:
        raise RecordError(f"captain-word --override-reason requires an existing FAIL review for exact head {head[:12]}")
    return any_fail


def check_causal_replay_lock(pr_rows, all_rows, pr, head, slack_info, interactive_override):
    if slack_info is not None:
        key = slack_info["channel_event_key"]
        if any(r.get("kind") == "captain-word" and r.get("channel_event_key") == key for r in all_rows):
            raise RecordError(f"captain-word rejected: channel_event_key {key} was already consumed")
    elif interactive_override:
        last_fail_idx = max((i for i, r in enumerate(pr_rows)
                             if r.get("kind") == "review" and r.get("head") == head and r.get("verdict") == "FAIL"), default=-1)
        if any(r.get("kind") == "captain-word" and r.get("head") == head and r.get("provenance") == "interactive"
               for r in pr_rows[last_fail_idx + 1:]):
            raise RecordError(f"captain-word rejected: standing interactive override already exists for {pr} head {head[:12]} without an intervening FAIL")


def check_causal_timestamp_order(pr_rows, head, event_epoch, head_commit_at=None):
    prior_fail_at = max((float(r.get("event_ts") or r["at"]) for r in pr_rows
                         if r.get("kind") == "review" and r.get("head") == head and r.get("verdict") == "FAIL"), default=0.0)
    prev_cw_at = max((float(r.get("event_ts") or r["at"]) for r in pr_rows
                      if r.get("kind") == "captain-word" and r.get("head") == head), default=0.0)
    floor_ts = max(prior_fail_at, prev_cw_at, float(head_commit_at or 0.0))
    if float(event_epoch) <= floor_ts:
        raise RecordError(f"captain-word rejected: causal event timestamp {event_epoch} is not strictly newer than {floor_ts}")


def check_slack_provenance(home, pr, head):
    state = state_dir(home)
    try:
        doc = _read_canonical_slack_state(state, str(state / "slack-watch" / "state.json"))
    except RecordError as exc:
        raise UnavailableError(str(exc)) from exc
    with ledger(False, home) as fd:
        records, rows = newest(fd, pr)
    word = records.get("captain-word")
    if word is None or word.get("head") != head:
        raise VerificationError("no active exact-head captain-word exists for Slack provenance verification")
    last_cw_idx = max((i for i, r in enumerate(rows) if r is word), default=-1)
    if any(r.get("kind") == "review" and r.get("head") == head and r.get("verdict") == "FAIL" for r in rows[last_cw_idx + 1:]):
        raise VerificationError("a later exact-head FAIL stands after the Slack captain-word")
    if word.get("provenance") != "slack" or not word.get("channel_event_key"):
        raise VerificationError("captain-word lacks Slack channel provenance")
    channel, key = str(doc.get("channel") or ""), str(word.get("channel_event_key") or "")
    if not key.startswith(f"{channel}:"):
        raise VerificationError("captain-word channel_event_key does not match canonical slack-watch channel")
    return {"ok": True, "pr": pr, "head": head, "channel_event_key": key}


@contextlib.contextmanager
def ledger(write, home):
    state = state_dir(home)
    try:
        with dod_store._open_locked_jsonl(state / "review-records.jsonl", write, write,
                                          "REVIEW_LEDGER_UNAVAILABLE", "REVIEW_LEDGER_UNAVAILABLE", 0o700) as fd:
            yield fd
    except dod_store.RegistryError as exc:
        raise UnavailableError(str(exc)) from exc


def newest(fd, pr):
    try:
        all_rows = dod_store.read_review_rows(fd, validator=validate)
    except dod_store.RegistryError as exc:
        raise UnavailableError(str(exc)) from exc
    result, rows = {"review": None, "captain-word": None}, []
    for row in all_rows:
        if row["pr"] == pr:
            result[row["kind"]] = row
            rows.append(row)
    return result, rows


def git_run(worktree, *args):
    return subprocess.run(["git", "-C", str(worktree), *args], capture_output=True,
                          text=True, check=False, env={**os.environ, "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull})


def git(worktree, *args):
    result = git_run(worktree, *args)
    if result.returncode:
        raise UnavailableError(f"cannot read author commit evidence: git {' '.join(args)} in {worktree}")
    return result.stdout.strip()


# The subject verify --taskless derived in main(); None reads state/<task>.meta.
TASKLESS_SUBJECT = None


def task_record_path(home, task):
    state = state_dir(home)
    valid = subprocess.run(["bash", "-c", '. "$1/fm-pr-lib.sh"; fm_pr_task_id_valid "$2"',
                            "fm-review-record", str(BIN), task], capture_output=True, check=False)
    if valid.returncode:
        raise RecordError("task must be a supported path-safe task id, not a path")
    return state / f"{task}.meta"


def task_metadata(home, task):
    path = task_record_path(home, task)
    if TASKLESS_SUBJECT is not None:
        return task, dict(TASKLESS_SUBJECT)
    try:
        fields = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
    except (OSError, UnicodeError) as exc:
        raise UnavailableError(f"cannot read task metadata {path}") from exc
    return task, fields


def derived_authors(home, pr, head, task, base):
    task, meta = task_metadata(home, task)
    raw_wt = meta.get("worktree")
    if not isinstance(raw_wt, str) or not raw_wt.strip() or "\x00" in raw_wt:
        raise UnavailableError("task worktree must be non-empty")
    worktree = Path(raw_wt)
    try:
        git(worktree, "cat-file", "-e", f"{head}^{{commit}}")
        base_ref = git(worktree, "rev-parse", "--verify", f"{base}^{{commit}}")
    except UnavailableError as exc:
        fetch = shlex.join(["git", "-C", str(worktree), "fetch", "origin", base, head])
        raise UnavailableError(f"{exc}; fetch the exact forge base and head with: {fetch}, then retry the merge") from exc
    base_sha = git(worktree, "merge-base", head, base_ref)
    if not git(worktree, "log", "--format=%H%x00%s", f"{base_sha}..{head}").splitlines():
        raise UnavailableError("author commit group is empty; fetch the PR base and exact head before recording a read")
    models, state = [meta.get("model") or "unknown"], state_dir(home)
    history, prior = state / f"{task}.launch-models", state / f"{task}.control-relaunch.meta-prior"
    try:
        if TASKLESS_SUBJECT is None and history.exists():
            entries = [l.split("\t") for l in history.read_text(encoding="utf-8").splitlines()]
            pending, seen = [meta.get("spawn_gen")], set()
            while pending:
                gen = pending.pop()
                if not gen or gen in seen: continue
                seen.add(gen)
                for flds in entries:
                    if len(flds) == 3 and flds[0] == gen: models.append(flds[2] or "unknown"); pending.append(flds[1])
        if TASKLESS_SUBJECT is None and prior.exists():
            models.append(dict(l.split("=", 1) for l in prior.read_text(encoding="utf-8").splitlines() if "=" in l).get("model") or "unknown")
    except (OSError, UnicodeError) as exc:
        raise UnavailableError(f"cannot read ship launch-model evidence for {task}") from exc
    return task, {"ship": [modelled(v or "unknown", "ship model") for v in sorted(set(models))]}


CARRIED_FACT = "review carried from {head}: the live head is that reviewed change merged cleanly with its base"
AUTHORING_FACT = "reviewed by an authoring family ({families})"
CARRY_SCRATCH_PREFIX = ".review-carry-"
CARRY_SCRATCH_PID_RE = re.compile(r"^\.review-carry-([1-9][0-9]*)-")
CARRY_SCRATCH_MAX_AGE = 3600


def sweep_stale_carry_scratch(state):
    """Best-effort cleanup of stale .review-carry-<pid>-* dirs."""
    now = time.time()
    try: entries = list(Path(state).iterdir())
    except OSError: return
    for entry in entries:
        if not entry.name.startswith(CARRY_SCRATCH_PREFIX): continue
        try: info = entry.lstat()
        except OSError: continue
        if not stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode): continue
        match = CARRY_SCRATCH_PID_RE.match(entry.name)
        pid = int(match.group(1)) if match else None
        if pid is not None and pid <= 0x7FFFFFFF:
            try: os.kill(pid, 0); continue
            except ProcessLookupError: pass
            except OSError: continue
        elif (now - info.st_mtime) < CARRY_SCRATCH_MAX_AGE: continue
        shutil.rmtree(entry, ignore_errors=True)


def isolated_merge_tree(scratch, objects, object_format, point, reviewed):
    """Run git merge-tree --write-tree in an empty repository that borrows objects.

    merge-tree writes the merged trees as objects and honors merge drivers,
    attributes and configuration. The scratch repository reads the task's
    objects through alternates, so the task store is unchanged, and it carries
    no configuration, attributes, replace refs or grafts, so nothing the task
    worktree, its .git directory or the caller's environment holds can shape
    the merge: the result is plain git's own merge of the two commits.
    """
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    repo = os.path.join(scratch, "proof.git")
    env.update({"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_ATTR_NOSYSTEM": "1",
                "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull,
                "XDG_CONFIG_HOME": scratch, "HOME": scratch, "GIT_TERMINAL_PROMPT": "0"})
    made = subprocess.run(["git", "init", "-q", "--bare", "--template=", f"--object-format={object_format}", repo],
                          capture_output=True, text=True, check=False, env=env)
    if made.returncode:
        return made
    with open(os.path.join(repo, "objects", "info", "alternates"), "w", encoding="utf-8") as handle:
        handle.write(objects + "\n")
    env["GIT_DIR"] = repo
    return subprocess.run(["git", "-c", f"core.attributesFile={os.devnull}", "merge-tree", "--write-tree",
                           "--no-messages", point, reviewed], capture_output=True, text=True, check=False, env=env)


def carry_over_refusal(home, task, head, reviewed, base, others):
    """None when the live head's tree is exactly the reviewed head merged with base content.

    The base content is the merge base of the live forge base and the live head,
    which is reachable from the base branch. Every other head in others (heads
    with review rows) must be an ancestor of the reviewed head, so no read of a
    later version of the change, such as a FAIL, can be skipped. Any extra line,
    conflict resolution, unreadable object or failed computation returns the
    reason the reviewed PASS cannot stand for head.
    """
    _, meta = task_metadata(home, task)
    worktree = Path(nonempty(meta.get("worktree"), "task worktree"))
    # Replace refs and grafts can both rewrite ancestry, so the proof reads neither.
    env = {**os.environ, "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull}

    def run(*args):
        return subprocess.run(["git", "-C", str(worktree), *args], capture_output=True, text=True,
                              check=False, env=env)

    for ref in (head, reviewed, base):
        if run("cat-file", "-e", f"{ref}^{{commit}}").returncode:
            if ref == reviewed:
                return f"reviewed head {ref} is not available in the task worktree; if the forge still serves it, fetch it with: {shlex.join(['git', '-C', str(worktree), 'fetch', 'origin', ref])}, otherwise the live head needs its own read"
            fetch = shlex.join(["git", "-C", str(worktree), "fetch", "origin", base, head])
            return f"commit {ref} is not available in the task worktree; fetch it with: {fetch}, then retry"
    for other in sorted(others):
        if run("cat-file", "-e", f"{other}^{{commit}}").returncode:
            return f"a review row names head {other}, which is not available to prove the reviewed head builds on it; fetch it with: {shlex.join(['git', '-C', str(worktree), 'fetch', 'origin', other])}, or the live head needs its own read"
        if run("merge-base", "--is-ancestor", other, reviewed).returncode:
            return f"a review row names head {other}, which the reviewed head does not build on, so its reads may judge this change"
    point = run("merge-base", base, head)
    if point.returncode or not point.stdout.strip():
        return f"the live head {head} shares no merge base with base {base}"
    objects = run("rev-parse", "--path-format=absolute", "--git-path", "objects")
    if objects.returncode or not objects.stdout.strip():
        return "cannot locate the task worktree's object store"
    object_format = run("rev-parse", "--show-object-format")
    if object_format.returncode or not object_format.stdout.strip():
        return "cannot read the task worktree's object format"
    # The scratch repository lives beside the review records, so only a writer
    # that could already forge a review row can reach it while the merge runs.
    state = state_dir(home)
    sweep_stale_carry_scratch(state)
    try:
        holder = tempfile.TemporaryDirectory(prefix=f"{CARRY_SCRATCH_PREFIX}{os.getpid()}-", dir=state)
    except OSError as exc:
        return f"cannot make the proof's scratch repository in the state directory: {exc.strerror or exc}"
    with holder as scratch:
        merged = isolated_merge_tree(scratch, objects.stdout.strip(), object_format.stdout.strip(), point.stdout.strip(), reviewed)
    if merged.returncode == 1:
        return "the reviewed head does not merge cleanly with the base content the live head contains"
    if merged.returncode:
        detail = " ".join(line for line in merged.stderr.splitlines() if line.strip() and not line.startswith("hint:"))
        return f"git merge-tree could not compute the merge (exit {merged.returncode}): {detail[:400]}"
    lines = merged.stdout.splitlines()
    if len(lines) != 1 or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", lines[0]):
        return "git merge-tree printed something other than one tree id, so the merge cannot be judged"
    live = run("rev-parse", "--verify", f"{head}^{{tree}}")
    if live.returncode:
        return f"cannot read the tree of live head {head}"
    if lines[0] != live.stdout.strip():
        return "the live head's tree differs from the reviewed head merged with its base, so it holds changes no PASS read"
    return None


def check_readiness_for_verify(home, task, base, head, derived_families, pr=""):
    """Enforce Strict-tier pre-review readiness on every independent-review verification."""
    _, meta = task_metadata(home, task)
    raw_wt = meta.get("worktree")
    if not isinstance(raw_wt, str) or not raw_wt.strip() or "\x00" in raw_wt:
        raise UnavailableError("task worktree must be non-empty")
    worktree, kind = Path(raw_wt), meta.get("kind") or "ship"
    explicit_dir, meta_path = meta.get("readiness_dir", "").strip(), state_dir(home) / f"{task}.meta"
    try:
        local_scopes = [] if TASKLESS_SUBJECT is not None else [l for l in meta_path.read_text().splitlines() if l.startswith("guard_design_scope=")]
    except (OSError, UnicodeError) as exc:
        raise VerificationError(f"guard readiness gate failed: cannot read task metadata {meta_path}") from exc
    if len(local_scopes) > 1:
        raise VerificationError(f"guard readiness gate failed: task metadata {meta_path} has duplicate or conflicting guard_design_scope entries")
    scope_meta, require_scope = meta.get("guard_design_scope", "").strip(), kind != "ship"
    if explicit_dir:
        rdir = Path(explicit_dir)
        if not rdir.is_absolute() or ".." in rdir.parts or rdir.is_symlink() or not rdir.is_dir():
            raise VerificationError(f"guard readiness gate failed: readiness_dir {explicit_dir!r} must be a clean absolute non-symlink directory without '..' segments")
        try:
            rdir_real = rdir.resolve(strict=True)
        except OSError as exc:
            raise VerificationError(f"guard readiness gate failed: readiness_dir {explicit_dir!r} cannot be resolved ({exc})") from exc
        parts, cur = [c for c in rdir.parts[1:] if c and c != "."], Path(rdir.anchor)
        for i, comp in enumerate(parts):
            if i < len(parts) - 1 and cur != Path(rdir.anchor) and cur.is_symlink():
                cur = cur.resolve(strict=True)
            cur = cur / comp
        origin_candidates, seen_candidates = [], set()
        for cand_rdir in (cur, rdir_real):
            if cand_rdir.parent.name == "data":
                om = cand_rdir.parent.parent / "state" / f"{cand_rdir.name}.meta"
                om_key = os.path.normpath(str(om))
                if om_key not in seen_candidates:
                    seen_candidates.add(om_key); origin_candidates.append(om)
        inherited_non_strict, non_strict_disqualified = None, False
        for origin_meta in origin_candidates:
            try:
                om_st = os.lstat(str(origin_meta))
            except FileNotFoundError:
                continue
            except OSError as exc:
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} is unreadable ({exc})") from exc
            if stat.S_ISLNK(om_st.st_mode) or not stat.S_ISREG(om_st.st_mode):
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} is not a regular non-symlink file")
            try:
                origin_lines = origin_meta.read_text(encoding="utf-8").splitlines()
            except (OSError, UnicodeError) as exc:
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} is unreadable ({exc})") from exc
            origin_scopes, origin_prs = [], []
            for raw_line in origin_lines:
                if "=" in raw_line:
                    k, v = raw_line.split("=", 1)
                    if k == "guard_design_scope": origin_scopes.append(v.strip().lower())
                    elif k == "pr": origin_prs.append(v.strip())
            if len(origin_prs) > 1:
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} has duplicate pr entries")
            if not (pr and len(origin_prs) == 1 and origin_prs[0] == pr):
                non_strict_disqualified, inherited_non_strict = True, None
            if not origin_scopes:
                continue
            if len(set(origin_scopes)) > 1:
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} has conflicting guard_design_scope entries")
            origin_scope = origin_scopes[0]
            if not origin_scope:
                continue
            if origin_scope not in ("strict", "standard", "exempt-p12"):
                raise VerificationError(f"guard readiness gate failed: originating guard_design_scope has unrecognized value {origin_scope!r}")
            if scope_meta:
                if scope_meta.lower() != origin_scope:
                    raise VerificationError(f"guard readiness gate failed: conflicting guard_design_scope between originating task ({origin_scope!r}) and landing record ({scope_meta.lower()!r})")
            elif origin_scope == "strict":
                scope_meta, inherited_non_strict = "strict", None
            elif not non_strict_disqualified:
                if inherited_non_strict is not None and inherited_non_strict != origin_scope:
                    raise VerificationError(f"guard readiness gate failed: conflicting originating guard_design_scope ({inherited_non_strict!r} vs {origin_scope!r})")
                inherited_non_strict = origin_scope
        if not scope_meta and inherited_non_strict and not non_strict_disqualified:
            scope_meta = inherited_non_strict
    elif kind == "ship":
        rdir = Path(os.environ.get("FM_DATA_OVERRIDE") or home / "data") / task
    else:
        rdir = Path(os.devnull) / "nonexistent-cross-home-readiness-dir"
    cmd = [sys.executable, str(BIN / "fm-guard-readiness.py"), "check", "--auto", "--json",
           "--record-dir", str(rdir), "--repo-dir", str(worktree), "--base", base, "--head", head]
    if scope_meta: cmd.extend(["--scope", scope_meta])
    if require_scope: cmd.append("--require-scope")
    if derived_families: cmd.extend(["--derived-author-families", ",".join(sorted(derived_families))])
    if (cfg_override := os.environ.get("FM_GUARD_READINESS_CONFIG")): cmd.extend(["--config-file", cfg_override])
    result = subprocess.run(cmd, capture_output=True, text=True, check=False)
    try:
        parsed = json.loads(result.stdout)
    except ValueError as exc:
        detail = (result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}")[:200]
        raise VerificationError(f"guard readiness gate failed: unparseable output ({detail})") from exc
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        raise VerificationError("guard readiness gate failed: invalid result schema")
    if result.returncode != 0 or parsed.get("ok") is not True:
        raise VerificationError(f"guard readiness gate failed: {'; '.join(str(r) for r in (parsed.get('reasons') or [f'exit {result.returncode}']))}")


def _load_dod_rows(home):
    _, reg_path, _ = dod_store.resolve_storage_paths(scope="home", home=home)
    try:
        with dod_store.open_registry(reg_path, write=False) as dfd:
            return dod_store.read_all_rows(dfd)
    except dod_store.RegistryError as exc:
        raise UnavailableError(f"cannot inspect dod-registry.jsonl: {exc}") from exc


def verify_override_fixture(home, word, rows, dod_rows=None):
    has_prior_fail = False
    for r in rows:
        if r is word:
            break
        if r.get("kind") == "review" and r.get("head") == word.get("head") and r.get("verdict") == "FAIL":
            has_prior_fail = True
    fx_path = str(word.get("override_fixture_path") or "")
    fx_sha = str(word.get("override_fixture_sha256") or "")
    if not (word.get("override_reason") or fx_path or fx_sha or has_prior_fail):
        return
    if not fx_path or not fx_sha:
        raise VerificationError("captain-word override is missing recorded 0444 regression fixture custody", code="MISSING_FIXTURE")
    try:
        raw = dod_store.read_regular_file_bytes(Path(fx_path), "override regression fixture")
    except dod_store.RegistryError as exc:
        if exc.code == "FILE_NOT_FOUND":
            d_rows = _load_dod_rows(home) if dod_rows is None else dod_rows
            tomb = dod_store.find_tombstone_for_fixture(
                d_rows, fx_path, fx_sha, pr_url=str(word.get("pr") or ""), head=str(word.get("head") or ""),
                review_rows=rows, state_dir=state_dir(home), require_settled=True,
            )
            if tomb is not None:
                return
            raise VerificationError(f"captain-word override fixture is missing without verified settlement retirement ({fx_path})", code="MISSING_FIXTURE") from exc
        raise VerificationError(f"captain-word override fixture cannot be read ({exc})", code="MISSING_FIXTURE") from exc
    if hashlib.sha256(raw).hexdigest() != fx_sha.lower():
        raise VerificationError("captain-word override fixture digest mismatch", code="MISSING_FIXTURE")
    try:
        fx_doc = json.loads(raw.decode("utf-8"))
        dod_store.verify_fixture_identity(fx_doc, expected_commit_sha=word["head"], expected_verdict="FAIL",
                                          expected_override_reason=word.get("override_reason", ""))
    except (UnicodeError, ValueError, dod_store.RegistryError) as exc:
        raise VerificationError(f"captain-word override fixture is invalid ({exc})", code="MISSING_FIXTURE") from exc


def _check_standing_fail_fixture(home, failed, pr, failed_head, dod_rows=None):
    fx_path = str(failed.get("regression_fixture_path") or failed.get("override_fixture_path") or "")
    d_rows = None
    if not fx_path:
        d_rows = _load_dod_rows(home) if dod_rows is None else dod_rows
        for row in reversed(d_rows):
            tb = row.get("target_binding") or {}
            if (row.get("event") == "assessed" and row.get("verdict") == "FAIL"
                    and tb.get("pr_url") == pr and tb.get("commit_sha") == failed_head and row.get("regression_fixture_path")):
                fx_path = str(row["regression_fixture_path"])
                break
    if not fx_path:
        return
    try:
        dod_store.read_regular_file_bytes(Path(fx_path), "standing FAIL regression fixture")
    except dod_store.RegistryError as exc:
        if exc.code == "FILE_NOT_FOUND":
            d_rows = (_load_dod_rows(home) if dod_rows is None else dod_rows) if d_rows is None else d_rows
            short10 = next((m.group(1).lower() for m in [re.search(r"-([0-9a-f]{10})\.json$", fx_path)] if m), "")
            tomb = dod_store.find_tombstone_for_fixture(d_rows, fx_path)
            if (tomb is not None and tomb.get("pr_url") == pr and tomb.get("head") == failed_head
                    and (not short10 or str(tomb.get("fixture_sha256") or "").lower().startswith(short10))
                    and dod_store.is_fixture_settlement_verified(d_rows, None, state_dir(home), pr, failed_head)):
                return
        raise VerificationError(f"standing FAIL fixture missing without settlement retirement ({fx_path})", code="MISSING_FIXTURE") from exc


def _accept_captain_word(home, task, base, head, pr, word, rows, dod_rows, extra_facts=()):
    verify_override_fixture(home, word, rows, dod_rows=dod_rows)
    _, derived = derived_authors(home, pr, head, task, base)
    check_readiness_for_verify(home, task, base, head, {a["family"] for a in derived.get("ship", [])}, pr=pr)
    return "captain-word", ({**word, "facts": list(extra_facts)} if extra_facts else word)


def verify(records, rows, head, home, pr, task, base, review_only=False, plan=False, reviewed=None, standing_merge=False, dod_rows=None):
    word = records["captain-word"]
    review = records["review"]
    # reviewed names the head whose reads stand for the live head; it differs only
    # when the carry-over proof below has shown the live head adds no unread change.
    read_head = reviewed or head
    at_word = not (review_only or plan or reviewed) and word is not None and word["head"] == head
    start = max(i for i, row in enumerate(rows) if row["kind"] == "captain-word") + 1 if at_word else 0
    fails = [i for i in range(start, len(rows)) if rows[i]["kind"] == "review"
             and rows[i]["head"] == read_head and rows[i]["verdict"] == "FAIL"]
    if at_word and not fails:
        return _accept_captain_word(home, task, base, head, pr, word, rows, dod_rows)
    head_review = next((row for row in reversed(rows)
                        if row["kind"] == "review" and row["head"] == read_head and not row.get("repair_lane")), None)
    # A read of the live head always speaks for it, so carry-over never overrides one.
    can_carry = (not at_word and not plan and not reviewed and review is not None and review["head"] != head
                 and not any(row["kind"] == "review" and row["head"] == head for row in rows))
    mismatch = (f"head mismatch: review names {review['head']}, live head is {head}; review the live head and record its PASS with fm-review-record.py review, then retry the merge"
                if review is not None else "")

    def carry():
        others = {row["head"] for row in rows if row["kind"] == "review" and row["head"] != review["head"]}
        refusal = carry_over_refusal(home, task, head, review["head"], base, others)
        if refusal:
            raise VerificationError(f"{mismatch} (no carry-over: {refusal})")
        try:
            basis, evidence = verify({**records, "captain-word": None}, rows, head, home, pr, task, base,
                                     review_only, reviewed=review["head"], standing_merge=standing_merge, dod_rows=dod_rows)
        except VerificationError as exc:
            raise VerificationError(f"{mismatch} (no carry-over: the reads at {review['head']} do not qualify: {exc})") from exc
        return basis, {**evidence, "carried_from": review["head"],
                       "facts": [*evidence.get("facts", []), CARRIED_FACT.format(head=review["head"])]}

    if not at_word and not plan:
        if review is None and review_only:
            raise VerificationError(f"no independent review record at live head {head}; --review-only requires a PASS recorded with fm-review-record.py review, and a captain-word is not a substitute")
        if review is None:
            raise VerificationError("review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge")
        if head_review is None:
            if not can_carry:
                cw_note = ("; --review-only requires recorded independent PASS coverage, and a captain-word is not a substitute"
                           if review_only and word is not None and word["head"] == head else "")
                raise VerificationError(f"{mismatch}{cw_note}")
            return carry()
    _, derived = derived_authors(home, pr, head, task, base)
    groups = {group: list(authors) for group, authors in derived.items()}
    derived_families = {a["family"] for authors in derived.values() for a in authors}

    def declared(group, authors):
        # A typed id takes a family from evidence only by exactly matching a
        # model derived for that same group; anything else is read from its id.
        known = {a["model"]: a["family"] for a in derived.get(group, [])}
        return [{"model": a["model"], "family": known[a["model"]] if a["model"] in known
                 else model(a["model"], "author_groups model")} for a in authors]

    def passes_at(window, target_head):
        return [row for row in window if row["kind"] == "review" and row["head"] == target_head
                and row["verdict"] == "PASS" and not row.get("repair_lane")]

    passes = passes_at(rows, read_head)
    # Typed groups can only add author constraints, never erase the derived ones.
    for row in passes:
        for group, authors in row["author_groups"].items():
            authors = declared(group, authors)
            if group == "all":
                extras = [a for a in authors if a["family"] not in derived_families]
                if extras:
                    groups.setdefault("declared:all", []).extend(extras)
            else:
                target = groups.setdefault(group, [])
                target.extend(a for a in authors if a not in target)
    env = f"FM_HOME={shlex.quote(str(home))} FM_STATE_OVERRIDE={shlex.quote(str(state_dir(home)))}"
    captain = shlex.join([str(BIN / "fm-review-record.py"), "captain-word", "--pr", pr, "--head", head,
                          "--words", "FRESH_CAPTAIN_WORDS"])
    captain_help = f"obtain a fresh explicit captain merge instruction for this PR at this exact head and record the captain's actual words (never fabricated ones) in place of FRESH_CAPTAIN_WORDS with: {env} {captain}"
    if review_only:
        captain_help = "--review-only requires recorded independent PASS coverage, and a captain-word is not a substitute"

    def review_command(reader, covered, source):
        models = {key: sorted({a["model"] for a in values}) for key, values in source.items()}
        return shlex.join([str(BIN / "fm-review-record.py"), "review", "--pr", pr, "--head", head,
                           "--verdict", "PASS", "--reader-model", reader,
                           "--author-groups", json.dumps(models, separators=(",", ":")),
                           "--covered-groups", json.dumps(covered),
                           "--loosens-deny-allow-list", "no", "--widens-guard", "no",
                           "--customer-data-billing-spend", "no", "--dod-grades-verified",
                           "--skill-receipt-sha256", "SKILL_RECEIPT_SHA256", "--report", "LOCAL_READER_REPORT"])

    ship_families = {a["family"] for a in groups.get("ship", [])}

    def unknown_need(later):
        two = f"{later}exact-head PASS reads of {'that' if later else 'this'} group from two different known reader families"
        return f"model family unknown needs {two}; obtain reads until both families count"

    def fail_scope(failed):
        named = failed.get("covered_groups", list(failed["author_groups"]))
        scope = {}
        if "all" in named:
            scope = {group: list(groups[group]) for group in sorted(groups)}
            named = list(failed["author_groups"])
        current = {a["model"] for values in groups.values() for a in values
                   if a["model"] != "unknown" or a["family"] == "unknown"}
        for name in named:
            if name != "all":
                scope.setdefault(name, list(groups.get(name, [])))
            for author in declared(name, failed["author_groups"].get(name, [])):
                homes = [name]
                if name == "all":
                    homes = [] if author["model"] in current else ["declared:all"]
                for home in homes:
                    owed = scope.setdefault(home, list(groups.get(home, [])))
                    if author not in owed:
                        owed.append(author)
        return scope

    unknown_outside = {}
    authoring_read = set()
    # Two or more known families in the derived evidence make a mixed PR; typed
    # declarations never make one.
    mixed = len(derived_families - {"unknown"}) >= 2
    mixed_note = (", or, because two or more known families built this PR, a reader of that family whose PASS read the whole PR (covered groups all, or every current group)"
                  if mixed else "")

    def reads_whole_pr(row):
        """Whether row read the whole PR: its covered groups are all, or name every current group."""
        named = row.get("covered_groups", list(row["author_groups"]))
        return "all" in named or set(groups) <= set(named)

    def with_facts(row):
        facts = []
        if authoring_read:
            facts.append(AUTHORING_FACT.format(families=",".join(sorted(authoring_read))))
        if row.get("carried_from"):
            facts.append(CARRIED_FACT.format(head=row["carried_from"]))
        return {**row, "facts": facts}

    def read_by(row, group, families):
        """The known reader family when row is a usable read of group, else None."""
        named = row.get("covered_groups", list(row["author_groups"]))
        key = group if group in row["author_groups"] else "all"
        declared_families = {a["family"] for a in declared(key, row["author_groups"].get(key, []))}
        reader = model(row["reader_model"], "reader_model")
        # An 'all' read is usable only when its typed evidence includes every
        # derived family; the old OpenAI-only declaration cannot hide Claude.
        required = derived_families | families if key == "all" else families
        usable = (group in named or "all" in named) and required <= declared_families and reader != "unknown"
        return reader if usable else None

    def uncovered(group, authors, reads):
        families = {a["family"] for a in authors}
        readers = set()
        # Readers whose usable read of this group was part of a read of the whole
        # PR; on a mixed PR only they may cover their own family.
        self_readers = set()
        for row in reads:
            reader = read_by(row, group, families)
            if reader is None:
                continue
            readers.add(reader)
            if mixed and reads_whole_pr(row):
                self_readers.add(reader)
        # Known authors retain different-family coverage, except that in a mixed
        # PR a whole-PR read by an authoring family covers that family too.
        # Unknown builders and other unknown groups retain the two-reader guarantee.
        authoring_read.update(f for f in families - {"unknown"} if not readers - {f} and f in self_readers)
        missing = sorted(f for f in families if (len(readers) < 2
                                                 if f == "unknown" else not readers - {f} and f not in self_readers))
        if "unknown" in missing:
            unknown_outside[group] = readers
        return missing

    # A FAIL stands until later exact-head PASS reads cover every group it read.
    for index in ([] if plan else fails):
        failed = rows[index]
        failed_head = failed["head"]
        scope = fail_scope(failed)
        for group, authors in scope.items():
            missing = uncovered(group, authors, passes_at(rows[index + 1:], failed_head))
            if not missing:
                continue
            _check_standing_fail_fixture(home, failed, pr, failed_head, dod_rows=dod_rows)
            reason = (f"verdict is FAIL at {'live head ' + head if failed_head == head else failed_head} (reader {failed['reader_model']}, report {failed['report']}); "
                      f"no later exact-head PASS covers group {group}, family {','.join(missing)}, that this FAIL read; ")
            if "unknown" in missing:
                raise VerificationError(f"{reason}{unknown_need('later ')}, set each read's actual trigger answers and local report, then record each with: {env} {review_command('SECOND_KNOWN_FAMILY_MODEL', [group], {**groups, group: authors})}; or {captain_help}")
            raise VerificationError(f"{reason}record later exact-head PASS reads of that group from readers outside each of its families{mixed_note} with: {env} {review_command('OUTSIDE_FAMILY_MODEL', [group], {**groups, group: authors})}; or {captain_help}")
    if at_word:
        return _accept_captain_word(home, task, base, head, pr, word, rows, dod_rows, extra_facts=with_facts(word).get("facts", ()))
    if plan:
        owed = []
        # The reader preference, best first: outside every author family, then outside every ship family.
        prefer = [sorted({a["family"] for authors in groups.values() for a in authors} - {"unknown"}),
                  sorted(ship_families - {"unknown"})]
        for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0])):
            missing = uncovered(group, authors, passes)
            if not missing:
                continue
            item = {"group": group, "families": missing}
            if "unknown" in missing and RECORDED_FAMILIES - {"unknown"} - unknown_outside[group]:
                item["reader_outside"] = sorted(unknown_outside[group])
            # A usable PASS by known reader family R that reads every group counts R in this group's readers,
            # and in a mixed PR also in self_readers, because it read the whole PR; uncovered() then covers
            # known family F unless R == F and the PR is not mixed.
            item["known_reader_outside"] = {f: [] if mixed else [f] for f in missing if f != "unknown"}
            item["prefer_outside"] = prefer
            owed.append(item)
        return "plan", {"groups": {group: [{"model": a["model"], "family": a["family"]} for a in authors]
                                  for group, authors in groups.items()}, "uncovered": owed}
    latest_head_review = next((row for row in reversed(rows)
                               if row["kind"] == "review" and row["head"] == read_head), None)
    newest_reader_row = latest_head_review if latest_head_review is not None else head_review
    unknown_reader = newest_reader_row is not None and model(newest_reader_row["reader_model"], "reader_model") == "unknown"
    for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0])):
        missing = uncovered(group, authors, passes)
        if not missing:
            continue
        reason = f"model family unknown for newest reader {newest_reader_row['reader_model']}; " if unknown_reader else ""
        if "unknown" in missing:
            raise VerificationError(f"{reason}uncovered commit group {group}, family {','.join(missing)}; {unknown_need('')}, set each read's actual trigger answers and local report, then record each with: {env} {review_command('SECOND_KNOWN_FAMILY_MODEL', [group], groups)}; or repair the author evidence so every author model has a known family, or {captain_help}")
        review_only_note = f"; {captain_help}" if review_only else ""
        raise VerificationError(f"{reason}uncovered commit group {group}, family {','.join(missing)}; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it{mixed_note}; obtain the named read, set its actual trigger answers and local report, then record it with: {env} {review_command('OUTSIDE_FAMILY_MODEL', [group], groups)}{review_only_note}")
    primary = {**head_review,
               "author_groups": {group: declared(group, authors)
                                 for group, authors in head_review["author_groups"].items()}}
    if unknown_reader:
        review_only_note = f"; {captain_help}" if review_only and word is not None and word["head"] == head else ""
        raise VerificationError(f"model family unknown for newest reader {newest_reader_row['reader_model']}; every group is covered by known-family reads, but the newest review must name a known reader family; obtain a reread from a known-family reader, set its actual trigger answers and local report, then record it with: {env} {review_command('KNOWN_FAMILY_MODEL', sorted(groups), groups)}{review_only_note}")
    if review_only and not standing_merge:
        trigger_rows = [row for row in (head_review, latest_head_review) if row is not None]
        yes = [trigger for trigger in TRIGGERS if any(row.get(trigger) == "yes" for row in trigger_rows)]
        if yes:
            raise VerificationError(f"{', '.join(yes)} is yes at live head {head}; --review-only requires an independent PASS with no escalation trigger, and a captain-word is not a substitute")
    # Readiness binds to the live head even on carry-over; the worker refreshes it per head.
    check_readiness_for_verify(home, task, base, head, {a["family"] for a in derived.get("ship", [])}, pr=pr)
    return "independent-review", with_facts(primary)


def verification_json(pr, head, basis, row):
    ev = {"schema": "fm-review-verification.v1", "ok": True, "basis": basis, "pr": pr, "head": head, "at": row["at"]}
    if basis == "captain-word":
        ev["words"] = row["words"]
    else:
        ev.update(reader_model=row["reader_model"], reader_family=model(row["reader_model"], "reader_model"),
                  author_groups={g: [{"model": a["model"], "family": a["family"]} for a in au] for g, au in row["author_groups"].items()},
                  report=row["report"])
        if isinstance(row.get("report_sha256"), str) and row["report_sha256"]: ev["report_sha256"] = row["report_sha256"]
        if row.get("carried_from"): ev["carried_from"] = row["carried_from"]
    if row.get("facts"): ev["facts"] = row["facts"]
    return ev


def failure_json(kind, message, code=None):
    return {"schema": "fm-review-verification.v1", "ok": False, "error": {"kind": kind, "message": message, **({"code": code} if code else {})}}


def _resolve_head_commit_at(home, args):
    wt = Path(args.worktree) if getattr(args, "worktree", "") else None
    if wt is None and getattr(args, "task", ""):
        _, meta = task_metadata(home, args.task)
        if meta.get("worktree"):
            wt = Path(meta["worktree"])
    if wt is None:
        return None
    raw_ct = git(wt, "show", "-s", "--format=%ct", args.head)
    try:
        return int(raw_ct.splitlines()[0].strip())
    except (ValueError, IndexError) as exc:
        raise UnavailableError(f"cannot parse commit timestamp for {args.head[:12]}") from exc


def _compact_args(command, pairs):
    for flags, kwargs in pairs:
        command.add_argument(*flags, **kwargs)


def commit_override_transaction(home, pr, args, row, slack_info, event_epoch, head_commit_at):
    pr_m = re.search(r"github\.com/([^/]+/[^/]+)/pull/\d+", pr)
    repo_slug = pr_m.group(1) if pr_m else pr

    def _pre_check(review_rows, dod_rows, reg_path):
        pr_rows = [r for r in review_rows if r.get("pr") == pr]
        prior_fail = validate_override_reason_for_word(pr_rows, pr, args.head, args.dod_id, args.override_reason)
        check_causal_replay_lock(pr_rows, review_rows, pr, args.head, slack_info, args.interactive_override)
        check_causal_timestamp_order(pr_rows, args.head, event_epoch, head_commit_at)
        if not args.override_reason:
            return {"fixture_bytes": None}
        report_path = prior_fail.get("report") or ""
        cand_diff = Path(report_path).parent / "pr.diff" if report_path else None
        diff_path = str(cand_diff) if cand_diff and cand_diff.is_file() and not cand_diff.is_symlink() else ""
        receipt_sha = str(prior_fail.get("skill_receipt_sha256") or "")
        if not re.fullmatch(r"[0-9a-fA-F]{64}", receipt_sha) and report_path:
            cand_rec = Path(report_path).parent / "session-record.jsonl"
            if cand_rec.is_file() and not cand_rec.is_symlink():
                receipt_sha = hashlib.sha256(cand_rec.read_bytes()).hexdigest()
        receipt_sha = receipt_sha.lower() if re.fullmatch(r"[0-9a-fA-F]{64}", receipt_sha) else ("0" * 64)
        override_reader = prior_fail.get("reader_model") or "unknown"
        tree_sha = (args.surface_tree_sha or prior_fail.get("surface_tree_sha") or "").lower()
        if not tree_sha and args.worktree:
            tree_sha = git(Path(args.worktree), "rev-parse", "--verify", f"{args.head}^{{tree}}").lower()
        created_iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(prior_fail["at"])))
        author_fams = sorted({model(a["model"], "author") for g in (prior_fail.get("author_groups") or {}).values()
                              for a in (g if isinstance(g, list) else []) if isinstance(a, dict)}) or ["unknown"]
        if args.dod_id:
            reg = dod_store.resolve_registered(dod_rows, args.dod_id, registry_path=reg_path)
            if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", tree_sha):
                raise RecordError("captain-word override with --dod-id requires exact Git tree SHA via --surface-tree-sha, --worktree, or prior review surface_tree_sha")
            c_info = {k: reg[k] for k in ("contract_path", "contract_sha256", "stage", "criteria_manifest")}
            fx_dod, dod_fn = args.dod_id, (lambda fx: _make_dod_row(reg, fx))
        else:
            c_info = {"contract_path": "", "contract_sha256": "", "stage": "implementation", "criteria_manifest": []}
            fx_dod, dod_fn = f"pr:{repo_slug}", None

        def _make_dod_row(reg, fx_path_str):
            rep_txt = Path(report_path).read_text(encoding="utf-8", errors="replace")[:8192] if report_path and Path(report_path).is_file() else ""
            drow = review_policy.prepare_assessed_outcome(
                schema_version=dod_store.SCHEMA_VERSION, reg=reg, dod_id=args.dod_id, verdict="FAIL",
                repo=repo_slug, commit_sha=args.head, base_sha="", surface_tree_sha=tree_sha,
                reader_model=override_reader, author_families=author_fams, isolated=False,
                skill_receipt_sha256=receipt_sha, round_num=1, criteria_grades={}, assumption_grades={},
                failure_fingerprints=sorted(set(re.findall(r"\bCV-(?:0[1-9]|1[0-5])\b", rep_txt))),
                pr_url=pr, v3_evidence_receipt_sha="", regression_fixture_path=fx_path_str,
                override_reason=args.override_reason, report_path=report_path)
            drow["assessed_at"] = created_iso
            return drow

        fx_bytes, _, fx_name = review_policy.build_fixture_payload(
            fx_dod, c_info, {"repo": repo_slug, "commit_sha": args.head, "surface_tree_sha": tree_sha, "pr_url": pr},
            "FAIL", override_reader, receipt_sha, override_reason=args.override_reason,
            report_path=report_path, diff_path=diff_path, created_at=created_iso)
        return {"fixture_bytes": fx_bytes, "fixture_name": fx_name, "dod_assessed_row": dod_fn}

    return dod_store.record_override_transaction(
        home, validate, _pre_check,
        lambda p, s: ({**row, "override_fixture_path": p, "override_fixture_sha256": s} if p else dict(row)),
        dod_id=args.dod_id, max_fixtures=args.max_fixtures, max_bytes=args.max_bytes, retention_days=args.retention_days)


def _build_parser():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("review", "captain-word", "latest", "verify", "plan", "check-slack-provenance"):
        cmd = commands.add_parser(name, description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
        cmd.add_argument("--pr", required=True)
        if name != "latest":
            cmd.add_argument("--head", required=True)
        if name in ("verify", "plan"):
            _compact_args(cmd, [(("--task",), {"required": True}), (("--base",), {"required": True})])
        if name == "review":
            _compact_args(cmd, [
                (("--covered-groups",), {}), (("--dod-grades-verified",), {"action": "store_true"}),
                (("--skill-receipt-sha256",), {}), (("--repair-lane",), {"action": "store_true"}),
                (("--dod-id",), {"default": ""}), (("--surface-tree-sha",), {"default": ""}), (("--override-reason",), {"default": ""}),
                (("--base",), {"default": ""}), (("--session-record",), {"default": ""}),
                *(((f"--{f}",), {"required": True}) for f in ("verdict", "reader-model", "author-groups", "report", *(t.replace("_", "-") for t in TRIGGERS))),
            ])
        elif name == "captain-word":
            _compact_args(cmd, [
                (("--words",), {"required": True}), (("--interactive-override",), {"action": "store_true"}),
                *((("--" + k,), {"default": ""}) for k in ("dod-id", "override-reason", "surface-tree-sha", "worktree", "task", "channel-evidence", "channel-ts", "channel-thread-ts")),
                *((("--" + k,), {"type": int, "default": None}) for k in ("at", "max-fixtures", "max-bytes", "retention-days")),
            ])
        elif name == "verify":
            _compact_args(cmd, [((f"--{f}",), {"action": "store_true"}) for f in ("taskless", "review-only", "standing-merge", "json")])
        elif name == "check-slack-provenance":
            cmd.add_argument("--json", action="store_true")
    return parser


def main():
    global TASKLESS_SUBJECT
    args = _build_parser().parse_args()
    emit_json = getattr(args, "json", False) or args.command == "plan"
    slack_info, event_epoch, head_commit_at = None, None, None
    try:
        home = task_home()
        if args.command in ("verify", "plan") and not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", args.base):
            raise RecordError("author evidence requires --base with the forge's exact full base commit SHA (40 or 64 hex)")
        if getattr(args, "taskless", False):
            record = task_record_path(home, args.task)
            if os.path.lexists(record):
                raise RecordError(f"--taskless needs an id with no task record, and {record} exists; verify {args.task} without --taskless")
            TASKLESS_SUBJECT = {"worktree": str(home), "model": "unknown"}
        pr, now_f = canonical_pr(args.pr), time.time()
        at_val = args.at if (args.command == "captain-word" and args.at is not None) else int(now_f)
        row = {"schema": "fm-review-record.v1", "kind": args.command, "pr": pr, "at": at_val}
        if args.command == "review":
            reject_review_override_reason(args.override_reason)
            try:
                groups = json.loads(args.author_groups)
            except ValueError as exc:
                raise RecordError("author_groups must be a JSON object of commit groups and model lists") from exc
            if isinstance(groups, dict):
                groups = {g: [modelled(a, "author_groups model") for a in au] if isinstance(au, list) else au for g, au in groups.items()}
            row.update(head=args.head, verdict=args.verdict, reader_model=args.reader_model,
                       reader_family=model(args.reader_model, "reader_model"), author_groups=groups, report=args.report, **{t: getattr(args, t) for t in TRIGGERS})
            if args.covered_groups:
                try:
                    row["covered_groups"] = json.loads(args.covered_groups)
                except ValueError as exc:
                    raise RecordError("covered_groups must be a JSON list of commit groups read") from exc
            if args.skill_receipt_sha256 is not None:
                if not re.fullmatch(r"[0-9a-fA-F]{64}", args.skill_receipt_sha256):
                    raise RecordError("skill_receipt_sha256 must be a 64-hex sha256 digest")
                row["skill_receipt_sha256"] = args.skill_receipt_sha256.lower()
            if args.dod_id:
                row["dod_id"] = args.dod_id
            if args.surface_tree_sha:
                if not re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}", args.surface_tree_sha):
                    raise RecordError("surface_tree_sha must be a 40- or 64-hex Git tree SHA")
                row["surface_tree_sha"] = args.surface_tree_sha.lower()
            if args.base:
                if not re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}", args.base):
                    raise RecordError("base must be a 40- or 64-hex commit SHA")
                row["base_sha"] = args.base.lower()
            if args.session_record:
                row["session_record_path"] = args.session_record
            if args.verdict == "PASS":
                if args.repair_lane:
                    row["repair_lane"] = True
                elif not args.dod_grades_verified or "skill_receipt_sha256" not in row:
                    need = "--dod-grades-verified" if not args.dod_grades_verified else "--skill-receipt-sha256 with a 64-hex sha256 digest"
                    raise RecordError(f"PASS review requires {need} (or --repair-lane for a gate-removal PR)")
                else:
                    row["dod_grades_verified"] = True
            validate(row)
            row.setdefault("covered_groups", list(groups))
            if any(g != "all" and g not in groups for g in row["covered_groups"]):
                raise RecordError("covered_groups must name author groups or all")
            row["report_sha256"] = report_digest(args.report, args.verdict, args.head)
        elif args.command == "captain-word":
            row.update(head=args.head, words=args.words)
            if args.dod_id:
                row["dod_id"] = args.dod_id
            if args.override_reason:
                row["override_reason"] = args.override_reason
            if args.surface_tree_sha:
                if not re.fullmatch(r"[0-9a-fA-F]{40}|[0-9a-fA-F]{64}", args.surface_tree_sha):
                    raise RecordError("surface_tree_sha must be a 40- or 64-hex Git tree SHA")
                row["surface_tree_sha"] = args.surface_tree_sha.lower()
            validate(row)
            st = state_dir(home); refuse_away(st); verify_unattended_quiet(st)
            reject_worker_task_env(); reject_non_main_actor(); reject_seatbelt_sandbox()
            verify_interactive_tty_host(args.interactive_override, args.channel_evidence)
            if args.dod_id and not args.override_reason:
                raise RecordError("captain-word with --dod-id requires a non-empty --override-reason")
            if args.channel_evidence:
                slack_info = verify_slack_channel_evidence(st, args.channel_evidence, args.channel_ts, args.channel_thread_ts)
                verify_slack_message_binding(slack_info, pr, args.head, args.override_reason)
                event_epoch = slack_info["event_epoch"]
                row.update(at=int(event_epoch), event_ts=event_epoch, provenance="slack", channel_event_key=slack_info["channel_event_key"])
            else:
                event_epoch = float(args.at) if args.at is not None else now_f
                row.update(at=int(event_epoch), event_ts=event_epoch, provenance="interactive")
            head_commit_at = _resolve_head_commit_at(home, args)
    except UnavailableError as exc:
        print(json.dumps(failure_json("unavailable", str(exc)), separators=(",", ":")) if emit_json else f"error: {exc}")
        return 1
    except RecordError as exc:
        print(json.dumps(failure_json("invalid-input", str(exc)), separators=(",", ":")) if emit_json else f"error: {exc}")
        return 2
    try:
        if args.command == "captain-word":
            commit_override_transaction(home, pr, args, row, slack_info, event_epoch, head_commit_at)
            print("recorded: captain-word"); return 0
        if args.command == "check-slack-provenance":
            info = check_slack_provenance(home, pr, args.head)
            print(json.dumps(info, separators=(",", ":")) if emit_json else f"slack-provenance: ok ({info['channel_event_key']})")
            return 0
        write = args.command == "review"
        with ledger(write, home) as fd:
            records, rows = newest(fd, pr)
            if write:
                data = (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii")
                if os.write(fd, data) != len(data):
                    raise UnavailableError("partial review record append; preserve history for reconciliation before retrying")
                os.fsync(fd); print(f"recorded: {args.command}")
            elif args.command == "latest":
                print(json.dumps(records, separators=(",", ":")))
            elif args.command == "plan":
                _, evidence = verify(records, rows, args.head, home, pr, args.task, args.base, plan=True)
                print(json.dumps({"schema": "fm-review-plan.v1", "ok": True, "pr": pr, "head": args.head, **evidence}, separators=(",", ":")))
            else:
                basis, evidence = verify(records, rows, args.head, home, pr, args.task, args.base, args.review_only, standing_merge=args.standing_merge)
                if emit_json:
                    print(json.dumps(verification_json(pr, args.head, basis, evidence), separators=(",", ":")))
                else:
                    print(f"review: {'PASS' if basis == 'independent-review' else basis}")
                    for fact in evidence.get("facts", []):
                        print(f"review: {fact}")
    except VerificationError as exc:
        print(json.dumps(failure_json("not-qualified", str(exc), exc.code), separators=(",", ":")) if emit_json else f"error: {exc}; inspect review-records.jsonl in the PR task home before retrying")
        return 1
    except UnavailableError as exc:
        print(json.dumps(failure_json("unavailable", str(exc)), separators=(",", ":")) if emit_json else f"error: {exc}; inspect review-records.jsonl in the PR task home before retrying")
        return 1
    except dod_store.RegistryError as exc:
        kind = "invalid-input" if exc.exit_code == 2 else "unavailable"
        print(json.dumps(failure_json(kind, str(exc), exc.code), separators=(",", ":")) if emit_json else f"error: {exc}")
        return exc.exit_code
    except RecordError as exc:
        print(json.dumps(failure_json("invalid-input", str(exc)), separators=(",", ":")) if emit_json else f"error: {exc}")
        return 2
    except OSError as exc:
        print(json.dumps(failure_json("unavailable", str(exc)), separators=(",", ":")) if emit_json else f"error: {exc}; inspect review-records.jsonl in the PR task home before retrying")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
