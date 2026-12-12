#!/usr/bin/env python3
"""Controls for ci_time_budget.py (#816)."""

import pathlib

from ci_time_budget import (CI, MAKEFILE, CI_CPU_FACTOR, job_limit_minutes,
                            part_lanes, project, projection, verdict)
from pass_line import CaseCount, report_pass


def main() -> int:
    cases = CaseCount()
    text = CI.read_text()
    limit = job_limit_minutes(text)
    assert limit > 0
    cases.note()
    assert verdict(limit * 60 * 0.75, limit)[0], "exactly the budget passes"
    cases.note()
    assert not verdict(limit * 60 * 0.75 + 1, limit)[0], "past the budget fails"
    cases.note()
    assert not verdict(limit * 60, limit)[0], "the hard limit itself fails"
    for name, broken in {
        "no limit": text.replace(f"timeout-minutes: {limit}", ""),
        "two limits": text.replace(f"    timeout-minutes: {limit}\n",
                                   f"    timeout-minutes: {limit}\n    timeout-minutes: 5\n"),
        "job renamed": text.replace("  hardware-free:\n", "  other:\n"),
    }.items():
        assert broken != text, f"control {name} changed nothing"
        cases.note()
        try:
            job_limit_minutes(broken)
        except ValueError:
            continue
        raise AssertionError(name)
    # #1681: the projection.
    parts = part_lanes()
    assert set(parts) == set(CI_CPU_FACTOR), "a CI part has no CI_CPU_FACTOR, or a factor no part"
    cases.note()
    makefile = "agg: leaf-a leaf-b\nleaf-a:\n\tx\n"
    rows = projection({"qemu": ["agg", "lone"]}, {"leaf-a": 100.0, "leaf-b": 50.0},
                      makefile, limit)
    (part, seconds, over, missing), = rows
    assert missing == ["lone"], "an unmeasured lane was not named"
    assert abs(seconds - (510 + CI_CPU_FACTOR["qemu"] * 150)) < 1e-6, \
        "an aggregate was not replaced by its prerequisites"
    assert not over, "a small part was projected over budget"
    cases.note()
    big = projection({"race": ["slow"]}, {"slow": 1e6}, makefile, limit)
    assert big[0][2], "a part far over budget was not flagged"
    cases.note()
    unknown = projection({"newpart": ["slow"]}, {"slow": 1.0}, makefile, limit)
    assert unknown[0][1] is None, "a part without a factor was projected"
    cases.note()
    project([])
    report_pass("ci-time-budget controls",
                f"the {limit} min limit is read from {pathlib.Path(CI)}; the budget boundary "
                f"and {cases.ran} shapes behave", controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
