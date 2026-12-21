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
    state = stat[stat.rindex(")") + 2]
    with open(os.path.join(task_dir, "schedstat"), encoding="ascii") as handle:
        run_ns, wait_ns, slices = (int(field) for field in handle.read().split()[:3])
    return comm, state, run_ns, wait_ns, slices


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
    for tid, (comm, state, run_ns, wait_ns, slices) in threads.items():
        old = previous.get(tid)
        if old is None:
            d_run, d_wait, d_slices = run_ns, wait_ns, slices
        else:
            d_run, d_wait, d_slices = (run_ns - old[2], wait_ns - old[3],
                                       slices - old[4])
        name = comm.replace(" ", "")
        fields.append(f"{name}#{tid}:{state}:run={d_run // 1000}us"
                      f":wait={d_wait // 1000}us:sw={d_slices}")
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
    samples = 0
    with open(args.log, "w", encoding="ascii") as log:
        log.write(f"# qemu-vcpu-schedstat pid={args.pid} "
                  f"interval={args.interval}s start_wall={time.time():.3f} "
                  f"start_monotonic={started:.3f} fields=name#tid:state:"
                  "run/wait gained since previous sample:sw=timeslices\n")
        while not stop:
            try:
                threads = sample(args.pid)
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
            log.write(f"{line} load1={load}\n")
            log.flush()
            previous = threads
            samples += 1
            time.sleep(args.interval)
        log.write(f"# samples={samples}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
