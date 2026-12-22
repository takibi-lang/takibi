#!/usr/bin/env python3
"""Fail a CI part that used more than its time budget (GitHub issue #816).

usage: ci_time_budget.py JOB_START_EPOCH CHECKS_START_EPOCH PART [LANE_TIMING_DIR]

The hardware-free job's `timeout-minutes` in .github/workflows/ci.yml is a
hard limit: a part that reaches it is cancelled with no verdict and, before
#816, no timing either (the failure-evidence upload runs on failure, not on
cancellation). cicheck reached it on 2026-10-17 after growing for weeks with
every run still green, so nothing said it was growing. This step runs after
the checks and fails the part once it has used more than BUDGET_FRACTION of
the limit, while the part still finishes and its lane timing is printed --
a red run that names the slowest lanes instead of a cancelled one.

GitHub issue #2233: the time before CHECKS_START_EPOCH is toolchain setup, and
a slow package mirror once made it 20 to 65 minutes with every check normal,
so the budget named growth that was not there. Setup therefore counts only up
to the part's fitted CI_SETUP_SECONDS; everything after CHECKS_START_EPOCH
counts in full. A part that is over the same budget only with its whole setup
is not red, but gets a warning annotation: it came near the limit, and the
limit does not ask why. (A part that does reach the limit is cancelled.)

The fix for a red budget is never only a higher limit: split the part, or
explain the growth (the issue's "no unexplained growth" rule).

usage: ci_time_budget.py --project [RECEIPT_DIR]

GitHub issue #1681: the budget above is seen only on CI, after the run; land
stayed green for a day while the race part grew past it (#1679), and the
qemu part ran 79 min of a 67.5 min budget in run 48985378068 (#1695).
--project estimates each part's CI wall time from the last green local
allcheck's lane receipts (land.sh keeps them; see check_lane_budget.py):

    projected = CI_SETUP_SECONDS[part] + CI_CPU_FACTOR[part] * (sum of lane cpu)

An aggregate lane with no receipt is replaced by its Makefile prerequisites.
CPU seconds, not elapsed, because elapsed stretches with local contention;
the per-part factor absorbs what CPU misses (race lanes wait on windows,
TLC is parallel so models is below 1). A part over budget fails langcheck
(PROJECTION_FAILS, #1695 stage 2, once qemu was split back under budget).

usage: ci_time_budget.py --refit [RUN_DIR...]   (`make ci-refit`)

#1695 stage 2, maintainer D51: the constants are fitted by a command, not by
hand. Each green CI run uploads lane-timing-<part> (per-lane receipts);
--refit fetches the last REFIT_RUNS green main runs with every part (gh, into
_build/ci-refit/) or reads the named run directories, measures each part's
setup (job start to first lane start) and wall, and prints the constants with
the projection each gives. Setup was a single 510 s before; measured, it is
220 s (lang) to 800 s (race), as the parts build different images.
"""

import calendar
import json
import pathlib
import re
import statistics
import subprocess
import sys
import time

CI = pathlib.Path(".github/workflows/ci.yml")
BUDGET_FRACTION = 0.75
JOB = "hardware-free"
MAKEFILE = pathlib.Path("Makefile")
PROJECTION_FAILS = True
# Fitted by `make ci-refit` (--refit below; #1695 stage 2) from green main
# runs 49020461736, 49024676954, 49028382023 (2026-12-12) against the green
# receipts of the same day: setup is the slowest job start to first lane
# start, rounded up; a factor is the largest (wall - setup) / local lane cpu
# of the runs, plus REFIT_MARGIN.
CI_SETUP_SECONDS = {"lang": 290, "models": 380, "debug": 670, "qemu": 660,
                    "racelong": 660, "race": 700}
CI_CPU_FACTOR = {"lang": 1.93, "models": 0.36, "debug": 0.85, "qemu": 0.94,
                 "racelong": 1.23, "race": 1.39}
REFIT_MARGIN = 0.05
REFIT_RUNS = 3
REFIT_DIR = pathlib.Path("_build/ci-refit")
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


def verdict(setup: float, checks: float, normal_setup: float,
            limit_minutes: int) -> tuple:
    """(tag, judged seconds, budget seconds). FAIL: the checks plus setup up to
    its normal length are over the budget. WARN: only the whole time is.
    A QEMU part's CI_SETUP_SECONDS also holds its kernel images, which count
    as checks here, so its setup is counted somewhat past the normal length."""
    budget = limit_minutes * 60 * BUDGET_FRACTION
    judged = min(setup, normal_setup) + checks
    if judged > budget:
        return "FAIL", judged, budget
    return ("WARN" if setup + checks > budget else "PASS"), judged, budget


def report(setup: float, checks: float, part: str, limit: int, lanes: list) -> tuple:
    """(exit status, printed lines) of one finished part."""
    normal = CI_SETUP_SECONDS[part]
    tag, judged, budget = verdict(setup, checks, normal, limit)
    lines = [f"{tag} ci-time-budget: part {part} is judged at {judged / 60:.1f} min of a "
             f"{budget / 60:.1f} min budget ({BUDGET_FRACTION:.0%} of the {limit} min limit)",
             f"  setup {setup / 60:.1f} min (counted up to {normal / 60:.1f}"
             f"{'; SLOW' if setup > normal else ''}), checks {checks / 60:.1f} min, "
             f"whole job {(setup + checks) / 60:.1f} min"]
    if tag == "WARN":
        lines.append(f"::warning title=CI part {part} came near its {limit} min limit::"
                     f"{(setup + checks) / 60:.1f} min in all, {setup / 60:.1f} of them "
                     f"toolchain setup; its checks are within budget (#2233)")
    if tag == "FAIL":
        lines.append("slowest lanes of this part:")
        lines += [f"  {lane:<40} {seconds:7.1f}s" for lane, seconds in lanes]
        lines.append("split the part or explain the growth before raising timeout-minutes (#816)")
    return (1 if tag == "FAIL" else 0), lines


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
        if factor is None or part not in CI_SETUP_SECONDS:
            rows.append((part, None, False, missing))
            continue
        seconds = CI_SETUP_SECONDS[part] + factor * total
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


def run_part_times(run_dir: pathlib.Path) -> dict:
    """{part: (job wall seconds, setup seconds)} for one downloaded CI run.
    jobs.tsv holds `part<TAB>start epoch<TAB>end epoch`; setup runs from the
    job's start to its first lane receipt's start."""
    times = {}
    for line in (run_dir / "jobs.tsv").read_text().splitlines():
        part, start, end = line.split("\t")
        starts = [record["start"] for path in
                  (run_dir / f"lane-timing-{part}" / "lane-timing").glob("*.jsonl")
                  for record in map(json.loads, path.read_text().splitlines())
                  if "start" in record]
        if starts:
            times[part] = (float(end) - float(start), min(starts) - float(start))
    return times


def refit(runs: dict, parts: dict, cpu: dict, makefile_text: str) -> tuple:
    """({part: setup seconds}, {part: factor}, [problems]) from
    {run: {part: (wall, setup)}}: setup is the (upper) median, rounded up to
    10 s, so one run on a slow mirror does not become the normal length (#2233);
    the factor the largest (wall - setup) / local lane cpu plus REFIT_MARGIN."""
    setups, factors, problems = {}, {}, []
    for part, lanes in sorted(parts.items()):
        seen = [times[part] for times in runs.values() if part in times]
        if len(seen) != len(runs):
            problems.append(f"part {part} is in {len(seen)} of {len(runs)} runs")
            continue
        total = sum(lane_cpu(lane, cpu, makefile_text)[0] for lane in lanes)
        if total <= 0:
            problems.append(f"part {part} has no local lane cpu")
            continue
        setups[part] = -(-statistics.median_high(setup for _, setup in seen) // 10) * 10
        factors[part] = round(max((wall - setup) / total for wall, setup in seen)
                              + REFIT_MARGIN, 2)
    return {p: int(s) for p, s in setups.items()}, factors, problems


def fetch_runs(count: int, root: pathlib.Path) -> list:
    """Download the lane timing of the last `count` green main CI runs that
    uploaded every part, with each job's times, into root/<run>/."""
    listing = json.loads(subprocess.run(
        ["gh", "run", "list", "--workflow", CI.name, "--branch", "main",
         "--status", "success", "--limit", "20", "--json", "databaseId"],
        capture_output=True, text=True, check=True).stdout)
    parts = set(part_lanes())
    runs = []
    for run in (str(item["databaseId"]) for item in listing):
        target = root / run
        if not (target / "jobs.tsv").exists():
            jobs = json.loads(subprocess.run(
                ["gh", "run", "view", run, "--json", "jobs"],
                capture_output=True, text=True, check=True).stdout)["jobs"]
            rows = []
            for job in jobs:
                match = re.fullmatch(rf"{JOB} \((\w+)\)", job["name"])
                if match and job.get("startedAt") and job.get("completedAt"):
                    stamp = lambda s: calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ"))
                    rows.append(f"{match.group(1)}\t{stamp(job['startedAt'])}\t{stamp(job['completedAt'])}")
            if {row.split("\t")[0] for row in rows} != parts:
                continue  # an older matrix, or a part that did not run
            subprocess.run(["gh", "run", "download", run, "-p", "lane-timing-*",
                            "-D", str(target)], check=True, capture_output=True)
            (target / "jobs.tsv").write_text("\n".join(rows) + "\n")
        runs.append(target)
        if len(runs) == count:
            break
    return runs


def refit_main(argv: list) -> int:
    """--refit [RUN_DIR...]: print constants fitted to downloaded CI runs
    (fetched with gh when none are named) and how they project each run."""
    dirs = [pathlib.Path(a) for a in argv] or fetch_runs(REFIT_RUNS, REFIT_DIR)
    cpu = green_receipts(green_dir())
    if not dirs or not cpu:
        print(f"FAIL ci-refit: {len(dirs)} CI run(s) and {len(cpu)} local lane receipt(s)")
        return 1
    runs = {d.name: run_part_times(d) for d in dirs}
    parts, text = part_lanes(), MAKEFILE.read_text()
    setups, factors, problems = refit(runs, parts, cpu, text)
    for problem in problems:
        print(f"ERROR ci-refit: {problem}")
    for part in sorted(factors):
        total = sum(lane_cpu(lane, cpu, text)[0] for lane in parts[part])
        projected = setups[part] + factors[part] * total
        walls = " ".join(f"{runs[r][part][0] / 60:.1f}" for r in sorted(runs))
        print(f"  {part:<10} setup {setups[part]:4d} s  factor {factors[part]:.2f} "
              f"(now {CI_CPU_FACTOR.get(part)})  projects {projected / 60:5.1f} min; "
              f"CI walls {walls} min")
    print(f"CI_SETUP_SECONDS = {setups}")
    print(f"CI_CPU_FACTOR = {factors}")
    print(f"{'FAIL' if problems else 'PASS'} ci-refit: fitted from runs "
          f"{', '.join(sorted(runs))}; paste the constants with the run ids")
    return 1 if problems else 0


def main(argv: list, now: float = None) -> int:
    if len(argv) >= 2 and argv[1] == "--project":
        return project(argv[2:])
    if len(argv) >= 2 and argv[1] == "--refit":
        return refit_main(argv[2:])
    if len(argv) not in (4, 5) or argv[3] not in CI_SETUP_SECONDS:
        print(__doc__.splitlines()[2], file=sys.stderr)
        return 2
    start, checks_start = float(argv[1]), float(argv[2])
    now = time.time() if now is None else now
    if not start <= checks_start <= now:
        print(f"FAIL ci-time-budget: job start {argv[1]}, checks start {argv[2]} and now "
              "are out of order", file=sys.stderr)
        return 2
    lanes = pathlib.Path(argv[4]) if len(argv) == 5 else pathlib.Path("_build/lane-timing")
    status, lines = report(checks_start - start, now - checks_start, argv[3],
                           job_limit_minutes(CI.read_text()), slowest_lanes(lanes))
    print("\n".join(lines))
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
