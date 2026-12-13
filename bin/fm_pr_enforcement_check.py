#!/usr/bin/env python3
"""Pre-merge principal-scoped non-bypass & CI-enforcement authorization gate."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import functools, importlib.util, json, os, re, stat, subprocess, sys
from pathlib import Path

_SHA_RE = re.compile(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$")
_VALID_STATUS = frozenset({"added", "modified", "removed", "renamed", "copied", "changed", "unchanged"})
_DECISIVE_STATES = frozenset({"APPROVED", "CHANGES_REQUESTED", "DISMISSED"})
_BAD_PAT_RE = re.compile(r"[\s\x00-\x1f\x7f\\\[\]{}]")


class _GateFailure(Exception):
    def __init__(self, kind: str, message: str):
        super().__init__(message)
        self.kind, self.message = kind, message


def _emit_non_bypass(msg: str) -> int:
    sys.stderr.write(f"REFUSED: rule=principal-non-bypass: {msg}\n"); return 1


def _emit_head(msg: str) -> int:
    sys.stderr.write(f"REFUSED: rule=pr-head-mismatch: {msg}\n"); return 1


def _emit_base(msg: str) -> int:
    sys.stderr.write(f"REFUSED: rule=pr-base-mismatch: {msg}\n"); return 1


def _emit_base_sha(msg: str) -> int:
    sys.stderr.write(f"REFUSED: rule=pr-base-sha-mismatch: {msg}\n"); return 1


def _emit_ci_auth(msg: str) -> int:
    sys.stderr.write(f"REFUSED: rule=ci-enforcement-auth: {msg}\n"); return 1


def _strict_int(val: object) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def _no_dup_pairs(pairs: list[tuple[str, object]]) -> dict[str, object]:
    out: dict[str, object] = {}
    for k, v in pairs:
        if k in out: raise ValueError(f"duplicate JSON key: {k!r}")
        out[k] = v
    return out


def _bad_json_const(tok: str) -> object:
    raise ValueError(f"unsupported JSON constant: {tok!r}")


def _strict_json_loads(raw: str, label: str) -> object:
    try: return json.loads(raw, object_pairs_hook=_no_dup_pairs, parse_constant=_bad_json_const)
    except ValueError as exc: raise ValueError(f"invalid JSON from {label}: {exc}") from exc


def _gh_api(endpoint: str, kind: str, slurp: bool = False) -> object:
    proc = subprocess.run(["gh", "api", *(["--paginate", "--slurp"] if slurp else []), endpoint], capture_output=True, text=True, check=False)
    if proc.returncode != 0 or not proc.stdout.strip():
        raise _GateFailure(kind, f"gh api {endpoint} failed: {(proc.stderr.strip() or proc.stdout.strip() or f'exit {proc.returncode}')[:240]}")
    try: return _strict_json_loads(proc.stdout, endpoint)
    except ValueError as exc: raise _GateFailure(kind, str(exc)) from exc


def _decode_slurped_pages(data: object, endpoint: str, kind: str) -> list[dict[str, object]]:
    if not isinstance(data, list): raise _GateFailure(kind, f"expected slurped page array from {endpoint}")
    rows: list[dict[str, object]] = []
    for page in data:
        if not isinstance(page, list): raise _GateFailure(kind, f"malformed page in {endpoint} response")
        for row in page:
            if not isinstance(row, dict): raise _GateFailure(kind, f"malformed item in {endpoint} response")
            rows.append(row)
    return rows


def _norm_branch(raw: object, kind: str) -> str:
    if not isinstance(raw, str) or any(ord(c) <= 32 or ord(c) == 127 for c in raw) or "\\" in raw:
        raise _GateFailure(kind, f"invalid branch ref {raw!r}")
    text = raw[len("refs/heads/"):] if raw.startswith("refs/heads/") else raw
    if not text or text.startswith("/") or text.endswith("/") or "//" in text or ".." in text.split("/"):
        raise _GateFailure(kind, f"malformed branch ref {raw!r}")
    return text


def _read_live_pr(owner: str, repo: str, number: int, kind: str = "ci_auth") -> dict[str, object]:
    pr = _gh_api(f"repos/{owner}/{repo}/pulls/{number}", kind)
    if not isinstance(pr, dict): raise _GateFailure(kind, "live PR payload must be a JSON object")
    return pr


def _verify_pr_snapshot(
    pr: dict[str, object], expected_head: str, expected_base: str, expected_base_sha: str, expected_changed_files: int | None = None
) -> tuple[int, str]:
    live_head = (pr.get("head") or {}).get("sha") if isinstance(pr.get("head"), dict) else None
    if live_head != expected_head: raise _GateFailure("head", f"live PR head {live_head!r} != expected {expected_head!r}")
    base_obj = pr.get("base")
    if not isinstance(base_obj, dict): raise _GateFailure("base", "live PR payload missing base object")
    if (live_base := _norm_branch(base_obj.get("ref"), "base")) != expected_base:
        raise _GateFailure("base", f"live PR base {live_base!r} != expected {expected_base!r}")
    if (live_bsha := base_obj.get("sha")) != expected_base_sha:
        raise _GateFailure("base_sha", f"live PR base SHA {live_bsha!r} != expected {expected_base_sha!r}")
    changed = pr.get("changed_files")
    if not _strict_int(changed) or changed < 0: raise _GateFailure("base_sha", f"live PR changed_files invalid: {changed!r}")
    if expected_changed_files is not None and changed != expected_changed_files:
        raise _GateFailure("base_sha", f"live PR changed_files drifted ({changed} != {expected_changed_files})")
    user = pr.get("user")
    login = user.get("login") if isinstance(user, dict) else None
    if not isinstance(login, str) or not login.strip(): raise _GateFailure("ci_auth", "live PR payload missing author login")
    return int(changed), login.strip()


def _match_fnmatch_pathname(pattern: str, target_ref: str, default_branch: str) -> bool:
    if not isinstance(pattern, str) or not pattern or _BAD_PAT_RE.search(pattern):
        raise _GateFailure("non_bypass", f"unsupported ruleset ref pattern: {pattern!r}")
    if pattern == "~DEFAULT_BRANCH": return target_ref == f"refs/heads/{default_branch}"
    if pattern == "~ALL": return True
    if pattern.startswith("~") or not pattern.startswith("refs/") or "//" in pattern or pattern.endswith("/"):
        raise _GateFailure("non_bypass", f"unsupported ruleset ref pattern: {pattern!r}")
    if pattern.startswith("refs/tags/"): return False
    pat_segs, ref_segs = pattern.split("/"), target_ref.split("/")
    for seg in pat_segs:
        if "**" in seg and seg != "**": raise _GateFailure("non_bypass", f"mixed '**' segment unsupported: {pattern!r}")
    compiled = [None if s == "**" else re.compile("^" + "".join(".*" if c == "*" else ("." if c == "?" else re.escape(c)) for c in s) + "$") for s in pat_segs]

    @functools.lru_cache(maxsize=None)
    def match_from(pi: int, ri: int) -> bool:
        if pi == len(pat_segs) and ri == len(ref_segs): return True
        if pi == len(pat_segs) or ri == len(ref_segs): return False
        if pat_segs[pi] == "**":
            return (match_from(pi + 1, ri) or match_from(pi, ri + 1)) if pi < len(pat_segs) - 1 else (ri == len(ref_segs) - 1)
        rx = compiled[pi]; assert rx is not None
        return bool(rx.match(ref_segs[ri])) and match_from(pi + 1, ri + 1)

    return match_from(0, 0)


def check_principal_non_bypass(owner: str, repo: str, expected_base: str) -> None:
    repo_doc = _gh_api(f"repos/{owner}/{repo}", "non_bypass")
    if not isinstance(repo_doc, dict) or not isinstance(repo_doc.get("default_branch"), str) or not repo_doc["default_branch"].strip():
        raise _GateFailure("non_bypass", "cannot resolve repository default_branch")
    default_branch, target_ref, applicable = repo_doc["default_branch"].strip(), f"refs/heads/{expected_base}", 0
    summaries = _decode_slurped_pages(
        _gh_api(f"repos/{owner}/{repo}/rulesets?targets=branch&per_page=100", "non_bypass", slurp=True), "rulesets", "non_bypass"
    )
    for row in summaries:
        enf = row.get("enforcement")
        if enf not in ("active", "disabled", "evaluate"): raise _GateFailure("non_bypass", f"ruleset summary has invalid enforcement {enf!r}")
        if enf != "active": continue
        rid = row.get("id")
        if not _strict_int(rid) or rid <= 0: raise _GateFailure("non_bypass", f"ruleset summary has invalid id {rid!r}")
        detail = _gh_api(f"repos/{owner}/{repo}/rulesets/{rid}", "non_bypass")
        if not isinstance(detail, dict): raise _GateFailure("non_bypass", f"ruleset {rid} detail is not an object")
        if (d_enf := detail.get("enforcement")) not in ("active", "disabled", "evaluate"):
            raise _GateFailure("non_bypass", f"ruleset {rid} has invalid enforcement {d_enf!r}")
        if d_enf != "active": continue
        if not isinstance((target := detail.get("target")), str): raise _GateFailure("non_bypass", f"ruleset {rid} missing target")
        if target != "branch": continue
        conds = detail.get("conditions")
        ref_name = conds.get("ref_name") if isinstance(conds, dict) else None
        if not isinstance(ref_name, dict): raise _GateFailure("non_bypass", f"ruleset {rid} missing conditions.ref_name")
        inc, exc = ref_name.get("include"), ref_name.get("exclude")
        if not isinstance(inc, list) or not isinstance(exc, list) or any(not isinstance(x, str) or not x for x in inc + exc):
            raise _GateFailure("non_bypass", f"ruleset {rid} has malformed ref_name include/exclude")
        if any(_match_fnmatch_pathname(p, target_ref, default_branch) for p in inc) and not any(
            _match_fnmatch_pathname(p, target_ref, default_branch) for p in exc
        ):
            applicable += 1
            if detail.get("current_user_can_bypass") != "never":
                raise _GateFailure("non_bypass", f"active ruleset {rid} permits principal bypass ({detail.get('current_user_can_bypass')!r})")
    if expected_base == default_branch and applicable == 0:
        raise _GateFailure("non_bypass", f"no active branch ruleset applies to default branch {default_branch!r}")


def _load_sibling_module(name: str, filename: str, kind: str):
    path = Path(__file__).resolve().parent / filename
    spec = importlib.util.spec_from_file_location(name, str(path))
    if spec is None or spec.loader is None: raise _GateFailure(kind, f"cannot load required sibling module {filename}")
    mod = importlib.util.module_from_spec(spec)
    try: spec.loader.exec_module(mod)
    except Exception as exc: raise _GateFailure(kind, f"failed loading {filename}: {exc}") from exc
    return mod


def _check_local_captain_word(state_dir: str, canonical_pr_url: str, expected_head: str, rr) -> bool:
    if not state_dir: return False
    ledger_path = Path(state_dir) / "review-records.jsonl"
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try: fd = os.open(str(ledger_path), flags)
    except FileNotFoundError:
        if os.path.lexists(str(ledger_path)): raise _GateFailure("ci_auth", f"review-records.jsonl is a dangling symlink: {ledger_path}")
        return False
    except OSError as exc: raise _GateFailure("ci_auth", f"cannot safely open review-records.jsonl: {exc}") from exc
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode): raise _GateFailure("ci_auth", f"review-records.jsonl is not a regular file: {ledger_path}")
        chunks = []
        while (blk := os.read(fd, 65536)): chunks.append(blk)
    except OSError as exc: raise _GateFailure("ci_auth", f"failed reading review-records.jsonl: {exc}") from exc
    finally: os.close(fd)
    try: raw_text = b"".join(chunks).decode("utf-8")
    except UnicodeError as exc: raise _GateFailure("ci_auth", f"review-records.jsonl is not valid UTF-8: {exc}") from exc
    all_rows: list[dict[str, object]] = []
    for idx, line in enumerate(raw_text.splitlines(), 1):
        if not line.strip(): continue
        try:
            row = _strict_json_loads(line, f"review-records.jsonl:{idx}"); rr.validate(row)
        except Exception as exc: raise _GateFailure("ci_auth", f"invalid review-records.jsonl row {idx}: {exc}") from exc
        all_rows.append(row)
    pr_rows = [r for r in all_rows if r.get("pr") == canonical_pr_url]
    last_cw_idx = max((i for i, r in enumerate(pr_rows) if r.get("kind") == "captain-word"), default=-1)
    if last_cw_idx < 0: return False
    word = pr_rows[last_cw_idx]
    if word.get("head") != expected_head: return False
    prov, ev_ts = word.get("provenance"), word.get("event_ts")
    if prov not in ("interactive", "slack") or not isinstance(ev_ts, (int, float)) or isinstance(ev_ts, bool) or float(ev_ts) < 0 or int(float(ev_ts)) != word["at"]:
        raise _GateFailure("ci_auth", "captain-word at live head lacks valid provenance or event_ts")
    if prov == "slack":
        key = word.get("channel_event_key")
        if not isinstance(key, str) or not key.strip(): raise _GateFailure("ci_auth", "slack captain-word missing channel_event_key")
        try: doc = rr._read_canonical_slack_state(Path(state_dir), str(Path(state_dir) / "slack-watch" / "state.json"))
        except Exception as exc: raise _GateFailure("ci_auth", f"slack-watch state verification failed: {exc}") from exc
        if not key.startswith(f"{doc.get('channel', '')}:"): raise _GateFailure("ci_auth", "captain-word channel_event_key mismatches slack-watch state channel")
    try: rr.verify_override_fixture(Path(state_dir).parent, word, pr_rows)
    except Exception as exc: raise _GateFailure("ci_auth", f"captain-word override fixture check failed: {exc}") from exc
    return not any(r.get("kind") == "review" and r.get("verdict") == "FAIL" for r in pr_rows[last_cw_idx + 1:])


def _parse_iso_utc(raw: object) -> datetime:
    if not isinstance(raw, str) or not raw.strip(): raise _GateFailure("ci_auth", f"review missing submitted_at: {raw!r}")
    text = raw.strip()[:-1] + "+00:00" if raw.strip().endswith("Z") else raw.strip()
    try: dt = datetime.fromisoformat(text)
    except ValueError as exc: raise _GateFailure("ci_auth", f"invalid review submitted_at {raw!r}: {exc}") from exc
    return dt.replace(tzinfo=timezone.utc) if dt.tzinfo is None else dt.astimezone(timezone.utc)


def _check_github_human_approval(owner: str, repo: str, number: int, expected_head: str, pr_author: str) -> None:
    reviews = _decode_slurped_pages(
        _gh_api(f"repos/{owner}/{repo}/pulls/{number}/reviews?per_page=100", "ci_auth", slurp=True), "reviews", "ci_auth"
    )
    by_user: dict[str, list[tuple[datetime, int, str, str, str]]] = {}
    for rev in reviews:
        rid, state = rev.get("id"), rev.get("state")
        if not _strict_int(rid) or not isinstance(state, str) or not state: raise _GateFailure("ci_auth", f"malformed review: {rev!r}")
        if state not in _DECISIVE_STATES: continue
        user = rev.get("user")
        login = user.get("login") if isinstance(user, dict) else None
        utype = user.get("type") if isinstance(user, dict) else None
        commit_id = rev.get("commit_id")
        if not isinstance(login, str) or not login.strip() or not isinstance(utype, str) or not utype.strip() or not isinstance(commit_id, str):
            raise _GateFailure("ci_auth", f"malformed decisive GitHub review {rid}")
        by_user.setdefault(login.strip().lower(), []).append((_parse_iso_utc(rev.get("submitted_at")), int(rid), state, commit_id, utype.strip()))
    author_low = pr_author.lower()
    for login_low, items in by_user.items():
        if login_low == author_low or login_low.endswith("[bot]"): continue
        items.sort(key=lambda x: (x[0], x[1]))
        _, _, latest_state, latest_commit, latest_type = items[-1]
        if latest_type.lower() == "user" and latest_state == "APPROVED" and latest_commit == expected_head: return
    raise _GateFailure("ci_auth", f"PR touches CI enforcement path(s) without exact-head human approval or verified captain-word at {expected_head}")


def check_ci_enforcement_auth(args: argparse.Namespace) -> None:
    host, owner, repo = args.host.strip().lower(), args.owner.strip(), args.repo.strip()
    if host != "github.com" or f"{owner}/{repo}".lower() != "mrgtv-love/firstmate": return
    if not _SHA_RE.fullmatch(args.expected_head): raise _GateFailure("head", f"invalid expected head SHA: {args.expected_head!r}")
    if not _SHA_RE.fullmatch(args.expected_base_sha): raise _GateFailure("base_sha", f"invalid expected base SHA: {args.expected_base_sha!r}")
    expected_base = _norm_branch(args.expected_base, "base")

    pr1 = _read_live_pr(owner, repo, args.number, "ci_auth")
    changed_1, pr_author = _verify_pr_snapshot(pr1, args.expected_head, expected_base, args.expected_base_sha)
    if expected_base != "main" and not expected_base.startswith("integration/"): return

    check_principal_non_bypass(owner, repo, expected_base)

    files = _decode_slurped_pages(
        _gh_api(f"repos/{owner}/{repo}/pulls/{args.number}/files?per_page=100", "ci_auth", slurp=True), "files", "ci_auth"
    )
    pr2 = _read_live_pr(owner, repo, args.number, "ci_auth")
    _verify_pr_snapshot(pr2, args.expected_head, expected_base, args.expected_base_sha, expected_changed_files=changed_1)
    if len(files) != changed_1: raise _GateFailure("ci_auth", f"paginated PR file count {len(files)} != live changed_files {changed_1}")

    ep = _load_sibling_module("fm_enforcement_plane_mod", "fm-enforcement-plane.py", "ci_auth")
    ci_paths: list[str] = []
    for entry in files:
        fname, status, prev = entry.get("filename"), entry.get("status"), entry.get("previous_filename")
        if not isinstance(fname, str) or not fname.strip() or status not in _VALID_STATUS:
            raise _GateFailure("ci_auth", f"malformed PR file row: {entry!r}")
        if status in ("renamed", "copied") and (not isinstance(prev, str) or not prev.strip()):
            raise _GateFailure("ci_auth", f"rename/copy row missing previous_filename for {fname!r}")
        if prev is not None and (not isinstance(prev, str) or not prev.strip()):
            raise _GateFailure("ci_auth", f"invalid previous_filename {prev!r} for {fname!r}")
        try:
            if ep.is_ci_enforcement_path(fname) or (prev is not None and ep.is_ci_enforcement_path(prev)): ci_paths.append(fname)
        except Exception as exc: raise _GateFailure("ci_auth", f"invalid PR changed path: {exc}") from exc

    if ci_paths:
        rr = _load_sibling_module("fm_review_record_mod", "fm-review-record.py", "ci_auth")
        try: cand_pr = rr.canonical_pr(args.pr_url)
        except Exception as exc: raise _GateFailure("ci_auth", f"invalid --pr-url {args.pr_url!r}: {exc}") from exc
        expected_pr = f"https://{host}/{owner}/{repo}/pull/{args.number}".lower()
        if cand_pr.lower() != expected_pr: raise _GateFailure("ci_auth", f"--pr-url {cand_pr!r} does not match target PR {expected_pr!r}")
        if not _check_local_captain_word(args.state_dir, cand_pr, args.expected_head, rr):
            _check_github_human_approval(owner, repo, args.number, args.expected_head, pr_author)

    pr_final = _read_live_pr(owner, repo, args.number, "ci_auth")
    _verify_pr_snapshot(pr_final, args.expected_head, expected_base, args.expected_base_sha, expected_changed_files=changed_1)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    for opt, req, dflt in (
        ("--host", False, "github.com"), ("--owner", True, None), ("--repo", True, None),
        ("--expected-base", True, None), ("--expected-base-sha", True, None), ("--expected-head", True, None),
        ("--pr-url", True, None), ("--state-dir", False, ""),
    ):
        parser.add_argument(opt, required=req, default=dflt)
    parser.add_argument("--number", type=int, required=True)
    args = parser.parse_args(argv)
    if args.number <= 0: return _emit_ci_auth(f"PR number must be positive, got {args.number}")
    try: check_ci_enforcement_auth(args)
    except _GateFailure as exc:
        return {"non_bypass": _emit_non_bypass, "head": _emit_head, "base": _emit_base, "base_sha": _emit_base_sha, "ci_auth": _emit_ci_auth}[exc.kind](exc.message)
    return 0


if __name__ == "__main__":
    sys.exit(main())
