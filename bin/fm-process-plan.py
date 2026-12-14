#!/usr/bin/env python3
"""fm-process-plan.py - check that a case plan designs its process and its limits.

A guard, hook or eval plan (case-plan.json) says how the work runs from its first
step to a result, what happens when each step fails, and where every number that
stops work came from. bin/fm-guard-readiness.py run-pre-code-check runs this check
before it starts a reviewer, so a gap costs seconds instead of a review round.

process: the steps, first one first. A step is either work or an end.
  id        short name, such as S1
  end       (an end only) the result a person can observe
  does      what happens
  run       the exact command or action
  new       true when this change builds or alters the step; or
  observed  for an existing step: what that did on a throwaway copy before any
            code, with every refusal it met and what cleared each one
  next      the step ID, or list of IDs, that follows when it works
  fails     for a new step, every way it can refuse, hang, run twice, stop half
            way or be wrong. An existing step may leave it out:
    when        what goes wrong
    remedy      the exact command or action that recovers
    goes_to     the step or end the remedy leads to
    if_repeats  the end reached when the remedy does not work; needed whenever
                goes_to can lead back to this step
    case        the required_cases ID that follows the remedy for real. When an
                existing test already does, list that test case in required_cases

limits: every number this change adds or alters that stops, caps or delays work;
[] when there are none.
  name, value, unit
  runaway     the behaviour it stops
  evidence    the file or command the durations came from
  measured    for a time limit, the note bin/fm-defaults-lint.py describes:
              value= date= host= margin= samples= max= stopped= runaway=
  owner_quote, owner_date   the owner's ruling, instead of evidence and measured.
              A count, size or other cap has no other route.

Usage:
  fm-process-plan.py check <case-plan.json> [--today YYYY-MM-DD]
  fm-process-plan.py example     print a small plan that passes

Exit: 0 designed; 1 gaps, all printed at once; 2 usage or unreadable plan.
"""
import argparse
import datetime
import importlib.util
import json
import sys
from pathlib import Path

BIN = Path(__file__).resolve().parent
TIME_UNITS = {"ms", "s", "min", "h"}
# What limits must list. bin/fm-guard-readiness.py puts this text in the design reviewer's brief, so the reviewer
# and this check ask for the same numbers.
LIMITS_SCOPE = "every number this change adds or alters that stops, caps or delays work"

EXAMPLE = {
    "required_cases": [
        {"id": "R1", "description": "no list and an unreadable list each stop the write; following each remedy lets it through, "
                                    "or stops where the plan says"},
    ],
    "process": [
        {"id": "S1", "does": "an agent asks to write a file", "run": "Write tool, real session",
         "observed": "the hook did not run from another folder; started from the home folder, it ran", "next": "S2"},
        {"id": "S2", "does": "the guard reads the list and answers", "run": "guard.py edit", "new": True,
         "next": "E1", "fails": [
             {"when": "the list is missing", "remedy": "run the printed restore command, then retry the write", "goes_to": "S1",
              "if_repeats": "E2", "case": "R1"},
             {"when": "the list cannot be read", "remedy": "none an agent can do", "goes_to": "E2", "case": "R1"}]},
        {"id": "E1", "end": "the file is written"},
        {"id": "E2", "end": "nothing is written and the refusal names the owner and the list"},
    ],
    "limits": [
        {"name": "GUARD_TIMEOUT", "value": 15, "unit": "s", "runaway": "a git call that never returns",
         "evidence": "data/example/guard-durations.txt",
         "measured": "value=15 date=2026-12-12 host=studio margin=3 samples=1800 max=4.98 stopped=0 runaway=hung-git"},
    ],
}


def text(value):
    return isinstance(value, str) and bool(value.strip())


def real_date(value):
    try:
        return text(value) and len(value) == 10 and bool(datetime.date.fromisoformat(value))
    except ValueError:
        return False


def reach(edges, start):
    """Every ID reachable from start, start included."""
    seen, todo = set(), [start]
    while todo:
        node = todo.pop()
        if node not in seen:
            seen.add(node)
            todo.extend(edges.get(node, ()))
    return seen


def process_gaps(plan):
    steps = plan.get("process")
    if not isinstance(steps, list) or not steps:
        return ["process is missing: list every step from the first action to the observable result, with how each one fails"]
    gaps, unlinked = [], []  # unlinked: gaps that hide which steps lead where
    unnamed = [n for n, s in enumerate(steps, 1) if not (isinstance(s, dict) and text(s.get("id")))]
    unlinked += [f"process step {n}: it must be an object with an id" for n in unnamed]
    # A step with no usable ID is still checked, under its position in the list.
    steps = [s if n not in unnamed else {**s, "id": f"process step {n}"} for n, s in enumerate(steps, 1) if isinstance(s, dict)]
    ids = [s["id"] for s in steps]
    unlinked += [f"process: step ID {i} is used more than once" for i in sorted(set(ids)) if ids.count(i) > 1]
    ends = {s["id"] for s in steps if text(s.get("end"))}
    if not ends:
        gaps.append("process: no step is an end, so the work never reaches a result anyone can observe")
    raw_cases = plan.get("required_cases")
    cases = {c["id"] for c in (raw_cases if isinstance(raw_cases, list) else []) if isinstance(c, dict) and text(c.get("id"))}
    forward, repairs = {}, []  # step -> next steps; (step, label, goes_to, if_repeats) for every failure
    for step in steps:
        sid = step["id"]
        if sid in ends:
            continue
        for field in ("does", "run"):
            if not text(step.get(field)):
                gaps.append(f"{sid}: {field} is missing")
        if step.get("new") is not True and not text(step.get("observed")):
            gaps.append(f"{sid}: run it on a throwaway copy and record what it did in observed, or set new: true if this change builds or alters it")
        following = step.get("next") if isinstance(step.get("next"), list) else [step.get("next")]
        if not following or not all(text(n) for n in following):
            unlinked.append(f"{sid}: next is missing")
        forward[sid] = {n for n in following if text(n)}
        if not unnamed:  # otherwise the step it names may be the one with no ID
            unlinked += [f"{sid}: next {n!r} is not a step in the process" for n in sorted(forward[sid] - set(ids))]
        fails = step.get("fails")
        if step.get("new") is not True and fails in (None, []):
            continue  # the rehearsal in observed stands for an existing step
        if not isinstance(fails, list) or not fails:
            unlinked.append(f"{sid}: fails is empty: say how it can refuse, hang, run twice, stop half way or be wrong")
            continue
        for number, fail in enumerate(fails, 1):
            at = f"{sid} failure {number}"
            if not isinstance(fail, dict):
                unlinked.append(f"{at}: it must be an object")
                continue
            for field in ("when", "remedy", "goes_to", "case"):
                if not text(fail.get(field)):
                    (unlinked if field == "goes_to" else gaps).append(f"{at}: {field} is missing")
            if text(fail.get("case")) and fail["case"] not in cases:
                gaps.append(f"{at}: case {fail['case']!r} is not in required_cases")
            if text(fail.get("goes_to")) and fail["goes_to"] not in ids and not unnamed:
                unlinked.append(f"{at}: goes_to {fail['goes_to']!r} is not a step in the process")
            repeats = fail.get("if_repeats")
            if repeats is not None and not (text(repeats) and repeats in ends):
                if not (unnamed and text(repeats) and repeats not in ids):
                    unlinked.append(f"{at}: if_repeats must name an end")
            if text(fail.get("goes_to")):
                repairs.append((sid, at, fail["goes_to"], repeats))
    # A remedy may lead back to the step it repairs. That loop has no way out unless this
    # failure, or every other failure it passes through, names the end it stops at.
    endless = {sid: set(following) for sid, following in forward.items()}
    for sid, _, goes_to, repeats in repairs:
        if repeats is None:
            endless[sid].add(goes_to)
    gaps += [f"{at}: the remedy leads back to {sid}, so name the end reached when it does not work in if_repeats"
             for sid, at, goes_to, repeats in repairs if repeats is None and sid in reach(endless, goes_to)]
    gaps += [f"{sid}: it leads back to itself even when every step works, so it can repeat for ever; make the repeated work one step whose failures say where it stops"
             for sid in forward if any(sid in reach(forward, n) for n in forward[sid])]
    if unlinked:
        return gaps + [f"{gap} (fix this to have every step's path checked too)" for gap in unlinked]
    onward = {sid: set(following) for sid, following in forward.items()}
    for sid, _, goes_to, repeats in repairs:
        onward[sid] |= {goes_to, repeats} - {None}
    gaps += [f"{sid}: no path from here reaches an end when its steps work" for sid in forward if ends and not reach(forward, sid) & ends]
    return gaps + [f"{i}: nothing leads here from {ids[0]}" for i in ids if i not in reach(onward, ids[0])]


def limit_gaps(plan, today):
    limits = plan.get("limits")
    if not isinstance(limits, list):
        return [f"limits is missing: list {LIMITS_SCOPE}, or [] when there are none"]
    gaps = []
    for number, limit in enumerate(limits, 1):
        if not isinstance(limit, dict):
            gaps.append(f"limit {number}: must be an object")
            continue
        at = f"limit {limit['name'] if text(limit.get('name')) else number}"
        gaps += [f"{at}: {field} is missing" for field in ("name", "runaway") if not text(limit.get(field))]
        value, unit = limit.get("value"), limit.get("unit")
        valued = not isinstance(value, bool) and (isinstance(value, (int, float)) or text(value))
        gaps += [f"{at}: {field} is missing (fix this to have where the number came from checked too)"
                 for field, there in (("value", valued), ("unit", text(unit))) if not there]
        if text(limit.get("owner_quote")):
            if not real_date(limit.get("owner_date")):
                gaps.append(f"{at}: owner_date must be the day the owner ruled, as YYYY-MM-DD")
        elif not valued or not text(unit):
            continue
        elif unit not in TIME_UNITS:
            gaps.append(f"{at}: a cap that is not a time limit needs the owner's ruling (owner_quote, owner_date); otherwise remove it")
        else:
            if not text(limit.get("evidence")):
                gaps.append(f"{at}: evidence is missing: name the file or command the durations came from")
            reason = measurement_gap(limit.get("measured"), value, today)
            if reason:
                gaps.append(f"{at}={value} {unit}: {reason}")
    return gaps


def measurement_gap(note, value, today):
    """Why bin/fm-defaults-lint.py, the owner of the measurement rule, does not accept this note, or ""."""
    try:
        spec = importlib.util.spec_from_file_location("fm_defaults_lint", BIN / "fm-defaults-lint.py")
        lint = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lint)
    except Exception as exc:  # whatever stops the rule loading, the limit is unproven
        return f"cannot check the measurement: bin/fm-defaults-lint.py did not load ({exc})"
    return lint.measurement_error(f"# measured: {note}" if text(note) else "", "", str(value), today)


def plan_gaps(plan, today=None):
    """Every gap in the plan's process and limits; [] when both are designed."""
    if not isinstance(plan, dict):
        return ["the case plan is not an object"]
    return process_gaps(plan) + limit_gaps(plan, today or datetime.date.today().isoformat())


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("example")
    check = commands.add_parser("check")
    check.add_argument("plan")
    check.add_argument("--today")
    args = parser.parse_args(argv)
    if args.command == "example":
        print(json.dumps(EXAMPLE, indent=2))
        return 0
    try:
        plan = json.loads(Path(args.plan).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"fm-process-plan: cannot read {args.plan}: {exc}", file=sys.stderr)
        return 2
    gaps = plan_gaps(plan, args.today)
    for gap in gaps:
        print(gap)
    print(f"PROCESS_PLAN gaps={len(gaps)}")
    return 1 if gaps else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
