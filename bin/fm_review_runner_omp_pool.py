#!/usr/bin/env python3
"""WAL-safe omp codex pool snapshot/isolation, Antigravity selector guard, and 400 error classifier."""

import json
import os
from pathlib import Path
import re
import sqlite3
import stat

import fm_review_staging as review_staging

Refused = review_staging.Refused
remove = review_staging.remove

_EFFORT_SUFFIX_RE = re.compile(r":(?:off|minimal|low|medium|high|xhigh|max|auto)$", re.IGNORECASE)
_ANTIGRAVITY_SEG_RE = re.compile(r"^(?:gemini|antigravity)(?:$|[0-9._-])")
_ANTIGRAVITY_PROVIDERS = frozenset({
    "google", "google-antigravity", "google-gemini-cli", "google-vertex",
    "google-ai-studio", "antigravity", "gemini",
})
_ANTIGRAVITY_PREFIXES = ("google-", "antigravity-", "gemini-")
_STALE_RUN_DIR_RE = re.compile(r"^fm-review(?:-dod)?-p([1-9][0-9]*)-[A-Za-z0-9._-]+$")
_REQUIRED_AUTH_COLUMNS = frozenset({
    "id", "provider", "credential_type", "data", "disabled_cause",
    "identity_key", "created_at", "updated_at", "salt",
})
_REDACT_ID_RE = re.compile(
    r'("(?:request_id|trace_id|correlation_id|cf_ray)"\s*:\s*"[^"]*"|\b(?:request_id|trace_id|correlation_id|cf_ray)\s*[=:]\s*[A-Za-z0-9_.-]+)',
    re.IGNORECASE,
)
_HTTP_PREFIX_STATUS_RE = re.compile(
    r"(?:\bHTTP(?:/[\d.]+)?\s+|\bstatus(?:Code)?\s*[:=]\s*|\bCodex\s+(?:API\s+)?error\s*\(\s*)(\d{3})\b",
    re.IGNORECASE,
)
_STANDALONE_STATUS_RE = re.compile(r"(?:^|[\s:(])(401|403|404|429|5\d\d)(?:$|[\s:),])", re.MULTILINE)
_STANDALONE_400_RE = re.compile(r"(?:^|[\s:(])400(?:$|[\s:),])", re.MULTILINE)
_CODE_KV_RE = re.compile(r'\bcode\s*[:=]\s*["\']?([A-Za-z0-9._-]+)["\']?', re.IGNORECASE)
_CHATGPT_UNSUPPORTED_RE = re.compile(
    r"\bThe\s+['\"`]?[^'\"`\r\n]+['\"`]?\s+model is not supported when using Codex with a ChatGPT account\b",
    re.IGNORECASE,
)
_MODEL_UNAVAILABLE_400_RE = re.compile(
    r"(?:the\s+)?model\s+[^\r\n]*?(?:does not exist|is not supported|do not have access)",
    re.IGNORECASE,
)
_HARD_STOP_ERROR_TOKENS = (
    "insufficient_quota", "usage_limit_reached", "rate_limit_exceeded", "rate_limit",
    "invalid_api_key", "unauthorized", "forbidden", "permission_denied", "context_length_exceeded",
)


def is_antigravity_or_gemini_model(model):
    """Return True when normalized selector routes to Antigravity or Gemini (matches fm_omp_antigravity_gemini_check)."""
    norm = str(model or "").strip()
    norm = _EFFORT_SUFFIX_RE.sub("", norm).strip().lower()
    if not norm or norm == "default":
        return False
    if "/" in norm:
        provider, tail = (part.strip() for part in norm.split("/", 1))
        if provider in _ANTIGRAVITY_PROVIDERS or provider.startswith(_ANTIGRAVITY_PREFIXES):
            return True
        return any(_ANTIGRAVITY_SEG_RE.match(seg.strip()) for seg in tail.split("/"))
    return bool(_ANTIGRAVITY_SEG_RE.match(norm))


def _cleanup_stale_runner_dirs(root):
    """Reap dead-PID temporary runner dirs owned by current UID without following symlinks."""
    my_uid = os.getuid()
    my_pid = os.getpid()
    try:
        entries = list(os.scandir(root))
    except OSError:
        return
    for entry in entries:
        match = _STALE_RUN_DIR_RE.match(entry.name)
        if not match:
            continue
        try:
            st = os.lstat(entry.path)
        except OSError:
            continue
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != my_uid:
            continue
        pid = int(match.group(1))
        if pid == my_pid:
            continue
        try:
            os.kill(pid, 0)
            alive = True
        except ProcessLookupError:
            alive = False
        except PermissionError:
            alive = True
        if not alive:
            remove(entry.path)


def validate_omp_profile_name(profile):
    """Reject traversal, separators, NUL, or control bytes in OMP_PROFILE/PI_PROFILE."""
    text = str(profile or "")
    if not text.strip() or "/" in text or "\\" in text or ".." in text or "\x00" in text:
        raise Refused("error: invalid OMP_PROFILE/PI_PROFILE name")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in text):
        raise Refused("error: invalid control character in OMP_PROFILE/PI_PROFILE name")


def resolve_omp_codex_pool_store(env=None):
    """Resolve active agent.db path honoring OMP_PROFILE/PI_PROFILE > PI_CODING_AGENT_DIR > default HOME."""
    env_map = os.environ if env is None else env
    home_dir = Path(env_map.get("HOME") or Path.home())
    prof = env_map.get("OMP_PROFILE") or env_map.get("PI_PROFILE") or ""
    if prof:
        validate_omp_profile_name(prof)
        db_path = home_dir / ".omp" / "profiles" / prof / "agent" / "agent.db"
    elif (agent_dir := (env_map.get("PI_CODING_AGENT_DIR") or "").strip()):
        db_path = Path(agent_dir) / "agent.db"
    else:
        db_path = home_dir / ".omp" / "agent" / "agent.db"
    if not os.path.lexists(str(db_path)):
        if os.path.lexists(str(db_path) + "-wal"):
            raise Refused(f"orphaned WAL file present without database at {db_path}")
        return None
    return db_path


def snapshot_file_readonly(src_path, dest_path):
    """Byte-copy a regular non-symlink file via O_RDONLY|O_NOFOLLOW into dest_path (0o600)."""
    no_follow = getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(src_path), os.O_RDONLY | no_follow)
    except OSError as exc:
        raise Refused(f"cannot open {src_path} read-only without symlinks: {exc}") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise Refused(f"{src_path} is not a regular file")
        out_fd = os.open(str(dest_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.chmod(dest_path, 0o600)
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                os.write(out_fd, chunk)
        finally:
            os.close(out_fd)
        return (st.st_size, st.st_mtime_ns, st.st_ino)
    except OSError as exc:
        raise Refused(f"cannot copy {src_path} into snapshot: {exc}") from exc
    finally:
        os.close(fd)


def snapshot_wal_store_pair(db_path, snap_dir, snapshot_fn=None):
    """Snapshot agent.db and optional -wal with bounded (0, 1) pre/post stat consistency check."""
    snap_copy = snapshot_fn or snapshot_file_readonly
    snap_dir = Path(snap_dir)
    snap_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(snap_dir, 0o700)
    wal_src = Path(str(db_path) + "-wal")
    snap_db = snap_dir / "agent.db"
    snap_wal = snap_dir / "agent.db-wal"

    def _lstat_sig(path):
        try:
            st = os.lstat(str(path))
        except OSError as exc:
            raise Refused(f"cannot stat {path}: {exc}") from exc
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise Refused(f"{path} must be a regular non-symlink file")
        return (st.st_size, st.st_mtime_ns, st.st_ino)

    for _pass in (0, 1):
        db_pre = _lstat_sig(db_path)
        had_wal = os.path.lexists(str(wal_src))
        wal_pre = _lstat_sig(wal_src) if had_wal else None
        snap_copy(db_path, snap_db)
        if had_wal:
            snap_copy(wal_src, snap_wal)
        else:
            snap_wal.unlink(missing_ok=True)
        db_post = _lstat_sig(db_path)
        has_wal_post = os.path.lexists(str(wal_src))
        wal_post = _lstat_sig(wal_src) if has_wal_post else None
        if db_pre == db_post and had_wal == has_wal_post and wal_pre == wal_post:
            return snap_db
        snap_db.unlink(missing_ok=True)
        snap_wal.unlink(missing_ok=True)
    raise Refused(f"concurrent WAL mutation prevented consistent snapshot of {db_path}")


def query_active_codex_rows(snap_db_path):
    """Query strictly active openai-codex rows from the throwaway snapshot DB."""
    conn = None
    try:
        conn = sqlite3.connect(str(snap_db_path))
        qcheck = conn.execute("PRAGMA quick_check(1)").fetchone()
        if not qcheck or qcheck[0] != "ok":
            raise Refused("snapshot database failed integrity quick_check")
        cols = {row[1] for row in conn.execute("PRAGMA table_info(auth_credentials)").fetchall()}
        if not _REQUIRED_AUTH_COLUMNS.issubset(cols):
            raise Refused("snapshot database lacks required auth_credentials columns")
        cur = conn.execute(
            "SELECT id, provider, credential_type, data, disabled_cause, "
            "identity_key, created_at, updated_at, salt "
            "FROM auth_credentials "
            "WHERE provider = 'openai-codex' AND disabled_cause IS NULL "
            "ORDER BY id ASC"
        )
        rows = cur.fetchall()
    except sqlite3.DatabaseError as exc:
        raise Refused(f"unreadable or corrupt omp credential store snapshot: {exc}") from exc
    finally:
        if conn is not None:
            conn.close()
    return [
        {
            "id": r[0], "provider": r[1], "credential_type": r[2], "data": r[3],
            "disabled_cause": r[4], "identity_key": r[5], "created_at": r[6],
            "updated_at": r[7], "salt": r[8],
        }
        for r in rows
    ]


def read_codex_pool_credentials(db_path, snap_dir, snapshot_pair_fn=None, query_fn=None):
    """Snapshot db_path read-only, validate schema, and deduplicate distinct active openai-codex rows."""
    snap_db = (snapshot_pair_fn or snapshot_wal_store_pair)(db_path, snap_dir)
    rows = (query_fn or query_active_codex_rows)(snap_db)
    seen_keys = set()
    creds = []
    for row in rows:
        raw_key = row.get("identity_key")
        dedup_key = raw_key.strip() if isinstance(raw_key, str) and raw_key.strip() else f"row:{row['id']}"
        if dedup_key in seen_keys:
            continue
        seen_keys.add(dedup_key)
        creds.append(row)
    if not creds:
        raise Refused(f"no active openai-codex credentials found in {db_path}")
    return creds


def stage_isolated_codex_agent_dir(attempt_dir, cred):
    """Create 0o700 attempt/agent with a 0o600 single-row agent.db and return (agent_dir, env_overrides)."""
    agent_dir = Path(attempt_dir) / "agent"
    agent_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(agent_dir, 0o700)
    db_dest = agent_dir / "agent.db"
    conn = sqlite3.connect(str(db_dest))
    try:
        conn.executescript(
            """
            CREATE TABLE auth_schema_version (id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL);
            INSERT INTO auth_schema_version (id, version) VALUES (1, 9);
            CREATE TABLE schema_version (version INTEGER NOT NULL);
            INSERT INTO schema_version (version) VALUES (8);
            CREATE TABLE auth_change_revision (id INTEGER PRIMARY KEY CHECK (id = 1), revision INTEGER NOT NULL);
            INSERT INTO auth_change_revision (id, revision) VALUES (1, 0);
            CREATE TABLE auth_credentials (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                provider TEXT NOT NULL,
                credential_type TEXT NOT NULL,
                data TEXT NOT NULL,
                disabled_cause TEXT DEFAULT NULL,
                identity_key TEXT DEFAULT NULL,
                created_at INTEGER NOT NULL DEFAULT (unixepoch()),
                updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
                salt BLOB
            );
            CREATE TABLE auth_credential_blocks (
                credential_id INTEGER NOT NULL,
                model_key TEXT NOT NULL,
                reason TEXT NOT NULL,
                blocked_at INTEGER NOT NULL,
                expires_at INTEGER,
                PRIMARY KEY (credential_id, model_key)
            );
            CREATE TABLE cache (key TEXT PRIMARY KEY, value TEXT, updated_at INTEGER);
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE model_usage (model TEXT PRIMARY KEY, count INTEGER DEFAULT 0, updated_at INTEGER);
            """
        )
        conn.execute(
            "INSERT INTO auth_credentials "
            "(id, provider, credential_type, data, disabled_cause, identity_key, created_at, updated_at, salt) "
            "VALUES (1, ?, ?, ?, NULL, ?, ?, ?, ?)",
            (
                cred["provider"], cred["credential_type"], cred["data"],
                cred.get("identity_key"), cred["created_at"], cred["updated_at"], cred["salt"],
            ),
        )
        conn.commit()
    finally:
        conn.close()
    os.chmod(db_dest, 0o600)
    return agent_dir, {"PI_CODING_AGENT_DIR": str(agent_dir)}


def _extract_structured_error_meta(output, entries):
    """Extract structured HTTP statuses and error codes BEFORE flat text fallback, ignoring request/trace IDs."""
    statuses = []
    codes = []
    texts = []

    def _add_status(val):
        if isinstance(val, int) and not isinstance(val, bool) and 100 <= val <= 599:
            statuses.append(val)

    def _inspect_json_obj(obj):
        if not isinstance(obj, dict):
            return
        _add_status(obj.get("status"))
        _add_status(obj.get("statusCode"))
        _add_status(obj.get("errorStatus"))
        err = obj.get("error")
        if isinstance(err, dict):
            _add_status(err.get("status"))
            _add_status(err.get("statusCode"))
            if isinstance(err.get("code"), str) and err["code"].strip():
                codes.append(err["code"].strip())
            if isinstance(err.get("message"), str) and err["message"].strip():
                texts.append(err["message"])
        elif isinstance(err, str) and err.strip():
            texts.append(err)
        if isinstance(obj.get("code"), str) and obj["code"].strip():
            codes.append(obj["code"].strip())
        if isinstance(obj.get("errorCode"), str) and obj["errorCode"].strip():
            codes.append(obj["errorCode"].strip())
        for fld in ("detail", "message", "errorMessage"):
            if isinstance(obj.get(fld), str) and obj[fld].strip():
                texts.append(obj[fld])

    def _scan_text_line(raw_line):
        if not raw_line:
            return
        stripped = raw_line.strip()
        redacted = _REDACT_ID_RE.sub("", stripped)
        texts.append(redacted)
        parsed = False
        brace = stripped.find("{")
        if brace >= 0:
            try:
                obj = json.loads(stripped[brace:])
                if isinstance(obj, dict):
                    _inspect_json_obj(obj)
                    parsed = True
            except ValueError:
                pass
        if not parsed:
            for m in _HTTP_PREFIX_STATUS_RE.finditer(redacted):
                _add_status(int(m.group(1)))
            for m in _CODE_KV_RE.finditer(redacted):
                codes.append(m.group(1))
        elif brace > 0:
            prefix = _REDACT_ID_RE.sub("", stripped[:brace])
            for m in _HTTP_PREFIX_STATUS_RE.finditer(prefix):
                _add_status(int(m.group(1)))
            for m in _STANDALONE_STATUS_RE.finditer(prefix):
                _add_status(int(m.group(1)))
            if _STANDALONE_400_RE.search(prefix):
                _add_status(400)

    for entry in (entries or ()):
        if not isinstance(entry, dict):
            continue
        msg = entry.get("message") if isinstance(entry.get("message"), dict) else entry
        is_err = (
            msg.get("stopReason") == "error"
            or entry.get("stopReason") == "error"
            or bool(msg.get("errorMessage"))
            or bool(entry.get("errorMessage"))
        )
        if not is_err:
            continue
        _inspect_json_obj(entry)
        if msg is not entry:
            _inspect_json_obj(msg)
        for cand in (msg.get("errorMessage"), entry.get("errorMessage")):
            if isinstance(cand, str) and cand.strip():
                for line in cand.splitlines():
                    _scan_text_line(line)

    for line in str(output or "").splitlines():
        _scan_text_line(line)

    return {"statuses": statuses, "codes": codes, "texts": texts}


def is_codex_model_not_found_error(rc, output, entries):
    """Return True strictly for retry-eligible 400 model_not_found / Codex ChatGPT unsupported-model errors."""
    if rc == 0 or rc == 124:
        return False
    meta = _extract_structured_error_meta(output, entries)
    statuses = meta["statuses"]
    codes = [c.lower() for c in meta["codes"]]
    joined = "\n".join(meta["texts"])

    if any(s != 400 for s in statuses):
        return False
    if _STANDALONE_STATUS_RE.search(joined) and 400 not in statuses and not _STANDALONE_400_RE.search(joined):
        return False
    low_joined = joined.lower()
    if any(tok in low_joined for tok in _HARD_STOP_ERROR_TOKENS):
        return False
    if codes and "model_not_found" not in codes:
        if _CHATGPT_UNSUPPORTED_RE.search(joined):
            return True
        return False
    if _CHATGPT_UNSUPPORTED_RE.search(joined):
        return True
    has_400 = (400 in statuses) or bool(_STANDALONE_400_RE.search(joined))
    if not has_400:
        return False
    return (
        ("model_not_found" in codes)
        or bool(re.search(r"\bmodel_not_found\b", joined, re.IGNORECASE))
        or bool(_MODEL_UNAVAILABLE_400_RE.search(joined))
    )
