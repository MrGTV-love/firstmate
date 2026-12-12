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
--continuation prints "no" only when the transcript shows the Stop hook
feedback carrying that nonce and, after it, new input to the session: the turn
now ending is then known to be a later one. It prints "yes" when nothing after
that feedback is new input, which is the turn end of the continuation the
stamped reason forced, "unknown" when the feedback is not there intact or only
damage follows it, and nothing when the transcript cannot be read.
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
    return entry if isinstance(entry, dict) and isinstance(entry.get("type"), str) else None


def transcript_tail(path):
    """Yield the transcript's entries newest first, reading backwards only as far as needed.

    A non-blank line that is not a JSON object with a type yields None: a
    damaged entry could be the current turn's boundary, so no caller takes it
    for anything else.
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


def user_text(content):
    """Return a Claude user entry's text, "" for tool results, None when its content is malformed."""
    if isinstance(content, str):
        return content or None
    if not isinstance(content, list) or not content:
        return None
    if not all(isinstance(b, dict) and b.get("type") in ("text", "image", "document", "tool_result") for b in content):
        return None
    if any(b["type"] == "tool_result" for b in content):
        return ""
    texts = [b.get("text") if b["type"] == "text" else f"({b['type']})" for b in content]
    return " ".join(texts) if all(isinstance(t, str) for t in texts) else None


def entry_role(harness, entry, stamp):
    """Say what an entry is to the continuation stamped with stamp.

    "mine"     the harness's own record of the Stop hook feedback carrying stamp
    "hook"     another Stop hook feedback: a wake, or a hook that blocked the same stop
    "input"    other new input: a captain message, an interruption, a notification
    "output"   the model's own output
    "damaged"  an entry whose role its malformed content hides
    None       anything else: tool results, skill bodies, compaction summaries, bookkeeping
    A captain message never qualifies as feedback, even if it quotes the stamp.
    """
    if entry is None:
        return "damaged"
    kind = entry["type"]
    if harness == "agy":
        if kind == "PLANNER_RESPONSE":
            return "output"
        if kind not in ("USER_INPUT", "SYSTEM_MESSAGE"):
            return None
        text = entry.get("content")
        if not isinstance(text, str) or not text:
            return "damaged"
        if kind == "USER_INPUT" or FEEDBACK_PREFIX[harness] not in text:
            return "input"
        return "mine" if stamp in text else "hook"
    if kind != "user":
        return "output" if kind == "assistant" else None
    message = entry.get("message")
    text = user_text(message.get("content")) if isinstance(message, dict) else None
    if text is None:
        return "damaged"
    if not text or entry.get("isCompactSummary") is True:
        return None
    if entry.get("isMeta") is not True:
        return "input"
    if not text.startswith(FEEDBACK_PREFIX[harness]):
        return None
    return "mine" if stamp in text else "hook"


def is_continuation(harness, transcript, nonce):
    """Say whether the turn now ending is the continuation stamped with nonce.

    "no" rests on two things read intact: this check's own feedback, and new
    input after it. Whatever else the transcript holds or lost, a correction
    alone can therefore never lead to another one. Hooks that block the same
    stop record their feedback side by side, so another hook's feedback is new
    input only once the model has answered in between.
    """
    stamp = f"CAPTAIN ASK CHECK [{nonce}]"
    later = hook = damaged = False
    for entry in transcript_tail(transcript):
        role = entry_role(harness, entry, stamp)
        if role == "mine":
            return "no" if later else "unknown" if damaged else "yes"
        later = later or role == "input" or (role == "output" and hook)
        hook = hook or role == "hook"
        damaged = damaged or role == "damaged"
    return "unknown"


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
            text = entry.get("content")
            return text if isinstance(text, str) else ""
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
