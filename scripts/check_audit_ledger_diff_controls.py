#!/usr/bin/env python3
"""Controls for scripts/audit_ledger_diff.py (maintainer decision 2026-12-20).

Each case builds a synthetic audits directory and ledger, so a planted
missing row is the only difference between a clean and a reported run.
"""

import pathlib
import tempfile

import audit_ledger_diff as diff
from pass_line import CaseCount, report_pass

HEADER = ("id\tdate\tprovenance\tfound_by\tclass\troot_cause\twhy_missed\t"
          "rung\twhy_not_higher\tissues\tcommits\taudit\tclassified\t"
          "auto_label\tduplicate_of\n")


def ledger_row(n, audit):
    return (f"D{n:04d}\t2026-12-20\taudit\ttest\tkernel\tc\tw\ttest\tx\t"
            f"#1\t-\t{audit}\treviewed\t-\t-\n")


TABLE_HEAD = ("| Defect | Root cause | Aid |\n"
              "|---|---|---|\n")
TWO = TABLE_HEAD + "| lock dropped early | race | log |\n| bad index | off by one | - |\n"
NONE = TABLE_HEAD + "| none | - | - |\n"
CASES = CaseCount()


def run(audits, ledger_rows, since=""):
    with tempfile.TemporaryDirectory() as raw:
        root = pathlib.Path(raw)
        adir = root / "audits"
        adir.mkdir()
        for name, text in audits.items():
            (adir / name).write_text(text, encoding="utf-8")
        led = root / "defects.tsv"
        led.write_text(HEADER + "".join(ledger_rows), encoding="utf-8")
        return diff.missing(adir, led, since)


def case(name, want, audits, ledger_rows, since=""):
    CASES.note()
    got = [(stem, row) for stem, row, _ in run(audits, ledger_rows, since)]
    if got != want:
        raise SystemExit(f"FAIL audit-ledger-diff-controls {name}: "
                         f"want {want}, got {got}")


def main():
    case("all-recorded", [], {"2026-12-20_1.md": "# #1\n" + TWO},
         [ledger_row(1, "2026-12-20_1:1"), ledger_row(2, "2026-12-20_1:2")])
    case("second-row-missing", [("2026-12-20_1", 2)],
         {"2026-12-20_1.md": "# #1\n" + TWO},
         [ledger_row(1, "2026-12-20_1:1")])
    case("whole-audit-missing", [("2026-12-20_2", 1), ("2026-12-20_2", 2)],
         {"2026-12-20_2.md": TWO}, [])
    case("none-row-ignored", [], {"2026-12-20_3.md": NONE}, [])
    # An addendum's second table continues the numbering (defect-followup).
    case("addendum-continues-numbering", [("2026-12-20_4", 3)],
         {"2026-12-20_4.md": TWO + "\n## addendum\n\n" + TABLE_HEAD
          + "| late find | x | - |\n"},
         [ledger_row(1, "2026-12-20_4:1"), ledger_row(2, "2026-12-20_4:2")])
    case("existing-id-counts", [],
         {"2026-12-20_5.md": TABLE_HEAD + "| D0001 (existing row) | x | - |\n"},
         [ledger_row(1, "2026-12-19_9:1")])
    case("unknown-id-reported", [("2026-12-20_5", 1)],
         {"2026-12-20_5.md": TABLE_HEAD + "| D0009 typo | x | - |\n"},
         [ledger_row(1, "2026-12-19_9:1")])
    case("since-skips-older", [("2026-12-20_6", 1), ("2026-12-20_6", 2)],
         {"2026-12-19_6.md": TWO, "2026-12-20_6.md": TWO}, [],
         since="2026-12-20")
    case("non-md-ignored", [], {"notes.txt": TWO}, [])
    report_pass("audit-ledger-diff-controls",
                f"{CASES.ran} cases", cases=CASES.ran)


if __name__ == "__main__":
    main()
