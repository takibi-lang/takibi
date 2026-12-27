#!/usr/bin/env python3
"""Compile-only AMD64 check of the neutral kernel files (GitHub issue #2696).

    buildcheck_amd64_compile.py <takibi>
    buildcheck_amd64_compile.py --controls <takibi>

A neutral file is a .tkb file of kernel/ outside kernel/arch, kernel/platform,
kernel/tests, kernel/models and kernel/build. Each one is compiled alone for
x86_64-unknown-none-elf, without --arch-dir, and the compiler's answer puts it
in one of three kinds:

- it compiles: it must be in COVERED, so it keeps compiling. A new neutral
  file that needs nothing joins the list in the change that adds it.
- its `use` closure needs an architecture (`kernel/arch/@/`): not covered,
  there is no AMD64 tree yet. A covered file that starts to need one fails.
- anything else: it must be in PENDING with its diagnostic, and the list
  only shrinks. These are parts of a larger unit, or need more stubs.

A covered file may take from STUBS what another file or a platform gives it
in an image. A function's stub is a definition of the same signature with an
empty body; the arm64 build is what checks the real callee. Two stubs are
declarations: a platform's boot word, and one fixed DMA record, without which
a unit has no DmaDeviceSpan type (a whole image declares one with its queues).
Each is compiled beside the file.

--controls plants an arm64 instruction and an arm64 `use` in a covered file
and in a new file, in a tree of symlinks to this checkout, and requires each
to be refused.
"""
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

from buildcheck_riscv32_compile import arch_tree_without
from pass_line import CaseCount, report_pass

TRIPLE = "x86_64-unknown-none-elf"
EM_X86_64 = 62
NO_ARCH = "names the reserved architecture segment `@`, but no --arch-dir"
SKIPPED = ("kernel/arch", "kernel/platform", "kernel/tests", "kernel/models",
           "kernel/build")

# Stub name -> (the `use` lines it needs, its definition).
STUBS = {
    "mutex_irq_save": ((), "fn mutex_irq_save() -> usize { return 1; }"),
    "mutex_irq_restore": (
        (), "fn mutex_irq_restore(flags: usize) !{restores_saved_irq} {}"),
    "task_mutex_wake": ((), "fn task_mutex_wake(owner: usize) !{unsafe} {}"),
    "task_mutex_acquire": (
        ("kernel/lib/task_mutex.tkb",),
        "fn task_mutex_acquire(m: &TaskMutex @ id)\n"
        "        !{locks, may_block, unsafe, acquires_lock_30_connection}\n"
        "        borrows(m) {}"),
    "slot_pool_wait_arm": (
        ("kernel/lib/slot_pool_wait.tkb",),
        "fn slot_pool_wait_arm(pool: SlotPoolWaitPool) -> bool { return false; }"),
    "slot_pool_wait_finish": (
        ("kernel/lib/slot_pool_wait.tkb",),
        "fn slot_pool_wait_finish(pool: SlotPoolWaitPool, armed: bool, "
        "held: bool)\n        !{may_block} {}"),
    "slot_pool_wait_release": (
        ("kernel/lib/slot_pool_wait.tkb",),
        "fn slot_pool_wait_release(pool: SlotPoolWaitPool) !{unsafe} {}"),
    "uart_putc": ((), "fn uart_putc(c: u8) !{logs, unsafe} {}"),
    "kernel_boot_log": ((), "fn kernel_boot_log(message: *u8) {}"),
    "boot_once_unwritten_stop": (
        (), "fn boot_once_unwritten_stop() !{unsafe} {}"),
    # SpinLock is the type of the record's slot lock; its own file is pending.
    "dma_span_record": (
        ("kernel/drivers/dma_fixed.tkb",),
        "struct SpinLock {}\n"
        "struct dma_fixed Amd64SpanRecord { private bytes: [u8; 64]; }\n"
        "private let mut amd64_span_record: Amd64SpanRecord align(64);"),
    "rp1_dma_pci_offset": (
        ("kernel/lib/boot_once.tkb",),
        "let mut rp1_dma_pci_offset: BootOnce(usize);"),
    "counter_read": ((), "fn counter_read() -> u64 { return 0; }"),
    "cpu_id": (
        ("kernel/lib/execution_model.tkb",),
        "fn cpu_id() -> {0..<KERNEL_MAX_CORES as usize} { return 0; }"),
    "pci_config_read": (
        ("kernel/drivers/pci/pci.tkb",),
        "fn pci_config_read(function: &PciFunction, "
        "register: {0..<1024 as usize})\n        -> u32 { return 0; }"),
    "pci_config_write": (
        ("kernel/drivers/pci/pci.tkb",),
        "fn pci_config_write(function: &PciFunction, "
        "register: {0..<1024 as usize},\n"
        "                    value: u32) {}"),
    "platform_device_map": (
        ("kernel/lib/device_mmio.tkb",),
        "fn platform_device_map(base: u64, bytes: u64) -> DeviceMapResult {\n"
        "    return DeviceMapResult::Refused;\n}"),
    "platform_device_read32": (
        (), "fn platform_device_read32(address: usize) -> u32 { return 0; }"),
    "platform_device_write32": (
        (), "fn platform_device_write32(address: usize, value: u32) {}"),
    "platform_device_read8": (
        (), "fn platform_device_read8(address: usize) -> u8 { return 0; }"),
    "platform_device_write8": (
        (), "fn platform_device_write8(address: usize, value: u8) {}"),
    "platform_device_read16": (
        (), "fn platform_device_read16(address: usize) -> u16 { return 0; }"),
    "platform_device_write16": (
        (), "fn platform_device_write16(address: usize, value: u16) {}"),
}

_LOCKS = ("mutex_irq_save", "mutex_irq_restore")
_POOL_WAIT = ("slot_pool_wait_arm", "slot_pool_wait_finish",
              "slot_pool_wait_release")
_PCI_CONFIG = ("pci_config_read", "pci_config_write")
_DEVICE_MMIO = tuple("platform_device_" + name for name in (
    "map", "read8", "write8", "read16", "write16", "read32", "write32"))
_SPAN = ("dma_span_record",)
_VIRTIO = _SPAN + ("boot_once_unwritten_stop",)

# File -> the stubs compiled beside it.
COVERED = dict.fromkeys("""
kernel/benchmarks/service_space/fd_layout.tkb
kernel/boot/acpi.tkb
kernel/boot/fdt.tkb
kernel/drivers/dma_fixed.tkb
kernel/drivers/pci/pci_message.tkb
kernel/drivers/serial/ns16550.tkb
kernel/drivers/serial/terminal.tkb
kernel/drivers/serial/terminal_echo_ring.tkb
kernel/drivers/serial/uart_rx_ring.tkb
kernel/drivers/usb/config_descriptor.tkb
kernel/drivers/usb/init_report.tkb
kernel/drivers/usb/xhci_event_match.tkb
kernel/drivers/video/fb_contract.tkb
kernel/drivers/video/framebuffer_answer.tkb
kernel/drivers/virtio_device.tkb
kernel/drivers/virtio_ring.tkb
kernel/fs/elf32.tkb
kernel/fs/elf64.tkb
kernel/kernel/futex_wait.tkb
kernel/kernel/process_test_evidence.tkb
kernel/kernel/process_wait.tkb
kernel/kernel/profile.tkb
kernel/kernel/reverted_control.tkb
kernel/kernel/stack_symbols.tkb
kernel/kernel/task_mutex_spin_evidence.tkb
kernel/kernel/wait_status.tkb
kernel/lib/atomic_enum.tkb
kernel/lib/atomic_word.tkb
kernel/lib/boot_facts.tkb
kernel/lib/boot_hardware.tkb
kernel/lib/boot_mark.tkb
kernel/lib/boot_once.tkb
kernel/lib/byte_slice.tkb
kernel/lib/chacha20.tkb
kernel/lib/checked_u64.tkb
kernel/lib/claim_cell.tkb
kernel/lib/diagnostic_event_ids.tkb
kernel/lib/execution_model.tkb
kernel/lib/freelist.tkb
kernel/lib/linux_stat.tkb
kernel/lib/lz4.tkb
kernel/lib/lz4_image.tkb
kernel/lib/private_syscall.tkb
kernel/lib/refcount_slotmap.tkb
kernel/lib/set_once.tkb
kernel/lib/signal_probe_gate.tkb
kernel/lib/siphash.tkb
kernel/lib/slide_deck.tkb
kernel/lib/slot_pool_wait.tkb
kernel/lib/slotmap.tkb
kernel/lib/spinlock.tkb
kernel/lib/syscall_call.tkb
kernel/lib/syscall_number_rv32.tkb
kernel/lib/syscall_number_x86_64_table.tkb
kernel/lib/syscall_x86_64.tkb
kernel/lib/tick_wheel.tkb
kernel/lib/u64_div.tkb
kernel/lib/user_abi.tkb
kernel/lib/user_abi_layout.tkb
kernel/lib/user_abi_words.tkb
kernel/lib/wait_queue.tkb
kernel/lib/wall_clock.tkb
kernel/mm/asid_boot_config.tkb
kernel/mm/user_fault_kind.tkb
kernel/mm/user_protection.tkb
kernel/mm/vma.tkb
kernel/net/checksum.tkb
kernel/net/netconfig.tkb
kernel/net/wire.tkb
""".split(), ())
COVERED.update({
    "kernel/drivers/serial/terminal_echo.tkb":
        _LOCKS + ("counter_read", "cpu_id"),
    "kernel/drivers/video/fb.tkb": ("boot_once_unwritten_stop",),
    "kernel/drivers/video/slide_view.tkb": ("boot_once_unwritten_stop",),
    "kernel/kernel/irq_counts.tkb": ("cpu_id",),
    "kernel/kernel/pool_lock_wait.tkb":
        ("uart_putc", "kernel_boot_log", "cpu_id"),
    "kernel/kernel/process_run_guard.tkb": _LOCKS,
    "kernel/lib/init_once.tkb": ("task_mutex_wake",),
    "kernel/lib/locked_cell.tkb": _LOCKS + ("task_mutex_wake",),
    "kernel/lib/mutex.tkb": _LOCKS,
    "kernel/lib/task_mutex.tkb": ("task_mutex_wake",),
    "kernel/drivers/block/block_cache.tkb": _POOL_WAIT,
    "kernel/drivers/block/block_slot.tkb": _POOL_WAIT,
    "kernel/drivers/pci/pci.tkb": _PCI_CONFIG,
    "kernel/drivers/pci/pci_msi.tkb": _PCI_CONFIG + _DEVICE_MMIO,
    "kernel/lib/device_mmio.tkb": _DEVICE_MMIO,
    "kernel/drivers/block/device_lock.tkb":
        ("task_mutex_wake", "task_mutex_acquire"),
    "kernel/printk/console_lock.tkb": _LOCKS + ("counter_read", "cpu_id"),
    "kernel/printk/number.tkb": ("uart_putc",),
    "kernel/drivers/dma_address.tkb": _SPAN,
    "kernel/drivers/rp1_dma_address.tkb":
        _VIRTIO + ("rp1_dma_pci_offset",),
    "kernel/drivers/virtio_transport.tkb": _VIRTIO,
    "kernel/drivers/virtio_pci_transport.tkb":
        _VIRTIO + _PCI_CONFIG + _DEVICE_MMIO,
})

_BOOT_ONCE = "cannot infer type parameter 'T' for call to 'boot_once_get'"
_NET_RX = "'NetRxCanAcquire' is not an indexed runtime struct"

# File -> part of its first diagnostic.
PENDING = {
    "kernel/drivers/net/gem_tx_wait.tkb": "Undefined function: counter_read",
    "kernel/drivers/net/rp1_gem_desc.tkb": _BOOT_ONCE,
    "kernel/drivers/net/virtio_net_tx_wait.tkb":
        "unknown type 'VirtioRingIndex'",
    "kernel/drivers/serial/pl011_rx.tkb": "Undefined function: uart_rx_ready",
    "kernel/drivers/serial/platform_uart_common.tkb":
        "Unbound variable: uart_rx_discard",
    "kernel/drivers/usb/xhci_regs.tkb": _BOOT_ONCE,
    "kernel/drivers/usb/xhci_trb.tkb": _BOOT_ONCE,
    "kernel/init/production_workload.tkb":
        "'ProcessRunGuard' is not an indexed runtime struct",
    "kernel/kernel/security_floor.tkb": "Undefined function: kernel_boot_log",
    "kernel/kernel/spin_lock_class.tkb":
        "'PreemptOff' is not an indexed runtime struct",
    "kernel/kernel/syscall_test_evidence.tkb":
        "unknown type 'UnifiedListenerState'",
    "kernel/kernel/syscall_test_lifecycle.tkb":
        "unknown type 'UnifiedListenerState'",
    "kernel/kernel/task_mutex_wait.tkb":
        "Undefined function: kernel_process_ext2_keyed_wake",
    "kernel/net/arp.tkb": _NET_RX,
    "kernel/net/icmp.tkb": _NET_RX,
    "kernel/net/socket_capability.tkb": _NET_RX,
}

# Some of these name a device protocol, which only a listed file may declare.
DEVICE_SEMANTICS = "kernel/DEVICE_SEMANTICS_FILES"


def neutral_files(root="."):
    found = []
    for here, dirs, names in os.walk(os.path.join(root, "kernel")):
        relative = os.path.relpath(here, root)
        dirs[:] = sorted(d for d in dirs
                         if os.path.join(relative, d) not in SKIPPED)
        found += [os.path.join(relative, n) for n in names
                  if n.endswith(".tkb")]
    return sorted(found)


def device_flags(cwd):
    with open(os.path.join(cwd, DEVICE_SEMANTICS)) as f:
        rows = [line.strip() for line in f]
    return [arg for row in rows if row and not row.startswith("#")
            for arg in ("--device-semantics-file", row)]


def stub_source(names):
    uses = dict.fromkeys(u for n in names for u in STUBS[n][0])
    return "".join('use "%s";\n' % u for u in uses) + "".join(
        STUBS[n][1] + "\n" for n in names)


def compile_one(takibi, source, stubs, cwd="."):
    """(exit status, first diagnostic line, why the object is wrong or None)."""
    with tempfile.TemporaryDirectory(prefix="amd64-compile-") as tmp:
        roots = [source]
        if stubs:
            roots.append(os.path.join(tmp, "stubs.tkb"))
            with open(roots[-1], "w") as f:
                f.write(stub_source(stubs))
        out = os.path.join(tmp, "out.o")
        proc = subprocess.run(
            [takibi] + roots + device_flags(cwd)
            + ["--target", TRIPLE, "--regions", "--internal-allow-unused",
               "-o", out],
            capture_output=True, text=True, cwd=cwd)
        lines = (proc.stderr + proc.stdout).strip().splitlines()
        bad = None
        if proc.returncode == 0:
            with open(out, "rb") as f:
                head = f.read(20)
            if (head[:5] != b"\x7fELF\x02"
                    or int.from_bytes(head[18:20], "little") != EM_X86_64):
                bad = "the object is not ELF64 x86-64"
    return proc.returncode, lines[0] if lines else "", bad


def verdict(source, status, first, bad, covered=COVERED, pending=PENDING):
    """The failure for one neutral file, or None."""
    if status == 0:
        if bad:
            return "%s: %s" % (source, bad)
        if source in pending:
            return "%s: compiles now; move it from PENDING to COVERED" % source
        if source not in covered:
            return ("%s: compiles for %s; add it to COVERED so that it keeps "
                    "compiling" % (source, TRIPLE))
        return None
    if source in covered:
        if NO_ARCH in first:
            return ("%s: is covered and now needs an architecture: %s"
                    % (source, first))
        return "%s: no longer compiles for %s: %s" % (source, TRIPLE, first)
    if source in pending:
        if pending[source] in first:
            return None
        return ("%s: pending on %r, but the compiler now says: %s"
                % (source, pending[source], first))
    if NO_ARCH in first:
        return None
    return ("%s: is neutral, needs no architecture and does not compile for "
            "%s: %s" % (source, TRIPLE, first))


def judge(takibi, source, cwd="."):
    return verdict(source,
                   *compile_one(takibi, source, COVERED.get(source, ()), cwd))


def check(takibi):
    files = neutral_files()
    failures = ["%s: listed, but not a neutral file of the tree" % name
                for name in sorted(set(COVERED) | set(PENDING))
                if name not in files]
    failures += ["%s: listed both in COVERED and in PENDING" % name
                 for name in sorted(set(COVERED) & set(PENDING))]
    with ThreadPoolExecutor(min(8, os.cpu_count() or 1)) as pool:
        failures += [line for line in
                     pool.map(lambda name: judge(takibi, name), files) if line]
    for line in failures:
        print("FAIL amd64-compile: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass(
        "amd64-compile",
        "%d of %d neutral kernel files compile for %s to ELF64 x86-64 "
        "objects, %d pending" % (len(COVERED), len(files), TRIPLE,
                                 len(PENDING)),
        covered=len(COVERED), neutral=len(files))
    return 0


# Planted text, and the diagnostic that must name it.
PLANT_TARGET = "kernel/lib/checked_u64.tkb"
PLANT_NEW = "kernel/lib/amd64_plant_probe.tkb"
INSTRUCTION = "fn amd64_plant_probe() -> usize { return mrs_cntpct_el0(); }\n"
ARM_USE = 'use "kernel/arch/arm64/kernel/timer.tkb";\n'
PLANTS = [
    ("an AArch64 instruction in a covered file", PLANT_TARGET,
     lambda text: text + INSTRUCTION,
     "no longer compiles", "mrs_cntpct_el0 is an AArch64 instruction"),
    ("a use of an arm64 file in a covered file", PLANT_TARGET,
     lambda text: ARM_USE + text,
     "no longer compiles", "is an AArch64 instruction"),
    ("an architecture use in a covered file", PLANT_TARGET,
     lambda text: 'use "kernel/arch/@/kernel/barrier.tkb";\n' + text,
     "now needs an architecture", NO_ARCH),
    ("an AArch64 instruction in a new file", PLANT_NEW,
     lambda text: INSTRUCTION,
     "is neutral, needs no architecture",
     "mrs_cntpct_el0 is an AArch64 instruction"),
    ("a new file that compiles", PLANT_NEW,
     lambda text: "fn amd64_plant_probe() {}\n",
     "add it to COVERED", "compiles for"),
]


def controls(takibi):
    cases = CaseCount()
    failures = []
    for name, target, plant, want, diagnostic in PLANTS:
        with tempfile.TemporaryDirectory(prefix="amd64-plant-") as tmp:
            arch_tree_without(tmp, target)
            text = ""
            if os.path.exists(target):
                with open(target) as f:
                    text = f.read()
            with open(os.path.join(tmp, target), "w") as f:
                f.write(plant(text))
            got = judge(takibi, target, cwd=tmp)
        if got is None or want not in got or diagnostic not in got:
            failures.append("%s was not refused as expected: %r" % (name, got))
        cases.note()
    for label, source, result, want in (
            ("a pending file that compiles", "kernel/net/arp.tkb",
             (0, "", None), "move it from PENDING"),
            ("a pending file with another diagnostic", "kernel/net/arp.tkb",
             (1, "other", None), "but the compiler now says"),
            ("an object of another machine", PLANT_TARGET,
             (0, "", "the object is not ELF64 x86-64"), "not ELF64")):
        got = verdict(source, *result)
        if got is None or want not in got:
            failures.append("%s was not refused: %r" % (label, got))
        cases.note()
    for line in failures:
        print("FAIL amd64-compile-controls: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass("amd64-compile-controls",
                "%d planted cases are refused" % cases.ran,
                cases=cases.ran)
    return 0


def main(argv):
    if len(argv) == 3 and argv[1] == "--controls":
        return controls(os.path.abspath(argv[2]))
    if len(argv) == 2 and not argv[1].startswith("-"):
        return check(os.path.abspath(argv[1]))
    print("usage: buildcheck_amd64_compile.py [--controls] <takibi>",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
