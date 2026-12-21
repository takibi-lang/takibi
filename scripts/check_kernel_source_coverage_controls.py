#!/usr/bin/env python3
"""Controls for scripts/buildcheck_kernel_source_coverage.py (GitHub issue
#1973): a planted kernel .tkb file that no record names fails, as do an
exempt row for a covered file, a row for a missing file and an empty record
set; the exemption file parses. The check itself runs at the end of
allcheck, over that run's compile records."""

import sys

import buildcheck_kernel_source_coverage as coverage
from pass_line import report_pass

if __name__ == "__main__":
    _, failures = coverage.load_exempt(coverage.EXEMPT)
    for f in failures:
        print("FAIL kernel-source-coverage-control: " + f, file=sys.stderr)
    if failures:
        sys.exit(1)
    problems = coverage.control()
    for p in problems:
        print("FAIL kernel-source-coverage-control: " + p, file=sys.stderr)
    if problems:
        sys.exit(1)
    report_pass("kernel-source-coverage-control",
                "a planted uncompiled file, a covered exempt row, a row for a "
                "missing file and an empty record set fail",
                refused=len(coverage.REFUSED))
