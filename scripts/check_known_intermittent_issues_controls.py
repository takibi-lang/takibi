#!/usr/bin/env python3
"""Controls for the known-intermittent open-issue gate, with no GitHub.

The gate itself asks GitHub, and a control that did the same would be testing
the network. What rots is the part that decides a VERDICT from an answer: a
closed issue must fail, an unreturned number must fail rather than be read as
open, an empty table must not reach the network at all, and an unreachable
GitHub must fail rather than pass about something it did not check.

So the answer is injected here and the verdict is read back, offline. This is
a `check_` member on purpose: it waits on nothing.
"""

import importlib.util
import io
import os
import pathlib
import sys
import tempfile
from contextlib import redirect_stdout

from pass_line import CaseCount, report_pass

# GitHub issue #1389: run inside a land, these come from the outer land.sh;
# a case that wants one sets it on that one call.
os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)

ROOT = pathlib.Path(__file__).resolve().parent.parent
GATE = ROOT / "scripts" / "slowcheck_known_intermittent_issues.py"

HEADER = ("| Symptom | Rate | Issue | Last seen |\n"
          "| --- | --- | --- | --- |\n")
ROW = ("| `process table: records MISSING uses=` | 2 in 16 runs | #%d | "
       "2026-09-17 |\n")


def load():
    """The gate, plus the module that actually owns the table's path.

    `intermittent_rows` lives in find_stale_issue_workarounds and reads that
    module's own INTERMITTENTS, so a planted table has to be planted there.
    Returned explicitly rather than reached for through the gate, because a
    control that patched only the name the gate holds would plant a table
    nothing reads and then pass about the real one.
    """
    sys.path.insert(0, str(ROOT / "scripts"))
    spec = importlib.util.spec_from_file_location("gate", GATE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module, sys.modules["find_stale_issue_workarounds"]


# GitHub issue #526: a control asserts the number of scenarios it ran.
CASES = CaseCount()


def verdict(pair, table, states):
    """Run the gate over a planted table with a planted GitHub answer.

    `states` is a dict, or an exception instance to raise instead -- which is
    how the unreachable case is exercised without unplugging anything.
    """
    CASES.note()
    gate, finder = pair
    asked = []

    def fake_states():
        asked.append(True)
        if isinstance(states, Exception):
            raise states
        return states

    with tempfile.TemporaryDirectory() as raw:
        path = pathlib.Path(raw) / "KNOWN_INTERMITTENTS.md"
        path.write_text(table, encoding="ascii")
        saved = (gate.INTERMITTENTS, gate.issue_states, gate.ROOT,
                 finder.INTERMITTENTS)
        gate.INTERMITTENTS = finder.INTERMITTENTS = path
        gate.ROOT = path.parent
        gate.issue_states = fake_states
        captured = io.StringIO()
        try:
            with redirect_stdout(captured):
                status = gate.main()
        finally:
            (gate.INTERMITTENTS, gate.issue_states, gate.ROOT,
             finder.INTERMITTENTS) = saved
    return status, captured.getvalue(), bool(asked)


def expect(name, got, want_status, want_text, want_asked):
    status, report, asked = got
    failures = []
    if status != want_status:
        failures.append(f"{name}: exited {status}, wanted {want_status} "
                        f"({report.strip()!r})")
    elif want_text and want_text not in report:
        failures.append(f"{name}: reported {report.strip()!r}, which does not "
                        f"name {want_text!r}")
    if asked != want_asked:
        failures.append(f"{name}: {'asked' if asked else 'did not ask'} "
                        f"GitHub, wanted the opposite")
    return failures


def unreadable_answers(finder):
    """`issue_states` itself, against a gh that exits 0 and says nothing.

    This is the shape that cost two CI runs on 2026-09-18: the workflow
    token could not read issues, `gh issue list --json` exited 0 with empty
    stdout, and the missing permission arrived as a JSONDecodeError
    traceback instead of a verdict. Exercised through the real function --
    the point is precisely that it must not trust the exit status.
    """
    failures = []
    saved = finder.subprocess.run

    class Finished:
        def __init__(self, stdout):
            self.stdout = stdout
            self.stderr = ""
            self.returncode = 0

    for name, stdout in (("empty output", ""),
                         ("html instead of json", "<html>nope</html>"),
                         ("json that is not a list", '{"number": 1}')):
        CASES.note()
        finder.subprocess.run = lambda *a, **k: Finished(stdout)
        try:
            finder.issue_states()
        except finder.IssueStatesUnavailable:
            pass
        except Exception as error:
            failures.append(
                f"gh answering with {name} raised "
                f"{type(error).__name__} instead of IssueStatesUnavailable")
        else:
            failures.append(f"gh answering with {name} was accepted as an "
                            f"answer")
        finally:
            finder.subprocess.run = saved

    # An answer as long as the limit may be cut, and a cut answer read as if
    # it were whole called open issues missing (GitHub issue #2712).
    CASES.note()
    limit = finder.ISSUE_LIMIT
    finder.ISSUE_LIMIT = 2
    finder.subprocess.run = lambda *a, **k: Finished(
        '[{"number": 1, "state": "OPEN"}, {"number": 2, "state": "OPEN"}]')
    try:
        finder.issue_states()
    except finder.IssueStatesUnavailable:
        pass
    else:
        failures.append("an answer as long as the limit was accepted as the "
                        "whole list")
    finally:
        finder.ISSUE_LIMIT = limit
        finder.subprocess.run = saved

    # And the other half of that measurement: the call must ASK for plain
    # output, because a runner with CLICOLOR_FORCE set gets JSON wrapped in
    # escape codes and `gh` reports no error about it.
    CASES.note()
    seen = {}
    command = []

    def capture(*args, **kwargs):
        command.extend(args[0])
        seen.update(kwargs.get("env") or {})
        return Finished("[]")

    finder.subprocess.run = capture
    try:
        finder.issue_states()
    finally:
        finder.subprocess.run = saved
    # A fork's CI asked the fork, which has no issues (GitHub issue #2535).
    CASES.note()
    if ("--repo", "takibi-lang/takibi") not in zip(command, command[1:]):
        failures.append("the gh call does not name the repository that the "
                        "issue numbers belong to")
    CASES.note()
    if ("--limit", str(finder.ISSUE_LIMIT)) not in zip(command, command[1:]):
        failures.append("the gh call does not ask for as many issues as the "
                        "refusal of a cut answer assumes")
    if not seen:
        failures.append("the gh call passes no environment, so a runner that "
                        "forces colour would colour the JSON")
    else:
        for name, want in (("NO_COLOR", None), ("CLICOLOR_FORCE", "")):
            if name not in seen:
                failures.append(f"the gh call does not set {name}, so forced "
                                f"colour can still reach the parser")
            elif want is not None and seen[name] != want:
                failures.append(f"the gh call sets {name}={seen[name]!r}, "
                                f"which does not clear it")
    return failures


def closing_range_failures(finder):
    """GitHub issue #1708: the land-candidate verdict, from planted text."""
    check = finder.closing_intermittent_problems
    table = HEADER + ROW % 123
    failures = []
    for name, messages, text, want in [
        ("closing range keeps the row", ["Fix it\n\nCloses #123"], table, 1),
        ("closing range removes the row", ["Fix it\n\nCloses #123"], HEADER, 0),
        ("Refs only", ["Narrow it (Refs #123)"], table, 0),
        ("a different issue closes", ["Closes #12"], table, 0),
        ("a longer number closes", ["Closes #1234"], table, 0),
        ("keyword case and colon", ["fixed: #123"], table, 1),
        ("several closed, every row named",
         ["Resolves #123", "closes #7"],
         table + ROW.replace("process table", "other") % 7, 2),
    ] + [(f"keyword {word}", [f"{word} #123"], table, 1) for word in
         ("close", "closes", "closed", "fix", "fixes", "fixed",
          "resolve", "resolves", "resolved", "CLOSES")]:
        CASES.note()
        got = check(messages, text)
        if len(got) != want:
            failures.append(f"{name}: {len(got)} problem(s), expected {want}: {got}")
    # The gate only helps if land.sh runs it on the candidate before allcheck.
    CASES.note()
    land = (ROOT / "scripts" / "land.sh").read_text()
    hook = ('python3 scripts/find_stale_issue_workarounds.py --closing-range '
            'origin/main "$tested"')
    if (hook not in land or "make clean >" not in land
            or land.index(hook) > land.index("make clean >")
            or "exit 2" not in land[land.index(hook):land.index("log_dir=")]):
        failures.append("scripts/land.sh does not refuse a closing range "
                        "before its clean allcheck")
    return failures


def main() -> int:
    pair = load()
    failures = []

    failures += unreadable_answers(pair[1])

    # An open issue is the passing case, and the one that must not be
    # confused with "GitHub said nothing about it".
    failures += expect(
        "a row naming an open issue",
        verdict(pair, HEADER + ROW % 514, {514: "OPEN"}),
        0, "1 known intermittent(s)", True)

    # The rot this gate exists for.
    failures += expect(
        "a row naming a closed issue",
        verdict(pair, HEADER + ROW % 514, {514: "CLOSED"}),
        1, "is CLOSED and still owns the row", True)

    # Silence is not agreement. A number GitHub does not return may be a pull
    # request or may not exist; reading it as open would make a typo look
    # like a live attribution.
    failures += expect(
        "a row GitHub returns nothing about",
        verdict(pair, HEADER + ROW % 514, {999: "OPEN"}),
        1, "not evidence", True)

    # An empty table is the goal state AND must cost no request: a tree with
    # nothing to look up should not be able to fail on a network outage.
    failures += expect(
        "an empty table",
        verdict(pair, HEADER, {}),
        0, "no issue state was asked for", False)

    # And the deliberate part: unable to ask is a failure, not a pass.
    failures += expect(
        "GitHub unreachable with rows to judge",
        verdict(pair, HEADER + ROW % 514,
                pair[0].IssueStatesUnavailable("gh: not authenticated")),
        1, "could not read issue states", True)

    # The same outage over an empty table still costs nothing and passes,
    # which is what keeps the gate's cost proportional to what it guards.
    failures += expect(
        "GitHub unreachable with nothing to judge",
        verdict(pair, HEADER,
                pair[0].IssueStatesUnavailable("gh: not authenticated")),
        0, "no issue state was asked for", False)

    failures += closing_range_failures(pair[1])

    for failure in failures:
        print(f"ERROR\tknown-intermittent-issues-controls: {failure}")
    if failures:
        print("FAIL known-intermittent-issues controls: the gate's verdict "
              "does not follow from the answer it was given")
        return 1
    report_pass(
        "known-intermittent-issues controls",
        "an open issue passes, a closed one fails, a number GitHub returns "
        "nothing about fails rather than reading as open, an unreachable "
        "GitHub fails rather than passing about what it did not check, and "
        "an empty table passes without asking at all; a `gh` that exits 0 "
        "without answering -- empty output, HTML, or JSON that is not a "
        "list -- is an outage rather than an answer, and the call asks for "
        "plain output so forced colour never reaches the parser; a range "
        "that closes an issue whose row stays is refused, one that removes "
        "the row or only refers to the issue passes (#1708)",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
