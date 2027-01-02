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

With --arch-dir, the files of kernel/arch/amd64 that neutral code takes
(GitHub issue #2803) are compiled too: the barrier, the interrupt mask, the
invariant stop, the 64-bit counter, the process stack slots and the
conversions between a physical address and the kernel's. So are the
interrupt line (GitHub issue #2763), the neutral file that states its
operations (GitHub issue #2788) and the one that routes a NIC's line, against
stubs for the architecture files that AMD64 does not have yet. So are the MMU
operations and the typed table layer under them (GitHub issues #2803 and
#2828), under confinement of raw authority to the layer, beside the
declarations of kernel/mm that AMD64 implements so far. The operations that
name types of kernel/mm are compiled with the page allocator, under the
kernel's confinement, with a file of their declarations in the place of
kernel/mm/address_space.tkb, which no AMD64 unit holds.

--controls plants an arm64 instruction and an arm64 `use` in a covered file
and in a new file, in a tree of symlinks to this checkout, and requires each
to be refused. It also compiles programs that misuse an interrupt line, and
requires each to be refused for its reason, beside one that uses it well, and
changes the line in a copy of the AMD64 tree, which the neutral declarations
must refuse. Programs that mix a physical address with a number or a kernel
address must be refused. Changes of the I/O APIC driver that reach a register without its
lock must be refused too. So must programs that pass the typed page table
layer by: a handle or a leaf written by hand, one level for another, a change
that is not flushed or a flush of another page, and a copy loan held across a
change. So must an MMU operation that states less than kernel/mm declares.
"""
import contextlib
import os
import re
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
    "task_mutex_wake": ((), "fn task_mutex_wake(owner: usize) {}"),
    "irqsoff_hooks": (
        ("kernel/lib/pool_lock.tkb",),
        "fn irqsoff_open() {}\nfn irqsoff_close() {}"),
    "task_mutex_acquire": (
        ("kernel/lib/task_mutex.tkb",),
        "fn task_mutex_acquire(m: &TaskMutex @ id)\n"
        "        !{locks, may_block, acquires_lock_30_connection}\n"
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
        "fn slot_pool_wait_release(pool: SlotPoolWaitPool) {}"),
    "uart_putc": ((), "fn uart_putc(c: u8) !{logs} {}"),
    "kernel_boot_log": ((), "fn kernel_boot_log(message: []const u8) {}"),
    "boot_once_unwritten_stop": (
        (), "fn boot_once_unwritten_stop() {}"),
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
    # kernel/mm's copy loan, which the changes of a leaf name. Only the name
    # and that it is an indexed linear view count here.
    "cow_mapping_loan": ((), "linear view CowMappingLoan[slot: usize];"),
    # What kernel/mm/page.tkb and the libraries under it take, for
    # mmu_space.tkb's unit.
    "cow_mapping_loan_page": (
        (), "linear view CowMappingLoan[slot: usize, backing: usize, "
        "table: usize,\n                           index: usize, pte: usize];"),
    "occupancy_records": ((), "".join(
        "struct %s { x: usize; }\n" % name for name in (
            "ProcessRecord", "ThreadGroup", "AddressSpaceBacking",
            "ProcessFdContext", "FdBlock", "ProcessImageRecord"))),
    "platform_world_stop_notify": (
        (), "fn platform_world_stop_notify(mask: usize, owner: usize, "
        "debug: bool) {}"),
    "counter_frequency": ((), "fn counter_frequency() -> u64 { return 1; }"),
    "address_space_probes": (
        (), "fn address_space_probe_root_acquire() -> usize { return 0; }\n"
        "fn address_space_live_count() -> usize { return 0; }\n"
        "fn address_space_probe_root_release(word: usize) {}"),
    "kernel_boot_log_resource_exhausted": (
        (), "fn kernel_boot_log_resource_exhausted(resource: []const u8, "
        "capacity: usize) {}"),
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
        "fn platform_device_map(base: u64, bytes: u64,\n"
        "                       asker: DeviceRangeUse) -> DeviceMapResult {\n"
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
    "reverted_control_830_core0": (
        (), "fn reverted_control_830_core0() -> bool { return false; }"),
    "platform_firmware_bytes": (
        (), "fn platform_firmware_bytes(address: u64, length: usize) -> "
        "[]const u8\n        {\n    return bs\"\";\n}"),
    "platform_acpi_table": (
        ("kernel/boot/acpi.tkb",),
        "fn platform_acpi_table(address: u64, header: []const u8,\n"
        "                       result: AcpiTableResult) {\n"
        "    match result {\n"
        "        AcpiTableResult::Refused(why) => {}\n"
        "        AcpiTableResult::Ignored => {}\n"
        "        AcpiTableResult::Duplicate => {}\n"
        "        AcpiTableResult::Read => {}\n"
        "    }\n}"),
}

_LOCKS = ("mutex_irq_save", "mutex_irq_restore")
_POOL_WAIT = ("slot_pool_wait_arm", "slot_pool_wait_finish",
              "slot_pool_wait_release")
_PCI_CONFIG = ("pci_config_read", "pci_config_write")
# The real mask of kernel/lib/pool_lock.tkb (GitHub issue #2787), with the two
# hooks of the profiler that no AMD64 unit holds yet.
_MASK = ("irqsoff_hooks",)
_DEVICE_MMIO = tuple("platform_device_" + name for name in (
    "map", "read8", "write8", "read16", "write16", "read32", "write32"))
_SPAN = ("dma_span_record",)
_VIRTIO = _SPAN + ("boot_once_unwritten_stop",)

# File -> the stubs compiled beside it.
COVERED = dict.fromkeys("""
kernel/benchmarks/service_space/fd_layout.tkb
kernel/boot/acpi.tkb
kernel/boot/fdt.tkb
kernel/boot/uefi.tkb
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
kernel/kernel/profile_mode.tkb
kernel/kernel/reverted_control.tkb
kernel/kernel/stack_symbols.tkb
kernel/kernel/task_mutex_spin_evidence.tkb
kernel/kernel/wait_status.tkb
kernel/lib/atomic_enum.tkb
kernel/lib/atomic_u64_word.tkb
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
kernel/lib/phys_addr.tkb
kernel/lib/private_syscall.tkb
kernel/lib/refcount_slotmap.tkb
kernel/lib/set_once.tkb
kernel/lib/signal_probe_gate.tkb
kernel/lib/siphash.tkb
kernel/lib/slide_deck.tkb
kernel/lib/slot_pool_wait.tkb
kernel/lib/slotmap.tkb
kernel/lib/spinlock.tkb
kernel/lib/stack_window.tkb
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
    "kernel/lib/boot_mark.tkb": ("boot_once_unwritten_stop",),
    "kernel/lib/boot_once.tkb": ("boot_once_unwritten_stop",),
    "kernel/lib/init_once.tkb":
        ("task_mutex_wake", "boot_once_unwritten_stop"),
    "kernel/lib/locked_cell.tkb":
        _LOCKS + ("task_mutex_wake", "boot_once_unwritten_stop"),
    "kernel/lib/mutex.tkb": _LOCKS,
    "kernel/lib/task_mutex.tkb":
        ("task_mutex_wake", "boot_once_unwritten_stop"),
    "kernel/drivers/block/block_cache.tkb": _POOL_WAIT,
    "kernel/drivers/block/block_slot.tkb": _POOL_WAIT,
    "kernel/boot/acpi_walk.tkb":
        ("platform_firmware_bytes", "platform_acpi_table"),
    "kernel/drivers/pci/pci.tkb": _PCI_CONFIG,
    "kernel/drivers/pci/pci_msi.tkb": _PCI_CONFIG + _DEVICE_MMIO,
    "kernel/drivers/virtio_pci_capability.tkb": _PCI_CONFIG + _DEVICE_MMIO,
    "kernel/lib/device_mmio.tkb": _DEVICE_MMIO,
    "kernel/drivers/block/device_lock.tkb":
        ("task_mutex_wake", "task_mutex_acquire", "boot_once_unwritten_stop"),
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
        "Undefined function: process_run_lock",
    "kernel/kernel/syscall_test_lifecycle.tkb":
        "unknown type 'ListenerReadyLabel'",
    "kernel/kernel/task_mutex_wait.tkb":
        "Undefined function: kernel_process_ext2_keyed_wake",
    "kernel/net/arp.tkb": _NET_RX,
    "kernel/net/icmp.tkb": _NET_RX,
    "kernel/net/socket_capability.tkb": _NET_RX,
}
# The pending files that reach kernel/lib/boot_once.tkb, which declares its stop
# without a body: without the stop, that is the first diagnostic.
PENDING_STUBS = dict.fromkeys("""
kernel/drivers/net/rp1_gem_desc.tkb
kernel/drivers/serial/platform_uart_common.tkb
kernel/drivers/usb/xhci_regs.tkb
kernel/drivers/usb/xhci_trb.tkb
kernel/kernel/security_floor.tkb
kernel/kernel/task_mutex_wait.tkb
""".split(), ("boot_once_unwritten_stop",))

# Some of these name a device protocol, which only a listed file may declare.
DEVICE_SEMANTICS = "kernel/DEVICE_SEMANTICS_FILES"


ARCH = "kernel/arch/amd64"
LINE = ARCH + "/kernel/irq_line.tkb"
# The neutral declarations that every architecture's line is held to.
INTERFACE = "kernel/lib/irq_line_interface.tkb"
# The conversions between a physical address and the kernel's (GitHub issue
# #2803).
PHYS_MAP = ARCH + "/mm/phys_map.tkb"
# ioapic.tkb's lock masks interrupts: by the mask of arch/amd64/boot/cpu.tkb.
_LINE_STUBS = (_PCI_CONFIG + _DEVICE_MMIO + _MASK
               + ("task_mutex_wake", "boot_once_unwritten_stop"))

# The MMU operations (GitHub issue #2803) and the typed table layer that they
# are written over (GitHub issue #2828), the one file of the two that may reach
# an entry.
MMU = ARCH + "/mm/mmu.tkb"
TABLE = ARCH + "/mm/table.tkb"
_MMU_STUBS = ("cow_mapping_loan",)
_MMU_FLAGS = ("--confine-raw-authority", "--raw-mint-file", TABLE,
              "--unsafe-call-file", MMU)
# The operations that name types of kernel/mm (GitHub issue #2803), compiled
# with the page allocator, under the confinement of kernel/RAW_MINT_FILES.
MMU_SPACE = ARCH + "/mm/mmu_space.tkb"
_GLUE_STUBS = (
    _LOCKS + (
        "task_mutex_wake", "cpu_id", "counter_read", "counter_frequency",
        "kernel_boot_log", "kernel_boot_log_resource_exhausted",
        "cow_mapping_loan_page", "occupancy_records",
        "platform_world_stop_notify", "address_space_probes",
        "boot_once_unwritten_stop"))
# kernel/mm/address_space.tkb needs most of the process core, which no AMD64
# unit holds, so this unit reads a file in its place: the real declarations of
# GLUE_DECLARED and the permit they take, and a root of no content.
GLUE_DECLARED = """
mmu_init_kernel_identity_tables mmu_init_root mmu_user_leaf_install
mmu_pte_update mmu_process_stack_va mmu_process_stack_map
mmu_process_stack_readable
mmu_process_stack_window_init mmu_process_stack_cache_pages
mmu_process_stack_layout_ok
""".split()

# The declarations of kernel/mm/address_space.tkb that AMD64's mmu.tkb
# implements; GLUE_DECLARED are mmu_space.tkb's. Once that file compiles for
# AMD64, scripts/buildcheck_arch_interface.py holds all of them.
DECLARING = "kernel/mm/address_space.tkb"
# The one that kernel/kernel/stack_arena.tkb declares instead (#2738).
STACK_DECLARING = "kernel/kernel/stack_arena.tkb"
STACK_DECLARED = ["mmu_process_stack_release"]
MMU_DECLARED = """
kernel_mmu_activate mmu_activate_root mmu_root_table_of
mmu_root_branch_table_of mmu_asid_bits mmu_tlb_invalidate_all
mmu_tlb_invalidate_asid mmu_user_leaf_physical mmu_user_leaf_remove
mmu_clear_user_table mmu_pte_read mmu_pte_clear mmu_pte_reprotect
user_pte_attributes user_pte_none_attributes user_pte_cow_attributes
user_pte_shared_attributes user_pte_attributes_of user_pte_leaf user_leaf_word
user_pte_physical user_pte_protection user_pte_is_cow user_pte_is_shared
user_device_leaf user_pte_is_device
""".split()

# Root compiled with --arch-dir -> the stubs compiled beside it.
ARCH_COVERED = {
    LINE: _LINE_STUBS,
    INTERFACE: _LINE_STUBS,
    # Its caller of irq_line_route, and of an IrqLineCell.
    "kernel/kernel/nic_irq_affinity.tkb":
        _LINE_STUBS + ("kernel_boot_log", "reverted_control_830_core0"),
    # The leaves that neutral code takes (GitHub issue #2803).
    "kernel/lib/pool_lock.tkb": _MASK + ("task_mutex_wake",),
    "kernel/kernel/online_cores.tkb": (),
    ARCH + "/kernel/atomic_u64.tkb": (),
    ARCH + "/kernel/cpu_stop_extern.tkb": (),
    # With kernel/kernel/cpu_authority.tkb, which it uses.
    ARCH + "/boot/cpu.tkb": (),
    ARCH + "/mm/stack_slot.tkb": (),
    PHYS_MAP: (),
    MMU: _MMU_STUBS,
    MMU_SPACE: _GLUE_STUBS,
}

# What nic_irq_affinity.tkb takes from architecture files that AMD64 lacks.
# A file that the tree has is used instead.
ARCH_STUBS = {
    "kernel/secondary.tkb":
        "const SECONDARY_CORE_ID: usize = 1;\n"
        "fn kernel_online_core_count() -> usize { return 1; }\n",
}


def arch_tree(tmp):
    """This checkout in symlinks, ARCH with ARCH_STUBS where it has no file.
    --arch-dir takes only a directory under the tree's own kernel/arch."""
    arch_tree_without(tmp, ARCH)
    for here, _, names in os.walk(ARCH):
        into = os.path.join(tmp, here)
        os.makedirs(into, exist_ok=True)
        for name in names:
            os.symlink(os.path.abspath(os.path.join(here, name)),
                       os.path.join(into, name))
    for path, text in ARCH_STUBS.items():
        target = os.path.join(tmp, ARCH, path)
        if not os.path.exists(target):
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "w") as f:
                f.write(text)


def declared(pattern, name, text):
    """The one match of `pattern` for `name` in DECLARING's text."""
    matches = re.findall(pattern % name, text, re.M)
    if len(matches) != 1:
        raise SystemExit("FAIL amd64-compile: %s declares %s %d times"
                         % (DECLARING, name, len(matches)))
    return matches[0]


def declarations(names=MMU_DECLARED, source=DECLARING):
    """The text of `names` in `source`."""
    with open(source) as f:
        text = f.read()
    pattern = r"^(?:#\[test_only\]\n)?(?:unsafe )?fn %s\([^;]*;"
    return "\n".join(declared(pattern, name, text) for name in names) + "\n"


def glue_tree(tmp):
    """arch_tree with a DECLARING of its own, in a real directory."""
    arch_tree(tmp)
    directory = os.path.dirname(DECLARING)
    into = os.path.join(tmp, directory)
    if not os.path.islink(into):
        raise SystemExit("FAIL amd64-compile: %s is not a link" % into)
    os.unlink(into)
    os.mkdir(into)
    for name in os.listdir(directory):
        if name != os.path.basename(DECLARING):
            os.symlink(os.path.abspath(os.path.join(directory, name)),
                       os.path.join(into, name))
    with open(DECLARING) as f:
        permit = declared(r"^private affine view %s\[[^\]]*\];",
                          "LeafInstall", f.read())
    with open(os.path.join(tmp, DECLARING), "x") as f:
        f.write("struct AddressSpaceRoot { private x: usize; }\n" + permit
                + "\n" + declarations(GLUE_DECLARED)
                + declarations(STACK_DECLARED, STACK_DECLARING))


def confine_flags():
    """The kernel's flags from RAW_MINT_FILES, as the Makefile makes them,
    without DECLARING, which the glue unit does not read."""
    kinds = {"": "--raw-mint-file", "extern": "--extern-call-file",
             "call": "--unsafe-call-file",
             "authority": "--authority-mint-file"}
    flags = ["--confine-raw-authority", "--dma-fixed-module", "dma"]
    with open("kernel/RAW_MINT_FILES") as f:
        for line in f:
            row = line.strip()
            if not row or row.startswith("#"):
                continue
            kind, _, path = row.rpartition(" ")
            if path != DECLARING:
                flags += [kinds[kind], path]
    return flags


def compile_arch(takibi, source, stubs, tree, probe=None):
    """compile_one in `tree` with --arch-dir; `probe` is one more root. MMU is
    compiled confined and beside the declarations it implements."""
    with tempfile.TemporaryDirectory(prefix="amd64-probe-") as tmp:
        roots = []
        if probe is not None:
            roots.append(os.path.join(tmp, "probe.tkb"))
            with open(roots[0], "w") as f:
                f.write(probe)
        flags = ["--arch-dir", ARCH]
        if source == MMU_SPACE:
            flags += confine_flags()
        if source == MMU:
            flags += _MMU_FLAGS
            # A probe calls an `unsafe fn` as the narrow kind of file may.
            if probe is not None and "unsafe {" in probe:
                flags += ["--unsafe-call-file", roots[0]]
            roots.append(os.path.join(tmp, "declared.tkb"))
            with open(roots[-1], "w") as f:
                f.write(declarations())
        with recorded_in_checkout() as env:
            return compile_one(takibi, source, stubs, tree, roots=roots,
                               flags=flags, env=env)


@contextlib.contextmanager
def recorded_in_checkout():
    """A compile in a symlinked tree names files that are gone with the tree;
    its source record (#1973) is written with the files behind the links."""
    record = os.environ.get("TAKIBI_SOURCE_RECORD")
    if not record:
        yield None
        return
    with tempfile.TemporaryDirectory(prefix="amd64-record-") as tmp:
        try:
            yield dict(os.environ, TAKIBI_SOURCE_RECORD=tmp)
        finally:
            for name in os.listdir(tmp):
                with open(os.path.join(tmp, name)) as f:
                    paths = [os.path.realpath(p) for p in f.read().splitlines()]
                os.makedirs(record, exist_ok=True)
                with open(os.path.join(record, name), "w") as f:
                    f.write("".join(p + "\n" for p in paths))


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


def compile_one(takibi, source, stubs, cwd=".", roots=(), flags=(),
                env=None):
    """(exit status, first diagnostic line, why the object is wrong or None)."""
    with tempfile.TemporaryDirectory(prefix="amd64-compile-") as tmp:
        roots = [source, *roots]
        if stubs:
            roots.append(os.path.join(tmp, "stubs.tkb"))
            with open(roots[-1], "w") as f:
                f.write(stub_source(stubs))
        out = os.path.join(tmp, "out.o")
        proc = subprocess.run(
            [takibi] + roots + list(flags) + device_flags(cwd)
            + ["--target", TRIPLE, "--regions", "--internal-allow-unused",
               "-o", out],
            capture_output=True, text=True, cwd=cwd, env=env)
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
    stubs = COVERED.get(source, PENDING_STUBS.get(source, ()))
    return verdict(source, *compile_one(takibi, source, stubs, cwd))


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
    with tempfile.TemporaryDirectory(prefix="amd64-arch-") as tree:
        arch_tree(tree)
        for source, stubs in ARCH_COVERED.items():
            if source == MMU_SPACE:
                with tempfile.TemporaryDirectory(prefix="amd64-glue-") as glue:
                    glue_tree(glue)
                    status, first, bad = compile_arch(takibi, source, stubs,
                                                      glue)
            else:
                status, first, bad = compile_arch(takibi, source, stubs, tree)
            if status != 0 or bad:
                failures.append("%s: does not compile with --arch-dir %s: %s"
                                % (source, ARCH, bad or first))
    for line in failures:
        print("FAIL amd64-compile: " + line, file=sys.stderr)
    if failures:
        return 1
    report_pass(
        "amd64-compile",
        "%d of %d neutral kernel files compile for %s to ELF64 x86-64 "
        "objects, %d pending, and %d with %s" % (
            len(COVERED), len(files), TRIPLE, len(PENDING),
            len(ARCH_COVERED), ARCH),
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


def _opened(entry, vector, apic):
    return ("fn p(phase: borrow BootPhase[boot], table: PciMsixTable) {\n"
            "    match irq_line_message_open(phase, table, %s, %s, %s) {\n"
            "        IrqMessageOpen::Line(line) => {}\n"
            "        IrqMessageOpen::NoEntry => {}\n"
            "        IrqMessageOpen::Taken => {}\n"
            "        IrqMessageOpen::Full => {}\n"
            "    }\n}" % (entry, vector, apic))


def _ioapic(call):
    return ("fn p(apics: &IoApics, line: IrqLine) {\n    match %s {\n"
            "        IoApicResult::NoController => {}\n"
            "        IoApicResult::NotProgrammed => {}\n"
            "        IoApicResult::Done => {}\n    }\n}" % call)


# A program beside irq_line.tkb, and the diagnostic that refuses it; None for
# the one that must compile, which shows that the others are refused for what
# they do.
LINE_PROBES = [
    ("a message line opened and used",
     _opened(2047, 254, 254) + "\n"
     "fn q() { let mut line: IrqLine = irq_line_from_vector(32);\n"
     "         irq_line_enable(line); irq_line_disable(line);\n"
     "         irq_line_clear_pending(line); irq_line_route(line, 9); }",
     None),
    ("a line of exception vector 31",
     "fn p() { let mut l: IrqLine = irq_line_from_vector(31); }",
     "constant value 31 does not fit"),
    ("a line of the spurious vector",
     _opened(0, 255, 0), "constant value 255 does not fit"),
    ("a line of an unchecked vector",
     "fn p(v: u32) { let mut l: IrqLine = irq_line_from_vector(v); }",
     "cannot pass unproven u32"),
    ("a table entry past MSI-X's last",
     _opened(2048, 64, 0), "constant value 2048 does not fit"),
    ("a message to every local APIC",
     _opened(0, 64, 255), "constant value 255 does not fit"),
    ("an APIC for a core past the last",
     "fn p(phase: borrow BootPhase[boot]) "
     "{ irq_line_core_apic(phase, 4, 0); }",
     "constant value 4 does not fit"),
    ("masking a line as an I/O APIC input",
     _ioapic("ioapic_line_mask(apics, line)"),
     "struct type mismatch: IrqLine vs IrqInput"),
    ("routing a line as an I/O APIC input",
     _ioapic("ioapic_line_route(apics, line, 0)"),
     "struct type mismatch: IrqLine vs IrqInput"),
    ("disabling an input that is no line",
     "fn p(input: IrqInput) { irq_line_disable(input); }",
     "struct type mismatch: IrqInput vs IrqLine"),
    ("routing an input that is no line",
     "fn p(input: IrqInput) { irq_line_route(input, 0); }",
     "struct type mismatch: IrqInput vs IrqLine"),
    ("masking a line as a table entry",
     "fn p(line: IrqLine) { match pci_msix_mask(&line, 0) {\n"
     "    PciMsixEntry::OutOfRange => {} PciMsixEntry::Done => {} } }",
     "struct type mismatch: IrqLine vs PciMsixTable"),
    ("a line written out by hand",
     "fn p() { let mut l: IrqLine = { 0x100000020 }; }",
     "it has private fields"),
    # The I/O APIC's lock (GitHub issue #2787).
    ("an nmi function that changes a line",
     "fn p(line: IrqLine) !{nmi} { irq_line_enable(line); }",
     "may acquire a lock"),
    ("the I/O APIC table named outside its file",
     "fn p(apics: &IoApics) {\n"
     "    let cell: &LockedCell(IoApicTable) = &apics.table; }",
     "is private to"),
]


# A program beside PHYS_MAP that keeps physical and kernel addresses apart or
# mixes them, as LINE_PROBES.
PHYS_PROBES = [
    ("a physical address reached through the kernel's map",
     "fn p(a: PhysAddr) -> usize { return phys_to_kernel(a); }\n"
     "fn q(v: usize) -> PhysAddr { return kernel_to_phys(v); }",
     None),
    ("a physical address dereferenced",
     "fn p(a: PhysAddr) -> u8 { return unsafe { *(a as *u8) }; }",
     "cast to 'usize' first"),
    ("a number taken as a physical address",
     "fn p(n: usize) -> usize { return phys_to_kernel(n); }",
     "cannot unify"),
    ("a physical address taken as a kernel address",
     "fn p(a: PhysAddr) -> PhysAddr { return kernel_to_phys(a); }",
     "cannot unify"),
    ("a physical address with an offset added",
     "fn p(a: PhysAddr) -> usize { return a + 8; }",
     "operator + is not defined on enum values"),
]


# The file of ARCH/kernel that is changed, its text, the replacement, and the
# diagnostic with which INTERFACE must then refuse the tree.
INTERFACE_PLANTS = [
    ("an architecture that lacks an operation", "irq_line.tkb",
     "inline fn irq_line_clear_pending(line: IrqLine) {}\n", "",
     "function 'irq_line_clear_pending' is declared here, but nothing"),
    ("an operation with another parameter", "irq_line.tkb",
     "fn irq_line_route(line: IrqLine, core: usize) {",
     "fn irq_line_route(line: IrqLine, core: usize, apic: u32) {",
     "'irq_line_route' does not state the interface declared at"),
    ("an operation with another effect", "irq_line.tkb",
     "fn irq_line_enable(line: IrqLine) {",
     "fn irq_line_enable(line: IrqLine) !{unsafe} {",
     "'irq_line_enable' does not state the interface declared at"),
    ("a line cell with another result", "irq_line_id.tkb",
     "fn irq_line_cell_load(cell: &IrqLineCell) -> IrqLine {\n"
     "    let mut line: IrqLine = { atomic_word_load(&(*cell).word) as u64 };\n"
     "    return line;\n}\n",
     "fn irq_line_cell_load(cell: &IrqLineCell) -> u64 {\n"
     "    return atomic_word_load(&(*cell).word) as u64;\n}\n",
     "'irq_line_cell_load' does not state the interface declared at"),
]


# Changes of ioapic.tkb that reach a register without its lock (GitHub issue
# #2787): the text of the function that changes a mask, the replacement, and
# the diagnostic with which the tree must then be refused.
_TAKEN = ("    let table: &mut IoApicTable = locked_cell_record(g, cell);\n"
          "    let result: IoApicResult = "
          "ioapic_table_mask(table, line, masked);\n"
          "    locked_cell_give(cell, g);\n")
_MASK_LOOKUP = "    match ioapic_find(table, line) {\n"
_MASK_HEAD = ("                             masked: bool) -> IoApicResult {\n"
              + _MASK_LOOKUP)


def _in_mask(statement):
    return (_MASK_HEAD, _MASK_HEAD.replace(
        _MASK_LOOKUP, "    %s\n%s" % (statement, _MASK_LOOKUP)))


LOCK_PLANTS = [
    ("an I/O APIC access after its lock is given back", "ioapic.tkb",
     _TAKEN,
     "    let table: &mut IoApicTable = locked_cell_record(g, cell);\n"
     "    locked_cell_give(cell, g);\n"
     "    let result: IoApicResult = "
     "ioapic_table_mask(table, line, masked);\n",
     "cannot be used after 'g' is consumed"),
    ("an I/O APIC table reached without its lock", "ioapic.tkb",
     _TAKEN,
     "    let unlocked: usize = cell.value.count;\n" + _TAKEN,
     "is private to"),
    ("an I/O APIC window reached beside its register file", "ioapic.tkb",
     *_in_mask("let w: DeviceWindow = table.controllers[0].registers.window;"),
     "is private to"),
    ("a register pair copied out of the table", "ioapic.tkb",
     *_in_mask("let mut pair: IoApicRegisters = "
               "table.controllers[0].registers;"),
     "cannot be copied by value"),
    ("an I/O APIC table copied out of its lock", "ioapic.tkb",
     _TAKEN,
     "    let mut copy: IoApicTable = locked_cell_load(g, cell);\n" + _TAKEN,
     "cannot be copied by value"),
]


def _changed(statement):
    """A function that changes entry 0 of a leaf table and then `statement`."""
    return ("fn p(t: Amd64LeafTable, va: usize, other: usize) {\n"
            "    let mut table: Amd64LeafTable = t;\n"
            "    match amd64_leaf_set(table, 0, amd64_empty_leaf(), va) {\n"
            "        Amd64LeafChange::Clean => {}\n"
            "        Amd64LeafChange::Stale(stale) => { %s }\n"
            "    }\n}" % statement)


def _unlinked(statement):
    return ("fn p(t: Amd64BranchTable) {\n"
            "    let mut table: Amd64BranchTable = t;\n"
            "    match amd64_branch_unlink(table, 0) {\n"
            "        Amd64TableChange::Clean => {}\n"
            "        Amd64TableChange::Stale(stale) => { %s }\n"
            "    }\n}" % statement)


# A program beside MMU that uses the table layer or passes it by, as
# LINE_PROBES.
MMU_PROBES = [
    ("a leaf and a branch changed and flushed",
     _changed("amd64_flush_page(stale, va);") + "\n"
     + _unlinked("amd64_flush_tables(stale);").replace("fn p(", "fn q("),
     None),
    ("a leaf table handle written by hand",
     "fn p() { let mut table: Amd64LeafTable = { 4096 }; }",
     "it has private fields"),
    ("a leaf word written by hand",
     "fn p() { let mut leaf: Amd64UserLeaf = { 7 }; }",
     "it has private fields"),
    ("a leaf read from a branch table",
     "fn p(t: Amd64BranchTable) -> usize {\n"
     "    let mut table: Amd64BranchTable = t;\n"
     "    return amd64_leaf_read(table, 0);\n}",
     "struct type mismatch: Amd64BranchTable vs Amd64LeafTable"),
    ("a branch table linked below a branch table",
     "fn p(t: Amd64BranchTable) {\n"
     "    let mut table: Amd64BranchTable = t;\n"
     "    match amd64_branch_link(table, 0, table) {\n"
     "        Amd64TableChange::Clean => {}\n"
     "        Amd64TableChange::Stale(stale) => "
     "{ amd64_flush_tables(stale); }\n    }\n}",
     "struct type mismatch: Amd64BranchTable vs Amd64LeafTable"),
    ("a number written as a leaf",
     "fn p(t: Amd64LeafTable, va: usize) {\n"
     "    let mut table: Amd64LeafTable = t;\n"
     "    match amd64_leaf_set(table, 0, 7, va) {\n"
     "        Amd64LeafChange::Clean => {}\n"
     "        Amd64LeafChange::Stale(stale) => "
     "{ amd64_flush_page(stale, va); }\n    }\n}",
     "where Amd64UserLeaf is expected"),
    # GitHub issue #2828: no number becomes a user leaf.
    ("a number written as a user leaf",
     "fn p(a: PhysAddr) { unsafe { mmu_pte_write(a, 0, 7, 0); } }",
     "where UserLeaf is expected"),
    ("a number taken as a user leaf of the table layer",
     "fn p() { let mut leaf: Amd64UserLeaf = amd64_user_leaf(7); }",
     "where UserLeaf is expected"),
    ("a user leaf written by hand",
     "fn p() { let mut leaf: UserLeaf = { 7 }; }",
     "it has private fields"),
    ("user leaf attributes written by hand",
     "fn p() { let mut attributes: UserPteAttributes = { 7 }; }",
     "it has private fields"),
    ("a number taken as leaf attributes",
     "fn p(a: PhysAddr) { let mut leaf: UserLeaf = user_pte_leaf(a, 7); }",
     "where UserPteAttributes is expected"),
    ("a changed leaf that is not flushed", _changed(""),
     "linear value 'stale'"),
    ("a flush of another page", _changed("amd64_flush_page(stale, other);"),
     "static value mismatch"),
    ("a removed branch that is not flushed", _unlinked(""),
     "linear value 'stale'"),
    ("a change whose answer is dropped",
     "fn p(t: Amd64BranchTable) {\n"
     "    let mut table: Amd64BranchTable = t;\n"
     "    amd64_branch_unlink(table, 0);\n}",
     "must be moved into an owning binding"),
    ("a copy loan held across a change of a leaf",
     "fn p(a: PhysAddr, loan: borrow CowMappingLoan[s]) {\n"
     "    unsafe { mmu_pte_clear(a, 0, 0, 0); }\n}",
     "CowMappingLoan"),
]


# The text of MMU that is changed to state less than kernel/mm declares, and
# the replacement.
MMU_PLANTS = [
    ("an MMU change without its witness",
     "index: {0..<USER_LEAF_ENTRY_COUNT as usize}, asid: usize, va: usize)\n"
     "        !{changes_witness_CowMappingLoan} {",
     "index: {0..<USER_LEAF_ENTRY_COUNT as usize}, asid: usize, va: usize) {"),
    ("an MMU operation that asks its caller for nothing",
     "unsafe fn mmu_activate_root(", "fn mmu_activate_root("),
]


# The same for MMU_SPACE, whose operations name types of kernel/mm.
GLUE_PLANTS = [
    ("a leaf table installed without its initialization",
     "-> PhysAddr\n        requires init(page_bytes(leaf)[0..<PAGE_SIZE]) {",
     "-> PhysAddr {"),
    ("a PTE update that keeps its permit",
     "permit: sink LeafInstall[", "permit: borrow LeafInstall["),
]


def judge_mmu_plant(takibi, name, old, new):
    """The failure for one of MMU_PLANTS, or None."""
    with tempfile.TemporaryDirectory(prefix="amd64-mmu-") as tree:
        arch_tree(tree)
        path = os.path.join(tree, MMU)
        with open(path) as f:
            text = f.read()
        if text.count(old) != 1:
            return "%s: the planted text is not once in %s" % (name, MMU)
        os.remove(path)  # the link, not the checkout's file
        with open(path, "w") as f:
            f.write(text.replace(old, new))
        status, first, _ = compile_arch(takibi, MMU, _MMU_STUBS, tree)
    return judge_probe(name, "does not state the interface declared", status,
                       first)


def judge_glue_plant(takibi, name, old, new):
    """The failure for one of GLUE_PLANTS, or None."""
    with tempfile.TemporaryDirectory(prefix="amd64-glue-") as tree:
        glue_tree(tree)
        path = os.path.join(tree, MMU_SPACE)
        with open(path) as f:
            text = f.read()
        if text.count(old) != 1:
            return "%s: the planted text is not once in %s" % (name, MMU_SPACE)
        os.remove(path)  # the link, not the checkout's file
        with open(path, "w") as f:
            f.write(text.replace(old, new))
        status, first, _ = compile_arch(takibi, MMU_SPACE, _GLUE_STUBS, tree)
    return judge_probe(name, "does not state the interface declared", status,
                       first)


def judge_plant(takibi, root, name, file, old, new, want):
    """The failure for one of INTERFACE_PLANTS or LOCK_PLANTS, or None."""
    with tempfile.TemporaryDirectory(prefix="amd64-interface-") as tree:
        arch_tree(tree)
        path = os.path.join(tree, ARCH, "kernel", file)
        with open(path) as f:
            text = f.read()
        if text.count(old) != 1:
            return "%s: the planted text is not once in %s" % (name, file)
        os.remove(path)  # the link, not the checkout's file
        with open(path, "w") as f:
            f.write(text.replace(old, new))
        status, first, _ = compile_arch(takibi, root, _LINE_STUBS, tree)
    return judge_probe(name, want, status, first)


def judge_probe(name, want, status, first):
    """The failure for one program of LINE_PROBES, or None."""
    if want is None:
        if status != 0:
            return "%s was refused: %s" % (name, first)
    elif status == 0 or want not in first:
        return ("%s was not refused for %r: exit %d, %s"
                % (name, want, status, first))
    return None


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
    with tempfile.TemporaryDirectory(prefix="amd64-arch-") as tree:
        arch_tree(tree)
        for name, program, want in LINE_PROBES:
            status, first, _ = compile_arch(
                takibi, LINE, _LINE_STUBS, tree,
                probe='use "kernel/arch/@/kernel/irq_line.tkb";\n'
                + program + "\n")
            failure = judge_probe(name, want, status, first)
            if failure:
                failures.append(failure)
            cases.note()
        for name, program, want in PHYS_PROBES:
            status, first, _ = compile_arch(
                takibi, PHYS_MAP, (), tree,
                probe='use "kernel/arch/@/mm/phys_map.tkb";\n'
                + program + "\n")
            failure = judge_probe(name, want, status, first)
            if failure:
                failures.append(failure)
            cases.note()
        for name, program, want in MMU_PROBES:
            status, first, _ = compile_arch(
                takibi, MMU, _MMU_STUBS, tree,
                probe='use "kernel/arch/@/mm/mmu.tkb";\n' + program + "\n")
            failure = judge_probe(name, want, status, first)
            if failure:
                failures.append(failure)
            cases.note()
    for judge_one, plants in ((judge_mmu_plant, MMU_PLANTS),
                              (judge_glue_plant, GLUE_PLANTS)):
        for plant in plants:
            failure = judge_one(takibi, *plant)
            if failure:
                failures.append(failure)
            cases.note()
    for root, plants in ((INTERFACE, INTERFACE_PLANTS), (LINE, LOCK_PLANTS)):
        for plant in plants:
            failure = judge_plant(takibi, root, *plant)
            if failure:
                failures.append(failure)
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
