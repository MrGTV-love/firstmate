"""fm_correct_regex_lint.py - regex-text classifiers for fm-correct-lint.py's parser-over-regex checks (6-7).

Each takes a regex's source text and returns the span that parses a structured format, or None. fm-correct-lint.py
owns the rule, the shell and awk lexers, the allow annotation, and the disclosed misses.
"""
from __future__ import annotations

import re

# A blank is regex text matching one whitespace character: a blank, an escape, or a class of only those; [^\S\n] is one.
WS_CHAR = r"\\?[ \t]|\\(?:[stnrfvhR]|x(?:20|0[9A-Da-d])|u00(?:20|0[9A-Da-d])|0(?:40|1[1-5]))"
BLANK = (rf"(?:{WS_CHAR}|\[(?:{WS_CHAR}|\[:(?:space|blank):\])+\]"
         r"|\[\^(?=(?:\\[^S]|[^\]\\]){0,40}\\S)(?:\\.|[^\]\\])*\])(?:[*+?]|\\[+?]|\\?\{[0-9,]*\\?\})*")
BLANK_RE = re.compile(BLANK)
# A gap token is a blank, a \b, a group opener, `)`, `|`, or a quantifier on a group: nothing that matches other text.
GAP_TOKEN_RE = re.compile(rf"{BLANK}|\\b|\((?:\?(?:[aiLmsux-]*:|=|P?<\w+>))?|[)|*+?]|\{{[0-9,]*\}}")
COLON_RE = re.compile(r"\\?:|\[(?::=?|=:)\]")
CALL_RE = re.compile(r"\\?\(")
# A tag opener, its name optionally in a group (<(\w+)>); a URL in angle brackets (<https://...>) is not one.
HTML_OPEN_RE = re.compile(r"(?<!\?P)(?<!\\g)(?<!\(\?)<(?P<slash>\\?/[?*]?)?(?:\((?:\?:|\?P<\w+>)?)?(?![\w-]*s?\??:/)"
                          r"(?P<name>[A-Za-z][A-Za-z0-9-]*|\[(?:a-z|A-Z)|\\w)")
HTML_CLOSE_RE = re.compile(r"(?:\\[^>]|\[[^\]>]*\]|\(\?P<\w+>|[^<>\[\\])*(?:\[\^[^\]>]*)?(?<![-=])\\?>")  # or [^>]
HTML_ATTR_RE = re.compile(rf"[^<>\s\\]*{BLANK}[\w:-]+(?:{BLANK})?=")
# A left operand before `<`: a word character or a class of them (cpu<, \w+<, [a-z]+<), not an escape such as \b or \s.
COMPARE_LHS_RE = re.compile(r"(?:(?<!\\)\w|\\[wd]|\[(?:\\[wd]|[\w.-])+\])(?:[*+?]|\{[\d,]*\})?\)?$")
# Elements whose bare opener (<div) is markup; names that are also ordinary words (time, data) need more evidence.
HTML_ELEMENTS = frozenset("""a abbr article aside audio b blockquote body br button canvas div dl em fieldset figure footer
    form h1 h2 h3 h4 h5 h6 head header hr html i iframe img input label li link meta nav noscript ol option p pre script
    section select span strong style svg table tbody td textarea tfoot th thead title tr ul video""".split())


def gap_end(text: str, i: int) -> int:
    """Offset just past the regex text from i that can match only whitespace, through groups but not past their `|`."""
    depth = 0
    while (m := GAP_TOKEN_RE.match(text, i)) and (m[0] != "|" or depth):
        depth = depth + 1 if m[0][0] == "(" else max(0, depth - (m[0] == ")"))
        i = m.end()
    return i


def json_key_pattern(text: str) -> tuple[int, int] | None:
    """Span from a quoted single-line key's opening quote through the colon after it, or None."""
    q = text.find('"')
    while q != -1 and (close := text.find('"', q + 1)) != -1:
        body = text[q + 1:close - (text[close - 1] == "\\")]  # a trailing backslash allows \"key\"
        j = gap_end(text, close + 1)
        if body and "\n" not in body and body[0] not in " \t" and body[-1] not in " \t" and COLON_RE.match(text, j):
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
            m = CALL_RE.match(text, e) if kw == "isinstance" else BLANK_RE.search(text, e, gap_end(text, e))
            if m:
                return (k, m.end() - 1)
    return None
