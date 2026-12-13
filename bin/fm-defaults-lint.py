#!/usr/bin/env python3
"""fm-defaults-lint.py - block guessed operational defaults in diffs.

Enforces two owner rules. Agent-set defaults that stop work, cap
retries/rounds/concurrency, set back-offs, or gate flows behind opt-in defaults
are void until the owner rules (data/captain.md, 2026-12-06). Time limits come
from measurement, not from a sign-off (data/captain-shared.md, 2026-10-22).

Runs in diff-ratchet mode against --base (the merge-base) so existing legacy
lines do not explode while EVERY added or modified default line must pass one
of these, first match decides:
  1. an inline exception comment on the same or preceding line whose expiry date
     has not passed:
     defaults-lint: allow reason=<...> expires=<YYYY-MM-DD> approved-by=<human>
  2. an owner-set or owner-approved entry (file, name, normalized value)
     in docs/defaults/registry.json with non-empty owner_quote and ISO date
  3. for a time limit the owner has not ruled on, a measurement that supports
     it, on the same or preceding line:
     measured: value=15 date=<YYYY-MM-DD> host=<host> margin=3 samples=1800
               max=4.98 stopped=0 runaway=<what the limit stops>   (one line)

A time limit is a workflow timeout-minutes, or a name with the word TIMEOUT or
DEADLINE and no other sensitive word except a time unit. Anything else,
including a name that mixes in CEILING, RETRY or MAX, stays with the owner.
bin/fm-duration.py owns the value/date/host/margin note and the fewest samples
that count; this lint adds:
  samples  runs measured
  max      the slowest sampled run that completed, in the value's unit
  stopped  sampled runs that any limit cut off. It must be 0: cut-off runs hide
           how long real work takes
  runaway  what the limit stops
The value must be at least margin x max. A limit that real runs reach stops work
that is still making progress, so it needs progress detection
(bin/fm-duration.py run) or the owner's word, not a number.

A measurement never replaces a value the owner ruled on: rulings are read from
the working tree and from --base, so deleting an entry does not open route 3.

Also validates docs/defaults/registry.json itself for schema integrity.

Usage:
  fm-defaults-lint.py [--root DIR] [--base REF] [--registry PATH]
                      [--today YYYY-MM-DD] [--json]

Exit: 0 clean; 1 unratified or unmeasured default, unreadable evidence or
invalid registry; 2 usage/git error.
"""
import argparse
import collections
import datetime
import functools
import importlib.util
import json
import os
import re
import subprocess
import sys
from fractions import Fraction

RUNTIME_PREFIXES = ("bin/", ".github/workflows/")
RUNTIME_EXACT = {".no-mistakes.yaml"}
CODE_EXTS = {".sh", ".bash", ".py", ".ts", ".js", ".mjs", ".yml", ".yaml", ".pl"}

PY_ENV_GET = re.compile(
    r"""(?:os\.environ\.get|os\.getenv|positive_override)\(\s*['"]([A-Z][A-Z0-9_]+)['"]\s*,\s*([^,\)]+)"""
)
SH_VAR_DEFAULT = re.compile(r"\$\{([A-Z][A-Z0-9_]+):-([^}]+)\}")
CONST_ASSIGN = re.compile(
    r"^\s*(?:export\s+|readonly\s+|local\s+)?([A-Z][A-Z0-9_]{2,})\s*=\s*(.+?)\s*$"
)
YAML_TIMEOUT = re.compile(r"^\s*timeout-minutes\s*:\s*([0-9]+)\b")
YAML_NM_KNOB = re.compile(
    r"^\s*(protected_paths|max_rounds|rerun_transient|ci_timeout|max_changed_lines)\s*:\s*(.*)$"
)
ARITH_EXPR = re.compile(r"^[0-9]+(?:\s*[*+-]\s*[0-9]+)*$")
GROUPED_DIGITS = r"[0-9]+(?:_[0-9]+)*"
GROUPED_NUMBER = rf"(?:{GROUPED_DIGITS}(?:\.(?:{GROUPED_DIGITS})?)?|\.{GROUPED_DIGITS})(?:[eE][+-]?{GROUPED_DIGITS})?"
GROUPED_EXPR = re.compile(rf"{GROUPED_NUMBER}(?:\s*[*+-]\s*{GROUPED_NUMBER})*")
ALLOW_INLINE = re.compile(
    r"defaults-lint:\s*allow\s+reason=(\S+.*?)\s+expires=(\d{4}-\d{2}-\d{2})\s+approved-by=([A-Za-z0-9._-]+)"
)
YAML_TOP_KEY = re.compile(r"^([A-Za-z0-9_-]+)\s*:")
YAML_JOB_KEY = re.compile(r"^  ([A-Za-z0-9_-]+)\s*:")
YAML_JOB_PROP = re.compile(r"^    ([A-Za-z0-9_-]+)\s*:")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
REGISTRY_REL = "docs/defaults/registry.json"
# The one vocabulary of default names. A name's words are its upper-cased parts
# split on "_", plus any two adjacent parts that join into a listed word
# (IN_FLIGHT reads as INFLIGHT). Both questions read only this table:
#   - a name is a default to judge when it has a time, unit or owner word;
#   - such a name is a time limit when its head, the last part once trailing
#     units are set aside, is a time word, and it has no owner or qualifier word.
# The head rule is positive: any other last word, listed or not (BACKOFFS,
# RECONNECTS, CONNECT), means the name does not declare a time limit; a word
# before the head names what is bounded (HTTP_CONNECT_TIMEOUT, FM_MINING_TIMEOUT).
# Time, unit and trailer words match exactly. Owner and qualifier words also match
# in their plural (word_kind), so BACKOFFS and RETRIES read as BACKOFF and RETRY.
# owner: a cap, count, pace or bound that names such a default on its own in bin/.
# qualifier: a count, size or pace word that also names things that are not
#   defaults (SLOT_DEFAULT, WORKER_LOCK_HELD, ATTEMPT_CAPTURE), so it does not make
#   a name a default but keeps a TIMEOUT name with the owner.
# trailer: a time unit or DEFAULT that may follow the head (MINS is minutes, never
#   MIN plus S); it makes no name a default.
NAME_WORDS = {
    **dict.fromkeys(("TIMEOUT", "DEADLINE"), "time"),
    **dict.fromkeys(("SECS", "SECONDS", "MINUTES"), "unit"),
    **dict.fromkeys((
        "S", "SEC", "SECOND", "MS", "MSEC", "MSECS", "MILLIS", "MILLISECOND", "MILLISECONDS",
        "US", "USEC", "USECS", "MICROS", "MICROSECOND", "MICROSECONDS",
        "NS", "NSEC", "NSECS", "NANOS", "NANOSECOND", "NANOSECONDS",
        "MINS", "MINUTE", "HOUR", "HOURS", "DAY", "DAYS", "WEEK", "WEEKS", "DEFAULT",
    ), "trailer"),
    **dict.fromkeys((
        "MAX", "MAXIMUM", "MIN", "MINIMUM", "LIMIT", "CAP", "CEILING", "FLOOR", "RETRY", "ATTEMPTS",
        "TRIES", "BACKOFF", "INTERVAL", "SLOTS", "ROUND", "BUDGET", "CONCURRENCY", "INFLIGHT",
        "WORKERS", "TTL", "THRESHOLD", "PROTECTED",
    ), "owner"),
    **dict.fromkeys((
        "ATTEMPT", "TRY", "SLOT", "WORKER", "CONCURRENT", "PARALLEL", "PARALLELISM", "COUNT",
        "TIMES", "NUM", "N", "COOLDOWN", "POLL", "DELAY", "GRACE", "WAIT", "SLEEP", "PAUSE",
        "AGE", "BYTES", "LINES", "SIZE",
    ), "qualifier"),
}
PLURALS = (("IES", "Y"), ("ES", ""), ("S", ""))
PLAIN_DECIMAL = re.compile(r"[0-9]+(?:\.[0-9]+)?")
WHOLE_NUMBER = re.compile(r"[0-9]+")
NOTE_FIELD = re.compile(r"([a-z]+)=(\S+)")  # a whole token: max=1,5 is malformed, never 1
USE_PROGRESS = (
    "a limit that real runs reach stops work still making progress; "
    "use progress detection (bin/fm-duration.py run) instead"
)


def plain_number(text):
    """text without digit separators (10_000 is 10000) when all of it is numbers joined
    by * + or -; any other text, a malformed number included, is returned as written."""
    return text.replace("_", "") if GROUPED_EXPR.fullmatch(text) else text


def normalize_value(raw, grouped=False):
    """The value raw stands for. grouped: the language reads 10_000 as a number here."""
    text = (raw or "").strip()
    text = re.split(r"\s+#", text, maxsplit=1)[0].strip()
    text = text.rstrip(",;)")
    if (len(text) >= 2) and ((text[0] == text[-1]) and text[0] in ("'", '"')):
        text = text[1:-1].strip()
    if grouped:
        text = plain_number(text)
    if ARITH_EXPR.match(text):
        try:
            # Safe arithmetic over integers and * + - only (validated by ARITH_EXPR).
            return str(eval(text, {"__builtins__": {}}, {}))
        except Exception:
            return text
    return text


DEFAULT_KINDS = frozenset({"time", "unit", "owner"})


def word_kind(word):
    """A word's kind: an exact entry first, else the owner or qualifier word it is the plural of."""
    if word in NAME_WORDS:
        return NAME_WORDS[word]
    for end, stem_end in PLURALS:
        if len(word) > len(end) and word.endswith(end):
            stem = word[: -len(end)] + stem_end
            if NAME_WORDS.get(stem) in ("owner", "qualifier"):
                return NAME_WORDS[stem]
    return None


def word_kinds(name):
    parts = name.upper().split("_")
    words = parts + [a + b for a, b in zip(parts, parts[1:])]
    return {kind for kind in map(word_kind, words) if kind}


def is_default_name(name):
    return bool(word_kinds(name) & DEFAULT_KINDS)


def is_time_limit(rel, name):
    """A default its name declares as a time limit; every ambiguous name is not one."""
    if name == "timeout-minutes":
        return rel.startswith(".github/workflows/")
    if not name.isupper() or word_kinds(name) & {"owner", "qualifier"}:
        return False
    parts = name.split("_")
    while parts and NAME_WORDS.get(parts[-1]) in ("unit", "trailer"):
        parts.pop()
    return bool(parts) and NAME_WORDS.get(parts[-1]) == "time"


@functools.lru_cache(maxsize=None)
def measured_note_contract():
    """The measured: note pattern and fewest samples, from their owner beside this lint."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fm-duration.py")
    spec = importlib.util.spec_from_file_location("fm_duration_note_owner", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.NOTE, module.MIN_SAMPLES


def positive_decimal(text):
    """The exact value of a plain positive decimal, else None."""
    if not PLAIN_DECIMAL.fullmatch(text):
        return None
    return Fraction(text) or None


def measurement_error(line, prev_line, val, today_str):
    """Why the adjacent measured: note does not support this time limit, or ""."""
    # The note is on the declaration's own line, or is the whole of the line above it: a
    # comment on another declaration's line belongs to that declaration, not this one.
    above = prev_line if (prev_line or "").lstrip().startswith(("#", "//")) else ""
    note = next((text for text in (line, above) if "measured:" in (text or "")), "")
    if not note:
        return "it has no measurement"
    try:
        base_note, min_samples = measured_note_contract()
    except Exception as exc:
        return f"cannot check the measurement: bin/fm-duration.py did not load ({exc})"
    if not base_note.search(note):
        return "the measurement must carry value, date, host and margin in that order"
    fields = dict.fromkeys(("value", "date", "margin", "samples", "max", "stopped", "runaway"), "")
    for key, text in NOTE_FIELD.findall(note.split("measured:", 1)[1]):
        if fields.get(key):
            return f"the measurement repeats {key}, so its evidence is ambiguous"
        fields[key] = text

    value = positive_decimal(val)
    if value is None or positive_decimal(fields["value"]) != value:
        return f"the measurement is for value={fields['value']}, not {val}"
    try:
        measured_on = datetime.date.fromisoformat(fields["date"])
    except ValueError:
        measured_on = None
    if measured_on is None or measured_on > datetime.date.fromisoformat(today_str):
        return "date must be a real day that is not in the future"
    margin = positive_decimal(re.sub(r"x$", "", fields["margin"]))
    if margin is None or margin <= 1:
        return "margin must be a number above 1"
    samples = fields["samples"]
    if not WHOLE_NUMBER.fullmatch(samples) or int(samples) < min_samples:
        return f"samples must be a whole number of at least {min_samples}"
    slowest = positive_decimal(fields["max"])
    if slowest is None:
        return "max must be the slowest completed run, a number above 0"
    stopped = fields["stopped"]
    if not WHOLE_NUMBER.fullmatch(stopped):
        return "stopped must be the whole number of sampled runs a limit cut off"
    if not fields["runaway"]:
        return "runaway must name what the limit stops"
    if int(stopped) > 0:
        return f"{stopped} sampled run(s) were cut off, so the slowest real run is unknown; {USE_PROGRESS}"
    if value < margin * slowest:
        return f"{val} is below margin {fields['margin']} x slowest run {fields['max']}; {USE_PROGRESS}"
    return ""


def is_runtime_path(rel):
    if rel in RUNTIME_EXACT:
        return True
    if any(rel.startswith(p) for p in RUNTIME_PREFIXES):
        _, ext = os.path.splitext(rel)
        return ext in CODE_EXTS
    return False


def is_comment_line(rel, line):
    s = line.strip()
    if not s:
        return True
    if rel.endswith((".ts", ".js", ".mjs")):
        return s.startswith(("//", "/*", "*"))
    return s.startswith("#")


def validate_registry(root, registry_path):
    errors = []
    index = {}
    if not os.path.isfile(registry_path):
        return [f"REGISTRY_ERROR {registry_path}: defaults registry missing"], index
    try:
        doc = json.load(open(registry_path, encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return [f"REGISTRY_ERROR {registry_path}: unreadable JSON: {exc}"], index

    if not isinstance(doc, dict) or doc.get("schema_version") != 1 or not isinstance(doc.get("defaults"), list):
        return [f"REGISTRY_ERROR {registry_path}: requires schema_version=1 and defaults list"], index

    seen_ids = set()
    for idx, entry in enumerate(doc["defaults"]):
        if not isinstance(entry, dict):
            errors.append(f"REGISTRY_ERROR entry[{idx}]: must be an object")
            continue
        eid = str(entry.get("id") or "").strip()
        rel = str(entry.get("file") or "").strip()
        name = str(entry.get("name") or "").strip()
        val = str(entry.get("value") if entry.get("value") is not None else "").strip()
        prov = str(entry.get("provenance") or "").strip()
        quote = str(entry.get("owner_quote") or "").strip()
        date = str(entry.get("owner_date") or "").strip()
        if not eid or eid in seen_ids:
            errors.append(f"REGISTRY_ERROR entry[{idx}]: missing or duplicate id '{eid}'")
        else:
            seen_ids.add(eid)
        if not rel or not name or not val:
            errors.append(f"REGISTRY_ERROR {eid or idx}: file, name, and value are required")
            continue
        if prov not in ("owner-set", "owner-approved"):
            errors.append(f"REGISTRY_ERROR {eid}: provenance must be 'owner-set' or 'owner-approved', got '{prov}'")
        if len(quote) < 3:
            errors.append(f"REGISTRY_ERROR {eid}: owner_quote is required")
        if not DATE_RE.match(date):
            errors.append(f"REGISTRY_ERROR {eid}: owner_date must be YYYY-MM-DD, got '{date}'")
        if not os.path.isfile(os.path.join(root, rel)):
            errors.append(f"REGISTRY_ERROR {eid}: file '{rel}' does not exist")
        ctx = str(entry.get("context") or "").strip()
        if ctx and not re.match(r"^[A-Za-z0-9._-]+$", ctx):
            errors.append(f"REGISTRY_ERROR {eid}: context must match [A-Za-z0-9._-]+, got '{ctx}'")
        key = (rel, name, ctx)
        norm_val = normalize_value(val)
        if key in index:
            errors.append(f"REGISTRY_ERROR {eid}: duplicate registration for {rel} {name}" + (f" context={ctx}" if ctx else ""))
        else:
            index[key] = norm_val
    by_pair = {}
    for rel, name, ctx in index:
        by_pair.setdefault((rel, name), set()).add(bool(ctx))
    for (rel, name), kinds in sorted(by_pair.items()):
        if len(kinds) > 1:
            errors.append(
                f"REGISTRY_ERROR {rel} {name}: cannot mix context-scoped and unscoped registrations for the same file and name"
            )
    return errors, index


def base_rulings(root, base_ref):
    """(file, name, context) keys the owner ruled on at base_ref, and any read error."""
    def git(*args):
        return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)

    listed = git("ls-tree", "--name-only", base_ref, "--", REGISTRY_REL)
    if listed.returncode != 0:
        return set(), listed.stderr.strip() or "git ls-tree failed"
    if not listed.stdout.strip():
        return set(), ""
    shown = git("show", f"{base_ref}:{REGISTRY_REL}")
    if shown.returncode != 0:
        return set(), shown.stderr.strip() or "git show failed"
    try:
        entries = json.loads(shown.stdout)["defaults"]
        if not isinstance(entries, list):
            raise TypeError("defaults is not a list")
        return {(e["file"], e["name"], e.get("context") or "") for e in entries}, ""
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        return set(), f"malformed registry: {exc}"


def owner_ruled(ruled, rel, name, place):
    """Whether the owner ruled on this limit, for the whole file or at this workflow place."""
    return (rel, name, "") in ruled or (rel, name, place) in ruled


def removed_rulings(root, base_ref, ruled):
    """('name in file' list, error) for each owner-ruled default this change declares fewer times than the base.

    Counted at the ruled workflow place, or across the file for a file-wide ruling. A value
    edited in place keeps its count; a deleted, renamed or moved declaration, or a renamed
    job, lowers it. Any ruled default counts, whatever its name says, since a new time limit
    can take over what a removed cap, back-off or NO_PROGRESS_LIMIT did. A ruling whose limit
    the base already lacks counts zero before and after.
    """
    def counts(rel, lines):
        workflow = rel.startswith(".github/workflows/")
        seen = collections.Counter()
        for i, line in enumerate(lines, 1):
            for name, _ in extract_defaults_from_line(rel, line):
                place = yaml_workflow_context(lines, i) if workflow else ""
                seen[(name, "")] += 1
                if place:
                    seen[(name, place)] += 1
        return seen

    def git(*args):
        return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)

    gone = set()
    for rel in sorted({r for r, _, _ in ruled}):
        # Absent counts zero; a file that exists but cannot be read leaves the counts unknown.
        listed = git("ls-tree", "--name-only", base_ref, "--", rel)
        if listed.returncode != 0:
            return [], f"{rel} at {base_ref}: {listed.stderr.strip() or 'git ls-tree failed'}"
        base_lines = []
        if listed.stdout.strip():
            shown = git("show", f"{base_ref}:{rel}")
            if shown.returncode != 0:
                return [], f"{rel} at {base_ref}: {shown.stderr.strip() or 'git show failed'}"
            base_lines = shown.stdout.splitlines()
        path = os.path.join(root, rel)
        head_lines = []
        if os.path.lexists(path):
            try:
                with open(path, encoding="utf-8") as fh:
                    head_lines = fh.read().splitlines()
            except (OSError, UnicodeDecodeError) as exc:
                return [], f"{rel}: {exc}"
        before, after = counts(rel, base_lines), counts(rel, head_lines)
        gone |= {f"{name} in {rel}" for r, name, ctx in ruled if r == rel and after[(name, ctx)] < before[(name, ctx)]}
    return sorted(gone), ""


def extract_defaults_from_line(rel, line):
    """Return list of (name, normalized_value) operational defaults introduced by line."""
    if is_comment_line(rel, line):
        return []
    found = []
    seen = set()

    def add(name, raw_val):
        val = normalize_value(raw_val)
        if not val:
            return
        if (name, val) not in seen:
            seen.add((name, val))
            found.append((name, val))

    if rel.startswith(".github/workflows/"):
        m = YAML_TIMEOUT.match(line)
        if m:
            add("timeout-minutes", m.group(1))
        return found

    if rel == ".no-mistakes.yaml":
        m = YAML_NM_KNOB.match(line)
        if m:
            val = m.group(2).strip() or "configured"
            add(m.group(1), val)
        return found

    # Python env-var defaults: os.environ.get("FM_...", "3") / positive_override(...)
    for m in PY_ENV_GET.finditer(line):
        var, default_expr = m.group(1), m.group(2).strip()
        if is_default_name(var):
            # Ignore empty/None/0-off sentinel unless explicitly numeric > 0 or non-empty default
            norm = normalize_value(default_expr, grouped=True)
            if norm not in ("", "None", "null"):
                add(var, norm)

    # Shell ${VAR:-default}
    for m in SH_VAR_DEFAULT.finditer(line):
        var, default_expr = m.group(1), m.group(2).strip()
        if is_default_name(var):
            norm = normalize_value(default_expr)
            if norm and not norm.startswith("$"):
                add(var, norm)

    # Top-level / constant assignment: NAME = <numeric/arithmetic literal>
    m = CONST_ASSIGN.match(line)
    if m and not found:
        name, rhs = m.group(1), m.group(2).strip()
        if is_default_name(name):
            rhs_clean = re.split(r"\s+#", rhs, maxsplit=1)[0].strip()
            if not rel.endswith((".sh", ".bash")):  # 10_000 is text to a shell
                rhs_clean = plain_number(rhs_clean)
            if ARITH_EXPR.match(rhs_clean):
                norm = normalize_value(rhs_clean)
                if norm != "0":
                    add(name, norm)
            elif positive_decimal(rhs_clean) is not None:
                add(name, rhs_clean)
    return found


def added_lines_from_git(root, base_ref):
    """Return list of (rel, lineno, line_text, prev_line_text) for added lines in diff."""
    cmd = ["git", "-C", root, "diff", "-U1", "--no-color", "--no-ext-diff", "--no-prefix", base_ref]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"fm-defaults-lint: git diff failed: {proc.stderr.strip()}", file=sys.stderr)
        sys.exit(2)

    results = []
    current_file = None
    cur_line = 0
    prev_text = ""
    for raw in proc.stdout.splitlines():
        if raw.startswith("+++ "):
            current_file = None if raw == "+++ /dev/null" else raw[4:]
            prev_text = ""
            continue
        if raw.startswith("@@ ") and current_file is not None:
            m = re.search(r"\+(\d+)(?:,(\d+))?", raw)
            cur_line = int(m.group(1)) if m else 1
            prev_text = ""
            continue
        if current_file is None or not is_runtime_path(current_file):
            continue
        if raw.startswith("+") and not raw.startswith("+++"):
            text = raw[1:]
            results.append((current_file, cur_line, text, prev_text))
            prev_text = text
            cur_line += 1
        elif raw.startswith(" "):
            prev_text = raw[1:]
            cur_line += 1
        elif raw.startswith("-"):
            continue

    # Also scan untracked runtime files.
    untracked = subprocess.run(
        ["git", "-C", root, "ls-files", "--others", "--exclude-standard"],
        capture_output=True, text=True,
    )
    if untracked.returncode == 0:
        for rel in untracked.stdout.splitlines():
            if not rel or not is_runtime_path(rel):
                continue
            full = os.path.join(root, rel)
            if not os.path.isfile(full):
                continue
            try:
                lines = open(full, encoding="utf-8", errors="replace").read().splitlines()
            except OSError:
                continue
            prev = ""
            for idx, text in enumerate(lines, 1):
                results.append((rel, idx, text, prev))
                prev = text
    return results


def inline_exception_valid(line, prev_line, today_str):
    for candidate in (line, prev_line):
        m = ALLOW_INLINE.search(candidate or "")
        if m:
            expires = m.group(2)
            if expires >= today_str:
                return True, ""
            return False, f"inline defaults-lint exception expired on {expires}"
    return False, ""


def resolve_default_base(root):
    for candidate in ("origin/main", "main"):
        p = subprocess.run(
            ["git", "-C", root, "rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}"],
            capture_output=True, text=True,
        )
        if p.returncode == 0:
            mb = subprocess.run(["git", "-C", root, "merge-base", candidate, "HEAD"], capture_output=True, text=True)
            if mb.returncode == 0:
                return mb.stdout.strip()
    return None


def load_file_lines(root, rel):
    full = os.path.join(root, rel)
    try:
        with open(full, encoding="utf-8") as fh:
            return fh.read().splitlines()
    except OSError:
        return []


def yaml_workflow_context(lines, lineno):
    """Derive structural GitHub Actions workflow path (e.g. jobs.<id> or jobs.<id>.steps) at 1-based lineno."""
    if not lines or lineno < 1 or lineno > len(lines):
        return ""
    top = ""
    job_id = ""
    job_prop = ""
    limit = min(lineno, len(lines))
    for idx in range(limit):
        raw = lines[idx]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m_top = YAML_TOP_KEY.match(raw)
        if m_top:
            top = m_top.group(1)
            job_id = ""
            job_prop = ""
            continue
        if top != "jobs":
            continue
        m_job = YAML_JOB_KEY.match(raw)
        if m_job:
            job_id = m_job.group(1)
            job_prop = ""
            continue
        if not job_id:
            continue
        m_prop = YAML_JOB_PROP.match(raw)
        if m_prop:
            job_prop = m_prop.group(1)
    target = lines[lineno - 1]
    indent = len(target) - len(target.lstrip(" "))
    if top == "jobs" and job_id:
        if job_prop == "steps" and indent >= 6:
            return f"jobs.{job_id}.steps"
        if indent == 4:
            return f"jobs.{job_id}"
    return ""


def main(argv):
    parser = argparse.ArgumentParser(description="Require measured time limits and owner-ratified operational defaults in diffs.")
    parser.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")))
    parser.add_argument("--base", default="", help="Base git ref for diff ratchet (default: merge-base with origin/main)")
    parser.add_argument("--registry", default="", help="Path to defaults registry JSON")
    parser.add_argument("--today", default=datetime.date.today().isoformat(), help="Override current date (YYYY-MM-DD)")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    args = parser.parse_args(argv)

    root = os.path.abspath(args.root)
    registry_path = args.registry or os.path.join(root, REGISTRY_REL)
    base_ref = args.base or resolve_default_base(root)
    if not base_ref:
        print("fm-defaults-lint: unable to resolve base ref; pass --base <git-ref>", file=sys.stderr)
        return 2

    reg_errors, reg_index = validate_registry(root, registry_path)
    violations = []
    for err in reg_errors:
        violations.append({"kind": "registry", "message": err})

    added = added_lines_from_git(root, base_ref)
    file_cache = {}
    base_ruled, base_error, removed, removed_error = None, "", [], ""
    checked = 0
    for rel, lineno, line, prev_line in added:
        entries = extract_defaults_from_line(rel, line)
        for name, val in entries:
            checked += 1
            exc_ok, exc_err = inline_exception_valid(line, prev_line, args.today)
            if exc_ok:
                continue
            scoped_contexts = sorted(c for (r, n, c) in reg_index if r == rel and n == name and c)
            place = ""
            if rel.startswith(".github/workflows/") and rel.endswith((".yml", ".yaml")):
                if rel not in file_cache:
                    file_cache[rel] = load_file_lines(root, rel)
                place = yaml_workflow_context(file_cache[rel], lineno)
            ctx = place if scoped_contexts else ""
            reg_val = reg_index.get((rel, name, ctx))
            if reg_val is not None and reg_val == val:
                continue
            kind, label = "unratified_default", "UNRATIFIED_DEFAULT"
            unruled_time_limit = not exc_err and reg_val is None and is_time_limit(rel, name)
            if unruled_time_limit and base_ruled is None:
                base_ruled, base_error = base_rulings(root, base_ref)
                removed, removed_error = ([], "") if base_error else removed_rulings(root, base_ref, base_ruled)
            if exc_err:
                detail = exc_err
            elif reg_val is not None:
                ctx_note = f" (structural context '{ctx}')" if ctx else ""
                detail = (
                    f"value '{val}' differs from owner-ratified value '{reg_val}'{ctx_note} in docs/defaults/registry.json; "
                    f"obtain owner approval for the new value and update docs/defaults/registry.json"
                )
            elif unruled_time_limit and base_error:
                detail = f"cannot read the owner's rulings at the base {base_ref}: {base_error}"
            elif unruled_time_limit and removed_error:
                detail = f"cannot count the owner's ruled defaults, so a measurement cannot be trusted here: {removed_error}"
            elif unruled_time_limit and owner_ruled(base_ruled, rel, name, place):
                detail = (
                    "the owner ruled on this limit in docs/defaults/registry.json at the base, and a measurement "
                    "does not replace that ruling; restore the entry and its value, or record the owner's new ruling"
                )
            elif unruled_time_limit and removed:
                detail = (
                    f"this change removes the owner-ruled limit {', '.join(removed)}, and a measured limit added in the same "
                    "change could replace it under a new name, place or file; keep the ruled limit, add this limit in a "
                    "change that removes no ruled limit, or record the owner's ruling for it"
                )
            elif unruled_time_limit:
                reason = measurement_error(line, prev_line, val, args.today)
                if not reason:
                    continue
                kind, label = "unmeasured_time_limit", "UNMEASURED_TIME_LIMIT"
                detail = (
                    f"{reason}. Time real runs under load, then write on this line or the one above, as one comment: "
                    f"measured: value={val} date=<YYYY-MM-DD> host=<host> margin=<above 1> samples=<runs> "
                    "max=<slowest completed run> stopped=<runs a limit cut off, must be 0> runaway=<what it stops>"
                )
            elif scoped_contexts:
                detail = (
                    f"structural location '{ctx or '(top-level)'}' in {rel} for {name}={val} is not among owner-ratified "
                    f"contexts {scoped_contexts} in docs/defaults/registry.json"
                )
            else:
                detail = (
                    "agent-set default is not owner-ratified in docs/defaults/registry.json; "
                    "remove the cap/limit or obtain the owner's ruling and register "
                    "{id, file, name, value, provenance, owner_quote, owner_date} in docs/defaults/registry.json"
                )
                kinds = word_kinds(name)
                if kinds & DEFAULT_KINDS == {"unit"}:
                    detail += (
                        "; if it bounds how long something may run, name it with TIMEOUT or DEADLINE "
                        "and record its measurement instead"
                    )
                elif "time" in kinds and not kinds & {"owner", "qualifier"}:
                    detail += (
                        "; if it bounds how long something may run, end its name in TIMEOUT or DEADLINE "
                        "(a unit may follow) and record its measurement instead"
                    )
            violations.append({
                "kind": kind,
                "file": rel,
                "line": lineno,
                "name": name,
                "value": val,
                "message": f"{label} {rel}:{lineno} {name}={val}: {detail}",
            })

    if args.json:
        print(json.dumps({
            "checked": checked,
            "registered": len(reg_index),
            "violations": violations,
            "ok": not violations,
        }, indent=2, sort_keys=True))
    else:
        for v in violations:
            print(v["message"])
        print(f"DEFAULTS_LINT checked={checked} registered={len(reg_index)} violations={len(violations)}")

    if violations:
        print(
            f"fm-defaults-lint: refused: {len(violations)} unmeasured, unratified or invalid default(s); "
            "measure time limits, and remove other agent-set caps or record the owner's ruling in "
            "docs/defaults/registry.json.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
