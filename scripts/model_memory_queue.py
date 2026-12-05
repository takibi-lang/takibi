#!/usr/bin/env python3
"""Opt-in Linux memory admission for the existing model-check job queue."""

import argparse
from pathlib import Path
import shlex
import subprocess
import sys
import time

KIB_PER_MIB = 1024


def memory_sample(path=Path("/proc/meminfo")):
    sample = {}
    for line in path.read_text(encoding="ascii").splitlines():
        name, _, value = line.partition(":")
        if name in ("MemTotal", "MemAvailable"):
            amount, unit = value.split()
            if unit != "kB" or name in sample:
                raise ValueError(f"invalid {name} in {path}")
            sample[name] = int(amount)
    total = sample.get("MemTotal", 0)
    available = sample.get("MemAvailable", -1)
    if total <= 0 or not 0 <= available <= total:
        raise ValueError(f"need valid MemTotal and MemAvailable in {path}")
    return total, available


def admit(queue, jobs, target, reserve, idle_seconds, sample, launch, clock, pause):
    started_at = clock()
    idle_since = started_at
    active = []
    queued = iter(queue)
    next_job = next(queued, None)
    error = None
    peak_used = None
    peak_jobs = 0
    while next_job is not None or active:
        running = []
        for child in active:
            status = child.poll()
            if status is None:
                running.append(child)
            elif status != 0:
                error = error or f"job receipt command exited {status}"
        if len(running) != len(active):
            idle_since = clock()
        active = running
        if error is None and (next_job is not None or active):
            try:
                total, available = sample()
            except (OSError, ValueError) as problem:
                error = f"Linux memory signal unavailable: {problem}"
            else:
                used = 100 * (total - available) / total
                peak_used = used if peak_used is None else max(peak_used, used)
                # Samples may lag a JVM launch or miss later heap growth.
                # Charge every live slot until exit instead of guessing its
                # warm-up time or how much of the sampled memory it owns.
                committed = available - (len(active) + 1) * reserve
                if (next_job is not None and len(active) < jobs and
                        100 * committed >= (100 - target) * total):
                    try:
                        active.append(launch(next_job))
                    except OSError as problem:
                        error = f"cannot start model receipt command: {problem}"
                    else:
                        peak_jobs = max(peak_jobs, len(active))
                        next_job = next(queued, None)
                        continue
                elif (next_job is not None and not active and
                      clock() - idle_since >= idle_seconds):
                    error = (f"no model job fits the memory target for {idle_seconds}s "
                             "with no jobs live; free host memory or review the trial settings")
        if error is not None and not active:
            break
        if next_job is not None or active:
            pause(1)
    peak_text = "unavailable" if peak_used is None else f"{peak_used:.1f}%"
    print(f"modelcheck memory: peak sampled use={peak_text} peak jobs={peak_jobs}"
          f" elapsed={clock() - started_at:.1f}s", flush=True)
    if error:
        print(f"FAIL modelcheck memory: {error}", file=sys.stderr)
    return int(error is not None)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("queue", type=Path)
    parser.add_argument("jobs", type=int)
    parser.add_argument("receipt_command")
    parser.add_argument("--target", type=int, default=70)
    parser.add_argument("--reserve-mib", type=int, default=6144)
    parser.add_argument("--idle-seconds", type=int, default=60)
    args = parser.parse_args(argv)
    if not 0 < args.target < 100 or min(args.jobs, args.reserve_mib, args.idle_seconds) <= 0:
        parser.error("target must be 1..99 and jobs, reserve and idle seconds must be positive")

    try:
        queue = [shlex.split(line) for line in args.queue.read_text().splitlines() if line.strip()]
        for log, *_ in queue:
            Path(f"{log}.exit").unlink(missing_ok=True)
    except (OSError, ValueError) as error:
        parser.exit(1, f"FAIL modelcheck memory: cannot prepare queued job receipts: {error}\n")

    return admit(queue, args.jobs, args.target, args.reserve_mib * KIB_PER_MIB,
                 args.idle_seconds, memory_sample,
                 lambda job: subprocess.Popen(["sh", "-c", args.receipt_command, *job]),
                 time.monotonic, time.sleep)


if __name__ == "__main__":
    sys.exit(main())
