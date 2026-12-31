#!/usr/bin/env python3
"""Compile reverted fixes against the real kernel; each must be refused (#2868).

A QEMU negative control puts a fixed defect back and requires the boot to fail.
Where the kernel build already refuses the defect (a type rule, a lint or the
allowed-callers table), this compiles the defect and requires that refusal.
Each case is the defect as an ordinary change would write it, with no edit that
only exists to cross the boundary refusing it: a kernel that weakens that
boundary then compiles the case, and this fails.

Run after kernelbuild with the built compiler and the QEMU root source list.
"""

from __future__ import annotations

import argparse
from pathlib import Path

from build_qemu_net_wake_control import AFTER as NET_WAKE_AFTER
from build_qemu_net_wake_control import BEFORE as NET_WAKE_BEFORE
from build_qemu_race_window import RACE_1481_PUBLISH, RACE_1481R_RESTORE
from build_qemu_race_window import WINDOWS
from kernel_compile_flags import kernel_compile_flags
from layout_text import layout_replace_once
from overlay_jobs import run_overlay_cases
from pass_line import CaseCount, report_pass


def without_expect(text: str) -> str:
    """TEXT without its #[expect] lines: the overlay's own boundary crossing."""
    return "".join(line for line in text.splitlines(keepends=True)
                   if not line.lstrip().startswith("#[expect("))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("sources", nargs="+")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    compiler = args.compiler.resolve()
    allowed_callers = repo / "scripts/allowed_callers.tsv"

    def read(path):
        return (repo / path).read_text(encoding="ascii")

    cases = []

    # GitHub issue #603: a Running process left holding a ChildExit wait. The
    # wait is now the payload of the process state, which only its own file
    # writes.
    process = Path("kernel/kernel/process.tkb")
    cases.append((
        "603: a wait left on a Running process", process,
        read(process) + """
private fn reverted_control_603(
        current: borrow ProcessCurrent[process, ProcessState::Running]) {
    scheduled_process_record_current(current).state.value =
        ProcessRecordState::Resuming(0);
}
""",
        ("field 'ProcessStateCell.value' is private to",)))

    # GitHub issue #651: a probe window bounded by wall time, which expires
    # while the peer's vCPU has not run. The race-window overlay of the same
    # name says why it weakens the bound; this is its text without that.
    window = Path("kernel/lib/peer_tick_window.tkb")
    _, bounded, by_wall_time = WINDOWS["651"]["check"]
    cases.append((
        "651: a peer window bounded by wall time", window,
        layout_replace_once(read(window), bounded, without_expect(by_wall_time)),
        ("peer_tick_window_open lost its peer-tick bound",)))

    # #638 stage 8: an IRQ return that ignores the preempt count. A switch
    # takes the proof that the count is zero, which only the return hook may
    # take back (scripts/allowed_callers.tsv).
    _, consulted, ignored = WINDOWS["638-no-consult"]["check"]
    cases.append((
        "638: an IRQ return that ignores the preempt count", process,
        layout_replace_once(read(process), consulted, ignored),
        ("preempt-count-zero-adopt-callers: kernel/kernel/process.tkb",)))

    # GitHub issue #829: core 0's tick walks every core's tick-wake list, as
    # before the per-CPU lists: the uart-wake lane's generated control kernel.
    # The fixed_core lint refuses the core comparison.
    tick = Path("kernel/kernel/tick.tkb")
    cases.append((
        "829: core 0's tick wakes every core's sleepers", tick,
        layout_replace_once(read(tick), NET_WAKE_BEFORE, without_expect(NET_WAKE_AFTER)),
        ("names a fixed core",)))

    # GitHub issue #635: a terminal settings commit that drops the wake of a
    # reader already asleep. The install owes the wake as a linear view.
    syscall = Path("kernel/kernel/syscall.tkb")
    cases.append((
        "635: a settings commit that drops the reader wake", syscall,
        layout_replace_once(
            read(syscall),
            "            kernel_process_terminal_settings_wake(guard, owed);\n", ""),
        ("linear value 'owed' is never consumed",)))

    # The same defect spelled as ending the owed wake without doing it.
    cases.append((
        "635: a settings commit that ends the owed wake itself", syscall,
        layout_replace_once(
            read(syscall),
            "            kernel_process_terminal_settings_wake(guard, owed);\n",
            "            terminal_wake_owed_settle(owed);\n"),
        ("terminal-wake-owed-settle-callers: kernel/kernel/syscall.tkb",)))

    # GitHub issue #1481: a parked retry of a connection lock that did not
    # publish itself, so the holder's release wakes nobody. The retry takes
    # the publication.
    tcp = Path("kernel/net/tcp.tkb")
    _, published, _ = WINDOWS["1481-selected-busy"]["check"]
    cases.append((
        "1481: a parked retry that did not publish the waiter", tcp,
        layout_replace_once(read(tcp), published,
                            published.replace(RACE_1481_PUBLISH, "")),
        ("Unbound variable: published",)))

    # GitHub issue #1481: a refused wait registration that consumes the fatal
    # signal it held. The retry of the exit takes evidence that the signal is
    # pending again.
    cases.append((
        "1481: a refused registration that consumes the fatal signal", syscall,
        layout_replace_once(
            read(syscall), RACE_1481R_RESTORE,
            "                    let lost: usize = taken_signal_delivered(ending);\n"),
        ("Unbound variable: rearmed",)))

    def judge(case, result):
        name, _, _, expected = case
        output = result.stdout + result.stderr
        if result.returncode != 0 and all(part in output for part in expected):
            return None
        return (f"FAIL reverted-controls: {name}: status={result.returncode}; "
                f"expected a refusal with {expected}\n{output}")

    failures = run_overlay_cases(
        repo, "takibi-reverted-controls-", cases,
        lambda case: (case[1], case[2]),
        lambda overlay: [str(compiler), *args.sources, *kernel_compile_flags(),
                         "--kernel-allowed-callers", str(allowed_callers),
                         "--internal-allow-unused", "-o", str(overlay / "check.o")],
        judge)
    ran = CaseCount()
    for failure in failures:
        ran.note()
        if failure is not None:
            print(failure)
    if any(failures):
        return 1
    report_pass("reverted-controls",
                f"{ran.ran} reverted fixes are refused by the compiler", cases=ran.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
