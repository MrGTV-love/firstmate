#!/usr/bin/env python3
"""Flag a captain-facing reply that ends by asking the captain to choose or confirm.

Usage:
  fm-captain-ask-check.py --text [--nonce <id>] < reply-text
  fm-captain-ask-check.py --agy-transcript <transcript.jsonl> [--nonce <id>]
  fm-captain-ask-check.py --continuation <claude|agy> <transcript.jsonl> <nonce>

When the closing paragraph of the reply hands the captain the next step - asks
them to pick between options, approve, or confirm, or defers to their word with
or without a question mark - print the corrective continuation reason on
stdout; otherwise print nothing.
The supported ask forms are the English ASK_PATTERNS below, matched per line
of the closing paragraph (plus the paragraph before it when the closing one is
only a list) outside code fences and blockquotes.
The detector only finds the ask; the continuation makes the agent, which holds
the accepted objective and the evidence, judge whether the ask is genuine, so
neither authority nor plausibility is ever judged lexically here.
--agy-transcript reads the newest PLANNER_RESPONSE of an agy transcript.
--nonce stamps the reason so its forced continuation can be recognized.
--continuation prints "yes" when the newest turn-starting entry of the
transcript is the Stop hook feedback carrying that nonce, which is true only at
the turn end of the continuation the stamped reason forced, "unknown" when a
damaged entry hides that boundary, "no" when the newest turn start is known to
be another turn, and nothing when the transcript cannot be read.
Exit status is always 0, so a turn-end adapter can never block on a failure of
this script; an unreadable input is treated as no ask.
docs/turnend-guard.md "Captain ask check" owns the contract.
"""

import json
import os
import re
import sys

READ_BLOCK = 1 << 16  # bytes per backward read step; reading continues as far as needed
NONCE_RE = re.compile(r"[0-9a-f]{16}")  # the hook's nonce: 8 random bytes as 16 lowercase hex characters

# Each pattern matches a request that the captain pick, approve, or confirm, or
# a deferral of the next step to the captain's word.
ASK_PATTERNS = [
    r"\bwould you (?:like|prefer|rather)\b",
    r"\bdo you (?:want|prefer|need me)\b",
    r"\b(?:want|like) me to\b",
    r"\b(?:shall|should|may) i\b.*\?",
    r"\bdo you (?:approve|ratify|agree|accept|confirm|authorize)\b",
    r"\blet me know (?:if|whether|which|how|when|what)\b",
    r"\b(?:tell|let) me (?:if|whether|which)\b",
    r"\bsay \"\"",
    r"\breply (?:with )?(?:\"\"|yes\b|no\b|go\b|ok\b)",
    r"\b(?:it's|it is|that's|this is) (?:your|the captain's) (?:call|choice|pick)\b",
    r"\byour (?:call|choice|pick) ?[:?]",
    r"^decision (?:needed|for you) ?:",
    r"\bif you(?:'d| would)? (?:like|want|prefer)\b[^.!?]*\bi(?: (?:can|could|will)|'ll)\b",
    r"\b(?:approve|confirm|authorize|okay|ok)\b.*\?",
    r"\bplease (?:confirm|approve|advise|decide|choose|pick)\b",
    r"\bor\b[^.!?]{0,160}\?$",
    r"\bwhich (?:option|path|one|approach)\b[^.!]*\?",
    r"\bwhich (?:do|would|should) (?:you|i|we)\b",
    r"\bwhich \w+ (?:should|do|would|shall)\b",
    r"\b(?:go ahead|proceed)\b.*\?",
    r"\bor (?:should|shall|do|would) (?:i|you|we)\b",
    # Deferrals: the next step waits on the captain's word, with or without a question.
    r"\b(?:await\w*|waiting|pending|standing by|holding|ready|until|paused|pause)\b(?:(?!\b(?:no|not|nothing|never)\b)[^.!?]){0,160}?\b(?:the owner's|your)\b[^.!?]{0,120}?\b(?:approval|confirmation|sign-off|word|go-ahead|go|call|decision|review|choice)\b",
    r"\bawaits? (?:your |the owner's )?approval\b",
    r"\bwaiting on you\b",
    r"\bbring (?:it |them )?(?:to )?you\b[^.!?]*\b(?:for|to (?:lock|approve|decide|pick|choose))\b",
    r"\b(?:rulings?|decisions?|calls?|choices?|questions?) (?:\([^)]*\) )?for you\b",
    r"\bneed\b[^.!?]{0,60}\bfrom you\b",
    r"\bif you want\b[^.!?]*,\s*(?:run|say|reply|tell me|let me know)\b",
    r"\bfor (?:the owner's|your) (?:\S+ ){0,3}?(?:approval|confirmation|sign-off|call|decision|review)\b",
    r"\bwhenever you(?:'re| are)? (?:give|say|want|wish|like|decide|approve|confirm|ready)\b",
    r"\bsay (?:the word|when|whether)\b",
    r"\bsay \S{1,20} or \S{1,20}\b",
    r"\breply\b[^.!?]*\b(?:and|then) i(?: will|'ll)\b",
    r"\byou can reply\b",
    r"\bso you can (?:decide|approve|lock|choose|pick|confirm|sign off|review)\b",
    r"\bif you(?:'d| would) like\b",
    r"^needs input ?:",
    r"\bready for merge \S+",
]
ASK_RE = re.compile("|".join(ASK_PATTERNS))
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
LIST_RE = re.compile(r"^(?:[-*+]|[0-9]+[.)])\s")

# How each harness records a blocking Stop hook's reason in its transcript.
FEEDBACK_PREFIX = {
    "claude": "Stop hook feedback:",
    "agy": "Stop hook blocked termination:",
}

REASON = """CAPTAIN ASK CHECK{nonce} - your reply's closing reads as asking the captain to choose or confirm:
  {line}
The captain has already read it; settle it now so the captain is never handed a choice whose answer is already fixed.
First, is anything asked now? A line that reports an ask made earlier ("The previous response asked: ...") or a step already finished ("... you approved it and it is now complete") asks nothing now: reply with one line starting "Correction:" that says no ask remains, and take no action.
Otherwise, authority: the ask is genuine only if the next step needs the captain's word - a destructive, irreversible or security-sensitive action, a credential or login, spend outside a grant, a merge the standing merge rule does not cover, a product, design or policy pick only the captain can make, or a fact only the captain holds.
A confirmation of anything else is a rubber stamp, however many options it offers. If you are unsure whether the next step needs the captain's word, treat the ask as genuine.
Then, plausibility: an option is implausible when it abandons, pauses or narrows accepted unfinished work, keeps a known defect or debt, or is one you would not recommend on current evidence.
If the ask is not genuine, reply with one line starting "Correction:" that withdraws it, asks nothing, and names the path you are taking, then take it.
If the ask is genuine and offered an implausible option, drop that option and judge authority again on the options left. When none of them needs the captain's word, withdraw the ask as above: asking the captain to confirm the only plausible option is itself a rubber stamp. When an option left needs the captain's word, reply with one line starting "Correction:" that restates the ask with only those options; it stays an ask even when one option remains, so take no action that needs the captain's word.
If the ask is genuine and every option is plausible, reply with exactly "Ask stands." and nothing else."""


def closing_paragraph(text):
    """Return the closing lines outside fences and blockquotes.

    That is the last non-empty paragraph, plus the paragraph before it when the
    last one is only list items, so an option list keeps its question.
    """
    paragraphs, current, fence = [], [], ""
    for raw in text.splitlines():
        mark = FENCE_RE.match(raw)
        if fence:
            if mark and mark.group(1)[0] == fence[0] and len(mark.group(1)) >= len(fence):
                fence = ""
            continue
        if mark:
            fence = mark.group(1)
            continue
        line = raw.strip()
        if line.startswith(">"):
            continue
        if not line:
            if current:
                paragraphs.append(current)
                current = []
            continue
        current.append(line)
    if current:
        paragraphs.append(current)
    if not paragraphs:
        return []
    if len(paragraphs) > 1 and all(LIST_RE.match(line) for line in paragraphs[-1]):
        return paragraphs[-2] + paragraphs[-1]
    return paragraphs[-1]


def normalize(line):
    """Lowercase, unify quotes, drop emphasis, and empty every quoted span.

    An ask quoted inline is an example, not a request, so quoted text never
    matches; "say" and "reply" forms match the emptied quotes that follow them.
    """
    line = line.replace("‘", "'").replace("’", "'").replace("“", '"').replace("”", '"')
    line = re.sub(r"[*_`]", "", line)
    line = re.sub(r'"[^"]*"', '""', line)
    # A single-quoted span opens at a quote with no letter, digit or apostrophe
    # before it and closes at a quote with none after it, so the apostrophes in
    # "I'll" or "captain's" never open or close one.
    line = re.sub(r"(?<![\w'])'[^'\n]{1,60}'(?![\w'])", '""', line)
    return re.sub(r"\s+", " ", line).strip().lower()


def find_ask(text):
    """Return the first closing-region line that asks the captain, or None."""
    for line in closing_paragraph(text):
        if ASK_RE.search(normalize(line)):
            return line
    return None


def parse_entry(raw):
    try:
        entry = json.loads(raw)
    except ValueError:
        return None
    return entry if isinstance(entry, dict) else None


def transcript_tail(path):
    """Yield the transcript's entries newest first, reading backwards only as far as needed.

    A non-blank line that is not a JSON object yields None: a damaged entry
    could be the current turn's boundary, so callers treat it as indeterminate
    rather than reading past it into an earlier turn.
    """
    with open(path, "rb") as handle:
        handle.seek(0, os.SEEK_END)
        pos, rest = handle.tell(), b""
        while pos > 0:
            step = min(READ_BLOCK, pos)
            pos -= step
            handle.seek(pos)
            lines = (handle.read(step) + rest).split(b"\n")
            rest = lines[0]
            for raw in reversed(lines[1:]):
                if raw.strip():
                    yield parse_entry(raw)
        if rest.strip():
            yield parse_entry(rest)


def entry_text(entry):
    """Return an entry's text content across both harness shapes."""
    content = entry.get("content")
    if content is None:
        content = (entry.get("message") or {}).get("content")
    if isinstance(content, list):
        if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None
        content = " ".join(b.get("text", "") for b in content if isinstance(b, dict))
    return content if isinstance(content, str) else None


def turn_start(harness, entry):
    """Classify an entry that starts a model turn as "feedback" or "other".

    Only the harness's own record of a blocking Stop hook counts as feedback:
    a meta user entry starting with the prefix on Claude, a SYSTEM_MESSAGE on
    agy. A captain message never qualifies, even if it quotes the feedback.
    Entries that do not start a turn return None.
    """
    if harness == "claude":
        if entry.get("type") != "user":
            return None
        text = entry_text(entry)
        if text is None:
            return None
        meta = entry.get("isMeta") is True
        return "feedback" if meta and text.startswith(FEEDBACK_PREFIX[harness]) else "other"
    kind = entry.get("type")
    if kind == "SYSTEM_MESSAGE":
        return "feedback" if FEEDBACK_PREFIX[harness] in (entry_text(entry) or "") else "other"
    return "other" if kind == "USER_INPUT" else None


def is_continuation(harness, transcript, nonce):
    """"yes" when the newest turn start is Stop hook feedback stamped with nonce,
    "unknown" when a damaged entry is reached first, otherwise "no"."""
    stamp = f"CAPTAIN ASK CHECK [{nonce}]"
    for entry in transcript_tail(transcript):
        if entry is None:
            return "unknown"
        kind = turn_start(harness, entry)
        if kind is not None:
            return "yes" if kind == "feedback" and stamp in (entry_text(entry) or "") else "no"
    return "no"


def agy_last_reply(transcript):
    """Return the current turn's reply: the newest PLANNER_RESPONSE after the newest turn start.

    A turn start (USER_INPUT or SYSTEM_MESSAGE) reached first means the current
    turn has no reply, so nothing from an earlier turn is ever returned; a
    damaged entry reached first leaves the turn unknown, so nothing is returned.
    """
    for entry in transcript_tail(transcript):
        if entry is None:
            return ""
        kind = entry.get("type")
        if kind == "PLANNER_RESPONSE":
            return entry_text(entry) or ""
        if kind in ("USER_INPUT", "SYSTEM_MESSAGE"):
            return ""
    return ""


def main(argv):
    args = list(argv)
    nonce = ""
    if "--nonce" in args:
        at = args.index("--nonce")
        nonce = args[at + 1] if at + 1 < len(args) else ""
        del args[at:at + 2]
    try:
        if args[:1] == ["--continuation"] and len(args) == 4:
            harness, transcript, marked = args[1:]
            if harness in FEEDBACK_PREFIX and NONCE_RE.fullmatch(marked):
                print(is_continuation(harness, transcript, marked))
            return 0
        if args[:1] == ["--text"]:
            text = sys.stdin.read()
        elif args[:1] == ["--agy-transcript"] and len(args) == 2:
            text = agy_last_reply(args[1])
        else:
            print(__doc__.strip().splitlines()[2], file=sys.stderr)
            return 0
        line = find_ask(text)
    except Exception:  # pylint: disable=broad-except - fail open by contract
        return 0
    if line:
        stamp = f" [{nonce}]" if NONCE_RE.fullmatch(nonce) else ""
        print(REASON.format(line=line, nonce=stamp))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
