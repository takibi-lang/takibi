#!/usr/bin/env python3
"""Controls for the UART driver's DDB postmortem walk, with no QEMU in the room.

An ordinary lane never expects its guest to reach the debugger, so a `ddb> `
in its capture means the run stopped somewhere it cannot continue from. The
driver answers that prompt with a short read-only walk and reports the stall
(GitHub issue #511). Before it did, the 2026-09-07 multicore exec assertion
produced a lane whose last captured line was `ddb>` and whose verdict was a
timeout: every answer was sitting behind a prompt nobody asked.

#511's acceptance asks that a control reach the trigger WITHOUT a stall to
reproduce. The first version of this file did that with real sockets, real
subprocesses and real wall-clock budgets, and it was wrong about where that
belonged: `langcheck` is a static policy lane whose every other member is
deterministic, and this one asked a four-core hosted runner to hold seven
concurrent multi-second timing games while `allbuild` compiled beside it. It
cost issue #525 and two stabilisation attempts and was still red.

So the driver is driven IN PROCESS here. `run_kernel_uart_driver.py` reaches
the outside world through exactly two module globals -- `serial` and `time` --
and both are replaced: a pyserial-shaped endpoint scripted by this file, and a
clock that advances only where a real one would block, by the amount it would
block for. The state machine under test is the real one and the budget
arithmetic is the real one, but the whole file runs in milliseconds with no
port, no thread and no subprocess in the timed path. A test of a timeout
should not have to wait for one.

What that gives up is proof that the driver works over a real serial
transport. Every QEMU and RPi5 lane proves that on every run; none of them
proves what is here, which is what the walk does at a prompt and what the
budget does at its end.

The one thing still driven over a real socket is `send_serial_break`, because
what is worth testing about it is its wire behaviour against a QMP server --
one request and one reply, with no capture budget anywhere near it.
"""

import importlib.util
import io
import json
import pathlib
import re
import socket
import sys
import tempfile
import threading

import qmp_wire
from pass_line import CaseCount, report_pass

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DRIVER = REPO_ROOT / "scripts" / "run_kernel_uart_driver.py"

# Real boot lines, kept as separate literals so scripts/
# check_kernel_log_expectations.py checks each against something the kernel
# can emit -- one literal holding two lines is not a line anything emits.
BOOT_FIRST = b"takibi kernel: EL1\r\n"
BOOT_LAST = b"linux socket: listener ready port=8080\r\n"

# What this file answers each walk command with. Real DDB output shapes: the
# `bt` and `sched` lines are the ones copied into #511 from the day they ended
# the #509 investigation.
ANSWERS = {
    b"oops": b"ddb: break seq=1 cpu=0 elr=0x0000000040038a74 sp_el0=0x0\r\n",
    b"intr": b"ddb: intr cpu=0 entry=brk source=1 live_daif=0x3c0 saved_daif=0x0\r\n",
    b"bt": b"ddb: bt frame=1 pc=0x0000000040038a74\r\n",
    b"bt cpu 0": b"ddb: bt source=cpu cpu=0 pid=0 stack=0x4023c000..0x40240000\r\n",
    b"bt cpu 1": b"ddb: bt source=cpu cpu=1 pid=89 stack=0x4058c000..0x40590000\r\n",
    b"bt cpu 2": b"ddb: bt source=cpu cpu=2 pid=90 stack=0x40594000..0x40598000\r\n",
    b"bt cpu 3": b"ddb: bt source=cpu cpu=3 pid=91 stack=0x4059c000..0x405a0000\r\n",
    b"sched": b"ddb: sched enabled=1 pending=1 current=27 ready=0 running=1 blocked=2\r\n",
    b"wait": b"ddb: wait edges=2 blocked=2 unknown=0 truncated=0\r\n",
    b"current": b"ddb: current pid=27 parent=1 state=2 wait=0\r\n",
    b"ps": b"ddb: ps count=3\r\n",
    b"stacks": b"ddb: stacks cpus=2\r\n",
    b"events": b"ddb: events cpu=0 count=0 damaged=0 overwritten=0\r\n",
    b"log": (b"ddb: log head=1 oldest=0 discarded=0\r\n"
             b"ddb: log seq=0 cpu=0 span=1 text=init: started\r\n"),
}


def load_driver():
    spec = importlib.util.spec_from_file_location("uart_driver", DRIVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Clock:
    """A monotonic clock that only moves where a real one would block.

    The driver's loop is `while time.monotonic() < deadline: connection.read()`,
    so a read returning nothing is the only thing between one iteration and the
    next. Advancing by the read timeout there is exactly what the real pair
    does, and it is what makes a 90-second budget cost no seconds to test.
    """

    def __init__(self):
        self.now = 1000.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class FakeUart:
    """A pyserial-shaped endpoint, scripted rather than connected."""

    READ_TIMEOUT = 0.1  # what the driver asks serial_for_url for

    def __init__(self, boot, prompt=None, *, at_prompt=True, answers=True,
                 never_quiet=False):
        self.clock = None
        self.prompt = prompt
        self.answers = answers
        self.never_quiet = never_quiet
        self.pending = bytearray(boot)
        self.refill = bytes(boot)
        if prompt is not None and at_prompt:
            self.pending += prompt
        self.commands = []
        self.written = bytearray()
        self.closed = False
        self.uart_breaks = 0

    @property
    def break_condition(self):
        return False

    @break_condition.setter
    def break_condition(self, asserted):
        """pyserial's line BREAK, the RPi5 lane's path (#869, #1300)."""
        if asserted:
            self.uart_breaks += 1
            self.broke_in()

    def broke_in(self):
        """What a delivered serial BREAK does: the debugger prints a prompt."""
        if self.prompt is not None:
            self.pending += self.prompt

    def read(self, size):
        if self.never_quiet and not self.pending:
            # A guest that keeps talking still takes time to say the next
            # thing. Without this the clock never moves and the deadline never
            # arrives, which would be a property of the fake rather than of a
            # guest.
            self.clock.sleep(self.READ_TIMEOUT)
            self.pending += self.refill
        if self.pending:
            chunk = bytes(self.pending[:size])
            del self.pending[:size]
            return chunk
        # A real read blocks for its whole timeout before returning empty.
        self.clock.sleep(self.READ_TIMEOUT)
        return b""

    def write(self, data):
        self.written += data
        while b"\n" in self.written:
            line, _, rest = self.written.partition(b"\n")
            self.written = bytearray(rest)
            name = bytes(line.strip())
            self.commands.append(name)
            if self.answers and self.prompt is not None:
                # A command this file has no answer for gets a bare prompt
                # back. Inventing a plausible kernel line for it would be a
                # line nothing emits, which is its own defect (scripts/
                # check_kernel_log_expectations.py), and check_walk reports
                # the gap by name anyway.
                self.pending += ANSWERS.get(name, b"") + self.prompt

    def close(self):
        self.closed = True


class FakeSerial:
    """The two names the driver uses out of the `serial` package."""

    class SerialException(Exception):
        pass

    def __init__(self, endpoint):
        self.endpoint = endpoint

    def serial_for_url(self, url, **kwargs):
        return self.endpoint


class Outcome:
    def __init__(self, verdict, elapsed, uart, walk_log, breaks):
        self.verdict = verdict          # "" when the driver returned 0
        self.elapsed = elapsed
        self.uart = uart
        self.walk_log = walk_log
        self.breaks = breaks

    @property
    def commands(self):
        return self.uart.commands


def drive(driver, uart, workdir, *, timeout, qmp_port=None,
          break_reaches_guest=True, break_failure="", peer_settings=False,
          break_delay=0.0, ash_only=True, console_snapshots=None, console_failure=False,
          serial_break=False, request_reason=None, swd_snapshots=None,
          interactive=False, virtio_timeout_postmortem=False, extra_args=()):
    """Run the driver's own main() against a scripted endpoint.

    Returns what the lane would have reported, plus how far the clock moved,
    which is what says whether the walk ended the run early or the budget did.
    """
    clock = Clock()
    uart.clock = clock
    breaks = []

    def send_serial_break(port, chardev, budget):
        if console_snapshots is not None:
            assert console_snapshots == ["before-break"], console_snapshots
        breaks.append((port, chardev))
        clock.sleep(break_delay)
        if break_failure:
            return break_failure
        if break_reaches_guest:
            uart.broke_in()
        return ""

    fixture = workdir / "ash.stdin"
    fixture.write_text("echo hello\n", encoding="ascii")
    expected = workdir / "ash.expected"
    expected.write_text("hello\n", encoding="ascii")
    walk_log = workdir / "ddb-postmortem.log"
    argv = [
        str(DRIVER),
        "--port", "socket://127.0.0.1:1",
        "--log", str(workdir / "uart.log"),
        "--stdin", str(fixture), "--expected", str(expected),
        "--timeout", str(timeout),
        "--postmortem-log", str(walk_log),
    ]
    if ash_only:
        argv += ["--ash-only", "--validate-ash"]
    if interactive:
        guard = workdir / "httpd.guard"
        guard.write_text(str(clock.now + 280.0), encoding="ascii")
        argv += [
            "--ceiling", "270",
            "--interactive-httpd-listener-file", str(workdir / "httpd.listener"),
            "--interactive-httpd-ready-file", str(workdir / "httpd.ready"),
            "--interactive-httpd-done-file", str(workdir / "httpd.done"),
            "--httpd-peer-guard-file", str(guard),
            "--postmortem-request-file", str(workdir / "httpd.request"),
            "--workload-marker", "workload: busy pair done",
        ]
    if virtio_timeout_postmortem:
        argv += ["--virtio-timeout-postmortem"]
    argv += list(extra_args)
    if peer_settings:
        argv += ["--peer-settings"]
    if qmp_port is not None:
        argv += ["--qmp-port", str(qmp_port)]
    if serial_break:
        argv += ["--serial-break"]
    if request_reason is not None:
        request = workdir / "postmortem.request"
        request.write_text(request_reason + "\n", encoding="ascii")
        argv += ["--postmortem-request-file", str(request)]

    import capture_kernel_console
    saved_capture = capture_kernel_console.capture
    if console_snapshots is not None:
        argv += ["--console-elf", "fixture.elf", "--console-log", str(workdir / "console-state.log")]
        def capture(port, elf, log, phase, gdb_endpoint=None):
            console_snapshots.append(phase)
            if console_failure:
                raise OSError("fixture: artifact directory is unwritable")
        capture_kernel_console.capture = capture
    import rpi5_swd_snapshot
    saved_swd = rpi5_swd_snapshot.capture
    if swd_snapshots is not None:
        argv += ["--console-swd", "--console-elf", "fixture.elf",
                 "--console-log", str(workdir / "swd-state.log")]
        def capture_swd(elf, log, phase):
            # The BREAK must not have reached the guest yet: DDB stops every
            # core, so a snapshot after it would show the debugger, not the stall.
            swd_snapshots.append((phase, uart.uart_breaks))
        rpi5_swd_snapshot.capture = capture_swd
    saved = (driver.serial, driver.time, driver.send_serial_break, sys.argv)
    driver.serial = FakeSerial(uart)
    driver.time = clock
    driver.send_serial_break = send_serial_break
    sys.argv = argv
    started = clock.monotonic()
    try:
        driver.main()
        verdict = ""
    except RuntimeError as error:
        verdict = f"FAIL kernel UART driver: {error}"
    finally:
        driver.serial, driver.time, driver.send_serial_break, sys.argv = saved
        capture_kernel_console.capture = saved_capture
        rpi5_swd_snapshot.capture = saved_swd
    return Outcome(verdict, clock.monotonic() - started, uart, walk_log, breaks)


def check_walk(driver) -> list[str]:
    """A prompt fires the documented walk and ends the lane with its findings."""
    failures = []
    documented = list(driver.POSTMORTEM_COMMANDS)
    for command in (b"bt cpu 0", b"bt cpu 1", b"bt cpu 2", b"bt cpu 3"):
        if documented.count(command) != 1:
            failures.append("the stall walk must inspect each maintained CPU once")
    budget = 90.0  # the lanes' own default, so the arithmetic is theirs
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST + BOOT_LAST, driver.DDB_PROMPT)
        result = drive(driver, uart, workdir, timeout=budget)

        if result.commands != documented:
            failures.append(f"the walk sent {result.commands!r}, not the "
                            f"documented {documented!r}")
        if not result.verdict:
            failures.append("a guest stopped at a debugger prompt was reported "
                            "as a passing lane")
        if "stopped at a DDB prompt" not in result.verdict:
            failures.append(f"the verdict did not name the stall: "
                            f"{result.verdict!r}")
        if "listener ready port=8080" not in result.verdict:
            failures.append("the verdict did not name the last line the guest "
                            "managed before the prompt")
        # The whole saving: a stall found early must cost seconds, not the
        # entire budget.
        if result.elapsed >= budget:
            failures.append(f"the lane spent its whole {budget:.0f}s budget "
                            f"({result.elapsed:.1f}s) instead of ending at the "
                            "prompt")
        if not result.walk_log.exists():
            failures.append("no transcript was left for the artifacts")
        else:
            walk = result.walk_log.read_bytes()
            if not walk.startswith(driver.DDB_PROMPT):
                failures.append("the transcript does not start at the prompt "
                                "that fired the walk")
            unanswerable = [name.decode("ascii") for name in documented
                            if name not in ANSWERS]
            if unanswerable:
                failures.append("this control has no DDB answer to play for "
                                + ", ".join(unanswerable))
            missing = [name.decode("ascii") for name in documented
                       if name in ANSWERS and ANSWERS[name] not in walk]
            if missing:
                failures.append("the transcript is missing the answer to "
                                + ", ".join(missing))
            if BOOT_FIRST in walk:
                failures.append("the transcript carries the whole boot rather "
                                "than the walk")
    return failures


def check_ordinary_output(driver) -> list[str]:
    """Boot output with no prompt in it must leave the trigger alone."""
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST + BOOT_LAST, None)
        result = drive(driver, uart, workdir, timeout=90.0)
        if not result.verdict:
            failures.append("a capture that never completed was reported as "
                            "passing")
        if "DDB" in result.verdict or "ddb" in result.verdict:
            failures.append("ordinary boot output was reported as a stall: "
                            f"{result.verdict!r}")
        if "budget" not in result.verdict:
            failures.append("the ordinary timeout diagnosis was not given")
        if result.walk_log.exists():
            failures.append("a transcript was left for a lane that never "
                            "reached a prompt")
        if result.breaks:
            failures.append("a BREAK was asked for on a lane with no monitor")
    return failures


def check_silence_break(driver) -> list[str]:
    """A guest that stopped gets a BREAK, and the prompt it produces is walked."""
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST + BOOT_LAST, driver.DDB_PROMPT,
                        at_prompt=False)
        result = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444)
        if [chardev for _, chardev in result.breaks] != [driver.QMP_CHARDEV]:
            failures.append(f"the driver asked for {result.breaks!r} rather "
                            f"than one BREAK on {driver.QMP_CHARDEV!r}")
        if result.commands != list(driver.POSTMORTEM_COMMANDS):
            failures.append("the prompt the BREAK produced was walked as "
                            f"{result.commands!r}")
        if not result.walk_log.exists():
            failures.append("a BREAK that reached the debugger left no "
                            "transcript")
        if "stopped at a DDB prompt" not in result.verdict:
            failures.append(f"the verdict did not name the stall: "
                            f"{result.verdict!r}")
    return failures


def check_planned_httpd_idle(driver) -> list[str]:
    """Bounded host peer activity cannot trigger a diagnostic BREAK."""
    failures = []
    due = driver.postmortem_break_due
    if not due(1070.0, 1090.0, 1040.0, 90.0, 1000.0):
        failures.append("an unguarded 30s stall did not request a BREAK")
    if due(1070.0, 1090.0, 1040.0, 90.0, 1073.0):
        failures.append("the planned HTTPd idle was mistaken for a stall")
    if not due(1073.0, 1090.0, 1040.0, 90.0, 1073.0):
        failures.append("an expired idle marker still suppressed a stall")
    if due(1080.0, 1090.0, 1040.0, 90.0, 1084.0):
        failures.append("a progressing HTTP request was interrupted")
    if not due(1084.0, 1090.0, 1040.0, 90.0, 1084.0):
        failures.append("an expired request guard still suppressed a stall")
    if due(1073.0, 1090.0, 1072.0, 90.0, 1073.0):
        failures.append("fresh UART output was ignored after HTTPd idle")
    # GitHub issue #1366, the 40ca854f fd-context stall (#876): last byte at
    # 1000, driver deadline 1090; the peer started its 80s listener wait at
    # 1010 and guarded to 1090.3, past the deadline. The guard must yield in
    # the budget's last second, or the lane ends with no BREAK at all.
    if due(1088.0, 1090.0, 1000.0, 90.0, 1090.3):
        failures.append("a guard yielded before the budget's last second")
    if not due(1089.0, 1090.0, 1000.0, 90.0, 1090.3):
        failures.append("a peer guard that outlasts the driver's deadline "
                        "suppressed the stall's only BREAK")
    return failures


def check_interactive_completion_at_ceiling(driver) -> list[str]:
    """The real capture loop must not interrupt its own completion settle."""
    class FinishingUart(FakeUart):
        def __init__(self, workdir, workload, request_walk, timeout_count=None,
                     extra_summary=None):
            super().__init__(BOOT_FIRST, driver.DDB_PROMPT, at_prompt=False)
            self.done = workdir / "httpd.done"
            self.request = workdir / "httpd.request" if request_walk else None
            wait_summary = (() if timeout_count is None else (
                (241.0, b"virtio-blk wait: completions=42 total_ticks=7 max_ticks=1 "),
                (242.0, b"timeouts=" + str(timeout_count).encode("ascii") + b"\r\n"),
            ))
            if extra_summary is not None:
                wait_summary += (
                    (242.5, b"virtio-blk wait: completions=42 total_ticks=7 max_ticks=1 "
                     b"timeouts=" + str(extra_summary).encode("ascii") + b"\n"),
                )
            self.updates = iter((
                (80.0, BOOT_LAST),
                (160.0, b"persistent server: listener ready port=8080\n"),
                (160.0, b"persistent shell: uart blocked\n"),
                *wait_summary,
                (243.0, b"resources: pages=0\n"),
                (243.0, workload),
            ))
            self.update = next(self.updates)

        def read(self, size):
            elapsed = self.clock.monotonic() - 1000.0
            while self.update is not None and elapsed >= self.update[0]:
                self.pending += self.update[1]
                self.update = next(self.updates, None)
            chunk = super().read(size)
            if self.clock.monotonic() - 1000.0 >= 269.0 and not self.done.exists():
                self.done.touch()
                if self.request is not None:
                    self.request.write_text("fixture peer failure\n", encoding="ascii")
            return chunk

    failures = []
    for complete, request_walk in ((True, False), (False, False), (True, True)):
        with tempfile.TemporaryDirectory() as raw:
            workdir = pathlib.Path(raw)
            workload = b"workload: busy pair done\n" if complete else b""
            uart = FinishingUart(workdir, workload, request_walk)
            outcome = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444,
                            ash_only=False, interactive=True)
            if request_walk:
                if (len(outcome.breaks) != 1 or
                        "the host peer asked for a DDB walk" not in outcome.verdict):
                    failures.append(f"explicit peer failure lost its BREAK: {outcome.verdict!r}")
            elif complete:
                if (outcome.verdict or outcome.breaks or
                        not 269.5 <= outcome.elapsed < 270.0):
                    failures.append(f"completed capture was interrupted: {outcome.verdict!r}, "
                                    f"breaks={outcome.breaks!r}, elapsed={outcome.elapsed:g}")
            elif len(outcome.breaks) != 1 or "stopped at a DDB prompt" not in outcome.verdict:
                failures.append(f"incomplete capture lost its BREAK: {outcome.verdict!r}")
    for count, extra, delivered, answered, break_error in (
            (0, 1, True, True, ""), (1, 0, True, True, ""),
            (1, None, True, False, ""), (1, None, False, False, ""),
            (1, None, False, False, "QMP refused BREAK")):
        with tempfile.TemporaryDirectory() as raw:
            workdir = pathlib.Path(raw)
            uart = FinishingUart(workdir, b"workload: busy pair done\n", False, count, extra)
            # Force prompt and answer to span multiple physical reads.
            read = uart.read
            uart.read = lambda size: read(min(size, 4))
            uart.answers = answered
            prior_sched = ANSWERS[b"sched"]
            ANSWERS[b"sched"] += (
                b"ddb: virtio-blk timeouts=1 first avail=42 used=41 seen=41 status=15 "
                b"isr=0 used-at-reset=41 last avail=42 used=41 seen=41 status=15 isr=0 "
                b"used-at-reset=41\r\n")
            try:
                outcome = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444,
                                break_reaches_guest=delivered, break_failure=break_error,
                                break_delay=4.0, ash_only=False,
                                interactive=True, virtio_timeout_postmortem=True)
            finally:
                ANSWERS[b"sched"] = prior_sched
            capture = (workdir / "uart.log").read_bytes()
            if (outcome.verdict or len(outcome.breaks) != bool(count)
                    or b"ddb>" in capture
                    or f"timeouts={count}".encode("ascii") not in capture):
                failures.append(f"virtio postmortem changed the capture or verdict: "
                                f"{count=}, {delivered=}, {outcome.verdict!r}")
            if count and delivered:
                transcript = outcome.walk_log.read_bytes()
                snapshot = b"ddb: virtio-blk timeouts=1" in transcript
                if outcome.commands.count(b"sched") != 1 or snapshot != answered:
                    failures.append("virtio postmortem lost or invented the sched snapshot")
            elif outcome.walk_log.exists():
                failures.append("virtio postmortem invented a DDB reply")
            if (count and not answered and not break_error
                    and not 289.5 <= outcome.elapsed < 290.0):
                failures.append(f"virtio postmortem missed its bound: {outcome.elapsed:g}")
    return failures


def check_unanswered_break(driver) -> list[str]:
    """A BREAK that produces no prompt is the finding #509 could not name."""
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST + BOOT_LAST, driver.DDB_PROMPT,
                        at_prompt=False)
        result = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444,
                       break_reaches_guest=False)
        if not result.breaks:
            failures.append("no BREAK was asked for a guest that had stopped")
        if "it was not running" not in result.verdict:
            failures.append("a delivered BREAK that produced no prompt was not "
                            f"reported as the finding it is: {result.verdict!r}")
        if result.walk_log.exists():
            failures.append("a transcript was left for a walk that never "
                            "happened")
    return failures


def check_unreachable_monitor(driver) -> list[str]:
    """A monitor that cannot be reached names itself and takes nothing away.

    This is the branch that decides whether the diagnosis is safe to arm on
    every run: it must ADD to the lane's own timeout report, never replace it.
    """
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST + BOOT_LAST, driver.DDB_PROMPT,
                        at_prompt=False)
        result = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444,
                       break_failure="QMP on port 4444 was unreachable: refused")
        if "could not be asked" not in result.verdict:
            failures.append("an unreachable monitor said nothing: "
                            f"{result.verdict!r}")
        if "budget" not in result.verdict:
            failures.append("a failed BREAK replaced the lane's own timeout "
                            "diagnosis instead of adding to it")
    return failures


def check_talking_guest(driver) -> list[str]:
    """A guest still producing output at its deadline must not be broken into."""
    failures = []
    with tempfile.TemporaryDirectory() as raw:
        workdir = pathlib.Path(raw)
        uart = FakeUart(BOOT_FIRST, driver.DDB_PROMPT, at_prompt=False,
                        never_quiet=True)
        result = drive(driver, uart, workdir, timeout=90.0, qmp_port=4444)
        if result.breaks:
            failures.append("a guest that was still talking at its deadline was "
                            "stopped by its own diagnosis")
        if result.walk_log.exists():
            failures.append("a transcript was left for a guest that never "
                            "stopped")
        if "still sending" not in result.verdict:
            failures.append("a slow guest was not reported as slow: "
                            f"{result.verdict!r}")
    return failures


def check_partial_walk(driver) -> list[str]:
    """A debugger that stops answering partway still has to say how far it got."""
    failures = []
    whole = driver.postmortem_note(BOOT_FIRST + BOOT_LAST,
                                   len(driver.POSTMORTEM_COMMANDS), "walk.log")
    if "unanswered" in whole:
        failures.append("a complete walk was reported as incomplete")
    if "walk.log" not in whole:
        failures.append("a complete walk did not name its transcript")

    partial = driver.postmortem_note(BOOT_FIRST + BOOT_LAST, 2, "walk.log")
    if "unanswered" not in partial:
        failures.append("a walk that stopped partway was reported as complete")
    if str(len(driver.POSTMORTEM_COMMANDS) - 2) not in partial:
        failures.append("a partial walk did not count what went unanswered")

    none = driver.postmortem_note(BOOT_FIRST + BOOT_LAST, 0, None)
    if "no command was answered" not in none:
        failures.append("a prompt that answered nothing was reported as a walk")
    if "walk.log" in none or "transcript in" in none:
        failures.append("a run with no transcript file named one anyway")

    silent = driver.postmortem_note(b"", 0, None)
    if "(nothing at all)" not in silent:
        failures.append("a guest that said nothing before the prompt named no "
                        "last line")
    return failures


SETTINGS_FAILURE = (b"workload: settings wake FAILED: the reader is still asleep after the change to raw mode, so the change did not wake it\r\n")


def check_fixture_failure(driver) -> list[str]:
    failure_chunk = BOOT_FIRST + SETTINGS_FAILURE
    reader = b"workload: reader pid=27 state=2 wait=3 delivery=0\r\n"
    queue = b"workload: settings wake queued=1 pending=0 canonical=0\r\n"
    stage = b"workload: settings wake stage=reader-reblocked\r\n"

    class QueuedSettingsUart(FakeUart):
        def read(self, size):
            # Deliver the failure first, with its diagnostic rows still queued.
            return super().read(min(size, len(failure_chunk)))

    failures = []
    for prompt, answers, reaches, transport, delay in (
            (True, True, True, "", 0.0),
            (True, False, True, "", 3.0),
            (False, False, False, "", 0.0),
            (False, False, False, "monitor unavailable", 3.0)):
        with tempfile.TemporaryDirectory() as temporary:
            uart = QueuedSettingsUart(failure_chunk + reader + queue + stage,
                driver.DDB_PROMPT if prompt else None,
                at_prompt=False, answers=answers)
            result = drive(driver, uart, pathlib.Path(temporary), timeout=90.0,
                qmp_port=4444, break_reaches_guest=reaches,
                break_failure=transport, peer_settings=True, break_delay=delay)
            capture = (pathlib.Path(temporary) / "uart.log").read_bytes()
            if not capture.startswith(failure_chunk + reader + queue + stage):
                failures.append("fixture failure lost queued UART diagnostics")
            if len(result.breaks) != 1:
                failures.append("fixture failure did not request exactly one BREAK")
            if not result.verdict.startswith(
                    "FAIL kernel UART driver: " + SETTINGS_FAILURE.decode().strip()):
                failures.append("postmortem replaced the original fixture failure")
            if result.elapsed > driver.postmortem_budget(90.0) + 0.2:
                failures.append("fixture failure waited for the capture timeout or extended its walk budget")
            if answers and result.commands != list(driver.POSTMORTEM_COMMANDS):
                failures.append("fixture failure did not complete the read-only walk")
            if answers and not result.walk_log.exists():
                failures.append("fixture failure left no DDB transcript")
            if transport and transport not in result.verdict:
                failures.append("failed BREAK lost its transport diagnosis")
    with tempfile.TemporaryDirectory() as temporary:
        uart = FakeUart(BOOT_FIRST + SETTINGS_FAILURE, driver.DDB_PROMPT)
        result = drive(driver, uart, pathlib.Path(temporary), timeout=90.0,
                       qmp_port=4444, peer_settings=True)
        if result.breaks or result.commands != list(driver.POSTMORTEM_COMMANDS):
            failures.append("an existing prompt received another BREAK or lost its walk")
    with tempfile.TemporaryDirectory() as temporary:
        uart = FakeUart(BOOT_FIRST + SETTINGS_FAILURE)
        result = drive(driver, uart, pathlib.Path(temporary), timeout=90.0,
                       peer_settings=True)
        if result.breaks or "no BREAK path configured" not in result.verdict:
            failures.append("a missing QMP transport was hidden or used")
    for output in (SETTINGS_FAILURE[:-2], b"echo " + SETTINGS_FAILURE,
                   b"peer-settings: " + SETTINGS_FAILURE):
        with tempfile.TemporaryDirectory() as temporary:
            uart = FakeUart(BOOT_FIRST + output)
            result = drive(driver, uart, pathlib.Path(temporary), timeout=90.0,
                           qmp_port=4444, peer_settings=True)
            if result.breaks and result.elapsed < 70.0:
                failures.append("a partial or echoed failure requested an early BREAK")
    return failures


class FakeQmp:
    """QEMU's monitor, far enough to answer one chardev-send-break."""

    def __init__(self, refuse=False, greet=True, event_first=False):
        self.refuse = refuse
        self.event_first = event_first
        self.greet = greet
        self.breaks = []
        self.listener = socket.socket()
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.listener.settimeout(10.0)
        self.port = self.listener.getsockname()[1]
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.listener.close()
        self.thread.join(timeout=5.0)

    def _serve(self):
        try:
            connection, _ = self.listener.accept()
        except OSError:
            return
        with connection:
            stream = connection.makefile("rwb", buffering=0)
            if not self.greet:
                return
            stream.write(b'{"QMP": {"version": {}, "capabilities": []}}\n')
            while True:
                try:
                    line = stream.readline()
                except OSError:
                    return
                if not line:
                    return
                request = json.loads(line)
                if request.get("execute") == "chardev-send-break":
                    if self.refuse:
                        stream.write(b'{"error": {"class": "DeviceNotFound"}}\n')
                        continue
                    self.breaks.append(request["arguments"]["id"])
                    if self.event_first:
                        stream.write(b'{"timestamp": {"seconds": 1, '
                                     b'"microseconds": 0}, "event": "RESUME"}\n')
                stream.write(b'{"return": {}}\n')


def free_port() -> int:
    """A port with nothing behind it, for the unreachable case."""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def check_qmp_wire(driver) -> list[str]:
    """The BREAK request itself, against a monitor that speaks QMP.

    The in-process cases prove WHEN the driver asks. This proves the asking is
    a `chardev-send-break` a QEMU monitor accepts, and that every way it can go
    wrong comes back as a sentence rather than an exception -- the whole point
    being that a diagnosis must never replace the failure it was called to
    explain.
    """
    failures = []
    with FakeQmp() as qmp:
        problem = driver.send_serial_break(qmp.port, driver.QMP_CHARDEV, 5.0)
    if problem:
        failures.append(f"a monitor that accepts the break reported {problem!r}")
    if qmp.breaks != [driver.QMP_CHARDEV]:
        failures.append(f"the monitor was asked for {qmp.breaks!r} rather than "
                        f"one break on {driver.QMP_CHARDEV!r}")

    # #871 repro run 2: QEMU's RESUME event arrived between the BREAK and its
    # reply, and the driver took the event for a refusal.
    with FakeQmp(event_first=True) as qmp:
        problem = driver.send_serial_break(qmp.port, driver.QMP_CHARDEV, 5.0)
    if problem:
        failures.append("an event before the reply was taken as the reply: "
                        f"{problem!r}")

    with FakeQmp(refuse=True) as qmp:
        problem = driver.send_serial_break(qmp.port, driver.QMP_CHARDEV, 5.0)
    if "refused" not in problem:
        failures.append(f"a refused break was not reported as one: {problem!r}")

    with FakeQmp(greet=False) as qmp:
        problem = driver.send_serial_break(qmp.port, driver.QMP_CHARDEV, 5.0)
    if "no greeting" not in problem:
        failures.append("a monitor that accepted a connection and said nothing "
                        f"was not distinguished: {problem!r}")

    problem = driver.send_serial_break(free_port(), driver.QMP_CHARDEV, 1.0)
    if "unreachable" not in problem:
        failures.append(f"an unreachable monitor was not named: {problem!r}")

    # #51: `info tlb` of the AMD64 boot lane is one reply line of 88 KiB, and
    # the helper took its first 64 KiB for no reply.
    listing = "x" * 200000
    stream = io.BytesIO(json.dumps({"return": listing}).encode() + b"\r\n")
    if qmp_wire.qmp_reply(stream).get("return") != listing:
        failures.append("a reply longer than one read was not read whole")
    return failures


def check_read_only(driver) -> list[str]:
    """The walk against the DDB inventory, which is the surface it drives.

    The cases above read the command list out of the driver, so they cannot say
    anything about what is IN that list -- they would agree with any list at
    all. This is the half that can: the inventory says which commands the
    dispatcher really has, which take arguments the walk does not supply, and
    which are test-only. What it protects is the property the walk is for. A
    stalled guest is evidence, and `continue` spends it.

    The chardev the BREAK names is checked here for the same reason: it is the
    other end of a pairing nothing else holds together.
    """
    failures = []
    inventory = json.loads(
        (REPO_ROOT / "kernel" / "DDB_COMMANDS.json").read_text(encoding="ascii"))
    usage = {entry["name"]: entry["usage"] for entry in inventory["public"]}
    hidden = {entry["name"] for entry in inventory["hidden"]}
    for raw in driver.POSTMORTEM_COMMANDS:
        command = raw.decode("ascii")
        name = command.split()[0]
        if command != name and command not in ("bt cpu 0", "bt cpu 1",
                                                  "bt cpu 2", "bt cpu 3"):
            failures.append(f"unsupported stall command arguments: {command}")
        if name in hidden:
            failures.append(f"{name} is a hidden test-only command, not a "
                            "read-only view of a stalled guest")
            continue
        if name not in usage:
            failures.append(f"{name} is not a command the debugger dispatches")
            continue
        # The walk sends a bare command and nothing else, so anything with a
        # required argument would be answered with a usage line at best.
        #
        # Bracketed groups are removed whole rather than word by word. An
        # optional argument can contain a space -- `bt [PID|cpu N]` is one
        # choice, not an optional `[PID|cpu` and a required `N]` -- and
        # splitting on spaces first read that as a command the walk could not
        # call. GitHub issue #505 is what found it.
        required = re.sub(r"\[[^\]]*\]", " ", usage[name]).split()[1:]
        if required:
            failures.append(f"{name} requires {' '.join(required)}, which the "
                            "walk sends no way to supply")
    # The BREAK names a chardev, and the lane names the same one when it starts
    # QEMU. Nothing else connects the two, and a mismatch is invisible until a
    # stall -- the one moment nobody is watching.
    for lane in sorted((REPO_ROOT / "scripts").glob("run_kernel_*.sh")):
        text = lane.read_text()
        if "--qmp-port" not in text:
            continue
        named = re.findall(r"-chardev \"socket,id=([A-Za-z0-9_]+)", text)
        if driver.QMP_CHARDEV not in named:
            failures.append(f"{lane.name} asks the driver for a BREAK but gives "
                            f"QEMU {named or 'no'} chardev, not "
                            f"{driver.QMP_CHARDEV!r}")
    if b"continue" in driver.POSTMORTEM_COMMANDS:
        failures.append("the walk resumes the guest, destroying the state the "
                        "next question would have asked about")
    return failures


CHECKS = (
    ("walk", check_walk),
    ("ordinary-output", check_ordinary_output),
    ("silence-break", check_silence_break),
    ("planned-httpd-idle", check_planned_httpd_idle),
    ("unanswered-break", check_unanswered_break),
    ("unreachable-monitor", check_unreachable_monitor),
    ("talking-guest", check_talking_guest),
    ("partial-walk", check_partial_walk),
    ("fixture-failure", check_fixture_failure),
    ("qmp-wire", check_qmp_wire),
    ("read-only", check_read_only),
)


# GitHub issue #526: a control asserts the number of scenarios it ran.
def console_before_break(driver):
    for fails in (False, True):
        with tempfile.TemporaryDirectory() as temporary:
            snapshots = []
            uart = FakeUart(BOOT_LAST, prompt=b"ddb> ", at_prompt=False)
            result = drive(driver, uart, pathlib.Path(temporary), timeout=90,
                           qmp_port=1, console_snapshots=snapshots, console_failure=fails)
            if snapshots != ["before-break"]:
                return ["console snapshot missing, repeated, or after DDB changed the queues"]
            if not result.verdict or not result.breaks or "artifact directory" in result.verdict:
                return ["console capture hid the original stall or prevented BREAK"]
    return []


CHECKS += (("console-before-break", console_before_break),)


def rpi5_early_failure(driver):
    """GitHub issue #869: the RPi5 runner failing before a readiness marker.

    The runner writes the request file and waits; with no QMP the driver must
    take the SWD snapshot first, then a pyserial BREAK, then the full walk
    (the wait graph included), all inside the postmortem budget.
    """
    failures = []
    with tempfile.TemporaryDirectory() as temporary:
        snapshots = []
        uart = FakeUart(BOOT_FIRST, prompt=driver.DDB_PROMPT, at_prompt=False)
        budget = 180.0  # the RPi5 runner's own --timeout
        result = drive(driver, uart, pathlib.Path(temporary), timeout=budget,
                       ash_only=False, serial_break=True, swd_snapshots=snapshots,
                       request_reason="kernel never reached the userspace-fixture "
                                      "readiness marker")
        if snapshots != [("before-break", 0)]:
            failures.append(f"SWD snapshot missing, repeated or after the BREAK: {snapshots!r}")
        if uart.uart_breaks != 1 or result.breaks:
            failures.append(f"expected one pyserial BREAK and no QMP one, got "
                            f"{uart.uart_breaks} and {result.breaks!r}")
        if result.commands != list(driver.POSTMORTEM_COMMANDS):
            failures.append(f"the walk sent {result.commands!r}")
        if b"wait" not in result.commands:
            failures.append("the walk did not ask for the wait graph")
        if "readiness marker" not in result.verdict:
            failures.append(f"the verdict lost the runner's reason: {result.verdict!r}")
        if result.elapsed > driver.postmortem_budget(budget) + 1:
            failures.append(f"the postmortem took {result.elapsed:.1f}s, over its "
                            "budget")
    return failures


CHECKS += (("rpi5-early-failure", rpi5_early_failure),)


def rpi5_swd_parse(driver):
    """The SWD snapshot's reading of a real OpenOCD transcript (2026-10-20)."""
    import rpi5_swd_snapshot
    text = ("swd: cpu=0 pc=0x000000000020a954 cpsr=0x80000345\n"
            "swd: cpu=1 pc=0x000000000020a954 cpsr=0x800003c5\n"
            "swd: cpu=2 halt-error=timed out\n"
            "swd: ticks reader=0 values=0x3b0 0x0 0x3af 0x1\n")
    lines = rpi5_swd_snapshot.parse(text, [(0x20a880, "kernel_idle_loop")])
    wanted = [
        "console: cpu cpu=0 pc=0x20a954 symbol=kernel_idle_loop+0xd4 cpsr=0x80000345 "
        "el=1 daif=0xd irq_masked=False ticks=944",
        "console: cpu cpu=1 pc=0x20a954 symbol=kernel_idle_loop+0xd4 cpsr=0x800003c5 "
        "el=1 daif=0xf irq_masked=True ticks=4294968239",
        "console: unavailable cpu=2 halt-error=timed out",
    ]
    return [] if lines == wanted else [f"parsed {lines!r}"]


def check_progress_ceiling(driver) -> list[str]:
    """GitHub issue #1554: load slows a guest, so the capture is bounded by
    progress and output volume, not by a fixed time ceiling.

    A guest that keeps talking ran past the old 270 s ceiling under allcheck
    load and was killed while still answering. With --ceiling 0 it must keep
    the capture open past 270 s and end only at the --max-bytes cap; a guest
    that goes silent must still end at the no-progress budget. The same
    talking guest under the old --ceiling 270 must end at 270 s, which is what
    shows the first case is not vacuous."""
    failures = []

    class SecondUart(FakeUart):
        # One read per second rather than per 0.1 s: the cases span several
        # minutes of the fake clock, and the member's CPU budget counts loops.
        READ_TIMEOUT = 1.0

    def run(uart, extra):
        with tempfile.TemporaryDirectory() as raw:
            return drive(driver, uart, pathlib.Path(raw), timeout=90.0,
                         extra_args=extra)

    talking = SecondUart(BOOT_FIRST, None, never_quiet=True)
    slow = run(talking, ["--ceiling", "0", "--max-bytes", "8000"])
    if slow.elapsed <= 270.0:
        failures.append(f"a talking guest was ended at {slow.elapsed:.1f}s, "
                        "inside the old fixed ceiling")
    if "runaway guest" not in slow.verdict:
        failures.append("an endless talker was not ended by the byte cap: "
                        f"{slow.verdict!r}")

    old = run(SecondUart(BOOT_FIRST, None, never_quiet=True),
              ["--ceiling", "270", "--max-bytes", "8000"])
    if not 269.0 <= old.elapsed <= 272.0 or "ceiling 270s reached" not in old.verdict:
        failures.append("the planted fixed ceiling did not end the talking "
                        f"guest at 270s ({old.elapsed:.1f}s, {old.verdict!r}); "
                        "the case above would prove nothing")

    silent = run(SecondUart(BOOT_FIRST + BOOT_LAST, None),
                 ["--ceiling", "0", "--max-bytes", "8000"])
    if not 89.0 <= silent.elapsed <= 92.0:
        failures.append("a silent guest was not ended at its no-progress "
                        f"budget ({silent.elapsed:.1f}s)")
    if "runaway" in silent.verdict or not silent.verdict:
        failures.append(f"a silent guest got the wrong verdict: {silent.verdict!r}")
    return failures


CHECKS += (
    ("progress-ceiling", check_progress_ceiling),
    ("rpi5-swd-parse", rpi5_swd_parse),
    ("interactive-completion-at-ceiling", check_interactive_completion_at_ceiling),
)

CASES = CaseCount()


def main() -> int:
    driver = load_driver()
    failures = []
    # Sequential on purpose. Each case swaps the driver's `serial`, `time` and
    # break sender, which are module globals; running two side by side would be
    # sharing one driver between two scripts. It costs nothing now that no case
    # waits for a clock.
    for name, check in CHECKS:
        CASES.note()
        for failure in check(driver):
            failures.append(f"{name}: {failure}")
    for failure in failures:
        print(f"ERROR\tddb-postmortem: {failure}")
    if failures:
        print("FAIL ddb-postmortem: an ordinary lane does not answer a "
              "debugger prompt correctly")
        return 1
    report_pass(
        "ddb-postmortem",
        "a debugger prompt fires the read-only walk in order, ends the "
        "lane with what it found, ordinary output fires nothing, every "
        "command in it is a read-only view the debugger answers with no "
        "argument, and a guest that stops without reaching the debugger "
        "has a BREAK asked for on its behalf while one still talking "
        "does not; a complete settings-wake failure requests one bounded "
        "walk and retains its original reason; a completed HTTPd capture "
        "can finish its drain without BREAK while incomplete and explicit "
        "failure cases still request one; a completed nonzero virtio timeout "
        "requests sched and keeps the snapshot and its deadline separate",
        cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
