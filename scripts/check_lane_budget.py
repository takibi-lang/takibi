#!/usr/bin/env python3
"""allcheck's QEMU lanes stay inside a fixed budget (GitHub issue #908).

Land time grows with every QEMU lane. The #886 land ran 34 lanes on 24 host
threads, span 1128 s and about 9000 lane-seconds, so allcheck is throughput
bound and each new lane adds roughly its own cost. Error-case reproductions
keep arriving, and the habit was one new lane each; no single one looked
wrong. When the budget is met, fold the new case into an existing lane.
docs/LANE_INVENTORY.md identifies the error-case demonstrations. Raising
either number is the maintainer's decision.

Two bounds:

  QEMU_LANE_LIMIT  leaf QEMU lanes allcheck runs: KERNELCHECK_QEMU_LANES in
                   the Makefile, with an aggregate member (kernelcheck-qemu,
                   kernelcheck-qemu-debug) expanded into the lanes it runs.
                   Leaves are what each costs a guest and a receipt. 25 on
                   2026-10-23, the count when the budget was set.

  LANE_CPU_SECONDS_LIMIT  the CPU seconds of the last green allcheck: the
                   sum of every receipt's `cpu` in the lane timing artifact
                   (_build/lane-timing, written by scripts/lane_timing.sh),
                   the user+sys time of the processes each lane waited for
                   (scripts/lane_cpu.sh: run_lane.sh and
                   run_concurrent_checks.sh take it around their command,
                   scripts/lane_cpu_shell.sh around each recipe line of the
                   begin/end lanes). Measured since #1198 (maintainer
                   decision 2026-11-06).
                   History. The budget first summed elapsed seconds (9000 s,
                   #908), then elapsed less vCPU lease waits (#927, 4300 s
                   from a quiet 3301), since waiting is queueing, not work.
                   That was still wall time, and wall time stretches with
                   host contention: kernelcheck-qemu-main ran 269 s alone and
                   340 s inside allcheck, the test lane 13.7 s in one green
                   run and 100 s in another, and green runs with no lane
                   doing more work drifted from 3974 to 4655 busy seconds;
                   the limit was re-derived to 5900 (#1193), and a green
                   allcheck on a5e87d25, inflated uniformly by concurrent
                   worker QEMU lanes, still summed 6221 and blocked every
                   land -- the fifth such block (#1075, #1085, #1123, #1193).
                   A second of CPU is the same second whoever else runs, so
                   a busy host no longer moves the sum, and lease waits need
                   no subtraction: a waiting lane uses no CPU.
                   Derivation: see LANE_CPU_SECONDS_LIMIT below.
                   Only a GREEN allcheck's receipts are read (#1123): land.sh
                   copies _build/lane-timing, after allcheck passed, to
                   <git common dir>/takibi-land/lane-timing-green
                   (`--keep-green`), and this check reads that copy. A red
                   run's receipts stay in _build/lane-timing for diagnosis but
                   are never measured: a lane that hung to its timeout
                   inflated the sum past the budget and refused the next
                   land's precheck.
                   D39 (#1598): judging the kept copy in the next land's
                   precheck deadlocked -- the green b0349ecad land, beside
                   four workers, kept 15013 and refused every later land,
                   and no green run could replace it. Now land.sh judges the
                   run being landed (`--judge RUN [KEPT]`) after its allcheck
                   is green and before it records anything, so an over-budget
                   run refuses only its own land and is never kept. Without
                   arguments (the langcheck member, outside a land) the kept
                   copy is reported, not judged; there the static bounds
                   (QEMU lanes, the CPU-shell list) still fail, and CPU
                   growth a branch adds is projected by lane_delta.py.
                   A receipt with no `cpu` is refused, both when
                   kept and when measured: it was written before #1198 or
                   by a lane whose CPU was not taken, and leaving it out
                   would sum low. A lane timed by `lane_timing.sh begin` in
                   the Makefile must be in LANE_CPU_SHELL_LANES, since only
                   that list gives its recipe lines the CPU-taking shell.

Exit code only (0 = pass, 1 = fail).
"""

from __future__ import annotations

import json
import pathlib
import re
import shutil
import subprocess
import sys

from pass_line import report_pass

MAKEFILE = pathlib.Path("Makefile")
TIMING_DIR = pathlib.Path("_build/lane-timing")
GREEN_NAME = "lane-timing-green"


def green_dir() -> pathlib.Path | None:
    """Where land.sh keeps the last green allcheck's receipts; None outside git."""
    try:
        common = subprocess.run(["git", "rev-parse", "--git-common-dir"],
                                capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None
    return pathlib.Path(common).resolve() / "takibi-land" / GREEN_NAME


def unfinished(directory: pathlib.Path) -> list[str]:
    """Lanes whose begin stamp has no receipt (GitHub issue #1193). A lane
    that began and never wrote its receipt is missing from the sum, so the
    sum reads low: the quiet 5f79f0c0 run left langcheck.start and summed
    4498 where its lanes cost about 4580."""
    return sorted(path.name[:-len(".start")] for path in directory.glob("*.start"))


def prev_dir(dest: pathlib.Path) -> pathlib.Path:
    """Where keep_green moves the copy it replaces (GitHub issue #1598)."""
    return dest.with_name(dest.name + ".prev")


def keep_green(source: pathlib.Path, dest: pathlib.Path) -> None:
    """Replace dest with a copy of a green run's receipts, so a reader sees
    the old copy or the new one, never half of each. The copy replaced moves
    to dest.prev (#1598): when a green run grows, the lane that grew is found
    by comparing the two (lane_delta.py), which a deleted copy could not."""
    if not source.is_dir():
        raise ValueError(f"{source} is not a lane timing artifact")
    missing = unfinished(source)
    if missing:
        raise ValueError(
            f"{source} has no receipt for {', '.join(missing)}: a lane began "
            "and wrote none, so the run cannot be measured")
    lane_cpu_seconds(source)
    dest.parent.mkdir(parents=True, exist_ok=True)
    staging = dest.with_name(dest.name + ".new")
    old = dest.with_name(dest.name + ".old")
    prev = prev_dir(dest)
    for stale in (staging, old):
        shutil.rmtree(stale, ignore_errors=True)
    shutil.copytree(source, staging)
    if dest.exists():
        if prev.exists():
            prev.rename(old)
        dest.rename(prev)
    staging.rename(dest)
    shutil.rmtree(old, ignore_errors=True)
QEMU_LANE_LIMIT = 25
# Derivation (maintainer decision 2026-11-06, #1198; re-derived 2026-11-07 as
# that decision prescribed): two quiet allchecks on main 23515f90 (no other
# QEMU work on the host) used 11465.5 and 11258.8 CPU s over 34 lanes (1.8 %
# apart); the larger plus the usual 30 % headroom is 14900. The same allcheck
# beside twelve nice-19 busy loops used 12983.4 (+13 %: contention inflates
# CPU time too, if far less than wall time), inside the limit. The previous
# provisional 13800 came from one loaded cicheck before the TcpAccept,
# two-child Wait4Block and StackOwnership variants grew modelcheck (3977 ->
# about 5200 CPU s).
# Provisional maintainer adjustment: the green 56afa42c8 aggregate used
# 14913.3 CPU s over 35 receipts with unchanged normal kernel objects.
# #1587 (maintainer decisions D23 and D30, 2026-12-09): after the receipt
# reset the first green allcheck beside four workers used 17293 CPU s and
# the limit was raised to 17500 for one day. A quiet allcheck (e893d5121)
# measured about 14900; #1587 then shortened the Apalache runs of models
# TLC already explores completely (about -330 s), and the green land of
# 4c96aea66, beside workers, used 14681. The limit is back at 15000.
# D34 (2026-12-10): the green land of b0349ecad, beside four workers, spent
# 15013 CPU s, which locked every later land out (#1598); one land ran at
# 15100. The quiet LLVM 20 land (d9e897ff2) spent 14093: modelcheck alone
# fell from 5238 to 4222, so the excess was JVM contention, not growth.
# D38 (2026-12-10): the land of f8646c028 ran beside three workers and
# spent 15276 CPU s (modelcheck +810 with no model change, #1598), which
# again locks every land out. One quiet-host land (c57cf5142, D38) ran at
# 15300 and summed 15501.8 CPU s over 37 lanes, before #1598 pinned the
# model-check JVM threads (modelcheck 4683 -> 3017 CPU s). With the pin and
# D39's rule (the run being landed is judged, not the previous record) the
# limit is back at 15000.
# 2026-12-10: one-time 2% coordinator raise to 15300 after 18901fa45 judged
# 15004 (modelcheck +784 s, mostly LogRingHead's length-12 Apalache runs);
# #1648 bounded those at the violations' depth and the limit is back at 15000.
LANE_CPU_SECONDS_LIMIT = 15000.0


def rules(text: str) -> dict[str, list[str]]:
    """Target -> prerequisites, continuation lines joined; `$VAR` too."""
    joined = re.sub(r"\\\n", " ", text)
    table: dict[str, list[str]] = {}
    for line in joined.splitlines():
        if line.startswith(("\t", "#", ".")):
            continue
        var = re.match(r"^([A-Z_0-9]+)\s*:=(.*)$", line)
        if var:
            table["$" + var.group(1)] = var.group(2).split()
            continue
        rule = re.match(r"^([a-z0-9_-]+)\s*:(?!=)(.*)$", line)
        if rule:
            table.setdefault(rule.group(1), []).extend(rule.group(2).split())
    return table


def qemu_leaf_lanes(text: str) -> list[str]:
    table = rules(text)
    members = table.get("$KERNELCHECK_QEMU_LANES")
    if not members:
        raise ValueError("KERNELCHECK_QEMU_LANES not found in the Makefile")
    leaves: list[str] = []

    def expand(name: str) -> None:
        deps = table.get(name)
        if deps is None:
            raise ValueError(f"lane {name} has no rule in the Makefile")
        sub = [d for d in deps if d.startswith("kernelcheck-")]
        if sub and len(sub) == len(deps):
            for d in sub:
                expand(d)
        else:
            leaves.append(name)

    for name in members:
        expand(name)
    return leaves


def lane_cpu_seconds(directory: pathlib.Path) -> tuple[float, int] | None:
    """CPU seconds summed over every receipt (#1198); None with no
    artifact. Raises ValueError for an unfinished lane or a receipt with no
    CPU, either of which would leave seconds out of the sum."""
    files = sorted(directory.glob("*.jsonl")) if directory.is_dir() else []
    if not files:
        return None
    missing = unfinished(directory)
    if missing:
        raise ValueError(
            f"{directory} has no receipt for {', '.join(missing)}: a lane began "
            "and wrote none, and its seconds would be left out of the sum")
    total, count = 0.0, 0
    for path in files:
        for line in path.read_text().splitlines():
            if not line.strip():
                continue
            record = json.loads(line)
            if "cpu" not in record:
                raise ValueError(
                    f"{path.name}: lane {record.get('lane')} has no cpu figure "
                    "(written before #1198, or its CPU was not taken), so the "
                    "run cannot be measured")
            total += float(record["cpu"])
            count += 1
    return total, count


def lane_costs(directory: pathlib.Path) -> dict[str, float]:
    """Lane -> CPU seconds; refuses what lane_cpu_seconds refuses."""
    if lane_cpu_seconds(directory) is None:
        return {}
    costs: dict[str, float] = {}
    for path in sorted(directory.glob("*.jsonl")):
        for line in path.read_text().splitlines():
            if line.strip():
                record = json.loads(line)
                costs[record["lane"]] = costs.get(record["lane"], 0.0) + float(record["cpu"])
    return costs


def run_cpu_seconds(run: pathlib.Path,
                    kept: pathlib.Path | None = None) -> tuple[float, int] | None:
    """The run being landed, judged on its own receipts (D39, #1598). A run
    that reused cached lane verdicts (#1555) has no receipts for them; with
    `kept`, each lane missing from the run takes its kept green figure, so
    reuse never lowers the sum. That over-counts a lane the branch removed,
    which errs toward refusing."""
    costs = lane_costs(run)
    if not costs:
        return None
    filled = dict(lane_costs(kept)) if kept is not None and kept.is_dir() else {}
    filled.update(costs)
    return sum(filled.values()), len(filled)


LAND_SCRIPT = pathlib.Path(__file__).resolve().parent / "land.sh"


def land_order_problems(text: str) -> list[str]:
    """D39 (#1598): land.sh judges its own run and stops on refusal before
    it commits cached verdicts or keeps the receipts, so a refused run is
    never the green copy."""
    judge = text.find('scripts/check_lane_budget.py "${judge[@]}"')
    if judge < 0:
        return ["land.sh does not judge its own run (check_lane_budget.py --judge)"]
    after = text[judge:].splitlines()[1:4]
    problems = []
    if not (after and 'PIPESTATUS[0]}" -ne 0' in after[0] and any("exit 1" in l for l in after)):
        problems.append("land.sh does not stop when its own run is refused")
    for later in ("scripts/lane_cache.py commit", "--keep-green"):
        at = text.find(later)
        if at < 0 or at < judge:
            problems.append(f"land.sh reaches `{later}` before judging its run")
    return problems


VCPU_LEASE_SCRIPT = pathlib.Path(__file__).resolve().parent / "vcpu_lease.sh"


def grant_order_gaps(leaves: list[str], lease_text: str) -> list[str]:
    """GitHub issue #1678: QEMU leaf lanes missing from vcpu_lease.sh's
    TAKIBI_VCPU_LANE_ORDER rank last for vCPUs; an unlisted long lane starts
    late and runs alone at the end of an allcheck."""
    found = re.search(r'TAKIBI_VCPU_LANE_ORDER="\$\{TAKIBI_VCPU_LANE_ORDER:-([^}]*)\}"',
                      lease_text)
    listed = set(found.group(1).split()) if found else set()
    return [lane for lane in leaves if lane not in listed]


def cpu_shell_gaps(text: str) -> list[str]:
    """Lanes the Makefile times with `lane_timing.sh begin` that are not in
    LANE_CPU_SHELL_LANES, whose receipts would carry no CPU."""
    begun = set(re.findall(r"lane_timing\.sh begin ([A-Za-z0-9_.-]+)", text))
    listed = rules(text).get("$LANE_CPU_SHELL_LANES", [])
    return sorted(begun - set(listed))


def verdict(leaves: int, seconds: tuple[float, int] | None,
            lane_limit: int = QEMU_LANE_LIMIT,
            seconds_limit: float = LANE_CPU_SECONDS_LIMIT) -> list[str]:
    failures = []
    if leaves > lane_limit:
        failures.append(
            f"allcheck runs {leaves} QEMU lanes, over the budget of {lane_limit}. "
            "Put a new error case into an existing lane (docs/LANE_INVENTORY.md); "
            "a new lane needs the maintainer (AGENTS.md)")
    if seconds is not None and seconds[0] > seconds_limit:
        failures.append(
            f"the last green allcheck spent {seconds[0]:.0f} CPU seconds over "
            f"{seconds[1]} receipts, over the budget of {seconds_limit:.0f}. "
            "Find the lane that grew (scripts/summarize_lane_timing.py) "
            "rather than raising the number")
    return failures


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if args[:1] == ["--keep-green"]:
        source = pathlib.Path(args[1]) if len(args) > 1 else TIMING_DIR
        dest = pathlib.Path(args[2]) if len(args) > 2 else green_dir()
        if dest is None:
            print("FAIL lane-budget: no git directory to keep the green receipts in")
            return 1
        try:
            keep_green(source, dest)
        except (OSError, ValueError) as error:
            print(f"FAIL lane-budget: {error}")
            return 1
        print(f"lane-budget: kept the green allcheck's receipts in {dest}")
        return 0
    text = MAKEFILE.read_text(encoding="ascii")
    leaves = qemu_leaf_lanes(text)
    # D39 (#1598): only the run being landed is judged. Without a run (the
    # langcheck member, outside a land) the kept copy is reported, not
    # judged: a noisy previous land must not refuse every later one.
    judged = bool(args)
    try:
        if args[:1] == ["--judge"]:
            if len(args) not in (2, 3):
                print("usage: check_lane_budget.py --judge RUN [KEPT]")
                return 2
            seconds = run_cpu_seconds(pathlib.Path(args[1]),
                                      pathlib.Path(args[2]) if len(args) == 3 else None)
        elif args:
            seconds = lane_cpu_seconds(pathlib.Path(args[0]))
        else:
            kept = green_dir()
            seconds = None if kept is None else lane_cpu_seconds(kept)
    except ValueError as error:
        if judged:
            print(f"FAIL lane-budget: {error}")
            return 1
        print(f"lane-budget: the kept green copy cannot be read, not judged: {error}")
        seconds = None
    failures = verdict(len(leaves), seconds if judged else None)
    failures += land_order_problems(LAND_SCRIPT.read_text())
    for lane in grant_order_gaps(leaves, VCPU_LEASE_SCRIPT.read_text()):
        failures.append(
            f"QEMU lane {lane} is missing from TAKIBI_VCPU_LANE_ORDER in "
            "scripts/vcpu_lease.sh, so it ranks last for vCPUs (#1678)")
    for lane in cpu_shell_gaps(text):
        failures.append(
            f"lane {lane} is timed by lane_timing.sh begin but missing from "
            "LANE_CPU_SHELL_LANES, so its receipt would carry no CPU (#1198)")
    for failure in failures:
        print(f"FAIL lane-budget: {failure}")
    if failures:
        return 1
    if seconds is None:
        timing = "no lane timing artifact to read"
    elif judged:
        timing = (f"this run {seconds[0]:.0f} of at most "
                  f"{LANE_CPU_SECONDS_LIMIT:.0f} CPU seconds")
    else:
        timing = (f"last green allcheck {seconds[0]:.0f} CPU seconds (limit "
                  f"{LANE_CPU_SECONDS_LIMIT:.0f}; judged on each land's own run, D39)")
    report_pass("lane-budget",
                f"{len(leaves)} of at most {QEMU_LANE_LIMIT} QEMU lanes; {timing}",
                lanes=len(leaves))
    return 0


if __name__ == "__main__":
    sys.exit(main())
