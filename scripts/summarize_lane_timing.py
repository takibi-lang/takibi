#!/usr/bin/env python3
"""Turn one allcheck run's lane receipts into a duration summary.

The allcheck latency work took the wall time from 93.6s to 51.5s, and finding
the critical path meant several ad hoc timing runs and reading interleaved
parallel output by hand. That is the part this replaces: `scripts/run_lane.sh`
records when each lane started, finished, and with what status, and this reads
the records back (GitHub issue #471).

Two numbers matter and they are not the same one.

  LONGEST is the lane that took the most time. It is the obvious number and
  it is often not the actionable one: a long lane that runs beside an equally
  long lane costs nothing to shorten.

  TAIL is how long the run spent waiting on ONE lane after every other lane
  had finished. That is exactly what allcheck would save if that lane got
  faster, so it is the number to act on, and it names its own lane.

When `lane_timing.sh origin` stamped the run's start, PRE-LANE is the time
from that stamp to the first lane's start: image builds and anything else a
run does before its first receipt, which was otherwise invisible (GitHub
issue #820: 29 minutes of a CI part read off log timestamps by hand).

VCPU-LEASE WAIT is how long each lane waited in scripts/vcpu_lease.sh for
its guest's vCPUs before it could boot, read from `vcpu-lease.waits` (GitHub
issue #914: the race-window lanes' extra time was spent there and nothing
recorded it). A lane that leased more than once is summed; a wait that never
got its slots is reported as timed out.

A lane with a start stamp and no record did not finish -- it is reported as
incomplete rather than dropped, because a lane that died is the one a reader
is most likely to be looking for.

What this does NOT establish is that the set of lanes is COMPLETE. It counts
what it was given, so a lane that silently stopped recording makes the summary
shorter rather than wrong-looking. The lane count is printed for that reason:
a drop shows up in a diff of two runs, which is the same way a duration
regression does. Asserting the set would mean naming every leaf lane in a
second place, and a list like that goes stale in the direction that reports
success.

LEASE-STARVED (`--lease-starved [timing_dir]`, GitHub issue #1907) answers
whether a red run failed only for want of vCPUs: it exits 0 when at least
one lane failed or did not finish and every such lane has a lease wait that
was never granted (it timed out in the queue, or was killed there), and 1
otherwise. scripts/land.sh uses it to report such a red as an
infrastructure failure, so the land queue blames no branch for it. It never
makes a run green.

Usage: summarize_lane_timing.py [timing_dir]
       summarize_lane_timing.py --lease-starved [timing_dir]
Exits nonzero when there is nothing to summarize, which is a real answer: it
means the run produced no receipts at all.
"""

from __future__ import annotations

import json
import pathlib
import sys

DEFAULT_DIR = pathlib.Path("_build/lane-timing")


def load(directory: pathlib.Path):
    """Return (finished records, names of lanes that started and did not)."""
    records = []
    for path in sorted(directory.glob("*.jsonl")):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                print(f"warning: {path.name}:{number} is not JSON, ignored",
                      file=sys.stderr)
                continue
            records.append(record)
    incomplete = sorted(path.stem for path in directory.glob("*.start"))
    return records, incomplete


def load_origin(directory: pathlib.Path):
    """The run's start stamp, or None when nothing wrote one."""
    path = directory / "run.origin"
    if not path.is_file():
        return None
    try:
        return float(path.read_text().strip())
    except ValueError:
        print(f"warning: {path.name} is not a timestamp, ignored", file=sys.stderr)
        return None


def load_lease_waits(directory: pathlib.Path):
    """vCPU lease waits from vcpu-lease.waits, as dicts; [] when none."""
    path = directory / "vcpu-lease.waits"
    if not path.is_file():
        return []
    waits = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        line = line.strip()
        if not line:
            continue
        try:
            wait = json.loads(line)
            float(wait["wait_start"])
            wait["lane"]
        except (json.JSONDecodeError, KeyError, TypeError, ValueError):
            print(f"warning: {path.name}:{number} is not a lease wait, ignored",
                  file=sys.stderr)
            continue
        waits.append(wait)
    return waits


def summarize_lease_waits(waits) -> None:
    if not waits:
        return
    per_lane: dict[str, list[float]] = {}
    timed_out: list[str] = []
    for wait in waits:
        lane = str(wait["lane"])
        if wait.get("granted") is None:
            timed_out.append(lane)
            continue
        per_lane.setdefault(lane, []).append(
            float(wait["granted"]) - float(wait["wait_start"]))
    ordered = sorted(per_lane.items(), key=lambda kv: sum(kv[1]), reverse=True)
    width = max([len(lane) for lane, _ in ordered] + [len(l) for l in timed_out])
    print("vCPU lease waits, longest first:")
    for lane, spans in ordered:
        print(f"  {lane:<{width}}  {sum(spans):7.1f}s  over {len(spans)} lease(s)")
    for lane in timed_out:
        print(f"  {lane:<{width}}  {'--':>7}   timed out waiting")
    total = sum(sum(spans) for _, spans in ordered)
    print(f"lease wait: {total:7.1f}s  summed over {len(ordered)} lane(s)"
          + (f", {len(timed_out)} timed out" if timed_out else ""))


def summarize(records, incomplete, origin=None, waits=()) -> int:
    ordered = sorted(records, key=lambda r: r["elapsed"], reverse=True)
    width = max(len(r["lane"]) for r in ordered)

    print("lane durations, longest first:")
    for record in ordered:
        verdict = "ok" if record["status"] == 0 else f"FAILED ({record['status']})"
        print(f"  {record['lane']:<{width}}  {record['elapsed']:7.1f}s  {verdict}")
    for lane in incomplete:
        print(f"  {lane:<{width}}  {'--':>7}   did not finish")

    first_start = min(r["start"] for r in records)
    last_finish = max(r["finish"] for r in records)
    span = last_finish - first_start
    longest = ordered[0]

    # The tail is measured against the finish of every OTHER lane, so a lane
    # that merely started late does not look like the critical path.
    last = max(records, key=lambda r: r["finish"])
    others = [r["finish"] for r in records if r is not last]
    tail = last["finish"] - max(others) if others else last["elapsed"]

    print(f"lanes:   {len(records):7d}   summarized"
          + (f", {len(incomplete)} unfinished" if incomplete else ""))
    print(f"span:    {span:7.1f}s  from the first lane's start to the last "
          "lane's finish")
    if origin is not None:
        first = min(records, key=lambda r: r["start"])
        print(f"pre-lane:{first_start - origin:7.1f}s  from the run's start to "
              f"the first lane's start ({first['lane']})")
    print(f"longest: {longest['elapsed']:7.1f}s  {longest['lane']}")
    print(f"tail:    {tail:7.1f}s  {last['lane']} ran alone after every other "
          "lane had finished")
    if incomplete:
        print(f"incomplete: {len(incomplete)} lane(s) started and left no "
              "record: " + ", ".join(incomplete))
    summarize_lease_waits(list(waits))
    summarize_cpu(records)
    return 0


def summarize_cpu(records) -> None:
    """GitHub issue #1198: the CPU each lane used, the figure the lane
    budget (scripts/check_lane_budget.py) sums; lanes without one listed."""
    measured = sorted((r for r in records if "cpu" in r),
                      key=lambda r: r["cpu"], reverse=True)
    missing = sorted(r["lane"] for r in records if "cpu" not in r)
    if not measured and not missing:
        return
    width = max(len(r["lane"]) for r in records)
    print("lane CPU (user+sys), most first:")
    for record in measured:
        print(f"  {record['lane']:<{width}}  {float(record['cpu']):7.1f}s")
    for lane in missing:
        print(f"  {lane:<{width}}  {'--':>7}   no CPU recorded")
    total = sum(float(r["cpu"]) for r in measured)
    print(f"cpu:     {total:7.1f}s  summed over {len(measured)} lane(s)"
          + (f", {len(missing)} without" if missing else ""))


def lease_starved(records, incomplete, waits) -> list[str]:
    """The failed or unfinished lanes when every one of them has a vCPU lease
    wait that was never granted; [] when any has none, or none failed."""
    red = sorted({str(r["lane"]) for r in records if r.get("status") != 0}
                 | set(incomplete))
    ungranted = {str(w["lane"]) for w in waits if w.get("granted") is None}
    if not red or any(lane not in ungranted for lane in red):
        return []
    return red


def main() -> int:
    args = sys.argv[1:]
    starved_mode = args[:1] == ["--lease-starved"]
    if starved_mode:
        args = args[1:]
    directory = pathlib.Path(args[0]) if args else DEFAULT_DIR
    if starved_mode:
        if not directory.is_dir():
            return 1
        records, incomplete = load(directory)
        red = lease_starved(records, incomplete, load_lease_waits(directory))
        if not red:
            return 1
        print("lease-starved: every failed lane was still queued for vCPUs: "
              + ", ".join(red))
        return 0
    if not directory.is_dir():
        print(f"ERROR lane-timing: {directory} does not exist, so no lane "
              "recorded a duration", file=sys.stderr)
        return 1
    records, incomplete = load(directory)
    if not records:
        # A summary of nothing would read as "every lane was instant".
        print(f"ERROR lane-timing: {directory} holds no lane records"
              + (f" ({len(incomplete)} lane(s) started and did not finish: "
                 + ", ".join(incomplete) + ")" if incomplete else ""),
              file=sys.stderr)
        return 1
    return summarize(records, incomplete, load_origin(directory),
                     load_lease_waits(directory))


if __name__ == "__main__":
    sys.exit(main())
