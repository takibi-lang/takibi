#!/usr/bin/env python3
"""Keep ash's /bin listing in step with the rootfs image recipe."""

from pathlib import Path
import re

from pass_line import report_pass


ROOT = Path(__file__).resolve().parent.parent
BIN_COMMAND = "/bin/ls /bin"
FIRST_COMMANDS = (
    "x=; /bin/ls",
    "/bin/ls -a",
    BIN_COMMAND,
    "/bin/ls /many",
)


def peer_affinity_gate_is_guarded(syscall: str, process: str) -> bool:
    dispatch = syscall.find("fn kernel_syscall_dispatch(")
    prepare = syscall.find("kernel_process_syscall_migration_prepare(generation)",
                           dispatch)
    commit = syscall.find("kernel_process_migrate_current(pending, original)",
                          prepare)
    body = syscall.find("kernel_syscall_dispatch_action(is_syscall, &call, frame,", commit)
    start = process.find("fn kernel_process_syscall_migration_prepare(")
    middle = process.find("fn kernel_process_migrate_current(", start)
    end = process.find("must_use variant ProcessAffinityResult", middle)
    if not (0 <= dispatch < prepare < commit < body and
            0 <= start < middle < end):
        return False
    affinity_check = "kernel_process_cpu_allows_slot(guard, here, slot)"
    return all(
        0 <= gate.find("let guard = process_run_lock();") <
        gate.find(affinity_check) <
        gate.find("process_run_unlock(guard);", gate.find(affinity_check))
        for gate in (process[start:middle], process[middle:end])
    )


def image_bin_names(makefile: str) -> list[str]:
    start = makefile.index("$(KERNEL_EXT2_IMAGE):")
    end = makefile.index("$(KERNEL_SHELL_EXT2_IMAGE):", start)
    names = []
    for line in makefile[start:end].splitlines():
        if "e2cp " in line and ":/bin/" in line:
            match = re.search(r"\.tmp:/bin/([\w.-]+)(?:\s|$)", line)
        elif "link " in line and re.search(r"link .* /bin/", line):
            match = re.search(r"\blink /bin/[\w.-]+ /bin/([\w.-]+)'", line)
        else:
            continue
        if match is None:
            raise ValueError(f"unrecognized /bin image command: {line.strip()}")
        names.append(match.group(1))
    if not names or len(names) != len(set(names)):
        raise ValueError("/bin image names are empty or duplicated")
    return sorted(names)


def busybox_sleep_probe_is_real(makefile: str, stdin: str,
                                workload: str, syscall: str,
                                process: str) -> bool:
    sleep_alias = re.compile(
        r"\blink /bin/busybox\.static /bin/sleep'\s+\$@\.\$\(MAKE_PID\)\.tmp")
    commands = tuple(line for line in stdin.splitlines()
                     if line and not line.startswith("#"))
    observer = syscall.find(
        "workload_ordinary_placement_note_syscall(number);")
    dispatcher = syscall.find(
        "kernel_process_syscall_migration_prepare(generation)", observer)
    sample_start = workload.find(
        "fn workload_ordinary_placement_note_syscall(number: usize) {")
    sample_end = workload.find(
        "\nprivate fn workload_ordinary_placement_report", sample_start)
    sample = (workload[sample_start:sample_end]
              if sample_start >= 0 and sample_end > sample_start else "")
    return (
        sum(bool(sleep_alias.search(line)) for line in makefile.splitlines()) == 1
        and "/etc/placement-guard >/dev/null &" in commands
        and "/bin/sleep 1 >/dev/null" in commands
        and commands.index("/etc/placement-guard >/dev/null &") <
            commands.index("/bin/sleep 1 >/dev/null")
        and "placement_guard_pid=$!" in commands
        and 'wait "$placement_guard_pid"' in commands
        and "/etc/placement-report" in commands
        and 'slice_eq(command_line[0..<11], bs"/bin/sleep\\0")' in workload
        and "kernel_process_parent_is_root_locked(guard)" in workload
        and "kernel_process_current_affinity_mask(guard) == 0" in sample
        and "kernel_process_online_mask() & (1 << cpu)" in sample
        and "kernel_process_current_parent_pid(guard)" in sample
        and "ordinary_busybox_peer_parent_pid" in workload
        and "let raw_cpu: usize = cpu_id();" in sample
        and "if (raw_cpu == 0 || raw_cpu >= KERNEL_MAX_CORES) { return; }"
            in sample
        and "let cpu: {0..<KERNEL_MAX_CORES as usize} = raw_cpu;" in sample
        and "number != AARCH64_NR_NANOSLEEP" in workload
        and "number != AARCH64_NR_CLOCK_NANOSLEEP" in workload
        and re.search(
            r"fn kernel_process_current_parent_pid\(\s*"
            r"guard: borrow ProcessRunGuard\[&scheduled_process_run_lock\]\)"
            r" -> usize", process)
            is not None
        and re.search(
            r"fn kernel_process_current_affinity_mask\(\s*"
            r"guard: borrow ProcessRunGuard\[&scheduled_process_run_lock\]\)"
            r" -> usize", process)
            is not None
        and peer_affinity_gate_is_guarded(syscall, process)
        and observer >= 0 and dispatcher > observer
    )


def expected_bin_names(stdin: str, expected: str) -> list[str]:
    commands = tuple(line for line in stdin.splitlines()
                     if line and not line.startswith("#"))
    if commands[:4] != FIRST_COMMANDS:
        raise ValueError("ash's initial ls commands changed; update this check")
    lines = expected.splitlines()
    try:
        root_end = lines.index(".")
        root = lines[:root_end]
        bin_start = 2 * root_end + 2
        if lines[root_end:bin_start] != [".", "..", *root]:
            raise ValueError("ash's two root listings no longer agree")
        bin_end = lines.index("entry-00", bin_start)
    except ValueError as error:
        raise ValueError("ash listing boundaries changed") from error
    return lines[bin_start:bin_end]


def main() -> int:
    makefile = (ROOT / "Makefile").read_text(encoding="ascii")
    stdin = (ROOT / "kernel/tests/common/ash/ash.stdin").read_text(
        encoding="ascii")
    expected = (ROOT / "kernel/tests/common/ash/ash.expected").read_text(
        encoding="ascii")
    workload = (ROOT / "kernel/kernel/workload_evidence.tkb").read_text(
        encoding="ascii")
    syscall = (ROOT / "kernel/kernel/syscall.tkb").read_text(
        encoding="ascii")
    process = (ROOT / "kernel/kernel/process.tkb").read_text(
        encoding="ascii")
    try:
        actual = image_bin_names(makefile)
        listed = expected_bin_names(stdin, expected)
    except ValueError as error:
        print(f"FAIL ash-bin-inventory: {error}")
        return 1
    if actual != listed:
        missing = sorted(set(actual) - set(listed))
        stale = sorted(set(listed) - set(actual))
        print("FAIL ash-bin-inventory: /bin listing differs from image recipe; "
              f"missing={missing} stale={stale}")
        return 1
    if not busybox_sleep_probe_is_real(
            makefile, stdin, workload, syscall, process):
        print("FAIL ash-bin-inventory: ordinary placement no longer observes "
              "the real BusyBox sleep child from ash")
        return 1
    report_pass("ash-bin-inventory",
                f"ash lists all {len(actual)} /bin image entries in order; "
                "the peer-placement job is the real BusyBox sleep applet",
                entries=len(actual))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
