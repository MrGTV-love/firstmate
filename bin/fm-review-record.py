#!/usr/bin/env python3
"""Record independent review evidence and explicit captain merge words.

Usage (FM_HOME must name the absolute home holding the PR task record):
  fm-review-record.py review --pr URL --head SHA --verdict PASS|FAIL
    --reader-model MODEL --author-groups '{"commit-group":["model",...]}'
    --loosens-deny-allow-list yes|no --widens-guard yes|no
    --customer-data-billing-spend yes|no --report PATH
    [--covered-groups '["ship"]']
  fm-review-record.py captain-word --pr URL --head SHA --words 'Exact captain merge instruction'
  fm-review-record.py latest --pr URL
  fm-review-record.py verify --pr URL --head SHA --task TASK --base BASE_SHA [--taskless] [--review-only] [--json]
  fm-review-record.py plan --pr URL --head SHA --task TASK --base BASE_SHA

The relay lane stages the reader report on the receiving host before recording
into the receiving home by setting FM_HOME explicitly.
FM_STATE_OVERRIDE selects its state directory, as in the PR merge/poll helpers.
state/review-records.jsonl uses the friction ledger's locked O_APPEND JSONL shape:
records are never replaced; append order, not wall-clock time, selects the newest
review and captain-word for each canonical PR URL. Reads share the same lock.
verify derives authors anew from the exact head's commits outside the merge base,
with replacement objects disabled. fm-pr-merge.sh supplies --base as the live
forge's exact full 40- or 64-hex base SHA, never a stale local target ref. verify requires
--task and --base; --task selects state/<task>.meta unless --taskless (below) says
the id names no task record. Fetch the exact base and full head locally first.
Group ship exists whenever any commit lacks the no-mistakes(
prefix or the current incarnation has a ship model, even when every subject
starts no-mistakes(. It uses the current meta,
any state/<task>.control-relaunch.meta-prior, and every model in the
append-only state/<task>.launch-models history reached from the current meta's
spawn_gen through prior links, so a reused task id never inherits an earlier
incarnation. fm-spawn.sh owns history publication. Legacy tasks without
history use the available meta evidence; default stays unknown.
verify --taskless reads no task record, launch-model history or control-relaunch
prior: an id whose state/<task>.meta exists is invalid input, and otherwise it
derives the subject that record would supply.
FM_HOME is the worktree, because bin/fm-pr-merge.sh passes --taskless only from
Main's landing home for a GitHub PR on a remote of that home's own repository;
the builder is the unknown model, because no supervisor-written record names it,
so group ship always exists and the two-reader rule below covers it whatever the
commit subjects say; no branch is recorded, so pipeline runs match by this PR's
URL alone, as for a landing-record task; and the guard readiness gate reads
data/<task> like a ship task's.
Pipeline authorship has one rule for the whole PR, whatever the commit
subjects, ranges or step names: every no-mistakes run matching this PR (its
pr_url) or this task's repository and branch contributes the model of every
agent invocation it recorded, and those models form no-mistakes:<family>
groups. Attribution is conservative; a rebase or later clean replay never
drops an earlier run's author family. Runs and agent_invocations are read from
<NM_HOME>/state.sqlite (default ~/.no-mistakes), opened with SQLite mode=ro after
verifying <NM_HOME> is absolute and state.sqlite passes an os.lstat check as a
regular, non-symlink, single-link file; repo working_path lookups match both raw
and os.path.realpath paths. When agent_invocations includes a role column,
role='reader' and role='observer' invocations are excluded from
no-mistakes:<family> author groups while role='writer' and legacy NULL rows are
attributed as pipeline authors. A database that exists but cannot be opened or
queried, or a relative NM_HOME, adds an unreadable family unknown in author
derivation and never clears evidence already read; a symlinked or multi-link
state.sqlite adds it only when a subject starts no-mistakes( or the recorded
mode is no-mistakes. An agent_invocations table without agent, model and
model_provider columns is such a fault. Any such fault earns no in-gate certification credit; a
symlinked or multi-link state.sqlite leaves verify to the review rows, and any
other fault makes verify unavailable when no review row exists. A proven-absent database adds an absent
family unknown when any subject starts exactly no-mistakes( or the task's
recorded delivery mode is no-mistakes (an unrecorded mode counts as
no-mistakes); a direct-PR or local-only task without either has no pipeline
group. When a subject starts no-mistakes( but no matching run recorded any
invocation, the pipeline group is absent unknown.
In-gate no-mistakes review certification (see docs/configuration.md 'In-gate
no-mistakes review certification' for the guard harm-model reassessment): only
when runs exposes status, review_approved_head_sha and the certification columns
(reviewed_head, reviewed_tree, served_model, loosens_deny_allow_list,
widens_guard, customer_data_billing_spend, protected_class, review_certified_at)
and step_results exposes run_id, step_name, status and override_reason, verify
and plan read the newest matching
certified run for the PR/branch (pr_url names this PR, or pr_url is empty and
the repository and branch match; a run bound to another PR never counts)
ordered newest-first whose status
is running, completed, or ci_monitor_interrupted, whose review_certified_at is a
nonnegative epoch integer, whose reviewed_head matches review_approved_head_sha, whose
review step in step_results has at least one row and every
row is completed with no override_reason, and whose reviewed_head matches live
head H (with reviewed_tree == H's tree and every other recorded review head in
rows an ancestor of reviewed_head) or carries across a clean same-tree rewrite or
base merge via carry_over_refusal when no external review names H. A newer run
whose review step was overridden is never skipped past: no older run at its
reviewed_head is credited, and one at H stops the search. If any certified run for the PR/branch answered protected_class='yes'
for H's tree, for a reviewed_head whose clean base-branch merge is H's tree
(whatever that run's status, review step or the review rows), for the selected
run's reviewed_tree, or for the tree of a carried external review's head once
its carry proof succeeds (a later no never clears an earlier yes) and no valid
captain-word at H applies, verify fails with error.kind='not-qualified' and
error.code='protected_class', before reporting any standing external FAIL, so
callers hold without dispatching external reads.
If widens_guard='yes', served_model is empty or of unknown family or conflicts
with an exact-family served_model_provider, or any rubric field is outside
yes/no, the run earns no routine credit. When no review row names H and the run
is not credited or alone does not cover every derived group, verify still tries
the review carry-over below for the newest review, unless the run carries from a
reviewed_head that a review row names. Otherwise it folds in as an independent PASS covering all derived groups
while standing external FAILs in review-records.jsonl at H, carried reviewed_head,
or any non-ancestor head in others still block until cleared by a later external
PASS or captain-word. A run carried from reviewed_head R is judged with the
review rows, author declarations and PASS reads at R, while guard readiness
stays bound to H. The run's reader never earns the single-reader
no-mistakes:unknown relief below: an unrecorded writer of its own pipeline may
share its family, so that group needs an external read too. When the run is the
credited read, verify --json emits source='no-mistakes',
report='no-mistakes:<run-id>', protected_class='no', and carried_from when
carried (including same-tree rewrites); an external PASS at the carried head
that covers alone is credited instead, with that carried_from; when the run and external PASS reads
cover only together, at is the newest contributing read's time. Under --review-only, any yes trigger on
the newest review at the read head or on the contributing no-mistakes run still
refuses.
A recorded provider, matched exactly as a canonical family name or a Zhipu
route name, can resolve an otherwise unknown author model alias, except that no
provider fills a non-ASCII id, or a malformed or non-GLM id with a glm, zhipu,
zhipuai, zai or z-ai segment; conflicting provider/model families are unreadable unknown. An invocation that records no
model and no provider is absent unknown unless its agent is exactly claude. Every invocation counts, including
cancelled and errored ones. An invocation with an empty model takes a family
from its agent only when the agent is exactly claude (anthropic); any other
agent, such as acp:omp, stays unknown. It never creates a database.
review records only the reader's declaration, not an attribution snapshot;
verify always rereads authoritative evidence, including for historical records.
A typed model id exactly matching a model derived for that same named group
takes its derived family; any other typed unknown-family id, including one
under all, stays unknown.
--author-groups remains a required declaration of exact author models, not an
authority to remove or relabel derived groups. Named declarations must include the
derived family; an all declaration must include every derived family and every
family owed by the group it covers. Additional
typed named groups add constraints to that group; typed all families outside the
derived ones form group declared:all, the one owner of those extra constraints.
A FAIL keeps every author it recorded for a group it covered owed in that
group; its all authors found in no current group are owed in declared:all.
The placeholder id unknown names no author: it never moves to another group,
and only a current unknown-family placeholder already owes an all one.
--covered-groups is a JSON list naming only
the groups the reader actually read, or ["all"]; omitted, author-groups keys name
the covered groups. Historical records use those same keys. A PASS covers one
author family of a group only when it names that group or all, declares its
derived authors, and its known reader family differs from that author family,
or the mixed-family rule below lets its own family count.
Every known author family of every group needs at least one such exact-head
PASS. Mixed-family rule (owner-approved 2026-12-06; see docs/configuration.md
'Mixed-family PRs' for the harm-model reassessment): a known author family F
is covered by an exact-head PASS from a reader of another family that read F's
group. On a PR whose derived author groups together hold two or more known
families, F is also covered by an exact-head PASS from a reader of family F,
but only when that PASS read the whole PR: its covered groups are all, or name
every current group. A same-family PASS that read only part of the PR covers
nothing for its own family, even when it also read another family's group.
Typed declarations never make a PR mixed; a PR built by one known family keeps
the different-family rule, unknown families and the pipeline relief keep the
rules below, and the in-gate no-mistakes PASS passes through the same coverage.
The verifier cannot know which readers were available: the review lane's
reader preference is the only place that is decided, and verify records the
fact below instead. When that rule was needed to cover a known
family in any window verify checks (the PASS reads after an exact-head FAIL that
read the group, or all exact-head PASS reads), an accepted verify prints the
fact 'reviewed by an authoring family (<families>)', naming each family it
covered that way; --json includes it in facts, and fm-pr-merge.sh writes it
into its merge-authority record beside the pipeline fact below. Unknown ship authors and other unknown constraints require exact-head
PASS reads of their group from at least two different known reader families:
whatever that unknown family really is, at least one reader differs from it.
Only the derived no-mistakes:unknown group may instead use one such PASS whose
known reader family differs from EVERY ship family, provided every derived
item of that group is absent evidence (no state database, no matching run or
invocation, or an invocation with no model and no provider), the ship group
has at least one derived family and every ship family, derived or typed, is
known. A typed or FAIL-recorded unknown author other than that absent evidence
owed in the group also removes the relief. A ship group with no derived family or with any unknown family gives
the pipeline group no relief, so it keeps the two-reader rule. Unreadable,
corrupt or schema-changed databases, a relative NM_HOME, conflicting
provider/model families and recorded models of unknown family are evidence
present but unusable: they give no relief and keep the two-reader rule, so a
read fault is never easier than a successful read. Unknown ship
constraints still need two different known reader families. Multiple reads may
collectively cover known author families.
An accepted verify, independent review or captain-word, prints 'pipeline
author family not recorded' when the single-reader rule above was needed to cover the derived
no-mistakes:unknown group in any window verify checks: the PASS reads after an
exact-head FAIL that read the group, or all exact-head PASS reads. In that
window the rule applies and fewer than two different known reader families read
the group, so a second family read before the FAIL never suppresses the fact; --json includes that string in optional
facts. fm-pr-merge.sh writes each fact into its merge-authority record from the same
verification read. That record is short-lived: the merge poll in fm-watch.sh
deletes it when it records the merge outcome, whose ledger does not keep the
fact, and fm-teardown.sh deletes any record left at teardown.
An unknown pipeline group read by two different known reader families in every
window that checks it, and every known pipeline group, emit no fact.
This preserves known-builder independence but not the former guarantee for
all possible pipeline authors: the unrecorded pipeline family may actually
match the sole reader. Local invocation evidence and ship launch history
narrow, but do not eliminate, that risk. See docs/configuration.md's
'Unrecorded pipeline author families' harm-model reassessment.
Exact-head binding, report validation, captain-word/away rules and every live
forge/hold check remain mandatory.
Review carry-over: when the newest review names an earlier head R, no review
row names the live head H, every other head with a review row is an ancestor
of R (an earlier version R builds on, so no row order can skip a FAIL at a later
version of the change), and no captain-word at H applies, verify asks whether
H adds anything no read covered. It takes P, the merge base of the live --base
and H (base-branch content H already contains), merges R into P with
git merge-tree --write-tree, and requires that tree to equal H's tree exactly.
A missing object, a conflict, or any byte of difference refuses with the usual
head mismatch plus the reason. Only then are the reads at R judged by every rule
above (FAIL standing, coverage of every author family, known newest reader,
--review-only triggers), with authors derived at H; a captain-word never
carries. An accepted carry-over prints the fact 'review carried from R: ...'
and --json adds carried_from; its at is R's verdict time. Callers that
consume verify: bin/fm-pr-merge.sh, bin/fm-pr-auto-review.py and
bin/fm_open_loops.py. plan still answers for the exact head only; the
auto-review lane asks verify first, so plan runs only when carry-over refused.
A merge or rebase of the base into a reviewed PR therefore needs no new read,
and neither does a rewrite of R that keeps its tree (an amended message, a
squash, an empty commit): it carries from R. Once such a rewrite is itself
read, an update of either one refuses carry-over: the rewrite and the head it
replaced both have review rows and neither builds on the other, so whichever
of the two is the newest reviewed head, the other fails the ancestry rule. A
later reviewed head that builds on both carries again while it is the newest
reviewed head. A merge
of a branch that is not on the base is unread content and refuses. The proof
trusts --base to be a commit on the PR's base branch (every caller passes the
live forge's base SHA; GitLab's is its stored merge base) and trusts the task
worktree's object store, but runs the merge in an empty scratch repository
under the state directory, beside the review records, so no worktree config,
attribute or merge driver shapes it; see docs/configuration.md 'Review
carry-over across a base update' for the harm-model reassessment.
Model families are rederived from ids into anthropic, openai, google, deepseek,
xai, moonshot, meta, zhipu (aliases claude, gpt, chatgpt, codex, oN, gemini,
gemma, grok, kimi, llama, glm, and the exact native Claude names opus,
sonnet, haiku, which are deliberately anthropic because Claude records bare
model names); route prefixes ending in / are dropped, and zhipu, zai, z-ai and
zhipuai are recognized only as Zhipu pipeline provider names, never as bare model ids.
Any id containing a non-ASCII character stays unknown. So does any id with a glm,
zhipu, zhipuai, zai or z-ai segment whose last segment is not a Zhipu/GLM family
token, or whose last segment is not ASCII alphanumeric runs joined by single . _ : or -
stays unknown (including foreign-family tails such as zai/gpt-5 or
z-ai/claude-sonnet-4, as well as zai/ and z-ai/mystery-1). Stored typed family fields
never decide independence. Uncovered-group refusals name each uncovered family,
reporting any group with an unknown author family before known-family groups.
For known families they print a review recording command; substitute the actual
reader, local report and trigger answers. An unknown-family refusal prints
that command with the same substitutions and asks for two different known
reader families; when the pipeline-only rule above applies to the group, it
names the ship families and says one PASS from a known reader family outside
all of them is enough instead. It also offers repaired author evidence or the
exact-head captain-word command, whose words must be the captain's actual fresh
instruction. When every group is covered but the newest reader is unknown, the
refusal names that reader and prints a known-family reread command.
verify accepts the newest captain-word when it names the exact live head, unless
a FAIL at that head was appended after it. An exact-head FAIL, with or without
captain words, stands until PASS reads at that head appended after it cover every
group the FAIL read (its covered groups, or every group for all), with each author
family covered by the rules above, including the mixed-family rule; otherwise only fresh
exact-head captain words appended after it clear it. Reviews of other heads never
clear it. A no-mistakes:<family> group the FAIL read is followed by its recorded
model ids into the derived pipeline groups that now hold them, so a family
reclassification does not strand the FAIL; any of those ids in no derived
pipeline group stays owed as an author under the group name the FAIL recorded,
also when the FAIL read all. Without captain words, a review must name the live
head (a later row for another head does not hide it), and the newest review of
the live head must have a known reader family. Trigger answers remain required,
recorded and printed by latest, but yes answers alone do not require captain
words.
Captain words waive no existing forge/hold guard. The caller records as captain-word only a
current explicit captain merge instruction naming the concrete PR, given in the
captain's own turn. captain-word itself refuses (exit 2) while the state directory
holds an away-posture record (fm_afk_contract_away_present in fm-afk-contract.sh),
so away words are never recorded as captain-word and the captain gives the word
after return; a quiet record does not refuse, because the captain is present, and
a captain-word recorded before /afk stays valid.
By default verify also accepts that captain-word precedence; --review-only does
not. It applies the same exact-head, derived-author coverage and FAIL rules
without any captain-word, also refuses a newest PASS with any yes trigger
answer, and never treats a captain-word as a substitute.
verify --json prints one fm-review-verification.v1 object built from the same
lock-held read that decides the result: success carries ok true, and either basis
independent-review (pr, exact head, review epoch at, reader_model, the reader family
re-derived from its recorded model id, the recorded author groups with each family
re-derived as coverage reads that group, report, and report_sha256 when the record
carries that digest) or
basis captain-word (pr, head, at, words), each with optional facts. Failures carry ok false and
error {kind, message}, where kind not-qualified means no recorded evidence
satisfies the request, unavailable means stored history, task metadata or author
commit evidence cannot be read,
and invalid-input means a caller field, URL or path is invalid. Missing review
history is not-qualified; corrupt or unreadable history is unavailable. Failure
JSON keeps the existing exit status (1 evidence/unavailable, 2 input) and never
looks like a success object. Without --json, a successful verify prints
review: PASS (plus one review: <fact> line for each fact above that applies)
or review: captain-word (plus the same fact lines when applicable); a refusal prints an error: line and exits 1.
plan prints one fm-review-plan.v1 object and decides nothing: the derived author groups of the exact head
with each model's family, and every group family that the recorded exact-head PASS reads leave uncovered under
the same coverage rule verify applies, including its one-reader relief for an unrecorded pipeline author family,
whether or not any review or captain-word exists. An uncovered item whose families include unknown
also names reader_outside, the families a known reader must lie outside for its exact-head PASS of that
group to count toward that rule: the known readers already counted, or with none counted every ship family
under the one-reader relief and no family under the two-reader rule. An unknown item without reader_outside
is one no known reader can count toward. Every uncovered item also names known_reader_outside, which
maps each of its known families to the families a known reader must lie outside for an exact-head PASS
that reads every group (as bin/fm-pr-auto-review.py records one) to cover that family: the family itself
when one known family built the PR, and none when the PR is mixed, where such a whole-PR read by an author
family covers its own family too. Every uncovered item also names prefer_outside, the
reader preference best first: the known families of every author, then the known ship families. A reader
outside the first list is preferred, then one outside the second, then any known reader the coverage rule
counts; coverage never reads it. It ignores a
captain-word and a FAIL, so a caller that asks which reads are still owed (bin/fm-pr-auto-review.py) gets the
families without parsing a refusal message, and it writes nothing. Failures carry the failure object and exit
status verify uses.
latest emits the complete newest review and captain-word as JSON for relay reads.
Missing/invalid input exits 2; missing/mismatched evidence or unreadable history
exits 1. Corrupt/partial history is preserved for reconciliation, never repaired.
review requires --report to name a regular, non-symlink, readable local file whose
first line is exactly VERDICT: <PASS|FAIL> head=<head>, matching --verdict and --head.
It records the report path and whole-file report_sha256 at record time; verification
uses the recorded evidence, so later report changes do not rewrite history.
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
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time

BIN = Path(__file__).resolve().parent
TRIGGERS = ("loosens_deny_allow_list", "widens_guard", "customer_data_billing_spend")
FAMILIES = {"anthropic": "anthropic", "claude": "anthropic",
            "opus": "anthropic", "sonnet": "anthropic", "haiku": "anthropic",
            "openai": "openai", "gpt": "openai", "chatgpt": "openai", "codex": "openai",
            "google": "google", "gemini": "google", "gemma": "google",
            "deepseek": "deepseek", "xai": "xai", "grok": "xai",
            "moonshot": "moonshot", "kimi": "moonshot", "meta": "meta", "llama": "meta",
            "glm": "zhipu"}
# Only canonical provider names plus explicit Zhipu provider route spellings
# map from agent_invocations.model_provider and runs.served_model_provider;
# model aliases (e.g. gpt, sonnet) are never trusted as provider names.
PROVIDER_FAMILIES = {family: family for family in set(FAMILIES.values())} | {
    "zai": "zhipu",
    "z-ai": "zhipu",
    "zhipuai": "zhipu",
}
RECORDED_FAMILIES = set(FAMILIES.values()) | {"unknown"}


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


def rejected_id(value):
    if not isinstance(value, str) or not value:
        return False
    if not value.isascii():
        return True
    segments = value.casefold().split("/")
    prefixes = [re.match(r"[a-z]*", seg).group(0) for seg in segments]
    if not any(FAMILIES.get(name) == "zhipu" or PROVIDER_FAMILIES.get(name) == "zhipu"
               for name in (*segments, *prefixes)):
        return False
    tail = segments[-1]
    tail_family = FAMILIES.get(re.match(r"([a-z]*)", tail).group(1))
    return (
        tail_family != "zhipu"
        or not re.fullmatch(r"[a-z0-9]+(?:[._:-][a-z0-9]+)*", tail)
    )


def model(value, field):
    if not isinstance(value, str) or not re.fullmatch(r"[^\s\x00]+", value):
        raise RecordError(f"{field} must be an exact model id")
    if rejected_id(value):
        return "unknown"
    tail = value.casefold().rsplit("/", 1)[-1]
    name = re.match(r"([a-z]*)(\d*)", tail)
    if name.group(1) == "o" and name.group(2):
        return "openai"
    return FAMILIES.get(name.group(1), "unknown")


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
    if type(row.get("at")) is not int or row["at"] < 0:
        raise RecordError("at must be an epoch integer")
    if row.get("kind") not in ("review", "captain-word"):
        raise RecordError("review record kind is invalid")
    head_sha(row.get("head"))
    if row["kind"] == "captain-word":
        nonempty(row.get("words"), "words")
        return
    if row.get("verdict") not in ("PASS", "FAIL"):
        raise RecordError("verdict must be PASS or FAIL")
    model(row.get("reader_model"), "reader_model")
    if row.get("reader_family") not in RECORDED_FAMILIES:
        raise RecordError("reader_family must be a known family or unknown")
    groups = row.get("author_groups")
    if not isinstance(groups, dict) or not groups:
        raise RecordError("author_groups must map each commit group to non-empty author models")
    for group, authors in groups.items():
        nonempty(group, "author_groups commit group")
        if not isinstance(authors, list) or not authors:
            raise RecordError("author_groups must contain non-empty author models for every commit group")
        for author in authors:
            if not isinstance(author, dict):
                raise RecordError("author_groups must list author model records")
            model(author.get("model"), "author_groups model")
            if author.get("family") not in RECORDED_FAMILIES:
                raise RecordError("author_groups family must be a known family or unknown")
    if "covered_groups" in row:
        covered = row["covered_groups"]
        if not isinstance(covered, list) or not covered or any(not isinstance(g, str) or not g.strip() for g in covered):
            raise RecordError("covered_groups must be a non-empty list of commit groups read")
    for trigger in TRIGGERS:
        if row.get(trigger) not in ("yes", "no"):
            raise RecordError(f"{trigger} must be yes or no")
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


RETURN_HINT_SCALAR_VARS = frozenset({
    "FM_SUPERVISION_ACTOR",
    "FM_WAKE_ACK_AWAY_DAEMON",
    "FM_GUARD_GRACE",
    "FM_AFK_MODE",
    "FM_OPEN_LOOPS_NOW",
    "FM_TEST_HARNESS",
})
RETURN_HINT_SCRUB_FM = 'for _v in "${!FM_@}"; do unset "$_v"; done; exec "$@"'
RETURN_HINT_MAIN_GUARD = '[ "${FM_SUPERVISION_ACTOR:-main}" = main ] && [ -z "${FM_WAKE_ACK_AWAY_DAEMON:-}" ]'


def logical_cwd():
    pwd_env = os.environ.get("PWD", "")
    if os.path.isabs(pwd_env):
        with contextlib.suppress(OSError):
            if os.path.samefile(pwd_env, "."):
                return pwd_env
    with contextlib.suppress(OSError):
        return os.getcwd()
    return pwd_env or "."


def return_hint(state):
    raw_home = os.environ.get("FM_HOME")
    home = raw_home if raw_home else str(state.parent)
    need_cwd = not os.path.isabs(home)
    parts = ["env", "-u", "SHELLOPTS", "-u", "BASHOPTS", "-u", "CDPATH", "bash", "-c",
             shlex.quote(RETURN_HINT_SCRUB_FM), "fm-afk-return", "env"]
    if "physical" in os.environ.get("SHELLOPTS", "").split(":"):
        parts.append("SHELLOPTS=physical")
    parts.append(f"FM_HOME={shlex.quote(home)}")
    for var in sorted(os.environ):
        if not var.startswith("FM_") or var == "FM_HOME":
            continue
        value = os.environ[var]
        if var == "FM_SUPERVISION_ACTOR" and value not in ("", "main"):
            continue
        if var == "FM_WAKE_ACK_AWAY_DAEMON" and value != "":
            continue
        if var not in RETURN_HINT_SCALAR_VARS and value and not os.path.isabs(value):
            need_cwd = True
        parts.append(f"{var}={shlex.quote(value)}")
    parts.append(shlex.quote(str(BIN / "fm-afk-return.sh")))
    cmd = " ".join(parts)
    if need_cwd:
        return f"{RETURN_HINT_MAIN_GUARD} && (cd -L -- {shlex.quote(logical_cwd())} && {cmd})"
    return f"{RETURN_HINT_MAIN_GUARD} && {cmd}"


def refuse_away(state):
    result = subprocess.run(["bash", "-c", '. "$1/fm-afk-contract.sh" || exit 2; fm_afk_contract_away_present "$2" || exit 1',
                             "fm-review-record", str(BIN), str(state)], capture_output=True, text=True, check=False)
    if result.returncode == 0:
        raise RecordError(f"captain-word refused: the away-posture record {state / '.afk-contract'} exists, so the captain is away and away words are never captain words; the captain must give the merge word after return; if already back on deck, run {return_hint(state)} first")
    if result.returncode != 1:
        raise RecordError(f"captain-word refused: the away-posture record under {state} could not be read")


@contextlib.contextmanager
def ledger(write, home):
    state = state_dir(home)
    if write:
        state.mkdir(mode=0o700, exist_ok=True)
    flags = os.O_RDWR | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        fd = os.open(state / "review-records.jsonl", flags | (os.O_CREAT if write else 0), 0o600)
    except FileNotFoundError:
        if write:
            raise
        yield None
        return
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise UnavailableError("review record history must be an ordinary single-link file")
        fcntl.flock(fd, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        yield fd
    finally:
        os.close(fd)


def newest(fd, pr):
    result = {"review": None, "captain-word": None}
    rows = []
    if fd is None:
        return result, rows
    with os.fdopen(os.dup(fd), "rb") as stream:
        for line in stream:
            if not line.endswith(b"\n"):
                raise UnavailableError("review record history is incomplete; preserve and reconcile it before retrying")
            try:
                row = json.loads(line)
                validate(row)
            except (ValueError, TypeError, RecordError) as exc:
                raise UnavailableError(f"review record history is invalid ({exc}); preserve and reconcile it before retrying") from exc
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
        raise RecordError(f"cannot read author commit evidence: git {' '.join(args)} in {worktree}")
    return result.stdout.strip()


def git_rev_parse_tree(worktree, rev):
    result = git_run(worktree, "rev-parse", "--verify", f"{rev}^{{tree}}")
    if result.returncode:
        return None
    tree = result.stdout.strip()
    return tree if re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", tree) else None


class DatabaseIntegrityError(UnavailableError):
    """The no-mistakes SQLite file fails regular non-symlink single-link checks."""


CERT_COLS = {
    "reviewed_head", "reviewed_tree", "served_model",
    "loosens_deny_allow_list", "widens_guard",
    "customer_data_billing_spend", "protected_class", "review_certified_at",
}
STEP_COLS = {"run_id", "step_name", "status", "override_reason"}


def nm_db_path():
    root = Path(os.environ.get("NM_HOME") or Path.home() / ".no-mistakes")
    if not root.is_absolute():
        raise UnavailableError(f"relative NM_HOME {root} is not author evidence")
    db_path = root / "state.sqlite"
    try:
        info = os.lstat(db_path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise UnavailableError(f"cannot inspect no-mistakes database {db_path}: {exc}") from exc
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise DatabaseIntegrityError(f"no-mistakes database {db_path} must be an ordinary single-link regular file")
    return db_path


def nm_sqlite_uri(db_path):
    return (db_path.parent.resolve() / db_path.name).as_uri() + "?mode=ro"


def table_columns(db, table):
    exists = db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        (table,),
    ).fetchone()
    if not exists:
        return set()
    return {row[1] for row in db.execute(f"PRAGMA table_info({table})").fetchall()}


def repo_working_paths(worktree, meta):
    paths = []
    for raw in (str(worktree), meta.get("project", "")):
        if raw:
            paths.append(raw)
            try:
                real = os.path.realpath(raw)
                if real:
                    paths.append(real)
            except OSError:
                pass
    return list(dict.fromkeys(paths))


def provider_family(provider):
    return PROVIDER_FAMILIES.get(provider, "") if isinstance(provider, str) else ""


def resolve_served_reader(served_model, provider):
    if not isinstance(served_model, str) or not re.fullmatch(r"[^\s\x00]+", served_model):
        return None, "unknown"
    fam = model(served_model, "served_model")
    pf = provider_family(provider)
    if pf and fam != pf:
        fam = "unknown"
    return served_model, fam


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
        raise RecordError(f"cannot read task metadata {path}") from exc
    return task, fields


def derived_authors(home, pr, head, task, base):
    task, meta = task_metadata(home, task)
    worktree = Path(nonempty(meta.get("worktree"), "task worktree"))
    # The merge helper already binds the forge head; independently require the
    # actual objects and base locally, rather than trusting a typed commit list.
    try:
        git(worktree, "cat-file", "-e", f"{head}^{{commit}}")
        base_ref = git(worktree, "rev-parse", "--verify", f"{base}^{{commit}}")
    except RecordError as exc:
        fetch = shlex.join(["git", "-C", str(worktree), "fetch", "origin", base, head])
        raise RecordError(f"{exc}; fetch the exact forge base and head with: {fetch}, then retry the merge") from exc
    base_sha = git(worktree, "merge-base", head, base_ref)
    commits = [line.split("\x00", 1) for line in git(worktree, "log", "--format=%H%x00%s", f"{base_sha}..{head}").splitlines()]
    if not commits:
        raise RecordError("author commit group is empty; fetch the PR base and exact head before recording a read")
    groups = {}
    models = [meta.get("model") or "unknown"]
    state = state_dir(home)
    history = state / f"{task}.launch-models"
    prior = state / f"{task}.control-relaunch.meta-prior"
    try:
        if TASKLESS_SUBJECT is None and history.exists():
            entries = [line.split("\t") for line in history.read_text(encoding="utf-8").splitlines()]
            pending, seen = [meta.get("spawn_gen")], set()
            while pending:
                gen = pending.pop()
                if not gen or gen in seen:
                    continue
                seen.add(gen)
                for fields in entries:
                    if len(fields) == 3 and fields[0] == gen:
                        models.append(fields[2] or "unknown")
                        pending.append(fields[1])
        if TASKLESS_SUBJECT is None and prior.exists():
            fields = dict(line.split("=", 1) for line in prior.read_text(encoding="utf-8").splitlines() if "=" in line)
            models.append(fields.get("model") or "unknown")
    except (OSError, UnicodeError) as exc:
        raise RecordError(f"cannot read ship launch-model evidence for {task}") from exc
    if meta.get("model") or len(models) > 1 or any(not subject.startswith("no-mistakes(") for _, subject in commits):
        groups["ship"] = [modelled(value or "unknown", "ship model") for value in sorted(set(models))]
    prefixed = any(subject.startswith("no-mistakes(") for _, subject in commits)
    models = []
    unknown = modelled("unknown", "pipeline model")
    absent = {**unknown, "origin": "absent"}
    try:
        db_path = nm_db_path()
        if db_path is None:
            if prefixed or (meta.get("mode") or "no-mistakes") == "no-mistakes":
                models.append(absent)
        else:
            with contextlib.closing(sqlite3.connect(nm_sqlite_uri(db_path), uri=True)) as db:
                ai_cols = table_columns(db, "agent_invocations")
                if not ai_cols or not table_columns(db, "runs"):
                    raise sqlite3.OperationalError("no-mistakes database lacks runs or agent_invocations")
                has_role = "role" in ai_cols
                wp_list = repo_working_paths(worktree, meta)
                placeholders = ", ".join("?" for _ in wp_list)
                runs = db.execute(
                    f"SELECT id FROM runs WHERE pr_url = ? "
                    f"OR (branch = ? AND repo_id IN (SELECT id FROM repos WHERE working_path IN ({placeholders})))",
                    (pr, meta.get("branch", ""), *wp_list),
                ).fetchall()
                sel = "agent, model, model_provider" + (", role" if has_role else "")
                for (run_id,) in runs:
                    for row in db.execute(f"SELECT {sel} FROM agent_invocations WHERE run_id = ?", (run_id,)).fetchall():
                        agent, exact_model, provider = row[:3]
                        role = row[3] if has_role else None
                        if role in ("reader", "observer"):
                            continue
                        if not exact_model and not provider and agent != "claude":
                            models.append(absent)
                            continue
                        item = modelled(exact_model or ("claude" if agent == "claude" else "unknown"), "pipeline model")
                        # Only fresh database evidence supplies a provider; typed
                        # declarations and historical family fields never do.
                        # No provider fills an id that rejected_id() rejects.
                        pf = provider_family(provider)
                        if pf:
                            if item["family"] == "unknown":
                                if not rejected_id(exact_model):
                                    item["family"] = pf
                            elif item["family"] != pf:
                                item["family"] = "unknown"
                        models.append(item)
    except DatabaseIntegrityError:
        if prefixed or (meta.get("mode") or "no-mistakes") == "no-mistakes":
            models.append(unknown)
    except (UnavailableError, sqlite3.Error, OSError):
        models.append(unknown)
    if prefixed and not models:
        models.append(absent)
    for item in {(item["model"], item["family"], item.get("origin")): item for item in models}.values():
        groups.setdefault(f"no-mistakes:{item['family']}", []).append(item)
    return task, groups


CARRIED_FACT = "review carried from {head}: the live head is that reviewed change merged cleanly with its base"
AUTHORING_FACT = "reviewed by an authoring family ({families})"
CARRY_SCRATCH_PREFIX = ".review-carry-"
CARRY_SCRATCH_PID_RE = re.compile(r"^\.review-carry-([1-9][0-9]*)-")
CARRY_SCRATCH_MAX_AGE = 3600


def sweep_stale_carry_scratch(state):
    """Best-effort cleanup of leftover carry-over scratch directories after a killed run.

    Directories named `.review-carry-<pid>-*` are removed only when `<pid>` is
    proven dead (ESRCH). Legacy directories without a PID segment are removed
    only when older than CARRY_SCRATCH_MAX_AGE seconds.
    Symlinks, non-directories, and live PIDs are never touched.
    """
    now = time.time()
    try:
        entries = list(Path(state).iterdir())
    except OSError:
        return
    for entry in entries:
        name = entry.name
        if not name.startswith(CARRY_SCRATCH_PREFIX):
            continue
        try:
            info = entry.lstat()
        except OSError:
            continue
        if not stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode):
            continue
        match = CARRY_SCRATCH_PID_RE.match(name)
        pid = int(match.group(1)) if match else None
        if pid is not None and pid <= 0x7FFFFFFF:
            try:
                os.kill(pid, 0)
                continue
            except ProcessLookupError:
                pass
            except OSError:
                continue
        elif (now - info.st_mtime) < CARRY_SCRATCH_MAX_AGE:
            continue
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


def inspect_nm_reviews(home, pr, head, task, base, rows):
    """Inspect <NM_HOME>/state.sqlite for the newest certified tree-matching review for head."""
    _, meta = task_metadata(home, task)
    worktree = Path(nonempty(meta.get("worktree"), "task worktree"))
    has_external_at_head = any(row["kind"] == "review" and row["head"] == head for row in rows)
    try:
        db_path = nm_db_path()
        if db_path is None:
            return "absent", None, {}
        with contextlib.closing(sqlite3.connect(nm_sqlite_uri(db_path), uri=True)) as db:
            run_cols = table_columns(db, "runs")
            ai_cols = table_columns(db, "agent_invocations")
            if not run_cols or not {"agent", "model", "model_provider"} <= ai_cols:
                raise sqlite3.OperationalError("no-mistakes database lacks runs or agent_invocations author columns")
            if not (CERT_COLS | {"status", "review_approved_head_sha"} <= run_cols
                    and STEP_COLS <= table_columns(db, "step_results")):
                return "absent", None, {}
            select_cols = [
                "id", "reviewed_head", "reviewed_tree", "served_model",
                "loosens_deny_allow_list", "widens_guard",
                "customer_data_billing_spend", "protected_class", "review_certified_at",
                "status", "review_approved_head_sha",
            ]
            if "served_model_provider" in run_cols:
                select_cols.append("served_model_provider")
            order_clause = "created_at DESC, rowid DESC" if "created_at" in run_cols else "rowid DESC"
            wp_list = repo_working_paths(worktree, meta)
            placeholders = ", ".join("?" for _ in wp_list)
            candidates = [dict(zip(select_cols, row)) for row in db.execute(
                f"SELECT {', '.join(select_cols)} FROM runs "
                f"WHERE pr_url = ? OR ((pr_url IS NULL OR TRIM(pr_url) = '') AND branch = ? "
                f"AND repo_id IN (SELECT id FROM repos WHERE working_path IN ({placeholders}))) "
                f"ORDER BY {order_clause}",
                (pr, meta.get("branch", ""), *wp_list),
            ).fetchall()]
            protected, protected_runs = {}, []
            for rec in candidates:
                cert_at = rec["review_certified_at"]
                if rec["protected_class"] == "yes" and type(cert_at) is int and cert_at >= 0:
                    held = {"run_id": rec["id"], "reviewed_head": rec["reviewed_head"]}
                    protected.setdefault(rec["reviewed_tree"], held)
                    protected_runs.append(held)
            live_tree = git_rev_parse_tree(worktree, head)
            if live_tree is None:
                return "absent", None, protected
            if live_tree in protected:
                return "protected", protected[live_tree], protected
            for held in protected_runs:
                r_head = held["reviewed_head"]
                if (isinstance(r_head, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", r_head)
                        and carry_over_refusal(home, task, head, r_head, base, set()) is None):
                    return "protected", held, protected
            overridden_heads = set()
            for rec in candidates:
                run_id = rec["id"]
                sr_rows = db.execute(
                    "SELECT status, override_reason FROM step_results WHERE run_id = ? AND step_name = 'review'",
                    (run_id,),
                ).fetchall()
                overridden = any(sr[1] not in (None, "") for sr in sr_rows)
                if overridden and rec["reviewed_head"] == head:
                    return "absent", None, protected
                if rec["reviewed_head"] in overridden_heads:
                    continue
                if overridden:
                    overridden_heads.add(rec["reviewed_head"])
                if rec["status"] not in ("running", "completed", "ci_monitor_interrupted"):
                    continue
                cert_at = rec["review_certified_at"]
                if type(cert_at) is not int or cert_at < 0:
                    continue
                r_head = rec["reviewed_head"]
                r_tree = rec["reviewed_tree"]
                if not isinstance(r_head, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", r_head):
                    continue
                if r_head != rec["review_approved_head_sha"]:
                    continue
                if not isinstance(r_tree, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", r_tree):
                    continue
                if not sr_rows or overridden or any(sr[0] != "completed" for sr in sr_rows):
                    continue
                has_rhead = git_run(worktree, "cat-file", "-e", f"{r_head}^{{commit}}").returncode == 0
                rhead_tree = git_rev_parse_tree(worktree, r_head) if has_rhead else None
                others = {r["head"] for r in rows if r["kind"] == "review" and r["head"] != r_head}
                if r_head == head:
                    if r_tree != live_tree:
                        continue
                    if any(
                        git_run(worktree, "cat-file", "-e", f"{other}^{{commit}}").returncode
                        or git_run(worktree, "merge-base", "--is-ancestor", other, r_head).returncode
                        for other in sorted(others)
                    ):
                        continue
                    carried_from = None
                else:
                    if has_external_at_head or not has_rhead or rhead_tree != r_tree:
                        continue
                    if carry_over_refusal(home, task, head, r_head, base, others) is not None:
                        continue
                    carried_from = r_head
                if r_tree in protected:
                    return "protected", protected[r_tree], protected
                rubric = (
                    rec["loosens_deny_allow_list"],
                    rec["widens_guard"],
                    rec["customer_data_billing_spend"],
                    rec["protected_class"],
                )
                if any(val not in ("yes", "no") for val in rubric):
                    return "rejected", f"invalid rubric field value in no-mistakes run {run_id} at {r_head}; all four rubric fields must be yes or no", protected
                if rec["widens_guard"] == "yes":
                    return "rejected", f"widens_guard is yes in no-mistakes run {run_id} at {r_head}; requires independent review of a cited harm-model reassessment or captain-word", protected
                s_model, r_family = resolve_served_reader(rec["served_model"], rec.get("served_model_provider"))
                if not s_model or r_family == "unknown":
                    return "rejected", f"served model {rec['served_model'] or '(empty)'} has unknown reader family in no-mistakes run {run_id} at {r_head}; obtain an independent known-family review", protected
                return "qualified", {
                    "run_id": run_id,
                    "reviewed_head": r_head,
                    "reviewed_tree": r_tree,
                    "served_model": s_model,
                    "reader_family": r_family,
                    "loosens_deny_allow_list": rec["loosens_deny_allow_list"],
                    "widens_guard": rec["widens_guard"],
                    "customer_data_billing_spend": rec["customer_data_billing_spend"],
                    "protected_class": rec["protected_class"],
                    "review_certified_at": cert_at,
                    "carried_from": carried_from,
                }, protected
            return "absent", None, protected
    except DatabaseIntegrityError:
        return "absent", None, {}
    except (UnavailableError, sqlite3.Error, OSError) as exc:
        if any(row["kind"] == "review" for row in rows):
            return "absent", None, {}
        raise UnavailableError(f"cannot read no-mistakes database: {exc}") from exc


def check_readiness_for_verify(home, task, base, head, derived_families, pr=""):
    """Enforce Strict-tier pre-review readiness on every independent-review verification."""
    _, meta = task_metadata(home, task)
    worktree = Path(nonempty(meta.get("worktree"), "task worktree"))
    kind = meta.get("kind") or "ship"
    explicit_dir = meta.get("readiness_dir", "").strip()
    meta_path = state_dir(home) / f"{task}.meta"
    try:
        local_scopes = [] if TASKLESS_SUBJECT is not None else [
            line for line in meta_path.read_text().splitlines() if line.startswith("guard_design_scope=")]
    except (OSError, UnicodeError) as exc:
        raise VerificationError(f"guard readiness gate failed: cannot read task metadata {meta_path}") from exc
    if len(local_scopes) > 1:
        raise VerificationError(f"guard readiness gate failed: task metadata {meta_path} has duplicate or conflicting guard_design_scope entries")
    scope_meta = meta.get("guard_design_scope", "").strip()
    require_scope = kind != "ship"
    if explicit_dir:
        rdir = Path(explicit_dir)
        if not rdir.is_absolute() or ".." in rdir.parts or rdir.is_symlink() or not rdir.is_dir():
            raise VerificationError(
                f"guard readiness gate failed: readiness_dir {explicit_dir!r} must be a clean absolute non-symlink directory without '..' segments"
            )
        # Resolve intermediate symlinks up to the immediate parent (preserving a symlinked
        # `data` parent directory so `<origin>/state/<task>.meta` is always found) AND check
        # the fully resolved physical layout. Because `..` segments are forbidden above, both
        # layouts denote the exact same real directory with no invented lexical candidates.
        try:
            rdir_real = rdir.resolve(strict=True)
        except OSError as exc:
            raise VerificationError(f"guard readiness gate failed: readiness_dir {explicit_dir!r} cannot be resolved ({exc})") from exc
        parts = [c for c in rdir.parts[1:] if c and c != "."]
        cur = Path(rdir.anchor)
        for i, comp in enumerate(parts):
            if i < len(parts) - 1 and cur != Path(rdir.anchor) and cur.is_symlink():
                cur = cur.resolve(strict=True)
            cur = cur / comp
        origin_candidates = []
        seen_candidates = set()
        for cand_rdir in (cur, rdir_real):
            if cand_rdir.parent.name == "data":
                om = cand_rdir.parent.parent / "state" / f"{cand_rdir.name}.meta"
                om_key = os.path.normpath(str(om))
                if om_key not in seen_candidates:
                    seen_candidates.add(om_key)
                    origin_candidates.append(om)
        inherited_non_strict = None
        non_strict_disqualified = False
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
            origin_scopes = []
            origin_prs = []
            for raw_line in origin_lines:
                if "=" not in raw_line:
                    continue
                k, v = raw_line.split("=", 1)
                if k == "guard_design_scope":
                    origin_scopes.append(v.strip().lower())
                elif k == "pr":
                    origin_prs.append(v.strip())
            if len(origin_prs) > 1:
                raise VerificationError(f"guard readiness gate failed: originating task metadata {origin_meta} has duplicate pr entries")
            # Reconcile PR provenance for EVERY existing candidate (even unscoped or blank-scope
            # metadata) before skipping, so an earlier or later candidate with mismatched/missing
            # PR provenance permanently disqualifies inheriting a non-Strict exemption while still
            # preserving unconditional Strict propagation and explicit landing scopes.
            if not (pr and len(origin_prs) == 1 and origin_prs[0] == pr):
                non_strict_disqualified = True
                inherited_non_strict = None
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
                landing_scope = scope_meta.lower()
                if landing_scope != origin_scope:
                    raise VerificationError(
                        f"guard readiness gate failed: conflicting guard_design_scope between originating task ({origin_scope!r}) and landing record ({landing_scope!r})"
                    )
            elif origin_scope == "strict":
                # Originating Strict classification always propagates.
                scope_meta = "strict"
                inherited_non_strict = None
            elif not non_strict_disqualified:
                if inherited_non_strict is not None and inherited_non_strict != origin_scope:
                    raise VerificationError(
                        f"guard readiness gate failed: conflicting originating guard_design_scope ({inherited_non_strict!r} vs {origin_scope!r})"
                    )
                inherited_non_strict = origin_scope
        if not scope_meta and inherited_non_strict and not non_strict_disqualified:
            scope_meta = inherited_non_strict
    elif kind == "ship":
        data_root = Path(os.environ.get("FM_DATA_OVERRIDE") or home / "data")
        rdir = data_root / task
    else:
        # Cross-home landing records never fall back to a landing-local readiness directory.
        rdir = Path(os.devnull) / "nonexistent-cross-home-readiness-dir"
    cmd = [
        sys.executable, str(BIN / "fm-guard-readiness.py"), "check",
        "--auto", "--json",
        "--record-dir", str(rdir),
        "--repo-dir", str(worktree),
        "--base", base,
        "--head", head,
    ]
    if scope_meta:
        cmd.extend(["--scope", scope_meta])
    if require_scope:
        cmd.append("--require-scope")
    if derived_families:
        cmd.extend(["--derived-author-families", ",".join(sorted(derived_families))])
    cfg_override = os.environ.get("FM_GUARD_READINESS_CONFIG")
    if cfg_override:
        cmd.extend(["--config-file", cfg_override])
    result = subprocess.run(cmd, capture_output=True, text=True, check=False)
    try:
        parsed = json.loads(result.stdout)
    except ValueError as exc:
        detail = (result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}")[:200]
        raise VerificationError(f"guard readiness gate failed: unparseable output ({detail})") from exc
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        raise VerificationError("guard readiness gate failed: invalid result schema")
    if result.returncode != 0 or parsed.get("ok") is not True:
        reasons = parsed.get("reasons") or [f"exit {result.returncode}"]
        raise VerificationError(f"guard readiness gate failed: {'; '.join(str(r) for r in reasons)}")


def verify(records, rows, head, home, pr, task, base, review_only=False, plan=False, reviewed=None):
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
        return "captain-word", word
    nm_status, nm_data, nm_protected = (("absent", None, {}) if reviewed is not None
                                        else inspect_nm_reviews(home, pr, head, task, base, rows))
    nm_carried = nm_data["carried_from"] if nm_status == "qualified" else None
    eval_head = nm_carried or read_head
    extra_fails = (
        [i for i in range(start, len(rows)) if rows[i]["kind"] == "review"
         and rows[i]["head"] == nm_carried and rows[i]["verdict"] == "FAIL" and i not in fails]
        if nm_carried else []
    )
    ext_review = next((row for row in reversed(rows)
                       if row["kind"] == "review" and row["head"] == eval_head and not row.get("repair_lane")), None)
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
        _, meta = task_metadata(home, task)
        held = nm_protected.get(git_rev_parse_tree(Path(nonempty(meta.get("worktree"), "task worktree")), review["head"]))
        if held:
            raise VerificationError(
                f"protected class is yes in no-mistakes run {held['run_id']} at {held['reviewed_head']}, the tree of carried review head {review['head']}; Main/captain merge authority required",
                code="protected_class",
            )
        try:
            basis, evidence = verify({**records, "captain-word": None}, rows, head, home, pr, task, base,
                                     review_only, reviewed=review["head"])
        except VerificationError as exc:
            raise VerificationError(f"{mismatch} (no carry-over: the reads at {review['head']} do not qualify: {exc})") from exc
        return basis, {**evidence, "carried_from": review["head"],
                       "facts": [*evidence.get("facts", []), CARRIED_FACT.format(head=review["head"])]}

    if not at_word and not plan and nm_status == "protected":
        raise VerificationError(
            f"protected class is yes in no-mistakes run {nm_data['run_id']} at {nm_data['reviewed_head']}; Main/captain merge authority required",
            code="protected_class",
        )
    if not at_word and not plan and nm_status == "absent":
        if review is None and review_only:
            raise VerificationError(f"no independent review record at live head {head}; --review-only requires a PASS recorded with fm-review-record.py review, and a captain-word is not a substitute")
        if review is None:
            raise VerificationError("review record is missing; relay the review with fm-review-record.py review --pr URL, or record explicit captain merge words at the live head with fm-review-record.py captain-word (see --help), then retry the merge")
        if ext_review is None:
            if not can_carry:
                raise VerificationError(mismatch)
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

    def reader_family_of(row):
        if row.get("source") == "no-mistakes":
            return row["reader_family"]
        return model(row["reader_model"], "reader_model")

    passes = passes_at(rows, eval_head)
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
    pipeline_relief = (derived.get("no-mistakes:unknown") and derived.get("ship")
                       and all(a.get("origin") == "absent" for a in derived["no-mistakes:unknown"]))

    def relieved(group, authors, ships):
        return bool(group == "no-mistakes:unknown" and pipeline_relief and "unknown" not in ships
                    and all(a["model"] == "unknown" for a in authors if a["family"] == "unknown"))

    def unknown_need(group, authors, later, ships):
        two = f"{later}exact-head PASS reads of {'that' if later else 'this'} group from two different known reader families"
        if relieved(group, authors, ships):
            return (f"model family unknown needs one {later}exact-head PASS of {'that' if later else 'this'} group from a known reader family "
                    f"outside every ship family ({','.join(sorted(ships))}), or {two}; obtain the reads one of those rules needs")
        return f"model family unknown needs {two}; obtain reads until both families count"

    def unknown_reader_placeholder(group, authors, ships):
        return "OUTSIDE_SHIP_FAMILY_MODEL" if relieved(group, authors, ships) else "SECOND_KNOWN_FAMILY_MODEL"

    def fail_scope(failed):
        named = failed.get("covered_groups", list(failed["author_groups"]))
        scope = {}
        if "all" in named:
            scope = {group: list(groups[group]) for group in sorted(groups)}
            named = list(failed["author_groups"])
        pipeline = {group: {a["model"] for a in values} for group, values in derived.items()
                    if group.startswith("no-mistakes:")}
        current = {a["model"] for values in groups.values() for a in values
                   if a["model"] != "unknown" or a["family"] == "unknown"}
        for name in named:
            if name != "all" and not name.startswith("no-mistakes:"):
                scope.setdefault(name, list(groups.get(name, [])))
            for author in declared(name, failed["author_groups"].get(name, [])):
                homes = [name]
                if name == "all":
                    homes = [] if author["model"] in current else ["declared:all"]
                elif name.startswith("no-mistakes:") and author["model"] not in pipeline.get(name, ()):
                    moved = [group for group, models in pipeline.items()
                             if author["model"] != "unknown" and author["model"] in models]
                    for group in moved:
                        scope.setdefault(group, list(groups[group]))
                    homes = [] if moved else [name]
                for home in homes:
                    owed = scope.setdefault(home, list(groups.get(home, [])))
                    if author not in owed:
                        owed.append(author)
        return scope

    relief_used = []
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
        facts = ["pipeline author family not recorded"] if relief_used else []
        if authoring_read:
            facts.append(AUTHORING_FACT.format(families=",".join(sorted(authoring_read))))
        if row.get("carried_from"):
            facts.append(CARRIED_FACT.format(head=row["carried_from"]))
        return {**row, "facts": facts}

    def read_by(row, group, families):
        """The known reader family when row is a usable read of group, else None."""
        named = row.get("covered_groups", list(row["author_groups"]))
        key = group if group in row["author_groups"] else "all"
        declared_families = (
            {a["family"] for a in row["author_groups"].get(key, [])}
            if row.get("source") == "no-mistakes"
            else {a["family"] for a in declared(key, row["author_groups"].get(key, []))}
        )
        reader = reader_family_of(row)
        # An 'all' read is usable only when its typed evidence includes every
        # derived family; the old OpenAI-only declaration cannot hide Claude.
        required = derived_families | families if key == "all" else families
        usable = (group in named or "all" in named) and required <= declared_families and reader != "unknown"
        return reader if usable else None

    def uncovered(group, authors, reads, ships=ship_families):
        families = {a["family"] for a in authors}
        readers = set()
        external_readers = set()
        # Readers whose usable read of this group was part of a read of the whole
        # PR; on a mixed PR only they may cover their own family.
        self_readers = set()
        for row in reads:
            reader = read_by(row, group, families)
            if reader is None:
                continue
            readers.add(reader)
            if row.get("source") != "no-mistakes":
                external_readers.add(reader)
            if mixed and reads_whole_pr(row):
                self_readers.add(reader)
        # Known authors retain different-family coverage, except that in a mixed
        # PR a whole-PR read by an authoring family covers that family too.
        # Unknown builders and other unknown groups retain the two-reader
        # guarantee; only a derived unknown pipeline group whose ship families
        # are all known may use builder-independent single coverage.
        pipeline_read = relieved(group, authors, ships) and external_readers - ships
        if "unknown" in families and pipeline_read and len(readers) < 2:
            relief_used.append(group)
        authoring_read.update(f for f in families - {"unknown"} if not readers - {f} and f in self_readers)
        missing = sorted(f for f in families if (len(readers) < 2 and not pipeline_read
                                                 if f == "unknown" else not readers - {f} and f not in self_readers))
        if "unknown" in missing:
            unknown_outside[group] = readers or (ships if relieved(group, authors, ships) else set())
        return missing

    nm_pass = None
    if nm_status == "qualified":
        nm_pass = {
            "schema": "fm-review-record.v1",
            "kind": "review",
            "source": "no-mistakes",
            "pr": pr,
            "at": nm_data["review_certified_at"],
            "head": nm_data["reviewed_head"],
            "verdict": "PASS",
            "reader_model": nm_data["served_model"],
            "reader_family": nm_data["reader_family"],
            "author_groups": {group: [{"model": a["model"], "family": a["family"]} for a in authors]
                              for group, authors in derived.items()},
            "covered_groups": ["all"],
            "loosens_deny_allow_list": nm_data["loosens_deny_allow_list"],
            "widens_guard": nm_data["widens_guard"],
            "customer_data_billing_spend": nm_data["customer_data_billing_spend"],
            "protected_class": nm_data["protected_class"],
            "report": f"no-mistakes:{nm_data['run_id']}",
            "carried_from": nm_data["carried_from"],
        }
    ext_covered = False
    if ext_review is not None and not plan and model(ext_review["reader_model"], "reader_model") != "unknown":
        ext_covered = all(
            not uncovered(group, authors, passes)
            for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0]))
        )
    nm_only_covered = False
    if nm_pass is not None and not ext_covered:
        relief_used.clear()
        unknown_outside.clear()
        authoring_read.clear()
        nm_only_covered = all(
            not uncovered(group, authors, [nm_pass])
            for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0]))
        )
    relief_used.clear()
    unknown_outside.clear()
    authoring_read.clear()
    if can_carry and not nm_only_covered and not (nm_carried and ext_review is not None):
        return carry()

    # A FAIL stands until later exact-head PASS reads cover every group it read.
    for index in ([] if plan else fails + extra_fails):
        failed = rows[index]
        failed_head = failed["head"]
        scope = fail_scope(failed)
        ships = ship_families | {a["family"] for a in scope.get("ship", [])}
        for group, authors in scope.items():
            missing = uncovered(group, authors, passes_at(rows[index + 1:], failed_head), ships)
            if not missing:
                continue
            reason = (f"verdict is FAIL at {'live head ' + head if failed_head == head else failed_head} (reader {failed['reader_model']}, report {failed['report']}); "
                      f"no later exact-head PASS covers group {group}, family {','.join(missing)}, that this FAIL read; ")
            if "unknown" in missing:
                raise VerificationError(f"{reason}{unknown_need(group, authors, 'later ', ships)}, set each read's actual trigger answers and local report, then record each with: {env} {review_command(unknown_reader_placeholder(group, authors, ships), [group], {**groups, group: authors})}; or {captain_help}")
            raise VerificationError(f"{reason}record later exact-head PASS reads of that group from readers outside each of its families{mixed_note} with: {env} {review_command('OUTSIDE_FAMILY_MODEL', [group], {**groups, group: authors})}; or {captain_help}")
    if at_word:
        return "captain-word", with_facts(word)
    effective_passes = passes if ext_covered else (passes + ([nm_pass] if nm_pass else []))
    if plan:
        owed = []
        # The reader preference, best first: outside every author family, then outside every ship family.
        prefer = [sorted({a["family"] for authors in groups.values() for a in authors} - {"unknown"}),
                  sorted(ship_families - {"unknown"})]
        for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0])):
            missing = uncovered(group, authors, effective_passes)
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
    if nm_status == "rejected" and ext_review is None:
        raise VerificationError(nm_data)
    latest_head_review = next((row for row in reversed(rows)
                               if row["kind"] == "review" and row["head"] == eval_head), None)
    newest_reader_row = latest_head_review if latest_head_review is not None else ext_review
    unknown_reader = newest_reader_row is not None and model(newest_reader_row["reader_model"], "reader_model") == "unknown"
    for group, authors in sorted(groups.items(), key=lambda item: ("unknown" not in {a["family"] for a in item[1]}, item[0])):
        missing = uncovered(group, authors, effective_passes)
        if not missing:
            continue
        reason = f"model family unknown for newest reader {newest_reader_row['reader_model']}; " if unknown_reader else ""
        if "unknown" in missing:
            raise VerificationError(f"{reason}uncovered commit group {group}, family {','.join(missing)}; {unknown_need(group, authors, '', ship_families)}, set each read's actual trigger answers and local report, then record each with: {env} {review_command(unknown_reader_placeholder(group, authors, ship_families), [group], groups)}; or repair the author evidence so every author model has a known family, or {captain_help}")
        raise VerificationError(f"{reason}uncovered commit group {group}, family {','.join(missing)}; each author family needs an exact-head PASS reading this group whose reader_family is known and different from it{mixed_note} (see --help for unknown-pipeline coverage); obtain the named read, set its actual trigger answers and local report, then record it with: {env} {review_command('OUTSIDE_FAMILY_MODEL', [group], groups)}")
    if nm_pass is not None and not ext_covered:
        primary = nm_pass
    else:
        primary = {**ext_review, "carried_from": nm_carried,
                   "author_groups": {group: declared(group, authors)
                                     for group, authors in ext_review["author_groups"].items()}}
    if nm_pass is not None and not ext_covered and not nm_only_covered:
        primary = {**primary, "at": max(row["at"] for row in effective_passes)}
    if (ext_covered or nm_pass is None or not nm_only_covered) and unknown_reader:
        raise VerificationError(f"model family unknown for newest reader {newest_reader_row['reader_model']}; every group is covered by known-family reads, but the newest review must name a known reader family; obtain a reread from a known-family reader, set its actual trigger answers and local report, then record it with: {env} {review_command('KNOWN_FAMILY_MODEL', sorted(groups), groups)}")
    if review_only:
        trigger_rows = [row for row in (ext_review, latest_head_review) if row is not None]
        if nm_pass is not None and not ext_covered:
            trigger_rows.append(nm_pass)
        yes = [trigger for trigger in TRIGGERS if any(row.get(trigger) == "yes" for row in trigger_rows)]
        if yes:
            raise VerificationError(f"{', '.join(yes)} is yes at live head {head}; --review-only requires an independent PASS with no escalation trigger, and a captain-word is not a substitute")
    # Readiness binds to the live head even on carry-over and in-gate certifications; the worker refreshes it per head.
    check_readiness_for_verify(home, task, base, head, {a["family"] for a in derived.get("ship", [])}, pr=pr)
    return "independent-review", with_facts(primary)


def verification_json(pr, head, basis, row):
    evidence = {"schema": "fm-review-verification.v1", "ok": True, "basis": basis,
                "pr": pr, "head": head, "at": row["at"]}
    if basis == "captain-word":
        evidence["words"] = row["words"]
    else:
        external = row.get("source") != "no-mistakes"
        evidence.update(
            reader_model=row["reader_model"],
            reader_family=model(row["reader_model"], "reader_model") if external else row["reader_family"],
            author_groups={group: [{"model": author["model"], "family": author["family"]}
                                   for author in authors]
                           for group, authors in row["author_groups"].items()},
            report=row["report"])
        if not external:
            evidence.update(source="no-mistakes", protected_class=row["protected_class"])
        elif isinstance(row.get("report_sha256"), str) and row["report_sha256"]:
            evidence["report_sha256"] = row["report_sha256"]
        if row.get("carried_from"):
            evidence["carried_from"] = row["carried_from"]
    if row.get("facts"):
        evidence["facts"] = row["facts"]
    return evidence


def failure_json(kind, message, code=None):
    error = {"kind": kind, "message": message}
    if code:
        error["code"] = code
    return {"schema": "fm-review-verification.v1", "ok": False, "error": error}


def main():
    global TASKLESS_SUBJECT
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("review", "captain-word", "latest", "verify", "plan"):
        command = commands.add_parser(name, description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
        command.add_argument("--pr", required=True)
        if name != "latest":
            command.add_argument("--head", required=True)
        if name in ("verify", "plan"):
            command.add_argument("--task", required=True)
            command.add_argument("--base", required=True)
        if name == "review":
            command.add_argument("--covered-groups", help='JSON list of groups read, or ["all"]; defaults to author-groups keys')
            command.add_argument("--dod-grades-verified", action="store_true",
                                 help="assert that every mandatory Definition Of Done criterion was graded Passed")
            command.add_argument("--skill-receipt-sha256",
                                 help="64-hex sha256 digest of the verified session-record.jsonl skill receipt")
            command.add_argument("--repair-lane", action="store_true",
                                 help="exempt a gate-removal repair-lane PASS from DoD-grade and skill-receipt flags")
            for flag in ("verdict", "reader-model", "author-groups", "report", *(t.replace("_", "-") for t in TRIGGERS)):
                command.add_argument("--" + flag, required=True)
        if name == "captain-word":
            command.add_argument("--words", required=True)
        if name == "verify":
            command.add_argument("--taskless", action="store_true", help="verify a PR whose id names no task record; see the taskless paragraph above")
            command.add_argument("--review-only", action="store_true", help="require the recorded independent PASS itself; a captain-word is not a substitute")
            command.add_argument("--json", action="store_true", help="print one fm-review-verification.v1 object built from the same locked read")
    args = parser.parse_args()
    emit_json = getattr(args, "json", False) or args.command == "plan"
    try:
        home = task_home()
        if args.command in ("verify", "plan") and not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", args.base):
            raise RecordError("author evidence requires --base with the forge's exact full base commit SHA (40 or 64 hex)")
        if getattr(args, "taskless", False):
            record = task_record_path(home, args.task)
            if os.path.lexists(record):
                raise RecordError(f"--taskless needs an id with no task record, and {record} exists; verify {args.task} without --taskless")
            TASKLESS_SUBJECT = {"worktree": str(home), "model": "unknown"}
        pr = canonical_pr(args.pr)
        row = {"schema": "fm-review-record.v1", "kind": args.command, "pr": pr, "at": int(time.time())}
        if args.command == "review":
            try:
                groups = json.loads(args.author_groups)
            except ValueError as exc:
                raise RecordError("author_groups must be a JSON object of commit groups and model lists") from exc
            if isinstance(groups, dict):
                groups = {group: [modelled(a, "author_groups model") for a in authors] if isinstance(authors, list) else authors
                          for group, authors in groups.items()}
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
            if args.verdict == "PASS":
                if args.repair_lane:
                    row["repair_lane"] = True
                else:
                    if not args.dod_grades_verified:
                        raise RecordError("PASS review requires --dod-grades-verified (or --repair-lane for a gate-removal PR)")
                    if "skill_receipt_sha256" not in row:
                        raise RecordError("PASS review requires --skill-receipt-sha256 with a 64-hex sha256 digest (or --repair-lane for a gate-removal PR)")
                    row["dod_grades_verified"] = True
        elif args.command == "captain-word":
            row.update(head=args.head, words=args.words)
        write = args.command in ("review", "captain-word")
        if write:
            validate(row)
        if args.command == "review":
            row.setdefault("covered_groups", list(groups))
            if any(g != "all" and g not in groups for g in row["covered_groups"]):
                raise RecordError("covered_groups must name author groups or all")
            row["report_sha256"] = report_digest(args.report, args.verdict, args.head)
        if args.command == "captain-word":
            refuse_away(state_dir(home))
    except RecordError as exc:
        if emit_json:
            print(json.dumps(failure_json("invalid-input", str(exc)), separators=(",", ":")))
        else:
            print(f"error: {exc}")
        return 2
    try:
        with ledger(write, home) as fd:
            records, rows = newest(fd, pr)
            if write:
                data = (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii")
                if os.write(fd, data) != len(data):
                    raise UnavailableError("partial review record append; preserve history for reconciliation before retrying")
                os.fsync(fd)
                print(f"recorded: {args.command}")
            elif args.command == "latest":
                print(json.dumps(records, separators=(",", ":")))
            elif args.command == "plan":
                _, evidence = verify(records, rows, args.head, home, pr, args.task, args.base, plan=True)
                print(json.dumps({"schema": "fm-review-plan.v1", "ok": True, "pr": pr, "head": args.head, **evidence},
                                 separators=(",", ":")))
            else:
                basis, evidence = verify(records, rows, args.head, home, pr, args.task, args.base, args.review_only)
                if emit_json:
                    print(json.dumps(verification_json(pr, args.head, basis, evidence), separators=(",", ":")))
                else:
                    print(f"review: {'PASS' if basis == 'independent-review' else basis}")
                    for fact in evidence.get("facts", []):
                        print(f"review: {fact}")
    except VerificationError as exc:
        if emit_json:
            print(json.dumps(failure_json("not-qualified", str(exc), exc.code), separators=(",", ":")))
        else:
            print(f"error: {exc}; inspect review-records.jsonl in the PR task home before retrying")
        return 1
    except (UnavailableError, RecordError, OSError) as exc:
        if emit_json:
            print(json.dumps(failure_json("unavailable", str(exc)), separators=(",", ":")))
        else:
            print(f"error: {exc}; inspect review-records.jsonl in the PR task home before retrying")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
