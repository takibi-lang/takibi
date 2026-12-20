#!/usr/bin/env python3
"""Audit defect rows that have no docs/defects.tsv row.

Maintainer decision 2026-12-20: before landing, the coordinator diffs the
defect tables of the session audits against the ledger. Every audit row
must become one ledger row whose `audit` column is `<file stem>:<n>`, where
n counts the audit's defect-table rows from 1 through every table in the
file (an addendum's table continues the numbering). A row whose first cell
starts with "none" is not a defect, and a row that names an existing ledger
id (D2698) is recorded under that id. --since DATE skips audits whose stem
sorts before DATE (stems start with the ISO date).

Usage: audit_ledger_diff.py AUDITS_DIR [--ledger docs/defects.tsv] [--since 2026-12-20]
Prints one line per missing row and exits 1 when any is missing.

Controls: scripts/check_audit_ledger_diff_controls.py.
"""

import argparse
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
AUDIT_COLUMN = 11


ID = re.compile(r"\bD\d{4}\b")


def ledger_refs(ledger):
    """(stem, n) audit references and the set of ledger ids."""
    refs, ids = set(), set()
    lines = pathlib.Path(ledger).read_text(encoding="utf-8").splitlines()
    for line in lines[1:]:
        fields = line.split("\t")
        ids.add(fields[0])
        if len(fields) <= AUDIT_COLUMN or fields[AUDIT_COLUMN] in ("", "-"):
            continue
        stem, _, num = fields[AUDIT_COLUMN].rpartition(":")
        if num.isdigit():
            refs.add((stem, int(num)))
    return refs, ids


def audit_rows(path):
    """The first cells of the defect-table rows, in order."""
    rows, in_table = [], False
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("| Defect"):
            in_table = True
            continue
        if not in_table:
            continue
        if not line.startswith("|"):
            in_table = False
            continue
        if line.startswith("|-") or line.startswith("|:"):
            continue
        cell = line.split("|")[1].strip()
        if cell in ("", "-") or cell.lower().startswith("none"):
            continue
        rows.append(cell)
    return rows


def missing(audits_dir, ledger, since=""):
    refs, ids = ledger_refs(ledger)
    out = []
    for path in sorted(pathlib.Path(audits_dir).glob("*.md")):
        if path.stem < since:
            continue
        for n, cell in enumerate(audit_rows(path), 1):
            if (path.stem, n) in refs or set(ID.findall(cell)) & ids:
                continue
            out.append((path.stem, n, cell))
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("audits_dir")
    parser.add_argument("--since", default="")
    parser.add_argument("--ledger", default=str(ROOT / "docs/defects.tsv"))
    args = parser.parse_args()
    rows = missing(args.audits_dir, args.ledger, args.since)
    for stem, n, cell in rows:
        print(f"{stem}:{n}\t{cell[:100]}")
    if rows:
        print(f"{len(rows)} audit defect rows have no ledger row",
              file=sys.stderr)
        return 1
    print("every audit defect row has a ledger row")
    return 0


if __name__ == "__main__":
    sys.exit(main())
