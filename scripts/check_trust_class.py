#!/usr/bin/env python3
"""Check scripts/trust_class.tsv against the kernel's `use` edges (#1621).

The rules live in scripts/trust_class.py; this is its fast-gate entry. The
lexical `use` edges are a pre-check: `make trustedbasecheck` repeats the
check over the kernel images' call graphs. The test-name row rule runs here
too, over the files `use`-reachable from the image roots (#1869), so a new
probe file without a row fails langcheck before any kernel build.
"""

import sys

import trust_class
from pass_line import report_pass


def main() -> int:
    table, problems = trust_class.read_table()
    edges = trust_class.use_edges()
    problems += trust_class.table_problems(
        table, edges, lambda name: (trust_class.REPO_ROOT / name).exists(),
        complete=False)
    reached = trust_class.lexical_image_sources(edges)
    problems += [
        f"{name}: reached by `use` from a kernel image root and named like "
        "test machinery, with no test or production row (#1869)"
        for name in trust_class.unnamed_test_files(table, reached)]
    for problem in problems:
        print(f"ERROR trust-class: {problem}")
    if problems:
        print(f"FAIL trust-class: {len(problems)} problem(s) in scripts/trust_class.tsv")
        return 1
    report_pass("trust-class",
                f"{len(table.test)} kernel-test file(s) and {len(table.hooks)} "
                f"hook(s) checked against {len(edges)} `use` edge(s)",
                files=len(table.test), edges=len(edges))
    return 0


if __name__ == "__main__":
    sys.exit(main())
