#!/usr/bin/env python3
"""Run the process-churn workload once on QEMU or the RPi5 and give a verdict.

GitHub issue #584: multicore defects have been found by running something,
not by reading something, and the thing to run is process lifecycle --
fork, exec, exit, signal, wait and slot reuse -- across cores. The workload
is /bin/churn.sh in the rootfs. This runner boots the interactive-shell image
(`make kernelsh-qemu` or `make kernelsh-rpi5`) under a pty, exactly as a
person at the terminal would, types `churn.sh ROUNDS` once the shell is
reading, and reads its verdict line.

It is a FINDER, not a check. It is in no aggregate: a clean run proves
nothing about a rare window, and a board run on every commit would make the
board the queue everyone waits in (AGENTS.md). Run it as a rate with
scripts/repeat_kernel_lane.sh; anything it finds gets a deterministic lane
before its issue closes.

One sample fails on the first of:
- the verdict line never arriving before the deadline (a hang: the
  capture then shows where the shell stopped),
- a verdict with mismatched statuses (a child returned the wrong status),
- a kernel oops, a starved-CPU report, or a DDB prompt nobody asked for.

The pty transcript lands in <artifact root>/kernel-churn-<platform>/, beside
the shell runner's own UART transcript.
"""

from lease_wait import lease_pending, timed_out_waiting
from qemu_vcpu_lease import lease, shell_vcpus
from uart_inactivity import CEILING_FACTOR, InactivityDeadline
import argparse
import os
import pty
import re
import select
import signal
import sys
import time
from pathlib import Path

from await_timing import AwaitTiming
from churn_gdb import ChurnGdb


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
READY_MARKERS = (
    b"persistent shell: uart blocked",
    b"interactive shell: uart blocked",
)
# /bin/churn.sh's last line. The prefix is what is waited for, as a fixed
# string, so scripts/check_kernel_log_expectations.py can hold it to the
# script that prints it; the numbers are read from the rest of the line.
VERDICT_PREFIX = b"churn: rounds="
VERDICT = re.compile(rb"\n" + re.escape(VERDICT_PREFIX) +
                     rb"([0-9]+) mismatched=([0-9]+)\n")
# Kernel text that means something went wrong whatever the shell says.
# `oops: ` is every crash report's prefix, `sched: STARVED` the idle-beside-
# Ready report, and `ddb> ` a debugger prompt this runner never asks for.
# The shell runners print their own `[kernel/<platform>] ...` notices into
# the same terminal, and one can land inside a kernel line: on the RPi5's
# 115200-baud UART the readiness notice split `interactive shell: uart
# blocked` in two in five samples of five. Remove them before matching.
# One whose newline has not arrived yet goes too, as in normalized().
HOST_NOTICE = re.compile(rb"\[kernel/[a-z0-9]+\][^\n]*(?:\n|\Z)")
# GitHub issue #2322: the RPi5 kernel's line for a fan the temperature
# switched (kernel/platform/rpi5/fan.tkb). An idle core prints it at any time,
# so it can land after a prompt or inside a program's line.
FAN_PREFIX = b"fan: automatic, "
FAN_NOTICE = re.compile(re.escape(FAN_PREFIX) + rb"[^\n]*(?:\n|\Z)")
FAILURE_MARKERS = (b"oops: ", b"sched: STARVED", b"ddb> ")
BOOT_TIMEOUT_SECONDS = {"qemu": 90, "rpi5": 120}
# scripts/run_kernel_shell_qemu.sh prints this once the build is done and
# before it starts QEMU; readiness is timed from it (#1401).
LAUNCH_NOTICE = b"[kernel/qemu] interactive UART session"
PRELAUNCH_TIMEOUT_SECONDS = 1200
# Measured on QEMU: 100 rounds of a similar loop took 40 s. The deadline is
# per round so a longer run is not a different verdict.
SECONDS_PER_ROUND = 2.0
EXIT_TIMEOUT_SECONDS = 15


def terminate(pid):
    try:
        os.killpg(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        try:
            exited, _ = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return
        if exited:
            return
        time.sleep(0.05)
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass


class Session:
    """The pty around the shell runner, and what has arrived through it."""

    def __init__(self, pid, terminal, *, await_log=None, label="kernel/churn"):
        self.pid = pid
        self.terminal = terminal
        self.transcript = bytearray()
        self.await_log = await_log
        self.label = label
        self.await_sequence = 0
        self.gdb = None
        self.gdb_stall_dump = False
        self.gdb_dumped = False

    def dump_stall(self):
        if self.gdb_stall_dump and not self.gdb_dumped:
            self.gdb_dumped = True
            try:
                self.gdb.run()
            except Exception as error:
                print(f"[churn] GDB stall dump unavailable: {error}", flush=True)

    def normalized(self):
        text = bytes(self.transcript).replace(b"\r", b"").replace(CURSOR_QUERY, b"")
        # The start of a query or a fan line still arriving goes too. Left in,
        # the text is longer now than once the rest has come, and an offset
        # taken now lands inside the next prompt (GitHub issue #2322).
        for whole in (CURSOR_QUERY, FAN_PREFIX):
            for size in range(len(whole) - 1, 0, -1):
                if text.endswith(whole[:size]):
                    text = text[:-size]
                    break
        return HOST_NOTICE.sub(b"", FAN_NOTICE.sub(b"", text))



    def send(self, data):
        os.write(self.terminal, data)

    def wait_for(self, done, seconds, watch_from=None, *, await_name=None,
                 renew_on_output=False):
        """Read until done(normalized) returns something, and return it.

        None on a deadline or an exited runner. With watch_from, kernel
        failure text after that offset ends the wait with a FailureMarker.

        GitHub issue #1958: with renew_on_output, `seconds` is a UART
        inactivity budget that output renews, under a ceiling of three
        budgets (uart_inactivity.py); a silent guest fails at `seconds` as
        before. Either way self.last_wait_note says when the guest last
        wrote, for the caller's failure line.
        """
        started = time.monotonic()
        wait = InactivityDeadline(started, seconds,
                                  ceiling_factor=CEILING_FACTOR if renew_on_output else 1)
        self.last_wait_note = ""
        timing = None
        if self.await_log and await_name:
            self.await_sequence += 1
            timing = AwaitTiming(
                f"{self.await_log}.await-{self.await_sequence:04d}.jsonl",
                started, wait.ceiling - started, (), (), label=self.label,
                origin=(f"console wait start (UART inactivity limit {seconds:g}s)"
                        if renew_on_output else "console wait start"),
                milestones=(await_name,))
        try:
            while not wait.expired(time.monotonic()):
                readable, _, _ = select.select([self.terminal], [], [], 0.25)
                if readable:
                    try:
                        data = os.read(self.terminal, 4096)
                    except OSError:
                        data = b""
                    if not data:
                        self.last_wait_note = wait.silence_note(time.monotonic())
                        return None
                    self.transcript.extend(data)
                    wait.output(time.monotonic())
                if lease_pending(self.transcript):
                    # The runner is still waiting for its vCPUs (#719).
                    last_output = wait.last_output
                    wait = InactivityDeadline(time.monotonic(), seconds,
                                              ceiling_factor=wait.ceiling_factor)
                    wait.last_output = last_output
                normalized = self.normalized()
                if watch_from is not None:
                    for marker in FAILURE_MARKERS:
                        if marker in normalized[watch_from:]:
                            return FailureMarker(marker)
                answer = done(normalized)
                if answer:
                    if timing:
                        timing.record(await_name, True, time.monotonic())
                    return answer
            self.last_wait_note = wait.silence_note(time.monotonic())
            return None
        finally:
            if timing:
                timing.finish(time.monotonic())


class PromptWithoutVerdict:
    pass


# BusyBox's line editor asks where the cursor is (ESC[6n) once termios
# works. Left unanswered it carries on with the prompt; an answer typed
# through this pty arrives as input text instead (`[1;1R`), so the query
# is only removed before matching.
CURSOR_QUERY = b"\x1b[6n"
# ash's interactive prompt. It follows the verdict line; see run_phase. With
# termios working, BusyBox's line editor prints ` # ` rather than `/ # `
# unless PS1 is set, so either counts.
SHELL_PROMPTS = (b"\n/ # ", b"\n # ")


def has_prompt(text):
    return any(prompt in text for prompt in SHELL_PROMPTS)


def has_returned_prompt(text, command):
    """A prompt that is not ash redrawing the line just typed.

    After a DDB `continue`, ash redraws its prompt with the pending command
    line after it (` # churn.sh 9000`). That is the phase starting, not
    ending, and counting it once ended a clean long run at the start of its
    second phase with "the shell prompt returned without a verdict"."""
    for prompt in SHELL_PROMPTS:
        at = text.find(prompt)
        while at >= 0:
            if not text.startswith(command, at + len(prompt)):
                return True
            at = text.find(prompt, at + 1)
    return False


def last_lines(text, count=4):
    lines = [line for line in text.decode("ascii", "replace").splitlines()
             if line.strip()]
    return " | ".join(lines[-count:])


class FailureMarker:
    def __init__(self, marker):
        self.marker = marker


# DDB's `vm` prints this line after the current process's; see
# ddb_render_vm. The long run reads it for what accumulates over a boot.
VM_GLOBAL = re.compile(
    rb"\nddb: vm-global asid-width=([0-9]+) asid-generation=([0-9]+) "
    rb"asid-next=([0-9]+) asid-rollovers=([0-9]+) "
    rb"pages-live=([0-9]+) pages-total=([0-9]+)\n")
DDB_CONTINUED = b"ddb: continuing"


def ddb_read_vm(session):
    """Break into DDB, read the global `vm` line, and continue.

    A dict of its fields, or None if the debugger did not answer.
    """
    start = len(session.normalized())
    # Ctrl-T then b: the shell console's serial BREAK, on both platforms.
    session.send(b"\x14b")
    if session.wait_for(lambda n: n.count(b"ddb> ", start) > 0, 20,
                        await_name="DDB prompt for VM reading") is None:
        return None
    session.send(b"vm\n")
    found = session.wait_for(
        lambda n: VM_GLOBAL.search(n, start), 20, await_name="DDB VM reading")
    session.send(b"continue\n")
    if session.wait_for(lambda n: DDB_CONTINUED in n[start:], 20,
                        await_name="DDB continue after VM reading") is None:
        return None
    if found is None:
        return None
    names = ("asid_width", "asid_generation", "asid_next", "asid_rollovers",
             "pages_live", "pages_total")
    return dict(zip(names, (int(value) for value in found.groups())))


def shell_resync(session):
    """Wait until ash is reading a fresh line. False if it never does.

    Typed straight after a DDB `continue`, the command's first byte could
    reach ash as a line of its own: on the RPi5 `c` arrived, ash answered
    with a new prompt, and `hurn.sh 9000` followed -- so a phase ended
    before it began. An empty line and the prompt it draws put the shell
    and this runner back in step.
    """
    start = len(session.normalized())
    # GitHub issue #655: the evidence that tells a lost newline from a prompt
    # that arrived before `start` was taken. `prompt_before` is whether the
    # text up to `start` already ends in a prompt, which a resync that waits
    # only for what comes AFTER `start` would never count.
    prompt_before = has_prompt(session.normalized()[max(0, start - 16):start])
    sent_at = time.monotonic()
    session.send(b"\n")
    answer = session.wait_for(lambda n: has_prompt(n[start:]),
                              RESYNC_SECONDS, await_name="fresh shell prompt")
    print(f"[churn resync] start={start} prompt_before_start={prompt_before} "
          f"answered={answer is not None} "
          f"after={time.monotonic() - sent_at:.1f}s "
          f"total={len(session.normalized())}", flush=True)
    if answer is None:
        # GitHub issue #655: whether the empty line was lost on the way in,
        # or its answer is stuck on the way out (a shell on a peer CPU whose
        # writes wait in that CPU's console ring until core 0 drains it,
        # #657/#663). DDB's ps/current say where ash is and whether it is
        # back in its terminal read; a prompt appearing once DDB is entered
        # is the answer having been held.
        held_from = len(session.normalized())
        ddb_walk_hang(session)
        late = has_prompt(session.normalized()[held_from:])
        print(f"[churn resync] no answer; a prompt arrived once DDB was "
              f"entered: {late}", flush=True)
        return False
    # Let anything still in flight from the debugger land before typing.
    settle = len(session.normalized())
    session.wait_for(lambda n: len(n) > settle, 1)
    return True


# /bin/churn.sh prints this every 500 rounds. A phase with no heartbeat for
# STALL_SECONDS has hung, whatever its overall deadline says. 500 rounds take
# about 70 s on the RPi5 and about 5.5 minutes under two-core QEMU.
PROGRESS = b"churn: progress "
STALL_SECONDS_BY_PLATFORM = {"rpi5": 300, "qemu": 900}
STALL_SECONDS = 300
# How long ash may take to answer the resync's empty line. Twenty seconds
# covers the board. QEMU inside an allcheck, beside every other lane, did not
# answer in 20 s once after a 7.8 s shell start, and failed the race-window
# 633 lane before its phase began.
RESYNC_SECONDS_BY_PLATFORM = {"rpi5": 20, "qemu": 60}
RESYNC_SECONDS = 20
# What DDB is asked when a phase hangs, so the capture says why.
HANG_COMMANDS = (b"ps", b"sched", b"wait", b"current", b"stacks", b"events",
                 b"intr", b"trace")


def ddb_walk_hang(session):
    """Break into DDB on a hung phase, record its read-only views, stay stopped.

    DDB refuses to inspect while another core holds the world stop (`busy`)
    or when a core does not stop (`partial`). Whether that refusal persists
    is itself the evidence -- a stop held for good, or cores trading it -- so
    the break is sent again a few times before giving up.
    """
    session.dump_stall()
    for _ in range(4):
        start = len(session.normalized())
        session.send(b"\x14b")
        session.wait_for(
            lambda n: b"ddb> " in n[start:] or
                      b"inspection refused" in n[start:], 20,
            await_name="DDB postmortem prompt or refusal")
        if b"ddb> " in session.normalized()[start:]:
            break
        session.wait_for(lambda n: False, 10)
    else:
        return
    for command in HANG_COMMANDS:
        seen = session.normalized().count(b"ddb> ")
        session.send(command + b"\n")
        session.wait_for(lambda n: n.count(b"ddb> ") > seen, 20,
                         await_name=f"DDB prompt after {command.decode('ascii')}")


HTTPD_PS = re.compile(rb"\nddb: ps pid=([0-9]+) [^\n]*cmd=\"/bin/httpd")
TRACE_STATE = re.compile(rb"\nddb: trace enabled=1 omit=0x[0-9a-f]+ omit-pid=\S+\n")


def ddb_trace_setup(session, omit_events, omit_pid):
    """Turn the lifecycle trace on from DDB before the workload (#652).

    The ring is silent: it is read only by the hang capture's `trace`, so a
    passing run prints nothing more. Event 10 (address-space activation) is
    left out by default, or a hang's ring holds little else. False if DDB
    did not answer.
    """
    start = len(session.normalized())
    session.send(b"\x14b")
    if session.wait_for(lambda n: n.count(b"ddb> ", start) > 0, 20,
                        await_name="DDB prompt for trace setup") is None:
        return False
    if omit_pid is None:
        # HTTPd's net-rx resume/block pairs fill the ring of a hung churn
        # within seconds, so its own events are left out; ps names its pid.
        seen = session.normalized().count(b"ddb> ")
        session.send(b"ps\n")
        session.wait_for(lambda n: n.count(b"ddb> ") > seen, 20,
                         await_name="DDB prompt after ps for trace setup")
        httpd = HTTPD_PS.search(session.normalized(), start)
        if httpd is not None:
            omit_pid = int(httpd.group(1))
    commands = [b"trace on"] + [b"trace omit %d" % event for event in omit_events]
    if omit_pid is not None:
        commands.append(b"trace pid %d" % omit_pid)
    for command in commands:
        seen = session.normalized().count(b"ddb> ")
        session.send(command + b"\n")
        if session.wait_for(lambda n: n.count(b"ddb> ") > seen, 20,
                            await_name="DDB prompt after trace setup") is None:
            return False
    if TRACE_STATE.search(session.normalized(), start) is None:
        return False
    session.send(b"continue\n")
    return session.wait_for(lambda n: DDB_CONTINUED in n[start:], 20,
                            await_name="DDB continue after trace setup") is not None


def run_phase(session, rounds, asid_jump=None):
    """Type one `churn.sh ROUNDS` and judge it. None, or why it failed."""
    if shell_resync(session) is False:
        return "the shell did not answer an empty line before the phase"
    start = len(session.normalized())
    command = f"churn.sh {rounds}".encode("ascii")
    session.send(command + b"\n")
    if asid_jump is not None:
        # The command has been sent into the second phase. Never rewind an
        # assigned number or alter a cell while its stopped owner holds it.
        for _ in range(8):
            try:
                if session.gdb.run(asid_jump):
                    break
            except Exception as error:
                return f"ASID jump failed: {error}"
            session.wait_for(lambda n: False, 0.25)
        else:
            return "ASID jump failed: cell lock remained held"
    deadline = time.monotonic() + rounds * SECONDS_PER_ROUND + 10
    answer = None
    heartbeats = 0
    while answer is None and time.monotonic() < deadline:
        answer = session.wait_for(
            lambda n: VERDICT.search(n, start) or
                      (has_returned_prompt(n[start:], command) and
                       PromptWithoutVerdict()) or
                      (n.count(PROGRESS, start) > heartbeats and "beat"),
            min(STALL_SECONDS, max(1.0, deadline - time.monotonic())),
            watch_from=start, await_name="churn heartbeat, verdict or returned prompt")
        if answer == "beat":
            heartbeats = session.normalized().count(PROGRESS, start)
            answer = None
            continue
        if answer is None:
            ddb_walk_hang(session)
            return (f"no heartbeat for {STALL_SECONDS} s after "
                    f"{heartbeats * 500} rounds: the phase hung; DDB's views "
                    "are in the transcript")
    if isinstance(answer, PromptWithoutVerdict):
        # The verdict is printed before the next prompt, so a prompt with no
        # verdict ahead of it is the script ending early -- as it did when
        # ash printed `sh: out of memory` and returned at once, and the
        # runner then waited five hours for a line that could not come.
        return ("the shell prompt returned without a verdict: "
                + last_lines(session.normalized()[start:]))
    if answer is None:
        return f"no verdict within {rounds} rounds' deadline: the workload hung"
    if isinstance(answer, FailureMarker):
        # Keep reading: the first line of an oops is not the report, and
        # the crash console walks its read-only commands after it.
        session.wait_for(lambda n: False, 15)
        return f"the kernel printed {answer.marker.decode().strip()!r}"
    done, mismatched = int(answer.group(1)), int(answer.group(2))
    if done != rounds or mismatched != 0:
        return (f"verdict rounds={done} mismatched={mismatched}, "
                f"expected rounds={rounds} mismatched=0")
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", choices=("qemu", "rpi5"), required=True)
    parser.add_argument("--rounds", type=int, default=100)
    parser.add_argument(
        "--stall-seconds", type=int, default=0,
        help="seconds without a heartbeat or verdict that count as a hang; "
             "0 keeps the platform's default. A short run that must detect "
             "a hang quickly passes a smaller bound than a long run needs")
    parser.add_argument(
        "--long", action="store_true",
        help="the single long boot: two phases of ROUNDS each, DDB readings "
             "before and after, and a verdict on what accumulates")
    parser.add_argument("--gdb-stall-dump", action="store_true",
                        help="QEMU only: dump all CPUs before the stall watchdog tries DDB")
    parser.add_argument("--asid-jump", type=int,
                        help="QEMU --long only: advance ASID next once at phase two")
    parser.add_argument("--no-trace", action="store_true",
                        help="leave the lifecycle trace off (it is on by "
                             "default, read only by a hang's DDB capture)")
    parser.add_argument("--trace-omit", type=int, action="append",
                        help="lifecycle event kind to leave out of the ring; "
                             "repeatable, default 10 (address-space activation)")
    parser.add_argument("--trace-omit-pid", type=int,
                        help="a pid whose own lifecycle events the ring leaves "
                             "out; default HTTPd's, found with DDB ps")
    args = parser.parse_args()
    if args.rounds <= 0 or args.stall_seconds < 0:
        parser.error("rounds must be positive and stall-seconds nonnegative")
    if (args.gdb_stall_dump or args.asid_jump is not None) and args.platform != "qemu":
        parser.error("GDB options require --platform qemu")
    if args.asid_jump is not None and (not args.long or not 2 <= args.asid_jump <= 65535):
        parser.error("--asid-jump requires --long and a value from 2 through 65535")
    # GitHub issue #719: hold the shell runner's vCPUs before any deadline
    # starts. The runner below finds them on its ancestor and does not wait.
    if args.platform == "qemu":
        lease(shell_vcpus())
    global STALL_SECONDS
    STALL_SECONDS = (args.stall_seconds or
                     STALL_SECONDS_BY_PLATFORM[args.platform])
    global RESYNC_SECONDS
    RESYNC_SECONDS = RESYNC_SECONDS_BY_PLATFORM[args.platform]

    root = os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT",
                          os.path.join(REPO_ROOT, "_build"))
    kind = "churn-long" if args.long else "churn"
    artifact_dir = os.path.join(root, f"kernel-{kind}-{args.platform}")
    os.makedirs(artifact_dir, exist_ok=True)
    transcript_path = os.path.join(artifact_dir, "churn-transcript.log")
    for stale in Path(artifact_dir).glob("churn-transcript.log.await-*.jsonl"):
        stale.unlink()
    label = f"[kernel/{args.platform} {kind}]"

    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(REPO_ROOT)
        os.environ.pop("KERNEL_SHELL_TRANSCRIPT", None)
        if args.platform == "qemu":
            os.environ["KERNEL_QEMU_SHELL_ARTIFACT_DIR"] = artifact_dir
            # The workload needs no network; skipping the bridge also
            # keeps a sample from depending on a free host port for it.
            os.environ["KERNEL_QEMU_SHELL_SKIP_NETWORK"] = "1"
            os.execvp("make", ["make", "-j1", "kernelsh-qemu"])
        os.environ["KERNEL_RPI5_SHELL_ARTIFACT_DIR"] = artifact_dir
        # The host-side ARP/ICMP/TCP peer needs sudo and tests the network,
        # which this workload does not use.
        os.environ["KERNEL_RPI5_SHELL_NETWORK_PEER"] = "0"
        os.execvp("make", ["make", "-j1", "kernelsh-rpi5"])

    session = Session(pid, terminal, await_log=transcript_path,
                      label=f"kernel/{args.platform} {kind}")
    if args.gdb_stall_dump or args.asid_jump is not None:
        session.gdb = ChurnGdb(artifact_dir, os.environ.get(
            "KERNEL_QEMU_SHELL_ELF", os.path.join(REPO_ROOT, "kernel/build/qemu/kernel.elf")))
        session.gdb_stall_dump = args.gdb_stall_dump
        for stale in ("asid-jump.log", "gdb-stall.log"):
            Path(artifact_dir, stale).unlink(missing_ok=True)

    # A runner stopped from outside (a timeout, a person) still leaves its
    # transcript: SIGTERM becomes an exception, so the `finally` below runs.
    def stop(signum, frame):
        raise SystemExit(f"stopped by signal {signum}")
    signal.signal(signal.SIGTERM, stop)
    failure = None
    readings = []
    try:
        # The make child first holds the kernel build lock, which another
        # lane's make may own for minutes under allcheck; that wait is not
        # boot time (#1401: race-window 633's reverted run failed "the
        # shell never became ready" with the make still at "WAIT kernel
        # build"). Readiness is timed from the runner's launch notice, which
        # it prints after the build and before QEMU (#719 took the lease
        # out of the same deadline). The prelaunch bound only catches a
        # make that never gets there.
        if args.platform == "qemu":
            launched = session.wait_for(
                lambda n: LAUNCH_NOTICE in bytes(session.transcript) or None,
                PRELAUNCH_TIMEOUT_SECONDS, await_name="build and launch")
            if launched is None:
                failure = (timed_out_waiting(session.transcript) or
                           "the shell runner never launched QEMU")
        ready = None if failure is not None else session.wait_for(
            lambda n: any(marker in n for marker in READY_MARKERS),
            BOOT_TIMEOUT_SECONDS[args.platform], await_name="shell readiness",
            renew_on_output=True)
        if ready is None and failure is None:
            failure = (timed_out_waiting(session.transcript) or
                       "the shell never became ready" + session.last_wait_note)
        if failure is None and session.gdb is not None:
            try:
                session.gdb.open()
            except Exception as error:
                failure = f"cannot prepare GDB diagnostics: {error}"
        if failure is None and not args.no_trace:
            omit = args.trace_omit if args.trace_omit is not None else [10]
            if not ddb_trace_setup(session, omit, args.trace_omit_pid):
                failure = "DDB did not switch the lifecycle trace on"
        phases = 2 if args.long else 1
        for phase in range(phases + 1):
            if failure is not None:
                break
            if args.long:
                reading = ddb_read_vm(session)
                if reading is None:
                    failure = f"DDB gave no vm reading before phase {phase + 1}"
                    break
                readings.append(reading)
                print(f"{label} reading {phase}: " + " ".join(
                    f"{key}={value}" for key, value in reading.items()))
            if phase == phases:
                break
            failure = run_phase(session, args.rounds,
                                args.asid_jump if phase == 1 else None)
        if failure is None and args.long:
            failure = judge_long(readings)
        if session.gdb is not None:
            try:
                session.gdb.close()
            except Exception as error:
                print(f"[churn] GDB cleanup unavailable: {error}", file=sys.stderr)
        # Leave miniterm the ordinary way so the runner tears QEMU or the
        # board session down itself.
        try:
            session.send(b"\x1d")
        except OSError:
            pass
        deadline = time.monotonic() + EXIT_TIMEOUT_SECONDS
        # fixed-deadline: miniterm exit wait after the verdict, not a boot read (#1966)
        while time.monotonic() < deadline:
            readable, _, _ = select.select([terminal], [], [], 0.25)
            if readable:
                try:
                    data = os.read(terminal, 4096)
                except OSError:
                    data = b""
                session.transcript.extend(data)
            exited, _ = os.waitpid(pid, os.WNOHANG)
            if exited:
                pid = 0
                break
    finally:
        if session.gdb is not None:
            try:
                session.gdb.close()
            except Exception as error:
                print(f"[churn] GDB cleanup unavailable: {error}", file=sys.stderr)
        if pid:
            terminate(pid)
        os.close(terminal)
        with open(transcript_path, "wb") as handle:
            handle.write(bytes(session.transcript))

    shown = os.path.relpath(transcript_path, REPO_ROOT)
    if failure is not None:
        print(f"FAIL {label}: {failure}; transcript in {shown}",
              file=sys.stderr)
        return 1
    phases = "two phases of " if args.long else ""
    print(f"PASS {label}: {phases}{args.rounds} rounds, every status as expected")
    return 0


def judge_long(readings):
    """What the long boot is for, from the three DDB readings.

    - The ASID counter must have rolled over at least once: that is the
      accumulating event this run exists to reach, and a run that never
      got there has tested nothing it could not test in a short sample.
    - Pages in use after the second phase must not exceed pages in use
      after the first. The first phase is allowed to grow (caches warm,
      the shell's own heap settles); the second repeats identical work, so
      growth there is memory the workload keeps and never gives back.
    """
    before, first, second = readings
    if second["asid_rollovers"] <= before["asid_rollovers"]:
        return ("the ASID counter never rolled over "
                f"(asid-next went {before['asid_next']} -> "
                f"{second['asid_next']}); raise the rounds, this run did "
                "not reach what it is for")
    if second["pages_live"] > first["pages_live"]:
        return ("pages in use grew during the second phase of identical "
                f"work: {first['pages_live']} -> {second['pages_live']}")
    return None


if __name__ == "__main__":
    sys.exit(main())
