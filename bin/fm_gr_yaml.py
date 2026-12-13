#!/usr/bin/python3 -IB
"""Strict fail-closed YAML subset parser for GitHub workflows and composite actions."""
class YamlParseError(ValueError):
    pass


def _yaml_strip_comment(s):
    in_sq = False
    in_dq = False
    i = 0
    n = len(s)
    while i < n:
        ch = s[i]
        if in_sq:
            if ch == "'":
                if i + 1 < n and s[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch == "#" and (i == 0 or s[i - 1] in (" ", "\t")):
                return s[:i].rstrip()
        i += 1
    return s.rstrip()


def _yaml_split_key_val(line):
    in_sq = False
    in_dq = False
    depth = 0
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if in_sq:
            if ch == "'":
                if i + 1 < n and line[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch in "[{":
                depth += 1
            elif ch in "]}":
                depth -= 1
            elif ch == ":" and depth == 0 and (i + 1 == n or line[i + 1] in (" ", "\t")):
                return line[:i].strip(), line[i + 1:].strip()
        i += 1
    return None, None


def _yaml_deep_clone(val, seen=None):
    if seen is None:
        seen = set()
    oid = id(val)
    if isinstance(val, (dict, list)):
        if oid in seen:
            raise YamlParseError("circular YAML anchor reference")
        seen = seen | {oid}
        if isinstance(val, dict):
            return {k: _yaml_deep_clone(v, seen) for k, v in val.items()}
        return [_yaml_deep_clone(v, seen) for v in val]
    return val


def _yaml_parse_flow(text, anchors, source_name):
    s = text.strip()
    n = len(s)
    pos = [0]

    def skip_ws():
        while pos[0] < n and s[pos[0]] in (" ", "\t", "\r", "\n"):
            pos[0] += 1

    def parse_val():
        skip_ws()
        if pos[0] >= n:
            raise YamlParseError(f"{source_name}: unexpected end of flow value")
        ch = s[pos[0]]
        if ch == "!":
            raise YamlParseError(f"{source_name}: unsupported explicit YAML tag in flow value")
        anchor_name = None
        if ch == "&":
            m = re.match(r"&([A-Za-z0-9_-]+)\s*", s[pos[0]:])
            if not m:
                raise YamlParseError(f"{source_name}: invalid YAML anchor")
            anchor_name = m.group(1)
            pos[0] += m.end()
            skip_ws()
            if pos[0] >= n:
                raise YamlParseError(f"{source_name}: anchor missing value")
            ch = s[pos[0]]
        if ch == "*":
            m = re.match(r"\*([A-Za-z0-9_-]+)", s[pos[0]:])
            if not m:
                raise YamlParseError(f"{source_name}: invalid YAML alias")
            aname = m.group(1)
            if aname not in anchors:
                raise YamlParseError(f"{source_name}: unresolved YAML alias *{aname}")
            pos[0] += m.end()
            return _yaml_deep_clone(anchors[aname])
        if ch == "{":
            pos[0] += 1
            out = {}
            skip_ws()
            if pos[0] < n and s[pos[0]] == "}":
                pos[0] += 1
            else:
                while True:
                    skip_ws()
                    k = parse_flow_key()
                    skip_ws()
                    if pos[0] >= n or s[pos[0]] != ":":
                        raise YamlParseError(f"{source_name}: expected ':' in flow mapping")
                    pos[0] += 1
                    v = parse_val()
                    if k == "<<":
                        if isinstance(v, dict):
                            for mk, mv in v.items():
                                out.setdefault(mk, _yaml_deep_clone(mv))
                        elif isinstance(v, list):
                            for item in v:
                                if not isinstance(item, dict):
                                    raise YamlParseError(f"{source_name}: merge key expects mapping")
                                for mk, mv in item.items():
                                    out.setdefault(mk, _yaml_deep_clone(mv))
                        else:
                            raise YamlParseError(f"{source_name}: merge key expects mapping")
                    else:
                        out[k] = v
                    skip_ws()
                    if pos[0] < n and s[pos[0]] == ",":
                        pos[0] += 1
                        skip_ws()
                        if pos[0] < n and s[pos[0]] == "}":
                            pos[0] += 1
                            break
                        continue
                    if pos[0] < n and s[pos[0]] == "}":
                        pos[0] += 1
                        break
                    raise YamlParseError(f"{source_name}: unterminated flow mapping")
            if anchor_name:
                anchors[anchor_name] = out
            return out
        if ch == "[":
            pos[0] += 1
            out = []
            skip_ws()
            if pos[0] < n and s[pos[0]] == "]":
                pos[0] += 1
            else:
                while True:
                    out.append(parse_val())
                    skip_ws()
                    if pos[0] < n and s[pos[0]] == ",":
                        pos[0] += 1
                        skip_ws()
                        if pos[0] < n and s[pos[0]] == "]":
                            pos[0] += 1
                            break
                        continue
                    if pos[0] < n and s[pos[0]] == "]":
                        pos[0] += 1
                        break
                    raise YamlParseError(f"{source_name}: unterminated flow sequence")
            if anchor_name:
                anchors[anchor_name] = out
            return out
        if ch == "'":
            val = parse_sq()
        elif ch == '"':
            val = parse_dq()
        else:
            start = pos[0]
            while pos[0] < n and s[pos[0]] not in (",", "]", "}", "\n"):
                pos[0] += 1
            val = _yaml_parse_scalar(s[start:pos[0]].strip(), anchors, source_name)
        if anchor_name:
            anchors[anchor_name] = val
        return val

    def parse_flow_key():
        skip_ws()
        if pos[0] >= n:
            raise YamlParseError(f"{source_name}: missing flow mapping key")
        if s[pos[0]] == "'":
            return parse_sq()
        if s[pos[0]] == '"':
            return parse_dq()
        start = pos[0]
        while pos[0] < n and s[pos[0]] not in (":", ",", "}", "]"):
            pos[0] += 1
        k = s[start:pos[0]].strip()
        if not k:
            raise YamlParseError(f"{source_name}: empty flow mapping key")
        return k

    def parse_sq():
        pos[0] += 1
        chars = []
        while pos[0] < n:
            if s[pos[0]] == "'":
                if pos[0] + 1 < n and s[pos[0] + 1] == "'":
                    chars.append("'")
                    pos[0] += 2
                    continue
                pos[0] += 1
                return "".join(chars)
            chars.append(s[pos[0]])
            pos[0] += 1
        raise YamlParseError(f"{source_name}: unterminated single-quoted string")

    def parse_dq():
        pos[0] += 1
        chars = []
        esc = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "/": "/"}
        while pos[0] < n:
            c = s[pos[0]]
            if c == "\\":
                if pos[0] + 1 >= n:
                    raise YamlParseError(f"{source_name}: unterminated escape in double-quoted string")
                nxt = s[pos[0] + 1]
                chars.append(esc.get(nxt, nxt))
                pos[0] += 2
                continue
            if c == '"':
                pos[0] += 1
                return "".join(chars)
            chars.append(c)
            pos[0] += 1
        raise YamlParseError(f"{source_name}: unterminated double-quoted string")

    result = parse_val()
    skip_ws()
    if pos[0] != n:
        raise YamlParseError(f"{source_name}: trailing tokens in flow expression: {s[pos[0]:]!r}")
    return result


def _yaml_parse_scalar(raw, anchors, source_name):
    s = raw.strip()
    if not s:
        return None
    if s.startswith("!"):
        raise YamlParseError(f"{source_name}: unsupported explicit YAML tag {s.split()[0]!r}")
    if s.startswith("&"):
        m = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", s)
        if not m:
            raise YamlParseError(f"{source_name}: invalid YAML anchor {s!r}")
        aname, rest = m.group(1), (m.group(2) or "").strip()
        val = _yaml_parse_scalar(rest, anchors, source_name) if rest else None
        anchors[aname] = val
        return val
    if s.startswith("*"):
        m = re.fullmatch(r"\*([A-Za-z0-9_-]+)", s)
        if not m:
            raise YamlParseError(f"{source_name}: invalid YAML alias {s!r}")
        aname = m.group(1)
        if aname not in anchors:
            raise YamlParseError(f"{source_name}: unresolved YAML alias *{aname}")
        return _yaml_deep_clone(anchors[aname])
    if s[0] in ("{", "["):
        return _yaml_parse_flow(s, anchors, source_name)
    if s[0] == "'":
        return _yaml_parse_flow(s, anchors, source_name)
    if s[0] == '"':
        return _yaml_parse_flow(s, anchors, source_name)
    low = s.lower()
    if low in ("null", "~"):
        return None
    if low == "true":
        return True
    if low == "false":
        return False
    if re.fullmatch(r"-?[0-9]+", s):
        return int(s)
    return s


def _parse_yaml_strict(text, source_name="<yaml>"):
    if "\x00" in text:
        raise YamlParseError(f"{source_name}: NUL byte forbidden in YAML")
    raw_lines = text.splitlines()
    for idx, ln in enumerate(raw_lines, 1):
        if "\t" in ln[:len(ln) - len(ln.lstrip(" \t"))]:
            raise YamlParseError(f"{source_name}:{idx}: tab indentation forbidden in YAML")

    lines = []
    for idx, ln in enumerate(raw_lines, 1):
        lines.append((idx, ln))
    anchors = {}
    n = len(lines)

    def next_nonempty(i):
        while i < n:
            _, raw = lines[i]
            stripped = _yaml_strip_comment(raw)
            if stripped.strip() and stripped.strip() not in ("---", "..."):
                return i
            i += 1
        return n

    def line_indent(raw):
        return len(raw) - len(raw.lstrip(" "))

    def parse_block_scalar(i, parent_indent, header):
        style = header[0]
        chomp = "clip"
        if len(header) > 1 and header[1] in ("-", "+"):
            chomp = "strip" if header[1] == "-" else "keep"
        body = []
        block_indent = None
        while i < n:
            _, raw = lines[i]
            if not raw.strip():
                body.append("")
                i += 1
                continue
            ind = line_indent(raw)
            if ind <= parent_indent:
                break
            if block_indent is None:
                block_indent = ind
            body.append(raw[block_indent:] if len(raw) >= block_indent else "")
            i += 1
        while body and body[-1] == "" and chomp != "keep":
            body.pop()
        if style == ">":
            out_parts = []
            for idx_b, ln_b in enumerate(body):
                if idx_b == 0:
                    out_parts.append(ln_b)
                elif not ln_b or not body[idx_b - 1] or ln_b.startswith((" ", "\t")) or body[idx_b - 1].startswith((" ", "\t")):
                    out_parts.append("\n" + ln_b)
                else:
                    out_parts.append(" " + ln_b)
            joined = "".join(out_parts)
        else:
            joined = "\n".join(body)
        if chomp != "strip" and body:
            joined += "\n"
        return joined, i

    def collect_multiline_flow(first_part, i):
        buf = [first_part]
        def balanced(txt):
            in_sq = in_dq = False
            sq_d = br_d = 0
            k = 0
            while k < len(txt):
                c = txt[k]
                if in_sq:
                    if c == "'":
                        if k + 1 < len(txt) and txt[k + 1] == "'":
                            k += 2
                            continue
                        in_sq = False
                elif in_dq:
                    if c == "\\" and k + 1 < len(txt):
                        k += 2
                        continue
                    if c == '"':
                        in_dq = False
                else:
                    if c == "'":
                        in_sq = True
                    elif c == '"':
                        in_dq = True
                    elif c == "[":
                        sq_d += 1
                    elif c == "]":
                        sq_d -= 1
                    elif c == "{":
                        br_d += 1
                    elif c == "}":
                        br_d -= 1
                k += 1
            return not in_sq and not in_dq and sq_d == 0 and br_d == 0
        while not balanced("\n".join(buf)) and i < n:
            _, nxt = lines[i]
            buf.append(_yaml_strip_comment(nxt).strip())
            i += 1
        return " ".join(buf), i

    def parse_node(i, min_indent):
        i = next_nonempty(i)
        if i >= n:
            return None, i
        lineno, raw = lines[i]
        ind = line_indent(raw)
        if ind < min_indent:
            return None, i
        stripped = _yaml_strip_comment(raw).lstrip(" ")
        if stripped.startswith("!"):
            raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
        if stripped == "-" or stripped.startswith("- "):
            return parse_seq(i, ind)
        if stripped.startswith(("{", "[")):
            flow_txt, i2 = collect_multiline_flow(stripped, i + 1)
            return _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}"), i2
        k, v = _yaml_split_key_val(stripped)
        if k is not None:
            return parse_map(i, ind)
        return _yaml_parse_scalar(stripped, anchors, f"{source_name}:{lineno}"), i + 1

    def parse_seq(i, seq_indent):
        items = []
        while i < n:
            i = next_nonempty(i)
            if i >= n:
                break
            lineno, raw = lines[i]
            ind = line_indent(raw)
            if ind < seq_indent:
                break
            if ind > seq_indent:
                raise YamlParseError(f"{source_name}:{lineno}: unexpected sequence indentation")
            stripped = _yaml_strip_comment(raw).lstrip(" ")
            if not (stripped == "-" or stripped.startswith("- ")):
                break
            after = stripped[1:].lstrip(" ") if len(stripped) > 1 else ""
            item_anchor = None
            if after.startswith("&"):
                am = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", after)
                if not am:
                    raise YamlParseError(f"{source_name}:{lineno}: invalid YAML anchor")
                item_anchor = am.group(1)
                after = (am.group(2) or "").strip()
            if after.startswith("!"):
                raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
            if not after:
                val, i = parse_node(i + 1, seq_indent + 1)
            elif after in ("|", "|-", "|+", ">", ">-", ">+"):
                val, i = parse_block_scalar(i + 1, seq_indent, after)
            elif after.startswith(("{", "[")):
                flow_txt, i = collect_multiline_flow(after, i + 1)
                val = _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}")
            else:
                k, v = _yaml_split_key_val(after)
                if k is not None:
                    item_col = ind + 2
                    val, i = parse_map_entry_inline(i, lineno, item_col, k, v)
                else:
                    val = _yaml_parse_scalar(after, anchors, f"{source_name}:{lineno}")
                    i += 1
            if item_anchor:
                anchors[item_anchor] = val
            items.append(val)
        return items, i

    def _merge_into_map(mapping, merge_val, lineno):
        if isinstance(merge_val, dict):
            for mk, mv in merge_val.items():
                mapping.setdefault(mk, _yaml_deep_clone(mv))
        elif isinstance(merge_val, list):
            for item in merge_val:
                if not isinstance(item, dict):
                    raise YamlParseError(f"{source_name}:{lineno}: merge key expects mapping")
                for mk, mv in item.items():
                    mapping.setdefault(mk, _yaml_deep_clone(mv))
        else:
            raise YamlParseError(f"{source_name}:{lineno}: merge key expects mapping")

    def _parse_map_value(i, lineno, map_indent, v):
        val_anchor = None
        if v.startswith("&"):
            am = re.match(r"^&([A-Za-z0-9_-]+)(?:\s+(.*))?$", v)
            if not am:
                raise YamlParseError(f"{source_name}:{lineno}: invalid YAML anchor")
            val_anchor = am.group(1)
            v = (am.group(2) or "").strip()
        if v.startswith("!"):
            raise YamlParseError(f"{source_name}:{lineno}: unsupported explicit YAML tag")
        if v in ("|", "|-", "|+", ">", ">-", ">+"):
            val, i = parse_block_scalar(i + 1, map_indent, v)
        elif not v:
            nxt = next_nonempty(i + 1)
            if nxt < n:
                nxt_ind = line_indent(lines[nxt][1])
                nxt_st = _yaml_strip_comment(lines[nxt][1]).lstrip(" ")
                if nxt_ind > map_indent or (nxt_ind == map_indent and (nxt_st == "-" or nxt_st.startswith("- "))):
                    val, i = parse_node(nxt, nxt_ind)
                else:
                    val, i = None, i + 1
            else:
                val, i = None, i + 1
        elif v.startswith(("{", "[")):
            flow_txt, i = collect_multiline_flow(v, i + 1)
            val = _yaml_parse_flow(flow_txt, anchors, f"{source_name}:{lineno}")
        else:
            val = _yaml_parse_scalar(v, anchors, f"{source_name}:{lineno}")
            i += 1
        if val_anchor:
            anchors[val_anchor] = val
        return val, i

    def parse_map_entry_inline(i, lineno, map_indent, first_k, first_v):
        out = {}
        k_norm = _yaml_unquote_key(first_k, source_name, lineno)
        val, i = _parse_map_value(i, lineno, map_indent, first_v)
        if k_norm == "<<":
            _merge_into_map(out, val, lineno)
        else:
            out[k_norm] = val
        return parse_map(i, map_indent, existing=out)

    def _yaml_unquote_key(raw_k, src_name, lineno):
        if raw_k.startswith(("'", '"')):
            return str(_yaml_parse_flow(raw_k, anchors, f"{src_name}:{lineno}"))
        return raw_k

    def parse_map(i, map_indent, existing=None):
        out = {} if existing is None else existing
        while i < n:
            i = next_nonempty(i)
            if i >= n:
                break
            lineno, raw = lines[i]
            ind = line_indent(raw)
            if ind < map_indent:
                break
            if ind > map_indent:
                raise YamlParseError(f"{source_name}:{lineno}: unexpected mapping indentation")
            stripped = _yaml_strip_comment(raw).lstrip(" ")
            if stripped == "-" or stripped.startswith("- "):
                break
            k, v = _yaml_split_key_val(stripped)
            if k is None:
                raise YamlParseError(f"{source_name}:{lineno}: expected mapping key: value, got {stripped!r}")
            k_norm = _yaml_unquote_key(k, source_name, lineno)
            val, i = _parse_map_value(i, lineno, map_indent, v)
            if k_norm == "<<":
                _merge_into_map(out, val, lineno)
            else:
                out[k_norm] = val
        return out, i

    root, idx_end = parse_node(0, 0)
    if next_nonempty(idx_end) < n:
        bad_ln = lines[next_nonempty(idx_end)][0]
        raise YamlParseError(f"{source_name}:{bad_ln}: unexpected trailing YAML content")
    return root

