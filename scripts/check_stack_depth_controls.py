#!/usr/bin/env python3
"""Controls for buildcheck_stack_depth.py (GitHub issue #1571)."""
from buildcheck_stack_depth import MARGIN, callees, deepest, problems
from pass_line import CaseCount, report_pass

CASES = CaseCount()


def table(rows):
    header = "# takibi call graph, format 3\nfile\tline\tend_line\tname\tqualifiers\tdeclared\teffects\tparams\treturns\tcallees\n"
    return header + "".join(
        f"a.tkb\t1\t2\t{name}\t-\t-\t-\t-\t-\t{','.join(c + '@a.tkb:1' for c in calls) or '-'}\n"
        for name, calls in rows)


def main():
    budget = {"img": (1000 - MARGIN, MARGIN)}
    # main > a (inlined away, no frame) > b; main > c; b > main is recursion.
    graph = callees(table([("main", ["a", "c"]), ("a", ["b"]), ("b", ["main"]), ("c", [])]))
    frames = dict(main=100, b=600, c=50)
    CASES.note()
    depth, path = deepest(frames, graph)
    # Entering the cycle at a: a > b > main > c, the back edge main > a cut.
    assert (depth, path) == (750, ("a", "b", "main", "c")), (depth, path)
    CASES.note()
    assert not problems("img", 900, path, frames, budget)
    # Planted: a 400-byte array on b's frame makes the path deeper than budget.
    CASES.note()
    deeper = deepest(dict(frames, b=1000), graph)
    found = problems("img", deeper[0], deeper[1], dict(frames, b=1000), budget)
    assert found and "exceeds its budget" in found[0], found
    # The refusal names each frame of the path with its size (#2561).
    assert "a 0 > b 1000 > main 100 > c 50" in found[0], found
    CASES.note()
    found = problems("img", 1000 - 2 * MARGIN - 1, path, frames, budget)
    assert found and "far under" in found[0], found
    CASES.note()
    found = problems("other", 10, path, frames, budget)
    assert found and "no depth budget" in found[0], found
    report_pass("stack-depth controls",
                "an inlined-away hop is walked, recursion is cut, a planted "
                "deeper frame (named with its size) and a stale or missing budget are refused",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
