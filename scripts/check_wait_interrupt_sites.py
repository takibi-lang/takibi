#!/usr/bin/env python3
"""Every WaitInterrupt producer in the syscall layer is a reviewed one.

SyscallAction::WaitInterrupt keeps the calling process Running while its CPU
waits for an interrupt and reruns the syscall. That is right only for a short,
transient condition another CPU ends on its own (a listener claim, an ext2
mutation in flight, a zombie whose CPU has not left its stack). A wait for an
event -- UART RX or TX, a frame, a deadline, a signal -- must Block on its wake
source instead: a Running process in an EL1 retry loop is the shape behind
#840's DDB failures and #866.

This check counts, per function of kernel/kernel/syscall.tkb, the `return`
statements that produce WaitInterrupt (or SyscallIoResult::InterruptWait or
SyscallDeadlineResult::WaitInterrupt), and requires the counts to equal
ALLOWED below, each with its reason. A new producer fails until someone writes
down why it is not an event wait; a removed one fails until its entry goes.

GitHub issue #1677: the rerun never leaves the CPU and EL1 is not preempted
(#1626), so each entry also says why what it waits for cannot be a process
Ready on the same CPU (the #1647 shape, kernel/models/Ext2PollReader.tla).
docs/WAIT_INTERRUPT_1677.md has the audit; an entry without that answer is
refused. The controls in main() plant an unlisted producer, a stale entry
and an entry with no same-CPU answer.
"""

import re
import sys
from pathlib import Path

from pass_line import report_pass
from source_scan import code_only, function_header

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "kernel" / "kernel" / "syscall.tkb"

PRODUCER = re.compile(
    r"return\b[^;]*\b(SyscallAction::WaitInterrupt|SyscallIoResult::InterruptWait"
    r"|SyscallDeadlineResult::WaitInterrupt)\b")
FUNCTION = function_header()

PASS_THROUGH = "a pass-through: the answer of the producer it forwards"
NO_PROCESS = ("no current process slot (a boot probe), so no process is "
              "waiting or waited for")

# function -> (count, reason, why it cannot wait on a process Ready on the
# same CPU, #1677)
ALLOWED = {
    "kernel_syscall_dispatch_action": (
        5, "transient: ext2 mutation in flight (including getdents without an "
           "ordinary EL0 frame), listener claim busy, and the pass-through of "
           "an exit with no successor (#638 R2, D31)",
        "ext2 NoFrame: boot probes only, read once; listener claim: its "
        "holder's claimed call has no may_block and releases on its own CPU; "
        "exit: no longer produced (ExitSwitch::Idle)"),
    "syscall_wait_child": (
        3, "transient: wait4 and waitid, zombie stack held, zombie pick "
           "race (#1563 moved the arm out of kernel_syscall_dispatch_action), "
           "or another thread reaped the child first (#2373)",
        "zombie stack: released at the owning CPU's switch before this CPU "
        "runs the parent; zombie pick race and lost child: wait on nothing"),
    "syscall_connect": (
        1, "transient: another call has the socket claimed for a moment, as "
           "at bind (#2379)",
        "socket claim: its holder's claimed call has no may_block and "
        "releases on its own CPU"),
    "syscall_ppoll_rewound": (
        1, "pass-through: hands syscall_ppoll_dispatch's own WaitInterrupt "
           "on unchanged (#1957 slice 2b moved it out of "
           "kernel_syscall_dispatch_action)", PASS_THROUGH),
    "syscall_ppoll_in_place": (
        1, "pass-through: hands syscall_ppoll_dispatch's own WaitInterrupt "
           "on unchanged, after restoring the ppoll sigmask (#1957)",
        PASS_THROUGH),
    "syscall_ppoll_dispatch": (
        1, "invalid-slot fallback: no scheduled process to block", NO_PROCESS),
    "syscall_read_uart": (
        1, "invalid-slot fallback: no scheduled process to block", NO_PROCESS),
    "syscall_io_action": (
        1, "maps syscall_read_uart's invalid-slot fallback", PASS_THROUGH),
    "syscall_finish_write": (
        1, "pass-through: hands a write's own WaitInterrupt on unchanged "
           "(#1042)", PASS_THROUGH),
    "syscall_io_action_nosignal": (
        1, "pass-through: hands a send's own InterruptWait to "
           "syscall_io_action unchanged (#1113)", PASS_THROUGH),
    "syscall_readv_current": (
        1, "pass-through: hands a segment's own InterruptWait to "
           "syscall_io_action unchanged", PASS_THROUGH),
    "syscall_writev_current": (
        1, "pass-through: hands a segment's own InterruptWait to "
           "syscall_io_action unchanged", PASS_THROUGH),
    "syscall_signal_deliver": (
        1, "pass-through of an exit with no successor", PASS_THROUGH),
}


def producers(text):
    counts = {}
    function = None
    for line in code_only(text).splitlines():
        match = FUNCTION.match(line)
        if match:
            function = match.group(1)
        if PRODUCER.search(line):
            counts[function] = counts.get(function, 0) + 1
    return counts


def problems(counts, allowed_table=ALLOWED):
    failures = []
    for function in sorted(set(counts) | set(allowed_table)):
        found = counts.get(function, 0)
        entry = allowed_table.get(function, (0, "", ""))
        if found != entry[0]:
            failures.append(
                f"{function}: {found} WaitInterrupt return(s), {entry[0]} "
                "allowed. An event wait must Block on its wake source "
                "(#866); a transient retry needs an ALLOWED entry with its "
                "reason in scripts/check_wait_interrupt_sites.py")
        if function in allowed_table and (len(entry) < 3 or not entry[-1].strip()):
            failures.append(
                f"{function}: no answer to why its rerun cannot wait on a "
                "process Ready on the same CPU (#1677, "
                "docs/WAIT_INTERRUPT_1677.md)")
    return failures


def controls(text, counts):
    """An unlisted producer, a stale entry and an entry without the #1677
    answer must each be refused. Returns (failures, cases run)."""
    failed = []
    cases = [
        ("an unlisted WaitInterrupt producer was accepted",
         lambda: problems(producers(planted))),
        ("a stale ALLOWED entry was accepted",
         lambda: problems(counts, {**ALLOWED, "gone_function": (1, "x", "y")})),
        ("an entry with no same-CPU answer was accepted",
         lambda: problems(counts, unanswered)),
    ]
    planted = text + "\nfn planted_wait() -> SyscallAction {\n" \
        "    return SyscallAction::WaitInterrupt;\n}\n"
    unanswered = {name: entry[:2] + ("",) for name, entry in ALLOWED.items()}
    for message, refused in cases:
        if not refused():
            failed.append(message)
    return failed, len(cases)


def main():
    text = SOURCE.read_text()
    counts = producers(text)
    failures = problems(counts)
    control_failures, control_count = controls(text, counts)
    failures += [f"control: {line}" for line in control_failures]
    if failures:
        for failure in failures:
            print(f"FAIL wait-interrupt-sites: {failure}")
        return 1
    report_pass("wait-interrupt-sites",
                f"{sum(counts.values())} reviewed WaitInterrupt return(s) in "
                f"{len(counts)} function(s), each with its same-CPU answer "
                f"(#1677); {control_count} controls refused",
                functions=len(counts), returns=sum(counts.values()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
