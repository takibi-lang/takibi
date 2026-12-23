#!/usr/bin/env python3
"""The form of a pull request's "Defects met on the way" section.

GitHub issue #2404. Recurrence prevention starts from facts only the author
of a change has: what broke while they worked, and how to see it again. The
pull request template asks for them, and this script refuses a description
in which the question is unanswered. Prevention itself is designed on the
receiving side.

The section is answered by the single word `none`, or by one `###` entry per
defect with every field of FIELDS filled in. HTML comments are ignored, so
the template's own instructions do not count as an answer.

What this cannot see: a defect that nobody mentions. A `none` is a statement
by the author, not a result of this check.

Usage:
    pr_defect_report.py FILE       a description in a file, `-` for stdin
    pr_defect_report.py --event F  the JSON of a GitHub pull_request event

Not a `check_*` member: its input is a pull request, not a tracked file.
scripts/check_pr_defect_report_controls.py tests it in `make langcheck`.
"""

import json
import pathlib
import re
import sys

SECTION = "Defects met on the way"
FIELDS = ("What broke", "How to reproduce", "Suspected cause", "Fixed here",
          "Test")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
FIELD = re.compile(r"^[-*] +\**(" + "|".join(FIELDS) + r")\**:\**(.*)$", re.I)


def visible_lines(body):
    """(line, is_code) pairs without HTML comments.

    A heading or a comment marker inside a fenced block is the author's
    evidence, such as a log, and not structure.
    """
    out, fence, comment = [], None, False
    for line in body.splitlines():
        if fence is not None:
            out.append((line, True))
            closing = line.strip()
            if closing.startswith(fence) and not closing.strip(fence[0]):
                fence = None
            continue
        kept = ""
        while line:
            if comment:
                _, found, line = line.partition("-->")
                comment = not found
            else:
                text, found, line = line.partition("<!--")
                kept += text
                comment = bool(found)
        opening = FENCE.match(kept)
        if opening:
            fence = opening.group(1)
        out.append((kept, bool(opening)))
    return out


def entry_problems(name, lines):
    values, current = {}, None
    problems = []
    for line, code in lines:
        found = None if code else FIELD.match(line)
        if found:
            current = next(f for f in FIELDS
                           if f.lower() == found.group(1).lower())
            if current in values:
                problems.append(f"defect '{name}': '{current}' appears twice")
            values[current] = found.group(2).strip()
        elif current is not None:
            values[current] += " " + line.strip()
    values = {field: text.strip() for field, text in values.items()}
    for field in FIELDS:
        if not values.get(field):
            problems.append(f"defect '{name}': '{field}' is missing or empty")
    fixed = values.get("Fixed here", "")
    if fixed and not re.match(r"(yes|no)\b", fixed, re.I):
        problems.append(f"defect '{name}': 'Fixed here' must start with yes "
                        f"or no")
    if re.fullmatch(r"none\W*", values.get("Test", ""), re.I):
        problems.append(f"defect '{name}': 'Test' is none without a reason")
    return problems


def judge(body):
    """(number of defects reported, problems)."""
    lines = visible_lines(body or "")
    starts = [i for i, (line, code) in enumerate(lines) if not code
              and re.match(r"^## +" + SECTION + r"\s*#*\s*$", line, re.I)]
    if len(starts) != 1:
        return 0, [f"the description needs exactly one '## {SECTION}' "
                   f"section; it has {len(starts)}"]
    section = []
    for line, code in lines[starts[0] + 1:]:
        if not code and re.match(r"^##? +", line):
            break
        section.append((line, code))

    entries, before = [], []
    for line, code in section:
        heading = None if code else re.match(r"^### *(.*?)\s*$", line)
        if heading:
            entries.append((heading.group(1), []))
        elif entries:
            entries[-1][1].append((line, code))
        else:
            before.append(line)
    said = " ".join(before).strip()
    is_none = re.fullmatch(r"none\.?", said, re.I) is not None
    if not entries:
        if is_none:
            return 0, []
        if not said:
            return 0, [f"'{SECTION}' is not answered: write none, or one "
                       f"### entry per defect"]
        return 0, [f"'{SECTION}' has text but no ### entry: use one entry "
                   f"per defect, or the single word none"]
    problems = []
    if is_none:
        problems.append(f"'{SECTION}' says none and also lists defects")
    for name, entry in entries:
        if not name:
            problems.append("a defect entry has no name after ###")
        problems += entry_problems(name or "(unnamed)", entry)
    return len(entries), problems


def main(argv):
    if len(argv) == 2 and argv[0] == "--event":
        event = json.loads(pathlib.Path(argv[1]).read_text(encoding="utf-8"))
        body = event["pull_request"]["body"]
    elif len(argv) == 1 and argv[0] == "-":
        body = sys.stdin.read()
    elif len(argv) == 1 and not argv[0].startswith("-"):
        body = pathlib.Path(argv[0]).read_text(encoding="utf-8")
    else:
        print(__doc__, file=sys.stderr)
        return 2
    count, problems = judge(body)
    for problem in problems:
        print(f"ERROR pr-defect-report: {problem}")
    if problems:
        print("The fields are explained in .github/pull_request_template.md. "
              "Edit the description; this check runs again by itself.")
        return 1
    print(f"OK pr-defect-report: {count} defect(s) reported")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
