#!/usr/bin/env python3
"""The work of a tick must not grow with the processes that sleep (#2154).

Boots kernel-production.elf on the shell image with one CPU and
`-icount shift=0`: one instruction is one nanosecond of guest time, so every
time below is a count of instructions and no host load can change it. A shell
loop is timed alone, and again beside SLEEPERS processes that wait. What it
takes longer is what ticks and switches do for processes that only wait.
Before #2154 each tick walked all live processes, each step at a cost linear
in their number: the loop took a third longer beside 300 of them, and never
ended beside 600.

`sleep 1` among them must take its second and little more: a wake that is not
early and not lost.

At last the loop runs beside an orphan that computes: a process whose parent
has ended, so it has no relative to hand the CPU to. The two must share the
CPU (#1767: the walk of the orphan's own process tree found nobody, and the
shell never ran again).

The sleepers are subshells, each in wait4 for the next one: the shell can make
those with a fork alone, and an exec costs eight times as much. A subshell in
`read` would not do, because it sleeps in ppoll, which every tick wakes
(#1957). What a tick does for waits with a deadline is linux_user/tick_wheel's
to bound.

Usage: run_kernel_sleepers_qemutest.py ELF IMAGE
"""
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time

from qemu_vcpu_lease import QEMU, lease
from uart_inactivity import InactivityDeadline

UART_INACTIVITY_SECONDS = 60
SLEEPERS = 300
ROUNDS = 60000
# Percent the loop may take longer beside the sleepers. Measured 2026-12-24:
# 3, and 36 before #2154.
MOST_PERCENT = 10
# Guest milliseconds of `sleep 1` with its fork, exec and exit.
SLEEP_LEAST, SLEEP_MOST = 1000, 1200
# Percent of the time alone that the loop may take beside one other loop.
ORPHAN_MOST_PERCENT = 250
END = "sleepers: end"
# The shell may ask the terminal for its cursor right after the prompt, and
# the kernel then says that the shell's read waits. A runner that the host
# runs late gets all of it in one read.
PROMPT = re.compile(rb"# (\x1b\[6n)?(\r*\ninteractive shell: uart blocked\r*\n)?$")
# (The last one in two pieces: they are two lines of the kernel.)
for ready in (b"~ # ", b"~ # \x1b[6n",
              b"~ # \x1b[6n\r\n" + b"interactive shell: uart blocked\r\n"):
    assert PROMPT.search(ready), "the runner would not type after %r" % ready

# The marker is split in the command, so its echo is not taken for the result.
SCRIPT = (
    "timed() { echo \"sleep\"\"ers: $1\"; shift; /bin/busybox.static time \"$@\"; }; "
    f"loop='i=0; while [ $i -lt {ROUNDS} ]; do i=$((i+1)); done'; "
    "timed alone sh -c \"$loop\"; "
    "nest() { if [ $1 -gt 0 ]; then (nest $(($1-1)); :); else sleep 1000; fi; }; "
    # Every one has to reach its wait before the loop is timed.
    f"nest {SLEEPERS} & sleep 10; timed beside sh -c \"$loop\"; timed sleep-1 sleep 1; "
    # The sleep lets the orphan have the CPU first.
    "sh -c 'while :; do :; done &'; sleep 1; timed orphan sh -c \"$loop\"; "
    "echo \"sleep\"\"ers: end\"\n")


def milliseconds(transcript, name):
    """What `time` reported after the line `sleepers: NAME`, or None."""
    match = re.search(rf"^sleepers: {name}$.*?^real\s+(\d+)m ?([\d.]+)s", transcript,
                      re.MULTILINE | re.DOTALL)
    return None if match is None else round(int(match[1]) * 60000 + float(match[2]) * 1000)


def problems(transcript):
    """(problems, one line of the measured values)"""
    alone, beside, slept, orphan = (milliseconds(transcript, name)
                                    for name in ("alone", "beside", "sleep-1", "orphan"))
    if END not in transcript or None in (alone, beside, slept, orphan):
        return ["the guest did not finish: the last program named above never "
                "got the CPU, or not enough of it"], "no result"
    found = []
    if beside * 100 > alone * (100 + MOST_PERCENT):
        found.append(f"the loop took {alone} ms alone and {beside} ms beside {SLEEPERS} "
                     f"sleepers, more than {MOST_PERCENT} percent longer: a tick or a switch "
                     "does work for processes that only wait")
    if not SLEEP_LEAST <= slept <= SLEEP_MOST:
        found.append(f"sleep 1 took {slept} ms, not {SLEEP_LEAST} to {SLEEP_MOST}")
    if orphan * 100 > alone * ORPHAN_MOST_PERCENT:
        found.append(f"the loop took {orphan} ms beside a computing orphan, over "
                     f"{ORPHAN_MOST_PERCENT} percent of {alone} ms")
    return found, (f"loop {alone} ms alone, {beside} ms beside {SLEEPERS} sleepers, "
                   f"{orphan} ms beside a computing orphan, sleep 1 {slept} ms")


def boot(elf, disk):
    # QEMU's default network card stays: with `-nic none`, QEMU does not
    # advance an idle guest's clock under sleep=off, and `sleep 1` never ends.
    process = subprocess.Popen([
        QEMU, "-machine", "virt", "-cpu", "cortex-a76", "-smp", "1",
        "-icount", "shift=0,sleep=off", "-m", "1024M", "-display", "none",
        "-monitor", "none", "-serial", "stdio",
        "-drive", f"file={disk},if=none,format=raw,readonly=on,id=vd0",
        "-device", "virtio-blk-device,drive=vd0", "-kernel", elf,
    ], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    captured = bytearray()
    wait = InactivityDeadline(time.monotonic(), UART_INACTIVITY_SECONDS)
    typed = False
    try:
        while not wait.expired(time.monotonic()) and process.poll() is None:
            if not select.select([process.stdout], [], [], 0.2)[0]:
                continue
            data = os.read(process.stdout.fileno(), 65536)
            if not data:
                break
            captured.extend(data)
            wait.output(time.monotonic())
            if not typed and PROMPT.search(captured):
                typed = True
                process.stdin.write(SCRIPT.encode("ascii"))
                process.stdin.flush()
            if (END + "\r\n").encode() in captured:
                break
    finally:
        process.kill()
        process.wait()
    return captured.decode("ascii", errors="replace").replace("\r", ""), wait


def main():
    lease(1)
    if len(sys.argv) != 3:
        raise SystemExit("usage: run_kernel_sleepers_qemutest.py ELF IMAGE")
    artifacts = Path(os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT", "_build")) / "sleepers-qemu"
    artifacts.mkdir(parents=True, exist_ok=True)
    text, wait = boot(sys.argv[1], sys.argv[2])
    (artifacts / "uart.log").write_text(text, encoding="ascii", errors="replace")
    found, measured = problems(text)
    if found:
        print(text[-3000:])
        for problem in found:
            print(f"ERROR sleepers: {problem}", file=sys.stderr)
        print(f"FAIL sleepers: {measured}" + wait.silence_note(time.monotonic()),
              file=sys.stderr)
        return 1
    print(f"PASS sleepers: {measured} (instruction counts)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
