#!/usr/bin/env python3
"""Each kernel's main.o compile stays inside a budget of allocated words.

GitHub issue #923. #917 removed quadratic scans from the compiler front end:
the QEMU main.o compile went from 53 GB allocated (about 6.6e9 words) to
7.2 GB. Quadratic list scans have no lintable shape (check_text_search.py
catches only the substring-search one), so this holds the result instead.
The compiler writes the words it allocated on the OCaml heap
(`--facts allocwords`, Gc.allocated_bytes at exit). Unlike wall or CPU time
that number does not depend on host load: the same sources and compiler give
the same count, so the check needs no reference run and costs nothing beyond
the compile the build already does. The length of the checkout's path moves
it by about 0.02% per 60 characters, and a first compile into an empty facts
directory counts about 0.01% less than a repeat.

A budget is a ceiling with headroom, not an estimate. When ordinary kernel
growth reaches it, raise it to the new measurement plus about 25% and say so
in the commit; when a single change crosses it, look for a new quadratic pass
in the compiler first.

Usage: buildcheck_compile_alloc_budget.py qemu|rpi5 WORDS_FILE
"""

import sys
from pathlib import Path

from pass_line import report_pass

# Measured 471,111,858 words on 2026-10-24 after #995 (the region planner
# reads the AST instead of printing it; 729,265,200 for the same kernel just
# before, 690,697,545 after #921 and 903,223,947 after #917), the same count
# on repeated runs; the budget is that plus about 25%. The pre-#917 compile
# used about 6.6e9. Re-measured 471,083,467 after #996; #997 profiled the
# scope Hashtbl.copy calls (0.01% of compile CPU) and left them, so the
# budget stays that plus about 25%. #1283 measured 585,166,850 before removing
# a Printf per character from overload keys and 522,242,895 after; the budget
# did not change.
# RootHeld entry migration on published 88c1912c measured 593,876,226
# words with the unchanged compiler. A bounded witness-propagation profile
# found 99,139,467 words; replacing intersection with disjoint increased the
# total to 624,878,992, so that candidate was discarded. The approved #1472
# refresh keeps about 25% headroom. With the private Running factory and
# its confined callers that checkpoint measured 593,876,245 words. The
# closed commit-result API measured 593,855,092 before final documentation;
# the final source-bound measurement accompanies the milestone review.
# The checked scratch-provenance candidate on the initialization integration
# measured 756,077,880 words against 742,891,639 on published da32b328.
# Sharing type-shape queries saved only 112,011 words and did not resolve
# the ceiling; no new quadratic scan was found in the small new traversal.
# Restore the existing policy's approximately 25 percent headroom. The final
# source-bound compile measurement is recorded with the space review.
# The sparse user L3 owner pool adds one RegionPool specialization and its
# reservation and retirement paths. QEMU measures 966,370,981 words against
# 944,297,610 at c6dfb02bd. Matched phase counters locate most of the increase
# in type checking. The noinline trial saves only 4,462 words. Restore the
# existing policy's approximately 25 percent headroom.
# 827,726,582 at 23550a3f4, from 1,193,404,261 before: a membership test per
# callee in the reachability loops (Set.inter and Set.disjoint both split the
# larger set), no environment copy after an if, no Printf in loc_key. The
# budget is lowered to that plus about 25%.
# 878,078,130 with #2510, from 1,006,550,258 before: fewer copies and strings
# in the front end, and the full borrow analysis in every compile (141 M). The
# budget is unchanged.
# 1,036,601,265 with the threads of #2375, against 1,001,914,852 at d9044accb:
# the kernel's own growth, 3.5% over the nine changes of #2382, #2370, #2120 and
# #2372 to #2375, with no jump in one of them.
# 926,769,165 on 2026-12-25 (#1841), from 1,036,595,562: 51 M went into the
# canonical path of a source file, computed at each use of a name, which made
# the count follow the length of the checkout's path (1,065,930,071 with a path
# of 118 characters, 1,036,785,920 with 59), and 59 M into the names of the
# interrupt instructions, collected at each call. The budget is unchanged.
# GitHub issue #2741: the RPi5 compile has its own budget (maintainer,
# 2026-12-27: 1,250 million words). It measured 1,114,972,920 words at
# fa7fb6c76, against 1,011,978,130 for QEMU; main 26a6e3a25 measured
# 1,135,297,001. The headroom is about 12%, not the 25% above.
# 1,109,343,767 with the named AF_UNIX sockets of #2384, which add one file and
# 900 lines; aa4d8b08e was within 1% of the old budget. 1,200 million now.
BUDGET_WORDS = {
    "qemu": 1_200_000_000,
    "rpi5": 1_250_000_000,
}


def check(target: str, text: str) -> str | None:
    """Return an error message, or None when the count is within budget."""
    if target not in BUDGET_WORDS:
        return f"unknown target {target!r}; known: {sorted(BUDGET_WORDS)}"
    stripped = text.strip()
    if not stripped.isdigit():
        return f"allocated-words file is not one decimal integer: {stripped[:40]!r}"
    words = int(stripped)
    budget = BUDGET_WORDS[target]
    if words > budget:
        return (f"{target} main.o compile allocated {words:,} words, over its "
                f"budget of {budget:,} (#923). A jump usually means a new "
                f"quadratic pass in the compiler; ordinary growth means raising "
                f"BUDGET_WORDS in scripts/buildcheck_compile_alloc_budget.py")
    return None


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    target, path = argv[1], Path(argv[2])
    try:
        text = path.read_text()
    except OSError as error:
        print(f"FAIL compile-alloc-budget: cannot read {path}: {error}")
        return 1
    error = check(target, text)
    if error:
        print(f"FAIL compile-alloc-budget: {error}")
        return 1
    words = int(text.strip())
    report_pass("compile-alloc-budget",
                f"{target} main.o compile allocated {words:,} words, "
                f"{100 * words // BUDGET_WORDS[target]}% of its budget",
                words=words)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
