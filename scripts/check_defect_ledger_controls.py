#!/usr/bin/env python3
"""Controls for scripts/check_defect_ledger.py (#1655).

Each rule runs in process against a synthetic tree, so a planted defect is
the only difference between a pass and a fail. Commit messages are passed
in rather than read from git, so the closing-commit rule is tested without
a repository.
"""

import pathlib
import sys
import tempfile

import check_defect_ledger as ledger
from control_patch import replace_once
from pass_line import CaseCount, report_pass

HEADER = "\t".join(ledger.COLUMNS) + "\n"
ROW1 = ("D0001\t2026-12-11\taudit\ttest\tkernel\tlock released before the "
        "store\tno test raced the store\tmodel check\thighest that fits\t"
        "#1700\tabc1234\t2026-12-11_1700:1\treviewed\t-\n")
ROW2 = ("D0002\t2026-12-12\tissue+commit\treview\tcompiler\twidth rule "
        "missed\tnot recorded\ttest\tno type for it yet\t#1701\t-\t-\tsample\tother/test\n")
GOOD = HEADER + ROW1 + ROW2
CASES = CaseCount()


def run(text, doc=None, messages=(), write_first=True):
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        (root / "docs").mkdir()
        (root / ledger.TABLE).write_text(text, encoding="utf-8")
        if write_first:
            ledger.check(root, write=True, messages=[])
        if doc is not None:
            (root / ledger.DOC).write_text(doc, encoding="ascii")
        return ledger.check(root, messages=list(messages))


def case(name, want, text=GOOD, **kw):
    CASES.note()
    _, problems = run(text, **kw)
    if not problems:
        return [f"{name}: the planted defect passed"]
    if not any(want in p for p in problems):
        return [f"{name}: reported {problems!r}, which does not name {want!r}"]
    return []


def main():
    failures = []
    CASES.note()
    rows, problems = ledger.check(ledger.ROOT)
    if problems or not rows:
        failures.append(f"the repository itself does not pass: {problems[:3]!r}")

    CASES.note()
    _, problems = run(GOOD, messages=[
        ("a" * 40, "Close #1700: fix\n\nFound-by: test\n"),
        ("b" * 40, "Close #1655: design\n\nFound-by: design\n")])
    if problems:
        failures.append(f"a well-formed tree was refused: {problems!r}")

    CASES.note()
    once = ledger.render(ledger.parse(GOOD)[0])
    if once != ledger.render(ledger.parse(GOOD)[0]) or "| 2026-12 |" not in once:
        failures.append("render is not deterministic or lost the month row")

    failures += case("a stale DEFECTS.md", "is stale", doc="# old\n")
    failures += case("a missing DEFECTS.md", "is stale", write_first=False)
    failures += case("a defect-closing commit with no row", "no docs/defects.tsv row names #1702",
                     messages=[("c" * 40, "Fix #1702 race\n\nFound-by: qemu\n")])
    failures += case("a column too few", "columns", text=GOOD.replace("\t-\t-\tsample", "\t-\tsample"))
    failures += case("an id out of sequence", "id 'D0003'", text=GOOD.replace("D0002", "D0003"))
    failures += case("dates out of order", "date order", text=GOOD.replace("2026-12-12", "2026-12-01"))
    failures += case("a non-date", "not a real date", text=GOOD.replace("2026-12-12", "2026-13-45"))
    failures += case("an unknown rung", "rung", text=GOOD.replace("model check", "luck"))
    failures += case("an unknown found_by", "found_by", text=GOOD.replace("\treview\t", "\tchance\t"))
    failures += case("design is not a defect", "design is not a defect",
                     text=GOOD.replace("\treview\t", "\tdesign\t"))
    failures += case("an audit row with no audit", "names no audit",
                     text=GOOD.replace("2026-12-11_1700:1", "-"))
    failures += case("an issue without #", "issues", text=GOOD.replace("#1701", "1701"))
    failures += case("an empty cell", "empty or padded", text=GOOD.replace("no type for it yet", ""))
    failures += case("non-ASCII text", "non-ASCII", text=GOOD.replace("width", "w\u00e9dth"))
    failures += case("a sample row without its keyword label", "auto_label",
                     text=GOOD.replace("other/test", "-"))
    failures += case("an unknown classified value", "classified",
                     text=GOOD.replace("\treviewed\t", "\tguessed\t"))
    failures += case("a moved header", "the header", text=replace_once(GOOD, "\trung\t", "\tlevel\t"))

    for failure in failures:
        print(f"ERROR\tdefect-ledger-controls: {failure}")
    if failures:
        print("FAIL defect-ledger controls")
        return 1
    report_pass("defect-ledger controls",
                "the repository and a well-formed tree pass, rendering is "
                "deterministic, and a stale or missing DEFECTS.md, an unrecorded "
                "defect-closing commit and each malformed-row shape are refused",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
