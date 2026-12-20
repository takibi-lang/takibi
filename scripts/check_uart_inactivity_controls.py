#!/usr/bin/env python3
"""Whole-boot UART waits renew on output, under a ceiling (GitHub issue #1958).

Drives the shared uart_inactivity.InactivityDeadline and every driver #1958
moved onto it -- the DMA fixture capture and the churn/load shell-readiness
wait -- with a deterministic clock and scripted UART arrivals, no guest and
no wall time. For each: a guest still writing past the old fixed mark passes,
a silent guest fails within the unchanged idle budget, a guest that talks
forever stops at the ceiling, and the failure says when the guest last wrote.
The fixed shape (ceiling factor 1) is the mutant: it must fail the talking
guest, or these controls would not tell the two apart.
"""

from pathlib import Path
import sys
from types import SimpleNamespace

from pass_line import CaseCount, report_pass
import run_kernel_churn
import run_kernel_dma_qemutest
from uart_inactivity import InactivityDeadline, silence_note

ROOT = Path(__file__).resolve().parent.parent
CASES = CaseCount()


def require(condition, message):
    CASES.note()
    if not condition:
        raise SystemExit(f"FAIL uart-inactivity controls: {message}")


class Clock:
    def __init__(self):
        self.now = 1000.0

    def monotonic(self):
        return self.now


class Uart:
    """select/os.read stand-ins: chunks arrive at scripted offsets."""

    def __init__(self, clock, events):
        self.clock = clock
        self.events = [(clock.now + at, chunk) for at, chunk in events]
        self.ready = None

    def select(self, readers, writers, errors, timeout):
        if self.events and self.events[0][0] <= self.clock.now + timeout:
            self.clock.now = max(self.clock.now, self.events[0][0])
            return readers, [], []
        self.clock.now += timeout
        return [], [], []

    def read(self, fd, count):
        return self.events.pop(0)[1]


def helper_controls():
    wait = InactivityDeadline(0.0, 10.0)
    require(not wait.expired(9.9) and wait.expired(10.0),
            "a silent guest did not fail at the idle budget")
    for at in range(5, 60, 5):
        wait.output(float(at))
    require(wait.deadline == 30.0, "output renewed past the three-budget ceiling")
    fixed = InactivityDeadline(0.0, 10.0, ceiling_factor=1)
    fixed.output(9.0)
    require(fixed.deadline == 10.0, "the fixed shape renewed on output")
    require(silence_note(None, 0.0, 10.0) == "; the guest wrote nothing on the UART",
            "a silent guest's note changed")
    require("last UART output at 4.0s, then silent for 6.0s" in silence_note(4.0, 0.0, 10.0),
            "the note does not say when the guest last wrote")
    try:
        InactivityDeadline(0.0, 0.0)
    except ValueError:
        require(True, "")
    else:
        require(False, "a zero budget was accepted")


def dma_capture(events, budget=30, factor=None):
    clock = Clock()
    uart = Uart(clock, events)
    module = run_kernel_dma_qemutest
    saved = (module.select.select, module.os.read, module.InactivityDeadline)
    module.select.select = uart.select
    module.os.read = uart.read
    if factor is not None:
        module.InactivityDeadline = lambda started, b: InactivityDeadline(started, b, factor)
    try:
        captured, wait = module.capture(SimpleNamespace(fileno=lambda: 0), lambda: None,
                                        clock=clock.monotonic, budget=budget)
    finally:
        module.select.select, module.os.read, module.InactivityDeadline = saved
    return bytes(captured), wait, clock.now - 1000.0


def dma_controls():
    done = (run_kernel_dma_qemutest.EXPECTED[-1] + "\n").encode()
    # Slow under load: a line every 20 s, done at 80 s, past the old 30 s mark.
    talking = [(t, b"PASS dma: progress\n") for t in (20, 40, 60)] + [(80, done)]
    captured, wait, elapsed = dma_capture(talking)
    require(captured.endswith(done), "a DMA fixture still writing was cut at the old fixed mark")
    captured, wait, elapsed = dma_capture(talking, factor=1)
    require(not captured.endswith(done) and elapsed <= 30.25,
            "the fixed-shape mutant also passed a talking fixture: the control is blind")
    captured, wait, elapsed = dma_capture([(5, b"PASS dma: one\n")])
    require(elapsed <= 35.25 and not captured.endswith(done),
            "a silent DMA fixture was not failed within the idle budget")
    require("last UART output at 5.0s" in wait.silence_note(1000.0 + elapsed),
            "the DMA failure does not say when the fixture last wrote")
    captured, wait, elapsed = dma_capture([])
    require(elapsed <= 30.25 and "wrote nothing" in wait.silence_note(1000.0 + elapsed),
            "a DMA fixture that never wrote did not fail at the idle budget")
    captured, wait, elapsed = dma_capture([(t, b"x\n") for t in range(10, 200, 10)])
    require(elapsed <= 90.25, "a DMA fixture writing forever outlived the ceiling")


def churn_wait(events, seconds, renew):
    clock = Clock()
    uart = Uart(clock, events)
    module = run_kernel_churn
    session = module.Session.__new__(module.Session)
    session.terminal = 0
    session.transcript = bytearray()
    session.await_log = None
    saved = (module.select.select, module.os.read, module.time.monotonic)
    module.select.select = uart.select
    module.os.read = uart.read
    module.time.monotonic = clock.monotonic
    try:
        answer = session.wait_for(lambda n: b"READY" in n or None, seconds,
                                  renew_on_output=renew)
    finally:
        module.select.select, module.os.read, module.time.monotonic = saved
    return answer, session.last_wait_note, clock.now - 1000.0


def churn_controls():
    talking = [(t, b"boot line\n") for t in range(30, 200, 30)] + [(200, b"READY\n")]
    answer, note, elapsed = churn_wait(talking, 90, True)
    require(answer, "a shell still booting was cut at the old fixed 90 s mark")
    answer, note, elapsed = churn_wait(talking, 90, False)
    require(not answer and elapsed <= 90.25,
            "the fixed-shape mutant also passed a talking boot: the control is blind")
    answer, note, elapsed = churn_wait([(10, b"boot line\n")], 90, True)
    require(not answer and elapsed <= 100.25,
            "a silent boot was not failed within the idle budget")
    require("last UART output at 10.0s" in note,
            "the readiness failure does not say when the guest last wrote")
    answer, note, elapsed = churn_wait([(t, b"x\n") for t in range(30, 400, 30)], 90, True)
    require(not answer and elapsed <= 270.25, "a boot writing forever outlived the ceiling")
    for runner in ("run_kernel_churn.py", "run_kernel_load.py"):
        text = (ROOT / "scripts" / runner).read_text(encoding="ascii")
        block = text[text.index('await_name="shell readiness"'):][:120]
        require("renew_on_output=True" in block,
                f"{runner}'s shell-readiness wait no longer renews on output")
        require("session.last_wait_note" in text,
                f"{runner}'s readiness failure no longer names the guest's last output")


def main():
    helper_controls()
    dma_controls()
    churn_controls()
    report_pass("uart-inactivity controls",
                "the shared inactivity budget, the DMA capture and the churn/load "
                "readiness wait pass a guest still writing past the old fixed mark, "
                "fail a silent one within the unchanged idle budget, stop at the "
                "three-budget ceiling, name the last output, and the fixed-shape "
                "mutant is refused", cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
