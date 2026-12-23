#!/usr/bin/env python3
"""Controls for scripts/pr_defect_report.py (#2404).

The tracked template itself must be refused while it is unfilled and accepted
once its own block is filled in, so the template and the parser cannot drift
apart. Each other case changes one thing in a good description.
"""

import contextlib
import io
import json
import pathlib
import re
import sys
import tempfile

import pr_defect_report as report
from control_patch import replace_once
from pass_line import CaseCount, report_pass

ROOT = pathlib.Path(__file__).resolve().parent.parent
TEMPLATE = ROOT / ".github/pull_request_template.md"
HEAD = f"## What changes\n\nx\n\n## {report.SECTION}\n\n"
TAIL = "\n## Credit\n\nno\n"
ENTRY = """### Pipe read hangs

- What broke: a read of an empty pipe never returned
- How to reproduce: `make kernelcheck-qemu`, about one run in five

```text
## not a heading
<!-- not a comment
```
- Suspected cause: unknown
- Fixed here: yes, in the second commit
- Test: PipeWait case 4 fails without it
"""
GOOD = HEAD + ENTRY + TAIL
CASES = CaseCount()


def accepts(name, body, count):
    CASES.note()
    got, problems = report.judge(body)
    if problems or got != count:
        return [f"{name}: wanted {count} defects and no problem, got {got} "
                f"and {problems!r}"]
    return []


def refuses(name, body, want):
    CASES.note()
    _, problems = report.judge(body)
    if not any(want in p for p in problems):
        return [f"{name}: reported {problems!r}, which does not name {want!r}"]
    return []


def exit_codes():
    """The command line the workflow uses, in process."""
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        path = pathlib.Path(raw) / "event.json"
        for name, body, want in (("good", GOOD, 0), ("empty", None, 1)):
            CASES.note()
            path.write_text(json.dumps({"pull_request": {"body": body}}),
                            encoding="utf-8")
            with contextlib.redirect_stdout(io.StringIO()):
                got = report.main(["--event", str(path)])
            if got != want:
                failures.append(f"--event, {name} body: exit {got}, not {want}")
    return failures


def agreement(template, cla):
    """The template offers the CLA's own sentence, and never pre-agrees."""
    CASES.note()
    sentence = [l.strip() for l in cla.splitlines()
                if l.startswith("    I agree to the ")]
    if len(sentence) != 1:
        return [f"CLA.md has {len(sentence)} agreement sentences, not one"]
    if template.splitlines().count(sentence[0]) != 1:
        return ["the template does not hold CLA.md's agreement sentence once, "
                "on a line of its own"]
    if sentence[0] in re.sub(r"<!--.*?-->", "", template, flags=re.S):
        return ["the template's agreement sentence stands outside a comment, "
                "so an unread description would agree"]
    return []


def main():
    template = TEMPLATE.read_text(encoding="ascii")
    cla = (ROOT / "CLA.md").read_text(encoding="utf-8")
    failures = refuses("the unfilled template", template, "is not answered")
    failures += agreement(template, cla)
    if not agreement(template, cla.replace("version 1 (CLA.md)", "version 2 (CLA.md)")):
        failures.append("a CLA.md with another sentence was accepted")
    if not agreement(re.sub(r"<!--|-->", "", template), cla):
        failures.append("a template that agrees by itself was accepted")

    # The block in the template's comment, filled in as an author would.
    start = template.index("### Short name")
    block = template[start:template.index("You are not asked", start)]
    filled = "\n".join(line + " answered" if line.endswith(":") else line
                       for line in block.splitlines())
    marker = f"## {report.SECTION}\n"
    failures += accepts("the template with its block filled in",
                        replace_once(template, marker,
                                     marker + "\n" + filled + "\n"), 1)
    failures += accepts("the template answered none",
                        replace_once(template, marker, marker + "\nnone\n"), 0)

    failures += accepts("one entry", GOOD, 1)
    failures += accepts("two entries", HEAD + ENTRY + "\n" + ENTRY + TAIL, 2)
    failures += accepts("CRLF, as the web form sends",
                        GOOD.replace("\n", "\r\n"), 1)
    failures += accepts("None. in capitals", HEAD + "None.\n" + TAIL, 0)

    failures += refuses("no description", None, "exactly one")
    failures += refuses("the section twice", GOOD + HEAD + "none\n",
                        "exactly one")
    failures += refuses("the section only inside a comment",
                        "<!--\n" + HEAD + "none\n-->\n", "exactly one")
    failures += refuses("an empty section", HEAD + TAIL, "is not answered")
    failures += refuses("prose without an entry",
                        HEAD + "A few small things.\n" + TAIL, "no ### entry")
    failures += refuses("none beside an entry", HEAD + "none\n\n" + ENTRY + TAIL,
                        "also lists defects")
    for field in report.FIELDS:
        line = next(l for l in ENTRY.splitlines() if l.startswith(f"- {field}:"))
        # Text of the previous field may follow, so remove the line whole.
        failures += refuses(f"no '{field}'", replace_once(GOOD, line + "\n", ""),
                            f"'{field}' is missing or empty")
    failures += refuses("an empty last field",
                        replace_once(GOOD, "- Test: PipeWait case 4 fails "
                                     "without it", "- Test:"),
                        "'Test' is missing or empty")
    failures += refuses("Fixed here: maybe",
                        replace_once(GOOD, "Fixed here: yes", "Fixed here: maybe"),
                        "must start with yes or no")
    failures += refuses("Test: none",
                        replace_once(GOOD, "PipeWait case 4 fails without it",
                                     "none"), "without a reason")
    failures += refuses("an unnamed entry",
                        replace_once(GOOD, "### Pipe read hangs", "###"),
                        "no name")
    failures += exit_codes()

    for failure in failures:
        print(f"ERROR\tpr-defect-report-controls: {failure}")
    if failures:
        print("FAIL pr-defect-report controls")
        return 1
    report_pass("pr-defect-report controls",
                "the unfilled template, a missing, doubled, hidden or empty "
                "section, prose without an entry and each missing field are "
                "refused; none and filled entries pass; the template offers "
                "CLA.md's sentence, inside a comment", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
