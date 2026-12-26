#!/usr/bin/env python3
"""Keep the peer-filesystem verdict tied to real cross-CPU exclusion."""

from layout_text import LayoutSource
from control_patch import replace_once
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent


def sources() -> dict[str, str]:
    names = [
        "kernel/drivers/block/memory.tkb",
        "kernel/drivers/block/device_lock.tkb",
        "kernel/drivers/block/block_slot.tkb",
        "kernel/kernel/workload_evidence.tkb",
        "kernel/kernel/test_control_evidence.tkb",
        "kernel/kernel/process.tkb",
        "kernel/arch/arm64/kernel/peer_read.tkb",
        "kernel/tests/common/views/peer_filesystem.expected",
        "kernel/tests/common/views/peer_filesystem.filter",
        "scripts/run_kernel_qemutest.sh",
        "scripts/run_kernel_hwtest_rpi5.sh",
    ]
    return {name: (ROOT / name).read_text() for name in names}


def problems(tree: dict[str, str]) -> list[str]:
    tree = {name: LayoutSource(text) for name, text in tree.items()}
    memory = tree["kernel/drivers/block/memory.tkb"]
    device_lock = tree["kernel/drivers/block/device_lock.tkb"]
    block_slot = tree["kernel/drivers/block/block_slot.tkb"]
    evidence = tree["kernel/kernel/workload_evidence.tkb"]
    # GitHub issue #1743: the workload-progress tags are the test root's.
    syscall = tree["kernel/kernel/test_control_evidence.tkb"]
    process = tree["kernel/kernel/process.tkb"]
    payload = tree["kernel/arch/arm64/kernel/peer_read.tkb"]
    expected = tree["kernel/tests/common/views/peer_filesystem.expected"]
    view_filter = tree["kernel/tests/common/views/peer_filesystem.filter"]
    result = []

    lock_shape = (
        "match block_device_try_take() { "
        "BlockDeviceTry::Taken(guard) => { return guard; } "
        "BlockDeviceTry::Busy => { "
        "block_note_call(slot, block_device_waits as []AtomicWord); "
        "return block_device_take_unaccounted(); } }")
    if lock_shape not in memory:
        result.append("device acquisition does not record a failed first try")
    for shape in (
        "if (task_mutex_trylock(&block_device_lock) == false) { return BlockDeviceTry::Busy; }",
        "task_mutex_acquire(&block_device_lock);",
        "task_mutex_release(&block_device_lock);",
    ):
        if shape not in device_lock:
            result.append("device authority provider lost its real acquisition/release")
    # GitHub issue #638: the counters are per BlockSlot. The verdict reads
    # them by core number, which is right only while a CPU's operations take
    # the slot its number names first.
    # The hint is the current CPU (memory.tkb), tried first (block_slot.tkb).
    slot_hint = (
        "    if (hint < KERNEL_MAX_CORES) {\n"
        "        let preferred: {0..<KERNEL_MAX_CORES as usize} = hint;\n"
        "        if (atomic_word_compare_exchange(&block_slot_words[preferred], 0, 1)) {")
    if ("return block_slot_acquire_from(cpu_id());" not in memory
            or slot_hint not in block_slot):
        result.append("the block slot acquire no longer tries the current "
                      "cpu's slot first, so per-slot counters do not name cores")
    for condition in (
        "block_read_call_count(SECONDARY_CORE_ID) == 0",
        "block_device_wait_count(0) == 0",
        "block_device_wait_count(SECONDARY_CORE_ID) == 0",
    ):
        if condition not in evidence:
            result.append(f"verdict no longer rejects missing {condition}")
    # GitHub issue #581: the reader's placement is its own affinity mask now,
    # not a pair of per-pid branches in the kernel's admission rule. It used
    # to need those because its openat and read were outside the peer-safety
    # table and the table could not admit it; they are in the table, so what
    # holds it on CPU 1 -- and therefore off core 0, which is what makes the
    # device contention two-sided -- is the pin below.
    # The literal pin appears in the console writer too, so the reader's is
    # named by the line that follows only it.
    reader_pin = ("if (peer_pin(peer_cpu) == false) "
                  "{ svc5_plain(EXIT_SYSCALL, 1, 0, 0, 0, 0); }\n"
                  "    // Do not spend the bounded read attempts")
    if reader_pin not in payload:
        result.append("the peer reader no longer pins itself to the cpu its "
                      "progress handler names")
    core_reader_pin = (
        "if (peer_pin(0) == false) "
        "{ svc5_plain(EXIT_SYSCALL, 1, 0, 0, 0, 0); }\n"
        "    while (peer_read_cpu() != 0) {}")
    if core_reader_pin not in payload:
        result.append("the competing reader still assumes an unset affinity "
                      "mask keeps it on core 0")
    core_ready_call = (
        "if (svc5_plain(WORKLOAD_PROGRESS_SYSCALL, PEER_CORE_READY_TAG,")
    peer_ready_call = (
        "if (svc5_plain(WORKLOAD_PROGRESS_SYSCALL, PEER_READ_READY_TAG,")
    if core_ready_call not in payload:
        result.append("the core reader no longer waits for the peer's pinned "
                      "arrival")
    if peer_ready_call not in payload:
        result.append("the peer reader no longer waits for the core reader's "
                      "pinned arrival")
    if ("fn workload_peer_core_read_ready() -> usize" not in evidence or
            "fn workload_peer_read_peer_ready() -> usize" not in evidence):
        result.append("the kernel no longer records both pinned arrivals")
    for route in (
        "if (x0 == 10) { return TestControlAnswer::Resume(workload_peer_core_read_ready()); }",
        "if (x0 == 11) { return TestControlAnswer::Resume(workload_peer_read_peer_ready()); }",
    ):
        if route not in syscall:
            result.append("a reader-arrival tag no longer reaches its "
                          "kernel rendezvous")
    if ("return (kernel_process_online_mask() & (1 << bit)) != 0;"
            not in process):
        result.append("an unset affinity mask no longer admits every online cpu")
    if "workload_busy_secondary_candidate" in process or \
            "workload_busy_primary_candidate" in process:
        result.append("scheduler still carries a per-pid placement policy")
    # Both readers open the file afresh, each through the wrapper (#2137).
    if payload.count('el0_openat(0, bs"/peer-read.bin\\0", 0, 0)') != 2:
        result.append("a reader of the peer payload no longer opens the file")
    for operation in ("READ_SYSCALL", "CLOSE_SYSCALL"):
        if operation not in payload:
            result.append(f"peer payload no longer performs {operation}")
    for shape in (
        "const PEER_READ_CHUNK: usize = 1024;",
        "const PEER_READ_CHUNKS: usize = 96;",
        "while (peer_read_cpu() != peer_cpu) {}",
        "while (peer_read_cpu() != 0) {}",
    ):
        if shape not in payload:
            result.append(f"payload placement or bounded-read shape changed: {shape}")
    if "tag == atomic_word_load(&workload_busy_pair.peer_exit_tag)" not in evidence:
        result.append("post-reap routing no longer survives pid reuse")
    marker = expected.strip()
    if marker != (
        "workload: peer read 98304 pattern bytes; block device mutex "
        "contended on both cpus"
    ):
        result.append("expected verdict changed")
    if view_filter.strip() != "^workload: peer read 98304 pattern bytes":
        result.append("view no longer selects the verdict")
    final_marker = (
        "peer user console: record=17/17 "
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    )
    for runner in (
        "scripts/run_kernel_qemutest.sh",
        "scripts/run_kernel_hwtest_rpi5.sh",
    ):
        if f"--stop-marker '{final_marker}'" not in tree[runner]:
            result.append(f"{runner} can stop before the verdict")
    return result


def main() -> int:
    tree = sources()
    found = problems(tree)
    if found:
        for problem in found:
            print(f"ERROR peer-filesystem-control: {problem}")
        return 1

    controls = []
    mutations = {
        "exclusion": ("kernel/drivers/block/device_lock.tkb", "task_mutex_trylock", "removed_trylock"),
        "blocking exclusion": ("kernel/drivers/block/device_lock.tkb", "task_mutex_acquire", "removed_acquire"),
        "release": ("kernel/drivers/block/device_lock.tkb", "task_mutex_release", "removed_release"),
        "wait accounting": ("kernel/drivers/block/memory.tkb", "block_note_call(slot, block_device_waits as []AtomicWord);", "removed_wait_accounting();"),
        "slot hint": ("kernel/drivers/block/memory.tkb", "return block_slot_acquire_from(cpu_id());", "return block_slot_acquire_from(0);"),
        "cpu0 wait": ("kernel/kernel/workload_evidence.tkb", "block_device_wait_count(0) == 0 ||", "removed_cpu0_wait == 0 ||"),
        "secondary id": ("kernel/kernel/workload_evidence.tkb", "block_read_call_count(SECONDARY_CORE_ID) == 0 ||", "block_read_call_count(1) == 0 ||"),
        "default placement": (
            "kernel/kernel/process.tkb",
            "return (kernel_process_online_mask() & (1 << bit)) != 0;",
            "return cpu == 0;"),
        "reader pin": ("kernel/arch/arm64/kernel/peer_read.tkb", "if (peer_pin(peer_cpu) == false) { svc5_plain(EXIT_SYSCALL, 1, 0, 0, 0, 0); }\n    // Do not spend the bounded read attempts", "// Do not spend the bounded read attempts"),
        "core reader pin": (
            "kernel/arch/arm64/kernel/peer_read.tkb",
            "if (peer_pin(0) == false) { svc5_plain(EXIT_SYSCALL, 1, 0, 0, 0, 0); }\n    while (peer_read_cpu() != 0) {}",
            "while (peer_read_cpu() != 0) {}"),
        "core reader start gate": (
            "kernel/arch/arm64/kernel/peer_read.tkb",
            "if (svc5_plain(WORKLOAD_PROGRESS_SYSCALL, PEER_CORE_READY_TAG,",
            "if (false) {"),
        "peer reader start gate": (
            "kernel/arch/arm64/kernel/peer_read.tkb",
            "if (svc5_plain(WORKLOAD_PROGRESS_SYSCALL, PEER_READ_READY_TAG,",
            "if (false) {"),
        "reader open": (
            "kernel/arch/arm64/kernel/peer_read.tkb",
            'PEER_CORE_READY_TAG, 0, 0, 0, 0);\n        let fd: usize = el0_openat(0, bs"/peer-read.bin\\0", 0, 0);',
            'PEER_CORE_READY_TAG, 0, 0, 0, 0);\n        let fd: usize = 0;'),
        "qemu stop": ("scripts/run_kernel_qemutest.sh", "--stop-marker", "--old-stop-marker"),
    }
    for name, (path, old, new) in mutations.items():
        changed = dict(tree)
        changed[path] = replace_once(changed[path], old, new)
        if not problems(changed):
            print(f"ERROR peer-filesystem-control: {name} negative control passed")
            return 1
        controls.append(name)

    report_pass("peer-filesystem-controls",
                f"{len(tree)} production files and {len(controls)} negative controls",
                files=len(tree))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
