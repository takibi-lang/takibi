#!/usr/bin/env python3
"""Sample every thread of a running QEMU's host-side scheduler accounting.

GitHub issue #1946: one boot in about 7000 shows a secondary core (core2)
take no timer tick for seconds, and the guest-side snapshot cannot say
whether QEMU did not run that vCPU's host thread or the guest's GIC did not
deliver the interrupt. This sampler answers the host half: every interval it
reads /proc/<pid>/task/<tid>/{comm,stat,schedstat} and writes one line with,
per thread, its state letter and the run and run-queue-wait nanoseconds it
gained since the previous sample. With QEMU's `-name debug-threads=on` the
vCPU threads are named `CPU <n>/TCG`, so a stalled core shows as either a
thread that was runnable but waited (host scheduling), one that slept
(`S`, the vCPU idled in wfi and was not kicked), or one that ran (the guest
spun).

A thread that ran did not necessarily run the guest: `sys` is the part of its
CPU time spent in the host kernel (clock ticks, 10 ms each) and `flt` its
minor page faults, both gained since the previous sample. The line ends with
what the whole host gained in direct compaction and direct reclaim stalls, the
host work that a page fault of a vCPU thread can be made to do.

It is cheap enough to run on every boot (a few /proc reads per interval), it
writes into the lane's artifact directory, which the failure archive copies
whole, and it never changes the lane's verdict: it exits 0 when QEMU goes
away and on any read error it records the error and stops.

Usage: qemu_vcpu_schedstat.py <pid> <log> [--interval SECONDS]
"""

import argparse
import os
import signal
import sys
import time


def read_thread(task_dir: str):
    with open(os.path.join(task_dir, "comm"), encoding="ascii",
              errors="replace") as handle:
        comm = handle.read().strip()
    with open(os.path.join(task_dir, "stat"), encoding="ascii",
              errors="replace") as handle:
        stat = handle.read()
    # The state letter follows the last ')': comm may itself hold ')'.
    rest = stat[stat.rindex(")") + 2:].split()
    state = rest[0]
    minflt, stime = int(rest[7]), int(rest[12])  # proc(5) fields 10 and 15.
    with open(os.path.join(task_dir, "schedstat"), encoding="ascii") as handle:
        run_ns, wait_ns, slices = (int(field) for field in handle.read().split()[:3])
    return comm, state, run_ns, wait_ns, slices, stime, minflt


def host_stalls():
    """Host-wide (direct compaction, direct reclaim) stall counts so far."""
    compact = reclaim = 0
    with open("/proc/vmstat", encoding="ascii") as handle:
        for line in handle:
            if line.startswith("compact_stall "):
                compact = int(line.split()[1])
            elif line.startswith("allocstall_"):
                reclaim += int(line.split()[1])
    return compact, reclaim


def sample(pid: int):
    # An exited but unreaped QEMU stays a zombie until its shell waits.
    with open(f"/proc/{pid}/stat", encoding="ascii", errors="replace") as handle:
        stat = handle.read()
    if stat[stat.rindex(")") + 2] in "ZX":
        raise ProcessLookupError(pid)
    base = f"/proc/{pid}/task"
    threads = {}
    for tid in sorted(os.listdir(base), key=int):
        try:
            threads[int(tid)] = read_thread(os.path.join(base, tid))
        except (FileNotFoundError, ProcessLookupError):
            continue  # A thread that exited between listdir and open.
    return threads


def format_line(elapsed: float, threads, previous) -> str:
    fields = []
    for tid, (comm, state, run_ns, wait_ns, slices, stime,
              minflt) in threads.items():
        old = previous.get(tid)
        if old is None:
            d_run, d_wait, d_slices, d_sys, d_flt = (run_ns, wait_ns, slices,
                                                     stime, minflt)
        else:
            d_run, d_wait, d_slices, d_sys, d_flt = (
                run_ns - old[2], wait_ns - old[3], slices - old[4],
                stime - old[5], minflt - old[6])
        name = comm.replace(" ", "")
        fields.append(f"{name}#{tid}:{state}:run={d_run // 1000}us"
                      f":wait={d_wait // 1000}us:sw={d_slices}:sys={d_sys}:flt={d_flt}")
    return f"t={elapsed:.3f} " + " ".join(fields)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("pid", type=int)
    parser.add_argument("log")
    parser.add_argument("--interval", type=float, default=0.1)
    args = parser.parse_args()

    stop = False

    def on_term(_signum, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    started = time.monotonic()
    previous = {}
    stalls = host_stalls()
    samples = 0
    with open(args.log, "w", encoding="ascii") as log:
        log.write(f"# qemu-vcpu-schedstat pid={args.pid} "
                  f"interval={args.interval}s start_wall={time.time():.3f} "
                  f"start_monotonic={started:.3f} fields=name#tid:state:"
                  "run/wait gained since previous sample:sw=timeslices"
                  ":sys=kernel ticks (10ms):flt=minor faults\n")
        while not stop:
            try:
                threads = sample(args.pid)
                now_stalls = host_stalls()
                with open("/proc/loadavg", encoding="ascii") as handle:
                    load = handle.read().split()[0]
            except (FileNotFoundError, ProcessLookupError):
                log.write(f"# t={time.monotonic() - started:.3f} pid gone\n")
                break
            except (OSError, ValueError) as error:
                log.write(f"# t={time.monotonic() - started:.3f} "
                          f"read failed: {error}\n")
                break
            line = format_line(time.monotonic() - started, threads, previous)
            log.write(f"{line} compact={now_stalls[0] - stalls[0]} "
                      f"reclaim={now_stalls[1] - stalls[1]} load1={load}\n")
            stalls = now_stalls
            log.flush()
            previous = threads
            samples += 1
            time.sleep(args.interval)
        log.write(f"# samples={samples}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
