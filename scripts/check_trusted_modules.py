#!/usr/bin/env python3
"""Confine unsafe blocks, raw pointer casts and externs to the trusted
modules of scripts/trusted_modules.tsv, with a per-category ratchet
(GitHub issue #1622). The rules live in scripts/trusted_modules.py.

`--lower` lowers the rows of files whose counts fell, for the same commit.
Controls: scripts/check_trusted_modules_controls.py.
"""

import sys

import trusted_modules
from pass_line import report_pass


def main(args: list[str]) -> int:
    found = trusted_modules.measure()
    if args == ["--lower"]:
        for line in trusted_modules.lower(trusted_modules.TABLE, found):
            print(f"lowered {line}")
        return 0
    if args:
        sys.exit("usage: check_trusted_modules.py [--lower]")
    rows, problems = trusted_modules.read_table()
    problems += trusted_modules.problems(found, rows)
    for problem in problems:
        print(f"ERROR trusted-modules: {problem}")
    if problems:
        print(f"FAIL trusted-modules: {len(problems)} problem(s) in "
              "scripts/trusted_modules.tsv")
        return 1
    sources = trusted_modules.kernel_sources()
    totals = [sum(c[i] for c in found.values()) for i in range(3)]
    report_pass(
        "trusted-modules",
        f"{totals[0]} unsafe block(s), {totals[1]} raw pointer cast(s) and "
        f"{totals[2]} extern(s) confined to {len(rows)} listed module(s) of "
        f"{len(sources)} kernel source(s), each equal to its row",
        files=len(sources), rows=len(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
