#!/usr/bin/env python3
"""Positive and failure-specific controls for the ash /bin inventory check."""

from control_patch import replace_once
from pathlib import Path

import check_ash_bin_inventory as check
from pass_line import report_pass


ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    controls = []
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
    names = check.image_bin_names(makefile)
    assert names == check.expected_bin_names(stdin, expected)
    assert check.busybox_sleep_probe_is_real(makefile, stdin, workload,
                                             syscall, process)
    controls.append("current tree")
    injected = replace_once(makefile, "$(KERNEL_SHELL_EXT2_IMAGE):", "\tE2FSPROGS_FAKE_TIME=1700000000 e2cp fixture "
        "$@.$(MAKE_PID).tmp:/bin/new-fixture\n\n$(KERNEL_SHELL_EXT2_IMAGE):")
    assert "new-fixture" in check.image_bin_names(injected)
    assert check.image_bin_names(injected) != check.expected_bin_names(
        stdin, expected)
    controls.append("added image entry")
    removed = replace_once(expected, "peer-spin\n", "")
    assert names != check.expected_bin_names(stdin, removed)
    controls.append("missing expected entry")
    try:
        check.image_bin_names(replace_once(makefile, "$@.$(MAKE_PID).tmp:/bin/peer-spin", "$@.$(MAKE_PID).tmp:/bin/peer-spin.extra-syntax"))
    except ValueError:
        # A valid new name is not an unsupported command, so test a malformed
        # path spelling instead below.
        raise AssertionError("valid image name was refused")
    malformed = replace_once(makefile, "$@.$(MAKE_PID).tmp:/bin/peer-spin", "$@.$(MAKE_PID).tmp:/bin/peer-spin/child")
    try:
        check.image_bin_names(malformed)
    except ValueError:
        pass
    else:
        raise AssertionError("unrecognized /bin recipe syntax was accepted")
    controls.append("unrecognized recipe")
    wrong_applet = replace_once(makefile, "link /bin/busybox.static /bin/sleep", "link /bin/busybox-extras /bin/sleep")
    assert not check.busybox_sleep_probe_is_real(
        wrong_applet, stdin, workload, syscall, process)
    no_applet = replace_once(stdin, "/bin/sleep 1 >/dev/null", "/bin/spin")
    assert not check.busybox_sleep_probe_is_real(
        makefile, no_applet, workload, syscall, process)
    no_guard_reap = replace_once(stdin, 'wait "$placement_guard_pid"\n', "")
    assert not check.busybox_sleep_probe_is_real(
        makefile, no_guard_reap, workload, syscall, process)
    no_identity = replace_once(workload, 'bs"/bin/sleep\\0"', 'bs"/bin/spin\\0"')
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin, no_identity, syscall, process)
    truncated_identity = replace_once(workload, "command_line[0..<11]", "command_line[0..<9]")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin, truncated_identity, syscall, process)
    controls.append("BusyBox target and same-process placement evidence")
    sample_start = workload.index(
        "fn workload_ordinary_placement_note_syscall(number: usize) {")
    sample_end = workload.index(
        "\nprivate fn workload_ordinary_placement_report", sample_start)
    sample = workload[sample_start:sample_end]
    no_real_cpu = replace_once(sample, "let raw_cpu: usize = cpu_id();", "let raw_cpu: usize = 1;")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin,
        workload[:sample_start] + no_real_cpu + workload[sample_end:],
        syscall, process)
    no_peer_check = replace_once(sample, "if (raw_cpu == 0 || raw_cpu >= KERNEL_MAX_CORES) { return; }", "if (raw_cpu >= KERNEL_MAX_CORES) { return; }")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin,
        workload[:sample_start] + no_peer_check + workload[sample_end:],
        syscall, process)
    fabricated_refined_cpu = replace_once(sample, "let cpu: {0..<KERNEL_MAX_CORES as usize} = raw_cpu;", "let cpu: {0..<KERNEL_MAX_CORES as usize} = 1;")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin,
        workload[:sample_start] + fabricated_refined_cpu +
        workload[sample_end:], syscall, process)
    no_run_guard = replace_once(process, "fn kernel_process_current_parent_pid(\n"
        "        guard: borrow ProcessRunGuard[&scheduled_process_run_lock]) "
        "-> usize {", "fn kernel_process_current_parent_pid() -> usize {")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin, workload, syscall, no_run_guard)
    prepare = process.index("fn kernel_process_syscall_migration_prepare(")
    commit = process.index("fn kernel_process_migrate_current(", prepare)
    for start in (prepare, commit):
        rest = process[start:]
        no_affinity_gate_lock = replace_once(
            rest[:rest.index("kernel_process_cpu_allows_slot(guard, here, slot)")],
            "let guard = process_run_lock();", "let guard = unavailable_lock();")
        changed = process[:start] + no_affinity_gate_lock + rest[
            rest.index("kernel_process_cpu_allows_slot(guard, here, slot)"):]
        assert not check.busybox_sleep_probe_is_real(
            makefile, stdin, workload, syscall, changed)
    check_call = "kernel_process_migrate_current(pending, original)"
    no_commit = replace_once(syscall, check_call, "unreviewed_affinity_commit()")
    assert not check.busybox_sleep_probe_is_real(
        makefile, stdin, workload, no_commit, process)
    controls.append("actual CPU-source and run-lock-token controls")
    report_pass("ash-bin-inventory controls",
                "current inventory passes; additions, omissions, and "
                "unrecognized image commands, a non-BusyBox sleep target, "
                "a wait-PID fixture, a truncated sleep identity, and lost "
                "same-process placement evidence, a fabricated CPU sample, "
                "a missing peer check, a fabricated refined CPU, and an "
                "unguarded process snapshot or peer-affinity gate are "
                "refused",
                controls=len(controls))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
