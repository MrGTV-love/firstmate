"""fm_correct_regex_lint.py - regex-text classifiers for fm-correct-lint.py's parser-over-regex checks (6-7).

Each takes a regex's source text and returns the span that parses a structured format, or None. fm-correct-lint.py
owns the rule, the shell and awk lexers, the allow annotation, and the disclosed misses.
"""
from __future__ import annotations

import re

# WS_RUN_RE spans regex text matching only whitespace: blanks, escapes, all-blank [...] or groups, quantified (BRE or ERE).
REGEX_QUANT = r"(?:\\?[*+?]|\\?\{[0-9,]*\\?\})*"
WS_CHAR = r"\\?[ \t]|\\(?:[stnrfvh]|x(?:20|0[9A-Da-d]))"
WS_ATOM = rf"(?:{WS_CHAR}|\[(?:{WS_CHAR}|\[:(?:space|blank):\])+\]){REGEX_QUANT}"
WS_RUN_RE = re.compile(rf"(?:{WS_ATOM}|\((?:\?:)?{WS_ATOM}(?:\|?{WS_ATOM})*\){REGEX_QUANT})*")
HTML_OPEN_RE = re.compile(r"(?<!\?P)(?<!\\g)(?<!\(\?)<(?P<slash>\\?/[?*]?)?"
                          r"(?P<name>[A-Za-z][A-Za-z0-9-]*|\[(?:a-z|A-Z)|\\w)")
HTML_CLOSE_RE = re.compile(r"(?:\\[^>]|\[[^\]>]*\]|\(\?P<\w+>|[^<>\[\\])*(?:\[\^[^\]>]*)?(?<![-=])\\?>")  # or [^>]
HTML_ATTR_RE = re.compile(rf"[^<>\s\\]*{WS_ATOM}[\w:-]+(?:{WS_ATOM})?=")
# A left operand before `<`: a word character or a class of them (cpu<, \w+<, [a-z]+<), not an escape such as \b or \s.
COMPARE_LHS_RE = re.compile(r"(?:(?<!\\)\w|\\[wd]|\[(?:\\[wd]|[\w.-])+\])(?:[*+?]|\{[\d,]*\})?\)?$")
# Elements whose bare opener (<div) is markup; names that are also ordinary words (time, data) need more evidence.
HTML_ELEMENTS = frozenset("""a abbr article aside audio b blockquote body br button canvas div dl em fieldset figure footer
    form h1 h2 h3 h4 h5 h6 head header hr html i iframe img input label li link meta nav noscript ol option p pre script
    section select span strong style svg table tbody td textarea tfoot th thead title tr ul video""".split())


def json_key_pattern(text: str) -> tuple[int, int] | None:
    """Span from a quoted single-line key's opening quote through the colon after it, or None."""
    q = text.find('"')
    while q != -1 and (close := text.find('"', q + 1)) != -1:
        body = text[q + 1:close - (text[close - 1] == "\\")]  # a trailing backslash allows \"key\"
        j = WS_RUN_RE.match(text, close + 1 + (text[close + 1:close + 2] == ")")).end()  # ("key") is a closed group
        if body and "\n" not in body and body[0] not in " \t" and body[-1] not in " \t" and text[j:j + 2].lstrip("\\")[:1] == ":":
            return (q, j)
        q = close
    return None


def html_tag_pattern(text: str) -> tuple[int, int] | None:
    """Span of a tag opener with evidence of markup: a slash, a later `>`, an attribute, a name class, or a known element.
    A `<` after a left operand compares (cpu<limit) unless a slash or its own `>` closes a tag."""
    for m in HTML_OPEN_RE.finditer(text):
        lt, end, close = m.start(), m.end(), HTML_CLOSE_RE.match(text, m.end())
        compares = COMPARE_LHS_RE.search(text, max(0, lt - 40), lt)
        if m["slash"] or close and (not compares or close.end() == end + 1 or not text[close.end() - 2].isalnum()) or (
                not compares and (not m["name"][0].isalpha() or m["name"].lower() in HTML_ELEMENTS or HTML_ATTR_RE.match(text, end))):
            return (lt, end - 1)
    return None


def python_syntax_pattern(text: str) -> tuple[int, int] | None:
    """Span of def/class/import at a word start then whitespace (after any `)` or `|alt`), or isinstance(."""
    for kw in ("def", "class", "import", "isinstance"):
        for k in (k for k in range(len(text)) if text.startswith(kw, k)):
            prev, e = text[k - 1:k], k + len(kw)
            if (prev.isalnum() or prev == "_") and text[k - 2:k - 1] != "\\":  # \b and friends count as a boundary
                continue
            while kw != "isinstance" and text[e:e + 1] in (")", "|"):
                alt, e = text[e] == "|", e + 1
                while alt and (text[e:e + 1].isalnum() or text[e:e + 1] == "_"):
                    e += 1
            opener = next((o for o in ("(", "\\(") if text.startswith(o, e)), "")
            end = e + len(opener) if kw == "isinstance" else WS_RUN_RE.match(text, e).end()
            if end > e:
                return (k, end - 1)
    return None
