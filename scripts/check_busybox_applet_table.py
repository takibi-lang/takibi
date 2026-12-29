#!/usr/bin/env python3
"""Keep the BusyBox applet table in step with the pinned applet list.

The table docs/compatibility/busybox-applets.tsv has one row for every name
of the pinned busybox-static --list. It refuses a missing or extra name, a
class outside A/B/C, a class B row without a reason and an issue, a class C
row without a reason, a class A or B row without a command line and observed
syscalls, and a class A row that makes a syscall kernel/SYSCALLS.md does not
serve without naming an issue for the gap.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import sys

from pass_line import report_pass

ROOT = pathlib.Path(__file__).resolve().parents[1]
TABLE = ROOT / "docs/compatibility/busybox-applets.tsv"
NAMES = ROOT / "docs/compatibility/busybox-applet-names.txt"
SYSCALLS = ROOT / "kernel/SYSCALLS.md"

HEADER = ["applet", "class", "reason", "issues", "command", "syscalls"]
EXPECTED_COUNTS = {"A": 189, "B": 64, "C": 52}
ISSUE_REF = re.compile(r"^#[0-9]+$")
SYSCALL_STATUSES = {"Implemented", "Partial", "Not implemented", "Test root only"}


def syscall_rows(path: pathlib.Path) -> dict[str, str]:
    """Return each call name in kernel/SYSCALLS.md and its status."""
    names: dict[str, str] = {}
    for line in path.read_text(encoding="ascii").splitlines():
        if not line.startswith("|"):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if len(cells) < 4 or cells[0] in ("#", "---"):
            continue
        if set(cells[0]) <= set("-: "):
            continue
        if cells[2] not in SYSCALL_STATUSES:
            continue
        for name in cells[1].split("/"):
            names[name.strip()] = cells[2]
    return names


def fail(message: str) -> None:
    raise ValueError(message)


def load_names(path: pathlib.Path) -> list[str]:
    names = [line.strip() for line in path.read_text(encoding="ascii").splitlines()]
    if not names:
        fail(f"{path} has no applet names")
    if any(not name for name in names):
        fail(f"{path} has a blank applet name")
    if len(names) != len(set(names)):
        fail(f"{path} has a duplicate applet name")
    return names


def load_table(path: pathlib.Path) -> list[dict[str, str]]:
    lines = path.read_text(encoding="ascii").splitlines()
    if not lines:
        fail(f"{path} is empty")
    if lines[0].split("\t") != HEADER:
        fail(f"{path} header is {lines[0]!r}, expected {chr(9).join(HEADER)!r}")
    rows = []
    for number, line in enumerate(lines[1:], start=2):
        cells = line.split("\t")
        if len(cells) != len(HEADER):
            fail(f"{path}:{number} has {len(cells)} columns, expected {len(HEADER)}")
        row = dict(zip(HEADER, cells))
        if not row["applet"]:
            fail(f"{path}:{number} has an empty applet name")
        rows.append(row)
    return rows


def issue_tokens(cell: str, where: str) -> list[str]:
    if cell == "-":
        return []
    tokens = cell.split()
    for token in tokens:
        if not ISSUE_REF.match(token):
            fail(f"{where} has a malformed issue reference {token!r}")
    if len(tokens) != len(set(tokens)):
        fail(f"{where} repeats an issue reference")
    return tokens


def check(table_path: pathlib.Path, names_path: pathlib.Path,
          syscalls_path: pathlib.Path) -> int:
    names = load_names(names_path)
    rows = load_table(table_path)
    statuses = syscall_rows(syscalls_path)

    table_names = [row["applet"] for row in rows]
    if len(table_names) != len(set(table_names)):
        duplicates = sorted({name for name in table_names
                             if table_names.count(name) > 1})
        fail("busybox applet table has duplicate names: " + " ".join(duplicates))
    missing = [name for name in names if name not in set(table_names)]
    extra = [name for name in table_names if name not in set(names)]
    if missing or extra:
        parts = []
        if missing:
            parts.append("missing " + " ".join(missing))
        if extra:
            parts.append("extra " + " ".join(extra))
        fail("busybox applet table drift: " + "; ".join(parts))

    counts = {key: 0 for key in EXPECTED_COUNTS}
    for row in rows:
        applet = row["applet"]
        cls = row["class"]
        if cls not in EXPECTED_COUNTS:
            fail(f"{applet} has class {cls!r}, expected A, B or C")
        counts[cls] += 1
        where = f"{applet} ({cls})"
        issues = issue_tokens(row["issues"], where)
        if not row["reason"].strip():
            fail(f"{applet} ({cls}) has no reason")
        if cls in ("A", "B"):
            if row["command"] == "-" or not row["command"].strip():
                fail(f"{applet} ({cls}) has no typical command line")
            if row["syscalls"] == "-" or not row["syscalls"].strip():
                fail(f"{applet} ({cls}) has no observed syscalls")
        if cls == "B" and not issues:
            fail(f"class B applet {applet} names no issue")
        if cls == "A":
            for call in row["syscalls"].split():
                status = statuses.get(call)
                if status not in ("Implemented", "Partial") and not issues:
                    fail(f"class A applet {applet} calls {call} with no issue")
    if counts != EXPECTED_COUNTS:
        fail("class counts are " +
             " ".join(f"{key}={counts[key]}" for key in sorted(counts)) +
             ", expected " +
             " ".join(f"{key}={EXPECTED_COUNTS[key]}" for key in sorted(EXPECTED_COUNTS)))

    report_pass(
        "busybox-applet-table",
        f"{len(rows)} applets match {len(names)} pinned names "
        f"(A={counts['A']} B={counts['B']} C={counts['C']})",
        applets=len(rows),
        names=len(names),
        class_a=counts["A"],
        class_b=counts["B"],
        class_c=counts["C"],
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--table", type=pathlib.Path, default=TABLE)
    parser.add_argument("--names", type=pathlib.Path, default=NAMES)
    parser.add_argument("--syscalls", type=pathlib.Path, default=SYSCALLS)
    args = parser.parse_args()
    try:
        return check(args.table, args.names, args.syscalls)
    except (OSError, ValueError) as error:
        print(f"FAIL busybox-applet-table: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
