#!/usr/bin/env python3
"""Capture a kernel UART and drive the shared BusyBox ash smoke scenario."""

import argparse
import difflib
import re
from pathlib import Path
import socket
import sys
import time

import serial
from await_timing import AwaitTiming
from qmp_wire import qmp_reply
from uart_break import hold_break
from validate_kernel_dmesg_timestamps import VIRTIO_WAIT

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "kernel/tests/common"))
from terminal_driver import TerminalScenario

# The init-managed HTTPd and interactive shell start independently after the
# finite sysinit action. HTTP integration may begin at the listener marker;
# terminal integration additionally waits for ash to block on UART.
LIFECYCLE_CHECKPOINTS = (
    ("listen", lambda output, httpd_sent, httpd_ready:
        b"persistent server: listener ready port=8080" in output),
    ("shell-ready", lambda output, httpd_sent, httpd_ready: httpd_ready),
)


def diagnose_lifecycle(output: bytes, httpd_sent: bool,
                       httpd_ready: bool) -> str:
    # Walk in order and stop at the first incomplete checkpoint, rather than
    # scanning the whole list for any completed one: a later checkpoint can
    # complete out of sequence relative to an earlier gap (e.g. exec-commit's
    # own print suppressed while everything downstream of the exec it still
    # performs -- listen, parent-resumed -- goes on to complete normally),
    # and reporting that later one as "last completed" would describe a
    # boundary that hasn't really been reached in order yet.
    last_completed = None
    next_expected = None
    for name, check in LIFECYCLE_CHECKPOINTS:
        if check(output, httpd_sent, httpd_ready):
            last_completed = name
        else:
            next_expected = name
            break
    if last_completed is None:
        return ("no lifecycle checkpoint completed yet, next expected "
                f"'{LIFECYCLE_CHECKPOINTS[0][0]}'")
    if next_expected is None:
        return f"all lifecycle checkpoints completed through '{last_completed}'"
    return (f"last completed checkpoint '{last_completed}', "
            f"next expected '{next_expected}'")


def shell_prompt_ready(output: bytes, setup: str) -> bool:
    """Wait for the line editor's query after its latest complete prompt."""
    clean = bytes(output).replace(setup.encode("ascii"), b"")
    prompt = max(clean.rfind(b"/ # "), clean.rfind(b" # "))
    return prompt >= 0 and clean.rfind(b"\x1b[6n") > prompt


def shell_prompt_count(output: bytes, setup: str) -> int:
    """The prompts after the setup line, which each let one command go.

    The prompt before it is the shell's own. It is the same text once the
    shell can read its directory (GitHub issue #1170).
    """
    line = setup.encode("ascii")
    return bytes(output).partition(line)[2].replace(line, b"").count(b"/ # ")


# GitHub issue #948: the terminal-read rows, QEMU only. Their lines belong to
# each platform's signal_terminal view, not to the shared ash transcript.
TERMINAL_READ_PROBE = "/bin/signal-terminal"
TERMINAL_READ_SKIP = "/bin/signal-terminal-skip"
# A user write: the terminal may end it with CR LF, so no newline here.
TERMINAL_READ_RAN = b"signal-terminal: handler ran"

# GitHub issues #1957, #2099: what /bin/ppoll-probe asks for, each time it
# waits with a timeout, and how it is answered: a line for a wait for input,
# and ^S and then ^Q, some ticks apart, for a wait for room to write. The
# requests are not in the transcript: how many there are is the probe's affair.
PPOLL_LINE_REQUEST = "ppoll-probe: type a line"
PPOLL_STOP_REQUEST = "ppoll-probe: stop and start the output"
PPOLL_STOP_SECONDS = 0.05


def ash_command_results(transcript, commands, setup):
    """Remove exact command echoes, including terminal line wrapping."""
    lines = []
    for line in transcript:
        while line.startswith("/ # ") or line.startswith(" # "):
            line = line[4:] if line.startswith("/ # ") else line[3:]
        if line.startswith("signal-terminal: "):
            continue
        if line in (PPOLL_LINE_REQUEST, PPOLL_STOP_REQUEST):
            continue
        if line:
            lines.append(line)
    command_index = 0
    result = []
    index = 0
    while index < len(lines):
        echoes = {setup, "/bin/termios"}
        if command_index < len(commands):
            echoes.add(commands[command_index])
        joined = lines[index]
        end = index + 1
        while joined not in echoes and any(cmd.startswith(joined) for cmd in echoes):
            if end == len(lines):
                break
            joined += lines[end]
            end += 1
        if joined in echoes:
            if command_index < len(commands) and joined == commands[command_index]:
                command_index += 1
            index = end
            continue
        line = lines[index]
        # ps's TIME is real CPU time since #1309, so a slow debug kernel can
        # show 0:01 for a shell: a row's time is not part of the transcript.
        line = re.sub(r"^( +[0-9]+ 0 +)[0-9]+:[0-5][0-9]( )", r"\g<1>0:00\2", line)
        # ps's own PID changes when a preceding probe forks. Its positive
        # PID is dynamic; keep the uid and command fields exact.
        if re.fullmatch(r" +[1-9][0-9]* 0 +0:00 ps", line):
            line = "    <pid> 0         0:00 ps"
        result.append(line)
        index += 1
    return result


def workload_ready(output: bytes, marker: str | None) -> bool:
    """Whether a caller-requested workload boundary has been observed."""
    return marker is None or marker.encode("ascii") in output


# GitHub issue #900: /bin/core-read is reaped on its own schedule (64 bounded
# read passes, independent of the console writer). On RPi5 init's reap line
# for it landed inside the echo of '/bin/peer-settings' three runs in a row
# once a timing shift moved it past the writer's final reports.
CORE_READ_REAPED = b'image="/bin/core-read" '


def peer_command_ready(output: bytes, stop_marker: str) -> bool:
    """Wait for the writer's final reports, and for init's reap of the
    asynchronous /bin/core-read, before testing a whole echo line."""
    return (stop_marker.encode("ascii") in output and
            b"syscall: no unimplemented number reached\n" in output and
            CORE_READ_REAPED in output and
            output.find(b"\n", output.rfind(CORE_READ_REAPED)) >= 0)


def interactive_capture_complete(output: bytes, httpd_ready: bool,
                                 httpd_done: bool, workload_seen: bool,
                                 stop_marker: str) -> bool:
    """Whether every independently requested interactive boundary is done."""
    return (httpd_ready and httpd_done and workload_seen and
            stop_marker.encode("ascii") in output)


# Below this, a capture that timed out was merely slow rather than stopped.
SILENCE_SECONDS = 2.0


def silence_note(quiet_for: float, timeout: float, output: bytes) -> str:
    """Why a capture that hit its deadline stopped, in the failure's own words.

    Two different failures wear the same timeout, and the distinction is the
    whole diagnosis: a guest still talking when the budget ran out is slow,
    and one that went quiet stopped. Reporting only what a downstream check
    was waiting for reads as a protocol fault -- see GitHub issue #509, where
    it cost a day.
    """
    last_line = next(
        (line for line in reversed(
            output.decode("utf-8", errors="replace")
            .replace("\r", "").splitlines()) if line.strip()),
        "(nothing at all)")
    if quiet_for >= SILENCE_SECONDS:
        return (f"; the guest then sent nothing for {quiet_for:.1f}s of its "
                f"{timeout:.0f}s budget -- it stopped rather than ran late -- "
                f"and its last line was {last_line!r}")
    return (f"; the guest was still sending when its {timeout:.0f}s budget "
            f"ran out, last line {last_line!r}")


# GitHub issue #511. An ordinary lane's guest is never supposed to reach the
# debugger, so a `ddb> ` in its capture is a stall that has already answered
# most of the questions somebody is about to ask -- the snapshot is taken and
# the prompt is reading the same UART this driver already owns. Until now the
# lane read that prompt as ordinary output and sat there until its budget ran
# out, and on 2026-09-07 a multicore exec assertion produced exactly that: a
# capture whose last line was `ddb>` and a timeout in place of a diagnosis.
#
# This is the prompt trigger, not the silence trigger that was reverted. The
# difference is what makes it reliable: a prompt PROVES the debugger is live
# and its UART receive path is usable, so there is nothing to arm early, no
# BREAK to deliver, and no quiet stretch of ordinary boot to mistake for a
# stall.
DDB_PROMPT = b"ddb> "

# The walk, and it deliberately differs from the DDB lane's own list -- that
# one exercises every command, and this one answers a stall.
#
#   oops     the break's sequence, cpu, elr and sp_el0.
#   intr     esr/far and whether the entry was an irq or a brk. An assertion
#            arrives as brk, which is the 2026-09-07 case.
#   bt       where the debugger CPU stopped.
#   bt cpu N every maintained CPU (four), including a peer stalled in a
#            syscall; cores 2 and 3 carry processes since #579.
#   sched    enabled/pending/current and the ready/running/blocked counts.
#   wait     the wait graph: which pid waits for which, and on what event.
#            #855's diagnosis turned on it (a shell blocked on uart-rx with
#            nothing queued), and only a hand-typed walk asked (#869).
#   current  the process the snapshot belongs to.
#   ps       what else existed, so `current` can be placed among them.
#   log      the retained kernel log, last: the lines the stall followed, and
#            a record a stopped writer still held shown in flight by sequence
#            (GitHub issue #613). At most 256 records, about two seconds of a
#            115200-baud UART, so it goes after everything shorter.
#
# Left out on purpose: `vm` and `fds`, which were asked during #509 and
# answered nothing; `regs`, thirty lines whose two interesting registers
# `oops` already prints; `trace` and `events`, bounded rings worth reading by
# hand rather than spending a stalled lane's budget on; `proc`, which needs a
# pid that `ps` and `current` have not been read yet to supply; and `help`.
# `xk`/`xp`/`xu`/`xkfault`/`bttest` are excluded as not read-only in intent,
# and `continue` because resuming a guest that stopped for a reason destroys
# the state the next question would have asked about.
POSTMORTEM_COMMANDS = (b"oops", b"intr", b"bt", b"bt cpu 0", b"bt cpu 1",
                       b"bt cpu 2", b"bt cpu 3",
                       b"sched", b"wait", b"current", b"ps",
                       b"stacks", b"events", b"log")

# What the walk may spend, granted on top of whatever remains of the capture
# budget rather than taken out of it: a stall found at second 89 of 90 still
# gets its answer, and a stall found at second 3 ends the lane in seconds
# instead of burning the other 87. Bounded, so a debugger that stops
# answering mid-walk cannot make the lane hang -- the deadline ends the loop
# and whatever did arrive is still reported.
#
# Derived from the capture budget rather than fixed, for the reason
# scripts/slowcheck_kernel_net_readiness.py exists: a flat sub-wait outlives the
# outer budget of every lane shorter than itself, and the branch that was
# supposed to speak then never runs. The ceiling is what a six-command walk
# over a 115200-baud UART needs several times over; the fraction is what keeps
# it inside a short budget.
POSTMORTEM_FRACTION = 0.25
POSTMORTEM_CEILING = 20.0


def postmortem_budget(timeout: float) -> float:
    return min(POSTMORTEM_CEILING, timeout * POSTMORTEM_FRACTION)


# GitHub issues #509 and #511. The walk above needs a prompt, and a guest that
# stops without reaching the debugger never prints one. #509's twenty-three
# captures all stopped at the same line with nothing after it, and its closing
# comment says plainly what was still missing: the two halves it could not tell
# apart -- a kernel stopped in a loop, and a kernel not running at all -- are
# distinguished by asking the debugger, and nothing asked.
#
# So the lane asks, and WHEN it asks is the whole design. A BREAK sent early is
# the trigger that was reverted in 3f86b75e: a quiet stretch of ordinary boot
# fires it, the debugger's receive path may not be up yet, and a lane that
# would have passed is stopped by its own diagnosis. This one fires only once
# the lane is already lost -- inside the last of the capture budget the walk
# itself would need, with the guest quiet for a quarter of that budget -- so
# there is no passing run left to spoil, and the debugger has had the whole
# boot to come up. Whatever it costs, it costs a run that was about to be
# reported as a timeout with nothing in it.
#
# The BREAK's job is only to PRODUCE a prompt. Everything after it is the walk
# above, unchanged, and a BREAK that produces no prompt is not a wasted attempt
# either: on a guest that was merely stopped in kernel code the debugger
# answers at once, so silence after a delivered BREAK says the guest was not
# running -- which is the half #509 could not name.
#
# Not a command-line option: this has to equal the `-chardev id=` the lane
# gives QEMU, and a flag would let the two drift apart while every run still
# looked fine -- the break would fail only at a stall, which is the one moment
# nobody is watching. scripts/check_kernel_ddb_postmortem_controls.py checks the lanes
# against this name instead.
QMP_CHARDEV = "debug_uart"

# Measured 2026-09-07: the longest gap between two UART lines in a healthy
# boot is 4.0s, the same to two decimal places across six consecutive samples,
# and it is a wait on the host peer rather than on guest CPU. A quarter of the
# capture budget is 22.5s at the lanes' default 90s and 60s at the 240s CI
# uses, so it clears that measurement several times over at every budget in
# use, while staying far below the 218s of silence this exists for.
STOPPED_FRACTION = 0.25


def settings_fixture_failure(output: bytes) -> str | None:
    """Only a complete kernel failure line requests an early postmortem."""
    prefix = b"workload: settings wake FAILED: "
    for line in output.replace(b"\r", b"").split(b"\n")[:-1]:
        if line.startswith(prefix):
            return line.decode("ascii", errors="replace")
    return None


def unimplemented_syscall_failure(output: bytes) -> str | None:
    """GitHub issue #665: the peer command gate waits for the kernel's
    'no unimplemented number reached' report. Its opposite never arrives
    later, so a complete 'unimplemented nr=' line ends the wait now instead
    of after a silent guest and a BREAK."""
    prefix = b"syscall: unimplemented nr="
    for line in output.replace(b"\r", b"").split(b"\n")[:-1]:
        if line.startswith(prefix):
            return ("peer command gate can never open: " +
                    line.decode("ascii", errors="replace") +
                    " (the kernel reached an unimplemented syscall)")
    return None


def peer_fixture_failure(output: bytes, peer_settings: bool,
                         peer_tty: bool) -> str | None:
    """A complete failure line that makes waiting for the peer fixtures futile."""
    if peer_settings:
        failure = settings_fixture_failure(output)
        if failure is not None:
            return failure
    if peer_settings or peer_tty:
        return unimplemented_syscall_failure(output)
    return None


# GitHub issue #1366: the host peer's guard defers the BREAK while its own
# bounded wait runs, but it cannot outlast this driver. The peer renews its
# guard only on UART bytes, so a wait it STARTS after the guest's last byte
# ends a full no-progress budget after that start -- later than this driver's
# deadline, which counts from the byte itself. The 40ca854f fd-context stall
# (#876) was exactly that: the guard ran 0.3s past the deadline, no BREAK was
# sent, and the capture held no CPU or process state. Within the last
# GUARD_LAST_SECONDS of the budget the lane is lost whatever the peer is
# doing, so the guard yields; the walk then gets its own budget, as above.
GUARD_LAST_SECONDS = 1.0


def postmortem_break_due(now: float, deadline: float, last_chunk_at: float,
                         timeout: float, peer_guard_until: float) -> bool:
    guard_yields_at = min(peer_guard_until, deadline - GUARD_LAST_SECONDS)
    return (now >= deadline - postmortem_budget(timeout) and
            now >= guard_yields_at and
            now - last_chunk_at >= timeout * STOPPED_FRACTION)


def send_serial_break(port: int, chardev: str, budget: float) -> str:
    """Ask QEMU for a real serial BREAK; return what went wrong, or "".

    Every failure is returned rather than raised. This runs inside a lane that
    has already failed, and a diagnosis that replaces the real failure with its
    own is worse than no diagnosis: the capture, the silence note and the
    lifecycle report all still have to come out.
    """
    deadline = time.monotonic() + budget
    try:
        with socket.create_connection(("127.0.0.1", port), budget) as qmp:
            qmp.settimeout(max(0.5, deadline - time.monotonic()))
            stream = qmp.makefile("rwb", buffering=0)
            greeting = stream.readline()
            if b"QMP" not in greeting:
                return ("QMP produced no greeting, so QEMU is still starting "
                        f"or has already exited (first line {greeting[:80]!r})")
            stream.write(b'{"execute":"qmp_capabilities"}\n')
            if "return" not in qmp_reply(stream):
                return "QMP capability negotiation failed"
            stream.write(b'{"execute":"chardev-send-break","arguments":'
                         b'{"id":"' + chardev.encode("ascii") + b'"}}\n')
            reply = qmp_reply(stream)
            if "return" not in reply:
                return f"QMP refused the serial BREAK: {str(reply)[:160]!r}"
    except OSError as error:
        return f"QMP on port {port} was unreachable: {error}"
    return ""


def send_uart_break(connection) -> str:
    """Hold the UART line in BREAK (GitHub issue #869); return what went wrong.

    The Debug Probe's CDC ACM port forwards a line break to the RPi5 UART, the
    same entry scripts/run_kernel_ddb_rpi5_driver.py proves on every run.
    """
    try:
        hold_break(connection)
    except Exception as error:  # A failed diagnosis must not replace the verdict.
        return f"the UART refused the BREAK: {error}"
    return ""


def postmortem_note(before: bytes, answered: int, log_path, *,
                    fixture_requested: bool = False) -> str:
    """What a lane that stopped at a debugger prompt should say instead of a timeout."""
    last_line = next(
        (line for line in reversed(
            before.decode("utf-8", errors="replace")
            .replace("\r", "").splitlines()) if line.strip()),
        "(nothing at all)")
    walked = ", ".join(name.decode("ascii")
                       for name in POSTMORTEM_COMMANDS[:answered])
    if answered == 0:
        walked = ("no command was answered -- the prompt appeared and the "
                  "debugger then went quiet")
    elif answered < len(POSTMORTEM_COMMANDS):
        walked = (f"{walked} (the walk stopped there; "
                  f"{len(POSTMORTEM_COMMANDS) - answered} command(s) went "
                  "unanswered)")
    where = f"; transcript in {log_path}" if log_path else ""
    cause = ("the fixture failure requested this diagnostic stop." if fixture_requested
             else "this lane never expects one, so it is a stall, not a session.")
    return (f"the guest stopped at a DDB prompt after {last_line!r} -- {cause} "
            f"Walked: {walked}{where}")


PEER_SETTINGS_READING = (
    b"workload: settings wake reader waiting in a canonical read on the "
    b"secondary cpu\n")
PEER_SETTINGS_DONE = (
    b"workload: settings change woke the blocked peer reader, which read "
    b"its queued bytes in order\n")


def peer_settings_shell_ready(output: bytes, setup: str) -> bool:
    """A probe result precedes ash's prompt; wait for its fresh input boundary."""
    at = output.rfind(PEER_SETTINGS_DONE)
    return (at >= 0 and shell_prompt_ready(
        output[at + len(PEER_SETTINGS_DONE):], setup))


def validate_peer_command_echo(text: str, typed: bytes, sent: bool,
                               unsent_context: str, silence: str) -> None:
    expected_line = typed.decode("ascii")
    if not sent:
        raise RuntimeError(
            f"the requested command {expected_line!r} was not sent; "
            + unsent_context + silence)
    echoed = any(
        line.removeprefix("/ # ").removeprefix(" # ") == expected_line
        for line in text.splitlines())
    if not echoed:
        raise RuntimeError(
            f"the echo of {expected_line!r} was not the typed text on a "
            "line of its own: characters missing or delayed (GitHub "
            "issue #657)" + silence)


def write_uart_line(connection, line: bytes) -> None:
    # The kernel UART ISR currently drains one byte per interrupt. Pace the
    # synthetic console like typed input so a command longer than a 16-byte
    # hardware FIFO cannot lose its trailing newline in one host-side burst.
    for byte in line + b"\n":
        connection.write(bytes((byte,)))
        time.sleep(0.01)


def capture_virtio_timeout(connection, request_break, budget: float,
                           log_path: str) -> None:
    """Read the retained device snapshot without extending the UART verdict."""
    deadline = time.monotonic() + budget
    transcript = bytearray()
    prompts = 0
    try:
        detail = request_break(min(5.0, budget))
        # fixed-deadline: postmortem snapshot bounded so it cannot extend the UART verdict (#1966)
        while not detail and time.monotonic() < deadline:
            transcript.extend(connection.read(4096))
            seen = transcript.count(DDB_PROMPT)
            if not prompts and seen:
                write_uart_line(connection, b"sched")
            prompts = seen
            if prompts > 1:
                break
        if not detail:
            if not prompts:
                detail = "no DDB prompt after BREAK"
            elif prompts == 1:
                detail = "incomplete DDB sched reply"
            elif b"ddb: virtio-blk timeouts=" not in transcript:
                detail = "no timeout snapshot in the DDB reply"
    except OSError as error:
        detail = str(error)
    try:
        if transcript:
            with Path(log_path).open("xb") as capture:
                capture.write(transcript)
    except OSError as error:
        print(f"[kernel/uart] could not save the virtio DDB snapshot: {error}",
              flush=True)
    if detail:
        print(f"[kernel/uart] virtio DDB snapshot unavailable: {detail}", flush=True)


def capture_cap(started, ceiling):
    """The latest a progress renewal may move the capture deadline (#1554).

    A ceiling of 0 sets none: progress alone bounds the capture."""
    return started + ceiling if ceiling > 0 else float("inf")


# GitHub issue #1946: kernel/init/secondary_boot.tkb's verdict for a core
# whose own timer showed no tick in its bring-up wait.
SMP_NO_TICKS = b" idle but no ticks"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", required=True,
                        help="pyserial URL or UART device path")
    parser.add_argument("--log", required=True)
    parser.add_argument("--timing-log",
                        help="optional line-oriented UART receipt timeline")
    parser.add_argument("--baud", type=int, default=115200)
    # GitHub issue #620: --timeout is how long the guest may send nothing
    # before the capture is judged stopped, counted from its last output
    # rather than from the start, so a guest slowed by a loaded host is not
    # failed for being slow. --ceiling is the last resort against a host that
    # hangs outright; the default is three no-progress budgets.
    # GitHub issue #1554: --ceiling 0 drops the time ceiling, so a guest slowed
    # by host load is bounded by its own progress alone; --max-bytes then
    # bounds a runaway guest that keeps emitting without the stop marker, by
    # output volume, which host load does not change.
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--ceiling", type=float, default=None)
    parser.add_argument("--max-bytes", type=int, default=0)
    parser.add_argument("--stop-marker", default="resources: pages=0")
    # GitHub issue #448: the CPU-bound pair /etc/inittab starts runs
    # concurrently with this ash session and reports its verdict when both
    # halves have run their rounds side by side. The init-managed HTTPd
    # handshake finishes first, so without this the capture can end before
    # the workload has anything to say and its view fails on a line that
    # was only ever late.
    #
    # It no longer SEQUENCES anything. It used to hold the HTTPd command
    # back as well, because accept(2) waited for a connection inside the
    # kernel and stopped every other process while it did (issue #469);
    # with accept yielding, the two run concurrently and this is only a
    # "do not stop capturing yet".
    parser.add_argument("--workload-marker", default=None)
    parser.add_argument("--stdin", required=True)
    parser.add_argument("--expected", required=True)
    parser.add_argument("--payload-marker",
                        default="concurrency: parent progressed while child uart-blocked")
    parser.add_argument("--payload", default="irqtest")
    parser.add_argument("--ash-only", action="store_true")
    parser.add_argument("--validate-ash", action="store_true")
    # Where the DDB walk above goes when an ordinary lane's guest stops at a
    # debugger prompt. The walk itself is unconditional -- it costs nothing on
    # a lane that never sees a prompt -- and this only decides whether its
    # transcript also gets a file of its own beside the capture.
    parser.add_argument("--postmortem-log")
    parser.add_argument("--virtio-timeout-postmortem", action="store_true")
    # Without this the driver can still answer a prompt the guest reached on
    # its own; with it, it can also ask for one. Only the QEMU lanes have a
    # QMP monitor to ask through, which is why it is optional rather than
    # required.
    parser.add_argument("--qmp-port", type=int)
    # GitHub issue #869: the RPi5 lane has no QMP, but its Debug Probe UART
    # delivers a real BREAK through pyserial, the way the DDB lane enters.
    parser.add_argument("--serial-break", action="store_true")
    # GitHub issue #869: the console snapshot comes over SWD instead of the
    # QEMU GDB stub (scripts/rpi5_swd_snapshot.py).
    parser.add_argument("--console-swd", action="store_true")
    parser.add_argument("--console-elf")
    parser.add_argument("--console-log")
    # GitHub issue #1366: a lane that already opened QEMU's GDB stub
    # (-gdb tcp::PORT) names it here; QEMU refuses a second stub.
    parser.add_argument("--console-gdb-endpoint")
    parser.add_argument("--interactive-httpd-listener-file")
    parser.add_argument("--foreground-httpd-listener-file")
    parser.add_argument("--init-listener-file")
    parser.add_argument("--network-ready-file")
    parser.add_argument("--interactive-httpd-ready-file")
    parser.add_argument("--interactive-httpd-done-file")
    parser.add_argument("--httpd-peer-guard-file", dest="httpd_guard_file")
    # GitHub issue #593: a host-side step that failed with the guest still
    # talking asks for the DDB walk the silence watchdog would take.
    parser.add_argument("--postmortem-request-file")
    # GitHub issue #547: after the background server, run /bin/peer-tty in
    # the persistent shell and type it one line; the capture then also waits
    # for the kernel's verdict on that line.
    parser.add_argument("--peer-tty", action="store_true")
    # GitHub issue #635: after /bin/peer-tty, run /bin/peer-settings. Its
    # reader announces a canonical read on the secondary CPU; the three bytes
    # go out then, with no newline, and the kernel says when the reader is
    # asleep beside them. The capture waits for the kernel's verdict on
    # whether the terminal settings change woke that reader.
    parser.add_argument("--peer-settings", action="store_true")
    # GitHub issue #948: run /bin/signal-terminal's terminal-read rows. Only
    # QEMU lanes pass this: a stray byte on the board's physical UART line
    # would end the read with data, so the board runs
    # /bin/signal-terminal-skip in its place, and each platform's view
    # expects its own lines.
    parser.add_argument("--terminal-read-rows", action="store_true")
    args = parser.parse_args()

    console_captured = False

    def capture_console(phase):
        nonlocal console_captured
        if console_captured or not (args.console_elf and args.console_log and
                                    (args.qmp_port or args.console_swd)):
            return
        console_captured = True
        try:
            if args.console_swd:
                from rpi5_swd_snapshot import capture as capture_swd
                capture_swd(args.console_elf, args.console_log, phase)
            else:
                from capture_kernel_console import capture
                capture(args.qmp_port, args.console_elf, args.console_log, phase,
                        gdb_endpoint=args.console_gdb_endpoint)
        except Exception as error:
            # Even an unwritable artifact directory must not hide the stall
            # or prevent the existing bounded serial BREAK/DDB walk.
            print(f"[kernel/uart] console snapshot unavailable: {error}", flush=True)

    smp_stall_captured = False

    def capture_smp_stall():
        stall_log = Path(args.console_log).with_name("smp-stall-state.log")
        try:
            from capture_kernel_console import capture
            capture(args.qmp_port, args.console_elf, str(stall_log),
                    "smp-bringup-no-ticks", gdb_endpoint=args.console_gdb_endpoint)
        except Exception as error:  # A diagnostic must not replace the verdict.
            print(f"[kernel/uart] smp stall snapshot unavailable: {error}", flush=True)

    if args.virtio_timeout_postmortem and not (args.qmp_port and args.postmortem_log):
        parser.error("--virtio-timeout-postmortem requires --qmp-port and --postmortem-log")
    if args.qmp_port and args.serial_break:
        raise RuntimeError("--qmp-port and --serial-break are two BREAK paths; give one")
    can_break = bool(args.qmp_port or args.serial_break)

    def request_break(budget):
        if args.qmp_port:
            return send_serial_break(args.qmp_port, QMP_CHARDEV, budget)
        return send_uart_break(connection)

    interactive_httpd = args.interactive_httpd_ready_file is not None
    if interactive_httpd != (args.interactive_httpd_done_file is not None):
        raise RuntimeError("init-managed HTTPd ready/done files must be paired")
    if args.interactive_httpd_listener_file and not interactive_httpd:
        raise RuntimeError("init-managed HTTPd listener file requires ready/done files")
    if args.httpd_guard_file and not interactive_httpd:
        raise RuntimeError("HTTPd idle file requires ready/done files")
    httpd_ready_file = (Path(args.interactive_httpd_ready_file)
                        if interactive_httpd else None)
    httpd_listener_file = (Path(args.interactive_httpd_listener_file)
                           if args.interactive_httpd_listener_file else None)
    httpd_done_file = (Path(args.interactive_httpd_done_file)
                       if interactive_httpd else None)
    httpd_guard_file = (Path(args.httpd_guard_file)
                       if args.httpd_guard_file else None)
    if httpd_ready_file is not None:
        httpd_ready_file.unlink(missing_ok=True)
    if httpd_listener_file is not None:
        httpd_listener_file.unlink(missing_ok=True)
    foreground_listener_file = (
        Path(args.foreground_httpd_listener_file)
        if args.foreground_httpd_listener_file else None)
    foreground_listener_published = False
    if foreground_listener_file is not None:
        foreground_listener_file.unlink(missing_ok=True)
    init_listener_file = (Path(args.init_listener_file)
                          if args.init_listener_file else None)
    init_listener_published = False
    if init_listener_file is not None:
        init_listener_file.unlink(missing_ok=True)
    network_ready_file = (Path(args.network_ready_file)
                          if args.network_ready_file else None)
    network_ready_published = False
    if network_ready_file is not None:
        network_ready_file.unlink(missing_ok=True)
    # A transcript left by the PREVIOUS run reads exactly like this one's and
    # is not, the same trap the view runner's stale `.actual` files set (see
    # scripts/run_kernel_qemutest.sh). Its absence has to mean "this lane did
    # not stall".
    if args.postmortem_log:
        Path(args.postmortem_log).unlink(missing_ok=True)

    commands = [line.rstrip("\n") for line in open(args.stdin, encoding="ascii")
                if line.strip() and not line.startswith("#")]
    expected = [line.rstrip("\n") for line in open(args.expected, encoding="ascii")
                if line.strip() and not line.startswith("#")]
    if not commands:
        raise RuntimeError(f"empty ash input fixture: {args.stdin}")
    if not args.terminal_read_rows:
        commands = [TERMINAL_READ_SKIP if command == TERMINAL_READ_PROBE
                    else command for command in commands]
    if not expected:
        raise RuntimeError(f"empty ash expected fixture: {args.expected}")

    if args.ceiling is None:
        args.ceiling = 3 * args.timeout
    # Invalidate the preceding attempt before connecting (#1482). A refused
    # QEMU launch must not leave an old nonempty capture for view comparison.
    # Failed captures from this attempt are still kept once the UART opens.
    capture_paths = [Path(args.log), Path(args.log + ".normalized")]
    if args.timing_log:
        capture_paths.append(Path(args.timing_log))
    for path in capture_paths:
        path.unlink(missing_ok=True)
    # A failed connection must not leave the preceding run's capture arrival
    # looking like evidence from this attempt.
    try:
        Path(args.log + ".await-timing.jsonl").unlink(missing_ok=True)
    except OSError as error:
        print(f"RECORDED kernel/uart await timing cleanup unavailable: {error}", flush=True)
    connection_started = time.monotonic()
    deadline = connection_started + args.timeout
    connection_timing = AwaitTiming(
        args.log + ".connection-await.jsonl", connection_started, args.timeout,
        [], [], label="kernel/uart", origin="UART connection start",
        milestones=("UART connection",))
    connection = None
    last_error = None
    try:
        while time.monotonic() < deadline:
            try:
                connection = serial.serial_for_url(
                    args.port, baudrate=args.baud, timeout=0.1,
                    write_timeout=1.0)
                connection_timing.record("UART connection", True, time.monotonic())
                break
            except serial.SerialException as error:
                last_error = error
                time.sleep(0.1)
    finally:
        connection_timing.finish(time.monotonic())
    if connection is None:
        raise RuntimeError(f"could not open UART {args.port}: {last_error}")

    output = bytearray()
    postmortem_at = None
    postmortem_sent = 0
    break_asked = False
    break_failure = ""
    fixture_failure = None
    shell_step = 0
    shell_setup_sent = False
    # A tty makes BusyBox select its fancy prompt and column/color ls.
    # Fix only the transcript's presentation inside this shell; the shared
    # command fixture and every command result stay the same.
    shell_setup = "PS1='/ # '; alias /bin/ls='/bin/ls -1 --color=never'"
    payload_sent = False
    httpd_shell_probe_sent = False
    httpd_sent = False
    httpd_probe_sent = False
    httpd_ready = False
    terminal_scenario = TerminalScenario()
    peer_tty_sent = False
    peer_tty_line_sent = False
    peer_settings_sent = False
    peer_settings_bytes_sent = False
    ppoll_probe_byte_sent = False
    ppoll_pause_byte_sent = False
    ppoll_lines_sent = 0
    ppoll_stops_sent = 0
    terminal_read_byte_sent = False
    httpd_done_seen_at = None
    capture_started = time.monotonic()
    capture_marker = (b"busybox interactive shell exit: 0" if args.ash_only
                      else args.stop_marker.encode("ascii"))
    capture_await = "capture marker: " + capture_marker.decode("ascii")
    capture_timing = AwaitTiming(
        args.log + ".await-timing.jsonl", capture_started,
        args.ceiling if args.ceiling > 0 else args.timeout,
        [], [], label="kernel/uart",
        origin=f"capture ceiling (UART inactivity limit {args.timeout:g}s)",
        milestones=(capture_await,))
    last_chunk_at = capture_started
    runaway_bytes = None
    peer_guard_until = capture_started
    diagnostic_started_at = None
    timing_pending = bytearray()
    timing_capture = (open(args.timing_log, "w", encoding="ascii")
                      if args.timing_log else None)
    try:
        with open(args.log, "wb") as capture:
            while time.monotonic() < deadline:
                chunk = connection.read(4096)
                if chunk:
                    last_chunk_at = time.monotonic()
                    # GitHub issue #620: progress moves the deadline, up to
                    # the ceiling. Not once a BREAK or a DDB prompt has set
                    # the postmortem's own deadline: the walk is bounded by
                    # that, however much the debugger prints.
                    if not break_asked and postmortem_at is None:
                        deadline = max(deadline, min(
                            last_chunk_at + args.timeout,
                            capture_cap(capture_started, args.ceiling)))
                    output.extend(chunk)
                    if args.max_bytes and len(output) > args.max_bytes:
                        runaway_bytes = len(output)
                    if capture_marker in output:
                        capture_timing.record(capture_await, True, last_chunk_at)
                    capture.write(chunk)
                    capture.flush()
                    # GitHub issue #1946: a secondary that took no tick in
                    # its bring-up wait stays silent for seconds after the
                    # verdict line, so every CPU's PC, DAIF and timer
                    # registers taken now say whether it sat in wfi with
                    # its comparator armed or spun with IRQs masked.
                    if (not smp_stall_captured and SMP_NO_TICKS in output
                            and args.qmp_port and args.console_elf
                            and args.console_log):
                        smp_stall_captured = True
                        capture_smp_stall()
                    if runaway_bytes is not None:
                        deadline = last_chunk_at
                        break
                    if timing_capture is not None:
                        timing_pending.extend(chunk)
                        while b"\n" in timing_pending:
                            line, _, remainder = timing_pending.partition(b"\n")
                            timing_pending = bytearray(remainder)
                            elapsed = time.monotonic() - capture_started
                            text_line = line.decode(
                                "ascii", errors="replace").replace("\r", "")
                            timing_capture.write(f"{elapsed:9.3f}\t{text_line}\n")
                            timing_capture.flush()

                # The lane is inside the last of its budget and the guest
                # has stopped talking: it will be reported as a timeout in a
                # few seconds whatever happens now, so this is the moment to
                # spend on asking the debugger rather than on waiting.
                # The host peer deliberately leaves HTTPd idle for 31s and
                # then drives requests whose individual retry windows last
                # up to 10s. Its bounded monotonic expiry keeps a BREAK from
                # interrupting that work; a stalled peer eventually lets the
                # expiry pass so DDB can still inspect the guest.
                if httpd_guard_file is not None and httpd_guard_file.exists():
                    try:
                        peer_guard_until = max(
                            peer_guard_until,
                            float(httpd_guard_file.read_text(encoding="ascii")))
                    except (OSError, ValueError):
                        pass
                if ((args.peer_settings or args.peer_tty) and
                        fixture_failure is None):
                    fixture_failure = peer_fixture_failure(
                        bytes(output), args.peer_settings, args.peer_tty)
                    if fixture_failure is not None and not break_asked:
                        # This fixture has definitively failed. Unlike a quiet
                        # boot or planned HTTP idle, no passing run is left to
                        # spoil. Count the BREAK request inside the walk budget.
                        budget = postmortem_budget(args.timeout)
                        deadline = time.monotonic() + budget
                        if DDB_PROMPT not in output:
                            if not can_break:
                                raise RuntimeError(fixture_failure +
                                    "; DDB walk unavailable: no BREAK path configured")
                            break_asked = True
                            print("[kernel/uart] fixture failed; asking for a "
                                  "serial BREAK: " + fixture_failure, flush=True)
                            capture_console("before-break")
                            # Collection has its own outside bound. Preserve
                            # the DDB walk's budget after that stopped snapshot.
                            deadline = time.monotonic() + budget
                            break_failure = request_break(min(5.0, budget))

                if (can_break and not break_asked and
                        postmortem_at is None and
                        args.postmortem_request_file and
                        Path(args.postmortem_request_file).exists()):
                    break_asked = True
                    print("[kernel/uart] the host peer asked for a postmortem ("
                          + Path(args.postmortem_request_file).read_text(
                              encoding="ascii", errors="replace").strip()
                          + "); asking for a serial BREAK", flush=True)
                    capture_console("before-break")
                    break_failure = request_break(5.0)
                    deadline = (time.monotonic()
                                + postmortem_budget(args.timeout))
                # Before any of the scenario logic below, because from here
                # on the far end is the debugger and not the shell: a lane
                # that kept typing `ls /bin` at a `ddb>` prompt would bury
                # the one transcript worth keeping.
                prompts = output.count(DDB_PROMPT)
                if prompts:
                    if postmortem_at is None:
                        capture_console("already-ddb")
                        postmortem_at = output.index(DDB_PROMPT)
                        if fixture_failure is None:
                            deadline = max(
                                deadline,
                                time.monotonic()
                                + postmortem_budget(args.timeout))
                        print("[kernel/uart] guest stopped at a DDB prompt; "
                              "walking "
                              + " ".join(name.decode("ascii")
                                         for name in POSTMORTEM_COMMANDS),
                              flush=True)
                    while (postmortem_sent < prompts and
                           postmortem_sent < len(POSTMORTEM_COMMANDS)):
                        write_uart_line(
                            connection, POSTMORTEM_COMMANDS[postmortem_sent])
                        postmortem_sent += 1
                    # One prompt per command plus the one that opened the
                    # walk: the last command has been answered.
                    if prompts > len(POSTMORTEM_COMMANDS):
                        break
                    continue

                if fixture_failure is not None:
                    continue

                # BusyBox's termios-enabled line editor asks where the
                # cursor is (ESC[6n) after each prompt. It is deliberately
                # not answered: the editor does not wait for the reply, so a
                # reply reaches whatever reads the UART next -- a running
                # command, which echoed it, or the next command line, which
                # took its tail as typed text (GitHub issue #644). The
                # query is removed from the transcript instead.
                prompt_count = shell_prompt_count(output, shell_setup)
                if args.peer_tty and terminal_scenario.started:
                    # The foreground terminal probe adds one shell prompt.
                    prompt_count -= 1
                prompt_ready = shell_prompt_ready(output, shell_setup)
                if (shell_step == 0 and
                        prompt_ready and
                        b"interactive shell: uart blocked\n" in output):
                    if not shell_setup_sent:
                        connection.write((shell_setup + "\n").encode("ascii"))
                        shell_setup_sent = True
                    elif prompt_count > 0:
                        if args.peer_tty and not terminal_scenario.started:
                            terminal_scenario.launch(connection, output)
                        elif not args.peer_tty or terminal_scenario.done:
                            connection.write((commands[0] + "\n").encode("ascii"))
                            shell_step = 1
                elif (shell_step > 0 and shell_step < len(commands) and
                      prompt_ready and
                      prompt_count >= shell_step + 1):
                    connection.write(
                        (commands[shell_step] + "\n").encode("ascii"))
                    shell_step += 1

                if (not payload_sent and
                        args.payload_marker.encode("ascii") in output):
                    connection.write((args.payload + "\n").encode("ascii"))
                    payload_sent = True

                # GitHub issue #9: /bin/ppoll-probe's child waits in ppoll on
                # the terminal while its parent stays runnable. Its byte goes
                # out only once the kernel says that ppoll blocked. A kernel
                # that retried it in EL1 never says so, and the probe then
                # waits for a byte this driver never sends.
                if (not ppoll_probe_byte_sent and
                        b"ppoll: stdin wait blocked beside a runnable process\n"
                        in output):
                    write_uart_line(connection, b"")
                    ppoll_probe_byte_sent = True

                if output.count(PPOLL_LINE_REQUEST.encode("ascii")) > ppoll_lines_sent:
                    write_uart_line(connection, b"")
                    ppoll_lines_sent += 1
                if output.count(PPOLL_STOP_REQUEST.encode("ascii")) > ppoll_stops_sent:
                    connection.write(b"\x13")
                    time.sleep(PPOLL_STOP_SECONDS)
                    connection.write(b"\x11")
                    ppoll_stops_sent += 1

                # GitHub issue #870: the probe's second child calls
                # ppoll(0, NULL), pause(). Its parent sends SIGTERM only after
                # reading the byte typed here, once the kernel says the pause
                # blocked.
                if (not ppoll_pause_byte_sent and
                        b"ppoll: pause blocked until a signal\n" in output):
                    write_uart_line(connection, b"")
                    ppoll_pause_byte_sent = True

                # GitHub issue #948: /bin/signal-terminal's SA_RESTART row
                # reads one byte. Its handler prints this line, so the byte
                # cannot arrive before the signal: the read either finds it
                # in the ring when the handler restarts it, or sleeps until
                # it comes. Either way only a restarted read returns it.
                if (args.terminal_read_rows and not terminal_read_byte_sent and
                        TERMINAL_READ_RAN in output):
                    write_uart_line(connection, b"")
                    terminal_read_byte_sent = True

                # The one init-managed service satisfies both readiness
                # consumers retained by the host runners. There is no second
                # HTTPd launched from the interactive shell.
                if (foreground_listener_file is not None
                        and not foreground_listener_published
                        and b"persistent server: listener ready port=8080\n"
                        in output):
                    foreground_listener_file.touch()
                    foreground_listener_published = True
                if (httpd_listener_file is not None
                        and b"persistent server: listener ready port=8080\n"
                        in output):
                    httpd_listener_file.touch()
                    httpd_sent = True

                if (init_listener_file is not None
                        and not init_listener_published
                        and b"linux socket: listener ready port=8080\n"
                        in output):
                    init_listener_file.touch()
                    init_listener_published = True

                if (network_ready_file is not None
                        and not network_ready_published
                        and b"virtio net: link ready " in output):
                    network_ready_file.touch()
                    network_ready_published = True

                workload_seen = workload_ready(output, args.workload_marker)
                if (interactive_httpd and httpd_sent and not httpd_ready and
                        b"persistent shell: uart blocked\n" in output):
                    httpd_ready_file.touch()
                    httpd_ready = True

                # GitHub issue #547: a terminal reader on the secondary CPU.
                # The shell runs it in the foreground and waits for it, so it
                # is the terminal's only reader. Its line goes out only once
                # the kernel says it is reading; typed earlier, it would sit
                # in the ring, which proves less.
                # Wait through the stop marker AND its final kernel reports:
                # an echo begun after the last record can still be split by
                # the completion reports. The kernel
                # refuses a reader that registers before that writer's view.
                # Run termios before the main workload exits. BusyBox init
                # restores sane terminal settings when respawning a child,
                # which would otherwise overwrite the probe's attributes.
                terminal_scenario.step(connection, output)
                # GitHub issue #635: /bin/peer-settings goes first. It needs
                # the same quiet terminal, but not a held peer console: on the
                # board the DDB half keeps /bin/peer-tty from exiting until it
                # has run, so anything typed after peer-tty waits for that.
                if (args.peer_settings and terminal_scenario.done and
                        httpd_ready and
                        peer_command_ready(output, args.stop_marker) and
                        not peer_settings_sent):
                    write_uart_line(connection, b"/bin/peer-settings")
                    peer_settings_sent = True
                settings_finished = (not args.peer_settings or
                                     peer_settings_shell_ready(output, shell_setup))
                if (args.peer_tty and terminal_scenario.done and httpd_ready and
                        settings_finished and
                        peer_command_ready(output, args.stop_marker) and not peer_tty_sent):
                    # The full path: ash in this BusyBox looks a bare name
                    # up as an applet first and reports it not found.
                    write_uart_line(connection, b"/bin/peer-tty")
                    peer_tty_sent = True
                if (peer_tty_sent and not peer_tty_line_sent and
                        b"workload: peer tty reading the terminal on the "
                        b"secondary cpu\n" in output):
                    write_uart_line(connection, b"peer-tty-line-ok")
                    peer_tty_line_sent = True
                peer_tty_done = (
                    not args.peer_tty or
                    b"workload: peer tty read its 17-byte line" in output)
                if (peer_settings_sent and not peer_settings_bytes_sent and
                        PEER_SETTINGS_READING in output):
                    # No newline: in canonical mode these are queued but not
                    # readable, which is the state the reader must sleep in.
                    for byte in b"abc":
                        connection.write(bytes((byte,)))
                        time.sleep(0.01)
                    peer_settings_bytes_sent = True
                if peer_settings_sent and (
                        b"peer-settings: " in output and
                        fixture_failure is None):
                    raise RuntimeError(
                        "the terminal settings change did not wake the "
                        "reader asleep in a canonical read on the secondary "
                        "cpu (GitHub issue #635): "
                        + output.decode("utf-8", errors="replace")
                        .replace("\r", "").splitlines()[-1])
                peer_tty_done = peer_tty_done and settings_finished

                # A complete capture still keeps its brief drain interval.
                # With every requested boundary seen, silence in that interval
                # is expected, even near the unchanged capture ceiling.
                if not break_asked and peer_tty_done and interactive_capture_complete(
                        output, httpd_ready,
                        httpd_done_file is not None and httpd_done_file.exists(),
                        workload_seen, args.stop_marker):
                    if httpd_done_seen_at is None:
                        httpd_done_seen_at = time.monotonic()
                    elif time.monotonic() - httpd_done_seen_at >= 0.5:
                        if args.virtio_timeout_postmortem:
                            # Honor the validator's first summary. Capture only
                            # a complete wire line, before closing the live UART.
                            wait = VIRTIO_WAIT.search(output)
                            if (wait is not None and wait[4].lstrip(b"0") and
                                    output[wait.end():].startswith((b"\r\n", b"\n"))):
                                diagnostic_started_at = time.monotonic()
                                capture_virtio_timeout(connection, request_break,
                                                       postmortem_budget(args.timeout),
                                                       args.postmortem_log)
                        break
                elif (can_break and not break_asked and
                        postmortem_at is None and
                        postmortem_break_due(
                            time.monotonic(), deadline, last_chunk_at,
                            args.timeout, peer_guard_until)):
                    break_asked = True
                    print("[kernel/uart] guest silent for "
                          f"{time.monotonic() - last_chunk_at:.0f}s with its "
                          "budget nearly gone; asking for a serial BREAK",
                          flush=True)
                    capture_console("before-break")
                    break_failure = request_break(5.0)
                    deadline = (time.monotonic()
                                + postmortem_budget(args.timeout))

                if args.ash_only:
                    if (payload_sent and
                            b"busybox interactive shell exit: 0" in output):
                        break
                elif (not interactive_httpd and
                      args.stop_marker.encode() in output):
                    break
    finally:
        capture_timing.finish(diagnostic_started_at if diagnostic_started_at is not None
                              else time.monotonic())
        connection.close()
        if timing_capture is not None:
            if timing_pending:
                ended_at = (diagnostic_started_at if diagnostic_started_at is not None
                            else time.monotonic())
                elapsed = ended_at - capture_started
                text_line = timing_pending.decode(
                    "ascii", errors="replace").replace("\r", "")
                timing_capture.write(f"{elapsed:9.3f}\t{text_line}\n")
            timing_capture.close()

    # A stall answers every question below it -- the ash transcript never
    # completed, the lifecycle never finished -- and answers them wrongly,
    # naming a protocol boundary for a guest that stopped talking to the
    # shell entirely. Report the debugger's own account of it first.
    if postmortem_at is not None:
        walk = bytes(output[postmortem_at:])
        if args.postmortem_log:
            # Saving the transcript must never cost the diagnosis. Observed
            # on 2026-09-18: a stalled lane's artifact directory was gone by
            # the time this ran, and the FileNotFoundError replaced the
            # postmortem note -- the one sentence saying the guest stopped
            # talking -- with a traceback about a log file. The note is the
            # product here; the file is a convenience.
            try:
                Path(args.postmortem_log).parent.mkdir(
                    parents=True, exist_ok=True)
                Path(args.postmortem_log).write_bytes(walk)
            except OSError as error:
                print(f"[kernel/uart] could not save the postmortem walk to "
                      f"{args.postmortem_log}: {error}", flush=True)
        answered = max(0, walk.count(DDB_PROMPT) - 1)
        note = postmortem_note(
            bytes(output[:postmortem_at]), min(answered, postmortem_sent),
            args.postmortem_log, fixture_requested=fixture_failure is not None)
        # A walk the host peer asked for is not a stall: the guest was still
        # talking, and the failure is the peer's step, reported above it.
        if (args.postmortem_request_file and
                Path(args.postmortem_request_file).exists()):
            reason = Path(args.postmortem_request_file).read_text(
                encoding="ascii", errors="replace").strip()
            note = ("the host peer asked for a DDB walk after a failed step "
                    f"({reason}); the walk is the evidence, not a stall. "
                    + note)
        if fixture_failure is not None:
            note = fixture_failure + "; " + note
        raise RuntimeError(note)

    # The capture can end at its inactivity deadline or its outer ceiling.
    # Preserve which deadline expired and whether bytes were still arriving.
    # A missing lifecycle boundary carries this timing context alongside its
    # own diagnosis; GitHub issue #509 established the silence distinction.
    silence = ""
    now = diagnostic_started_at if diagnostic_started_at is not None else time.monotonic()
    if now >= deadline:
        ceiling_reached = (not break_asked and args.ceiling > 0 and
                           now >= capture_started + args.ceiling)
        diagnostic_budget = args.ceiling if ceiling_reached else args.timeout
        silence = silence_note(
            now - last_chunk_at, diagnostic_budget, bytes(output))
        if ceiling_reached:
            silence = f"; outer capture ceiling {args.ceiling:g}s reached" + silence
    if runaway_bytes is not None:
        silence = (f"; runaway guest: {runaway_bytes} captured bytes passed "
                   f"the --max-bytes cap {args.max_bytes}") + silence
    # A BREAK that produced no prompt is a finding, not a failed attempt --
    # see this file's QMP_CHARDEV comment. Say which of the two it was, since
    # they call for opposite next steps: a kernel stopped in a loop is read
    # with the debugger, and a kernel not running is read on the host.
    if fixture_failure is not None:
        detail = ("BREAK failed: " + break_failure if break_failure else
                  "no DDB prompt within the postmortem budget")
        raise RuntimeError(fixture_failure + "; DDB evidence unavailable: " + detail)
    if break_asked and postmortem_at is None:
        if break_failure:
            silence += ("; the debugger could not be asked what it was doing: "
                        + break_failure)
        else:
            silence += (
                "; a serial BREAK was delivered and no debugger prompt "
                "followed within "
                f"{postmortem_budget(args.timeout):.0f}s, so the guest was "
                "not merely stopped inside kernel code -- it was not running")

    if args.peer_tty:
        terminal_scenario.validate()
    text = output.decode("utf-8", errors="replace").replace("\r", "")
    text = text.replace("\x1b[6n", "")
    # GitHub issue #657: the echo of what this driver typed after the peer
    # console chain must be the typed text, character for character, on a line
    # of its own. Output another CPU held back used to make the first of these
    # arrive with characters missing and the missing ones turn up later, and
    # nothing compared it, so it passed unnoticed until it landed in a
    # transcript that was compared.
    unsent_context = ""
    if ((args.peer_settings and not peer_settings_sent) or
            (args.peer_tty and not peer_tty_sent)):
        settings_complete = (
            not args.peer_settings or
            peer_settings_shell_ready(output, shell_setup))
        unsent_context = (
            "send prerequisites were not reached before capture ended "
            f"(terminal checks done={terminal_scenario.done}, "
            f"HTTPd ready={httpd_ready}, "
            f"peer console ready={peer_command_ready(output, args.stop_marker)}, "
            f"settings complete={settings_complete}); "
            + diagnose_lifecycle(output, httpd_sent, httpd_ready))
    for typed, wanted, sent in (
            (b"/bin/peer-settings", args.peer_settings, peer_settings_sent),
            (b"/bin/peer-tty", args.peer_tty, peer_tty_sent)):
        if wanted:
            validate_peer_command_echo(
                text, typed, sent, unsent_context, silence)
    if args.validate_ash:
        lines = text.splitlines()
        try:
            start = lines.index("interactive shell: uart blocked") + 1
            if args.peer_tty:
                # Its UART transcript is checked by TerminalScenario. The
                # shared ash fixture starts with the following command.
                start = lines.index("termios: every check PASS", start) + 1
            end = next(index for index in range(start, len(lines))
                       if "busybox interactive shell exit: 0" in lines[index])
        except (ValueError, StopIteration) as error:
            raise RuntimeError(
                "ash transcript boundaries were not observed" + silence) from error
        # GitHub issue #611: a kernel line now always starts a wire line of
        # its own, so one that arrives after the shell's prompt leaves the
        # prompt alone on the line before it. A bare prompt carries no
        # transcript content, the same reason the prefix is stripped.
        # The shared fixture compares command results. Kernel termios
        # lets ash echo and edit input now, so strip its prompts and exact
        # sent command lines in order; unknown output still fails.
        actual = ash_command_results(lines[start:end + 1], commands, shell_setup)
        expected = ash_command_results(expected, [], "")
        if actual != expected:
            diff = "".join(difflib.unified_diff(
                [line + "\n" for line in expected],
                [line + "\n" for line in actual],
                fromfile=args.expected, tofile="ash.actual"))
            raise RuntimeError("ash output differs from expected:\n" + diff)
        if any(line.startswith("ls: ") for line in actual):
            raise RuntimeError("directory enumeration command reported an ls error")
    if interactive_httpd:
        for name, check in LIFECYCLE_CHECKPOINTS:
            if not check(output, httpd_sent, httpd_ready):
                raise RuntimeError(
                    "init-managed HTTPd lifecycle stalled: "
                    + diagnose_lifecycle(output, httpd_sent, httpd_ready)
                    + silence)
        if not httpd_done_file.exists():
            raise RuntimeError(
                "host HTTP checks did not complete; "
                + diagnose_lifecycle(output, httpd_sent, httpd_ready)
                + silence)
        for forbidden in ("can't open '/dev/null'", "sh: can't fork",
                          "exception: fail-stop"):
            if forbidden in text:
                raise RuntimeError(
                    f"init-managed HTTPd emitted an error: {forbidden}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as error:
        print(f"FAIL kernel UART driver: {error}")
        raise SystemExit(1)
