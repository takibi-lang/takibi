#!/usr/bin/env python3
"""Fail a CI part that used more than its time budget (GitHub issue #816).

usage: ci_time_budget.py JOB_START_EPOCH [LANE_TIMING_DIR]

The hardware-free job's `timeout-minutes` in .github/workflows/ci.yml is a
hard limit: a part that reaches it is cancelled with no verdict and, before
#816, no timing either (the failure-evidence upload runs on failure, not on
cancellation). cicheck reached it on 2026-10-17 after growing for weeks with
every run still green, so nothing said it was growing. This step runs after
the checks and fails the part once it has used more than BUDGET_FRACTION of
the limit, while the part still finishes and its lane timing is printed --
a red run that names the slowest lanes instead of a cancelled one.

The fix for a red budget is never only a higher limit: split the part, or
explain the growth (the issue's "no unexplained growth" rule).

usage: ci_time_budget.py --project [RECEIPT_DIR]

GitHub issue #1681: the budget above is seen only on CI, after the run; land
stayed green for a day while the race part grew past it (#1679), and the
qemu part ran 79 min of a 67.5 min budget in run 48985378068 (#1695).
--project estimates each part's CI wall time from the last green local
allcheck's lane receipts (land.sh keeps them; see check_lane_budget.py):

    projected = CI_SETUP_SECONDS + CI_CPU_FACTOR[part] * (sum of lane cpu)

An aggregate lane with no receipt is replaced by its Makefile prerequisites.
CPU seconds, not elapsed, because elapsed stretches with local contention;
the per-part factor absorbs what CPU misses (race lanes wait on windows).
Derivation, from three CI runs on 2026-12-12 (48977086484, 48985378068,
48988968544) against the green receipts of the same day: setup about 510 s
(the lang part's job less its 453 cpu-seconds of lanes, consistent with
qemu), then each factor is (the slowest CI job of that part - setup) / its
cpu sum: lang 966 s / 453, models 1608 s / 3169 (TLC is parallel, so below
1), qemu 4754 s / 5013, racelong 2271 s / 1206, race 3064 s / 1843. CI wall
times varied by up to 25% between those runs; re-derive from the lane
timing CI now uploads on every run.

Report-only (PROJECTION_FAILS False, maintainer decision on #1681, option
B) until #1695 brings the qemu part back under budget: a part over budget
prints WARN. Flipping the constant makes it fail langcheck.
"""

import json
import pathlib
import re
import subprocess
import sys
import time

CI = pathlib.Path(".github/workflows/ci.yml")
BUDGET_FRACTION = 0.75
JOB = "hardware-free"
MAKEFILE = pathlib.Path("Makefile")
PROJECTION_FAILS = False
CI_SETUP_SECONDS = 510
# debug (#1695) is qemu's lanes split in two; it takes qemu's factor until
# its own CI runs re-derive both from the per-lane artifacts.
CI_CPU_FACTOR = {"lang": 1.01, "models": 0.35, "qemu": 0.85, "debug": 0.85,
                 "racelong": 1.46, "race": 1.39}
PART_DEF = re.compile(r"^CICHECK_PART_([A-Z]+) := ", re.M)


def job_limit_minutes(text: str, job: str = JOB) -> int:
    """The job's timeout-minutes; ValueError when absent or ambiguous."""
    block = re.search(rf"^  {re.escape(job)}:\n((?:    .*\n|\s*\n)+)", text, re.M)
    if not block:
        raise ValueError(f"{CI} has no job {job}")
    limits = re.findall(r"^    timeout-minutes: (\d+)\s*$", block.group(1), re.M)
    if len(limits) != 1:
        raise ValueError(f"{CI}'s job {job} has {len(limits)} timeout-minutes, expected 1")
    return int(limits[0])


def slowest_lanes(directory: pathlib.Path, count: int = 8) -> list:
    records = []
    for path in sorted(directory.glob("*.jsonl")) if directory.is_dir() else []:
        for line in path.read_text().splitlines():
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    records.sort(key=lambda r: r.get("elapsed", 0), reverse=True)
    return [(r.get("lane", "?"), float(r.get("elapsed", 0))) for r in records[:count]]


def verdict(elapsed: float, limit_minutes: int) -> tuple:
    """(ok, budget seconds)."""
    budget = limit_minutes * 60 * BUDGET_FRACTION
    return elapsed <= budget, budget


def green_receipts(directory: pathlib.Path) -> dict:
    """{lane: cpu seconds} from a lane timing directory."""
    cpu = {}
    for path in sorted(directory.glob("*.jsonl")) if directory.is_dir() else []:
        for line in path.read_text().splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if "cpu" in record:
                cpu[record["lane"]] = float(record["cpu"])
    return cpu


def part_lanes(makefile: pathlib.Path = MAKEFILE) -> dict:
    """{part: [lanes]} as make expands CICHECK_PART_<NAME>."""
    names = [f"CICHECK_PART_{p}" for p in PART_DEF.findall(makefile.read_text())]
    recipe = "; ".join(f"echo '{n}='$({n})" for n in names)
    out = subprocess.run(
        ["make", "-s", "--no-print-directory", "-f", str(makefile),
         "--eval", f"_ci_budget_print: ; @{recipe}", "_ci_budget_print"],
        capture_output=True, text=True, check=True, timeout=10).stdout
    return {k[len("CICHECK_PART_"):].lower(): v.split()
            for k, v in (line.split("=", 1) for line in out.splitlines())}


def lane_cpu(lane: str, cpu: dict, makefile_text: str, seen=()) -> tuple:
    """(cpu seconds, unmeasured lanes): a lane without a receipt is replaced
    by its Makefile prerequisites."""
    if lane in cpu:
        return cpu[lane], []
    rule = re.search(rf"^{re.escape(lane)}:([^=\n]*)$", makefile_text, re.M)
    deps = rule.group(1).split() if rule else []
    if not deps or lane in seen:
        return 0.0, [lane]
    total, missing = 0.0, []
    for dep in deps:
        seconds, gone = lane_cpu(dep, cpu, makefile_text, seen + (lane,))
        total += seconds
        missing += gone
    return total, missing


def projection(parts: dict, cpu: dict, makefile_text: str, limit_minutes: int) -> list:
    """[(part, projected seconds, over budget, unmeasured lanes)]."""
    budget = limit_minutes * 60 * BUDGET_FRACTION
    rows = []
    for part, lanes in parts.items():
        total, missing = 0.0, []
        for lane in lanes:
            seconds, gone = lane_cpu(lane, cpu, makefile_text)
            total += seconds
            missing += gone
        factor = CI_CPU_FACTOR.get(part)
        if factor is None:
            rows.append((part, None, False, missing))
            continue
        seconds = CI_SETUP_SECONDS + factor * total
        rows.append((part, seconds, seconds > budget, missing))
    return rows


def green_dir() -> pathlib.Path:
    try:
        common = subprocess.run(["git", "rev-parse", "--git-common-dir"],
                                capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return pathlib.Path("_build/no-git-common-dir")
    return pathlib.Path(common).resolve() / "takibi-land" / "lane-timing-green"


def project(argv: list) -> int:
    directory = pathlib.Path(argv[0]) if argv else green_dir()
    cpu = green_receipts(directory)
    if not cpu:
        print(f"SKIP ci-time-projection: no lane receipts in {directory} "
              "(land.sh keeps the last green allcheck's)")
        return 0
    limit = job_limit_minutes(CI.read_text())
    budget = limit * 60 * BUDGET_FRACTION
    rows = projection(part_lanes(), cpu, MAKEFILE.read_text(), limit)
    over = [r for r in rows if r[2]]
    for part, seconds, late, missing in rows:
        if seconds is None:
            print(f"WARN ci-time-projection: part {part} has no CI_CPU_FACTOR; derive one")
            continue
        note = f" (no receipt: {' '.join(missing)})" if missing else ""
        mark = "OVER" if late else "ok"
        print(f"  {part:<10} {seconds / 60:5.1f} min projected  {mark}{note}")
    tag = "FAIL" if over and PROJECTION_FAILS else ("WARN" if over else "PASS")
    names = ", ".join(r[0] for r in over) or "none"
    print(f"{tag} ci-time-projection: parts projected over the {budget / 60:.1f} min "
          f"CI budget from {directory.name}: {names}")
    return 1 if over and PROJECTION_FAILS else 0


def main(argv: list) -> int:
    if len(argv) >= 2 and argv[1] == "--project":
        return project(argv[2:])
    if len(argv) not in (2, 3):
        print(__doc__.splitlines()[2], file=sys.stderr)
        return 2
    start = float(argv[1])
    lanes = pathlib.Path(argv[2]) if len(argv) == 3 else pathlib.Path("_build/lane-timing")
    limit = job_limit_minutes(CI.read_text())
    elapsed = time.time() - start
    ok, budget = verdict(elapsed, limit)
    tag = "PASS" if ok else "FAIL"
    print(f"{tag} ci-time-budget: {elapsed / 60:.1f} min used of a {budget / 60:.1f} min "
          f"budget ({BUDGET_FRACTION:.0%} of the {limit} min limit)")
    if not ok:
        print("slowest lanes of this part:")
        for lane, seconds in slowest_lanes(lanes):
            print(f"  {lane:<40} {seconds:7.1f}s")
        print("split the part or explain the growth before raising timeout-minutes (#816)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
