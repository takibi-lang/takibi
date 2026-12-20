#!/usr/bin/env python3
# qemu-tick-window: host-ceiling verdict from UART lines or breakpoints under a host ceiling, no guest-tick count (#1876)
"""Run the isolated DMA authority fixture with a bounded, port-free QEMU."""
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from qemu_vcpu_lease import QEMU, lease
from uart_inactivity import InactivityDeadline

# GitHub issue #1958: how long the fixture may write nothing on the UART.
# Output renews it under a ceiling of three budgets (uart_inactivity.py), so
# a fixture still printing under host load is not failed at a fixed mark,
# and a silent one fails at 30 s as before.
UART_INACTIVITY_SECONDS = 30

EXPECTED = [
    "PASS dma: completed error returns all CPU authority",
    "PASS dma: timeout and confirmed reset permit reuse",
    "PASS dma: failed reset retains all Device authority and refuses reuse",
    "PASS dma: net Busy preserves pending ownership and release drains the same entry",
    "PASS dma: fixture complete",
]


def transcript_finished(captured):
    # Serial reads may end halfway through a diagnostic. Stop only after its
    # terminating newline, so the failure witness survives in the capture.
    failure = captured.find(b"FAIL dma:")
    failed_line = failure >= 0 and b"\n" in captured[failure:]
    return failed_line or (EXPECTED[-1] + "\n").encode() in captured


def capture(stream, poll, clock=time.monotonic, budget=UART_INACTIVITY_SECONDS):
    """(captured, wait) read from `stream` until the transcript ends, the
    process exits, or the inactivity budget expires."""
    captured = bytearray()
    wait = InactivityDeadline(clock(), budget)
    while not wait.expired(clock()):
        if select.select([stream], [], [], 0.2)[0]:
            data = os.read(stream.fileno(), 65536)
            if not data:
                break
            captured.extend(data)
            wait.output(clock())
            if transcript_finished(captured):
                break
        if poll() is not None:
            break
    return captured, wait


def main():
    smp = lease(1)
    if len(sys.argv) != 2:
        raise SystemExit("usage: run_kernel_dma_qemutest.py ELF")
    artifacts = Path(os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT", "_build")) / "dma-qemu"
    artifacts.mkdir(parents=True, exist_ok=True)
    process = subprocess.Popen([
        QEMU, "-machine", "virt", "-cpu", "cortex-a76",
        "-smp", str(smp), "-m", "128M", "-display", "none", "-monitor", "none",
        "-serial", "stdio", "-nic", "none", "-kernel", sys.argv[1],
    ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        captured, wait = capture(process.stdout, process.poll)
    finally:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    text = captured.decode("ascii", errors="replace").replace("\r", "")
    (artifacts / "uart.log").write_text(text, encoding="ascii")
    print(text, end="")
    lines = [line for line in text.splitlines() if line.startswith(("PASS dma:", "FAIL dma:"))]
    if lines != EXPECTED:
        print("FAIL dma-qemu: incomplete or invalid authority transcript"
              + wait.silence_note(time.monotonic()), file=sys.stderr)
        return 1
    print("PASS dma-qemu: all maintained ownership branches")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
