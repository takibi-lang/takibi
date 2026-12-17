#!/usr/bin/env python3
"""Controls for scripts/buildcheck_test_production_delta.py (GitHub issue #1801).

Planted nm listings and ceiling tables: an added test-only symbol over the
ceiling fails, a measurement far below the ceiling asks for it to be lowered,
a symbol present in both images or of a non-text type is not counted, and a
table row without an issue reference is refused. The committed table is read
too, so a malformed row fails in the fast gate rather than at the next build.
"""

import tempfile
from pathlib import Path

import buildcheck_test_production_delta as check
from pass_line import CaseCount, report_pass

CASES = CaseCount()

TEST_NM = """\
0000000000001000 0000000000000010 T shared_entry
0000000000001010 0000000000000020 t probe_a
0000000000001030 0000000000000030 T probe_b
0000000000002000 0000000000000008 D probe_data
0000000000001060 t unsized_label
"""
PRODUCTION_NM = """\
0000000000001000 0000000000000014 T shared_entry
"""
EXTRA = "0000000000001100 0000000000000004 t probe_added\n"


def measure(test: str, production: str) -> tuple[int, int]:
    CASES.note()
    only = check.delta(check.text_symbols(test), check.text_symbols(production))
    return len(only), sum(only.values())


def expect(found: list[str], needle: str, case: str) -> None:
    CASES.note()
    if not any(needle in problem for problem in found):
        raise SystemExit(f"{case}: expected a problem naming {needle!r}, got {found}")


def table_problems(text: str) -> list[str]:
    CASES.note()
    with tempfile.TemporaryDirectory() as temporary:
        path = Path(temporary) / "delta.tsv"
        path.write_text(text, encoding="ascii")
        return check.read_table(path)[1]


def main() -> int:
    base = measure(TEST_NM, PRODUCTION_NM)
    # Only sized text symbols absent from production count: probe_a, probe_b.
    if base != (2, 0x50):
        raise SystemExit(f"baseline measured {base}, expected (2, 80)")
    if check.verdict("p", base, base):
        raise SystemExit("an exact ceiling was refused")
    grown = measure(TEST_NM + EXTRA, PRODUCTION_NM)
    expect(check.verdict("p", grown, base), "exceed the ceiling", "added symbol")
    loose = (base[0] + check.SLACK_SYMBOLS + 1, base[1])
    expect(check.verdict("p", base, loose), "lower the ceiling", "stale symbols ceiling")
    loose = (base[0], base[1] + check.SLACK_BYTES + 1)
    expect(check.verdict("p", base, loose), "lower the ceiling", "stale bytes ceiling")
    header = "\t".join(check.HEADER) + "\n"
    expect(table_problems(header + "qemu\t1\t2\tno issue\n"), "names no issue",
           "reason without issue")
    expect(table_problems(header + "qemu\t1\tx\t#1\n"), "integers", "non-integer")
    expect(table_problems(header + "qemu\t1\t2\t#1\nqemu\t1\t2\t#1\n"),
           "listed twice", "duplicate row")
    expect(table_problems("platform\tbytes\n"), "header", "bad header")
    rows, problems = check.read_table(check.TABLE)
    CASES.note()
    if problems or set(rows) != {"qemu", "rpi5"}:
        raise SystemExit(f"committed table: {problems or sorted(rows)}")
    report_pass("test-production-delta controls",
                "an added test-only symbol and a stale ceiling are refused, "
                "shared and non-text symbols are not counted",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
