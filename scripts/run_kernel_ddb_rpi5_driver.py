#!/usr/bin/env python3
"""Exercise guarded-fault recovery through a real RPi5 UART BREAK.

Every exit path, including the give-ups, reports the timeline: when the BREAK
was sent, when DDB first prompted, when it said it was continuing, when the
resume command went out, and when its echo came back, each against the one
budget the whole session shares.

That is here because the failure it reports says one word about two different
things. `RPi5 workload did not resume after DDB continue` is reached only when
`ddb: continuing` was already in the capture, so the question is whether the
shell echo was slow or whether it never happened -- whether the budget ran out
mid-round-trip, or the resume command was written into a UART that had just
resumed and was dropped. Those need opposite repairs, and the timeline
separates them: `continuing` late in the budget is the first, `continuing`
early with a long silent wait after it is the second.

The budget was measured rather than assumed. Seven consecutive lane runs on
2026-09-05 all reported the same timeline to a tenth of a second --
`continuing=1.4s resume-echoed=1.6s` of a 20s budget -- so a failure at this
step is roughly eighteen seconds of silence, not a round trip that ran late.
Lengthening the deadline, which is what GitHub issue #509 needed for a QEMU
stall, would therefore not repair this one.

So the resume command is RETRIED instead of written once. A healthy round trip
is 0.2s; a command that draws no echo within RESUME_RETRY_SECONDS is sent
again, bounded by the same budget. That costs a passing run nothing, and it
makes the give-up mean what it says: after several commands and no echo, the
workload really did not resume. `run_kernel_ddb_rpi5_software_driver.py`, the
sibling that drives the same recovery from a software breakpoint and has not
been reported flaky, already requires a shell prompt in the capture before it
types at the resumed shell; this one types on `ddb: continuing` alone.

The rate was NOT reproduced: 0 failures in 7 runs on 2026-09-05, against 2 in
4 on 2026-09-04. A clean 7 happens 13% of the time if the real rate is 1 in
4, and 70% of the time if it is 1 in 20, so the old rate is ruled out and a
low one is not. This retry is therefore not a verified repair of that
intermittent. What IS established is that the deadline is not the cause, and
that a single un-retried write had no recovery path at all.
"""

import argparse
import subprocess
import re
from pathlib import Path
import time

import serial
from await_timing import AwaitTiming
from ddb_qemu_checks import HUNG_CORE, hung_core_problems
from typed_marker import typed_marker
from uart_break import hold_break

# The milestones, in the order the session reaches them.
MILESTONES = ("wake-sent", "wake-acked", "break-sent", "first-prompt",
              "continuing", "resume-sent", "resume-echoed", "hang-armed",
              "hang-break-sent", "hang-prompt", "hang-continuing")

# A response is useful pacing, but not required: the DDB peer-console
# fixture is armed after this wake. The retained events, rather than a
# prompt's timing, establish the newline-before-BREAK order.
# The event sequence below, not terminal output, proves input preceded BREAK.
WAKE_RESPONSE_SECONDS = 3.0

# Keep the existing read-only postmortem when there was no response, then
# perform the same guarded-fault, inspection and resume checks as usual.
SILENT_POSTMORTEM_COMMANDS = (b"oops\n", b"intr\n", b"bt\n", b"sched\n",
                              b"current\n", b"ps\n", b"stacks\n",
                              b"events\n")


def wake_preceded_break(text: str) -> bool:
    """A newline UART-wake event and the BREAK event were both retained.

    Each CPU has its own ring and its own sequence numbers. Since GitHub
    issue #830 the UART interrupt goes to every online core, so the two
    events may sit in different rings, where sequence numbers do not order
    them; the driver's own pacing (BREAK only after the wake's visible
    response) orders them then. In one ring the sequence must agree."""
    wakes: dict[str, list[int]] = {}
    breaks: dict[str, list[int]] = {}
    for seq, cpu, event, value in re.findall(
        r"^ddb: event seq=(\d+) cpu=(\d+) id=(0x[0-9a-f]+) "
        r"a=(0x[0-9a-f]+) ", text.replace("\r", ""), re.MULTILINE
    ):
        if int(event, 16) == 0x0201 and int(value, 16) == 0x0A:
            wakes.setdefault(cpu, []).append(int(seq))
        elif int(event, 16) == 0x0101:
            breaks.setdefault(cpu, []).append(int(seq))
    if not wakes or not breaks:
        return False
    return all(min(wakes[cpu]) < min(breaks[cpu])
               for cpu in wakes if cpu in breaks)


def entry_cpu(text: str) -> int:
    """The core that entered DDB, from its `ddb: break` line (#830)."""
    found = re.search(r"^ddb: break seq=\d+ cpu=(\d+) ",
                      text.replace("\r", ""), re.MULTILINE)
    return int(found.group(1)) if found else 0


# GitHub issue #957: the hung-core BREAK on hardware. After the shell has
# resumed, HUNG_CORE is armed (uart_irq_hang_request, written through
# OpenOCD) to spin with interrupts masked at its next interrupt for
# UART_IRQ_HANG_SECONDS (8 s), and a second BREAK is sent. The QEMU DDB lane
# proves this against QEMU's single-security GIC; GIC-400 with security
# extensions shifts non-secure priorities, so only this lane proves that the
# pseudo-NMI SGI (#920) reaches a masked core on the board. The second
# session must enter on another core and complete its world stop including
# HUNG_CORE (ddb_qemu_checks.hung_core_problems, shared with QEMU).
HUNG_CORE_ARM_SETTLE_SECONDS = 0.5
HUNG_CORE_BUDGET_SECONDS = 30.0


def hung_core_break(uart, log, received: bytearray, elf: str, timeline) -> None:
    """Arm HUNG_CORE, send the second BREAK, and continue its session."""
    subprocess.run([str(Path(__file__).with_name("rpi5_set_kernel_byte.sh")),
                    elf, "uart_irq_hang_request", str(HUNG_CORE + 1)],
                   check=True, timeout=30)
    timeline.mark("hang-armed")
    # The armed core spins at its next interrupt: a tick.
    time.sleep(HUNG_CORE_ARM_SETTLE_SECONDS)
    offset = len(received)
    hold_break(uart)
    timeline.mark("hang-break-sent")
    deadline = time.monotonic() + HUNG_CORE_BUDGET_SECONDS
    continue_sent = False
    # fixed-deadline: RPi5 board DDB answer window after boot, not slowed by host load (#1966)
    while time.monotonic() < deadline:
        chunk = uart.read(4096)
        if chunk:
            received.extend(chunk)
            log.write(chunk)
            log.flush()
        after = bytes(received[offset:])
        if b"inspection refused\n" in after:
            return
        if b"ddb> " in after and not continue_sent:
            uart.write(b"continue\n")
            uart.flush()
            continue_sent = True
            timeline.mark("hang-prompt")
        if continue_sent and b"ddb: continuing\n" in after:
            timeline.mark("hang-continuing")
            return
    raise timeline.bail("RPi5 hung-core BREAK: no DDB session completed "
                        "within its budget")


# How long a resume command may draw no echo before it is sent again. A
# healthy round trip is 0.2s, so this is generous by an order of magnitude and
# still leaves the 20s budget room for several attempts.
RESUME_RETRY_SECONDS = 2.0


class Timeline:
    """When each milestone happened, in seconds since the session started."""

    def __init__(self, budget: float, timing_path=None) -> None:
        self.budget = budget
        self.started = time.monotonic()
        self.at: dict[str, float] = {}
        self.resume_attempts = 0
        self.timing = (AwaitTiming(
            timing_path, self.started, budget, [], [], label="kernel/rpi5 ddb",
            origin="DDB session start", milestones=("wake-acked", "first-prompt",
                                                     "continuing", "resume-echoed"))
            if timing_path else None)

    def mark(self, name: str) -> None:
        now = time.monotonic()
        self.at.setdefault(name, now - self.started)
        if self.timing is not None:
            self.timing.record(name, True, now)

    def finish(self) -> None:
        if self.timing is not None:
            self.timing.finish(time.monotonic())

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        self.finish()

    def elapsed(self) -> float:
        return time.monotonic() - self.started

    def render(self) -> str:
        parts = [
            f"{name}={self.at[name]:.1f}s" if name in self.at
            else f"{name}=never"
            for name in MILESTONES
        ]
        return (f"timeline: {' '.join(parts)} "
                f"resume-attempts={self.resume_attempts} "
                f"(elapsed {self.elapsed():.1f}s of {self.budget:.1f}s)")

    def bail(self, message: str) -> SystemExit:
        self.finish()
        return SystemExit(f"{message}\n{self.render()}")


def resumed(normalized: bytes) -> bool:
    """Has the shell run a command since DDB said it was continuing?

    The proof is the command's OUTPUT on a line of its own, after the
    continuing line. It used to be `/ # ddb-resume-ok`, a prompt immediately
    followed by the output -- which held only while the newline that wakes
    the shell was still unconsumed when the BREAK landed. Now that the wake
    is acknowledged first (GitHub issue #519), the shell has already answered
    that newline, so the first command after the resume produces its output
    with no prompt in front of it. The command was running fine; the marker
    was describing a side effect of the race it now avoids.

    Anchored after `ddb: continuing` so nothing earlier in the capture can
    satisfy it. Ash can echo the input command, and a peer-CPU line can
    split that echo so a fragment lands on a line of its own; the command is
    therefore typed as `echo ddb-re''sume-ok` (scripts/typed_marker.py, #857),
    so no fragment of the echo is the output line.

    With or without a prompt in front of it, then. Which one appears is that
    same race -- whether the shell answered the waking newline before the
    BREAK -- and it moved again in #609, when wait4 began to run on a peer
    and the shell's scheduling around the break changed: four-core RPi5
    printed `/ # ddb-resume-ok` nine times while this refused all of them.
    Either form proves the command ran; only the absence of the output
    proves it did not.
    """
    continuing = normalized.find(b"ddb: continuing\n")
    if continuing < 0:
        return False
    tail = normalized[continuing:].replace(b"\x1b[6n", b"")
    return any(line.removeprefix(b"~ # ").removeprefix(b"/ # ").removeprefix(b" # ") == b"ddb-resume-ok"
               for line in tail.splitlines())


def validate_capture(received: bytes, prompt_count: int, timeline: Timeline,
                     hung_core: bool = False) -> None:
    """Validate live and archived UART captures with the same predicates.

    `hung_core` also requires the second, hung-core session (#957)."""
    text = received.decode("ascii", errors="replace").replace("\r", "")
    if "oops: fail-stop" in text:
        raise timeline.bail(
            "RPi5 DDB did not resume after guarded fault "
            "(entered fail-stop crash console)"
        )
    if prompt_count == 0:
        raise timeline.bail("RPi5 DDB did not answer the UART BREAK")
    if prompt_count < 2:
        raise timeline.bail(
            "RPi5 DDB did not return to a prompt after guarded fault")
    if "ddb: xk fault address=0x0000000800000000" not in text:
        raise timeline.bail("RPi5 DDB guarded fault was not reported")
    entered = entry_cpu(text)
    if f"ddb: world-stop complete mask=0x{0xF & ~(1 << entered):016x}" not in text:
        raise timeline.bail(
            "RPi5 DDB did not stop and acknowledge all online peers")
    if "ddb: events cpu=0 count=" not in text:
        raise timeline.bail(
            "RPi5 DDB post-fault inspection command did not complete")
    if not re.search(
        r"^ddb: bt source=cpu cpu=[0-9]+ pid=[0-9]+ "
        r"stack=0x[0-9a-f]+\.\.0x[0-9a-f]+$",
        text.replace("\r", ""),
        re.MULTILINE,
    ):
        raise timeline.bail("RPi5 DDB did not capture a CPU backtrace root")
    if not re.search(
        r"^ddb: bt frame=0 pc=0x[0-9a-f]+ "
        r"boundary=(exception|user|assembly|assembly-bridge)$",
        text.replace("\r", ""),
        re.MULTILINE,
    ):
        raise timeline.bail(
            "RPi5 DDB did not report the interrupted PC boundary")
    if not wake_preceded_break(text):
        raise timeline.bail(
            "RPi5 DDB did not retain a newline UART-wake event before BREAK")
    if "id=0x0000000000000101" not in text:
        raise timeline.bail(
            "RPi5 DDB did not retain the platform UART BREAK event")
    if "damaged=0 overwritten=0" not in text:
        raise timeline.bail(
            "RPi5 DDB diagnostic ring reported damaged/overwritten data")
    # GitHub issue #505: the board's own peer, backtraced from the root it
    # published entering the world-stop pen. QEMU proves the decision; only
    # this lane proves that a real second core, stopped by a real SGI, has a
    # frame the walker can follow.
    peer = 0 if entered == 1 else 1
    if re.search(rf"^ddb: bt source=stopped cpu={peer} pid=\d+ "
                 r"stack=0x[0-9a-f]+\.\.0x[0-9a-f]+$", text,
                 re.MULTILINE) is None:
        raise timeline.bail("RPi5 DDB did not backtrace the stopped peer")

    # GitHub issue #529. The synthetic topology is a QEMU control; what only
    # this lane can say is that the derivation runs on the board's own
    # snapshot and decodes it the same way -- same header, same trailer, no
    # platform-specific numbers. GitHub issue #1095: GEM's lock-free RX
    # look cleans and invalidates the descriptor line, so frame-pending is
    # yes or no on the board too, never unknown.
    if re.search(r"^ddb: wait current=\d+ state=[a-z-]+ reason=[a-z-]+"
                 r"( queued=\d+( low-water=\d+)?|"
                 r" frame-pending=(yes|no) "
                 r"connection-pending=(yes|no|unknown))? awaited=[01]$",
                 text, re.MULTILINE) is None:
        raise timeline.bail("RPi5 DDB did not render the wait header")
    if re.search(r"^ddb: wait edges=\d+ blocked=\d+ unknown=\d+ "
                 r"truncated=[01]$", text, re.MULTILINE) is None:
        raise timeline.bail("RPi5 DDB did not render the wait summary")
    # GitHub issue #881: the hold starts once PID 1 is parked in its
    # no-deadline signal wait, or after five seconds regardless. A worker
    # respawned every second kept init in its post-reap sleep for the whole
    # lane and only the fallback let the hold begin; require the parked wait
    # so a respawn loop fails here instead of hiding behind the fallback.
    if re.search(r"^ddb: wait pid=1 state=blocked waits-for event=signal$",
                 text, re.MULTILINE) is None:
        raise timeline.bail(
            "RPi5 DDB found PID 1 outside its signal wait: a child init "
            "keeps reaping and respawning held it in its post-reap sleep")
    if "ddb: continuing\n" not in text:
        raise timeline.bail(
            "RPi5 DDB did not continue after post-fault inspection")
    # GitHub issue #531. The queue was live when the BREAK landed -- this
    # lane's fault is triggered from the resumed shell, long after
    # kernel_log_tx_activate() -- so the resume must put it back. Nothing
    # else on this lane can see it: the boot's own `console: tx spin`
    # measurement is printed before the shell, so a console left spinning
    # from here costs 78.9 us/byte for the rest of the run and fails
    # nothing.
    if "ddb: console tx=queued\n" not in text:
        raise timeline.bail(
            "RPi5 DDB did not restore the console transmit queue on continue")
    probe = re.search(r"^ddb: console lock probe phase=2 release=([123]) entry-held=(yes|no)$",
                      text, re.MULTILINE)
    if probe is None or not (probe[1] == "2" or probe[2] == "yes"):
        raise timeline.bail("RPi5 BREAK was not observed during a held console guard")
    if not resumed(bytes(received).replace(b"\r", b"")):
        raise timeline.bail(
            f"RPi5 workload did not resume after DDB continue: "
            f"{timeline.resume_attempts} resume command(s) went out and no "
            "echo came back")
    if hung_core:
        problems = hung_core_problems(text)
        if problems:
            raise timeline.bail("RPi5 " + "; ".join(problems))


def main() -> int:
    parser = argparse.ArgumentParser()
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--port")
    source.add_argument("--validate-log", type=Path)
    parser.add_argument("--log")
    parser.add_argument("--elf")
    parser.add_argument("--timeout", type=float, default=20.0)
    args = parser.parse_args()

    timeline = Timeline(args.timeout,
                        args.log + ".await-timing.jsonl" if args.port and args.log else None)
    if args.validate_log is not None:
        received = args.validate_log.read_bytes()
        validate_capture(received, received.count(b"ddb> "), timeline,
                         hung_core=True)
        print("PASS ddb-rpi5 capture validation: archived UART log")
        return 0
    if args.log is None:
        parser.error("--log is required with --port")
    deadline = time.monotonic() + args.timeout
    received = bytearray()
    prompt_count = 0
    resume_command_sent = False
    last_resume_write = 0.0
    commands = (b"xkfault\n", b"events\n", b"bt\n", b"bt cpu 1\n",
                b"bt cpu 0\n", b"wait\n", b"continue\n")
    with timeline, serial.Serial(args.port, 115200, timeout=0.25) as uart, open(
        args.log, "ab"
    ) as log:
        # Generate one newline UART-wake. A visible response can pace BREAK,
        # before arming the finite console hold. Always verify
        # the retained IRQ-event order before accepting this exercise.
        uart.reset_input_buffer()
        uart.write(b"\n")
        uart.flush()
        timeline.mark("wake-sent")
        ack_deadline = min(time.monotonic() + WAKE_RESPONSE_SECONDS, deadline)
        # fixed-deadline: RPi5 board wake answer window after boot, not slowed by host load (#1966)
        while time.monotonic() < ack_deadline:
            chunk = uart.read(4096)
            if chunk:
                received.extend(chunk)
                log.write(chunk)
                log.flush()
                timeline.mark("wake-acked")
                break
        if "wake-acked" not in timeline.at:
            commands = SILENT_POSTMORTEM_COMMANDS + commands
        if args.elf is not None:
            subprocess.run([str(Path(__file__).with_name("rpi5_set_kernel_byte.sh")),
                            args.elf, "kernel_ddb_console_hold_armed", "1"],
                           check=True, timeout=20)
        # fixed-deadline: RPi5 board console hold window after boot, not slowed by host load (#1966)
        while (b"console lock probe: held for UART BREAK\n" not in received
               and time.monotonic() < deadline):
            chunk = uart.read(4096)
            received.extend(chunk)
            log.write(chunk)
            log.flush()
        if b"console lock probe: held for UART BREAK\n" not in received:
            raise timeline.bail("peer did not confirm its held console guard")
        hold_break(uart)
        timeline.mark("break-sent")
        # fixed-deadline: RPi5 board DDB session window after boot, not slowed by host load (#1966)
        while time.monotonic() < deadline:
            # The read is what paces this loop, at its 0.25s timeout. An
            # empty read must NOT skip the rest of the body: silence after
            # the resume command is exactly the state the retry below exists
            # for, and a `continue` here would mean the retry could only fire
            # while the shell was already talking.
            chunk = uart.read(4096)
            if chunk:
                received.extend(chunk)
                log.write(chunk)
                log.flush()

            # Evaluated every iteration, not only when a chunk just arrived.
            # The acknowledgement read above can pull the debugger banner in
            # alongside the byte it was waiting for, and gating this on a
            # NEW chunk then leaves a prompt sitting unanswered in a buffer
            # while the session waits for output that has already been sent.
            found = received.count(b"ddb> ")
            if found:
                timeline.mark("first-prompt")
            while prompt_count < found:
                if prompt_count < len(commands):
                    uart.write(commands[prompt_count])
                    uart.flush()
                prompt_count += 1

            normalized = bytes(received).replace(b"\r", b"")
            if resumed(normalized):
                timeline.mark("resume-echoed")
                break
            if b"ddb: continuing\n" in received:
                timeline.mark("continuing")
                # First write, then a resend for as long as no echo comes
                # back. A write into a UART that has only just resumed has no
                # other recovery path, and a resend is indistinguishable from
                # the first command to the shell.
                if (not resume_command_sent
                        or time.monotonic() - last_resume_write
                        >= RESUME_RETRY_SECONDS):
                    uart.write(b"echo " + typed_marker(b"ddb-resume-ok") + b"\n")
                    uart.flush()
                    last_resume_write = time.monotonic()
                    timeline.resume_attempts += 1
                    timeline.mark("resume-sent")
                    resume_command_sent = True

        # The pty controls pass no ELF and so cannot arm a core.
        if args.elf is not None and resumed(bytes(received).replace(b"\r", b"")):
            hung_core_break(uart, log, received, args.elf, timeline)

    validate_capture(received, prompt_count, timeline,
                     hung_core=args.elf is not None)
    timeline.finish()
    print("PASS kernel/rpi5 ddb: guarded fault recovered, inspected, and "
          "resumed" + ("; hung-core BREAK stopped the masked cpu"
                       if args.elf is not None else ""))
    print(timeline.render())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
