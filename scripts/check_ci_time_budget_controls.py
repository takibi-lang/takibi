#!/usr/bin/env python3
"""Controls for ci_time_budget.py (#816)."""

import json
import pathlib
import subprocess
import sys
import tempfile

from ci_time_budget import (CI, MAKEFILE, CI_CPU_FACTOR, CI_SETUP_SECONDS,
                            PROJECTION_FAILS, REFIT_MARGIN, job_limit_minutes,
                            part_lanes, project, projection, refit,
                            run_part_times, verdict)
from pass_line import CaseCount, report_pass


def main(argv: list) -> int:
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
    assert set(parts) == set(CI_CPU_FACTOR) == set(CI_SETUP_SECONDS), \
        "a CI part has no CI_CPU_FACTOR or CI_SETUP_SECONDS, or one names no part"
    cases.note()
    makefile = "agg: leaf-a leaf-b\nleaf-a:\n\tx\n"
    rows = projection({"qemu": ["agg", "lone"]}, {"leaf-a": 100.0, "leaf-b": 50.0},
                      makefile, limit)
    (part, seconds, over, missing), = rows
    assert missing == ["lone"], "an unmeasured lane was not named"
    assert abs(seconds - (CI_SETUP_SECONDS["qemu"] + CI_CPU_FACTOR["qemu"] * 150)) < 1e-6, \
        "an aggregate was not replaced by its prerequisites"
    assert not over, "a small part was projected over budget"
    cases.note()
    big = projection({"race": ["slow"]}, {"slow": 1e6}, makefile, limit)
    assert big[0][2], "a part far over budget was not flagged"
    cases.note()
    unknown = projection({"newpart": ["slow"]}, {"slow": 1.0}, makefile, limit)
    assert unknown[0][1] is None, "a part without a factor was projected"
    cases.note()
    # #1695 stage 2: --refit. Setup is job start to first lane, the slowest
    # rounded up; the factor is the largest fit plus the margin; a part
    # missing from a run is refused rather than fitted from fewer runs.
    with tempfile.TemporaryDirectory() as tmp:
        run = pathlib.Path(tmp) / "1"
        lanes = run / "lane-timing-qemu" / "lane-timing"
        lanes.mkdir(parents=True)
        (lanes / "a.jsonl").write_text(json.dumps({"lane": "a", "start": 1123.0}) + "\n")
        (run / "jobs.tsv").write_text("qemu\t1000\t2000\n")
        times = run_part_times(run)
        assert times == {"qemu": (1000.0, 123.0)}, f"run times read wrong: {times}"
        cases.note()
        setups, factors, problems = refit(
            {"1": times, "2": {"qemu": (1500.0, 100.0)}}, {"qemu": ["a"]},
            {"a": 1000.0}, "")
        assert problems == [] and setups == {"qemu": 130}, (setups, problems)
        assert factors == {"qemu": round(1.4 + REFIT_MARGIN, 2)}, factors
        cases.note()
        _, _, problems = refit({"1": times, "2": {}}, {"qemu": ["a"]}, {"a": 1000.0}, "")
        assert problems, "a part missing from one run was fitted"
        cases.note()
        # An over-budget projection fails the lane while PROJECTION_FAILS.
        receipts = pathlib.Path(tmp) / "green"
        receipts.mkdir()
        lane = parts["race"][0]
        (receipts / "x.jsonl").write_text(json.dumps({"lane": lane, "cpu": 1e7}) + "\n")
        assert PROJECTION_FAILS, "the projection is report-only again"
        assert project([str(receipts)]) == 1, "an over-budget projection did not fail"
        cases.note()
        # #1695 (D2649): this script once ran the projection and dropped its
        # status, so an over-budget part could never fail langcheck. The
        # script itself, pointed at the planted receipts, must exit 1.
        if not argv:
            ran = subprocess.run([sys.executable, __file__, str(receipts)],
                                 capture_output=True, text=True)
            assert ran.returncode == 1, f"the gate dropped the projection's status: {ran.returncode}"
            cases.note()
    if project(argv[:1]) != 0:
        return 1
    report_pass("ci-time-budget controls",
                f"the {limit} min limit is read from {pathlib.Path(CI)}; the budget boundary "
                f"and {cases.ran} shapes behave", controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
