"""Summarise what a captured model request carried (lab evidence helper)."""
import json
import re
import sys

MARKERS = [
    "<available_skills>", "CATALOGDESC-TDD", "CATALOGDESC-UNRELATED", "CATALOGDESC-OPONLY",
    "BODYMARK-TDD", "BODYMARK-UNRELATED", "BODYMARK-OPONLY", "skill-picker-notice",
]


def text_of(message):
    content = message["content"]
    if isinstance(content, str):
        return content
    return "\n".join(str(block.get("text", "")) for block in content)


for path in sys.argv[1:]:
    with open(path) as stream:
        request = json.load(stream)
    wire = json.dumps(request)
    messages = request.get("messages", [])
    print("==", path.split("/")[-1], "model", request.get("model"), "messages", len(messages))
    print("  tools:", [tool.get("name") for tool in request.get("tools", [])])
    print("  markers (whole request):", {m: wire.count(m) for m in MARKERS if wire.count(m)})
    last_assistant = max((i for i, m in enumerate(messages) if m["role"] == "assistant"), default=-1)
    new = "\n".join(text_of(m) for m in messages[last_assistant + 1:])
    print("  new this turn:", {m: new.count(m) for m in MARKERS if new.count(m)})
    for hit in re.finditer(r"<(selected[-_]skill|skill[-_][a-z_-]+)[^>]{0,200}>", new):
        print("   tag:", hit.group(0)[:200])
