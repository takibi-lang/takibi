#!/usr/bin/env python3
"""Controls for ci_time_budget.py (#816)."""

import contextlib
import io
import json
import pathlib
import sys
import tempfile

import ci_time_budget
from ci_time_budget import (CI, MAKEFILE, CI_CPU_FACTOR, CI_SETUP_SECONDS,
                            PROJECTION_FAILS, REFIT_MARGIN, job_limit_minutes,
                            part_lanes, project, projection, refit, report,
                            run_part_times, verdict)
from pass_line import CaseCount, report_pass


def main(argv: list) -> int:
    cases = CaseCount()
    text = CI.read_text()
    limit = job_limit_minutes(text)
    assert limit > 0
    cases.note()
    budget = limit * 60 * 0.75
    assert verdict(0, budget, 300, limit)[0] == "PASS", "exactly the budget passes"
    cases.note()
    assert verdict(0, budget + 1, 300, limit)[0] == "FAIL", "past the budget fails"
    cases.note()
    assert verdict(0, limit * 60, 300, limit)[0] == "FAIL", "the hard limit itself fails"
    cases.note()
    # #2233: setup counts up to its normal length, checks always in full.
    assert verdict(300, budget - 299, 300, limit)[0] == "FAIL", \
        "a normal setup was not counted"
    cases.note()
    assert verdict(3000, budget - 299, 300, limit)[0] == "FAIL", \
        "slow setup hid slow checks"
    cases.note()
    assert verdict(3000, budget - 300, 300, limit)[0] == "WARN", \
        "slow setup with checks within budget is not a warning"
    cases.note()
    # The three red runs of 2026-12-22 and a green one: (part, whole minutes,
    # setup seconds). Every check passed in all four.
    for part, whole, setup, want in (("debug", 84.9, 3570, "WARN"),
                                     ("models", 73.6, 3120, "WARN"),
                                     ("qemu", 79.7, 2560, "WARN"),
                                     ("models", 20.0, 215, "PASS")):
        status, lines = report(setup, whole * 60 - setup, part, limit, [])
        assert status == 0 and lines[0].startswith(want), (part, lines)
        assert any(l.startswith("::warning ") for l in lines) == (want == "WARN"), lines
        assert ("SLOW" in lines[1]) == (want == "WARN"), lines
        cases.note()
    status, lines = report(240, budget, "qemu", limit, [("slow-lane", 999.0)])
    assert status == 1 and "slow-lane" in "\n".join(lines), \
        "slow checks are not red, or the slow lane is not named"
    cases.note()
    # The step's own arguments: a stamp out of order or an unknown part is
    # refused, not judged.
    now = 1_800_000_000.0
    quiet = io.StringIO()
    for args, want in (([now - 600, now - 300, "lang"], 0),
                       ([now - 600, now - 900, "lang"], 2),
                       ([now - 600, now + 900, "lang"], 2),
                       ([now - 600, now - 300, "nopart"], 2),
                       ([now - 60 * limit, now - 60 * limit + 240, "lang"], 1)):
        with contextlib.redirect_stdout(quiet), contextlib.redirect_stderr(quiet):
            got = ci_time_budget.main(["x", *map(str, args)], now)
        assert got == want, (args, got)
        cases.note()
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
    # #1695 stage 2: --refit. Setup is job start to first lane, the median
    # rounded up (#2233); the factor is the largest fit plus the margin; a part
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
        setups, _, _ = refit(
            {"1": times, "2": {"qemu": (1500.0, 100.0)}, "3": {"qemu": (5000.0, 3600.0)}},
            {"qemu": ["a"]}, {"a": 1000.0}, "")
        assert setups == {"qemu": 130}, f"one mirror-slow run became normal: {setups}"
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
        # gate itself (this main, in process: a fast-gate member spawns
        # nothing), pointed at the planted receipts, must return 1.
        if not argv:
            status = main([str(receipts)])
            assert status == 1, f"the gate dropped the projection's status: {status}"
            cases.note()
    if project(argv[:1]) != 0:
        return 1
    report_pass("ci-time-budget controls",
                f"the {limit} min limit is read from {pathlib.Path(CI)}; the budget boundary "
                f"and {cases.ran} shapes behave", controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
