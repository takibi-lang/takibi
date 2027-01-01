#!/usr/bin/env python3
# qemu-tick-window: parallel it runs ordinary programs and judges no time (#1876)
"""Run CPython on the QEMU kernel once and say what it still lacks (GitHub issue #2367).

`make cpython-canary-qemu` boots the production kernel on the image of
scripts/cpython_canary_image.py, types the two L1 commands of #1711, the
checks of kernel/tests/cpython/checks.py and L2's app script into its shell,
and ends with a verdict:

    python3 -B -c 'print(42)'
    python3 -B -m pip --version
    python3 -B /canary/checks.py
    python3 -B /canary/app.py

A command passes when it exits 0 and prints what it should. Passing or not,
the report names every syscall number the kernel does not implement and every
EINVAL and ENOSYS it answered.

`--gate` is the same run without those lists and without the app script, for
kernelcheck-dma-qemu, so every land and CI run has it. Without QEMU's log the commands take about a
quarter of the time.

Where the answers come from. The numbers without an implementation come from
the kernel's own table, read with the DDB `unimpl` command. The EINVAL and
ENOSYS answers come from QEMU's log (scripts/qemu_syscall_log.py), so they
are there after a hang or an oops too, when DDB cannot answer. The kernel is
the production image, unchanged.

Slow is not hung. There is no page cache and the guest is emulated, so a start
takes long. A command is HUNG when it neither makes a new syscall nor prints
for --stall-seconds; DDB's views are then taken. It is SLOW when it still does
either at --limit-seconds. A progress line every --progress-seconds shows the
syscall count.

When a command fails, the same command runs under qemu-aarch64 user mode in
the staged tree (--host-only runs that alone). If it fails there too, the
fault is in the image; if it passes, look at the kernel. Of checks.py only the
checks that failed in the guest count, and some of them user mode cannot judge
(NOT_IN_USER_MODE in checks.py). That tree is the -L prefix,
not a chroot: a path that is missing in it is looked up on the host.

The checks fetch a page from a server that this runner has on the loopback
(#2380). QEMU's user network shows that to the guest as 192.168.20.1.

PYTHONDONTWRITEBYTECODE would do what -B does, but execve does not pass the
environment yet (#2091).
"""

import argparse
import http.server
import os
from pathlib import Path
import pty
import re
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time

from cpython_canary_image import APP_PATH, CHECKS_PATH
import qemu_syscall_log
import run_kernel_churn as churn
from lease_wait import timed_out_waiting
from qemu_port_guard import port_is_free
from qemu_vcpu_lease import lease, shell_vcpus
from run_kernel_load import EXIT_TIMEOUT_SECONDS, UNIMPL, UNIMPL_COUNT
from typed_marker import typed_marker

REPO_ROOT = Path(__file__).resolve().parent.parent
LABEL = "cpython canary"
# name, argv, and what one line of the output must be. The pip version is that
# of the package pinned in scripts/cpython_canary_image.py.
L1_COMMANDS = (
    ("print", ["python3", "-B", "-c", "print(42)"], r"42"),
    ("pip", ["python3", "-B", "-m", "pip", "--version"],
     r"pip 26\.1\.2 from /usr/lib/python3\.14/site-packages/pip \(python 3\.14\)"),
)
COMMANDS = L1_COMMANDS + (
    ("checks", ["python3", "-B", f"/{CHECKS_PATH}"], r"checks: ([0-9]+) of \1 ok"),
)
L2_COMMANDS = (
    ("app", ["python3", "-B", f"/{APP_PATH}"], r"app: 10 of 10 runs, and the wheel imports"),
)
LAST_CALLS = 12
# GitHub issue #2600: a check whose thread reads the terminal prints the first for
# each line that it wants typed.
TYPE_REQUEST = b"\nthe canary wants a typed line\n"
TYPED_LINE = b"typed\n"
LOOPBACK = "127.0.0.1"
GUEST_SEES_LOOPBACK = "192.168.20.1"  # scripts/run_kernel_shell_qemu.sh's user network
PAGE = "/usr/lib/libsqlite3.so.0"


class HostPages(http.server.ThreadingHTTPServer):
    """The staged tree's files, for the guest to compare with its own."""

    def __init__(self, stage):
        self.stage, self.asked = stage, []
        super().__init__((LOOPBACK, 0), HostPagesHandler)
        # Bound and not listening: a connect is refused, and no other program gets it.
        self.closed = socket.socket()
        self.closed.bind((LOOPBACK, 0))
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def arguments(self):
        """What checks.py takes, as the guest sees this machine."""
        ports = (self.server_port, self.closed.getsockname()[1])
        return [f"http://{GUEST_SEES_LOOPBACK}:{port}{PAGE}" for port in ports]

    def problem(self):
        """None when the page was asked for since the last call, or what was."""
        asked, self.asked = self.asked, []
        if (f"GET {PAGE} HTTP/1.1", 200) in asked:
            return None
        return f"exit status 0, but the host server was asked for {asked}"


class HostPagesHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, request, client, server):
        super().__init__(request, client, server, directory=server.stage)

    def log_request(self, code="-", size="-"):
        self.server.asked.append((self.requestline, int(code)))


class Command:
    def __init__(self, name, argv, expected=None, pages=None):
        self.name, self.argv, self.expected, self.pages = name, argv, expected, pages
        self.line = shlex.join(argv)

    def problem(self, status, output):
        """None when the command passed, or why it did not."""
        if status != 0:
            signalled = f" (signal {status - 128})" if status > 128 else ""
            return f"exit status {status}{signalled}"
        if self.expected and not re.search(rf"^{self.expected}$", output, re.M):
            return f"exit status 0, but no output line matches {self.expected!r}"
        return self.pages.problem() if self.pages else None


def usual_commands(stage):
    *first, (name, argv, expected) = COMMANDS
    pages = HostPages(stage)
    return [*(Command(*command) for command in first),
            Command(name, argv + pages.arguments(), expected, pages)]


class Outcome:
    """One command's end: PASS, FAIL (it exited), HUNG, SLOW or STOPPED."""

    def __init__(self, verdict, detail, seconds=0.0, calls=(), output=""):
        self.verdict, self.detail, self.seconds = verdict, detail, seconds
        self.calls, self.output = calls, output


def say(text):
    print(f"[{LABEL}] {text}", flush=True)


def program_calls(calls):
    """The calls of the processes that called execve, from that call on.

    What is left out is the shell's own reading and echoing of the line.
    """
    execve = 221
    running = set()
    kept = []
    for call in calls:
        if call.number == execve:
            running.add(call.frame)
        if call.frame in running:
            kept.append(call)
    return kept


def follow(session, log, index, command, args, table):
    """Type one command and wait for its end marker. Its Outcome."""
    if churn.shell_resync(session) is False:
        return Outcome("STOPPED", "the shell did not answer an empty line")
    log.poll()
    first = len(log.calls)
    start = len(session.normalized())
    marker = f"canary-end-{index}-"
    line = f"{command.line}; s=$?; echo; echo {typed_marker(marker)}$s"
    session.send(line.encode("ascii") + b"\n")
    say(f"{command.name}: {command.line}")
    end = re.compile(rb"\n" + marker.encode("ascii") + rb"([0-9]+)\n")
    # ash wraps a long line it redraws, so only its start is compared.
    typed = line.encode("ascii")[:24]

    def progress(text):
        return (end.search(text, start) or
                (churn.has_returned_prompt(text[start:], typed) and "prompt"))

    started = moved = reported = time.monotonic()
    seen = (0, start)
    typed_lines = 0

    def outcome(verdict, detail):
        log.poll()
        output = session.normalized()[start:].decode("ascii", "replace")
        output = output.split("\n", 1)[-1]
        return Outcome(verdict, detail, time.monotonic() - started,
                       program_calls(log.calls[first:]), output)

    while True:
        answer = session.wait_for(progress, 1.0, watch_from=start)
        now = time.monotonic()
        if isinstance(answer, churn.FailureMarker):
            # The first line of an oops is not the whole report.
            session.wait_for(lambda text: False, 15)
            return outcome("STOPPED", f"the kernel printed {answer.marker.decode().strip()!r}")
        if answer == "prompt":
            return outcome("STOPPED", "a new prompt came before the end marker: the shell "
                           "itself ended")
        if answer:
            status = int(answer.group(1))
            # This command's prompt, so that the next resync cannot take it
            # for the answer to its empty line. The marker's own newline
            # starts the prompt's line.
            session.wait_for(lambda text: churn.has_prompt(text[answer.end() - 1:]), 10)
            result = outcome("PASS", "exit status 0")
            result.output = result.output.split(f"\n{marker}")[0]
            problem = command.problem(status, result.output)
            if problem:
                result.verdict, result.detail = "FAIL", problem
            return result
        if session.closed():
            return outcome("STOPPED", "QEMU or its console ended")
        if session.normalized().count(TYPE_REQUEST, start) > typed_lines:
            session.send(TYPED_LINE)
            typed_lines += 1
        log.poll()
        # Only the command's own calls: a server beside it may never be quiet.
        calls = program_calls(log.calls[first:])
        state = (len(calls), len(session.normalized()))
        if state != seen:
            seen, moved = state, now
        if now - reported >= args.progress_seconds:
            reported = now
            say(f"{command.name}: {now - started:.0f} s, {len(calls)} syscalls"
                + (f", last {calls[-1].describe(table)}" if calls else ""))
        if now - moved >= args.stall_seconds:
            result = outcome("HUNG", f"no new syscall and no output for {args.stall_seconds} s; "
                             "DDB's views are in the transcript")
            churn.ddb_walk_hang(session)
            return result
        if now - started >= args.limit_seconds:
            return outcome("SLOW", f"still running after {args.limit_seconds} s, "
                           f"active {now - moved:.0f} s ago")


class Session(churn.Session):
    def closed(self):
        """Whether the shell runner has exited."""
        if self.pid:
            exited, status = os.waitpid(self.pid, os.WNOHANG)
            if exited:
                self.pid = 0
                self.status = os.waitstatus_to_exitcode(status)
        return self.pid == 0


def read_unimplemented(session, in_ddb):
    """DDB's `unimpl` table as [(number, first pid)], or None without an answer.

    After a hang the guest is already stopped in DDB, and stays there.
    """
    start = len(session.normalized())
    if not in_ddb:
        # Ctrl-T then b: the console's serial BREAK.
        session.send(b"\x14b")
        if session.wait_for(lambda text: b"ddb> " in text[start:], 30) is None:
            return None
    prompts = session.normalized().count(b"ddb> ")
    session.send(b"unimpl\n")
    found = session.wait_for(lambda text: UNIMPL_COUNT.search(text, start) and
                             text.count(b"ddb> ") > prompts, 30)
    text = session.normalized()
    if not in_ddb:
        session.send(b"continue\n")
        session.wait_for(lambda text: churn.DDB_CONTINUED in text[start:], 30)
    if not found:
        return None
    return [(int(match.group(1)), int(match.group(2)))
            for match in UNIMPL.finditer(text, start)]


def free_serial_port():
    """A free console port for this run, before the session's own offset.

    The shell runner's one default port stays busy for a minute after each
    guest (TIME_WAIT), and its port guard then refuses the next. So this takes
    the first free one of the ports kept for repeated samples of a lane.
    """
    text = subprocess.run(
        ["bash", "-c", '. scripts/qemu_session_ports.sh; port=$QEMU_SESSION_REPEAT_BASE; '
         'qemu_session_shift_ports port >&2 && echo "$QEMU_SESSION_REPEAT_BASE $port '
         '$QEMU_SESSION_REPEAT_STEP $QEMU_SESSION_REPEAT_MAX_SAMPLES"'],
        cwd=REPO_ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True,
        check=True).stdout
    base, shifted, step, samples = (int(word) for word in text.split())
    for offset in range(0, step * samples, step):
        if port_is_free("tcp", shifted + offset):
            return base + offset
    raise OSError("no free console port; other guests hold them all")


def spawn_guest(args, artifacts, log_path):
    """Start scripts/run_kernel_shell_qemu.sh under a pty, as a person would."""
    # A copy, so that a rebuild during the run changes neither the guest nor
    # the addresses its log is read by.
    kernel = artifacts / "kernel.elf"
    shutil.copyfile(args.kernel, kernel)
    probe = qemu_syscall_log.probe_addresses(kernel)
    log_path.unlink(missing_ok=True)
    log_options = [] if args.gate else qemu_syscall_log.qemu_options(probe, log_path)
    port = os.environ.get("KERNEL_QEMU_SHELL_SERIAL_PORT") or free_serial_port()
    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(REPO_ROOT)
        os.environ.pop("KERNEL_SHELL_TRANSCRIPT", None)
        os.environ.update({
            "KERNEL_QEMU_SHELL_ELF": str(kernel),
            "KERNEL_QEMU_SHELL_ARTIFACT_DIR": str(artifacts),
            "KERNEL_SHELL_EXT2_IMAGE": str(args.image),
            "KERNEL_QEMU_SHELL_SERIAL_PORT": str(port),
            "KERNEL_QEMU_SHELL_SKIP_NETWORK": "1",
            "KERNEL_QEMU_SHELL_USER_NETWORK": "1",
            "KERNEL_QEMU_SHELL_LOG_OPTIONS": " ".join(log_options)})
        os.execvp("bash", ["bash", "scripts/run_kernel_shell_qemu.sh"])
    return Session(pid, terminal, label=LABEL), qemu_syscall_log.SyscallLog(log_path, probe)


def close_guest(session):
    """Leave miniterm and wait for the runner's own check of the guest's disk."""
    try:
        session.send(b"\x1d")
    except OSError:
        pass
    deadline = time.monotonic() + EXIT_TIMEOUT_SECONDS
    # fixed-deadline: miniterm exit wait after the verdict, not a boot read (#1966)
    while time.monotonic() < deadline and not session.closed():
        if select.select([session.terminal], [], [], 0.25)[0]:
            try:
                session.transcript.extend(os.read(session.terminal, 4096))
            except OSError:
                pass


def run_guest(args, commands, artifacts, table):
    """Boot, run the commands, read the table. (outcomes, unimplemented, boot problem, log)."""
    log_path = artifacts / "qemu-syscalls.log"
    session, log = spawn_guest(args, artifacts, log_path)
    session.status = None
    outcomes = {}
    unimplemented = problem = None

    def stop(signum, frame):
        raise SystemExit(f"stopped by signal {signum}")
    signal.signal(signal.SIGTERM, stop)
    try:
        say(f"booting {args.kernel} on {args.image}")
        started = time.monotonic()
        ready = session.wait_for(
            lambda text: any(marker in text for marker in churn.READY_MARKERS),
            args.boot_seconds, renew_on_output=True)
        if ready is None:
            problem = (timed_out_waiting(session.transcript) or
                       "the shell never became ready" + session.last_wait_note)
        else:
            say(f"shell ready after {time.monotonic() - started:.0f} s")
            last = None
            for index, command in enumerate(commands, 1):
                last = outcomes[command.name] = follow(session, log, index, command, args, table)
                say(f"{command.name}: {last.verdict} after {last.seconds:.0f} s: {last.detail}")
                if last.verdict not in ("PASS", "FAIL"):
                    break
            if last.verdict != "STOPPED" and not args.gate:
                unimplemented = read_unimplemented(session, last.verdict == "HUNG")
        close_guest(session)
        if session.status not in (0, None):
            problem = problem or (f"the shell runner exited with status {session.status}; "
                                  "its last lines are in the transcript")
    finally:
        if session.pid:
            churn.terminate(session.pid)
        os.close(session.terminal)
        (artifacts / "transcript.log").write_bytes(bytes(session.transcript))
    log.poll()
    # The readable list replaces QEMU's register dumps, about 1.4 KiB a call.
    listing = artifacts / "syscalls.txt"
    listing.unlink(missing_ok=True)
    if not args.gate:
        listing.write_text(qemu_syscall_log.listing(log.calls, table), encoding="ascii")
    log_path.unlink(missing_ok=True)
    if problem:
        text = session.normalized().decode("ascii", "replace").splitlines()
        problem += "; last lines: " + " | ".join(line for line in text if line.strip())[-400:]
    return outcomes, unimplemented, problem, log


def run_host(args, command, artifacts):
    """The command under qemu-aarch64 user mode in the staged tree. Its Outcome.

    With an empty environment, which is what execve gives a program on Takibi
    today (#2091), but for what tells checks.py where it runs.
    """
    program = next((path for path in (args.stage / directory / command.argv[0]
                                      for directory in ("usr/bin", "bin", "usr/sbin", "sbin"))
                    if path.is_file()), None)
    if program is None:
        return Outcome("FAIL", f"no {command.argv[0]} in {args.stage}")
    trace = artifacts / f"host-strace-{command.name}.txt"
    started = time.monotonic()
    try:
        result = subprocess.run(
            ["/bin/bash", str(REPO_ROOT / "scripts/qemu_user.sh"), "-strace", "-D", str(trace),
             "-0", command.argv[0], "-L", str(args.stage), str(program),
             *(word.replace(GUEST_SEES_LOOPBACK, LOOPBACK) for word in command.argv[1:])],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", cwd=args.stage,
            env={"PATH": "/usr/local/bin:/usr/bin:/bin", "CPYTHON_CANARY_USER_MODE": "1"},
            timeout=args.limit_seconds, check=False)
    except subprocess.TimeoutExpired:
        return Outcome("SLOW", f"still running after {args.limit_seconds} s",
                       time.monotonic() - started)
    status = result.returncode if result.returncode >= 0 else 128 - result.returncode
    problem = command.problem(status, result.stdout)
    return Outcome("FAIL" if problem else "PASS", problem or "exit status 0",
                   time.monotonic() - started, output=result.stdout)


def output_tail(text, count=12):
    text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text)
    return ["    | " + line for line in text.splitlines() if line.strip()][-count:]


def blame(outcome, reference):
    """What the same command on host Linux says about a failure in the guest."""
    failed = set(re.findall(r"^(\w+): FAILED", outcome.output if outcome else "", re.M))
    there = set(re.findall(r"^(\w+): FAILED", reference.output, re.M))
    unjudged = re.findall(r"^left out under user mode: (.*)$", reference.output, re.M)
    unjudged = sorted(failed.intersection(" ".join(unjudged).split()))
    if unjudged and len(unjudged) == len(failed):
        return f"which cannot judge {', '.join(unjudged)}"
    if reference.verdict == "PASS" or (failed and there and not failed & there):
        also = f", and it cannot judge {', '.join(unjudged)}" if unjudged else ""
        return f"so the fault is not in the image{also}"
    return "so the fault is in the IMAGE"


def syscall_lists(outcomes, unimplemented, log, table):
    """What the kernel does not implement, and what it refused."""
    lines = []
    missing = {number for number, _ in unimplemented or ()}
    if unimplemented is None:
        lines.append("DDB gave no `unimpl` reading; the lists below are QEMU's log alone")
    # init's and the shell's calls are listed apart: they are not CPython's.
    ours = {id(call) for outcome in outcomes.values() for call in outcome.calls}
    groups = (("", [call for call in log.calls if id(call) in ours]),
              (" to init and the shell", [call for call in log.calls if id(call) not in ours]))
    for error, meaning in ((qemu_syscall_log.ENOSYS, "ENOSYS"),
                           (qemu_syscall_log.EINVAL, "EINVAL")):
        for whom, calls in groups:
            found = qemu_syscall_log.answers(calls, error, table)
            lines.append(f"{meaning} answered{whom}: {len(found) or 'none'}")
            lines += [f"    {entry}" for entry in found]
    # A number may answer ENOSYS for one argument and work for another; the
    # kernel's own table names those it does not know at all.
    partial = {call.number for call in log.calls
               if call.errno() == qemu_syscall_log.ENOSYS} - missing

    def names(numbers):
        return ", ".join(f"{number} {table.get(number, ('unknown',))[0]}"
                         for number in sorted(numbers)) or "none"
    if unimplemented is None:
        lines.append(f"missing or partial syscalls: {names(partial)}")
    else:
        lines.append(f"missing syscalls: {names(missing)}")
        lines.append(f"syscalls with a missing part: {names(partial)}")
    return lines


def report(commands, outcomes, unimplemented, problem, log, host, table, gate=False):
    """(lines, whether everything passed). Without a syscall log a gate lists no syscall."""
    lines = []
    failed = []
    if problem:
        failed.append(problem.split(";")[0])
        lines.append(f"guest: {problem}")
    for command in commands:
        outcome = outcomes.get(command.name)
        if outcome is None:
            failed.append(f"{command.name} not reached")
            lines.append(f"{command.name}: NOT REACHED: {command.line}")
        else:
            lines.append(f"{command.name}: {outcome.verdict}: {command.line}")
            lines.append(f"  {outcome.detail}, {outcome.seconds:.0f} s"
                         + ("" if gate else f", {len(outcome.calls)} syscalls"))
            lines += output_tail(outcome.output)
            if outcome.verdict != "PASS":
                failed.append(f"{command.name} {outcome.verdict} ({outcome.detail})")
            if outcome.verdict != "PASS" and not gate:
                lines.append(f"  its last {LAST_CALLS} syscalls:")
                lines += [f"    {call.describe(table)} = {call.answer()}"
                          for call in outcome.calls[-LAST_CALLS:]]
        reference = host.get(command.name)
        if reference is not None:
            lines.append(f"  the same command on host Linux: {reference.verdict} "
                         f"({reference.detail}), {blame(outcome, reference)}")
            if reference.verdict != "PASS":
                lines += output_tail(reference.output)
    if not gate:
        lines += syscall_lists(outcomes, unimplemented, log, table)
    elif failed:
        lines.append("`make cpython-canary-qemu` gives the syscalls of these commands")
    passed = not failed
    lines.append(f"{'PASS' if passed else 'FAIL'} {LABEL}: "
                 + (f"{len(commands)} of {len(commands)} commands" if passed
                    else "; ".join(failed)))
    return lines, passed


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--kernel", type=Path,
                        default=REPO_ROOT / "kernel/build/qemu/kernel-production.elf")
    parser.add_argument("--image", type=Path,
                        default=REPO_ROOT / "_build/cpython-canary/ext2.img")
    parser.add_argument("--stage", type=Path,
                        default=REPO_ROOT / "_build/cpython-canary/stage",
                        help="the unpacked tree the host reference runs in")
    parser.add_argument("--run", action="append", metavar="COMMAND", default=[],
                        help="run this instead of the usual commands; repeatable. "
                             "One program and its arguments, judged by its exit status")
    parser.add_argument("--host-only", action="store_true",
                        help="only the host reference: does the image's content work?")
    parser.add_argument("--gate", action="store_true",
                        help="the commands' verdicts alone, without QEMU's syscall log and DDB")
    parser.add_argument("--no-host", action="store_true",
                        help="no host reference after a failure")
    parser.add_argument("--boot-seconds", type=int, default=180,
                        help="silence on the UART that ends the wait for the shell")
    parser.add_argument("--stall-seconds", type=int, default=300)
    parser.add_argument("--limit-seconds", type=int, default=1800,
                        help="for each command")
    parser.add_argument("--progress-seconds", type=int, default=15)
    args = parser.parse_args()
    for name in ("kernel", "image", "stage"):
        setattr(args, name, getattr(args, name).resolve())
    if min(args.boot_seconds, args.stall_seconds, args.limit_seconds,
           args.progress_seconds) <= 0:
        parser.error("every limit must be positive")
    commands = ([Command(f"run{index}", shlex.split(line))
                 for index, line in enumerate(args.run, 1)] or
                usual_commands(args.stage) +
                [Command(*command) for command in (() if args.gate else L2_COMMANDS)])
    if not all(command.argv and command.line.isascii() for command in commands):
        parser.error("--run takes an ASCII command")

    root = Path(os.environ.get("TAKIBI_LANE_ARTIFACT_ROOT", REPO_ROOT / "_build"))
    artifacts = root.resolve() / "cpython-canary-qemu"
    artifacts.mkdir(parents=True, exist_ok=True)
    if args.host_only:
        failed = 0
        for command in commands:
            outcome = run_host(args, command, artifacts)
            failed += outcome.verdict != "PASS"
            say(f"host {command.name}: {outcome.verdict}: {command.line}: {outcome.detail}, "
                f"{outcome.seconds:.0f} s")
            print("\n".join(output_tail(outcome.output)), flush=True)
        print(f"{'FAIL' if failed else 'PASS'} {LABEL}, host reference: "
              f"{len(commands) - failed} of {len(commands)} commands")
        return 1 if failed else 0

    for path in (args.kernel, args.image):
        if not path.is_file():
            parser.exit(1, f"error: no {path}; run `make cpython-canary-qemu`\n")
    # Hold the guest's vCPUs before any deadline starts (#719).
    lease(shell_vcpus())
    churn.RESYNC_SECONDS = churn.RESYNC_SECONDS_BY_PLATFORM["qemu"]
    table = qemu_syscall_log.argument_table()
    outcomes, unimplemented, problem, log = run_guest(args, commands, artifacts, table)
    host = {}
    if not args.no_host:
        for command in commands:
            outcome = outcomes.get(command.name)
            if outcome is None or outcome.verdict != "PASS":
                say(f"{command.name}: running it on host Linux for reference")
                host[command.name] = run_host(args, command, artifacts)
    lines, passed = report(commands, outcomes, unimplemented, problem, log, host, table,
                           args.gate)
    (artifacts / "report.txt").write_text("\n".join(lines) + "\n", encoding="ascii",
                                          errors="replace")
    print("\n".join(lines))
    kept = "transcript and report" if args.gate else "transcript, syscall list and report"
    print(f"{kept}: {os.path.relpath(artifacts, REPO_ROOT)}/")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
